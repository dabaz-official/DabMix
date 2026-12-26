import Foundation

/// Policy configuration for ``BeatMatchPlanner``.
///
/// `maximumTempoAdjustment` bounds how far the incoming deck's rate may differ
/// from `1.0`. It is clamped to `0...0.5`; non-finite input becomes `0`.
/// `fallback` configures the layered AutoMix planner used when beat matching
/// cannot be planned.
public struct BeatMatchConfiguration: Sendable, Equatable {
    /// Default allowed incoming-rate adjustment (±8%).
    public static let defaultMaximumTempoAdjustment = 0.08
    /// Default post-transition rate-recovery window (disabled).
    public static let defaultRateRecoveryDuration = 0.0
    /// Allowed range for the requested recovery window in seconds.
    public static let rateRecoveryDurationRange = 0.0...12.0

    private var maximumAdjustmentStorage: Double
    private var rateRecoveryDurationStorage: Double

    /// Maximum absolute fractional adjustment allowed for the incoming rate.
    public var maximumTempoAdjustment: Double {
        get { maximumAdjustmentStorage }
        set { maximumAdjustmentStorage = Self.clampAdjustment(newValue) }
    }

    /// AutoMix configuration used to produce the always-present fallback plan.
    public var fallback: AutoMixConfiguration

    /// Requested post-transition linear rate-recovery window in seconds.
    ///
    /// Clamped to `rateRecoveryDurationRange` (`0...12`); non-finite input
    /// becomes `0` (disabled). `0` preserves the existing abrupt restore at
    /// the transition end frame. Effective duration may be shortened by
    /// ``BeatMatchPlanner`` to fit remaining incoming media.
    public var rateRecoveryDuration: TimeInterval {
        get { rateRecoveryDurationStorage }
        set { rateRecoveryDurationStorage = Self.clampRecovery(newValue) }
    }

    /// Creates beat-match planning configuration.
    public init(
        maximumTempoAdjustment: Double = BeatMatchConfiguration.defaultMaximumTempoAdjustment,
        fallback: AutoMixConfiguration = AutoMixConfiguration(),
        rateRecoveryDuration: TimeInterval = BeatMatchConfiguration.defaultRateRecoveryDuration
    ) {
        self.maximumAdjustmentStorage = Self.clampAdjustment(maximumTempoAdjustment)
        self.fallback = fallback
        self.rateRecoveryDurationStorage = Self.clampRecovery(rateRecoveryDuration)
    }

    private static func clampAdjustment(_ value: Double) -> Double {
        guard value.isFinite else { return 0 }
        return min(max(value, 0), 0.5)
    }

    private static func clampRecovery(_ value: Double) -> Double {
        guard value.isFinite else { return 0 }
        return min(
            max(value, rateRecoveryDurationRange.lowerBound),
            rateRecoveryDurationRange.upperBound
        )
    }
}

/// Strategy selected by ``BeatMatchPlanner``.
public enum BeatMatchStrategy: String, Codable, Sendable, Equatable {
    /// Apply the incoming deck tempo ratio during an equal-power crossfade.
    case beatMatchedCrossfade
    /// Use `fallbackPlan` only; no beat-match rate is applied.
    case fallback
}

/// First rule that prevented a beat-matched plan.
public enum BeatMatchFallbackReason: String, Codable, Sendable, Equatable {
    /// The AutoMix fallback plan is configured-crossfade rather than
    /// beat-aligned; inspect `fallbackPlan.fallbackReason` for the underlying
    /// AutoMix reason.
    case autoMixFallback
    /// Outgoing or incoming tempo BPM is missing, non-finite, or non-positive.
    case invalidTempo
    /// `outgoingBPM / incomingBPM` exceeds the configured adjustment window.
    case tempoAdjustmentOutOfRange
    /// Incoming media duration is unknown, non-finite, or non-positive.
    case unsupportedIncomingDuration
    /// No outgoing/incoming beat pair produces a valid overlap schedule.
    case noAlignedBeatPair
    /// Geometric beat pairs exist, but none has enough incoming media coverage.
    case insufficientIncomingDuration
}

/// Deterministic inputs for one beat-match planning decision.
public struct BeatMatchPlanningInput: Sendable, Equatable {
    /// Advisory analysis for the outgoing track, if available.
    public var outgoingAnalysis: TrackAnalysis?
    /// Advisory analysis for the incoming track, if available.
    public var incomingAnalysis: TrackAnalysis?
    /// Outgoing track duration in seconds.
    public var outgoingDuration: TimeInterval
    /// Incoming media duration in seconds; unknown/non-positive values force a
    /// fallback because media coverage cannot be verified.
    public var incomingDuration: TimeInterval?
    /// Current playhead position in seconds on the outgoing track.
    public var currentTime: TimeInterval
    /// Configured crossfade fallback seconds; clamped `1...12`, default `6`.
    public var configuredCrossfadeSeconds: Int

