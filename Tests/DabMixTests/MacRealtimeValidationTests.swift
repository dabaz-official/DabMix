import AVFoundation
import DabPlayer
import XCTest
@testable import DabMix

private func realtimeNow() -> TimeInterval {
    Double(DispatchTime.now().uptimeNanoseconds) / 1_000_000_000
}

private func requireMacRealtimeValidation() throws {
    guard ProcessInfo.processInfo.environment["DABMIX_MAC_REALTIME_VALIDATION"] == "1" else {
        throw XCTSkip(
            "Set DABMIX_MAC_REALTIME_VALIDATION=1 to run macOS audio-hardware validation"
        )
    }
}

@MainActor
private final class RealtimeMixEventRecorder: DabMixPlayerDelegate {
    private(set) var events: [DabMixPlayerEvent] = []
    private(set) var times: [TimeInterval] = []

    func dabMixPlayer(_ player: DabMixPlayer, didEmit event: DabMixPlayerEvent) {
        events.append(event)
        times.append(realtimeNow())
    }

    var transitionBeganTime: TimeInterval? {
        for index in events.indices {
            if case .transitionBegan = events[index] {
                return times[index]
            }
        }
        return nil
    }

    var transitionEndedTime: TimeInterval? {
        for index in events.indices {
            if case .transitionEnded = events[index] {
                return times[index]
            }
        }
        return nil
    }

    func count(of event: DabMixPlayerEvent) -> Int {
        events.filter { $0 == event }.count
    }

    var failures: [PlayerError] {
        events.compactMap { event in
            if case .stateChanged(.failed(_, let error)) = event {
                return error
            }
            return nil
        }
    }

    var queueEndedCount: Int {
        events.filter { event in
            if case .queueEnded = event { return true }
            return false
        }.count
    }
}

private final class RealtimeTapCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var callbacks = 0
    private var frames = 0
    private var peak: Float = 0

    func record(left: UnsafePointer<Float>, right: UnsafePointer<Float>, count: Int) {
        var localPeak: Float = 0
        for index in 0..<count {
            localPeak = max(localPeak, abs(left[index]), abs(right[index]))
        }
        lock.lock()
        callbacks += 1
        frames += count
        peak = max(peak, localPeak)
        lock.unlock()
    }

    var snapshot: (callbacks: Int, frames: Int, peak: Float) {
        lock.lock()
        defer { lock.unlock() }
        return (callbacks, frames, peak)
    }
}

@MainActor
final class MacRealtimeValidationTests: XCTestCase {
    private let fixtureSampleRate: Double = 44_100

