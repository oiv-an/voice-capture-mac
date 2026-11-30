import FluidAudio
import Foundation

struct LocalASRRequest {
    let audio: Data
    let filename: String
    let model: String?
    let language: String?
}

struct LocalASRResult {
    let text: String
    let model: String
    let duration: Double
    let language: String
}

enum LocalASRError: LocalizedError {
    case modelNotFound(String, available: [String])
    case noModels
    case unsupportedAudio(String)
    case busy

    var status: Int {
        switch self {
        case .modelNotFound, .noModels: return 404
        case .unsupportedAudio: return 415
        case .busy: return 503
        }
    }

    var type: String {
        switch self {
        case .modelNotFound, .noModels: return "model_not_found"
        case .unsupportedAudio: return "unsupported_audio"
        case .busy: return "server_busy"
        }
    }

    var errorDescription: String? {
        switch self {
        case .modelNotFound(let id, let available):
            return "model '\(id)' is not installed. Available: \(available.joined(separator: ", "))"
        case .noModels:
            return "no local speech models are installed in VoiceCapture"
        case .unsupportedAudio(let details):
            return "cannot decode audio: \(details)"
        case .busy:
            return "VoiceCapture is busy with dictation, try again later"
        }
    }
}

/// Recognition for the local server. Reuses the app's already loaded recognizers,
/// so the server does not keep a second copy of any model in memory.
final class LocalASREngine: @unchecked Sendable {
    enum Kind {
        case giga(GigaAMRecognizer)
        case fluid(FluidAudioRecognizer)
        case whisper(fileName: String)
    }

    struct ModelInfo {
        let id: String
        let title: String
    }

    private let gigaV3: GigaAMRecognizer
    private let gigaV4: GigaAMRecognizer
    private let parakeet: FluidAudioRecognizer
    private let fluidPro: FluidAudioRecognizer
    /// Main-thread providers from AppDelegate.
    private let settingsProvider: () -> AppSettings
    private let dictationBusy: () -> Bool
    private let whisperProvider: (_ fileName: String, _ language: String) -> LocalWhisperRecognizer
    private let whisperQueue = DispatchQueue(
        label: "voicecapture.server.whisper", qos: .userInitiated)

    init(
        gigaV3: GigaAMRecognizer, gigaV4: GigaAMRecognizer,
        parakeet: FluidAudioRecognizer, fluidPro: FluidAudioRecognizer,
        settingsProvider: @escaping () -> AppSettings,
        dictationBusy: @escaping () -> Bool,
        whisperProvider: @escaping (String, String) -> LocalWhisperRecognizer
    ) {
        self.gigaV3 = gigaV3
        self.gigaV4 = gigaV4
        self.parakeet = parakeet
        self.fluidPro = fluidPro
        self.settingsProvider = settingsProvider
        self.dictationBusy = dictationBusy
        self.whisperProvider = whisperProvider
    }

    func currentSettings() async -> AppSettings {
        await MainActor.run { settingsProvider() }
    }

    // MARK: - Catalog

    static func availableModels() -> [ModelInfo] {
        var models: [ModelInfo] = []
        for store in [GigaAMModelStore.v3, .v4] where store.supported && store.isDownloaded {
            models.append(
                ModelInfo(
                    id: store.isV4 ? "gigaam-v4" : "gigaam-v3",
                    title: "\(store.title) (Russian, punctuation)"))
        }
        #if arch(arm64)
            if FluidAudioRecognizer.isModelDownloaded {
                models.append(ModelInfo(id: "parakeet-v3", title: "Parakeet TDT v3 (25 languages)"))
            }
        #endif
        if FluidSpeechProStore.supported && FluidSpeechProStore.isDownloaded {
            models.append(
                ModelInfo(id: "fluid-speech-pro", title: "Fluid Speech Pro (25 languages)"))
        }
        for file in whisperFiles() {
            models.append(ModelInfo(id: whisperID(file), title: "Whisper \(file) (whisper.cpp)"))
        }
        return models
    }

    private static func whisperFiles() -> [String] {
        let files =
            (try? FileManager.default.contentsOfDirectory(atPath: AppSettings.modelsDirectory.path))
            ?? []
        return files.filter { $0.hasPrefix("ggml-") && $0.hasSuffix(".bin") }.sorted()
    }

    /// ggml-large-v3-turbo.bin → whisper-large-v3-turbo
    static func whisperID(_ file: String) -> String {
        "whisper-" + file.dropFirst("ggml-".count).dropLast(".bin".count)
    }

    static func defaultModelID(settings: AppSettings) -> String? {
        let ids = availableModels().map(\.id)
        let preferred: String
        switch settings.backend {
        case .gigaAM: preferred = "gigaam-v3"
        case .gigaAMv4: preferred = "gigaam-v4"
        case .fluidAudio: preferred = "parakeet-v3"
        case .fluidSpeechPro: preferred = "fluid-speech-pro"
        case .local, .both, .groq: preferred = whisperID(settings.localModel)
        }
        if ids.contains(preferred) { return preferred }
        // Fallback order: Russian-first fast engines, then anything.
        for id in ["gigaam-v3", "gigaam-v4", "fluid-speech-pro", "parakeet-v3"]
        where ids.contains(id) {
            return id
        }
        return ids.first
    }

