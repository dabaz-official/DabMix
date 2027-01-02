import DabPlayer
import XCTest
@testable import DabMix

@MainActor
private final class FakeDeck: DabMixDeck {
    let sampleRate: Double
    weak var delegate: (any DabMixDeckDelegate)?

    var state: DeckState = .idle
    var currentEntry: AudioEntry?
    var currentTime: TimeInterval = 0
    var renderedFrame: Int64 = 0
    var duration: TimeInterval = 0
    var bufferedTime: TimeInterval?
    var isSeekable = true
    var lastSeekDiagnostics: SeekDiagnostics?
    var gain: Float = 1
    var gainEnvelope: DeckGainEnvelope?
    var playbackRate: Float = 1 {
        didSet {
            playbackRateSteps = []
            playbackRateRamp = nil
        }
    }
    private(set) var playbackRateSteps: [DeckPlaybackRatePoint] = []
    private(set) var playbackRateRamp: DeckPlaybackRateRamp?
    private(set) var filterPoints: [DeckFilterPoint] = []

    private(set) var preparedEntries: [AudioEntry] = []
    private(set) var preparedStartTimes: [TimeInterval] = []
    private(set) var playedEntries: [AudioEntry] = []
    private(set) var startBusFrames: [Int64] = []
    private(set) var pauseCount = 0
    private(set) var resumeCount = 0
    private(set) var startCount = 0
    private(set) var stopCount = 0
    private(set) var unloadCount = 0
    private(set) var seekTimes: [TimeInterval] = []
    private var startsOnReady = false

    init(sampleRate: Double) {
        self.sampleRate = sampleRate
    }

    func prepare(_ entry: AudioEntry, from time: TimeInterval) {
        preparedEntries.append(entry)
        preparedStartTimes.append(time)
        currentEntry = entry
        currentTime = max(0, time)
        renderedFrame = Int64((currentTime * sampleRate).rounded())
        duration = 0
        gainEnvelope = nil
        filterPoints = []
        playbackRateRamp = nil
        startsOnReady = false
        state = .loading(entryID: entry.id)
        emit(.currentEntryChanged(entryID: entry.id))
        emit(.stateChanged(state))
    }

    func play(_ entry: AudioEntry, from time: TimeInterval) {
        playedEntries.append(entry)
        currentEntry = entry
        currentTime = max(0, time)
        renderedFrame = Int64((currentTime * sampleRate).rounded())
        duration = 0
        gainEnvelope = nil
        filterPoints = []
        playbackRateRamp = nil
        startsOnReady = false
        state = .loading(entryID: entry.id)
        emit(.currentEntryChanged(entryID: entry.id))
        emit(.stateChanged(state))
    }

    func completeReady(duration: TimeInterval) {
        guard let entry = currentEntry else { return }
        self.duration = duration
        if startsOnReady {
            startsOnReady = false
            state = .playing(entryID: entry.id)
            emit(.stateChanged(state))
        } else {
            state = .ready(entryID: entry.id)
            emit(.stateChanged(state))
        }
    }

    func completeStartup(duration: TimeInterval) {
        guard let entry = currentEntry else { return }
        self.duration = duration
        state = .playing(entryID: entry.id)
        emit(.stateChanged(state))
    }

    func start() {
        startCount += 1
        guard let entry = currentEntry else { return }
        switch state {
        case .loading, .buffering:
            startsOnReady = true
        case .ready, .paused:
            state = .playing(entryID: entry.id)
            emit(.stateChanged(state))
        default:
            break
        }
    }

    func start(atBusFrame frame: Int64) {
        startBusFrames.append(frame)
        guard let entry = currentEntry else { return }
        state = .playing(entryID: entry.id)
        emit(.stateChanged(state))
    }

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
        guard !points.isEmpty else {
            filterPoints = []
            return
        }
        let ordered = points.enumerated().sorted { lhs, rhs in
            if lhs.element.busFrame != rhs.element.busFrame {
                return lhs.element.busFrame < rhs.element.busFrame
            }
            return lhs.offset < rhs.offset
        }.map(\.element)
        var normalized: [DeckFilterPoint] = []
        for point in ordered {
            if let last = normalized.last, last.busFrame == point.busFrame {
                normalized[normalized.count - 1] = point
            } else {
                normalized.append(point)
            }
        }
        filterPoints = normalized
    }

    func clearFilterPoints() {
        filterPoints = []
    }

    func resume() {
        resumeCount += 1
        guard case .paused(let entryID) = state else { return }
        state = .playing(entryID: entryID)
        emit(.stateChanged(state))
    }

    func pause() {
        pauseCount += 1
        guard case .playing(let entryID) = state else { return }
        state = .paused(entryID: entryID)
        emit(.stateChanged(state))
    }

    func stop() {
        stopCount += 1
        let hadEntry = currentEntry != nil
        state = .stopped
        currentEntry = nil
        currentTime = 0
        renderedFrame = 0
        duration = 0
        gainEnvelope = nil
        filterPoints = []
        playbackRateRamp = nil
        emit(.stateChanged(state))
        if hadEntry {
            emit(.currentEntryChanged(entryID: nil))
        }
    }

    func unload() {
        unloadCount += 1
        let hadEntry = currentEntry != nil
        state = .idle
        currentEntry = nil
        currentTime = 0
        renderedFrame = 0
        duration = 0
        gainEnvelope = nil
        filterPoints = []
        playbackRateRamp = nil
        emit(.stateChanged(state))
        if hadEntry {
            emit(.currentEntryChanged(entryID: nil))
        }
    }

    func seek(to time: TimeInterval) {
        seekTimes.append(time)
        filterPoints = []
        playbackRateRamp = nil
        currentTime = time
        renderedFrame = Int64((time * sampleRate).rounded())
        emit(.progress(DeckProgress(
            currentTime: time,
            duration: duration,
            bufferedTime: bufferedTime,
            renderedFrame: renderedFrame
        )))
    }

    func setGainEnvelope(_ envelope: DeckGainEnvelope?) {
        gainEnvelope = envelope
    }

    func clock() -> PlayerClock? {
        nil
    }

    func advance(to frame: Int64) {
        renderedFrame = frame
        currentTime = Double(frame) / sampleRate
    }

    func finishTrack() {
        guard let entry = currentEntry else { return }
        renderedFrame = Int64((duration * sampleRate).rounded())
        currentTime = duration
        filterPoints = []
        playbackRateRamp = nil
        emit(.progress(DeckProgress(
            currentTime: duration,
            duration: duration,
            bufferedTime: nil,
            renderedFrame: renderedFrame
        )))
        state = .ended(entryID: entry.id)
        emit(.stateChanged(state))
        emit(.ended(entryID: entry.id))
    }

    func fail(_ error: PlayerError) {
        let entryID = currentEntry?.id
        filterPoints = []
        playbackRateRamp = nil
        state = .failed(entryID: entryID, error: error)
        emit(.stateChanged(state))
        emit(.failed(entryID: entryID, error: error))
    }

    func emit(_ event: DeckEvent) {
        delegate?.deck(self, didEmit: event)
    }
}

@MainActor
private final class FakeBus: DabMixBus {
    let sampleRate: Double
    var volume: Float = 1
    var equalizerBands: [EqualizerBand] = []
    var equalizerPreampGain: Float = 0
    var renderedFrames: Int64 = 0
    private(set) var decks: [FakeDeck] = []
    var probeResult = DabPCMSourceInfo(isFinite: true, isSeekable: true, duration: 30)
    private(set) var probedEntryIDs: [String] = []

    init(sampleRate: Double) {
        self.sampleRate = sampleRate
    }

    func makeDeck(id: String) -> (any DabMixDeck)? {
        let deck = FakeDeck(sampleRate: sampleRate)
        decks.append(deck)
        return deck
    }

    func probePCMEntry(_ entry: AudioEntry) async throws -> DabPCMSourceInfo {
        probedEntryIDs.append(entry.id)
        return probeResult
    }
}

@MainActor
private final class RecordingDelegate: DabMixPlayerDelegate {
    var events: [DabMixPlayerEvent] = []
    var onEvent: ((DabMixPlayer, DabMixPlayerEvent) -> Void)?

    func dabMixPlayer(_ player: DabMixPlayer, didEmit event: DabMixPlayerEvent) {
        events.append(event)
        onEvent?(player, event)
    }
}

@MainActor
final class DabMixPlayerTests: XCTestCase {
    private let sampleRate: Double = 1_000

    private func makeEntry(_ id: String) -> AudioEntry {
        AudioEntry(
            id: id,
            source: .file(url: URL(fileURLWithPath: "/dev/null"))
        )
    }

    private func makePlayer(
        crossfadeSeconds: Int = DabMixConfiguration.defaultCrossfadeSeconds
    ) -> (player: DabMixPlayer, bus: FakeBus, delegate: RecordingDelegate) {
        let bus = FakeBus(sampleRate: sampleRate)
        let player = DabMixPlayer(
            configuration: DabMixConfiguration(crossfadeSeconds: crossfadeSeconds),
            manualTicking: true,
            bus: bus
        )
        let delegate = RecordingDelegate()
        player.delegate = delegate
        return (player, bus, delegate)
    }

    private func makeLivePlayer(
        crossfadeSeconds: Int = DabMixConfiguration.defaultCrossfadeSeconds
    ) -> (player: DabMixPlayer, bus: FakeBus, delegate: RecordingDelegate) {
        let bus = FakeBus(sampleRate: sampleRate)
        let player = DabMixPlayer(
            configuration: DabMixConfiguration(crossfadeSeconds: crossfadeSeconds),
            manualTicking: false,
            bus: bus
        )
        let delegate = RecordingDelegate()
        player.delegate = delegate
        return (player, bus, delegate)
    }

    private func startPlaying(
        _ entry: AudioEntry,
        on deck: FakeDeck,
        player: DabMixPlayer,
        duration: TimeInterval
    ) {
        player.play(entry)
        deck.completeStartup(duration: duration)
    }

    private func preload(
        _ entry: AudioEntry,
        on deck: FakeDeck,
        player: DabMixPlayer,
        duration: TimeInterval
    ) {
        player.replaceUpcoming([entry])
        XCTAssertEqual(deck.state, .loading(entryID: entry.id))
        deck.completeReady(duration: duration)
        XCTAssertEqual(deck.state, .ready(entryID: entry.id))
    }

