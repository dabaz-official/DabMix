import Foundation
import XCTest
@testable import DabMix

final class BeatMatchPlannerTests: XCTestCase {
    private func makeAnalysis(
        key: String = "track",
        bpm: Double = 120,
        beatTimes: [TimeInterval] = [24],
        tempoConfidence: Double = 1,
        keyConfidence: Double = 1,
        energyConfidence: Double = 1,
        tonic: PitchClass = .c,
        mode: KeyMode = .major,
        duration: TimeInterval = 30
    ) -> TrackAnalysis {
        TrackAnalysis(
            contentKey: key,
            duration: duration,
            sampleRate: 8_000,
            tempo: TempoEstimate(
                bpm: bpm,
                confidence: tempoConfidence,
                beatTimes: beatTimes
            ),
            key: KeyEstimate(
                tonic: tonic,
                mode: mode,
                confidence: keyConfidence
            ),
            energy: EnergyEstimate(
                averageRMS: 0.2,
                peak: 0.5,
                confidence: energyConfidence,
                samples: []
            ),
            cuePoints: []
        )
    }

    private func makeInput(
        outgoing: TrackAnalysis? = nil,
        incoming: TrackAnalysis? = nil,
        outgoingDuration: TimeInterval = 30,
        incomingDuration: TimeInterval? = 10,
        currentTime: TimeInterval = 0,
        configuredSeconds: Int = 6
    ) -> BeatMatchPlanningInput {
        BeatMatchPlanningInput(
            outgoingAnalysis: outgoing ?? makeAnalysis(key: "out"),
            incomingAnalysis: incoming ?? makeAnalysis(
                key: "in",
                beatTimes: [0]
            ),
            outgoingDuration: outgoingDuration,
            incomingDuration: incomingDuration,
            currentTime: currentTime,
            configuredCrossfadeSeconds: configuredSeconds
        )
    }

    func testAutoMixFallbackLayersIntoBeatMatchFallback() {
        let planner = BeatMatchPlanner()
        let outgoing = makeAnalysis(key: "out")

        let missing = planner.plan(BeatMatchPlanningInput(
            outgoingAnalysis: outgoing,
            incomingAnalysis: nil,
            outgoingDuration: 30,
            incomingDuration: 10
        ))
        XCTAssertEqual(missing.strategy, .fallback)
        XCTAssertEqual(missing.fallbackReason, .autoMixFallback)
        XCTAssertNil(missing.outgoingPlaybackRate)
        XCTAssertNil(missing.incomingPlaybackRate)
        XCTAssertNil(missing.startTime)
        XCTAssertNil(missing.duration)
        XCTAssertEqual(missing.confidence, 0)
        XCTAssertEqual(missing.fallbackPlan.strategy, .configuredCrossfade)
        XCTAssertEqual(missing.fallbackPlan.fallbackReason, .missingIncomingAnalysis)

        let lowTempo = makeAnalysis(key: "in", beatTimes: [0], tempoConfidence: 0.2)
        let lowTempoPlan = planner.plan(BeatMatchPlanningInput(
            outgoingAnalysis: outgoing,
            incomingAnalysis: lowTempo,
            outgoingDuration: 30,
            incomingDuration: 10
        ))
        XCTAssertEqual(lowTempoPlan.fallbackReason, .autoMixFallback)
        XCTAssertEqual(lowTempoPlan.fallbackPlan.fallbackReason, .lowTempoConfidence)

        let incompatible = makeAnalysis(key: "in", beatTimes: [0], tonic: .d, mode: .major)
        let incompatiblePlan = planner.plan(BeatMatchPlanningInput(
            outgoingAnalysis: outgoing,
            incomingAnalysis: incompatible,
            outgoingDuration: 30,
            incomingDuration: 10
        ))
        XCTAssertEqual(incompatiblePlan.fallbackReason, .autoMixFallback)
        XCTAssertEqual(incompatiblePlan.fallbackPlan.fallbackReason, .incompatibleKey)

        // Fallback AutoMix thresholds are used by the beat-match planner.
        let strict = BeatMatchPlanner(configuration: BeatMatchConfiguration(
            fallback: AutoMixConfiguration(minimumTempoConfidence: 0.95)
        ))
        let moderate = makeAnalysis(key: "in", beatTimes: [0], tempoConfidence: 0.8)
        let strictPlan = strict.plan(BeatMatchPlanningInput(
            outgoingAnalysis: outgoing,
            incomingAnalysis: moderate,
            outgoingDuration: 30,
            incomingDuration: 10
        ))
        XCTAssertEqual(strictPlan.fallbackReason, .autoMixFallback)
        XCTAssertEqual(strictPlan.fallbackPlan.fallbackReason, .lowTempoConfidence)
    }

