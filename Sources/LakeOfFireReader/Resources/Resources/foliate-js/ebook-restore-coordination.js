// The module and the native binding can become ready in either order. Wait
// for a document-specific invitation before starting the delivery retry budget.
export const announceEbookViewerInitialized = host => {
    const delays = [250, 600, 1200, 2500]
    let current = null
    let retired = false
    const cancelTimer = () => {
        if (current?.timer != null) host.clearTimeout(current.timer)
    }
    host.addEventListener('pagehide', () => {
        retired = true
        cancelTimer()
    }, { once: true })

    host.manabiMarkEbookViewerInitializedAck = (hostID = current?.hostID) => {
        if (retired || !current || current.hostID !== hostID || host.manabiEbookHostID !== hostID
            || !current.posted) return false
        current.acknowledged = true
        cancelTimer()
        return true
    }
    host.manabiEbookViewerHostReady = () => {
        const hostID = host.manabiEbookHostID
        if (!hostID || retired || host.manabiLoadEBookStarted) return
        if (current?.hostID === hostID && current.posted) return
        cancelTimer()
        const receipt = current = { hostID, posted: false, acknowledged: false, timer: null }
        const active = () => !retired && current === receipt && !receipt.acknowledged
            && host.manabiEbookHostID === hostID && !host.manabiLoadEBookStarted
        const announce = attempt => {
            if (!active()) return
            const handler = host.webkit?.messageHandlers?.ebookViewerInitialized
            if (handler) {
                const previouslyPosted = receipt.posted
                receipt.posted = true
                try {
                    handler.postMessage({ hostID })
                } catch {
                    // A detached bridge can throw while a replacement is attaching.
                    receipt.posted = previouslyPosted
                }
            }
            if (active() && attempt < delays.length) {
                receipt.timer = host.setTimeout(() => announce(attempt + 1), delays[attempt])
            }
        }
        announce(0)
    }
    host.manabiEbookViewerHostReady()
}

// A terminal restore may have visible content but no further didDisplay event.
// Give an in-flight navigation a bounded opportunity to finish. A replacement
// owns its own cover and must not be cleared by the old frame callback.
export const finishRestoreAfterPaint = ({ isCurrent, navigationInFlight, requestFrame, clear }) => {
    const afterFrame = remaining => requestFrame(() => {
        if (!isCurrent()) return
        if (!navigationInFlight()) clear({ paintCommitted: true })
        else if (remaining === 0) clear({ terminal: true })
        else afterFrame(remaining - 1)
    })
    afterFrame(8)
}

const RESTORE_LOCATOR_PREFIX = 'mnb-loc-v1:'

export const makeSyntheticRestoreLocator = ({ sectionIndex, localSectionIndex, rendererTotal }) => {
    if (![sectionIndex, localSectionIndex, rendererTotal].every(Number.isFinite)) return null
    const normalizedSectionIndex = Math.max(0, Math.round(sectionIndex))
    const normalizedRendererTotal = Math.max(1, Math.round(rendererTotal))
    const normalizedLocalSectionIndex = Math.max(
        0,
        Math.min(normalizedRendererTotal - 1, Math.round(localSectionIndex))
    )
    return `${RESTORE_LOCATOR_PREFIX}${normalizedSectionIndex}:${normalizedLocalSectionIndex}:${normalizedRendererTotal}`
}

export const parseSyntheticRestoreLocator = value => {
    if (typeof value !== 'string' || !value.startsWith(RESTORE_LOCATOR_PREFIX)) return null
    const parts = value.slice(RESTORE_LOCATOR_PREFIX.length).split(':')
    if (parts.length !== 3) return null
    const [sectionIndexRaw, localSectionIndexRaw, rendererTotalRaw] = parts.map(Number)
    if (![sectionIndexRaw, localSectionIndexRaw, rendererTotalRaw].every(Number.isFinite)) return null
    const sectionIndex = Math.max(0, Math.round(sectionIndexRaw))
    const rendererTotal = Math.max(1, Math.round(rendererTotalRaw))
    const localSectionIndex = Math.max(0, Math.min(rendererTotal - 1, Math.round(localSectionIndexRaw)))
    return {
        sectionIndex,
        localSectionIndex,
        rendererTotal,
        fractionInSection: rendererTotal > 1 ? localSectionIndex / (rendererTotal - 1) : 0,
    }
}

