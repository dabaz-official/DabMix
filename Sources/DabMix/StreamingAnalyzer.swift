import Accelerate
import DabPlayer
import Foundation

/// Validates reader chunks and feeds them incrementally into the bounded
/// analysis engine without retaining the full PCM stream.
struct AnalysisChunkAccumulator {
    private var engine: StreamingAnalysisEngine?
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
        if engine == nil {
            engine = try StreamingAnalysisEngine(sampleRate: chunk.sampleRate)
        }
        if let right = chunk.right {
            var mono = [Float](repeating: 0, count: chunk.left.count)
            for index in 0..<chunk.left.count {
                mono[index] = (chunk.left[index] + right[index]) * 0.5
            }
            try engine?.append(samples: mono[...])
        } else {
            try engine?.append(samples: chunk.left[...])
        }
        nextStartFrame += Int64(chunk.left.count)
        receivedChunk = true
    }

    mutating func finish(contentKey: String) throws -> TrackAnalysis {
        guard receivedChunk, engine != nil else {
            throw TrackAnalysisError(
                code: .emptyAudio,
                message: "Analysis requires at least one audio sample"
            )
        }
        return try engine!.finish(contentKey: contentKey)
    }
}

/// Pure, bounded-memory feature extraction shared by `AnalysisAudio` and
/// `DabPCMReader` inputs. Only fixed-size feature accumulators are retained;
/// the only duration-scaled values are the returned feature arrays.
struct StreamingAnalysisEngine {
    private static let validationBlockSize = 4_096

    let sampleRate: Double
    private(set) var processedFrames: Int64 = 0
    private var energy: EnergyAccumulator
    private var tempo: TempoAccumulator
    private var key: KeyAccumulator

    /// Internal observability used by tests to confirm key buffers stay
    /// bounded to the streaming window budget.
    var retainedKeyFrameCount: Int { key.retainedFrameCount }

    init(sampleRate: Double) throws {
        guard sampleRate.isFinite, sampleRate > 0 else {
            throw TrackAnalysisError(
                code: .invalidSampleRate,
                message: "Sample rate must be finite and positive"
            )
        }
        self.sampleRate = sampleRate
        self.energy = EnergyAccumulator(sampleRate: sampleRate)
        self.tempo = TempoAccumulator(sampleRate: sampleRate)
        self.key = KeyAccumulator(sampleRate: sampleRate)
    }

    mutating func append(samples: ArraySlice<Float>) throws {
        var blockStart = samples.startIndex
        while blockStart < samples.endIndex {
            let blockEnd = min(samples.endIndex, blockStart + Self.validationBlockSize)
            let baseFrame = processedFrames
            for index in blockStart..<blockEnd {
                if !samples[index].isFinite {
                    let frame = baseFrame + Int64(index - blockStart)
                    throw TrackAnalysisError(
                        code: .nonFiniteSample,
                        message: "Audio sample at frame \(frame) is not finite"
                    )
                }
            }
            try Task.checkCancellation()
            let block = samples[blockStart..<blockEnd]
            energy.append(block)
            tempo.append(block)
            key.append(block)
            processedFrames += Int64(blockEnd - blockStart)
            blockStart = blockEnd
        }
    }

    mutating func finish(contentKey: String) throws -> TrackAnalysis {
        guard processedFrames > 0 else {
            throw TrackAnalysisError(
                code: .emptyAudio,
                message: "Analysis requires at least one audio sample"
            )
        }
        try Task.checkCancellation()
        let duration = Double(processedFrames) / sampleRate
        let energy = energy.finish(totalFrames: processedFrames)
        let tempo = try tempo.finish()
        let key = key.finish(totalFrames: processedFrames)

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
}

enum AnalysisEngine {
    static func analyze(
        contentKey: String,
        sampleRate: Double,
        samples: [Float]
    ) throws -> TrackAnalysis {
        var engine = try StreamingAnalysisEngine(sampleRate: sampleRate)
        if !samples.isEmpty {
            try engine.append(samples: samples[...])
        }
        return try engine.finish(contentKey: contentKey)
    }
}

// MARK: - Energy

private struct EnergyAccumulator {
    private static let windowSeconds = 0.25

    let sampleRate: Double
    let windowFrames: Int
    private var sumSquares = 0.0
    private var peak: Float = 0
    private var windowSumSquares = 0.0
    private var windowSampleCount = 0
    private var completedWindowCount: Int64 = 0
    private var energySamples: [EnergySample] = []

    init(sampleRate: Double) {
        self.sampleRate = sampleRate
        self.windowFrames = max(
            1,
            Int((sampleRate * Self.windowSeconds).rounded())
        )
    }

