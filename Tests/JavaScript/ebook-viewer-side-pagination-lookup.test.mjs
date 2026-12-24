import assert from 'node:assert/strict'
import fs from 'node:fs'
import path from 'node:path'
import test from 'node:test'
import { fileURLToPath } from 'node:url'

import {
    DEFAULT_LOOKUP_PAGINATION_COOLDOWN_MS,
    extendLookupPaginationSuppression,
    isLookupPaginationSuppressed,
    isLookupPresented,
    resetLookupInteractionState,
    setLookupPresentationState,
} from '../../Sources/LakeOfFireReader/Resources/Resources/foliate-js/lookup-interaction-state.js'
import { bindSideNavPagination } from '../../Sources/LakeOfFireReader/Resources/Resources/foliate-js/side-nav-pagination.js'

const __dirname = path.dirname(fileURLToPath(import.meta.url))
const foliateDir = path.resolve(
    __dirname,
    '../../Sources/LakeOfFireReader/Resources/Resources/foliate-js'
)
const bundleHtml = fs.readFileSync(path.join(foliateDir, 'ebook-viewer.bundle.html'), 'utf8')

function createSideButtonHarness() {
    const makeButton = id => {
        const listeners = new Map()
        const classes = new Set()
        return {
            id,
            disabled: false,
            classList: {
                add: cls => classes.add(cls),
                remove: cls => classes.delete(cls),
                contains: cls => classes.has(cls),
            },
            addEventListener(type, fn) {
                if (!listeners.has(type)) listeners.set(type, [])
                listeners.get(type).push(fn)
            },
            async dispatch(type, event = {}) {
                const payload = {
                    preventDefaultCalled: false,
                    preventDefault() { this.preventDefaultCalled = true },
                    ...event,
                }
                for (const fn of listeners.get(type) ?? []) {
                    await fn(payload)
                }
                return payload
            },
        }
    }

    const leftBtn = makeButton('btn-scroll-left')
    const rightBtn = makeButton('btn-scroll-right')
    const docListeners = new Map()
    const attrs = new Map()
    const dataset = {}
    const calls = []
    let fakeNow = 10_000

    class FakeDate {
        static now() { return fakeNow }
    }

    const document = {
        body: {
            dataset,
            getAttribute: name => attrs.get(name) ?? null,
        },
        addEventListener(type, fn) {
            if (!docListeners.has(type)) docListeners.set(type, [])
            docListeners.get(type).push(fn)
        },
        async dispatch(type, event = {}) {
            if (type === 'mousedown' || type === 'mouseup') event = { button: 0, ...event }
            for (const fn of docListeners.get(type) ?? []) {
                await fn(event)
            }
        },
        getElementById: id => id === 'btn-scroll-left' ? leftBtn : (id === 'btn-scroll-right' ? rightBtn : null),
        querySelectorAll: selector => selector === '.side-nav' ? [leftBtn, rightBtn] : [],
    }

    const env = {
        Date: FakeDate,
        document,
    }

    bindSideNavPagination({
        document,
        env,
        listen: (el, type, fn) => el.addEventListener(type, fn),
        isCompactNavigationSheetDisabled: () => false,
        usesSlidePageTurns: () => true,
        isPageTurnPreviewActive: () => false,
        fadeSideNavChevronAfterFullOpacity: () => {},
        runPageTurn: async ({ move }) => await move(),
        goLeft: async opts => { calls.push({ method: 'goLeft', opts }); return true },
        goRight: async opts => { calls.push({ method: 'goRight', opts }); return true },
    })

    return {
        leftBtn,
        rightBtn,
        document,
        attrs,
        dataset,
        calls,
        env,
        isSuppressed: () => isLookupPaginationSuppressed({
            body: document.body,
            target: env,
            nowMs: FakeDate.now(),
        }),
        advance(ms) { fakeNow += ms },
    }
}

