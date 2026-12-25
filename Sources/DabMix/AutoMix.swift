import Foundation

/// Confidence thresholds and policy for ``AutoMixPlanner``.
///
/// Thresholds only control planning eligibility; they never mutate cached
/// analysis values. Each threshold is clamped to `0...1`; non-finite input
/// becomes `1` (the strict value).
public struct AutoMixConfiguration: Sendable, Equatable {
    /// Default minimum confidence for tempo/beat-grid evidence.
    public static let defaultMinimumTempoConfidence = 0.5
    /// Default minimum confidence for tonal key evidence.
    public static let defaultMinimumKeyConfidence = 0.5
    /// Default minimum confidence for energy evidence.
    public static let defaultMinimumEnergyConfidence = 0.5

    private var tempoThreshold: Double
    private var keyThreshold: Double
    private var energyThreshold: Double

    /// Minimum tempo/beat-grid confidence required for AutoMix planning.
    public var minimumTempoConfidence: Double {
        get { tempoThreshold }
        set { tempoThreshold = Self.clampThreshold(newValue) }
    }

    /// Minimum key confidence required for AutoMix planning.
    public var minimumKeyConfidence: Double {
        get { keyThreshold }
        set { keyThreshold = Self.clampThreshold(newValue) }
    }

    /// Minimum energy confidence required for AutoMix planning.
    public var minimumEnergyConfidence: Double {
        get { energyThreshold }
        set { energyThreshold = Self.clampThreshold(newValue) }
    }

    /// Creates configuration with per-feature confidence thresholds.
    public init(
        minimumTempoConfidence: Double = AutoMixConfiguration.defaultMinimumTempoConfidence,
        minimumKeyConfidence: Double = AutoMixConfiguration.defaultMinimumKeyConfidence,
        minimumEnergyConfidence: Double = AutoMixConfiguration.defaultMinimumEnergyConfidence
    ) {
        self.tempoThreshold = Self.clampThreshold(minimumTempoConfidence)
        self.keyThreshold = Self.clampThreshold(minimumKeyConfidence)
        self.energyThreshold = Self.clampThreshold(minimumEnergyConfidence)
    }

    private static func clampThreshold(_ value: Double) -> Double {
        let finite = value.isFinite ? value : 1
        return min(max(finite, 0), 1)
    }
}

/// Strategy selected by ``AutoMixPlanner``.
public enum AutoMixStrategy: String, Codable, Sendable, Equatable {
    /// Equal-power crossfade placed on an outgoing beat and ending naturally.
    case beatAlignedCrossfade
    /// Existing configured crossfade fallback; no AutoMix timing override.
    case configuredCrossfade
}

/// First rule that prevented a beat-aligned AutoMix plan.
public enum AutoMixFallbackReason: String, Codable, Sendable, Equatable {
    /// Outgoing track analysis was not supplied.
    case missingOutgoingAnalysis
    /// Incoming track analysis was not supplied.
    case missingIncomingAnalysis
    /// One analysis uses an algorithm version other than the current version.
    case staleAnalysisVersion
    /// Outgoing or incoming tempo confidence is below the threshold.
    case lowTempoConfidence
    /// Outgoing or incoming key confidence is below the threshold.
    case lowKeyConfidence
    /// Outgoing or incoming energy confidence is below the threshold.
    case lowEnergyConfidence
    /// Outgoing or incoming analysis has no beat grid.
    case missingBeatGrid
    /// The two estimated keys are not in the conservative compatible table.
    case incompatibleKey
    /// Outgoing duration is unknown, non-finite, or not positive.
    case unsupportedDuration
    /// No outgoing beat can produce an overlap within `1...12` seconds.
    case noAlignedBeat
}

/// Deterministic inputs for one AutoMix planning decision.
public struct AutoMixPlanningInput: Sendable, Equatable {
    /// Advisory analysis for the outgoing track, if available.
    public var outgoingAnalysis: TrackAnalysis?
    /// Advisory analysis for the incoming track, if available.
    public var incomingAnalysis: TrackAnalysis?
    /// Outgoing track duration in seconds; finite positive values are required.
    public var outgoingDuration: TimeInterval
    /// Current playhead position in seconds on the outgoing track.
    public var currentTime: TimeInterval
    /// Configured crossfade fallback seconds; clamped to `1...12`, default `6`.
    public var configuredCrossfadeSeconds: Int

