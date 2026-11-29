import CoreML
import FluidAudio
import Foundation

/// Native, local GigaAM E2E RNNT (v3 or v4 Core ML port). No Python and no punctuation postprocessor.
actor GigaAMRecognizer {
    let model: GigaAMModelStore
    private var encoder: MLModel?
    private var decoder: MLModel?
    private var joint: MLModel?
    private var frontend: GigaAMFeatures?
    private var pieces: [String] = []
    private var vad: VadManager?

    init(model: GigaAMModelStore = .v3) {
        self.model = model
    }

    func prepare() throws {
        guard model.supported else { throw GigaAMError.message(model.unsupportedMessage) }
        guard model.isDownloaded else {
            throw GigaAMError.message("Скачайте \(model.title) в настройках распознавания")
        }
        if encoder != nil { return }
        let config = MLModelConfiguration()
        config.computeUnits = .cpuAndGPU
        let start = Date()
        let models = try model.names.map {
            try MLModel(
                contentsOf: model.directory.appendingPathComponent($0 + ".mlmodelc"),
                configuration: config)
        }
        frontend = try GigaAMFeatures()
        pieces = try model.loadPieces()
        encoder = models[0]
        decoder = models[1]
        joint = models[2]
        NSLog(
            "[GigaAM] %@ Core ML CPU+GPU готов за %.2f с", model.title,
            Date().timeIntervalSince(start))
    }

    func transcribe(samples: [Float], preview: Bool = false) async throws -> String {
        try Task.checkCancellation()
        guard samples.count >= 320 else { return "" }
        try prepare()
        // VAD guides cuts only. Never discard samples based on VAD confidence.
        var pauses: [Int] = []
        if samples.count > 24 * 16000 && !preview {
            do {
                if vad == nil { vad = try await VadManager() }
                if let vad {
                    var config = VadSegmentationConfig.default
                    config.maxSpeechDuration = 22
                    config.minSilenceDuration = 0.25
                    let segments = try await vad.segmentSpeech(samples, config: config)
                    for pair in zip(segments, segments.dropFirst()) {
                        let left = Int(pair.0.endTime * 16000)
                        let right = Int(pair.1.startTime * 16000)
                        if right - left >= 1600 { pauses.append((left + right) / 2) }
                    }
                }
            } catch {
                if Task.isCancelled { throw CancellationError() }
                NSLog("[GigaAM] VAD недоступен, деление по энергии: \(error.localizedDescription)")
            }
        }
        var start = 0
        var texts: [String] = []
        while start < samples.count {
            try Task.checkCancellation()
            let end: Int
            if samples.count - start <= 24 * 16000 {
                end = samples.count
            } else {
                let low = start + 15 * 16000
                let high = start + 22 * 16000
                if let pause = pauses.last(where: { $0 >= low && $0 <= high }) {
                    end = pause
                } else {
                    // Quietest 100 ms in the preferred range; works offline even without VAD.
                    var best = high
                    var energy = Float.greatestFiniteMagnitude
                    for point in stride(from: low, through: high, by: 800) {
                        var sum: Float = 0
                        for i in (point - 800)..<(point + 800) { sum += samples[i] * samples[i] }
                        if sum < energy {
                            energy = sum
                            best = point
                        }
                    }
                    end = best
                }
            }
            // Context around cuts; timestamp ownership avoids text-overlap heuristics deleting repetitions.
            let contextStart = max(0, start - 8000)
            let contextEnd = min(samples.count, end + 8000)
            let clip = Array(samples[contextStart..<contextEnd])
            let emissions = try decode(clip)
            // Keep complete SentencePiece words across cuts, not individual subword tokens.
            var words: [[Emission]] = []
            for emission in emissions {
                if words.isEmpty || pieces[emission.token].hasPrefix("▁") {
                    words.append([emission])
                } else {
                    words[words.count - 1].append(emission)
                }
            }
            let owned = words.filter { word in
                let centerFrame = (word.first!.frame + word.last!.frame) / 2
                let position = contextStart + centerFrame * 640
                return position >= start && position < end
            }.flatMap { $0 }
            let text = detokenize(owned.map { $0.token })
            if !text.isEmpty { texts.append(text) }
            NSLog(
                "[GigaAM] Фрагмент %.2f–%.2f с, %d токенов", Double(start) / 16000,
                Double(end) / 16000, owned.count)
            start = end
        }
        return texts.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private struct Emission {
        let token: Int
        let frame: Int
    }

    private func decode(_ samples: [Float]) throws -> [Emission] {
        guard samples.count <= 480_000, let encoder, let decoder, let joint, let frontend else {
            throw GigaAMError.message("Неверное состояние GigaAM")
        }
        let columns = model.featureFrames
        let mel =
            model.isV4
            ? frontend.compute(samples, columns: columns, padding: 0)
            : frontend.compute(samples, columns: columns)
        let features = try array([1, 64, NSNumber(value: columns)], mel.values)
        let length = try MLMultiArray(shape: [1], dataType: .int32)
        length[0] = NSNumber(value: mel.frames)
        let encIn = model.encoderInputs
        let encOut = model.encoderOutputs
        let encodedResult = try encoder.prediction(
            from: provider([encIn.features: features, encIn.length: length]))
        guard let encoded = encodedResult.featureValue(for: encOut.encoded)?.multiArrayValue,
            let count = encodedResult.featureValue(for: encOut.length)?.multiArrayValue
        else {
            throw GigaAMError.message("Неверный выход encoder GigaAM")
        }
        let frames = count[0].intValue
        guard frames > 0, frames <= 750 else { throw GigaAMError.message("Неверная длина GigaAM") }
        // v3: encoded [1,768,750]; v4: encoded [1,750,768].
        let strides = encoded.strides.map { $0.intValue }
        let channelStride = model.isV4 ? strides[2] : strides[1]
        let frameStride = model.isV4 ? strides[1] : strides[2]
        let encodedFloat: UnsafeMutablePointer<Float>? =
            encoded.dataType == .float32
            ? encoded.dataPointer.bindMemory(to: Float.self, capacity: encoded.count) : nil
        let decIn = model.decoderInputs
        let decOut = model.decoderOutputs
        let jointIn = model.jointInputs
        var h = try array([1, 1, 320])
        var c = try array([1, 1, 320])
        let token = try MLMultiArray(shape: [1, 1], dataType: .int32)
        token[0] = 1024
        let encFrame = try array(model.isV4 ? [1, 768, 1] : [1, 768])
        let encFramePointer = encFrame.dataPointer.bindMemory(to: Float.self, capacity: 768)
        var result: [Emission] = []
        var prediction: MLFeatureProvider?
        for frame in 0..<frames {
            try Task.checkCancellation()
            if let encodedFloat {
                for channel in 0..<768 {
                    encFramePointer[channel] =
                        encodedFloat[channel * channelStride + frame * frameStride]
                }
            } else {
                for channel in 0..<768 {
                    let index: [NSNumber] =
                        model.isV4
                        ? [0, NSNumber(value: frame), NSNumber(value: channel)]
                        : [0, NSNumber(value: channel), NSNumber(value: frame)]
                    encFramePointer[channel] = encoded[index].floatValue
                }
            }
            for _ in 0..<10 {
                if prediction == nil {
                    prediction = try decoder.prediction(
                        from: provider([decIn.token: token, decIn.h: h, decIn.c: c]))
                }
                guard let d = prediction,
                    let dec = d.featureValue(for: decOut.out)?.multiArrayValue
                else {
                    throw GigaAMError.message("Неверный выход decoder GigaAM")
                }
                let output = try joint.prediction(
                    from: provider([jointIn.encoder: encFrame, jointIn.decoder: dec]))
                guard let logits = output.featureValue(for: "logits")?.multiArrayValue,
                    logits.count == 1025
                else {
                    throw GigaAMError.message("Неверный выход joint GigaAM")
                }
                var best = 0
                var score = logits[0].floatValue
                for i in 1..<1025 where logits[i].floatValue > score {
                    score = logits[i].floatValue
                    best = i
                }
                if best == 1024 { break }
                guard let nextH = d.featureValue(for: decOut.h)?.multiArrayValue,
                    let nextC = d.featureValue(for: decOut.c)?.multiArrayValue
                else {
                    throw GigaAMError.message("Неверное состояние decoder GigaAM")
                }
                result.append(Emission(token: best, frame: frame))
                h = nextH
                c = nextC
                token[0] = NSNumber(value: best)
                prediction = nil
            }
        }
        return result
    }

    private func array(_ shape: [NSNumber], _ values: [Float]? = nil) throws -> MLMultiArray {
        let array = try MLMultiArray(shape: shape, dataType: .float32)
        let pointer = array.dataPointer.bindMemory(to: Float.self, capacity: array.count)
        if let values {
            values.withUnsafeBufferPointer {
                pointer.update(from: $0.baseAddress!, count: values.count)
            }
        } else {
            pointer.initialize(repeating: 0, count: array.count)
        }
        return array
    }

    private func provider(_ values: [String: MLMultiArray]) throws -> MLDictionaryFeatureProvider {
        try MLDictionaryFeatureProvider(dictionary: values)
    }

    private func detokenize(_ ids: [Int]) -> String {
        var bytes: [UInt8] = []
        var text = ""
        func flush() {
            text += String(decoding: bytes, as: UTF8.self)
            bytes.removeAll(keepingCapacity: true)
        }
        for id in ids {
            let piece = pieces[id]
            if piece.hasPrefix("<0x"), piece.hasSuffix(">"),
                let byte = UInt8(piece.dropFirst(3).dropLast(), radix: 16)
            {
                bytes.append(byte)
            } else {
                flush()
                if piece != "<s>" && piece != "</s>" {
                    text += piece.replacingOccurrences(of: "▁", with: " ")
                }
            }
        }
        flush()
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