    private func gain(of envelope: DeckGainEnvelope?, at frame: Int64) -> Float? {
        guard let envelope else { return nil }
        let points = envelope.points
        guard let first = points.first, let last = points.last else { return nil }
        if frame <= first.frame { return first.gain }
        if frame >= last.frame { return last.gain }
        for index in 0..<(points.count - 1) {
            let left = points[index]
            let right = points[index + 1]
            if frame >= left.frame, frame <= right.frame {
                let fraction = Double(frame - left.frame) / Double(right.frame - left.frame)
                return left.gain + Float(fraction) * (right.gain - left.gain)
            }
        }
        return last.gain
    }

    private func makeAnalysis(
        beatTimes: [TimeInterval],
        duration: TimeInterval = 30,
        bpm: Double = 120
    ) -> TrackAnalysis {
        TrackAnalysis(
            contentKey: "analysis-\(duration)",
            duration: duration,
            sampleRate: sampleRate,
            tempo: TempoEstimate(bpm: bpm, confidence: 1, beatTimes: beatTimes),
            key: KeyEstimate(tonic: .c, mode: .major, confidence: 1),
            energy: EnergyEstimate(
                averageRMS: 0.2,
                peak: 0.4,
                confidence: 1,
                samples: []
            ),
            cuePoints: []
        )
    }

    private func makeBeatMatchPlan(
        outgoingDuration: TimeInterval,
        incomingDuration: TimeInterval?,
        outgoingBeatTimes: [TimeInterval] = [24],
        incomingBeatTimes: [TimeInterval] = [0],
        outgoingBPM: Double = 120,
        incomingBPM: Double = 120,
        configuredSeconds: Int = 6
    ) -> BeatMatchPlan {
        BeatMatchPlanner().plan(BeatMatchPlanningInput(
            outgoingAnalysis: makeAnalysis(
                beatTimes: outgoingBeatTimes,
                duration: outgoingDuration,
                bpm: outgoingBPM
            ),
            incomingAnalysis: makeAnalysis(
                beatTimes: incomingBeatTimes,
                duration: incomingDuration ?? 10,
                bpm: incomingBPM
            ),
            outgoingDuration: outgoingDuration,
            incomingDuration: incomingDuration,
            configuredCrossfadeSeconds: configuredSeconds
        ))
    }

    private func makeAutoMixPlan(
        outgoingDuration: TimeInterval,
        beatTimes: [TimeInterval],
        configuredSeconds: Int = 6
    ) -> AutoMixPlan {
        AutoMixPlanner().plan(AutoMixPlanningInput(
            outgoingAnalysis: makeAnalysis(
                beatTimes: beatTimes,
                duration: outgoingDuration
            ),
            incomingAnalysis: makeAnalysis(beatTimes: [1, 2]),
            outgoingDuration: outgoingDuration,
            configuredCrossfadeSeconds: configuredSeconds
        ))
    }

    private func makeFilterSweepPlan(
        startTime: TimeInterval,
        duration: TimeInterval,
        minimumCutoffHz: Double = 300,
        outgoingVersion: String = TrackAnalysisAlgorithm.version,
        incomingVersion: String = TrackAnalysisAlgorithm.version
    ) -> FilterSweepPlan {
        FilterSweepPlan(
            strategy: .lowPassSweep,
            startTime: startTime,
            duration: duration,
            minimumCutoffHz: minimumCutoffHz,
            confidence: 1,
            fallbackReason: nil,
            outgoingAlgorithmVersion: outgoingVersion,
            incomingAlgorithmVersion: incomingVersion
        )
    }

    private func startCrossfade(
        _ context: (player: DabMixPlayer, bus: FakeBus, delegate: RecordingDelegate),
        from deckA: FakeDeck,
        onB deckB: FakeDeck,
        duration: TimeInterval = 30
    ) {
        let entryA = makeEntry("a")
        let entryB = makeEntry("b")
        startPlaying(entryA, on: deckA, player: context.player, duration: duration)
        preload(entryB, on: deckB, player: context.player, duration: 20)

        let startFrame = Int64((duration - Double(context.player.crossfadeSeconds)) * sampleRate)
        let lead = Int64((DabMixPlayer.crossfadeScheduleLeadSeconds * sampleRate).rounded(.up))
        let triggerFrame = startFrame - lead
        context.bus.renderedFrames = triggerFrame
        deckA.advance(to: triggerFrame)
        context.player.tick()
    }

    // MARK: - Preload

    func testPreloadPrewarmsSilentlyWithoutPlaybackOrEvents() {
        let context = makePlayer()
        let deckA = context.bus.decks[0]
        let deckB = context.bus.decks[1]
        let entryA = makeEntry("a")
        let entryB = makeEntry("b")
        startPlaying(entryA, on: deckA, player: context.player, duration: 30)
        let eventsBeforePreload = context.delegate.events.count

        context.player.replaceUpcoming([entryB])
        XCTAssertEqual(deckB.preparedEntries.map(\.id), ["b"])
        XCTAssertTrue(deckB.playedEntries.isEmpty)
        XCTAssertEqual(deckB.renderedFrame, 0)
        deckB.completeReady(duration: 20)

        XCTAssertEqual(deckB.state, .ready(entryID: "b"))
        XCTAssertTrue(deckB.playedEntries.isEmpty)
        XCTAssertEqual(context.player.currentEntry?.id, "a")
        XCTAssertEqual(context.delegate.events.count, eventsBeforePreload)
    }

    // MARK: - Active preparation

    func testPreparePrewarmsActiveEntrySilentlyAndResumeStartsAtPosition() {
        let context = makePlayer()
        let deck = context.bus.decks[0]
        let entry = makeEntry("a")

        context.player.prepare(entry, from: 12.5)
        XCTAssertEqual(deck.preparedEntries.map(\.id), ["a"])
        XCTAssertEqual(deck.preparedStartTimes, [12.5])
        XCTAssertTrue(deck.playedEntries.isEmpty)
        XCTAssertEqual(deck.currentTime, 12.5)
        XCTAssertEqual(deck.renderedFrame, 12_500)
        XCTAssertEqual(context.player.state, .loading(entryID: "a"))
        XCTAssertEqual(deck.startCount, 0)
        XCTAssertTrue(deck.startBusFrames.isEmpty)

        deck.completeReady(duration: 30)
        XCTAssertEqual(context.player.state, .paused(entryID: "a"))
        XCTAssertEqual(context.player.currentEntry?.id, "a")
        XCTAssertEqual(context.player.currentTime, 12.5)
        XCTAssertEqual(context.player.duration, 30)
        XCTAssertTrue(context.player.isSeekable)
        XCTAssertEqual(deck.startCount, 0)
        XCTAssertTrue(context.delegate.events.contains(.prepared(entryID: "a")))
        XCTAssertTrue(context.delegate.events.contains(.stateChanged(.paused(entryID: "a"))))
        XCTAssertFalse(context.delegate.events.contains(.currentEntryChanged(entryID: "a")))

        let eventsBeforeResume = context.delegate.events.count
        context.player.resume()
        XCTAssertEqual(deck.startCount, 1)
        XCTAssertEqual(deck.state, .playing(entryID: "a"))
        XCTAssertEqual(context.player.state, .playing(entryID: "a"))
        XCTAssertEqual(deck.renderedFrame, 12_500)
        XCTAssertTrue(
            context.delegate.events[eventsBeforeResume...]
                .contains(.currentEntryChanged(entryID: "a"))
        )
    }

    func testResumeBeforePreparedBufferReadyStartsOnReadiness() {
        let context = makePlayer()
        let deck = context.bus.decks[0]
        let entry = makeEntry("a")

        context.player.prepare(entry, from: 4)
        XCTAssertEqual(context.player.state, .loading(entryID: "a"))

        context.player.resume()
        XCTAssertEqual(deck.startCount, 1)
        XCTAssertEqual(deck.state, .loading(entryID: "a"))

        deck.completeReady(duration: 20)
        XCTAssertEqual(deck.state, .playing(entryID: "a"))
        XCTAssertEqual(context.player.state, .playing(entryID: "a"))
        XCTAssertEqual(deck.currentTime, 4)
        XCTAssertFalse(context.delegate.events.contains(.prepared(entryID: "a")))
        XCTAssertTrue(context.delegate.events.contains(.currentEntryChanged(entryID: "a")))
    }

    func testPrepareFailureReportsPrepareFailedWithoutPlaybackFailureState() {
        let context = makePlayer()
        let deck = context.bus.decks[0]
        let entry = makeEntry("a")
        let error = PlayerError(code: .network, message: "offline")

        context.player.prepare(entry, from: 0)
        deck.fail(error)

        XCTAssertEqual(context.player.state, .failed(entryID: "a", error: error))
        XCTAssertTrue(
            context.delegate.events.contains(.prepareFailed(entryID: "a", error: error))
        )
        XCTAssertFalse(
            context.delegate.events.contains(.stateChanged(.failed(entryID: "a", error: error)))
        )
    }

    func testSeekWhilePreparedReadyKeepsPositionForResume() {
        let context = makePlayer()
        let deck = context.bus.decks[0]
        let entry = makeEntry("a")

        context.player.prepare(entry, from: 0)
        deck.completeReady(duration: 30)
        context.player.seek(to: 20)

        XCTAssertEqual(deck.seekTimes, [20])
        XCTAssertEqual(context.player.currentTime, 20)
        XCTAssertEqual(context.player.state, .paused(entryID: "a"))
        XCTAssertEqual(context.delegate.events.filter { $0 == .prepared(entryID: "a") }.count, 1)

        context.player.resume()
        XCTAssertEqual(deck.state, .playing(entryID: "a"))
        XCTAssertEqual(deck.currentTime, 20)
        XCTAssertEqual(context.player.state, .playing(entryID: "a"))
    }

    // MARK: - Crossfade

