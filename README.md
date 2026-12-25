# DabMix

A Swift package on top of [DabPlayer](https://github.com/dabaz-official/DabPlayer)
for transitions between tracks on iOS and macOS.

> **Status:** initial scaffold. The package currently reserves the `DabMix`
> module; the crossfade engine, dual-deck scheduling, track analysis, and
> AutoMix transition planning come next.

## Scope

DabMix owns:

- dual-deck scheduling and preloaded handoff between the current and next entry
- crossfade transitions with a variable duration in whole seconds
  (1–12, default 5) and loudness-smooth curves
- track analysis: tempo/beat grid, key, energy, cue points, and local cache
- AutoMix transition planning with graceful fallback to crossfade

DabMix deliberately does not own:

- decoding, streaming, buffering, or audio output — those belong to DabPlayer
- catalog, service APIs, queue/history/repeat/shuffle policy, or persistence
- SwiftUI, design tokens, lyrics, artwork, Now Playing, or settings UI

## Dependency

- `DabPlayer` pinned at `c9d084739bf5eca369034834a36995b162aafbdb` in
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
