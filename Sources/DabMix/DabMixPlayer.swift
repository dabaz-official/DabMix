import DabPlayer
import Foundation

/// Events emitted by ``DabMixPlayer`` on the main actor, in order.
public enum DabMixPlayerEvent: Sendable, Equatable {
    /// The logical playback state changed, following the active deck.
    case stateChanged(PlayerState)
    /// The logical current entry changed; `nil` means no logical entry.
    case currentEntryChanged(entryID: String?)
    /// Progress snapshot for the logical current entry.
    case progress(PlayerProgress)
    /// Playback ended naturally with no staged upcoming entry.
    case queueEnded
    /// A metadata snapshot for the logical current entry.
    case metadata([String: String])
    /// An upcoming entry's preload failed terminally while playback
    /// continued. Current playback is unaffected; at the active entry's end
    /// DabMix may still attempt a fresh start on the free deck.
    case preloadFailed(entryID: String, error: PlayerError)
    /// A silent active-entry preparation finished. The deck is buffered at
    /// the prepared position in the `.paused` state; `resume()` makes it
    /// audible immediately without resolving or buffering again.
    case prepared(entryID: String)
    /// A silent active-entry preparation failed before becoming audible.
    /// No `.stateChanged(.failed)` is emitted for this case; the host may
    /// retry by calling `prepare` or `play` again.
    case prepareFailed(entryID: String?, error: PlayerError)
    /// A crossfade schedule was installed and its logical current entry is now
    /// the incoming one. Events are emitted when the schedule is installed;
    /// emission can precede the audible fade start by an internal scheduling
    /// lead (currently about 0.15 s, not a fixed public timing guarantee).
    /// Synchronize audible timing with `clock()`/progress, not event wall time.
    case transitionBegan(
        fromEntryID: String,
        toEntryID: String,
        duration: TimeInterval
    )
    /// A crossfade ended or was cancelled. `completed` is true when the fade
    /// ran its full course. Reconciled on a player tick after the fade's end
    /// bus frame, so event wall time also includes tick/render-buffer slack.
    case transitionEnded(
        fromEntryID: String,
        toEntryID: String,
        completed: Bool
    )
}

/// Read-only diagnostic snapshot of a transition's scheduled deck-rate
/// application and restore.
///
/// This value reflects what ``DabMixPlayer`` scheduled on the shared mixer's
/// decks (the incoming deck's scalar playback rate and bus-frame restore step)
/// and its own lifecycle reset to `1.0`; it is not a hardware audio
/// measurement. ``DabMixPlayer/transitionDiagnostics`` exposes the active
/// transition while one is running, then the most recently ended transition
/// until a new transition starts or a session reset (`play`/`stop`).
public struct DabMixTransitionDiagnostics: Sendable, Equatable {
    /// Outgoing entry that was fading out.
    public let fromEntryID: String
    /// Incoming entry that was scheduled to fade in.
    public let toEntryID: String
    /// Incoming deck playback rate applied by a beat-matched plan (including
    /// `1.0` when tempos already match); `nil` when no beat-match plan was
    /// applied and the configured/AutoMix fallback ran.
    public let incomingPlaybackRate: Double?
    /// Shared-bus frame at which the incoming deck (and its rate) starts.
    public let startBusFrame: Int64
    /// Shared-bus frame at which the fade ends.
    public let endBusFrame: Int64
    /// Shared-bus frame at which a restore to `1.0` was scheduled; `nil` when
    /// no beat-match rate was applied. For beat-matched transitions this
    /// equals ``endBusFrame`` (the restore ramp begins there when
    /// ``rateRecoveryDuration`` is non-nil, or the abrupt step applies there
    /// otherwise).
    public let rateRestoreBusFrame: Int64?
    /// Whether the transition schedule is currently active.
    public let isActive: Bool
    /// Completion once ended: `true` for a full fade, `false` for a
    /// cancellation; `nil` while active.
    public let completed: Bool?
    /// Whether the player has finished or cancelled the transition and reset
    /// the incoming deck's scalar playback rate to `1.0` (clearing scheduled
    /// rate steps/ramp). `false` while active, and also `false` at
    /// `transitionEnded` while a gradual post-transition recovery ramp is
    /// still running; it becomes `true` (and updates `transitionDiagnostics`)
    /// when recovery completes or is cancelled/forced to unity.
    public let restoredToUnity: Bool
    /// Whether a low-pass filter sweep was scheduled for this transition.
    /// `false` for configured/AutoMix fallback, gapless/fresh paths, or
    /// invalid/mismatched filter plans.
    public let filterSweepApplied: Bool
    /// Minimum low-pass cutoff in Hz applied by the filter sweep, or `nil`
    /// when no filter sweep was applied.
    public let filterSweepMinimumCutoffHz: Double?
    /// Effective gradual post-transition rate-recovery window in seconds, or
    /// `nil` when recovery was not scheduled (configured `0`, rate `1.0`,
    /// fallback, or invalid/insufficient incoming media).
    public let rateRecoveryDuration: TimeInterval?
    /// Shared-bus frame at which the gradual rate-recovery ramp reaches
    /// `1.0`, or `nil` when no recovery was scheduled.
    public let rateRecoveryEndBusFrame: Int64?