    func testCrossfadeSchedulesFramesAndEqualPowerEnvelopes() {
        let context = makePlayer()
        let deckA = context.bus.decks[0]
        let deckB = context.bus.decks[1]
        startCrossfade(context, from: deckA, onB: deckB)

        XCTAssertNotNil(context.player.transition)
        XCTAssertEqual(context.player.transition?.fadeDuration, 6)
        XCTAssertEqual(context.player.transition?.startBusFrame, 24_000)
        XCTAssertEqual(context.player.transition?.fadeFrames, 6_000)
        XCTAssertEqual(context.player.transition?.endBusFrame, 30_000)
        XCTAssertEqual(context.player.currentEntry?.id, "b")
        XCTAssertEqual(context.player.state, .playing(entryID: "b"))
        XCTAssertEqual(deckB.startBusFrames, [24_000])
        XCTAssertEqual(deckB.state, .playing(entryID: "b"))

        let outgoing = deckA.gainEnvelope
        let incoming = deckB.gainEnvelope
        XCTAssertEqual(outgoing?.points.first, DeckGainPoint(frame: 24_000, gain: 1))
        XCTAssertEqual(outgoing?.points.last, DeckGainPoint(frame: 30_000, gain: 0))
        XCTAssertEqual(incoming?.points.first, DeckGainPoint(frame: 0, gain: 0))
        XCTAssertEqual(incoming?.points.last, DeckGainPoint(frame: 6_000, gain: 1))
        XCTAssertEqual(gain(of: outgoing, at: 27_000) ?? -1, sqrt(0.5), accuracy: 0.001)
        XCTAssertEqual(gain(of: incoming, at: 3_000) ?? -1, sqrt(0.5), accuracy: 0.001)

        XCTAssertTrue(context.delegate.events.contains(.transitionBegan(
            fromEntryID: "a",
            toEntryID: "b",
            duration: 6
        )))
        XCTAssertTrue(context.delegate.events.contains(.currentEntryChanged(entryID: "b")))
    }

    func testCrossfadeCompletesAtEndBusFrame() {
        let context = makePlayer()
        let deckA = context.bus.decks[0]
        let deckB = context.bus.decks[1]
        startCrossfade(context, from: deckA, onB: deckB)

        context.bus.renderedFrames = 29_999
        deckB.advance(to: 5_999)
        context.player.tick()
        XCTAssertNotNil(context.player.transition)

        context.bus.renderedFrames = 30_000
        deckB.advance(to: 6_000)
        context.player.tick()
        XCTAssertNil(context.player.transition)
        XCTAssertNil(deckB.gainEnvelope)
        XCTAssertNil(deckA.gainEnvelope)
        XCTAssertEqual(deckB.gain, 1)
        XCTAssertGreaterThanOrEqual(deckA.stopCount, 1)
        XCTAssertTrue(context.delegate.events.contains(.transitionEnded(
            fromEntryID: "a",
            toEntryID: "b",
            completed: true
        )))
    }

    func testCrossfadeStartsOnlyNearBoundary() {
        let context = makePlayer()
        let entryA = makeEntry("a")
        let entryB = makeEntry("b")
        let deckA = context.bus.decks[0]
        let deckB = context.bus.decks[1]
        startPlaying(entryA, on: deckA, player: context.player, duration: 30)
        preload(entryB, on: deckB, player: context.player, duration: 20)

        // Boundary is 24,000 frames; lead is 150 frames.
        context.bus.renderedFrames = 23_849
        deckA.advance(to: 23_849)
        context.player.tick()
        XCTAssertNil(context.player.transition)

        context.bus.renderedFrames = 23_850
        deckA.advance(to: 23_850)
        context.player.tick()
        XCTAssertNotNil(context.player.transition)
    }

    func testCrossfadeRespectsConfiguredDuration() {
        let context = makePlayer(crossfadeSeconds: 9)
        let deckA = context.bus.decks[0]
        let deckB = context.bus.decks[1]
        startCrossfade(context, from: deckA, onB: deckB, duration: 40)

        XCTAssertEqual(context.player.transition?.fadeDuration, 9)
        XCTAssertEqual(deckB.startBusFrames, [31_000])
        XCTAssertEqual(gain(of: deckB.gainEnvelope, at: 9_000) ?? -1, 1, accuracy: 0.001)
        XCTAssertEqual(gain(of: deckB.gainEnvelope, at: 4_500) ?? -1, sqrt(0.5), accuracy: 0.001)
    }

    func testLatePreloadShortensFadeToRemainingTime() {
        let context = makePlayer()
        let entryA = makeEntry("a")
        let entryB = makeEntry("b")
        let deckA = context.bus.decks[0]
        let deckB = context.bus.decks[1]
        startPlaying(entryA, on: deckA, player: context.player, duration: 30)
        preload(entryB, on: deckB, player: context.player, duration: 20)

        context.bus.renderedFrames = 27_000
        deckA.advance(to: 27_000)
        context.player.tick()
        XCTAssertEqual(context.player.transition?.fadeDuration, 3)
        XCTAssertEqual(context.player.transition?.fadeFrames, 3_000)
        XCTAssertEqual(deckB.startBusFrames, [27_000])
        XCTAssertEqual(deckB.gainEnvelope?.points.last, DeckGainPoint(frame: 3_000, gain: 1))
    }

    func testIncomingShorterThanCrossfadeClampsFade() {
        let context = makePlayer()
        let entryA = makeEntry("a")
        let entryB = makeEntry("b")
        let deckA = context.bus.decks[0]
        let deckB = context.bus.decks[1]
        startPlaying(entryA, on: deckA, player: context.player, duration: 30)
        preload(entryB, on: deckB, player: context.player, duration: 4)

        context.bus.renderedFrames = 23_850
        deckA.advance(to: 23_850)
        context.player.tick()
        XCTAssertEqual(context.player.transition?.fadeFrames, 4_000)
        XCTAssertEqual(context.player.transition?.fadeDuration, 4)
        XCTAssertEqual(deckB.gainEnvelope?.points.last, DeckGainPoint(frame: 4_000, gain: 1))
    }

    // MARK: - AutoMix plan application

    func testAutoMixPlanSchedulesBeatAlignedStartAndDuration() {
        let context = makePlayer()
        let deckA = context.bus.decks[0]
        let deckB = context.bus.decks[1]
        let entryA = makeEntry("a")
        let entryB = makeEntry("b")
        startPlaying(entryA, on: deckA, player: context.player, duration: 30)
        let plan = makeAutoMixPlan(
            outgoingDuration: 30,
            beatTimes: [23.5],
            configuredSeconds: 6
        )
        XCTAssertEqual(plan.strategy, .beatAlignedCrossfade)
        XCTAssertEqual(plan.startTime, 23.5)
        XCTAssertEqual(plan.duration ?? -1, 6.5, accuracy: 1e-12)

        context.player.replaceUpcoming([entryB], autoMixPlan: plan)
        XCTAssertEqual(deckB.state, .loading(entryID: "b"))
        deckB.completeReady(duration: 20)

        // Plan start is 23.5 s; configured fallback would start at 24 s.
        context.bus.renderedFrames = 23_349
        deckA.advance(to: 23_349)
        context.player.tick()
        XCTAssertNil(context.player.transition)

        context.bus.renderedFrames = 23_350
        deckA.advance(to: 23_350)
        context.player.tick()
        XCTAssertNotNil(context.player.transition)
        XCTAssertEqual(context.player.transition?.startBusFrame, 23_500)
        XCTAssertEqual(context.player.transition?.fadeFrames, 6_500)
        XCTAssertEqual(context.player.transition?.endBusFrame, 30_000)
        XCTAssertEqual(context.player.transition?.fadeDuration, 6.5)
        XCTAssertEqual(deckB.startBusFrames, [23_500])
        XCTAssertEqual(
            deckA.gainEnvelope?.points.first,
            DeckGainPoint(frame: 23_500, gain: 1)
        )
        XCTAssertEqual(
            deckA.gainEnvelope?.points.last,
            DeckGainPoint(frame: 30_000, gain: 0)
        )
        XCTAssertEqual(
            deckB.gainEnvelope?.points.last,
            DeckGainPoint(frame: 6_500, gain: 1)
        )
        XCTAssertTrue(context.delegate.events.contains(.transitionBegan(
            fromEntryID: "a",
            toEntryID: "b",
            duration: 6.5
        )))
        XCTAssertNil(context.player.stagedAutoMixPlan)

        context.bus.renderedFrames = 30_000
        deckB.advance(to: 6_500)
        context.player.tick()
        XCTAssertNil(context.player.transition)
        XCTAssertTrue(context.delegate.events.contains(.transitionEnded(
            fromEntryID: "a",
            toEntryID: "b",
            completed: true
        )))
    }

    func testAutoMixPlanAppliesBeforeConfiguredShortTrackFallback() {
        let context = makePlayer(crossfadeSeconds: 6)
        let deckA = context.bus.decks[0]
        let deckB = context.bus.decks[1]
        let entryA = makeEntry("a")
        let entryB = makeEntry("b")
        startPlaying(entryA, on: deckA, player: context.player, duration: 4)
        let plan = makeAutoMixPlan(
            outgoingDuration: 4,
            beatTimes: [2],
            configuredSeconds: 6
        )
        XCTAssertEqual(plan.strategy, .beatAlignedCrossfade)
        XCTAssertEqual(plan.startTime, 2)
        XCTAssertEqual(plan.duration, 2)

        context.player.replaceUpcoming([entryB], autoMixPlan: plan)
        deckB.completeReady(duration: 10)

        // A valid plan suppresses the pre-scheduled gapless fallback.
        context.player.tick()
        XCTAssertNil(context.player.transition)
        XCTAssertTrue(deckB.startBusFrames.isEmpty)

        context.bus.renderedFrames = 1_850
        deckA.advance(to: 1_850)
        context.player.tick()
        XCTAssertNotNil(context.player.transition)
        XCTAssertEqual(context.player.transition?.startBusFrame, 2_000)
        XCTAssertEqual(context.player.transition?.fadeFrames, 2_000)
        XCTAssertEqual(context.player.transition?.endBusFrame, 4_000)
        XCTAssertEqual(context.player.transition?.fadeDuration, 2)
        XCTAssertEqual(deckB.startBusFrames, [2_000])
        XCTAssertEqual(
            deckB.gainEnvelope?.points.last,
            DeckGainPoint(frame: 2_000, gain: 1)
        )
    }

