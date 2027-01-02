import AVFoundation
import DabPlayer
import XCTest
@testable import DabMix

private struct OfflineClip: Sendable {
    let samples: [Float]
    let duration: TimeInterval
    let isSeekable: Bool
    let failsPrepare: Bool

    init(
        amplitude: Float,
        frameCount: Int,
        sampleRate: Double,
        duration: TimeInterval? = nil,
        isSeekable: Bool = true,
        failsPrepare: Bool = false
    ) {
        self.samples = Array(repeating: amplitude, count: frameCount)
        self.duration = duration ?? Double(frameCount) / sampleRate
        self.isSeekable = isSeekable
        self.failsPrepare = failsPrepare
    }
}

private final class OfflineDeckRenderState: @unchecked Sendable {
    var samples: [Float] = []
    var scalarGain: Float = 1
    var envelope: DeckGainEnvelope?
    var framePosition: Int64 = 0
    var scheduledStartBusFrame: Int64?
    var consuming = false
    var paused = false
    var pendingEnd = false
    var endReported = false

    func resetPlayback() {
        framePosition = 0
        scheduledStartBusFrame = nil
        consuming = false
        paused = false
        pendingEnd = false
        endReported = false
    }

    func gain(at frame: Int64) -> Float {
        guard let envelope, !envelope.points.isEmpty else { return scalarGain }
        let points = envelope.points
        if frame < points[0].frame { return scalarGain }
        if frame >= points[points.count - 1].frame { return points[points.count - 1].gain }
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
        return points[points.count - 1].gain
    }
}

private final class OfflineRenderCore: @unchecked Sendable {
    let sampleRate: Double
    var busFrames: Int64 = 0
    var deckStates: [OfflineDeckRenderState] = []
    var masterVolume: Float = 1

    init(sampleRate: Double) {
        self.sampleRate = sampleRate
    }

    func render(left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>, frames: Int) {
        let startBusFrame = busFrames
        for offset in 0..<frames {
            let busFrame = startBusFrame + Int64(offset)
            var mixed: Float = 0
            for state in deckStates {
                if state.paused { continue }
                if let scheduled = state.scheduledStartBusFrame {
                    if busFrame < scheduled { continue }
                    state.scheduledStartBusFrame = nil
                    state.consuming = true
                }
                guard state.consuming, !state.samples.isEmpty else { continue }
                let index = Int(state.framePosition)
                if index >= state.samples.count {
                    state.pendingEnd = true
                    state.consuming = false
                    continue
                }
                let sample = state.samples[index]
                mixed += sample * state.gain(at: state.framePosition)
                state.framePosition += 1
                if state.framePosition >= Int64(state.samples.count) {
                    state.pendingEnd = true
                    state.consuming = false
                }
            }
            let output = mixed * masterVolume
            left[offset] = output
            right[offset] = output
        }
        busFrames = startBusFrame + Int64(frames)
    }
}

@MainActor
private final class OfflineMixBus: DabMixBus {
    let sampleRate: Double
    private let engine = AVAudioEngine()
    private let sourceNode: AVAudioSourceNode
    private let core: OfflineRenderCore
    private let clips: [String: OfflineClip]
    private let renderChunkLimit: AVAudioFrameCount = 256
    private(set) var decks: [OfflineDeck] = []

    var volume: Float = 1 {
        didSet {
            let value = volume.isFinite ? volume : 1
            let clamped = min(max(value, 0), 1)
            if clamped != volume { volume = clamped }
            core.masterVolume = clamped
        }
    }

    var equalizerBands: [EqualizerBand] = []
    var equalizerPreampGain: Float = 0

    var renderedFrames: Int64 { core.busFrames }

