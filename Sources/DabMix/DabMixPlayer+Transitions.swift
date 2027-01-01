import DabPlayer
import Foundation

private struct ResolvedTransitionSchedule {
    let startFrame: Int64
    let fadeFrames: Int64
    let incomingPlaybackRate: Double?
}

private struct AppliedFilterSweep {
    let minimumCutoffHz: Double
    let openCutoffHz: Double
}

extension DabMixPlayer: DabMixDeckDelegate {
    func deck(_ deck: any DabMixDeck, didEmit event: DeckEvent) {
        guard let index = deckIndex(of: deck) else { return }
        if index == activeDeckIndex {
            handleActiveEvent(event, at: index)
        } else if let transition, index == transition.outgoingDeckIndex {
            handleOutgoingEvent(event, at: index)
        } else if let preload, index == preload.deckIndex {
            handlePreloadEvent(event, at: index)
        }
    }
}

extension DabMixPlayer {
    // MARK: - Active deck

    private func handleActiveEvent(_ event: DeckEvent, at index: Int) {
        switch event {
        case .stateChanged(let newState):
            handleActiveState(newState, at: index)
        case .currentEntryChanged:
            // DabMixer reports entry changes at load time; the logical current
            // entry is announced when the deck actually starts playing, or at
            // transition/handoff start.
            break
        case .progress(let progress):
            currentTime = progress.currentTime
            duration = progress.duration.isFinite && progress.duration > 0
                ? progress.duration
                : decks[index].duration
            bufferedTime = progress.bufferedTime
            isSeekable = decks[index].isSeekable
            emit(.progress(PlayerProgress(
                currentTime: progress.currentTime,
                duration: progress.duration,
                bufferedTime: progress.bufferedTime
            )))
        case .ended(let entryID):
            handleActiveEnded(entryID, at: index)
        case .failed:
            // The preceding stateChanged(.failed) already reported the failure.
            break
        case .metadata(let fields):
            emit(.metadata(fields))
        }
    }

    private func handleActiveState(_ newState: DeckState, at index: Int) {
        switch newState {
        case .idle:
            break
        case .ready(let entryID):
            guard preparingActiveEntry else { break }
            preparingActiveEntry = false
            let deck = decks[index]
            currentEntry = deck.currentEntry
            currentTime = deck.currentTime
            duration = deck.duration
            bufferedTime = deck.bufferedTime
            isSeekable = deck.isSeekable
            state = .paused(entryID: entryID)
            updateTickLoop()
            emit(.stateChanged(state))
            emit(.prepared(entryID: entryID))
        case .loading(let entryID):
            state = .loading(entryID: entryID)
            emit(.stateChanged(state))
            updateTickLoop()
        case .buffering(let entryID):
            state = .buffering(entryID: entryID)
            emit(.stateChanged(state))
            updateTickLoop()
        case .playing(let entryID):
            preparingActiveEntry = false
            if announcedEntryID != entryID {
                announcedEntryID = entryID
                currentEntry = decks[index].currentEntry
                emit(.currentEntryChanged(entryID: entryID))
            }
            state = .playing(entryID: entryID)
            emit(.stateChanged(state))
            startPreloadIfNeeded()
            updateTickLoop()
        case .paused(let entryID):
            state = .paused(entryID: entryID)
            emit(.stateChanged(state))
            updateTickLoop()
        case .stopped:
            state = .stopped
            emit(.stateChanged(state))
            updateTickLoop()
        case .ended:
            // The explicit `.ended` deck event follows and runs handoff/end.
            break
        case .failed(let entryID, let error):
            if preparingActiveEntry {
                preparingActiveEntry = false
                state = .failed(entryID: entryID, error: error)
                if transition != nil {
                    finishTransition(completed: false, startPreload: false)
                }
                cancelRateRecovery()
                if preload?.scheduledStartBusFrame != nil {
                    clearPreload()
                }
                updateTickLoop()
                emit(.prepareFailed(entryID: entryID, error: error))
                return
            }
            state = .failed(entryID: entryID, error: error)
            if transition != nil {
                finishTransition(completed: false, startPreload: false)
            }
            cancelRateRecovery()
            if preload?.scheduledStartBusFrame != nil {
                clearPreload()
            }
            updateTickLoop()
            emit(.stateChanged(state))
        }
    }