    internal func updating(
        completed: Bool? = nil,
        restoredToUnity: Bool? = nil
    ) -> DabMixTransitionDiagnostics {
        DabMixTransitionDiagnostics(
            fromEntryID: fromEntryID,
            toEntryID: toEntryID,
            incomingPlaybackRate: incomingPlaybackRate,
            startBusFrame: startBusFrame,
            endBusFrame: endBusFrame,
            rateRestoreBusFrame: rateRestoreBusFrame,
            isActive: isActive,
            completed: completed ?? self.completed,
            restoredToUnity: restoredToUnity ?? self.restoredToUnity,
            filterSweepApplied: filterSweepApplied,
            filterSweepMinimumCutoffHz: filterSweepMinimumCutoffHz,
            rateRecoveryDuration: rateRecoveryDuration,
            rateRecoveryEndBusFrame: rateRecoveryEndBusFrame
        )
    }
}

/// Receives ``DabMixPlayerEvent`` values in order on the main actor.
@MainActor
public protocol DabMixPlayerDelegate: AnyObject {
    /// Called on the main actor for each ordered playback or transition event.
    func dabMixPlayer(_ player: DabMixPlayer, didEmit event: DabMixPlayerEvent)
}

/// Two-deck playback facade with configurable crossfade transitions on top of
/// one shared `DabMixer` output bus.
///
/// The host still decides which entry comes next and stages it with
/// ``replaceUpcoming(_:)``. `DabMixPlayer` prewarms that entry on the inactive
/// deck, schedules its start and both decks' gain envelopes on the shared
/// output timeline, and keeps one logical current entry for the host.
@MainActor
public final class DabMixPlayer {
    /// Delegate for ordered playback and transition events.
    public weak var delegate: (any DabMixPlayerDelegate)?

    /// The logical playback state of the shared session.
    public internal(set) var state: PlayerState = .idle
    /// The logical current entry; switches to the incoming entry at transition
    /// start and is `nil` when no logical entry is active.
    public internal(set) var currentEntry: AudioEntry?
    /// Current playback position in seconds on the logical current entry.
    public internal(set) var currentTime: TimeInterval = 0
    /// Duration of the logical current entry in seconds; zero means unknown.
    public internal(set) var duration: TimeInterval = 0
    /// Buffered position in seconds on the logical current timeline, or `nil`.
    public internal(set) var bufferedTime: TimeInterval?
    /// Whether the logical current deck can seek.
    public internal(set) var isSeekable = false

    /// Counters and timing for the most recent fast byte-range seek on the
    /// active deck; nil before a fast seek or when the seek fell back.
    public var lastSeekDiagnostics: SeekDiagnostics? {
        guard let activeIndex = activeDeckIndex else { return nil }
        return decks[activeIndex].lastSeekDiagnostics
    }

    /// Whether a crossfade transition is currently active.
    public var isCrossfading: Bool { transition != nil }

    /// Read-only diagnostics for the active transition, or the most recently
    /// ended transition until a session reset (`play`/`stop`). Reflects the
    /// incoming deck rate and restore frame scheduled by this player, and
    /// whether the player reset the deck to `1.0` on transition finish or
    /// cancellation; it is not a hardware audio measurement.
    public internal(set) var transitionDiagnostics: DabMixTransitionDiagnostics?

    /// Player-level master gain in `0...1` applied on the shared mix bus.
    /// Out-of-range values are clamped; non-finite input becomes `1`.
    public var volume: Float {
        get { bus.volume }
        set {
            let clamped = min(max(newValue.isFinite ? newValue : 1, 0), 1)
            bus.volume = clamped
        }
    }

