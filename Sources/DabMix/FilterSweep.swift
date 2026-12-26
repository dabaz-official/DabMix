import Foundation

/// Policy configuration for ``FilterSweepPlanner``.
///
/// `minimumCutoffHz` is the low-pass cutoff the filter sweeps reach at the
/// center boundary of the transition; it is clamped to
/// `minimumCutoffHzRange` and non-finite input becomes the default `300` Hz.
/// `minimumEnergyConfidence` gates filtering on advisory energy evidence,
/// clamped to `0...1`; non-finite input becomes `1` (the strict value).
public struct FilterSweepConfiguration: Sendable, Equatable {
    /// Default minimum low-pass cutoff in Hz.
    public static let defaultMinimumCutoffHz = 300.0
    /// Allowed range for the planned minimum cutoff in Hz.
    public static let minimumCutoffHzRange = 80.0...2_000.0
    /// Default minimum energy confidence for filter-sweep eligibility.
    public static let defaultMinimumEnergyConfidence = 0.5

    private var minimumCutoffStorage: Double
    private var minimumEnergyConfidenceStorage: Double

    /// Planned minimum low-pass cutoff in Hz, clamped to `80...2_000`.
    public var minimumCutoffHz: Double {
        get { minimumCutoffStorage }
        set { minimumCutoffStorage = Self.clampCutoff(newValue) }
    }

    /// Minimum energy confidence required for both analyses in `0...1`.
    public var minimumEnergyConfidence: Double {
        get { minimumEnergyConfidenceStorage }
        set {
            minimumEnergyConfidenceStorage = Self.clampConfidence(newValue)
        }
    }

    /// Creates filter-sweep planner configuration.
    public init(
        minimumCutoffHz: Double = FilterSweepConfiguration.defaultMinimumCutoffHz,
        minimumEnergyConfidence: Double = FilterSweepConfiguration.defaultMinimumEnergyConfidence
    ) {
        self.minimumCutoffStorage = Self.clampCutoff(minimumCutoffHz)
        self.minimumEnergyConfidenceStorage = Self.clampConfidence(
            minimumEnergyConfidence
        )
    }

    private static func clampCutoff(_ value: Double) -> Double {
        guard value.isFinite else { return defaultMinimumCutoffHz }
        return min(max(value, minimumCutoffHzRange.lowerBound),
                   minimumCutoffHzRange.upperBound)
    }

    private static func clampConfidence(_ value: Double) -> Double {
        let finite = value.isFinite ? value : 1
        return min(max(finite, 0), 1)
    }
}

/// Strategy selected by ``FilterSweepPlanner``.
public enum FilterSweepStrategy: String, Codable, Sendable, Equatable {
    /// Apply symmetric low-pass sweeps over the accepted smart transition.
    case lowPassSweep
    /// No filter sweep; run the underlying transition unmodified.
    case none
}

/// First rule that prevented a filter-sweep plan.
public enum FilterSweepFallbackReason: String, Codable, Sendable, Equatable {
    /// No base beat-match or AutoMix plan was supplied.
    case missingTransitionPlan
    /// The base plan has no accepted beat-matched/beat-aligned smart timing.
    case configuredCrossfadeFallback
    /// Outgoing or incoming analysis is missing.
    case missingAnalysis
    /// Either analysis uses a different algorithm version.
    case staleAnalysisVersion
    /// Either analysis energy confidence is below the configured threshold.
    case lowEnergyConfidence
    /// Either analysis lacks finite positive energy content.
    case noEnergyContent
    /// Base smart timing is non-finite, negative, or outside `1...12` seconds.
    case unsupportedTiming
    /// The planned start time is before the current playhead.
    case startTimePassed
}

