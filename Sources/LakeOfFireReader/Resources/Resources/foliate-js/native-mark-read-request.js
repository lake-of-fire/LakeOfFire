import { carryReaderArticleProducerOwner } from './reader-producer-evidence.js'
import { bookScopeKey } from './book-reading-state.js'

/** Withdraw cached display authority without posting a query. Native later
 * authorizes the exact observation's read-only sample after its writer joins.
 * A prior recovery can retire sibling receipts under the same chapter. */
export const refreshNativeMarkReadBookStateForRecovery = (runtime, originalScope, isCurrent = () => true, observation = null) => {
    if (!runtime || !isCurrent()) return false
    const state = runtime.state
    const context = state.context
    const location = state.location
    if (context && bookScopeKey(context.scope) !== bookScopeKey(originalScope)) return false
    if (!location || location.isEndPage || state !== runtime.state || !isCurrent()) return false
    return state.beginHistoryReadingStatusRecovery(observation, originalScope, isCurrent)
}

export const captureVisibleMarkReadNavigation = document => {
    try {
        const frame = document?.defaultView;
        const capture = frame?.manabiCaptureAutomaticScrollNavigation;
        if (typeof capture !== 'function') return null;
        const isCurrent = Reflect.apply(capture, frame, []);
        return typeof isCurrent === 'function' ? isCurrent : null;
    } catch (_) { return null; }
};

// A page command's reply projects only its requested subjects. Obtain the full
// native chapter state instead of treating submitted subjects as read state.
export const refreshCommittedVisibleMarkReadState = ({ outcome, state, isOwnerCurrent }) => {
    const current = () => typeof isOwnerCurrent === 'function' && isOwnerCurrent() === true;
    if (outcome?.success !== true || outcome.stale
        || outcome.presentationAllowed === false || !current()) return false;
    const sequence = outcome.nativeResult?.stateSnapshotSequence
    if (!Number.isSafeInteger(sequence) || sequence <= 0) return false
    if (state?.noteManualReadSnapshot?.(sequence) !== true) {
        if (!current() || state?.ready !== true) return false
        const presentedSequence = state.state?.revision
        // An independently delivered full chapter snapshot may beat this
        // command's reply. Reuse it without lowering native ordering or
        // replacing a newer pending read. Rechecking its own sequence rejects
        // a cached full snapshot overtaken by a still-newer partial reply.
        // The caller separately requires rendered publication and every subject.
        return Number.isSafeInteger(presentedSequence) && presentedSequence > sequence
            && current() && state.noteManualReadSnapshot(presentedSequence) === true
            && current()
    }
    if (!current() || state.refresh?.() !== true) return false
    return current()
};

