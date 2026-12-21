import assert from 'node:assert/strict'
import test from 'node:test'

class FakeClassList {
    add() {}
    remove() {}
    contains() { return false }
    toggle() {}
}

class FakeNode extends EventTarget {
    constructor() {
        super()
        this.listeners = new Map()
        this.style = { setProperty() {} }
        this.classList = new FakeClassList()
        this.children = []
        this.dataset = {}
        this.scrollLeft = 0
        this.scrollTop = 0
    }

    addEventListener(type, listener, options) {
        super.addEventListener(type, listener, options)
        const listeners = this.listeners.get(type) ?? new Set()
        listeners.add(listener)
        this.listeners.set(type, listeners)
    }
    removeEventListener(type, listener, options) {
        super.removeEventListener(type, listener, options)
        this.listeners.get(type)?.delete(listener)
    }
    listenerCount(type) { return this.listeners.get(type)?.size ?? 0 }

    append(...nodes) { this.children.push(...nodes) }
    appendChild(node) { this.children.push(node); return node }
    replaceChildren(...nodes) { this.children = [...nodes] }
    prepend(node) { this.children.unshift(node); return node }
    remove() {}
    querySelector() { return null }
    querySelectorAll() { return [] }
    getBoundingClientRect() {
        return { width: 800, height: 1000, top: 0, left: 0 }
    }
}

class FakeShadowRoot extends FakeNode {
    constructor() {
        super()
        this.nodes = new Map([
            ['top', new FakeNode()],
            ['container', new FakeNode()],
            ['header', new FakeNode()],
            ['footer', new FakeNode()],
        ])
    }

    set innerHTML(_value) {}
    getElementById(id) { return this.nodes.get(id) ?? null }
}

class FakeHTMLElement extends FakeNode {
    constructor() {
        super()
        this.attributes = new Map()
    }

    attachShadow() {
        this.shadowRoot = new FakeShadowRoot()
        return this.shadowRoot
    }
    setAttribute(name, value) { this.attributes.set(name, String(value)) }
    getAttribute(name) { return this.attributes.get(name) ?? null }
    hasAttribute(name) { return this.attributes.has(name) }
    removeAttribute(name) { this.attributes.delete(name) }
}

globalThis.NodeFilter = {
    SHOW_ELEMENT: 1,
    SHOW_TEXT: 4,
    SHOW_CDATA_SECTION: 8,
    FILTER_ACCEPT: 1,
    FILTER_REJECT: 2,
    FILTER_SKIP: 3,
}
globalThis.Range = class {}
globalThis.HTMLElement = FakeHTMLElement
const resizeObservers = []
globalThis.ResizeObserver = class {
    constructor(callback) {
        this.callback = callback
        this.observed = new Set()
        this.unobserved = []
        resizeObservers.push(this)
    }
    observe(target) { this.observed.add(target) }
    unobserve(target) {
        this.unobserved.push(target)
        this.observed.delete(target)
    }
    disconnect() { this.observed.clear() }
}
globalThis.IntersectionObserver = class {
    observe() {}
    unobserve() {}
    disconnect() {}
}
globalThis.MutationObserver = class {
    observe() {}
    disconnect() {}
}
globalThis.customElements = { define() {} }
globalThis.document = Object.assign(new EventTarget(), {
    createElement: () => new FakeNode(),
    createRange: () => ({}),
    implementation: { createHTMLDocument: () => ({}) },
    documentElement: new FakeNode(),
    visibilityState: 'visible',
})
globalThis.window = globalThis
globalThis.getComputedStyle = () => ({
    getPropertyValue: () => '',
    direction: 'ltr',
    writingMode: 'horizontal-tb',
})
globalThis.requestAnimationFrame = callback =>
    setTimeout(() => callback(performance.now()), 0)
globalThis.cancelAnimationFrame = clearTimeout
globalThis.CSS = { escape: value => String(value) }

// A small loaded-document fixture lets the real paginator render and reanchor;
// dimensions are controlled, while loading, expansion and relocation stay real.
const makeLayoutNode = () => {
    const node = new FakeHTMLElement()
    const properties = new Map()
    node.style = {
        setProperty(name, value) { properties.set(name, String(value)) },
        getPropertyValue(name) { return properties.get(name) ?? '' },
        getPropertyPriority() { return '' },
        removeProperty(name) { properties.delete(name) },
    }
    node.isConnected = true
    node.clientWidth = 800
    node.clientHeight = 1000
    node.matches = () => false
    node.getElementsByTagName = () => []
    return node
}

const makeLayoutDocument = ({ contentRect = () => ({ width: 3200, height: 1000, left: 0, top: 0 }) } = {}) => {
    const doc = new EventTarget()
    doc.body = makeLayoutNode()
    doc.documentElement = makeLayoutNode()
    doc.body.setAttribute('data-mnb-writing-direction', 'horizontal')
    doc.location = { href: 'ebook://ebook/processed-section?subpath=current.xhtml' }
    doc.querySelector = () => null
    doc.querySelectorAll = () => []
    doc.getElementById = () => null
    doc.hasFocus = () => false
    doc.defaultView = { getComputedStyle: globalThis.getComputedStyle }
    doc.createRange = () => ({
        selectNodeContents() {},
        collapse() { this.collapsed = true },
        cloneRange() { return this },
        getBoundingClientRect: contentRect,
    })
    return doc
}

const {
    Paginator,
    manabiAnimate,
    manabiCommitPaginatorDocumentState,
    manabiRunAnimationFrameOperation,
} = await import(
    '../../Sources/LakeOfFireReader/Resources/Resources/foliate-js/paginator.js'
)

test('animation-frame operations reject instead of stranding their caller', async () => {
    const failure = new Error('frame operation failed')
    await assert.rejects(
        manabiRunAnimationFrameOperation(() => { throw failure }),
        failure
    )
})

const withProgressPaginator = async ({ doc, flow, nextDoc }, run) => {
    const documents = [doc, nextDoc ?? doc]
    let iframeIndex = 0
    const originalCreateElement = document.createElement
    const originalCreateRange = document.createRange
    document.createRange = doc.createRange
    document.createElement = name => {
        const node = makeLayoutNode()
        if (name === 'iframe') {
            node.contentDocument = documents[Math.min(iframeIndex++, documents.length - 1)]
            Object.defineProperty(node, 'src', {
                set() { setImmediate(() => node.dispatchEvent(new Event('load'))) },
            })
        }
        return node
    }
    const paginator = new Paginator()
    if (flow) paginator.setAttribute('flow', flow)
    const container = paginator.shadowRoot.nodes.get('container')
    container.clientWidth = 800
    container.clientHeight = 1000
    const resizeObserver = resizeObservers.at(-1)
    paginator.open({ dir: 'ltr', sections: [
        { id: 'current.xhtml', linear: 'yes', load: async () => 'current-document', unload() {} },
        ...(nextDoc ? [{ id: 'next.xhtml', linear: 'yes', load: async () => 'next-document', unload() {} }] : []),
    ] })
    try {
        await run(paginator, container, resizeObserver)
    } finally {
        paginator.destroy()
        document.createElement = originalCreateElement
        document.createRange = originalCreateRange
    }
}

test('paginator retains navigation receipts for empty columns and reports progress after measurement', { timeout: 5000 }, async () => {
    let width = 0
    const doc = makeLayoutDocument({ contentRect: () => ({ width, height: 1000, left: 0, top: 0 }) })
    await withProgressPaginator({ doc }, async (paginator, container, resizeObserver) => {
        const relocations = []
        paginator.addEventListener('relocate', event => relocations.push(event.detail))
        assert.equal(await paginator.goTo({ index: 0, anchor: 0 }, { relocationID: 'empty-column' }), true)
        const initial = relocations.find(detail => detail.relocationID === 'empty-column')
        assert.equal(initial?.index, 0)
        assert.equal(initial.reason, 'navigation')
        assert.equal(initial.progressUnavailable, true)
        assert.equal('fraction' in initial, false)
        assert.equal('size' in initial, false)

        width = 500
        const reanchored = new Promise(resolve => {
            paginator.addEventListener('relocate', event => resolve(event.detail), { once: true })
        })
        container.clientWidth = 600
        resizeObserver.callback([{ contentRect: { width: 600, height: 1000, top: 0, left: 0 } }])
        const measured = await reanchored
        assert.equal(measured.reason, 'anchor')
        assert.equal(measured.index, 0)
        assert.equal(measured.relocationID, undefined)
        assert.equal(measured.progressUnavailable, undefined)
        assert.equal(measured.fraction, 0)
        assert.equal(measured.size, 1)
    })
})

test('paginator preserves a measured image-only section as one logical page', { timeout: 5000 }, async () => {
    const doc = makeLayoutDocument()
    const image = makeLayoutNode()
    const imageOnlyContent = {
        textContent: '',
        matches: () => false,
        closest: () => null,
        contains: node => node === image,
        querySelectorAll: selector => selector.split(/, */).includes('img') ? [image] : [],
    }
    image.parentElement = imageOnlyContent
    doc.getElementById = id => id === 'reader-content' ? imageOnlyContent : null
    await withProgressPaginator({ doc }, async paginator => {
        let location
        paginator.addEventListener('relocate', ({ detail }) => {
            if (detail.relocationID === 'image-only') location = detail
        })
        assert.equal(await paginator.goTo({ index: 0, anchor: 0 }, { relocationID: 'image-only' }), true)
        assert.equal((await paginator.pageMetrics()).pages, 1)
        assert.equal(location?.index, 0)
        assert.equal(location.progressUnavailable, undefined)
        assert.equal(location.fraction, 0)
        assert.equal(location.size, 1)
    })
})

test('the scroll echo of chapter navigation preserves the destination receipt', { timeout: 5000 }, async () => {
    const doc = makeLayoutDocument()
    doc.documentElement.getBoundingClientRect = () => ({ width: 800, height: 1600, left: 0, top: 0 })
    await withProgressPaginator({ doc, flow: 'scrolled' }, async (paginator, container) => {
        const relocations = []
        paginator.addEventListener('relocate', event => relocations.push(event.detail))
        assert.equal(await paginator.goTo({ index: 0, anchor: 0 }), true)
        assert.equal(relocations.at(-1).reason, 'navigation')
        const count = relocations.length
        container.dispatchEvent(new Event('scroll'))
        await new Promise(resolve => setImmediate(resolve))
        assert.equal(relocations.length, count)
        container.dispatchEvent(new Event('scroll'))
        await new Promise(resolve => setTimeout(resolve, 500))
        assert.equal(relocations.length, count)
    })
})

test('a real scroll immediately after chapter navigation still publishes', { timeout: 5000 }, async () => {
    const doc = makeLayoutDocument()
    await withProgressPaginator({ doc, flow: 'scrolled' }, async (paginator, container) => {
        assert.equal(await paginator.goTo({ index: 0, anchor: 0 }), true)
        const moved = new Promise(resolve => {
            paginator.addEventListener('relocate', ({ detail }) => {
                if (detail.reason === 'live-scroll') resolve(detail)
            })
        })
        container.scrollTop = 400
        container.dispatchEvent(new Event('scroll'))
        assert.equal((await moved).fraction, 400 / container.clientHeight)
    })
})