// A synthetic page number belongs to the old layout. Resolve its relative
// chapter position against the mounted renderer in both startup paths.
export const restoreSyntheticPosition = (renderer, locator) => renderer.goTo({
    index: locator.sectionIndex,
    anchor: locator.fractionInSection,
}, { requireNavigationReceipt: true })

export const parseSpineOnlyEpubCFI = (value) => {
    if (typeof value !== 'string') return null;
    const match = value.trim().match(/^epubcfi\(\s*\/6\/(\d+)(?:\[[^\]]*\])?\s*\)$/);
    if (!match) return null;
    const spineStep = Number(match[1]);
    if (!Number.isInteger(spineStep) || spineStep <= 0 || spineStep % 2 !== 0) return null;
    return (spineStep / 2) - 1;
};

export const coerceRestoreFraction = (...values) => {
    const numbers = values
        .map((value) => {
            if (typeof value === 'number') return value;
            if (typeof value === 'string' && value.trim().length > 0) return Number(value);
            return NaN;
        })
        .filter((value) => Number.isFinite(value))
        .map((value) => Math.max(0, Math.min(1, value)));
    return numbers.find((value) => value > 0) ?? numbers[0] ?? null;
};

// Completion measures the end of the visible page. It is a fallback, not a
// position correction for a CFI or the native synthetic page locator.
export const resolveRestoreLocator = (saved = {}) => {
    const fraction = coerceRestoreFraction(saved?.fractionalCompletion)
    const hasFraction = fraction != null && fraction >= 0
    const synthetic = parseSyntheticRestoreLocator(saved?.cfi)
    const spineSectionIndex = synthetic ? null : parseSpineOnlyEpubCFI(saved?.cfi)
    const cfi = !synthetic && !Number.isInteger(spineSectionIndex) && typeof saved?.cfi === 'string'
        ? saved.cfi.trim() : ''
    const kind = synthetic ? 'synthetic' : (Number.isInteger(spineSectionIndex) ? 'spine-cfi'
        : (cfi ? 'cfi' : (hasFraction ? 'fraction' : 'none')))
    return { synthetic, spineSectionIndex, cfi, fraction, kind,
        usesFraction: hasFraction && !synthetic && !cfi }
}

// The total completion fraction describes the end of the visible page. A
// fraction navigation selects a page from its section anchor instead, so even
// an accepted restore to zero usually has a nonzero completion fraction.
// Call only after an owned navigation receipt; geometry alone grants no restore.
export const fractionRestoreLocationSatisfied = ({
    requestedFraction, target, location, paginated = false, tolerance = 0.003,
}) => {
    const sectionIndex = location?.section?.current ?? location?.sectionIndex
    if (!Number.isFinite(requestedFraction) || !Number.isInteger(target?.index) || sectionIndex !== target.index
        || !Number.isFinite(location?.fraction)) return false
    if (!paginated) return Math.abs(location.fraction - requestedFraction) <= tolerance

    const pageFraction = location?.pageFraction
    const fractionInSection = location?.fractionInSection
    if (!Number.isFinite(pageFraction) || pageFraction <= 0 || pageFraction > 1
        || !Number.isFinite(fractionInSection) || !Number.isFinite(target.anchor)) return false
    const textPages = Math.max(1, Math.round(1 / pageFraction))
    const targetPage = Math.round(Math.max(0, Math.min(1, target.anchor)) * (textPages - 1))
    return Math.abs(fractionInSection - targetPage / textPages) <= 1e-6
}

export const runLocatorWithFractionFallback = async ({
    navigateLocator, navigateFraction, isCurrent, onFallback = () => {},
}) => {
    try {
        const receipt = await navigateLocator()
        if (!isCurrent()) throw makeRestoreTransactionSupersededError('locator-completion')
        // A busy renderer can refuse this attempt without retiring the restore.
        // Other non-owning receipts must not navigate over their successor.
        if (receipt?.superseded === true
            || (receipt?.ignored === true && receipt.reason !== 'rendererNavigationInFlight')) {
            throw makeRestoreTransactionSupersededError(receipt.reason)
        }
        const accepted = receipt === true
            || (receipt?.ignored !== true && Number.isInteger(receipt?.index) && receipt.index >= 0)
        if (!accepted) throw new Error('Saved locator was not accepted')
        return true
    } catch (error) {
        if (!isCurrent()) throw makeRestoreTransactionSupersededError('locator-fallback')
        if (isRestoreTransactionSupersededError(error) || !navigateFraction) throw error
        onFallback()
        if (!isCurrent()) throw makeRestoreTransactionSupersededError('fraction-fallback')
        const accepted = (await navigateFraction()) === true
        if (!isCurrent()) throw makeRestoreTransactionSupersededError('fraction-completion')
        return accepted
    }
}