    /// Parametric equalizer bands applied to the shared mixed output after the
    /// deck sum and before master volume. At most 16 bands are retained; an
    /// empty array disables EQ and restores the direct path.
    public var equalizerBands: [EqualizerBand] {
        get { bus.equalizerBands }
        set { bus.equalizerBands = Array(newValue.prefix(16)) }
    }

    /// Overall equalizer gain in decibels, clamped to `-24...24`; non-finite
    /// input becomes `0`. It applies while ``equalizerBands`` is non-empty;
    /// an empty band list keeps the equalizer bypassed.
    public var equalizerPreampGain: Float {
        get { bus.equalizerPreampGain }
        set {
            let value = newValue.isFinite ? newValue : 0
            bus.equalizerPreampGain = min(max(value, -24), 24)
        }
    }

    var crossfadeSecondsStorage: Int
    /// Crossfade duration in whole seconds. Values outside `1...12` are
    /// clamped; the default is `6`.
    public var crossfadeSeconds: Int {
        get { crossfadeSecondsStorage }
        set { crossfadeSecondsStorage = DabMixConfiguration.clampCrossfadeSeconds(newValue) }
    }

    /// Scheduling lead before the fade boundary so deck starts and gain
    /// envelopes land on the shared output timeline before the render reaches
    /// them. Gain itself is evaluated per frame by DabPlayer, not by the timer.
    /// This is an internal scheduling parameter (currently `0.15` s), not a
    /// public timing contract: it may change without a major version, and
    /// hosts must not hard-code it or treat event emission as the audible fade
    /// start.
    static let crossfadeScheduleLeadSeconds: TimeInterval = 0.15

    let bus: any DabMixBus
    let decks: [any DabMixDeck]
    let manualTicking: Bool
    var tickTask: Task<Void, Never>?

    /// The entry staged for the next automatic transition.
    var pendingUpcoming: AudioEntry?
    /// Optional host-supplied AutoMix plan for the staged upcoming entry.
    var stagedAutoMixPlan: AutoMixPlan?
    /// Optional host-supplied beat-match plan for the staged upcoming entry.
    var stagedBeatMatchPlan: BeatMatchPlan?
    /// Optional host-supplied low-pass filter-sweep plan for the staged entry.
    var stagedFilterSweepPlan: FilterSweepPlan?
    /// The preloaded entry and the deck holding it ready.
    var preload: PreloadState?
    /// The active crossfade, if any. During a transition `activeDeckIndex` is
    /// the incoming deck and the outgoing deck keeps fading underneath it.
    var transition: ActiveTransition?
    /// Active post-transition gradual rate recovery on the incoming deck.
    var rateRecovery: RateRecoveryState?
    var activeDeckIndex: Int?
    /// The logical entry last announced through `currentEntryChanged`.
    var announcedEntryID: String?
    /// Preload starts are deferred until the next tick while a deck end event
    /// is unwinding, so the other deck is never reused reentrantly.
    var deferPreloadUntilTick = false
    /// True while the active deck is silently preparing an entry for a later
    /// `resume()`. Failures in this phase are reported as `.prepareFailed`.
    var preparingActiveEntry = false

    struct PreloadState {
        enum Phase {
            case loading
            case ready
            case failed
        }

        let deckIndex: Int
        let entry: AudioEntry
        var phase: Phase
        var scheduledStartBusFrame: Int64?
        var failureReported: Bool
    }

    struct ActiveTransition {
        let fromEntryID: String
        let toEntryID: String
        let outgoingDeckIndex: Int
        let incomingDeckIndex: Int
        let startBusFrame: Int64
        let fadeFrames: Int64
        let endBusFrame: Int64
        let fadeDuration: TimeInterval
        let incomingPlaybackRate: Double?
        let filterSweepMinimumCutoffHz: Double?
        let rateRecoveryDuration: TimeInterval?
        let rateRecoveryEndBusFrame: Int64?
    }

    struct RateRecoveryState {
        let deckIndex: Int
        let endBusFrame: Int64
        let duration: TimeInterval
    }

    /// Creates a player using one shared `DabMixer` with two public decks.
    public convenience init(configuration: DabMixConfiguration = DabMixConfiguration()) {
        self.init(
            configuration: configuration,
            manualTicking: false,
            bus: DabMixerBus(configuration: configuration.player)
        )
    }

