# 0004 — Beat-matched crossfade planning and frame-scheduled rate application

- **Status:** accepted
- **Date:** 2026-12-26

## Context

Milestone 3 made AutoMix planning and frame-scheduled plan application
available. Milestone 4A adds beat-matched crossfades. The contract (§13)
requires the outgoing deck to stay at native rate `1.0`, the incoming deck to
be pitch-preservingly time-stretched to `outgoingBPM / incomingBPM` within a
bounded adjustment window, and the incoming deck to restore to `1.0` at the
exact shared-bus transition end frame.

That required an additive DabPlayer public capability. At DabPlayer
`56a78c0e`, `DabMixer`/`DabDeck` exposed shared mixing, frame starts, gain
envelopes, clocks, and offline manual rendering, but no per-deck playback rate
or effect chain. DabMix may use only DabPlayer's public API and must not edit
or depend on its internals.

## Decision

- **DabPlayer capability:** adopt DabPlayer
  `401dd8f1dd362e8654fae22dc198de13f6e2fa29` (DabPlayer's own ADR 0004
  "per-deck pitch-preserving playback rate"). Public additions:
  - `DeckPlaybackRateRange` (`0.25...4.0`, non-finite -> `1.0`);
  - `DeckPlaybackRatePoint` (`busFrame`, clamped `rate`);
  - `DabDeck.playbackRate` scalar, `playbackRateSteps` read-only schedule,
    `setPlaybackRate(_:atBusFrame:)` / `setPlaybackRate(_:atBusTime:)`, and
    `clearPlaybackRateSchedule()`.
  DabPlayer implements non-unit rate time stretching per deck with streaming
  WSOLA in the shared C mix callback (no locks/allocations/actor hops, fixed
  per-deck FIFO lookahead). Deck media timeline (`currentTime`, clocks,
  `renderedFrame`, duration/end integration) remains media/source time and
  advances at the effective rate; gain envelopes stay in media-frame
  coordinates.
- **Planner:** add pure deterministic `BeatMatchPlanner` /
  `BeatMatchConfiguration` / `BeatMatchPlanningInput` / `BeatMatchPlan` over
  completed advisory analyses, exactly matching §13:
  - always compute the layered `fallbackPlan` with `AutoMixPlanner`;
  - outgoing rate anchored at `1.0`; incoming rate is `outgoingBPM/incomingBPM`
    within `1 ± maximumTempoAdjustment` (default `0.08`, clamp `0...0.5`,
    non-finite -> `0`);
  - fallback priority `autoMixFallback` → `invalidTempo` →
    `tempoAdjustmentOutOfRange` → `unsupportedIncomingDuration` →
    `noAlignedBeatPair` → `insufficientIncomingDuration`;
  - candidate beat pairs use `startTime = b_out - b_in / incomingRate`,
    `duration = outgoingDuration - startTime` in `1...12`, filtered by
    `currentTime`, `b_out` bounds, and incoming media coverage
    `incomingRate * duration <= incomingDuration`;
  - choose the coverage-eligible candidate closest to the accepted AutoMix
    fallback's start (ties: later startTime, then larger `b_out`, then larger
    `b_in`); accepted confidence inherits `fallbackPlan.confidence`.
- **Player integration:** add
  `replaceUpcoming(_ entries: [AudioEntry], beatMatchPlan: BeatMatchPlan)`
  (no default argument, so one-argument calls remain unambiguous). Staging a
  beat-match plan also stages `beatMatchPlan.fallbackPlan` as the AutoMix plan.
  A beat-matched plan is applied only when:
  - both plan strategy and `fallbackPlan` beat-aligned strategy/versions match
    the current algorithm version;
  - `outgoingPlaybackRate == 1.0`, `incomingPlaybackRate` is finite and inside
    `DeckPlaybackRateRange`;
  - start/duration end-frame validation matches the active deck's actual frame
    timeline within one frame and the start frame has not passed;
  - the incoming deck's actual media duration covers
    `incomingPlaybackRate * fadeFrames` within one frame.
  Otherwise the staged `fallbackPlan` runs through the existing AutoMix or
  configured fallback path without applying a rate. Any plan is cleared on
  transition start, gapless promotion/fresh fallback, queue end, `play`, or
  stop-with-clear.