test('scrolled paginator keeps invalid measurements out of navigation and live progress', { timeout: 5000 }, async () => {
    let height = NaN
    const doc = makeLayoutDocument()
    doc.documentElement.getBoundingClientRect = () => ({ width: 800, height, left: 0, top: 0 })
    await withProgressPaginator({ doc, flow: 'scrolled' }, async (paginator, container, resizeObserver) => {
        const relocations = []
        paginator.addEventListener('relocate', event => relocations.push(event.detail))
        assert.equal(await paginator.goTo({ index: 0, anchor: 0 }, { relocationID: 'unmeasured-scroll' }), true)
        const expectUnavailable = detail => {
            assert.equal(detail?.index, 0)
            assert.equal(detail.progressUnavailable, true)
            assert.equal('fraction' in detail, false)
            assert.equal('size' in detail, false)
        }
        expectUnavailable(relocations.find(detail => detail.relocationID === 'unmeasured-scroll'))

        const nextLiveScroll = () => new Promise(resolve => {
            const handle = ({ detail }) => {
                if (detail.reason !== 'live-scroll') return
                paginator.removeEventListener('relocate', handle)
                resolve(detail)
            }
            paginator.addEventListener('relocate', handle)
            container.dispatchEvent(new Event('scroll'))
        })
        expectUnavailable(await nextLiveScroll())

        height = 1000
        const reanchored = new Promise(resolve => {
            paginator.addEventListener('relocate', event => resolve(event.detail), { once: true })
        })
        container.clientHeight = 700
        resizeObserver.callback([{ contentRect: { width: 800, height: 700, top: 0, left: 0 } }])
        await reanchored
        container.scrollTop = 250
        const measured = await nextLiveScroll()
        assert.equal(measured.index, 0)
        assert.equal(measured.progressUnavailable, undefined)
        assert.equal(measured.fraction, 0.25)
    })
})

test('layout reanchoring during a suspended section load cannot borrow its relocation receipt', { timeout: 5000 }, async () => {
    const originalCreateElement = document.createElement
    const originalCreateRange = document.createRange
    const doc = makeLayoutDocument()
    document.createRange = doc.createRange
    document.createElement = name => {
        const node = makeLayoutNode()
        if (name === 'iframe') {
            node.contentDocument = doc
            Object.defineProperty(node, 'src', {
                set() { setImmediate(() => node.dispatchEvent(new Event('load'))) },
            })
        }
        return node
    }
    const paginator = new Paginator()
    const container = paginator.shadowRoot.nodes.get('container')
    container.clientWidth = 800
    container.clientHeight = 1000
    const resizeObserver = resizeObservers.at(-1)
    let releaseSection
    let sectionLoadStarted
    const loadStarted = new Promise(resolve => { sectionLoadStarted = resolve })
    let pendingNavigation
    const relocations = []
    paginator.addEventListener('relocate', event => { relocations.push(event.detail) })
    paginator.open({ dir: 'ltr', sections: [
        { id: 'current.xhtml', linear: 'yes', load: async () => 'current-document', unload() {} },
        { id: 'destination.xhtml', linear: 'yes', load: () => new Promise(resolve => {
            releaseSection = resolve
            sectionLoadStarted()
        }), unload() {} },
    ] })
    try {
        assert.equal(await paginator.goTo({ index: 0, anchor: 0 }, {
            relocationID: 'initial-navigation',
        }), true)
        assert.ok(relocations.some(detail => detail.relocationID === 'initial-navigation'))
        relocations.length = 0
        pendingNavigation = paginator.goTo({ index: 1, anchor: 0 }, {
            relocationID: 'pending-history-jump',
        })
        await loadStarted

        const layoutRelocation = new Promise(resolve => {
            paginator.addEventListener('relocate', event => resolve(event.detail), { once: true })
        })
        container.clientWidth = 600
        resizeObserver.callback([{ contentRect: { width: 600, height: 1000, top: 0, left: 0 } }])
        const detail = await layoutRelocation
        assert.equal(detail.reason, 'anchor')
        assert.equal(detail.index, 0)
        assert.equal(detail.relocationID, undefined)
        assert.equal(paginator.navigationInFlight, true)
    } finally {
        paginator.destroy()
        if (pendingNavigation) await pendingNavigation
        releaseSection?.('late-destination-document')
        document.createElement = originalCreateElement
        document.createRange = originalCreateRange
    }
})

test('animated operations reject when a render step throws', async () => {
    const failure = new Error('animated render failed')
    await assert.rejects(
        manabiAnimate(0, 1, 0, value => value, () => { throw failure }),
        failure
    )
})

test('document commit revalidates ownership before provisional relocation', () => {
    const state = { committed: false }
    let current = true
    let pendingRelocationReads = 0
    const publications = []

    assert.throws(() => manabiCommitPaginatorDocumentState({
        state,
        publishCommit: () => {
            publications.push('commit')
            current = false
        },
        requireCurrent: () => {
            if (!current) throw new Error('document commit superseded')
        },
        takePendingRelocation: () => {
            pendingRelocationReads += 1
            return { index: 1 }
        },
        publishRelocation: () => publications.push('relocation'),
    }), /document commit superseded/)

    assert.equal(state.committed, true)
    assert.equal(pendingRelocationReads, 1)
    assert.deepEqual(publications, ['commit'])
})

test('destroy releases the exact container scroll and resize lifecycle', () => {
    const paginator = new Paginator()
    const container = paginator.shadowRoot.nodes.get('container')
    const observer = resizeObservers.at(-1)
    let scrollEvents = 0
    paginator.addEventListener('scroll', () => { scrollEvents += 1 })
    const originalSetTimeout = globalThis.setTimeout
    const originalClearTimeout = globalThis.clearTimeout
    const scheduled = []
    const cleared = []
    globalThis.setTimeout = (callback, delay) => {
        const token = { callback, delay }
        scheduled.push(token)
        return token
    }
    globalThis.clearTimeout = token => { cleared.push(token) }

    try {
        assert.equal(container.listenerCount('scroll'), 3)
        assert.equal(observer.observed.has(container), true)
        container.dispatchEvent(new Event('scroll'))
        container.dispatchEvent(new Event('scroll'))
        assert.equal(scrollEvents, 2)
        assert.deepEqual(scheduled.map(({ delay }) => delay), [450, 450])

        paginator.destroy()

        assert.equal(container.listenerCount('scroll'), 0)
        assert.equal(observer.observed.has(container), false)
        assert.deepEqual(observer.unobserved, [container])
        assert.deepEqual(cleared.filter(Boolean), scheduled)
        container.dispatchEvent(new Event('scroll'))
        assert.equal(scrollEvents, 2)

        paginator.open({ dir: 'ltr', sections: [] }, true)
        assert.equal(container.listenerCount('scroll'), 3)
        assert.equal(observer.observed.has(container), true)
        paginator.destroy()
    } finally {
        globalThis.setTimeout = originalSetTimeout
        globalThis.clearTimeout = originalClearTimeout
    }
})

test('destroy and reopen own one exact host input lifecycle', () => {
    const paginator = new Paginator()
    const book = { dir: 'ltr', sections: [] }
    const inputTypes = ['touchstart', 'touchmove', 'touchend', 'touchcancel', 'load', 'wheel']

    paginator.open(book)
    for (const type of inputTypes) assert.equal(paginator.listenerCount(type), 1, type)

    paginator.destroy()
    for (const type of inputTypes) assert.equal(paginator.listenerCount(type), 0, type)

    paginator.open(book)
    for (const type of inputTypes) assert.equal(paginator.listenerCount(type), 1, type)
    paginator.destroy()
})

const touchAt = (target, identifier, x) => ({
    target, identifier, screenX: x, screenY: 10, clientX: x, clientY: 10,
})

const sendTouch = (surface, type, changedTouches, touches = changedTouches, time = null) => {
    const event = new Event(type, { cancelable: true })
    if (time != null) Object.defineProperty(event, 'timeStamp', { value: time })
    Object.defineProperties(event, {
        composedPath: { value: () => [changedTouches[0]?.target, surface].filter(Boolean) },
        changedTouches: { value: changedTouches },
        touches: { value: touches },
    })
    surface.dispatchEvent(event)
    return event.defaultPrevented
}

const swipePage = (doc, forward = true) => {
    const target = { ownerDocument: doc }
    // WebKit can reuse an identifier after the corresponding touchend.
    const start = touchAt(target, 1, 100)
    const end = touchAt(target, 1, forward ? 30 : 170)
    sendTouch(doc, 'touchstart', [start])
    sendTouch(doc, 'touchmove', [end])
    sendTouch(doc, 'touchmove', [end])
    sendTouch(doc, 'touchend', [end], [])
}

const waitForTurn = async paginator => {
    const deadline = performance.now() + 2000
    do {
        await new Promise(resolve => setTimeout(resolve, 1))
        assert.ok(performance.now() < deadline, 'page turn did not settle')
    } while (paginator.navigationInFlight)
}

const withSwipePages = async run => {
    const doc = makeLayoutDocument({ contentRect: () => ({ width: 6400, height: 1000, left: 0, top: 0 }) })
    await withProgressPaginator({ doc, nextDoc: makeLayoutDocument() }, async paginator => {
        assert.equal(await paginator.goTo({ index: 0, anchor: 0 }), true)
        const initial = await paginator.pageMetrics()
        assert.equal(initial.page, 1)
        assert.ok(initial.pages >= 7)
        await run(paginator, doc, initial)
    })
}

test('a missing saved range cannot commit a chapter start or a false restore receipt', async () => {
    await withSwipePages(async paginator => {
        assert.equal(await paginator.goTo({ index: 0, localPage: 2 }), true)
        const relocated = []
        paginator.addEventListener('relocate', event => relocated.push(event.detail.relocationID))
        for (const index of [0, 1]) {
            const result = await paginator.goTo({ index, anchor: () => null },
                { requireNavigationReceipt: true, relocationID: 'missing' })
            assert.equal(result?.reason, 'rendererDestinationUnavailable')
            assert.equal((await paginator.pageMetrics()).index, 0)
            assert.equal((await paginator.pageMetrics()).page, 3)
        }
        assert.ok(!relocated.includes('missing'))
        assert.equal(await paginator.goTo({ index: 0, anchor: () => 0 },
            { requireNavigationReceipt: true, relocationID: 'origin' }), true)
        assert.equal((await paginator.pageMetrics()).page, 1)
    })
})

for (const eventType of ['visibilitychange', 'pagehide']) {
    test(`host ${eventType} retires an unreleased drag without canceling a dispatched turn`, async () => {
        const hostWindow = new EventTarget()
        const oldWindow = document.defaultView
        const oldHidden = document.hidden
        document.defaultView = hostWindow
        try {
            await withSwipePages(async (paginator, doc) => {
                const target = { ownerDocument: doc }
                const start = touchAt(target, 1, 100)
                const end = touchAt(target, 1, 30)
                const hide = () => {
                    if (eventType === 'visibilitychange') {
                        document.hidden = true
                        document.dispatchEvent(new Event(eventType))
                        document.hidden = false
                    } else hostWindow.dispatchEvent(new Event(eventType))
                }
                sendTouch(doc, 'touchstart', [start])
                sendTouch(doc, 'touchmove', [end])
                hide()
                sendTouch(doc, 'touchend', [end], [])
                await waitForTurn(paginator)
                assert.equal((await paginator.pageMetrics()).page, 1)

                swipePage(doc)
                hide()
                await waitForTurn(paginator)
                assert.equal((await paginator.pageMetrics()).page, 2)
            })
        } finally {
            document.defaultView = oldWindow
            document.hidden = oldHidden
        }
    })
}

test('an admitted physical command retires only the drag it superseded', async () => {
    await withSwipePages(async (paginator, doc) => {
        const target = { ownerDocument: doc }
        const start = touchAt(target, 1, 100)
        const end = touchAt(target, 1, 30)
        sendTouch(doc, 'touchstart', [start])
        sendTouch(doc, 'touchmove', [end])
        assert.equal(await paginator.next(undefined, { navigationSource: 'keyboard' }), true)
        assert.equal((await paginator.pageMetrics()).page, 2)
        sendTouch(doc, 'touchend', [end], [])
        await waitForTurn(paginator)
        assert.equal((await paginator.pageMetrics()).page, 2)

        swipePage(doc)
        await waitForTurn(paginator)
        assert.equal((await paginator.pageMetrics()).page, 3)
    })
})

