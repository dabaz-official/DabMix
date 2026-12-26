import Foundation

/// Version metadata for the built-in track analysis contract.
public enum TrackAnalysisAlgorithm {
    /// Algorithm version recorded in every ``TrackAnalysis`` and included in
    /// analysis cache keys. Bump when feature extraction semantics change so
    /// stale cached results are not reused.
    public static let version = "2"
}

/// Semitone pitch class, with `c == 0`.
public enum PitchClass: Int, Codable, Sendable, Equatable, CaseIterable {
    /// C.
    case c = 0
    /// C sharp / D flat.
    case cSharp = 1
    /// D.
    case d = 2
    /// D sharp / E flat.
    case dSharp = 3
    /// E.
    case e = 4
    /// F.
    case f = 5
    /// F sharp / G flat.
    case fSharp = 6
    /// G.
    case g = 7
    /// G sharp / A flat.
    case gSharp = 8
    /// A.
    case a = 9
    /// A sharp / B flat.
    case aSharp = 10
    /// B.
    case b = 11
}

/// Major or minor key mode.
public enum KeyMode: String, Codable, Sendable, Equatable {
    /// Major scale.
    case major
    /// Natural minor scale.
    case minor
}

/// Tempo and beat-grid estimate for an audio input.
///
/// The estimate is advisory. Values are meaningful only when `confidence` is
/// above the consumer's threshold; `bpm == 0` and an empty `beatTimes` array
/// indicate that no periodic tempo could be measured.
public struct TempoEstimate: Codable, Sendable, Equatable {
    /// Estimated tempo in beats per minute, or `0` when no tempo was found.
    public let bpm: Double
    /// Confidence in `0...1`.
    public let confidence: Double
    /// Beat positions in seconds on the input timeline, ascending.
    public let beatTimes: [TimeInterval]

    /// Creates a tempo estimate; out-of-range confidence is clamped.
    public init(bpm: Double, confidence: Double, beatTimes: [TimeInterval] = []) {
        self.bpm = bpm.isFinite ? max(0, bpm) : 0
        self.confidence = confidence.isFinite ? min(max(confidence, 0), 1) : 0
        self.beatTimes = beatTimes
    }
}

/// Key estimate for an audio input.
///
/// The estimate is advisory. An all-zero confidence means no tonal content was
/// measured; `tonic` and `mode` are then the deterministic default values.
public struct KeyEstimate: Codable, Sendable, Equatable {
    /// Estimated tonic pitch class.
    public let tonic: PitchClass
    /// Estimated major or minor mode.
    public let mode: KeyMode
    /// Confidence in `0...1`.
    public let confidence: Double

    /// Creates a key estimate; out-of-range confidence is clamped.
    public init(tonic: PitchClass, mode: KeyMode, confidence: Double) {
        self.tonic = tonic
        self.mode = mode
        self.confidence = confidence.isFinite ? min(max(confidence, 0), 1) : 0
    }
}

/// One windowed RMS sample in an energy curve.
public struct EnergySample: Codable, Sendable, Equatable {
    /// Window start time in seconds on the input timeline.
    public let time: TimeInterval
    /// RMS amplitude of the window.
    public let rms: Float

    /// Creates an energy sample.
    public init(time: TimeInterval, rms: Float) {
        self.time = time
        self.rms = rms
    }
}

/// Loudness and energy-envelope estimate for an audio input.
public struct EnergyEstimate: Codable, Sendable, Equatable {
    /// RMS amplitude across the whole input.
    public let averageRMS: Float
    /// Peak absolute sample amplitude.
    public let peak: Float
    /// Confidence in `0...1` based on sufficient measured duration.
    public let confidence: Double
    /// Non-overlapping 250 ms RMS windows covering the input.
    public let samples: [EnergySample]

    /// Creates an energy estimate; out-of-range confidence is clamped.
    public init(
        averageRMS: Float,
        peak: Float,
        confidence: Double,
        samples: [EnergySample]
    ) {
        self.averageRMS = averageRMS.isFinite ? max(0, averageRMS) : 0
        self.peak = peak.isFinite ? max(0, peak) : 0
        self.confidence = confidence.isFinite ? min(max(confidence, 0), 1) : 0
        self.samples = samples
    }
}

/// Kind of analysis cue point.
public enum CuePointKind: String, Codable, Sendable, Equatable {
    /// First beat in the estimated beat grid.
    case firstBeat
    /// Last beat in the estimated beat grid.
    case lastBeat
    /// Center time of the highest-energy window.
    case energyPeak
}

