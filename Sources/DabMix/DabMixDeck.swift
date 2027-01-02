import DabPlayer
import Foundation

/// The deck surface DabMix needs. Production wraps a `DabDeck` from one shared
/// `DabMixer`; tests substitute a deterministic fake.
@MainActor
protocol DabMixDeck: AnyObject {
    var delegate: (any DabMixDeckDelegate)? { get set }
    var state: DeckState { get }
    var currentEntry: AudioEntry? { get }
    var currentTime: TimeInterval { get }
    var renderedFrame: Int64 { get }
    var duration: TimeInterval { get }
    var bufferedTime: TimeInterval? { get }
    var isSeekable: Bool { get }
    var lastSeekDiagnostics: SeekDiagnostics? { get }
    var gain: Float { get set }
    var playbackRate: Float { get set }
    var playbackRateSteps: [DeckPlaybackRatePoint] { get }
    var playbackRateRamp: DeckPlaybackRateRamp? { get }
    var filterPoints: [DeckFilterPoint] { get }

    func prepare(_ entry: AudioEntry, from time: TimeInterval)
    func play(_ entry: AudioEntry, from time: TimeInterval)
    func start()
    func start(atBusFrame frame: Int64)
    func setPlaybackRate(_ rate: Float, atBusFrame frame: Int64)
    func setPlaybackRateRamp(_ ramp: DeckPlaybackRateRamp)
    func clearPlaybackRateRamp()
    func setFilterPoints(_ points: [DeckFilterPoint])
    func clearFilterPoints()
    func resume()
    func pause()
    func stop()
    func unload()
    func seek(to time: TimeInterval)
    func setGainEnvelope(_ envelope: DeckGainEnvelope?)
    func clock() -> PlayerClock?
}

@MainActor
protocol DabMixDeckDelegate: AnyObject {
    func deck(_ deck: any DabMixDeck, didEmit event: DeckEvent)
}

extension DabMixDeck {
    func prepare(_ entry: AudioEntry) {
        prepare(entry, from: 0)
    }
}

/// Shared mixer/bus surface, satisfied by `DabMixerBus` in production and by a
/// deterministic fake in tests.
@MainActor
protocol DabMixBus: AnyObject {
    var volume: Float { get set }
    var equalizerBands: [EqualizerBand] { get set }
    var equalizerPreampGain: Float { get set }
    var renderedFrames: Int64 { get }
    var sampleRate: Double { get }
    func makeDeck(id: String) -> (any DabMixDeck)?
    func makePCMReader(
        for entry: AudioEntry,
        options: DabPCMReaderOptions
    ) -> DabPCMReader
    func probePCMEntry(_ entry: AudioEntry) async throws -> DabPCMSourceInfo
}

extension DabMixBus {
    func makePCMReader(
        for entry: AudioEntry,
        options: DabPCMReaderOptions
    ) -> DabPCMReader {
        DabPCMReader.open(entry: entry, options: options)
    }

    func probePCMEntry(_ entry: AudioEntry) async throws -> DabPCMSourceInfo {
        try await DabPCMReader.probe(entry: entry)
    }
}

/// Production bus: one `DabMixer` and its shared output mix graph.
@MainActor
final class DabMixerBus: DabMixBus, DabMixerDelegate {
    let mixer: DabMixer
    private var adapters: [String: DabMixerDeck] = [:]

    init(
        configuration: DabPlayerConfiguration,
        renderingMode: DabMixerRenderingMode = .realtime,
        declickFrameCount: Int = 64
    ) {
        let mixer = DabMixer(
            configuration: configuration,
            renderingMode: renderingMode,
            maximumDeckCount: 2,
            declickFrameCount: declickFrameCount
        )
        self.mixer = mixer
        mixer.delegate = self
    }

    var volume: Float {
        get { mixer.volume }
        set { mixer.volume = newValue }
    }

    var equalizerBands: [EqualizerBand] {
        get { mixer.equalizerBands }
        set { mixer.equalizerBands = newValue }
    }

