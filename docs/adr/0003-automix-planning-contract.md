# 0003 — Beat-aligned AutoMix planning over advisory analysis

- **Status:** accepted
- **Date:** 2026-12-26

## Context

Milestone 1 proved sample-accurate dual-deck crossfade, scheduling, and
fallback paths. Milestone 2 added deterministic advisory analysis
(`TrackAnalysis`) with per-feature confidence and a versioned local cache.
The next milestone is AutoMix planning: deciding whether and where to place a
transition using tempo/beat-grid, key, and energy evidence.

Constraints:

- AutoMix must degrade gracefully: missing or low-confidence beat/key/energy
  analysis falls back to the configured crossfade.
- Analysis is advisory, not ground truth. The planner must not treat estimated
  tempo/key/energy as exact, and must be deterministic for the same inputs and
  configuration.
- Planning must stay off the audio render path and must not block playback
  start indefinitely; analysis caching and playback state remain separate.
- Beat matching/tempo sync, EQ/filter sweeps, energy manipulation, and smart
  DSP transitions are separate future work. Planning must not smuggle them in.
- The host owns which entry plays next and owns the configured crossfade
  duration (whole seconds `1...12`, default `6`). Incoming entries currently
  start at their first frame; there is no incoming start-offset planning or
  beat-phase locking.
- The issue that must be explicit: aligning an overlap to an outgoing beat and
  ending at the outgoing track's natural end yields a derived duration that is
  not necessarily a whole number of seconds. Rejecting that would either cut
  the tail early or abandon beat alignment.

## Decision

- Add a pure, synchronous, deterministic planner (`AutoMixPlanner`) with a
  value-typed `AutoMixConfiguration` and `AutoMixPlan` result. The planner
  consumes already-produced `TrackAnalysis?` values plus playback context; it
  does not decode audio, call `TrackAnalyzer`, perform cache I/O, or touch
  `DabMixPlayer` during planning. The host computes/caches analyses, invokes
  the planner, and passes the resulting plan with the staged upcoming entry.
- `AutoMixConfiguration` carries per-feature confidence thresholds for tempo,
  key, and energy. Defaults are `0.5` for each; values are clamped to `0...1`
  (non-finite input becomes `1`, the strict value). Thresholds change only
  planning eligibility, never cached analyses.
- Inputs are outgoing/incoming `TrackAnalysis?`, outgoing duration, current
  playhead time, and configured crossfade seconds (clamped with
  `DabMixConfiguration.clampCrossfadeSeconds`, default `6`). Missing analysis,
  stale `algorithmVersion` (not equal to `TrackAnalysisAlgorithm.version`),
  any feature confidence below its threshold, missing/empty beat grids, an
  unsupported/unknown outgoing duration, incompatible keys, or no eligible
  beat produce an explicit `.configuredCrossfade` fallback plan with a
  deterministic `AutoMixFallbackReason`; the fallback plan describes the
  existing configured crossfade semantics and never weakens them.
- **Key compatibility policy** is deliberately conservative and deterministic:
  same tonic (parallel or same mode) is compatible; relative major/minor
  (`majorTonic == minorTonic + 3 mod 12`) is compatible; and same-mode keys
  whose tonics differ by a perfect fourth/fifth (`±5` or `±7` semitones) are
  compatible. All other key pairs are incompatible and fall back rather than
  claim an AutoMix transition.
- **Beat-aligned crossfade plan:** when all gates pass, candidate outgoing
  beats are finite beat times at or after `max(0, currentTime)` for which the
  derived overlap `outgoingDuration - beatTime` is within `1...12` seconds.
  Pick the candidate closest to `outgoingDuration - configuredCrossfadeSeconds`
  (ties choose the later candidate). The plan starts the equal-power crossfade
  at that beat and ends it at the outgoing track's natural end:
  `startTime = beatTime`, `duration = outgoingDuration - beatTime`. The
  incoming entry still starts at frame 0, the equal-power curve and deck
  handoff mechanism are unchanged, and no tempo sync/key shift/EQ/energy
  processing is applied.
- **Duration semantics:** the configured fallback crossfade keeps its whole
  second `1...12` duration. A beat-aligned AutoMix plan is opt-in and has an
  effective overlap duration in continuous seconds within `1...12`, derived
  from the chosen beat to track end; it is never clamped to a whole second and
  never starts/ends outside the track. This range and provenance are part of
  the plan contract so the behavior is explicit for versioning and tests.