- **Frame scheduling and envelopes:** for an accepted beat-match transition,
  the incoming deck receives scalar `playbackRate = incomingPlaybackRate` plus
  a scheduled restore step at `endBusFrame = startBusFrame + fadeFrames`; the
  outgoing deck remains at `1.0`. Because DabPlayer evaluates gain envelopes
  in media-frame coordinates, DabMix spans the incoming equal-power envelope
  across `round(fadeFrames * incomingPlaybackRate)` media frames while the
  outgoing envelope remains `fadeFrames` media frames. This keeps the
  equal-power gain curve aligned to output-fade time under non-unit rate.
  Preload/reset/cancel/finish/fresh paths reset deck rates to `1.0`.
- **Fallbacks and tests:** `BeatMatchPlannerTests` cover every fallback
  reason/priority, adjustment range and clamp, incoming coverage, pair geometry,
  tie-breaking, playhead filtering, confidence/provenance, determinism.
  `DabMixPlayerTests` cover frame-scheduled rate/restore, layered AutoMix
  fallback on short incoming coverage, fallback-strategy staging, and stale
  provenance. `RealMixerManualRenderingTests` renders a beat-matched plan on
  real `DabMixer`/WSOLA via generated FLAC fixtures and checks the equal-power
  PCM envelope in output time, rate restore, transition/end events, and
  natural end.

### Alternatives rejected

- **Adjust outgoing and incoming both:** unnecessary first-version complexity
  and audible risk for the currently playing deck; outgoing remains `1.0`.
- **Implement rate with raw sample resampling:** changes pitch; rejected in
  favor of DabPlayer's pitch-preserving WSOLA seam.
- **Schedule rate changes on the main actor/timer:** not frame-accurate and
  violates the off-render path separation; use DabPlayer's immutable bus-frame
  rate schedules.
- **Leave incoming envelope in output-frame count:** incorrect because
  DabPlayer envelopes evaluate in media time; would finish the fade early at
  non-unit rate and break equal-power output timing. Explicit media-span
  conversion was added.
- **Add EQ/filter sweeps/key shift/rate ramps in 4A:** deferred to avoid
  enlarging the DSP/render surface before beat-matched equal-power crossfade is
  proven.

## Consequences

- Easier: beat matching is a pure layered plan and frame-scheduled application;
  existing AutoMix/configured crossfade fallbacks remain available; rate
  scheduling uses public DabPlayer APIs and deterministic manual rendering.
- Harder: DabMix now depends on DabPlayer `401dd8f` and WSOLA quality/timing
  limits: WSOLA grain switches at most one 256-output-frame block (~5.8 ms at
  44.1 kHz) though timeline/clock/end integration is exact; `0.25...4.0` is
  supported with expected artifacts at extreme rates; non-unit streaming needs
  sufficient FIFO/ring lookahead and reports normal buffering/underrun when
  short. Rate restore at transition end is frame-accurate but abrupt (no
  gradual ramp in 4A). No key shift, outgoing tempo change, EQ/filter sweeps,
  or incoming offset skipping is present.
- Beat-matched plan durations are continuous seconds in `1...12`; configured
  fallback remains whole-second. Hosts pair analyses/plans with matching
  entries; the player validates versions/timing/rate bounds but not content-key
  identity.

## Revisit if

- Live-device WSOLA artifacts at typical beat-match ratios are unacceptable;
  evaluate a system-framework time-stretch graph or different synthesis.
- Hosts require gradual rate ramps after transition end, outgoing tempo
  adjustment, incoming offset skip/beat-phase lock, key shift, or EQ/filter
  sweeps (Milestone 4B) — each needs a separate contract/ADR and DabPlayer
  public seam.
- DabPlayer's rate API or range/clock semantics change; update the adapter,
  frame validation, and real-mixer manual-rendering tests.