    mutating func append(_ input: ArraySlice<Float>) {
        for value in input {
            let sample = Double(value)
            let square = sample * sample
            sumSquares += square
            peak = max(peak, abs(value))
            windowSumSquares += square
            windowSampleCount += 1
            if windowSampleCount == windowFrames {
                appendWindow()
            }
        }
    }

    private mutating func appendWindow() {
        let rms = Float(sqrt(windowSumSquares / Double(windowSampleCount)))
        let startFrame = completedWindowCount * Int64(windowFrames)
        energySamples.append(EnergySample(
            time: Double(startFrame) / sampleRate,
            rms: rms
        ))
        completedWindowCount += 1
        windowSumSquares = 0
        windowSampleCount = 0
    }

    func finish(totalFrames: Int64) -> EnergyEstimate {
        var samples = energySamples
        if windowSampleCount > 0 {
            let rms = Float(sqrt(windowSumSquares / Double(windowSampleCount)))
            let startFrame = totalFrames - Int64(windowSampleCount)
            samples.append(EnergySample(
                time: Double(startFrame) / sampleRate,
                rms: rms
            ))
        }
        let averageRMS = Float(sqrt(sumSquares / Double(totalFrames)))
        let duration = Double(totalFrames) / sampleRate
        let confidence = min(max(duration / Self.windowSeconds, 0), 1)
        return EnergyEstimate(
            averageRMS: averageRMS,
            peak: peak,
            confidence: confidence,
            samples: samples
        )
    }
}

// MARK: - Tempo and beat grid

private struct TempoAccumulator {
    static let tempoMinBPM = 80.0
    static let tempoMaxBPM = 180.0
    static let onsetHopSeconds = 0.01

    let hopFrames: Int
    let framesPerSecond: Double
    let lagMin: Int
    let lagMax: Int
    let lagCount: Int

    private var hopSumSquares = 0.0
    private var hopSampleCount = 0
    private var lastAmplitude: Double?

    private let ringCapacity: Int
    private var onsetRing: [Double]
    private var phaseSums: [[Double]]
    private var pairCount: [Int]
    private var sumX: [Double]
    private var sumY: [Double]
    private var sumXY: [Double]
    private var sumXX: [Double]
    private var sumYY: [Double]

    private var onsetCount = 0
    private var sumOnset = 0.0
    private var maxOnset = 0.0

    init(sampleRate: Double) {
        let hopFrames = max(1, Int((sampleRate * Self.onsetHopSeconds).rounded()))
        let framesPerSecond = sampleRate / Double(hopFrames)
        let lagMin = max(1, Int(ceil(framesPerSecond * 60 / Self.tempoMaxBPM)))
        let lagMax = max(
            lagMin,
            Int(floor(framesPerSecond * 60 / Self.tempoMinBPM))
        )
        self.hopFrames = hopFrames
        self.framesPerSecond = framesPerSecond
        self.lagMin = lagMin
        self.lagMax = lagMax
        self.lagCount = lagMax - lagMin + 1
        self.ringCapacity = lagMax + 1
        self.onsetRing = [Double](repeating: 0, count: ringCapacity)
        self.phaseSums = (lagMin...lagMax).map { [Double](repeating: 0, count: $0) }
        self.pairCount = [Int](repeating: 0, count: lagCount)
        self.sumX = [Double](repeating: 0, count: lagCount)
        self.sumY = [Double](repeating: 0, count: lagCount)
        self.sumXY = [Double](repeating: 0, count: lagCount)
        self.sumXX = [Double](repeating: 0, count: lagCount)
        self.sumYY = [Double](repeating: 0, count: lagCount)
    }

    mutating func append(_ input: ArraySlice<Float>) {
        for value in input {
            let sample = Double(value)
            hopSumSquares += sample * sample
            hopSampleCount += 1
            if hopSampleCount == hopFrames {
                flushHop()
            }
        }
    }

    private mutating func flushHop() {
        guard hopSampleCount > 0 else { return }
        let amplitude = sqrt(hopSumSquares / Double(hopSampleCount))
        let onset: Double
        if let lastAmplitude {
            onset = max(0, amplitude - lastAmplitude)
        } else {
            onset = amplitude
        }
        lastAmplitude = amplitude
        hopSumSquares = 0
        hopSampleCount = 0
        processOnset(onset)
    }

    private mutating func processOnset(_ value: Double) {
        let index = onsetCount
        sumOnset += value
        maxOnset = max(maxOnset, value)
        if index >= lagMin {
            let upper = min(index, lagMax)
            var lag = lagMin
            while lag <= upper {
                let previous = onsetRing[(index - lag) % ringCapacity]
                let slot = lag - lagMin
                pairCount[slot] += 1
                sumX[slot] += previous
                sumY[slot] += value
                sumXY[slot] += previous * value
                sumXX[slot] += previous * previous
                sumYY[slot] += value * value
                lag += 1
            }
        }
        var lag = lagMin
        while lag <= lagMax {
            phaseSums[lag - lagMin][index % lag] += value
            lag += 1
        }
        onsetRing[index % ringCapacity] = value
        onsetCount += 1
    }