    func testInvalidTempoAndAdjustmentRangeFallbacks() {
        let planner = BeatMatchPlanner()
        let zeroBPM = makeAnalysis(key: "out", bpm: 0)
        let invalid = planner.plan(makeInput(outgoing: zeroBPM))
        XCTAssertEqual(invalid.strategy, .fallback)
        XCTAssertEqual(invalid.fallbackReason, .invalidTempo)
        XCTAssertEqual(invalid.confidence, 0)
        XCTAssertEqual(invalid.fallbackPlan.strategy, .beatAlignedCrossfade)

        let nonFiniteBPM = makeAnalysis(key: "in", bpm: .nan, beatTimes: [0])
        let invalidIncoming = planner.plan(makeInput(incoming: nonFiniteBPM))
        XCTAssertEqual(invalidIncoming.fallbackReason, .invalidTempo)

        // Default ±8% window.
        let slightlyFast = makeAnalysis(key: "in", bpm: 120 / 1.08, beatTimes: [0])
        XCTAssertEqual(
            planner.plan(makeInput(incoming: slightlyFast)).strategy,
            .beatMatchedCrossfade
        )
        let tooFast = makeAnalysis(key: "in", bpm: 120 / 1.0801, beatTimes: [0])
        XCTAssertEqual(
            planner.plan(makeInput(incoming: tooFast)).fallbackReason,
            .tempoAdjustmentOutOfRange
        )
        let tooSlow = makeAnalysis(key: "in", bpm: 120 / 0.9199, beatTimes: [0])
        XCTAssertEqual(
            planner.plan(makeInput(incoming: tooSlow)).fallbackReason,
            .tempoAdjustmentOutOfRange
        )

        var config = BeatMatchConfiguration()
        config.maximumTempoAdjustment = 1
        XCTAssertEqual(config.maximumTempoAdjustment, 0.5)
        config.maximumTempoAdjustment = -1
        XCTAssertEqual(config.maximumTempoAdjustment, 0)
        config.maximumTempoAdjustment = .nan
        XCTAssertEqual(config.maximumTempoAdjustment, 0)
        config.maximumTempoAdjustment = .infinity
        XCTAssertEqual(config.maximumTempoAdjustment, 0)
        let zeroAdjustment = BeatMatchPlanner(configuration: config)
        let ratio105 = makeAnalysis(key: "in", bpm: 120 / 1.05, beatTimes: [0])
        XCTAssertEqual(
            zeroAdjustment.plan(makeInput(incoming: ratio105)).fallbackReason,
            .tempoAdjustmentOutOfRange
        )
        let exactUnit = BeatMatchPlanner(configuration: BeatMatchConfiguration(maximumTempoAdjustment: 0))
        XCTAssertEqual(
            exactUnit.plan(makeInput()).strategy,
            .beatMatchedCrossfade
        )
        let wide = BeatMatchPlanner(configuration: BeatMatchConfiguration(maximumTempoAdjustment: 0.5))
        let ratio14 = makeAnalysis(key: "in", bpm: 120 / 1.4, beatTimes: [0])
        XCTAssertEqual(
            wide.plan(makeInput(incoming: ratio14)).strategy,
            .beatMatchedCrossfade
        )
    }