export const runRequiredRestoreNavigation = async operation => {
    try {
        return {
            ok: true,
            value: await operation(),
            error: null,
        }
    } catch (error) {
        return {
            ok: false,
            value: null,
            error,
        }
    }
}

const RESTORE_NAVIGATION_NOT_ACCEPTED_CODE = 'restore-navigation-not-accepted'

export const runAcceptedRestoreNavigation = async operation => {
    const result = await runRequiredRestoreNavigation(operation)
    if (!result.ok || result.value === true) return result

    const error = new Error('Restore navigation was not accepted by the renderer')
    error.code = RESTORE_NAVIGATION_NOT_ACCEPTED_CODE
    error.receipt = result.value ?? null
    return {
        ok: false,
        value: result.value,
        error,
    }
}

const RESTORE_TRANSACTION_SUPERSEDED_CODE = 'restore-transaction-superseded'

export const makeRestoreTransactionSupersededError = reason => {
    const normalizedReason = typeof reason === 'string' && reason.length > 0
        ? reason
        : 'superseded'
    const error = new Error(`Restore transaction was superseded: ${normalizedReason}`)
    error.code = RESTORE_TRANSACTION_SUPERSEDED_CODE
    error.reason = normalizedReason
    return error
}

export const isRestoreTransactionSupersededError = error => (
    error?.code === RESTORE_TRANSACTION_SUPERSEDED_CODE
)

export class LatestRestoreTransactionCoordinator {
    #sequence = 0
    #current = null

    get current() {
        return this.#current
    }

    begin(context = {}) {
        this.cancelCurrent('superseded-by-newer-restore')

        let resolveCancellation = null
        let resolveSettled = null
        const cancellation = new Promise(resolve => {
            resolveCancellation = resolve
        })
        const settled = new Promise(resolve => {
            resolveSettled = resolve
        })
        const owner = {
            id: ++this.#sequence,
            context,
            cancellation,
            settled,
            cancelled: false,
            cancelReason: null,
            finished: false,
            resolveCancellation,
            resolveSettled,
        }
        this.#current = owner
        return owner
    }

    isCurrent(owner) {
        return !!owner
            && this.#current === owner
            && owner.cancelled !== true
            && owner.finished !== true
    }

    cancel(owner, reason = 'cancelled') {
        if (!owner || owner.cancelled === true || owner.finished === true) return false
        owner.cancelled = true
        owner.cancelReason = reason
        owner.resolveCancellation?.(reason)
        owner.resolveCancellation = null
        owner.resolveSettled?.({ reason, cancelled: true })
        owner.resolveSettled = null
        if (this.#current === owner) {
            this.#current = null
        }
        return true
    }

    cancelCurrent(reason = 'cancelled') {
        return this.cancel(this.#current, reason)
    }

    finish(owner) {
        if (!this.isCurrent(owner)) return false
        owner.finished = true
        owner.resolveCancellation = null
        owner.resolveSettled?.({ reason: 'finished', cancelled: false })
        owner.resolveSettled = null
        this.#current = null
        return true
    }

    async wait(owner, operation) {
        if (!this.isCurrent(owner)) {
            throw makeRestoreTransactionSupersededError(owner?.cancelReason)
        }

        const operationPromise = Promise.resolve().then(() => {
            if (!this.isCurrent(owner)) {
                throw makeRestoreTransactionSupersededError(owner?.cancelReason)
            }
            return typeof operation === 'function' ? operation() : operation
        })
        const outcome = await Promise.race([
            operationPromise.then(
                value => ({ type: 'value', value }),
                error => ({ type: 'error', error })
            ),
            owner.cancellation.then(reason => ({ type: 'cancelled', reason })),
        ])

        if (outcome.type === 'cancelled') {
            throw makeRestoreTransactionSupersededError(outcome.reason)
        }
        if (outcome.type === 'error') {
            throw outcome.error
        }
        if (!this.isCurrent(owner)) {
            throw makeRestoreTransactionSupersededError(owner?.cancelReason)
        }
        return outcome.value
    }
}

export const commitAfterMatchingRestoreTransactionsSettle = async ({
    coordinator,
    matches,
    isCurrent = () => true,
    commit = () => true,
} = {}) => {
    if (!coordinator || typeof matches !== 'function' || typeof commit !== 'function') {
        return false
    }
    while (isCurrent()) {
        const owner = coordinator.current
        if (!owner || !matches(owner)) {
            if (!isCurrent()) return false
            return commit() !== false
        }
        await owner.settled
    }
    return false
}

export class PendingInitialRestoreMailbox {
    #pending = null
    #closed = false