    init(sampleRate: Double, clips: [String: OfflineClip]) throws {
        self.sampleRate = sampleRate
        self.clips = clips
        let core = OfflineRenderCore(sampleRate: sampleRate)
        self.core = core
        let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 2)!
        self.sourceNode = AVAudioSourceNode(format: format) { _, _, frameCount, audioBufferList in
            let buffers = UnsafeMutableAudioBufferListPointer(audioBufferList)
            guard buffers.count >= 2,
                  let left = buffers[0].mData?.assumingMemoryBound(to: Float.self),
                  let right = buffers[1].mData?.assumingMemoryBound(to: Float.self)
            else {
                return noErr
            }
            core.render(left: left, right: right, frames: Int(frameCount))
            return noErr
        }
        engine.attach(sourceNode)
        engine.connect(sourceNode, to: engine.mainMixerNode, format: format)
        engine.mainMixerNode.outputVolume = 1
        try engine.enableManualRenderingMode(
            .offline,
            format: format,
            maximumFrameCount: renderChunkLimit
        )
        engine.prepare()
        try engine.start()
    }

    func makeDeck(id: String) -> (any DabMixDeck)? {
        let render = OfflineDeckRenderState()
        core.deckStates.append(render)
        let deck = OfflineDeck(index: decks.count, bus: self, render: render)
        decks.append(deck)
        return deck
    }

    func clip(for entry: AudioEntry) -> OfflineClip? {
        clips[entry.id]
    }

    func render(frames: Int) throws -> (left: [Float], right: [Float]) {
        var left: [Float] = []
        var right: [Float] = []
        left.reserveCapacity(frames)
        right.reserveCapacity(frames)
        var remaining = frames
        while remaining > 0 {
            let count = min(Int(renderChunkLimit), remaining)
            let buffer = AVAudioPCMBuffer(
                pcmFormat: engine.manualRenderingFormat,
                frameCapacity: AVAudioFrameCount(count)
            )!
            let status = try engine.renderOffline(AVAudioFrameCount(count), to: buffer)
            guard status == .success else {
                throw NSError(
                    domain: "ManualRenderingTests",
                    code: Int(status.rawValue),
                    userInfo: [NSLocalizedDescriptionKey: "renderOffline status \(status.rawValue)"]
                )
            }
            let produced = Int(buffer.frameLength)
            XCTAssertEqual(produced, count)
            guard let channels = buffer.floatChannelData else {
                throw NSError(domain: "ManualRenderingTests", code: -1)
            }
            left.append(contentsOf: UnsafeBufferPointer(start: channels[0], count: produced))
            right.append(contentsOf: UnsafeBufferPointer(start: channels[1], count: produced))
            deliverPendingEvents()
            remaining -= count
        }
        return (left, right)
    }

    private func deliverPendingEvents() {
        for deck in decks {
            if deck.render.pendingEnd, !deck.render.endReported {
                deck.render.endReported = true
                deck.reportEnded()
            }
        }
    }
}

@MainActor
private final class OfflineDeck: DabMixDeck {
    let index: Int
    unowned let bus: OfflineMixBus
    let render: OfflineDeckRenderState
    weak var delegate: (any DabMixDeckDelegate)?

    var state: DeckState = .idle
    var currentEntry: AudioEntry?
    var duration: TimeInterval = 0
    var bufferedTime: TimeInterval?
    var isSeekable = true
    var lastSeekDiagnostics: SeekDiagnostics?

    init(index: Int, bus: OfflineMixBus, render: OfflineDeckRenderState) {
        self.index = index
        self.bus = bus
        self.render = render
    }

    var currentTime: TimeInterval {
        Double(render.framePosition) / bus.sampleRate
    }

    var renderedFrame: Int64 { render.framePosition }

    var gain: Float {
        get { render.scalarGain }
        set {
            let value = newValue.isFinite ? newValue : 1
            render.scalarGain = min(max(value, 0), 1)
        }
    }

    var playbackRate: Float = 1 {
        didSet {
            playbackRateSteps = []
            playbackRateRamp = nil
        }
    }
    private(set) var playbackRateSteps: [DeckPlaybackRatePoint] = []
    private(set) var playbackRateRamp: DeckPlaybackRateRamp?
    private(set) var filterPoints: [DeckFilterPoint] = []

    func setPlaybackRate(_ rate: Float, atBusFrame frame: Int64) {
        let point = DeckPlaybackRatePoint(busFrame: frame, rate: rate)
        playbackRateRamp = nil
        if let index = playbackRateSteps.firstIndex(where: { $0.busFrame == point.busFrame }) {
            playbackRateSteps[index] = point
        } else {
            playbackRateSteps.append(point)
            playbackRateSteps.sort { $0.busFrame < $1.busFrame }
        }
    }

    func setPlaybackRateRamp(_ ramp: DeckPlaybackRateRamp) {
        playbackRateSteps = []
        playbackRateRamp = ramp
    }

    func clearPlaybackRateRamp() {
        playbackRateRamp = nil
    }

    func setFilterPoints(_ points: [DeckFilterPoint]) {
        filterPoints = points.sorted { $0.busFrame < $1.busFrame }
    }

    func clearFilterPoints() {
        filterPoints = []
    }

