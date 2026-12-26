# 0006 — Bounded-memory streaming analysis, transition diagnostics, and event-lead documentation

- **Status:** accepted
- **Date:** 2026-12-26

## Context

DabMusic's host integration (handoff from commits `f8b68bad` / `4056821b`)
requested DabMix-side follow-ups after it adopted `DabPCMReader` input,
`BeatMatchPlanner`, and `replaceUpcoming(_:beatMatchPlan:)`:

1. `TrackAnalyzer` retained complete mono PCM before feature extraction
   (~35–50 MB for a 4–5 minute track and more for long tracks), so the host
   temporarily imposed known-duration `<= 8 minutes` and skipped unknown/live
   streams.
2. `BeatMatchPlan` proved what the host submitted, but the host could not
   observe from public API whether the player actually applied the incoming
   deck rate and restored it to `1.0` after the transition.
3. `transitionBegan`/`currentEntryChanged` can arrive up to ~0.15 s before the
   audible fade because events are emitted when the schedule is installed.
   Hosts needed the scheduling-lead contract and whether it may change.
4. Optional analyzer duration/concurrency guardrails were requested if DabMix
   adopted such a policy.

## Decision

- **Streaming analyzer input for both paths:** `TrackAnalyzer` feeds a shared
  `StreamingAnalysisEngine` incrementally from `AnalysisAudio` blocks or
  `DabPCMReader` chunks. Chunks are validated and downmixed as before, then
  processed and discarded. Energy uses a running whole-input RMS/peak plus one
  active 250 ms accumulator; tempo uses a 10 ms hop RMS stream, a fixed-size
  onset ring, incremental per-lag autocorrelation sums, and per-lag phase
  sums; key keeps one 4096-sample rolling window and up to 256 chroma vectors
  using deterministic power-of-two stride decimation as the stream grows.
  Complete PCM is never retained. Returned `energy.samples` and beat times
  remain duration-scaled feature outputs by contract.
- **Algorithm version bump:** key window selection is now streaming
  stride-based rather than chosen from a complete buffer, so
  `TrackAnalysisAlgorithm.version` moves from `"1"` to `"2"`. Existing cached
  analyses at version `"1"` are treated as misses and rebuilt; cache key and
  payload verification rules are unchanged.
- **No built-in duration or concurrency policy:** bounded working memory removes
  the need for a hard duration cap. `TrackAnalyzer` remains an actor for cache
  coordination but does not impose a concurrency semaphore or duration/stream
  cutoff. Hosts own product caps (duration/liveness checks), task
  deduplication/cancellation, and concurrency limits; this is documented in
  `docs/interface.md` §7/§12.
- **Transition diagnostics:** add read-only
  `DabMixTransitionDiagnostics` and `DabMixPlayer.transitionDiagnostics`.
  While active it reports `fromEntryID`, `toEntryID`, the applied incoming
  rate (`nil` for configured/AutoMix fallback), `startBusFrame`, `endBusFrame`,
  scheduled `rateRestoreBusFrame`, `isActive == true`, `completed == nil`, and
  `restoredToUnity == false`. After finish/cancel it reports `isActive == false`,
  `completed: Bool`, and `restoredToUnity == true` after the player resets the
  incoming deck's scalar rate to `1.0` and clears rate steps. It is updated
  before `transitionBegan`/`transitionEnded` are emitted, retained until the
  next transition or session reset (`play`/`stop`), and explicitly reflects
  scheduled/applied public deck state and the player's own reset rather than a
  hardware audio measurement.
- **Scheduling lead contract:** document that the ~0.15 s lead is an internal
  scheduling parameter, not a public constant or timing guarantee, and may
  change without a major version. Audio fade start/end frames, duration, and
  equal-power gains remain contractual. Events are ordered lifecycle/logical
  state notifications emitted at schedule installation/completion
  reconciliation; hosts must use audio timeline/clock/progress for audible
  synchronization and must not hard-code `0.15` s. Code comments and
  `docs/interface.md` §5/§12 state this explicitly.
- **Versioning:** additive public diagnostics plus streaming analyzer
  algorithm version bump move `DabMix.version` to `0.6.0`; no existing public
  signature, transition timing, or loudness semantics change.

## Consequences

- Easier: long tracks no longer require a tight memory cap for analysis; memory
  working set is bounded to fixed feature buffers plus returned feature arrays.
  Hosts can observe applied beat-match rate/restore lifecycle through public
  API without hard-coding event wall-clock timing. Version `"2"` caches rebuild
  deterministically while remaining local-only and derived from audio/content
  key.
- Harder / limits: analyzed outputs still grow with duration (`energy.samples`,
  `beatTimes`), analysis CPU remains linear in duration, and hosts still choose
  duration/stream caps and concurrency. `transitionDiagnostics` does not
  measure audio hardware output and is cleared on `play`/`stop`; it must not be
  treated as a second control surface.
- Tests: `StreamingAnalysisTests` checks chunk-boundary determinism and a
  9-minute incremental stream with bounded key buffers; `DabMixPlayerTests`
  checks active/ended/cancelled diagnostics snapshots from delegate callbacks
  and session reset; `RealMixerManualRenderingTests` checks ended beat-match
  diagnostics on the real `DabMixer` manual-rendering graph. Existing
  analysis/beat-match/fallback tests remain green.

## Revisit if

- Hosts need a shared built-in duration/concurrency policy rather than
  host-owned caps; add explicit public configuration/constants and tests.
- `transitionDiagnostics` needs richer fields (for example actual rendered
  rate telemetry) or a hardware-measured confirmation path; keep it additive
  and preserve its non-control semantics.
- Key stride sampling accuracy on long tracks needs a different bounded
  estimator; bump `TrackAnalysisAlgorithm.version` and document the tradeoff.
