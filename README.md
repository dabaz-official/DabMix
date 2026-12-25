# DabMix

A Swift package on top of [DabPlayer](https://github.com/dabaz-official/DabPlayer)
for transitions between tracks on iOS and macOS.

> **Status:** Milestone 1 dual-deck crossfade is implemented. The package
> currently owns the two-deck crossfade engine and transition scheduler; track
> analysis and AutoMix transition planning come next. See
> [`docs/interface.md`](docs/interface.md) for the public contract.

## Scope

DabMix owns:

- dual-deck scheduling and preloaded handoff between the current and next entry
- crossfade transitions with a variable duration in whole seconds
  (1–12, default 6) and loudness-smooth curves
- track analysis: tempo/beat grid, key, energy, cue points, and local cache
- AutoMix transition planning with graceful fallback to crossfade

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