test('a command that awaited metrics preserves a newer finger even when UIKit reuses its identifier', async () => {
    await withSwipePages(async (paginator, doc) => {
        const target = { ownerDocument: doc }
        const start = touchAt(target, 1, 100)
        const end = touchAt(target, 1, 30)
        sendTouch(doc, 'touchstart', [start])
        const supersededTouch = paginator.pageTurnContact
        sendTouch(doc, 'touchcancel', [start], [])
        sendTouch(doc, 'touchstart', [start])
        sendTouch(doc, 'touchmove', [end])
        const current = paginator.pageTurnContact
        assert.ok(current && current !== supersededTouch)
        assert.equal(await paginator.next(undefined, { navigationSource: 'keyboard', supersededTouch }), true)
        assert.equal(paginator.pageTurnContact, current)
        sendTouch(doc, 'touchend', [end], [])
        await waitForTurn(paginator)
        assert.equal((await paginator.pageMetrics()).page, 3)
    })
})

test('distinct fast swipes advance once per contact without admitting a duplicate command', async () => {
    await withSwipePages(async (paginator, doc) => {
        swipePage(doc)
        await waitForTurn(paginator)
        assert.equal((await paginator.pageMetrics()).page, 2)
        assert.equal((await paginator.next()).reason, 'pageTurnDuplicateAfterSettle')
        swipePage(doc)
        await waitForTurn(paginator)
        assert.equal((await paginator.pageMetrics()).page, 3)
    })
})

for (const [scenario, directions, expected, commits] of [
    ['forward burst', [true, true, true], 5, 2],
    ['reversal', [true, true, false], 3, 2],
    ['cancelled continuation', [true, false], 2, 1],
    ['reverse past the base', [true, false, false], 1, 2],
]) {
    test('swipes during an uncommitted frame coalesce: ' + scenario, async () => {
        await withSwipePages(async (paginator, doc) => {
            let relocations = 0
            paginator.addEventListener('relocate', ({ detail }) => {
                if (detail.reason !== 'page' || ++relocations !== 1) return
                for (const forward of directions) swipePage(doc, forward)
            })
            swipePage(doc)
            await waitForTurn(paginator)
            assert.equal((await paginator.pageMetrics()).page, expected)
            assert.equal(relocations, commits)
        })
    })
}

for (const measured of [false, true]) {
    for (const forward of [false, true]) {
        test('same-page swipe only updates chrome for a real reversal, measured=' + measured + ', forward=' + forward, async () => {
            await withSwipePages(async (paginator, doc) => {
                await paginator.goTo({ index: 0, localPage: 2 })
                const events = []
                let relocations = 0
                const reverse = () => { swipePage(doc, forward); swipePage(doc, !forward) }
                paginator.addEventListener('samePageSwipe', event => events.push(event.detail.direction))
                paginator.addEventListener('relocate', ({ detail }) => {
                    if (detail.reason === 'page' && ++relocations === 1 && measured) reverse()
                })
                if (measured) swipePage(doc)
                else reverse()
                await waitForTurn(paginator)
                assert.equal((await paginator.pageMetrics()).page, measured ? 4 : 3)
                assert.equal(relocations, measured ? 1 : 0)
                assert.deepEqual(events, [forward ? 'backward' : 'forward'])
            })
        })
    }
}

for (const measured of [false, true]) {
    for (const forward of [false, true]) {
        test('partial reversal keeps the last swipe direction for chrome, measured=' + measured + ', forward=' + forward, async () => {
            await withSwipePages(async (paginator, doc) => {
                await paginator.goTo({ index: 0, localPage: 3 })
                const burst = () => {
                    swipePage(doc, forward)
                    swipePage(doc, forward)
                    swipePage(doc, !forward)
                }
                const moves = []
                paginator.addEventListener('relocate', ({ detail }) => {
                    if (detail.reason !== 'page') return
                    moves.push([detail.pageTurnDirection, detail.swipeDirection])
                    if (measured && moves.length === 1) burst()
                })
                if (measured) swipePage(doc, forward)
                else burst()
                await waitForTurn(paginator)
                assert.equal((await paginator.pageMetrics()).page, 4 + (forward ? 1 : -1) * (measured ? 2 : 1))
                assert.equal(moves.length, measured ? 2 : 1)
                assert.deepEqual(moves.at(-1), forward ? ['forward', 'backward'] : ['backward', 'forward'])
            })
        })
    }
}

for (const forward of [true, false]) {
    test('reversing a pending chapter load retains the source and releases the late section, forward=' + forward,
        { timeout: 5000 }, async () => {
        const doc = makeLayoutDocument(), nextDoc = makeLayoutDocument()
        await withProgressPaginator({ doc, nextDoc }, async paginator => {
            const from = forward ? 0 : 1
            assert.equal(await paginator.goTo({ index: from, anchor: forward ? 1 : 0 }), true)
            const source = paginator.getContents()[0].doc
            const destination = paginator.sections[1 - from]
            let release, started, unloaded = 0
            const loading = new Promise(resolve => { started = resolve })
            const load = destination.load
            destination.load = () => new Promise(resolve => { release = resolve; started() })
            destination.unload = () => unloaded++
            const events = [], commits = [], failures = []
            paginator.addEventListener('samePageSwipe', e => events.push(e.detail.direction))
            paginator.addEventListener('document-committed', e => commits.push(e.detail.index))
            paginator.addEventListener('goToFailed', e => failures.push(e.detail.reason))
            swipePage(source, forward)
            await loading
            swipePage(source, forward)
            swipePage(source, !forward)
            await waitForTurn(paginator)
            assert.deepEqual(events, [forward ? 'backward' : 'forward'])
            assert.deepEqual(failures, ['swipeReversed'])
            assert.equal((await paginator.pageMetrics()).index, from)
            assert.equal(paginator.getContents()[0].doc, source)
            release('late-section')
            await new Promise(resolve => setImmediate(resolve))
            assert.equal(unloaded, 1)
            assert.deepEqual(commits, [])
            destination.load = load
            swipePage(source, forward)
            await waitForTurn(paginator)
            assert.deepEqual(commits, [1 - from])
        })
    })
}

test('a projected crossing can reverse back into the source while the next chapter loads',
    { timeout: 5000 }, async () => {
    await withSwipePages(async (paginator, doc, initial) => {
        const destination = paginator.sections[1]
        let release, started, unloaded = 0
        const loading = new Promise(resolve => { started = resolve })
        destination.load = () => new Promise(resolve => { release = resolve; started() })
        destination.unload = () => unloaded++
        const moves = []
        paginator.addEventListener('relocate', ({ detail }) => {
            moves.push([detail.pageTurnDirection, detail.swipeDirection])
        })
        for (let i = 0; i < initial.pages; i++) swipePage(doc)
        await loading
        swipePage(doc, false)
        await waitForTurn(paginator)
        const final = await paginator.pageMetrics()
        assert.equal(final.index, 0)
        assert.equal(final.page, initial.pages - 3)
        assert.deepEqual(moves, [['forward', 'backward']])
        release('late-section')
        await new Promise(resolve => setImmediate(resolve))
        assert.equal(unloaded, 1)
    })
})

test('reversing an uncommitted chapter crossing discards overshoot at the measured edge', async () => {
    await withSwipePages(async (paginator, doc, initial) => {
        paginator.addEventListener('relocate', () => {
            for (let i = 0; i < initial.pages; i++) swipePage(doc)
            swipePage(doc, false)
        }, { once: true })
        swipePage(doc)
        await waitForTurn(paginator)
        const final = await paginator.pageMetrics()
        assert.equal(final.index, 0)
        assert.equal(final.page, initial.pages - 3)
    })
})

test('distinct contacts arriving before the first measurement wait for a bounded target', async () => {
    await withSwipePages(async (paginator, doc) => {
        const relocations = []
        paginator.addEventListener('relocate', ({ detail }) => relocations.push(detail.pageTurnDirection))
        swipePage(doc)
        swipePage(doc)
        swipePage(doc)
        await waitForTurn(paginator)
        assert.equal((await paginator.pageMetrics()).page, 4)
        assert.deepEqual(relocations, ['forward'])
    })
})

test('unmeasured swipes discard overshoot before applying the reversal', async () => {
    await withSwipePages(async (paginator, doc, initial) => {
        for (let i = 1; i < initial.pages - 3; i++) {
            swipePage(doc)
            await waitForTurn(paginator)
        }
        const relocations = []
        paginator.addEventListener('relocate', ({ detail }) => relocations.push(detail.pageTurnDirection))
        swipePage(doc)
        swipePage(doc)
        swipePage(doc, false)
        await waitForTurn(paginator)
        assert.equal((await paginator.pageMetrics()).page, initial.pages - 3)
        assert.deepEqual(relocations, [])
        swipePage(doc)
        swipePage(doc, false)
        swipePage(doc, false)
        await waitForTurn(paginator)
        assert.equal((await paginator.pageMetrics()).page, initial.pages - 4)
        assert.deepEqual(relocations, ['backward'])
    })
})

test('a layout change before the next commit discards the projected swipe destination', async () => {
    await withSwipePages(async (paginator, doc) => {
        let relocations = 0
        paginator.addEventListener('relocate', ({ detail }) => {
            if (detail.reason !== 'page' || ++relocations !== 1) return
            swipePage(doc)
            swipePage(doc)
            const metrics = paginator.pageMetrics.bind(paginator)
            paginator.pageMetrics = async () => {
                const measured = await metrics()
                return { ...measured, size: measured.size + 30 }
            }
        })
        swipePage(doc)
        await waitForTurn(paginator)
        assert.equal((await paginator.pageMetrics()).page, 2)
        assert.equal(relocations, 1)
    })
})

test('rapid RTL swipes use book direction, with no replay of a partial drag', async () => {
    await withSwipePages(async (paginator, doc) => {
        paginator.bookDir = 'rtl'
        const target = { ownerDocument: doc }
        paginator.addEventListener('relocate', () => {
            swipePage(doc, false)
            sendTouch(doc, 'touchstart', [touchAt(target, 1, 100)])
            sendTouch(doc, 'touchmove', [touchAt(target, 1, 120)])
            sendTouch(doc, 'touchcancel', [touchAt(target, 1, 120)], [])
        }, { once: true })
        swipePage(doc, false)
        await waitForTurn(paginator)
        assert.equal((await paginator.pageMetrics()).page, 3)
    })
})

test('a lookup-owned physical turn cannot acquire a queued touch continuation', async () => {
    await withSwipePages(async (paginator, doc) => {
        paginator.addEventListener('relocate', () => {
            swipePage(doc, false)
            swipePage(doc, false)
        }, { once: true })
        assert.equal(await paginator.next(undefined, {
            navigationSource: 'lookup',
            ignoreIfPageTurnInFlight: true,
            allowBookEndcap: false,
        }), true)
        await waitForTurn(paginator)
        assert.equal((await paginator.pageMetrics()).page, 2)
    })
})

for (const timing of ['before measurement', 'during relocation']) {
    test('a rapid burst can enter the next chapter once ' + timing, async () => {
        await withSwipePages(async (paginator, doc, initial) => {
            const moves = []
            const finish = () => {
                for (let i = 0; i < initial.pages; i++) swipePage(doc)
            }
            paginator.addEventListener('relocate', ({ detail }) => {
                moves.push(detail.index)
                if (timing === 'during relocation' && moves.length === 1) finish()
            })
            swipePage(doc)
            if (timing === 'before measurement') finish()
            await waitForTurn(paginator)
            const final = await paginator.pageMetrics()
            assert.equal(final.index, 1)
            assert.equal(final.page, 1)
            assert.deepEqual(moves, timing === 'before measurement' ? [1] : [0, 1])
        })
    })
}