    private func handleActiveEnded(_ entryID: String, at index: Int) {
        if transition != nil {
            finishTransition(completed: false, startPreload: false)
        }
        cancelRateRecovery()

        if let next = pendingUpcoming {
            if handoffToPreloadedIfReady(from: index) {
                return
            }
            startUpcomingFresh(next, replacing: index)
            return
        }

        stagedAutoMixPlan = nil
        stagedBeatMatchPlan = nil
        stagedFilterSweepPlan = nil
        activeDeckIndex = nil
        decks[index].stop()
        currentEntry = nil
        announcedEntryID = nil
        currentTime = 0
        duration = 0
        bufferedTime = nil
        isSeekable = false
        state = .stopped
        updateTickLoop()
        emit(.queueEnded)
        emit(.stateChanged(.stopped))
        emit(.currentEntryChanged(entryID: nil))
    }

    /// Starts the prewarmed next entry at the current bus frame for short
    /// tracks, unknown durations, and other no-crossfade fallbacks.
    private func handoffToPreloadedIfReady(from oldIndex: Int) -> Bool {
        guard let preload,
              preload.phase == .ready,
              preload.deckIndex != oldIndex,
              let upcoming = pendingUpcoming,
              preload.entry.id == upcoming.id
        else {
            return false
        }

        let newIndex = preload.deckIndex
        let newDeck = decks[newIndex]
        let entry = preload.entry
        let alreadyScheduled = preload.scheduledStartBusFrame != nil
        self.preload = nil
        pendingUpcoming = nil
        stagedAutoMixPlan = nil
        stagedBeatMatchPlan = nil
        stagedFilterSweepPlan = nil
        activeDeckIndex = newIndex
        deferPreloadUntilTick = true
        newDeck.gain = 1
        newDeck.playbackRate = 1
        newDeck.clearFilterPoints()
        if !alreadyScheduled {
            newDeck.setGainEnvelope(nil)
        }
        currentEntry = entry
        announcedEntryID = entry.id
        currentTime = newDeck.currentTime
        duration = newDeck.duration
        bufferedTime = newDeck.bufferedTime
        isSeekable = newDeck.isSeekable
        emit(.currentEntryChanged(entryID: entry.id))
        if alreadyScheduled {
            state = .playing(entryID: entry.id)
            emit(.stateChanged(state))
        } else {
            newDeck.start(atBusFrame: bus.renderedFrames)
        }
        deferPreloadUntilTick = false
        updateTickLoop()
        return true
    }

    /// Last-resort fallback when the next entry was not prewarmed in time or
    /// its preload failed: start it on the free deck without a crossfade.
    private func startUpcomingFresh(_ entry: AudioEntry, replacing oldIndex: Int) {
        let freeIndex = decks.indices.first { $0 != oldIndex } ?? oldIndex
        if let preload {
            self.preload = nil
            decks[preload.deckIndex].unload()
            decks[preload.deckIndex].clearFilterPoints()
            decks[preload.deckIndex].setGainEnvelope(nil)
            decks[preload.deckIndex].gain = 1
        }

        pendingUpcoming = nil
        stagedAutoMixPlan = nil
        stagedBeatMatchPlan = nil
        stagedFilterSweepPlan = nil
        activeDeckIndex = freeIndex
        deferPreloadUntilTick = true
        let deck = decks[freeIndex]
        deck.gain = 1
        deck.setGainEnvelope(nil)
        deck.playbackRate = 1
        deck.clearFilterPoints()
        deck.play(entry, from: 0)
        deferPreloadUntilTick = false
        updateTickLoop()
    }

    // MARK: - Outgoing deck

    private func handleOutgoingEvent(_ event: DeckEvent, at index: Int) {
        switch event {
        case .ended:
            finishTransition(completed: true)
        case .stateChanged(.failed), .stateChanged(.stopped):
            finishTransition(completed: false)
        default:
            break
        }
    }

    // MARK: - Preload deck