    /// Creates planning input. Missing analyses are allowed and trigger a
    /// configured-crossfade fallback.
    public init(
        outgoingAnalysis: TrackAnalysis? = nil,
        incomingAnalysis: TrackAnalysis? = nil,
        outgoingDuration: TimeInterval,
        currentTime: TimeInterval = 0,
        configuredCrossfadeSeconds: Int = DabMixConfiguration.defaultCrossfadeSeconds
    ) {
        self.outgoingAnalysis = outgoingAnalysis
        self.incomingAnalysis = incomingAnalysis
        self.outgoingDuration = outgoingDuration
        self.currentTime = currentTime
        self.configuredCrossfadeSeconds = configuredCrossfadeSeconds
    }
}

/// Deterministic advisory transition plan.
///
/// A `.beatAlignedCrossfade` plan carries an outgoing-timeline start and a
/// continuous effective duration in `1...12` seconds. A `.configuredCrossfade`
/// plan has no timing override, zero confidence, and a ``fallbackReason``; it
/// delegates to the existing configured crossfade path.
public struct AutoMixPlan: Sendable, Equatable {
    /// Selected planning strategy.
    public let strategy: AutoMixStrategy
    /// Configured fallback crossfade duration in whole seconds, clamped `1...12`.
    public let crossfadeSeconds: Int
    /// Outgoing-track start time in seconds, or `nil` on configured fallback.
    public let startTime: TimeInterval?
    /// Effective overlap duration in seconds (`1...12`), or `nil` on fallback.
    public let duration: TimeInterval?
    /// Conservative planning confidence in `0...1`; `0` on fallback.
    public let confidence: Double
    /// Reason for configured fallback, or `nil` for an accepted plan.
    public let fallbackReason: AutoMixFallbackReason?
    /// Algorithm version of the supplied outgoing analysis, if present.
    public let outgoingAlgorithmVersion: String?
    /// Algorithm version of the supplied incoming analysis, if present.
    public let incomingAlgorithmVersion: String?

    init(
        strategy: AutoMixStrategy,
        crossfadeSeconds: Int,
        startTime: TimeInterval?,
        duration: TimeInterval?,
        confidence: Double,
        fallbackReason: AutoMixFallbackReason?,
        outgoingAlgorithmVersion: String?,
        incomingAlgorithmVersion: String?
    ) {
        self.strategy = strategy
        self.crossfadeSeconds = crossfadeSeconds
        self.startTime = startTime
        self.duration = duration
        self.confidence = confidence
        self.fallbackReason = fallbackReason
        self.outgoingAlgorithmVersion = outgoingAlgorithmVersion
        self.incomingAlgorithmVersion = incomingAlgorithmVersion
    }
}

/// Pure, synchronous, deterministic AutoMix planner.
///
/// The planner consumes completed advisory ``TrackAnalysis`` values and
/// playback context. It never decodes audio, invokes ``TrackAnalyzer``, touches
/// caches, runs on the render path, or calls a service. Missing, stale,
/// low-confidence, or incompatible evidence falls back to the configured
/// crossfade contract described in `docs/interface.md` §9.
public struct AutoMixPlanner: Sendable {
    private let configuration: AutoMixConfiguration

    /// Creates a planner with confidence thresholds.
    public init(configuration: AutoMixConfiguration = AutoMixConfiguration()) {
        self.configuration = configuration
    }

