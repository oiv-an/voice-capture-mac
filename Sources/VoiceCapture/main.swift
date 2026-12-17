import AppKit
import FluidAudio
import Foundation

// Fluid Speech Pro: model installation / file transcription without GUI.
if CommandLine.arguments.contains("--fsp-download")
    || CommandLine.arguments.contains("--fsp-file")
{
    let arguments = CommandLine.arguments
    Task {
        do {
            if arguments.contains("--fsp-download") {
                try await FluidSpeechProStore.installer.download { fraction, status in
                    NSLog("[FSP install] %.0f%% %@", fraction * 100, status)
                }
            }
            if let index = arguments.firstIndex(of: "--fsp-file") {
                guard index + 1 < arguments.count else {
                    throw GigaAMError.message("Укажите путь к аудиофайлу после --fsp-file")
                }
                let samples = try AudioConverter().resampleAudioFile(
                    URL(fileURLWithPath: arguments[index + 1]))
                let recognizer = FluidAudioRecognizer(variant: .fluidSpeechPro)
                let loadStart = Date()
                try await recognizer.prepare()
                NSLog("[FSP] загрузка %.2f с", Date().timeIntervalSince(loadStart))
                let start = Date()
                let text = try await recognizer.transcribe(samples: samples)
                print(text)
                NSLog(
                    "[FSP] %.2f с аудио за %.2f с", Double(samples.count) / 16000,
                    Date().timeIntervalSince(start))
            }
            exit(0)
        } catch {
            NSLog("[FSP] %@", String(describing: error))
            exit(1)
        }
    }
    dispatchMain()
}

// Local file transcription / model installation, without microphone, clipboard or GUI lock.
// v3: --gigaam-download / --gigaam-file <audio>; v4: --gigaam4-download / --gigaam4-file <audio>.
let gigaV4CLI =
    CommandLine.arguments.contains("--gigaam4-download")
    || CommandLine.arguments.contains("--gigaam4-file")
if gigaV4CLI || CommandLine.arguments.contains("--gigaam-download")
    || CommandLine.arguments.contains("--gigaam-file")
{
    let arguments = CommandLine.arguments
    let model: GigaAMModelStore = gigaV4CLI ? .v4 : .v3
    let downloadFlag = gigaV4CLI ? "--gigaam4-download" : "--gigaam-download"
    let fileFlag = gigaV4CLI ? "--gigaam4-file" : "--gigaam-file"
    Task {
        do {
            if arguments.contains(downloadFlag) {
                try await GigaAMModelStore.installer.download(model) { _, status in
                    NSLog("[GigaAM install] %@", status)
                }
            }
            if let index = arguments.firstIndex(of: fileFlag) {
                guard index + 1 < arguments.count else {
                    throw GigaAMError.message("Укажите путь к аудиофайлу после \(fileFlag)")
                }
                let samples = try AudioConverter().resampleAudioFile(
                    URL(fileURLWithPath: arguments[index + 1]))
                let recognizer = GigaAMRecognizer(model: model)
                try await recognizer.prepare()
                let start = Date()
                let text = try await recognizer.transcribe(samples: samples)
                print(text)
                NSLog(
                    "[GigaAM] %.2f с аудио за %.2f с", Double(samples.count) / 16000,
                    Date().timeIntervalSince(start))
            }
            exit(0)
        } catch {
            NSLog("[GigaAM] %@", error.localizedDescription)
            exit(1)
        }
    }
    dispatchMain()
}

// Offline voice check: `VoiceCapture --vad-file <audio>` prints the SpeechGate verdict.
if let index = CommandLine.arguments.firstIndex(of: "--vad-file"),
    index + 1 < CommandLine.arguments.count
{
    let path = CommandLine.arguments[index + 1]
    Task {
        do {
            let samples = try AudioConverter().resampleAudioFile(URL(fileURLWithPath: path))
            let verdict = await SpeechGate.shared.check(samples)
            if let verdict {
                print(
                    "hasSpeech=\(verdict.hasSpeech) speech=\(String(format: "%.2f", verdict.speechSeconds))s segments=\(verdict.segments) maxProb=\(String(format: "%.2f", verdict.maxProbability))"
                )
            } else {
                print("VAD failed (fail-open)")
            }
            exit(0)
        } catch {
            print("Error: \(error.localizedDescription)")
            exit(1)
        }
    }
    dispatchMain()
}

// Headless self-update: `VoiceCapture --update-now` checks GitHub and installs a newer release.
if CommandLine.arguments.contains("--update-now") {
    Task { @MainActor in
        do {
            let release = try await Updater.fetchLatest()
            guard Updater.isNewer(release.version, than: Updater.currentVersion) else {
                print("Up to date: \(Updater.currentVersion)")
                exit(0)
            }
            print("Updating \(Updater.currentVersion) → \(release.version)")
            try await Updater.shared.install(release) { print($0) }
        } catch {
            print("Update failed: \(error.localizedDescription)")
            exit(1)
        }
    }
    dispatchMain()
}

let app = NSApplication.shared
// Меню-бар приложение без иконки в Dock (как accessory).
app.setActivationPolicy(.accessory)

// Защита от запуска второго экземпляра через файловый замок (flock).
// Работает при ЛЮБОМ способе запуска (.app, прямой бинарь, swift run),
// в отличие от проверки по bundleIdentifier.
// Два процесса конкурировали бы за хоткей и слали бы Cmd+V дважды.
let lockPath = NSTemporaryDirectory() + "voicecapture.lock"
let lockFD = open(lockPath, O_CREAT | O_RDWR, 0o644)
if lockFD == -1 || flock(lockFD, LOCK_EX | LOCK_NB) != 0 {
    NSLog("[App] VoiceCapture уже запущен (lock занят) — выходим.")
    exit(0)
}
// lockFD держим открытым весь жизненный цикл процесса — замок снимется при выходе.

let delegate = AppDelegate()
app.delegate = delegate
app.run()
