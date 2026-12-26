# macOS Real-Time Validation

- **Status:** recorded for the default Bluetooth AirPods Pro output route and
  confirmed audible by the listener
- **Date:** 2026-12-26
- **Scope:** hardware-backed macOS real-time validation of Milestone 4A
  beat-matched transitions: real `DabMixerBus`/`DabMixer`/`DabDeck` playback,
  beat-match plan application, WSOLA incoming rate and clock behavior, exact
  restore at transition end, transition/end events, tap output, and natural
  end.

## Host and command

- Apple Silicon `arm64`, macOS 27.3 (build `26C62`)
- Default output device at validation time: **DabPods Pro (AirPods Pro),
  Bluetooth, 2 channels, 24,000 Hz**; built-in MacBook Pro Speakers were also
  available at 44,100 Hz but were not selected to avoid changing the user's
  active route.
- Test runs generated local 44.1 kHz FLAC fixtures (1.5 s sine tones, 440 Hz
  and 660 Hz) in a temporary directory; no network or service was used.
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

## Stability checks beyond the hardware loop

- Three consecutive offline `swift test` runs: each executed 63 tests with 1
  gated hardware test skipped and 0 failures (6.5 s / 8.9 s / 6.9 s).
- Targeted ThreadSanitizer run:
  `swift test --sanitize=thread --filter 'BeatMatchPlannerTests|DabMixPlayerTests|RealMixerManualRenderingTests'`
  — 34 tests passed, 0 failures, including real WSOLA manual-rendering tests.
- Generic iOS Simulator compile: passed after Milestone 4A implementation.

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
- This run covered the current default Bluetooth AirPods Pro route at 24 kHz.
  Built-in speakers (44.1 kHz), iOS devices, route switches during beat-match
  playback, and hardware underrun/overload stress remain separate validation
  coverage; select another default output route and rerun the script to record
  it.
- Automated metrics do not judge subjective WSOLA audio quality, grain timbre,
  or extreme-rate artifacts. The listener only confirmed audibility during
  this run; a dedicated listening session and app-level integration check are
  still recommended.
- DabPlayer WSOLA limits remain documented in its ADR 0004: modest-rate
  quality target (`1 ± 0.08`), 256-output-frame grain boundary (~10.7 ms at
  24 kHz), supported extreme range `0.25...4.0` with expected artifacts, and
  streaming lookahead/buffering constraints.
