# AI_INSTRUCTIONS — VoiceCapture 3.4.0 (macOS / Swift)

> **ПРОЧИТАЙ ЭТОТ ФАЙЛ ПЕРВЫМ.** Это стартовая инструкция для AI-ассистента по проекту.
> Язык общения: **русский**. Тон: инженер-инженеру, без воды.

---

## 1. Что это за проект

**VoiceCapture 3.4.0** — нативное macOS-приложение на **Swift + AppKit**.
Распознаёт речь и вставляет текст в активное приложение (hold-to-talk). В backend
FluidAudio показывает промежуточный текст прямо во время записи. Live-оверлей использует
многострочный `NSTextView` и растёт на полную высоту транскрипта без программного лимита.
Если вместе с хоткеем зажат **⌥**, результат переводится локальным Apple Translation
(требует macOS 15+).

- Это **полностью отдельный проект**, переписанный с нуля на Swift.
- Старый проект — Python/PyQt6 (Windows) — лежит в соседней папке `../voice2.0`. **Его не трогаем.** Это был источник бизнес-логики.
- Владелец: Ivan Olyansky (Solo Founder). Приоритет: **скорость и работающий результат**, не академический код.

### Принцип работы (hold-to-talk)
1. Пользователь зажимает выбранную комбинацию модификаторов (по умолчанию **⌘ + ⌃ / Cmd+Ctrl**).
2. Идёт запись с микрофона.
3. Опционально: если дополнительно удерживается **⌥**, в оверлее вместо красного индикатора
   горит бейдж целевого языка — результат будет переведён.
4. Отпустил клавиши → аудио распознаётся → (при ⌥ переводится) → текст копируется в буфер →
   авто-вставка Cmd+V.

---

## 2. Ключевые решения (КОНТЕКСТ — почему так)

| Решение                                                     | Причина                                                                                      |
| ----------------------------------------------------------- | -------------------------------------------------------------------------------------------- |
| **Swift + AppKit**, не Python                               | Нативность, надёжные хоткеи, лёгкий .app                                                     |
| **SwiftPM**, не Xcode-проект                                | Собирается из CLI (`swift build`), Xcode не обязателен для повседневной разработки           |
| **whisper.cpp локально**                                    | Офлайн, приватно, бесплатно. Сохранён как отдельный backend и fallback                       |
| **FluidAudio / Parakeet v3** как опция                      | Локальный Core ML/ANE, русский + live-текст во время записи (Apple Silicon, macOS 14+)       |
| **Groq** как опция                                          | Облачное распознавание, если нужно                                                           |
| **Корректор/постобработка УБРАНЫ**                          | По требованию владельца — не нужен LLM-корректор                                             |
| **whisper.cpp собран на CPU+Accelerate**                    | Metal Toolchain не ставился. CPU быстр для коротких диктовок. Metal — будущее улучшение      |
| **Хоткеи через CGEventTap**                                 | Нативно, надёжно, требует только Accessibility (не root)                                     |
| Backend распознавания: **Local + FluidAudio + Groq + both** | OpenAI/OpenRouter из старого проекта НЕ переносим                                            |
| **Перевод только через Apple Translation**                  | Локально, бесплатно, без API-ключей. GGUF-модели (TranslateGemma, Qwen) отклонены владельцем |
| **Мост Translation через скрытый `NSHostingView`**          | Публичный API отдаёт `TranslationSession` ТОЛЬКО из SwiftUI `translationTask`                |

---

## 3. Структура проекта