    private func makeTempDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("DabMixRealtime-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private func writeToneFLAC(
        named name: String,
        frequency: Double,
        amplitude: Float,
        duration: TimeInterval,
        in directory: URL
    ) throws -> URL {
        let url = directory.appendingPathComponent(name)
        let frameCount = Int((duration * fixtureSampleRate).rounded())
        let format = AVAudioFormat(
            standardFormatWithSampleRate: fixtureSampleRate,
            channels: 2
        )!
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatFLAC,
            AVSampleRateKey: fixtureSampleRate,
            AVNumberOfChannelsKey: 2
        ]
        let file = try AVAudioFile(
            forWriting: url,
            settings: settings,
            commonFormat: .pcmFormatFloat32,
            interleaved: false
        )
        let buffer = AVAudioPCMBuffer(
            pcmFormat: format,
            frameCapacity: AVAudioFrameCount(frameCount)
        )!
        buffer.frameLength = AVAudioFrameCount(frameCount)
        for channel in 0..<2 {
            let samples = buffer.floatChannelData![channel]
            for index in 0..<frameCount {
                let time = Double(index) / fixtureSampleRate
                samples[index] = amplitude * Float(sin(2 * Double.pi * frequency * time))
            }
        }
        try file.write(from: buffer)
        return url
    }

    private func makeAnalysis(
        key: String,
        bpm: Double,
        beatTimes: [TimeInterval],
        duration: TimeInterval
    ) -> TrackAnalysis {
        TrackAnalysis(
            contentKey: key,
            duration: duration,
            sampleRate: fixtureSampleRate,
            tempo: TempoEstimate(bpm: bpm, confidence: 1, beatTimes: beatTimes),
            key: KeyEstimate(tonic: .c, mode: .major, confidence: 1),
            energy: EnergyEstimate(
                averageRMS: 0.2,
                peak: 0.5,
                confidence: 1,
                samples: []
            ),
            cuePoints: []
        )
    }

    private func waitUntil(
        timeout: TimeInterval,
        _ condition: @MainActor () -> Bool
    ) async -> Bool {
        let deadline = realtimeNow() + timeout
        while realtimeNow() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return condition()
    }

    func testRealtimeBeatMatchTransitionRateRestoreAndNaturalEnd() async throws {
        try requireMacRealtimeValidation()
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let urlA = try writeToneFLAC(
            named: "rt-a.flac",
            frequency: 440,
            amplitude: 0.25,
            duration: 1.5,
            in: directory
        )
        let urlB = try writeToneFLAC(
            named: "rt-b.flac",
            frequency: 660,
            amplitude: 0.5,
            duration: 1.5,
            in: directory
        )
        let plan = BeatMatchPlanner().plan(BeatMatchPlanningInput(
            outgoingAnalysis: makeAnalysis(
                key: "a",
                bpm: 126,
                beatTimes: [0.5, 1.0],
                duration: 1.5
            ),
            incomingAnalysis: makeAnalysis(
                key: "b",
                bpm: 120,
                beatTimes: [0],
                duration: 1.5
            ),
            outgoingDuration: 1.5,
            incomingDuration: 1.5,
            configuredCrossfadeSeconds: 6
        ))
        XCTAssertEqual(plan.strategy, .beatMatchedCrossfade)
        let expectedRate = try XCTUnwrap(plan.incomingPlaybackRate)
        XCTAssertEqual(expectedRate, 1.05, accuracy: 1e-12)
        XCTAssertEqual(plan.outgoingPlaybackRate, 1.0)
        XCTAssertEqual(plan.startTime, 0.5)
        XCTAssertEqual(plan.duration ?? -1, 1.0, accuracy: 1e-12)

        let configuration = DabMixConfiguration(
            crossfadeSeconds: 6,
            player: DabPlayerConfiguration(
                startupBufferDuration: 0.02,
                targetBufferDuration: 0.5,
                outputSampleRate: nil,
                retryPolicy: RetryPolicy(maxRetries: 0, initialDelay: 0, maxDelay: 0)
            )
        )
        let player = DabMixPlayer(configuration: configuration)
        player.volume = 0.05
        let recorder = RealtimeMixEventRecorder()
        player.delegate = recorder

        let bus = try XCTUnwrap(player.bus as? DabMixerBus)
        let mixer = bus.mixer
        let outputSampleRate = mixer.sampleRate
        let deckA = mixer.decks[0]
        let deckB = mixer.decks[1]
        let tapCounter = RealtimeTapCounter()
        mixer.audioTap = { left, right, count, _ in
            tapCounter.record(left: left, right: right, count: count)
        }
        defer {
            mixer.audioTap = nil
            player.stop()
        }

        let start = realtimeNow()
        player.play(AudioEntry(id: "a", source: .file(url: urlA)))
        let startedA = await waitUntil(timeout: 5.0) {
            player.state == .playing(entryID: "a")
        }
        XCTAssertTrue(startedA)
        let startupLatency = realtimeNow() - start
        let startedAt = realtimeNow()

        player.replaceUpcoming(
            [AudioEntry(id: "b", source: .file(url: urlB))],
            beatMatchPlan: plan
        )
        let preloaded = await waitUntil(timeout: 5.0) {
            if let preload = player.preload, case .ready = preload.phase {
                return true
            }
            return false
        }
        XCTAssertTrue(preloaded)
        let preloadLatency = realtimeNow() - startedAt

        var underrunSamples = 0
        func sampleUnderruns() {
            if deckA.lastRenderUnderrun || deckB.lastRenderUnderrun || mixer.lastRenderUnderrun {
                underrunSamples += 1
            }
        }

        let began = await waitUntil(timeout: 6.0) {
            sampleUnderruns()
            return recorder.transitionBeganTime != nil
        }
        XCTAssertTrue(began)
        let beganAt = try XCTUnwrap(recorder.transitionBeganTime)
        let beganElapsed = beganAt - startedAt

        try await Task.sleep(nanoseconds: 200_000_000)
        sampleUnderruns()
        let midFadeRate = deckB.playbackRate
        let midFadeSteps = deckB.playbackRateSteps
        let midFadeClock = deckB.clock()
        let midFadeDeckTime = deckB.currentTime
        let midFadePlayerState = player.state

        let ended = await waitUntil(timeout: 5.0) {
            sampleUnderruns()
            return recorder.transitionEndedTime != nil
        }
        XCTAssertTrue(ended)
        let endedAt = try XCTUnwrap(recorder.transitionEndedTime)
        let fadeEventDelta = endedAt - beganAt

        try await Task.sleep(nanoseconds: 150_000_000)
        sampleUnderruns()
        let afterEndRate = deckB.playbackRate
        let afterEndSteps = deckB.playbackRateSteps
        let afterEndClock = deckB.clock()
        let afterEndPlayerState = player.state

        let stopped = await waitUntil(timeout: 6.0) {
            sampleUnderruns()
            return player.state == .stopped
        }
        XCTAssertTrue(stopped)
        let stoppedAt = realtimeNow()
        let totalFromStart = stoppedAt - startedAt
        let tap = tapCounter.snapshot

        XCTAssertLessThan(startupLatency, 1.0)
        XCTAssertLessThan(preloadLatency, 2.0)
        XCTAssertEqual(beganElapsed, 0.5, accuracy: 0.5)
        XCTAssertEqual(midFadeRate, Float(expectedRate), accuracy: 1e-4)
        XCTAssertEqual(midFadeSteps.count, 1)
        XCTAssertEqual(midFadeSteps.first?.rate, 1.0)
        XCTAssertEqual(midFadeClock?.playbackRate ?? -1, expectedRate, accuracy: 0.02)
        XCTAssertEqual(midFadeClock?.isAdvancing, true)
        XCTAssertGreaterThan(midFadeDeckTime, 0)
        XCTAssertEqual(midFadePlayerState, .playing(entryID: "b"))
        XCTAssertEqual(fadeEventDelta, 1.0, accuracy: 0.4)
        XCTAssertEqual(afterEndRate, 1.0, accuracy: 1e-4)
        XCTAssertTrue(afterEndSteps.isEmpty)
        XCTAssertEqual(afterEndClock?.playbackRate ?? -1, 1.0, accuracy: 0.02)
        XCTAssertEqual(afterEndPlayerState, .playing(entryID: "b"))
        XCTAssertEqual(totalFromStart, 1.95, accuracy: 0.9)
        XCTAssertEqual(underrunSamples, 0)
        XCTAssertEqual(recorder.count(of: .transitionBegan(
            fromEntryID: "a",
            toEntryID: "b",
            duration: 1
        )), 1)
        XCTAssertEqual(recorder.count(of: .transitionEnded(
            fromEntryID: "a",
            toEntryID: "b",
            completed: true
        )), 1)
        XCTAssertTrue(recorder.events.contains(.currentEntryChanged(entryID: "b")))
        XCTAssertEqual(recorder.queueEndedCount, 1)
        XCTAssertTrue(recorder.failures.isEmpty)
        XCTAssertGreaterThan(tap.callbacks, 0)
        XCTAssertGreaterThan(tap.frames, 0)
        XCTAssertGreaterThan(tap.peak, 0.002)
        print(
            "DABMIX_REALTIME beatMatch outputRate=\(outputSampleRate) "
                + "startupMs=\(startupLatency * 1000) "
                + "preloadMs=\(preloadLatency * 1000) "
                + "transitionBeganElapsedSec=\(beganElapsed) "
                + "midRate=\(midFadeRate) midClockRate=\(midFadeClock?.playbackRate ?? -1) "
                + "fadeEventDeltaSec=\(fadeEventDelta) "
                + "afterEndRate=\(afterEndRate) "
                + "totalFromStartSec=\(totalFromStart) "
                + "underrunSamples=\(underrunSamples) tapCallbacks=\(tap.callbacks) "
                + "tapFrames=\(tap.frames) tapPeak=\(tap.peak)"
        )
    }

    func testRealtimeFilterSweepTransitionRateRestoreAndNaturalEnd() async throws {
        try requireMacRealtimeValidation()
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let urlA = try writeToneFLAC(
            named: "rt-filter-a.flac",
            frequency: 3_000,
            amplitude: 0.25,
            duration: 1.5,
            in: directory
        )
        let urlB = try writeToneFLAC(
            named: "rt-filter-b.flac",
            frequency: 4_000,
            amplitude: 0.5,
            duration: 1.5,
            in: directory
        )
        let outgoing = makeAnalysis(
            key: "a",
            bpm: 126,
            beatTimes: [0.5, 1.0],
            duration: 1.5
        )
        let incoming = makeAnalysis(
            key: "b",
            bpm: 120,
            beatTimes: [0],
            duration: 1.5
        )
        let plan = BeatMatchPlanner().plan(BeatMatchPlanningInput(
            outgoingAnalysis: outgoing,
            incomingAnalysis: incoming,
            outgoingDuration: 1.5,
            incomingDuration: 1.5,
            configuredCrossfadeSeconds: 6
        ))
        XCTAssertEqual(plan.strategy, .beatMatchedCrossfade)
        let expectedRate = try XCTUnwrap(plan.incomingPlaybackRate)
        XCTAssertEqual(expectedRate, 1.05, accuracy: 1e-12)
        let filterPlan = FilterSweepPlanner().plan(FilterSweepPlanningInput(
            beatMatchPlan: plan,
            outgoingAnalysis: outgoing,
            incomingAnalysis: incoming
        ))
        XCTAssertEqual(filterPlan.strategy, .lowPassSweep)
        XCTAssertEqual(filterPlan.minimumCutoffHz, 300)
        XCTAssertNil(filterPlan.fallbackReason)

        let configuration = DabMixConfiguration(
            crossfadeSeconds: 6,
            player: DabPlayerConfiguration(
                startupBufferDuration: 0.02,
                targetBufferDuration: 0.5,
                outputSampleRate: nil,
                retryPolicy: RetryPolicy(maxRetries: 0, initialDelay: 0, maxDelay: 0)
            )
        )
        let player = DabMixPlayer(configuration: configuration)
        player.volume = 0.05
        let recorder = RealtimeMixEventRecorder()
        player.delegate = recorder

        let bus = try XCTUnwrap(player.bus as? DabMixerBus)
        let mixer = bus.mixer
        let outputSampleRate = mixer.sampleRate
        let deckA = mixer.decks[0]
        let deckB = mixer.decks[1]
        let tapCounter = RealtimeTapCounter()
        mixer.audioTap = { left, right, count, _ in
            tapCounter.record(left: left, right: right, count: count)
        }
        defer {
            mixer.audioTap = nil
            player.stop()
        }

        let start = realtimeNow()
        player.play(AudioEntry(id: "a", source: .file(url: urlA)))
        let startedA = await waitUntil(timeout: 5.0) {
            player.state == .playing(entryID: "a")
        }
        XCTAssertTrue(startedA)
        let startupLatency = realtimeNow() - start
        let startedAt = realtimeNow()

        player.replaceUpcoming(
            [AudioEntry(id: "b", source: .file(url: urlB))],
            beatMatchPlan: plan,
            filterSweepPlan: filterPlan
        )
        let preloaded = await waitUntil(timeout: 5.0) {
            if let preload = player.preload, case .ready = preload.phase {
                return true
            }
            return false
        }
        XCTAssertTrue(preloaded)
        let preloadLatency = realtimeNow() - startedAt

        var underrunSamples = 0
        func sampleUnderruns() {
            if deckA.lastRenderUnderrun || deckB.lastRenderUnderrun || mixer.lastRenderUnderrun {
                underrunSamples += 1
            }
        }

        let began = await waitUntil(timeout: 6.0) {
            sampleUnderruns()
            return recorder.transitionBeganTime != nil
        }
        XCTAssertTrue(began)
        let beganAt = try XCTUnwrap(recorder.transitionBeganTime)
        let beganElapsed = beganAt - startedAt

        try await Task.sleep(nanoseconds: 200_000_000)
        sampleUnderruns()
        let midFadeRate = deckB.playbackRate
        let midFadeSteps = deckB.playbackRateSteps
        let midFadeClock = deckB.clock()
        let midFadePlayerState = player.state
        let activeDiagnostics = player.transitionDiagnostics
        let activeOutgoingFilterPoints = deckA.filterPoints
        let activeIncomingFilterPoints = deckB.filterPoints

        let ended = await waitUntil(timeout: 5.0) {
            sampleUnderruns()
            return recorder.transitionEndedTime != nil
        }
        XCTAssertTrue(ended)
        let endedAt = try XCTUnwrap(recorder.transitionEndedTime)
        let fadeEventDelta = endedAt - beganAt

        try await Task.sleep(nanoseconds: 150_000_000)
        sampleUnderruns()
        let afterEndRate = deckB.playbackRate
        let afterEndSteps = deckB.playbackRateSteps
        let afterEndClock = deckB.clock()
        let afterEndPlayerState = player.state
        let endedDiagnostics = player.transitionDiagnostics
        let afterEndOutgoingFilterCount = deckA.filterPoints.count
        let afterEndIncomingFilterCount = deckB.filterPoints.count

        let stopped = await waitUntil(timeout: 6.0) {
            sampleUnderruns()
            return player.state == .stopped
        }
        XCTAssertTrue(stopped)
        let stoppedAt = realtimeNow()
        let totalFromStart = stoppedAt - startedAt
        let tap = tapCounter.snapshot

        XCTAssertLessThan(startupLatency, 1.0)
        XCTAssertLessThan(preloadLatency, 2.0)
        XCTAssertEqual(beganElapsed, 0.5, accuracy: 0.5)
        XCTAssertEqual(midFadeRate, Float(expectedRate), accuracy: 1e-4)
        XCTAssertEqual(midFadeSteps.count, 1)
        XCTAssertEqual(midFadeSteps.first?.rate, 1.0)
        XCTAssertEqual(midFadeClock?.playbackRate ?? -1, expectedRate, accuracy: 0.02)
        XCTAssertEqual(midFadeClock?.isAdvancing, true)
        XCTAssertEqual(midFadePlayerState, .playing(entryID: "b"))
        XCTAssertEqual(activeDiagnostics?.filterSweepApplied, true)
        XCTAssertEqual(activeDiagnostics?.filterSweepMinimumCutoffHz, 300)
        XCTAssertEqual(activeDiagnostics?.incomingPlaybackRate ?? -1, expectedRate, accuracy: 1e-12)
        XCTAssertEqual(activeDiagnostics?.isActive, true)
        XCTAssertNil(activeDiagnostics?.completed)
        XCTAssertEqual(activeDiagnostics?.restoredToUnity, false)
        XCTAssertEqual(activeOutgoingFilterPoints.count, 2)
        XCTAssertEqual(activeIncomingFilterPoints.count, 3)
        XCTAssertEqual(activeIncomingFilterPoints.first?.cutoffHz, 300)
        XCTAssertEqual(activeIncomingFilterPoints.last?.isBypassed, true)
        XCTAssertEqual(
            activeIncomingFilterPoints.last?.busFrame,
            activeDiagnostics?.endBusFrame
        )
        XCTAssertEqual(activeOutgoingFilterPoints.last?.cutoffHz, 300)
        XCTAssertEqual(
            activeOutgoingFilterPoints.first?.busFrame,
            activeDiagnostics?.startBusFrame
        )
        XCTAssertEqual(activeOutgoingFilterPoints.last?.busFrame, activeDiagnostics?.endBusFrame)
        XCTAssertEqual(fadeEventDelta, 1.0, accuracy: 0.4)
        XCTAssertEqual(afterEndRate, 1.0, accuracy: 1e-4)
        XCTAssertTrue(afterEndSteps.isEmpty)
        XCTAssertEqual(afterEndClock?.playbackRate ?? -1, 1.0, accuracy: 0.02)
        XCTAssertEqual(afterEndPlayerState, .playing(entryID: "b"))
        XCTAssertEqual(endedDiagnostics?.filterSweepApplied, true)
        XCTAssertEqual(endedDiagnostics?.filterSweepMinimumCutoffHz, 300)
        XCTAssertEqual(endedDiagnostics?.completed, true)
        XCTAssertEqual(endedDiagnostics?.restoredToUnity, true)
        XCTAssertEqual(endedDiagnostics?.isActive, false)
        XCTAssertEqual(afterEndOutgoingFilterCount, 0)
        XCTAssertEqual(afterEndIncomingFilterCount, 0)
        XCTAssertEqual(totalFromStart, 1.95, accuracy: 0.9)
        XCTAssertEqual(underrunSamples, 0)
        XCTAssertEqual(recorder.count(of: .transitionBegan(
            fromEntryID: "a",
            toEntryID: "b",
            duration: 1
        )), 1)
        XCTAssertEqual(recorder.count(of: .transitionEnded(
            fromEntryID: "a",
            toEntryID: "b",
            completed: true
        )), 1)
        XCTAssertTrue(recorder.events.contains(.currentEntryChanged(entryID: "b")))
        XCTAssertEqual(recorder.queueEndedCount, 1)
        XCTAssertTrue(recorder.failures.isEmpty)
        XCTAssertGreaterThan(tap.callbacks, 0)
        XCTAssertGreaterThan(tap.frames, 0)
        XCTAssertGreaterThan(tap.peak, 0.002)
        print(
            "DABMIX_REALTIME filterSweep outputRate=\(outputSampleRate) "
                + "startupMs=\(startupLatency * 1000) "
                + "preloadMs=\(preloadLatency * 1000) "
                + "transitionBeganElapsedSec=\(beganElapsed) "
                + "midRate=\(midFadeRate) midClockRate=\(midFadeClock?.playbackRate ?? -1) "
                + "filterCutoff=\(activeDiagnostics?.filterSweepMinimumCutoffHz ?? -1) "
                + "outgoingPoints=\(activeOutgoingFilterPoints.count) "
                + "incomingPoints=\(activeIncomingFilterPoints.count) "
                + "fadeEventDeltaSec=\(fadeEventDelta) "
                + "afterEndRate=\(afterEndRate) "
                + "filterPointsAfterEnd=\(afterEndOutgoingFilterCount + afterEndIncomingFilterCount) "
                + "totalFromStartSec=\(totalFromStart) "
                + "underrunSamples=\(underrunSamples) tapCallbacks=\(tap.callbacks) "
                + "tapFrames=\(tap.frames) tapPeak=\(tap.peak)"
        )
    }

    func testRealtimeBeatMatchRateRecoveryFilterAndNaturalEnd() async throws {
        try requireMacRealtimeValidation()
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let urlA = try writeToneFLAC(
            named: "rt-recovery-a.flac",
            frequency: 3_000,
            amplitude: 0.25,
            duration: 1.5,
            in: directory
        )
        let urlB = try writeToneFLAC(
            named: "rt-recovery-b.flac",
            frequency: 4_000,
            amplitude: 0.5,
            duration: 3.0,
            in: directory
        )
        let outgoing = makeAnalysis(
            key: "a",
            bpm: 126,
            beatTimes: [0.5, 1.0],
            duration: 1.5
        )
        let incoming = makeAnalysis(
            key: "b",
            bpm: 120,
            beatTimes: [0],
            duration: 3.0
        )
        let plan = BeatMatchPlanner(
            configuration: BeatMatchConfiguration(rateRecoveryDuration: 1.5)
        ).plan(BeatMatchPlanningInput(
            outgoingAnalysis: outgoing,
            incomingAnalysis: incoming,
            outgoingDuration: 1.5,
            incomingDuration: 3.0,
            configuredCrossfadeSeconds: 6
        ))
        XCTAssertEqual(plan.strategy, .beatMatchedCrossfade)
        let expectedRate = try XCTUnwrap(plan.incomingPlaybackRate)
        XCTAssertEqual(expectedRate, 1.05, accuracy: 1e-12)
        XCTAssertEqual(plan.startTime, 0.5)
        XCTAssertEqual(plan.duration ?? -1, 1.0, accuracy: 1e-12)
        XCTAssertEqual(plan.rateRecoveryDuration ?? -1, 1.5, accuracy: 1e-12)
        let filterPlan = FilterSweepPlanner().plan(FilterSweepPlanningInput(
            beatMatchPlan: plan,
            outgoingAnalysis: outgoing,
            incomingAnalysis: incoming
        ))
        XCTAssertEqual(filterPlan.strategy, .lowPassSweep)

        let configuration = DabMixConfiguration(
            crossfadeSeconds: 6,
            player: DabPlayerConfiguration(
                startupBufferDuration: 0.02,
                targetBufferDuration: 0.5,
                outputSampleRate: nil,
                retryPolicy: RetryPolicy(maxRetries: 0, initialDelay: 0, maxDelay: 0)
            )
        )
        let player = DabMixPlayer(configuration: configuration)
        player.volume = 0.05
        let recorder = RealtimeMixEventRecorder()
        player.delegate = recorder

        let bus = try XCTUnwrap(player.bus as? DabMixerBus)
        let mixer = bus.mixer
        let outputSampleRate = mixer.sampleRate
        let deckA = mixer.decks[0]
        let deckB = mixer.decks[1]
        let tapCounter = RealtimeTapCounter()
        mixer.audioTap = { left, right, count, _ in
            tapCounter.record(left: left, right: right, count: count)
        }
        defer {
            mixer.audioTap = nil
            player.stop()
        }

        let start = realtimeNow()
        player.play(AudioEntry(id: "a", source: .file(url: urlA)))
        let startedA = await waitUntil(timeout: 5.0) {
            player.state == .playing(entryID: "a")
        }
        XCTAssertTrue(startedA)
        let startupLatency = realtimeNow() - start
        let startedAt = realtimeNow()

        player.replaceUpcoming(
            [AudioEntry(id: "b", source: .file(url: urlB))],
            beatMatchPlan: plan,
            filterSweepPlan: filterPlan
        )
        let preloaded = await waitUntil(timeout: 5.0) {
            if let preload = player.preload, case .ready = preload.phase {
                return true
            }
            return false
        }
        XCTAssertTrue(preloaded)
        let preloadLatency = realtimeNow() - startedAt

        var underrunSamples = 0
        func sampleUnderruns() {
            if deckA.lastRenderUnderrun || deckB.lastRenderUnderrun || mixer.lastRenderUnderrun {
                underrunSamples += 1
            }
        }

        let began = await waitUntil(timeout: 6.0) {
            sampleUnderruns()
            return recorder.transitionBeganTime != nil
        }
        XCTAssertTrue(began)
        _ = try XCTUnwrap(recorder.transitionBeganTime)

        try await Task.sleep(nanoseconds: 200_000_000)
        sampleUnderruns()
        let midFadeRate = deckB.playbackRate
        let midFadeClock = deckB.clock()
        let midFadeRamp = deckB.playbackRateRamp
        let activeDiagnostics = player.transitionDiagnostics
        let midFadeIncomingFilterPoints = deckB.filterPoints

        let ended = await waitUntil(timeout: 5.0) {
            sampleUnderruns()
            return recorder.transitionEndedTime != nil
        }
        XCTAssertTrue(ended)
        sampleUnderruns()
        let endedFadeDiagnostics = player.transitionDiagnostics
        let postFadeScalarRate = deckB.playbackRate
        let postFadeRamp = deckB.playbackRateRamp
        let postFadeOutgoingFilterCount = deckA.filterPoints.count
        let postFadeIncomingFilterCount = deckB.filterPoints.count

        let recoveryCompleted = await waitUntil(timeout: 5.0) {
            sampleUnderruns()
            return player.transitionDiagnostics?.restoredToUnity == true
        }
        XCTAssertTrue(recoveryCompleted)
        let recoveryCompletedAt = realtimeNow()
        sampleUnderruns()
        let recoveredDiagnostics = player.transitionDiagnostics
        let recoveredScalarRate = deckB.playbackRate
        let recoveredRamp = deckB.playbackRateRamp
        let recoveredSteps = deckB.playbackRateSteps
        let recoveredClock = deckB.clock()

        let stopped = await waitUntil(timeout: 6.0) {
            sampleUnderruns()
            return player.state == .stopped
        }
        XCTAssertTrue(stopped)
        let stoppedAt = realtimeNow()
        let totalFromStart = stoppedAt - startedAt
        let recoveryElapsed = recoveryCompletedAt
            - (recorder.transitionEndedTime ?? recoveryCompletedAt)
        let tap = tapCounter.snapshot

        let expectedRecoveryFrames = Int64((1.5 * outputSampleRate).rounded())
        let endBusFrame = activeDiagnostics?.endBusFrame ?? -1
        let expectedRamp = DeckPlaybackRateRamp(
            startBusFrame: endBusFrame,
            endBusFrame: endBusFrame + expectedRecoveryFrames,
            startRate: Float(expectedRate),
            endRate: 1.0
        )

        XCTAssertLessThan(startupLatency, 1.0)
        XCTAssertLessThan(preloadLatency, 2.0)
        XCTAssertEqual(midFadeRate, Float(expectedRate), accuracy: 1e-4)
        XCTAssertEqual(midFadeClock?.playbackRate ?? -1, expectedRate, accuracy: 0.02)
        XCTAssertEqual(midFadeRamp, expectedRamp)
        XCTAssertEqual(activeDiagnostics?.filterSweepApplied, true)
        XCTAssertEqual(activeDiagnostics?.filterSweepMinimumCutoffHz, 300)
        XCTAssertEqual(midFadeIncomingFilterPoints.count, 3)
        XCTAssertEqual(activeDiagnostics?.rateRecoveryDuration ?? -1, 1.5, accuracy: 1e-12)
        XCTAssertEqual(
            activeDiagnostics?.rateRecoveryEndBusFrame,
            endBusFrame + expectedRecoveryFrames
        )
        XCTAssertEqual(activeDiagnostics?.restoredToUnity, false)
        XCTAssertEqual(endedFadeDiagnostics?.completed, true)
        XCTAssertEqual(endedFadeDiagnostics?.restoredToUnity, false)
        XCTAssertEqual(endedFadeDiagnostics?.rateRecoveryDuration ?? -1, 1.5, accuracy: 1e-12)
        XCTAssertEqual(
            endedFadeDiagnostics?.rateRecoveryEndBusFrame,
            endBusFrame + expectedRecoveryFrames
        )
        XCTAssertEqual(postFadeScalarRate, Float(expectedRate), accuracy: 1e-4)
        XCTAssertEqual(postFadeRamp, expectedRamp)
        XCTAssertEqual(postFadeOutgoingFilterCount, 0)
        XCTAssertEqual(postFadeIncomingFilterCount, 0)
        XCTAssertEqual(recoveredDiagnostics?.restoredToUnity, true)
        XCTAssertEqual(recoveredDiagnostics?.completed, true)
        XCTAssertEqual(recoveredDiagnostics?.filterSweepApplied, true)
        XCTAssertEqual(recoveredDiagnostics?.rateRecoveryDuration ?? -1, 1.5, accuracy: 1e-12)
        XCTAssertEqual(
            recoveredDiagnostics?.rateRecoveryEndBusFrame,
            endBusFrame + expectedRecoveryFrames
        )
        XCTAssertEqual(recoveredScalarRate, 1.0, accuracy: 1e-4)
        XCTAssertNil(recoveredRamp)
        XCTAssertTrue(recoveredSteps.isEmpty)
        XCTAssertEqual(recoveredClock?.playbackRate ?? -1, 1.0, accuracy: 0.02)
        XCTAssertEqual(underrunSamples, 0)
        XCTAssertEqual(recorder.count(of: .transitionBegan(
            fromEntryID: "a",
            toEntryID: "b",
            duration: 1
        )), 1)
        XCTAssertEqual(recorder.count(of: .transitionEnded(
            fromEntryID: "a",
            toEntryID: "b",
            completed: true
        )), 1)
        XCTAssertTrue(recorder.events.contains(.currentEntryChanged(entryID: "b")))
        XCTAssertEqual(recorder.queueEndedCount, 1)
        XCTAssertTrue(recorder.failures.isEmpty)
        XCTAssertGreaterThan(tap.callbacks, 0)
        XCTAssertGreaterThan(tap.frames, 0)
        XCTAssertGreaterThan(tap.peak, 0.002)
        print(
            "DABMIX_REALTIME rateRecovery outputRate=\(outputSampleRate) "
                + "startupMs=\(startupLatency * 1000) "
                + "preloadMs=\(preloadLatency * 1000) "
                + "midRate=\(midFadeRate) midClockRate=\(midFadeClock?.playbackRate ?? -1) "
                + "recoveryDuration=\(activeDiagnostics?.rateRecoveryDuration ?? -1) "
                + "recoveryFrames=\(expectedRecoveryFrames) "
                + "filterCutoff=\(activeDiagnostics?.filterSweepMinimumCutoffHz ?? -1) "
                + "postFadeScalarRate=\(postFadeScalarRate) "
                + "recoveryCompletionSec=\(recoveryElapsed) "
                + "recoveredRate=\(recoveredScalarRate) "
                + "totalFromStartSec=\(totalFromStart) "
                + "underrunSamples=\(underrunSamples) tapCallbacks=\(tap.callbacks) "
                + "tapFrames=\(tap.frames) tapPeak=\(tap.peak)"
        )
    }
}