test('a burst ending exactly one contact beyond the edge crosses in RTL reading order', async () => {
    await withSwipePages(async (paginator, doc, initial) => {
        paginator.bookDir = 'rtl'
        for (let i = 1; i < initial.pages - 1; i++) swipePage(doc, false)
        await waitForTurn(paginator)
        assert.equal((await paginator.pageMetrics()).index, 1)
    })
})

test('a projected crossing loses admission when the chapter layout changes', async () => {
    await withSwipePages(async (paginator, doc, initial) => {
        paginator.addEventListener('relocate', () => {
            for (let i = 0; i < initial.pages; i++) swipePage(doc)
            const measure = paginator.pageMetrics.bind(paginator)
            paginator.pageMetrics = async () => ({ ...await measure(), size: initial.size + 30 })
        }, { once: true })
        swipePage(doc)
        await waitForTurn(paginator)
        const settled = await paginator.pageMetrics()
        assert.equal(settled.index, 0)
        assert.equal(settled.page, 2)
    })
})

test('a burst cannot enter a synthetic endcap from an uncommitted page', async () => {
    const doc = makeLayoutDocument({ contentRect: () => ({ width: 6400, height: 1000, left: 0, top: 0 }) })
    await withProgressPaginator({ doc }, async paginator => {
        assert.equal(await paginator.goTo({ index: 0, anchor: 0 }), true)
        const initial = await paginator.pageMetrics()
        let entered = 0
        paginator.bookEndcap = { visible: false, enter() { entered++; return true } }
        for (let i = 0; i < initial.pages; i++) swipePage(doc)
        await waitForTurn(paginator)
        assert.equal((await paginator.pageMetrics()).page, initial.pages - 2)
        assert.equal(entered, 0)
        swipePage(doc)
        await waitForTurn(paginator)
        assert.equal(entered, 1)
    })
})

test('a backwards burst stops on the last readable page of the preceding chapter', async () => {
    const longPage = () => makeLayoutDocument({ contentRect: () => ({ width: 6400, height: 1000, left: 0, top: 0 }) })
    const doc = longPage()
    await withProgressPaginator({ doc, nextDoc: longPage() }, async paginator => {
        assert.equal(await paginator.goTo({ index: 1, anchor: 0 }), true)
        swipePage(doc)
        await waitForTurn(paginator)
        assert.equal((await paginator.pageMetrics()).page, 2)
        swipePage(doc, false)
        swipePage(doc, false)
        swipePage(doc, false)
        await waitForTurn(paginator)
        const final = await paginator.pageMetrics()
        assert.equal(final.index, 0)
        assert.equal(final.page, final.pages - 2)
    })
})

test('a blocked first swipe does not consume a distinct reversal before measurement', async () => {
    await withSwipePages(async (paginator, doc) => {
        swipePage(doc, false)
        swipePage(doc)
        await waitForTurn(paginator)
        assert.equal((await paginator.pageMetrics()).page, 2)
    })
})

test('a fresh swipe at the confirmed edge can enter the adjacent chapter once', async () => {
    await withSwipePages(async (paginator, doc, initial) => {
        paginator.addEventListener('relocate', () => {
            for (let i = 2; i < initial.pages - 2; i++) swipePage(doc)
        }, { once: true })
        swipePage(doc)
        await waitForTurn(paginator)
        assert.equal((await paginator.pageMetrics()).page, initial.pages - 2)
        swipePage(doc)
        await waitForTurn(paginator)
        const final = await paginator.pageMetrics()
        assert.equal(final.index, 1)
        assert.equal(final.page, 1)
    })
})

for (const [scenario, dragX, releaseX, releaseTime, expected] of [
    ['held 22 percent pull', 424, 424, 360, 1],
    ['return to origin', 80, 600, 140, 1],
    ['late reverse flick', 40, 160, 140, 1],
    ['system cancellation', 80, 80, 140, 1],
    ['held long turn', 80, 80, 360, 2],
    ['quick flick', 424, 424, 95, 2],
]) {
    test('page drag waits for release: ' + scenario, async () => {
        const previous = globalThis.webkit
        const messages = []
        globalThis.webkit = { messageHandlers: { ebookSlideController: { postMessage: v => messages.push(v) } } }
        document.__swiftUIWebViewNavigationScrollDocument = 'owned'
        try {
            await withSwipePages(async (paginator, doc) => {
                const target = { ownerDocument: doc }
                const touch = x => [touchAt(target, 1, x)]
                const moves = []
                paginator.addEventListener('relocate', e => moves.push(e.detail.pageTurnDirection))
                sendTouch(doc, 'touchstart', touch(600), undefined, 0)
                sendTouch(doc, 'touchmove', touch(dragX), undefined, 70)
                await waitForTurn(paginator)
                assert.equal((await paginator.pageMetrics()).page, 1)
                assert.deepEqual(moves, [])
                sendTouch(doc, scenario === 'system cancellation' ? 'touchcancel' : 'touchend',
                    touch(releaseX), [], releaseTime)
                await waitForTurn(paginator)
                for (let i = 0; i < 3; ++i) await new Promise(resolve => requestAnimationFrame(resolve))
                assert.equal((await paginator.pageMetrics()).page, expected)
                assert.deepEqual(moves, expected === 2 ? ['forward'] : [])
                assert.deepEqual(messages.map(m => m.phase), expected === 2
                    ? ['begin', 'drag', 'release', 'commit'] : ['begin', 'drag', 'cancel'])
                assert.ok(messages.every(m => m.scrollDocument === 'owned' && m.id === messages[0].id))
            })
        } finally {
            globalThis.webkit = previous
            delete document.__swiftUIWebViewNavigationScrollDocument
        }
    })
}

for (const dir of ['ltr', 'rtl']) {
    test('terminal slide resists only the bound edge in ' + dir, async () => {
        await withSwipePages(async paginator => {
            paginator.bookDir = dir
            const pull = dir === 'rtl' ? -0.8 : 0.8
            const offset = paginator.pageDragPresentationOffset(pull)
            assert.equal(Math.sign(offset), Math.sign(pull))
            assert.ok(Math.abs(offset) > 0 && Math.abs(offset) < 0.14)
            assert.equal(paginator.pageDragPresentationOffset(-pull), -pull)
            assert.equal(await paginator.next(), true)
            assert.equal(paginator.pageDragPresentationOffset(pull), pull)
        })
    })
}

for (const interruption of ['cancel without changed touches', 'height-only resize', 'jump']) {
    test('a stale release cannot move the chapter after ' + interruption, async () => {
        const doc = makeLayoutDocument()
        const target = { ownerDocument: doc }
        await withProgressPaginator({ doc }, async (paginator, container) => {
            assert.equal(await paginator.goTo({ index: 0, anchor: 0 }), true)
            const touch = x => [touchAt(target, 1, x)]
            let turns = 0
            paginator.next = async () => { turns += 1 }
            sendTouch(doc, 'touchstart', touch(600))
            sendTouch(doc, 'touchmove', touch(70))
            if (interruption === 'jump') await paginator.goTo({ index: 0, anchor: 0 })
            else if (interruption === 'height-only resize') container.clientHeight -= 60
            else sendTouch(doc, 'touchcancel', [], [])
            sendTouch(doc, 'touchend', touch(70), [])
            assert.equal(turns, 0)
            swipePage(doc)
            assert.equal(turns, 1)
        })
    })
}

test('nested scrolling owns the entire contact even after reaching the edge', async () => {
    const doc = makeLayoutDocument()
    const box = { ownerDocument: doc, nodeType: 1, scrollLeft: 0, scrollWidth: 400, clientWidth: 200 }
    doc.defaultView.getComputedStyle = element => element === box
        ? { writingMode: 'horizontal-tb', direction: 'ltr', display: 'block', overflowX: 'auto' }
        : globalThis.getComputedStyle(element)
    await withProgressPaginator({ doc }, async paginator => {
        assert.equal(await paginator.goTo({ index: 0, anchor: 0 }), true)
        let turns = 0
        paginator.next = async () => { turns += 1 }
        sendTouch(doc, 'touchstart', [touchAt(box, 1, 100)])
        assert.equal(sendTouch(doc, 'touchmove', [touchAt(box, 1, 50)]), false)
        box.scrollLeft = 200
        assert.equal(sendTouch(doc, 'touchmove', [touchAt(box, 1, 10)]), false)
        sendTouch(doc, 'touchend', [touchAt(box, 1, 10)], [])
        assert.equal(turns, 0)
        sendTouch(doc, 'touchstart', [touchAt(box, 2, 100)])
        assert.equal(sendTouch(doc, 'touchmove', [touchAt(box, 2, 30)]), true)
        assert.equal(turns, 0)
        sendTouch(doc, 'touchend', [touchAt(box, 2, 30)], [])
        assert.equal(turns, 1)
    })
})

test('paginator swipe ignores another touch release and clears the owning chevron', async () => {
    const doc = makeLayoutDocument()
    const target = { ownerDocument: doc }
    await withProgressPaginator({ doc }, async paginator => {
        assert.equal(await paginator.goTo({ index: 0, anchor: 0 }), true)
        const chevrons = []
        paginator.addEventListener('sideNavChevronOpacity', ({ detail }) => chevrons.push(detail))
        let turns = 0
        paginator.next = async () => { turns += 1 }
        const start = touchAt(target, 1, 100)
        const foreign = touchAt(target, 2, 40)

        sendTouch(doc, 'touchstart', [start])
        assert.equal(sendTouch(doc, 'touchmove', [foreign], [start]), false)
        sendTouch(doc, 'touchend', [foreign], [start])
        assert.equal(chevrons.length, 0)
        assert.equal(sendTouch(doc, 'touchmove', [touchAt(target, 1, 30)]), true)
        assert.equal(turns, 0)
        sendTouch(doc, 'touchend', [touchAt(target, 1, 30)], [])
        assert.equal(turns, 1)
        assert.equal(chevrons.at(-1)?.rightOpacity, '')
    })
})

test('paginator cancels a swipe when another surface gains a contact', async () => {
    const doc = makeLayoutDocument()
    const target = { ownerDocument: doc }
    await withProgressPaginator({ doc }, async (paginator, container) => {
        const hostTarget = {}
        container.contains = node => node === hostTarget
        assert.equal(await paginator.goTo({ index: 0, anchor: 0 }), true)
        const chevrons = []
        paginator.addEventListener('sideNavChevronOpacity', ({ detail }) => chevrons.push(detail))
        let turns = 0
        paginator.next = async () => { turns += 1 }
        const start = touchAt(target, 1, 100)
        sendTouch(doc, 'touchstart', [start])
        sendTouch(doc, 'touchmove', [touchAt(target, 1, 80)])
        sendTouch(paginator, 'touchstart', [touchAt(hostTarget, 2, 100)])
        assert.equal(chevrons.at(-1)?.rightOpacity, '')
        assert.equal(sendTouch(doc, 'touchmove', [touchAt(target, 1, 30)]), false)
        assert.equal(sendTouch(paginator, 'touchmove', [touchAt(hostTarget, 2, 30)]), false)
        assert.equal(turns, 0)
        sendTouch(doc, 'touchend', [start], [])
        sendTouch(paginator, 'touchend', [touchAt(hostTarget, 2, 30)], [])

        sendTouch(paginator, 'touchstart', [touchAt(hostTarget, 3, 100)])
        sendTouch(paginator, 'touchmove', [touchAt(hostTarget, 3, 80)])
        sendTouch(paginator, 'touchcancel', [touchAt(hostTarget, 3, 80)], [])
        assert.equal(chevrons.at(-1)?.rightOpacity, '')
        assert.equal(sendTouch(paginator, 'touchmove', [touchAt(hostTarget, 3, 30)]), false)
        sendTouch(paginator, 'touchstart', [touchAt(hostTarget, 4, 100)])
        assert.equal(sendTouch(paginator, 'touchmove', [touchAt(hostTarget, 4, 30)]), true)
        assert.equal(turns, 0)
        sendTouch(paginator, 'touchend', [touchAt(hostTarget, 4, 30)], [])
        assert.equal(turns, 1)
    })
})