    func prepare(_ entry: AudioEntry, from time: TimeInterval) {
        guard let clip = bus.clip(for: entry) else { return }
        render.samples = clip.samples
        render.envelope = nil
        render.resetPlayback()
        filterPoints = []
        playbackRateRamp = nil
        let startTime = time.isFinite ? max(0, time) : 0
        let startFrame = Int64((startTime * bus.sampleRate).rounded())
        render.framePosition = min(max(startFrame, 0), Int64(max(0, clip.samples.count - 1)))
        currentEntry = entry
        duration = clip.duration
        isSeekable = clip.isSeekable
        if clip.failsPrepare {
            let error = PlayerError(code: .network, message: "offline")
            state = .failed(entryID: entry.id, error: error)
            emit(.failed(entryID: entry.id, error: error))
        } else {
            state = .ready(entryID: entry.id)
        }
        emit(.stateChanged(state))
    }

    func start() {
        guard let entry = currentEntry else { return }
        switch state {
        case .ready, .paused:
            render.paused = false
            state = .playing(entryID: entry.id)
            emit(.stateChanged(state))
        default:
            break
        }
    }

    func play(_ entry: AudioEntry, from time: TimeInterval) {
        guard let clip = bus.clip(for: entry) else { return }
        render.samples = clip.samples
        render.envelope = nil
        render.resetPlayback()
        filterPoints = []
        playbackRateRamp = nil
        let startTime = time.isFinite ? max(0, time) : 0
        let startFrame = Int64((startTime * bus.sampleRate).rounded())
        render.framePosition = min(max(startFrame, 0), Int64(max(0, clip.samples.count - 1)))
        render.consuming = true
        currentEntry = entry
        duration = clip.duration
        isSeekable = clip.isSeekable
        state = .playing(entryID: entry.id)
        emit(.currentEntryChanged(entryID: entry.id))
        emit(.stateChanged(state))
    }

    func start(atBusFrame frame: Int64) {
        guard let entry = currentEntry else { return }
        guard case .ready = state else { return }
        render.resetPlayback()
        render.scheduledStartBusFrame = max(0, frame)
        state = .playing(entryID: entry.id)
        emit(.stateChanged(state))
    }

    func resume() {
        guard case .paused(let entryID) = state else { return }
        render.paused = false
        state = .playing(entryID: entryID)
        emit(.stateChanged(state))
    }

    func pause() {
        guard case .playing(let entryID) = state else { return }
        render.paused = true
        state = .paused(entryID: entryID)
        emit(.progress(DeckProgress(
            currentTime: currentTime,
            duration: duration,
            bufferedTime: nil,
            renderedFrame: renderedFrame
        )))
        emit(.stateChanged(state))
    }

    func stop() {
        render.resetPlayback()
        render.samples = []
        filterPoints = []
        playbackRateRamp = nil
        currentEntry = nil
        duration = 0
        state = .stopped
        emit(.stateChanged(state))
        emit(.currentEntryChanged(entryID: nil))
    }

    func unload() {
        render.resetPlayback()
        render.samples = []
        render.envelope = nil
        filterPoints = []
        playbackRateRamp = nil
        currentEntry = nil
        duration = 0
        isSeekable = true
        state = .idle
        emit(.stateChanged(state))
        emit(.currentEntryChanged(entryID: nil))
    }

    func seek(to time: TimeInterval) {
        filterPoints = []
        playbackRateRamp = nil
        let requested = time.isFinite ? max(0, time) : 0
        let frame = min(
            Int64((requested * bus.sampleRate).rounded()),
            Int64(max(0, render.samples.count))
        )
        render.framePosition = frame
        emit(.progress(DeckProgress(
            currentTime: currentTime,
            duration: duration,
            bufferedTime: nil,
            renderedFrame: renderedFrame
        )))
    }

    func setGainEnvelope(_ envelope: DeckGainEnvelope?) {
        render.envelope = envelope
    }

    func clock() -> PlayerClock? {
        nil
    }

    func reportEnded() {
        guard let entry = currentEntry else { return }
        filterPoints = []
        playbackRateRamp = nil
        state = .ended(entryID: entry.id)
        emit(.progress(DeckProgress(
            currentTime: currentTime,
            duration: duration,
            bufferedTime: nil,
            renderedFrame: renderedFrame
        )))
        emit(.stateChanged(state))
        emit(.ended(entryID: entry.id))
    }

    private func emit(_ event: DeckEvent) {
        delegate?.deck(self, didEmit: event)
    }
}