test('isLookupPaginationSuppressed honors body attributes, dataset flags, and cooldown window', () => {
    const h = createSideButtonHarness()
    assert.equal(h.isSuppressed(), false)
    assert.equal(isLookupPresented(h.document.body), false)

    h.dataset.mnbEbookLookupPresented = 'true'
    assert.equal(h.isSuppressed(), true)
    assert.equal(isLookupPresented(h.document.body), true)
    delete h.dataset.mnbEbookLookupPresented
    assert.equal(h.isSuppressed(), false)

    h.attrs.set('data-mnb-ebook-lookup-presented', 'true')
    assert.equal(h.isSuppressed(), true)
    h.attrs.delete('data-mnb-ebook-lookup-presented')

    h.dataset.mnbLookupPopoverPresented = 'true'
    assert.equal(h.isSuppressed(), true)
    delete h.dataset.mnbLookupPopoverPresented

    h.attrs.set('data-mnb-lookup-popover-presented', 'true')
    assert.equal(h.isSuppressed(), true)
    h.attrs.delete('data-mnb-lookup-popover-presented')

    h.env.__manabiSuppressSidePaginationUntilMs = 10_350
    assert.equal(h.isSuppressed(), true)
    h.advance(349)
    assert.equal(h.isSuppressed(), true)
    h.advance(1)
    assert.equal(h.isSuppressed(), false)
})

test('setLookupPresentationState manages ebook and web flags, cooldown ordering, and isolated callbacks', () => {
    const events = []
    const dataset = { mnbLookupPopoverPresented: 'true' }
    const target = {
        document: { body: { dataset } },
        reader: {
            view: {
                renderer: {
                    cancelPageGesturesForLookup() {
                        events.push({ type: 'cancelGestures' })
                    },
                },
            },
            navHUD: {
                _postNativeOverlayState(reason) {
                    events.push({
                        type: 'overlay',
                        reason,
                        ebookFlag: dataset.mnbEbookLookupPresented,
                        suppressUntil: target.__manabiSuppressSidePaginationUntilMs,
                    })
                    if (reason === 'lookupPopoverDismissed') {
                        throw new Error('overlay boom')
                    }
                },
                refreshAuxiliaryLayout() {
                    events.push({ type: 'aux', webFlag: dataset.mnbLookupPopoverPresented })
                },
            },
            notifyNativeSlideStateReady(reason) {
                events.push({
                    type: 'slideReady',
                    reason,
                    ebookFlag: dataset.mnbEbookLookupPresented,
                    suppressUntil: target.__manabiSuppressSidePaginationUntilMs,
                })
            },
        },
    }

    // Dismissing when nothing was presented must NOT stamp a cooldown.
    const emptyTarget = { document: { body: { dataset: {} } } }
    assert.equal(setLookupPresentationState({
        presented: false,
        isEBook: true,
        target: emptyTarget,
        nowMs: 1_500,
    }), false)
    assert.equal(emptyTarget.__manabiSuppressSidePaginationUntilMs, undefined)
    assert.equal(setLookupPresentationState({
        presented: false,
        isEBook: false,
        target: emptyTarget,
        nowMs: 1_500,
    }), false)
    assert.equal(emptyTarget.__manabiSuppressSidePaginationUntilMs, undefined)

    assert.equal(setLookupPresentationState({
        presented: true,
        isEBook: true,
        target,
        nowMs: 2_000,
    }), true)
    assert.equal(dataset.mnbEbookLookupPresented, 'true')
    assert.equal('mnbLookupPopoverPresented' in dataset, false)

    assert.equal(setLookupPresentationState({
        presented: false,
        isEBook: true,
        target,
        nowMs: 2_500,
    }), false)
    assert.equal('mnbEbookLookupPresented' in dataset, false)
    assert.equal('mnbLookupPopoverPresented' in dataset, false)
    assert.equal(target.__manabiSuppressSidePaginationUntilMs, 2_500 + DEFAULT_LOOKUP_PAGINATION_COOLDOWN_MS)
    assert.deepEqual(events.map(e => `${e.type}:${e.reason ?? ''}`), [
        'cancelGestures:',
        'overlay:lookupPopoverPresented',
        'overlay:lookupPopoverDismissed',
        'slideReady:lookupPopoverDismissed',
    ])
    assert.equal(events[2].suppressUntil, 2_500 + DEFAULT_LOOKUP_PAGINATION_COOLDOWN_MS)
    assert.equal(events[2].ebookFlag, undefined)
    assert.equal(events[3].suppressUntil, 2_500 + DEFAULT_LOOKUP_PAGINATION_COOLDOWN_MS)

    // Non-ebook presentation and dismissal.
    setLookupPresentationState({ presented: true, isEBook: false, target, nowMs: 3_000 })
    assert.equal(dataset.mnbLookupPopoverPresented, 'true')
    setLookupPresentationState({ presented: false, isEBook: false, suppressCooldownMs: 900, target, nowMs: 3_100 })
    assert.equal(dataset.mnbLookupPopoverPresented, 'false')
    assert.equal(target.__manabiSuppressSidePaginationUntilMs, 4_000)

    // Extending cooldown never shrinks an existing later deadline.
    assert.equal(extendLookupPaginationSuppression(200, { target, nowMs: 3_200 }), 4_000)
    assert.equal(extendLookupPaginationSuppression(200, { target, nowMs: 3_900 }), 4_100)

    target.__manabiLastSideButtonTouchSuppressed = { side: 'left', timestamp: 3_900 }
    target.__manabiLastSideButtonTouchActivation = { side: 'right', timestamp: 3_950 }
    assert.equal(resetLookupInteractionState(target), true)
    assert.equal(target.__manabiSuppressSidePaginationUntilMs, 0)
    assert.equal(target.__manabiLastSideButtonTouchSuppressed, null)
    assert.equal(target.__manabiLastSideButtonTouchActivation, null)
    assert.equal(resetLookupInteractionState(null), false)
})