test('paginator leaves selection handle drags to the document', async () => {
    const doc = makeLayoutDocument()
    const target = { ownerDocument: doc }
    await withProgressPaginator({ doc }, async paginator => {
        assert.equal(await paginator.goTo({ index: 0, anchor: 0 }), true)
        doc.getSelection = () => ({
            isCollapsed: false,
            rangeCount: 1,
            getRangeAt: () => ({
                getBoundingClientRect: () => ({ left: 100, right: 180, top: 0, bottom: 20 }),
            }),
        })
        let turns = 0
        paginator.next = async () => { turns += 1 }
        const touch = touchAt(target, 1, 100)
        sendTouch(doc, 'touchstart', [touch])
        assert.equal(sendTouch(doc, 'touchmove', [touchAt(target, 1, 30)]), false)
        sendTouch(doc, 'touchcancel', [touch], [])
        assert.equal(turns, 0)
    })
})

test('paginator consumes a section chevron handoff only for the outgoing swipe', async () => {
    const doc = makeLayoutDocument()
    const nextDoc = makeLayoutDocument()
    await withProgressPaginator({ doc, nextDoc }, async (paginator, container) => {
        const hostTarget = {}
        container.contains = node => node === hostTarget
        assert.equal(await paginator.goTo({ index: 0, anchor: 0 }), true)
        const chevrons = []
        paginator.addEventListener('sideNavChevronOpacity', ({ detail }) => chevrons.push(detail))
        paginator.next = async () => {}
        const outgoing = touchAt(hostTarget, 1, 100)
        sendTouch(paginator, 'touchstart', [outgoing])
        sendTouch(paginator, 'touchmove', [touchAt(hostTarget, 1, 30)])
        assert.equal(await paginator.goTo({ index: 1, anchor: 0 }), true)
        const beforeRelease = chevrons.length
        sendTouch(paginator, 'touchend', [outgoing], [])
        assert.equal(chevrons.length, beforeRelease)

        const incoming = touchAt({ ownerDocument: nextDoc }, 2, 100)
        sendTouch(nextDoc, 'touchstart', [incoming])
        sendTouch(nextDoc, 'touchmove', [touchAt(incoming.target, 2, 80)])
        assert.equal(chevrons.at(-1)?.rightOpacity > 0, true)
        const beforeLateRelease = chevrons.length
        sendTouch(doc, 'touchend', [touchAt({ ownerDocument: doc }, 2, 80)], [])
        assert.equal(chevrons.length, beforeLateRelease)
        sendTouch(nextDoc, 'touchcancel', [incoming], [])
        assert.equal(chevrons.at(-1)?.rightOpacity, '')
    })
})

test('live chapter wheel input respects authored scroll ranges and containment', async () => {
    const doc = makeLayoutDocument()
    const nextDoc = makeLayoutDocument()
    const style = {
        writingMode: 'vertical-rl', direction: 'ltr', display: 'block',
        overflowX: 'auto', overflowY: 'auto',
    }
    const scrollBox = {
        ownerDocument: doc, nodeType: 1,
        scrollLeft: 0, scrollWidth: 400, clientWidth: 200,
        scrollTop: 50, scrollHeight: 300, clientHeight: 200,
    }
    doc.defaultView.getComputedStyle = element =>
        element === scrollBox ? style : globalThis.getComputedStyle(element)
    const wheel = (deltaX, deltaY = 0) => {
        const event = new Event('wheel', { cancelable: true })
        Object.defineProperties(event, {
            deltaX: { value: deltaX },
            deltaY: { value: deltaY },
            composedPath: { value: () => [scrollBox, doc.body, doc.documentElement, doc] },
        })
        doc.dispatchEvent(event)
        return event.defaultPrevented
    }

    await withProgressPaginator({ doc, nextDoc }, async paginator => {
        assert.equal(await paginator.goTo({ index: 0, anchor: 0 }), true)
        let turns = 0
        paginator.next = async () => { turns += 1 }
        assert.equal(wheel(-30), false, 'vertical-rl block scroll has negative travel')
        assert.equal(wheel(0, 30), false, 'vertical wheel travels on the authored inline axis')
        style.writingMode = 'horizontal-tb'
        style.display = 'flex'
        style.flexDirection = 'row-reverse'
        assert.equal(wheel(-30), false, 'reversed flex scroll also has negative travel')
        scrollBox.scrollLeft = -200
        style.overscrollBehaviorX = 'contain'
        assert.equal(wheel(-30), false, 'containment holds at the physical edge')
        assert.equal(turns, 0)
        style.overscrollBehaviorX = 'auto'
        assert.equal(wheel(-30), true, 'an uncontained edge hands off to the paginator')
        assert.equal(turns, 1)

        assert.equal(await paginator.goTo({ index: 1, anchor: 0 }), true)
        assert.equal(wheel(-30), false, 'a retired chapter cannot own wheel paging')
        assert.equal(turns, 1)
    })
})

test('wheel gestures accumulate, reset on reversal and clear partial feedback on inactivity', async () => {
    const originalSetTimeout = globalThis.setTimeout
    const originalClearTimeout = globalThis.clearTimeout
    const timers = []
    globalThis.setTimeout = (callback, delay) => {
        const timer = { callback, delay, cleared: false }
        timers.push(timer)
        return timer
    }
    globalThis.clearTimeout = timer => { if (timer) timer.cleared = true }
    const paginator = new Paginator()
    const container = paginator.shadowRoot.nodes.get('container')
    container.clientWidth = 800
    container.clientHeight = 1000
    paginator.shadowRoot.nodes.get('top').clientHeight = 1000
    paginator.open({ dir: 'ltr', sections: [] })
    const turns = []
    const chevrons = []
    paginator.addEventListener('sideNavChevronOpacity', event => chevrons.push(event.detail))
    paginator.next = async () => { turns.push('forward'); return false }
    paginator.prev = async () => { turns.push('backward'); return false }
    const wheel = deltaX => {
        const event = new Event('wheel', { cancelable: true })
        Object.assign(event, { deltaX, deltaY: 0, deltaMode: 0 })
        paginator.dispatchEvent(event)
        return event.defaultPrevented
    }
    try {
        assert.equal(wheel(8), true)
        assert.equal(chevrons.at(-1).leftOpacity > 0, true)
        const superseded = timers.at(-1)
        assert.equal(wheel(-8), true)
        assert.deepEqual(turns, [], 'reversal starts a new gesture')
        superseded.callback()
        assert.equal(chevrons.at(-1).rightOpacity > 0, true, 'stale timer cannot clear current feedback')
        assert.equal(wheel(-5), true)
        assert.deepEqual(turns, ['forward'], 'small events combine into one page turn')
        await new Promise(resolve => setImmediate(resolve))
        const cooldown = timers.filter(timer => timer.delay === 100).at(-1)
        cooldown.callback()
        wheel(8)
        const idle = timers.at(-1)
        assert.equal(idle.delay, 150)
        idle.callback()
        assert.equal(chevrons.at(-1).leftOpacity, 0)
        assert.equal(chevrons.at(-1).rightOpacity, 0)
        wheel(8)
        const outgoing = timers.at(-1)
        paginator.destroy()
        assert.equal(outgoing.cleared, true)
        const before = chevrons.length
        outgoing.callback()
        assert.equal(chevrons.length, before, 'retired lifecycle cannot clear feedback')
    } finally {
        paginator.destroy()
        globalThis.setTimeout = originalSetTimeout
        globalThis.clearTimeout = originalClearTimeout
    }
})

test('normalized wheel gestures can page again after a failed turn and quiet cooldown', async () => {
    const originalSetTimeout = globalThis.setTimeout
    const originalClearTimeout = globalThis.clearTimeout
    const cooldowns = []
    globalThis.setTimeout = (callback, delay) => {
        const token = { callback, delay }
        if (delay === 100) cooldowns.push(token)
        return token
    }
    globalThis.clearTimeout = () => {}
    const flushTurn = () => new Promise(resolve => setImmediate(resolve))

    try {
        for (const dir of ['ltr', 'rtl']) {
            const paginator = new Paginator()
            paginator.open({ dir, sections: [] })
            const turns = []
            let finishTurn
            paginator.next = async () => {
                turns.push('forward')
                return await new Promise(resolve => { finishTurn = resolve })
            }
            paginator.prev = async () => { turns.push('backward'); return false }
            const wheel = (deltaX, deltaY, deltaMode = 0, { ctrlKey = false, consumed = false } = {}) => {
                const event = new Event('wheel', { cancelable: true })
                Object.assign(event, { deltaX, deltaY, deltaMode, ctrlKey })
                if (consumed) event.preventDefault()
                paginator.dispatchEvent(event)
                return event.defaultPrevented
            }
            const expireCooldown = async () => {
                const count = cooldowns.length
                await flushTurn()
                assert.equal(cooldowns.length, count + 1)
                cooldowns.at(-1).callback()
            }
            try {
                assert.equal(wheel(-50, 0, 0, { ctrlKey: true }), false)
                wheel(-50, 0, 0, { consumed: true })
                assert.equal(wheel(0, 0), false)
                assert.deepEqual(turns, [])

                assert.equal(wheel(-1, 0, 1), true, 'horizontal line paging preserves direction')
                wheel(-30, 0)
                assert.deepEqual(turns, ['forward'], 'pending navigation owns trailing input')
                finishTurn(false)
                await flushTurn()

                const priorCooldown = cooldowns.at(-1)
                wheel(-30, 0)
                const latestCooldown = cooldowns.at(-1)
                assert.notEqual(latestCooldown, priorCooldown)
                priorCooldown.callback()
                wheel(-30, 0)
                assert.deepEqual(turns, ['forward'], 'superseded cooldown cannot rearm wheel paging')
                cooldowns.at(-1).callback()

                assert.equal(wheel(0, -1, 2), true, 'a vertical page delta turns backward')
                assert.deepEqual(turns, ['forward', 'backward'])
                await expireCooldown()

                assert.equal(wheel(3, 30), true, 'the dominant vertical axis turns forward')
                assert.deepEqual(turns, ['forward', 'backward', 'forward'])
                finishTurn(false)
                await expireCooldown()
            } finally {
                paginator.destroy()
            }
        }
    } finally {
        globalThis.setTimeout = originalSetTimeout
        globalThis.clearTimeout = originalClearTimeout
    }
})

test('destroy cancels the wheel cooldown owned by the outgoing lifecycle', async () => {
    const paginator = new Paginator()
    paginator.open({ dir: 'ltr', sections: [] })
    paginator.pageMetrics = () => { throw new Error('no metrics') }

    const originalSetTimeout = globalThis.setTimeout
    const originalClearTimeout = globalThis.clearTimeout
    const scheduled = []
    const cleared = []
    globalThis.setTimeout = (callback, delay) => {
        const token = { callback, delay }
        scheduled.push(token)
        return token
    }
    globalThis.clearTimeout = token => { cleared.push(token) }

    try {
        const wheel = new Event('wheel', { cancelable: true })
        Object.defineProperties(wheel, {
            deltaX: { value: -20 },
            deltaY: { value: 0 },
        })
        paginator.dispatchEvent(wheel)
        await new Promise(resolve => setImmediate(resolve))

        const cooldown = scheduled.find(({ delay }) => delay === 100)
        assert.ok(cooldown)
        paginator.destroy()
        assert.equal(cleared.includes(cooldown), true)
    } finally {
        globalThis.setTimeout = originalSetTimeout
        globalThis.clearTimeout = originalClearTimeout
        paginator.destroy()
    }
})

