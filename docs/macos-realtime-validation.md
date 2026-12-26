# macOS Real-Time Validation

- **Status:** recorded for the default Bluetooth AirPods Pro output route:
  Milestone 4A beat-match at 24 kHz (listener audibility confirmed) and
  Milestone 4B filter-sweep + beat-match at 48 kHz (automated + non-silent tap
  verified)
- **Date:** 2026-12-26
- **Scope:** hardware-backed macOS real-time validation of Milestone 4A
  beat-matched transitions and Milestone 4B filter-sweep transitions: real
  `DabMixerBus`/`DabMixer`/`DabDeck` playback, plan application, per-deck
  filter-point scheduling, WSOLA incoming rate and clock behavior, exact
  restore/filter cleanup at transition end, transition/end events, tap output,
  and natural end.

## Host and command

- Apple Silicon `arm64`, macOS 27.3 (build `26C62`)
- Default output device at validation time: **DabPods Pro (AirPods Pro),
  Bluetooth, 2 channels**; the earlier 4A run reported 24,000 Hz, while the
  later 4B run reported 48,000 Hz current sample rate. Built-in MacBook Pro
  Speakers were also available at 44,100 Hz but were not selected to avoid
  changing the user's active route.
- Test runs generated local 44.1 kHz FLAC fixtures in a temporary directory;
  no network or service was used:
  - 4A beat-match: 1.5 s sine tones, 440 Hz and 660 Hz;
  - 4B filter-sweep: 1.5 s sine tones, 3,000 Hz and 4,000 Hz (to exercise the
    low-pass sweep), with the same beat-match plan plus `FilterSweepPlan`
    (`minimumCutoffHz = 300`).
- Player gain was set to `0.05` for quiet audible monitoring.
- Command:

```sh
DABMIX_REALTIME_ITERATIONS=3 ./Scripts/macos-realtime-validate.sh
```

The script prints `sw_vers`, architecture, and `system_profiler
SPAudioDataType`, sets `DABMIX_MAC_REALTIME_VALIDATION=1`, and runs
`swift test --filter MacRealtimeValidationTests`. Without that environment
variable the hardware test is skipped by default.

## Results — AirPods Pro Bluetooth (24 kHz output), 3 consecutive iterations

All three runs passed with 1 test each, 0 failures, 0 sampled underruns, and
no failure events. The listener confirmed the audio was audible during the
validation run.

| Metric | Iteration 1 | Iteration 2 | Iteration 3 |
|---|---:|---:|---:|
| Output sample rate | 24,000 Hz | 24,000 Hz | 24,000 Hz |
| Startup-to-playing | 28.6 ms | 28.2 ms | 74.8 ms |
| Upcoming preload-ready | 11.4 ms | 10.9 ms | 93.5 ms |
| Transition-schedule to started playback elapsed | 0.350 s | 0.351 s | 0.322 s |
| Mid-fade incoming scalar rate | 1.05 | 1.05 | 1.05 |
| Mid-fade incoming clock playback rate | 1.05 | 1.05 | 1.05 |
| `transitionBegan` → `transitionEnded` wall delta | 1.138 s | 1.136 s | 1.146 s |
| Scalar rate after transition end | 1.0 | 1.0 | 1.0 |
| Total playing start → stopped | 2.072 s | 2.041 s | 2.015 s |
| Sampled underrun windows | 0 | 0 | 0 |
| Tap callbacks / frames / peak | 20 / 48,000 / 0.02739 | 20 / 48,000 / 0.02739 | 20 / 48,000 / 0.02739 |
| Test wall duration | 2.546 s | 2.448 s | 2.461 s |

Verified assertions in every run:

- planner accepted the beat-match plan: outgoing rate `1.0`, incoming rate
  `1.05`, start `0.5 s`, duration `1.0 s`;
- incoming deck scalar rate was `1.05` mid-fade and its deck clock reported
  `playbackRate ≈ 1.05` while advancing; the scheduled `1.0` rate step existed
  before transition end;
- after `transitionEnded(completed: true)`, incoming scalar rate returned to
  `1.0`, rate schedule was cleared, and incoming clock reported rate `1.0`;
- `transitionBegan` / `transitionEnded` emitted once each with 1.0 s duration,
  `currentEntryChanged(entryID: "b")` emitted, `queueEnded` emitted once, and no
  failure events occurred;
- `DabMixer.audioTap` delivered non-silent PCM on the real output route;
- the incoming entry reached natural end and the player stopped.

## Results — Milestone 4B filter sweep + beat-match (AirPods Pro Bluetooth 48 kHz), 3 consecutive iterations

Command: `DABMIX_REALTIME_ITERATIONS=3 ./Scripts/macos-realtime-validate.sh`.
Each iteration ran both `MacRealtimeValidationTests` cases (beat-match and
filter-sweep + beat-match); both passed, 0 failures, 0 sampled underruns, and
no failure events. The filter-sweep case used 3,000/4,000 Hz fixtures and
`FilterSweepPlan.minimumCutoffHz = 300`; tap output was non-silent on every
run.

