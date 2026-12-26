# 0005 — PCM reader as an optional analysis input

- **Status:** accepted
- **Date:** 2026-12-26

## Context

DabMusic's product decision is that it will not implement a second decoder;
analysis needs the decoded, trimmed, seek/timeline-aligned PCM that DabPlayer
already produces for local files, remote/range sources, sequential streams,
active playback, and prefetched entries.

DabPlayer `6740e5ce1a99c2c19cff12f2f57f7d2d998ce651` adds the optional public
`DabPCMReader`/`DabPCMChunk`/`DabPCMReaderOptions` surface (DabPlayer ADR 0005,
version 1.5.0). It provides planar Float32 mono/stereo chunks on the entry
media timeline off the audio render path, reusing active/prefetched producers
or decoding standalone, with cancellation and bounded-queue/backpressure
semantics.

DabMix previously accepted only a complete mono `AnalysisAudio` array from the
host. This decision adds a direct reader input while keeping DabMix free of
decoding, streaming, network, and service logic.

## Decision

- Add public `DabMixPlayer.makePCMReader(for:options:)`, forwarding to the
  shared `DabMixer.makePCMReader` so active/prefetched/loading/ready entries
  attach to the existing producer's decoded PCM hub without opening a second
  resolver/network/decoder path. Other entries fall back to `DabPCMReader.open`
  (standalone independent decode). Reading/cancelling never alters playback
  state, queue, rate, gain, ring consumption, or engine behavior.
- Add public `TrackAnalyzer.analyze(contentKey:reader:)` taking a `DabPCMReader`
  and consuming it as the single logical consumer. The analyzer owns and
  cancels the reader for the call (including cache hits and errors). Chunk
  consumption, validation, and accumulation happen off the render/audio path;
  the existing pure analysis engine remains in its detached utility task.
- Preserve the existing `analyze(contentKey:audio:)` API for hosts that
  already have complete mono PCM; both paths share the same deterministic
  engine and cache.
- **Chunk contract enforcement:** chunks must begin at entry media frame `0`
  and be strictly contiguous, use a positive finite sample rate that never
  changes within a reader stream, contain at least one frame, and have
  equal-length planar stereo channels. Stereo chunks are downmixed to mono by
  averaging left and right (matching DabPlayer's `.mono` layout), then
  accumulated into `AnalysisAudio` at the chunk sample rate. Malformed,
  gapped, inconsistent, or partial sources (for example a late-attached
  history window starting after frame 0) throw
  `TrackAnalysisError(.invalidReaderAudio)` rather than caching a partial
  analysis under the full content key.
- **Reader failures and cancellation:** `DabPCMReaderError` values (resolver/
  network/decode/bufferOverflow/sourceInterrupted/etc.) propagate unchanged.
  Task cancellation cancels the reader and throws `CancellationError`.
  External concurrent cancellation of a reader during analysis is unsupported
  because EOF and cancellation are indistinguishable through the reader's
  `nextChunk()` nil contract; callers cancel the analysis task or let the
  analyzer own the reader. A cache hit cancels the reader without consuming
  it.
- **Provider limits inherited:** attached readers have a bounded replay
  history (about two seconds / at most 131,072 frames) and bounded per-reader
  queue; a slow attached reader can be closed with `.bufferOverflow` without
  affecting playback, while standalone readers apply backpressure. Attached
  history starts at frame 0 only for entries attached before the history
  window is evicted; full-track analysis should attach near playback/preload
  start or use a standalone reader for non-active entries. Unknown-duration
  streams yield `entryDuration == nil` and require cancellation or natural
  stream end to complete analysis; frame timestamps stay monotonic.
- **Product boundary:** `contentKey` remains host-supplied; DabMix does not
  compute service identities, fetch metadata, decode audio, or call a network
  service. The analyzer cache stays keyed by `contentKey + algorithmVersion`.
  No automatic analysis is started by `DabMixPlayer`/`DabMixer`; hosts opt in.
  DabMusic still chooses when to enable AutoMix and remains without a separate
  decoder.

## Consequences

- Easier: host/DabMusic can create a reader from any `AudioEntry` (with
  attached reuse for active/prefetch entries) and pass it to one analyzer call;
  missing analysis continues to fall back to configured crossfade.
- Harder: callers must provide enough attached queue buffering or consume
  concurrently; late-attached readers may start mid-track and are rejected by
  the analyzer as partial. Reader errors are surfaced as DabPlayer reader
  errors, not remapped into `TrackAnalysisError`. Chunk accumulation originally
  scaled with track length; ADR 0006 replaces accumulation with bounded-memory
  streaming accumulators while preserving this reader boundary.
- Tests must cover standalone local decode, mono/stereo equivalence, cache-hit
  reader cancellation, provider error propagation, malformed chunk sequences,
  cancellation, and `DabMixPlayer.makePCMReader` attached active/prefetched
  reads without altering playback state.

## Revisit if

- Long-track/live-stream analysis memory needs were addressed by ADR 0006's
  bounded-memory streaming analyzer; revisit if hosts need built-in duration
  caps or a different incremental key estimator.
- Full-entry prefetched reuse and source preflight were adopted from DabPlayer
  1.6.0 in ADR 0007.
- Hosts need to attach to a reader after history eviction with full-track
  analysis, or need an explicit partial-analysis result with an offset/limit
  contract.
- DabPlayer's reader API, backpressure policy, timeline/channel semantics, or
  error model changes; update this adapter and tests accordingly.