- **Plan result:** `AutoMixPlan` carries `strategy` (`.beatAlignedCrossfade` or
  `.configuredCrossfade`), clamped `crossfadeSeconds`, optional `startTime` and
  `duration` (nil for fallback), `confidence` (accepted plan: minimum of the
  six feature confidences; fallback: `0`), optional `fallbackReason`, and
  analysis version provenance. Plans are values suitable for equality tests.
- **Fallback priority** is fixed so identical inputs always yield the same
  reason and tests can assert it: missing outgoing analysis, missing incoming
  analysis, stale analysis version, low tempo confidence, low key confidence,
  low energy confidence, missing beat grid, incompatible key, unsupported
  outgoing duration, no aligned beat. Fallback always means the existing
  configured crossfade path, not a degraded smart transition.
- **Player integration:** `DabMixPlayer.replaceUpcoming(_:autoMixPlan:)` stages
  the plan with the upcoming entry. A `.beatAlignedCrossfade` plan is applied
  only when both provenance versions match the current algorithm version, the
  start/duration values are finite and in bounds, the active deck is seekable
  and playing with a known finite duration, the plan's rounded start frame has
  not passed, its rounded end frame matches the active track duration within
  one frame, and the derived fade frames are `1...12` seconds within one frame
  of the plan duration. Otherwise the existing configured crossfade/gapless
  path runs unchanged using the player's configured seconds. A valid plan
  schedules the same frame-based start/envelopes, suppresses pre-scheduled
  short-track gapless fallback, clamps a fade to a shorter incoming entry, and
  preserves transition events and the single logical session. Plans are
  consumed on transition/fresh handoff and cleared on session reset/stop.
  This preserves the single logical session, frame-scheduled starts,
  transition events, and existing fallback behavior. Planning and analysis
  never run in the render callback or the tick task, and AutoMix is never
  mandatory for hosts.

### Alternatives rejected

- **Put planning inside `TrackAnalyzer`/cache entries:** mixes feature
  extraction with transition policy, makes threshold changes invalidate cached
  analysis, and couples planning to cache I/O. Keep analysis reusable and
  planning pure.
- **Implement beat matching/tempo sync or EQ/filter transitions now:** larger
  DSP/render-path surface; the contract first needs deterministic planning and
  fallback. Keep equal-power crossfade unchanged.
- **Keep beat-aligned durations whole-second only:** would force cutting the
  outgoing tail early or dropping beat alignment; configured fallback already
  provides whole-second crossfades. Continuous beat-aligned AutoMix duration is
  explicit and bounded to `1...12`.
- **Trust analysis without confidence gates:** violates the advisory-analysis
  contract and makes weak tempo/key/energy estimates produce unpredictable
  transitions.
- **Proceed on incompatible keys because analysis is advisory:** a
  conservative compatibility table is useful policy; hosts still get the
  configured crossfade fallback.
- **Run planning asynchronously inside the player tick:** unnecessary
  computation on the playback path; planning is cheap and deterministic once
  analyses exist.

## Consequences

- Easier: planning is deterministic and unit-testable with synthetic
  `TrackAnalysis` values, fallback reasons are observable, configured
  crossfade remains the guaranteed baseline, cached analysis stays
  independent of policy thresholds, and valid plans are applied on the
  player's frame timeline including real `DabMixer` manual-rendering tests.
- Harder: the planner is only as good as confidence estimates and the simple
  major/minor/key-compatibility table; incoming entries cannot be phase-locked
  and no beat matching/energy shaping exists. AutoMix integration with the
  player still needs an additive API and sample-accurate scheduling tests.
- Beat-aligned plan durations may be fractional seconds within `1...12`;
  callers must not assume whole-second durations for opted-in AutoMix plans.
  Hosts can always force the configured whole-second crossfade by falling back
  or disabling AutoMix.
- Tests must cover every fallback reason, threshold boundary, key-pair table,
  beat candidate selection/tie-breaking, duration bounds, determinism, and
  plan/fallback provenance without live network or audio decoding.

## Revisit if

- A product requirement insists AutoMix overlap duration must also be whole
  seconds, or that incoming beat-grid alignment/start offsets must be planned;
  that changes the schedule contract and requires new tests/versioning.
- Beat matching, tempo sync, EQ/filter sweeps, or energy shaping move into
  scope; they need separate DSP/render-path ADRs and hardware validation.
- Confidence thresholds or key compatibility need host-specific policy beyond
  simple configuration; keep policy out of cached analysis and document the
  new deterministic rules.
- Automatic analysis of a playing/streaming entry becomes required; resolve
  the DabPlayer public PCM/chunk provider boundary before wiring planner
  invocation to playback.