    init(
        configuration: DabMixConfiguration,
        manualTicking: Bool,
        bus: any DabMixBus
    ) {
        self.manualTicking = manualTicking
        self.bus = bus
        self.crossfadeSecondsStorage = DabMixConfiguration.clampCrossfadeSeconds(
            configuration.crossfadeSeconds
        )
        guard let first = bus.makeDeck(id: "dabmix.deck.0"),
              let second = bus.makeDeck(id: "dabmix.deck.1")
        else {
            preconditionFailure("DabMix requires a mixer with two available decks")
        }
        self.decks = [first, second]
        first.delegate = self
        second.delegate = self
    }

    deinit {
        tickTask?.cancel()
    }

    // MARK: - Transport

    /// Starts `entry` immediately, stopping any transition, preload, or staged
    /// upcoming entry.
    public func play(_ entry: AudioEntry) {
        play(entry, from: 0)
    }

    /// Starts `entry` at `time`, stopping any transition, preload, or staged
    /// upcoming entry. Negative or non-finite start times begin at zero.
    public func play(_ entry: AudioEntry, from time: TimeInterval) {
        resetSession(clearUpcoming: true)
        activeDeckIndex = 0
        let deck = decks[0]
        deck.gain = 1
        deck.setGainEnvelope(nil)
        startTickLoop()
        deck.play(entry, from: max(0, time))
        updateTickLoop()
    }

    /// Silently loads and prebuffers `entry` as the active entry, starting
    /// buffering at `time`, without producing audible output. Once buffered,
    /// the player reports `.prepared(entryID:)` and moves to
    /// `.paused(entryID:)`; `resume()` then starts playback from the prepared
    /// position immediately. Calling `resume()` before the buffer is ready
    /// queues playback for when the startup buffer fills.
    ///
    /// This resets any active session, transition, preload, or staged
    /// upcoming entry, just like `play`. Negative or non-finite start times
    /// prepare from zero. A failure before audible playback emits
    /// `.prepareFailed(entryID:error:)` without `.stateChanged(.failed)`.
    public func prepare(_ entry: AudioEntry, from time: TimeInterval = 0) {
        resetSession(clearUpcoming: true)
        activeDeckIndex = 0
        preparingActiveEntry = true
        let deck = decks[0]
        deck.gain = 1
        deck.setGainEnvelope(nil)
        deck.playbackRate = 1
        deck.clearPlaybackRateRamp()
        deck.clearFilterPoints()
        let start = time.isFinite ? max(0, time) : 0
        deck.prepare(entry, from: start)
        updateTickLoop()
    }

    /// Replaces the single entry staged behind the active one. Pass an empty
    /// array to clear the staged upcoming entry, any preload, and any AutoMix
    /// plan.
    ///
    /// Only the first element is staged; higher-level queue policy remains in
    /// the host, which calls this whenever its next-entry choice changes.
    ///
    /// - Parameter autoMixPlan: Optional plan produced by ``AutoMixPlanner``
    ///   for this upcoming entry. A `.beatAlignedCrossfade` plan is applied
    ///   only when its start/duration match the active track's actual frame
    ///   timeline and its start has not passed; otherwise the configured
    ///   crossfade/fallback path runs unchanged. `.configuredCrossfade` plans
    ///   and `nil` both select the configured baseline.
    public func replaceUpcoming(
        _ entries: [AudioEntry],
        autoMixPlan: AutoMixPlan? = nil
    ) {
        stageUpcoming(
            entries,
            autoMixPlan: autoMixPlan,
            beatMatchPlan: nil,
            filterSweepPlan: nil
        )
    }

    /// Replaces the staged upcoming entry with an AutoMix plan and a low-pass
    /// filter-sweep plan.
    ///
    /// The filter plan is applied only when an accepted beat-aligned AutoMix
    /// schedule starts and the filter plan's timing, versions, and cutoff
    /// validate against the actual transition; otherwise the transition runs
    /// unchanged without filtering. Empty entries clear the staged entry,
    /// preload, and all plans.
    public func replaceUpcoming(
        _ entries: [AudioEntry],
        autoMixPlan: AutoMixPlan?,
        filterSweepPlan: FilterSweepPlan
    ) {
        stageUpcoming(
            entries,
            autoMixPlan: autoMixPlan,
            beatMatchPlan: nil,
            filterSweepPlan: filterSweepPlan
        )
    }

