import XCTest
@testable import DabMix

final class CrossfadeTests: XCTestCase {
    func testDefaultCrossfadeIsSixSeconds() {
        XCTAssertEqual(DabMixConfiguration().crossfadeSeconds, 6)
        XCTAssertEqual(DabMixConfiguration.defaultCrossfadeSeconds, 6)
    }

    func testCrossfadeSecondsClampToOneThroughTwelve() {
        XCTAssertEqual(DabMixConfiguration(crossfadeSeconds: 0).crossfadeSeconds, 1)
        XCTAssertEqual(DabMixConfiguration(crossfadeSeconds: -4).crossfadeSeconds, 1)
        XCTAssertEqual(DabMixConfiguration(crossfadeSeconds: 7).crossfadeSeconds, 7)
        XCTAssertEqual(DabMixConfiguration(crossfadeSeconds: 12).crossfadeSeconds, 12)
        XCTAssertEqual(DabMixConfiguration(crossfadeSeconds: 99).crossfadeSeconds, 12)

        var configuration = DabMixConfiguration()
        configuration.crossfadeSeconds = 3
        XCTAssertEqual(configuration.crossfadeSeconds, 3)
        configuration.crossfadeSeconds = 20
        XCTAssertEqual(configuration.crossfadeSeconds, 12)
        configuration.crossfadeSeconds = 0
        XCTAssertEqual(configuration.crossfadeSeconds, 1)
    }

    func testEqualPowerCurveEndpointsAndMidpoint() {
        let start = CrossfadeCurve.gains(progress: 0)
        XCTAssertEqual(start.outgoing, 1, accuracy: 0.0001)
        XCTAssertEqual(start.incoming, 0, accuracy: 0.0001)

        let end = CrossfadeCurve.gains(progress: 1)
        XCTAssertEqual(end.outgoing, 0, accuracy: 0.0001)
        XCTAssertEqual(end.incoming, 1, accuracy: 0.0001)

        let middle = CrossfadeCurve.gains(progress: 0.5)
        XCTAssertEqual(middle.outgoing, sqrt(0.5), accuracy: 0.0001)
        XCTAssertEqual(middle.incoming, sqrt(0.5), accuracy: 0.0001)
        XCTAssertEqual(
            Double(middle.outgoing * middle.outgoing + middle.incoming * middle.incoming),
            1,
            accuracy: 0.0001
        )
    }

    func testCurveIsMonotonicAndClampsOutOfRangeProgress() {
        var previousOutgoing: Float = 2
        var previousIncoming: Float = -1
        for step in 0...20 {
            let gains = CrossfadeCurve.gains(progress: Double(step) / 20)
            XCTAssertLessThanOrEqual(gains.outgoing, previousOutgoing)
            XCTAssertGreaterThanOrEqual(gains.incoming, previousIncoming)
            XCTAssertEqual(
                Double(gains.outgoing * gains.outgoing + gains.incoming * gains.incoming),
                1,
                accuracy: 0.0001
            )
            previousOutgoing = gains.outgoing
            previousIncoming = gains.incoming
        }
        XCTAssertEqual(CrossfadeCurve.gains(progress: -1).outgoing, 1, accuracy: 0.0001)
        XCTAssertEqual(CrossfadeCurve.gains(progress: 2).incoming, 1, accuracy: 0.0001)
        XCTAssertEqual(CrossfadeCurve.gains(progress: .nan).outgoing, 1, accuracy: 0.0001)
    }

    func testScheduleEndsWithTheTrackForNormalLength() {
        let schedule = CrossfadeSchedule.make(
            duration: 180,
            currentTime: 10,
            crossfadeSeconds: 5,
            isSeekable: true
        )
        XCTAssertEqual(schedule, CrossfadeSchedule(startTime: 175, fadeDuration: 5))
    }

    func testScheduleUsesConfiguredDuration() {
        let schedule = CrossfadeSchedule.make(
            duration: 180,
            currentTime: 0,
            crossfadeSeconds: 12,
            isSeekable: true
        )
        XCTAssertEqual(schedule, CrossfadeSchedule(startTime: 168, fadeDuration: 12))
    }

    func testScheduleShortensWhenJoinedLate() {
        let schedule = CrossfadeSchedule.make(
            duration: 180,
            currentTime: 177,
            crossfadeSeconds: 5,
            isSeekable: true
        )
        XCTAssertEqual(schedule, CrossfadeSchedule(startTime: 177, fadeDuration: 3))
    }

    func testScheduleFallsBackForShortUnknownOrUnseekableTracks() {
        XCTAssertNil(CrossfadeSchedule.make(duration: 5, crossfadeSeconds: 5))
        XCTAssertNil(CrossfadeSchedule.make(duration: 2, crossfadeSeconds: 5))
        XCTAssertNil(CrossfadeSchedule.make(duration: 0, crossfadeSeconds: 5))
        XCTAssertNil(CrossfadeSchedule.make(duration: .nan, crossfadeSeconds: 5))
        XCTAssertNil(CrossfadeSchedule.make(duration: 180, crossfadeSeconds: 5, isSeekable: false))
        XCTAssertNil(CrossfadeSchedule.make(
            duration: 180,
            currentTime: 180,
            crossfadeSeconds: 5
        ))
        XCTAssertNil(CrossfadeSchedule.make(
            duration: 180,
            currentTime: 200,
            crossfadeSeconds: 5
        ))
    }

    func testScheduleClampsCrossfadeSeconds() {
        let schedule = CrossfadeSchedule.make(
            duration: 60,
            currentTime: 0,
            crossfadeSeconds: 50,
            isSeekable: true
        )
        XCTAssertEqual(schedule, CrossfadeSchedule(startTime: 48, fadeDuration: 12))
    }
}