    private func handlePreloadEvent(_ event: DeckEvent, at index: Int) {
        guard let current = preload, current.deckIndex == index else { return }
        switch event {
        case .stateChanged(.ready):
            if current.phase == .loading {
                preload?.phase = .ready
            }
        case .stateChanged(.failed(let entryID, let error)):
            reportPreloadFailure(
                entryID: entryID ?? current.entry.id,
                error: error
            )
        case .failed(let entryID, let error):
            reportPreloadFailure(
                entryID: entryID ?? current.entry.id,
                error: error
            )
        case .stateChanged(.ended), .ended:
            preload?.phase = .failed
            preload?.scheduledStartBusFrame = nil
        default:
            break
        }
    }

    private func reportPreloadFailure(entryID: String, error: PlayerError) {
        guard var current = preload else { return }
        let shouldEmit = !current.failureReported
        current.phase = .failed
        current.scheduledStartBusFrame = nil
        current.failureReported = true
        preload = current
        if shouldEmit {
            emit(.preloadFailed(entryID: entryID, error: error))
        }
    }

    // MARK: - Scheduling

    func startPreloadIfNeeded() {
        guard !deferPreloadUntilTick else { return }
        guard let entry = pendingUpcoming else {
            if preload != nil { clearPreload() }
            return
        }
        if let preload {
            if preload.entry.id == entry.id { return }
            clearPreload()
        }
        guard transition == nil, let activeIndex = activeDeckIndex else { return }

        switch decks[activeIndex].state {
        case .playing, .buffering, .paused, .ready:
            break
        default:
            return
        }

        let freeIndex = decks.indices.first { $0 != activeIndex }
        guard let freeIndex else { return }
        let deck = decks[freeIndex]
        preload = PreloadState(
            deckIndex: freeIndex,
            entry: entry,
            phase: .loading,
            scheduledStartBusFrame: nil,
            failureReported: false
        )
        deck.gain = 1
        deck.setGainEnvelope(nil)
        deck.playbackRate = 1
        deck.clearFilterPoints()
        deck.prepare(entry)
    }

    func clearPreload() {
        guard let preload else { return }
        self.preload = nil
        let index = preload.deckIndex
        guard index != activeDeckIndex,
              index != transition?.outgoingDeckIndex
        else {
            return
        }
        let deck = decks[index]
        deck.unload()
        deck.clearFilterPoints()
        deck.setGainEnvelope(nil)
        deck.gain = 1
        deck.playbackRate = 1
    }

    /// Advances crossfade scheduling and completion. The fade itself is
    /// evaluated per output frame by DabPlayer's gain envelopes; the timer only
    /// schedules envelopes ahead of the fade boundary and notices completion.
    func tick() {
        startPreloadIfNeeded()
        finishRateRecoveryIfNeeded()
        if let transition {
            if bus.renderedFrames >= transition.endBusFrame {
                finishTransition(completed: true)
            }
        } else {
            checkCrossfadeStart()
            checkGaplessHandoffStart()
        }
        updateTickLoop()
    }

    /// Schedules a frame-exact fallback start for tracks that cannot crossfade
    /// (short tracks and other tracks the crossfade rule excludes) but have a
    /// known finite duration. Without this, the next deck would start only
    /// after the main-actor `.ended` event, leaving a render-latency gap.
    private func checkGaplessHandoffStart() {
        guard rateRecovery == nil,
              transition == nil,
              let activeIndex = activeDeckIndex,
              let preload,
              preload.phase == .ready,
              preload.scheduledStartBusFrame == nil,
              let upcoming = pendingUpcoming,
              preload.entry.id == upcoming.id,
              preload.deckIndex != activeIndex,
              case .playing = decks[activeIndex].state
        else {
            return
        }

        let active = decks[activeIndex]
        let activeDuration = active.duration
        let requestedSeconds = TimeInterval(crossfadeSecondsStorage)
        guard activeDuration.isFinite, activeDuration > 0 else { return }

        let sampleRate = bus.sampleRate
        let durationFrames = Int64((activeDuration * sampleRate).rounded())
        let currentFrame = active.renderedFrame
        let incoming = decks[preload.deckIndex]
        if applicableBeatMatchSchedule(
            activeDurationFrames: durationFrames,
            sampleRate: sampleRate,
            currentFrame: currentFrame,
            incoming: incoming
        ) != nil || applicableAutoMixSchedule(
            activeDurationFrames: durationFrames,
            sampleRate: sampleRate,
            currentFrame: currentFrame
        ) != nil {
            return
        }
        guard !active.isSeekable || activeDuration <= requestedSeconds else { return }

        let remainingFrames = durationFrames - currentFrame
        guard remainingFrames > 0 else { return }

        let startBusFrame = bus.renderedFrames + remainingFrames
        incoming.gain = 1
        incoming.playbackRate = 1
        incoming.clearFilterPoints()
        incoming.setGainEnvelope(DeckGainEnvelope(points: [
            DeckGainPoint(frame: 0, gain: 1)
        ]))
        self.preload?.scheduledStartBusFrame = startBusFrame
        incoming.start(atBusFrame: startBusFrame)
    }

