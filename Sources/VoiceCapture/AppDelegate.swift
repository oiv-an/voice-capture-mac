import AVFoundation
import AppKit

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var settings = AppSettings.load()
    private let history = RecognitionHistory.shared

    private var statusItem: NSStatusItem!
    private let recorder = AudioRecorder()
    private let clipboard = ClipboardManager()
    private let statusUI = StatusController()
    private var hotkeys: GlobalHotkeyMonitor!
    private var settingsWC: SettingsWindowController?
    private lazy var appleTranslation = AppleTranslationService()
    private let todoWidget = TodoWidgetController()
    /// Фиксируется при отпускании хоткея: ⇧ удерживался → результат идёт в список дел.
    private var addCurrentResultAsTodo = false

    private var isProcessing = false
    /// Фиксируется при отпускании основного хоткея: Option должен был удерживаться до конца.
    private var translateCurrentResult = false
    private let workQueue = DispatchQueue(label: "voicecapture.work", qos: .userInitiated)
    private let prewarmQueue = DispatchQueue(label: "voicecapture.prewarm", qos: .utility)
    // Параллельная очередь для гонки (Local + Groq одновременно на разных потоках).
    private let raceQueue = DispatchQueue(
        label: "voicecapture.race", qos: .userInitiated, attributes: .concurrent)

    // Кэш распознавателя, чтобы тяжёлая модель (large-v3 ~3 ГБ) грузилась один раз, а не на каждое нажатие.
    private var cachedRecognizer: Recognizer?
    private var cachedRecognizerKey: String?

    // Отдельный кэш локального распознавателя для параллельного режима
    // (чтобы large-v3 не перезагружалась на каждое нажатие).
    private var cachedLocalRecognizer: LocalWhisperRecognizer?
    private var cachedLocalKey: String?

    // FluidAudio живёт отдельно: его API асинхронный и модель переиспользуется между live/final pass.
    private let fluidRecognizer = FluidAudioRecognizer()
    private let fluidProRecognizer = FluidAudioRecognizer(variant: .fluidSpeechPro)
    private let gigaV3Recognizer = GigaAMRecognizer(model: .v3)
    private let gigaV4Recognizer = GigaAMRecognizer(model: .v4)
    private func gigaRecognizer(for backend: RecognitionBackend) -> GigaAMRecognizer {
        backend == .gigaAMv4 ? gigaV4Recognizer : gigaV3Recognizer
    }
    /// Local OpenAI-compatible STT server for other apps (127.0.0.1 only). Shares the recognizers above.
    private lazy var localServer: LocalASRServer = {
        let engine = LocalASREngine(
            gigaV3: gigaV3Recognizer, gigaV4: gigaV4Recognizer,
            parakeet: fluidRecognizer, fluidPro: fluidProRecognizer,
            settingsProvider: { [unowned self] in self.settings },
            dictationBusy: { [unowned self] in self.recorder.isRecording || self.isProcessing },
            whisperProvider: { [unowned self] file, language in
                self.serverWhisperRecognizer(file: file, language: language)
            })
        return LocalASRServer(engine: engine)
    }()
    private var serverWhisper: LocalWhisperRecognizer?
    private var serverWhisperKey: String?
    private var liveBackend: RecognitionBackend = .fluidAudio
    private var liveTask: Task<Void, Never>?
    private var gigaFinalTask: Task<Void, Never>?
    private var gigaJobID = 0
    private var fluidPreviewTimer: DispatchSourceTimer?
    private var fluidPreviewInFlight = false
    private var fluidLatestSamples: [Float] = []
    private var fluidLatestText = ""
    private var fluidSessionID = 0
    private var fluidLastPreviewSampleCount = 0
    private var fluidPreviewPass = 0

    func applicationDidFinishLaunching(_ notification: Notification) {
        setupMenuBar()
        setupHotkeys()
        recorder.microphoneUID = settings.microphoneUID
        if settings.todoEnabled {
            todoWidget.show()
        }
        // Устанавливаем невидимый SwiftUI translationTask host заранее, чтобы
        // первый перевод не гонялся с инициализацией системной сессии.
        _ = appleTranslation

        // Запрос разрешений при старте.
        AudioRecorder.requestPermission { granted in
            if !granted {
                NSLog("[App] Доступ к микрофону не предоставлен")
            }
        }
        // Проверяем доступ ТИХО (prompt: false), чтобы системное окно не выскакивало каждый запуск.
        // Если доступа нет — покажем свою подсказку один раз.
        if !GlobalHotkeyMonitor.ensureAccessibilityPermission(prompt: false) {
            showAccessibilityHint()
        }

        // Прогрев модели в фоне, чтобы первое распознавание не ждало загрузки 3 ГБ.
        prewarmRecognizer()
        Task { await SpeechGate.shared.warmUp() }
        applyLocalServerSettings()

        // Daily update check against GitHub Releases.
        NotificationCenter.default.addObserver(
            forName: Updater.willRelaunch, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.endFluidLiveSession()
                self?.hotkeys.stop()
            }
        }
        MainActor.assumeIsolated { Updater.shared.start() }
    }

    private func prewarmRecognizer() {
        let s = settings

        if s.backend.isGigaAM {
            guard GigaAMModelStore.model(for: s.backend).isDownloaded else { return }
            let recognizer = gigaRecognizer(for: s.backend)
            Task {
                do { try await recognizer.prepare() } catch {
                    NSLog("[GigaAM] Подготовка: \(error.localizedDescription)")
                }
            }
            return
        }
        if s.backend == .fluidSpeechPro {
            guard FluidSpeechProStore.isDownloaded else { return }
            Task { [weak self] in
                do {
                    try await self?.fluidProRecognizer.prepare()
                    NSLog("[App] Fluid Speech Pro готов к работе")
                } catch {
                    NSLog("[App] Fluid Speech Pro: \(error.localizedDescription)")
                }
            }
            return
        }
        if s.backend == .fluidAudio {
            Task { [weak self] in
                guard let self = self else { return }
                do {
                    NSLog("[App] Прогрев FluidAudio/Parakeet в фоне…")
                    try await self.fluidRecognizer.prepare()
                    NSLog("[App] FluidAudio/Parakeet готов к работе")
                } catch {
                    NSLog("[App] Не удалось подготовить FluidAudio: \(error.localizedDescription)")
                }
            }
            return
        }

        // Прогреваем локальную модель, если она используется напрямую ИЛИ в параллельном режиме.
        if s.parallelRaceApplicable {
            let r = makeLocalRecognizer(s)
            prewarmQueue.async {
                NSLog("[App] Прогрев модели (параллельный режим) в фоне…")
                r.prewarm()
                NSLog("[App] Модель готова к работе")
            }
            return
        }
        guard s.backend == .local else { return }
        // Создаём recognizer СИНХРОННО на главном потоке (запись в кэш без гонки),
        // а тяжёлую загрузку модели делаем в отдельной фоновой очереди.
        let r = makeRecognizer(s)
        prewarmQueue.async {
            NSLog("[App] Прогрев модели в фоне…")
            r.prewarm()
            NSLog("[App] Модель готова к работе")
        }
    }

    // MARK: - Menu bar

    private func setupMenuBar() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            button.image = NSImage(
                systemSymbolName: "mic.fill", accessibilityDescription: "VoiceCapture")
            button.image?.isTemplate = true
        }

        let menu = NSMenu()
        menu.delegate = self  // меню перестраивается при каждом открытии (счётчики/история динамические)
        statusItem.menu = menu
    }

    /// Перестраиваем меню при каждом открытии — счётчики и история актуальны.
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()

        let version =
            Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
            ?? "3.6.0"
        menu.addItem(NSMenuItem(title: "VoiceCapture \(version)", action: nil, keyEquivalent: ""))
        if let update = MainActor.assumeIsolated({ Updater.shared.available }) {
            let item = NSMenuItem(
                title: "⬆︎ Доступно обновление \(update.version)…",
                action: #selector(showUpdate), keyEquivalent: "")
            item.target = self
            menu.addItem(item)
        }
        let todoState = settings.todoEnabled ? "включён" : "выключен"
        let todoItem = NSMenuItem(
            title: "Список дел: \(todoState)", action: #selector(toggleTodoFromMenu),
            keyEquivalent: "")
        todoItem.target = self
        menu.addItem(todoItem)
        menu.addItem(localServerMenuItem())
        if let url = localServer.baseURL {
            let copy = NSMenuItem(
                title: "Скопировать адрес сервера (\(url))", action: #selector(copyServerURL),
                keyEquivalent: "")
            copy.target = self
            menu.addItem(copy)
        }
        menu.addItem(.separator())

        let info = NSMenuItem(
            title: "Запись: зажмите \(settings.hotkeyDisplayName) и говорите", action: nil,
            keyEquivalent: "")
        info.isEnabled = false
        menu.addItem(info)

        // --- Счётчики ---
        let stats = NSMenuItem(
            title: "Распознано: \(history.totalCount) · слов: \(history.totalWords)",
            action: nil, keyEquivalent: "")
        stats.isEnabled = false
        menu.addItem(stats)
        menu.addItem(.separator())

        // --- История (подменю) ---
        let historyItem = NSMenuItem(title: "История", action: nil, keyEquivalent: "")
        let historySub = NSMenu()
        if history.entries.isEmpty {
            let empty = NSMenuItem(title: "Пусто", action: nil, keyEquivalent: "")
            empty.isEnabled = false
            historySub.addItem(empty)
        } else {
            for (index, entry) in history.entries.enumerated() {
                let preview =
                    entry.text.count > 50
                    ? String(entry.text.prefix(50)) + "…"
                    : entry.text
                let item = NSMenuItem(
                    title: preview, action: #selector(copyHistoryEntry(_:)), keyEquivalent: "")
                item.target = self
                item.tag = index
                item.toolTip = entry.text
                historySub.addItem(item)
            }
            historySub.addItem(.separator())
            let clear = NSMenuItem(
                title: "Очистить историю", action: #selector(clearHistory), keyEquivalent: "")
            clear.target = self
            historySub.addItem(clear)
        }
        historyItem.submenu = historySub
        menu.addItem(historyItem)
        menu.addItem(.separator())

        menu.addItem(
            NSMenuItem(title: "Настройки…", action: #selector(openSettings), keyEquivalent: ","))
        menu.addItem(
            NSMenuItem(title: "Папка моделей…", action: #selector(openModels), keyEquivalent: ""))
        if settings.backend == .fluidAudio, FluidAudioRecognizer.isModelDownloaded {
            menu.addItem(
                NSMenuItem(
                    title: "Удалить модель FluidAudio", action: #selector(deleteFluidAudioModel),
                    keyEquivalent: ""))
        }
        menu.addItem(
            NSMenuItem(
                title: "Проверить доступ (Accessibility)", action: #selector(checkAccessibility),
                keyEquivalent: ""))
        let checkUpdates = NSMenuItem(
            title: "Проверить обновления…", action: #selector(checkUpdates), keyEquivalent: "")
        checkUpdates.target = self
        menu.addItem(checkUpdates)
        menu.addItem(.separator())
        menu.addItem(
            NSMenuItem(title: "Перезапустить", action: #selector(restart), keyEquivalent: "r"))
        menu.addItem(NSMenuItem(title: "Выход", action: #selector(quit), keyEquivalent: "q"))
    }

    // MARK: - Hotkeys

    private func setupHotkeys() {
        hotkeys = GlobalHotkeyMonitor(settings: settings)
        hotkeys.onPress = { [weak self] in self?.startRecording() }
        hotkeys.onRelease = { [weak self] shouldTranslate, asTodo in
            self?.stopRecordingAndProcess(
                shouldTranslate: shouldTranslate,
                asTodo: asTodo && (self?.settings.todoEnabled ?? false))
        }
        hotkeys.onTodoModifierChanged = { [weak self] active in
            guard let self = self, self.recorder.isRecording else { return }
            self.statusUI.setTodoMode(self.settings.todoEnabled && active)
        }
        hotkeys.onTranslationModifierChanged = { [weak self] active in
            guard let self = self, self.recorder.isRecording else { return }
            let badge = active ? self.settings.translationTarget.badge : nil
            self.statusUI.setTranslationBadge(badge)
        }
        hotkeys.start()
    }

    // MARK: - Recording flow

    private func startRecording() {
        guard !isProcessing else { return }
        guard !recorder.isRecording else { return }

        translateCurrentResult = false
        addCurrentResultAsTodo = false
        statusUI.setTranslationBadge(nil)
        statusUI.setTodoMode(false)
        let useFluidAudio = settings.backend.isLiveCoreML
        liveBackend = settings.backend
        if liveBackend.isGigaAM && !GigaAMModelStore.model(for: liveBackend).isDownloaded {
            statusUI.show(
                .error(
                    "Сначала скачайте \(GigaAMModelStore.model(for: liveBackend).title) в настройках"
                ))
            return
        }
        if liveBackend == .fluidSpeechPro && !FluidSpeechProStore.isDownloaded {
            statusUI.show(.error("Сначала скачайте Fluid Speech Pro в настройках"))
            return
        }

        if recorder.start() {
            if useFluidAudio {
                beginFluidLiveSession()
            }
            statusUI.show(.recording)
        } else {
            if useFluidAudio {
                endFluidLiveSession()
            }
            statusUI.show(.error("Не удалось начать запись"))
        }
    }

    private func stopRecordingAndProcess(shouldTranslate: Bool, asTodo: Bool) {
        guard recorder.isRecording else { return }
        translateCurrentResult = shouldTranslate
        addCurrentResultAsTodo = asTodo
        let samples = recorder.stop()
        endFluidLiveSession()

        guard samples.count > 1600 else {  // < 0.1с — игнор
            NSLog(
                "[App] Слишком коротко (\(samples.count) сэмплов) — держите \(settings.hotkeyDisplayName) дольше"
            )
            statusUI.show(.error("Слишком коротко — держите \(settings.hotkeyDisplayName) дольше"))
            return
        }

        // Фильтр тишины — иначе whisper галлюцинирует на пустом сигнале.
        // Порог низкий (0.0015): сэмплы уже нормализованы, а встроенный микрофон
        // MacBook через AVCaptureSession отдаёт очень тихий поток.
        let (rms, peak) = AudioRecorder.levels(samples)
        NSLog(
            "[App] К распознаванию: \(samples.count) сэмплов, RMS=\(String(format: "%.4f", rms)) Peak=\(String(format: "%.3f", peak))"
        )
        guard rms > 0.0015 else {
            NSLog("[App] Тишина (RMS=\(rms)) — пропуск")
            statusUI.show(.error("Тишина — ничего не сказано"))
            return
        }

        isProcessing = true
        statusUI.show(.processing)

        // Voice presence check (Silero VAD): silent holds of any length → nothing is inserted.
        // nil = VAD failed → recognize as before (never block dictation on VAD errors).
        Task { [weak self] in
            let verdict = await SpeechGate.shared.check(samples)
            await MainActor.run {
                guard let self else { return }
                if let verdict, !verdict.hasSpeech {
                    self.isProcessing = false
                    self.addCurrentResultAsTodo = false
                    self.translateCurrentResult = false
                    self.statusUI.show(.error("Голоса нет — ничего не вставлено"))
                    return
                }
                self.recognize(samples: samples)
            }
        }
    }

    private func recognize(samples: [Float]) {
        if liveBackend.isGigaAM {
            var capturedSettings = settings
            capturedSettings.backend = liveBackend
            transcribeGigaFinal(samples: samples, settings: capturedSettings)
            return
        }

        // Watchdog: если распознавание подвисло — сбрасываем состояние, чтобы app не залип.
        let watchdog = DispatchWorkItem { [weak self] in
            guard let self = self, self.isProcessing else { return }
            NSLog("[App] WATCHDOG: распознавание висит >90с — сброс")
            self.isProcessing = false
            self.statusUI.show(.error("Распознавание зависло — попробуйте снова"))
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 90, execute: watchdog)

        var currentSettings = settings
        currentSettings.backend = liveBackend

        if currentSettings.backend == .fluidAudio || currentSettings.backend == .fluidSpeechPro {
            transcribeFluidFinal(samples: samples, settings: currentSettings, watchdog: watchdog)
            return
        }

        // Параллельный режим («гонка»): Groq + Local одновременно, кто первый — тот и победил.
        if currentSettings.parallelRaceApplicable {
            runParallel(samples: samples, settings: currentSettings, watchdog: watchdog)
            return
        }

        // recognizer берём здесь, на главном потоке (без гонки за кэш).
        let recognizer = makeRecognizer(currentSettings)
        workQueue.async { [weak self] in
            guard let self = self else { return }
            NSLog("[App] Старт transcribe…")
            do {
                let text = try recognizer.transcribe(samples: samples)
                DispatchQueue.main.async {
                    watchdog.cancel()
                    self.handleResult(text, settings: currentSettings)
                }
            } catch {
                DispatchQueue.main.async {
                    watchdog.cancel()
                    self.isProcessing = false
                    self.statusUI.show(.error(error.localizedDescription))
                }
            }
        }
    }

    // MARK: - FluidAudio live + final

    private func beginFluidLiveSession() {
        fluidSessionID += 1
        let sessionID = fluidSessionID
        fluidLatestSamples.removeAll(keepingCapacity: true)
        fluidLatestText = ""
        fluidPreviewInFlight = false
        fluidLastPreviewSampleCount = 0
        fluidPreviewPass = 0
        NSLog("[FluidAudio Live] Сессия \(sessionID) началась")

        let timer = DispatchSource.makeTimerSource(queue: .main)
        let interval = liveBackend.isGigaAM ? 1.2 : 0.35
        timer.schedule(deadline: .now() + interval, repeating: interval)
        timer.setEventHandler { [weak self] in
            self?.requestFluidPreview(sessionID: sessionID)
        }
        fluidPreviewTimer = timer
        timer.resume()
    }

    private func endFluidLiveSession() {
        liveTask?.cancel()
        liveTask = nil
        fluidPreviewTimer?.setEventHandler {}
        fluidPreviewTimer?.cancel()
        fluidPreviewTimer = nil
        fluidSessionID += 1  // инвалидирует callback текущего preview
        fluidLatestSamples.removeAll(keepingCapacity: false)
    }

    private func requestFluidPreview(sessionID: Int) {
        guard recorder.isRecording,
            fluidSessionID == sessionID,
            !fluidPreviewInFlight
        else { return }

        let snapshot = recorder.currentSamples()
        fluidLatestSamples = snapshot
        guard snapshot.count >= 8_000,
            snapshot.count - fluidLastPreviewSampleCount >= 4_000
        else { return }
        fluidLastPreviewSampleCount = snapshot.count
        fluidPreviewInFlight = true
        fluidPreviewPass += 1
        let pass = fluidPreviewPass
        let audioSeconds = String(format: "%.1f", Double(snapshot.count) / 16_000.0)
        NSLog("[FluidAudio Live] Preview #\(pass): \(snapshot.count) samples (\(audioSeconds)s)")

        let backend = liveBackend
        liveTask = Task { [weak self] in
            guard let self = self else { return }
            do {
                let text: String
                if backend.isGigaAM {
                    text = try await self.gigaRecognizer(for: backend).transcribe(
                        samples: snapshot, preview: true)
                } else {
                    text = try await self.fluidRecognizer(for: backend).transcribe(
                        samples: snapshot, russian: self.settings.language == "ru")
                }
                await MainActor.run {
                    guard self.fluidSessionID == sessionID, self.recorder.isRecording else {
                        return
                    }
                    self.fluidPreviewInFlight = false
                    guard !text.isEmpty else {
                        NSLog("[FluidAudio Live] Preview #\(pass): пустой результат")
                        return
                    }
                    let cleanedText = SpeechTextCleaner.clean(text)
                    let stableText =
                        cleanedText.isEmpty
                        ? ""
                        : self.stabilizeFluidPreview(
                            previous: self.fluidLatestText, current: cleanedText)
                    self.fluidLatestText = stableText
                    NSLog("[FluidAudio Live] Preview #\(pass): \(stableText)")
                    self.statusUI.show(.liveText(stableText))
                }
            } catch {
                await MainActor.run {
                    guard self.fluidSessionID == sessionID else { return }
                    self.fluidPreviewInFlight = false
                    NSLog("[FluidAudio Live] Preview #\(pass) error: \(error.localizedDescription)")
                }
            }
        }
    }

    private func stabilizeFluidPreview(previous: String, current: String) -> String {
        guard !previous.isEmpty else { return current }
        guard !current.isEmpty else { return previous }

        let previousWords = previous.split(separator: " ").map(String.init)
        let currentWords = current.split(separator: " ").map(String.init)
        var commonPrefix = 0

        while commonPrefix < min(previousWords.count, currentWords.count) {
            let oldWord = previousWords[commonPrefix]
                .lowercased()
                .trimmingCharacters(in: .punctuationCharacters)
            let newWord = currentWords[commonPrefix]
                .lowercased()
                .trimmingCharacters(in: .punctuationCharacters)
            guard oldWord == newWord else { break }
            commonPrefix += 1
        }

        // Если начало совпадает хотя бы наполовину, принимаем полный свежий transcript.
        // При случайной нестабильности первого окна оставляем прежний текст, чтобы UI не прыгал.
        if commonPrefix >= max(1, previousWords.count / 2)
            || currentWords.count > previousWords.count + 3
        {
            return current
        }
        return previous
    }

    private func transcribeGigaFinal(samples: [Float], settings: AppSettings) {
        gigaJobID += 1
        let job = gigaJobID
        // Duration-aware watchdog, with cancellation and stale-result protection.
        let timeout = max(120, Double(samples.count) / 16000 * 2)
        let watchdog = DispatchWorkItem { [weak self] in
            guard let self, self.gigaJobID == job, self.isProcessing else { return }
            self.gigaJobID += 1
            self.gigaFinalTask?.cancel()
            self.isProcessing = false
            self.statusUI.show(.error("GigaAM: превышено время обработки"))
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + timeout, execute: watchdog)
        let recognizer = gigaRecognizer(for: settings.backend)
        let source = GigaAMModelStore.model(for: settings.backend).title
        gigaFinalTask = Task { [weak self] in
            guard let self else { return }
            do {
                let text = try await recognizer.transcribe(samples: samples)
                await MainActor.run {
                    watchdog.cancel()
                    guard self.gigaJobID == job else { return }
                    self.gigaFinalTask = nil
                    self.handleResult(text, settings: settings, source: source)
                }
            } catch {
                await MainActor.run {
                    watchdog.cancel()
                    guard self.gigaJobID == job else { return }
                    self.gigaFinalTask = nil
                    self.isProcessing = false
                    self.statusUI.show(.error(error.localizedDescription))
                }
            }
        }
    }

    private func fluidRecognizer(for backend: RecognitionBackend) -> FluidAudioRecognizer {
        backend == .fluidSpeechPro ? fluidProRecognizer : fluidRecognizer
    }

    private func transcribeFluidFinal(
        samples: [Float], settings: AppSettings, watchdog: DispatchWorkItem
    ) {
        let recognizer = fluidRecognizer(for: settings.backend)
        let source = settings.backend == .fluidSpeechPro ? "FluidSpeechPro" : "FluidAudio"
        Task { [weak self] in
            guard let self = self else { return }
            do {
                let text = try await recognizer.transcribe(
                    samples: samples, russian: settings.language == "ru")
                await MainActor.run {
                    watchdog.cancel()
                    self.handleResult(text, settings: settings, source: source)
                }
            } catch {
                await MainActor.run {
                    watchdog.cancel()
                    self.isProcessing = false
                    self.statusUI.show(.error(error.localizedDescription))
                }
            }
        }
    }

    // MARK: - Совместный режим (Groq сразу, Local с задержкой как страховка)

    /// Стратегия: сразу шлём Groq (обычно мгновенный). Если за `localDelay` секунд
    /// Groq не вернул результат — параллельно запускаем локальный whisper, и дальше гонка.
    /// Побеждает первый успешный непустой результат. Так в большинстве случаев CPU не дёргаем.
    private func runParallel(samples: [Float], settings: AppSettings, watchdog: DispatchWorkItem) {
        let localDelay: TimeInterval = max(0, settings.localStartDelay)

        let groq = GroqRecognizer(
            apiKey: settings.groqApiKey, model: settings.groqModel, language: settings.language,
            prompt: settings.initialPrompt)

        let lock = NSLock()
        var settled = false  // победитель уже определён
        var groqDone = false  // Groq завершился (успех или провал)
        var localStarted = false  // локальный движок уже запущен
        var groqFailed = false  // Groq завершился без результата

        // Принимает результат от движка. Возвращает обработку победы/провала.
        func accept(_ text: String?, _ name: String) {
            lock.lock()
            let isWinner = !settled && (text?.isEmpty == false)
            if isWinner { settled = true }
            lock.unlock()

            if isWinner, let text = text {
                NSLog("[Race] Победил: \(name)")
                DispatchQueue.main.async {
                    watchdog.cancel()
                    self.handleResult(text, settings: settings, source: name)
                }
            }
        }

        // Запуск локального движка (страховка). Вызывается из таймера или при провале Groq.
        func startLocalIfNeeded(reason: String) {
            lock.lock()
            if settled || localStarted {
                lock.unlock()
                return
            }
            localStarted = true
            lock.unlock()

            NSLog("[Race] Запуск Local (\(reason))…")
            let local = self.makeLocalRecognizer(settings)
            self.raceQueue.async {
                let t = try? local.transcribe(samples: samples)
                accept(t, "Local")
                // Если оба отработали без результата — показываем ошибку.
                lock.lock()
                let bothFailed = self.boolAnd(!settled, groqDone, (t?.isEmpty != false))
                lock.unlock()
                if bothFailed {
                    NSLog("[Race] Оба движка не дали результата")
                    DispatchQueue.main.async {
                        watchdog.cancel()
                        self.isProcessing = false
                        self.statusUI.show(.error("Распознавание не дало результата"))
                    }
                }
            }
        }

        // 1) Groq — сразу.
        NSLog("[Race] Старт Groq…")
        raceQueue.async {
            let t = try? groq.transcribe(samples: samples)
            lock.lock()
            groqDone = true
            groqFailed = (t?.isEmpty != false)
            lock.unlock()
            accept(t, "Groq")
            // Groq провалился раньше таймера — сразу подключаем Local.
            if groqFailed {
                startLocalIfNeeded(reason: "Groq не дал результата")
            }
        }

        // 2) Таймер: через localDelay секунд, если Groq ещё не победил — запускаем Local.
        raceQueue.asyncAfter(deadline: .now() + localDelay) {
            startLocalIfNeeded(reason: "Groq тупит > \(Int(localDelay))с")
        }
    }

    /// Хелпер: логическое И трёх условий (для читаемости под локом).
    private func boolAnd(_ a: Bool, _ b: Bool, _ c: Bool) -> Bool { a && b && c }

    /// Создаёт/переиспользует локальный распознаватель (отдельный кэш для параллельного режима).
    private func makeLocalRecognizer(_ s: AppSettings) -> LocalWhisperRecognizer {
        let key = "local|\(s.localModel)|\(s.language)|\(s.initialPrompt)"
        if let cached = cachedLocalRecognizer, cachedLocalKey == key {
            return cached
        }
        let r = LocalWhisperRecognizer(
            modelURL: s.localModelURL, language: s.language, initialPrompt: s.initialPrompt)
        cachedLocalRecognizer = r
        cachedLocalKey = key
        return r
    }

    private func handleResult(_ text: String, settings: AppSettings, source: String? = nil) {
        let text = SpeechTextCleaner.clean(text)
        guard !text.isEmpty else {
            isProcessing = false
            addCurrentResultAsTodo = false
            translateCurrentResult = false
            NSLog("[App] Пустой результат распознавания")
            statusUI.show(.error("Пустой результат"))
            return
        }
        if let source = source {
            NSLog("[App] РЕЗУЛЬТАТ (\(source)): \(text)")
        } else {
            NSLog("[App] РЕЗУЛЬТАТ: \(text)")
        }

        // Режим «в список дел» (⇧): не вставляем и не переводим, а добавляем задачу.
        if addCurrentResultAsTodo {
            addCurrentResultAsTodo = false
            translateCurrentResult = false
            isProcessing = false
            TodoStore.shared.add(text)
            history.add(text: text, source: source ?? "")
            statusUI.show(.done("📝 В дела: \(text)"))
            return
        }

        guard translateCurrentResult else {
            finishResult(text, settings: settings, source: source)
            return
        }

        translateCurrentResult = false
        guard appleTranslation.isAvailable else {
            isProcessing = false
            statusUI.show(.error("Перевод требует macOS 15+"))
            NSLog("[Translation] macOS < 15 — исходный русский текст оставлен в буфере")
            clipboard.copy(text)
            history.add(text: text, source: source ?? "")
            return
        }

        statusUI.show(.translating(settings.translationTarget.badge))
        NSLog("[Translation] ru → \(settings.translationTarget.rawValue): старт")
        appleTranslation.translate(text, target: settings.translationTarget) { [weak self] result in
            guard let self = self else { return }
            switch result {
            case .success(let translated):
                NSLog("[Translation] РЕЗУЛЬТАТ: \(translated)")
                let translatedSource = [source, "Apple Translation"].compactMap { $0 }.joined(
                    separator: " + ")
                self.finishResult(
                    translated, settings: settings,
                    source: translatedSource.isEmpty ? "Apple Translation" : translatedSource)
            case .failure(let error):
                self.isProcessing = false
                NSLog("[Translation] Ошибка: \(error.localizedDescription)")
                self.statusUI.show(.error("Перевод: \(error.localizedDescription)"))
                // Русский исходник не теряем: он остаётся в буфере и истории.
                self.clipboard.copy(text)
                self.history.add(text: text, source: source ?? "")
            }
        }
    }

    private func finishResult(_ text: String, settings: AppSettings, source: String?) {
        isProcessing = false
        clipboard.copy(text)
        history.add(text: text, source: source ?? "")
        statusUI.show(.done(text))
        if settings.autoPaste {
            // Ждём, пока пользователь реально отпустит все модификаторы хоткея,
            // иначе Cmd+V «смешается» с залипшими клавишами и вставка не сработает.
            waitForModifiersReleasedThenPaste()
        }
    }

    /// Ждёт отпускания всех модификаторов, затем шлёт Cmd+V. Не блокирует главный поток.
    private func waitForModifiersReleasedThenPaste(attempt: Int = 0) {
        let flags = CGEventSource.flagsState(.combinedSessionState)
        let anyHeld =
            flags.contains(.maskCommand) || flags.contains(.maskControl)
            || flags.contains(.maskAlternate) || flags.contains(.maskShift)

        // Максимум ~1.5 сек ожидания (30 попыток по 50 мс), потом вставляем как есть.
        if anyHeld && attempt < 30 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
                self?.waitForModifiersReleasedThenPaste(attempt: attempt + 1)
            }
            return
        }

        // Небольшая пауза, чтобы фокус гарантированно вернулся в целевое поле
        // и буфер обмена успел обновиться.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            self?.clipboard.paste()
        }
    }

    private func makeRecognizer(_ s: AppSettings) -> Recognizer {
        // Ключ кэша: backend + модель/язык/промпт. Если те же — переиспользуем загруженную модель.
        let key: String
        switch s.backend {
        case .local, .both: key = "local|\(s.localModel)|\(s.language)|\(s.initialPrompt)"
        case .fluidAudio, .fluidSpeechPro, .gigaAM, .gigaAMv4:
            preconditionFailure("Core ML использует отдельный async-пайплайн")
        case .groq: key = "groq|\(s.groqModel)|\(s.language)"
        }

        if let cached = cachedRecognizer, cachedRecognizerKey == key {
            return cached
        }

        let recognizer: Recognizer
        switch s.backend {
        case .local, .both:
            recognizer = LocalWhisperRecognizer(
                modelURL: s.localModelURL, language: s.language, initialPrompt: s.initialPrompt)
        case .fluidAudio, .fluidSpeechPro, .gigaAM, .gigaAMv4:
            preconditionFailure("Core ML использует отдельный async-пайплайн")
        case .groq:
            recognizer = GroqRecognizer(
                apiKey: s.groqApiKey, model: s.groqModel, language: s.language,
                prompt: s.initialPrompt)
        }
        cachedRecognizer = recognizer
        cachedRecognizerKey = key
        return recognizer
    }

    // MARK: - Menu actions

    @objc private func openSettings() {
        NSApp.activate(ignoringOtherApps: true)
        let wc = SettingsWindowController(
            settings: settings,
            onSave: { [weak self] updated in
                guard let self = self else { return }
                self.settings = updated
                self.hotkeys.updateSettings(updated)
                self.recorder.microphoneUID = updated.microphoneUID
                if updated.todoEnabled {
                    self.todoWidget.show()
                } else {
                    self.todoWidget.hide()
                    self.statusUI.setTodoMode(false)
                }
                self.applyLocalServerSettings()
                // Настройки изменились — сбрасываем кэш распознавателя (модель/язык могли поменяться).
                self.cachedRecognizer = nil
                self.cachedRecognizerKey = nil
                self.cachedLocalRecognizer = nil
                self.cachedLocalKey = nil
                // Перепрогреваем модель под новые настройки (актуально и для параллельного режима).
                self.prewarmRecognizer()
            },
            onHotkeyCaptureChanged: { [weak self] isCapturing in
                guard let self = self else { return }
                if isCapturing {
                    self.hotkeys.stop()
                } else {
                    // При отмене через Escape пользователь может всё ещё держать
                    // модификаторы. Не запускаем запись старым хоткеем до их отпускания.
                    self.resumeHotkeysAfterModifiersReleased()
                }
            }
        )
        self.settingsWC = wc
        wc.showWindow(nil)
        wc.window?.makeKeyAndOrderFront(nil)
    }

    private func resumeHotkeysAfterModifiersReleased() {
        let flags = CGEventSource.flagsState(.combinedSessionState)
        let anyHeld =
            flags.contains(.maskCommand) || flags.contains(.maskControl)
            || flags.contains(.maskAlternate) || flags.contains(.maskShift)

        guard anyHeld else {
            hotkeys.start()
            return
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            self?.resumeHotkeysAfterModifiersReleased()
        }
    }

    @objc private func openModels() {
        if settings.backend.isGigaAM {
            let model = GigaAMModelStore.model(for: settings.backend)
            NSWorkspace.shared.open(
                model.isDownloaded ? model.directory : AppSettings.modelsDirectory)
            return
        }
        if settings.backend == .fluidSpeechPro {
            NSWorkspace.shared.open(
                FluidSpeechProStore.isDownloaded
                    ? FluidSpeechProStore.directory : AppSettings.modelsDirectory)
            return
        }
        let directory =
            settings.backend == .fluidAudio
            ? FluidAudioRecognizer.modelDirectory
            : AppSettings.modelsDirectory
        NSWorkspace.shared.open(directory)
    }

    @objc private func deleteFluidAudioModel() {
        let alert = NSAlert()
        alert.messageText = "Удалить Parakeet TDT v3?"
        alert.informativeText =
            "Будет удалена локальная модель FluidAudio (~500 MB). Её можно скачать снова в Настройках."
        alert.addButton(withTitle: "Удалить")
        alert.addButton(withTitle: "Отмена")

        guard alert.runModal() == .alertFirstButtonReturn else { return }
        do {
            try FluidAudioRecognizer.deleteModel()
            statusUI.show(.done("Модель FluidAudio удалена"))
        } catch {
            statusUI.show(.error("Не удалось удалить модель: \(error.localizedDescription)"))
        }
    }

    @objc private func checkAccessibility() {
        let ok = GlobalHotkeyMonitor.ensureAccessibilityPermission(prompt: true)
        let alert = NSAlert()
        alert.messageText = ok ? "Доступ Accessibility предоставлен" : "Нужен доступ Accessibility"
        alert.informativeText =
            ok
            ? "Горячие клавиши и авто-вставка будут работать."
            : "Откройте Системные настройки → Конфиденциальность и безопасность → Универсальный доступ и включите VoiceCapture, затем перезапустите приложение."
        alert.runModal()
    }

    private func showAccessibilityHint() {
        let alert = NSAlert()
        alert.messageText = "Требуется доступ Accessibility"
        alert.informativeText =
            "Для глобальных горячих клавиш и авто-вставки разрешите VoiceCapture в Системные настройки → Конфиденциальность и безопасность → Универсальный доступ, затем перезапустите приложение."
        alert.runModal()
    }

    @objc private func checkUpdates() {
        MainActor.assumeIsolated { Updater.shared.check(userInitiated: true) }
    }

    @objc private func showUpdate() {
        MainActor.assumeIsolated { Updater.shared.showAvailable() }
    }

    @objc private func restart() {
        // Перезапуск: запускаем новый экземпляр того же бинарника и завершаем текущий.
        let bundleURL = Bundle.main.bundleURL
        let task = Process()

        if bundleURL.pathExtension == "app" {
            // Запущены как .app — открываем через `open -n` (новый экземпляр).
            task.executableURL = URL(fileURLWithPath: "/usr/bin/open")
            task.arguments = ["-n", bundleURL.path]
        } else {
            // Запущены как голый бинарник (swift run) — перезапускаем его напрямую.
            task.executableURL = Bundle.main.executableURL
        }

        do {
            try task.run()
        } catch {
            NSLog("[App] Не удалось перезапустить: \(error.localizedDescription)")
        }

        hotkeys.stop()
        NSApp.terminate(nil)
    }

    // MARK: - История

    @objc private func copyHistoryEntry(_ sender: NSMenuItem) {
        let index = sender.tag
        guard index >= 0, index < history.entries.count else { return }
        let text = history.entries[index].text
        clipboard.copy(text)
        statusUI.show(.done(text))
    }

    @objc private func clearHistory() {
        history.clear()
    }

    @objc private func toggleTodoFromMenu() {
        settings.todoEnabled.toggle()
        settings.save()
        if settings.todoEnabled {
            todoWidget.show()
        } else {
            todoWidget.hide()
            statusUI.setTodoMode(false)
        }
        hotkeys.updateSettings(settings)
    }

    // MARK: - Local STT server

    private func applyLocalServerSettings() {
        if settings.localServerEnabled {
            localServer.start(port: UInt16(clamping: settings.localServerPort))
        } else if localServer.state != .stopped {
            localServer.stop()
        }
    }

    private func localServerMenuItem() -> NSMenuItem {
        let title: String
        switch localServer.state {
        case .running(let port): title = "Сервер распознавания: включён (127.0.0.1:\(port))"
        case .starting(let port): title = "Сервер распознавания: запуск (порт \(port))…"
        case .failed(let message): title = "Сервер распознавания: ошибка — \(message)"
        case .stopped: title = "Сервер распознавания: выключен"
        }
        let item = NSMenuItem(
            title: title, action: #selector(toggleLocalServer), keyEquivalent: "")
        item.target = self
        item.state = settings.localServerEnabled ? .on : .off
        item.toolTip =
            "OpenAI-совместимый API для других приложений на этом Mac: POST /v1/audio/transcriptions. Доступен только локально."
        return item
    }

    @objc private func toggleLocalServer() {
        settings.localServerEnabled.toggle()
        settings.save()
        applyLocalServerSettings()
    }

    @objc private func copyServerURL() {
        guard let url = localServer.baseURL else { return }
        clipboard.copy(url)
        statusUI.show(.done("Скопировано: \(url)"))
    }

    /// Whisper for server requests: reuse the dictation instance when it matches, otherwise keep one extra.
    private func serverWhisperRecognizer(file: String, language: String) -> LocalWhisperRecognizer {
        if file == settings.localModel, language == settings.language {
            return makeLocalRecognizer(settings)
        }
        let key = "\(file)|\(language)"
        if let serverWhisper, serverWhisperKey == key { return serverWhisper }
        let r = LocalWhisperRecognizer(
            modelURL: AppSettings.modelsDirectory.appendingPathComponent(file),
            language: language,
            initialPrompt: language == settings.language ? settings.initialPrompt : "")
        serverWhisper = r
        serverWhisperKey = key
        return r
    }

    @objc private func quit() {
        localServer.stop()
        endFluidLiveSession()
        hotkeys.stop()
        NSApp.terminate(nil)
    }
}
