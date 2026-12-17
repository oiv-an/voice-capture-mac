import FluidAudio
import Foundation

/// Voice presence check on the final recording via Silero VAD (FluidAudio).
/// Decides whether a recording contains any human voice at all, independent of
/// loudness or length: silent holds and hotkey clicks → no speech → skip ASR.
/// Fail-open: any VAD error returns nil and the caller recognizes as before.
actor SpeechGate {
    static let shared = SpeechGate()

    struct Verdict {
        let hasSpeech: Bool
        let speechSeconds: Double
        let maxProbability: Float
        let segments: Int
    }

    /// Silero's standard threshold; FluidAudio's default 0.85 is too strict for quiet speech.
    private static let threshold: Float = 0.5
    /// Minimum total voiced duration to treat the recording as speech.
    private static let minSpeechSeconds: Double = 0.25

    private var vad: VadManager?

    /// Loads the model ahead of time so the first dictation is not delayed.
    func warmUp() async {
        _ = try? await manager()
    }

    func check(_ samples: [Float]) async -> Verdict? {
        do {
            let vad = try await manager()
            let results = try await vad.process(samples)
            let maxProbability = results.map(\.probability).max() ?? 0
            var config = VadSegmentationConfig.default
            config.minSpeechDuration = 0.15
            config.minSilenceDuration = 0.3
            config.maxSpeechDuration = 600
            config.negativeThreshold = Self.threshold - 0.15
            config.negativeThresholdOffset = 0.15
            let segments = await vad.segmentSpeech(
                from: results, totalSamples: samples.count, config: config)
            let seconds = segments.reduce(0) { $0 + $1.duration }
            let verdict = Verdict(
                hasSpeech: seconds >= Self.minSpeechSeconds,
                speechSeconds: seconds, maxProbability: maxProbability,
                segments: segments.count)
            Self.log(
                String(
                    format: "total=%.2fs speech=%.2fs segments=%d maxProb=%.2f -> %@",
                    Double(samples.count) / 16000, seconds, segments.count, maxProbability,
                    verdict.hasSpeech ? "speech" : "SILENCE (skipped)"))
            return verdict
        } catch {
            Self.log("VAD error, fail-open: \(error.localizedDescription)")
            return nil
        }
    }

    private func manager() async throws -> VadManager {
        if let vad { return vad }
        let created = try await VadManager(config: VadConfig(defaultThreshold: Self.threshold))
        vad = created
        return created
    }

    /// Plain-file log for tuning (system log hides NSLog text): ~/Library/Logs/VoiceCapture/vad.log
    nonisolated static func log(_ line: String) {
        NSLog("[VAD] \(line)")
        let dir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/VoiceCapture", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("vad.log")
        let stamp = ISO8601DateFormatter().string(from: Date())
        var lines = ((try? String(contentsOf: url, encoding: .utf8)) ?? "")
            .split(separator: "\n").map(String.init)
        lines.append("\(stamp) \(line)")
        if lines.count > 300 { lines.removeFirst(lines.count - 300) }
        try? (lines.joined(separator: "\n") + "\n").write(
            to: url, atomically: true, encoding: .utf8)
    }
}