    func testInvalidOrFallbackAutoMixPlansUseConfiguredCrossfade() {
        let mismatchContext = makePlayer()
        let mismatchA = mismatchContext.bus.decks[0]
        let mismatchB = mismatchContext.bus.decks[1]
        startPlaying(makeEntry("a"), on: mismatchA, player: mismatchContext.player, duration: 28)
        let wrongDurationPlan = makeAutoMixPlan(
            outgoingDuration: 30,
            beatTimes: [23.5],
            configuredSeconds: 6
        )
        mismatchContext.player.replaceUpcoming(
            [makeEntry("b")],
            autoMixPlan: wrongDurationPlan
        )
        mismatchB.completeReady(duration: 20)
        mismatchContext.bus.renderedFrames = 21_850
        mismatchA.advance(to: 21_850)
        mismatchContext.player.tick()
        XCTAssertEqual(mismatchContext.player.transition?.startBusFrame, 22_000)
        XCTAssertEqual(mismatchContext.player.transition?.fadeFrames, 6_000)

        let missedContext = makePlayer()
        let missedA = missedContext.bus.decks[0]
        let missedB = missedContext.bus.decks[1]
        startPlaying(makeEntry("a"), on: missedA, player: missedContext.player, duration: 30)
        let missedPlan = makeAutoMixPlan(
            outgoingDuration: 30,
            beatTimes: [23.5],
            configuredSeconds: 6
        )
        missedContext.player.replaceUpcoming(
            [makeEntry("b")],
            autoMixPlan: missedPlan
        )
        missedB.completeReady(duration: 20)
        missedContext.bus.renderedFrames = 24_000
        missedA.advance(to: 24_000)
        missedContext.player.tick()
        XCTAssertEqual(missedContext.player.transition?.startBusFrame, 24_000)
        XCTAssertEqual(missedContext.player.transition?.fadeFrames, 6_000)

        let fallbackContext = makePlayer()
        let fallbackA = fallbackContext.bus.decks[0]
        let fallbackB = fallbackContext.bus.decks[1]
        startPlaying(makeEntry("a"), on: fallbackA, player: fallbackContext.player, duration: 30)
        let fallbackPlan = AutoMixPlanner().plan(AutoMixPlanningInput(
            outgoingAnalysis: nil,
            incomingAnalysis: makeAnalysis(beatTimes: [1, 2]),
            outgoingDuration: 30,
            configuredCrossfadeSeconds: 6
        ))
        XCTAssertEqual(fallbackPlan.strategy, .configuredCrossfade)
        fallbackContext.player.replaceUpcoming(
            [makeEntry("b")],
            autoMixPlan: fallbackPlan
        )
        fallbackB.completeReady(duration: 20)
        fallbackContext.bus.renderedFrames = 23_850
        fallbackA.advance(to: 23_850)
        fallbackContext.player.tick()
        XCTAssertEqual(fallbackContext.player.transition?.startBusFrame, 24_000)
        XCTAssertEqual(fallbackContext.player.transition?.fadeFrames, 6_000)

        let staleContext = makePlayer()
        let staleA = staleContext.bus.decks[0]
        let staleB = staleContext.bus.decks[1]
        startPlaying(makeEntry("a"), on: staleA, player: staleContext.player, duration: 30)
        let stalePlan = AutoMixPlan(
            strategy: .beatAlignedCrossfade,
            crossfadeSeconds: 6,
            startTime: 23.5,
            duration: 6.5,
            confidence: 1,
            fallbackReason: nil,
            outgoingAlgorithmVersion: "0",
            incomingAlgorithmVersion: TrackAnalysisAlgorithm.version
        )
        staleContext.player.replaceUpcoming(
            [makeEntry("b")],
            autoMixPlan: stalePlan
        )
        staleB.completeReady(duration: 20)
        staleContext.bus.renderedFrames = 23_850
        staleA.advance(to: 23_850)
        staleContext.player.tick()
        XCTAssertEqual(staleContext.player.transition?.startBusFrame, 24_000)
        XCTAssertEqual(staleContext.player.transition?.fadeFrames, 6_000)
    }

    func testAutoMixPlanClampsFadeToShorterIncomingEntry() {
        let context = makePlayer()
        let deckA = context.bus.decks[0]
        let deckB = context.bus.decks[1]
        startPlaying(makeEntry("a"), on: deckA, player: context.player, duration: 30)
        let plan = makeAutoMixPlan(
            outgoingDuration: 30,
            beatTimes: [23.5],
            configuredSeconds: 6
        )
        context.player.replaceUpcoming(
            [makeEntry("b")],
            autoMixPlan: plan
        )
        deckB.completeReady(duration: 4)
        context.bus.renderedFrames = 23_350
        deckA.advance(to: 23_350)
        context.player.tick()
        XCTAssertEqual(context.player.transition?.startBusFrame, 23_500)
        XCTAssertEqual(context.player.transition?.fadeFrames, 4_000)
        XCTAssertEqual(context.player.transition?.fadeDuration, 4)
    }

    // MARK: - Filter sweep application

    func testFilterSweepPlanSchedulesPerDeckLowPassPointsForBeatMatch() {
        let context = makePlayer()
        let deckA = context.bus.decks[0]
        let deckB = context.bus.decks[1]
        startPlaying(makeEntry("a"), on: deckA, player: context.player, duration: 30)
        let beatPlan = makeBeatMatchPlan(
            outgoingDuration: 30,
            incomingDuration: 20,
            outgoingBPM: 120,
            incomingBPM: 120 / 1.05
        )
        let filterPlan = makeFilterSweepPlan(startTime: 24, duration: 6)
        context.player.replaceUpcoming(
            [makeEntry("b")],
            beatMatchPlan: beatPlan,
            filterSweepPlan: filterPlan
        )
        deckB.completeReady(duration: 20)

        context.bus.renderedFrames = 23_850
        deckA.advance(to: 23_850)
        context.player.tick()
        XCTAssertEqual(deckA.filterPoints, [
            DeckFilterPoint(busFrame: 24_000, cutoffHz: 450),
            DeckFilterPoint(busFrame: 30_000, cutoffHz: 300)
        ])
        XCTAssertEqual(deckB.filterPoints, [
            DeckFilterPoint(busFrame: 24_000, cutoffHz: 300),
            DeckFilterPoint(busFrame: 29_999, cutoffHz: 450),
            DeckFilterPoint(busFrame: 30_000, isBypassed: true, cutoffHz: 450)
        ])
        let active = context.player.transitionDiagnostics
        XCTAssertEqual(active?.filterSweepApplied, true)
        XCTAssertEqual(active?.filterSweepMinimumCutoffHz, 300)
        XCTAssertEqual(active?.incomingPlaybackRate ?? -1, 1.05, accuracy: 1e-12)
        XCTAssertNil(context.player.stagedFilterSweepPlan)

        context.bus.renderedFrames = 30_000
        deckB.advance(to: 6_000)
        context.player.tick()
        XCTAssertTrue(deckA.filterPoints.isEmpty)
        XCTAssertTrue(deckB.filterPoints.isEmpty)
        let ended = context.player.transitionDiagnostics
        XCTAssertEqual(ended?.filterSweepApplied, true)
        XCTAssertEqual(ended?.filterSweepMinimumCutoffHz, 300)
        XCTAssertEqual(ended?.completed, true)
        XCTAssertEqual(ended?.restoredToUnity, true)
    }

    func testFilterSweepPlanWorksWithAcceptedAutoMixAndClearsOnCancel() {
        let context = makePlayer()
        let deckA = context.bus.decks[0]
        let deckB = context.bus.decks[1]
        startPlaying(makeEntry("a"), on: deckA, player: context.player, duration: 30)
        let autoPlan = makeAutoMixPlan(outgoingDuration: 30, beatTimes: [24])
        XCTAssertEqual(autoPlan.strategy, .beatAlignedCrossfade)
        let filterPlan = makeFilterSweepPlan(startTime: 24, duration: 6)
        context.player.replaceUpcoming(
            [makeEntry("b")],
            autoMixPlan: autoPlan,
            filterSweepPlan: filterPlan
        )
        deckB.completeReady(duration: 20)
        context.bus.renderedFrames = 23_850
        deckA.advance(to: 23_850)
        context.player.tick()
        XCTAssertNotNil(context.player.transition)
        XCTAssertEqual(deckA.filterPoints.count, 2)
        XCTAssertEqual(deckB.filterPoints.count, 3)
        XCTAssertEqual(context.player.transitionDiagnostics?.filterSweepApplied, true)
        XCTAssertEqual(context.player.transitionDiagnostics?.filterSweepMinimumCutoffHz, 300)
        XCTAssertNil(context.player.transitionDiagnostics?.incomingPlaybackRate)

        context.player.seek(to: 5)
        XCTAssertTrue(deckA.filterPoints.isEmpty)
        XCTAssertTrue(deckB.filterPoints.isEmpty)
        let cancelled = context.player.transitionDiagnostics
        XCTAssertEqual(cancelled?.isActive, false)
        XCTAssertEqual(cancelled?.completed, false)
        XCTAssertEqual(cancelled?.restoredToUnity, true)
        XCTAssertEqual(cancelled?.filterSweepApplied, true)
        XCTAssertEqual(cancelled?.filterSweepMinimumCutoffHz, 300)
    }