// Page feedback belongs to the submitted page tap. A later chapter
// command can own the diagnostics while this receipt is still in flight.
export class PageActionReceipt {
    #minimumSnapshotSequence = null
    constructor(id, generation, owner) {
        this.id = id
        this.generation = generation
        this.owner = owner
    }
    accept(generation, outcome) {
        if (this.generation !== generation || outcome?.success !== true
            || outcome.stale || outcome.presentationAllowed === false) return false
        this.#minimumSnapshotSequence = outcome.nativeResult?.stateSnapshotSequence
        return true
    }
    settledID(state, successfulPublicationSequence) {
        // A chapter refresh may still be needed after a turn, but only the
        // page that received the tap can acknowledge its visual feedback.
        if (state?.locationRevision !== this.owner.locationRevision) return null
        return pageCommandHasFullPublication({ state, successfulPublicationSequence,
            minimumSnapshotSequence: this.#minimumSnapshotSequence }) ? this.id : null
    }
}

// Settling the tap needs a full publication, even when another write has
// already superseded it. Advancing additionally requires the submitted IDs.
export const pageCommandHasFullPublication = ({ state, minimumSnapshotSequence, successfulPublicationSequence }) => {
    if (state?.ready !== true || !Number.isSafeInteger(minimumSnapshotSequence)
        || minimumSnapshotSequence <= 0
        || !Number.isSafeInteger(successfulPublicationSequence)
        || successfulPublicationSequence < minimumSnapshotSequence) return false;
    const projection = state.state;
    if (!Number.isSafeInteger(projection?.revision)
        || projection.revision !== successfulPublicationSequence
        || !Array.isArray(projection.readSegmentIdentifiers)) return false;
    // A later partial Mark/Unmark receipt can advance the native watermark
    // without replacing the full chapter projection. Do not navigate on that
    // overtaken cache; noting its own revision cannot lower the watermark.
    return state.noteManualReadSnapshot?.(projection.revision) === true
};

export const committedVisibleMarkReadStateIsPresented = options => {
    const { state, stableSegmentIDs } = options
    if (!Array.isArray(stableSegmentIDs) || stableSegmentIDs.length === 0
        || !pageCommandHasFullPublication(options)) return false
    const readIDs = new Set(state.state.readSegmentIdentifiers);
    return stableSegmentIDs.every(id => typeof id === 'string' && id.length > 0
        && readIDs.has(id));
};

const defaultRequestID = () => {
    if (typeof globalThis.crypto?.randomUUID === 'function') {
        return globalThis.crypto.randomUUID()
    }
    return `mark-${Date.now()}-${Math.random().toString(36).slice(2)}`
}
const readerClosedError = requestID => Object.assign(new Error('Reader closed before the reading change was acknowledged.'), {
    code: 'readerClosed', outcomeUnknown: true, requestID,
})

const unavailableHistoryOutcomeKeys = new Set([
    'requestID', 'manualReadPendingProtocol', 'manualReadPendingObservationToken',
    'manualReadPendingState', 'manualReadPendingHistoryRecovery',
    'manualReadPendingOutcomeOnly', 'manualReadPendingPresentationAllowed', 'errorCode',
])
const isUnavailableHistoryOutcome = result => result.manualReadPendingState === 'unavailable'
    && result.manualReadPendingHistoryRecovery === true
    && result.manualReadPendingOutcomeOnly === true
    && result.manualReadPendingPresentationAllowed === false
    && result.errorCode === 'outcomeUnavailable'
    && Object.keys(result).every(key => unavailableHistoryOutcomeKeys.has(key))

// Transport failures may be arbitrary page-realm values. Diagnostics must not
// interrupt command settlement or the observation of an already-sent command.
const nativeMarkReadTransportError = (error, fallback) => {
    try { return String(error?.message || error || fallback) }
    catch (_) { return fallback }
}

/**
 * Projects renderer-owned semantic facts onto the lightweight native command
 * boundary. Native reconstructs and validates those facts from its current
 * sidecar; the WebView sends only durable subject identifiers.
 */
export const nativeMarkReadCommandMessage = (payload, documentIdentity = {}) => {
    const { producerOwner = null, ...identity } = documentIdentity ?? {}
    const message = {
        stableIdentityVersion: payload?.stableIdentityVersion,
        nativeSidecarContentFingerprint:
            payload?.nativeSidecarContentFingerprint ?? null,
        stableSegmentIDs: Array.isArray(payload?.segments)
            ? payload.segments.map(segment => segment?.stableSegmentID)
            : [],
        sentenceIdentifiers: Array.isArray(payload?.sentenceIdentifiers)
            ? payload.sentenceIdentifiers
            : [],
        ...(payload?.desiredState != null
            ? { desiredState: payload.desiredState }
            : {}),
        ...(payload?.expectedManualSupportRevision != null
            ? { expectedManualSupportRevision: payload.expectedManualSupportRevision }
            : {}),
        ...identity,
        // Native pending admission and every later observation must name the
        // same document as the original producer ticket. Do not sample a new
        // renderer timestamp after capturing that ticket.
        ...(producerOwner && producerOwner.required !== false
            ? { documentStartedAtMs: producerOwner.documentStartedAtMs }
            : {}),
    }
    return producerOwner
        ? carryReaderArticleProducerOwner(message, producerOwner)
        : message
}

// Status, recovery and teardown retain the same immutable command capability.
// Keep their envelope in one place so no caller recaptures a later document or
// changes its token while selecting a different control operation.
const nativeMarkReadControlMessage = (pending, operation, historyRecovery = false) => ({
    requestID: pending.requestID,
    manualReadPendingProtocol: 1,
    manualReadPendingObservationToken: pending.message.manualReadPendingObservationToken,
    manualReadPendingOperation: operation,
    ...(historyRecovery ? { manualReadPendingHistoryRecovery: true } : {}),
    manualReadPendingKind: 'section',
    topWindowURL: pending.message.topWindowURL,
    documentStartedAtMs: pending.message.documentStartedAtMs,
})

/** Own the intent until native reports its outcome; timers observe, never replay. */
export const createNativeMarkReadRequestCoordinator = ({
    postMessage,
    postControlMessage,
    isOwnerCurrent = () => true,
    canRetainSubmittedReceipt = () => false,
    makeRequestID = defaultRequestID,
    timeoutMilliseconds = 15_000,
    scheduleTimeout = globalThis.setTimeout,
    cancelTimeout = globalThis.clearTimeout,
    onPending = () => {},
    onRecovery = () => {},
    onRecoveryQuery = () => Promise.resolve(false),
    onRecoveryIsCurrent = () => true,
    lifecycleTarget = globalThis,
} = {}) => {
    if (typeof postMessage !== 'function') throw new TypeError('postMessage must be a function')
    if (typeof postControlMessage !== 'function') throw new TypeError('postControlMessage must be a function')
    const pendingByRequestID = new Map()
    const recoveryByRequestID = new Map()
    let completedRecovery = null
    let recoveryQueryTail = Promise.resolve(), activeRecoveryQuery = null
    // A document-local namespace and increasing sequence keep request IDs
    // distinct without retaining every completed request for its lifetime.
    let requestNamespace
    for (let attempts = 0; attempts < 32; attempts += 1) {
        const candidate = makeRequestID()
        if (typeof candidate === 'string' && candidate
            && new TextEncoder().encode(candidate).length <= 480) {
            requestNamespace = candidate
            break
        }
    }
    if (!requestNamespace) throw new Error('Could not allocate a native request namespace')
    let requestSequence = 0
    let closed = false
    let observing = true
    let lifecycleObservation = null
    const removeLifecycleListeners = observation => {
        for (const [name, callback] of Object.entries(observation)) {
            try { lifecycleTarget.removeEventListener?.(name, callback) } catch (_) {}
        }
    }
    const attachLifecycle = () => {
        if (closed || lifecycleObservation || typeof lifecycleTarget?.addEventListener !== 'function') return
        const observation = {
            pagehide: () => { if (lifecycleObservation === observation) pause() },
            pageshow: () => { if (lifecycleObservation === observation) resume() },
        }
        lifecycleObservation = observation
        for (const [name, callback] of Object.entries(observation)) {
            try { lifecycleTarget.addEventListener(name, callback) }
            catch (_) {
                if (lifecycleObservation === observation) lifecycleObservation = null
                removeLifecycleListeners(observation)
                return
            }
            // Registration can close the Reader or settle its last request
            // before installing the callback. Cleanup belongs to this exact
            // observation and cannot remove a reentrant successor's listeners.
            if (closed || lifecycleObservation !== observation) {
                removeLifecycleListeners(observation)
                return
            }
        }
    }
    const detachLifecycle = () => {
        if (!lifecycleObservation || !observing || pendingByRequestID.size !== 0
            || [...recoveryByRequestID.values()].some(recovery => recovery.completion === null)) return
        const observation = lifecycleObservation
        lifecycleObservation = null
        removeLifecycleListeners(observation)
    }
    const present = (pending, callback) => {
        try { return callback() }
        catch (error) {
            try { pending.lastPresentationError = String(error) }
            catch (_) { pending.lastPresentationError = 'Unprintable error' }
        }
    }
    const ownerCurrent = pending => present(pending, () => isOwnerCurrent(pending.owner)) === true
    const receiptOwnerCurrent = pending => ownerCurrent(pending)
        || (pending.submitted && present(pending, () => canRetainSubmittedReceipt(pending.owner)) === true)
    const retainObservationOwnership = pending => {
        if (pendingByRequestID.get(pending.requestID) !== pending) return false
        const current = pending.recoveryOnly || receiptOwnerCurrent(pending)
        // Checking the renderer can synchronously join or retire this request.
        if (pendingByRequestID.get(pending.requestID) !== pending) return false
        if (!current) pending.recoveryOnly = true
        return true
    }
    const intentKey = message => {
        const { requestID, manualReadPendingProtocol,
            manualReadPendingObservationToken, ...intent } = message
        const canonical = value => Array.isArray(value) ? value.map(canonical)
            : value && typeof value === 'object'
                ? Object.fromEntries(Object.keys(value).sort().map(key => [key, canonical(value[key])]))
                : value
        return JSON.stringify(canonical(JSON.parse(JSON.stringify(intent))))
    }
    const notify = pending => present(pending, () => onPending({
        requestID: pending.requestID, context: pending.context,
        phase: pending.cancelling ? 'cancelling' : 'pending',
        recoveryOnly: pending.recoveryOnly === true,
        cancel: () => cancel(pending.requestID),
    }))
    const postControl = pending => {
        if (!observing || pendingByRequestID.get(pending.requestID) !== pending) return
        // A same-document chapter change does not dispatch pagehide. The old
        // command remains observable, but its Cancel capability is retired.
        if (!retainObservationOwnership(pending) || !observing) return
        try {
            postControlMessage(nativeMarkReadControlMessage(pending,
                !pending.recoveryOnly && pending.cancelling ? 'cancel' : 'status', pending.recoveryOnly))
        } catch (error) {
            pending.lastTransportError = nativeMarkReadTransportError(error, 'nativeControlPostFailed')
        }
    }
    const recoveryAwaitingAdmission = pending => {
        const recovery = recoveryByRequestID.get(pending.requestID)
        return recovery?.pending === pending && recovery.completion === null ? recovery : null
    }
    const stopObservation = pending => {
        pending.observation = null
        const timer = pending.timeoutHandle
        pending.timeoutHandle = null
        if (timer != null) present(pending, () => cancelTimeout?.(timer))
    }
    const observe = (pending, delay = 5000) => {
        const observation = {}, recovery = recoveryAwaitingAdmission(pending)
        pending.observation = observation
        const ownsObservation = () => observing
            && (recovery ? recoveryAwaitingAdmission(pending) === recovery
                : pendingByRequestID.get(pending.requestID) === pending)
            && pending.observation === observation
        const previousTimer = pending.timeoutHandle
        pending.timeoutHandle = null
        if (previousTimer != null) present(pending, () => cancelTimeout?.(previousTimer))
        // Cleanup can resume this same request with a newer observation.
        // Do not replace its timer or let the retired callback resume polling.
        if (!ownsObservation()) return
        const timer = present(pending, () => scheduleTimeout?.(() => {
            if (!ownsObservation()) return
            pending.timeoutHandle = null
            if (recovery) {
                if (!postRecoveryStatus(recovery)) return
            } else {
                if (!retainObservationOwnership(pending) || !ownsObservation()) return
                pending.slow = true
                notify(pending)
                if (!ownsObservation()) return
                postControl(pending)
            }
            if (ownsObservation()) observe(pending)
        }, delay))
        // Scheduling can call into teardown or install another observation
        // before returning its handle. Release only this retired timer.
        if (!ownsObservation()) {
            if (timer != null) present(pending, () => cancelTimeout?.(timer))
            return
        }
        pending.timeoutHandle = timer
    }
    const ordinaryRequests = () => [...pendingByRequestID.values()].filter(value => !value.recoveryOnly)
    const retireRecoveryWaiters = recovery => {
        stopObservation(recovery.pending)
        // A read-only refresh may never answer after its chapter/Reader exits.
        // Release local callers and the serial queue without inventing a native
        // outcome or waiting for that obsolete refresh to cooperate.
        if (activeRecoveryQuery === recovery) activeRecoveryQuery = null
        recovery.retire?.()
        recovery.join?.()
    }
    // Completed commands no longer appear in the ordinary cancellation map.
    // Retire only their obsolete display recovery; neither its known outcome
    // nor native mutation/Undo authority is changed by this local cleanup.
    const retainRecoveryOwnership = recovery => {
        const pending = recovery.pending
        const ownsRecovery = () => !closed
            && recoveryByRequestID.get(pending.requestID) === recovery
        if (!ownsRecovery()) return false
        const current = present(pending, () => onRecoveryIsCurrent({
            owner: pending.owner, context: pending.context, message: pending.message,
        })) === true
        if (!ownsRecovery()) return false
        if (current) return true
        recoveryByRequestID.delete(pending.requestID)
        retireRecoveryWaiters(recovery)
        present(pending, () => onPending({ requestID: pending.requestID,
            phase: 'finished', context: pending.context }))
        detachLifecycle()
        return false
    }
    const prepareRecovery = (recovery, force = false) => {
        if (force) recovery.prepared = false
        if (recovery.prepared || ordinaryRequests().length > 0) return
        recovery.prepared = true
        recovery.ready = present(recovery.pending, () => onRecovery({
            requestID: recovery.pending.requestID, owner: recovery.pending.owner,
            message: recovery.pending.message,
            context: recovery.pending.context, ...recovery.outcome,
            observation: recovery.proof,
            isCurrent: () => recoveryByRequestID.get(recovery.proof.requestID) === recovery
                && ordinaryRequests().length === 0,
        })) === true
        recovery.join?.()
    }
    // A joined command may receive its terminal while the page is hidden.
    // Keep its exact observation until native starts the read-only recovery;
    // a status packet sent during departure is not recovery acknowledgement.
    const postRecoveryStatus = recovery => {
        const pending = recovery.pending
        const mayPost = () => !closed && observing && recovery.completion === null
            && recoveryByRequestID.get(pending.requestID) === recovery
        if (!mayPost() || !retainRecoveryOwnership(recovery) || !mayPost()) return false
        present(pending, () => postControlMessage(nativeMarkReadControlMessage(pending, 'status', true)))
        return mayPost()
    }
    const finish = (pending, outcome) => {
        if (pendingByRequestID.get(pending.requestID) !== pending) return false
        pendingByRequestID.delete(pending.requestID)
        // Cancellation can lose the native commit race. Retain that user
        // intent for optional effects without changing the committed outcome.
        outcome.cancellationRequested = pending.cancelling === true
        const timer = pending.timeoutHandle
        pending.timeoutHandle = null
        try {
            // Claim the terminal before consulting renderer ownership. That
            // callback can close the Reader, but cannot reject an acknowledged
            // native outcome or send Cancel for this already-finished request.
            const ownerIsCurrent = receiptOwnerCurrent(pending)
            outcome.stale = !ownerIsCurrent
            outcome.presentationAllowed = outcome.presentationAllowed === true && ownerIsCurrent && !closed
            if (timer != null) present(pending, () => cancelTimeout?.(timer))
            if (closed) {
                outcome.presentationAllowed = false
                present(pending, () => onPending({ requestID: pending.requestID,
                    phase: 'finished', context: pending.context }))
                return true
            }
            // Join before recovery callbacks. They can invalidate the current
            // chapter and issue its existing read-only state query, never replay
            // this mutation or consume a successor request's outcome.
            if (pending.recoveryOnly || pending.recoveryRequested) {
                outcome.presentationAllowed = false
                if (pending.recoveryOnly) {
                    const recovery = { pending, outcome, prepared: false, ready: false,
                        proof: Object.freeze({ requestID: pending.requestID,
                            observationToken: pending.message.manualReadPendingObservationToken }),
                        completion: null, join: null, retire: null, retirement: null }
                    recovery.retirement = new Promise(resolve => { recovery.retire = () => resolve(false) })
                    recoveryByRequestID.set(pending.requestID, recovery)
                    for (const value of ordinaryRequests()) value.recoveryRequested = true
                    // An ordinary terminal can arrive after pagehide before
                    // the restored status poll. Ask native to reconcile that
                    // exact joined capability; never replay its mutation.
                    if (outcome.nativeResult?.manualReadPendingHistoryRecovery !== true) {
                        postRecoveryStatus(recovery)
                    }
                    // Reuse the command's status observation until native takes
                    // the recovery handoff. Initial restored packets may precede
                    // native document re-admission; they are not acknowledgements.
                    if (recoveryAwaitingAdmission(pending) === recovery) observe(pending)
                }
                if (ordinaryRequests().length === 0) {
                    if (!activeRecoveryQuery && ![...recoveryByRequestID.values()].some(value => value.prepared)) {
                        const first = recoveryByRequestID.values().next().value
                        if (first) prepareRecovery(first)
                    }
                    for (const recovery of recoveryByRequestID.values()) recovery.join?.()
                }
            }
            if (closed) {
                outcome.presentationAllowed = false
                present(pending, () => onPending({ requestID: pending.requestID,
                    phase: 'finished', context: pending.context }))
                return true
            }
            const displayedRecovery = recoveryByRequestID.get(pending.requestID)
            const displaysRecovery = !closed && pending.recoveryOnly
                && displayedRecovery?.pending === pending
                && present(pending, () => onRecoveryIsCurrent({
                    owner: pending.owner, context: pending.context, message: pending.message,
                })) === true && !closed
                && recoveryByRequestID.get(pending.requestID) === displayedRecovery
            if (closed) outcome.presentationAllowed = false
            present(pending, () => onPending({ requestID: pending.requestID,
                phase: displaysRecovery
                    ? (recoveryByRequestID.get(pending.requestID)?.prepared
                        && !recoveryByRequestID.get(pending.requestID)?.ready ? 'recovery-failed' : 'recovering')
                    : 'finished',
                recoveryOnly: displaysRecovery, context: pending.context,
                outcomeKnown: outcome.outcomeKnown, success: outcome.success }))
        } finally {
            // Decide listener retirement after the terminal's recovery exists.
            present(pending, detachLifecycle)
            if (closed) outcome.presentationAllowed = false
            pending.resolve({ requestID: pending.requestID, context: pending.context, ...outcome })
        }
        return true
    }
    // The initial-post catch already treats a throw as no native handoff.
    // Departure during that failed call must not turn its local negative result
    // into a History barrier for an unknown native request. A native terminal
    // that settled synchronously has already consumed this slot and always wins.
    const finishLocalFailure = (pending, errorCode) => {
        if (pendingByRequestID.get(pending.requestID) !== pending) return false
        pending.recoveryOnly = false
        // Preserve recoveryRequested: a different joined recovery may be
        // waiting for this ordinary request to settle before preparing its read.
        return finish(pending, { success: false, outcomeKnown: true,
            presentationAllowed: false, errorCode })
    }
    const recoverHistoryReadingStatus = async observation => {
        let proof
        try { proof = JSON.parse(JSON.stringify(observation)) } catch (_) { return false }
        if (!proof || Object.keys(proof).length !== 2) return false
        const recovery = recoveryByRequestID.get(proof.requestID)
        if (!recovery || proof.observationToken !== recovery.proof.observationToken) return false
        if (recovery.completion) return recovery.completion
        const predecessor = recoveryQueryTail
        let completion
        const ownsQuery = () => !closed && recoveryByRequestID.get(proof.requestID) === recovery
            && recovery.completion === completion
        const query = predecessor.then(async () => {
            if (!ownsQuery()) return false
            if (ordinaryRequests().length > 0) await new Promise(resolve => { recovery.join = resolve })
            if (!ownsQuery()) return false
            activeRecoveryQuery = recovery
            prepareRecovery(recovery, true)
            if (!ownsQuery()) {
                if (activeRecoveryQuery === recovery) activeRecoveryQuery = null
                return false
            }
            // Refused or throwing preparation is a completed display failure,
            // not a pending read. Use the same owner-checked notice settlement
            // as a failed query without dispatching that unprepared query.
            let accepted = false
            if (recovery.ready) {
                try { accepted = await onRecoveryQuery(recovery.proof) === true } catch (_) {}
            }
            if (activeRecoveryQuery === recovery) activeRecoveryQuery = null
            if (!ownsQuery()) return false
            const ownsRecovery = present(recovery.pending, () => onRecoveryIsCurrent({
                owner: recovery.pending.owner, context: recovery.pending.context, message: recovery.pending.message,
            })) === true
            if (!ownsQuery()) return false
            present(recovery.pending, () => onPending({ requestID: proof.requestID,
                phase: accepted || !ownsRecovery ? 'finished' : 'recovery-failed', recoveryOnly: true,
                context: recovery.pending.context, outcomeKnown: recovery.outcome.outcomeKnown,
                success: recovery.outcome.success }))
            if (!ownsQuery()) return false
            // Optional notice cleanup can retire the presentation too. Recheck
            // the original owner before retaining a positive acknowledgement.
            const acknowledged = accepted && ownsRecovery && present(recovery.pending, () => onRecoveryIsCurrent({
                owner: recovery.pending.owner, context: recovery.pending.context, message: recovery.pending.message,
            })) === true
            if (!ownsQuery()) return false
            if (acknowledged) {
                recoveryByRequestID.delete(proof.requestID)
                completedRecovery = recovery
            }
            // A successful sample alone cannot acknowledge presentation after
            // the original chapter/pass owner retired while its query awaited.
            return acknowledged
        })
        // Observe late rejection too; only the original recovery can publish
        // after the awaited query, and a retired query cannot clear its successor.
        completion = recovery.completion = Promise.race([query, recovery.retirement])
        const settled = completion.then(() => {}, () => {})
        // Retiring a queued recovery releases its callers immediately, not its
        // still-live predecessors. Otherwise pruning B behind running A lets
        // C replace A's Book recovery before A has received its native sample.
        recoveryQueryTail = predecessor.then(() => settled)
        // Native has admitted this observation. Stop its existing status poll;
        // neither another timer nor pageshow can start a second sample.
        stopObservation(recovery.pending)
        present(recovery.pending, detachLifecycle)
        return completion
    }
    const retireHistoryRecoveries = () => {
        const recoveries = [...recoveryByRequestID.values()]
        // Withdraw old admissions before cleanup. Its callbacks may create a
        // fresh command/recovery; never clear that successor afterward.
        recoveryByRequestID.clear()
        completedRecovery = null
        for (const recovery of recoveries) {
            retireRecoveryWaiters(recovery)
            present(recovery.pending, () => onPending({ requestID: recovery.proof.requestID,
                phase: 'finished', context: recovery.pending.context }))
        }
        detachLifecycle()
    }
    const failHistoryReadingStatusRecovery = observation => {
        let proof
        try { proof = JSON.parse(JSON.stringify(observation)) } catch (_) { return false }
        if (!proof || Object.keys(proof).length !== 2) return false
        const recovery = recoveryByRequestID.get(proof.requestID)
            ?? (completedRecovery?.proof.requestID === proof.requestID ? completedRecovery : null)
        if (!recovery || proof.observationToken !== recovery.proof.observationToken || !recovery.ready) return false
        const ownsRecovery = () => !closed && (recoveryByRequestID.get(proof.requestID) === recovery
            || completedRecovery === recovery)
        if (!ownsRecovery()) return false
        if (present(recovery.pending, () => onRecoveryIsCurrent({
            owner: recovery.pending.owner, context: recovery.pending.context, message: recovery.pending.message,
        })) !== true || !ownsRecovery()) return false
        if (completedRecovery === recovery) completedRecovery = null
        recoveryByRequestID.set(proof.requestID, recovery)
        // The native final publication rejected this read. Retain its failure
        // notice, but retire the original query and its positive completion.
        // A duplicate observation must not reuse success or start another read.
        recovery.completion = recovery.retirement
        retireRecoveryWaiters(recovery)
        present(recovery.pending, () => onPending({ requestID: proof.requestID,
            phase: 'recovery-failed', recoveryOnly: true, context: recovery.pending.context,
            outcomeKnown: recovery.outcome.outcomeKnown, success: recovery.outcome.success }))
        return !closed && recoveryByRequestID.get(proof.requestID) === recovery
    }
    const ownsHistoryReadingStatusRecovery = observation => {
        let proof
        try { proof = JSON.parse(JSON.stringify(observation)) } catch (_) { return false }
        if (!proof || Object.keys(proof).length !== 2 || ordinaryRequests().length > 0) return false
        const recovery = recoveryByRequestID.get(proof.requestID)
            ?? (completedRecovery?.proof.requestID === proof.requestID ? completedRecovery : null)
        const ownsRecovery = () => !closed && ordinaryRequests().length === 0 && !!recovery
            && (recoveryByRequestID.get(proof.requestID) === recovery || completedRecovery === recovery)
        return ownsRecovery() && proof.observationToken === recovery.proof.observationToken
            && present(recovery.pending, () => onRecoveryIsCurrent({ owner: recovery.pending.owner,
                context: recovery.pending.context, message: recovery.pending.message })) === true
            && ownsRecovery()
    }
    const cancel = requestID => {
        const pending = pendingByRequestID.get(requestID)
        if (!pending || !observing || pending.recoveryOnly) return false
        if (!retainObservationOwnership(pending) || !observing) return false
        if (pending.recoveryOnly) {
            notify(pending)
            postControl(pending)
            observe(pending)
            return false
        }
        if (!ownerCurrent(pending) || !observing || pendingByRequestID.get(requestID) !== pending) return false
        pending.cancelling = true
        notify(pending)
        postControl(pending)
        observe(pending)
        return true
    }
    const rejectClosedRequest = () => {
        const completion = Promise.reject(readerClosedError(null))
        completion.catch(() => {})
        return completion
    }
    const request = ({ sectionID, message, owner = null, context = null }) => {
        if (closed) return rejectClosedRequest()
        for (const recovery of [...recoveryByRequestID.values()]) retainRecoveryOwnership(recovery)
        if (closed) return rejectClosedRequest()
        if (typeof sectionID !== 'string' || !sectionID || !message || typeof message !== 'object') {
            return Promise.resolve({ requestID: null, context, success: false,
                stale: false, errorCode: 'invalidMessage', presentationAllowed: false })
        }
        let semanticMessage, fingerprint
        try {
            // Capture caller getters/serializers once, before coalescing or
            // admission. The fingerprint and native packet must describe the
            // same desired state, subjects and Book pass.
            const captured = JSON.parse(JSON.stringify({ ...message, sectionId: sectionID }))
            if (!captured || typeof captured !== 'object' || Array.isArray(captured)) {
                throw new TypeError('Invalid native command snapshot')
            }
            semanticMessage = { ...captured, sectionId: sectionID }
            fingerprint = intentKey(semanticMessage)
        }
        catch {
            if (closed) return rejectClosedRequest()
            return Promise.resolve({ requestID: null, context, success: false,
                stale: false, errorCode: 'invalidMessage', presentationAllowed: false })
        }
        if (closed) return rejectClosedRequest()
        for (const pending of pendingByRequestID.values()) {
            if (pending.sectionID !== sectionID) continue
            const sameOwner = ownerCurrent(pending) && ownerCurrent({ owner })
            if (closed) return rejectClosedRequest()
            // Owner validation can synchronously settle the old command. A
            // new tap must not inherit that already-completed native outcome.
            if (pendingByRequestID.get(pending.requestID) !== pending) continue
            if (sameOwner && fingerprint === pending.fingerprint) {
                return pending.completion
            }
            // Do not silently absorb Unmark, a new book pass, or new subjects
            // into an older Mark promise. Cancellation must finish first.
            return Promise.resolve({ requestID: null, context, success: false,
                stale: false, errorCode: 'pendingTargetBusy', presentationAllowed: false })
        }
        if (!observing || recoveryByRequestID.size > 0 || pendingByRequestID.size >= 32) {
            return Promise.resolve({ requestID: null, context, success: false,
                stale: false, errorCode: 'pendingCapacityExceeded', presentationAllowed: false })
        }
        if (!Number.isSafeInteger(requestSequence + 1)) {
            throw new Error('Could not allocate a unique native request identity')
        }
        const requestID = `${requestNamespace}-${++requestSequence}`
        const bytes = new Uint8Array(16)
        globalThis.crypto.getRandomValues(bytes)
        // Add transport-owned correlation only after caller serialization.
        // A root toJSON must not remove or replace the observation capability.
        const frozenMessage = {
            ...semanticMessage, requestID, sectionId: sectionID,
            manualReadPendingProtocol: 1,
            manualReadPendingObservationToken: Array.from(bytes,
                byte => byte.toString(16).padStart(2, '0')).join(''),
        }
        const freeze = value => {
            if (value && typeof value === 'object') {
                Object.values(value).forEach(freeze)
                Object.freeze(value)
            }
        }
        freeze(frozenMessage)
        if (closed) return rejectClosedRequest()
        let resolve, reject
        const completion = new Promise((done, fail) => { resolve = done; reject = fail })
        // Disposal can reject an ignored local waiter without asserting any
        // native outcome. Keep the original Promise observable by its caller.
        completion.catch(() => {})
        const pending = { requestID, sectionID, message: frozenMessage, fingerprint,
            owner, context, resolve, reject, completion, timeoutHandle: null,
            cancelling: false, slow: false, recoveryOnly: false, submitted: false }
        pendingByRequestID.set(requestID, pending)
        attachLifecycle()
        observe(pending, timeoutMilliseconds)
        if (closed || pendingByRequestID.get(requestID) !== pending) return completion
        // Lifecycle/timer setup and the owner predicate can synchronously
        // withdraw this admission. A restored observation may query an already
        // submitted command, but cannot authorize its first mutation handoff.
        const maySubmit = () => !closed && observing && !pending.recoveryOnly
            && !pending.cancelling && pendingByRequestID.get(requestID) === pending
        if (!maySubmit() || !ownerCurrent(pending) || !maySubmit()) {
            finishLocalFailure(pending, 'requestInvalidatedBeforeSubmission')
            return completion
        }
        try {
            // A synchronous native callback may close the Reader from inside
            // postMessage. It then owns an actual attempted handoff, unlike a
            // close during lifecycle/timer setup before this boundary.
            pending.submitted = true
            postMessage(frozenMessage)
        } catch (error) {
            // A synchronous bridge throw proves the initial mutation was never
            // handed to native, so this outcome is not ambiguous/pending.
            finishLocalFailure(pending, nativeMarkReadTransportError(error, 'nativePostFailed'))
        }
        return completion
    }
    const settle = result => {
        const pending = pendingByRequestID.get(result?.requestID)
        if (!pending) {
            // An ordinary terminal can arrive after pagehide and consume the
            // pending slot before native answers our history status request.
            // Acknowledge only that retained exact capability so native can start
            // its single recovery attempt. Do not settle or prepare it twice,
            // and never recreate a completed/retired recovery barrier.
            const recovery = recoveryByRequestID.get(result?.requestID)
            if (!recovery || result.manualReadPendingProtocol !== 1
                || result.manualReadPendingObservationToken !== recovery.proof.observationToken
                || result.manualReadPendingHistoryRecovery !== true
                || result.manualReadPendingOutcomeOnly !== true
                || result.manualReadPendingPresentationAllowed !== false) return false
            const acknowledgesRecovery = recovery.outcome.outcomeKnown === true
                ? isUnavailableHistoryOutcome(result)
                    || (result.manualReadPendingState === 'finished'
                        && typeof result.success === 'boolean'
                        && result.success === recovery.outcome.success
                        && (result.success || (result.errorCode || 'nativeCommitFailed') === recovery.outcome.errorCode))
                : recovery.outcome.outcomeKnown === false
                    && recovery.outcome.errorCode === 'outcomeUnavailable'
                    && isUnavailableHistoryOutcome(result)
            // Native may expire or evict its retained outcome after this page
            // already received it. A canonical unavailable response acknowledges
            // only the existing recovery barrier: keep the proven local outcome,
            // original promise and single read attempt unchanged. A contradictory
            // known terminal is still rejected; originally unknown stays unknown.
            if (!acknowledgesRecovery) return false
            return present(recovery.pending, () => onRecoveryIsCurrent({
                owner: recovery.pending.owner, context: recovery.pending.context,
                message: recovery.pending.message,
            })) === true && recoveryByRequestID.get(result.requestID) === recovery
        }
        if (result.manualReadPendingProtocol !== 1
            || result.manualReadPendingObservationToken !== pending.message.manualReadPendingObservationToken) return false
        const history = result.manualReadPendingHistoryRecovery
        const outcomeOnly = result.manualReadPendingOutcomeOnly
        const presentationAllowed = result.manualReadPendingPresentationAllowed
        if ((history !== undefined && typeof history !== 'boolean')
            || (outcomeOnly !== undefined && typeof outcomeOnly !== 'boolean')
            || (presentationAllowed !== undefined && typeof presentationAllowed !== 'boolean')
            || (history === true && (outcomeOnly !== true || presentationAllowed !== false))) return false
        if (['pending', 'cancelling', 'unknown'].includes(result?.manualReadPendingState)) {
            if (history === true) pending.recoveryOnly = true
            if (!pending.recoveryOnly && result.manualReadPendingState === 'cancelling') pending.cancelling = true
            if (pending.slow) notify(pending)
            return false
        }
        const isHistoryOutcome = result.manualReadPendingHistoryRecovery === true
            && result.manualReadPendingOutcomeOnly === true
            && result.manualReadPendingPresentationAllowed === false
        const finishOutcome = outcome => {
            const finished = finish(pending, outcome)
            if (!finished || !isHistoryOutcome) return finished
            // Terminal truth resolves its original waiter above. Native may
            // withdraw current Book controls only for a current recovery owner.
            const recovery = recoveryByRequestID.get(pending.requestID)
            if (closed || recovery?.pending !== pending) return false
            return present(pending, () => onRecoveryIsCurrent({
                owner: pending.owner, context: pending.context, message: pending.message,
            })) === true && !closed && recoveryByRequestID.get(pending.requestID) === recovery
        }
        if (result.manualReadPendingState === 'unavailable') {
            if (!isUnavailableHistoryOutcome(result)) return false
            pending.recoveryOnly = true
            return finishOutcome({ outcomeKnown: false,
                presentationAllowed: false, errorCode: 'outcomeUnavailable', nativeResult: result })
        }
        if (result.manualReadPendingState !== 'finished' || typeof result?.success !== 'boolean') return false
        const sectionMatches = result.manualReadPendingOutcomeOnly === true
            || result.sectionId === pending.sectionID
        if (!sectionMatches) return false
        if (isHistoryOutcome) pending.recoveryOnly = true
        const success = result.success === true
        return finishOutcome({
            success,
            outcomeKnown: true,
            presentationAllowed: !pending.recoveryOnly && sectionMatches
                && result.manualReadPendingOutcomeOnly !== true
                && result.manualReadPendingPresentationAllowed !== false,
            errorCode: success ? null : (!sectionMatches ? 'sectionMismatch' : result.errorCode || 'nativeCommitFailed'),
            nativeResult: result,
        })
    }
    const cancelAll = () => {
        // Capture both entry rosters before callbacks can admit successors.
        // Location/account invalidation also retires completed display recovery;
        // ordinary cancellation alone cannot find those already-settled writes.
        const recoveries = [...recoveryByRequestID.values()]
        const requestIDs = [...pendingByRequestID.keys()]
        for (const recovery of recoveries) retainRecoveryOwnership(recovery)
        for (const requestID of requestIDs) cancel(requestID)
    }
    const pause = () => {
        if (closed) return
        observing = false
        // Pagehide proves departure. Ordinary unknown does not: the original
        // command may still be waiting for native admission.
        const departed = [...pendingByRequestID.values(),
            ...[...recoveryByRequestID.values()].filter(recovery => recovery.completion === null)
                .map(recovery => recovery.pending)].map(pending => {
            pending.recoveryOnly = true
            pending.observation = null
            const timer = pending.timeoutHandle
            pending.timeoutHandle = null
            return { pending, timer }
        })
        for (const { pending, timer } of departed) {
            if (timer != null) present(pending, () => cancelTimeout?.(timer))
            // Cleanup can finish this request or resume it with another timer.
            // Retain that successor handle and never resurrect terminal chrome.
            if (pendingByRequestID.get(pending.requestID) === pending) notify(pending)
        }
    }
    const resume = () => {
        if (closed) return
        observing = true
        const recoveries = [...recoveryByRequestID.values()]
        for (const pending of pendingByRequestID.values()) observe(pending, 0)
        for (const recovery of recoveries) {
            if (recoveryAwaitingAdmission(recovery.pending) === recovery) observe(recovery.pending, 0)
        }
        detachLifecycle()
    }
    const close = () => {
        if (closed) return false
        const pending = [...pendingByRequestID.values()]
        const recoveries = [...recoveryByRequestID.values()]
        // Native callbacks and optional cleanup can reenter. Withdraw every
        // local index before calling them, so no old waiter or timer can adopt
        // a reopened Reader's presentation or recreate observation traffic.
        closed = true; observing = false
        pendingByRequestID.clear(); recoveryByRequestID.clear(); completedRecovery = null
        const observation = lifecycleObservation
        lifecycleObservation = null
        for (const recovery of recoveries) retireRecoveryWaiters(recovery)
        for (const value of pending) {
            // Departure can precede the next observation. Closing must not
            // restore its Cancel permission, and a never-submitted request
            // cannot require cancellation. Validate after withdrawing indexes
            // so ownership callouts cannot revive disposed local work.
            if (!value.submitted || value.recoveryOnly || !ownerCurrent(value)) continue
            present(value, () => postControlMessage(nativeMarkReadControlMessage(value, 'cancel')))
        }
        if (observation) removeLifecycleListeners(observation)
        for (const value of pending) {
            const timer = value.timeoutHandle
            value.timeoutHandle = null
            if (timer != null) present(value, () => cancelTimeout?.(timer))
            present(value, () => onPending({ requestID: value.requestID,
                phase: 'finished', context: value.context }))
            value.owner = null; value.context = null
            value.reject(readerClosedError(value.requestID))
        }
        for (const recovery of recoveries) {
            present(recovery.pending, () => onPending({ requestID: recovery.proof.requestID,
                phase: 'finished', context: recovery.pending.context }))
            recovery.pending.owner = null; recovery.pending.context = null
        }
        return true
    }
    return { request, settle, cancel, cancelAll, pause, resume, close, recoverHistoryReadingStatus,
        failHistoryReadingStatusRecovery, retireHistoryRecoveries,
        ownsHistoryReadingStatusRecovery,
        get hasOrdinaryPendingRequests() { return ordinaryRequests().length > 0 },
        get pendingCount() { return pendingByRequestID.size } }
}

// The top-level EPUB viewer does not use the ordinary article button wiring.
// Its slow/cancel UI must therefore retain its own request-specific ownership.
const pendingNativeMarkNotices = new Map()
export const presentNativeMarkReadPending = state => {
    let notice = pendingNativeMarkNotices.get(state.requestID)
    if (state.phase === 'finished') {
        notice?.remove()
        pendingNativeMarkNotices.delete(state.requestID)
        return
    }
    const document = globalThis.document
    if (!document?.body) return
    if (!notice) {
        notice = document.createElement('div')
        notice.className = 'mnb-native-mark-pending'
        notice.setAttribute('role', 'status')
        notice.setAttribute('data-mnb-japanese-processing-skip', 'true')
        notice.setAttribute('data-mnb-content-stats-skip', 'true')
        const label = document.createElement('span')
        const button = document.createElement('button')
        button.type = 'button'
        button.textContent = 'Cancel'
        button.addEventListener('click', () => state.cancel())
        notice.append(label, button)
        document.body.append(notice)
        pendingNativeMarkNotices.set(state.requestID, notice)
    }
    const outcome = state.outcomeKnown === false ? 'The reading change’s outcome is unavailable. '
        : state.outcomeKnown === true ? (state.success === true ? 'The reading change was saved. ' : 'The reading change wasn’t saved. ')
        : ''
    notice.firstElementChild.textContent = state.phase === 'recovery-failed'
        ? outcome + 'Reading status couldn’t be refreshed. Close and reopen this book to continue. '
        : state.recoveryOnly === true
        ? (outcome ? outcome + 'Refreshing reading status. '
            : 'Recovering reading change. Waiting for its outcome. ')
        : state.phase === 'cancelling'
        ? 'Cancelling reading change. Waiting for its outcome. '
        : 'Still saving reading change. '
    notice.lastElementChild.hidden = state.recoveryOnly === true
    notice.lastElementChild.disabled = state.recoveryOnly === true || state.phase === 'cancelling'
}