```
VoiceCapture/
├── AI_INSTRUCTIONS.md          # ← ЭТОТ ФАЙЛ
├── README.md                   # инструкция пользователя
├── Package.swift               # SwiftPM манифест
├── Package.resolved            # зафиксированные версии зависимостей (FluidAudio 0.15.5)
├── search.js                   # web-search runner для AI. ЛОКАЛЬНЫЙ, в .gitignore:
│                               # содержит рабочий API-ключ, в репозиторий не коммитить
├── build_whisper.sh            # сборка whisper.cpp → libwhisper_combined.a
├── build_app.sh                # swift build release + упаковка .app
├── download_model.sh           # скачивание ggml-моделей
├── Vendor/
│   ├── whisper.cpp/            # склонированный репозиторий (git, depth 1)
│   └── install/                # результат build_whisper.sh (lib + include)
├── Sources/
│   ├── CWhisper/               # C-обёртка над whisper.cpp
│   │   ├── include/            # заголовки whisper/ggml + CWhisper.h + module.modulemap НЕ нужен (target header)
│   │   └── shim.c
│   └── VoiceCapture/           # основной Swift-код
│       ├── main.swift              # точка входа (NSApplication.accessory)
│       ├── AppDelegate.swift       # КООРДИНАТОР: menubar, хоткеи, цикл записи
│       ├── Settings.swift          # модель настроек (Codable JSON)
│       ├── GlobalHotkeyMonitor.swift  # CGEventTap, hold-to-talk
│       ├── AudioRecorder.swift     # AVAudioEngine, 16kHz mono, WAV
│       ├── Recognizer.swift        # протокол Recognizer + ошибки
│       ├── LocalWhisperRecognizer.swift  # whisper.cpp
│       ├── FluidAudioRecognizer.swift    # Parakeet TDT v3 / Core ML / live snapshot ASR
│       ├── GroqRecognizer.swift    # Groq API
│       ├── AppleTranslationService.swift  # мост к Apple Translation (SwiftUI translationTask)
│       ├── ClipboardManager.swift  # NSPasteboard + Cmd+V
│       ├── StatusController.swift  # плавающий индикатор статуса
│       └── SettingsWindowController.swift  # окно настроек (AppKit)
└── dist/VoiceCapture.app       # собранное приложение
```

---

## 4. Как собирать и запускать

```bash
# Активный тулчейн (один раз; требует пароль админа)
sudo xcode-select -s /Applications/Xcode.app/Contents/Developer

# 1) Собрать whisper.cpp (один раз или после обновления Vendor)
./build_whisper.sh

# 2a) Запуск из исходников (быстро, для разработки)
swift run

# 2b) Сборка .app
./build_app.sh
open dist/VoiceCapture.app
```

> ВАЖНО про инструменты сборки whisper.cpp:
> - cmake/Homebrew **НЕ нужны**. `build_whisper.sh` компилирует исходники ggml+whisper напрямую через `clang++` с фреймворком Accelerate.
> - Версионные макросы (`GGML_VERSION`, `WHISPER_VERSION`, `GGML_COMMIT`) задаются через `-D` в скрипте (обычно их генерит cmake).
> - Если линковка падает на `dl_*`, `__cxa_*`, `ggml_backend_*` — проверь список исходников в `build_whisper.sh` (нужны `ggml-backend-meta.cpp`, `ggml-backend-dl.cpp`) и флаг `-lc++` в `Package.swift`.

---

## 4.1. Локальный сервер распознавания (3.10.0)

- `LocalASRServer.swift`: `NWListener`, привязка строго к `127.0.0.1` (`requiredLocalEndpoint` + `acceptLocalOnly`), проверка loopback-адреса клиента, `Host`/`Origin` только localhost (защита от DNS-rebinding и сторонних сайтов). **Токена нет — решение Ивана: доступ только с этого Mac.** Минимальный HTTP/1.1 (один запрос на соединение, `Connection: close`), multipart-парсер, лимит 200 MB, очередь FIFO `AsyncSerialGate` (1 в работе, до 8 в очереди, дальше 503).
- `LocalASREngine.swift`: каталог установленных моделей (`gigaam-v3`, `gigaam-v4`, `parakeet-v3`, `fluid-speech-pro`, `whisper-<file>`), алиасы (`default`/`whisper-1` → движок из настроек, `gigaam-int8`/`gigaam-fp32` → GigaAM). Использует ТЕ ЖЕ экземпляры распознавателей, что и `AppDelegate`. Пока идёт своя диктовка (`recorder.isRecording || isProcessing`), запросы ждут до 3 минут. Декодирование: FluidAudio `AudioConverter`, для ogg/webm — `ffmpeg`, если он установлен.
- API: `GET /health`, `GET /v1/models`, `POST /v1/audio/transcriptions` (`file`, `model`, `language`, `response_format` json|text|verbose_json; raw-тело + query тоже работает).
- Настройки: `localServerEnabled` (по умолчанию false), `localServerPort` (8791). Переключатель в меню и в окне настроек.
- Важно: `HTTPConnection` держит себя через замыкания `NWConnection`. С `[weak self]` объект освобождался, и ответы были пустыми; цикл ссылок разрывается в `close()`.