    mutating func finish() throws -> TempoEstimate {
        flushHop()
        guard onsetCount >= 4 else {
            return TempoEstimate(bpm: 0, confidence: 0)
        }
        guard maxOnset > 0 else {
            return TempoEstimate(bpm: 0, confidence: 0)
        }
        guard onsetCount >= lagMax * 2, lagMin <= lagMax else {
            return TempoEstimate(bpm: 0, confidence: 0)
        }

        let mean = sumOnset / Double(onsetCount)
        var bestLag = 0
        var bestCorrelation = -Double.infinity
        for slot in 0..<lagCount {
            let count = pairCount[slot]
            guard count > 0 else { continue }
            let n = Double(count)
            let numerator = sumXY[slot]
                - mean * (sumX[slot] + sumY[slot])
                + n * mean * mean
            let leftVariance = sumXX[slot]
                - 2 * mean * sumX[slot]
                + n * mean * mean
            let rightVariance = sumYY[slot]
                - 2 * mean * sumY[slot]
                + n * mean * mean
            let denominator = sqrt(
                max(0, leftVariance) * max(0, rightVariance)
            )
            let correlation = denominator > 0 ? numerator / denominator : 0
            if correlation > bestCorrelation {
                bestCorrelation = correlation
                bestLag = lagMin + slot
            }
            if slot & 0xF == 0 {
                try Task.checkCancellation()
            }
        }
        guard bestLag > 0, bestCorrelation >= 0.05 else {
            return TempoEstimate(bpm: 0, confidence: 0)
        }

        let bpm = min(
            max(
                60.0 * framesPerSecond / Double(bestLag),
                Self.tempoMinBPM
            ),
            Self.tempoMaxBPM
        )
        let confidence = min(max(bestCorrelation, 0), 1)

        let scores = phaseSums[bestLag - lagMin]
        var bestPhase = 0
        var bestPhaseScore = -Double.infinity
        for phase in 0..<bestLag {
            if scores[phase] > bestPhaseScore {
                bestPhaseScore = scores[phase]
                bestPhase = phase
            }
        }

        var beatTimes: [TimeInterval] = []
        if confidence > 0 {
            var frame = bestPhase
            while frame < onsetCount {
                beatTimes.append(Double(frame) / framesPerSecond)
                frame += bestLag
                if beatTimes.count & 0xFF == 0 {
                    try Task.checkCancellation()
                }
            }
        }
        return TempoEstimate(
            bpm: bpm,
            confidence: confidence,
            beatTimes: beatTimes
        )
    }
}

// MARK: - Key

private final class KeyFFTContext {
    static let frameSize = 4_096
    static let keyMinFrequency = 55.0
    static let keyMaxFrequency = 2_000.0

    let frameSize = KeyFFTContext.frameSize
    let halfSize = KeyFFTContext.frameSize / 2
    let log2n: vDSP_Length
    let setup: FFTSetup
    let hann: [Float]
    let binPitchClass: [Int]

    init?(sampleRate: Double) {
        let frameSize = Self.frameSize
        let halfSize = frameSize / 2
        let maxFrequency = min(
            Self.keyMaxFrequency,
            sampleRate * 0.475
        )
        guard maxFrequency > Self.keyMinFrequency else { return nil }
        let log2n = vDSP_Length(log2(Double(frameSize)))
        guard let setup = vDSP_create_fftsetup(
            log2n,
            FFTRadix(kFFTRadix2)
        ) else {
            return nil
        }
        var hann = [Float](repeating: 0, count: frameSize)
        vDSP_hann_window(
            &hann,
            vDSP_Length(frameSize),
            Int32(vDSP_HANN_NORM)
        )
        let binFrequency = sampleRate / Double(frameSize)
        var binPitchClass = [Int](repeating: -1, count: halfSize)
        for bin in 1..<halfSize {
            let frequency = Double(bin) * binFrequency
            if frequency < Self.keyMinFrequency
                || frequency > maxFrequency {
                continue
            }
            let midi = 69 + 12 * log2(frequency / 440)
            let rounded = Int(midi.rounded())
            binPitchClass[bin] = ((rounded % 12) + 12) % 12
        }
        self.log2n = log2n
        self.setup = setup
        self.hann = hann
        self.binPitchClass = binPitchClass
    }

