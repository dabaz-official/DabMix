# DabMix

A Swift package on top of [DabPlayer](https://github.com/dabaz-official/DabPlayer)
for transitions between tracks on iOS and macOS.

> **Status:** Milestone 1 (dual-deck crossfade), Milestone 2 (offline track
> analysis with a versioned local cache), and Milestone 3 (AutoMix planning
> with frame-scheduled player integration) are implemented. The Milestone 4
> beat-matched transition contract is drafted in [`docs/interface.md`](docs/interface.md)
> §13 (proposed, not implemented; requires a DabPlayer per-deck rate
> capability). See [`docs/interface.md`](docs/interface.md) for the public
> contract.

## Scope

DabMix owns:

- dual-deck scheduling and preloaded handoff between the current and next entry
- crossfade transitions with a variable duration in whole seconds
  (1–12, default 6) and loudness-smooth curves
- track analysis: tempo/beat grid, key, energy, cue points, confidence, and
  local algorithm-versioned cache (host-supplied mono PCM input)
- deterministic AutoMix planning: beat-aligned equal-power crossfade
  start/duration from advisory analyses, explicit fallback to configured
  crossfade, and frame-scheduled plan application in `DabMixPlayer`

DabMix deliberately does not own:

- decoding, streaming, buffering, or audio output — those belong to DabPlayer
- catalog, service APIs, queue/history/repeat/shuffle policy, or persistence
- SwiftUI, design tokens, lyrics, artwork, Now Playing, or settings UI

## Dependency

- `DabPlayer` pinned at `56a78c0ef3cb9c682639ae0ac74b77296f0e0db1` in
  `Package.swift` and `Package.resolved`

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

## Documents

- [`AGENTS.md`](AGENTS.md) — project contract, pins, commands, and gates
- [`docs/interface.md`](docs/interface.md) — public API contract, crossfade
  behavior, fallback rules, and known limits
- [`docs/adr/0001-dual-deck-crossfade.md`](docs/adr/0001-dual-deck-crossfade.md)
  — architecture decision for the dual-deck crossfade engine
- [`docs/adr/0002-track-analysis-boundary-and-cache.md`](docs/adr/0002-track-analysis-boundary-and-cache.md)
  — architecture decision for analysis input, deterministic features, and cache
- [`docs/adr/0003-automix-planning-contract.md`](docs/adr/0003-automix-planning-contract.md)
  — architecture decision for AutoMix planning and fallback
