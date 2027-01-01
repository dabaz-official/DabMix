import AVFoundation
import DabPlayer
import XCTest
@testable import DabMix

@MainActor
private final class RealMixerEventRecorder: DabMixPlayerDelegate {
    var events: [DabMixPlayerEvent] = []

    func dabMixPlayer(_ player: DabMixPlayer, didEmit event: DabMixPlayerEvent) {
        events.append(event)
    }

    func count(of event: DabMixPlayerEvent) -> Int {
        events.filter { $0 == event }.count
    }
}

private actor FailOnceResolver {
    private var attempts = 0
    let url: URL

    init(url: URL) {
        self.url = url
    }

    var attemptCount: Int {
        attempts
    }

    func resolve(_ reason: ResolveReason) async throws -> AudioSource {
        attempts += 1
        if attempts == 1 {
            throw NSError(
                domain: "RealMixerManualRenderingTests",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "simulated preload failure"]
            )
        }
        return .file(url: url)
    }
}

private actor CountingResolver {
    private var calls = 0
    let url: URL

    init(url: URL) {
        self.url = url
    }

    var callCount: Int {
        calls
    }

    func resolve(_ reason: ResolveReason) async throws -> AudioSource {
        calls += 1
        return .file(url: url)
    }
}

@MainActor
final class RealMixerManualRenderingTests: XCTestCase {
    private let sampleRate: Double = 8_000

    private func makeEntry(_ id: String, url: URL) -> AudioEntry {
        AudioEntry(id: id, source: .file(url: url))
    }