## 5. Модели распознавания

### GigaAM v3 / v4 (backends `gigaAM`, `gigaAMv4` с 3.9.0)

- Один `GigaAMRecognizer(model:)` и `GigaAMModelStore` (struct, конфиги `.v3` / `.v4`: репозиторий, ревизия, имена I/O, ширина фич). Нарезка длинных записей (VAD/энергия, контекст ±0.5 с) общая.
- v3: `smkrv/gigaam-v3-e2e-rnnt-coreml`, macOS 15+, encoder [1,64,2999] → [1,768,750], падинг фич log(1e-9), `tokens.json` — массив.
- v4: `vadimsuhanov/gigaam-v4-rnnt-coreml` ревизия `b15b72b9…`, macOS 26+, Float32 ~960 MB, encoder `features`[1,64,3000]+`feature_length` → `encoded`[1,750,768]+`encoded_length`; predictor `token/state_h/state_c` → `prediction`[1,320,1]/`next_h`/`next_c`; joiner `encoded_frame`[1,768,1]+`prediction` → `logits`[1025]; падинг фич нулями; `e2e_tokenizer.json` — `{pieces:[…]}`. Головы `raw_*` не используются. Папка `Models/gigaam-v4-e2e-rnnt`.
- CLI: `--gigaam-download|--gigaam-file <audio>` (v3), `--gigaam4-download|--gigaam4-file <audio>` (v4).

### Fluid Speech Pro (3.7.0, backend `fluidSpeechPro`)

- FluidVoice Labs, дообученный Parakeet TDT v3, CC BY 4.0. Core ML: `FluidVoice-Labs/fluid-speech-pro-coreml`, ревизия закреплена в `FluidSpeechProStore.swift`. macOS 15+.
- Хранится в `~/Library/Application Support/VoiceCapture/Models/fluid-speech-pro`, скачивается своим installer'ом (staging + проверка загрузки MLModel), не через ModelHub.
- Официальный путь (`.fluidParakeetPro` в форке altic-dev/FluidAudio) **отклонён** — зависимость не меняем. Модели грузим вручную в `AsrModels(... version: .v3)`; joint без top_k, поэтому `language:` в `transcribe` НЕ передавать.
- Тот же live/final пайплайн, что и `.fluidAudio` (`FluidAudioRecognizer(variant: .fluidSpeechPro)`). CLI: `--fsp-download`, `--fsp-file <audio>`.

### FluidAudio / Parakeet TDT v3

- Скачивается из окна настроек, размер около 500 MB.
- Хранится в `~/Library/Application Support/FluidAudio/Models/`.
- Поддерживает 25 европейских языков, включая русский; язык определяется автоматически.
- Live-preview: таймер 0.35с, первый проход после накопления 0.5с аудио, новый проход после каждых 0.25с новых samples.
- Каждый preview декодирует полный snapshot с новым `TdtDecoderState`, чтобы состояние не дублировало текст.
- Live-текст выводится через отдельный многострочный `NSTextView`; окно растёт на полную высоту текста без программного ограничения.
- При отпускании выполняется отдельный финальный pass по полной записи.

### whisper.cpp

Скачивается скриптом в `~/Library/Application Support/VoiceCapture/Models/`:

```bash
./download_model.sh tiny|base|small|medium|large-v3|large-v3-turbo
```

- Дефолт — **large-v3-turbo** (`ggml-large-v3-turbo.bin`, ~1.6 ГБ): быстрая и точная, лучший баланс.
- Максимум точности — **large-v3** (~3.1 ГБ), полегче — medium/small.
- Активная модель выбирается в Настройках (поле «Локальная модель»).

---

## 6. Разрешения macOS (обязательны)

1. **Микрофон** — `NSMicrophoneUsageDescription` в Info.plist, запрос автоматический.
2. **Accessibility (Универсальный доступ)** — для CGEventTap (хоткеи) и Cmd+V (вставка).
   Системные настройки → Конфиденциальность и безопасность → Универсальный доступ → включить VoiceCapture → **перезапустить app**.