    private func timelineSchedule(
        startTime: TimeInterval,
        duration: TimeInterval,
        activeDurationFrames: Int64,
        sampleRate: Double,
        currentFrame: Int64
    ) -> (startFrame: Int64, fadeFrames: Int64)? {
        guard startTime.isFinite,
              duration.isFinite,
              startTime >= 0,
              duration >= 1,
              duration <= 12 else {
            return nil
        }
        let expectedStart = Int64((startTime * sampleRate).rounded())
        let expectedFade = Int64((duration * sampleRate).rounded())
        let expectedEnd = Int64(((startTime + duration) * sampleRate).rounded())
        guard expectedStart >= currentFrame,
              expectedStart >= 0,
              expectedFade > 0,
              abs(expectedEnd - activeDurationFrames) <= 1 else {
            return nil
        }
        let fadeFrames = activeDurationFrames - expectedStart
        guard fadeFrames > 0,
              abs(fadeFrames - expectedFade) <= 1,
              Double(fadeFrames) >= sampleRate,
              Double(fadeFrames) <= 12 * sampleRate else {
            return nil
        }
        return (expectedStart, fadeFrames)
    }

    /// Validates a staged beat-aligned AutoMix plan against the active deck's
    /// actual frame timeline. Returns nil when the plan is absent, stale,
    /// fallback-only, malformed, mismatched to the active duration, or its
    /// start frame has already passed; callers then use configured fallback.
    private func applicableAutoMixSchedule(
        activeDurationFrames: Int64,
        sampleRate: Double,
        currentFrame: Int64
    ) -> (startFrame: Int64, fadeFrames: Int64)? {
        guard let plan = stagedAutoMixPlan,
              plan.strategy == .beatAlignedCrossfade,
              plan.outgoingAlgorithmVersion == TrackAnalysisAlgorithm.version,
              plan.incomingAlgorithmVersion == TrackAnalysisAlgorithm.version,
              let startTime = plan.startTime,
              let duration = plan.duration else {
            return nil
        }
        return timelineSchedule(
            startTime: startTime,
            duration: duration,
            activeDurationFrames: activeDurationFrames,
            sampleRate: sampleRate,
            currentFrame: currentFrame
        )
    }

    /// Validates a staged beat-matched plan and its incoming duration/rate
    /// bounds. Returns nil when the layered AutoMix fallback should be used.
    private func applicableBeatMatchSchedule(
        activeDurationFrames: Int64,
        sampleRate: Double,
        currentFrame: Int64,
        incoming: any DabMixDeck
    ) -> (startFrame: Int64, fadeFrames: Int64, incomingPlaybackRate: Double)? {
        guard let plan = stagedBeatMatchPlan,
              plan.strategy == .beatMatchedCrossfade,
              plan.fallbackPlan.strategy == .beatAlignedCrossfade,
              plan.fallbackPlan.outgoingAlgorithmVersion == TrackAnalysisAlgorithm.version,
              plan.fallbackPlan.incomingAlgorithmVersion == TrackAnalysisAlgorithm.version,
              let outgoingRate = plan.outgoingPlaybackRate,
              outgoingRate == 1.0,
              let incomingRate = plan.incomingPlaybackRate,
              incomingRate.isFinite,
              incomingRate >= Double(DeckPlaybackRateRange.minimum),
              incomingRate <= Double(DeckPlaybackRateRange.maximum),
              let startTime = plan.startTime,
              let duration = plan.duration else {
            return nil
        }
        guard let schedule = timelineSchedule(
            startTime: startTime,
            duration: duration,
            activeDurationFrames: activeDurationFrames,
            sampleRate: sampleRate,
            currentFrame: currentFrame
        ) else {
            return nil
        }
        guard incoming.duration.isFinite, incoming.duration > 0 else {
            return nil
        }
        let incomingFrames = incoming.duration * sampleRate
        let requiredMediaFrames = incomingRate * Double(schedule.fadeFrames)
        guard requiredMediaFrames <= incomingFrames + 1 else {
            return nil
        }
        return (schedule.startFrame, schedule.fadeFrames, incomingRate)
    }

