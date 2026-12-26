# 0009 — Milestone 4C gradual post-transition rate recovery

- **Status:** accepted
- **Date:** 2026-12-26

## Context

Milestone 4A/4B beat-matched transitions keep the incoming deck at
`incomingPlaybackRate = outgoingBPM / incomingBPM` (up to ±8% by default)
during the equal-power crossfade, then restore scalar `1.0` abruptly at the
exact transition end frame. The resulting tempo/timbre snap after the fade is
the last obvious listening seam of beat-matched transitions.

DabPlayer `3e9bc7d973e0cede8f55d6f95dae0f51865312b1` (v1.8.0, DabPlayer ADR
0008) adds `DeckPlaybackRateRamp`, `DabDeck.playbackRateRamp`,
`setPlaybackRateRamp(_:)`, and `clearPlaybackRateRamp()`: continuous linear
per-output-frame rate automation on absolute mixed-bus frames with exact media
ruler integration and sampled clock rates. DabMix must consume only that
public API and preserve existing 4A/4B abrupt restore when recovery is not
opted in.

## Decision

- **DabPlayer pin adoption:** update DabMix's pin to
  `3e9bc7d973e0cede8f55d6f95dae0f51865312b1` in `Package.swift`,
  `Package.resolved`, `README.md`, and project `AGENTS.md`; add forwarding for
  `playbackRateRamp` / `setPlaybackRateRamp` / `clearPlaybackRateRamp` in
  `DabMixDeck`/`DabMixerDeck` and test decks.
- **Configuration and plan (additive, opt-in):**
  - `BeatMatchConfiguration` adds `defaultRateRecoveryDuration = 0.0`,
    `rateRecoveryDurationRange = 0.0...12.0`, and
    `rateRecoveryDuration: TimeInterval` clamped to range (non-finite -> 0)
    with a defaulted initializer parameter so existing callers compile and
    observe unchanged behavior.
  - `BeatMatchPlan` adds `rateRecoveryDuration: TimeInterval?` (internal
    initializer default nil). No new `replaceUpcoming` overload is needed;
    existing beat-match/filter staging carries it automatically.
  - Planning applies only to accepted `.beatMatchedCrossfade` plans with
    finite non-1.0 incoming rate and configured duration > 0. Remaining
    incoming media after `incomingRate * fadeDuration` yields
    `maxRecovery = availableMedia * 2 / (incomingRate + 1)`; effective plan
    duration = `min(configured, maxRecovery)` or nil if non-finite/<= 0.
    Rate `1.0`, fallback, configured fallback, and insufficient media produce
    nil; all existing plan fields/confidence/provenance are unchanged.
- **Player application:**
  - At transition start validate the planned recovery against the incoming
    deck's actual duration:
    `incomingRate * fadeFrames + recoveryFrames * (incomingRate + 1) / 2 <=
    incomingFrames + 1` with
    `recoveryFrames = round(rateRecoveryDuration * sampleRate)` and
    `recoveryFrames >= 1`. If valid, set scalar incoming rate at fade start
    and publish a continuous ramp from `incomingRate` at `endBusFrame` to
    `1.0` at `recoveryEndBusFrame = endBusFrame + recoveryFrames`. If invalid,
    schedule the existing discrete `1.0` restore step at `endBusFrame`
    (abrupt fallback) and keep `rateRecoveryDuration`/end fields nil.
  - At `finishTransition(completed: true)` do not reset scalar/clear the ramp
    while recovery is pending; record active recovery state and set diagnostics
    `restoredToUnity = false`. If `bus.renderedFrames >= recoveryEndBusFrame`
    already, commit scalar `1.0` immediately and report restored true.
  - On tick at/after `recoveryEndBusFrame`, commit `playbackRate = 1.0`
    (clears ramp after holding endRate 1.0; no discontinuity), clear recovery
    state, and update ended diagnostics `restoredToUnity = true` preserving
    all other fields.
  - Cancellation (finish `completed: false`, seek, stop, play, active
    failure/natural end) cancels any active recovery immediately (scalar
    `1.0`, ramp cleared); a new crossfade about to be scheduled cancels active
    recovery before 4A/4B outgoing-rate-1.0 scheduling math; gapless handoff
    waits until recovery completes. Pause/resume follows DabPlayer's absolute
    bus-frame semantics (ramp retained; paused deck media freezes while shared
    bus frames may advance; recovery may settle while paused).
- **Diagnostics:** add `rateRecoveryDuration` and `rateRecoveryEndBusFrame` to
  `DabMixTransitionDiagnostics`. For gradual recovery `restoredToUnity` is
  false at `transitionEnded(completed: true)` and becomes true when recovery
  completes/cancels; abrupt transitions retain existing true-at-finish
  behavior. `rateRestoreBusFrame` remains the fade end where restore begins.
- **Versioning and docs:** additive minor `0.9.0`; update interface
  §2/§3/§10–§15, README, and validation docs. Existing 4A/4B behavior is
  unchanged with default `rateRecoveryDuration = 0`.

## Consequences

- Easier: hosts opt into gradual tempo recovery with one configuration value
  and no new planner/staging API; beat-matched transitions lose the abrupt
  post-fade tempo snap while keeping pitch-preserved WSOLA, exact media/clock
  integration, filter sweeps, and existing fallback chains. Invalid recovery
  media coverage degrades to the old exact abrupt restore.
- Harder / limits: recovery is one linear two-endpoint ramp (no curved or
  multi-segment profiles); planner cannot know future playlists, so a host
  starting the next transition before recovery completes triggers a safety
  cancel/small tempo snap (normal tracks have ample margin); DSP grain
  boundary/lookahead limits remain DabPlayer's. iOS hardware/CPU/thermal and
  subjective listening validation remain follow-up despite passing gated
  macOS real-time validation on built-in 44.1 kHz speakers.

## Revisit if

- Product wants curved/eased recovery, per-track adaptive recovery duration,
  or recovery overlapping a new transition; require updated contract and
  possibly DabPlayer automation extension.
- Device verification finds recovery underruns/artifacts or requesting
  rate-recovery values different from 0...12 s/linear requirement.