При смене бинарника (пересборке) разрешение Accessibility может «слетать» — TCC привязывается к подписи. Используется ad-hoc codesign в `build_app.sh`.

---

## 7. Хранение настроек

`~/Library/Application Support/VoiceCapture/settings.json` (Codable `AppSettings`):
- `backend`: `local` | `fluidAudio` | `groq` | `both` (дефолт — **`both`**)
- `localModel`: имя файла модели (дефолт — **`ggml-large-v3-turbo.bin`**)
- `language`: `ru` | `en` | `auto`
- `groqApiKey`, `groqModel`
- `autoPaste`: bool
- `microphoneUID`: String — CoreAudio device UID выбранного микрофона. Пусто = системный по умолчанию. Выбирается в Настройках («Микрофон»). `AudioRecorder` пересоздаёт `AVAudioEngine` на каждый `start()` и биндит вход через `kAudioOutputUnitProperty_CurrentDevice`.
- `localStartDelay`: Double (сек) — задержка перед запуском локального whisper в режиме `both` (дефолт 2.0, настраивается в UI, кламп 0…10). Декодирование настроек устойчиво к отсутствующим ключам (кастомный `init(from:)` с `decodeIfPresent ?? default`) — добавление новых полей не сбрасывает settings.json.
- Режим `both` — «совместный». Стратегия: сразу шлём Groq; если за `localStartDelay` Groq не дал результат — параллельно запускаем локальный whisper. Побеждает первый успешный непустой результат. Если Groq провалился раньше таймера — Local подключается немедленно. Работает только если задан Groq-ключ И скачана локальная модель (`parallelRaceApplicable`). Реализация — `AppDelegate.runParallel(...)`.
- `fluidAudio` использует отдельный async-пайплайн и не реализует синхронный протокол `Recognizer`. Язык определяется Parakeet автоматически; `initialPrompt` не применяется. С 3.7.2 `language == "ru"` включает постобработку `RussianLatinFixer` (русские слова, выданные латиницей, → кириллица; английские слова сохраняются, проверка по словарям macOS en/ru). Штраф латинице в весах модели **отклонён Иваном** — английский должен оставаться английским.
- `hotkeyRequiresCommand/Control/Option/Shift`: какие модификаторы держать. В UI строка «Хоткей записи» показывает текущую комбинацию; «Изменить» включает глобальный polling модификаторов, «По умолчанию» возвращает ⌘⌃. На время захвата основной `GlobalHotkeyMonitor` останавливается, чтобы переназначение не запускало запись. **`hotkeyRequiresOption` принудительно сбрасывается в `false`** при загрузке — ⌥ зарезервирован под перевод.
- `translationTarget`: целевой язык перевода (`TranslationTargetLanguage`, дефолт `en`). 12 языков: `en, de, es, fr, it, pt, pl, uk, tr, zh, ja, ko`. UI — popup «Перевод (⌥)».

---

## 7.1. Apple Translation — как это работает (важный контекст)

`AppleTranslationService.swift`. Ключевые ограничения API, выясненные экспериментально:

- `TranslationSession` доступен **только с macOS 15.0** и получить его можно **исключительно**
  через SwiftUI `View.translationTask(_ configuration:action:)`. Прямого конструктора нет.
- Поэтому сервис держит скрытый `NSHostingView` в крошечном (1×1) прозрачном окне за границей
  экрана. **Окно обязано быть в view hierarchy** (`orderFrontRegardless()`), иначе
  `translationTask` не запускается вообще.
- Повторный перевод на тот же язык требует `configuration.invalidate()` — иначе новая сессия
  не выдаётся.
- Перед запуском проверяем `LanguageAvailability().status(from:to:)`:
  - `.unsupported` → сразу понятная ошибка, сессию не создаём;
  - `.supported` → **пакет не скачан**, нужен видимый системный диалог загрузки;
  - `.installed` → тихий быстрый перевод.
- **Загрузка языкового пакета:** для accessory-приложения системный диалог не покажется, если
  окно-хост невидимо и за пределами экрана. Поэтому при `.supported` окно временно
  перемещается в центр экрана, становится видимым (плашка «Подготовка языка перевода»,
  `.floating`), и вызывается `NSApp.activate(ignoringOtherApps: true)`. После завершения
  перевода окно возвращается за границу экрана и снова становится прозрачным.
