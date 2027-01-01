# DabMix Interface Contract

> **Status:** Milestone 1 (dual-deck crossfade), Milestone 2 (offline track
> analysis), Milestone 3 (AutoMix planning and frame-scheduled player
> integration), Milestone 4A (beat-matched crossfade with per-deck
> pitch-preserving rate), Milestone 4B (opt-in low-pass filter-sweep
> crossfades), Milestone 4C (opt-in gradual post-transition rate recovery),
> optional PCM-reader analysis input, bounded-memory streaming analysis,
> transition-rate diagnostics, and DabPlayer 1.6.0 full-entry prefetched reader
> reuse/source preflight adoption are implemented against DabPlayer
> `3e9bc7d973e0cede8f55d6f95dae0f51865312b1` (v1.8.0). Other smart DSP beyond
> §14/§15 remain future work. The project contract in
> [`AGENTS.md`](../AGENTS.md) is authoritative; this document describes the
> public behavior and limits of the current implementation.

## 1. Scope and boundary

```text
DabMusic -> DabMix -> DabPlayer
```

DabMix owns:

- dual-deck scheduling and preloading the upcoming entry on an inactive deck
- crossfade timing, curves, frame-accurate handoff, and transition events
- one logical playback session for the host while two decks sound
- offline deterministic track analysis: tempo/beat grid, key, energy, cue
  points, confidence, and an algorithm-versioned local cache
- deterministic AutoMix planning (beat-aligned equal-power crossfade start and
  duration, or configured-crossfade fallback) and frame-scheduled application
  to the dual-deck player as defined in §9
- deterministic beat-matched equal-power crossfade planning (incoming
  pitch-preserving playback-rate ratio and beat-pair phase alignment) with
  layered fallback and frame-scheduled rate application as defined in §13
- Milestone 4B deterministic low-pass filter-sweep planning and frame-scheduled
  per-deck filter automation over accepted smart transitions as defined in §14

DabMix does not own:

- decoding, streaming, buffering, output devices, or audio-session policy
- which entry plays next, queue/history/repeat/shuffle policy
- catalog access, persistence, lyrics, artwork, or UI
- any music-service or network client

The host supplies `AudioEntry` values and configuration. DabMix never resolves
host metadata or calls a service. Analysis cache entries are derived only from
audio content or caller-supplied identifiers (see §7).

## 2. DabPlayer dependency and public API used

DabPlayer pin: `3e9bc7d973e0cede8f55d6f95dae0f51865312b1` (recorded in
`Package.swift`, `Package.resolved`, and `AGENTS.md`).

DabMix uses the additive public multi-deck surface from DabPlayer:

- `DabMixer`, `DabDeck`, `DeckID`, `DabMixerDelegate`
- `DeckState`, `DeckProgress`, `DeckEvent`
- `DeckGainEnvelope`, `DeckGainPoint`
- `DeckPlaybackRateRange`, `DeckPlaybackRatePoint`, `DabDeck.playbackRate`,
  `DabDeck.playbackRateSteps`, `DabDeck.setPlaybackRate(_:atBusFrame:)`, and
  `DabDeck.clearPlaybackRateSchedule()` (per-deck pitch-preserving WSOLA
  rate, `0.25...4.0`, bus-frame scheduled; see §13.1 and ADR 0004)
- `DeckPlaybackRateRamp`, `DabDeck.playbackRateRamp`,
  `DabDeck.setPlaybackRateRamp(_:)`, and `DabDeck.clearPlaybackRateRamp()`
  (per-deck continuous linear playback-rate ramp automation on absolute bus
  frames; see §15.1 and DabPlayer ADR 0008)
- `DeckFilterPoint`, `DabDeck.filterPoints`,
  `DabDeck.setFilterPoints(_:)`, and `DabDeck.clearFilterPoints()` (per-deck
  stereo low-pass filter automation on absolute bus frames; see §14.1 and
  DabPlayer ADR 0007)
- `DabMixerRenderingMode`, `DabMixerRenderedFrames`,
  `DabMixerRenderingError`, and `DabMixer.renderOffline(frames:)` for
  deterministic offline manual-rendering tests
- optional decoded-PCM analysis input:
  `DabPCMReader`, `DabPCMReaderOptions`, `DabPCMReaderMode`,
  `DabPCMChannelLayout`, `DabPCMChunk`, `DabPCMSourceInfo`,
  `DabPCMReaderError`, `DabPCMReader.probe`, `DabMixer.makePCMReader(for:options:)`,
  and `DabMixer.probePCMEntry(_:)` for active/prefetched attachment (including
  `.fullEntry` decode-ahead disk-spooled reuse), standalone decode, and source
  finiteness/duration preflight
- core types `AudioEntry`, `AudioSource`, `ResolveReason`/resolvers,
  `PlayerState`, `PlayerProgress`, `PlayerClock`, `PlayerError`, and
  `DabPlayerConfiguration`

One shared `DabMixer(configuration:renderingMode:maximumDeckCount: 2)`
(`.realtime` in production, `.manualRendering` in offline tests) owns the
output graph and two `DabDeck` instances. DabMix consumes only this public API:
it never edits DabPlayer or relies on DabPlayer internals. DabMix does not
install its own render callback; per-frame deck gain, deck scheduling, and
incoming-deck playback rate are evaluated inside DabPlayer's render callback
from the public gain-envelope and rate-schedule APIs.

## 3. Public API

All properties, methods, and delegate callbacks are `@MainActor` isolated.
Events are delivered in order on the main actor.

```swift
public enum DabMix {
    public static let version = "0.9.0"
}

public struct DabMixConfiguration: Sendable, Equatable {
    public static let crossfadeSecondsRange = 1...12
    public static let defaultCrossfadeSeconds = 6

    public var crossfadeSeconds: Int        // clamped to 1...12
    public var player: DabPlayerConfiguration

    public init(
        crossfadeSeconds: Int = DabMixConfiguration.defaultCrossfadeSeconds,
        player: DabPlayerConfiguration = DabPlayerConfiguration()
    )

    public static func clampCrossfadeSeconds(_ seconds: Int) -> Int
}

public enum CrossfadeCurve {
    public static func gains(progress: Double) -> (outgoing: Float, incoming: Float)
}

public struct CrossfadeSchedule: Equatable, Sendable {
    public let startTime: TimeInterval
    public let fadeDuration: TimeInterval

    public static func make(
        duration: TimeInterval,
        currentTime: TimeInterval = 0,
        crossfadeSeconds: Int = DabMixConfiguration.defaultCrossfadeSeconds,
        isSeekable: Bool = true
    ) -> CrossfadeSchedule?
}

public enum DabMixPlayerEvent: Sendable, Equatable {
    case stateChanged(PlayerState)
    case currentEntryChanged(entryID: String?)
    case progress(PlayerProgress)
    case queueEnded
    case metadata([String: String])
    /// An upcoming entry's preload failed terminally while playback continued.
    case preloadFailed(entryID: String, error: PlayerError)
    /// A silent active-entry preparation finished and is paused/ready.
    case prepared(entryID: String)
    /// A silent active-entry preparation failed before audible playback.
    case prepareFailed(entryID: String?, error: PlayerError)
    case transitionBegan(
        fromEntryID: String,
        toEntryID: String,
        duration: TimeInterval
    )
    case transitionEnded(
        fromEntryID: String,
        toEntryID: String,
        completed: Bool
    )
}

@MainActor
public protocol DabMixPlayerDelegate: AnyObject {
    func dabMixPlayer(_ player: DabMixPlayer, didEmit event: DabMixPlayerEvent)
}

public struct DabMixTransitionDiagnostics: Sendable, Equatable {
    public let fromEntryID: String
    public let toEntryID: String
    public let incomingPlaybackRate: Double?     // beat-match rate; nil on fallback
    public let startBusFrame: Int64
    public let endBusFrame: Int64
    public let rateRestoreBusFrame: Int64?       // scheduled 1.0 step; nil on fallback
    public let isActive: Bool
    public let completed: Bool?                  // nil while active
    public let restoredToUnity: Bool             // deck reset on finish/cancel
    public let filterSweepApplied: Bool          // low-pass sweep scheduled
    public let filterSweepMinimumCutoffHz: Double?
}

@MainActor
public final class DabMixPlayer {
    public init(configuration: DabMixConfiguration = DabMixConfiguration())

    public weak var delegate: (any DabMixPlayerDelegate)?

    public internal(set) var state: PlayerState { get }
    public internal(set) var currentEntry: AudioEntry? { get }
    public internal(set) var currentTime: TimeInterval { get }
    public internal(set) var duration: TimeInterval { get }
    public internal(set) var bufferedTime: TimeInterval? { get }
    public internal(set) var isSeekable: Bool { get }
    public var isCrossfading: Bool { get }
    /// Read-only diagnostics for the active or most recently ended transition.
    public internal(set) var transitionDiagnostics: DabMixTransitionDiagnostics?

    /// Master mixed-bus gain in 0...1; non-finite values become 1.
    public var volume: Float { get set }

    /// Parametric EQ on the shared mixed output; max 16 bands; empty = bypass.
    public var equalizerBands: [EqualizerBand] { get set }

    /// Overall equalizer gain in dB, clamped to -24...24; non-finite becomes 0.
    public var equalizerPreampGain: Float { get set }

    /// Crossfade duration in whole seconds, clamped to 1...12.
    public var crossfadeSeconds: Int { get set }

    public func play(_ entry: AudioEntry)
    public func play(_ entry: AudioEntry, from time: TimeInterval)
    /// Silently prebuffers `entry` on the active deck at `time`; `resume()`
    /// starts it immediately when ready (or queues start if still loading).
    public func prepare(_ entry: AudioEntry, from time: TimeInterval = 0)
    public func replaceUpcoming(_ entries: [AudioEntry])
    public func replaceUpcoming(
        _ entries: [AudioEntry],
        autoMixPlan: AutoMixPlan? = nil
    )
    public func replaceUpcoming(
        _ entries: [AudioEntry],
        beatMatchPlan: BeatMatchPlan
    )
    public func replaceUpcoming(
        _ entries: [AudioEntry],
        autoMixPlan: AutoMixPlan?,
        filterSweepPlan: FilterSweepPlan
    )
    public func replaceUpcoming(
        _ entries: [AudioEntry],
        beatMatchPlan: BeatMatchPlan,
        filterSweepPlan: FilterSweepPlan
    )

    public func pause()
    public func resume()
    public func stop(clearQueue: Bool = true)
    public func seek(to time: TimeInterval)

    public func clock() -> PlayerClock?

    /// Creates an optional decoded PCM reader for `entry` off the render path.
    public func makePCMReader(
        for entry: AudioEntry,
        options: DabPCMReaderOptions = DabPCMReaderOptions()
    ) -> DabPCMReader

    /// Preflights finiteness/seekability/duration before choosing analysis.
    public func probePCMEntry(
        _ entry: AudioEntry
    ) async throws -> DabPCMSourceInfo
}
```

For `makePCMReader(for:options:)`, entries matching the player's active or
prefetched/loading/ready/paused/buffering shared-mixer deck attach to that
producer's decoded PCM hub without opening another resolver/network/decoder
path; any other entry falls back to `DabPCMReader.open` (independent standalone
decode). Reading or cancelling a reader never changes playback state, queue,
rate, gain, ring consumption, or events. `DabPCMReaderOptions.mode` defaults to
`.playbackWindow`; `.fullEntry` requests the attached prefetched/ready
producer to decode ahead to EOF and spool playback overflow to temporary disk,
so the reader receives the entry from frame 0 through EOF without a second
resolver/source/decoder pass while playback preload/start/ring contents stay
unchanged. Standalone readers ignore the mode (they already decode to EOF).
See §7, §12, and DabPlayer's interface/ADR 0006 for chunk, spool, overflow,
backpressure, history-window, and cancellation semantics.

`probePCMEntry(_:)` is the public source preflight: for an active/prefetched
entry owned by this player's mixer it reuses that deck producer's already
opened metadata when available without another resolver/source call; otherwise
it delegates to `DabPCMReader.probe` (fresh `.prefetch` resolver/header/
container inspection, not cached with a later reader) and throws structured
`DabPCMReaderError`. It returns `DabPCMSourceInfo(isFinite:isSeekable:duration:)`
where `isFinite` is true only for a seekable source with a known positive
duration. Hosts can skip unknown/live sources before requesting `.fullEntry`
analysis.

`transitionDiagnostics` is a read-only host observability snapshot, not a
control surface: while a transition is active it reports the outgoing/incoming
entries, the incoming deck playback rate the player applied (or `nil` for
configured/AutoMix fallback), the shared-bus start/end frames, the frame where
a `1.0` restore step was scheduled, `isActive == true`, `completed == nil`, and
`restoredToUnity == false`; after completion or cancellation it reports
`isActive == false`, `completed == true/false`, and `restoredToUnity == true`
once the player has reset the incoming deck's scalar rate to `1.0` and cleared
rate steps. `filterSweepApplied`/`filterSweepMinimumCutoffHz` report whether a
Milestone 4B low-pass sweep was scheduled and its minimum cutoff (false/nil on
fallback, gapless, or invalid filter plans); see §14. It reflects
scheduled/applied public deck state and the player's own reset, not a hardware
measurement of rendered audio. It is set before
`transitionBegan`/`transitionEnded` are emitted, remains the most recent ended
transition until the next transition starts, and is cleared by `play`/`stop`
session resets. Hosts may read it from delegate callbacks or polling without
affecting playback.

