# 0002 — Host-supplied analysis input, deterministic features, and versioned local cache

- **Status:** accepted
- **Date:** 2026-12-25

## Context

Milestone 2 adds track analysis to DabMix: tempo/beat grid, key, energy, and
cue points. The package contract requires advisory, confidence-bearing results,
deterministic output for the same input, local caching by content key with
algorithm versions, cancellable work off the main and audio threads, and no
service, catalog, or network access.

`DabPlayer` owns decoding and streaming, and its public API does not expose
decoded PCM. `DabMix` must consume only public `DabPlayer` API and must not
own decoding or streaming itself. Automatically analyzing the active entry
would also couple analysis latency to playback start, which the contract
forbids.

## Decision

Amended in part by ADR 0005 (optional `DabPCMReader` input) and ADR 0006
(bounded-memory streaming accumulators and algorithm version `"2"`); the
deterministic features, confidence, cache, and boundary rules below remain.

- **Input boundary:** `TrackAnalyzer` accepts `AnalysisAudio` — host-supplied
  mono normalized PCM plus sample rate — and a caller-defined `contentKey`.
  The host (or a future public DabPlayer PCM provider) owns decoding,
  downmixing, and content identity. DabMix never streams, fetches metadata, or
  calls a service for analysis.
- **Pure deterministic engine:** `AnalysisEngine` is pure Swift/Accelerate
  over the supplied samples. Tempo uses a 10 ms RMS onset envelope and
  normalized autocorrelation in the 80...180 BPM range with phase-selected beat
  times. Key uses a 4096-point Hann FFT chroma (55...2000 Hz, up to 256 evenly
  selected windows) correlated against major/minor Krumhansl profiles. Energy
  uses whole-input RMS/peak plus 250 ms RMS windows. Cue points are first beat,
  last beat, and highest-energy window, sorted by time.
- **Confidence is first-class:** tempo, key, and energy each report a value in
  `0...1`; tempo/key return zero confidence with deterministic defaults when
  no signal supports an estimate. `overallConfidence` is the conservative
  minimum of the three. Analysis is advisory, not ground truth; AutoMix
  planning will decide thresholds and fall back to configured crossfade.
- **Versioned local cache:** results are cached as derived JSON under the user
  caches directory (`DabMix/Analysis`) or an injected directory. The cache key
  is the SHA-256 of `contentKey + algorithmVersion`; every payload is verified
  for matching content key and algorithm version before use. Missing, corrupt,
  or stale-version entries are treated as misses and rebuilt; writes are
  atomic. Cache I/O failures are non-fatal because analysis can still be
  returned. Cache entries contain only the derived analysis, never audio,
  service metadata, or URLs.
- **Concurrency and cancellation:** `TrackAnalyzer` is an actor for cache
  coordination; CPU analysis runs in a detached utility task with cooperative
  cancellation checks and throws `CancellationError`. Analysis is opt-in: it
  never runs automatically on `DabMixPlayer.play`, the tick task, or the render
  path, so it cannot block playback start or allocate on render callbacks.
- **System frameworks only:** Accelerate for FFT/windowing and CryptoKit for
  cache filename hashing; Foundation for JSON and file I/O.

### Alternatives rejected

- **Add PCM decoding to DabPlayer now:** a cross-repository public API change
  not required for the first offline analysis layer. A future PCM provider can
  feed `AnalysisAudio` without changing the analyzer contract.
- **Analyze the active track inside `DabMixPlayer.play`:** would couple
  decoding/analysis latency to playback start and risk blocking playback.
- **Decode inside DabMix:** violates the one-way `DabMix -> DabPlayer` boundary
  and DabMix's non-ownership of decoding/streaming.
- **Cache by service ID or URL:** forbidden service/catalog coupling and stale
  when URLs rotate; the host-supplied content key is the portable identity.
- **In-memory-only cache or unversioned cache:** fails local cache persistence
  and stale-result rebuild requirements.
- **Treating analysis as ground truth:** wrong for octave/key/energy edge cases;
  every feature records confidence and consumers must be able to fall back.

## Consequences

- Easier: analysis is testable with deterministic synthetic PCM, runs off the
  main/audio path, is cancellable, and reuses local cache entries across
  launches. Feature algorithms can improve by bumping
  `TrackAnalysisAlgorithm.version`, which guarantees stale caches are not
  reused.
- Harder: hosts must supply decoded mono PCM and a stable content key; DabMix
  does not yet automatically pull audio from a playing `DabPlayer` entry.
  Supporting automatic analysis of streams needs a future public PCM provider
  decision. Tempo detection is bounded to 80...180 BPM and key detection is
  major/minor only; both may be wrong on real music, which is why confidence
  is advisory.
- Later AutoMix planning must read individual feature confidences, fall back to
  configured crossfade on weak/missing analysis, and remain off the render
  path.

## Revisit if

- A host needs analysis automatically fed from DabPlayer playback/streaming;
  design a public PCM/chunk provider or host decoder contract and pin bump.
- Tempo/key/energy algorithms need richer models (octave disambiguation, key
  changes, structural segmentation, ML models); bump the algorithm version and
  document confidence limits.
- Cache format/location needs migration, eviction policy, or host-injected
  storage; preserve version-in-key invalidation and atomic writes.
