# 0001 — Dual-deck crossfade on DabPlayer's public mix bus

- **Status:** accepted
- **Date:** 2026-12-25

## Context

DabMix owns transitions between entries for iOS 15+ and macOS 13+ while
DabPlayer owns decoding, streaming, buffering, and audio output. The package
contract requires a one-way dependency (`DabMusic -> DabMix -> DabPlayer`) and
forbids DabMix from editing or relying on DabPlayer internals.

The first milestone needs two independently prewarmed decks, sample-accurate
scheduled starts, per-frame gain curves, safe fallbacks for short/unknown
entries and failed preloads, and one logical playback session for the host.
The older single-deck `DabPlayer` facade exposes only one output graph and a
linear queue; it has no public second-deck or per-deck gain surface. Running
two `DabPlayer` instances would create two engines and no shared sample clock.
DabPlayer v1.2 added an additive public `DabMixer` / `DabDeck` mix bus with
scheduled starts (`start(atBusFrame:)`) and immutable `DeckGainEnvelope`
breakpoints; v1.3 added public offline manual rendering
(`renderingMode: .manualRendering`, `renderOffline(frames:)`).

## Decision

- DabMix builds on the public `DabMixer` / `DabDeck` API only. One shared
  `DabMixer` with two decks is wrapped by the internal `DabMixerBus` /
  `DabMixerDeck` adapters; production uses `.realtime` and tests can inject
  `.manualRendering` with `declickFrameCount: 0`.
- `DabMixPlayer` is a main-actor facade over that bus. The host chooses the
  next entry and stages it with `replaceUpcoming(_:)`; DabMix silently preloads
  it on the inactive deck with `prepare(_:)` and never owns queue policy,
  catalog access, persistence, or UI.
- Crossfade scheduling and curves live in DabMix, not DabPlayer. DabMix
  computes the equal-power pair (`cos`/`sin` over normalized progress), turns it
  into at most 1,024 linear envelope intervals, and publishes them through
  `DabDeck.setGainEnvelope(_:)`. The gain itself is evaluated per output frame
  by DabPlayer's lock-free render callback; DabMix never sets scalar gain from a
  timer or runs code on the audio render path.
- Frame scheduling is based on the shared mixed-bus frame count. The fade starts
  `crossfadeSeconds` before a known seekable entry's end, with an internal
  scheduling lead (currently `0.15` seconds at the time of writing; not a
  public timing guarantee and it may change) to install the envelope and
  schedule the incoming deck's
  `start(atBusFrame:)`. A late preload starts immediately and shortens the fade
  to the remaining tail; an incoming entry shorter than the fade clamps the
  fade to that entry's duration.
- Duration is whole seconds in `1...12` (default `6`) and invalid values are
  clamped in both configuration and the player.
- The host sees one logical session. The logical current entry switches to the
  incoming entry at transition start, with ordered `transitionBegan` /
  `currentEntryChanged` / `transitionEnded` events alongside logical state,
  progress, metadata, and failures. A terminal preload failure emits a single
  `preloadFailed(entryID:error:)` event while current playback continues; the
  active failure stream is not polluted with a duplicate preload error. Only
  one transition is active at a time.
- Known-duration entries that cannot crossfade (`duration <= crossfadeSeconds`
  or non-seekable with a known finite duration) pre-schedule the incoming deck
  at the exact end bus frame with a unity envelope, yielding a frame-exact
  gapless handoff without transition events. Unknown/zero/non-finite durations
  and failed-preload fresh starts fall back to starting the ready/fresh deck
  after the end event; a short render/event-latency gap is possible and is
  documented as a limit rather than hidden.
- Pause/resume freezes both sounding decks and retains envelopes. Seek cancels
  an active transition and any pre-scheduled gapless preload before seeking the
  active deck. Stop unloads both decks and clears the staged entry when
  `clearQueue` is true.
- Tests use three layers:
  - pure curve/schedule unit tests;
  - frame-level fake decks/bus for state-machine and event ordering;
  - AVAudioEngine manual-rendering PCM tests, both through an injected test bus
    (unknown-duration and failed-preload sample checks) and through the real
    `DabMixer`/`DabDeck` public offline rendering seam with generated local
    FLAC fixtures (equal-power crossfade, overlap boundary, exact short-track
    gapless handoff, and failed-preload fresh-start fallback).
  No test depends on the live network.

### Alternatives rejected

- **Two `DabPlayer` instances:** separate output engines and clocks; no shared
  sample timeline or sample-accurate handoff, and device contention on iOS.
- **Moving crossfade into DabPlayer:** violates DabPlayer's package boundary
  and would mix transition policy into its single-deck queue.
- **DabMix owning an `AVAudioEngine`:** would duplicate decoding/streaming
  responsibility that DabPlayer owns and break the one-way dependency.
- **Main-thread volume timers:** not sample-accurate and introduces gain steps;
  gain must be evaluated in the render callback from envelopes.
- **Exposing DabPlayer internals to tests:** rejected; the public offline
  rendering seam was added to DabPlayer as an additive API instead.

## Consequences

- Easier: crossfade policy is isolated in DabMix, uses a shared sample clock,
  is covered by frame-exact manual-rendering tests, and keeps DabPlayer's
  existing single-deck API unchanged. Hosts can test deterministic offline
  playback without hardware.
- Harder: DabMix depends on a newer DabPlayer pin (`56a78c0...`); adding the
  offline rendering seam changes DabPlayer's public surface and must be managed
  with its own versioning. The two-deck adapter still owns only the mechanism
  parity that DabPlayer exposes (no per-deck rate/EQ/custom-unit chains in the
  mixer).
- Unknown-duration and failed-preload handoffs are safe but can have a short
  gap after the end event; hosts must not treat every fallback as frame-exact
  gapless. `.preloadFailed` gives the host the failure while current playback
  continues, but the resumed fresh start still happens after the end event.
- Later analysis and AutoMix work must remain off the render path, be
  cancellable/deterministic/cache-versioned, and fall back to this configured
  crossfade.

## Revisit if

- A future requirement needs unknown-duration or failed-preload handoffs to be
  frame-exact; that likely needs a public DabPlayer mechanism (for example a
  scheduled handoff or stream-end hint) rather than more DabMix timer work.
- DabPlayer's public mix-bus surface changes incompatibly or removes the
  manual-rendering seam; tests and the adapter boundary must be revised.
- Hosts need more than one upcoming entry, manual transition triggers, or
  per-deck effects/rate; those require new contract decisions and tests.