    /// Creates beat-match planning input.
    public init(
        outgoingAnalysis: TrackAnalysis? = nil,
        incomingAnalysis: TrackAnalysis? = nil,
        outgoingDuration: TimeInterval,
        incomingDuration: TimeInterval? = nil,
        currentTime: TimeInterval = 0,
        configuredCrossfadeSeconds: Int = DabMixConfiguration.defaultCrossfadeSeconds
    ) {
        self.outgoingAnalysis = outgoingAnalysis
        self.incomingAnalysis = incomingAnalysis
        self.outgoingDuration = outgoingDuration
        self.incomingDuration = incomingDuration
        self.currentTime = currentTime
        self.configuredCrossfadeSeconds = configuredCrossfadeSeconds
    }
}

/// Deterministic layered transition plan: beat-matched crossfade or fallback.
///
/// `fallbackPlan` is always the AutoMix plan for the same inputs. When
/// `strategy == .fallback`, rates/start/duration are `nil`, `confidence` is
/// `0`, and `fallbackPlan` selects AutoMix beat-aligned or configured
/// crossfade behavior.
public struct BeatMatchPlan: Sendable, Equatable {
    /// Selected planning strategy.
    public let strategy: BeatMatchStrategy
    /// Outgoing deck rate (`1.0` for an accepted plan), or `nil` on fallback.
    public let outgoingPlaybackRate: Double?
    /// Incoming deck rate (`outgoingBPM / incomingBPM`), or `nil` on fallback.
    public let incomingPlaybackRate: Double?
    /// Outgoing-track start time in seconds, or `nil` on fallback.
    public let startTime: TimeInterval?
    /// Effective overlap duration in seconds, or `nil` on fallback.
    public let duration: TimeInterval?
    /// Accepted: `fallbackPlan.confidence`; fallback: `0`.
    public let confidence: Double
    /// First rule that prevented beat matching, or `nil` when accepted.
    public let fallbackReason: BeatMatchFallbackReason?
    /// Always-present AutoMix plan for the same inputs; used on fallback or if
    /// the player cannot apply rate scheduling.
    public let fallbackPlan: AutoMixPlan
    /// Effective post-transition rate-recovery window in seconds for an
    /// accepted beat-matched plan, or `nil` when recovery is disabled,
    /// unnecessary (rate already `1.0`), unavailable (fallback/insufficient
    /// media), or clamped to zero.
    public let rateRecoveryDuration: TimeInterval?

    init(
        strategy: BeatMatchStrategy,
        outgoingPlaybackRate: Double?,
        incomingPlaybackRate: Double?,
        startTime: TimeInterval?,
        duration: TimeInterval?,
        confidence: Double,
        fallbackReason: BeatMatchFallbackReason?,
        fallbackPlan: AutoMixPlan,
        rateRecoveryDuration: TimeInterval? = nil
    ) {
        self.strategy = strategy
        self.outgoingPlaybackRate = outgoingPlaybackRate
        self.incomingPlaybackRate = incomingPlaybackRate
        self.startTime = startTime
        self.duration = duration
        self.confidence = confidence
        self.fallbackReason = fallbackReason
        self.fallbackPlan = fallbackPlan
        self.rateRecoveryDuration = rateRecoveryDuration
    }
}

/// Pure, synchronous, deterministic beat-match planner.
///
/// The outgoing deck is anchored at native rate `1.0`; the incoming deck is
/// planned at `outgoingBPM / incomingBPM` within the configured adjustment
/// window. Incoming playback starts at media frame 0, and the chosen
/// outgoing/incoming beat pair aligns beats at the computed start time. Every
/// failure returns `.fallback` with the layered ``AutoMixPlan`` for the same
/// inputs. The planner performs no I/O, analysis, cache access, or audio work.
public struct BeatMatchPlanner: Sendable {
    private let configuration: BeatMatchConfiguration

    /// Creates a planner with the given adjustment and fallback thresholds.
    public init(configuration: BeatMatchConfiguration = BeatMatchConfiguration()) {
        self.configuration = configuration
    }

