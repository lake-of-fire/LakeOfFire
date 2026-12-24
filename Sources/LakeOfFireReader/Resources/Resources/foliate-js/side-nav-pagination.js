import {
    DEFAULT_LOOKUP_PAGINATION_COOLDOWN_MS,
    extendLookupPaginationSuppression,
    isLookupPaginationSuppressed,
    isLookupPresented,
} from './lookup-interaction-state.js'

const nowFromEnv = (env) => {
    const dateCtor = env?.Date ?? Date
    return dateCtor.now()
}

export const bindSideNavPagination = ({
    document,
    env = globalThis,
    listen,
    isCompactNavigationSheetDisabled,
    usesSlidePageTurns,
    isPageTurnPreviewActive,
    fadeSideNavChevronAfterFullOpacity,
    runPageTurn,
    goLeft,
    goRight,
    cooldownMs = DEFAULT_LOOKUP_PAGINATION_COOLDOWN_MS,
}) => {
    const isSuppressed = (nowMs = nowFromEnv(env)) =>
        isLookupPaginationSuppressed({
            body: document?.body,
            target: env,
            nowMs,
        })

    const isRecentSideTouch = (side, nowMs) =>
        (env?.__manabiLastSideButtonTouchSuppressed?.side === side
            && nowMs - env.__manabiLastSideButtonTouchSuppressed.timestamp < cooldownMs)
        || (env?.__manabiLastSideButtonTouchActivation?.side === side
            && nowMs - env.__manabiLastSideButtonTouchActivation.timestamp < cooldownMs)

    const runSideButtonPageTurn = async (side, method, button, eventType) => {
        const compactDisabled = isCompactNavigationSheetDisabled()
        if (button?.disabled || compactDisabled || isSuppressed()) {
            return
        }
        if (!usesSlidePageTurns() && (side === 'left' || side === 'right')) {
            fadeSideNavChevronAfterFullOpacity(side)
        }
        await runPageTurn({
            stage: 'pageTurn.sideButton',
            markInputSource: `pageTurn.sideButton.${eventType ?? 'unknown'}`,
            ignoreIfRendererNavigationInFlight: true,
            details: {
                side,
                method,
                eventType,
            },
            move: async () => method === 'goLeft'
                ? await goLeft({ ignoreIfNavigationInFlight: true, isSideButton: true })
                : await goRight({ ignoreIfNavigationInFlight: true, isSideButton: true }),
        })
    }

    const leftSideBtn = document.getElementById('btn-scroll-left')
    listen(leftSideBtn, 'click', async () => {
        const now = nowFromEnv(env)
        if (isSuppressed(now) || isRecentSideTouch('left', now)) {
            return
        }
        await runSideButtonPageTurn('left', 'goLeft', leftSideBtn, 'click')
    })

    const rightSideBtn = document.getElementById('btn-scroll-right')
    listen(rightSideBtn, 'click', async () => {
        const now = nowFromEnv(env)
        if (isSuppressed(now) || isRecentSideTouch('right', now)) {
            return
        }
        await runSideButtonPageTurn('right', 'goRight', rightSideBtn, 'click')
    })

    // Immediate tap feedback for side-nav chevrons on iOS/touch.
    // In Slide mode, drags starting on the edge strip hand off to
    // LayeredPageTurnController instead of triggering a side-button tap turn.
    let multiTouch = false
    document.querySelectorAll('.side-nav').forEach(nav => {
        let touchOrigin = null
        let touchDragged = false
        let touchSuppressedByLookup = false
        const side = nav.id === 'btn-scroll-left' ? 'left' : (nav.id === 'btn-scroll-right' ? 'right' : null)
        listen(nav, 'touchstart', (event) => {
            if (isSuppressed()) {
                touchSuppressedByLookup = true
                touchOrigin = null
                touchDragged = false
                if (side) {
                    env.__manabiLastSideButtonTouchSuppressed = {
                        side,
                        timestamp: nowFromEnv(env),
                    }
                }
                return
            }
            touchSuppressedByLookup = false
            if (nav.disabled || isCompactNavigationSheetDisabled()) {
                touchOrigin = null
                touchDragged = false
                return
            }
            const touch = event.touches?.length === 1 ? event.touches[0] : null
            touchOrigin = touch ? { x: touch.clientX, y: touch.clientY } : null
            touchDragged = event.touches?.length > 1
            if (!usesSlidePageTurns()) {
                nav.classList.add('pressed')
            }
        }, {
            passive: true,
        })
        listen(nav, 'touchmove', (event) => {
            if (!touchOrigin || touchDragged) return
            const touch = event.touches?.[0]
            if (!touch || event.touches.length !== 1
                || Math.hypot(touch.clientX - touchOrigin.x, touch.clientY - touchOrigin.y) >= 4) {
                touchDragged = true
                nav.classList.remove('pressed')
            }
        }, {
            passive: true,
        })
        listen(nav, 'touchend', (event) => {
            nav.classList.remove('pressed')
            const endTouch = event.changedTouches?.[0]
            const movedOnEnd = !!(touchOrigin && endTouch
                && Math.hypot(endTouch.clientX - touchOrigin.x, endTouch.clientY - touchOrigin.y) >= 4)
            const hadSingleTouch = touchOrigin !== null && !multiTouch && !event.touches?.length
            const wasDragged = touchDragged || movedOnEnd
            const suppressedByLookup = touchSuppressedByLookup || isSuppressed()
            touchOrigin = null
            touchDragged = false
            touchSuppressedByLookup = false
            if (suppressedByLookup) {
                event.preventDefault?.()
                if (side) {
                    env.__manabiLastSideButtonTouchSuppressed = {
                        side,
                        timestamp: nowFromEnv(env),
                    }
                }
                return
            }
            // A disabled start or a second finger invalidates the entire tap,
            // even if the button becomes enabled before the last release.
            if (!hadSingleTouch) {
                event.preventDefault?.()
                return
            }
            if (wasDragged || isPageTurnPreviewActive()) return
            if (nav.disabled || isCompactNavigationSheetDisabled()) return
            const method = side === 'left' ? 'goLeft' : (side === 'right' ? 'goRight' : null)
            if (side && method) {
                event.preventDefault?.()
                env.__manabiLastSideButtonTouchActivation = {
                    side,
                    timestamp: nowFromEnv(env),
                }
                runSideButtonPageTurn(side, method, nav, 'touchend').catch((error) => console.error(error))
            }
        })
        listen(nav, 'touchcancel', () => {
            nav.classList.remove('pressed')
            touchOrigin = null
            touchDragged = false
            touchSuppressedByLookup = false
        })
    })

    // The release may arrive after the lookup disappeared. Remember the
    // initiating gesture, without letting retries renew an existing cooldown.
    let dismissalTouch = false
    const recordLookupDismissalInteraction = () => {
        extendLookupPaginationSuppression(cooldownMs, { target: env, nowMs: nowFromEnv(env) })
    }
    const captureOptions = { capture: true, passive: true }
    listen(document, 'touchstart', (event) => {
        // A second finger may start on a different button or elsewhere in the document.
        multiTouch = event.touches?.length > 1
        if (event.touches?.length === 1) dismissalTouch = false
        if (isLookupPresented(document?.body)) {
            dismissalTouch = true
            recordLookupDismissalInteraction()
        }
    }, captureOptions)
    listen(document, 'touchend', (event) => {
        if (dismissalTouch || isLookupPresented(document?.body)) recordLookupDismissalInteraction()
        if (!event.touches?.length) dismissalTouch = false
    }, captureOptions)
    listen(document, 'touchcancel', () => {
        dismissalTouch = false
        multiTouch = false
    }, captureOptions)
    let dismissalMouseDown = false
    listen(document, 'mousedown', (event) => {
        if (event.button !== 0) return
        dismissalMouseDown = isLookupPresented(document?.body)
        if (dismissalMouseDown) recordLookupDismissalInteraction()
    }, captureOptions)
    listen(document, 'mouseup', (event) => {
        if (event.button !== 0) return
        if (dismissalMouseDown) recordLookupDismissalInteraction()
        dismissalMouseDown = false
    }, captureOptions)
}