- `@MainActor` навешен **только** на мост (`hostWindow`, `installTranslationHost`,
  `AppleTranslationBridgeModel`), а НЕ на весь `AppDelegate` — иначе появляется ~8 warnings
  в фоновом коде распознавания.
- Проверка вне .app-бандла (одиночный `swiftc`-бинарник) **не работает**: `prepareTranslation()`
  и `translate()` просто висят. Тестировать только внутри `dist/VoiceCapture.app`.
- Детектор ⌥ живёт в `GlobalHotkeyMonitor` (`onTranslationModifierChanged`). Состояние
  фиксируется на момент отпускания (`translationModifierActive`), поэтому все три клавиши
  можно отпустить одновременно.
- Ошибка перевода не теряет данные: исходный русский текст уходит в буфер и историю.

---

## 8. ТЕКУЩИЕ ЗАДАЧИ / TODO (на момент написания)

### Сделано в 3.5.0 (список дел)
- [x] **Хоткей + ⇧ Shift** → результат не вставляется, а добавляется задачей в `todos.json` (`TodoStore.swift`). В оверлее во время записи — зелёный бейдж «📝». ⇧ исключён из назначаемых модификаторов основного хоткея (UI + принудительно при загрузке настроек).
- [x] **Плавающая шайба** `TodoWidgetController.swift` (+`TodoWidgetController+List.swift`): `NSPanel` `.nonactivatingPanel`, `.floating`, на всех Spaces; шайба 40px с числом задач, перетаскивается, позиция в `UserDefaults` (`TodoWidgetOrigin`). Hover → панель 360px, якорь — правый верхний угол шайбы.
- [x] Галочка → задача зачёркнута, **через 5 с удаляется**; снятие галочки в эти 5 с — отмена. Клик по тексту — редактирование, Enter сохраняет, Esc отменяет, пустой текст = удаление.
- [x] Сборка: CommandLineTools не находит SwiftUIMacros → собирать с `DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer ./build_app.sh`.

### Сделано в 3.4.0 (перевод)
- [x] **Apple Translation при удержании ⌥** вместе с основным хоткеем — перевод финального транскрипта.
- [x] Мост `AppleTranslationService`: скрытый `NSHostingView` + SwiftUI `translationTask` (единственный публичный путь к `TranslationSession`).
- [x] Языковой бейдж в оверлее вместо красного индикатора: зажал ⌥ — появился, отпустил — исчез. Новый state `.translating(String)` в `StatusController`.
- [x] Настройка «Перевод (⌥)» — 12 языков, поле `translationTarget` в settings.json.
- [x] ⌥ исключён из назначаемых модификаторов основного хоткея (и в UI-захвате, и при загрузке настроек).
- [x] **Первая загрузка языкового пакета:** при `status == .supported` окно-хост выводится в центр экрана с плашкой «Подготовка языка перевода» + `NSApp.activate`, иначе системный диалог не показывается accessory-приложению.
- [x] Деградация: macOS < 15 → понятная ошибка; неподдерживаемая пара → ошибка до создания сессии; в обоих случаях русский текст остаётся в буфере и истории.
- [x] Другие движки перевода (TranslateGemma 2B GGUF, Qwen 2.5) рассмотрены и **отклонены владельцем** — только Apple.

### Сделано после 3.3.1
- [x] **Переназначение hold-to-talk хоткея в UI** — комбинация из ⌘/⌃/⌥/⇧.
- [x] Текущий хоткей отображается в настройках и динамически в menu bar.
- [x] Кнопки «Изменить»/«Отмена» и «По умолчанию» (возврат ⌘⌃), Esc отменяет захват.
- [x] Захват через глобальный polling `CGEventSource.flagsState`, а не локальный `NSEvent.flagsChanged` (ненадёжен для accessory/menu-bar app).
- [x] Хоткей применяется сразу после сохранения без перезапуска приложения.

