// The live paginator alone owns movement. Native presentation can disappear
// at any time (including Instant and Reduce Motion) without completing a turn.
export function nativeEBookSlideBridge(view = globalThis) {
    const bridge = view.webkit?.messageHandlers?.ebookSlideController
    const document = view.document
    const scrollDocument = document?.__swiftUIWebViewNavigationScrollDocument
    if (typeof bridge?.postMessage !== 'function' || typeof scrollDocument !== 'string' || !scrollDocument) return null
    return {
        postMessage(message) {
            if (view.document !== document || document.__swiftUIWebViewNavigationScrollDocument !== scrollDocument) return
            bridge.postMessage({ ...message, scrollDocument })
        },
    }
}

let pageTurnPresentationSequence = 0
export function beginPageTurnPresentation(y, renderer) {
    const bridge = nativeEBookSlideBridge()
    if (!bridge) return null
    const id = String(++pageTurnPresentationSequence)
    const post = (phase, displacement, fingerY) => {
        try {
            const offset = renderer?.pageDragPresentationOffset?.(displacement) ?? displacement
            bridge.postMessage({ id, phase, displacement: offset,
                y: fingerY / (globalThis.innerHeight || 1) })
        } catch {}
    }
    post('begin', 0, y)
    return post
}

// Use the final 100 ms of the contact. A pause at release removes the
// velocity bonus, and a flick back toward the origin can cancel a long pull.
export function recordPageDrag(state, event, touch) {
    const now = event.timeStamp
    const samples = state.samples
    while (samples.length && now - samples[0].time > 100) samples.shift()
    const first = samples[0]
    samples.push({ time: now, x: touch.screenX })
    return first ? (touch.screenX - first.x) / Math.max(8, now - first.time) / state.width : 0
}

export function pageDragCommits(state, event, touch) {
    const dx = touch.screenX - state.startX
    if (Math.abs(dx) <= Math.abs(touch.screenY - state.startY)) return false
    const progress = Math.abs(dx) / state.width
    const speed = Math.sign(dx) * recordPageDrag(state, event, touch)
    return speed > -0.0009 && (progress >= 0.5 || (speed >= 0.0009 && progress >= 0.08))
}

export const PAGE_TURN_MOVEMENT_DISPOSITION = Object.freeze({
    moved: 'moved',
    noMove: 'no-move',
    notOwned: 'not-owned',
    unknown: 'unknown',
})

const validDispositions = new Set(Object.values(PAGE_TURN_MOVEMENT_DISPOSITION))
const validDisposition = value => validDispositions.has(value)

export const pageTurnMovementDisposition = result => {
    const explicitDisposition = result?.movementDisposition
    if (validDisposition(explicitDisposition)) return explicitDisposition
    if (result === true || result?.moved === true) {
        return PAGE_TURN_MOVEMENT_DISPOSITION.moved
    }
    if (result === false || result?.authoritativeNoMove === true) {
        return PAGE_TURN_MOVEMENT_DISPOSITION.noMove
    }
    if (result?.ignored === true || result?.superseded === true) {
        return PAGE_TURN_MOVEMENT_DISPOSITION.notOwned
    }
    return PAGE_TURN_MOVEMENT_DISPOSITION.unknown
}

export const observedPageTurnMovementDisposition = ({
    moveResult,
    immediatePositionChanged = null,
    settledPositionChanged = null,
} = {}) => {
    const receiptDisposition = pageTurnMovementDisposition(moveResult)
    if (receiptDisposition !== PAGE_TURN_MOVEMENT_DISPOSITION.unknown) {
        return receiptDisposition
    }
    return immediatePositionChanged === true || settledPositionChanged === true
        ? PAGE_TURN_MOVEMENT_DISPOSITION.moved
        : PAGE_TURN_MOVEMENT_DISPOSITION.unknown
}