    /// Replaces the staged upcoming entry with an optional beat-match plan.
    ///
    /// A `.beatMatchedCrossfade` plan is applied only when the active and
    /// incoming track timelines and durations validate and the incoming deck's
    /// media coverage fits; otherwise the layered `fallbackPlan` (AutoMix
    /// beat-aligned or configured crossfade) runs unchanged. Passing an empty
    /// entry array clears the staged entry, preload, and both plans. Entry/plan
    /// pairing remains the host's responsibility.
    public func replaceUpcoming(
        _ entries: [AudioEntry],
        beatMatchPlan: BeatMatchPlan
    ) {
        stageUpcoming(
            entries,
            autoMixPlan: beatMatchPlan.fallbackPlan,
            beatMatchPlan: beatMatchPlan,
            filterSweepPlan: nil
        )
    }

    /// Replaces the staged upcoming entry with a beat-match plan and a
    /// low-pass filter-sweep plan.
    ///
    /// The filter plan is applied only when an accepted beat-matched or
    /// beat-aligned fallback schedule starts and the filter plan's timing,
    /// versions, and cutoff validate against the actual transition; otherwise
    /// the layered transition/fallback runs unchanged without filtering.
    /// Empty entries clear the staged entry, preload, and all plans.
    public func replaceUpcoming(
        _ entries: [AudioEntry],
        beatMatchPlan: BeatMatchPlan,
        filterSweepPlan: FilterSweepPlan
    ) {
        stageUpcoming(
            entries,
            autoMixPlan: beatMatchPlan.fallbackPlan,
            beatMatchPlan: beatMatchPlan,
            filterSweepPlan: filterSweepPlan
        )
    }

    private func stageUpcoming(
        _ entries: [AudioEntry],
        autoMixPlan: AutoMixPlan?,
        beatMatchPlan: BeatMatchPlan?,
        filterSweepPlan: FilterSweepPlan?
    ) {
        let next = entries.first
        if preload?.entry.id != next?.id {
            clearPreload()
        }
        pendingUpcoming = next
        stagedAutoMixPlan = next == nil ? nil : autoMixPlan
        stagedBeatMatchPlan = next == nil ? nil : beatMatchPlan
        stagedFilterSweepPlan = next == nil ? nil : filterSweepPlan
        if next == nil {
            clearPreload()
        }
        startPreloadIfNeeded()
    }

    /// Pauses the active deck and any outgoing deck fading beneath it.
    /// Gain envelopes are retained. Any pre-scheduled gapless preload is
    /// cancelled and re-preloaded when playback resumes. The scheduling tick
    /// loop is cancelled once the player is paused with no active transition or
    /// post-transition rate recovery; in-flight timed work keeps ticking until
    /// it settles, then stops if still paused.
    public func pause() {
        guard let activeIndex = activeDeckIndex else { return }
        if preload?.scheduledStartBusFrame != nil {
            clearPreload()
        }
        if let transition {
            decks[transition.outgoingDeckIndex].pause()
        }
        decks[activeIndex].pause()
        updateTickLoop()
    }

    /// Resumes the active deck and any outgoing deck fading beneath it and
    /// restarts the scheduling tick loop. For an entry loaded with `prepare`,
    /// this starts the ready or still-loading deck: if the startup buffer is
    /// not ready yet, playback begins as soon as it fills.
    public func resume() {
        guard let activeIndex = activeDeckIndex else { return }
        if let transition {
            decks[transition.outgoingDeckIndex].resume()
        }
        switch decks[activeIndex].state {
        case .paused:
            decks[activeIndex].resume()
        case .loading, .buffering, .ready:
            decks[activeIndex].start()
        default:
            break
        }
        updateTickLoop()
    }

    /// Stops both decks and resets logical state/progress. When `clearQueue`
    /// is true the staged upcoming entry is dropped as well; a stop emits
    /// `.stopped` and clears ``currentEntry`` when a session was active.
    public func stop(clearQueue: Bool = true) {
        let hadCurrent = currentEntry != nil || activeDeckIndex != nil
        let wasStopped = state == .stopped
        resetSession(clearUpcoming: clearQueue)
        state = .stopped
        updateTickLoop()
        if !wasStopped || hadCurrent {
            emit(.stateChanged(.stopped))
        }
        if hadCurrent {
            emit(.currentEntryChanged(entryID: nil))
        }
    }