### Сделано в 3.3.1 (критический фикс записи)
- [x] **`AudioRecorder` переписан с `AVAudioEngine` на `AVCaptureSession`.** Причина: `inputNode` жёстко привязан к системному устройству по умолчанию. Смена устройства (`auAudioUnit.setDeviceID` ИЛИ `AudioUnitSetProperty` с `kAudioOutputUnitProperty_CurrentDevice`) роняет граф с **-10868** (`AUGraphParser::InitializeActiveNodesInInputChain`). Проверено 5 стратегий обхода (reset, порядок вызовов, setFormat на шине) — все падают.
- [x] Вторая часть бага: когда системный вход — Bluetooth-гарнитура, macOS подставляет агрегат `CADefaultDeviceAggregate-*`, и tap **не получает ни одного буфера** (запись «шла», но сэмплов 0). Агрегаты теперь отфильтрованы из списка и из фолбэка.
- [x] `AVCaptureAudioDataOutput.audioSettings` сам ресемплит в 16 kHz mono Float32 → `AVAudioConverter` удалён.
- [x] Лимит авто-усиления поднят 20x → **60x**: встроенный микрофон MacBook через AVCaptureSession отдаёт сырой peak ~0.003, при 20x запись не проходила фильтр тишины.
- [x] Порог фильтра тишины в `AppDelegate` снижен 0.003 → **0.0015**.
- [x] Диагностика в логах: счётчик буферов + явные предупреждения «нет буферов» / «буферы есть, но тишина».

### Сделано в 3.3.0
- [x] **Выбор микрофона в UI** — popup «Микрофон» в настройках, список через CoreAudio (`AudioRecorder.availableInputDevices()`).
- [x] Первый пункт списка — системный микрофон по умолчанию (его имя показано в скобках).
- [x] Устройство сохраняется по UID (`microphoneUID`), применяется без перезапуска приложения.
- [x] `AVAudioEngine` пересоздаётся на каждый `start()` — иначе смена устройства нестабильна (кэш формата входа).
- [x] Фолбэк на системный микрофон, если сохранённое устройство исчезло.
- [x] Версия приложения и release bundle обновлены до 3.3.0.

### Сделано в 3.2.1
- [x] Live-оверлей переведён с однострочного `NSTextField` на многострочный `NSTextView`.
- [x] Текст переносится по словам; плашка растёт на полную высоту транскрипта без программного лимита.
- [x] Компактные статусы остаются размером 320×64.
- [x] Версия приложения и release bundle обновлены до 3.2.1.

### Сделано в 3.2
- [x] **FluidAudio / Parakeet TDT v3** — отдельный backend в UI, модель ~500 MB скачивается из настроек.
- [x] **Live-текст во время записи** — независимые проходы по полному snapshot; оверлей обновляется, при отпускании выполняется final pass и вставка.
- [x] Скачивание, прогресс Core ML-оптимизации, повторная загрузка, папка и удаление FluidAudio-модели.
- [x] FluidAudio SDK зафиксирован на `0.15.5` (Apache 2.0), модель — CC BY 4.0. Код GPLv3 FluidVoice не копировался.
- [x] Минимальная система поднята до macOS 14; готовый релиз и FluidAudio рассчитаны на Apple Silicon.
- [x] Версия приложения и release bundle обновлены до 3.2.0.

### Сделано в 3.1
- [x] **Совместный режим (`both`)** — Groq + Local «гонкой», дефолтный backend. См. `AppDelegate.runParallel(...)`.
- [x] **Настраиваемая задержка** запуска Local в режиме `both` (`localStartDelay`, дефолт 2.0, UI-поле).
- [x] **История распознаваний** (последние 10) + **счётчики** распознаваний/слов в меню-баре. См. `RecognitionHistory.swift`.
- [x] **Перезапуск из меню** (`⌘R`) — корректный рестарт процесса.
- [x] **Стабильная авто-вставка** (в т.ч. браузеры) + защита от второго экземпляра (flock).
- [x] Дефолтная модель — **large-v3-turbo** (`ggml-large-v3-turbo.bin`, ~1.6 ГБ), `Settings.swift`.
- [x] **Выбор модели в UI** + скачивание прямо из настроек (список каталога, кнопка «Скачать», прогресс-бар). См. `SettingsWindowController.swift` + `WhisperModelInfo` в `Settings.swift`.