    private func makeTempDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("DabMixTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private func writeFLAC(
        named name: String,
        amplitude: Float,
        duration: TimeInterval,
        in directory: URL
    ) throws -> URL {
        let url = directory.appendingPathComponent(name)
        let frameCount = Int((duration * sampleRate).rounded())
        let format = AVAudioFormat(
            standardFormatWithSampleRate: sampleRate,
            channels: 2
        )!
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatFLAC,
            AVSampleRateKey: sampleRate,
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
                samples[index] = amplitude
            }
        }
        try file.write(from: buffer)
        return url
    }

    private func writeTonesFLAC(
        named name: String,
        tones: [(frequency: Double, amplitude: Float)],
        duration: TimeInterval,
        in directory: URL
    ) throws -> URL {
        let url = directory.appendingPathComponent(name)
        let frameCount = Int((duration * sampleRate).rounded())
        let format = AVAudioFormat(
            standardFormatWithSampleRate: sampleRate,
            channels: 2
        )!
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatFLAC,
            AVSampleRateKey: sampleRate,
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
                let time = Double(index) / sampleRate
                var value: Float = 0
                for tone in tones {
                    value += tone.amplitude * Float(
                        sin(2 * Double.pi * tone.frequency * time)
                    )
                }
                samples[index] = value
            }
        }
        try file.write(from: buffer)
        return url
    }

    private func makeAnalysis(
        key: String,
        duration: TimeInterval,
        beatTimes: [TimeInterval],
        bpm: Double = 120
    ) -> TrackAnalysis {
        TrackAnalysis(
            contentKey: key,
            duration: duration,
            sampleRate: sampleRate,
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

    private func rms(_ samples: [Float], range: Range<Int>) -> Double {
        var sum = 0.0
        for index in range {
            let value = Double(samples[index])
            sum += value * value
        }
        return (sum / Double(range.count)).squareRoot()
    }

    private func makeContext(
        crossfadeSeconds: Int,
        targetBufferDuration: TimeInterval = 1.1
    ) -> (player: DabMixPlayer, bus: DabMixerBus, recorder: RealMixerEventRecorder) {
        let configuration = DabMixConfiguration(
            crossfadeSeconds: crossfadeSeconds,
            player: DabPlayerConfiguration(
                startupBufferDuration: 0.02,
                targetBufferDuration: targetBufferDuration,
                outputSampleRate: sampleRate,
                retryPolicy: RetryPolicy(maxRetries: 0, initialDelay: 0, maxDelay: 0)
            )
        )
        let bus = DabMixerBus(
            configuration: configuration.player,
            renderingMode: .manualRendering,
            declickFrameCount: 0
        )
        let player = DabMixPlayer(configuration: configuration, manualTicking: true, bus: bus)
        let recorder = RealMixerEventRecorder()
        player.delegate = recorder
        return (player, bus, recorder)
    }

    private func waitUntil(
        timeout: TimeInterval = 5.0,
        _ condition: @MainActor () -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 2_000_000)
        }
        return condition()
    }

    private func isPreloadReady(_ player: DabMixPlayer) -> Bool {
        guard let preload = player.preload else { return false }
        if case .ready = preload.phase { return true }
        return false
    }

    private func render(
        player: DabMixPlayer,
        bus: DabMixerBus,
        totalFrames: Int,
        chunk: Int
    ) throws -> (left: [Float], right: [Float]) {
        var left: [Float] = []
        var right: [Float] = []
        left.reserveCapacity(totalFrames)
        right.reserveCapacity(totalFrames)
        var rendered = 0
        while rendered < totalFrames {
            let count = min(chunk, totalFrames - rendered)
            let block = try bus.mixer.renderOffline(frames: count)
            XCTAssertEqual(block.frameCount, count)
            left.append(contentsOf: block.left)
            right.append(contentsOf: block.right)
            player.tick()
            rendered += count
        }
        return (left, right)
    }

    private func envelopeGain(
        _ envelope: DeckGainEnvelope,
        at frame: Int64,
        fallback: Float
    ) -> Float {
        let points = envelope.points
        guard let first = points.first, let last = points.last else { return fallback }
        if frame < first.frame { return fallback }
        if frame >= last.frame { return last.gain }
        for index in 0..<(points.count - 1) {
            let left = points[index]
            let right = points[index + 1]
            if frame >= left.frame, frame <= right.frame {
                if frame == left.frame { return left.gain }
                if frame == right.frame { return right.gain }
                let fraction = Float(frame - left.frame) / Float(right.frame - left.frame)
                return left.gain + fraction * (right.gain - left.gain)
            }
        }
        return last.gain
    }

    func testRealMixerBeatMatchRateRecoverySmoothlyRampsAndCompletes() async throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let urlA = try writeFLAC(
            named: "recovery-a.flac",
            amplitude: 0.25,
            duration: 2.0,
            in: directory
        )
        let urlB = try writeFLAC(
            named: "recovery-b.flac",
            amplitude: 0.5,
            duration: 3.0,
            in: directory
        )
        let outgoing = makeAnalysis(
            key: "a",
            duration: 2.0,
            beatTimes: [1.0],
            bpm: 126
        )
        let incoming = makeAnalysis(
            key: "b",
            duration: 3.0,
            beatTimes: [0],
            bpm: 120
        )
        let plan = BeatMatchPlanner(
            configuration: BeatMatchConfiguration(rateRecoveryDuration: 1.5)
        ).plan(BeatMatchPlanningInput(
            outgoingAnalysis: outgoing,
            incomingAnalysis: incoming,
            outgoingDuration: 2.0,
            incomingDuration: 3.0,
            configuredCrossfadeSeconds: 6
        ))
        XCTAssertEqual(plan.strategy, .beatMatchedCrossfade)
        XCTAssertEqual(plan.incomingPlaybackRate ?? -1, 1.05, accuracy: 1e-12)
        XCTAssertEqual(plan.startTime, 1.0)
        XCTAssertEqual(plan.duration, 1.0)
        XCTAssertEqual(plan.rateRecoveryDuration ?? -1, 1.5, accuracy: 1e-12)

        let context = makeContext(crossfadeSeconds: 6)
        context.player.play(makeEntry("a", url: urlA))
        let startedA = await waitUntil {
            context.player.state == .playing(entryID: "a")
        }
        XCTAssertTrue(startedA)
        context.player.replaceUpcoming(
            [makeEntry("b", url: urlB)],
            beatMatchPlan: plan
        )
        let preloaded = await waitUntil {
            isPreloadReady(context.player)
        }
        XCTAssertTrue(preloaded)

        let expectedRamp = DeckPlaybackRateRamp(
            startBusFrame: 16_000,
            endBusFrame: 28_000,
            startRate: 1.05,
            endRate: 1.0
        )
        var midFadeRate: Float?
        var midFadeClockRate: Double?
        var midFadeRamp: DeckPlaybackRateRamp?
        var activeDiagnostics: DabMixTransitionDiagnostics?
        var midRecoveryScalarRate: Float?
        var midRecoveryClockRate: Double?
        var midRecoveryRamp: DeckPlaybackRateRamp?
        var midRecoveryDiagnostics: DabMixTransitionDiagnostics?
        var afterRecoveryRate: Float?
        var afterRecoveryClockRate: Double?
        var afterRecoveryRamp: DeckPlaybackRateRamp?
        var afterRecoveryDiagnostics: DabMixTransitionDiagnostics?

        var left: [Float] = []
        left.reserveCapacity(32_000)
        var rendered = 0
        while rendered < 32_000 {
            let count = min(160, 32_000 - rendered)
            let block = try context.bus.mixer.renderOffline(frames: count)
            XCTAssertEqual(block.frameCount, count)
            left.append(contentsOf: block.left)
            context.player.tick()
            rendered += count
            let busFrame = context.bus.mixer.renderedFrames
            let deckB = context.bus.mixer.decks[1]
            if midFadeRate == nil, busFrame >= 12_000, context.player.transition != nil {
                midFadeRate = deckB.playbackRate
                midFadeClockRate = deckB.clock()?.playbackRate
                midFadeRamp = deckB.playbackRateRamp
                activeDiagnostics = context.player.transitionDiagnostics
            }
            if midRecoveryClockRate == nil,
               busFrame >= 22_000,
               context.player.transition == nil {
                midRecoveryScalarRate = deckB.playbackRate
                midRecoveryClockRate = deckB.clock()?.playbackRate
                midRecoveryRamp = deckB.playbackRateRamp
                midRecoveryDiagnostics = context.player.transitionDiagnostics
            }
            if afterRecoveryRate == nil,
               busFrame >= 29_000,
               context.player.transition == nil {
                afterRecoveryRate = deckB.playbackRate
                afterRecoveryClockRate = deckB.clock()?.playbackRate
                afterRecoveryRamp = deckB.playbackRateRamp
                afterRecoveryDiagnostics = context.player.transitionDiagnostics
            }
        }

        XCTAssertEqual(midFadeRate ?? -1, 1.05, accuracy: 1e-4)
        XCTAssertEqual(midFadeClockRate ?? -1, 1.05, accuracy: 0.01)
        XCTAssertEqual(midFadeRamp, expectedRamp)
        XCTAssertEqual(activeDiagnostics?.rateRestoreBusFrame, 16_000)
        XCTAssertEqual(activeDiagnostics?.rateRecoveryDuration ?? -1, 1.5, accuracy: 1e-12)
        XCTAssertEqual(activeDiagnostics?.rateRecoveryEndBusFrame, 28_000)
        XCTAssertEqual(activeDiagnostics?.restoredToUnity, false)
        XCTAssertEqual(activeDiagnostics?.isActive, true)

        XCTAssertEqual(midRecoveryScalarRate ?? -1, 1.05, accuracy: 1e-4)
        XCTAssertEqual(midRecoveryRamp, expectedRamp)
        let midRecoveryRate = try XCTUnwrap(midRecoveryClockRate)
        XCTAssertGreaterThan(midRecoveryRate, 1.015)
        XCTAssertLessThan(midRecoveryRate, 1.035)
        XCTAssertEqual(midRecoveryDiagnostics?.completed, true)
        XCTAssertEqual(midRecoveryDiagnostics?.restoredToUnity, false)
        XCTAssertEqual(midRecoveryDiagnostics?.rateRecoveryEndBusFrame, 28_000)

        XCTAssertEqual(afterRecoveryRate ?? -1, 1.0, accuracy: 1e-4)
        XCTAssertNil(afterRecoveryRamp)
        XCTAssertEqual(afterRecoveryClockRate ?? -1, 1.0, accuracy: 0.01)
        XCTAssertEqual(afterRecoveryDiagnostics?.restoredToUnity, true)
        XCTAssertEqual(afterRecoveryDiagnostics?.rateRecoveryDuration ?? -1, 1.5, accuracy: 1e-12)
        XCTAssertEqual(afterRecoveryDiagnostics?.rateRecoveryEndBusFrame, 28_000)
        XCTAssertTrue(context.bus.mixer.decks[1].playbackRateSteps.isEmpty)

        XCTAssertEqual(left[0], 0.25, accuracy: 1e-4)
        XCTAssertTrue(left.allSatisfy(\.isFinite))
        XCTAssertEqual(context.recorder.count(of: .transitionBegan(
            fromEntryID: "a",
            toEntryID: "b",
            duration: 1
        )), 1)
        XCTAssertEqual(context.recorder.count(of: .transitionEnded(
            fromEntryID: "a",
            toEntryID: "b",
            completed: true
        )), 1)
        let stopped = await waitUntil(timeout: 5.0) {
            context.player.state == .stopped
        }
        XCTAssertTrue(stopped)
        XCTAssertNil(context.player.transition)
        XCTAssertTrue(context.bus.mixer.decks[0].playbackRateRamp == nil)
        XCTAssertTrue(context.bus.mixer.decks[1].playbackRateRamp == nil)
    }

    func testRealMixerPreparedActiveEntryIsSilentUntilResumeAndReusesBuffer() async throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = try writeFLAC(
            named: "prepared.flac",
            amplitude: 0.5,
            duration: 2.0,
            in: directory
        )
        let resolver = CountingResolver(url: url)
        let entry = AudioEntry(id: "a", resolver: { reason in
            try await resolver.resolve(reason)
        })
        let context = makeContext(crossfadeSeconds: 6)
        let player = context.player
        let bus = context.bus

        player.prepare(entry, from: 1.0)
        let prepared = await waitUntil {
            player.state == .paused(entryID: "a")
                && context.recorder.count(of: .prepared(entryID: "a")) == 1
        }
        XCTAssertTrue(prepared)
        XCTAssertEqual(player.currentEntry?.id, "a")
        XCTAssertEqual(player.currentTime, 1.0, accuracy: 0.02)
        let callsAfterPrepare = await resolver.callCount
        XCTAssertEqual(callsAfterPrepare, 1)
        XCTAssertEqual(context.recorder.count(of: .currentEntryChanged(entryID: "a")), 0)

        let silent = try render(
            player: player,
            bus: bus,
            totalFrames: 800,
            chunk: 160
        )
        XCTAssertTrue(silent.left.allSatisfy { abs($0) < 1e-5 })
        XCTAssertTrue(silent.right.allSatisfy { abs($0) < 1e-5 })

        player.resume()
        let playing = await waitUntil {
            player.state == .playing(entryID: "a")
        }
        XCTAssertTrue(playing)
        let audible = try render(
            player: player,
            bus: bus,
            totalFrames: 1_600,
            chunk: 160
        )
        let callsAfterResume = await resolver.callCount
        XCTAssertEqual(callsAfterResume, 1)
        XCTAssertGreaterThan(rms(audible.left, range: 160..<1_600), 0.05)
        XCTAssertEqual(context.recorder.count(of: .currentEntryChanged(entryID: "a")), 1)
    }

    func testRealMixerCrossfadeMatchesEqualPowerAndHandsOffExactly() async throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let urlA = try writeFLAC(
            named: "a.flac",
            amplitude: 0.25,
            duration: 1.5,
            in: directory
        )
        let urlB = try writeFLAC(
            named: "b.flac",
            amplitude: 0.5,
            duration: 1.25,
            in: directory
        )

        let context = makeContext(crossfadeSeconds: 1)
        context.player.play(makeEntry("a", url: urlA))
        let startedA = await waitUntil {
            context.player.state == .playing(entryID: "a")
        }
        XCTAssertTrue(startedA)
        context.player.replaceUpcoming([makeEntry("b", url: urlB)])
        let preloaded = await waitUntil {
            isPreloadReady(context.player)
        }
        XCTAssertTrue(preloaded)

        let rendered = try render(
            player: context.player,
            bus: context.bus,
            totalFrames: 14_000,
            chunk: 160
        )

        let fadeStart = 4_000
        let fadeFrames = 8_000
        let fadeEnd = 12_000
        let outgoing = CrossfadeEnvelope.outgoing(
            startFrame: Int64(fadeStart),
            fadeFrames: Int64(fadeFrames)
        )
        let incoming = CrossfadeEnvelope.incoming(fadeFrames: Int64(fadeFrames))

        var maxDiff: Float = 0
        for frame in 0..<rendered.left.count {
            let expected: Float
            if frame < fadeStart {
                expected = 0.25
            } else if frame < fadeEnd {
                let outGain = envelopeGain(outgoing, at: Int64(frame), fallback: 1)
                let inGain = envelopeGain(
                    incoming,
                    at: Int64(frame - fadeStart),
                    fallback: 1
                )
                expected = 0.25 * outGain + 0.5 * inGain
            } else {
                expected = 0.5
            }
            maxDiff = max(maxDiff, abs(rendered.left[frame] - expected))
            XCTAssertEqual(rendered.right[frame], rendered.left[frame], accuracy: 1e-4)
        }
        XCTAssertLessThan(maxDiff, 1e-4, "max sample diff \(maxDiff)")
        XCTAssertEqual(
            rendered.left[8_000],
            (0.25 + 0.5) * Float(sqrt(0.5)),
            accuracy: 0.001
        )
        XCTAssertEqual(rendered.left[fadeStart - 1], 0.25, accuracy: 1e-4)
        XCTAssertEqual(rendered.left[fadeEnd], 0.5, accuracy: 1e-4)

        XCTAssertEqual(context.recorder.count(of: .transitionBegan(
            fromEntryID: "a",
            toEntryID: "b",
            duration: 1
        )), 1)
        XCTAssertEqual(context.recorder.count(of: .transitionEnded(
            fromEntryID: "a",
            toEntryID: "b",
            completed: true
        )), 1)
        XCTAssertTrue(context.recorder.events.contains(.currentEntryChanged(entryID: "b")))
        XCTAssertEqual(context.player.currentEntry?.id, "b")
        XCTAssertEqual(context.player.state, .playing(entryID: "b"))
        XCTAssertNil(context.player.transition)
    }

    func testRealMixerShortTrackGaplessHandoffStartsOnExactBoundary() async throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let urlA = try writeFLAC(
            named: "short.flac",
            amplitude: 0.25,
            duration: 1.0,
            in: directory
        )
        let urlB = try writeFLAC(
            named: "next.flac",
            amplitude: 0.5,
            duration: 1.5,
            in: directory
        )

        let context = makeContext(crossfadeSeconds: 6)
        context.player.play(makeEntry("a", url: urlA))
        let startedA = await waitUntil {
            context.player.state == .playing(entryID: "a")
        }
        XCTAssertTrue(startedA)
        context.player.replaceUpcoming([makeEntry("b", url: urlB)])
        let preloaded = await waitUntil {
            isPreloadReady(context.player)
        }
        XCTAssertTrue(preloaded)

        let rendered = try render(
            player: context.player,
            bus: context.bus,
            totalFrames: 10_240,
            chunk: 128
        )

        for frame in 0..<8_000 {
            XCTAssertEqual(rendered.left[frame], 0.25, accuracy: 1e-4, "frame \(frame)")
        }
        for frame in 8_000..<10_240 {
            XCTAssertEqual(rendered.left[frame], 0.5, accuracy: 1e-4, "frame \(frame)")
        }

        let switched = await waitUntil {
            context.player.currentEntry?.id == "b"
                && context.player.state == .playing(entryID: "b")
        }
        XCTAssertTrue(switched)
        XCTAssertFalse(context.recorder.events.contains(where: { event in
            if case .transitionBegan = event { return true }
            if case .transitionEnded = event { return true }
            return false
        }))
        XCTAssertTrue(context.recorder.events.contains(.currentEntryChanged(entryID: "b")))
        XCTAssertNil(context.player.transition)
    }

    func testRealMixerFailedPreloadFallsBackToFreshStart() async throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let urlA = try writeFLAC(
            named: "current.flac",
            amplitude: 0.25,
            duration: 1.0,
            in: directory
        )
        let urlB = try writeFLAC(
            named: "upcoming.flac",
            amplitude: 0.5,
            duration: 1.5,
            in: directory
        )
        let resolver = FailOnceResolver(url: urlB)
        let entryB = AudioEntry(
            id: "b",
            source: nil,
            resolver: { reason in
                try await resolver.resolve(reason)
            }
        )

        let context = makeContext(crossfadeSeconds: 6)
        context.player.play(makeEntry("a", url: urlA))
        let startedA = await waitUntil {
            context.player.state == .playing(entryID: "a")
        }
        XCTAssertTrue(startedA)

        context.player.replaceUpcoming([entryB])
        let preloadFailed = await waitUntil {
            guard let preload = context.player.preload else { return false }
            if case .failed = preload.phase { return true }
            return false
        }
        XCTAssertTrue(preloadFailed)
        let preloadFailures = context.recorder.events.filter { event in
            if case .preloadFailed = event { return true }
            return false
        }
        XCTAssertEqual(preloadFailures.count, 1)
        if case .preloadFailed(let entryID, let error) = preloadFailures.first {
            XCTAssertEqual(entryID, "b")
            XCTAssertFalse(error.message.isEmpty)
        } else {
            XCTFail("expected preloadFailed event")
        }

        let first = try render(
            player: context.player,
            bus: context.bus,
            totalFrames: 8_000,
            chunk: 128
        )
        for frame in 0..<8_000 {
            XCTAssertEqual(first.left[frame], 0.25, accuracy: 1e-4, "frame \(frame)")
        }
        XCTAssertFalse(context.recorder.events.contains(where: { event in
            if case .transitionBegan = event { return true }
            return false
        }))

        let switched = await waitUntil {
            context.player.currentEntry?.id == "b"
                && context.player.state == .playing(entryID: "b")
        }
        XCTAssertTrue(switched)
        let resolverAttempts = await resolver.attemptCount
        XCTAssertGreaterThanOrEqual(resolverAttempts, 2)

        let second = try render(
            player: context.player,
            bus: context.bus,
            totalFrames: 512,
            chunk: 128
        )
        for frame in 0..<512 {
            XCTAssertEqual(second.left[frame], 0.5, accuracy: 1e-4, "frame \(frame)")
        }
    }

    func testRealMixerAutoMixPlanSchedulesBeatAlignedCrossfade() async throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let urlA = try writeFLAC(
            named: "automix-a.flac",
            amplitude: 0.25,
            duration: 1.5,
            in: directory
        )
        let urlB = try writeFLAC(
            named: "automix-b.flac",
            amplitude: 0.5,
            duration: 1.25,
            in: directory
        )
        let plan = AutoMixPlanner().plan(AutoMixPlanningInput(
            outgoingAnalysis: makeAnalysis(
                key: "a",
                duration: 1.5,
                beatTimes: [0.5, 1.0]
            ),
            incomingAnalysis: makeAnalysis(
                key: "b",
                duration: 1.25,
                beatTimes: [0.25]
            ),
            outgoingDuration: 1.5,
            configuredCrossfadeSeconds: 6
        ))
        XCTAssertEqual(plan.strategy, .beatAlignedCrossfade)
        XCTAssertEqual(plan.startTime, 0.5)
        XCTAssertEqual(plan.duration ?? -1, 1.0, accuracy: 1e-12)

        let context = makeContext(crossfadeSeconds: 6)
        context.player.play(makeEntry("a", url: urlA))
        let startedA = await waitUntil {
            context.player.state == .playing(entryID: "a")
        }
        XCTAssertTrue(startedA)
        context.player.replaceUpcoming(
            [makeEntry("b", url: urlB)],
            autoMixPlan: plan
        )
        let preloaded = await waitUntil {
            isPreloadReady(context.player)
        }
        XCTAssertTrue(preloaded)

        let rendered = try render(
            player: context.player,
            bus: context.bus,
            totalFrames: 14_000,
            chunk: 160
        )

        let fadeStart = 4_000
        let fadeFrames = 8_000
        let fadeEnd = 12_000
        let outgoing = CrossfadeEnvelope.outgoing(
            startFrame: Int64(fadeStart),
            fadeFrames: Int64(fadeFrames)
        )
        let incoming = CrossfadeEnvelope.incoming(fadeFrames: Int64(fadeFrames))
        var maxDiff: Float = 0
        for frame in 0..<rendered.left.count {
            let expected: Float
            if frame < fadeStart {
                expected = 0.25
            } else if frame < fadeEnd {
                let outGain = envelopeGain(outgoing, at: Int64(frame), fallback: 1)
                let inGain = envelopeGain(
                    incoming,
                    at: Int64(frame - fadeStart),
                    fallback: 1
                )
                expected = 0.25 * outGain + 0.5 * inGain
            } else {
                expected = 0.5
            }
            maxDiff = max(maxDiff, abs(rendered.left[frame] - expected))
        }
        XCTAssertLessThan(maxDiff, 1e-4, "max sample diff \(maxDiff)")
        XCTAssertEqual(context.recorder.count(of: .transitionBegan(
            fromEntryID: "a",
            toEntryID: "b",
            duration: 1
        )), 1)
        XCTAssertEqual(context.recorder.count(of: .transitionEnded(
            fromEntryID: "a",
            toEntryID: "b",
            completed: true
        )), 1)
        XCTAssertEqual(context.player.currentEntry?.id, "b")
        XCTAssertEqual(context.player.state, .playing(entryID: "b"))
        XCTAssertNil(context.player.transition)
    }

    func testRealMixerFilterSweepAttenuatesAndBypassesOutsideTransition() async throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let urlA = try writeTonesFLAC(
            named: "filter-a.flac",
            tones: [(frequency: 1_500, amplitude: 0.25)],
            duration: 1.5,
            in: directory
        )
        let urlB = try writeTonesFLAC(
            named: "filter-b.flac",
            tones: [(frequency: 1_500, amplitude: 0.5)],
            duration: 1.25,
            in: directory
        )
        let outgoing = makeAnalysis(
            key: "a",
            duration: 1.5,
            beatTimes: [0.5, 1.0]
        )
        let incoming = makeAnalysis(
            key: "b",
            duration: 1.25,
            beatTimes: [0.25]
        )
        let autoPlan = AutoMixPlanner().plan(AutoMixPlanningInput(
            outgoingAnalysis: outgoing,
            incomingAnalysis: incoming,
            outgoingDuration: 1.5,
            configuredCrossfadeSeconds: 6
        ))
        XCTAssertEqual(autoPlan.strategy, .beatAlignedCrossfade)
        XCTAssertEqual(autoPlan.startTime, 0.5)
        XCTAssertEqual(autoPlan.duration ?? -1, 1.0, accuracy: 1e-12)
        let filterPlan = FilterSweepPlanner().plan(FilterSweepPlanningInput(
            autoMixPlan: autoPlan,
            outgoingAnalysis: outgoing,
            incomingAnalysis: incoming
        ))
        XCTAssertEqual(filterPlan.strategy, .lowPassSweep)
        XCTAssertEqual(filterPlan.minimumCutoffHz, 300)

        let context = makeContext(crossfadeSeconds: 6)
        context.player.play(makeEntry("a", url: urlA))
        let startedA = await waitUntil {
            context.player.state == .playing(entryID: "a")
        }
        XCTAssertTrue(startedA)
        context.player.replaceUpcoming(
            [makeEntry("b", url: urlB)],
            autoMixPlan: autoPlan,
            filterSweepPlan: filterPlan
        )
        let preloaded = await waitUntil {
            isPreloadReady(context.player)
        }
        XCTAssertTrue(preloaded)

        let rendered = try render(
            player: context.player,
            bus: context.bus,
            totalFrames: 14_000,
            chunk: 160
        )

        func tone(_ frequency: Double, _ amplitude: Float, frame: Int) -> Float {
            amplitude * Float(
                sin(2 * Double.pi * frequency * Double(frame) / sampleRate)
            )
        }
        func rms(_ values: [Float], range: Range<Int>) -> Double {
            var sum = 0.0
            for index in range {
                let value = Double(values[index])
                sum += value * value
            }
            return sqrt(sum / Double(range.count))
        }

        let fadeStart = 4_000
        let fadeEnd = 12_000
        for frame in 0..<fadeStart {
            XCTAssertEqual(
                rendered.left[frame],
                tone(1_500, 0.25, frame: frame),
                accuracy: 0.002,
                "pre-fade frame \(frame)"
            )
        }
        for frame in fadeEnd..<13_900 {
            XCTAssertEqual(
                rendered.left[frame],
                tone(1_500, 0.5, frame: frame - fadeStart),
                accuracy: 0.002,
                "bypassed post-fade frame \(frame)"
            )
        }

        // Compare a midpoint window against the unmodified equal-power mix.
        let midRange = 7_800..<8_200
        let earlyRange = 4_150..<4_450
        var unfilteredMid: [Float] = []
        var unfilteredEarly: [Float] = []
        for frame in midRange {
            let t = Double(frame - fadeStart) / Double(fadeEnd - fadeStart)
            let outGain = Float(cos(t * Double.pi / 2))
            let inGain = Float(sin(t * Double.pi / 2))
            unfilteredMid.append(
                tone(1_500, 0.25, frame: frame) * outGain
                    + tone(1_500, 0.5, frame: frame - fadeStart) * inGain
            )
        }
        for frame in earlyRange {
            let t = Double(frame - fadeStart) / Double(fadeEnd - fadeStart)
            let outGain = Float(cos(t * Double.pi / 2))
            let inGain = Float(sin(t * Double.pi / 2))
            unfilteredEarly.append(
                tone(1_500, 0.25, frame: frame) * outGain
                    + tone(1_500, 0.5, frame: frame - fadeStart) * inGain
            )
        }
        let filteredMidRms = rms(rendered.left, range: midRange)
        let unfilteredMidRms = unfilteredMid.map { Double($0 * $0) }
            .reduce(0, +) / Double(unfilteredMid.count)
        let filteredEarlyRms = rms(rendered.left, range: earlyRange)
        let unfilteredEarlyRms = unfilteredEarly.map { Double($0 * $0) }
            .reduce(0, +) / Double(unfilteredEarly.count)
        XCTAssertGreaterThan(filteredMidRms, 0.01)
        XCTAssertLessThan(
            filteredMidRms,
            sqrt(unfilteredMidRms) * 0.7,
            "midpoint should be low-pass attenuated"
        )
        XCTAssertGreaterThan(
            filteredEarlyRms,
            sqrt(unfilteredEarlyRms) * 0.85,
            "early sweep should remain near open cutoff"
        )

        let diagnostics = context.player.transitionDiagnostics
        XCTAssertEqual(diagnostics?.filterSweepApplied, true)
        XCTAssertEqual(diagnostics?.filterSweepMinimumCutoffHz, 300)
        XCTAssertEqual(diagnostics?.completed, true)
        XCTAssertEqual(diagnostics?.restoredToUnity, true)
        XCTAssertTrue(context.bus.mixer.decks[0].filterPoints.isEmpty)
        XCTAssertTrue(context.bus.mixer.decks[1].filterPoints.isEmpty)
    }

    func testRealMixerBeatMatchWithFilterSweepPreservesRateRestoreAndBypass() async throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let urlA = try writeFLAC(
            named: "beat-filter-a.flac",
            amplitude: 0.25,
            duration: 1.5,
            in: directory
        )
        let urlB = try writeFLAC(
            named: "beat-filter-b.flac",
            amplitude: 0.5,
            duration: 1.25,
            in: directory
        )
        let outgoing = makeAnalysis(
            key: "a",
            duration: 1.5,
            beatTimes: [0.5, 1.0],
            bpm: 126
        )
        let incoming = makeAnalysis(
            key: "b",
            duration: 1.25,
            beatTimes: [0],
            bpm: 120
        )
        let beatPlan = BeatMatchPlanner().plan(BeatMatchPlanningInput(
            outgoingAnalysis: outgoing,
            incomingAnalysis: incoming,
            outgoingDuration: 1.5,
            incomingDuration: 1.25,
            configuredCrossfadeSeconds: 6
        ))
        XCTAssertEqual(beatPlan.strategy, .beatMatchedCrossfade)
        let filterPlan = FilterSweepPlanner().plan(FilterSweepPlanningInput(
            beatMatchPlan: beatPlan,
            outgoingAnalysis: outgoing,
            incomingAnalysis: incoming
        ))
        XCTAssertEqual(filterPlan.strategy, .lowPassSweep)

        let context = makeContext(crossfadeSeconds: 6)
        context.player.play(makeEntry("a", url: urlA))
        let startedA = await waitUntil {
            context.player.state == .playing(entryID: "a")
        }
        XCTAssertTrue(startedA)
        context.player.replaceUpcoming(
            [makeEntry("b", url: urlB)],
            beatMatchPlan: beatPlan,
            filterSweepPlan: filterPlan
        )
        let preloaded = await waitUntil {
            isPreloadReady(context.player)
        }
        XCTAssertTrue(preloaded)

        let rendered = try render(
            player: context.player,
            bus: context.bus,
            totalFrames: 15_000,
            chunk: 160
        )
        XCTAssertEqual(rendered.left[0], 0.25, accuracy: 1e-4)
        XCTAssertEqual(rendered.left[3_999], 0.25, accuracy: 1e-4)
        XCTAssertEqual(rendered.left[12_100], 0.5, accuracy: 0.01)
        for frame in 0..<rendered.left.count {
            XCTAssertTrue(rendered.left[frame].isFinite, "frame \(frame)")
            XCTAssertEqual(
                rendered.right[frame],
                rendered.left[frame],
                accuracy: 1e-6,
                "frame \(frame)"
            )
        }
        let diagnostics = context.player.transitionDiagnostics
        XCTAssertEqual(diagnostics?.incomingPlaybackRate ?? -1, 1.05, accuracy: 1e-12)
        XCTAssertEqual(diagnostics?.startBusFrame, 4_000)
        XCTAssertEqual(diagnostics?.endBusFrame, 12_000)
        XCTAssertEqual(diagnostics?.rateRestoreBusFrame, 12_000)
        XCTAssertEqual(diagnostics?.filterSweepApplied, true)
        XCTAssertEqual(diagnostics?.filterSweepMinimumCutoffHz, 300)
        XCTAssertEqual(diagnostics?.completed, true)
        XCTAssertEqual(diagnostics?.restoredToUnity, true)
        XCTAssertTrue(context.bus.mixer.decks[0].filterPoints.isEmpty)
        XCTAssertTrue(context.bus.mixer.decks[1].filterPoints.isEmpty)
    }

    func testRealMixerBeatMatchPlanAppliesIncomingRateAndRestore() async throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let urlA = try writeFLAC(
            named: "beat-a.flac",
            amplitude: 0.25,
            duration: 1.5,
            in: directory
        )
        let urlB = try writeFLAC(
            named: "beat-b.flac",
            amplitude: 0.5,
            duration: 1.25,
            in: directory
        )
        let outgoing = makeAnalysis(
            key: "a",
            duration: 1.5,
            beatTimes: [0.5, 1.0],
            bpm: 126
        )
        let incoming = makeAnalysis(
            key: "b",
            duration: 1.25,
            beatTimes: [0],
            bpm: 120
        )
        let plan = BeatMatchPlanner().plan(BeatMatchPlanningInput(
            outgoingAnalysis: outgoing,
            incomingAnalysis: incoming,
            outgoingDuration: 1.5,
            incomingDuration: 1.25,
            configuredCrossfadeSeconds: 6
        ))
        XCTAssertEqual(plan.strategy, .beatMatchedCrossfade)
        XCTAssertEqual(plan.outgoingPlaybackRate, 1.0)
        XCTAssertEqual(plan.incomingPlaybackRate ?? -1, 1.05, accuracy: 1e-12)
        XCTAssertEqual(plan.startTime, 0.5)
        XCTAssertEqual(plan.duration ?? -1, 1.0, accuracy: 1e-12)

        let context = makeContext(crossfadeSeconds: 6)
        context.player.play(makeEntry("a", url: urlA))
        let startedA = await waitUntil {
            context.player.state == .playing(entryID: "a")
        }
        XCTAssertTrue(startedA)
        context.player.replaceUpcoming(
            [makeEntry("b", url: urlB)],
            beatMatchPlan: plan
        )
        let preloaded = await waitUntil {
            isPreloadReady(context.player)
        }
        XCTAssertTrue(preloaded)

        let rendered = try render(
            player: context.player,
            bus: context.bus,
            totalFrames: 15_000,
            chunk: 160
        )

        let fadeStart = 4_000
        let fadeFrames = 8_000
        let fadeEnd = 12_000
        let outgoingEnvelope = CrossfadeEnvelope.outgoing(
            startFrame: Int64(fadeStart),
            fadeFrames: Int64(fadeFrames)
        )
        let incomingEnvelope = CrossfadeEnvelope.incoming(
            fadeFrames: Int64((Double(fadeFrames) * 1.05).rounded())
        )
        var maxDiff: Float = 0
        for frame in 0..<rendered.left.count {
            let expected: Float
            if frame < fadeStart {
                expected = 0.25
            } else if frame < fadeEnd {
                let outputOffset = Int64(frame - fadeStart)
                let mediaOffset = Int64((Double(outputOffset) * 1.05).rounded())
                let outGain = envelopeGain(
                    outgoingEnvelope,
                    at: Int64(frame),
                    fallback: 1
                )
                let inGain = envelopeGain(
                    incomingEnvelope,
                    at: mediaOffset,
                    fallback: 1
                )
                expected = 0.25 * outGain + 0.5 * inGain
            } else if frame < 13_400 {
                expected = 0.5
            } else {
                continue
            }
            maxDiff = max(maxDiff, abs(rendered.left[frame] - expected))
        }
        XCTAssertLessThan(maxDiff, 0.01, "max sample diff \(maxDiff)")
        XCTAssertEqual(rendered.left[0], 0.25, accuracy: 1e-4)
        XCTAssertEqual(rendered.left[fadeStart - 1], 0.25, accuracy: 1e-4)
        XCTAssertEqual(rendered.left[8_000], 0.75 * Float(sqrt(0.5)), accuracy: 0.01)
        XCTAssertEqual(rendered.left[12_100], 0.5, accuracy: 0.01)
        XCTAssertEqual(context.recorder.count(of: .transitionBegan(
            fromEntryID: "a",
            toEntryID: "b",
            duration: 1
        )), 1)
        XCTAssertEqual(context.recorder.count(of: .transitionEnded(
            fromEntryID: "a",
            toEntryID: "b",
            completed: true
        )), 1)
        let diagnostics = context.player.transitionDiagnostics
        XCTAssertEqual(diagnostics?.fromEntryID, "a")
        XCTAssertEqual(diagnostics?.toEntryID, "b")
        XCTAssertEqual(diagnostics?.incomingPlaybackRate ?? -1, 1.05, accuracy: 1e-12)
        XCTAssertEqual(diagnostics?.startBusFrame, 4_000)
        XCTAssertEqual(diagnostics?.endBusFrame, 12_000)
        XCTAssertEqual(diagnostics?.rateRestoreBusFrame, 12_000)
        XCTAssertEqual(diagnostics?.isActive, false)
        XCTAssertEqual(diagnostics?.completed, true)
        XCTAssertEqual(diagnostics?.restoredToUnity, true)
        XCTAssertNil(context.player.transition)
        let stopped = await waitUntil {
            context.player.state == .stopped
        }
        XCTAssertTrue(stopped)
    }

    func testRealMixerEqualizerAndPreampAffectSharedOutput() async throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = try writeTonesFLAC(
            named: "equalizer.flac",
            tones: [(frequency: 1_000, amplitude: 0.25)],
            duration: 1.0,
            in: directory
        )
        let context = makeContext(crossfadeSeconds: 6)
        context.player.equalizerBands = [
            EqualizerBand(frequency: 1_000, bandwidth: 1.0, gain: 0, isEnabled: true)
        ]
        context.player.equalizerPreampGain = -12
        context.player.play(makeEntry("eq", url: url))
        let started = await waitUntil {
            context.player.state == .playing(entryID: "eq")
        }
        XCTAssertTrue(started)

        let preampOutput = try render(
            player: context.player,
            bus: context.bus,
            totalFrames: 2_000,
            chunk: 160
        )
        let referenceRMS = 0.25 / 2.0.squareRoot()
        let preampRMS = rms(preampOutput.left, range: 800..<1_900)
        XCTAssertEqual(
            preampRMS,
            referenceRMS * pow(10.0, -12.0 / 20.0),
            accuracy: referenceRMS * 0.03
        )

        context.player.equalizerPreampGain = 0
        context.player.equalizerBands = [
            EqualizerBand(frequency: 1_000, bandwidth: 1.0, gain: -24, isEnabled: true)
        ]
        let cutOutput = try render(
            player: context.player,
            bus: context.bus,
            totalFrames: 4_000,
            chunk: 160
        )
        let cutRMS = rms(cutOutput.left, range: 2_200..<3_900)
        XCTAssertLessThan(cutRMS, referenceRMS * 0.3)
        XCTAssertGreaterThan(cutRMS, 0.000_01)
    }

    func testPlayerMakePCMReaderAnalyzesActiveAndPrefetchedEntries() async throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let urlA = try writeFLAC(
            named: "reader-a.flac",
            amplitude: 0.25,
            duration: 1.5,
            in: directory
        )
        let urlB = try writeFLAC(
            named: "reader-b.flac",
            amplitude: 0.5,
            duration: 1.5,
            in: directory
        )
        let entryA = makeEntry("a", url: urlA)
        let entryB = makeEntry("b", url: urlB)
        let context = makeContext(crossfadeSeconds: 6)
        defer { context.player.stop() }
        context.player.play(entryA)
        let startedA = await waitUntil {
            context.player.state == .playing(entryID: "a")
        }
        XCTAssertTrue(startedA)

        let analyzer = TrackAnalyzer(
            cacheDirectory: directory.appendingPathComponent("analysis-cache")
        )
        let options = DabPCMReaderOptions(
            channelLayout: .mono,
            maximumChunkFrames: 1_024,
            maximumBufferedFrames: 65_536
        )
        let activeReader = context.player.makePCMReader(for: entryA, options: options)
        let activeAnalysis = try await analyzer.analyze(
            contentKey: "reader-a",
            reader: activeReader
        )
        XCTAssertEqual(activeAnalysis.contentKey, "reader-a")
        XCTAssertEqual(activeAnalysis.duration, 1.5, accuracy: 0.05)
        XCTAssertEqual(activeAnalysis.sampleRate, sampleRate, accuracy: 1e-9)
        XCTAssertEqual(activeAnalysis.energy.peak, 0.25, accuracy: 0.01)
        XCTAssertEqual(context.player.state, .playing(entryID: "a"))

        context.player.replaceUpcoming([entryB])
        let preloaded = await waitUntil {
            isPreloadReady(context.player)
        }
        XCTAssertTrue(preloaded)
        let prefetchedReader = context.player.makePCMReader(for: entryB, options: options)
        let prefetchedAnalysis = try await analyzer.analyze(
            contentKey: "reader-b",
            reader: prefetchedReader
        )
        XCTAssertEqual(prefetchedAnalysis.contentKey, "reader-b")
        XCTAssertEqual(prefetchedAnalysis.duration, 1.5, accuracy: 0.05)
        XCTAssertEqual(prefetchedAnalysis.sampleRate, sampleRate, accuracy: 1e-9)
        XCTAssertEqual(prefetchedAnalysis.energy.peak, 0.5, accuracy: 0.01)
        XCTAssertEqual(context.player.state, .playing(entryID: "a"))
        XCTAssertEqual(context.player.currentEntry?.id, "a")
        XCTAssertEqual(context.bus.mixer.decks[1].state, .ready(entryID: "b"))
        XCTAssertEqual(context.bus.mixer.decks[1].renderedFrame, 0)
    }

    func testProbePCMEntryReusesProducerAndFullEntryPrefetchedAnalysis() async throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let urlA = try writeFLAC(
            named: "full-a.flac",
            amplitude: 0.25,
            duration: 1.0,
            in: directory
        )
        let urlB = try writeFLAC(
            named: "full-b.flac",
            amplitude: 0.5,
            duration: 1.5,
            in: directory
        )
        let resolverA = CountingResolver(url: urlA)
        let resolverB = CountingResolver(url: urlB)
        let entryA = AudioEntry(
            id: "a",
            source: nil,
            resolver: { reason in try await resolverA.resolve(reason) }
        )
        let entryB = AudioEntry(
            id: "b",
            source: nil,
            resolver: { reason in try await resolverB.resolve(reason) }
        )
        // Ring capacity is 4096 frames (0.512 s), shorter than entry B, so
        // full-entry attach must spool the overflow to reach EOF.
        let context = makeContext(
            crossfadeSeconds: 6,
            targetBufferDuration: 0.5
        )
        defer { context.player.stop() }

        context.player.play(entryA)
        let startedA = await waitUntil {
            context.player.state == .playing(entryID: "a")
        }
        XCTAssertTrue(startedA)
        let callsABefore = await resolverA.callCount
        let activeInfo = try await context.player.probePCMEntry(entryA)
        XCTAssertTrue(activeInfo.isFinite)
        XCTAssertTrue(activeInfo.isSeekable)
        XCTAssertEqual(activeInfo.duration ?? -1, 1.0, accuracy: 0.05)
        let callsAAfter = await resolverA.callCount
        XCTAssertEqual(callsAAfter, callsABefore)

        let missing = makeEntry(
            "missing",
            url: directory.appendingPathComponent("missing.flac")
        )
        do {
            _ = try await context.player.probePCMEntry(missing)
            XCTFail("expected DabPCMReaderError")
        } catch let error as DabPCMReaderError {
            XCTAssertFalse(error.message.isEmpty)
        }

        context.player.replaceUpcoming([entryB])
        let preloaded = await waitUntil {
            isPreloadReady(context.player)
        }
        XCTAssertTrue(preloaded)
        let callsBBefore = await resolverB.callCount
        XCTAssertEqual(callsBBefore, 1)
        let upcomingInfo = try await context.player.probePCMEntry(entryB)
        XCTAssertTrue(upcomingInfo.isFinite)
        XCTAssertTrue(upcomingInfo.isSeekable)
        XCTAssertEqual(upcomingInfo.duration ?? -1, 1.5, accuracy: 0.05)
        let callsBAfterProbe = await resolverB.callCount
        XCTAssertEqual(callsBAfterProbe, callsBBefore)

        var options = DabPCMReaderOptions(
            channelLayout: .mono,
            maximumChunkFrames: 1_024,
            maximumBufferedFrames: 65_536
        )
        options.mode = .fullEntry
        let reader = context.player.makePCMReader(for: entryB, options: options)
        let analyzer = TrackAnalyzer(
            cacheDirectory: directory.appendingPathComponent("analysis-cache")
        )
        let analysis = try await analyzer.analyze(
            contentKey: "full-entry-b",
            reader: reader
        )
        XCTAssertEqual(analysis.duration, 1.5, accuracy: 0.05)
        XCTAssertEqual(analysis.sampleRate, sampleRate, accuracy: 1e-9)
        XCTAssertEqual(analysis.energy.peak, 0.5, accuracy: 0.01)
        let callsBAfterAnalysis = await resolverB.callCount
        XCTAssertEqual(callsBAfterAnalysis, callsBBefore)
        XCTAssertEqual(context.player.state, .playing(entryID: "a"))
        XCTAssertEqual(context.player.currentEntry?.id, "a")
        XCTAssertEqual(context.bus.mixer.decks[1].state, .ready(entryID: "b"))
        XCTAssertEqual(context.bus.mixer.decks[1].renderedFrame, 0)
    }
}