test('side-button touchstart/touchend/click are suppressed while lookup is open and during cooldown', async () => {
    const h = createSideButtonHarness()
    h.dataset.mnbEbookLookupPresented = 'true'

    await h.rightBtn.dispatch('touchstart', { touches: [{ clientX: 360, clientY: 400 }] })
    await h.rightBtn.dispatch('touchend', { changedTouches: [{ clientX: 360, clientY: 400 }] })
    await h.rightBtn.dispatch('click')
    assert.equal(h.calls.length, 0)

    // Lookup closes, but cooldown window is active.
    delete h.dataset.mnbEbookLookupPresented
    h.env.__manabiSuppressSidePaginationUntilMs = 10_350
    h.advance(100)
    await h.leftBtn.dispatch('touchstart', { touches: [{ clientX: 20, clientY: 400 }] })
    await h.leftBtn.dispatch('touchend', { changedTouches: [{ clientX: 20, clientY: 400 }] })
    await h.leftBtn.dispatch('click')
    assert.equal(h.calls.length, 0)
})

test('a touch started during lookup suppresses touchend and trailing click even after lookup closes', async () => {
    const h = createSideButtonHarness()
    h.dataset.mnbEbookLookupPresented = 'true'

    await h.rightBtn.dispatch('touchstart', { touches: [{ clientX: 360, clientY: 400 }] })
    // Native dismisses lookup before touchend arrives, with no remaining cooldown.
    delete h.dataset.mnbEbookLookupPresented
    h.env.__manabiSuppressSidePaginationUntilMs = 0

    const endEvent = await h.rightBtn.dispatch('touchend', { changedTouches: [{ clientX: 360, clientY: 400 }] })
    assert.equal(endEvent.preventDefaultCalled, true)
    assert.equal(h.calls.length, 0)

    // Trailing synthetic click within 700ms is also suppressed.
    h.advance(200)
    await h.rightBtn.dispatch('click')
    assert.equal(h.calls.length, 0)

    // After the 700ms window expires, a fresh tap works and tags isSideButton: true.
    h.advance(600)
    await h.rightBtn.dispatch('touchstart', { touches: [{ clientX: 360, clientY: 400 }] })
    await h.rightBtn.dispatch('touchend', { changedTouches: [{ clientX: 360, clientY: 400 }] })
    assert.deepEqual(h.calls, [
        { method: 'goRight', opts: { ignoreIfNavigationInFlight: true, isSideButton: true } },
    ])
})

