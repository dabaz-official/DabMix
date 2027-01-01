# DabMix

A Swift package on top of [DabPlayer](https://github.com/dabaz-official/DabPlayer)
for transitions between tracks on iOS and macOS.

> **Status:** Milestone 1 (dual-deck crossfade), Milestone 2 (offline track
> analysis with a versioned local cache), Milestone 3 (AutoMix planning with
> frame-scheduled player integration), Milestone 4A (beat-matched crossfade
> with per-deck pitch-preserving rate), optional PCM-reader analysis input,
> bounded-memory streaming analysis, transition-rate diagnostics, DabPlayer
> 1.6.0 full-entry prefetched reader reuse/source preflight, Milestone 4B
> low-pass filter-sweep crossfades, Milestone 4C opt-in gradual
> post-transition rate recovery, and silent active-entry preparation for
> host-side restore/prebuffer flows are implemented. Other smart DSP remains
> future work. See [`docs/interface.md`](docs/interface.md) for the public
> contract.

## Scope

DabMix owns:

- dual-deck scheduling and preloaded handoff between the current and next entry,
  with a main-actor scheduling tick loop that runs only while playing or timed
  transition/rate-recovery work is in flight and is cancelled while quiescent
  paused (restarted on resume or when new work needs it)
- silent active-entry preparation (`prepare(_:from:)` + `resume()` for
  restoring/prebuffering the current track before the user presses play)
- crossfade transitions with a variable duration in whole seconds
  (1–12, default 6) and loudness-smooth curves
- track analysis: tempo/beat grid, key, energy, cue points, confidence, and
  local algorithm-versioned cache (host-supplied mono PCM or `DabPCMReader`
  chunk input processed by bounded-memory streaming accumulators)
- deterministic AutoMix planning: beat-aligned equal-power crossfade
  start/duration from advisory analyses, explicit fallback to configured
  crossfade, and frame-scheduled plan application in `DabMixPlayer`
- deterministic beat-matched crossfade planning and frame-scheduled incoming
  deck rate application with layered AutoMix/configured fallback, plus
  read-only `transitionDiagnostics` for applied rate/restore observability
- Milestone 4B opt-in low-pass filter-sweep planning and per-deck bus-frame
  filter automation during accepted smart transitions, with deterministic
  planning fallback and diagnostics
- Milestone 4C opt-in gradual post-transition rate recovery from the
  beat-matched incoming rate back to `1.0` with bounded media coverage and
  recovery lifecycle/diagnostics
- optional decoded-PCM reader input from DabPlayer for host-invoked track
  analysis (active/prefetched attach or standalone decode), with `.fullEntry`
  prefetched decode-ahead reuse, `probePCMEntry` source preflight, cache, and
  fallback behavior unchanged

DabMix deliberately does not own:

- decoding, streaming, buffering, or audio output — those belong to DabPlayer
- catalog, service APIs, queue/history/repeat/shuffle policy, or persistence
- SwiftUI, design tokens, lyrics, artwork, Now Playing, or settings UI

## Dependency

- `DabPlayer` pinned at `59203ee8405980aa7e9d15374059069580d21471` (v1.9.2)
  in `Package.swift` and `Package.resolved`

## Commands

```sh
swift build
swift test
```

When the selected toolchain is CommandLineTools, point at Xcode:

```sh
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift build
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift test
```

Optional macOS audio-hardware validation (uses the current default output
route; skipped by the normal suite unless enabled):

```sh
DABMIX_REALTIME_ITERATIONS=3 ./Scripts/macos-realtime-validate.sh
```

## Documents

- [`docs/interface.md`](docs/interface.md) — public API contract, crossfade
  behavior, fallback rules, and known limits
- [`docs/adr/0001-dual-deck-crossfade.md`](docs/adr/0001-dual-deck-crossfade.md)
  — architecture decision for the dual-deck crossfade engine
- [`docs/adr/0002-track-analysis-boundary-and-cache.md`](docs/adr/0002-track-analysis-boundary-and-cache.md)
  — architecture decision for analysis input, deterministic features, and cache
- [`docs/adr/0003-automix-planning-contract.md`](docs/adr/0003-automix-planning-contract.md)
  — architecture decision for AutoMix planning and fallback
- [`docs/adr/0004-beat-matched-transitions.md`](docs/adr/0004-beat-matched-transitions.md)
  — architecture decision for beat-matched planning and per-deck rate application
- [`docs/adr/0005-pcm-reader-analysis-input.md`](docs/adr/0005-pcm-reader-analysis-input.md)
  — architecture decision for optional PCM-reader analysis input
- [`docs/adr/0006-bounded-streaming-analysis-and-diagnostics.md`](docs/adr/0006-bounded-streaming-analysis-and-diagnostics.md)
  — architecture decision for bounded-memory streaming analysis and transition diagnostics
- [`docs/adr/0007-dabplayer-1.6-full-entry-reader-adoption.md`](docs/adr/0007-dabplayer-1.6-full-entry-reader-adoption.md)
  — architecture decision for DabPlayer 1.6.0 full-entry prefetched reader reuse and source preflight adoption
- [`docs/adr/0008-filter-sweep-crossfades.md`](docs/adr/0008-filter-sweep-crossfades.md)
  — architecture decision for Milestone 4B filter-sweep planning and per-deck filter automation
- [`docs/adr/0009-gradual-rate-recovery.md`](docs/adr/0009-gradual-rate-recovery.md)
  — architecture decision for Milestone 4C gradual post-transition rate recovery
- [`docs/adr/0011-active-entry-prepare.md`](docs/adr/0011-active-entry-prepare.md)
  — architecture decision for silent active-entry preparation and resume
- [`docs/macos-realtime-validation.md`](docs/macos-realtime-validation.md) —
  recorded hardware validation results and limits