test('synchronous initial metrics failure releases physical-turn ownership', async () => {
    const paginator = new Paginator()
    paginator.sections = []

    let metricsCalls = 0
    paginator.pageMetrics = () => {
        metricsCalls += 1
        throw new Error('synchronous metrics failure')
    }

    assert.equal(await paginator.next(null, {
        ignoreIfPageTurnInFlight: true,
    }), false)
    assert.equal(paginator.navigationInFlight, false)

    assert.equal(await paginator.prev(null, {
        ignoreIfPageTurnInFlight: true,
    }), false)
    assert.equal(paginator.navigationInFlight, false)
    assert.equal(metricsCalls, 2)
})

test('direct navigation ownership refuses a physical turn without queueing it', async () => {
    const paginator = new Paginator()
    paginator.sections = []

    let resolveTarget
    const directNavigation = paginator.goTo(new Promise(resolve => {
        resolveTarget = resolve
    }), { relocationID: 'paginator-direct-owner' })
    await Promise.resolve()

    assert.equal(paginator.navigationInFlight, true)
    assert.deepEqual(await paginator.next(null, {
        ignoreIfPageTurnInFlight: true,
    }), {
        ignored: true,
        reason: 'rendererNavigationInFlight',
    })

    resolveTarget({ index: -1 })
    assert.equal(await directNavigation, false)
    assert.equal(paginator.navigationInFlight, false)
})

test('a newer direct navigation promptly supersedes an unresolved older target', async () => {
    const paginator = new Paginator()
    paginator.sections = []

    let resolveOlder
    const older = paginator.goTo(new Promise(resolve => {
        resolveOlder = resolve
    }), { relocationID: 'older' })
    await Promise.resolve()

    const newer = paginator.goTo({ index: -1 }, { relocationID: 'newer' })
    assert.deepEqual(await older, {
        ignored: true,
        reason: 'rendererNavigationSuperseded',
    })
    assert.equal(await newer, false)
    assert.equal(paginator.navigationInFlight, false)

    resolveOlder({ index: -1 })
    await new Promise(resolve => setImmediate(resolve))
    assert.equal(paginator.navigationInFlight, false)
})

test('ignore-if-in-flight refuses without superseding the active direct navigation', async () => {
    const paginator = new Paginator()
    paginator.sections = []

    let resolveOwner
    const owner = paginator.goTo(new Promise(resolve => {
        resolveOwner = resolve
    }), { relocationID: 'owner' })
    await Promise.resolve()

    assert.deepEqual(await paginator.goTo({ index: -1 }, {
        relocationID: 'refused',
        ignoreIfNavigationInFlight: true,
    }), {
        ignored: true,
        reason: 'rendererNavigationInFlight',
    })

    resolveOwner({ index: -1 })
    assert.equal(await owner, false)
    assert.equal(paginator.navigationInFlight, false)
})

test('superseding a suspended section load releases the late section reference', async () => {
    const paginator = new Paginator()
    let resolveSection
    let loadCount = 0
    let unloadCount = 0
    paginator.sections = [{
        id: 'chapter.xhtml',
        linear: 'yes',
        load() {
            loadCount += 1
            return new Promise(resolve => { resolveSection = resolve })
        },
        unload() { unloadCount += 1 },
    }]

    const older = paginator.goTo({ index: 0 }, { relocationID: 'older-load' })
    while (!resolveSection) await new Promise(resolve => setImmediate(resolve))
    assert.equal(loadCount, 1)

    const newer = paginator.goTo({ index: -1 }, { relocationID: 'newer-load' })
    assert.deepEqual(await older, {
        ignored: true,
        reason: 'rendererNavigationSuperseded',
    })
    assert.equal(await newer, false)

    resolveSection('late-section-url')
    await new Promise(resolve => setImmediate(resolve))
    assert.equal(unloadCount, 1)
    assert.equal(paginator.navigationInFlight, false)
})

test('destroying a paginator settles suspended direct navigation and releases its late section reference', async () => {
    const paginator = new Paginator()
    let resolveSection
    let unloadCount = 0
    paginator.sections = [{
        id: 'destroyed-chapter.xhtml',
        linear: 'yes',
        load() {
            return new Promise(resolve => { resolveSection = resolve })
        },
        unload() { unloadCount += 1 },
    }]

    const navigation = paginator.goTo({ index: 0 }, {
        relocationID: 'destroyed-navigation',
    })
    while (!resolveSection) await new Promise(resolve => setImmediate(resolve))

    paginator.destroy()
    assert.deepEqual(await navigation, {
        ignored: true,
        reason: 'rendererDestroyed',
    })
    assert.equal(paginator.navigationInFlight, false)

    resolveSection('late-destroyed-section-url')
    await new Promise(resolve => setImmediate(resolve))
    assert.equal(unloadCount, 1)
})

test('destroying a paginator promptly settles physical navigation suspended in metrics', async () => {
    const paginator = new Paginator()
    paginator.sections = []

    let resolveMetrics
    paginator.pageMetrics = () => new Promise(resolve => {
        resolveMetrics = resolve
    })

    const navigation = paginator.next(null, {
        ignoreIfPageTurnInFlight: true,
    })
    while (!resolveMetrics) await new Promise(resolve => setImmediate(resolve))
    assert.equal(paginator.navigationInFlight, true)

    paginator.destroy()
    assert.deepEqual(await navigation, {
        ignored: true,
        reason: 'rendererDestroyed',
    })
    assert.equal(paginator.navigationInFlight, false)

    resolveMetrics({
        page: 1,
        pages: 3,
        start: 0,
        size: 100,
        viewSize: 100,
        end: 100,
    })
    await new Promise(resolve => setImmediate(resolve))
    assert.equal(paginator.navigationInFlight, false)
})

test('destroying a paginator promptly settles physical navigation suspended in section loading', async () => {
    const paginator = new Paginator()
    let resolveSection
    let unloadCount = 0
    paginator.sections = [{
        id: 'physical-destroyed-chapter.xhtml',
        linear: 'yes',
        load() {
            return new Promise(resolve => { resolveSection = resolve })
        },
        unload() { unloadCount += 1 },
    }]
    paginator.pageMetrics = async () => ({
        page: 1,
        pages: 3,
        start: 0,
        size: 100,
        viewSize: 100,
        end: 100,
    })

    const navigation = paginator.next(null, {
        ignoreIfPageTurnInFlight: true,
    })
    while (!resolveSection) await new Promise(resolve => setImmediate(resolve))
    assert.equal(paginator.navigationInFlight, true)

    paginator.destroy()
    assert.deepEqual(await navigation, {
        ignored: true,
        reason: 'rendererDestroyed',
    })
    assert.equal(paginator.navigationInFlight, false)

    resolveSection('late-physical-section-url')
    await new Promise(resolve => setImmediate(resolve))
    assert.equal(unloadCount, 1)
    assert.equal(paginator.navigationInFlight, false)
})

test('superseded direct navigation cannot resume mutation-capable scroll work', async () => {
    const paginator = new Paginator()
    paginator.open({
        dir: 'ltr',
        sections: [{
            id: 'chapter.xhtml',
            linear: 'yes',
            load: async () => null,
            unload() {},
        }],
    })

    let resolveOlderScroll
    let scrollCalls = 0
    const mutations = []
    paginator.scrollToAnchor = async (_anchor, _select, requireCurrent) => {
        scrollCalls += 1
        if (scrollCalls === 1) {
            await new Promise(resolve => { resolveOlderScroll = resolve })
            requireCurrent?.()
            mutations.push('older')
            return
        }
        requireCurrent?.()
        mutations.push('newer')
    }

    const older = paginator.goTo({ index: 0, anchor: 0 }, {
        relocationID: 'older-scroll',
    })
    while (!resolveOlderScroll) await new Promise(resolve => setImmediate(resolve))

    const newer = paginator.goTo({ index: 0, anchor: 0.5 }, {
        relocationID: 'newer-scroll',
    })
    assert.deepEqual(await older, {
        ignored: true,
        reason: 'rendererNavigationSuperseded',
    })
    assert.equal(await newer, true)
    assert.deepEqual(mutations, ['newer'])

    resolveOlderScroll()
    await new Promise(resolve => setImmediate(resolve))
    assert.deepEqual(mutations, ['newer'])
    paginator.destroy()
})

test('deferred past-content correction cannot observe a newer same-section navigation', async () => {
    const originalRequestAnimationFrame = globalThis.requestAnimationFrame
    const scheduledFrames = []
    globalThis.requestAnimationFrame = callback => {
        scheduledFrames.push(callback)
        return scheduledFrames.length
    }

    const paginator = new Paginator()
    paginator.open({
        dir: 'ltr',
        sections: [{
            id: 'chapter.xhtml',
            linear: 'yes',
            load: async () => null,
            unload() {},
        }],
    })
    paginator.scrollToAnchor = async (_anchor, _select, requireCurrent) => {
        requireCurrent?.()
    }
    let metricsCalls = 0
    paginator.pageMetrics = async () => {
        metricsCalls += 1
        return {
            index: 0,
            page: 1,
            pages: 3,
            start: 0,
            size: 100,
            viewSize: 100,
            end: 100,
            scrolled: false,
            vertical: false,
            rtl: false,
        }
    }

    try {
        assert.equal(await paginator.goTo({ index: 0, anchor: 0 }, {
            relocationID: 'older-anchor',
        }), true)
        assert.equal(scheduledFrames.length, 1)

        assert.equal(await paginator.goTo({ index: 0, anchor: 0.5 }, {
            relocationID: 'newer-anchor',
        }), true)
        assert.equal(scheduledFrames.length, 2)
        metricsCalls = 0

        const olderOuterFrame = scheduledFrames.shift()
        olderOuterFrame(performance.now())
        const olderInnerFrame = scheduledFrames.pop()
        olderInnerFrame(performance.now())
        await new Promise(resolve => setImmediate(resolve))
        assert.equal(metricsCalls, 0)
    } finally {
        globalThis.requestAnimationFrame = originalRequestAnimationFrame
        paginator.destroy()
    }
})

test('an admitted physical turn invalidates an older deferred past-content correction', async () => {
    const originalRequestAnimationFrame = globalThis.requestAnimationFrame
    const scheduledFrames = []
    globalThis.requestAnimationFrame = callback => {
        scheduledFrames.push(callback)
        return scheduledFrames.length
    }

    const paginator = new Paginator()
    paginator.open({
        dir: 'ltr',
        sections: [{
            id: 'chapter.xhtml',
            linear: 'yes',
            load: async () => null,
            unload() {},
        }],
    })
    paginator.scrollToAnchor = async (_anchor, _select, requireCurrent) => {
        requireCurrent?.()
    }
    let metricsCalls = 0
    paginator.pageMetrics = async () => {
        metricsCalls += 1
        return {
            index: 0,
            page: 1,
            pages: 3,
            start: 100,
            size: 100,
            viewSize: 100,
            end: 200,
            scrolled: false,
            vertical: false,
            rtl: false,
        }
    }

    try {
        assert.equal(await paginator.goTo({ index: 0, anchor: 0 }, {
            relocationID: 'anchor-before-turn',
        }), true)
        assert.equal(scheduledFrames.length, 1)

        assert.equal(await paginator.next(), false)
        metricsCalls = 0

        scheduledFrames.shift()(performance.now())
        scheduledFrames.shift()(performance.now())
        await new Promise(resolve => setImmediate(resolve))
        assert.equal(metricsCalls, 0)
    } finally {
        globalThis.requestAnimationFrame = originalRequestAnimationFrame
        paginator.destroy()
    }
})

