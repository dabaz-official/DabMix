import Foundation
import XCTest
@testable import DabMix

final class FilterSweepTests: XCTestCase {
    private func makeAnalysis(
        key: String = "track",
        version: String = TrackAnalysisAlgorithm.version,
        duration: TimeInterval = 30,
        bpm: Double = 120,
        beatTimes: [TimeInterval] = [24],
        tempoConfidence: Double = 1,
        keyConfidence: Double = 1,
        energyConfidence: Double = 1,
        averageRMS: Float = 0.2,
        peak: Float = 0.4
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
            key: KeyEstimate(
                tonic: .c,
                mode: .major,
                confidence: keyConfidence
            ),
            energy: EnergyEstimate(
                averageRMS: averageRMS,
                peak: peak,
                confidence: energyConfidence,
                samples: []
            ),
            cuePoints: []
        )
    }

    private func makeAcceptedAutoMixPlan(
        startTime: TimeInterval = 24,
        duration: TimeInterval = 6,
        confidence: Double = 1
    ) -> AutoMixPlan {
        AutoMixPlan(
            strategy: .beatAlignedCrossfade,
            crossfadeSeconds: 6,
            startTime: startTime,
            duration: duration,
            confidence: confidence,
            fallbackReason: nil,
            outgoingAlgorithmVersion: TrackAnalysisAlgorithm.version,
            incomingAlgorithmVersion: TrackAnalysisAlgorithm.version
        )
    }

    private func makeConfiguredAutoMixPlan() -> AutoMixPlan {
        AutoMixPlan(
            strategy: .configuredCrossfade,
            crossfadeSeconds: 6,
            startTime: nil,
            duration: nil,
            confidence: 0,
            fallbackReason: .noAlignedBeat,
            outgoingAlgorithmVersion: TrackAnalysisAlgorithm.version,
            incomingAlgorithmVersion: TrackAnalysisAlgorithm.version
        )
    }

    func testAcceptedBeatMatchBeatAlignedFallbackAndAutoMixPlans() {
        let outgoing = makeAnalysis(beatTimes: [24])
        let incoming = makeAnalysis(duration: 20, beatTimes: [0])
        let planner = FilterSweepPlanner()

        let beatPlan = BeatMatchPlanner().plan(BeatMatchPlanningInput(
            outgoingAnalysis: outgoing,
            incomingAnalysis: incoming,
            outgoingDuration: 30,
            incomingDuration: 20,
            configuredCrossfadeSeconds: 6
        ))
        XCTAssertEqual(beatPlan.strategy, .beatMatchedCrossfade)
        let beatSweep = planner.plan(FilterSweepPlanningInput(
            beatMatchPlan: beatPlan,
            outgoingAnalysis: outgoing,
            incomingAnalysis: incoming
        ))
        XCTAssertEqual(beatSweep.strategy, .lowPassSweep)
        XCTAssertNil(beatSweep.fallbackReason)
        XCTAssertEqual(beatSweep.startTime, 24)
        XCTAssertEqual(beatSweep.duration, 6)
        XCTAssertEqual(beatSweep.minimumCutoffHz, 300)
        XCTAssertEqual(beatSweep.confidence, 1)
        XCTAssertEqual(beatSweep.outgoingAlgorithmVersion, TrackAnalysisAlgorithm.version)
        XCTAssertEqual(beatSweep.incomingAlgorithmVersion, TrackAnalysisAlgorithm.version)

        // Beat-match fallback whose layered AutoMix fallback is beat-aligned.
        let fastIncoming = makeAnalysis(
            key: "fast",
            duration: 20,
            bpm: 200,
            beatTimes: [0]
        )
        let fallbackBeatPlan = BeatMatchPlanner().plan(BeatMatchPlanningInput(
            outgoingAnalysis: outgoing,
            incomingAnalysis: fastIncoming,
            outgoingDuration: 30,
            incomingDuration: 20,
            configuredCrossfadeSeconds: 6
        ))
        XCTAssertEqual(fallbackBeatPlan.strategy, .fallback)
        XCTAssertEqual(fallbackBeatPlan.fallbackPlan.strategy, .beatAlignedCrossfade)
        let fallbackSweep = planner.plan(FilterSweepPlanningInput(
            beatMatchPlan: fallbackBeatPlan,
            outgoingAnalysis: outgoing,
            incomingAnalysis: fastIncoming
        ))
        XCTAssertEqual(fallbackSweep.strategy, .lowPassSweep)
        XCTAssertNil(fallbackSweep.fallbackReason)
        XCTAssertEqual(fallbackSweep.startTime, 24)
        XCTAssertEqual(fallbackSweep.duration, 6)
        XCTAssertEqual(fallbackSweep.confidence, fallbackBeatPlan.fallbackPlan.confidence)

        let autoPlan = AutoMixPlanner().plan(AutoMixPlanningInput(
            outgoingAnalysis: outgoing,
            incomingAnalysis: incoming,
            outgoingDuration: 30,
            configuredCrossfadeSeconds: 6
        ))
        XCTAssertEqual(autoPlan.strategy, .beatAlignedCrossfade)
        let autoSweep = planner.plan(FilterSweepPlanningInput(
            autoMixPlan: autoPlan,
            outgoingAnalysis: outgoing,
            incomingAnalysis: incoming
        ))
        XCTAssertEqual(autoSweep.strategy, .lowPassSweep)
        XCTAssertEqual(autoSweep.startTime, 24)
        XCTAssertEqual(autoSweep.duration, 6)
        XCTAssertEqual(autoSweep.minimumCutoffHz, 300)
    }

    func testBeatMatchPlanTakesPrecedenceAndConfiguredBaseFallsBack() {
        let outgoing = makeAnalysis()
        let incoming = makeAnalysis(key: "in", duration: 20, beatTimes: [0])
        let planner = FilterSweepPlanner()
        let beatPlan = BeatMatchPlanner().plan(BeatMatchPlanningInput(
            outgoingAnalysis: outgoing,
            incomingAnalysis: incoming,
            outgoingDuration: 30,
            incomingDuration: 20,
            configuredCrossfadeSeconds: 6
        ))
        XCTAssertEqual(beatPlan.strategy, .beatMatchedCrossfade)
        let autoPlan = makeAcceptedAutoMixPlan(
            startTime: 25,
            duration: 5,
            confidence: 0.5
        )
        let preferred = planner.plan(FilterSweepPlanningInput(
            beatMatchPlan: beatPlan,
            autoMixPlan: autoPlan,
            outgoingAnalysis: outgoing,
            incomingAnalysis: incoming
        ))
        XCTAssertEqual(preferred.strategy, .lowPassSweep)
        XCTAssertEqual(preferred.startTime, 24)
        XCTAssertEqual(preferred.duration, 6)
        XCTAssertEqual(preferred.confidence, 1)

        // A supplied configured beat-match plan is used exclusively even when
        // another accepted AutoMix plan is also present.
        let configuredBeat = BeatMatchPlanner().plan(BeatMatchPlanningInput(
            outgoingAnalysis: makeAnalysis(beatTimes: []),
            incomingAnalysis: incoming,
            outgoingDuration: 30,
            incomingDuration: 20,
            configuredCrossfadeSeconds: 6
        ))
        XCTAssertEqual(configuredBeat.strategy, .fallback)
        XCTAssertEqual(configuredBeat.fallbackPlan.strategy, .configuredCrossfade)
        let configured = planner.plan(FilterSweepPlanningInput(
            beatMatchPlan: configuredBeat,
            autoMixPlan: autoPlan,
            outgoingAnalysis: outgoing,
            incomingAnalysis: incoming
        ))
        XCTAssertEqual(configured.strategy, .none)
        XCTAssertEqual(configured.fallbackReason, .configuredCrossfadeFallback)
        XCTAssertNil(configured.startTime)
        XCTAssertNil(configured.duration)
        XCTAssertNil(configured.minimumCutoffHz)
        XCTAssertEqual(configured.confidence, 0)
    }

    func testFallbackPriorityAndRules() {
        let planner = FilterSweepPlanner()
        let outgoing = makeAnalysis()
        let incoming = makeAnalysis(key: "in", duration: 20)
        let autoPlan = makeAcceptedAutoMixPlan()

        let missingPlan = planner.plan(FilterSweepPlanningInput(
            outgoingAnalysis: outgoing,
            incomingAnalysis: incoming
        ))
        XCTAssertEqual(missingPlan.strategy, .none)
        XCTAssertEqual(missingPlan.fallbackReason, .missingTransitionPlan)
        XCTAssertEqual(missingPlan.outgoingAlgorithmVersion, TrackAnalysisAlgorithm.version)
        XCTAssertEqual(missingPlan.incomingAlgorithmVersion, TrackAnalysisAlgorithm.version)

        let configured = planner.plan(FilterSweepPlanningInput(
            autoMixPlan: makeConfiguredAutoMixPlan()
        ))
        XCTAssertEqual(configured.fallbackReason, .configuredCrossfadeFallback)

        let missingAnalysis = planner.plan(FilterSweepPlanningInput(
            autoMixPlan: autoPlan,
            outgoingAnalysis: outgoing
        ))
        XCTAssertEqual(missingAnalysis.fallbackReason, .missingAnalysis)
        XCTAssertEqual(missingAnalysis.outgoingAlgorithmVersion, TrackAnalysisAlgorithm.version)
        XCTAssertNil(missingAnalysis.incomingAlgorithmVersion)

        let stale = planner.plan(FilterSweepPlanningInput(
            autoMixPlan: autoPlan,
            outgoingAnalysis: makeAnalysis(version: "1"),
            incomingAnalysis: makeAnalysis(energyConfidence: 0.1)
        ))
        XCTAssertEqual(stale.fallbackReason, .staleAnalysisVersion)

        let lowEnergy = planner.plan(FilterSweepPlanningInput(
            autoMixPlan: autoPlan,
            outgoingAnalysis: makeAnalysis(energyConfidence: 0.49),
            incomingAnalysis: incoming
        ))
        XCTAssertEqual(lowEnergy.fallbackReason, .lowEnergyConfidence)

        let noEnergy = planner.plan(FilterSweepPlanningInput(
            autoMixPlan: autoPlan,
            outgoingAnalysis: makeAnalysis(energyConfidence: 1, averageRMS: 0, peak: 0),
            incomingAnalysis: incoming
        ))
        XCTAssertEqual(noEnergy.fallbackReason, .noEnergyContent)

        let lowEnergyBeforeContent = planner.plan(FilterSweepPlanningInput(
            autoMixPlan: autoPlan,
            outgoingAnalysis: makeAnalysis(energyConfidence: 0.2, averageRMS: 0, peak: 0),
            incomingAnalysis: incoming
        ))
        XCTAssertEqual(lowEnergyBeforeContent.fallbackReason, .lowEnergyConfidence)

        let badTiming = planner.plan(FilterSweepPlanningInput(
            autoMixPlan: makeAcceptedAutoMixPlan(duration: 0.5),
            outgoingAnalysis: outgoing,
            incomingAnalysis: incoming
        ))
        XCTAssertEqual(badTiming.fallbackReason, .unsupportedTiming)

        let nonFiniteTiming = planner.plan(FilterSweepPlanningInput(
            autoMixPlan: makeAcceptedAutoMixPlan(startTime: .nan),
            outgoingAnalysis: outgoing,
            incomingAnalysis: incoming
        ))
        XCTAssertEqual(nonFiniteTiming.fallbackReason, .unsupportedTiming)

        let passed = planner.plan(FilterSweepPlanningInput(
            autoMixPlan: autoPlan,
            outgoingAnalysis: outgoing,
            incomingAnalysis: incoming,
            currentTime: 24.1
        ))
        XCTAssertEqual(passed.fallbackReason, .startTimePassed)

        let exactStart = planner.plan(FilterSweepPlanningInput(
            autoMixPlan: autoPlan,
            outgoingAnalysis: outgoing,
            incomingAnalysis: incoming,
            currentTime: 24
        ))
        XCTAssertEqual(exactStart.strategy, .lowPassSweep)

        let nonFinitePlayhead = planner.plan(FilterSweepPlanningInput(
            autoMixPlan: autoPlan,
            outgoingAnalysis: outgoing,
            incomingAnalysis: incoming,
            currentTime: .nan
        ))
        XCTAssertEqual(nonFinitePlayhead.strategy, .lowPassSweep)
    }

    func testConfigurationClampingTimingBoundsConfidenceAndDeterminism() {
        var config = FilterSweepConfiguration()
        config.minimumCutoffHz = 10
        XCTAssertEqual(config.minimumCutoffHz, 80)
        config.minimumCutoffHz = 5_000
        XCTAssertEqual(config.minimumCutoffHz, 2_000)
        config.minimumCutoffHz = .nan
        XCTAssertEqual(config.minimumCutoffHz, 300)
        config.minimumCutoffHz = .infinity
        XCTAssertEqual(config.minimumCutoffHz, 300)
        config.minimumEnergyConfidence = 2
        XCTAssertEqual(config.minimumEnergyConfidence, 1)
        config.minimumEnergyConfidence = -1
        XCTAssertEqual(config.minimumEnergyConfidence, 0)
        config.minimumEnergyConfidence = .nan
        XCTAssertEqual(config.minimumEnergyConfidence, 1)

        let custom = FilterSweepConfiguration(
            minimumCutoffHz: 800,
            minimumEnergyConfidence: 0.8
        )
        let planner = FilterSweepPlanner(configuration: custom)
        let outgoing = makeAnalysis(energyConfidence: 0.9)
        let incoming = makeAnalysis(key: "in", energyConfidence: 0.85)
        let input = FilterSweepPlanningInput(
            autoMixPlan: makeAcceptedAutoMixPlan(confidence: 0.7),
            outgoingAnalysis: outgoing,
            incomingAnalysis: incoming
        )
        let first = planner.plan(input)
        let second = planner.plan(input)
        XCTAssertEqual(first, second)
        XCTAssertEqual(first.strategy, .lowPassSweep)
        XCTAssertEqual(first.minimumCutoffHz, 800)
        XCTAssertEqual(first.confidence, 0.7, accuracy: 1e-12)

        let minDuration = planner.plan(FilterSweepPlanningInput(
            autoMixPlan: makeAcceptedAutoMixPlan(startTime: 0, duration: 1),
            outgoingAnalysis: outgoing,
            incomingAnalysis: incoming,
            currentTime: 0
        ))
        XCTAssertEqual(minDuration.strategy, .lowPassSweep)
        XCTAssertEqual(minDuration.duration, 1)

        let maxDuration = planner.plan(FilterSweepPlanningInput(
            autoMixPlan: makeAcceptedAutoMixPlan(startTime: 0, duration: 12),
            outgoingAnalysis: outgoing,
            incomingAnalysis: incoming
        ))
        XCTAssertEqual(maxDuration.strategy, .lowPassSweep)
        XCTAssertEqual(maxDuration.duration, 12)

        let tooShort = planner.plan(FilterSweepPlanningInput(
            autoMixPlan: makeAcceptedAutoMixPlan(startTime: 0, duration: 0.999),
            outgoingAnalysis: outgoing,
            incomingAnalysis: incoming
        ))
        XCTAssertEqual(tooShort.fallbackReason, .unsupportedTiming)

        let tooLong = planner.plan(FilterSweepPlanningInput(
            autoMixPlan: makeAcceptedAutoMixPlan(startTime: 0, duration: 12.001),
            outgoingAnalysis: outgoing,
            incomingAnalysis: incoming
        ))
        XCTAssertEqual(tooLong.fallbackReason, .unsupportedTiming)

        let negativeStart = planner.plan(FilterSweepPlanningInput(
            autoMixPlan: makeAcceptedAutoMixPlan(startTime: -1, duration: 6),
            outgoingAnalysis: outgoing,
            incomingAnalysis: incoming
        ))
        XCTAssertEqual(negativeStart.fallbackReason, .unsupportedTiming)
    }
}
