# 0011 — Silent active-entry preparation and resume

- **Status:** accepted
- **Date:** 2027-01-01

## Context

Host apps restore a paused queue at launch and want the current entry resolved,
quality-inspected, and buffered before the user presses Play. `DabMixPlayer`
previously only had `play` (starts audibly) and `replaceUpcoming` (preloads the
inactive deck for the next entry). Underlying `DabDeck` already supports
`prepare(_:from:)` (silent load to `.ready` at a position) and `start()` /
`start(atBusFrame:)`, but `DabMixDeck` did not expose the position-bearing
prepare or plain `start`, and the player ignored active-deck `.ready`.

## Decision

- Extend `DabMixDeck` with `prepare(_:from:)` and `start()`; production
  `DabMixerDeck` forwards them to `DabDeck`. Keep `prepare(_:)` as a
  protocol-extension convenience from time zero.
- Add `DabMixPlayer.prepare(_ entry: AudioEntry, from time: TimeInterval = 0)`.
  It resets the session like `play`, assigns deck 0 as active, configures gain
  envelopes/rate/filter to defaults, and silently prepares the entry from the
  clamped position. Loading follows the existing `.loading` state event.
- Handle active-deck `.ready` while preparing: expose `.paused(entryID:)`,
  set `currentEntry` and timing/seekability, emit `stateChanged(.paused)` then
  `.prepared(entryID:)`, and stop the tick loop (paused is quiescent).
  `currentEntryChanged` is still withheld until the deck becomes audible;
  seeking while ready is silent and supported by DabDeck.
- Extend `resume()` for prepared sessions: `.paused` keeps calling
  `deck.resume()`; `.ready`, `.loading`, and `.buffering` call `deck.start()`.
  `DabDeck.start()` starts a ready/paused deck immediately and queues start on
  a loading deck so a Play press during startup buffering plays on readiness.
  No new resolver call or buffer pass is made on resume.
- Failures before audible playback in the preparing phase set `.failed` and
  emit `.prepareFailed(entryID:error:)` instead of `.stateChanged(.failed)`;
  the host can retry with `prepare` or `play` without it looking like a
  playback failure or auto-skipping.
- Allow upcoming preload while the active deck is `.ready` (prepared or
  paused), matching the existing paused behavior.

## Consequences

- Easier: hosts can prebuffer the restored current entry and update quality
  metadata before playback; pressing Play is immediate from the prepared
  position, including when the press arrives during buffer fill.
- Limits: preparation owns deck 0 and clears any previous transition/upcoming
  staging like `play`; URL expiry and retry policy remain host concerns. The
  tick loop stays quiescent while prepared-ready paused except when timed work
  exists.

## Revisit if

- Hosts need multiple prepared candidates simultaneously (would require
  reserving the inactive deck and a separate API) or a distinct non-paused
  state for "prepared but not played".