/// Deterministic inputs for one filter-sweep planning decision.
public struct FilterSweepPlanningInput: Sendable, Equatable {
    /// Beat-match plan (including its layered AutoMix fallback), if available.
    /// When supplied, it is used exclusively as the base timing source.
    public var beatMatchPlan: BeatMatchPlan?
    /// AutoMix plan, used only when `beatMatchPlan` is absent.
    public var autoMixPlan: AutoMixPlan?
    /// Advisory analysis for the outgoing track, if available.
    public var outgoingAnalysis: TrackAnalysis?
    /// Advisory analysis for the incoming track, if available.
    public var incomingAnalysis: TrackAnalysis?
    /// Current playhead position in seconds on the outgoing track.
    public var currentTime: TimeInterval

    /// Creates filter-sweep planning input.
    public init(
        beatMatchPlan: BeatMatchPlan? = nil,
        autoMixPlan: AutoMixPlan? = nil,
        outgoingAnalysis: TrackAnalysis? = nil,
        incomingAnalysis: TrackAnalysis? = nil,
        currentTime: TimeInterval = 0
    ) {
        self.beatMatchPlan = beatMatchPlan
        self.autoMixPlan = autoMixPlan
        self.outgoingAnalysis = outgoingAnalysis
        self.incomingAnalysis = incomingAnalysis
        self.currentTime = currentTime
    }
}

/// Deterministic planned filter-sweep decision.
///
/// An accepted plan carries the timing of the base smart transition and the
/// minimum low-pass cutoff; the player derives the sample-rate-dependent open
/// cutoff. Fallback plans have `strategy == .none`, nil timing/cutoff, zero
/// confidence, and a fallback reason.
public struct FilterSweepPlan: Sendable, Equatable {
    /// Selected filter-sweep strategy.
    public let strategy: FilterSweepStrategy
    /// Outgoing-track transition start time in seconds, or `nil` on fallback.
    public let startTime: TimeInterval?
    /// Effective transition overlap duration in seconds, or `nil` on fallback.
    public let duration: TimeInterval?
    /// Planned minimum low-pass cutoff in Hz, or `nil` on fallback.
    public let minimumCutoffHz: Double?
    /// Conservative planning confidence in `0...1`; `0` on fallback.
    public let confidence: Double
    /// First rule that prevented filtering, or `nil` when accepted.
    public let fallbackReason: FilterSweepFallbackReason?
    /// Outgoing analysis algorithm version, when supplied.
    public let outgoingAlgorithmVersion: String?
    /// Incoming analysis algorithm version, when supplied.
    public let incomingAlgorithmVersion: String?

    init(
        strategy: FilterSweepStrategy,
        startTime: TimeInterval?,
        duration: TimeInterval?,
        minimumCutoffHz: Double?,
        confidence: Double,
        fallbackReason: FilterSweepFallbackReason?,
        outgoingAlgorithmVersion: String?,
        incomingAlgorithmVersion: String?
    ) {
        self.strategy = strategy
        self.startTime = startTime
        self.duration = duration
        self.minimumCutoffHz = minimumCutoffHz
        self.confidence = confidence
        self.fallbackReason = fallbackReason
        self.outgoingAlgorithmVersion = outgoingAlgorithmVersion
        self.incomingAlgorithmVersion = incomingAlgorithmVersion
    }
}

/// Pure, synchronous, deterministic filter-sweep planner.
///
/// The planner layers low-pass sweeps over an accepted beat-matched or
/// beat-aligned AutoMix transition using completed advisory analyses. It never
/// decodes audio, calls ``TrackAnalyzer``, accesses caches, or touches the
/// player/render path. Missing, stale, low-confidence, contentless, malformed,
/// or already-started base plans fall back to `.none` with a deterministic
/// reason.
public struct FilterSweepPlanner: Sendable {
    private let configuration: FilterSweepConfiguration

    /// Creates a planner with cutoff and energy-confidence configuration.
    public init(configuration: FilterSweepConfiguration = FilterSweepConfiguration()) {
        self.configuration = configuration
    }