@MainActor
private final class OfflineEventRecorder: DabMixPlayerDelegate {
    var events: [DabMixPlayerEvent] = []

    func dabMixPlayer(_ player: DabMixPlayer, didEmit event: DabMixPlayerEvent) {
        events.append(event)
    }

    func count(of event: DabMixPlayerEvent) -> Int {
        events.filter { $0 == event }.count
    }
}

@MainActor
final class ManualRenderingTests: XCTestCase {
    private let sampleRate: Double = 8_000

    private func makeEntry(_ id: String) -> AudioEntry {
        AudioEntry(id: id, source: .file(url: URL(fileURLWithPath: "/dev/null")))
    }

    private func makePlayer(
        bus: OfflineMixBus,
        crossfadeSeconds: Int
    ) -> (player: DabMixPlayer, recorder: OfflineEventRecorder) {
        let configuration = DabMixConfiguration(
            crossfadeSeconds: crossfadeSeconds,
            player: DabPlayerConfiguration(
                startupBufferDuration: 0.02,
                targetBufferDuration: 1.1,
                outputSampleRate: sampleRate,
                retryPolicy: RetryPolicy(maxRetries: 0, initialDelay: 0, maxDelay: 0)
            )
        )
        let player = DabMixPlayer(configuration: configuration, manualTicking: true, bus: bus)
        let recorder = OfflineEventRecorder()
        player.delegate = recorder
        return (player, recorder)
    }

    private func advance(
        player: DabMixPlayer,
        bus: OfflineMixBus,
        totalFrames: Int,
        tickEvery framesPerTick: Int
    ) throws -> (left: [Float], right: [Float]) {
        var left: [Float] = []
        var right: [Float] = []
        left.reserveCapacity(totalFrames)
        right.reserveCapacity(totalFrames)
        var rendered = 0
        while rendered < totalFrames {
            let count = min(framesPerTick, totalFrames - rendered)
            let chunk = try bus.render(frames: count)
            left.append(contentsOf: chunk.left)
            right.append(contentsOf: chunk.right)
            player.tick()
            rendered += count
        }
        return (left, right)
    }

    private func envelopeGain(_ envelope: DeckGainEnvelope, at frame: Int64, fallback: Float) -> Float {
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

    func testManualRenderingCrossfadeMatchesEqualPowerPerFrameAndExactBoundary() throws {
        let frameCountA = 24_000
        let frameCountB = 16_000
        let bus = try OfflineMixBus(
            sampleRate: sampleRate,
            clips: [
                "a": OfflineClip(amplitude: 0.25, frameCount: frameCountA, sampleRate: sampleRate),
                "b": OfflineClip(amplitude: 0.5, frameCount: frameCountB, sampleRate: sampleRate)
            ]
        )
        let context = makePlayer(bus: bus, crossfadeSeconds: 1)
        let player = context.player
        let entryA = makeEntry("a")
        let entryB = makeEntry("b")

        player.play(entryA)
        player.replaceUpcoming([entryB])
        let rendered = try advance(player: player, bus: bus, totalFrames: 25_600, tickEvery: 160)

        let fadeStart = 16_000
        let fadeFrames = 8_000
        let fadeEnd = 24_000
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
            XCTAssertEqual(rendered.right[frame], rendered.left[frame], accuracy: 1e-6)
        }
        XCTAssertLessThan(maxDiff, 1e-5, "max sample diff \(maxDiff)")

        // Check the ideal equal-power formula directly at the midpoint.
        let middle = 20_000
        let idealMiddle = (0.25 + 0.5) * Float(sqrt(0.5))
        XCTAssertEqual(rendered.left[middle], idealMiddle, accuracy: 0.001)
        XCTAssertEqual(rendered.left[fadeStart - 1], 0.25, accuracy: 1e-5)
        XCTAssertEqual(rendered.left[fadeEnd], 0.5, accuracy: 1e-5)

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
        XCTAssertEqual(player.currentEntry?.id, "b")
        XCTAssertEqual(player.state, .playing(entryID: "b"))
        XCTAssertNil(player.transition)
    }