test('a rejected chapter load retires only its own dispatched navigation and propagates the error', async () => {
    const paginator = new Paginator()
    const failure = new Error('chapter unavailable')
    paginator.sections = [{ id: 'broken.xhtml', linear: 'yes', load: async () => { throw failure }, unload() {} }]
    const starts = [], failures = []
    paginator.addEventListener('goTo', event => starts.push(event.detail))
    paginator.addEventListener('goToFailed', event => failures.push(event.detail))
    try {
        assert.equal(await paginator.goTo({ index: -1 }), false)
        assert.equal(failures.length, 0)
        for (let attempt = 0; attempt < 2; attempt++) {
            await assert.rejects(paginator.goTo({ index: 0 }), error => error === failure)
            assert.equal(failures.length, attempt + 1)
            assert.equal(failures[attempt].navigation, starts[attempt])
            assert.equal(failures[attempt].reason, 'chapter unavailable')
            assert.equal(paginator.navigationInFlight, false)
        }
        assert.notEqual(starts[0], starts[1])
    } finally {
        paginator.destroy()
    }
})

async function paginatorEndcapFixture(t, loadBeginning) {
    const originalCreateElement = document.createElement
    const originalCreateRange = document.createRange
    document.createRange = makeLayoutDocument().createRange
    document.createElement = name => {
        const node = makeLayoutNode()
        if (name === 'iframe') {
            node.contentDocument = makeLayoutDocument()
            Object.defineProperty(node, 'src', {
                set() { setImmediate(() => node.dispatchEvent(new Event('load'))) },
            })
        }
        return node
    }
    const paginator = new Paginator()
    t.after(() => {
        paginator.destroy()
        document.createElement = originalCreateElement
        document.createRange = originalCreateRange
    })
    const container = paginator.shadowRoot.nodes.get('container')
    container.clientWidth = 800
    container.clientHeight = 1000
    paginator.open({ dir: 'ltr', sections: [
        { id: 'beginning.xhtml', linear: 'yes', load: loadBeginning, unload() {} },
        { id: 'middle.xhtml', linear: 'yes', load: async () => 'middle-document', unload() {} },
        { id: 'last.xhtml', linear: 'yes', load: async () => 'last-document', unload() {} },
    ] })
    assert.equal(await paginator.goTo({ index: 2, anchor: 0 }), true)
    const events = []
    const endcap = paginator.bookEndcap = {
        visible: true,
        leave(options) {
            if (!this.visible) return false
            this.visible = false
            events.push(['leave', paginator.displayedIndex])
            this.onLeave?.(options)
            return true
        },
    }
    paginator.addEventListener('relocate', ({ detail }) => {
        events.push(['relocate', detail.index, detail.relocationID, endcap.visible])
    })
    return { paginator, endcap, events }
}

test('committing a new chapter retires partial wheel input from the previous page', async t => {
    const { paginator, endcap } = await paginatorEndcapFixture(t, async () => 'beginning-document')
    endcap.visible = false
    const schedule = globalThis.setTimeout
    const wheelTimer = {}
    globalThis.setTimeout = (callback, delay, ...args) =>
        delay === 150 ? wheelTimer : schedule(callback, delay, ...args)
    t.after(() => { globalThis.setTimeout = schedule })

    const turns = [], chevrons = []
    paginator.next = async () => { turns.push('forward'); return false }
    paginator.addEventListener('sideNavChevronOpacity', event => chevrons.push(event.detail))
    const wheel = deltaX => {
        const event = new Event('wheel', { cancelable: true })
        Object.assign(event, { deltaX, deltaY: 0, deltaMode: 0 })
        paginator.dispatchEvent(event)
    }

    wheel(-8)
    assert.equal(chevrons.at(-1).rightOpacity > 0, true)
    assert.equal(await paginator.goTo({ index: 1, anchor: 0 }), true)
    wheel(-5)
    assert.deepEqual(turns, [], 'the destination cannot inherit the old gesture')
    assert.equal(chevrons.at(-1).rightOpacity, 0)
    wheel(-8)
    assert.deepEqual(turns, ['forward'])
})

test('backward navigation leaves the endcap with a direction and keeps the displayed page', async t => {
    const { paginator, endcap, events } = await paginatorEndcapFixture(t, async () => 'beginning-document')
    const departures = []
    endcap.onLeave = options => departures.push(options)

    assert.deepEqual(await paginator.prev(undefined, { allowBookEndcap: false }), { authoritativeNoMove: true })
    assert.equal(endcap.visible, true)
    assert.deepEqual(departures, [])
    assert.deepEqual(await paginator.prev(), { authoritativeNoMove: true, endcapNavigation: true })
    assert.equal(endcap.visible, false)
    assert.deepEqual(departures, [{ pageTurnDirection: 'backward' }])
    assert.deepEqual(events, [['leave', 2]])
    assert.equal(paginator.displayedIndex, 2)
})

test('rapid jumps wait for the original rollback even when the intermediate jump is cancelled', { timeout: 5000 }, async t => {
    const { paginator, endcap } = await paginatorEndcapFixture(t, async () => 'beginning-document')
    endcap.visible = false
    const container = paginator.shadowRoot.nodes.get('container')
    const reflow = Promise.withResolvers()
    const resume = Promise.withResolvers()
    const render = paginator.render.bind(paginator)
    paginator.render = async () => {
        reflow.resolve()
        await resume.promise
        return render()
    }
    const failed = assert.rejects(paginator.goTo({ index: 1, anchor() {
        container.clientWidth = 600
        throw new Error('fragment unavailable')
    } }), /fragment unavailable/)
    await reflow.promise
    const starts = []
    paginator.addEventListener('goTo', ({ detail }) => starts.push(detail.index))
    const intermediate = paginator.goTo({ index: 1 })
    const latest = paginator.goTo({ index: 0 })
    try {
        assert.equal((await intermediate).reason, 'rendererNavigationSuperseded')
        await new Promise(resolve => setImmediate(resolve))
        assert.deepEqual(starts, [])
    } finally {
        resume.resolve()
        await failed
        await latest
    }
    assert.deepEqual(starts, [0])
    assert.equal(paginator.displayedIndex, 0)
})

test('rollback applies a second resize observed while the restored page is expanding', async t => {
    const { paginator } = await paginatorEndcapFixture(t, async () => 'beginning-document')
    const container = paginator.shadowRoot.nodes.get('container')
    const observer = resizeObservers.find(entry => entry.observed.has(container))
    const sizes = paginator.sizes.bind(paginator)
    let measurements = 0
    await assert.rejects(paginator.goTo({ index: 1, anchor() {
        container.clientWidth = 600
        paginator.sizes = async () => {
            const measured = await sizes()
            // The render signature and then the layout measure the viewport.
            if (measured.width === 600 && ++measurements === 2) {
                container.clientWidth = 480
                observer.callback([{ contentRect: { width: 480, height: 1000, top: 0, left: 0 } }])
            }
            return measured
        }
        throw new Error('fragment unavailable')
    } }), /fragment unavailable/)
    assert.equal(measurements, 2)
    assert.equal((await paginator.pageMetrics()).size, 480)
})

test('a render measurement completing after teardown cannot render a discarded view', async t => {
    const { paginator } = await paginatorEndcapFixture(t, async () => 'beginning-document')
    const measurement = Promise.withResolvers()
    paginator.sizes = () => measurement.promise
    const rendering = paginator.render()
    paginator.destroy()
    measurement.resolve({ width: 600, height: 1000 })
    await rendering
})

test('destroy during rollback measurement preserves the original navigation failure', { timeout: 2000 }, async t => {
    const { paginator } = await paginatorEndcapFixture(t, async () => 'beginning-document')
    const container = paginator.shadowRoot.nodes.get('container')
    let measured = false
    await assert.rejects(paginator.goTo({ index: 1, anchor() {
        container.clientWidth = 600
        paginator.sizes = async () => {
            measured = true
            paginator.destroy()
            return new Promise(() => {}) // A backgrounded view may never get another frame.
        }
        throw new Error('fragment unavailable')
    } }), /fragment unavailable/)
    assert.equal(measured, true)
    assert.equal(paginator.navigationInFlight, false)
})

test('paginator confirms an index-only jump from the endcap after a failed chapter load', async t => {
    const { paginator, endcap, events } = await paginatorEndcapFixture(t, async () => {
        throw new Error('chapter unavailable')
    })
    const options = { requireNavigationReceipt: true, relocationID: 'return' }
    await assert.rejects(paginator.goTo({ index: 0 }, options), /chapter unavailable/)
    assert.equal(endcap.visible, true)
    assert.deepEqual(events, [])

    assert.equal(await paginator.goTo({ index: 2 }, options), true)
    assert.deepEqual(events, [['leave', 2], ['relocate', 2, 'return', false]])
    assert.equal(await paginator.goTo({ index: 2 }, options), false)
    assert.equal(events.length, 2)
})

test('paginator keeps the endcap on failed Book Action navigation and leaves on committed retry', async t => {
    let attempts = 0
    const { paginator, endcap, events } = await paginatorEndcapFixture(t, async () => {
        if (++attempts === 1) throw new Error('beginning load failed')
        return 'beginning-document'
    })
    const target = { index: 0, anchor: 0, bookAction: true }
    await assert.rejects(paginator.goTo(target, { relocationID: 'failed' }), /beginning load failed/)
    assert.equal(endcap.visible, true)
    assert.equal(paginator.displayedIndex, 2)
    await paginator.scrollToAnchor(0, false)
    assert.deepEqual(events, [], 'A layout reanchor behind the endcap cannot retire the retry')

    assert.equal(await paginator.goTo(target, { relocationID: 'retry' }), true)
    assert.deepEqual(events, [['leave', 0], ['relocate', 0, 'retry', false]])

    // A same-section retry also needs a receipt for its already-committed frame.
    endcap.visible = true
    events.length = 0
    assert.equal(await paginator.goTo(target, { relocationID: 'same-section' }), true)
    assert.deepEqual(events, [['leave', 0], ['relocate', 0, 'same-section', false]])
})

test('paginator lets ordinary navigation supersede a Book Action staging behind the endcap', async t => {
    let beginLoad
    let finishLoad
    const loadStarted = new Promise(resolve => { beginLoad = resolve })
    const source = new Promise(resolve => { finishLoad = resolve })
    t.after(() => finishLoad('late-beginning-document'))
    const { paginator, endcap, events } = await paginatorEndcapFixture(t, () => {
        beginLoad()
        return source
    })
    const pending = paginator.goTo({ index: 0, anchor: 0, bookAction: true }, { relocationID: 'old' })
    await loadStarted
    assert.equal(endcap.visible, true)
    const successor = paginator.goTo({ index: 1, anchor: 0 }, { relocationID: 'user' })
    assert.equal((await pending).reason, 'rendererNavigationSuperseded')
    assert.equal(await successor, true)
    finishLoad('late-beginning-document')
    await new Promise(resolve => setImmediate(resolve))
    assert.deepEqual(events, [['leave', 2], ['relocate', 1, 'user', false]])
    assert.equal(paginator.displayedIndex, 1)
})