    func testIncomingDurationAndCoverageFallbacks() {
        let planner = BeatMatchPlanner()
        let outgoing = makeAnalysis(key: "out")
        let incoming = makeAnalysis(key: "in", beatTimes: [0])

        for duration in [nil, 0.0, -1.0, Double.nan, Double.infinity] as [TimeInterval?] {
            let plan = planner.plan(makeInput(
                outgoing: outgoing,
                incoming: incoming,
                incomingDuration: duration
            ))
            XCTAssertEqual(plan.strategy, .fallback)
            XCTAssertEqual(plan.fallbackReason, .unsupportedIncomingDuration)
            XCTAssertEqual(plan.fallbackPlan.strategy, .beatAlignedCrossfade)
        }

        // Geometric pair exists (start 24, duration 6) but media is too short.
        let insufficient = planner.plan(makeInput(
            outgoing: outgoing,
            incoming: incoming,
            incomingDuration: 5.99
        ))
        XCTAssertEqual(insufficient.fallbackReason, .insufficientIncomingDuration)
        XCTAssertEqual(insufficient.fallbackPlan.strategy, .beatAlignedCrossfade)

        let exactCoverage = planner.plan(makeInput(
            outgoing: outgoing,
            incoming: incoming,
            incomingDuration: 6.0
        ))
        XCTAssertEqual(exactCoverage.strategy, .beatMatchedCrossfade)
    }

    func testPairGeometryCurrentTimeAndNoAlignedBeatFallback() {
        let planner = BeatMatchPlanner()
        let outgoing = makeAnalysis(key: "out", beatTimes: [24])

        let geometryIncoming = makeAnalysis(key: "in", beatTimes: [20])
        let noPair = planner.plan(makeInput(
            outgoing: outgoing,
            incoming: geometryIncoming,
            currentTime: 23
        ))
        XCTAssertEqual(noPair.strategy, .fallback)
        XCTAssertEqual(noPair.fallbackReason, .noAlignedBeatPair)
        XCTAssertEqual(noPair.fallbackPlan.strategy, .beatAlignedCrossfade)

        let outgoingLate = makeAnalysis(key: "out", beatTimes: [24, 29.5])
        let durationInvalid = planner.plan(makeInput(
            outgoing: outgoingLate,
            incoming: makeAnalysis(key: "in", beatTimes: [20.0])
        ))
        XCTAssertEqual(durationInvalid.strategy, .fallback)
        XCTAssertEqual(durationInvalid.fallbackReason, .noAlignedBeatPair)

        // Incoming beat shifts the start so b_in / rate aligns with b_out.
        let phasedIncoming = makeAnalysis(key: "in", beatTimes: [0.25])
        let phased = planner.plan(makeInput(
            outgoing: outgoing,
            incoming: phasedIncoming,
            incomingDuration: 10
        ))
        XCTAssertEqual(phased.strategy, .beatMatchedCrossfade)
        XCTAssertEqual(phased.startTime ?? -1, 23.75, accuracy: 1e-12)
        XCTAssertEqual(phased.duration ?? -1, 6.25, accuracy: 1e-12)
        XCTAssertEqual(phased.incomingPlaybackRate ?? -1, 1.0, accuracy: 1e-12)
    }