    /// Seeks the active logical deck. A no-op when no deck is active, the deck
    /// is not seekable, duration is not positive, or `time` is non-finite.
    /// An in-progress crossfade is cancelled first so the outgoing deck cannot
    /// return under the new position; a pre-scheduled gapless preload is also
    /// cancelled because its boundary frame is no longer valid.
    public func seek(to time: TimeInterval) {
        guard let activeIndex = activeDeckIndex else { return }
        let deck = decks[activeIndex]
        guard deck.isSeekable, deck.duration > 0, time.isFinite else { return }
        if transition != nil {
            finishTransition(completed: false)
        }
        cancelRateRecovery()
        if preload?.scheduledStartBusFrame != nil {
            clearPreload()
        }
        deck.clearFilterPoints()
        deck.seek(to: time)
        updateTickLoop()
    }

    /// The active deck's audio-clock timeline, or `nil` when no deck is active.
    public func clock() -> PlayerClock? {
        guard let activeIndex = activeDeckIndex else { return nil }
        return decks[activeIndex].clock()
    }

    /// Creates an optional decoded PCM reader for `entry` off the audio render
    /// path, suitable for `TrackAnalyzer.analyze(contentKey:reader:)`.
    ///
    /// When `entry` matches an active or prefetched entry owned by this
    /// player's shared `DabMixer`, the reader attaches to that producer's
    /// decoded PCM hub and reuses its resolver/decoder/network/trim/seek work
    /// without opening another connection. Otherwise it falls back to a
    /// standalone decode (`DabPCMReader.open`). With the default
    /// `DabPCMReaderOptions.mode == .playbackWindow`, an attached prefetched
    /// reader is limited to the producer's playback ring/history window; with
    /// `.fullEntry`, the attached prefetched producer decodes ahead to EOF and
    /// spools playback overflow to temporary disk so analysis can read the
    /// whole entry without a second resolver/network/decode pass. Creating,
    /// consuming, or cancelling the reader never changes playback state,
    /// queue, rate, gain, or ring consumption. The caller owns the returned
    /// reader; `TrackAnalyzer` consumes and cancels it during analysis.
    public func makePCMReader(
        for entry: AudioEntry,
        options: DabPCMReaderOptions = DabPCMReaderOptions()
    ) -> DabPCMReader {
        bus.makePCMReader(for: entry, options: options)
    }

    /// Preflights whether `entry` is a finite source with a known positive
    /// duration without decoding its full audio.
    ///
    /// For an active/prefetched entry owned by this player's shared `DabMixer`,
    /// the probe reuses that producer's already-opened metadata when available
    /// without another resolver/source call; otherwise it delegates to
    /// `DabPCMReader.probe` and performs a fresh `.prefetch` resolver/header/
    /// container inspection (not cached with a later reader). Use this to skip
    /// unknown-duration/live sources before requesting `.fullEntry` analysis.
    /// Failures propagate as `DabPCMReaderError`.
    public func probePCMEntry(_ entry: AudioEntry) async throws -> DabPCMSourceInfo {
        try await bus.probePCMEntry(entry)
    }

    // MARK: - Session helpers

    func resetSession(clearUpcoming: Bool) {
        stopTickLoop()
        activeDeckIndex = nil
        transition = nil
        rateRecovery = nil
        transitionDiagnostics = nil
        preload = nil
        preparingActiveEntry = false
        announcedEntryID = nil
        if clearUpcoming {
            pendingUpcoming = nil
            stagedAutoMixPlan = nil
            stagedBeatMatchPlan = nil
            stagedFilterSweepPlan = nil
        }
        currentEntry = nil
        currentTime = 0
        duration = 0
        bufferedTime = nil
        isSeekable = false
        for deck in decks {
            deck.unload()
            deck.clearFilterPoints()
            deck.setGainEnvelope(nil)
            deck.gain = 1
            deck.playbackRate = 1
        }
    }

    func deckIndex(of deck: any DabMixDeck) -> Int? {
        let target = deck as AnyObject
        return decks.firstIndex { ($0 as AnyObject) === target }
    }

    func emit(_ event: DabMixPlayerEvent) {
        delegate?.dabMixPlayer(self, didEmit: event)
    }
}
