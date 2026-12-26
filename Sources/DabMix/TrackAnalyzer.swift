import Accelerate
import CryptoKit
import DabPlayer
import Foundation

/// Deterministic, cancellable local track analyzer.
///
/// `TrackAnalyzer` accepts host-supplied mono PCM and a caller-defined content
/// key, computes advisory tempo/key/energy features off the main and audio
/// threads, and caches results locally by content key and algorithm version.
/// It never decodes, streams, fetches metadata, or talks to a music service.
/// Analysis is opt-in and never runs automatically on `DabMixPlayer` or on the
/// audio render path.
public actor TrackAnalyzer {
    private let cacheDirectory: URL
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder

    /// Creates an analyzer with a local cache directory.
    ///
    /// - Parameter cacheDirectory: Directory for derived analysis JSON files.
    ///   `nil` uses `Caches/DabMix/Analysis` under the user caches directory.
    public init(cacheDirectory: URL? = nil) {
        self.cacheDirectory = cacheDirectory ?? Self.defaultCacheDirectory()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        self.encoder = encoder
        self.decoder = JSONDecoder()
    }

    /// Returns a cached result for `contentKey` at the current algorithm
    /// version, or `nil` on a cache miss, corrupt file, or stale version.
    public func cachedAnalysis(for contentKey: String) -> TrackAnalysis? {
        loadCachedAnalysis(contentKey: contentKey)
    }

    /// Removes the cached result for `contentKey` at the current algorithm
    /// version. Results from other versions are ignored by cache reads.
    public func removeCachedAnalysis(for contentKey: String) {
        let url = AnalysisCacheNaming.fileURL(
            directory: cacheDirectory,
            contentKey: contentKey,
            algorithmVersion: TrackAnalysisAlgorithm.version
        )
        try? FileManager.default.removeItem(at: url)
    }

    /// Analyzes host-supplied mono PCM for `contentKey`.
    ///
    /// A cache hit for the current algorithm version returns immediately
    /// without inspecting or recomputing `audio`. On a miss, input is validated
    /// and the pure CPU analysis runs in a detached utility task; cooperative
    /// cancellation throws `CancellationError`. The result is cached locally
    /// as derived JSON when possible; cache read/write failures never fail the
    /// analysis itself.
    public func analyze(
        contentKey: String,
        audio: AnalysisAudio
    ) async throws -> TrackAnalysis {
        try Task.checkCancellation()
        guard !contentKey.isEmpty else {
            throw TrackAnalysisError(
                code: .emptyContentKey,
                message: "Track analysis requires a non-empty content key"
            )
        }
        if let cached = loadCachedAnalysis(contentKey: contentKey) {
            return cached
        }

        let sampleRate = audio.sampleRate
        let samples = audio.samples
        let work = Task.detached(priority: .utility) {
            try AnalysisEngine.analyze(
                contentKey: contentKey,
                sampleRate: sampleRate,
                samples: samples
            )
        }
        let analysis = try await withTaskCancellationHandler {
            try await work.value
        } onCancel: {
            work.cancel()
        }
        saveCachedAnalysis(analysis)
        return analysis
    }

    /// Analyzes decoded PCM chunks supplied by a `DabPCMReader`.
    ///
    /// The analyzer takes ownership of the reader for the call: it consumes
    /// chunks in order until EOF or cancels the reader on cache hit, error, or
    /// completion. Chunks must begin at entry media frame `0`, be contiguous,
    /// use one positive finite sample rate, and have equal-length planar
    /// stereo channels when stereo; stereo chunks are downmixed by averaging
    /// left and right. Partial readers (for example a late-attached history
    /// window starting after frame `0`) are rejected with
    /// ``TrackAnalysisError/Code/invalidReaderAudio``; reader failures
    /// (`DabPCMReaderError`) propagate unchanged. Task cancellation cancels
    /// the reader and throws `CancellationError`.
    public func analyze(
        contentKey: String,
        reader: DabPCMReader
    ) async throws -> TrackAnalysis {
        defer { reader.cancel() }
        try Task.checkCancellation()
        guard !contentKey.isEmpty else {
            throw TrackAnalysisError(
                code: .emptyContentKey,
                message: "Track analysis requires a non-empty content key"
            )
        }
        if let cached = loadCachedAnalysis(contentKey: contentKey) {
            return cached
        }
        var accumulator = AnalysisChunkAccumulator()
        while true {
            try Task.checkCancellation()
            guard let chunk = try await reader.nextChunk() else { break }
            try Task.checkCancellation()
            try accumulator.append(chunk)
        }
        try Task.checkCancellation()
        let audio = try accumulator.finish()
        return try await analyze(contentKey: contentKey, audio: audio)
    }

    /// Internal chunk-array entry point used by tests to verify reader chunk
    /// validation without constructing a live reader.
    func analyze(
        contentKey: String,
        chunks: [DabPCMChunk]
    ) async throws -> TrackAnalysis {
        try Task.checkCancellation()
        guard !contentKey.isEmpty else {
            throw TrackAnalysisError(
                code: .emptyContentKey,
                message: "Track analysis requires a non-empty content key"
            )
        }
        if let cached = loadCachedAnalysis(contentKey: contentKey) {
            return cached
        }
        var accumulator = AnalysisChunkAccumulator()
        for chunk in chunks {
            try Task.checkCancellation()
            try accumulator.append(chunk)
        }
        let audio = try accumulator.finish()
        return try await analyze(contentKey: contentKey, audio: audio)
    }

    private func loadCachedAnalysis(contentKey: String) -> TrackAnalysis? {
        let url = AnalysisCacheNaming.fileURL(
            directory: cacheDirectory,
            contentKey: contentKey,
            algorithmVersion: TrackAnalysisAlgorithm.version
        )
        guard let data = try? Data(contentsOf: url),
              let analysis = try? decoder.decode(TrackAnalysis.self, from: data),
              analysis.algorithmVersion == TrackAnalysisAlgorithm.version,
              analysis.contentKey == contentKey
        else {
            return nil
        }
        return analysis
    }

    private func saveCachedAnalysis(_ analysis: TrackAnalysis) {
        let url = AnalysisCacheNaming.fileURL(
            directory: cacheDirectory,
            contentKey: analysis.contentKey,
            algorithmVersion: analysis.algorithmVersion
        )
        guard let data = try? encoder.encode(analysis) else { return }
        try? FileManager.default.createDirectory(
            at: cacheDirectory,
            withIntermediateDirectories: true
        )
        try? data.write(to: url, options: .atomic)
    }

    private static func defaultCacheDirectory() -> URL {
        let base = FileManager.default.urls(
            for: .cachesDirectory,
            in: .userDomainMask
        ).first ?? URL(
            fileURLWithPath: NSTemporaryDirectory(),
            isDirectory: true
        )
        return base
            .appendingPathComponent("DabMix", isDirectory: true)
            .appendingPathComponent("Analysis", isDirectory: true)
    }
}