    func testPairSelectionUsesDesiredStartTieBreakAndCoverageFilter() {
        let planner = BeatMatchPlanner()
        let incoming = makeAnalysis(key: "in", beatTimes: [0])

        // desiredStart is fallback AutoMix start (24). Both 23 and 25 are
        // one second away; tie chooses the later start time (25).
        let tieOutgoing = makeAnalysis(key: "out", beatTimes: [23, 25])
        let tiePlan = planner.plan(makeInput(
            outgoing: tieOutgoing,
            incoming: incoming,
            incomingDuration: 10
        ))
        XCTAssertEqual(tiePlan.strategy, .beatMatchedCrossfade)
        XCTAssertEqual(tiePlan.startTime, 25)
        XCTAssertEqual(tiePlan.duration, 5)

        // Equal start times from (24, 0) and (24.5, 0.5); later outgoing beat
        // breaks the tie.
        let multiIncoming = makeAnalysis(key: "in", beatTimes: [0, 0.5])
        let multiOutgoing = makeAnalysis(key: "out", beatTimes: [24, 24.5])
        let multiPlan = planner.plan(makeInput(
            outgoing: multiOutgoing,
            incoming: multiIncoming,
            incomingDuration: 10
        ))
        XCTAssertEqual(multiPlan.strategy, .beatMatchedCrossfade)
        XCTAssertEqual(multiPlan.startTime ?? -1, 24.0, accuracy: 1e-12)
        XCTAssertEqual(multiPlan.duration ?? -1, 6.0, accuracy: 1e-12)

        // Coverage filter removes start 23/duration 7, leaving 24/duration 6.
        let coverageOutgoing = makeAnalysis(key: "out", beatTimes: [23, 24])
        let coveragePlan = planner.plan(makeInput(
            outgoing: coverageOutgoing,
            incoming: incoming,
            incomingDuration: 6.0
        ))
        XCTAssertEqual(coveragePlan.strategy, .beatMatchedCrossfade)
        XCTAssertEqual(coveragePlan.startTime, 24)
        XCTAssertEqual(coveragePlan.duration, 6)

        // Current time filters out the earlier beat before selection.
        let currentOutgoing = makeAnalysis(key: "out", beatTimes: [24, 25])
        let currentPlan = planner.plan(makeInput(
            outgoing: currentOutgoing,
            incoming: incoming,
            incomingDuration: 10,
            currentTime: 24.5
        ))
        XCTAssertEqual(currentPlan.startTime, 25)
        XCTAssertEqual(currentPlan.duration, 5)
    }

    func testAcceptedPlanRatesConfidenceFallbackPlanAndDeterminism() {
        let outgoing = makeAnalysis(
            key: "out",
            bpm: 120,
            beatTimes: [24],
            tempoConfidence: 0.9,
            keyConfidence: 0.8,
            energyConfidence: 0.7
        )
        let incoming = makeAnalysis(
            key: "in",
            bpm: 120 / 1.05,
            beatTimes: [0],
            tempoConfidence: 0.85,
            keyConfidence: 0.75,
            energyConfidence: 0.65
        )
        let planner = BeatMatchPlanner()
        let input = makeInput(
            outgoing: outgoing,
            incoming: incoming,
            incomingDuration: 10
        )

        let first = planner.plan(input)
        let second = planner.plan(input)
        XCTAssertEqual(first, second)
        XCTAssertEqual(first.strategy, .beatMatchedCrossfade)
        XCTAssertNil(first.fallbackReason)
        XCTAssertEqual(first.outgoingPlaybackRate, 1.0)
        XCTAssertEqual(first.incomingPlaybackRate ?? -1, 1.05, accuracy: 1e-12)
        XCTAssertEqual(first.startTime, 24)
        XCTAssertEqual(first.duration ?? -1, 6.0, accuracy: 1e-12)
        XCTAssertEqual(first.confidence, 0.65, accuracy: 1e-12)
        XCTAssertEqual(first.fallbackPlan.strategy, .beatAlignedCrossfade)
        XCTAssertEqual(first.fallbackPlan.startTime, 24)
        XCTAssertEqual(first.fallbackPlan.duration ?? -1, 6.0, accuracy: 1e-12)
        XCTAssertEqual(first.fallbackPlan.confidence, 0.65, accuracy: 1e-12)
        XCTAssertEqual(first.fallbackPlan.outgoingAlgorithmVersion, TrackAnalysisAlgorithm.version)
        XCTAssertEqual(first.fallbackPlan.incomingAlgorithmVersion, TrackAnalysisAlgorithm.version)

        // Priority: invalid tempo beats unsupported incoming duration.
        let invalidTempo = makeAnalysis(key: "out", bpm: 0)
        let priority = planner.plan(makeInput(
            outgoing: invalidTempo,
            incoming: incoming,
            incomingDuration: nil
        ))
        XCTAssertEqual(priority.fallbackReason, .invalidTempo)
    }
}