test('document capture listener stamps cooldown when hidden side button misses touchstart during lookup', async () => {
    const h = createSideButtonHarness()
    h.dataset.mnbEbookLookupPresented = 'true'

    // Side button was display:none so touchstart/touchend only reached document.
    await h.document.dispatch('touchstart')
    await h.document.dispatch('touchend')
    assert.equal(h.env.__manabiSuppressSidePaginationUntilMs, 10_700)

    // Lookup closes and button reappears; trailing synthetic click within 700ms is suppressed.
    delete h.dataset.mnbEbookLookupPresented
    h.advance(450)
    await h.rightBtn.dispatch('click')
    assert.equal(h.calls.length, 0)

    // After the 700ms cooldown expires, a fresh tap triggers pagination normally.
    h.advance(300)
    await h.rightBtn.dispatch('click')
    assert.deepEqual(h.calls, [
        { method: 'goRight', opts: { ignoreIfNavigationInFlight: true, isSideButton: true } },
    ])
})

test('retrying a page turn during cooldown does not continuously postpone pagination', async () => {
    const h = createSideButtonHarness()
    h.dataset.mnbEbookLookupPresented = 'true'
    await h.document.dispatch('mousedown')
    delete h.dataset.mnbEbookLookupPresented
    h.advance(500)
    await h.document.dispatch('mousedown')
    await h.leftBtn.dispatch('click')
    assert.equal(h.calls.length, 0)
    h.advance(200)
    await h.document.dispatch('mousedown')
    await h.leftBtn.dispatch('click')
    assert.deepEqual(h.calls.map(call => call.method), ['goLeft'])
})

test('a second finger outside the original side button cancels the entire tap', async () => {
    for (const releaseFirst of [true, false]) {
        const h = createSideButtonHarness()
        const left = { clientX: 10, clientY: 400 }
        const right = { clientX: 360, clientY: 400 }
        await h.document.dispatch('touchstart', { touches: [left] })
        await h.leftBtn.dispatch('touchstart', { touches: [left] })
        await h.document.dispatch('touchstart', { touches: [left, right] })
        await h.rightBtn.dispatch('touchstart', { touches: [left, right] })
        const fingers = [[h.leftBtn, left], [h.rightBtn, right]]
        if (!releaseFirst) fingers.reverse()
        for (const [i, [button, point]] of fingers.entries()) {
            const event = { touches: i ? [] : [fingers[1][1]], changedTouches: [point] }
            await h.document.dispatch('touchend', event)
            await button.dispatch('touchend', event)
        }
        assert.equal(h.calls.length, 0)
        await h.document.dispatch('touchstart', { touches: [left] })
        await h.leftBtn.dispatch('touchstart', { touches: [left] })
        await h.leftBtn.dispatch('touchend', { touches: [], changedTouches: [left] })
        assert.equal(h.calls.length, 1)
    }
})