## 4. Playback, preloading, and logical session

- `play(_:)` / `play(_:from:)` reset the session, clear any transition,
  preload, or staged upcoming entry, and start the entry on deck 0. Negative or
  non-finite start times start from zero. `state` reports loading/playing and
  transitions as reported by the active deck.
- `currentEntry` follows the active logical entry. During initial loading the
  `state` carries the loading entry ID; `currentEntry` is set when the deck
  becomes playing (or when a transition/handoff begins). For a prepared active
  entry it is set when the deck reaches `.ready`, before `resume()`.
- `prepare(_:from:)` resets the session like `play` but silently loads and
  prebuffers the entry on deck 0 from `time` using `DabDeck.prepare(_:from:)`.
  Loading reports `.loading`; when buffered the player moves to
  `.paused(entryID:)`, sets `currentEntry`/timing/seekability, and emits
  `.prepared(entryID:)` without `currentEntryChanged`. `resume()` during
  loading queues start for readiness; once ready it starts from the prepared
  position immediately without re-resolving or buffering. `seek(to:)` works
  while prepared-ready and remains silent. A failure before audible playback
  sets `.failed` and emits `.prepareFailed(entryID:error:)` without
  `.stateChanged(.failed)`; the host may retry with `prepare` or `play`.
- `replaceUpcoming(_:)` stages only the first entry behind the active one;
  passing an empty array clears the staged upcoming entry and any preload.
  The host owns queue policy and calls this whenever its next-entry choice
  changes.
- Preloading starts only when there is no active transition and the active
  deck is playing, buffering, or paused. The inactive deck calls
  `DabDeck.prepare(_:)`, which loads silently and settles at `.ready` without
  producing playback or logging a transition. Preload activity does not change
  the logical state or emit host-facing transitions. A terminal preload
  failure emits `.preloadFailed(entryID:error:)` once on the main actor while
  current playback continues; replacing the staged upcoming entry clears the
  failed preload and allows a fresh attempt.
- If preload is ready when the fade boundary approaches, the active deck is
  the outgoing deck and the preloaded deck becomes the incoming deck. The
  logical current entry switches to the incoming entry at transition start.
- While two decks sound, the host still sees one logical current entry and one
  state/progress stream. Progress, duration, buffered time, and seekability
  come from the active (incoming) deck during a transition.

## 5. Crossfade contract

- Duration is configured in whole seconds. Allowed range is `1...12`; default
  is `6`; out-of-range values are clamped, never rejected. Both
  `DabMixConfiguration` and `DabMixPlayer.crossfadeSeconds` clamp.
- Equal-power curve for normalized progress `t` in `0...1`:

  ```text
  outgoing(t) = cos(t * pi / 2)
  incoming(t) = sin(t * pi / 2)
  outgoing(t)^2 + incoming(t)^2 = 1
  ```

  `CrossfadeCurve.gains(progress:)` clamps progress to `0...1` and returns
  `(1, 0)` for non-finite input. The same gain applies to both stereo channels.
- Gain envelopes are published to DabPlayer as immutable breakpoint lists
  (at most 1,024 intervals, endpoints included) and linearly interpolated per
  output frame by DabPlayer's render callback. The outgoing envelope starts at
  the fade start frame at gain 1; the incoming envelope starts at entry frame 0
  at gain 0 and reaches gain 1 at the end of the fade.
- Scheduling: a crossfade is armed only when the active deck is seekable, has
  a finite known duration greater than `crossfadeSeconds`, and a matching
  upcoming entry is preloaded ready. The normal fade starts at
  `duration - crossfadeSeconds` on the active entry timeline so it ends with
  the track.
- DabMix installs the deck start and envelopes ahead of the boundary with an
  internal scheduling lead on the shared bus timeline. The current value is
  `0.15` seconds, but it is an internal scheduling parameter, not a public
  constant, timing guarantee, or compatibility promise: it may change in any
  release (including patch/minor) so schedules can be installed before render
  reaches the desired frame. The audio fade start/end bus frames, duration, and
  equal-power gains are the contractual behavior; the tick task never changes
  gain by a ramp. Hosts must not hard-code `0.15` seconds. `transitionBegan`
  and `currentEntryChanged` announce schedule installation and may precede the
  audible fade start by up to the internal lead plus main-actor scheduling
  slack; `transitionEnded` is reconciled on a tick after the fade's end bus
  frame and may lag audible completion by tick/render-buffer latency. Use
  `clock()`/progress and audio timeline positions for audible synchronization,
  and treat transition events as ordered lifecycle/logical-state notifications
  (logical current entry switches to the incoming entry when its schedule is
  installed).
- On transition start:
  - the outgoing and incoming envelopes are installed before the incoming deck
    starts;
  - the incoming deck starts at the computed bus frame;
  - `transitionDiagnostics` records the applied rate/restore frames before
    events are emitted;
  - `transitionBegan(fromEntryID:toEntryID:duration:)` is emitted with the
    effective fade duration, followed by
    `currentEntryChanged(entryID: toEntryID)`;
  - `state` follows the active incoming deck (normally
    `.playing(entryID: toEntryID)`).
- On completion, the outgoing deck is stopped, both gain envelopes are cleared,
  the active deck's scalar gain is restored to 1, the incoming deck's scalar
  playback rate is reset to `1.0` with any scheduled steps cleared,
  `transitionDiagnostics` records the ended state, and
  `transitionEnded(fromEntryID:toEntryID:completed: true)` is emitted. The
  freed deck becomes available for the next preload. Cancellation follows the
  same rate/envelope reset and sets `completed: false`.

### Degradation and fallback rules