test('paginator rechecks ownership when leaving the endcap reenters navigation', async t => {
    const { paginator, endcap, events } = await paginatorEndcapFixture(t, async () => 'beginning-document')
    let successor
    endcap.onLeave = () => {
        successor = paginator.goTo({ index: 1, anchor: 0 }, { relocationID: 'user' })
    }
    const result = await paginator.goTo({ index: 0, anchor: 0, bookAction: true }, { relocationID: 'old' })
    assert.equal(result.reason, 'rendererNavigationSuperseded')
    assert.equal(await successor, true)
    assert.deepEqual(events, [['leave', 0], ['relocate', 1, 'user', false]])
})

test('reverting layout A -> B -> A while B is in flight renders A instead of leaving DOM stuck at B', async () => {
    const originalCreateElement = document.createElement
    const originalCreateRange = document.createRange
    const originalRAF = globalThis.requestAnimationFrame

    let holdNextRAF = false
    let heldExpandCallback = null
    let expandHeldResolve = null
    const expandHeld = new Promise(resolve => { expandHeldResolve = resolve })
    const releaseHeldExpand = () => {
        if (heldExpandCallback) {
            const cb = heldExpandCallback
            heldExpandCallback = null
            cb(performance.now())
        }
    }
    globalThis.requestAnimationFrame = cb => {
        if (holdNextRAF) {
            holdNextRAF = false
            heldExpandCallback = cb
            expandHeldResolve?.()
            return 99
        }
        setImmediate(() => cb(performance.now()))
        return 1
    }

    const doc = makeLayoutDocument()
    doc.body.dataset.mnbFoliateWritingDirection = 'horizontal'
    doc.body.dataset.mnbFoliateWritingMode = 'horizontal-tb'
    doc.body.getElementsByTagName = () => []
    doc.createRange = () => ({
        collapsed: true,
        selectNodeContents() {},
        collapse() { this.collapsed = true },
        cloneRange() { return this },
        getBoundingClientRect: () => ({ width: 400, height: 800, left: 0, top: 0 }),
    })
    document.createRange = doc.createRange
    document.createElement = name => {
        const node = makeLayoutNode()
        if (name === 'iframe') {
            Object.defineProperty(node, 'src', {
                set() {
                    node.contentDocument = doc
                    setImmediate(() => node.dispatchEvent(new Event('load')))
                },
            })
        }
        return node
    }

    const paginator = new Paginator()
    const container = paginator.shadowRoot.nodes.get('container')
    container.clientWidth = 400
    container.clientHeight = 800
    paginator.shadowRoot.nodes.get('top').clientHeight = 800
    paginator.open({
        dir: 'ltr',
        sections: [{
            id: 'revert.xhtml',
            linear: 'yes',
            load: async () => 'ebook://ebook/processed-section?subpath=revert.xhtml',
            unload() {},
        }],
    })
    const appliedWidths = []
    const originalSetProperty = doc.documentElement.style.setProperty.bind(doc.documentElement.style)
    doc.documentElement.style.setProperty = (name, value, priority) => {
        if (name === 'width') {
            appliedWidths.push(value)
            if (value === '500px') {
                // Hold the expand() animation frame inside view.render(layoutB) so renderB
                // remains in flight with 500px applied while #lastTypographyRenderSignature is still 400px.
                holdNextRAF = true
            }
        }
        return originalSetProperty(name, value, priority)
    }
    try {
        await paginator.goTo({ index: 0, anchor: 0 })
        assert.equal(appliedWidths.at(-1), '400px')
        appliedWidths.length = 0

        container.clientWidth = 500
        const renderB = paginator.renderIfContainerSizeChanged('resize-to-b')
        await expandHeld
        assert.deepEqual(appliedWidths, ['500px'])

        // Revert to A (400px) while B (500px) is actively mid-render.
        container.clientWidth = 400
        const renderA = paginator.renderIfContainerSizeChanged('revert-to-a')
        // Allow renderA's sizes() RAF to resolve and enter Paginator.render() while renderB is still held.
        await new Promise(r => setImmediate(r))
        await new Promise(r => setImmediate(r))
        releaseHeldExpand()

        await Promise.all([renderB, renderA])
        assert.deepEqual(appliedWidths, ['500px', '400px'])
    } finally {
        releaseHeldExpand()
        paginator.destroy()
        document.createElement = originalCreateElement
        document.createRange = originalCreateRange
        globalThis.requestAnimationFrame = originalRAF
    }
})

test('failed paginator.render does not poison #lastTypographyRenderSignature and allows retry', async () => {
    const originalCreateElement = document.createElement
    const originalCreateRange = document.createRange
    const originalRAF = globalThis.requestAnimationFrame

    globalThis.requestAnimationFrame = cb => {
        setImmediate(() => cb(performance.now()))
        return 1
    }
    const doc = makeLayoutDocument()
    doc.body.dataset.mnbFoliateWritingDirection = 'horizontal'
    doc.body.dataset.mnbFoliateWritingMode = 'horizontal-tb'
    doc.body.getElementsByTagName = () => []
    doc.createRange = () => ({
        collapsed: true,
        selectNodeContents() {},
        collapse() { this.collapsed = true },
        cloneRange() { return this },
        getBoundingClientRect: () => ({ width: 400, height: 800, left: 0, top: 0 }),
    })
    document.createRange = doc.createRange
    document.createElement = name => {
        const node = makeLayoutNode()
        if (name === 'iframe') {
            Object.defineProperty(node, 'src', {
                set() {
                    node.contentDocument = doc
                    setImmediate(() => node.dispatchEvent(new Event('load')))
                },
            })
        }
        return node
    }

    const paginator = new Paginator()
    const container = paginator.shadowRoot.nodes.get('container')
    container.clientWidth = 400
    container.clientHeight = 800
    paginator.shadowRoot.nodes.get('top').clientHeight = 800
    paginator.open({
        dir: 'ltr',
        sections: [{
            id: 'retry-after-fail.xhtml',
            linear: 'yes',
            load: async () => 'ebook://ebook/processed-section?subpath=retry-after-fail.xhtml',
            unload() {},
        }],
    })
    const appliedWidths = []
    let failNext500 = false
    const originalSetProperty = doc.documentElement.style.setProperty.bind(doc.documentElement.style)
    doc.documentElement.style.setProperty = (name, value, priority) => {
        if (name === 'width' && value === '500px' && failNext500) {
            failNext500 = false
            throw new Error('transient columnize failure')
        }
        if (name === 'width') appliedWidths.push(value)
        return originalSetProperty(name, value, priority)
    }
    try {
        await paginator.goTo({ index: 0, anchor: 0 })
        assert.equal(appliedWidths.at(-1), '400px')
        appliedWidths.length = 0

        container.clientWidth = 500
        failNext500 = true
        await assert.rejects(
            () => paginator.renderIfContainerSizeChanged('failing-render'),
            /transient columnize failure/
        )
        assert.deepEqual(appliedWidths, [])

        // Retrying paginator.render() for the same 500px signature must not skip as already rendered.
        await paginator.render()
        assert.equal(appliedWidths.at(-1), '500px')
    } finally {
        paginator.destroy()
        document.createElement = originalCreateElement
        document.createRange = originalCreateRange
        globalThis.requestAnimationFrame = originalRAF
    }
})

test('a settled scroll in a chapter without reading markers produces a collapsed range', { timeout: 5000 }, async () => {
    const doc = makeLayoutDocument()
    await withProgressPaginator({ doc, flow: 'scrolled' }, async (paginator, container) => {
        assert.equal(await paginator.goTo({ index: 0, anchor: 0 }), true)
        container.dispatchEvent(new Event('scroll'))
        await new Promise(resolve => setTimeout(resolve, 500))
        const settled = new Promise(resolve => {
            paginator.addEventListener('relocate', ({ detail }) => {
                if (detail.reason === 'scroll') resolve(detail)
            })
        })
        container.scrollTop = 400
        container.dispatchEvent(new Event('scroll'))
        assert.equal((await settled).range.collapsed, true)
    })
})

test('destroying paginator during pending iframe load settles goTo instead of hanging', async () => {
    const originalCreateElement = document.createElement
    let assignedIframe = null
    document.createElement = name => {
        const node = makeLayoutNode()
        if (name === 'iframe') {
            Object.defineProperty(node, 'src', {
                set() { assignedIframe = node },
            })
        }
        return node
    }

    const paginator = new Paginator()
    const container = paginator.shadowRoot.nodes.get('container')
    container.clientWidth = 400
    container.clientHeight = 800
    paginator.shadowRoot.nodes.get('top').clientHeight = 800
    paginator.open({
        dir: 'ltr',
        sections: [{
            id: 'pending.xhtml',
            linear: 'yes',
            load: async () => 'ebook://ebook/processed-section?subpath=pending.xhtml',
            unload() {},
        }],
    })
    try {
        const pendingGoTo = paginator.goTo({ index: 0, anchor: 0 })
        await new Promise(r => setImmediate(r))
        assert.ok(assignedIframe)
        paginator.destroy()
        const settled = await Promise.race([
            pendingGoTo.then(() => 'resolved', () => 'rejected'),
            new Promise((_, reject) => setTimeout(() => reject(new Error('goTo hung after destroy during iframe load')), 500)),
        ])
        assert.ok(settled === 'resolved' || settled === 'rejected')
    } finally {
        paginator.destroy()
        document.createElement = originalCreateElement
    }
})

test('concurrent paginator.render calls with different signatures serialize and end on the latest layout', async () => {
    const originalCreateElement = document.createElement
    const originalCreateRange = document.createRange
    const originalRAF = globalThis.requestAnimationFrame

    globalThis.requestAnimationFrame = cb => {
        setImmediate(() => cb(performance.now()))
        return 1
    }
    const doc = makeLayoutDocument()
    doc.body.dataset.mnbFoliateWritingDirection = 'horizontal'
    doc.body.dataset.mnbFoliateWritingMode = 'horizontal-tb'
    doc.body.getElementsByTagName = () => []
    doc.createRange = () => ({
        collapsed: true,
        selectNodeContents() {},
        collapse() { this.collapsed = true },
        cloneRange() { return this },
        getBoundingClientRect: () => ({ width: 400, height: 800, left: 0, top: 0 }),
    })
    document.createRange = doc.createRange
    document.createElement = name => {
        const node = makeLayoutNode()
        if (name === 'iframe') {
            Object.defineProperty(node, 'src', {
                set() {
                    node.contentDocument = doc
                    setImmediate(() => node.dispatchEvent(new Event('load')))
                },
            })
        }
        return node
    }

    const paginator = new Paginator()
    const container = paginator.shadowRoot.nodes.get('container')
    container.clientWidth = 400
    container.clientHeight = 800
    paginator.shadowRoot.nodes.get('top').clientHeight = 800
    paginator.open({
        dir: 'ltr',
        sections: [{
            id: 'resize.xhtml',
            linear: 'yes',
            load: async () => 'ebook://ebook/processed-section?subpath=resize.xhtml',
            unload() {},
        }],
    })
    const appliedWidths = []
    const originalSetProperty = doc.documentElement.style.setProperty.bind(doc.documentElement.style)
    doc.documentElement.style.setProperty = (name, value, priority) => {
        if (name === 'width') appliedWidths.push(value)
        return originalSetProperty(name, value, priority)
    }
    try {
        await paginator.goTo({ index: 0, anchor: 0 })
        appliedWidths.length = 0
        // Trigger two overlapping renders with different container widths via the real resize path.
        container.clientWidth = 500
        const firstRender = paginator.renderIfContainerSizeChanged('resize-1')
        container.clientWidth = 620
        const secondRender = paginator.renderIfContainerSizeChanged('resize-2')
        await Promise.all([firstRender, secondRender])
        assert.equal(appliedWidths.at(-1), '620px')
    } finally {
        paginator.destroy()
        document.createElement = originalCreateElement
        document.createRange = originalCreateRange
        globalThis.requestAnimationFrame = originalRAF
    }
})
