import CoreML
import Foundation

enum GigaAMError: LocalizedError {
    case message(String)
    var errorDescription: String? {
        if case .message(let text) = self { return text }
        return nil
    }
}

/// Pinned public MIT Core ML ports of GigaAM (v3 and v4). Installation is staged so failed
/// downloads never replace a working model.
struct GigaAMModelStore: Sendable {
    let title: String
    let repo: String
    let revision: String
    let folder: String
    /// Encoder, decoder (predictor) step, joint step.
    let names: [String]
    let tokensFile: String
    let extraFiles: [String]
    let minimumMacOS: Int
    let approxSize: String
    /// Encoder feature columns (v3: 2999, v4: 3000).
    let featureFrames: Int
    /// v4 layout: encoded [1,750,768], zero feature padding, different I/O names.
    let isV4: Bool

    static let v3 = GigaAMModelStore(
        title: "GigaAM v3 E2E RNNT",
        repo: "smkrv/gigaam-v3-e2e-rnnt-coreml",
        revision: "846833ef075fde2a8e50521d093ddb9ed7b7fd45",
        folder: "gigaam-v3-e2e-rnnt",
        names: ["GigaAMv3Encoder", "GigaAMv3DecoderStep", "GigaAMv3JointStep"],
        tokensFile: "tokens.json",
        extraFiles: ["LICENSE", "model_info.json"],
        minimumMacOS: 15,
        approxSize: "~425 MB",
        featureFrames: 2999,
        isV4: false)

    static let v4 = GigaAMModelStore(
        title: "GigaAM v4 E2E RNNT",
        repo: "vadimsuhanov/gigaam-v4-rnnt-coreml",
        revision: "b15b72b9f6a0d5a742fb4fafd50a2e5359aff2ee",
        folder: "gigaam-v4-e2e-rnnt",
        names: ["encoder", "e2e_predictor", "e2e_joiner"],
        tokensFile: "e2e_tokenizer.json",
        extraFiles: ["LICENSE", "model-config.json"],
        minimumMacOS: 26,
        approxSize: "~960 MB",
        featureFrames: 3000,
        isV4: true)

    // Core ML I/O names.
    var encoderInputs: (features: String, length: String) {
        isV4 ? ("features", "feature_length") : ("features", "length")
    }
    var encoderOutputs: (encoded: String, length: String) {
        isV4 ? ("encoded", "encoded_length") : ("encoded", "encoded_len")
    }
    var decoderInputs: (token: String, h: String, c: String) {
        isV4 ? ("token", "state_h", "state_c") : ("token", "h_in", "c_in")
    }
    var decoderOutputs: (out: String, h: String, c: String) {
        isV4 ? ("prediction", "next_h", "next_c") : ("dec_out", "h_out", "c_out")
    }
    var jointInputs: (encoder: String, decoder: String) {
        isV4 ? ("encoded_frame", "prediction") : ("enc_t", "dec_t")
    }

    static func model(for backend: RecognitionBackend) -> GigaAMModelStore {
        backend == .gigaAMv4 ? .v4 : .v3
    }

    var directory: URL { AppSettings.modelsDirectory.appendingPathComponent(folder) }

    var supported: Bool {
        #if arch(arm64)
            if minimumMacOS >= 26 {
                if #available(macOS 26, *) { return true }
                return false
            }
            if #available(macOS 15, *) { return true }
        #endif
        return false
    }

    var unsupportedMessage: String {
        "\(title) требует Apple Silicon и macOS \(minimumMacOS)+"
    }

    var isDownloaded: Bool {
        let marker = try? String(
            contentsOf: directory.appendingPathComponent("revision.txt"), encoding: .utf8)
        return marker == revision
            && names.allSatisfy {
                FileManager.default.fileExists(
                    atPath: directory.appendingPathComponent($0 + ".mlmodelc").path)
            }
            && FileManager.default.fileExists(
                atPath: directory.appendingPathComponent(tokensFile).path)
    }

    /// v3: plain JSON array; v4: {"type": "sentencepiece", "blank_id": 1024, "pieces": [...]}.
    func loadPieces(from folder: URL? = nil) throws -> [String] {
        let data = try Data(contentsOf: (folder ?? directory).appendingPathComponent(tokensFile))
        let json = try JSONSerialization.jsonObject(with: data)
        let pieces = (json as? [String]) ?? ((json as? [String: Any])?["pieces"] as? [String])
        guard let pieces, pieces.count == 1024 else {
            throw GigaAMError.message("Некорректный словарь \(title)")
        }
        return pieces
    }

    static let installer = Installer()

    actor Installer {
        private var running = false
        func download(
            _ model: GigaAMModelStore, progress: @escaping @Sendable (Double, String) -> Void
        ) async throws {
            guard model.supported else { throw GigaAMError.message(model.unsupportedMessage) }
            guard !running else { throw GigaAMError.message("GigaAM уже скачивается") }
            running = true
            defer { running = false }
            let fm = FileManager.default
            let directory = model.directory
            let stage = directory.deletingLastPathComponent().appendingPathComponent(
                "gigaam-install-" + UUID().uuidString)
            try fm.createDirectory(at: stage, withIntermediateDirectories: true)
            defer { try? fm.removeItem(at: stage) }
            let files =
                model.names.flatMap { name in
                    [
                        "\(name).mlpackage/Manifest.json",
                        "\(name).mlpackage/Data/com.apple.CoreML/model.mlmodel",
                        "\(name).mlpackage/Data/com.apple.CoreML/weights/weight.bin",
                    ]
                } + [model.tokensFile] + model.extraFiles
            let configuration = URLSessionConfiguration.default
            configuration.timeoutIntervalForRequest = 120
            configuration.timeoutIntervalForResource = 3600
            let session = URLSession(configuration: configuration)
            defer { session.invalidateAndCancel() }
            let steps = Double(files.count + model.names.count)
            for (index, file) in files.enumerated() {
                try Task.checkCancellation()
                progress(Double(index) / steps, "\(model.title): файл \(index + 1)/\(files.count)…")
                let url = URL(
                    string: "https://huggingface.co/\(model.repo)/resolve/\(model.revision)/\(file)"
                )!
                let (temporary, response) = try await session.download(from: url)
                guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                    throw GigaAMError.message("Не удалось скачать \(file)")
                }
                let destination = stage.appendingPathComponent(file)
                try fm.createDirectory(
                    at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
                try fm.moveItem(at: temporary, to: destination)
            }
            for (index, name) in model.names.enumerated() {
                progress(
                    Double(files.count + index) / steps,
                    "Компиляция \(model.title) \(index + 1)/\(model.names.count)…")
                let compiled = try await MLModel.compileModel(
                    at: stage.appendingPathComponent(name + ".mlpackage"))
                try fm.moveItem(at: compiled, to: stage.appendingPathComponent(name + ".mlmodelc"))
                try fm.removeItem(at: stage.appendingPathComponent(name + ".mlpackage"))
            }
            _ = try model.loadPieces(from: stage)
            try model.revision.write(
                to: stage.appendingPathComponent("revision.txt"), atomically: true, encoding: .utf8)
            if fm.fileExists(atPath: directory.path) {
                _ = try fm.replaceItemAt(directory, withItemAt: stage)
            } else {
                try fm.moveItem(at: stage, to: directory)
            }
            progress(1, "\(model.title) готова")
        }
    }
}