    private func checkCrossfadeStart() {
        guard transition == nil,
              let activeIndex = activeDeckIndex,
              let preload,
              preload.phase == .ready,
              preload.scheduledStartBusFrame == nil,
              let upcoming = pendingUpcoming,
              preload.entry.id == upcoming.id
        else {
            return
        }

        let active = decks[activeIndex]
        guard case .playing = active.state else { return }
        let sampleRate = bus.sampleRate
        let requestedSeconds = TimeInterval(crossfadeSecondsStorage)
        let activeDuration = active.duration
        guard active.isSeekable,
              activeDuration.isFinite,
              activeDuration > 0
        else {
            return
        }

        let durationFrames = Int64((activeDuration * sampleRate).rounded())
        let currentFrame = active.renderedFrame
        let leadFrames = Int64((Self.crossfadeScheduleLeadSeconds * sampleRate).rounded(.up))
        let incoming = decks[preload.deckIndex]
        let desiredStart: Int64
        let requestedFrames: Int64
        var incomingPlaybackRate: Double?
        var isSmartSchedule = false
        var plannedRecoveryDuration: TimeInterval?
        if let beatSchedule = applicableBeatMatchSchedule(
            activeDurationFrames: durationFrames,
            sampleRate: sampleRate,
            currentFrame: currentFrame,
            incoming: incoming
        ) {
            desiredStart = beatSchedule.startFrame
            requestedFrames = beatSchedule.fadeFrames
            incomingPlaybackRate = beatSchedule.incomingPlaybackRate
            isSmartSchedule = true
            plannedRecoveryDuration = stagedBeatMatchPlan?.rateRecoveryDuration
        } else if let planSchedule = applicableAutoMixSchedule(
            activeDurationFrames: durationFrames,
            sampleRate: sampleRate,
            currentFrame: currentFrame
        ) {
            desiredStart = planSchedule.startFrame
            requestedFrames = planSchedule.fadeFrames
            isSmartSchedule = true
        } else {
            guard activeDuration > requestedSeconds else { return }
            requestedFrames = Int64((requestedSeconds * sampleRate).rounded())
            desiredStart = durationFrames - requestedFrames
        }
        guard desiredStart >= 0 else { return }
        guard currentFrame + leadFrames >= desiredStart else { return }

        let outStart = max(desiredStart, currentFrame)
        let remainingOut = durationFrames - outStart
        guard remainingOut > 0 else { return }

        var fadeFrames = min(requestedFrames, remainingOut)
        if incoming.duration.isFinite, incoming.duration > 0 {
            let incomingFrames = Int64((incoming.duration * sampleRate).rounded())
            if incomingFrames > 0 {
                fadeFrames = min(fadeFrames, incomingFrames)
            }
        }
        guard fadeFrames > 0 else { return }

        let busDelta = max(0, outStart - currentFrame)
        let startBusFrame = bus.renderedFrames + busDelta
        cancelRateRecovery()
        startTransition(
            fromIndex: activeIndex,
            to: preload,
            outStartFrame: outStart,
            startBusFrame: startBusFrame,
            fadeFrames: fadeFrames,
            incomingPlaybackRate: incomingPlaybackRate,
            isSmartSchedule: isSmartSchedule,
            rateRecoveryDuration: plannedRecoveryDuration
        )
    }