    var equalizerPreampGain: Float {
        get { mixer.equalizerPreampGain }
        set { mixer.equalizerPreampGain = newValue }
    }

    var renderedFrames: Int64 { mixer.renderedFrames }
    var sampleRate: Double { mixer.sampleRate }

    func makeDeck(id: String) -> (any DabMixDeck)? {
        guard let deck = mixer.makeDeck(id: DeckID(id)) else { return nil }
        let adapter = DabMixerDeck(deck: deck)
        adapters[id] = adapter
        return adapter
    }

    func makePCMReader(
        for entry: AudioEntry,
        options: DabPCMReaderOptions
    ) -> DabPCMReader {
        mixer.makePCMReader(for: entry, options: options)
    }

    func probePCMEntry(_ entry: AudioEntry) async throws -> DabPCMSourceInfo {
        try await mixer.probePCMEntry(entry)
    }

    func dabMixer(_ mixer: DabMixer, deckID: DeckID, didEmit event: DeckEvent) {
        adapters[deckID.rawValue]?.forward(event)
    }
}

/// Adapts one public `DabDeck` to DabMix's internal deck protocol.
@MainActor
final class DabMixerDeck: DabMixDeck {
    private let deck: DabDeck
    weak var delegate: (any DabMixDeckDelegate)?

    init(deck: DabDeck) {
        self.deck = deck
    }

    func forward(_ event: DeckEvent) {
        delegate?.deck(self, didEmit: event)
    }

    var state: DeckState { deck.state }
    var currentEntry: AudioEntry? { deck.currentEntry }
    var currentTime: TimeInterval { deck.currentTime }
    var renderedFrame: Int64 { deck.renderedFrame }
    var duration: TimeInterval { deck.duration }
    var bufferedTime: TimeInterval? { deck.bufferedTime }
    var isSeekable: Bool { deck.isSeekable }
    var lastSeekDiagnostics: SeekDiagnostics? { deck.lastSeekDiagnostics }

    var gain: Float {
        get { deck.gain }
        set { deck.gain = newValue }
    }

    var playbackRate: Float {
        get { deck.playbackRate }
        set { deck.playbackRate = newValue }
    }

    var playbackRateSteps: [DeckPlaybackRatePoint] {
        deck.playbackRateSteps
    }

    var playbackRateRamp: DeckPlaybackRateRamp? {
        deck.playbackRateRamp
    }

    var filterPoints: [DeckFilterPoint] {
        deck.filterPoints
    }

    func prepare(_ entry: AudioEntry, from time: TimeInterval) {
        deck.prepare(entry, from: time)
    }

    func play(_ entry: AudioEntry, from time: TimeInterval) {
        deck.play(entry, from: time)
    }

    func start() {
        deck.start()
    }

    func start(atBusFrame frame: Int64) {
        deck.start(atBusFrame: frame)
    }

    func setPlaybackRate(_ rate: Float, atBusFrame frame: Int64) {
        deck.setPlaybackRate(rate, atBusFrame: frame)
    }

    func setPlaybackRateRamp(_ ramp: DeckPlaybackRateRamp) {
        deck.setPlaybackRateRamp(ramp)
    }

    func clearPlaybackRateRamp() {
        deck.clearPlaybackRateRamp()
    }

    func setFilterPoints(_ points: [DeckFilterPoint]) {
        deck.setFilterPoints(points)
    }

    func clearFilterPoints() {
        deck.clearFilterPoints()
    }

    func resume() {
        deck.resume()
    }

    func pause() {
        deck.pause()
    }

    func stop() {
        deck.stop()
    }

    func unload() {
        deck.unload()
    }

    func seek(to time: TimeInterval) {
        deck.seek(to: time)
    }

    func setGainEnvelope(_ envelope: DeckGainEnvelope?) {
        deck.setGainEnvelope(envelope)
    }

    func clock() -> PlayerClock? {
        deck.clock()
    }
}
