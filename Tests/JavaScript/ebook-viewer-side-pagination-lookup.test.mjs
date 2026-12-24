import assert from 'node:assert/strict'
import fs from 'node:fs'
import path from 'node:path'
import test from 'node:test'
import vm from 'node:vm'
import { fileURLToPath } from 'node:url'

const __dirname = path.dirname(fileURLToPath(import.meta.url))
const foliateDir = path.resolve(
    __dirname,
    '../../Sources/LakeOfFireReader/Resources/Resources/foliate-js'
)
const viewerSource = fs.readFileSync(path.join(foliateDir, 'ebook-viewer.js'), 'utf8')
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

    const context = {
        Date: FakeDate,
        Number,
        Math,
        console,
        globalThis: null,
        document: {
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
        },
        isCompactNavigationSheetSidePaginationDisabled: () => false,
    }
    context.globalThis = context

    const helperStart = viewerSource.indexOf('const isLookupSidePaginationSuppressed =')
    const helperEnd = viewerSource.indexOf('const normalizeChromeInsetCSSValue =', helperStart)
    assert.ok(helperStart >= 0 && helperEnd > helperStart, 'isLookupSidePaginationSuppressed block must exist')

    const handlersStart = viewerSource.indexOf('const runSideButtonPageTurn =')
    const handlersEnd = viewerSource.indexOf('// Side-nav opacity wiring', handlersStart)
    assert.ok(handlersStart >= 0 && handlersEnd > handlersStart, 'side-nav handlers block must exist')

    const host = {
        view: {
            renderer: { pageTurnPreviewActive: false },
            goLeft: async opts => { calls.push({ method: 'goLeft', opts }); return true },
            goRight: async opts => { calls.push({ method: 'goRight', opts }); return true },
        },
        '#listen': (el, type, fn) => el.addEventListener(type, fn),
        '#usesSlidePageTurns': () => true,
        '#fadeSideNavChevronAfterFullOpacity': () => {},
        '#runPageTurn': async ({ move }) => await move(),
    }

    const adaptedHandlers = viewerSource
        .slice(handlersStart, handlersEnd)
        .replaceAll('this.#listen', 'host["#listen"]')
        .replaceAll('this.#usesSlidePageTurns', 'host["#usesSlidePageTurns"]')
        .replaceAll('this.#fadeSideNavChevronAfterFullOpacity', 'host["#fadeSideNavChevronAfterFullOpacity"]')
        .replaceAll('this.#runPageTurn', 'host["#runPageTurn"]')
        .replaceAll('this.view', 'host.view')

    vm.runInNewContext(
        `${viewerSource.slice(helperStart, helperEnd)}\n${adaptedHandlers}\nthis.isLookupSidePaginationSuppressed = isLookupSidePaginationSuppressed;`,
        { ...context, host }
    )
    const isSuppressed = vm.runInNewContext(
        `${viewerSource.slice(helperStart, helperEnd)}\nisLookupSidePaginationSuppressed`,
        context
    )

    return {
        leftBtn,
        rightBtn,
        document: context.document,
        attrs,
        dataset,
        calls,
        context,
        isSuppressed,
        advance(ms) { fakeNow += ms },
    }
}

test('isLookupSidePaginationSuppressed honors body attributes, dataset flags, and cooldown window', () => {
    const h = createSideButtonHarness()
    assert.equal(h.isSuppressed(), false)

    h.dataset.mnbEbookLookupPresented = 'true'
    assert.equal(h.isSuppressed(), true)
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

    h.context.__manabiSuppressSidePaginationUntilMs = 10_350
    assert.equal(h.isSuppressed(), true)
    h.advance(349)
    assert.equal(h.isSuppressed(), true)
    h.advance(1)
    assert.equal(h.isSuppressed(), false)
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
    h.context.__manabiSuppressSidePaginationUntilMs = 10_350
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
    h.context.__manabiSuppressSidePaginationUntilMs = 0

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
    assert.deepEqual(JSON.parse(JSON.stringify(h.calls)), [
        { method: 'goRight', opts: { ignoreIfNavigationInFlight: true, isSideButton: true } },
    ])
})

test('document capture listener stamps cooldown when hidden side button misses touchstart during lookup', async () => {
    const h = createSideButtonHarness()
    h.dataset.mnbEbookLookupPresented = 'true'

    // Side button was display:none so touchstart/touchend only reached document.
    await h.document.dispatch('touchstart')
    await h.document.dispatch('touchend')
    assert.equal(h.context.__manabiSuppressSidePaginationUntilMs, 10_700)

    // Lookup closes and button reappears; trailing synthetic click within 700ms is suppressed.
    delete h.dataset.mnbEbookLookupPresented
    h.advance(450)
    await h.rightBtn.dispatch('click')
    assert.equal(h.calls.length, 0)

    // After the 700ms cooldown expires, a fresh tap triggers pagination normally.
    h.advance(300)
    await h.rightBtn.dispatch('click')
    assert.deepEqual(JSON.parse(JSON.stringify(h.calls)), [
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

test('ebook-viewer.bundle.html hides and disables pointer events on side nav buttons during ebook lookup', () => {
    assert.match(
        bundleHtml,
        /body\[data-mnb-ebook-lookup-presented="true"\]\s+#btn-scroll-left,[\s\S]*?body\[data-mnb-ebook-lookup-presented="true"\]\s+#btn-scroll-right\s*\{[^}]*display:\s*none\s*!important;[^}]*pointer-events:\s*none\s*!important;/
    )
})