    private func applicableFilterSweep(
        outStartFrame: Int64,
        fadeFrames: Int64,
        sampleRate: Double,
        isSmartSchedule: Bool
    ) -> AppliedFilterSweep? {
        guard isSmartSchedule,
              let plan = stagedFilterSweepPlan,
              plan.strategy == .lowPassSweep,
              plan.fallbackReason == nil,
              plan.outgoingAlgorithmVersion == TrackAnalysisAlgorithm.version,
              plan.incomingAlgorithmVersion == TrackAnalysisAlgorithm.version,
              let startTime = plan.startTime,
              let duration = plan.duration,
              let minimumCutoff = plan.minimumCutoffHz,
              startTime.isFinite,
              duration.isFinite,
              minimumCutoff.isFinite,
              startTime >= 0,
              duration >= 1,
              duration <= 12,
              minimumCutoff >= 20 else {
            return nil
        }
        let openCutoff = min(20_000.0, sampleRate * 0.45)
        guard minimumCutoff < openCutoff else { return nil }
        let expectedStart = Int64((startTime * sampleRate).rounded())
        let expectedFade = Int64((duration * sampleRate).rounded())
        guard abs(expectedStart - outStartFrame) <= 1,
              abs(expectedFade - fadeFrames) <= 1 else {
            return nil
        }
        return AppliedFilterSweep(
            minimumCutoffHz: minimumCutoff,
            openCutoffHz: openCutoff
        )
    }