    func testManualRenderingShortTrackGaplessHandoffStartsOnExactBoundary() throws {
        let bus = try OfflineMixBus(
            sampleRate: sampleRate,
            clips: [
                "a": OfflineClip(amplitude: 0.25, frameCount: 4_000, sampleRate: sampleRate),
                "b": OfflineClip(amplitude: 0.5, frameCount: 8_000, sampleRate: sampleRate)
            ]
        )
        let context = makePlayer(bus: bus, crossfadeSeconds: 6)
        let player = context.player
        player.play(makeEntry("a"))
        player.replaceUpcoming([makeEntry("b")])

        let rendered = try advance(player: player, bus: bus, totalFrames: 5_120, tickEvery: 128)

        for frame in 0..<4_000 {
            XCTAssertEqual(rendered.left[frame], 0.25, accuracy: 1e-5, "frame \(frame)")
        }
        for frame in 4_000..<5_120 {
            XCTAssertEqual(rendered.left[frame], 0.5, accuracy: 1e-5, "frame \(frame)")
        }

        XCTAssertFalse(context.recorder.events.contains(where: { event in
            if case .transitionBegan = event { return true }
            if case .transitionEnded = event { return true }
            return false
        }))
        XCTAssertTrue(context.recorder.events.contains(.currentEntryChanged(entryID: "b")))
        XCTAssertEqual(player.currentEntry?.id, "b")
        XCTAssertEqual(player.state, .playing(entryID: "b"))
        XCTAssertNil(player.transition)
    }

    func testManualRenderingUnknownDurationFallsBackWithoutDroppingCurrentPlayback() throws {
        let bus = try OfflineMixBus(
            sampleRate: sampleRate,
            clips: [
                "a": OfflineClip(
                    amplitude: 0.25,
                    frameCount: 4_000,
                    sampleRate: sampleRate,
                    duration: 0,
                    isSeekable: false
                ),
                "b": OfflineClip(amplitude: 0.5, frameCount: 8_000, sampleRate: sampleRate)
            ]
        )
        let context = makePlayer(bus: bus, crossfadeSeconds: 1)
        let player = context.player
        player.play(makeEntry("a"))
        player.replaceUpcoming([makeEntry("b")])

        let rendered = try advance(player: player, bus: bus, totalFrames: 5_120, tickEvery: 128)

        for frame in 0..<4_000 {
            XCTAssertEqual(rendered.left[frame], 0.25, accuracy: 1e-5, "frame \(frame)")
        }
        let firstIncoming = rendered.left.indices.dropFirst(4_000).first { index in
            abs(rendered.left[index] - 0.5) < 1e-4
        }
        XCTAssertNotNil(firstIncoming)
        XCTAssertLessThanOrEqual(firstIncoming ?? Int.max, 4_096)
        XCTAssertFalse(context.recorder.events.contains(where: { event in
            if case .stateChanged(.failed) = event { return true }
            return false
        }))
        XCTAssertTrue(context.recorder.events.contains(.currentEntryChanged(entryID: "b")))
        XCTAssertEqual(player.currentEntry?.id, "b")
        XCTAssertEqual(player.state, .playing(entryID: "b"))
    }

    func testManualRenderingFailedPreloadFallsBackToFreshStartWithoutDroppingCurrent() throws {
        let bus = try OfflineMixBus(
            sampleRate: sampleRate,
            clips: [
                "a": OfflineClip(amplitude: 0.25, frameCount: 4_000, sampleRate: sampleRate),
                "b": OfflineClip(
                    amplitude: 0.5,
                    frameCount: 8_000,
                    sampleRate: sampleRate,
                    failsPrepare: true
                )
            ]
        )
        let context = makePlayer(bus: bus, crossfadeSeconds: 6)
        let player = context.player
        player.play(makeEntry("a"))
        player.replaceUpcoming([makeEntry("b")])

        let rendered = try advance(player: player, bus: bus, totalFrames: 5_120, tickEvery: 128)

        for frame in 0..<4_000 {
            XCTAssertEqual(rendered.left[frame], 0.25, accuracy: 1e-5, "frame \(frame)")
        }
        let firstIncoming = rendered.left.indices.dropFirst(4_000).first { index in
            abs(rendered.left[index] - 0.5) < 1e-4
        }
        XCTAssertNotNil(firstIncoming)
        XCTAssertFalse(context.recorder.events.contains(where: { event in
            if case .transitionBegan = event { return true }
            return false
        }))
        XCTAssertEqual(
            context.recorder.count(of: .preloadFailed(
                entryID: "b",
                error: PlayerError(code: .network, message: "offline")
            )),
            1
        )
        XCTAssertTrue(context.recorder.events.contains(.currentEntryChanged(entryID: "b")))
        XCTAssertEqual(player.currentEntry?.id, "b")
        XCTAssertEqual(player.state, .playing(entryID: "b"))
    }
}
