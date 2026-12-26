import Foundation
import XCTest
@testable import DabMix

final class RateRecoveryTests: XCTestCase {
    private func makeAnalysis(
        key: String = "track",
        version: String = TrackAnalysisAlgorithm.version,
        duration: TimeInterval = 20,
        bpm: Double = 120,
        beatTimes: [TimeInterval] = [24],
        tempoConfidence: Double = 1,
        keyConfidence: Double = 1,
        energyConfidence: Double = 1
    ) -> TrackAnalysis {
        TrackAnalysis(
            algorithmVersion: version,
            contentKey: key,
            duration: duration,
            sampleRate: 8_000,
            tempo: TempoEstimate(
                bpm: bpm,
                confidence: tempoConfidence,
                beatTimes: beatTimes
            ),
            key: KeyEstimate(tonic: .c, mode: .major, confidence: keyConfidence),
            energy: EnergyEstimate(
                averageRMS: 0.2,
                peak: 0.4,
                confidence: energyConfidence,
                samples: []
            ),
            cuePoints: []
        )
    }

    private func makeInput(
        outgoingDuration: TimeInterval = 30,
        incomingDuration: TimeInterval? = 20,
        outgoingBPM: Double = 126,
        incomingBPM: Double = 120,
        configuredSeconds: Int = 6
    ) -> BeatMatchPlanningInput {
        BeatMatchPlanningInput(
            outgoingAnalysis: makeAnalysis(
                key: "out",
                duration: outgoingDuration,
                bpm: outgoingBPM,
                beatTimes: [24]
            ),
            incomingAnalysis: makeAnalysis(
                key: "in",
                duration: incomingDuration ?? 20,
                bpm: incomingBPM,
                beatTimes: [0]
            ),
            outgoingDuration: outgoingDuration,
            incomingDuration: incomingDuration,
            configuredCrossfadeSeconds: configuredSeconds
        )
    }

    func testRecoveryDisabledByDefaultAndConfigurationClamps() {
        let defaultPlan = BeatMatchPlanner().plan(makeInput())
        XCTAssertEqual(defaultPlan.strategy, .beatMatchedCrossfade)
        XCTAssertNil(defaultPlan.rateRecoveryDuration)

        var config = BeatMatchConfiguration()
        XCTAssertEqual(config.rateRecoveryDuration, 0)
        XCTAssertEqual(BeatMatchConfiguration.defaultRateRecoveryDuration, 0)
        XCTAssertEqual(BeatMatchConfiguration.rateRecoveryDurationRange, 0.0...12.0)

        config.rateRecoveryDuration = -2
        XCTAssertEqual(config.rateRecoveryDuration, 0)
        config.rateRecoveryDuration = 20
        XCTAssertEqual(config.rateRecoveryDuration, 12)
        config.rateRecoveryDuration = .nan
        XCTAssertEqual(config.rateRecoveryDuration, 0)
        config.rateRecoveryDuration = .infinity
        XCTAssertEqual(config.rateRecoveryDuration, 0)

        let custom = BeatMatchConfiguration(rateRecoveryDuration: 10)
        XCTAssertEqual(custom.rateRecoveryDuration, 10)
        XCTAssertEqual(custom.maximumTempoAdjustment, 0.08)
    }

    func testAcceptedBeatMatchCarriesEffectiveRecoveryAndClampsToMedia() {
        let planner = BeatMatchPlanner(
            configuration: BeatMatchConfiguration(rateRecoveryDuration: 2)
        )
        let plan = planner.plan(makeInput())
        XCTAssertEqual(plan.strategy, .beatMatchedCrossfade)
        XCTAssertEqual(plan.incomingPlaybackRate ?? -1, 1.05, accuracy: 1e-12)
        XCTAssertEqual(plan.startTime, 24)
        XCTAssertEqual(plan.duration, 6)
        XCTAssertEqual(plan.rateRecoveryDuration ?? -1, 2, accuracy: 1e-12)

        let clampedPlanner = BeatMatchPlanner(
            configuration: BeatMatchConfiguration(rateRecoveryDuration: 12)
        )
        let clamped = clampedPlanner.plan(makeInput(
            outgoingDuration: 30,
            incomingDuration: 9
        ))
        XCTAssertEqual(clamped.strategy, .beatMatchedCrossfade)
        let fadeMedia = 1.05 * 6.0
        let expected = (9.0 - fadeMedia) * 2 / 2.05
        XCTAssertEqual(
            clamped.rateRecoveryDuration ?? -1,
            expected,
            accuracy: 1e-12
        )
        XCTAssertLessThan(clamped.rateRecoveryDuration ?? 0, 12)

        let noRemainingMedia = planner.plan(makeInput(
            incomingDuration: 1.05 * 6.0
        ))
        XCTAssertEqual(noRemainingMedia.strategy, .beatMatchedCrossfade)
        XCTAssertNil(noRemainingMedia.rateRecoveryDuration)
    }

    func testRateUnityAndFallbackPlansHaveNoRecovery() {
        let planner = BeatMatchPlanner(
            configuration: BeatMatchConfiguration(rateRecoveryDuration: 2)
        )
        let unity = planner.plan(makeInput(outgoingBPM: 120, incomingBPM: 120))
        XCTAssertEqual(unity.strategy, .beatMatchedCrossfade)
        XCTAssertEqual(unity.incomingPlaybackRate ?? -1, 1.0, accuracy: 1e-12)
        XCTAssertNil(unity.rateRecoveryDuration)

        let fallback = planner.plan(makeInput(outgoingBPM: 120, incomingBPM: 200))
        XCTAssertEqual(fallback.strategy, .fallback)
        XCTAssertNil(fallback.rateRecoveryDuration)
        XCTAssertEqual(fallback.fallbackPlan.strategy, .beatAlignedCrossfade)

        let insufficient = planner.plan(makeInput(incomingDuration: 6.0))
        XCTAssertEqual(insufficient.strategy, .fallback)
        XCTAssertNil(insufficient.rateRecoveryDuration)
    }

    func testRecoveryPlanIsDeterministicAndPreservesExistingFields() {
        let defaultPlan = BeatMatchPlanner().plan(makeInput())
        let recoveryPlanner = BeatMatchPlanner(
            configuration: BeatMatchConfiguration(rateRecoveryDuration: 1.5)
        )
        let input = makeInput()
        let first = recoveryPlanner.plan(input)
        let second = recoveryPlanner.plan(input)
        XCTAssertEqual(first, second)
        XCTAssertEqual(first.strategy, defaultPlan.strategy)
        XCTAssertEqual(first.outgoingPlaybackRate, defaultPlan.outgoingPlaybackRate)
        XCTAssertEqual(first.incomingPlaybackRate, defaultPlan.incomingPlaybackRate)
        XCTAssertEqual(first.startTime, defaultPlan.startTime)
        XCTAssertEqual(first.duration, defaultPlan.duration)
        XCTAssertEqual(first.confidence, defaultPlan.confidence)
        XCTAssertEqual(first.fallbackPlan, defaultPlan.fallbackPlan)
        XCTAssertEqual(first.rateRecoveryDuration ?? -1, 1.5, accuracy: 1e-12)
    }
}