    func testFilterSweepFallsBackWithoutFilteringOnUnsupportedTransitions() {
        func runAtBoundary(
            _ configure: @MainActor (DabMixPlayer) -> Void
        ) -> (player: DabMixPlayer, deckA: FakeDeck, deckB: FakeDeck) {
            let context = makePlayer()
            let deckA = context.bus.decks[0]
            let deckB = context.bus.decks[1]
            startPlaying(makeEntry("a"), on: deckA, player: context.player, duration: 30)
            configure(context.player)
            deckB.completeReady(duration: 20)
            context.bus.renderedFrames = 23_850
            deckA.advance(to: 23_850)
            context.player.tick()
            return (context.player, deckA, deckB)
        }

        let filterPlan = makeFilterSweepPlan(startTime: 24, duration: 6)
        let autoPlan = makeAutoMixPlan(outgoingDuration: 30, beatTimes: [24])
        XCTAssertEqual(autoPlan.strategy, .beatAlignedCrossfade)

        let configuredPlan = AutoMixPlanner().plan(AutoMixPlanningInput(
            outgoingAnalysis: makeAnalysis(beatTimes: []),
            incomingAnalysis: makeAnalysis(beatTimes: [1, 2]),
            outgoingDuration: 30,
            configuredCrossfadeSeconds: 6
        ))
        XCTAssertEqual(configuredPlan.strategy, .configuredCrossfade)

        let scenarios: [(String, @MainActor (DabMixPlayer) -> Void)] = [
            ("configured fallback", { player in
                player.replaceUpcoming(
                    [self.makeEntry("b")],
                    autoMixPlan: configuredPlan,
                    filterSweepPlan: filterPlan
                )
            }),
            ("mismatched duration", { player in
                player.replaceUpcoming(
                    [self.makeEntry("b")],
                    autoMixPlan: autoPlan,
                    filterSweepPlan: self.makeFilterSweepPlan(
                        startTime: 24,
                        duration: 5
                    )
                )
            }),
            ("cutoff at/above open", { player in
                player.replaceUpcoming(
                    [self.makeEntry("b")],
                    autoMixPlan: autoPlan,
                    filterSweepPlan: self.makeFilterSweepPlan(
                        startTime: 24,
                        duration: 6,
                        minimumCutoffHz: 500
                    )
                )
            }),
            ("stale provenance", { player in
                player.replaceUpcoming(
                    [self.makeEntry("b")],
                    autoMixPlan: autoPlan,
                    filterSweepPlan: self.makeFilterSweepPlan(
                        startTime: 24,
                        duration: 6,
                        outgoingVersion: "1"
                    )
                )
            })
        ]

        for (name, configure) in scenarios {
            let result = runAtBoundary(configure)
            XCTAssertNotNil(result.player.transition, name)
            XCTAssertTrue(result.deckA.filterPoints.isEmpty, name)
            XCTAssertTrue(result.deckB.filterPoints.isEmpty, name)
            XCTAssertEqual(result.player.transitionDiagnostics?.filterSweepApplied, false, name)
            XCTAssertNil(result.player.transitionDiagnostics?.filterSweepMinimumCutoffHz, name)
            XCTAssertNil(result.player.stagedFilterSweepPlan, name)
            if name == "configured fallback" {
                XCTAssertNil(result.player.transitionDiagnostics?.incomingPlaybackRate)
            }
        }

        // A shorter incoming entry clamps the fade away from the filter plan.
        let clampedContext = makePlayer()
        let clampedA = clampedContext.bus.decks[0]
        let clampedB = clampedContext.bus.decks[1]
        startPlaying(
            makeEntry("a"),
            on: clampedA,
            player: clampedContext.player,
            duration: 30
        )
        clampedContext.player.replaceUpcoming(
            [makeEntry("b")],
            autoMixPlan: autoPlan,
            filterSweepPlan: filterPlan
        )
        clampedB.completeReady(duration: 5.5)
        clampedContext.bus.renderedFrames = 23_850
        clampedA.advance(to: 23_850)
        clampedContext.player.tick()
        XCTAssertNotNil(clampedContext.player.transition)
        XCTAssertEqual(clampedContext.player.transition?.startBusFrame, 24_000)
        XCTAssertEqual(clampedContext.player.transition?.fadeFrames, 5_500)
        XCTAssertTrue(clampedA.filterPoints.isEmpty)
        XCTAssertTrue(clampedB.filterPoints.isEmpty)
        XCTAssertEqual(
            clampedContext.player.transitionDiagnostics?.filterSweepApplied,
            false
        )

        // A late transition after the planned start relies on configured fallback.
        let context = makePlayer()
        let deckA = context.bus.decks[0]
        let deckB = context.bus.decks[1]
        startPlaying(makeEntry("a"), on: deckA, player: context.player, duration: 30)
        context.player.replaceUpcoming(
            [makeEntry("b")],
            autoMixPlan: autoPlan,
            filterSweepPlan: filterPlan
        )
        deckB.completeReady(duration: 20)
        context.bus.renderedFrames = 24_200
        deckA.advance(to: 24_200)
        context.player.tick()
        XCTAssertNotNil(context.player.transition)
        XCTAssertEqual(context.player.transition?.startBusFrame, 24_200)
        XCTAssertTrue(deckA.filterPoints.isEmpty)
        XCTAssertTrue(deckB.filterPoints.isEmpty)
        XCTAssertEqual(context.player.transitionDiagnostics?.filterSweepApplied, false)
    }

    private func makeRecoveryBeatMatchPlan(
        recoveryDuration: TimeInterval = 2
    ) -> BeatMatchPlan {
        BeatMatchPlanner(
            configuration: BeatMatchConfiguration(
                rateRecoveryDuration: recoveryDuration
            )
        ).plan(BeatMatchPlanningInput(
            outgoingAnalysis: makeAnalysis(
                beatTimes: [24],
                duration: 30,
                bpm: 126
            ),
            incomingAnalysis: makeAnalysis(
                beatTimes: [0],
                duration: 20,
                bpm: 120
            ),
            outgoingDuration: 30,
            incomingDuration: 20,
            configuredCrossfadeSeconds: 6
        ))
    }

    // MARK: - Gradual rate recovery

    func testRateRecoverySchedulesRampAndCompletesOnTick() {
        let context = makePlayer()
        let deckA = context.bus.decks[0]
        let deckB = context.bus.decks[1]
        startPlaying(makeEntry("a"), on: deckA, player: context.player, duration: 30)
        let beatPlan = makeRecoveryBeatMatchPlan(recoveryDuration: 2)
        XCTAssertEqual(beatPlan.strategy, .beatMatchedCrossfade)
        XCTAssertEqual(beatPlan.incomingPlaybackRate ?? -1, 1.05, accuracy: 1e-12)
        XCTAssertEqual(beatPlan.rateRecoveryDuration ?? -1, 2, accuracy: 1e-12)
        let filterPlan = makeFilterSweepPlan(startTime: 24, duration: 6)
        context.player.replaceUpcoming(
            [makeEntry("b")],
            beatMatchPlan: beatPlan,
            filterSweepPlan: filterPlan
        )
        deckB.completeReady(duration: 20)

        context.bus.renderedFrames = 23_850
        deckA.advance(to: 23_850)
        context.player.tick()
        XCTAssertEqual(context.player.transition?.startBusFrame, 24_000)
        XCTAssertEqual(context.player.transition?.endBusFrame, 30_000)
        XCTAssertEqual(deckB.playbackRate, 1.05, accuracy: 1e-6)
        XCTAssertTrue(deckB.playbackRateSteps.isEmpty)
        XCTAssertEqual(deckB.playbackRateRamp, DeckPlaybackRateRamp(
            startBusFrame: 30_000,
            endBusFrame: 32_000,
            startRate: 1.05,
            endRate: 1.0
        ))
        XCTAssertEqual(deckB.filterPoints.count, 3)
        let active = context.player.transitionDiagnostics
        XCTAssertEqual(active?.rateRestoreBusFrame, 30_000)
        XCTAssertEqual(active?.rateRecoveryDuration ?? -1, 2, accuracy: 1e-12)
        XCTAssertEqual(active?.rateRecoveryEndBusFrame, 32_000)
        XCTAssertEqual(active?.restoredToUnity, false)
        XCTAssertEqual(active?.filterSweepApplied, true)
        XCTAssertEqual(active?.filterSweepMinimumCutoffHz, 300)

        context.bus.renderedFrames = 30_000
        deckB.advance(to: 6_000)
        context.player.tick()
        XCTAssertNil(context.player.transition)
        XCTAssertEqual(deckB.playbackRate, 1.05, accuracy: 1e-6)
        XCTAssertEqual(deckB.playbackRateRamp, DeckPlaybackRateRamp(
            startBusFrame: 30_000,
            endBusFrame: 32_000,
            startRate: 1.05,
            endRate: 1.0
        ))
        XCTAssertTrue(deckB.filterPoints.isEmpty)
        let ended = context.player.transitionDiagnostics
        XCTAssertEqual(ended?.isActive, false)
        XCTAssertEqual(ended?.completed, true)
        XCTAssertEqual(ended?.restoredToUnity, false)
        XCTAssertEqual(ended?.rateRecoveryDuration ?? -1, 2, accuracy: 1e-12)
        XCTAssertEqual(ended?.rateRecoveryEndBusFrame, 32_000)
        XCTAssertEqual(ended?.filterSweepApplied, true)
        XCTAssertNil(context.player.stagedBeatMatchPlan)

        context.bus.renderedFrames = 31_500
        deckB.advance(to: 7_500)
        context.player.tick()
        XCTAssertEqual(deckB.playbackRate, 1.05, accuracy: 1e-6)
        XCTAssertNotNil(deckB.playbackRateRamp)
        XCTAssertEqual(context.player.transitionDiagnostics?.restoredToUnity, false)

        context.bus.renderedFrames = 32_000
        deckB.advance(to: 8_000)
        context.player.tick()
        XCTAssertEqual(deckB.playbackRate, 1, accuracy: 1e-6)
        XCTAssertNil(deckB.playbackRateRamp)
        let completed = context.player.transitionDiagnostics
        XCTAssertEqual(completed?.isActive, false)
        XCTAssertEqual(completed?.completed, true)
        XCTAssertEqual(completed?.restoredToUnity, true)
        XCTAssertEqual(completed?.rateRecoveryDuration ?? -1, 2, accuracy: 1e-12)
        XCTAssertEqual(completed?.rateRecoveryEndBusFrame, 32_000)
        XCTAssertEqual(completed?.filterSweepApplied, true)
    }

    func testRateRecoveryInvalidCoverageFallsBackToAbruptRestore() {
        let context = makePlayer()
        let deckA = context.bus.decks[0]
        let deckB = context.bus.decks[1]
        startPlaying(makeEntry("a"), on: deckA, player: context.player, duration: 30)
        let beatPlan = makeRecoveryBeatMatchPlan(recoveryDuration: 2)
        context.player.replaceUpcoming([makeEntry("b")], beatMatchPlan: beatPlan)
        // Plan was computed for incomingDuration 20 s, but the actual deck is
        // too short for fade (6.3 s) + recovery (2.05 s) media.
        deckB.completeReady(duration: 7)

        context.bus.renderedFrames = 23_850
        deckA.advance(to: 23_850)
        context.player.tick()
        XCTAssertNotNil(context.player.transition)
        XCTAssertEqual(deckB.playbackRate, 1.05, accuracy: 1e-6)
        XCTAssertNil(deckB.playbackRateRamp)
        XCTAssertEqual(
            deckB.playbackRateSteps,
            [DeckPlaybackRatePoint(busFrame: 30_000, rate: 1.0)]
        )
        let active = context.player.transitionDiagnostics
        XCTAssertNil(active?.rateRecoveryDuration)
        XCTAssertNil(active?.rateRecoveryEndBusFrame)
        XCTAssertEqual(active?.rateRestoreBusFrame, 30_000)

        context.bus.renderedFrames = 30_000
        deckB.advance(to: 6_000)
        context.player.tick()
        XCTAssertNil(context.player.transition)
        XCTAssertEqual(deckB.playbackRate, 1)
        XCTAssertTrue(deckB.playbackRateSteps.isEmpty)
        let ended = context.player.transitionDiagnostics
        XCTAssertEqual(ended?.completed, true)
        XCTAssertEqual(ended?.restoredToUnity, true)
        XCTAssertNil(ended?.rateRecoveryDuration)
        XCTAssertNil(ended?.rateRecoveryEndBusFrame)
    }

