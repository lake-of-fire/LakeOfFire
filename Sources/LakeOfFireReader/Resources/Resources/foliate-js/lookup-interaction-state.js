export const DEFAULT_LOOKUP_PAGINATION_COOLDOWN_MS = 700

export const isLookupPresented = (body) =>
    body?.getAttribute?.('data-mnb-ebook-lookup-presented') === 'true'
    || body?.dataset?.mnbEbookLookupPresented === 'true'
    || body?.getAttribute?.('data-mnb-lookup-popover-presented') === 'true'
    || body?.dataset?.mnbLookupPopoverPresented === 'true'

export const isLookupPaginationSuppressed = ({
    body,
    target = globalThis,
    nowMs = Date.now(),
} = {}) => {
    const resolvedBody = body === undefined ? target?.document?.body : body
    if (isLookupPresented(resolvedBody)) {
        return true
    }
    const suppressUntil = target?.__manabiSuppressSidePaginationUntilMs
    return typeof suppressUntil === 'number' && Number.isFinite(suppressUntil) && nowMs < suppressUntil
}

export const extendLookupPaginationSuppression = (
    durationMs = DEFAULT_LOOKUP_PAGINATION_COOLDOWN_MS,
    {
        target = globalThis,
        nowMs = Date.now(),
    } = {},
) => {
    if (!target) return 0
    const safeDuration = typeof durationMs === 'number' && Number.isFinite(durationMs) && durationMs > 0
        ? durationMs
        : DEFAULT_LOOKUP_PAGINATION_COOLDOWN_MS
    const current = typeof target.__manabiSuppressSidePaginationUntilMs === 'number'
        && Number.isFinite(target.__manabiSuppressSidePaginationUntilMs)
        ? target.__manabiSuppressSidePaginationUntilMs
        : 0
    const next = Math.max(current, nowMs + safeDuration)
    target.__manabiSuppressSidePaginationUntilMs = next
    return next
}

export const setLookupPresentationState = ({
    presented = false,
    isEBook = false,
    suppressCooldownMs = DEFAULT_LOOKUP_PAGINATION_COOLDOWN_MS,
    document,
    target = globalThis,
    nowMs = Date.now(),
} = {}) => {
    const isPresented = presented === true || presented === 'true'
    const resolvedDocument = document === undefined ? target?.document : document
    const body = resolvedDocument?.body
    const wasPresented = isLookupPresented(body)
    const reader = target?.reader
    if (isEBook) {
        if (isPresented) {
            if (body?.dataset) {
                delete body.dataset.mnbLookupPopoverPresented
                body.dataset.mnbEbookLookupPresented = 'true'
            }
            try {
                reader?.view?.renderer?.cancelPageGesturesForLookup?.()
            } catch (_) {}
            try {
                reader?.navHUD?._postNativeOverlayState?.('lookupPopoverPresented')
            } catch (_) {}
        } else {
            if (wasPresented) {
                extendLookupPaginationSuppression(suppressCooldownMs, { target, nowMs })
            }
            if (body?.dataset) {
                delete body.dataset.mnbLookupPopoverPresented
                delete body.dataset.mnbEbookLookupPresented
            }
            try {
                reader?.navHUD?._postNativeOverlayState?.('lookupPopoverDismissed')
            } catch (_) {}
            try {
                reader?.notifyNativeSlideStateReady?.('lookupPopoverDismissed')
            } catch (_) {}
        }
    } else {
        if (!isPresented && wasPresented) {
            extendLookupPaginationSuppression(suppressCooldownMs, { target, nowMs })
        }
        if (body?.dataset) {
            body.dataset.mnbLookupPopoverPresented = isPresented ? 'true' : 'false'
        }
        try {
            reader?.navHUD?.refreshAuxiliaryLayout?.()
        } catch (_) {}
    }
    return isPresented
}

export const resetLookupInteractionState = (target = globalThis) => {
    if (!target) return false
    target.__manabiSuppressSidePaginationUntilMs = 0
    target.__manabiLastSideButtonTouchSuppressed = null
    target.__manabiLastSideButtonTouchActivation = null
    return true
}