    /// Produces a deterministic beat-match or fallback plan.
    public func plan(_ input: BeatMatchPlanningInput) -> BeatMatchPlan {
        let fallbackPlan = AutoMixPlanner(configuration: configuration.fallback).plan(
            AutoMixPlanningInput(
                outgoingAnalysis: input.outgoingAnalysis,
                incomingAnalysis: input.incomingAnalysis,
                outgoingDuration: input.outgoingDuration,
                currentTime: input.currentTime,
                configuredCrossfadeSeconds: input.configuredCrossfadeSeconds
            )
        )

        func fallback(_ reason: BeatMatchFallbackReason) -> BeatMatchPlan {
            BeatMatchPlan(
                strategy: .fallback,
                outgoingPlaybackRate: nil,
                incomingPlaybackRate: nil,
                startTime: nil,
                duration: nil,
                confidence: 0,
                fallbackReason: reason,
                fallbackPlan: fallbackPlan
            )
        }

        guard fallbackPlan.strategy == .beatAlignedCrossfade else {
            return fallback(.autoMixFallback)
        }
        guard let outgoing = input.outgoingAnalysis,
              let incoming = input.incomingAnalysis else {
            return fallback(.autoMixFallback)
        }
        let outgoingBPM = outgoing.tempo.bpm
        let incomingBPM = incoming.tempo.bpm
        guard outgoingBPM.isFinite, outgoingBPM > 0,
              incomingBPM.isFinite, incomingBPM > 0 else {
            return fallback(.invalidTempo)
        }
        let incomingRate = outgoingBPM / incomingBPM
        let adjustment = configuration.maximumTempoAdjustment
        let minimumRate = 1 - adjustment
        let maximumRate = 1 + adjustment
        guard incomingRate.isFinite,
              incomingRate >= minimumRate,
              incomingRate <= maximumRate else {
            return fallback(.tempoAdjustmentOutOfRange)
        }
        guard let incomingDuration = input.incomingDuration,
              incomingDuration.isFinite,
              incomingDuration > 0 else {
            return fallback(.unsupportedIncomingDuration)
        }

        let outgoingDuration = input.outgoingDuration
        let currentTime = input.currentTime.isFinite ? max(0, input.currentTime) : 0
        let clampedConfigured = DabMixConfiguration.clampCrossfadeSeconds(
            input.configuredCrossfadeSeconds
        )
        let desiredStart = fallbackPlan.startTime
            ?? (outgoingDuration - Double(clampedConfigured))

        struct Candidate {
            let startTime: Double
            let duration: Double
            let outgoingBeat: Double
            let incomingBeat: Double
        }

        var geometric: [Candidate] = []
        for outgoingBeat in outgoing.tempo.beatTimes {
            guard outgoingBeat.isFinite,
                  outgoingBeat >= 0,
                  outgoingBeat < outgoingDuration else {
                continue
            }
            for incomingBeat in incoming.tempo.beatTimes {
                guard incomingBeat.isFinite, incomingBeat >= 0 else {
                    continue
                }
                let startTime = outgoingBeat - incomingBeat / incomingRate
                guard startTime >= currentTime, startTime >= 0 else {
                    continue
                }
                let duration = outgoingDuration - startTime
                guard duration >= 1, duration <= 12 else {
                    continue
                }
                geometric.append(Candidate(
                    startTime: startTime,
                    duration: duration,
                    outgoingBeat: outgoingBeat,
                    incomingBeat: incomingBeat
                ))
            }
        }
        guard !geometric.isEmpty else {
            return fallback(.noAlignedBeatPair)
        }
        let coverageEligible = geometric.filter { candidate in
            incomingRate * candidate.duration <= incomingDuration
        }
        guard !coverageEligible.isEmpty else {
            return fallback(.insufficientIncomingDuration)
        }

        var best = coverageEligible[0]
        for candidate in coverageEligible.dropFirst() {
            let candidateDistance = abs(candidate.startTime - desiredStart)
            let bestDistance = abs(best.startTime - desiredStart)
            if candidateDistance != bestDistance {
                if candidateDistance < bestDistance {
                    best = candidate
                }
                continue
            }
            if candidate.startTime != best.startTime {
                if candidate.startTime > best.startTime {
                    best = candidate
                }
                continue
            }
            if candidate.outgoingBeat != best.outgoingBeat {
                if candidate.outgoingBeat > best.outgoingBeat {
                    best = candidate
                }
                continue
            }
            if candidate.incomingBeat > best.incomingBeat {
                best = candidate
            }
        }

        let recoveryDuration: TimeInterval?
        if configuration.rateRecoveryDuration > 0, incomingRate != 1.0 {
            let availableMedia = max(
                0,
                incomingDuration - incomingRate * best.duration
            )
            let maxRecoveryDuration = availableMedia
                * 2 / (incomingRate + 1)
            let effective = min(
                configuration.rateRecoveryDuration,
                maxRecoveryDuration
            )
            recoveryDuration = effective.isFinite && effective > 0
                ? effective
                : nil
        } else {
            recoveryDuration = nil
        }

        return BeatMatchPlan(
            strategy: .beatMatchedCrossfade,
            outgoingPlaybackRate: 1.0,
            incomingPlaybackRate: incomingRate,
            startTime: best.startTime,
            duration: best.duration,
            confidence: fallbackPlan.confidence,
            fallbackReason: nil,
            fallbackPlan: fallbackPlan,
            rateRecoveryDuration: recoveryDuration
        )
    }
}