/// Cache file naming shared with tests: the key includes both the caller's
/// content key and the analysis algorithm version.
enum AnalysisCacheNaming {
    static func cacheKey(contentKey: String, algorithmVersion: String) -> String {
        "\(algorithmVersion)\u{0}\(contentKey)"
    }

    static func fileURL(
        directory: URL,
        contentKey: String,
        algorithmVersion: String
    ) -> URL {
        let key = cacheKey(
            contentKey: contentKey,
            algorithmVersion: algorithmVersion
        )
        let digest = SHA256.hash(data: Data(key.utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return directory.appendingPathComponent("\(hex).json", isDirectory: false)
    }
}

private struct AnalysisChunkAccumulator {
    private var samples: [Float] = []
    private var sampleRate: Double?
    private var nextStartFrame: Int64 = 0
    private var receivedChunk = false

    mutating func append(_ chunk: DabPCMChunk) throws {
        guard chunk.sampleRate.isFinite, chunk.sampleRate > 0 else {
            throw TrackAnalysisError(
                code: .invalidReaderAudio,
                message: "PCM chunk has an invalid sample rate"
            )
        }
        if let sampleRate {
            guard chunk.sampleRate == sampleRate else {
                throw TrackAnalysisError(
                    code: .invalidReaderAudio,
                    message: "PCM chunk sample rate changed within one reader stream"
                )
            }
        } else {
            sampleRate = chunk.sampleRate
        }
        guard !chunk.left.isEmpty else {
            throw TrackAnalysisError(
                code: .invalidReaderAudio,
                message: "PCM chunk must contain at least one frame"
            )
        }
        if let right = chunk.right {
            guard right.count == chunk.left.count else {
                throw TrackAnalysisError(
                    code: .invalidReaderAudio,
                    message: "PCM stereo chunk channels have different lengths"
                )
            }
        }
        guard chunk.startFrame == nextStartFrame else {
            if !receivedChunk, chunk.startFrame != 0 {
                throw TrackAnalysisError(
                    code: .invalidReaderAudio,
                    message: "PCM reader must begin at entry frame 0 (started at \(chunk.startFrame))"
                )
            }
            throw TrackAnalysisError(
                code: .invalidReaderAudio,
                message: "PCM chunk timeline is not contiguous (expected frame \(nextStartFrame), got \(chunk.startFrame))"
            )
        }
        if let right = chunk.right {
            samples.reserveCapacity(samples.count + chunk.left.count)
            for index in 0..<chunk.left.count {
                samples.append((chunk.left[index] + right[index]) * 0.5)
            }
        } else {
            samples.append(contentsOf: chunk.left)
        }
        nextStartFrame += Int64(chunk.left.count)
        receivedChunk = true
    }

    mutating func finish() throws -> AnalysisAudio {
        guard receivedChunk, let sampleRate else {
            throw TrackAnalysisError(
                code: .emptyAudio,
                message: "Analysis requires at least one audio sample"
            )
        }
        return AnalysisAudio(sampleRate: sampleRate, samples: samples)
    }
}

private enum AnalysisEngine {
    static let tempoMinBPM = 80.0
    static let tempoMaxBPM = 180.0
    static let onsetHopSeconds = 0.01
    static let energyWindowSeconds = 0.25
    static let maxKeyFrames = 256
    static let keyFFTSize = 4_096
    static let keyMinFrequency = 55.0
    static let keyMaxFrequency = 2_000.0

    static let majorProfile: [Double] = [
        6.35, 2.23, 3.48, 2.33, 4.38, 4.09,
        2.52, 5.19, 2.39, 3.66, 2.29, 2.88
    ]
    static let minorProfile: [Double] = [
        6.33, 2.68, 3.52, 5.38, 2.60, 3.53,
        2.54, 4.75, 3.98, 2.69, 3.34, 3.17
    ]

    static func analyze(
        contentKey: String,
        sampleRate: Double,
        samples: [Float]
    ) throws -> TrackAnalysis {
        try validate(sampleRate: sampleRate, samples: samples)
        let duration = Double(samples.count) / sampleRate
        let energy = try estimateEnergy(
            sampleRate: sampleRate,
            samples: samples
        )
        let tempo = try estimateTempo(
            sampleRate: sampleRate,
            samples: samples
        )
        let key = try estimateKey(
            sampleRate: sampleRate,
            samples: samples
        )

        var cuePoints: [CuePoint] = []
        if let firstBeat = tempo.beatTimes.first,
           tempo.confidence > 0 {
            cuePoints.append(CuePoint(
                kind: .firstBeat,
                time: firstBeat,
                confidence: tempo.confidence
            ))
        }
        if let lastBeat = tempo.beatTimes.last,
           tempo.confidence > 0 {
            cuePoints.append(CuePoint(
                kind: .lastBeat,
                time: lastBeat,
                confidence: tempo.confidence
            ))
        }
        if let peak = energy.samples.max(by: { lhs, rhs in
            lhs.rms < rhs.rms
        }) {
            cuePoints.append(CuePoint(
                kind: .energyPeak,
                time: peak.time,
                confidence: energy.confidence
            ))
        }
        cuePoints.sort { lhs, rhs in
            if lhs.time != rhs.time { return lhs.time < rhs.time }
            return lhs.kind.rawValue < rhs.kind.rawValue
        }

        return TrackAnalysis(
            contentKey: contentKey,
            duration: duration,
            sampleRate: sampleRate,
            tempo: tempo,
            key: key,
            energy: energy,
            cuePoints: cuePoints
        )
    }

    private static func validate(
        sampleRate: Double,
        samples: [Float]
    ) throws {
        guard sampleRate.isFinite, sampleRate > 0 else {
            throw TrackAnalysisError(
                code: .invalidSampleRate,
                message: "Sample rate must be finite and positive"
            )
        }
        guard !samples.isEmpty else {
            throw TrackAnalysisError(
                code: .emptyAudio,
                message: "Analysis requires at least one audio sample"
            )
        }

        for (index, sample) in samples.enumerated() {
            if !sample.isFinite {
                throw TrackAnalysisError(
                    code: .nonFiniteSample,
                    message: "Audio sample at frame \(index) is not finite"
                )
            }
            if index & 0xFFF == 0 {
                try Task.checkCancellation()
            }
        }
    }

    // MARK: - Energy

    private static func estimateEnergy(
        sampleRate: Double,
        samples: [Float]
    ) throws -> EnergyEstimate {
        var sumSquares = 0.0
        var peak: Float = 0
        for (index, sample) in samples.enumerated() {
            let value = Double(sample)
            sumSquares += value * value
            peak = max(peak, abs(sample))
            if index & 0xFFF == 0 {
                try Task.checkCancellation()
            }
        }
        let averageRMS = Float(sqrt(sumSquares / Double(samples.count)))
        let windowFrames = max(
            1,
            Int((sampleRate * energyWindowSeconds).rounded())
        )
        var energySamples: [EnergySample] = []
        var start = 0
        while start < samples.count {
            let end = min(samples.count, start + windowFrames)
            var windowSum = 0.0
            for index in start..<end {
                let value = Double(samples[index])
                windowSum += value * value
            }
            let rms = Float(sqrt(windowSum / Double(end - start)))
            energySamples.append(EnergySample(
                time: Double(start) / sampleRate,
                rms: rms
            ))
            try Task.checkCancellation()
            start = end
        }
        let duration = Double(samples.count) / sampleRate
        let confidence = min(max(duration / energyWindowSeconds, 0), 1)
        return EnergyEstimate(
            averageRMS: averageRMS,
            peak: peak,
            confidence: confidence,
            samples: energySamples
        )
    }

    // MARK: - Tempo and beat grid

    private static func estimateTempo(
        sampleRate: Double,
        samples: [Float]
    ) throws -> TempoEstimate {
        let hop = max(1, Int((sampleRate * onsetHopSeconds).rounded()))
        let framesPerSecond = sampleRate / Double(hop)
        let frameCount = (samples.count + hop - 1) / hop
        guard frameCount >= 4 else {
            return TempoEstimate(bpm: 0, confidence: 0)
        }

        var amplitudes: [Double] = []
        amplitudes.reserveCapacity(frameCount)
        var start = 0
        while start < samples.count {
            let end = min(samples.count, start + hop)
            var sum = 0.0
            for index in start..<end {
                let value = Double(samples[index])
                sum += value * value
            }
            amplitudes.append(sqrt(sum / Double(end - start)))
            start = end
        }

        var onset = [Double](repeating: 0, count: amplitudes.count)
        onset[0] = amplitudes[0]
        for index in 1..<amplitudes.count {
            onset[index] = max(0, amplitudes[index] - amplitudes[index - 1])
        }
        try Task.checkCancellation()

        let maxOnset = onset.max() ?? 0
        guard maxOnset > 0 else {
            return TempoEstimate(bpm: 0, confidence: 0)
        }

        let lagMin = max(
            1,
            Int(ceil(framesPerSecond * 60 / tempoMaxBPM))
        )
        let lagMax = max(
            lagMin,
            Int(floor(framesPerSecond * 60 / tempoMinBPM))
        )
        guard onset.count >= lagMax * 2, lagMin <= lagMax else {
            return TempoEstimate(bpm: 0, confidence: 0)
        }

        let mean = onset.reduce(0, +) / Double(onset.count)
        var bestLag = 0
        var bestCorrelation = -Double.infinity
        for lag in lagMin...lagMax {
            let count = onset.count - lag
            guard count > 0 else { continue }
            var numerator = 0.0
            var denominatorLeft = 0.0
            var denominatorRight = 0.0
            for index in 0..<count {
                let left = onset[index] - mean
                let right = onset[index + lag] - mean
                numerator += left * right
                denominatorLeft += left * left
                denominatorRight += right * right
            }
            let denominator = sqrt(denominatorLeft * denominatorRight)
            let correlation = denominator > 0 ? numerator / denominator : 0
            if correlation > bestCorrelation {
                bestCorrelation = correlation
                bestLag = lag
            }
            try Task.checkCancellation()
        }
        guard bestLag > 0, bestCorrelation >= 0.05 else {
            return TempoEstimate(bpm: 0, confidence: 0)
        }

        let bpm = min(
            max(60.0 * framesPerSecond / Double(bestLag), tempoMinBPM),
            tempoMaxBPM
        )
        let confidence = min(max(bestCorrelation, 0), 1)

        var bestPhase = 0
        var bestPhaseScore = -Double.infinity
        for phase in 0..<bestLag {
            var score = 0.0
            var index = phase
            while index < onset.count {
                score += onset[index]
                index += bestLag
            }
            if score > bestPhaseScore {
                bestPhaseScore = score
                bestPhase = phase
            }
        }

        var beatTimes: [TimeInterval] = []
        if confidence > 0 {
            var frame = bestPhase
            while frame < onset.count {
                beatTimes.append(Double(frame) / framesPerSecond)
                frame += bestLag
            }
        }
        return TempoEstimate(
            bpm: bpm,
            confidence: confidence,
            beatTimes: beatTimes
        )
    }

    // MARK: - Key

    private static func estimateKey(
        sampleRate: Double,
        samples: [Float]
    ) throws -> KeyEstimate {
        let frameSize = keyFFTSize
        let halfSize = frameSize / 2
        let maxFrequency = min(keyMaxFrequency, sampleRate * 0.475)
        guard maxFrequency > keyMinFrequency else {
            return KeyEstimate(tonic: .c, mode: .major, confidence: 0)
        }

        let log2n = vDSP_Length(log2(Double(frameSize)))
        guard let setup = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2)) else {
            return KeyEstimate(tonic: .c, mode: .major, confidence: 0)
        }
        defer { vDSP_destroy_fftsetup(setup) }

        var hann = [Float](repeating: 0, count: frameSize)
        vDSP_hann_window(
            &hann,
            vDSP_Length(frameSize),
            Int32(vDSP_HANN_NORM)
        )

        let hop = frameSize / 2
        let totalStarts: Int
        if samples.count <= frameSize {
            totalStarts = 1
        } else {
            totalStarts = (samples.count - frameSize) / hop + 1
        }
        var starts: [Int] = []
        if totalStarts <= maxKeyFrames {
            starts = (0..<totalStarts).map { $0 * hop }
        } else {
            starts = (0..<maxKeyFrames).map { index in
                let position = Double(index)
                    * Double(totalStarts - 1)
                    / Double(maxKeyFrames - 1)
                return Int(position.rounded()) * hop
            }
        }

        var chroma = [Double](repeating: 0, count: 12)
        var windowed = [Float](repeating: 0, count: frameSize)
        var realp = [Float](repeating: 0, count: halfSize)
        var imagp = [Float](repeating: 0, count: halfSize)
        let binFrequency = sampleRate / Double(frameSize)

        for start in starts {
            for index in 0..<frameSize {
                let sampleIndex = start + index
                let value = sampleIndex < samples.count
                    ? samples[sampleIndex]
                    : 0
                windowed[index] = value * hann[index]
            }
            for index in 0..<halfSize {
                realp[index] = 0
                imagp[index] = 0
            }
            realp.withUnsafeMutableBufferPointer { realBuffer in
                imagp.withUnsafeMutableBufferPointer { imagBuffer in
                    var split = DSPSplitComplex(
                        realp: realBuffer.baseAddress!,
                        imagp: imagBuffer.baseAddress!
                    )
                    windowed.withUnsafeBufferPointer { buffer in
                        buffer.baseAddress!.withMemoryRebound(
                            to: DSPComplex.self,
                            capacity: halfSize
                        ) { complexBuffer in
                            vDSP_ctoz(
                                complexBuffer,
                                2,
                                &split,
                                1,
                                vDSP_Length(halfSize)
                            )
                        }
                    }
                    vDSP_fft_zrip(
                        setup,
                        &split,
                        1,
                        log2n,
                        FFTDirection(FFT_FORWARD)
                    )
                    for bin in 1..<halfSize {
                        let frequency = Double(bin) * binFrequency
                        if frequency < keyMinFrequency
                            || frequency > maxFrequency {
                            continue
                        }
                        let real = Double(split.realp[bin])
                        let imag = Double(split.imagp[bin])
                        let magnitude = real * real + imag * imag
                        if magnitude <= 0 { continue }
                        let midi = 69 + 12 * log2(frequency / 440)
                        let rounded = Int(midi.rounded())
                        let pitchClass = ((rounded % 12) + 12) % 12
                        chroma[pitchClass] += magnitude
                    }
                }
            }
            try Task.checkCancellation()
        }

        let totalChroma = chroma.reduce(0, +)
        guard totalChroma > 0 else {
            return KeyEstimate(tonic: .c, mode: .major, confidence: 0)
        }

        var bestTonic = 0
        var bestMode = KeyMode.major
        var bestCorrelation = -Double.infinity
        for tonic in 0..<12 {
            var majorTemplate = [Double](repeating: 0, count: 12)
            var minorTemplate = [Double](repeating: 0, count: 12)
            for index in 0..<12 {
                let profileIndex = (index - tonic + 12) % 12
                majorTemplate[index] = majorProfile[profileIndex]
                minorTemplate[index] = minorProfile[profileIndex]
            }
            let majorCorrelation = correlation(chroma, majorTemplate)
            if majorCorrelation > bestCorrelation {
                bestCorrelation = majorCorrelation
                bestTonic = tonic
                bestMode = .major
            }
            let minorCorrelation = correlation(chroma, minorTemplate)
            if minorCorrelation > bestCorrelation {
                bestCorrelation = minorCorrelation
                bestTonic = tonic
                bestMode = .minor
            }
        }

        let durationCoverage = min(
            1,
            Double(samples.count) / Double(frameSize)
        )
        let confidence = min(
            max(bestCorrelation, 0),
            1
        ) * durationCoverage
        return KeyEstimate(
            tonic: PitchClass(rawValue: bestTonic) ?? .c,
            mode: bestMode,
            confidence: confidence
        )
    }

    private static func correlation(_ lhs: [Double], _ rhs: [Double]) -> Double {
        let count = min(lhs.count, rhs.count)
        guard count > 1 else { return 0 }
        let meanLeft = lhs.prefix(count).reduce(0, +) / Double(count)
        let meanRight = rhs.prefix(count).reduce(0, +) / Double(count)
        var numerator = 0.0
        var leftVariance = 0.0
        var rightVariance = 0.0
        for index in 0..<count {
            let left = lhs[index] - meanLeft
            let right = rhs[index] - meanRight
            numerator += left * right
            leftVariance += left * left
            rightVariance += right * right
        }
        let denominator = sqrt(leftVariance * rightVariance)
        return denominator > 0 ? numerator / denominator : 0
    }
}