    private func startTransition(
        fromIndex: Int,
        to preload: PreloadState,
        outStartFrame: Int64,
        startBusFrame: Int64,
        fadeFrames: Int64,
        incomingPlaybackRate: Double?,
        isSmartSchedule: Bool,
        rateRecoveryDuration: TimeInterval?
    ) {
        let toIndex = preload.deckIndex
        guard decks.indices.contains(fromIndex),
              decks.indices.contains(toIndex),
              fromIndex != toIndex
        else {
            return
        }

        let fromDeck = decks[fromIndex]
        let toDeck = decks[toIndex]
        guard let fromEntry = currentEntry ?? fromDeck.currentEntry else { return }
        let toEntry = preload.entry
        let sampleRate = bus.sampleRate
        let fadeDuration = TimeInterval(fadeFrames) / sampleRate
        let outgoingEnvelope = CrossfadeEnvelope.outgoing(
            startFrame: outStartFrame,
            fadeFrames: fadeFrames
        )
        // Gain envelopes are evaluated in each deck's media timeline; the
        // incoming deck consumes `incomingPlaybackRate` media frames per output
        // frame, so its envelope must span the matching media-frame count.
        let envelopeRate = incomingPlaybackRate ?? 1.0
        let incomingEnvelopeFrames = max(1, Int64((Double(fadeFrames) * envelopeRate).rounded()))
        let incomingEnvelope = CrossfadeEnvelope.incoming(
            fadeFrames: incomingEnvelopeFrames
        )

        fromDeck.gain = 1
        toDeck.gain = 1
        let endBusFrame = startBusFrame + fadeFrames
        var appliedRateRecoveryDuration: TimeInterval?
        var rateRecoveryEndBusFrame: Int64?
        if let requestedRecovery = rateRecoveryDuration,
           let incomingRate = incomingPlaybackRate,
           incomingRate.isFinite,
           incomingRate != 1.0,
           requestedRecovery.isFinite,
           requestedRecovery > 0,
           toDeck.duration.isFinite,
           toDeck.duration > 0 {
            let recoveryFrames = Int64((requestedRecovery * sampleRate).rounded())
            let incomingFrames = toDeck.duration * sampleRate
            let requiredMediaFrames = incomingRate * Double(fadeFrames)
                + Double(recoveryFrames) * (incomingRate + 1) / 2
            if recoveryFrames >= 1,
               requiredMediaFrames <= incomingFrames + 1 {
                appliedRateRecoveryDuration = requestedRecovery
                rateRecoveryEndBusFrame = endBusFrame + recoveryFrames
            }
        }
        if let incomingPlaybackRate {
            toDeck.playbackRate = Float(incomingPlaybackRate)
            if let recoveryEnd = rateRecoveryEndBusFrame {
                toDeck.setPlaybackRateRamp(DeckPlaybackRateRamp(
                    startBusFrame: endBusFrame,
                    endBusFrame: recoveryEnd,
                    startRate: Float(incomingPlaybackRate),
                    endRate: 1.0
                ))
            } else {
                toDeck.setPlaybackRate(1.0, atBusFrame: endBusFrame)
            }
        } else {
            toDeck.playbackRate = 1
        }
        fromDeck.setGainEnvelope(outgoingEnvelope)
        toDeck.setGainEnvelope(incomingEnvelope)

        let appliedFilter = applicableFilterSweep(
            outStartFrame: outStartFrame,
            fadeFrames: fadeFrames,
            sampleRate: sampleRate,
            isSmartSchedule: isSmartSchedule
        )
        if let appliedFilter {
            let openCutoff = Float(appliedFilter.openCutoffHz)
            let minimumCutoff = Float(appliedFilter.minimumCutoffHz)
            fromDeck.setFilterPoints([
                DeckFilterPoint(busFrame: startBusFrame, cutoffHz: openCutoff),
                DeckFilterPoint(busFrame: endBusFrame, cutoffHz: minimumCutoff)
            ])
            var incomingPoints = [
                DeckFilterPoint(busFrame: startBusFrame, cutoffHz: minimumCutoff)
            ]
            let openFrame = endBusFrame - 1
            if openFrame > startBusFrame {
                incomingPoints.append(
                    DeckFilterPoint(busFrame: openFrame, cutoffHz: openCutoff)
                )
            }
            incomingPoints.append(
                DeckFilterPoint(
                    busFrame: endBusFrame,
                    isBypassed: true,
                    cutoffHz: openCutoff
                )
            )
            toDeck.setFilterPoints(incomingPoints)
        } else {
            fromDeck.clearFilterPoints()
            toDeck.clearFilterPoints()
        }

        self.preload = nil
        pendingUpcoming = nil
        stagedAutoMixPlan = nil
        stagedBeatMatchPlan = nil
        stagedFilterSweepPlan = nil
        activeDeckIndex = toIndex
        transition = ActiveTransition(
            fromEntryID: fromEntry.id,
            toEntryID: toEntry.id,
            outgoingDeckIndex: fromIndex,
            incomingDeckIndex: toIndex,
            startBusFrame: startBusFrame,
            fadeFrames: fadeFrames,
            endBusFrame: endBusFrame,
            fadeDuration: fadeDuration,
            incomingPlaybackRate: incomingPlaybackRate,
            filterSweepMinimumCutoffHz: appliedFilter?.minimumCutoffHz,
            rateRecoveryDuration: appliedRateRecoveryDuration,
            rateRecoveryEndBusFrame: rateRecoveryEndBusFrame
        )
        currentEntry = toEntry
        announcedEntryID = toEntry.id
        currentTime = toDeck.currentTime
        duration = toDeck.duration
        bufferedTime = toDeck.bufferedTime
        isSeekable = toDeck.isSeekable
        transitionDiagnostics = DabMixTransitionDiagnostics(
            fromEntryID: fromEntry.id,
            toEntryID: toEntry.id,
            incomingPlaybackRate: incomingPlaybackRate,
            startBusFrame: startBusFrame,
            endBusFrame: endBusFrame,
            rateRestoreBusFrame: incomingPlaybackRate == nil ? nil : endBusFrame,
            isActive: true,
            completed: nil,
            restoredToUnity: false,
            filterSweepApplied: appliedFilter != nil,
            filterSweepMinimumCutoffHz: appliedFilter?.minimumCutoffHz,
            rateRecoveryDuration: appliedRateRecoveryDuration,
            rateRecoveryEndBusFrame: rateRecoveryEndBusFrame
        )

        emit(.transitionBegan(
            fromEntryID: fromEntry.id,
            toEntryID: toEntry.id,
            duration: fadeDuration
        ))
        emit(.currentEntryChanged(entryID: toEntry.id))
        toDeck.start(atBusFrame: startBusFrame)
    }