### Backlog
- [ ] Возможно добавить **Metal-ускорение** whisper (требует установки Metal Toolchain: `xcodebuild -downloadComponent MetalToolchain`, затем пересобрать `build_whisper.sh` с `ggml-metal` и `use_gpu = true` в `LocalWhisperRecognizer`).
- [ ] Иконка приложения (сейчас системный символ `mic.fill`).
- [ ] Индикатор прогресса распознавания для длинных записей.

---

## 9. Правила работы (для AI)

- **Маленькие задачи/фиксы** → выдавай только код, без вступлений.
- **Сложные задачи/новые фичи** → сначала 2-3 варианта, дождись выбора, потом код.
- **Терминал** → по одной команде за раз, жди вывод.
- Не плоди over-engineering. Хардкод и «грязные» решения ОК, если работают.
- Тесты не пишем.
- Всё общение — на русском.

### Автообновление (3.8.0, `Updater.swift`)

- Приложение раз в сутки читает `https://api.github.com/repos/oiv-an/voice-capture-mac/releases/latest`, сравнивает `tag_name` (`v<semver>`) с `CFBundleShortVersionString` и берёт asset `*-macOS-arm64.zip`. Описание релиза (body) показывается в окне «Что нового».
- Установка: скачать → `ditto -x -k` → проверить bundle id `com.ivol.voicecapture` и версию → отсоединённый `swap.sh` ждёт выхода процесса, меняет .app на месте (откат при ошибке), снимает quarantine, `open`.
- **Поэтому для каждого релиза обязательно:** тег `vX.Y.Z` = VERSION в build_app.sh, ZIP с именем `VoiceCapture-X.Y.Z-macOS-arm64.zip`, внутри `VoiceCapture.app` (ditto `--keepParent`), release notes в body — их видят пользователи. Release должен быть Latest, не draft/prerelease.
- CLI-проверка без UI: `VoiceCapture.app/Contents/MacOS/VoiceCapture --update-now`.
- Платная версия ($5, лицензия) отложена Иваном — пока обновления получают все.

### Обязательный полный релиз после изменений (решение Ивана, 2026-09-25)

**Любое завершённое изменение приложения — исправление, дополнение или новая функция — по умолчанию доводить до полного выпуска новой версии в GitHub.** Не ждать отдельной просьбы «раскатить», не считать один коммит/push завершённой публикацией. Исключение — явная просьба Ивана не публиковать или отложить релиз. Один законченный набор изменений = один релиз, не отдельная версия на каждую промежуточную правку.

Обязательный порядок:

1. Проверить текущую версию, теги и опубликованные релизы. Выбрать следующий свободный номер: patch для исправлений, minor для новых функций. Старые теги и архивы не перезаписывать.
2. Обновить VERSION в build_app.sh, README.md (версия, изменения, ссылка скачивания) и создать RELEASE_NOTES_<версия>.md. Описывать реальные изменения и известные ограничения.
3. Собрать приложение командой `DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer ./build_app.sh`. Проверить версию в Info.plist, архитектуру бинарника, подпись и успешный запуск. Проверку сборки не выдавать за проверку диктовки пользователем.
4. Упаковать dist/VoiceCapture.app в dist/VoiceCapture-<версия>-macOS-arm64.zip через ditto с сохранением структуры bundle. Проверить ZIP и вычислить SHA256. Модели, настройки и секреты в архив не добавлять.
5. Проверить git diff --check и состав изменений. Закоммитить относящиеся к задаче файлы, отправить ветку и новый аннотированный тег v<версия> в origin. Посторонние изменения не включать.
6. Создать полноценный GitHub Release через gh: опубликованный, не draft, не prerelease (если Иван не просил обратного), пометить Latest. Загрузить ZIP приложения и использовать release notes как описание. Одних автоматически генерируемых архивов исходников недостаточно.
7. Проверить через GitHub API: правильный тег, статус Latest, наличие загруженного ZIP, размер и совпадение SHA256 с локальным архивом. При ошибке честно указать блокер и незавершённый этап, не объявлять релиз готовым.
8. В итоговом ответе дать номер версии, ссылку на релиз и прямую ссылку скачивания приложения. Обновить CURRENT_TASK.md фактическими результатами.

Изменение только служебных AI-инструкций/локальной памяти без изменения приложения не требует нового бинарного релиза; отслеживаемые инструкции коммитить и отправлять в GitHub. Это исключение не относится к исправлениям кода или новым возможностям приложения.