| Condition | Behavior |
|---|---|
| Active duration known, seekable, and `duration > crossfadeSeconds`, preload ready at boundary | Full configured crossfade. |
| Preload became ready late (fade start is already in the past) | Fade starts at the current position and is shortened to the remaining time; `transitionBegan.duration` reports the effective duration. |
| Incoming entry is shorter than the fade | Fade is clamped to the incoming entry's known duration. |
| Known-duration track excluded from crossfade (`duration <= crossfadeSeconds`, or non-seekable with a known finite duration) | No crossfade is armed. Once the upcoming entry is preloaded ready, its deck is scheduled to start at the outgoing track's exact end bus frame with a unity envelope. At natural end the logical entry switches to the incoming entry with `currentEntryChanged`, no `transitionBegan`/`transitionEnded`, and no silent render gap. |
| Unknown, zero, or non-finite active duration (for example an unknown-duration stream) | No frame-exact schedule is possible. At natural end, the ready preloaded entry is started on the free deck after the end event; a short main-actor/render-buffer gap is possible. Playback of the outgoing entry is never cut early. |
| Preload fails while current playback continues | Current playback is uninterrupted and `preloadFailed(entryID:error:)` is emitted once (the deck's duplicate failed state/event is not reported again). At the outgoing track's end, the upcoming entry is started fresh on the free deck without a crossfade; if that fresh start fails, the normal `.failed` state surfaces. Starting fresh after the end event can leave a short boundary gap. |
| No staged upcoming entry when active entry ends | `queueEnded`, then `.stopped`, then `currentEntryChanged(entryID: nil)` are emitted. |
| Active deck fails | State becomes `.failed(entryID:error:)`, any in-progress transition is ended with `completed: false`, and the tick loop stops. |
| Active deck fails during `prepare` | State becomes `.failed(entryID:error:)`; `.prepareFailed(entryID:error:)` is emitted instead of `.stateChanged(.failed)`, and no playback-failure transition runs. |
| Outgoing deck ends or fails during a transition | An outgoing natural end completes the transition; an outgoing failure ends the transition with `completed: false` while the incoming deck keeps playing. |

## 6. Transport and controls

- `pause()` pauses the active deck and any outgoing deck currently fading.
  `resume()` resumes both; for an active deck loaded with `prepare(_:from:)`
  it calls `start()` so `.ready`, `.paused`, or still-loading prepared decks
  start (or queue start on readiness). Gain envelopes are retained across
  pause/resume. If
  a gapless handoff start was pre-scheduled, `pause()` cancels that preload
  (the staged upcoming entry is retained and re-preloaded when playback
  resumes). While paused with no active transition and no pending
  post-transition rate recovery, the 20 ms scheduling tick task is cancelled
  (no repeating main-actor wakeups). If paused mid-crossfade or mid-rate
  recovery, ticking stays active until the fade/recovery settles and its
  events/diagnostics reconcile, then stops if still paused; `resume()` and any
  other path that returns to playing/buffering/loading or starts timed work
  restarts the tick task.
- `seek(to:)` is a no-op when there is no active deck, the deck is not
  seekable, duration is not positive, or the requested time is non-finite. If a
  transition is active, it is cancelled first (`transitionEnded(... completed:
  false)`), the outgoing deck is stopped and both envelopes are cleared, then
  the active deck seeks. A pre-scheduled gapless preload is also cancelled
  before seeking because its boundary frame is no longer valid. A completed or
  cancelled transition cannot return the outgoing deck under the new position.
- `stop(clearQueue:)` unloads both decks, clears envelopes and transitions, and
  resets logical state/progress. `clearQueue: true` also drops the staged
  upcoming entry and preload. The tick loop stops.
- `volume` routes to the shared mixer's master gain and clamps to `0...1`
  (non-finite input becomes `1`).
- `equalizerBands` routes to the shared mixer's `AVAudioUnitEQ` after the deck
  sum and before `volume`/`audioTap`; at most 16 bands are retained and an
  empty array bypasses EQ. `equalizerPreampGain` routes to the unit's
  `globalGain`, clamped to `-24...24` dB (non-finite becomes `0`), and applies
  while the band list is non-empty. Live band/preamp changes update in place;
  adding the first band or clearing the last band rewires the shared graph
  while preserving deck playback.
- `clock()` returns the active deck's `PlayerClock`; it returns `nil` when no
  deck is active.

## 7. Track analysis

Track analysis is an opt-in offline facility and is independent of playback:
`DabMixPlayer` never starts analysis during `play`, preload, the tick task, or
audio rendering. The host supplies a stable content key and either decoded,
normalized mono PCM (`AnalysisAudio`) or an optional `DabPCMReader` from
DabPlayer; DabMix does not decode, stream, resample, fetch metadata, or call a
music service. Analysis results are advisory input with per-feature confidence,
not ground truth.

### Public API

```swift
public enum TrackAnalysisAlgorithm {
    public static let version = "2"
}

public enum PitchClass: Int, Codable, Sendable, Equatable, CaseIterable {
    case c = 0, cSharp, d, dSharp, e, f, fSharp, g, gSharp, a, aSharp, b
}

public enum KeyMode: String, Codable, Sendable, Equatable {
    case major
    case minor
}

public struct TempoEstimate: Codable, Sendable, Equatable {
    public let bpm: Double            // 0 when no tempo was found
    public let confidence: Double     // 0...1
    public let beatTimes: [TimeInterval]
}

public struct KeyEstimate: Codable, Sendable, Equatable {
    public let tonic: PitchClass
    public let mode: KeyMode
    public let confidence: Double     // 0...1
}

public struct EnergySample: Codable, Sendable, Equatable {
    public let time: TimeInterval
    public let rms: Float
}

public struct EnergyEstimate: Codable, Sendable, Equatable {
    public let averageRMS: Float
    public let peak: Float
    public let confidence: Double     // 0...1
    public let samples: [EnergySample]
}

public enum CuePointKind: String, Codable, Sendable, Equatable {
    case firstBeat, lastBeat, energyPeak
}

public struct CuePoint: Codable, Sendable, Equatable {
    public let kind: CuePointKind
    public let time: TimeInterval
    public let confidence: Double
}

public struct TrackAnalysis: Codable, Sendable, Equatable {
    public let algorithmVersion: String
    public let contentKey: String
    public let duration: TimeInterval
    public let sampleRate: Double
    public let tempo: TempoEstimate
    public let key: KeyEstimate
    public let energy: EnergyEstimate
    public let cuePoints: [CuePoint]
    public var overallConfidence: Double { get } // min of the three confidences
}

public struct AnalysisAudio: Sendable, Equatable {
    public let sampleRate: Double
    public let samples: [Float]
    public init(sampleRate: Double, samples: [Float])
    public var frameCount: Int { get }
    public var duration: TimeInterval { get }
}

public struct TrackAnalysisError: Error, Sendable, Equatable, LocalizedError {
    public enum Code: Sendable, Equatable {
        case emptyContentKey, emptyAudio, invalidSampleRate, nonFiniteSample
        case invalidReaderAudio
    }
    public let code: Code
    public let message: String
}

public actor TrackAnalyzer {
    public init(cacheDirectory: URL? = nil)
    public func analyze(
        contentKey: String,
        audio: AnalysisAudio
    ) async throws -> TrackAnalysis
    public func analyze(
        contentKey: String,
        reader: DabPCMReader
    ) async throws -> TrackAnalysis
    public func cachedAnalysis(for contentKey: String) -> TrackAnalysis?
    public func removeCachedAnalysis(for contentKey: String)
}
```

### Behavior and limits

- **Input validation:** `contentKey` must be non-empty; `sampleRate` must be
  finite and positive; samples must be non-empty and all finite. Violations
  throw `TrackAnalysisError` with the corresponding `Code`. Input is validated
  when analysis runs on a cache miss; a cache hit returns the cached result for
  the content key without inspecting `audio` or consuming a reader.
- **Bounded-memory streaming:** both `analyze(contentKey:audio:)` and
  `analyze(contentKey:reader:)` feed the same incremental feature extractors
  in blocks. The analyzer never retains the complete mono PCM buffer: working
  memory is bounded to validation blocks, one 250 ms energy accumulator, a
  10 ms onset ring plus autocorrelation/phase accumulators for the fixed
  `80...180` BPM lag range, one 4096-sample key window, and at most 256 key
  chroma vectors. `energy.samples` (about four per second) and
  `tempo.beatTimes` (about one per beat) still scale with analyzed duration as
  part of the returned and cached analysis. `AnalysisAudio` callers already
  hold their input array; the reader path processes and discards each chunk as
  it arrives, so its memory use does not grow with track length. There is no
  built-in maximum duration, stream-length, or maximum-concurrent-analysis
  policy in DabMix: hosts choose duration/liveness caps (for example DabMusic's
  current 8-minute finite-entry cap), concurrency/deduplication, and
  cancellation according to product policy.
- **PCM reader input:** `analyze(contentKey:reader:)` consumes the reader as
  its single logical consumer and owns/cancels it for the call (cache hits,
  completion, and errors cancel the reader). Chunks must begin at entry media
  frame `0`, be strictly contiguous, use one positive finite sample rate,
  contain at least one frame, and have equal-length stereo channels; stereo
  chunks are downmixed by averaging left and right, then processed to mono
  in order at the chunk sample rate. Malformed, gapped, inconsistent, or
  partial input
  (for example a late-attached history window starting after frame `0`) throws
  `TrackAnalysisError(.invalidReaderAudio)` rather than caching partial
  analysis. `DabPCMReaderError` values (resolver/network/decode/backpressure/
  sourceInterrupted/etc.) propagate unchanged. Task cancellation cancels the
  reader and throws `CancellationError`. Externally cancelling the reader
  concurrently with analysis is unsupported because cancellation and EOF are
  both surfaced as `nextChunk() == nil`; cancel the analysis task or let the
  analyzer own the reader. Reader options are host-chosen; attached readers
  have bounded playback-history/queue behavior documented by DabPlayer. A
  slow attached reader fails with `.bufferOverflow` without affecting
  playback. `.playbackWindow` (default) attached to a long prefetched entry
  cannot read past that producer's playback ring/history capacity; `.fullEntry`
  enables full-entry decode-ahead reuse (temporary disk spool for overflow)
  from frame 0 through EOF for a prefetched/ready producer, while an
  already-playing entry whose history was evicted or a late second reader may
  start at the retained window. Source preflight via
  `DabMixPlayer.probePCMEntry` reuses producer metadata for owned entries and
  otherwise performs a fresh `.prefetch` resolver/header/container probe;
  failures are `DabPCMReaderError`.
- **Tempo and beat grid:** 10 ms RMS onset envelope and normalized
  autocorrelation in the `80...180` BPM search range; beat phase is selected by
  maximizing onset strength on the periodic grid. `bpm == 0`, empty
  `beatTimes`, and confidence `0` indicate no periodic tempo was measurable.
  Tempo is advisory and constrained to that BPM range; octave ambiguity outside
  the search range is resolved only within the range.
- **Key:** 4096-point Hann-windowed FFT chroma over 55...2000 Hz, correlated
  against Krumhansl major/minor profiles. As the stream advances, candidate
  windows every 2048 input frames are selected on a deterministic doubling
  hop stride so at most 256 evenly distributed chroma frames are retained
  (bounded memory independent of track length). Confidence is the clamped
  correlation scaled by window coverage; all-zero confidence means no tonal
  content was measured (default C major). Only major/minor key estimation is
  provided; modulation/key-change tracking is not. Algorithm version `"2"`
  introduces the streaming accumulators and stride-sampled key windows; cache
  entries from version `"1"` are treated as misses and rebuilt.
- **Energy:** whole-input RMS and peak amplitude plus non-overlapping 250 ms
  RMS windows (`EnergySample.time` is the window start). Energy confidence is
  `min(1, duration / 0.25)`.
- **Cue points:** first beat, last beat (only when tempo confidence is positive),
  and the highest-energy window, sorted by time then kind. No structural
  segmentation or intro/outro classifier is provided.
- **Overall confidence:** conservative minimum of tempo, key, and energy
  confidences. Consumers must still inspect individual features and apply
  their own thresholds; AutoMix planning in §9 consumes these confidences and
  applies configurable thresholds plus configured-crossfade fallback.
- **Cache:** derived JSON is stored under `Caches/DabMix/Analysis` by default or
  in the injected `cacheDirectory`. The cache filename is the SHA-256 of
  `algorithmVersion + contentKey`; stored payloads are verified to match both
  before use. Missing, corrupt, mismatched, or stale-version entries are
  treated as misses and rebuilt. Writes are atomic and cache I/O failures do
  not fail analysis. Cache entries contain only the analysis value, never
  audio, URLs, or service metadata. `removeCachedAnalysis(for:)` removes the
  current-version entry.
- **Concurrency and cancellation:** `TrackAnalyzer` is an actor for cache
  coordination; CPU analysis runs in a detached utility task and checks
  cooperative cancellation, throwing `CancellationError` when cancelled.
  Analysis is never on the playback or audio render path. The actor does not
  impose a concurrency semaphore: callers can start multiple analyses
  concurrently and should limit/deduplicate them at the host layer.
- **Current integration boundary:** analysis accepts either host-supplied
  complete mono PCM (`AnalysisAudio`) or a `DabPCMReader` from DabPlayer
  (`DabMixPlayer.makePCMReader` / `DabPlayer` / `DabMixer` factories or
  `DabPCMReader.open`). No analysis runs automatically; the host explicitly
  invokes it.
- **Product integration decision (2026-12-26):** DabMusic will not add a
  second decoder for analysis. DabPlayer `1d50e91` (1.6.0) provides the public
  decoded-PCM `DabPCMReader` capability (chunk layout, timeline/trim,
  attached active/prefetch reuse including `.fullEntry` decode-ahead
  disk-spooled reuse, standalone decode, cancellation/backpressure semantics,
  and `DabPCMSourceInfo` preflight; ADRs 0005/0006); DabMix exposes
  `DabMixPlayer.makePCMReader`, `DabMixPlayer.probePCMEntry`, and
  `TrackAnalyzer.analyze(contentKey:reader:)` to consume it. DabMusic may
  enable AutoMix when ready; until then crossfade works unchanged and absent
  analysis falls back to configured crossfade. `contentKey` stays host-supplied
  (for example song ID plus quality/version, or a local file identifier);
  reader/provider limits (ring-window vs `.fullEntry` spool, slow attached
  reader `.bufferOverflow`, standalone independent decode, unknown-duration
  stream probe/cancellation) remain documented in DabPlayer and §12.

## 8. Real-time and concurrency rules

- `DabMixPlayer` and `DabMixPlayerDelegate` are main-actor isolated; callbacks
  and state updates are ordered on the main actor.
- Decoding, preload, and resolution run off the main and audio threads inside
  DabPlayer. DabMix adds no locks, allocation, or concurrency hops to any audio
  render callback: gain evaluation is performed by DabPlayer's documented
  lock-free render path from immutable envelopes built on the main actor.
- The 20 ms main-actor tick task is not an audio gain path. It only starts
  preload, installs the transition schedule/envelopes ahead of the boundary,
  notices completion at the shared bus frame, and is cancelled on stop/end/
  deinit as well as while quiescent paused (paused with no active transition
  or pending rate recovery); it is restarted on resume or whenever playback,
  transition, or recovery work needs it again.
- Analysis in §7 is opt-in, off the main/audio threads, deterministic, cached
  locally by content key with the algorithm version, and cancellable; it never
  blocks playback start or runs on the render path.
- AutoMix planning in §9 is pure value planning over completed analyses;
  plan application only validates and schedules existing frame-based deck
  starts/envelopes on the main actor and never runs on the render path.
- Automated tests must not depend on the live network; injected sources, local
  fixtures, or local test servers are required.

## 9. AutoMix planning (Milestone 3 — implemented)

The planner decides whether a beat-aligned equal-power crossfade is
appropriate and where it starts, and the player can apply the plan with
frame-level bus scheduling. It does not perform beat matching/tempo sync, key
shifting, EQ/filter sweeps, energy shaping, or incoming start-offset
selection. Configured crossfade fallback remains the guaranteed baseline.
Analysis remains separate and host-invoked; the planner never calls
`TrackAnalyzer` or decodes audio.

### Public API

```swift
public struct AutoMixConfiguration: Sendable, Equatable {
    public static let defaultMinimumTempoConfidence = 0.5
    public static let defaultMinimumKeyConfidence = 0.5
    public static let defaultMinimumEnergyConfidence = 0.5

    public var minimumTempoConfidence: Double
    public var minimumKeyConfidence: Double
    public var minimumEnergyConfidence: Double

    public init(
        minimumTempoConfidence: Double = AutoMixConfiguration.defaultMinimumTempoConfidence,
        minimumKeyConfidence: Double = AutoMixConfiguration.defaultMinimumKeyConfidence,
        minimumEnergyConfidence: Double = AutoMixConfiguration.defaultMinimumEnergyConfidence
    )
}

public enum AutoMixStrategy: String, Codable, Sendable, Equatable {
    case beatAlignedCrossfade
    case configuredCrossfade
}

public enum AutoMixFallbackReason: String, Codable, Sendable, Equatable {
    case missingOutgoingAnalysis
    case missingIncomingAnalysis
    case staleAnalysisVersion
    case lowTempoConfidence
    case lowKeyConfidence
    case lowEnergyConfidence
    case missingBeatGrid
    case incompatibleKey
    case unsupportedDuration
    case noAlignedBeat
}

public struct AutoMixPlanningInput: Sendable, Equatable {
    public var outgoingAnalysis: TrackAnalysis?
    public var incomingAnalysis: TrackAnalysis?
    public var outgoingDuration: TimeInterval
    public var currentTime: TimeInterval
    public var configuredCrossfadeSeconds: Int

    public init(
        outgoingAnalysis: TrackAnalysis? = nil,
        incomingAnalysis: TrackAnalysis? = nil,
        outgoingDuration: TimeInterval,
        currentTime: TimeInterval = 0,
        configuredCrossfadeSeconds: Int = DabMixConfiguration.defaultCrossfadeSeconds
    )
}

public struct AutoMixPlan: Sendable, Equatable {
    public let strategy: AutoMixStrategy
    public let crossfadeSeconds: Int       // clamped configured fallback seconds
    public let startTime: TimeInterval?    // outgoing timeline; nil on fallback
    public let duration: TimeInterval?     // effective overlap; nil on fallback
    public let confidence: Double          // 0...1; 0 on fallback
    public let fallbackReason: AutoMixFallbackReason?
    public let outgoingAlgorithmVersion: String?
    public let incomingAlgorithmVersion: String?
}

public struct AutoMixPlanner: Sendable {
    public init(configuration: AutoMixConfiguration = AutoMixConfiguration())
    public func plan(_ input: AutoMixPlanningInput) -> AutoMixPlan
}
```

### Planning rules

- `AutoMixConfiguration` thresholds are stored clamped to `0...1`; non-finite
  threshold input becomes `1` (strict). Thresholds affect only eligibility,
  never cached analysis values.
- Inputs are normalized deterministically: `configuredCrossfadeSeconds` uses
  `DabMixConfiguration.clampCrossfadeSeconds` (`1...12`, default `6`);
  `currentTime` is clamped to `>= 0` and non-finite current time is treated as
  `0`; `outgoingDuration` must be finite and positive or planning falls back.
- **Fallback priority** (first applicable rule decides the reason, so output
  is deterministic):
  1. missing outgoing analysis → `.missingOutgoingAnalysis`
  2. missing incoming analysis → `.missingIncomingAnalysis`
  3. either analysis `algorithmVersion != TrackAnalysisAlgorithm.version` →
     `.staleAnalysisVersion`
  4. either tempo confidence below `minimumTempoConfidence` →
     `.lowTempoConfidence`
  5. either key confidence below `minimumKeyConfidence` →
     `.lowKeyConfidence`
  6. either energy confidence below `minimumEnergyConfidence` →
     `.lowEnergyConfidence`
  7. either analysis has an empty beat grid → `.missingBeatGrid`
  8. key pair is not compatible per the table below → `.incompatibleKey`
  9. outgoing duration is not finite or not positive → `.unsupportedDuration`
  10. no eligible outgoing beat can produce a fade ending at track end →
      `.noAlignedBeat`
- **Key compatibility table:**
  - same tonic (same or parallel mode) is compatible;
  - relative major/minor is compatible: major tonic is
    `(minorTonic + 3) mod 12` (for example C major with A minor);
  - same-mode keys whose tonics differ by `±5` or `±7` semitones (perfect
    fourth/fifth) are compatible;
  - all other pairs are incompatible and fall back to configured crossfade.
- **Beat-aligned plan:** eligible outgoing beat times are finite values with
  `beatTime >= max(0, currentTime)` and effective overlap
  `outgoingDuration - beatTime` inside `1...12` seconds. The candidate closest
  to `outgoingDuration - configuredCrossfadeSeconds` wins; ties choose the
  later candidate. An accepted plan has:
  - `strategy == .beatAlignedCrossfade`
  - `startTime == beatTime`
  - `duration == outgoingDuration - beatTime` (continuous seconds in `1...12`)
  - `confidence ==` minimum of the six feature confidences (tempo, key, and
    energy for both analyses)
  - `fallbackReason == nil`
- **Configured fallback plan:** when any rule above triggers, the plan has
  `strategy == .configuredCrossfade`, `startTime == nil`, `duration == nil`,
  `confidence == 0`, the clamped `crossfadeSeconds`, the first matching
  `fallbackReason`, and analysis version provenance when available. The host
  must use the existing configured crossfade scheduling/fallback semantics
  (short/unknown/failed behavior remains unchanged); the planner never cuts
  playback or invents a degraded smart transition.
- **Duration semantics:** configured fallback crossfade keeps whole seconds
  `1...12`. A beat-aligned AutoMix plan has an explicit continuous effective
  duration inside `1...12` derived from the chosen outgoing beat to the
  natural track end; it is neither rounded to a whole second nor allowed to
  start/end outside the track.
- **Behavior boundaries:** incoming entries still start at their first frame,
  gain curves remain equal-power, and plan application preserves the single
  logical session and existing transition events. Planning is pure and
  deterministic; it performs no I/O, decoding, analysis invocation, cache
  access, or network calls.

### Player integration

- `replaceUpcoming(_ entries:autoMixPlan:)` stages the optional plan together
  with the first upcoming entry. Passing an empty array clears the staged
  entry, preload, and plan. Calling it with a new entry or plan replaces the
  previous staged plan.
- A `.beatAlignedCrossfade` plan is applied only when the active deck is
  seekable, playing, and has a known finite positive duration, and the plan
  is usable against the actual frame timeline:
  - both analysis provenance versions equal `TrackAnalysisAlgorithm.version`;
  - `startTime` and `duration` are finite, `startTime >= 0`, and
    `duration` is in `1...12` seconds;
  - the plan's rounded start frame is not before the active deck's current
    rendered frame when checked;
  - the plan's rounded end frame (`startTime + duration`) matches the active
    deck's rounded duration frame within one frame;
  - the effective fade frame count derived from the actual track end is
    positive, within `1...12` seconds, and within one frame of the rounded
    plan duration.
- When a usable AutoMix plan exists, it determines the schedule (including
  shortening the fade to remaining time if the incoming entry is shorter),
  suppresses the pre-scheduled short-track gapless fallback until the plan
  starts, and uses the existing equal-power envelopes, frame-based
  `start(atBusFrame:)`, transition events, and single logical entry switch.
  `transitionBegan.duration` reports the effective duration. Plan duration
  may be continuous seconds inside `1...12`.
- If the plan is `nil`, `.configuredCrossfade`, stale, malformed, mismatched
  to the active duration (more than one frame), or its start frame has already
  passed before scheduling, the player falls back to the existing configured
  crossfade/gapless rules using `DabMixPlayer.crossfadeSeconds`. A fallback
  plan's `crossfadeSeconds` does not override the player's configured value;
  the host should configure planner input and player with the same value.
- The plan is consumed when a transition starts or a gapless fresh handoff
  begins, and is cleared on `play`, `stop(clearQueue: true)`, and when no
  upcoming entry remains. The player does not verify content-key/entry
  identity between the analyses and staged entry; the host is responsible
  for pairing a plan with the matching outgoing/incoming entries.

## 10. Later milestones (not implemented)

- **Further smart DSP beyond Milestone 4C:** arbitrary EQ bands/shelves/boosts,
  per-deck custom effect chains, key shifting, outgoing-deck tempo changes,
  incoming start-offset/beat-phase selection, and per-frequency energy
  adaptation remain future work beyond §14/§15.
- **Incoming start-offset or beat-phase planning beyond 4A:** current AutoMix
  plans start on outgoing beats; 4A beat matching aligns beat pairs through
  the incoming rate and computed start while incoming always starts at frame
  0. Skipping incoming intro/offset selection remains future work.
- **Automatic analysis invocation:** DabPlayer provides optional `DabPCMReader`
  PCM chunks, but DabMix never starts analysis automatically on
  `play`/preload/tick/render. The host opts in by creating a reader and calling
  `TrackAnalyzer`; analysis streams chunks into bounded feature accumulators
  without retaining complete PCM.

## 11. Versioning

- Semver applies to SwiftPM source compatibility. Removing or renaming public
  API, or changing documented transition, timing, or loudness semantics,
  requires a major version bump.
- Additive API whose defaults preserve existing behavior is a minor change;
  fixes that do not alter the contract are patches. Milestone 2 analysis moved
  `DabMix.version` to `0.2.0`; Milestone 3 AutoMix planning and plan
  application moved it to `0.3.0`; Milestone 4A beat-matched transitions,
  per-deck rate application, and DabPlayer pin adoption moved it to `0.4.0`;
  optional PCM-reader analysis input and DabPlayer pin adoption moved it to
  `0.5.0`; bounded-memory streaming analysis (algorithm version `"2"`) and
  additive transition-rate diagnostics moved it to `0.6.0`; DabPlayer 1.6.0
  full-entry prefetched reader/source-preflight adoption and additive
  `probePCMEntry` moved it to `0.7.0`; Milestone 4B filter-sweep planning,
  per-deck filter automation adoption (DabPlayer 1.7.0 pin), staging overloads,
  and diagnostics fields moved it to `0.8.0`; Milestone 4C gradual rate
  recovery planning/player adoption and DabPlayer 1.8.0 continuous rate-ramp
  pin adoption move it to `0.9.0`.
- Update this document, `README.md`, and `docs/adr/` in the same change as any
  contract change.

## 12. Test coverage and known limits

- **Current test coverage:** 89 offline tests pass locally; 3 gated macOS
  hardware validation tests are skipped by default and pass with
  `DABMIX_MAC_REALTIME_VALIDATION=1` (see
  [`macos-realtime-validation.md`](macos-realtime-validation.md)).
  - `CrossfadeTests` covers config clamping, equal-power curve values,
    monotonicity, and schedule/fallback planning.
  - `DabMixPlayerTests` covers the state machine, preload, preload-failure
    reporting (once per failed preload), transition events, framing schedules,
    pause/resume/seek/stop, volume, AutoMix plan application/validation
    (beat-aligned start/duration, suppression of short-track gapless preload,
    mismatch/missed/fallback/stale plans falling back to configured scheduling,
    and shorter-incoming clamping), and beat-match plan application/validation
    (incoming rate + scheduled restore at end frame, rate reset on completion,
    actual incoming duration coverage failure falling back to AutoMix, fallback
    strategy staging, stale provenance fallback, and no rate application on
    fallback) with frame-level fake decks and bus, plus active/ended/cancelled
    `transitionDiagnostics` snapshots delivered from delegate callbacks and
    cleared by session reset, `probePCMEntry` forwarding through
    `DabMixBus` without changing idle playback state, and Milestone 4B filter
    staging/consumption/fallback (per-deck bus-frame filter points for
    beat-matched and beat-aligned schedules, configured/mismatched/stale/
    invalid/shortened no-filter paths, cancellation reset, and diagnostics).
  - `FilterSweepTests` covers accepted beat-match, beat-aligned fallback, and
    AutoMix-only plans, base-plan precedence, every fallback reason and
    priority, cutoff/confidence clamping, timing bounds/read-head
    filtering, energy confidence/content gates, provenance, confidence, and
    determinism.
  - `RateRecoveryTests` covers disabled-by-default recovery, configuration
    clamping (`0...12`, non-finite ->0), accepted beat-match effective recovery
    and remaining-media clamping, rate-`1.0`/fallback/configured nil recovery,
    determinism, and preservation of existing plan fields/provenance.
  - `ManualRenderingTests` drives `DabMixPlayer` through an AVAudioEngine
    offline manual-rendering bus (`DabMixBus` test implementation) and checks
    rendered PCM samples for equal-power crossfade per frame, exact overlap
    boundaries, exact short-track gapless handoff, unknown-duration fallback,
    and failed-preload fallback.
  - `RealMixerManualRenderingTests` drives the production `DabMixerBus` /
    `DabMixerDeck` adapters over a real `DabMixer` created with
    `DabMixerRenderingMode.manualRendering` via
    `DabMixer.renderOffline(frames:)`, using generated local FLAC fixtures. It
    checks rendered PCM samples for equal-power crossfade per frame, exact
    overlap boundaries, exact short-track gapless handoff on the real
    `DabMixer`/`DabDeck` graph, failed-preload fresh-start fallback with a
    resolver that fails once (including the single `.preloadFailed` event),
    a beat-aligned AutoMix plan applied to real rendered PCM, a beat-matched
    plan with per-deck WSOLA incoming rate, media-span-corrected equal-power
    envelopes, rate restore, ended diagnostics, and natural end on real rendered
    PCM, and `DabMixPlayer.makePCMReader` attached active/prefetched-entry
    analysis via `TrackAnalyzer` without changing playback state, plus
    `probePCMEntry` producer-metadata reuse, `DabPCMReaderError` propagation,
    and `.fullEntry` attached analysis of a prefetched entry larger than the
    playback ring with spooled overflow and no duplicate resolver call, plus
    real `DabMixer` manual-rendering filter-sweep checks: pre-fade/post-fade
    sample-exact bypass, high-frequency attenuation with open-to-minimum cutoff
    sweep, diagnostics/deck-point cleanup, and filter + WSOLA beat-match rate
    restore with finite stereo output, plus Milestone 4C gradual-rate-recovery
    checks: exact ramp endpoints, mid-fade constant rate, post-fade linear ramp
    clock progression, scalar/ramp hold until recovery completion, recovery
    settlement and diagnostics, natural end, and filter/rate coexistence.
  - `StreamingAnalysisTests` verifies arbitrary chunk boundaries produce the
    same analysis as full-array input and a 9-minute incremental stream stays
    within the bounded 256-frame key buffer while producing expected duration,
    tempo, key, energy windows, and confidence.
  - `PCMReaderAnalysisTests` covers standalone `DabPCMReader` mono/stereo
    analysis equivalence, cache-hit reader cancellation without consuming,
    propagated `DabPCMReaderError`, chunk timeline/contiguity/sample-rate/
    stereo-length validation, mono downmix, invalid sample errors, empty
    streams, and task cancellation cancelling the reader. The production
    `DabMixerBus`/`DabMixPlayer` path is additionally covered for `.fullEntry`
    prefetched decode-ahead analysis and `probePCMEntry` forwarding/reuse.
  - `TrackAnalysisTests` covers silent-input confidence, synthetic 120 BPM
    click-track tempo/beat grid/cue points, major/minor triad key detection,
    energy curve and peak cue, deterministic results, cache reuse, cache key
    versioning, corrupt/stale cache rebuild, validation errors, and
    cancellation.
  - `AutoMixPlannerTests` covers every AutoMix fallback reason and priority,
    confidence-threshold boundaries and clamping, the key compatibility table,
    unsupported durations, beat candidate bounds/ordering, tie-breaking,
    configured-duration clamping, playhead filtering, provenance, confidence,
    and determinism.
  - `BeatMatchPlannerTests` covers AutoMix fallback layering, every beat-match
    fallback reason and priority, tempo/adjustment-range clamping, incoming
    duration/coverage rules, pair geometry/currentTime/no-aligned-beat,
    desired-start/tie-break selection, accepted rates/confidence/provenance,
    fallbackPlan layering, and determinism.
  - `MacRealtimeValidationTests` (gated by `DABMIX_MAC_REALTIME_VALIDATION=1`)
    runs real-time hardware playback of beat-matched and filter-sweep
    beat-matched transitions through a real `DabMixerBus`. The 4A case checks
    incoming rate/clock, frame-scheduled restore, transition/end events, tap
    PCM, underruns, and natural end; three consecutive hardware runs passed on
    AirPods Pro 24 kHz with listener audibility confirmation. The 4B filter
    case adds 3,000/4,000 Hz fixtures and `FilterSweepPlan` (minimum cutoff
    300 Hz), checks active/ended filter diagnostics, per-deck filter points
    and cleanup, rate/clock restore, events, tap PCM, underruns, and natural
    end; three consecutive hardware runs passed on AirPods Pro 48 kHz (with
    non-silent tap verification; subjective sweep listening confirmation not
    separately recorded). The 4C rate-recovery case adds a 1.5 s linear
    recovery to a beat-matched + filter-sweep transition, checks mid-fade
    constant rate, ramp endpoints, post-fade scalar hold/diagnostics, recovery
    completion/settlement, filter cleanup, events, tap PCM, underruns, and
    natural end; three consecutive hardware runs passed on MacBook Pro
    Speakers 44.1 kHz with zero sampled underruns. See
    [`macos-realtime-validation.md`](macos-realtime-validation.md).
- **Unknown-duration fallback coverage:** the sample-level unknown-duration
  fallback check lives in the injected-bus `ManualRenderingTests`; the
  real-mixer tests cover crossfade, short-track handoff, and failed-preload
  fresh start.
- **Post-end fallbacks:** unknown-duration tracks and failed-preload fresh
  starts cannot be scheduled to an exact boundary frame. They start after the
  end event is reconciled on the main actor, which can leave a short
  render-buffer/event-latency gap. Known-duration short tracks are scheduled
  frame-exactly.
- **Single upcoming entry:** only the first entry passed to
  `replaceUpcoming(_:)` is staged; queue ownership and multi-entry lookahead
  remain with the host.
- **No manual transition trigger:** transitions are automatic when a staged
  upcoming entry is ready near the track boundary; there is no explicit
  "crossfade now" command in this milestone.
- **Seek during transition:** seeking cancels the transition rather than
  seeking both decks together; hosts must treat the transition as ended.
- **Analysis input boundary and reader limits:** DabMix accepts either
  host-supplied decoded mono PCM (`AnalysisAudio`) or DabPlayer's optional
  `DabPCMReader` chunks (`makePCMReader` + `TrackAnalyzer.analyze(reader:)`),
  and remains decoder/network/service-free. Analysis is still opt-in and
  host-invoked; DabMusic may enable AutoMix when ready. Reader chunks must be
  complete from entry frame 0 and contiguous: late-attached partial history
  windows are rejected (`invalidReaderAudio`) rather than cached under the
  full content key. Attached readers reuse active/prefetched decode/network
  paths but have bounded history/queue and can fail with `.bufferOverflow` for
  slow consumers; with default `.playbackWindow` a prefetched reader is
  limited by the producer's playback ring/history until playback consumes.
  `DabMixPlayer.probePCMEntry` reuses owned producer metadata or performs a
  fresh `.prefetch` probe to report `DabPCMSourceInfo`; after preflight,
  `options.mode = .fullEntry` lets a prefetched/ready producer decode ahead to
  EOF, spooling playback overflow to temporary disk, so analysis gets frame 0
  through EOF without a second resolver/network/decode pass while playback
  preload/ring state stays unchanged. Late `.fullEntry` attachment after
  history eviction starts at the retained window (and standalone readers
  ignore the mode, decoding independently). Unknown-duration streams have
  `entryDuration == nil` and need end-of-stream or cancellation; probe reports
  them non-finite. Provider errors propagate as `DabPCMReaderError`. Reader
  input is consumed incrementally into fixed-size feature accumulators; no
  complete PCM buffer is retained, so working memory does not grow with track
  length (returned feature arrays still scale with duration; injected
  `.fullEntry` disk spool scales with decode-ahead length; see §7).
- **Analysis algorithm limits:** tempo search is bounded to `80...180` BPM,
  key detection is major/minor only with a bounded streaming stride sample of
  at most 256 chroma windows, energy uses 250 ms windows, and there is no
  structural/modulation segmentation. All features are advisory and carry
  confidence. No built-in maximum duration or concurrency cap is imposed;
  hosts align their own caps/deduplication and cancellation policy with
  product requirements.
- **AutoMix planning and integration limits:** AutoMix planning itself only
  computes a beat-aligned equal-power start/duration or configured fallback;
  beat-matched tempo/phase planning is the separate Milestone 4A surface in
  §13. AutoMix does not do EQ/filter sweeps, key shift, energy shaping, or
  incoming start-offset selection. Plan duration can be continuous seconds in
  `1...12`; configured fallback remains whole-second. The host must supply
  matching analyses/plans and pair a plan with the matching outgoing/incoming
  entries; the player validates plan versions and frame timeline fit but not
  content-key identity. Stale, malformed, mismatched, fallback, or
  already-started plans use the player's configured crossfade semantics.
  Analysis/planning still do not run automatically from `DabPlayer`
  playback/streams.
- **Hardware validation and event timing:** macOS real-time validation on the
  current default AirPods Pro Bluetooth 24 kHz route is recorded in
  [`macos-realtime-validation.md`](macos-realtime-validation.md); built-in
  speakers (44.1 kHz), iOS devices, route changes during a beat-matched fade,
  and subjective WSOLA quality/overload stress remain manual follow-ups.
  `transitionBegan`/`currentEntryChanged` are emitted when the transition
  schedule is installed (currently about 0.15 s of internal scheduling lead
  before audible fade start; the lead is not a public timing guarantee and may
  change, so hosts must not hard-code it), while `transitionEnded` is
  reconciled on a tick after the end bus frame; wall-clock event delta for a
  1.0 s fade is about 1.14 s even though the rendered fade is exactly 1.0 s.
  `DabMixPlayer.transitionDiagnostics` lets hosts observe the applied incoming
  rate/restore schedule and the player's `1.0` reset at finish/cancel without
  relying on event wall-clock timing.
- **Milestone 4A beat-match limits:** the outgoing deck stays at rate `1.0`;
  only the incoming deck is time-stretched to `outgoingBPM / incomingBPM`
  within the configured adjustment window and restored to `1.0` at transition
  end (no gradual ramp). DabPlayer's per-deck rate uses streaming WSOLA:
  supported range `0.25...4.0` (DabMix default beat-match window ±8%), grain
  switch may lag a scheduled rate change by at most one 256-output-frame
  synthesis block (~5.8 ms at 44.1 kHz) while timeline/clock/end integration is
  exact, extreme ratios may show grain artifacts, and non-unit streaming needs
  sufficient FIFO/ring lookahead or normal buffering/underrun occurs. No key
  shift, outgoing tempo change, EQ/filter sweep, incoming intro skip, or
  automatic analysis/planning is included; Milestone 4B filter sweeps are the
  separate opt-in §14 layer over accepted beat-matched/AutoMix transitions and
  are never applied to configured fallback or gapless paths.
- **Milestone 4B filter-sweep limits:** only a single fixed 2-pole
  Butterworth-like low-pass filter per deck (`Q = 1/sqrt(2)`, unity DC gain,
  no resonance/EQ bands/shelves/boosts) with one shared cutoff per deck and
  independent stereo state is available. The outgoing sweep closes open to
  `minimumCutoffHz`, the incoming sweep opens minimum to open and reaches
  explicit bypass at the fade end; open cutoff is
  `min(20_000, sampleRate * 0.45)` and the planned minimum must be below it.
  DabPlayer uses a fixed 128-output-frame wet/dry smoothing window at
  bypass/finite boundaries and recomputes biquad coefficients per output frame
  during sweeps; filtering changes spectral balance/loudness during the fade
  (no makeup gain) and is scheduled only on accepted smart transition
  schedules. Filter plans are not content-key checked and remain host-paired.
  Real-time hardware validation of filter sweeps
  passed three consecutive runs on AirPods Pro 48 kHz with zero sampled
  underruns and non-silent tap output; iOS devices, built-in 44.1 kHz
  speakers, route switches during sweeps, CPU/thermal profiling, and
  subjective sweep listening confirmation remain follow-up (manual-rendering
  real-mixer plus fake-deck tests cover the DSP/planning contract). No
  arbitrary effect chains, key
  shift, outgoing tempo change, incoming offset, or energy-adaptive sweep
  shape is included; gradual rate recovery is implemented in §15.
- **Milestone 4C rate-recovery limits:** gradual recovery is an opt-in linear
  two-endpoint ramp (`BeatMatchConfiguration.rateRecoveryDuration` default
  `0`, clamped `0...12` s) applied only to accepted beat-matched plans with a
  non-1.0 rate; effective duration is clamped to remaining incoming media
  after fade coverage. Invalid actual media coverage falls back to 4A abrupt
  restore; recovery is nil for rate `1.0`, fallback/configured plans, and zero
  duration. The player cancels active recovery before scheduling a new
  crossfade and waits for recovery completion before gapless handoff;
  pause/resume follows DabPlayer absolute bus-frame semantics (shared bus
  frames may advance while paused). `transitionEnded(completed: true)` may be
  emitted with `restoredToUnity == false` while recovery continues; diagnostics
  updates to true on recovery completion/cancel. No curved/multi-segment
  recovery profiles, outgoing tempo changes, key shift, adaptive recovery
  duration, or incoming offset are included. Gated macOS hardware validation
  passed 3 consecutive runs on built-in 44.1 kHz speakers (0 sampled
  underruns); iOS device/CPU/thermal and subjective listening checks remain
  follow-up.

## 13. Milestone 4A — Beat-matched transitions (implemented)

Milestone 4A is implemented in `0.4.0` against DabPlayer
`401dd8f1dd362e8654fae22dc198de13f6e2fa29`; see
[`docs/adr/0004-beat-matched-transitions.md`](adr/0004-beat-matched-transitions.md).

Milestone 4A covers a beat-matched equal-power crossfade during the overlap.
EQ/filter sweeps, key shifting, outgoing-deck tempo changes, gradual rate
ramps, and incoming start-offset skipping are explicitly out of scope for 4A.
The opt-in Milestone 4B filter sweep is implemented as a separate §14 layer;
other smart DSP remains future work.

### 13.1 DabPlayer capability adopted

DabPlayer `401dd8f` adds the additive public per-deck pitch-preserving
playback-rate capability (DabPlayer's own ADR 0004) on the shared
`DabMixer`/`DabDeck` surface:

```swift
public enum DeckPlaybackRateRange {
    public static let minimum: Float = 0.25
    public static let maximum: Float = 4.0
    public static func clamp(_ rate: Float) -> Float
}

public struct DeckPlaybackRatePoint: Sendable, Equatable {
    public var busFrame: Int64
    public var rate: Float
    public init(busFrame: Int64, rate: Float)
}

// On DabDeck:
public var playbackRate: Float { get set }       // scalar, default 1.0
public private(set) var playbackRateSteps: [DeckPlaybackRatePoint] { get }
public func setPlaybackRate(_ rate: Float, atBusFrame frame: Int64)
public func clearPlaybackRateSchedule()
```

- Rate is pitch-preserving time stretch (streaming WSOLA in the shared mix
  callback), not raw resampling pitch shift. One deck's rate does not alter
  another deck. Scalar rate is clamped `0.25...4.0` and non-finite becomes
  `1.0`.
- Rate can be set before a scheduled `start(atBusFrame:)` so it applies from
  the first consumed entry frame. `setPlaybackRate(_:atBusFrame:)` schedules
  immutable bus-frame steps evaluated by the render callback; a restore to
  `1.0` at a transition end frame is frame-accurate in the media ruler, clock,
  and natural-end integration.
- Known DabPlayer limits documented in its interface/ADR 0004: the WSOLA grain
  boundary can lag an already-engaged rate change by at most one
  256-output-frame synthesis block (~5.8 ms at 44.1 kHz) while timeline/clock/
  end integration remains exact; the supported `0.25...4.0` range may produce
  grain artifacts at extreme ratios; non-unit streaming needs enough FIFO/ring
  lookahead and otherwise reports normal buffering/underrun/frozen media ruler;
  there is no key shift, EQ/filter chain, or gradual rate ramp.
- DabPlayer's pin is recorded in `Package.swift`, `Package.resolved`, and
  `AGENTS.md`; it was bumped in the same adoption work.

### 13.2 Public API

```swift
public struct BeatMatchConfiguration: Sendable, Equatable {
    public static let defaultMaximumTempoAdjustment = 0.08

    public var maximumTempoAdjustment: Double // clamped 0...0.5; non-finite -> 0
    public var fallback: AutoMixConfiguration

    public init(
        maximumTempoAdjustment: Double = BeatMatchConfiguration.defaultMaximumTempoAdjustment,
        fallback: AutoMixConfiguration = AutoMixConfiguration()
    )
}

public enum BeatMatchStrategy: String, Codable, Sendable, Equatable {
    case beatMatchedCrossfade
    case fallback
}

public enum BeatMatchFallbackReason: String, Codable, Sendable, Equatable {
    case autoMixFallback
    case invalidTempo
    case tempoAdjustmentOutOfRange
    case unsupportedIncomingDuration
    case noAlignedBeatPair
    case insufficientIncomingDuration
}

public struct BeatMatchPlanningInput: Sendable, Equatable {
    public var outgoingAnalysis: TrackAnalysis?
    public var incomingAnalysis: TrackAnalysis?
    public var outgoingDuration: TimeInterval
    /// Incoming media duration in seconds; nil/unknown/non-positive means
    /// beat matching cannot verify material coverage and falls back.
    public var incomingDuration: TimeInterval?
    public var currentTime: TimeInterval
    public var configuredCrossfadeSeconds: Int

    public init(
        outgoingAnalysis: TrackAnalysis? = nil,
        incomingAnalysis: TrackAnalysis? = nil,
        outgoingDuration: TimeInterval,
        incomingDuration: TimeInterval? = nil,
        currentTime: TimeInterval = 0,
        configuredCrossfadeSeconds: Int = DabMixConfiguration.defaultCrossfadeSeconds
    )
}

public struct BeatMatchPlan: Sendable, Equatable {
    public let strategy: BeatMatchStrategy
    /// Outgoing deck rate; `1.0` for an accepted plan, nil on fallback.
    public let outgoingPlaybackRate: Double?
    /// Incoming deck rate; `outgoingBPM / incomingBPM`, nil on fallback.
    public let incomingPlaybackRate: Double?
    /// Outgoing-track start time in seconds; nil on fallback.
    public let startTime: TimeInterval?
    /// Effective overlap duration in seconds; nil on fallback.
    public let duration: TimeInterval?
    /// Accepted plan: fallback AutoMix plan's confidence; fallback: `0`.
    public let confidence: Double
    public let fallbackReason: BeatMatchFallbackReason?
    /// Always present: the AutoMix plan for the same inputs, used on
    /// beat-match fallback or if the player cannot apply rate scheduling.
    public let fallbackPlan: AutoMixPlan
}

public struct BeatMatchPlanner: Sendable {
    public init(configuration: BeatMatchConfiguration = BeatMatchConfiguration())
    public func plan(_ input: BeatMatchPlanningInput) -> BeatMatchPlan
}
```

### 13.3 Planning rules

- `BeatMatchPlanner` is pure, synchronous, and deterministic. It does not
  decode audio, call `TrackAnalyzer`, access caches, run on the render path, or
  call a service.
- Always compute `fallbackPlan` first using `AutoMixPlanner` with
  `configuration.fallback` over the same outgoing/incoming analyses,
  outgoingDuration, currentTime, and configuredCrossfadeSeconds.
- `maximumTempoAdjustment` is clamped to `0...0.5`; non-finite input becomes
  `0`. The allowed incoming rate window is
  `[1 - maximumTempoAdjustment, 1 + maximumTempoAdjustment]`.
- **Fallback priority** (first matching rule wins; fallback plans have
  `strategy == .fallback`, nil rates/start/duration, `confidence == 0`, and
  the computed `fallbackPlan`):
  1. `fallbackPlan.strategy != .beatAlignedCrossfade` →
     `.autoMixFallback` (inspect `fallbackPlan.fallbackReason` for the
     underlying AutoMix reason; it may be configured-crossfade fallback);
  2. either tempo `bpm` is non-finite or `<= 0` → `.invalidTempo`;
  3. `incomingRate = outgoingBPM / incomingBPM` is non-finite or outside the
     allowed rate window → `.tempoAdjustmentOutOfRange`;
  4. `incomingDuration` is nil, non-finite, or non-positive →
     `.unsupportedIncomingDuration`;
  5. no geometric beat pair qualifies → `.noAlignedBeatPair`;
  6. beat pairs qualify geometrically but none satisfies the incoming media
     coverage rule below → `.insufficientIncomingDuration`.
- **Tempo relationship:** the outgoing deck is anchored at its native tempo
  (`outgoingPlaybackRate == 1.0`); the incoming deck is time-stretched by
  `incomingPlaybackRate = outgoingBPM / incomingBPM`. The outgoing track is
  never retimed in Milestone 4A. Equal-power gain curves are unchanged.
- **Beat pair geometry:** a geometric candidate pair of finite outgoing beat
  `b_out` and incoming beat `b_in` must satisfy:
  - `0 <= b_out < outgoingDuration` and `b_in >= 0`;
  - `startTime = b_out - b_in / incomingPlaybackRate`;
  - `startTime >= max(0, currentTime)`;
  - `duration = outgoingDuration - startTime` inside `1...12` seconds.
  These constraints mean that when the incoming deck starts at frame 0 at
  `startTime`, its beat `b_in` occurs after `b_in / incomingPlaybackRate`
  output seconds, exactly at outgoing timeline `b_out`; during the overlap
  both decks' beat spacing is equal because the incoming rate is matched to
  the outgoing tempo. No incoming media offset is skipped in 4A.
- **Incoming coverage:** a geometric candidate is coverage-eligible only when
  `incomingPlaybackRate * duration <= incomingDuration` (the incoming deck
  starts at media frame 0 and must not run out before the fade ends).
- **Candidate selection:** if the geometric candidate set is empty, fall back
  with `.noAlignedBeatPair`; if it is non-empty but no candidate is
  coverage-eligible, fall back with `.insufficientIncomingDuration`.
  Otherwise, among coverage-eligible candidates choose the pair minimizing
  `abs(startTime - desiredStart)`, where `desiredStart` is the accepted
  `fallbackPlan.startTime` (the beat-aligned AutoMix start), or
  `outgoingDuration - Double(clampedConfiguredCrossfadeSeconds)` if absent.
  Ties choose the later `startTime`, then larger `b_out`, then larger `b_in`.
- **Accepted plan:** `strategy == .beatMatchedCrossfade`,
  `outgoingPlaybackRate == 1.0`,
  `incomingPlaybackRate == outgoingBPM / incomingBPM`, `startTime`/`duration`
  from the selected pair, `confidence == fallbackPlan.confidence`,
  `fallbackReason == nil`, and `fallbackPlan` is the accepted beat-aligned
  AutoMix plan for the same inputs.
- **Beat-match fallback:** any rule above yields `.fallback` with
  `fallbackPlan` (which may still be an accepted AutoMix `.beatAlignedCrossfade`
  plan) and the first `fallbackReason`. The layered fallback is:
  beat-matched crossfade → AutoMix beat-aligned crossfade → configured
  crossfade (with existing short/unknown/failed rules).

### 13.4 Player application (implemented)

- Additive overload `replaceUpcoming(_ entries: [AudioEntry], beatMatchPlan:
  BeatMatchPlan)` takes no default argument (one-argument calls resolve to the
  existing `replaceUpcoming(_:)` / `autoMixPlan:` API). Staging a beat-match
  plan also stages `beatMatchPlan.fallbackPlan` as the AutoMix plan; empty
  entries clear staged entry, both plans, and preload. Entry/plan pairing
  remains the host's responsibility.
- A `.beatMatchedCrossfade` plan is applied only when the active deck is
  seekable, playing, and has known finite positive duration, and the layered
  `fallbackPlan` is an accepted `.beatAlignedCrossfade` plan with both analysis
  versions equal to `TrackAnalysisAlgorithm.version`, plus:
  - `outgoingPlaybackRate == 1.0`;
  - `incomingPlaybackRate` is finite and inside
    `DeckPlaybackRateRange.minimum...maximum` (`0.25...4.0`);
  - `startTime`/`duration` are finite and in bounds, the rounded end frame
    (`startTime + duration`) matches the active deck's rounded duration within
    one frame, the start frame has not passed, and derived fade frames are
    within `1...12` seconds and one frame of the rounded duration;
  - the incoming deck has known finite positive duration and its media frames
    cover `incomingPlaybackRate * fadeFrames` within one frame.
- On a valid plan, incoming playback starts with scalar
  `playbackRate = incomingPlaybackRate` at the frame-scheduled transition
  start; outgoing rate stays `1.0`. Because DabPlayer evaluates gain envelopes
  in deck media frames, the incoming equal-power envelope spans
  `round(fadeFrames * incomingPlaybackRate)` media frames while the outgoing
  envelope remains `fadeFrames` media frames, keeping the equal-power curve
  aligned to output-fade time. A restore step to `1.0` is scheduled at the
  exact transition end bus frame.
- On transition finish/cancel, `play`, stop-with-clear, preload/reset, and
  fresh-fallback paths, deck rates are reset to `1.0` and rate schedules
  cleared/consumed with the existing plan lifecycle. Fallback paths apply
  `fallbackPlan` through the existing AutoMix plan path
  (`.beatAlignedCrossfade` or configured fallback) without applying a rate.
  Beat matching is never required for playback.
- If `strategy == .fallback`, the plan is stale/malformed/mismatched, actual
  incoming media does not cover the required frames, or the start frame has
  passed, the player uses `fallbackPlan` (existing AutoMix/configured rules)
  and applies no rate.
- Plans are consumed/cleared with the same lifecycle as AutoMix plans; no
  planning, analysis, locks, allocations, or actor hops enter the render
  callback or tick task.
- `DabMixPlayer.transitionDiagnostics` exposes the beat-matched incoming rate,
  start/end/restore bus frames, and post-finish/cancel `restoredToUnity` state
  for hosts; fallback transitions report `incomingPlaybackRate == nil` and
  `rateRestoreBusFrame == nil`. The snapshot is prepared before the
  corresponding transition events are emitted and reflects scheduled/player
  deck state, not a hardware audio measurement.
- Duration semantics remain explicit: configured fallback keeps whole seconds
  `1...12`; accepted AutoMix/beat-matched plans may use continuous seconds in
  `1...12`.

### 13.5 Known limits and deferred work beyond 4A

- Outgoing deck is always native rate `1.0`; no outgoing tempo change, key
  shift, energy shaping, incoming start-offset skip, or gradual rate ramp is
  implemented in 4A. Rate restore at transition end is frame-accurate but
  abrupt by design in 4A.
- DabPlayer WSOLA limitations apply: 256-output-frame grain-switch window
  (~5.8 ms at 44.1 kHz) for already-engaged rate changes while timeline/clock/
  end integration stays exact; expected artifacts at extreme rates; non-unit
  streaming needs sufficient FIFO/ring lookahead or normal buffering/underrun
  and frozen media ruler behavior.
- The host must supply decoded PCM analyses, pair the plan with the matching
  outgoing/incoming entries, and keep planner configured seconds aligned with
  the player configuration; the player validates versions, rate bounds, and
  frame timing but not content-key identity.
- Per-deck low-pass filter sweeps were not part of 4A; they are implemented as
  the separate opt-in Milestone 4B layer in §14. Arbitrary EQ/effect chains,
  boosts, key shift, gradual rate ramps, outgoing tempo changes, and incoming
  start-offset selection remain deferred beyond 4B.

## 14. Milestone 4B — Filter-sweep crossfades (implemented)

Milestone 4B is implemented in `0.8.0` against DabPlayer
`1e3dd742544ced35eab71a5f329acc5e67004371` (v1.7.0); see
[`docs/adr/0008-filter-sweep-crossfades.md`](adr/0008-filter-sweep-crossfades.md)
and DabPlayer's ADR 0007. This section describes the implemented public
behavior and limits.

Milestone 4B adds one opt-in smart DSP layer: deterministic low-pass filter
sweeps over the outgoing and incoming decks during an accepted beat-matched or
beat-aligned AutoMix transition. It does not add arbitrary EQ bands, boosts,
key shifting, outgoing-deck tempo changes, gradual rate ramps, incoming
start-offset selection, or custom effect chains; those remain future work.

### 14.1 DabPlayer capability adopted

Milestone 4B adopts DabPlayer `1e3dd742544ced35eab71a5f329acc5e67004371`
(v1.7.0, DabPlayer ADR 0007) via the additive public per-deck filter
automation surface on `DabMixer`/`DabDeck`. DabMix consumes only that public
API and never edits DabPlayer or uses the single-deck equalizer path.

```swift
public struct DeckFilterPoint: Sendable, Equatable {
    public var busFrame: Int64
    public var isBypassed: Bool
    public var cutoffHz: Float
    public init(busFrame: Int64, isBypassed: Bool = false, cutoffHz: Float)
}
// On DabDeck:
public private(set) var filterPoints: [DeckFilterPoint] { get }
public func setFilterPoints(_ points: [DeckFilterPoint])
public func clearFilterPoints()
```

- Per-deck stereo 2-pole Butterworth-like low-pass (`Q = 1/sqrt(2)`, unity DC
  gain, no resonance/boost), exact dry bypass by default and on explicit bypass
  points/before the first point. Cutoff clamps to `20...20_000` Hz and at
  render time to `min(20_000, sampleRate * 0.45)`.
- Points normalize to ascending absolute mixed-bus frames (duplicate frames
  keep the last supplied point). Between consecutive finite points cutoff
  interpolates exponentially (log-frequency); after the last finite point cut
  is held; explicit bypass keeps exact dry until a later finite point. Past
  points apply from the next rendered output frame. Empty input clears the
  schedule; a new schedule replaces the previous one. `filterPoints` is the
  read-only normalized view.
- Fixed 128-output-frame wet/dry smoothing at finite-run start/exit; bypassed
  frames skip filter state processing and preserve exact legacy output at rate
  `1.0` and engaged non-unit WSOLA rates.
- Filtering applies per deck/channel after PCM/WSOLA playback-rate processing
  and before that deck's gain envelope/declick/scalar gain and shared-bus sum;
  `DabMixer.volume` remains a post-sum master gain. Filter automation is
  independent of playback rate and does not alter media timeline,
  `currentTime`/`renderedFrame`/`duration`/clocks/progress/events, natural end,
  gain envelopes, or rate schedules.
- Schedule retained across pause/resume; schedule and filter state clear on
  explicit clear/empty schedule, prepare/load, seek, stop, unload, terminal
  failure, natural end, release, and slot reuse; state resets on timeline
  replacement and inactive/bypass segments. The render callback remains
  lock-free, allocation-free, and free of Objective-C/actor hops; per-deck
  double-precision filter state lives in the control block.
- DabPlayer's `DeckFilterTests` manual-rendering coverage validates bypass
  exactness, attenuation, interpolation, rate interaction, and lifecycle; see
  DabPlayer ADR 0007.

### 14.2 Public API

```swift
public struct FilterSweepConfiguration: Sendable, Equatable {
    public static let defaultMinimumCutoffHz = 300.0
    public static let minimumCutoffHzRange = 80.0...2_000.0
    public static let defaultMinimumEnergyConfidence = 0.5

    public var minimumCutoffHz: Double            // clamped range; non-finite -> default
    public var minimumEnergyConfidence: Double    // clamped 0...1; non-finite -> 1

    public init(
        minimumCutoffHz: Double = FilterSweepConfiguration.defaultMinimumCutoffHz,
        minimumEnergyConfidence: Double = FilterSweepConfiguration.defaultMinimumEnergyConfidence
    )
}

public enum FilterSweepStrategy: String, Codable, Sendable, Equatable {
    case lowPassSweep
    case none
}

public enum FilterSweepFallbackReason: String, Codable, Sendable, Equatable {
    case missingTransitionPlan
    case configuredCrossfadeFallback
    case missingAnalysis
    case staleAnalysisVersion
    case lowEnergyConfidence
    case noEnergyContent
    case unsupportedTiming
    case startTimePassed
}

public struct FilterSweepPlanningInput: Sendable, Equatable {
    public var beatMatchPlan: BeatMatchPlan?
    public var autoMixPlan: AutoMixPlan?
    public var outgoingAnalysis: TrackAnalysis?
    public var incomingAnalysis: TrackAnalysis?
    public var currentTime: TimeInterval

    public init(
        beatMatchPlan: BeatMatchPlan? = nil,
        autoMixPlan: AutoMixPlan? = nil,
        outgoingAnalysis: TrackAnalysis? = nil,
        incomingAnalysis: TrackAnalysis? = nil,
        currentTime: TimeInterval = 0
    )
}

public struct FilterSweepPlan: Sendable, Equatable {
    public let strategy: FilterSweepStrategy
    public let startTime: TimeInterval?
    public let duration: TimeInterval?
    public let minimumCutoffHz: Double?
    public let confidence: Double
    public let fallbackReason: FilterSweepFallbackReason?
    public let outgoingAlgorithmVersion: String?
    public let incomingAlgorithmVersion: String?
}

public struct FilterSweepPlanner: Sendable {
    public init(configuration: FilterSweepConfiguration = FilterSweepConfiguration())
    public func plan(_ input: FilterSweepPlanningInput) -> FilterSweepPlan
}

// Additive staging overloads on DabMixPlayer (existing overloads unchanged):
public func replaceUpcoming(
    _ entries: [AudioEntry],
    autoMixPlan: AutoMixPlan?,
    filterSweepPlan: FilterSweepPlan
)
public func replaceUpcoming(
    _ entries: [AudioEntry],
    beatMatchPlan: BeatMatchPlan,
    filterSweepPlan: FilterSweepPlan
)

// Added fields on DabMixTransitionDiagnostics:
public let filterSweepApplied: Bool
public let filterSweepMinimumCutoffHz: Double?
```

### 14.3 Planning rules

- **Pure deterministic planner:** `FilterSweepPlanner` is synchronous and
  side-effect free over value inputs. It never decodes audio, calls
  `TrackAnalyzer`, accesses caches, or touches the player/render path. Same
  inputs/configuration produce the same plan.
- **Base smart transition timing:** if `beatMatchPlan` is supplied, it is used
  exclusively; otherwise `autoMixPlan` is used. Accepted timing is:
  - `beatMatchPlan.strategy == .beatMatchedCrossfade` with its
    `startTime`/`duration` and `confidence`; or
  - `beatMatchPlan.strategy == .fallback` whose `fallbackPlan.strategy ==
    .beatAlignedCrossfade`, using that fallback plan's `startTime`/`duration`
    and `confidence`; or
  - `autoMixPlan.strategy == .beatAlignedCrossfade` with its
    `startTime`/`duration` and `confidence`.
  A plan with `.configuredCrossfade` timing (or a beat-match plan whose
  fallback is configured) yields `.none` with
  `.configuredCrossfadeFallback`. Supplying neither plan yields `.none` with
  `.missingTransitionPlan`.
- **Fallback priority** (first matching rule determines the reason):
  1. no `beatMatchPlan` and no `autoMixPlan` → `.missingTransitionPlan`
  2. base plan has no accepted smart timing → `.configuredCrossfadeFallback`
  3. outgoing or incoming analysis missing → `.missingAnalysis`
  4. either analysis `algorithmVersion != TrackAnalysisAlgorithm.version` →
     `.staleAnalysisVersion`
  5. either analysis energy confidence below `minimumEnergyConfidence` →
     `.lowEnergyConfidence`
  6. either analysis energy has non-finite/non-positive `peak` or
     `averageRMS` → `.noEnergyContent`
  7. selected `startTime`/`duration` is non-finite, `startTime < 0`, or
     `duration` is outside `1...12` seconds → `.unsupportedTiming`
  8. selected `startTime < max(0, currentTime)` → `.startTimePassed`
- **Accepted plan:** `strategy == .lowPassSweep`, `startTime`/`duration` from
  the base smart transition (same timing; never extends/shortens it),
  `minimumCutoffHz == configuration.minimumCutoffHz`,
  `confidence == min(basePlanConfidence, outgoing.energy.confidence,
  incoming.energy.confidence)` (clamped `0...1`), `fallbackReason == nil`, and
  analysis algorithm versions recorded. On any fallback: `strategy == .none`,
  `startTime`/`duration`/`minimumCutoffHz` nil, `confidence == 0`, the first
  fallback reason, and supplied analysis versions recorded when present.
- **Sweep parameter:** the plan expresses one minimum low-pass cutoff; the
  player derives the open/bypass cutoff from its sample rate as
  `openCutoffHz = min(20_000, outputSampleRate * 0.45)`. The outgoing deck
  sweeps exponentially in frequency from open cutoff at fade start down to
  `minimumCutoffHz` at fade end; the incoming deck sweeps exponentially from
  `minimumCutoffHz` at fade start up to open cutoff at fade end and reaches
  bypass at/after fade end. Progress is normalized output fade progress
  `t = (frame - startBusFrame) / fadeFrames`; the sweep is bus-frame/output
  aligned even when the incoming deck runs at a non-unit rate.
- **No boost/loudness compensation:** the filter is passive/monotonic low-pass
  with no positive gain, no makeup gain, and no change to equal-power gain
  envelopes. The host opts in knowing the sweep changes spectral balance.

### 14.4 Player application and fallback

- Staging `beatMatchPlan`/`autoMixPlan` with `filterSweepPlan` stages all
  plans atomically with the upcoming entry; passing empty entries clears the
  staged entry, preload, and all plans. Existing overloads omit the filter
  plan. Replacement/empty/play/stop/gapless-fresh/queue-end paths clear the
  staged filter plan with the other plans; a transition start consumes it.
- A staged `FilterSweepPlan` is applied only when:
  - the transition actually starts with an accepted smart schedule
    (beat-matched or beat-aligned AutoMix); configured fallback, shortened
    late-preload fades, short/unknown-duration gapless handoffs, failed-preload
    fresh starts, and fallback transitions apply no filter;
  - `strategy == .lowPassSweep`, `fallbackReason == nil`, both analysis
    versions equal `TrackAnalysisAlgorithm.version`;
  - `startTime`/`duration` are finite, in bounds, and the rounded start frame
    and fade frame count match the actual scheduled transition's outgoing
    start frame/fade frames within one frame (the actual base transition
    schedule validation already succeeded);
  - `minimumCutoffHz` is finite, `>= 20`, and strictly less than the player's
    `openCutoffHz = min(20_000, bus.sampleRate * 0.45)`.
  If any check fails or the filter plan is stale/malformed/mismatched, the
  underlying transitional schedule, rates, gain envelopes, events, and
  fallback behavior run unchanged with no filter automation.
- When applied, the player publishes immutable per-deck filter schedules
  through the DabPlayer public seam before `start(atBusFrame:)`:
  - outgoing deck: open cutoff at `startBusFrame`, exponentially closing to
    `minimumCutoffHz` at `endBusFrame`;
  - incoming deck: `minimumCutoffHz` at `startBusFrame`, exponentially opening
    to open cutoff at `endBusFrame - 1`, with explicit bypass at/after
    `endBusFrame`;
  - both decks' filter schedules are cleared and filter states bypassed/reset
    on finish/cancel and all reset/reuse paths. Preload, gain envelopes,
    incoming rate schedule/restore, transition events, logical entry, progress,
    and clocks are unchanged.
- `DabMixPlayer.transitionDiagnostics` adds `filterSweepApplied` and
  `filterSweepMinimumCutoffHz` (non-nil only when applied); they are set
  before `transitionBegan`/`transitionEnded` are emitted. Transitions that
  never applied a filter (configured/gapless/fresh/invalid filter plans)
  report `false`/`nil`; a filtered transition ended by completion or
  cancellation retains `true` and its minimum cutoff with the appropriate
  `completed` value. The diagnostics value retains/clears with its existing
  session-reset lifecycle. This remains scheduled-state observability, not a
  hardware audio measurement.
- No filter planning, coefficient generation, locks, allocations, or actor
  hops enter the render callback or tick task; the player only builds/publishes
  schedules on the main actor and DabPlayer evaluates them frame-accurately.

### 14.5 Verification

- `FilterSweepTests`: accepted beat-match, beat-aligned fallback, and
  AutoMix-only plans; base-plan precedence; every fallback reason/priority;
  configuration cutoff/confidence clamping; timing bounds/read-head filtering;
  energy confidence/content gates; provenance; confidence; determinism; and no
  I/O.
- `DabMixPlayerTests`: staged filter plan clears/consumes with plan lifecycle;
  frame-scheduled filter points per deck for beat-matched and beat-aligned
  schedules; no filter on configured/gapless/mismatched/shortened/stale/
  invalid plans; rate/envelope/timing/events unchanged; diagnostics fields.
- `RealMixerManualRenderingTests`: production `DabMixerBus` over real
  `DabMixer` manual rendering with generated local PCM: exact bypass before
  fade/after completion; outgoing/incoming low-pass sweeps attenuate expected
  high-frequency content at the scheduled bus frames; per-deck/stereo
  independence; filter + WSOLA rate + equal-power envelope combination;
  cancel/seek/stop/reset returns to bypass; no gap/drop; deterministic output.
- `MacRealtimeValidationTests` (gated by `DABMIX_MAC_REALTIME_VALIDATION=1`)
  covers filter-sweep + beat-match real-time hardware playback, active/ended
  filter diagnostics and per-deck points, rate/clock restore, events, tap
  PCM, underruns, natural end, and cleanup (3 consecutive AirPods Pro 48 kHz
  runs passed); TSan and generic iOS Simulator compile remain required, and
  no live-network test dependency is used.

### 14.6 Versioning and deferred work

- Implemented as an additive minor (`0.8.0`) with the DabPlayer 1.7.0 pin
  bump (`1e3dd742544ced35eab71a5f329acc5e67004371`) in the same adoption work;
  filter sweeps remain opt-in and existing 4A/fallback behavior is unchanged
  when no filter plan is supplied or accepted.
- Deferred beyond 4B: arbitrary EQ bands/shelves/boosts, host-supplied effect
  chains/custom `AVAudioUnit`s, key shifting, outgoing-deck tempo changes,
  incoming start-offset/beat-phase selection, automatic analysis/planning, and
  per-frequency energy adaptation of the sweep shape. Gradual post-transition
  rate recovery is implemented separately in §15 (Milestone 4C).

## 15. Milestone 4C — Gradual post-transition rate recovery (implemented)

Milestone 4C is implemented in `0.9.0` against DabPlayer
`3e9bc7d973e0cede8f55d6f95dae0f51865312b1` (v1.8.0); see
[`docs/adr/0009-gradual-rate-recovery.md`](adr/0009-gradual-rate-recovery.md)
and DabPlayer's ADR 0008. Existing 4A/4B abrupt restore at the transition end
frame remains the guaranteed behavior when recovery is disabled, absent,
invalid, or unsupported.

Milestone 4C fixes the residual tempo discontinuity of beat-matched
transitions: during the overlap the incoming deck plays at
`incomingPlaybackRate = outgoingBPM / incomingBPM`; at the transition end frame
4A/4B restore that deck to scalar `1.0` immediately. Milestone 4C optionally
replaces that abrupt restore with a deterministic continuous linear ramp from
the matched rate at the fade end back to `1.0` over a bounded recovery window
after the fade, keeping pitch preserved. It does not change the fade duration,
beat alignment, equal-power envelopes, filter sweep, events, or fallback
selection.

### 15.1 DabPlayer capability adopted

Milestone 4C adopts DabPlayer `3e9bc7d973e0cede8f55d6f95dae0f51865312b1`
(v1.8.0, DabPlayer ADR 0008) via the additive public continuous playback-rate
ramp automation surface on `DabMixer`/`DabDeck`. DabMix consumes only that
public API and never approximates ramps with main-actor timers or host step
batches.

```swift
public struct DeckPlaybackRateRamp: Sendable, Equatable {
    public var startBusFrame: Int64
    public var endBusFrame: Int64
    public var startRate: Float
    public var endRate: Float
    public init(
        startBusFrame: Int64,
        endBusFrame: Int64,
        startRate: Float,
        endRate: Float
    )
}
// On DabDeck:
public private(set) var playbackRateRamp: DeckPlaybackRateRamp? { get }
public func setPlaybackRateRamp(_ ramp: DeckPlaybackRateRamp)
public func clearPlaybackRateRamp()
```

- `DeckPlaybackRateRamp` clamps negative frames to zero and rates to
  `DeckPlaybackRateRange` (`0.25...4.0`; non-finite rates -> `1.0`). The render
  callback evaluates it per output frame on the absolute shared-bus timeline:
  existing scalar/step rate before `startBusFrame`; exactly `startRate` at
  `startBusFrame`; linear per-frame interpolation in between; exactly `endRate`
  at `endBusFrame`; `endRate` held afterward. Degenerate ramps
  (`endBusFrame <= startBusFrame`) apply `endRate` as a step at start.
- The exact per-output-frame effective rate is accumulated into the media
  ruler in double precision (not a block approximation), so `currentTime`/
  `renderedTime`/`renderedFrame`/`duration`/`DeckProgress`/deck clock
  `renderedTime` and natural-end timing follow the ramp integral. Clock anchors
  publish the instantaneous effective rate at the last rendered frame of each
  callback; the audio grain switch remains the streaming WSOLA
  256-output-frame synthesis block boundary (~5.8 ms at 44.1 kHz) with ADR 0004
  lookahead/underrun limits and pitch preservation.
- Continuous ramps and discrete `playbackRateSteps` are mutually exclusive
  through the public API: `setPlaybackRateRamp` replaces prior ramp and clears
  steps; `setPlaybackRate(_:atBusFrame:)` clears any ramp; scalar
  `playbackRate = ...` writes scalar first then clears both steps/ramp;
  `clearPlaybackRateSchedule()` clears both; `clearPlaybackRateRamp()` clears
  only the ramp. Host settlement after a completed recovery ramp is
  `deck.playbackRate = 1.0` at/after `endBusFrame`: the ramp already holds
  `1.0`, so scalar commit/ramp removal has no rate discontinuity.
- Ramp schedule is retained across pause/resume (per DabPlayer, a paused deck's
  media/position freezes while shared bus frames may continue; on resume the
  ramp is evaluated at the current absolute bus frame). It is cleared by scalar
  assignment, discrete step scheduling, explicit clear, prepare/load, seek,
  stop, unload, terminal failure, natural end, release, and slot reuse. Filter
  schedules and gain envelopes remain independent.
- Render callback remains lock-free, allocation-free, and free of
  Objective-C/actor hops; immutable ramp schedules use the existing
  render-generation-safe retirement. DabPlayer `DeckRateRampTests` cover
  endpoint/integral math, direct-path rate `1.0` exactness, precedence,
  lifecycle, ramp + filter/gain/second-deck isolation, and click-free pitch
  preservation across ±8% recovery windows.

### 15.2 Public API changes

```swift
public struct BeatMatchConfiguration: Sendable, Equatable {
    public static let defaultRateRecoveryDuration = 0.0
    public static let rateRecoveryDurationRange = 0.0...12.0

    /// Requested post-transition recovery window in seconds; `0` disables
    /// gradual recovery (existing abrupt restore). Clamped to the range;
    /// non-finite input becomes `0`.
    public var rateRecoveryDuration: TimeInterval

    public init(
        maximumTempoAdjustment: Double = BeatMatchConfiguration.defaultMaximumTempoAdjustment,
        fallback: AutoMixConfiguration = AutoMixConfiguration(),
        rateRecoveryDuration: TimeInterval = BeatMatchConfiguration.defaultRateRecoveryDuration
    )
}

public struct BeatMatchPlan: Sendable, Equatable {
    // Existing fields unchanged...
    /// Effective post-transition rate-recovery window in seconds for an
    /// accepted beat-matched plan, or `nil` when recovery is disabled,
    /// unnecessary (rate already 1.0), unavailable (fallback/insufficient
    /// media), or clamped to zero.
    public let rateRecoveryDuration: TimeInterval?
}

// Additive fields on DabMixTransitionDiagnostics:
public let rateRecoveryDuration: TimeInterval?
public let rateRecoveryEndBusFrame: Int64?
```

- The new plan field is additive and `rateRecoveryDuration == nil` preserves
  existing abrupt-restore behavior. `BeatMatchConfiguration` initialization is
  source-compatible because the new parameter has a default. Existing staging
  overloads (`replaceUpcoming(_:beatMatchPlan:)` with or without
  `filterSweepPlan`, and `autoMixPlan` overloads) are unchanged and carry the
  recovery plan inside `BeatMatchPlan`; no new planner/staging overload is
  required. Hosts opt in by configuring `BeatMatchPlanner` with a non-zero
  `rateRecoveryDuration`.

### 15.3 Planning rules

- **Eligibility:** recovery is planned only for an accepted
  `.beatMatchedCrossfade` plan with finite non-1.0 `incomingPlaybackRate`,
  current analysis versions, finite positive incoming duration, and configured
  `rateRecoveryDuration > 0`. Fallback plans, `.fallback` beat-match plans,
  beat-aligned AutoMix-only plans (no rate change), rate `1.0`, and configured
  `0` produce `rateRecoveryDuration == nil`.
- **Duration clamping/coverage:** the fade consumes
  `incomingPlaybackRate * fadeDuration` incoming media seconds. Remaining
  media after the fade is
  `availableMedia = max(0, incomingDuration - incomingPlaybackRate * fadeDuration)`.
  For a linear rate ramp from `incomingPlaybackRate` to `1.0`, average rate
  during recovery is `(incomingPlaybackRate + 1) / 2`, so the maximum recovery
  duration fitting before natural end is
  `maxRecoveryDuration = availableMedia / ((incomingPlaybackRate + 1) / 2)`.
  The plan records
  `rateRecoveryDuration = min(configured, maxRecoveryDuration)`. If that
  effective value is non-finite or `<= 0`, the field is `nil` (abrupt restore).
- **Determinism/provenance:** `BeatMatchPlan.confidence`, `startTime`,
  `duration`, `incomingPlaybackRate`, `fallbackPlan`, and algorithm provenance
  rules are unchanged. Planning is pure/synchronous/off-render and never
  performs I/O, decoding, or analysis. The planner has no future-track
  knowledge; a later transition on the incoming track may start before a long
  recovery would finish (see player cancellation rule below).

### 15.4 Player application and lifecycle

- **Ramp scheduling:** when an accepted beat-match plan with a
  `rateRecoveryDuration` starts and is applied:
  - during the fade the incoming deck plays at constant `incomingPlaybackRate`
    as in 4A;
  - at the exact transition end bus frame the player publishes a continuous
    rate ramp on the incoming deck from `incomingPlaybackRate` to `1.0` over
    `recoveryFrames = round(rateRecoveryDuration * sampleRate)` output frames,
    ending at `recoveryEndBusFrame = endBusFrame + recoveryFrames`;
  - the ramp is validated against the incoming deck's actual media duration:
    `incomingPlaybackRate * fadeFrames +
    recoveryFrames * (incomingPlaybackRate + 1) / 2 <= incomingFrames + 1`
    (within one-frame tolerance). If invalid (`recoveryFrames < 1` or media
    insufficient), the transition still applies normally and falls back to the
    existing exact abrupt restore step at `endBusFrame`. The plan's incoming
    rate/fallback/time schedule is otherwise unchanged.
  - outgoing deck remains rate `1.0`; gain envelopes, filter sweep points/
    bypass, logical entry, events, and transition timing are unchanged.
- **Transition finish with recovery:** at the fade end the outgoing deck stops
  and envelopes clear as usual; the incoming deck keeps its recovery ramp
  active (the player does not reset scalar `playbackRate = 1` at that moment).
  The player records active recovery state through `recoveryEndBusFrame`; the
  main-actor tick (still running while the incoming deck plays, and kept alive
  across pause while the recovery has not yet settled) detects
  `bus.renderedFrames >= recoveryEndBusFrame`, commits `playbackRate = 1.0`
  (clearing the ramp; the ramp already holds `1.0` so no discontinuity), and
  updates diagnostics `restoredToUnity = true`. If the bus frame is already at
  or beyond `recoveryEndBusFrame` when the fade is reconciled (for example a
  large render chunk), the player settles scalar `1.0` immediately at finish.
  Rate is held at `1.0` from the ramp end frame even before tick reconciliation.
- **Diagnostics:**
  - `transitionDiagnostics.rateRecoveryDuration` and
    `rateRecoveryEndBusFrame` are populated when recovery is scheduled and
    retained through the ended diagnostics; `nil` when no recovery was
    scheduled.
  - For gradual recovery, `restoredToUnity` is `false` at
    `transitionEnded(completed: true)` while the ramp is active and becomes
    `true` when the ramp completes (or is cancelled/forced to unity), updating
    `transitionDiagnostics` on tick. For abrupt 4A/4B restore, existing
    behavior remains (`restoredToUnity == true` at finish/cancel).
  - `rateRestoreBusFrame` continues to identify the bus frame where restore
    begins (the fade end for both abrupt and gradual);
    `rateRecoveryEndBusFrame` identifies the gradual ramp end. Diagnostics
    remain scheduled-state observability, not hardware audio measurement.
- **Cancellation/new activity:**
  - transition cancellation (seek, stop, play, failure, gapless/fresh reset)
    clears the recovery ramp and resets the deck scalar rate to `1.0`
    immediately; no ramp survives into a replaced/stopped/released deck.
  - If a new crossfade is about to be scheduled while a recovery ramp is still
    active, the player cancels the active recovery first (clears the ramp and
    sets scalar rate `1.0` at the current bus frame) before its 4A/4B
    outgoing-rate-`1.0` scheduling math, so envelope/timeline calculations
    remain valid; gapless handoff scheduling waits until recovery completes.
    This can produce a small tempo snap only if a host schedules the next
    transition before recovery completes; planner media clamping reduces this
    window but does not know future track choices. Normal long-track playback
    completes recovery well before the next fade.
  - Pause/resume retains the ramp schedule/state; the ramp continues to use
    absolute shared-bus frames per DabPlayer (paused deck media freezes, shared
    bus frames may advance, so resume evaluates the ramp at the current bus
    frame and recovery may settle while paused). Ticking stays active while a
    paused transition/recovery is in flight until it settles and diagnostics
    reconcile, then the tick task stops if still paused; natural end after a fully
    covered recovery occurs at rate `1.0` as usual; if actual media is shorter
    than planned (stale/incorrect duration), existing natural-end/failure
    handling applies.
- **No render-path work:** no planning, timers, locks, allocations, or actor
  hops enter the render callback/tick scheduling path; only immutable ramp
  schedule publication happens on the main actor via the DabPlayer public
  seam.

### 15.5 Verification

- `RateRecoveryTests`: default disabled/no recovery; configuration clamp
  (`0...12`, non-finite -> `0`); accepted plan carries effective recovery;
  rate `1.0`, fallback, and configured plans have nil recovery; media-coverage
  clamping to remaining incoming duration; determinism and preservation of
  existing beat-match fields/provenance.
- `DabMixPlayerTests`: recovery ramp scheduled at exact
  `endBusFrame`/`recoveryFrames`; filter sweep + recovery coexist;
  `finishTransition` does not clear active ramp; pre-recovery-end tick keeps
  ramp/scalar; recovery-end tick commits scalar `1.0`, clears ramp, and marks
  `restoredToUnity`; invalid actual coverage falls back to abrupt restore;
  seek/session reset cancel recovery and diagnostics update.
- `RealMixerManualRenderingTests`: production `DabMixerBus` manual rendering
  with generated local fixtures: in-fade constant rate, post-fade linear ramp
  clock/rate progression, exact ramp endpoints, scalar hold until recovery
  completion, recovery-end settlement/ramp clear, filter/rate interplay,
  natural end/stopped state, finite output, and transition events.
- `MacRealtimeValidationTests` (gated): beat-match + filter sweep + gradual
  recovery real-time hardware run verifies mid-fade constant rate, ramp
  endpoints/diagnostics, post-fade scalar still matched and ramp active,
  `restoredToUnity == false` at fade-ended diagnostics, recovery completion
  and scalar `1.0` settlement, filter cleanup, events, tap PCM,
  underruns, and natural end. Three consecutive runs passed on MacBook Pro
  Speakers 44.1 kHz with zero sampled underruns alongside 4A/4B hardware tests;
  see [`macos-realtime-validation.md`](macos-realtime-validation.md).
- TSan and generic iOS Simulator compile; no live-network dependency.

### 15.6 Versioning and deferred work

- Implemented as an additive minor (`0.9.0`) with the DabPlayer 1.8.0 pin bump
  (`3e9bc7d973e0cede8f55d6f95dae0f51865312b1`) in the same adoption work;
  `rateRecoveryDuration` defaults to `0`, preserving existing 4A/4B abrupt
  restore behavior.
- Deferred beyond 4C: outgoing-deck tempo changes, key shift, arbitrary
  EQ/effect chains, incoming start-offset/beat-phase selection, automatic
  analysis/planning, adaptive/changed filter shapes, and time-varying recovery
  curves beyond the linear endpoint ramp.