    /// Produces a deterministic plan for one outgoing/incoming pair.
    public func plan(_ input: AutoMixPlanningInput) -> AutoMixPlan {
        let configuredSeconds = DabMixConfiguration.clampCrossfadeSeconds(
            input.configuredCrossfadeSeconds
        )
        let outgoingVersion = input.outgoingAnalysis?.algorithmVersion
        let incomingVersion = input.incomingAnalysis?.algorithmVersion

        func fallback(_ reason: AutoMixFallbackReason) -> AutoMixPlan {
            AutoMixPlan(
                strategy: .configuredCrossfade,
                crossfadeSeconds: configuredSeconds,
                startTime: nil,
                duration: nil,
                confidence: 0,
                fallbackReason: reason,
                outgoingAlgorithmVersion: outgoingVersion,
                incomingAlgorithmVersion: incomingVersion
            )
        }

        guard let outgoing = input.outgoingAnalysis else {
            return fallback(.missingOutgoingAnalysis)
        }
        guard let incoming = input.incomingAnalysis else {
            return fallback(.missingIncomingAnalysis)
        }
        guard outgoing.algorithmVersion == TrackAnalysisAlgorithm.version,
              incoming.algorithmVersion == TrackAnalysisAlgorithm.version else {
            return fallback(.staleAnalysisVersion)
        }
        guard outgoing.tempo.confidence >= configuration.minimumTempoConfidence,
              incoming.tempo.confidence >= configuration.minimumTempoConfidence else {
            return fallback(.lowTempoConfidence)
        }
        guard outgoing.key.confidence >= configuration.minimumKeyConfidence,
              incoming.key.confidence >= configuration.minimumKeyConfidence else {
            return fallback(.lowKeyConfidence)
        }
        guard outgoing.energy.confidence >= configuration.minimumEnergyConfidence,
              incoming.energy.confidence >= configuration.minimumEnergyConfidence else {
            return fallback(.lowEnergyConfidence)
        }
        guard !outgoing.tempo.beatTimes.isEmpty,
              !incoming.tempo.beatTimes.isEmpty else {
            return fallback(.missingBeatGrid)
        }
        guard Self.keysAreCompatible(outgoing.key, incoming.key) else {
            return fallback(.incompatibleKey)
        }
        let duration = input.outgoingDuration
        guard duration.isFinite, duration > 0 else {
            return fallback(.unsupportedDuration)
        }

        let currentTime = input.currentTime.isFinite ? max(0, input.currentTime) : 0
        let desiredStart = duration - Double(configuredSeconds)
        var bestTime: TimeInterval?
        var bestDistance = Double.infinity
        for beat in outgoing.tempo.beatTimes {
            guard beat.isFinite, beat >= currentTime else { continue }
            let overlap = duration - beat
            guard overlap >= 1, overlap <= 12 else { continue }
            let distance = abs(beat - desiredStart)
            if distance < bestDistance
                || (distance == bestDistance && beat > (bestTime ?? -Double.infinity)) {
                bestDistance = distance
                bestTime = beat
            }
        }
        guard let startTime = bestTime else {
            return fallback(.noAlignedBeat)
        }
        let overlap = duration - startTime
        let confidence = min(
            outgoing.tempo.confidence,
            outgoing.key.confidence,
            outgoing.energy.confidence,
            incoming.tempo.confidence,
            incoming.key.confidence,
            incoming.energy.confidence
        )
        return AutoMixPlan(
            strategy: .beatAlignedCrossfade,
            crossfadeSeconds: configuredSeconds,
            startTime: startTime,
            duration: overlap,
            confidence: confidence,
            fallbackReason: nil,
            outgoingAlgorithmVersion: outgoingVersion,
            incomingAlgorithmVersion: incomingVersion
        )
    }

    static func keysAreCompatible(_ outgoing: KeyEstimate, _ incoming: KeyEstimate) -> Bool {
        let outgoingTonic = outgoing.tonic.rawValue
        let incomingTonic = incoming.tonic.rawValue
        if outgoingTonic == incomingTonic { return true }
        let difference = (outgoingTonic - incomingTonic + 12) % 12
        if outgoing.mode == incoming.mode, difference == 5 || difference == 7 {
            return true
        }
        if outgoing.mode == .major, incoming.mode == .minor {
            return (outgoingTonic - incomingTonic + 12) % 12 == 3
        }
        if outgoing.mode == .minor, incoming.mode == .major {
            return (incomingTonic - outgoingTonic + 12) % 12 == 3
        }
        return false
    }
}