test('only an eligible single touch can activate a side button on release', async () => {
    const h = createSideButtonHarness()
    const point = { clientX: 360, clientY: 400 }
    h.rightBtn.disabled = true
    await h.rightBtn.dispatch('touchstart', { touches: [point] })
    h.rightBtn.disabled = false
    await h.rightBtn.dispatch('touchend', { changedTouches: [point] })
    assert.equal(h.calls.length, 0, 'the button was disabled when contact began')

    await h.rightBtn.dispatch('touchstart', { touches: [point] })
    await h.rightBtn.dispatch('touchstart', { touches: [point, point] })
    await h.rightBtn.dispatch('touchend', { touches: [point], changedTouches: [point] })
    await h.rightBtn.dispatch('touchend', { touches: [], changedTouches: [point] })
    assert.equal(h.calls.length, 0, 'lifting the last finger of a pinch is not a tap')

    await h.leftBtn.dispatch('touchstart', { touches: [point] })
    await h.leftBtn.dispatch('touchend', { changedTouches: [point] })
    assert.deepEqual(h.calls.map(call => call.method), ['goLeft'])
})

test('holding the mouse to dismiss a lookup suppresses the ensuing click', async () => {
    const h = createSideButtonHarness()
    h.dataset.mnbEbookLookupPresented = 'true'
    await h.document.dispatch('mousedown', { button: 0 })
    delete h.dataset.mnbEbookLookupPresented
    h.advance(950)
    await h.document.dispatch('mouseup', { button: 0 })
    await h.leftBtn.dispatch('click')
    assert.equal(h.calls.length, 0)
    h.advance(700)
    await h.leftBtn.dispatch('click')
    assert.deepEqual(h.calls.map(call => call.method), ['goLeft'])
})

test('release of a long dismissal touch still protects against the trailing click', async () => {
    const h = createSideButtonHarness()
    h.dataset.mnbEbookLookupPresented = 'true'
    await h.document.dispatch('touchstart')
    delete h.dataset.mnbEbookLookupPresented
    h.advance(900)
    await h.document.dispatch('touchend')
    await h.rightBtn.dispatch('click')
    assert.equal(h.calls.length, 0)
    h.advance(700)
    await h.rightBtn.dispatch('click')
    assert.deepEqual(h.calls.map(call => call.method), ['goRight'])
})

test('taps during post-dismissal cooldown do not extend the suppression deadline infinitely', async () => {
    const h = createSideButtonHarness()
    h.dataset.mnbEbookLookupPresented = 'true'
    await h.document.dispatch('touchstart')
    assert.equal(h.env.__manabiSuppressSidePaginationUntilMs, 10_700)

    // Lookup closes; rapid tap at t=500ms is suppressed and must NOT push deadline past t=700ms.
    delete h.dataset.mnbEbookLookupPresented
    h.advance(500)
    await h.document.dispatch('touchstart')
    await h.rightBtn.dispatch('click')
    assert.equal(h.env.__manabiSuppressSidePaginationUntilMs, 10_700)
    assert.equal(h.calls.length, 0)

    // At t=750ms, cooldown has expired and pagination works normally.
    h.advance(250)
    await h.rightBtn.dispatch('click')
    assert.equal(h.calls.length, 1)
    assert.equal(h.calls[0].method, 'goRight')
})

test('document touchcancel clears sticky multiTouch state for the next single-finger tap', async () => {
    const h = createSideButtonHarness()
    const left = { clientX: 10, clientY: 400 }
    const right = { clientX: 360, clientY: 400 }
    await h.document.dispatch('touchstart', { touches: [left, right] })
    await h.document.dispatch('touchcancel')
    await h.document.dispatch('touchstart', { touches: [left] })
    await h.leftBtn.dispatch('touchstart', { touches: [left] })
    await h.leftBtn.dispatch('touchend', { touches: [], changedTouches: [left] })
    assert.deepEqual(h.calls.map(call => call.method), ['goLeft'])
})

test('ebook-viewer.bundle.html hides and disables pointer events on side nav buttons during ebook lookup', () => {
    assert.match(
        bundleHtml,
        /body\[data-mnb-ebook-lookup-presented="true"\]\s+#btn-scroll-left,[\s\S]*?body\[data-mnb-ebook-lookup-presented="true"\]\s+#btn-scroll-right\s*\{[^}]*display:\s*none\s*!important;[^}]*pointer-events:\s*none\s*!important;/
    )
})
