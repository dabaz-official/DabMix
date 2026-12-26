# ADR 0010: Shared equalizer pass-through on DabMixPlayer

- Status: accepted
- Date: 2026-12-26

## Context

DabPlayer 1.9.0 added `equalizerBands` and `equalizerPreampGain` to
`DabMixer`. DabMusic plays through `DabMixPlayer` over a `DabMixerBus`, so the
host needs the same controls on the DabMix surface to drive a graphic equalizer
against the shared mixed output.

## Decision

- Add `equalizerBands` (max 16 bands; empty bypasses EQ) and
  `equalizerPreampGain` (clamped `-24...24` dB; non-finite becomes 0) to
  `DabMixBus`.
- `DabMixerBus` forwards both properties to its `DabMixer`.
- `DabMixPlayer` exposes the same properties, clamping band count and preamp
  before writing to the bus, and documents the live-update/rewire behavior
  inherited from DabPlayer's shared mixer.
- EQ sits after the deck sum and before master volume/audio tap; transition
  scheduling, fades, and deck controls are unchanged.

## Consequences

- Hosts can wire one equalizer model to `DabMixPlayer` without managing
  separate `DabMixer` access or per-deck filters.
- Test doubles for `DabMixBus` carry two stored properties; no playback
  semantics change for existing callers.