    func testRateRecoveryCancelledBySeekAndResetPaths() {
        let context = makePlayer()
        let deckA = context.bus.decks[0]
        let deckB = context.bus.decks[1]
        startPlaying(makeEntry("a"), on: deckA, player: context.player, duration: 30)
        let beatPlan = makeRecoveryBeatMatchPlan(recoveryDuration: 2)
        context.player.replaceUpcoming([makeEntry("b")], beatMatchPlan: beatPlan)
        deckB.completeReady(duration: 20)
        context.bus.renderedFrames = 23_850
        deckA.advance(to: 23_850)
        context.player.tick()
        context.bus.renderedFrames = 30_000
        deckB.advance(to: 6_000)
        context.player.tick()
        XCTAssertNotNil(deckB.playbackRateRamp)
        XCTAssertEqual(context.player.transitionDiagnostics?.restoredToUnity, false)

        context.player.seek(to: 5)
        XCTAssertEqual(deckB.playbackRate, 1)
        XCTAssertNil(deckB.playbackRateRamp)
        XCTAssertEqual(context.player.transitionDiagnostics?.restoredToUnity, true)
        XCTAssertEqual(context.player.transitionDiagnostics?.rateRecoveryDuration ?? -1, 2, accuracy: 1e-12)

        // Session reset also clears a pending recovery and diagnostics.
        let resetContext = makePlayer()
        let resetA = resetContext.bus.decks[0]
        let resetB = resetContext.bus.decks[1]
        startPlaying(makeEntry("a"), on: resetA, player: resetContext.player, duration: 30)
        resetContext.player.replaceUpcoming(
            [makeEntry("b")],
            beatMatchPlan: beatPlan
        )
        resetB.completeReady(duration: 20)
        resetContext.bus.renderedFrames = 23_850
        resetA.advance(to: 23_850)
        resetContext.player.tick()
        resetContext.bus.renderedFrames = 30_000
        resetB.advance(to: 6_000)
        resetContext.player.tick()
        XCTAssertNotNil(resetB.playbackRateRamp)
        resetContext.player.play(makeEntry("c"))
        XCTAssertNil(resetB.playbackRateRamp)
        XCTAssertNil(resetContext.player.transitionDiagnostics)
    }

    // MARK: - Beat-match plan application

    func testBeatMatchPlanSchedulesIncomingRateAndRestore() {
        let context = makePlayer()
        let deckA = context.bus.decks[0]
        let deckB = context.bus.decks[1]
        var beganDiagnostics: DabMixTransitionDiagnostics?
        var endedDiagnostics: DabMixTransitionDiagnostics?
        context.delegate.onEvent = { player, event in
            switch event {
            case .transitionBegan:
                beganDiagnostics = player.transitionDiagnostics
            case .transitionEnded:
                endedDiagnostics = player.transitionDiagnostics
            default:
                break
            }
        }
        startPlaying(makeEntry("a"), on: deckA, player: context.player, duration: 30)
        let plan = makeBeatMatchPlan(
            outgoingDuration: 30,
            incomingDuration: 20,
            outgoingBPM: 120,
            incomingBPM: 120 / 1.05
        )
        XCTAssertEqual(plan.strategy, .beatMatchedCrossfade)
        XCTAssertEqual(plan.outgoingPlaybackRate, 1.0)
        XCTAssertEqual(plan.incomingPlaybackRate ?? -1, 1.05, accuracy: 1e-12)
        XCTAssertEqual(plan.startTime, 24)

        context.player.replaceUpcoming(
            [makeEntry("b")],
            beatMatchPlan: plan
        )
        XCTAssertEqual(deckB.state, .loading(entryID: "b"))
        deckB.completeReady(duration: 20)

        context.bus.renderedFrames = 23_850
        deckA.advance(to: 23_850)
        context.player.tick()
        XCTAssertNotNil(context.player.transition)
        XCTAssertEqual(context.player.transition?.startBusFrame, 24_000)
        XCTAssertEqual(context.player.transition?.fadeFrames, 6_000)
        XCTAssertEqual(context.player.transition?.endBusFrame, 30_000)
        XCTAssertEqual(context.player.transition?.incomingPlaybackRate ?? -1, 1.05, accuracy: 1e-12)
        XCTAssertEqual(deckB.playbackRate, Float(1.05), accuracy: 1e-6)
        XCTAssertEqual(
            deckB.playbackRateSteps,
            [DeckPlaybackRatePoint(busFrame: 30_000, rate: 1.0)]
        )
        XCTAssertEqual(deckA.playbackRate, 1)
        XCTAssertTrue(deckA.playbackRateSteps.isEmpty)
        XCTAssertEqual(deckB.startBusFrames, [24_000])
        XCTAssertTrue(context.delegate.events.contains(.transitionBegan(
            fromEntryID: "a",
            toEntryID: "b",
            duration: 6
        )))
        XCTAssertEqual(beganDiagnostics?.fromEntryID, "a")
        XCTAssertEqual(beganDiagnostics?.toEntryID, "b")
        XCTAssertEqual(beganDiagnostics?.incomingPlaybackRate ?? -1, 1.05, accuracy: 1e-12)
        XCTAssertEqual(beganDiagnostics?.startBusFrame, 24_000)
        XCTAssertEqual(beganDiagnostics?.endBusFrame, 30_000)
        XCTAssertEqual(beganDiagnostics?.rateRestoreBusFrame, 30_000)
        XCTAssertEqual(beganDiagnostics?.isActive, true)
        XCTAssertNil(beganDiagnostics?.completed)
        XCTAssertEqual(beganDiagnostics?.restoredToUnity, false)
        XCTAssertEqual(context.player.transitionDiagnostics, beganDiagnostics)
        XCTAssertNil(context.player.stagedBeatMatchPlan)

        context.bus.renderedFrames = 30_000
        deckB.advance(to: 6_000)
        context.player.tick()
        XCTAssertNil(context.player.transition)
        XCTAssertEqual(deckB.playbackRate, 1)
        XCTAssertTrue(deckB.playbackRateSteps.isEmpty)
        XCTAssertEqual(deckA.playbackRate, 1)
        XCTAssertTrue(context.delegate.events.contains(.transitionEnded(
            fromEntryID: "a",
            toEntryID: "b",
            completed: true
        )))
        XCTAssertEqual(endedDiagnostics?.incomingPlaybackRate ?? -1, 1.05, accuracy: 1e-12)
        XCTAssertEqual(endedDiagnostics?.rateRestoreBusFrame, 30_000)
        XCTAssertEqual(endedDiagnostics?.isActive, false)
        XCTAssertEqual(endedDiagnostics?.completed, true)
        XCTAssertEqual(endedDiagnostics?.restoredToUnity, true)
        XCTAssertEqual(context.player.transitionDiagnostics, endedDiagnostics)
    }

    func testTransitionDiagnosticsForAutoMixCancellationAndSessionReset() {
        let context = makePlayer(crossfadeSeconds: 6)
        let deckA = context.bus.decks[0]
        let deckB = context.bus.decks[1]
        startPlaying(makeEntry("a"), on: deckA, player: context.player, duration: 30)
        let plan = makeAutoMixPlan(
            outgoingDuration: 30,
            beatTimes: [24],
            configuredSeconds: 6
        )
        XCTAssertEqual(plan.strategy, .beatAlignedCrossfade)
        context.player.replaceUpcoming([makeEntry("b")], autoMixPlan: plan)
        deckB.completeReady(duration: 20)

        context.bus.renderedFrames = 23_850
        deckA.advance(to: 23_850)
        context.player.tick()
        let active = context.player.transitionDiagnostics
        XCTAssertEqual(active?.fromEntryID, "a")
        XCTAssertEqual(active?.toEntryID, "b")
        XCTAssertNil(active?.incomingPlaybackRate)
        XCTAssertEqual(active?.startBusFrame, 24_000)
        XCTAssertEqual(active?.endBusFrame, 30_000)
        XCTAssertNil(active?.rateRestoreBusFrame)
        XCTAssertEqual(active?.isActive, true)
        XCTAssertNil(active?.completed)
        XCTAssertEqual(active?.restoredToUnity, false)

        context.player.seek(to: 5)
        let cancelled = context.player.transitionDiagnostics
        XCTAssertEqual(cancelled?.fromEntryID, "a")
        XCTAssertEqual(cancelled?.toEntryID, "b")
        XCTAssertNil(cancelled?.incomingPlaybackRate)
        XCTAssertNil(cancelled?.rateRestoreBusFrame)
        XCTAssertEqual(cancelled?.isActive, false)
        XCTAssertEqual(cancelled?.completed, false)
        XCTAssertEqual(cancelled?.restoredToUnity, true)
        XCTAssertEqual(deckB.playbackRate, 1)
        XCTAssertTrue(deckB.playbackRateSteps.isEmpty)

        context.player.play(makeEntry("c"))
        XCTAssertNil(context.player.transitionDiagnostics)
    }

    func testBeatMatchPlanCoverageFailureUsesLayeredAutoMixFallback() {
        let context = makePlayer()
        let deckA = context.bus.decks[0]
        let deckB = context.bus.decks[1]
        startPlaying(makeEntry("a"), on: deckA, player: context.player, duration: 30)
        let plan = makeBeatMatchPlan(
            outgoingDuration: 30,
            incomingDuration: 20,
            outgoingBPM: 120,
            incomingBPM: 120 / 1.05
        )
        XCTAssertEqual(plan.strategy, .beatMatchedCrossfade)
        XCTAssertEqual(plan.fallbackPlan.strategy, .beatAlignedCrossfade)

        context.player.replaceUpcoming(
            [makeEntry("b")],
            beatMatchPlan: plan
        )
        // Actual incoming media is too short for rate * fade coverage.
        deckB.completeReady(duration: 5)
        context.bus.renderedFrames = 23_850
        deckA.advance(to: 23_850)
        context.player.tick()
        XCTAssertEqual(context.player.transition?.startBusFrame, 24_000)
        XCTAssertEqual(context.player.transition?.fadeFrames, 5_000)
        XCTAssertNil(context.player.transition?.incomingPlaybackRate)
        XCTAssertEqual(deckB.playbackRate, 1)
        XCTAssertTrue(deckB.playbackRateSteps.isEmpty)
        XCTAssertEqual(deckB.startBusFrames, [24_000])
    }