    deinit {
        vDSP_destroy_fftsetup(setup)
    }
}

private struct KeyAccumulator {
    static let maxKeyFrames = 256
    static let majorProfile: [Double] = [
        6.35, 2.23, 3.48, 2.33, 4.38, 4.09,
        2.52, 5.19, 2.39, 3.66, 2.29, 2.88
    ]
    static let minorProfile: [Double] = [
        6.33, 2.68, 3.52, 5.38, 2.60, 3.53,
        2.54, 4.75, 3.98, 2.69, 3.34, 3.17
    ]

    private let context: KeyFFTContext?
    private let frameSize = KeyFFTContext.frameSize
    private let hopFrames = KeyFFTContext.frameSize / 2
    private var rollingWindow: [Float] = []
    private var frameIndex = 0
    private var stride = 1
    private var keptChroma: [[Double]] = []

    var retainedFrameCount: Int { keptChroma.count }

    init(sampleRate: Double) {
        self.context = KeyFFTContext(sampleRate: sampleRate)
        rollingWindow.reserveCapacity(frameSize)
        keptChroma.reserveCapacity(Self.maxKeyFrames)
    }

    mutating func append(_ input: ArraySlice<Float>) {
        guard let context else { return }
        var index = input.startIndex
        while index < input.endIndex {
            let needed = context.frameSize - rollingWindow.count
            let take = min(needed, input.endIndex - index)
            rollingWindow.append(contentsOf: input[index..<(index + take)])
            index += take
            if rollingWindow.count == context.frameSize {
                processCurrentWindow(context)
                rollingWindow.removeFirst(hopFrames)
            }
        }
    }

    private mutating func processCurrentWindow(_ context: KeyFFTContext) {
        defer { frameIndex += 1 }
        guard frameIndex % stride == 0 else { return }
        let chroma = Self.computeChroma(from: rollingWindow, context: context)
        if keptChroma.count == Self.maxKeyFrames {
            var reduced: [[Double]] = []
            reduced.reserveCapacity(Self.maxKeyFrames / 2)
            var index = 0
            while index < keptChroma.count {
                reduced.append(keptChroma[index])
                index += 2
            }
            keptChroma = reduced
            stride <<= 1
        }
        keptChroma.append(chroma)
    }

    private static func computeChroma(
        from window: [Float],
        context: KeyFFTContext
    ) -> [Double] {
        let frameSize = context.frameSize
        let halfSize = context.halfSize
        var windowed = [Float](repeating: 0, count: frameSize)
        for index in 0..<frameSize {
            windowed[index] = window[index] * context.hann[index]
        }
        var realp = [Float](repeating: 0, count: halfSize)
        var imagp = [Float](repeating: 0, count: halfSize)
        var chroma = [Double](repeating: 0, count: 12)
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
                    context.setup,
                    &split,
                    1,
                    context.log2n,
                    FFTDirection(FFT_FORWARD)
                )
                for bin in 1..<halfSize {
                    let pitchClass = context.binPitchClass[bin]
                    if pitchClass < 0 { continue }
                    let real = Double(split.realp[bin])
                    let imag = Double(split.imagp[bin])
                    let magnitude = real * real + imag * imag
                    if magnitude <= 0 { continue }
                    chroma[pitchClass] += magnitude
                }
            }
        }
        return chroma
    }

    mutating func finish(totalFrames: Int64) -> KeyEstimate {
        guard let context else {
            return KeyEstimate(tonic: .c, mode: .major, confidence: 0)
        }
        if frameIndex == 0, totalFrames > 0 {
            var padded = [Float](repeating: 0, count: context.frameSize)
            let count = min(rollingWindow.count, context.frameSize)
            for index in 0..<count {
                padded[index] = rollingWindow[index]
            }
            keptChroma.append(Self.computeChroma(from: padded, context: context))
            frameIndex = 1
        }
        guard !keptChroma.isEmpty else {
            return KeyEstimate(tonic: .c, mode: .major, confidence: 0)
        }
        var chroma = [Double](repeating: 0, count: 12)
        for frame in keptChroma {
            for index in 0..<12 {
                chroma[index] += frame[index]
            }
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
                majorTemplate[index] = Self.majorProfile[profileIndex]
                minorTemplate[index] = Self.minorProfile[profileIndex]
            }
            let majorCorrelation = Self.correlation(chroma, majorTemplate)
            if majorCorrelation > bestCorrelation {
                bestCorrelation = majorCorrelation
                bestTonic = tonic
                bestMode = .major
            }
            let minorCorrelation = Self.correlation(chroma, minorTemplate)
            if minorCorrelation > bestCorrelation {
                bestCorrelation = minorCorrelation
                bestTonic = tonic
                bestMode = .minor
            }
        }
        let durationCoverage = min(
            1,
            Double(totalFrames) / Double(context.frameSize)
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