    /// Produces a deterministic filter-sweep or fallback plan.
    public func plan(_ input: FilterSweepPlanningInput) -> FilterSweepPlan {
        let outgoingVersion = input.outgoingAnalysis?.algorithmVersion
        let incomingVersion = input.incomingAnalysis?.algorithmVersion

        func fallback(_ reason: FilterSweepFallbackReason) -> FilterSweepPlan {
            FilterSweepPlan(
                strategy: .none,
                startTime: nil,
                duration: nil,
                minimumCutoffHz: nil,
                confidence: 0,
                fallbackReason: reason,
                outgoingAlgorithmVersion: outgoingVersion,
                incomingAlgorithmVersion: incomingVersion
            )
        }

        let baseTiming: (start: TimeInterval, duration: TimeInterval, confidence: Double)
        if let beatPlan = input.beatMatchPlan {
            switch beatPlan.strategy {
            case .beatMatchedCrossfade:
                guard let start = beatPlan.startTime,
                      let duration = beatPlan.duration else {
                    return fallback(.configuredCrossfadeFallback)
                }
                baseTiming = (start, duration, beatPlan.confidence)
            case .fallback:
                let autoPlan = beatPlan.fallbackPlan
                guard autoPlan.strategy == .beatAlignedCrossfade,
                      let start = autoPlan.startTime,
                      let duration = autoPlan.duration else {
                    return fallback(.configuredCrossfadeFallback)
                }
                baseTiming = (start, duration, autoPlan.confidence)
            }
        } else if let autoPlan = input.autoMixPlan {
            guard autoPlan.strategy == .beatAlignedCrossfade,
                  let start = autoPlan.startTime,
                  let duration = autoPlan.duration else {
                return fallback(.configuredCrossfadeFallback)
            }
            baseTiming = (start, duration, autoPlan.confidence)
        } else {
            return fallback(.missingTransitionPlan)
        }

        guard let outgoing = input.outgoingAnalysis,
              let incoming = input.incomingAnalysis else {
            return fallback(.missingAnalysis)
        }
        guard outgoing.algorithmVersion == TrackAnalysisAlgorithm.version,
              incoming.algorithmVersion == TrackAnalysisAlgorithm.version else {
            return fallback(.staleAnalysisVersion)
        }
        guard outgoing.energy.confidence >= configuration.minimumEnergyConfidence,
              incoming.energy.confidence >= configuration.minimumEnergyConfidence else {
            return fallback(.lowEnergyConfidence)
        }
        let outgoingHasEnergy = outgoing.energy.peak.isFinite
            && outgoing.energy.averageRMS.isFinite
            && outgoing.energy.peak > 0
            && outgoing.energy.averageRMS > 0
        let incomingHasEnergy = incoming.energy.peak.isFinite
            && incoming.energy.averageRMS.isFinite
            && incoming.energy.peak > 0
            && incoming.energy.averageRMS > 0
        guard outgoingHasEnergy, incomingHasEnergy else {
            return fallback(.noEnergyContent)
        }
        guard baseTiming.start.isFinite,
              baseTiming.duration.isFinite,
              baseTiming.start >= 0,
              baseTiming.duration >= 1,
              baseTiming.duration <= 12 else {
            return fallback(.unsupportedTiming)
        }
        let currentTime = input.currentTime.isFinite ? max(0, input.currentTime) : 0
        guard baseTiming.start >= currentTime else {
            return fallback(.startTimePassed)
        }
        let confidence = min(
            max(
                min(
                    baseTiming.confidence,
                    outgoing.energy.confidence,
                    incoming.energy.confidence
                ),
                0
            ),
            1
        )
        return FilterSweepPlan(
            strategy: .lowPassSweep,
            startTime: baseTiming.start,
            duration: baseTiming.duration,
            minimumCutoffHz: configuration.minimumCutoffHz,
            confidence: confidence,
            fallbackReason: nil,
            outgoingAlgorithmVersion: outgoingVersion,
            incomingAlgorithmVersion: incomingVersion
        )
    }
}