    func testBeatMatchPlanFallbackStrategyAndStaleProvenance() {
        let fallbackContext = makePlayer()
        let fallbackA = fallbackContext.bus.decks[0]
        let fallbackB = fallbackContext.bus.decks[1]
        startPlaying(makeEntry("a"), on: fallbackA, player: fallbackContext.player, duration: 30)
        let fallbackPlan = makeBeatMatchPlan(
            outgoingDuration: 30,
            incomingDuration: nil
        )
        XCTAssertEqual(fallbackPlan.strategy, .fallback)
        XCTAssertEqual(fallbackPlan.fallbackReason, .unsupportedIncomingDuration)
        XCTAssertEqual(fallbackPlan.fallbackPlan.strategy, .beatAlignedCrossfade)
        fallbackContext.player.replaceUpcoming(
            [makeEntry("b")],
            beatMatchPlan: fallbackPlan
        )
        fallbackB.completeReady(duration: 20)
        fallbackContext.bus.renderedFrames = 23_850
        fallbackA.advance(to: 23_850)
        fallbackContext.player.tick()
        XCTAssertEqual(fallbackContext.player.transition?.startBusFrame, 24_000)
        XCTAssertEqual(fallbackContext.player.transition?.fadeFrames, 6_000)
        XCTAssertNil(fallbackContext.player.transition?.incomingPlaybackRate)
        XCTAssertEqual(fallbackB.playbackRate, 1)
        XCTAssertTrue(fallbackB.playbackRateSteps.isEmpty)

        let staleContext = makePlayer()
        let staleA = staleContext.bus.decks[0]
        let staleB = staleContext.bus.decks[1]
        startPlaying(makeEntry("a"), on: staleA, player: staleContext.player, duration: 30)
        let accepted = makeBeatMatchPlan(
            outgoingDuration: 30,
            incomingDuration: 20,
            outgoingBPM: 120,
            incomingBPM: 120 / 1.05
        )
        let staleAutoMix = AutoMixPlan(
            strategy: .beatAlignedCrossfade,
            crossfadeSeconds: 6,
            startTime: 24,
            duration: 6,
            confidence: 1,
            fallbackReason: nil,
            outgoingAlgorithmVersion: "0",
            incomingAlgorithmVersion: TrackAnalysisAlgorithm.version
        )
        let stalePlan = BeatMatchPlan(
            strategy: .beatMatchedCrossfade,
            outgoingPlaybackRate: 1.0,
            incomingPlaybackRate: accepted.incomingPlaybackRate,
            startTime: 24,
            duration: 6,
            confidence: 1,
            fallbackReason: nil,
            fallbackPlan: staleAutoMix
        )
        staleContext.player.replaceUpcoming(
            [makeEntry("b")],
            beatMatchPlan: stalePlan
        )
        staleB.completeReady(duration: 20)
        staleContext.bus.renderedFrames = 23_850
        staleA.advance(to: 23_850)
        staleContext.player.tick()
        XCTAssertEqual(staleContext.player.transition?.startBusFrame, 24_000)
        XCTAssertEqual(staleContext.player.transition?.fadeFrames, 6_000)
        XCTAssertNil(staleContext.player.transition?.incomingPlaybackRate)
        XCTAssertEqual(staleB.playbackRate, 1)
        XCTAssertTrue(staleB.playbackRateSteps.isEmpty)
    }

    // MARK: - Fallbacks

    func testShortTrackFallsBackToGaplessHandoffAtEnd() {
        let context = makePlayer()
        let deckA = context.bus.decks[0]
        let deckB = context.bus.decks[1]
        let entryA = makeEntry("a")
        let entryB = makeEntry("b")
        startPlaying(entryA, on: deckA, player: context.player, duration: 4)
        preload(entryB, on: deckB, player: context.player, duration: 20)

        context.bus.renderedFrames = 3_500
        deckA.advance(to: 3_500)
        context.player.tick()
        XCTAssertNil(context.player.transition)
        XCTAssertEqual(context.player.currentEntry?.id, "a")
        XCTAssertEqual(deckB.startBusFrames, [4_000])
        XCTAssertEqual(deckB.gainEnvelope?.points, [DeckGainPoint(frame: 0, gain: 1)])

        deckA.finishTrack()
        XCTAssertEqual(context.player.currentEntry?.id, "b")
        XCTAssertEqual(context.player.state, .playing(entryID: "b"))
        XCTAssertNil(context.player.transition)
        XCTAssertEqual(deckB.startBusFrames, [4_000])
        XCTAssertFalse(context.delegate.events.contains(.transitionBegan(
            fromEntryID: "a",
            toEntryID: "b",
            duration: 6
        )))
        XCTAssertFalse(context.delegate.events.contains(.queueEnded))
    }

    func testUnknownDurationFallsBackToGaplessHandoff() {
        let context = makePlayer()
        let deckA = context.bus.decks[0]
        let deckB = context.bus.decks[1]
        let entryA = makeEntry("a")
        let entryB = makeEntry("b")
        startPlaying(entryA, on: deckA, player: context.player, duration: 0)
        deckA.isSeekable = false
        preload(entryB, on: deckB, player: context.player, duration: 20)

        context.bus.renderedFrames = 1_000
        deckA.advance(to: 1_000)
        context.player.tick()
        XCTAssertNil(context.player.transition)

        deckA.finishTrack()
        XCTAssertEqual(context.player.currentEntry?.id, "b")
        XCTAssertEqual(context.player.state, .playing(entryID: "b"))
    }

    func testFailedPreloadFallsBackToStartingUpcomingAtEnd() {
        let context = makePlayer()
        let deckA = context.bus.decks[0]
        let deckB = context.bus.decks[1]
        let entryA = makeEntry("a")
        let entryB = makeEntry("b")
        startPlaying(entryA, on: deckA, player: context.player, duration: 30)
        context.player.replaceUpcoming([entryB])
        XCTAssertEqual(deckB.state, .loading(entryID: "b"))
        let failure = PlayerError(code: .network, message: "offline")
        deckB.fail(failure)
        XCTAssertFalse(context.delegate.events.contains(.stateChanged(
            .failed(entryID: "b", error: failure)
        )))
        let preloadFailures = context.delegate.events.filter { event in
            if case .preloadFailed = event { return true }
            return false
        }
        XCTAssertEqual(preloadFailures, [
            .preloadFailed(entryID: "b", error: failure)
        ])

        deckA.finishTrack()
        XCTAssertEqual(context.player.state, .loading(entryID: "b"))
        XCTAssertEqual(deckB.playedEntries.map(\.id), ["b"])
        deckB.completeStartup(duration: 20)
        XCTAssertEqual(context.player.currentEntry?.id, "b")
        XCTAssertEqual(context.player.state, .playing(entryID: "b"))
    }

    func testNoUpcomingEndsPlaybackWithQueueEnded() {
        let context = makePlayer()
        let deckA = context.bus.decks[0]
        startPlaying(makeEntry("a"), on: deckA, player: context.player, duration: 30)

        deckA.finishTrack()
        XCTAssertTrue(context.delegate.events.contains(.queueEnded))
        XCTAssertTrue(context.delegate.events.contains(.stateChanged(.stopped)))
        XCTAssertTrue(context.delegate.events.contains(.currentEntryChanged(entryID: nil)))
        XCTAssertEqual(context.player.state, .stopped)
        XCTAssertNil(context.player.currentEntry)
    }

    // MARK: - Transport during transition

    func testPauseAndResumeFreezeBothDecksDuringTransition() {
        let context = makePlayer()
        let deckA = context.bus.decks[0]
        let deckB = context.bus.decks[1]
        startCrossfade(context, from: deckA, onB: deckB)
        let outgoingEnvelope = deckA.gainEnvelope
        let incomingEnvelope = deckB.gainEnvelope

        context.player.pause()
        XCTAssertEqual(context.player.state, .paused(entryID: "b"))
        XCTAssertEqual(deckA.pauseCount, 1)
        XCTAssertEqual(deckB.pauseCount, 1)
        XCTAssertEqual(deckA.gainEnvelope, outgoingEnvelope)
        XCTAssertEqual(deckB.gainEnvelope, incomingEnvelope)

        context.player.resume()
        XCTAssertEqual(context.player.state, .playing(entryID: "b"))
        XCTAssertEqual(deckA.resumeCount, 1)
        XCTAssertEqual(deckB.resumeCount, 1)
        XCTAssertEqual(deckA.gainEnvelope, outgoingEnvelope)
        XCTAssertEqual(deckB.gainEnvelope, incomingEnvelope)
    }

    func testSeekDuringCrossfadeCancelsTransitionAndClearsEnvelopes() {
        let context = makePlayer()
        let deckA = context.bus.decks[0]
        let deckB = context.bus.decks[1]
        startCrossfade(context, from: deckA, onB: deckB)

        context.player.seek(to: 10)
        XCTAssertNil(context.player.transition)
        XCTAssertEqual(deckB.seekTimes, [10])
        XCTAssertNil(deckB.gainEnvelope)
        XCTAssertEqual(deckB.gain, 1)
        XCTAssertNil(deckA.gainEnvelope)
        XCTAssertGreaterThanOrEqual(deckA.stopCount, 1)
        XCTAssertTrue(context.delegate.events.contains(.transitionEnded(
            fromEntryID: "a",
            toEntryID: "b",
            completed: false
        )))
    }

    func testStopClearsDecksAndEmitsStopped() {
        let context = makePlayer()
        let deckA = context.bus.decks[0]
        let deckB = context.bus.decks[1]
        let entryA = makeEntry("a")
        let entryB = makeEntry("b")
        startPlaying(entryA, on: deckA, player: context.player, duration: 30)
        preload(entryB, on: deckB, player: context.player, duration: 20)

        context.player.stop(clearQueue: true)
        XCTAssertEqual(context.player.state, .stopped)
        XCTAssertNil(context.player.currentEntry)
        XCTAssertTrue(context.delegate.events.contains(.stateChanged(.stopped)))
        XCTAssertTrue(context.delegate.events.contains(.currentEntryChanged(entryID: nil)))
        XCTAssertGreaterThanOrEqual(deckA.unloadCount, 1)
        XCTAssertGreaterThanOrEqual(deckB.unloadCount, 1)
        XCTAssertNil(deckA.gainEnvelope)
        XCTAssertNil(deckB.gainEnvelope)
    }

