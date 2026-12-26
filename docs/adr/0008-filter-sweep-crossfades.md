# 0008 — Milestone 4B filter-sweep crossfades and per-deck filter automation adoption

- **Status:** accepted
- **Date:** 2026-12-26

## Context

Milestone 4A delivered beat-matched equal-power crossfades with per-deck
pitch-preserving playback rate. `docs/interface.md` §14 drafted Milestone 4B:
opt-in low-pass filter sweeps over accepted beat-matched or beat-aligned
AutoMix transitions. Actual filtering required an additive DabPlayer public
per-deck filter automation seam; DabPlayer implemented it in
`1e3dd742544ced35eab71a5f329acc5e67004371` (v1.7.0, DabPlayer ADR 0007) with
`DeckFilterPoint`, `DabDeck.filterPoints`, `setFilterPoints(_:)`, and
`clearFilterPoints()`.

DabMix must consume only that public API, keep existing 4A/fallback behavior
unchanged when no filter plan is supplied or accepted, never filter configured
crossfade/gapless/fresh-fallback paths, and keep all planning deterministic
and off the render path.

## Decision

- **Pin adoption:** update DabMix's DabPlayer pin to
  `1e3dd742544ced35eab71a5f329acc5e67004371` in `Package.swift`,
  `Package.resolved`, `README.md`, and project `AGENTS.md`, and add the
  corresponding `DabMixDeck`/`DabMixerDeck` adapter forwarding for filter
  points.
- **Pure planner (`FilterSweep.swift`):**
  - Add `FilterSweepConfiguration` (clamped `minimumCutoffHz` `80...2_000`,
    default `300`; clamped `minimumEnergyConfidence` `0...1`, default `0.5`,
    non-finite cutoff -> default, non-finite threshold -> `1`).
  - Add `FilterSweepStrategy` (`.lowPassSweep`, `.none`),
    `FilterSweepFallbackReason` (all contract reasons),
    `FilterSweepPlanningInput`, `FilterSweepPlan`, and `FilterSweepPlanner`.
  - Base timing selection: `beatMatchPlan` exclusively when present (accepted
    `.beatMatchedCrossfade`, or its accepted `.beatAlignedCrossfade`
    fallback), else `autoMixPlan` accepted `.beatAlignedCrossfade`; otherwise
    `.missingTransitionPlan`/`.configuredCrossfadeFallback`.
  - Deterministic fallback priority after base timing: missing analyses →
    stale algorithm versions → low energy confidence → no energy content
    (non-finite/non-positive peak or average RMS) → unsupported timing
    (non-finite/negative start, duration outside `1...12`) → start time before
    `max(0, currentTime)`. Accepted confidence is the minimum of base-plan
    confidence and both energy confidences clamped to `0...1`.
- **Player integration:**
  - Add additive `replaceUpcoming(_:autoMixPlan:filterSweepPlan:)` and
    `replaceUpcoming(_:beatMatchPlan:filterSweepPlan:)` overloads; existing
    overloads unchanged and clear any staged filter plan on replacement/empty
    entries. Stage/consume/clear filter plans with the existing plan lifecycle.
  - Validate a staged plan on transition start: accepted smart schedule only
    (beat-matched or beat-aligned AutoMix), `.lowPassSweep`, nil fallback,
    current analysis versions, timing matching actual outgoing start frame and
    fade frame count within one frame, and finite `minimumCutoffHz >= 20`
    strictly below `openCutoffHz = min(20_000, sampleRate * 0.45)`. Any failure
    runs the base transition unchanged with no filter.
  - Publish per-deck filter points on the shared-bus timeline before the
    incoming deck start: outgoing opens at `openCutoffHz` on the start bus
    frame and closes logarithmically to `minimumCutoffHz` on the end frame;
    incoming starts at `minimumCutoffHz`, opens to `openCutoffHz` one frame
    before the end, then explicit bypass at the end frame. Clear schedules on
    finish/cancel and all reset/preload/fresh/stop/seek/play paths. Timing,
    rates, gain envelopes, logical entry, events, and clocks are unchanged.
  - Add `filterSweepApplied` and `filterSweepMinimumCutoffHz` to
    `DabMixTransitionDiagnostics`, updated before events and retained/cleared
    with the existing diagnostics lifecycle.
- **No loudness compensation:** filtering is passive, monotonic low-pass with
  no positive gain/makeup gain; equal-power gain envelopes are unchanged.
- **Tests and docs:** add `FilterSweepTests` (planner rules/fallbacks/config/
  determinism), player frame-level fake-deck tests (points, fallbacks,
  cancellation, diagnostics), and real `DabMixer` manual-rendering tests
  (frequency attenuation, pre/post bypass exactness, diagnostics, and filter +
  WSOLA beat-match rate restore). Update interface §2/§3/§10-§14, README,
  ADR links, and bump `DabMix.version` to `0.8.0`.

## Consequences

- Easier: hosts can opt into a bounded, deterministic spectral transition on
  accepted smart crossfades without touching DabPlayer internals; filter plans
  degrade gracefully to existing 4A/AutoMix/configured behavior and remain
  observable through diagnostics. Existing callers using the previous
  `replaceUpcoming` overloads see no behavior change.
- Harder / limits: only one fixed 2-pole Butterworth-like low-pass per deck
  with shared cutoff and fixed 128-frame boundary smoothing; sweeps change
  spectral balance/loudness during the fade and can require more CPU at
  runtime (DabPlayer recomputes biquad coefficients per output frame during
  sweeps). No boost, resonance/Q, shelf, multiband EQ, custom effects, key
  shift, outgoing tempo change, gradual rate ramp, incoming offset, or
  energy-adaptive cutoff shape. Filter plans rely on host pairing and are not
  content-key checked. Gated macOS hardware validation (AirPods Pro 48 kHz,
  three consecutive runs, 0 sampled underruns, non-silent tap) now covers
  filter sweeps; iOS devices, built-in 44.1 kHz speakers, route switches,
  CPU/thermal profiling, and subjective sweep listening confirmation remain
  follow-up.

## Revisit if

- Product needs EQ shelves/boosts, adjustable resonance, multiple bands,
  custom effect units, or per-frequency analysis-driven sweep shapes; require
  a new DabPlayer public seam and DabMix contract/ADR.
- Device real-time testing finds per-frame coefficient `exp`/`sin`/`cos`
  cost or audible artifacts unacceptable; optimize DabPlayer interpolation or
  scheduling and document new limits.
- Filter planning should apply to configured crossfade/gapless paths or use a
  changed eligibility/fallback policy; that changes the contract and requires
  updated tests/docs.