| Filter-sweep metric | Iteration 1 | Iteration 2 | Iteration 3 |
|---|---:|---:|---:|
| Output sample rate | 48,000 Hz | 48,000 Hz | 48,000 Hz |
| Startup-to-playing | 25.4 ms | 24.2 ms | 28.2 ms |
| Upcoming preload-ready | 11.1 ms | 10.6 ms | 11.0 ms |
| Transition-schedule to started playback elapsed | 0.354 s | 0.354 s | 0.353 s |
| Mid-fade incoming scalar rate | 1.05 | 1.05 | 1.05 |
| Mid-fade incoming clock playback rate | 1.05 | 1.05 | 1.05 |
| Active `transitionDiagnostics.filterSweepMinimumCutoffHz` | 300 | 300 | 300 |
| Active outgoing / incoming filter point counts | 2 / 3 | 2 / 3 | 2 / 3 |
| `transitionBegan` → `transitionEnded` wall delta | 1.144 s | 1.147 s | 1.153 s |
| Scalar rate after transition end | 1.0 | 1.0 | 1.0 |
| Filter points after transition end | 0 | 0 | 0 |
| Total playing start → stopped | 2.029 s | 2.036 s | 2.032 s |
| Sampled underrun windows | 0 | 0 | 0 |
| Tap callbacks / frames / peak | 20 / 96,000 / 0.02500 | 20 / 96,000 / 0.02500 | 20 / 96,000 / 0.02500 |
| Test wall duration | 2.140 s | 2.152 s | 2.136 s |

Verified assertions in every filter-sweep iteration:

- planner accepted the beat-match plan (`incomingPlaybackRate == 1.05`,
  `outgoingPlaybackRate == 1.0`, start `0.5 s`, duration `1.0 s`) and
  `FilterSweepPlanner` accepted `.lowPassSweep` with minimum cutoff `300 Hz`;
- during the active transition `transitionDiagnostics` reported
  `filterSweepApplied == true`, `filterSweepMinimumCutoffHz == 300`,
  incoming rate `1.05`, `isActive == true`, `completed == nil`,
  `restoredToUnity == false`; outgoing deck had 2 filter points spanning the
  exact `startBusFrame`/`endBusFrame` (open → 300 Hz) and incoming deck had 3
  filter points (`300 Hz` at start, open cutoff before end, explicit bypass at
  `endBusFrame`);
- mid-fade incoming scalar rate and clock rate were `1.05` and the scheduled
  `1.0` restore step was present;
- after `transitionEnded(completed: true)` diagnostics reported
  `filterSweepApplied == true`, `filterSweepMinimumCutoffHz == 300`,
  `completed == true`, `restoredToUnity == true`, `isActive == false`; both
  decks' filter points were empty and incoming scalar rate/clock returned to
  `1.0`;
- `transitionBegan` / `transitionEnded` emitted once each with 1.0 s duration,
  `currentEntryChanged(entryID: "b")` emitted, `queueEnded` emitted once, no
  failure events, and the incoming entry reached natural end/stopped;
- `DabMixer.audioTap` delivered non-silent PCM (`tapPeak ≈ 0.025`) with zero
  sampled underruns; the existing 4A beat-match case in the same iterations
  also passed with zero sampled underruns.

Listening note: the 4A 24 kHz run has separate listener audibility
confirmation recorded above. The 4B 48 kHz run verified non-silent tap output
and real-time correctness automatically; a separate subjective listening
confirmation of the filter sweep was not recorded here.

## Stability checks beyond the hardware loop

- Three consecutive offline `swift test` runs: each executed 63 tests with 1
  gated hardware test skipped and 0 failures (6.5 s / 8.9 s / 6.9 s) at the
  time of 4A.
- Current offline coverage after Milestone 4B: 81 offline tests pass locally;
  2 gated macOS hardware tests (`MacRealtimeValidationTests`) skip by default
  and passed in the 3-iteration hardware run above.
- Targeted ThreadSanitizer runs: 4A beat-match tests (34 tests passed, 0
  failures including real WSOLA manual-rendering tests) and 4B filter-sweep
  tests (9 tests passed, 0 failures including filter planner/player and real
  mixer filter tests).
- Generic iOS Simulator compile: passed after Milestone 4A, 4B implementation,
  and 4B hardware-test addition.

## Observed event timing and limits

- `transitionBegan` and `currentEntryChanged` are emitted when the transition
  schedule is installed on the main actor, which is ahead of the audible fade
  start by the current internal scheduling lead (about 0.15 s; not a public
  timing guarantee and it may change, so hosts must not hard-code it). The
  measured wall delta from
  `transitionBegan` to `transitionEnded` is therefore about 1.14 s for a 1.0 s
  fade (1.0 s duration + 0.15 s lead − tick/reconciliation slack), while the
  rendered audio fade itself is exactly 1.0 s. This is existing M1 event
  timing behavior; use `clock()`/progress for audible sync and
  `transitionDiagnostics` for applied rate/restore observability.
- The 4A 24 kHz run covered the then-default Bluetooth AirPods Pro route;
  the 4B 48 kHz run covered the same AirPods Pro route at its current 48 kHz
  sample rate. Built-in speakers (44.1 kHz), iOS devices, route switches during
  beat-match/filter playback, subjective listening confirmation of filter
  sweeps, and hardware underrun/overload stress remain separate validation
  coverage; select another default output route and rerun the script to record
  it.
- Automated metrics do not judge subjective WSOLA audio quality, grain timbre,
  filter-sweep musicality, or extreme-rate artifacts. The 4A listener only
  confirmed audibility during that run; a dedicated listening session for 4B
  and app-level device integration check are still recommended.
- Filter sweeps use per-output-frame `exp`/`sin`/`cos` coefficient updates in
  DabPlayer during sweeps; the 48 kHz Bluetooth run showed 0 sampled underruns,
  but CPU/thermal/battery profiling on iOS devices was not performed here.
- DabPlayer WSOLA limits remain documented in its ADR 0004: modest-rate
  quality target (`1 ± 0.08`), 256-output-frame grain boundary (~10.7 ms at
  24 kHz), supported extreme range `0.25...4.0` with expected artifacts, and
  streaming lookahead/buffering constraints.