    func testUpcomingSetAtTransitionStartPreloadsAfterTransitionEnds() {
        let context = makePlayer()
        let deckA = context.bus.decks[0]
        let deckB = context.bus.decks[1]
        let entryC = makeEntry("c")
        context.delegate.onEvent = { player, event in
            if event == .currentEntryChanged(entryID: "b") {
                player.replaceUpcoming([entryC])
            }
        }

        startCrossfade(context, from: deckA, onB: deckB)
        XCTAssertEqual(context.player.pendingUpcoming?.id, "c")
        // Both decks are busy during the fade, so C waits for the outgoing deck.
        XCTAssertEqual(deckA.preparedEntries.map(\.id), [])

        context.bus.renderedFrames = 30_000
        deckB.advance(to: 6_000)
        context.player.tick()
        XCTAssertEqual(deckA.preparedEntries.map(\.id), ["c"])
        XCTAssertEqual(deckA.state, .loading(entryID: "c"))
    }

    // MARK: - Tick loop lifecycle

    func testTickLoopStartsOnPlayStopsWhenQuiescentPausedAndRestartsOnResume() {
        let context = makeLivePlayer()
        let deckA = context.bus.decks[0]
        let player = context.player
        XCTAssertFalse(player.isTickLoopRunning)

        player.play(makeEntry("a"))
        XCTAssertTrue(player.isTickLoopRunning)

        deckA.completeStartup(duration: 30)
        XCTAssertEqual(player.state, .playing(entryID: "a"))
        XCTAssertTrue(player.isTickLoopRunning)

        player.pause()
        XCTAssertEqual(player.state, .paused(entryID: "a"))
        XCTAssertFalse(player.isTickLoopRunning)

        player.resume()
        XCTAssertEqual(player.state, .playing(entryID: "a"))
        XCTAssertTrue(player.isTickLoopRunning)

        player.stop()
        XCTAssertEqual(player.state, .stopped)
        XCTAssertFalse(player.isTickLoopRunning)
    }

    func testTickLoopStopsAtNaturalEndWithNoUpcoming() {
        let context = makeLivePlayer()
        let deckA = context.bus.decks[0]
        let player = context.player
        player.play(makeEntry("a"))
        deckA.completeStartup(duration: 30)
        XCTAssertTrue(player.isTickLoopRunning)

        deckA.finishTrack()
        XCTAssertEqual(player.state, .stopped)
        XCTAssertFalse(player.isTickLoopRunning)
    }

    func testPauseDuringCrossfadeReconcilesEndThenStopsTickLoop() {
        let context = makeLivePlayer()
        let deckA = context.bus.decks[0]
        let deckB = context.bus.decks[1]
        let player = context.player
        startCrossfade(context, from: deckA, onB: deckB)
        XCTAssertNotNil(player.transition)
        XCTAssertTrue(player.isTickLoopRunning)

        player.pause()
        XCTAssertEqual(player.state, .paused(entryID: "b"))
        XCTAssertNotNil(player.transition)
        XCTAssertTrue(player.isTickLoopRunning)

        guard let endFrame = player.transition?.endBusFrame else {
            XCTFail("Expected active transition")
            return
        }
        context.bus.renderedFrames = endFrame
        player.tick()

        XCTAssertNil(player.transition)
        XCTAssertTrue(context.delegate.events.contains(.transitionEnded(
            fromEntryID: "a",
            toEntryID: "b",
            completed: true
        )))
        XCTAssertEqual(player.state, .paused(entryID: "b"))
        XCTAssertFalse(player.isTickLoopRunning)
    }

    func testPauseDuringRateRecoverySettlesThenStopsTickLoop() {
        let context = makeLivePlayer()
        let deckA = context.bus.decks[0]
        let deckB = context.bus.decks[1]
        let player = context.player
        startPlaying(makeEntry("a"), on: deckA, player: player, duration: 30)
        let beatPlan = makeRecoveryBeatMatchPlan(recoveryDuration: 2)
        player.replaceUpcoming([makeEntry("b")], beatMatchPlan: beatPlan)
        deckB.completeReady(duration: 20)

        context.bus.renderedFrames = 23_850
        deckA.advance(to: 23_850)
        player.tick()
        context.bus.renderedFrames = 30_000
        deckB.advance(to: 6_000)
        player.tick()
        XCTAssertNil(player.transition)
        XCTAssertNotNil(player.rateRecovery)
        XCTAssertEqual(player.transitionDiagnostics?.restoredToUnity, false)

        player.pause()
        XCTAssertEqual(player.state, .paused(entryID: "b"))
        XCTAssertTrue(player.isTickLoopRunning)

        context.bus.renderedFrames = 32_000
        deckB.advance(to: 8_000)
        player.tick()
        XCTAssertNil(player.rateRecovery)
        XCTAssertEqual(deckB.playbackRate, 1)
        XCTAssertEqual(player.transitionDiagnostics?.restoredToUnity, true)
        XCTAssertEqual(player.state, .paused(entryID: "b"))
        XCTAssertFalse(player.isTickLoopRunning)
    }

    func testPausedReplaceUpcomingSchedulesCrossfadeAfterResume() {
        let context = makeLivePlayer()
        let deckA = context.bus.decks[0]
        let deckB = context.bus.decks[1]
        let player = context.player
        player.play(makeEntry("a"))
        deckA.completeStartup(duration: 30)
        player.pause()
        XCTAssertFalse(player.isTickLoopRunning)

        player.replaceUpcoming([makeEntry("b")])
        XCTAssertEqual(deckB.state, .loading(entryID: "b"))
        deckB.completeReady(duration: 20)
        XCTAssertEqual(deckB.state, .ready(entryID: "b"))
        XCTAssertFalse(player.isTickLoopRunning)

        player.resume()
        XCTAssertTrue(player.isTickLoopRunning)
        let startFrame = Int64((30 - Double(player.crossfadeSeconds)) * sampleRate)
        let lead = Int64((DabMixPlayer.crossfadeScheduleLeadSeconds * sampleRate).rounded(.up))
        let triggerFrame = startFrame - lead
        context.bus.renderedFrames = triggerFrame
        deckA.advance(to: triggerFrame)
        player.tick()

        XCTAssertNotNil(player.transition)
        XCTAssertEqual(player.currentEntry?.id, "b")
        XCTAssertEqual(deckB.startBusFrames, [Int64(startFrame)])
        player.stop()
    }

    func testPausedReplaceUpcomingSchedulesGaplessHandoffAfterResume() {
        let context = makeLivePlayer()
        let deckA = context.bus.decks[0]
        let deckB = context.bus.decks[1]
        let player = context.player
        player.play(makeEntry("a"))
        deckA.completeStartup(duration: 4)
        player.pause()
        XCTAssertFalse(player.isTickLoopRunning)

        player.replaceUpcoming([makeEntry("b")])
        deckB.completeReady(duration: 20)
        XCTAssertFalse(player.isTickLoopRunning)

        player.resume()
        XCTAssertTrue(player.isTickLoopRunning)
        context.bus.renderedFrames = 3_500
        deckA.advance(to: 3_500)
        player.tick()

        XCTAssertNil(player.transition)
        XCTAssertEqual(deckB.startBusFrames, [4_000])
        XCTAssertEqual(deckB.gainEnvelope?.points, [DeckGainPoint(frame: 0, gain: 1)])
        player.stop()
    }

    func testManualTickingNeverCreatesLiveTask() {
        let context = makePlayer()
        let deckA = context.bus.decks[0]
        let deckB = context.bus.decks[1]
        XCTAssertFalse(context.player.isTickLoopRunning)

        startCrossfade(context, from: deckA, onB: deckB)
        XCTAssertNotNil(context.player.transition)
        XCTAssertFalse(context.player.isTickLoopRunning)

        context.player.pause()
        XCTAssertFalse(context.player.isTickLoopRunning)
        context.player.resume()
        XCTAssertFalse(context.player.isTickLoopRunning)
        context.player.stop()
        XCTAssertFalse(context.player.isTickLoopRunning)
    }

    func testProbePCMEntryForwardsThroughBusWithoutChangingPlayback() async throws {
        let context = makePlayer()
        let expected = DabPCMSourceInfo(isFinite: false, isSeekable: false, duration: nil)
        context.bus.probeResult = expected
        let entry = makeEntry("probe-target")
        let info = try await context.player.probePCMEntry(entry)
        XCTAssertEqual(info, expected)
        XCTAssertEqual(context.bus.probedEntryIDs, ["probe-target"])
        XCTAssertEqual(context.player.state, .idle)
        XCTAssertNil(context.player.currentEntry)
    }

    func testVolumeRoutesToSharedBusAndClamps() {
        let context = makePlayer()
        context.player.volume = 0.5
        XCTAssertEqual(context.bus.volume, 0.5, accuracy: 0.0001)
        context.player.volume = 2
        XCTAssertEqual(context.bus.volume, 1, accuracy: 0.0001)
        context.player.volume = -1
        XCTAssertEqual(context.bus.volume, 0, accuracy: 0.0001)
    }

    func testEqualizerRoutesToSharedBusAndClamps() {
        let context = makePlayer()
        let bands = (0..<20).map { index in
            EqualizerBand(frequency: Float(100 + index * 500), gain: 3)
        }
        context.player.equalizerBands = bands
        XCTAssertEqual(context.player.equalizerBands.count, 16)
        XCTAssertEqual(context.bus.equalizerBands.count, 16)
        XCTAssertEqual(context.bus.equalizerBands.first?.frequency, 100)
        XCTAssertEqual(context.bus.equalizerBands.last?.frequency, 7_600)

        context.player.equalizerPreampGain = -6
        XCTAssertEqual(context.player.equalizerPreampGain, -6)
        XCTAssertEqual(context.bus.equalizerPreampGain, -6)
        context.player.equalizerPreampGain = 100
        XCTAssertEqual(context.player.equalizerPreampGain, 24)
        XCTAssertEqual(context.bus.equalizerPreampGain, 24)
        context.player.equalizerPreampGain = -100
        XCTAssertEqual(context.player.equalizerPreampGain, -24)
        XCTAssertEqual(context.bus.equalizerPreampGain, -24)
        context.player.equalizerPreampGain = .nan
        XCTAssertEqual(context.player.equalizerPreampGain, 0)
        XCTAssertEqual(context.bus.equalizerPreampGain, 0)

        context.player.equalizerBands = []
        XCTAssertEqual(context.player.equalizerBands, [])
        XCTAssertEqual(context.bus.equalizerBands, [])
    }
}
