# 0007 — DabPlayer 1.6.0 full-entry reader reuse and source preflight adoption

- **Status:** accepted
- **Date:** 2026-12-26

## Context

DabPlayer `1d50e91f43b8c7703b4601cbd78bcd1ec2f4481a` (v1.6.0, ADR 0006)
adds two additive capabilities on top of the optional decoded PCM reader:

- `DabPCMReaderOptions.mode` with `.playbackWindow` (default) and `.fullEntry`.
  A `.fullEntry` reader attached to a prefetched/ready producer asks that
  producer to decode ahead to EOF independently of playback-ring backpressure,
  publishing PCM to the hub from frame 0 through EOF while spooling playback
  overflow to temporary disk; preload/start/ring contents stay unchanged.
- Source preflight via `DabPCMSourceInfo`, `DabPCMReader.probe`, and
  `DabPlayer`/`DabMixer.probePCMEntry`. Owned active/prefetched entries reuse
  producer metadata; otherwise probe performs a fresh `.prefetch`
  resolver/header/container inspection without opening a long-lived stream
  body.

The DabPlayer pin was bumped in `c041647` (`chore: pin DabPlayer 1.6.0`).
DabMix must expose the new player-level preflight and document/adopt the new
reader mode through its existing facade, without adding decoding, network, or
analysis policy to DabMix.

## Decision

- **Additive public preflight:** add
  `DabMixPlayer.probePCMEntry(_:) async throws -> DabPCMSourceInfo`, forwarding
  through a new `DabMixBus.probePCMEntry` requirement. `DabMixerBus` forwards to
  `DabMixer.probePCMEntry(_:)`; the protocol extension default falls back to
  `DabPCMReader.probe(entry:)` for injected test buses. Errors remain
  `DabPCMReaderError` and cancellation propagates as `CancellationError`.
- **Reader mode pass-through:** `DabMixPlayer.makePCMReader(for:options:)`
  already forwards the complete `DabPCMReaderOptions`, so `.fullEntry` works
  for entries owned by the player's shared mixer and `.playbackWindow` remains
  the default. `.fullEntry` on standalone readers is ignored by DabPlayer
  because standalone readers already decode independently to EOF. Cancelling
  or overflowing a `.fullEntry` reader affects only that reader; playback and
  preload remain unchanged.
- **Documented contract and limits:** update `docs/interface.md` §2/§3/§7/§12
  to describe the new pin, `.playbackWindow` ring/history limit, `.fullEntry`
  decode-ahead disk-spooled reuse, producer-metadata reuse for owned-entry
  probes, fresh probe cost for unowned entries, and the fact that `.fullEntry`
  temporary spool/network usage is bounded by hosting policy rather than by
  DabMix. `probePCMEntry` returns `DabPCMSourceInfo` (`isFinite` requires
  seekable source plus known positive duration; unknown/live sources report
  non-finite with nil duration).
- **Host policy remains host-owned:** DabMix still does not automatically
  analyze, probe, or plan; hosts decide when to preflight, request `.fullEntry`
  analysis, set duration/liveness caps, and manage disk/spool/concurrency.
  Missing/low-confidence/failed/unknown-duration analysis still falls back to
  configured crossfade/gapless behavior.
- **Versioning and tests:** additive public `probePCMEntry` and pin adoption
  move `DabMix.version` to `0.7.0`. Add a fake-bus forwarding test in
  `DabMixPlayerTests` and a real `DabMixerBus`/manual-rendering test in
  `RealMixerManualRenderingTests` with a small playback ring (so `.fullEntry`
  must spool overflow for a prefetched entry larger than the ring), a counting
  resolver proving no duplicate resolver call for owned probe/full-entry
  analysis, `DabPCMReaderError` propagation for an unowned missing source, and
  unchanged playback state/preload state.

## Consequences

- Easier: hosts can call one `DabMixPlayer.probePCMEntry` API to skip
  unknown/live/unbounded sources before analysis, then request a `.fullEntry`
  reader for a prefetched entry and analyze from frame 0 through EOF without a
  second resolver/network/decode pass. Bus adapters and fake bus tests stay
  additive and source-compatible.
- Harder/limits: `.fullEntry` uses temporary disk spool for decoded playback
  overflow beyond the producer ring and analysis consumes CPU for the full
  stream; hosts own those caps and cleanup (DabPlayer cleans spool on
  completion/cancellation). Late `.fullEntry` attachment after history
  eviction, or on an already-playing entry beyond retained history, starts at
  the retained window; unowned probe does a fresh resolver/HEAD/container
  inspection not reused later. `transitionDiagnostics` and existing analysis
  remain unchanged and do not measure hardware audio.

## Revisit if

- DabPlayer adds a reusable preflight handle/session that probes and reads
  from one shared source, or adds spool size/quota/configuration controls;
  update the adapter/docs and pin together.
- Hosts need DabMix to enforce built-in duration/spool/concurrency caps; add
  explicit public policy/configuration and ADR.