    private func resolve(_ requested: String?, settings: AppSettings) throws -> String {
        let available = Self.availableModels().map(\.id)
        guard !available.isEmpty else { throw LocalASRError.noModels }
        let raw = (requested ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let defaultID = Self.defaultModelID(settings: settings)!

        if available.contains(raw) { return raw }
        switch raw {
        case "", "default", "auto", "whisper-1", "gpt-4o-transcribe", "gpt-4o-mini-transcribe":
            return defaultID
        case "gigaam", "gigaam-int8", "gigaam-fp32", "gigaam-v3-e2e-rnnt":
            if let id = ["gigaam-v3", "gigaam-v4"].first(where: available.contains) { return id }
        case "parakeet", "parakeet-tdt-v3", "parakeet-tdt-0.6b-v3":
            if available.contains("parakeet-v3") { return "parakeet-v3" }
        case "whisper":
            let preferred = Self.whisperID(settings.localModel)
            if available.contains(preferred) { return preferred }
            if let id = available.first(where: { $0.hasPrefix("whisper-") }) { return id }
        default:
            // "large-v3-turbo" or "ggml-large-v3-turbo.bin" also work.
            let file = raw.hasPrefix("ggml-") ? raw : "ggml-\(raw)"
            let id = Self.whisperID(file.hasSuffix(".bin") ? file : file + ".bin")
            if available.contains(id) { return id }
        }
        throw LocalASRError.modelNotFound(raw, available: available)
    }

    private func kind(for id: String) -> Kind {
        switch id {
        case "gigaam-v3": return .giga(gigaV3)
        case "gigaam-v4": return .giga(gigaV4)
        case "parakeet-v3": return .fluid(parakeet)
        case "fluid-speech-pro": return .fluid(fluidPro)
        default: return .whisper(fileName: "ggml-" + id.dropFirst("whisper-".count) + ".bin")
        }
    }

    // MARK: - Transcription

    func transcribe(_ request: LocalASRRequest) async throws -> LocalASRResult {
        let settings = await currentSettings()
        let id = try resolve(request.model, settings: settings)
        let samples = try Self.decode(request.audio, filename: request.filename)
        let duration = (Double(samples.count) / 16_000 * 1000).rounded() / 1000
        var language = (request.language ?? "").lowercased()
        if language.isEmpty { language = settings.language }
        if id.hasPrefix("gigaam") { language = "ru" }

        // Own dictation has priority: wait until the user finishes (max 3 minutes).
        var waited = 0
        while await MainActor.run(body: { dictationBusy() }) {
            if waited >= 1800 { throw LocalASRError.busy }
            try await Task.sleep(nanoseconds: 100_000_000)
            waited += 1
        }

        // Too short for any model: empty transcript, not an error.
        guard samples.count >= 1_600 else {
            return LocalASRResult(text: "", model: id, duration: duration, language: language)
        }

        let raw: String
        switch kind(for: id) {
        case .giga(let recognizer):
            raw = try await recognizer.transcribe(samples: samples)
        case .fluid(let recognizer):
            raw = try await recognizer.transcribe(samples: samples, russian: language == "ru")
        case .whisper(let fileName):
            let whisperLanguage = language.isEmpty ? "auto" : language
            let recognizer = await MainActor.run { whisperProvider(fileName, whisperLanguage) }
            raw = try await withCheckedThrowingContinuation { continuation in
                whisperQueue.async {
                    continuation.resume(
                        with: Result { try recognizer.transcribe(samples: samples) })
                }
            }
        }
        let text = SpeechTextCleaner.clean(raw).trimmingCharacters(in: .whitespacesAndNewlines)
        return LocalASRResult(text: text, model: id, duration: duration, language: language)
    }

    // MARK: - Audio decoding → 16 kHz mono Float

    static func decode(_ data: Data, filename: String) throws -> [Float] {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("voicecapture-server", isDirectory: true)
        try? FileManager.default.createDirectory(
            at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var ext = (filename as NSString).pathExtension.lowercased()
        if ext.isEmpty || ext.count > 5 || !ext.allSatisfy({ $0.isLetter || $0.isNumber }) {
            ext = "bin"
        }
        let input = dir.appendingPathComponent(UUID().uuidString + "." + ext)
        let converted = dir.appendingPathComponent(UUID().uuidString + ".wav")
        defer {
            try? FileManager.default.removeItem(at: input)
            try? FileManager.default.removeItem(at: converted)
        }
        try data.write(to: input, options: .atomic)

        // 1) Native: wav, mp3, m4a/aac, flac, aiff, caf.
        do {
            return try AudioConverter().resampleAudioFile(input)
        } catch {
            NSLog("[Server] AVFoundation не открыл \(ext): \(error.localizedDescription)")
        }
        // 2) ogg/opus, webm etc. — via ffmpeg if installed.
        guard let ffmpeg = ffmpegPath() else {
            throw LocalASRError.unsupportedAudio(
                "format .\(ext) is not supported by macOS; send wav/mp3/m4a/flac or install ffmpeg (brew install ffmpeg)"
            )
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: ffmpeg)
        process.arguments = [
            "-nostdin", "-hide_banner", "-loglevel", "error", "-y", "-i", input.path,
            "-ac", "1", "-ar", "16000", "-c:a", "pcm_s16le", converted.path,
        ]
        let stderr = Pipe()
        process.standardError = stderr
        process.standardOutput = FileHandle.nullDevice
        try process.run()
        let deadline = Date().addingTimeInterval(300)
        while process.isRunning {
            if Date() > deadline {
                process.terminate()
                throw LocalASRError.unsupportedAudio("ffmpeg timed out")
            }
            Thread.sleep(forTimeInterval: 0.05)
        }
        guard process.terminationStatus == 0 else {
            let message = String(
                decoding: stderr.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            throw LocalASRError.unsupportedAudio(
                "ffmpeg: " + message.trimmingCharacters(in: .whitespacesAndNewlines).prefix(300))
        }
        return try AudioConverter().resampleAudioFile(converted)
    }

    private static func ffmpegPath() -> String? {
        ["/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg", "/usr/bin/ffmpeg"]
            .first { FileManager.default.isExecutableFile(atPath: $0) }
    }
}
