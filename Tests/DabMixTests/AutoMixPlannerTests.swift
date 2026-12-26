import Foundation
import XCTest
@testable import DabMix

final class AutoMixPlannerTests: XCTestCase {
    private func makeAnalysis(
        key: String = "track",
        version: String = TrackAnalysisAlgorithm.version,
        tempoConfidence: Double = 1,
        keyConfidence: Double = 1,
        energyConfidence: Double = 1,
        tonic: PitchClass = .c,
        mode: KeyMode = .major,
        beatTimes: [TimeInterval] = [1, 2, 3, 4, 5, 6],
        duration: TimeInterval = 30
    ) -> TrackAnalysis {
        TrackAnalysis(
            algorithmVersion: version,
            contentKey: key,
            duration: duration,
            sampleRate: 8_000,
            tempo: TempoEstimate(
                bpm: 120,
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
        outgoing: TrackAnalysis?,
        incoming: TrackAnalysis?,
        duration: TimeInterval = 30,
        currentTime: TimeInterval = 0,
        configuredSeconds: Int = 6
    ) -> AutoMixPlanningInput {
        AutoMixPlanningInput(
            outgoingAnalysis: outgoing,
            incomingAnalysis: incoming,
            outgoingDuration: duration,
            currentTime: currentTime,
            configuredCrossfadeSeconds: configuredSeconds
        )
    }

    func testMissingStaleAndLowConfidenceFallbacksFollowPriority() {
        let planner = AutoMixPlanner()
        let base = makeAnalysis()
        let incoming = makeAnalysis(key: "incoming")

        let missingOutgoing = planner.plan(makeInput(outgoing: nil, incoming: incoming))
        XCTAssertEqual(missingOutgoing.strategy, .configuredCrossfade)
        XCTAssertEqual(missingOutgoing.fallbackReason, .missingOutgoingAnalysis)
        XCTAssertEqual(missingOutgoing.crossfadeSeconds, 6)
        XCTAssertNil(missingOutgoing.startTime)
        XCTAssertNil(missingOutgoing.duration)
        XCTAssertEqual(missingOutgoing.confidence, 0)
        XCTAssertNil(missingOutgoing.outgoingAlgorithmVersion)
        XCTAssertEqual(missingOutgoing.incomingAlgorithmVersion, TrackAnalysisAlgorithm.version)

        let missingIncoming = planner.plan(makeInput(outgoing: base, incoming: nil))
        XCTAssertEqual(missingIncoming.fallbackReason, .missingIncomingAnalysis)

        let staleOutgoing = makeAnalysis(version: "0")
        XCTAssertEqual(
            planner.plan(makeInput(outgoing: staleOutgoing, incoming: incoming)).fallbackReason,
            .staleAnalysisVersion
        )
        let staleIncoming = makeAnalysis(version: "1")
        XCTAssertEqual(
            planner.plan(makeInput(outgoing: base, incoming: staleIncoming)).fallbackReason,
            .staleAnalysisVersion
        )

        let lowTempo = makeAnalysis(tempoConfidence: 0.49)
        let highKeyEnergy = makeAnalysis(energyConfidence: 1)
        XCTAssertEqual(
            planner.plan(makeInput(outgoing: lowTempo, incoming: incoming)).fallbackReason,
            .lowTempoConfidence
        )
        let lowKey = makeAnalysis(keyConfidence: 0.1)
        XCTAssertEqual(
            planner.plan(makeInput(outgoing: base, incoming: lowKey)).fallbackReason,
            .lowKeyConfidence
        )
        let lowEnergy = makeAnalysis(energyConfidence: 0.1)
        XCTAssertEqual(
            planner.plan(makeInput(outgoing: lowEnergy, incoming: incoming)).fallbackReason,
            .lowEnergyConfidence
        )
        XCTAssertNotNil(highKeyEnergy)

        let emptyBeats = makeAnalysis(beatTimes: [])
        XCTAssertEqual(
            planner.plan(makeInput(outgoing: base, incoming: emptyBeats)).fallbackReason,
            .missingBeatGrid
        )

        // Priority: low tempo wins over incompatible key and short duration.
        let incompatibleLowTempo = makeAnalysis(
            tempoConfidence: 0.2,
            tonic: .d
        )
        XCTAssertEqual(
            planner.plan(makeInput(
                outgoing: incompatibleLowTempo,
                incoming: incoming,
                duration: 0.2
            )).fallbackReason,
            .lowTempoConfidence
        )
    }

    func testThresholdBoundariesAndClamping() {
        let exactThreshold = AutoMixPlanner(
            configuration: AutoMixConfiguration(
                minimumTempoConfidence: 0.5,
                minimumKeyConfidence: 0.5,
                minimumEnergyConfidence: 0.5
            )
        )
        let boundary = makeAnalysis(
            tempoConfidence: 0.5,
            keyConfidence: 0.5,
            energyConfidence: 0.5,
            beatTimes: [24]
        )
        let incoming = makeAnalysis(
            tempoConfidence: 0.5,
            keyConfidence: 0.5,
            energyConfidence: 0.5
        )
        let accepted = exactThreshold.plan(makeInput(outgoing: boundary, incoming: incoming))
        XCTAssertEqual(accepted.strategy, .beatAlignedCrossfade)
        XCTAssertEqual(accepted.confidence, 0.5, accuracy: 1e-12)

        let strict = AutoMixConfiguration(
            minimumTempoConfidence: 2,
            minimumKeyConfidence: -1,
            minimumEnergyConfidence: .nan
        )
        XCTAssertEqual(strict.minimumTempoConfidence, 1)
        XCTAssertEqual(strict.minimumKeyConfidence, 0)
        XCTAssertEqual(strict.minimumEnergyConfidence, 1)
        var mutable = AutoMixConfiguration()
        mutable.minimumTempoConfidence = -5
        mutable.minimumKeyConfidence = 5
        mutable.minimumEnergyConfidence = .infinity
        XCTAssertEqual(mutable.minimumTempoConfidence, 0)
        XCTAssertEqual(mutable.minimumKeyConfidence, 1)
        XCTAssertEqual(mutable.minimumEnergyConfidence, 1)

        let zeroThreshold = AutoMixPlanner(
            configuration: AutoMixConfiguration(
                minimumTempoConfidence: 0,
                minimumKeyConfidence: 0,
                minimumEnergyConfidence: 0
            )
        )
        let zeroConfidence = makeAnalysis(
            tempoConfidence: 0,
            keyConfidence: 0,
            energyConfidence: 0,
            beatTimes: [24]
        )
        let zeroIncoming = makeAnalysis(
            tempoConfidence: 0,
            keyConfidence: 0,
            energyConfidence: 0
        )
        let zeroPlan = zeroThreshold.plan(makeInput(
            outgoing: zeroConfidence,
            incoming: zeroIncoming
        ))
        XCTAssertEqual(zeroPlan.strategy, .beatAlignedCrossfade)
        XCTAssertEqual(zeroPlan.confidence, 0)

        let strictPlanner = AutoMixPlanner(configuration: AutoMixConfiguration(
            minimumTempoConfidence: .infinity
        ))
        XCTAssertEqual(
            strictPlanner.plan(makeInput(outgoing: boundary, incoming: incoming)).fallbackReason,
            .lowTempoConfidence
        )
    }

    func testKeyCompatibilityTable() {
        XCTAssertTrue(AutoMixPlanner.keysAreCompatible(
            KeyEstimate(tonic: .c, mode: .major, confidence: 1),
            KeyEstimate(tonic: .c, mode: .minor, confidence: 1)
        ))
        XCTAssertTrue(AutoMixPlanner.keysAreCompatible(
            KeyEstimate(tonic: .c, mode: .major, confidence: 1),
            KeyEstimate(tonic: .g, mode: .major, confidence: 1)
        ))
        XCTAssertTrue(AutoMixPlanner.keysAreCompatible(
            KeyEstimate(tonic: .c, mode: .major, confidence: 1),
            KeyEstimate(tonic: .f, mode: .major, confidence: 1)
        ))
        XCTAssertTrue(AutoMixPlanner.keysAreCompatible(
            KeyEstimate(tonic: .c, mode: .major, confidence: 1),
            KeyEstimate(tonic: .a, mode: .minor, confidence: 1)
        ))
        XCTAssertTrue(AutoMixPlanner.keysAreCompatible(
            KeyEstimate(tonic: .a, mode: .minor, confidence: 1),
            KeyEstimate(tonic: .c, mode: .major, confidence: 1)
        ))
        XCTAssertTrue(AutoMixPlanner.keysAreCompatible(
            KeyEstimate(tonic: .a, mode: .minor, confidence: 1),
            KeyEstimate(tonic: .e, mode: .minor, confidence: 1)
        ))
        XCTAssertFalse(AutoMixPlanner.keysAreCompatible(
            KeyEstimate(tonic: .c, mode: .major, confidence: 1),
            KeyEstimate(tonic: .d, mode: .major, confidence: 1)
        ))
        XCTAssertFalse(AutoMixPlanner.keysAreCompatible(
            KeyEstimate(tonic: .c, mode: .major, confidence: 1),
            KeyEstimate(tonic: .a, mode: .major, confidence: 1)
        ))
        XCTAssertFalse(AutoMixPlanner.keysAreCompatible(
            KeyEstimate(tonic: .c, mode: .major, confidence: 1),
            KeyEstimate(tonic: .e, mode: .minor, confidence: 1)
        ))
        XCTAssertFalse(AutoMixPlanner.keysAreCompatible(
            KeyEstimate(tonic: .c, mode: .major, confidence: 1),
            KeyEstimate(tonic: .d, mode: .minor, confidence: 1)
        ))

        let planner = AutoMixPlanner()
        let outgoing = makeAnalysis(beatTimes: [24])
        let incoming = makeAnalysis(tonic: .d, mode: .major)
        XCTAssertEqual(
            planner.plan(makeInput(outgoing: outgoing, incoming: incoming)).fallbackReason,
            .incompatibleKey
        )
    }

    func testUnsupportedDurationAndNoAlignedBeatFallbacks() {
        let planner = AutoMixPlanner()
        let outgoing = makeAnalysis(beatTimes: [24])
        let incoming = makeAnalysis()

        for duration in [0.0, -1, Double.nan, Double.infinity] {
            XCTAssertEqual(
                planner.plan(makeInput(
                    outgoing: outgoing,
                    incoming: incoming,
                    duration: duration
                )).fallbackReason,
                .unsupportedDuration
            )
        }

        let noBeatsInRange = makeAnalysis(beatTimes: [1, 2])
        XCTAssertEqual(
            planner.plan(makeInput(
                outgoing: noBeatsInRange,
                incoming: incoming,
                duration: 30
            )).fallbackReason,
            .noAlignedBeat
        )

        let tooShort = makeAnalysis(beatTimes: [0.5])
        XCTAssertEqual(
            planner.plan(makeInput(
                outgoing: tooShort,
                incoming: incoming,
                duration: 0.5
            )).fallbackReason,
            .noAlignedBeat
        )

        let pastPlayhead = makeAnalysis(beatTimes: [24, 24.5, 24.75])
        XCTAssertEqual(
            planner.plan(makeInput(
                outgoing: pastPlayhead,
                incoming: incoming,
                duration: 30,
                currentTime: 29.5
            )).fallbackReason,
            .noAlignedBeat
        )
    }

    func testBeatAlignedSelectionTieBreakingAndBounds() {
        let planner = AutoMixPlanner()
        let incoming = makeAnalysis()

        let exact = planner.plan(makeInput(
            outgoing: makeAnalysis(beatTimes: [23.5, 24, 24.25]),
            incoming: incoming
        ))
        XCTAssertEqual(exact.strategy, .beatAlignedCrossfade)
        XCTAssertNil(exact.fallbackReason)
        XCTAssertEqual(exact.startTime, 24)
        XCTAssertEqual(exact.duration, 6)
        XCTAssertEqual(exact.crossfadeSeconds, 6)
        XCTAssertEqual(exact.outgoingAlgorithmVersion, TrackAnalysisAlgorithm.version)
        XCTAssertEqual(exact.incomingAlgorithmVersion, TrackAnalysisAlgorithm.version)

        let nearest = planner.plan(makeInput(
            outgoing: makeAnalysis(beatTimes: [23.5, 24.25]),
            incoming: incoming
        ))
        XCTAssertEqual(nearest.startTime, 24.25)
        XCTAssertEqual(nearest.duration ?? -1, 5.75, accuracy: 1e-12)

        let tie = planner.plan(makeInput(
            outgoing: makeAnalysis(beatTimes: [23.5, 24.5]),
            incoming: incoming
        ))
        XCTAssertEqual(tie.startTime, 24.5)
        XCTAssertEqual(tie.duration ?? -1, 5.5, accuracy: 1e-12)

        let boundaries = planner.plan(makeInput(
            outgoing: makeAnalysis(beatTimes: [18, 29, 29.5]),
            incoming: incoming
        ))
        XCTAssertEqual(boundaries.startTime, 29)
        XCTAssertEqual(boundaries.duration, 1)
    }

    func testBeatDurationBoundsConfiguredClampAndCurrentTimeFilter() {
        let planner = AutoMixPlanner()
        let incoming = makeAnalysis()

        let minOverlap = planner.plan(makeInput(
            outgoing: makeAnalysis(beatTimes: [18]),
            incoming: incoming,
            duration: 30
        ))
        XCTAssertEqual(minOverlap.startTime, 18)
        XCTAssertEqual(minOverlap.duration, 12)

        let nearEnd = planner.plan(makeInput(
            outgoing: makeAnalysis(beatTimes: [29, 30, 29.999]),
            incoming: incoming,
            duration: 30
        ))
        XCTAssertEqual(nearEnd.startTime, 29)
        XCTAssertEqual(nearEnd.duration, 1)

        let clampedHigh = planner.plan(makeInput(
            outgoing: makeAnalysis(beatTimes: [17, 18, 19]),
            incoming: incoming,
            duration: 30,
            configuredSeconds: 99
        ))
        XCTAssertEqual(clampedHigh.crossfadeSeconds, 12)
        XCTAssertEqual(clampedHigh.startTime, 18)
        XCTAssertEqual(clampedHigh.duration, 12)

        let clampedLow = planner.plan(makeInput(
            outgoing: makeAnalysis(beatTimes: [28.5, 29]),
            incoming: incoming,
            duration: 30,
            configuredSeconds: 0
        ))
        XCTAssertEqual(clampedLow.crossfadeSeconds, 1)
        XCTAssertEqual(clampedLow.startTime, 29)
        XCTAssertEqual(clampedLow.duration, 1)

        let currentFiltered = planner.plan(makeInput(
            outgoing: makeAnalysis(beatTimes: [24, 24.5, 24.75]),
            incoming: incoming,
            duration: 30,
            currentTime: 24.5
        ))
        XCTAssertEqual(currentFiltered.startTime, 24.5)
        XCTAssertEqual(currentFiltered.duration ?? -1, 5.5, accuracy: 1e-12)

        let nonFinitePlayhead = planner.plan(makeInput(
            outgoing: makeAnalysis(beatTimes: [24]),
            incoming: incoming,
            duration: 30,
            currentTime: .nan
        ))
        XCTAssertEqual(nonFinitePlayhead.startTime, 24)
    }

    func testPlanConfidenceProvenanceAndDeterminism() {
        let planner = AutoMixPlanner()
        let outgoing = makeAnalysis(
            key: "out",
            tempoConfidence: 0.9,
            keyConfidence: 0.8,
            energyConfidence: 0.7,
            beatTimes: [24],
            duration: 30
        )
        let incoming = makeAnalysis(
            key: "in",
            tempoConfidence: 0.85,
            keyConfidence: 0.75,
            energyConfidence: 0.65
        )
        let input = makeInput(outgoing: outgoing, incoming: incoming)

        let first = planner.plan(input)
        let second = planner.plan(input)
        XCTAssertEqual(first, second)
        XCTAssertEqual(first.strategy, .beatAlignedCrossfade)
        XCTAssertEqual(first.confidence, 0.65, accuracy: 1e-12)
        XCTAssertEqual(first.outgoingAlgorithmVersion, TrackAnalysisAlgorithm.version)
        XCTAssertEqual(first.incomingAlgorithmVersion, TrackAnalysisAlgorithm.version)

        let fallbackPlanner = AutoMixPlanner(configuration: AutoMixConfiguration(
            minimumTempoConfidence: 0.95
        ))
        let fallback = fallbackPlanner.plan(input)
        XCTAssertEqual(fallback.strategy, .configuredCrossfade)
        XCTAssertEqual(fallback.fallbackReason, .lowTempoConfidence)
        XCTAssertEqual(fallback.confidence, 0)
        XCTAssertEqual(fallback.outgoingAlgorithmVersion, TrackAnalysisAlgorithm.version)
        XCTAssertEqual(fallback.incomingAlgorithmVersion, TrackAnalysisAlgorithm.version)
    }
}