/// A time-positioned analysis cue point.
public struct CuePoint: Codable, Sendable, Equatable {
    /// Semantic kind of the cue point.
    public let kind: CuePointKind
    /// Position in seconds on the input timeline.
    public let time: TimeInterval
    /// Confidence in `0...1` inherited from the source feature.
    public let confidence: Double

    /// Creates a cue point; out-of-range confidence is clamped.
    public init(kind: CuePointKind, time: TimeInterval, confidence: Double) {
        self.kind = kind
        self.time = time.isFinite ? max(0, time) : 0
        self.confidence = confidence.isFinite ? min(max(confidence, 0), 1) : 0
    }
}

/// Deterministic advisory analysis for one audio input.
///
/// Every feature carries a confidence in `0...1`; the result is advisory input
/// for later AutoMix planning, not ground truth. The same algorithm version,
/// content key, and PCM samples produce the same value. Stored results never
/// contain service metadata, file URLs, or network data.
public struct TrackAnalysis: Codable, Sendable, Equatable {
    /// Algorithm version that produced this value.
    public let algorithmVersion: String
    /// Caller-supplied stable content identity used for caching.
    public let contentKey: String
    /// Input duration in seconds.
    public let duration: TimeInterval
    /// Input sample rate in Hz.
    public let sampleRate: Double
    /// Tempo and beat-grid estimate.
    public let tempo: TempoEstimate
    /// Tonal key estimate.
    public let key: KeyEstimate
    /// Loudness and energy-envelope estimate.
    public let energy: EnergyEstimate
    /// Cue points sorted by time.
    public let cuePoints: [CuePoint]

    /// Creates a track analysis value.
    public init(
        algorithmVersion: String = TrackAnalysisAlgorithm.version,
        contentKey: String,
        duration: TimeInterval,
        sampleRate: Double,
        tempo: TempoEstimate,
        key: KeyEstimate,
        energy: EnergyEstimate,
        cuePoints: [CuePoint]
    ) {
        self.algorithmVersion = algorithmVersion
        self.contentKey = contentKey
        self.duration = duration
        self.sampleRate = sampleRate
        self.tempo = tempo
        self.key = key
        self.energy = energy
        self.cuePoints = cuePoints
    }

    /// Conservative overall confidence: the minimum of the tempo, key, and
    /// energy confidences. Consumers should still inspect individual feature
    /// confidences and fall back when any required feature is weak.
    public var overallConfidence: Double {
        min(tempo.confidence, key.confidence, energy.confidence)
    }
}

/// Monomorphic mono PCM input for offline track analysis.
///
/// The host supplies decoded, normalized mono samples and a stable content key;
/// DabMix does not stream, decode, fetch metadata, or call a music service.
/// Input validation happens during analysis: sample rate must be finite and
/// positive, samples must be non-empty, and every sample must be finite.
public struct AnalysisAudio: Sendable, Equatable {
    /// Input sample rate in Hz.
    public let sampleRate: Double
    /// Mono normalized PCM samples in timeline order.
    public let samples: [Float]

    /// Creates an analysis input value. Validation is performed by
    /// ``TrackAnalyzer/analyze(contentKey:audio:)``.
    public init(sampleRate: Double, samples: [Float]) {
        self.sampleRate = sampleRate
        self.samples = samples
    }

    /// Number of mono PCM frames.
    public var frameCount: Int { samples.count }

    /// Duration in seconds implied by `sampleRate`, or zero for an invalid
    /// sample rate.
    public var duration: TimeInterval {
        guard sampleRate.isFinite, sampleRate > 0 else { return 0 }
        return Double(samples.count) / sampleRate
    }
}

/// Structured error from the track analysis layer.
public struct TrackAnalysisError: Error, Sendable, Equatable, LocalizedError {
    /// Error category.
    public enum Code: Sendable, Equatable {
        /// The caller supplied an empty content key.
        case emptyContentKey
        /// The audio contained no samples.
        case emptyAudio
        /// The sample rate was zero, negative, or non-finite.
        case invalidSampleRate
        /// A sample was NaN or infinite.
        case nonFiniteSample
        /// Chunks read from a decoded PCM reader were malformed, incomplete,
        /// inconsistent, or did not start at entry frame zero.
        case invalidReaderAudio
    }

    /// Machine-readable error category.
    public let code: Code
    /// Diagnostic message.
    public let message: String

    /// Creates a track analysis error.
    public init(code: Code, message: String) {
        self.code = code
        self.message = message
    }

    /// Localized description matching `message`.
    public var errorDescription: String? { message }
}