    constructor({ loadToken, url } = {}) {
        this.loadToken = loadToken ?? null
        this.url = typeof url === 'string' ? url : ''
    }

    get isClosed() {
        return this.#closed
    }

    get hasPending() {
        return !this.#closed && this.#pending != null
    }

    matches({ loadToken, url } = {}) {
        return !this.#closed
            && this.loadToken === (loadToken ?? null)
            && this.url === (typeof url === 'string' ? url : '')
    }

    queue(restore) {
        if (this.#closed || restore == null) return false
        this.#pending = restore
        return true
    }

    take() {
        if (this.#closed) return null
        const pending = this.#pending
        this.#pending = null
        return pending
    }

    closeAndTake() {
        if (this.#closed) return null
        const pending = this.#pending
        this.#pending = null
        this.#closed = true
        return pending
    }

    close() {
        if (this.#closed) return false
        this.closeAndTake()
        return true
    }
}

export const restoreLocatorKind = ({ cfi, fractionalCompletion }) => {
    if (parseSyntheticRestoreLocator(cfi)) return 'synthetic'
    if (typeof cfi === 'string' && cfi.length > 0) return 'cfi'
    return Number.isFinite(fractionalCompletion)
        && fractionalCompletion >= 0
        && fractionalCompletion <= 1
        ? 'fraction'
        : 'none'
}

export const normalizeInitialRestoreRequest = value => {
    if (!value || typeof value !== 'object') return null

    const requestID = typeof value.requestID === 'string' ? value.requestID.trim() : ''
    const cfi = typeof value.cfi === 'string' ? value.cfi : ''
    const hasFractionalCompletion = value.fractionalCompletion !== null
        && value.fractionalCompletion !== undefined
    if (hasFractionalCompletion
        && (!Number.isFinite(value.fractionalCompletion)
            || value.fractionalCompletion < 0
            || value.fractionalCompletion > 1)) {
        return null
    }
    const fractionalCompletion = hasFractionalCompletion
        ? value.fractionalCompletion
        : null
    const requestedLocator = cfi.length > 0 ? 'cfi' : (fractionalCompletion != null ? 'fraction' : 'none')

    if (requestID.length === 0 || requestedLocator === 'none') return null
    return {
        requestID,
        requestedLocator,
        cfi,
        fractionalCompletion,
    }
}

export const makeInitialRestoreTerminalResult = ({ request, snapshot, error = null }) => {
    const navigationOk = error == null
    const currentFractionalCompletion = Number.isFinite(snapshot?.currentFractionalCompletion)
        ? snapshot.currentFractionalCompletion
        : null
    const handledFractionalCompletion = Number.isFinite(snapshot?.handledFractionalCompletion)
        ? snapshot.handledFractionalCompletion
        : null
    const handledCFI = typeof snapshot?.handledCFI === 'string' && snapshot.handledCFI.length > 0
        ? snapshot.handledCFI
        : null

    return {
        requestID: request?.requestID ?? null,
        requestedLocator: request?.requestedLocator ?? 'none',
        terminalState: request ? (navigationOk ? 'satisfied' : 'failed') : 'noTarget',
        navigationOk,
        restoreSatisfied: request != null && navigationOk,
        handledFractionalCompletion,
        currentFractionalCompletion,
        handledCFI,
        error: error == null ? null : String(error?.message ?? error),
    }
}

export const shouldSkipScheduledReaderFractionGoTo = ({
    requiresUserInputBeforePositionSave,
    restoreSettlingMs,
}) => requiresUserInputBeforePositionSave === true
    && Number.isFinite(restoreSettlingMs)
    && restoreSettlingMs > 0