    func finishTransition(completed: Bool, startPreload: Bool = true) {
        guard let transition else { return }
        self.transition = nil
        let outgoingIndex = transition.outgoingDeckIndex
        var pendingRecovery: RateRecoveryState?
        var restoredToUnity = true
        if let activeIndex = activeDeckIndex {
            let active = decks[activeIndex]
            active.setGainEnvelope(nil)
            active.gain = 1
            active.clearFilterPoints()
            if completed,
               let recoveryDuration = transition.rateRecoveryDuration,
               let recoveryEnd = transition.rateRecoveryEndBusFrame,
               recoveryEnd > transition.endBusFrame {
                if bus.renderedFrames >= recoveryEnd {
                    active.playbackRate = 1
                } else {
                    pendingRecovery = RateRecoveryState(
                        deckIndex: activeIndex,
                        endBusFrame: recoveryEnd,
                        duration: recoveryDuration
                    )
                    restoredToUnity = false
                }
            } else {
                active.playbackRate = 1
            }
        }
        if outgoingIndex != activeDeckIndex {
            let outgoing = decks[outgoingIndex]
            outgoing.stop()
            outgoing.setGainEnvelope(nil)
            outgoing.gain = 1
            outgoing.playbackRate = 1
            outgoing.clearFilterPoints()
        }
        rateRecovery = pendingRecovery
        transitionDiagnostics = DabMixTransitionDiagnostics(
            fromEntryID: transition.fromEntryID,
            toEntryID: transition.toEntryID,
            incomingPlaybackRate: transition.incomingPlaybackRate,
            startBusFrame: transition.startBusFrame,
            endBusFrame: transition.endBusFrame,
            rateRestoreBusFrame: transition.incomingPlaybackRate == nil
                ? nil
                : transition.endBusFrame,
            isActive: false,
            completed: completed,
            restoredToUnity: restoredToUnity,
            filterSweepApplied: transition.filterSweepMinimumCutoffHz != nil,
            filterSweepMinimumCutoffHz: transition.filterSweepMinimumCutoffHz,
            rateRecoveryDuration: transition.rateRecoveryDuration,
            rateRecoveryEndBusFrame: transition.rateRecoveryEndBusFrame
        )
        emit(.transitionEnded(
            fromEntryID: transition.fromEntryID,
            toEntryID: transition.toEntryID,
            completed: completed
        ))
        if startPreload {
            startPreloadIfNeeded()
        }
        updateTickLoop()
    }

    func finishRateRecoveryIfNeeded() {
        guard let recovery = rateRecovery,
              bus.renderedFrames >= recovery.endBusFrame else {
            return
        }
        rateRecovery = nil
        if decks.indices.contains(recovery.deckIndex) {
            decks[recovery.deckIndex].playbackRate = 1
        }
        if let diagnostics = transitionDiagnostics,
           !diagnostics.isActive,
           !diagnostics.restoredToUnity {
            transitionDiagnostics = diagnostics.updating(restoredToUnity: true)
        }
        updateTickLoop()
    }

    func cancelRateRecovery() {
        guard let recovery = rateRecovery else { return }
        rateRecovery = nil
        if decks.indices.contains(recovery.deckIndex) {
            decks[recovery.deckIndex].playbackRate = 1
        }
        if let diagnostics = transitionDiagnostics,
           !diagnostics.isActive,
           !diagnostics.restoredToUnity {
            transitionDiagnostics = diagnostics.updating(restoredToUnity: true)
        }
        updateTickLoop()
    }

    // MARK: - Timer

    /// Whether the live 20 ms tick task currently exists. Internal seam for
    /// tests; always `false` with `manualTicking`.
    var isTickLoopRunning: Bool {
        tickTask != nil
    }

    /// The tick loop is only needed while playback is non-quiescent or a timed
    /// transition/rate-recovery is in flight. A steady paused player with no
    /// pending timed work has no repeating main-actor wakeups.
    private var needsTickLoop: Bool {
        if transition != nil || rateRecovery != nil {
            return true
        }
        switch state {
        case .playing, .buffering, .loading:
            return true
        case .idle, .paused, .stopped, .failed:
            return false
        }
    }

    /// Single source of truth for starting/cancelling the live tick task.
    func updateTickLoop() {
        guard !manualTicking else { return }
        if needsTickLoop {
            startTickLoop()
        } else {
            stopTickLoop()
        }
    }

    func startTickLoop() {
        guard !manualTicking, tickTask == nil else { return }
        tickTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 20_000_000)
                guard let self, !Task.isCancelled else { return }
                self.tick()
            }
        }
    }

    func stopTickLoop() {
        tickTask?.cancel()
        tickTask = nil
    }
}
