# AGENTS.md — Project Contract

## Project

- **Name:** DabMix
- **Purpose:** A Swift package on top of DabPlayer that owns transitions
  between tracks for iOS and macOS: dual-deck scheduling, crossfade, track
  analysis, and AutoMix transition planning. It is independent of any music
  service, catalog, queue policy, and host UI.
- **Repo:** `https://github.com/dabaz-official/DabMix` (planned; local
  repository only for now)
- **Canonical URL:** `https://github.com/dabaz-official/DabMix`
- **Primary locale:** `en` (repository artifacts; no user-facing UI)
- **Owner:** DabAZ

## Required reading (in order)

1. **DabAgents** @ `v1.1.0` — `https://github.com/dabaz-official/DabAgents`;
   start at `rules/01-operating.md`, which routes to the other rules
2. **DabDesign** @ `v1.2.0` — `https://github.com/dabaz-official/DabDesign`;
   start at `GUIDELINE.md`
3. **DabFonts** @ `v1.0.1` — `https://github.com/dabaz-official/DabFonts`;
   start at `GUIDELINE.md`
4. **DabPlayer** @ `c9d084739bf5eca369034834a36995b162aafbdb` (main, no
   release tag yet) — `https://github.com/dabaz-official/DabPlayer`; start at
   `AGENTS.md`, `README.md`, and `docs/interface.md`

This repository has no UI. DabDesign and DabFonts are pinned for consistency
and apply only if a demo app or other UI is added.

## Dependency pins

- **DabPlayer:** `c9d084739bf5eca369034834a36995b162aafbdb` — recorded in
  `Package.swift` and `Package.resolved`; change the pin in the same commit as
  the code adopting it.
- **DabAgents:** `v1.1.0`
- **DabDesign:** `v1.2.0`
- **DabFonts:** `v1.0.1`

## Stack

- **Language:** Swift 6 language mode, Swift tools 6.0
- **Package:** Swift Package Manager; product `DabMix` (library)
- **Platforms:** iOS 15+, macOS 13+ (matching DabPlayer)
- **Dependencies:** `DabPlayer` (library product), required
- **Frameworks:** AVFoundation, Accelerate, Foundation, and other system
  frameworks as needed; system frameworks only unless an ADR records a reason
- **Host UI:** owned by host apps; DabMusic integrates DabMix and keeps all
  SwiftUI, queue policy, catalog, persistence, lyrics, and settings UI
- **Persistence / service logic:** none in this repository; audio analysis
  caches may only be derived from audio content or caller-supplied identifiers
  and must not talk to a music service

## Commands

Run from the repository root:

```sh
swift build
swift test
```

Use the full Xcode toolchain for SwiftPM on machines where the selected
toolchain is CommandLineTools:

```sh
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift build
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift test
```

iOS compile check when platform code changes:

```sh
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcodebuild \
  -scheme DabMix \
  -destination 'generic/platform=iOS Simulator' \
  -derivedDataPath .build/ios-derived \
  CODE_SIGNING_ALLOWED=NO \
  -quiet \
  build
```

## Definition of Done

- [ ] Acceptance criteria met and verified with the project commands
- [ ] `swift build` and `swift test` pass
- [ ] iOS compile verified when platform code changes
- [ ] Mix/audio-path changes include sample-accuracy tests using AVAudioEngine
      manual rendering where applicable (fade curves, overlap boundaries,
      deck handoff, short-track/unknown-duration fallback)
- [ ] No locks, allocation, or Swift concurrency hops inside real-time render
      callbacks; analysis work runs off the main/audio threads and is
      cancellable
- [ ] No live network dependency in automated tests; use injected sources,
      local fixtures, or local test servers
- [ ] Public API has doc comments; behavior and limits documented
      (transition duration range, curves, fallback rules, confidence limits)
- [ ] Docs, ADR, and interface draft updated when behavior or contracts change
- [ ] No host-specific types (NetEase, Song, SwiftUI, History) leaked into the
      library
- [ ] No secrets, debug logs, or commented-out code

## Structure

```
Sources/DabMix/          public facade, transition scheduling, analysis, planning
Tests/DabMixTests/       unit, fixture, and manual-rendering integration tests
docs/adr/                architecture decision records
docs/                    interface contract and phase notes
```

Host UI and host queue policy stay in DabMusic.

## Project-specific rules

- One-way dependency: `DabMusic -> DabMix -> DabPlayer`. DabMix consumes only
  DabPlayer's public API; it never edits or relies on DabPlayer internals.
- DabMix owns transitions, not playback or queue policy:
  - DabMix owns dual-deck scheduling, preloading both sides of a transition,
    fades, transition timing, and transition events.
  - The host owns which track plays next, queue/history/repeat/shuffle policy,
    catalog access, persistence, lyrics, artwork, and UI. The host hands DabMix
    entries/sources and configuration.
- No service, catalog, network, or metadata persistence in DabMix. Resolvers
  are supplied by the host; tests never require the live network.
- Crossfade contract: overlap the tail of the current track with the start of
  the next track. Duration is variable in whole seconds; the allowed range is
  `1...12`, the default is `5`, and invalid values are clamped. Curves must
  keep perceived loudness smooth (equal-power), and short tracks, unknown
  durations, streams, and failed preloads must degrade safely (shortened fade
  or gapless handoff without dropping playback).
- Keep one logical playback session: report one logical current entry to the
  host even while two decks sound during a transition. Expose clear events for
  transition start/end alongside logical state, progress, and failures.
- AutoMix must degrade gracefully: if beat/key/energy analysis is missing or
  low confidence, fall back to the configured crossfade. Analysis is
  deterministic for the same input, cached locally by content key, never
  blocks playback start indefinitely, and never runs on the audio render path.
- Treat track analysis as advisory input, not ground truth: record confidence,
  version analysis algorithms in the cache key, and make stale caches
  rebuildable.
- Keep the first milestone small: dual-deck crossfade (configurable duration)
  before beat-matched AutoMix. Do not add beat matching, EQ/filter sweeps, or
  smart transitions until the crossfade deck handoff is sample-accurate and
  covered by tests.
- A breaking change means removing or renaming public API, or changing
  documented transition, timing, or loudness semantics; it requires a major
  version bump.
- Default to system frameworks (`AVFoundation`, `Accelerate`, `CoreMedia`).
  Adding a third-party dependency requires an ADR and recorded reason.
- Do not copy source code from another audio library; use it as a behavioral
  reference only and record attribution in `README.md`.

## Surface assets

None. This is a library with no UI surfaces.

## Exceptions

- DabDesign responsive/visual gates and DabFonts typography rules do not apply
  until a sample or demo UI exists. Review date: 2027-06-30.
- Crossfade is implemented here, not in DabPlayer or DabMusic, per DabPlayer's
  package boundary.
