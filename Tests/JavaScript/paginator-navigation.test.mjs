import assert from 'node:assert/strict'
import test from 'node:test'

class FakeClassList {
    constructor() { this.names = new Set() }
    add(...names) { for (const name of names) this.names.add(name) }
    remove(...names) { for (const name of names) this.names.delete(name) }
    contains(name) { return this.names.has(name) }
    toggle(name, force) {
        const next = force === undefined ? !this.names.has(name) : !!force
        if (next) this.names.add(name)
        else this.names.delete(name)
        return next
    }
}

class FakeNode extends EventTarget {
    constructor() {
        super()
        this.listeners = new Map()
        this.style = { setProperty() {}, removeProperty() {} }
        this.classList = new FakeClassList()
        this.children = []
        this.dataset = {}
        this.scrollLeft = 0
        this.scrollTop = 0
        this.attributes = new Map()
    }
    setAttribute(name, value) { this.attributes.set(name, String(value)) }
    getAttribute(name) { return this.attributes.get(name) ?? null }
    removeAttribute(name) { this.attributes.delete(name) }
    cloneNode() { return new FakeNode() }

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

const makeLayoutDocument = () => {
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
        getBoundingClientRect: () => ({ width: 3200, height: 1000, left: 0, top: 0 }),
    })
    return doc
}

const {
    Paginator,
    debounce,
    manabiAnimate,
    manabiCommitPaginatorDocumentState,
    manabiRunAnimationFrameOperation,
    uncollapse,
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
    const inputTypes = ['touchstart', 'touchmove', 'touchend', 'load', 'wheel']

    paginator.open(book)
    for (const type of inputTypes) assert.equal(paginator.listenerCount(type), 1, type)

    paginator.destroy()
    for (const type of inputTypes) assert.equal(paginator.listenerCount(type), 0, type)

    paginator.open(book)
    for (const type of inputTypes) assert.equal(paginator.listenerCount(type), 1, type)
    paginator.destroy()
})

test('instant chapter wheel respects nested scrolling and retires its document listener', async () => {
    const originalCreateElement = document.createElement
    const originalCreateRange = document.createRange
    const docs = [makeLayoutDocument(), makeLayoutDocument()]
    const style = { writingMode: 'horizontal-tb', direction: 'ltr', display: 'block', overflowX: 'auto' }
    const scrollBox = { nodeType: 1, ownerDocument: docs[0], scrollLeft: 50, scrollWidth: 300, clientWidth: 200 }
    docs[0].defaultView.getComputedStyle = element => element === scrollBox ? style : globalThis.getComputedStyle(element)
    document.createRange = docs[0].createRange
    document.createElement = name => {
        const node = makeLayoutNode()
        if (name === 'iframe') Object.defineProperty(node, 'src', {
            set(url) {
                node.contentDocument = url === 'chapter-1' ? docs[1] : docs[0]
                setImmediate(() => node.dispatchEvent(new Event('load')))
            },
        })
        return node
    }
    const paginator = new Paginator()
    const container = paginator.shadowRoot.nodes.get('container')
    container.clientWidth = 800
    container.clientHeight = 1000
    paginator.shadowRoot.nodes.get('top').clientHeight = 1000
    paginator.open({ dir: 'ltr', sections: [0, 1].map(index => ({
        id: `chapter-${index}`, linear: 'yes', load: async () => `chapter-${index}`, unload() {},
    })) })
    const wheel = () => {
        const event = new Event('wheel', { cancelable: true })
        Object.defineProperties(event, {
            deltaX: { value: -30 }, deltaY: { value: 0 }, deltaMode: { value: 0 },
            composedPath: { value: () => [scrollBox, docs[0].body, docs[0].documentElement, docs[0]] },
        })
        docs[0].dispatchEvent(event)
        return event.defaultPrevented
    }
    try {
        assert.equal(await paginator.goTo({ index: 0, anchor: 0 }), true)
        let turns = 0
        paginator.next = async () => { turns += 1; return false }
        assert.equal(wheel(), false, 'nested box owns its remaining scroll range')
        scrollBox.scrollLeft = 0
        style.overscrollBehaviorX = 'contain'
        assert.equal(wheel(), false, 'contained edge stays with nested box')
        style.overscrollBehaviorX = 'auto'
        assert.equal(wheel(), true, 'uncontained edge pages the live chapter')
        assert.equal(turns, 1)
        assert.equal(await paginator.goTo({ index: 1, anchor: 0 }), true)
        assert.equal(wheel(), false, 'old chapter no longer owns input')
        assert.equal(turns, 1)
    } finally {
        paginator.destroy()
        document.createElement = originalCreateElement
        document.createRange = originalCreateRange
    }
})

test('instant wheel input cannot carry partial travel across a lookup', () => {
    const previousBody = document.body
    document.body = new FakeNode()
    const paginator = new Paginator()
    paginator.open({ dir: 'ltr', sections: [] })
    const turns = []
    paginator.next = async () => { turns.push('forward'); return true }
    const wheel = deltaX => {
        const event = new Event('wheel', { cancelable: true })
        Object.assign(event, { deltaX, deltaY: 0, deltaMode: 0 })
        paginator.dispatchEvent(event)
        return event.defaultPrevented
    }
    try {
        assert.equal(wheel(-8), true)
        document.body.dataset.mnbLookupPopoverPresented = 'true'
        assert.equal(wheel(-25), false)
        delete document.body.dataset.mnbLookupPopoverPresented
        assert.equal(wheel(-6), true)
        assert.deepEqual(turns, [])
        // Native lookup can open and close between two wheel events.
        paginator.cancelPageGesturesForLookup()
        assert.equal(wheel(-8), true)
        assert.deepEqual(turns, [])
        assert.equal(wheel(-6), true)
        assert.deepEqual(turns, ['forward'])
    } finally {
        document.body = previousBody
        paginator.destroy()
    }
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
            const container = paginator.shadowRoot.nodes.get('container')
            container.clientWidth = 800
            container.clientHeight = 1000
            paginator.shadowRoot.nodes.get('top').clientHeight = 1000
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
    const container = paginator.shadowRoot.nodes.get('container')
    container.clientWidth = 800
    container.clientHeight = 1000
    paginator.shadowRoot.nodes.get('top').clientHeight = 1000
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
    const container = paginator.shadowRoot.nodes.get('container')
    container.clientWidth = 800
    container.clientHeight = 1000
    paginator.shadowRoot.nodes.get('top').clientHeight = 1000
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
    const container = paginator.shadowRoot.nodes.get('container')
    container.clientWidth = 800
    container.clientHeight = 1000
    paginator.shadowRoot.nodes.get('top').clientHeight = 1000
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
    const container = paginator.shadowRoot.nodes.get('container')
    container.clientWidth = 800
    container.clientHeight = 1000
    paginator.shadowRoot.nodes.get('top').clientHeight = 1000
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

test('cross-chapter slide peeks a spinner sheet without loading the neighbor chapter until commit', async () => {
    const originalCreateElement = document.createElement
    const originalCreateRange = document.createRange
    const doc0 = makeLayoutDocument()
    const doc1 = makeLayoutDocument()
    doc1.location = { href: 'ebook://ebook/processed-section?subpath=chapter2.xhtml' }
    let loadCount0 = 0
    let loadCount1 = 0
    const docs = [doc0, doc1]
    document.createRange = () => ({
        selectNodeContents() {},
        getBoundingClientRect: () => ({ width: 800, height: 1000, left: 0, top: 0 }),
    })
    document.createElement = name => {
        const node = makeLayoutNode()
        if (name === 'iframe') {
            Object.defineProperty(node, 'src', {
                set(url) {
                    node.contentDocument = url.includes('chapter2') ? docs[1] : docs[0]
                    setImmediate(() => node.dispatchEvent(new Event('load')))
                },
            })
        }
        return node
    }
    const paginator = new Paginator()
    const container = paginator.shadowRoot.nodes.get('container')
    container.clientWidth = 800
    container.clientHeight = 1000
    paginator.shadowRoot.nodes.get('top').clientHeight = 1000
    paginator.open({
        dir: 'rtl',
        sections: [
            {
                id: 'title.xhtml',
                linear: 'yes',
                load: async () => { loadCount0 += 1; return 'ebook://ebook/processed-section?subpath=title.xhtml' },
                unload() {},
            },
            {
                id: 'chapter2.xhtml',
                linear: 'yes',
                load: async () => { loadCount1 += 1; return 'ebook://ebook/processed-section?subpath=chapter2.xhtml' },
                unload() {},
            },
        ],
    })
    try {
        assert.equal(await paginator.goTo({ index: 0, anchor: 0 }), true)
        assert.equal(loadCount0, 1)
        assert.equal(loadCount1, 0)

        // Synchronous preparation immediately produces the cross-chapter spinner sheet without touching sections[1].load().
        const syncTurn = paginator.preparePageTurnSync(1)
        assert.ok(syncTurn, 'Expected synchronous cross-chapter spinner sheet preparation')
        assert.equal(syncTurn.isChapterLoading, true)
        assert.equal(loadCount1, 0, 'Cross-chapter peek must not preload destination chapter')
        assert.equal(paginator.pageTurnPreviewActive, true)
        assert.equal(paginator.pageTurnPreviewCovering, false)
        const spinnerSheet = paginator.shadowRoot.children.find(node =>
            node.classList.contains('mnb-slide-chapter-loading')
        )
        assert.ok(spinnerSheet, 'Expected mnb-slide-chapter-loading sheet in shadow root')
        assert.equal(
            spinnerSheet.children.some(child => child.className === 'mnb-slide-chapter-spinner'),
            true
        )

        // Cancelling the swipe cleans up without ever loading section 1.
        syncTurn.update(0.4)
        syncTurn.cancel()
        assert.equal(paginator.pageTurnPreviewActive, false)
        assert.equal(loadCount1, 0)

        // Committing covers #top with the spinner sheet, loads section 1, and removes the sheet after display.
        const turn = await paginator.preparePageTurn(1)
        assert.equal(turn.isChapterLoading, true)
        assert.equal(loadCount1, 0)
        let coveringDuringGoTo = false
        paginator.addEventListener('goTo', () => {
            coveringDuringGoTo = paginator.pageTurnPreviewCovering
        }, { once: true })
        const moved = await turn.commit({ allowBookEndcap: false })
        assert.equal(moved, true)
        assert.equal(coveringDuringGoTo, true, 'Spinner sheet should cover #top during cross-chapter goTo')
        assert.equal(loadCount1, 1)
        assert.equal(paginator.displayedIndex, 1)
        assert.equal(paginator.pageTurnPreviewActive, false)
        assert.equal(paginator.pageTurnPreviewCovering, false)
    } finally {
        paginator.destroy()
        document.createElement = originalCreateElement
        document.createRange = originalCreateRange
    }
})

test('goTo emits goToFailed when section load rejects after dispatching goTo', async () => {
    const paginator = new Paginator()
    const container = paginator.shadowRoot.nodes.get('container')
    container.clientWidth = 800
    container.clientHeight = 1000
    paginator.shadowRoot.nodes.get('top').clientHeight = 1000
    paginator.open({
        dir: 'ltr',
        sections: [
            {
                id: 'broken.xhtml',
                linear: 'yes',
                load: async () => { throw new Error('chapterLoadBoom') },
                unload() {},
            },
        ],
    })
    const events = []
    paginator.addEventListener('goTo', () => events.push('goTo'))
    paginator.addEventListener('goToFailed', e => events.push(`goToFailed:${e.detail.reason}`))
    try {
        await assert.rejects(
            paginator.goTo({ index: 0, anchor: 0 }),
            /chapterLoadBoom/
        )
        assert.deepEqual(events, ['goTo', 'goToFailed:chapterLoadBoom'])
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

test('aborting a held scrub release fences paginator relocation without a successor', { timeout: 5000 }, async t => {
    const { paginator, endcap, events } = await paginatorEndcapFixture(t, async () => 'beginning-document')
    endcap.visible = false
    const entered = Promise.withResolvers()
    const resume = Promise.withResolvers()
    t.after(() => resume.resolve())
    const scrollToAnchor = paginator.scrollToAnchor
    let moved = false
    paginator.scrollToAnchor = async (_anchor, _select, requireCurrent) => {
        entered.resolve()
        await resume.promise
        requireCurrent?.()
        moved = true
    }
    const abort = new AbortController()
    const navigation = paginator.goTo({ index: 2, anchor: 0.5 }, {
        requireNavigationReceipt: true,
        relocationID: 'scrub',
        signal: abort.signal,
    })
    await entered.promise
    abort.abort()
    assert.deepEqual(await navigation, { ignored: true, reason: 'rendererNavigationAborted' })
    assert.equal(paginator.navigationInFlight, false)

    resume.resolve()
    await new Promise(resolve => setImmediate(resolve))
    assert.equal(moved, false)
    assert.equal(paginator.displayedIndex, 2)
    assert.deepEqual(events, [])

    paginator.scrollToAnchor = scrollToAnchor
    assert.equal(await paginator.goTo({ index: 1, anchor: 0 }, { relocationID: 'ordinary' }), true)
    assert.equal(paginator.displayedIndex, 1)
    assert.deepEqual(events, [['relocate', 1, 'ordinary', false]])
})

test('closing Read Aloud during page measurement cannot redirect a later reflow', async t => {
    const { paginator, endcap, events } = await paginatorEndcapFixture(t, async () => 'beginning-document')
    endcap.visible = false
    const metrics = paginator.pageMetrics.bind(paginator)
    let current = true
    let reads = 0
    const sentence = {
        nodeType: 1,
        getBoundingClientRect() {
            reads++
            return { left: 1600, right: 1620, top: 0, bottom: 30, width: 20, height: 30 }
        },
    }
    paginator.pageMetrics = async () => {
        current = false
        return metrics()
    }
    await assert.rejects(paginator.scrollToReadAloudSentence(sentence, () => {
        if (!current) throw new DOMException('closed', 'AbortError')
    }), { name: 'AbortError' })
    paginator.pageMetrics = metrics
    assert.equal(events.length, 0)
    const initialReads = reads
    assert.ok(initialReads > 0)
    paginator.sizes = async () => ({ width: 600, height: 1000 })
    await paginator.render()
    assert.ok(events.length > 0, 'expected a reflow relocation')
    assert.equal(reads, initialReads, 'reflow reused a cancelled sentence')
})

test('only a committed backward slide leaves the endcap with page-turn direction', async t => {
    const { paginator, endcap, events } = await paginatorEndcapFixture(t, async () => 'beginning-document')
    endcap.publication = new FakeNode()
    endcap.element = Object.assign(new FakeNode(), { ownerDocument: document })
    const departures = []
    endcap.onLeave = options => departures.push(options)

    const cancelled = await paginator.preparePageTurn(-1)
    assert.ok(cancelled)
    assert.equal(cancelled.update(0.5), true)
    cancelled.cancel()
    assert.equal(endcap.visible, true)
    assert.deepEqual(departures, [])

    const committed = await paginator.preparePageTurn(-1)
    assert.ok(committed)
    assert.deepEqual(await committed.commit(), { authoritativeNoMove: true, endcapNavigation: true })
    assert.equal(endcap.visible, false)
    assert.deepEqual(departures, [{ pageTurnDirection: 'backward' }])
    assert.deepEqual(events, [['leave', 2]])
    assert.equal(paginator.displayedIndex, 2)
})

test('destroy retires the paginator even if its native slide bridge throws', async t => {
    const { paginator } = await paginatorEndcapFixture(t, async () => 'beginning-document')
    const previousWindow = globalThis.window
    const previousWebkit = globalThis.webkit
    const previousScrollDocument = document.__swiftUIWebViewNavigationScrollDocument
    t.after(() => {
        globalThis.window = previousWindow
        globalThis.webkit = previousWebkit
        if (previousScrollDocument === undefined) delete document.__swiftUIWebViewNavigationScrollDocument
        else document.__swiftUIWebViewNavigationScrollDocument = previousScrollDocument
    })
    document.__swiftUIWebViewNavigationScrollDocument = 'doc-destroy-throws'
    const messages = []
    const mockWebkit = { messageHandlers: { ebookSlideController: {
        postMessage(message) {
            messages.push(message)
            throw new Error('bridge detached')
        },
    } } }
    globalThis.webkit = mockWebkit
    globalThis.window = { document, webkit: mockWebkit }

    paginator.destroy()
    assert.equal(paginator.displayedIndex, null)
    assert.deepEqual(paginator.getContents(), [])
    const afterDestroy = messages.length
    assert.ok(afterDestroy > 0)
    assert.ok(messages.every(message => message.scrollDocument === 'doc-destroy-throws'))

    paginator.destroy()
    assert.equal(messages.length, afterDestroy, 'repeat teardown cannot invalidate a later owner')
})

test('destroy settles any pending endcap handoff immediately without leaking a 500ms timer', async t => {
    const { paginator, endcap } = await paginatorEndcapFixture(t, async () => 'beginning-document')
    endcap.publication = new FakeNode()
    endcap.element = Object.assign(new FakeNode(), { ownerDocument: document })
    const bridgeMessages = []
    const prevWindow = globalThis.window
    const prevWebkit = globalThis.webkit
    const prevScrollDocument = document.__swiftUIWebViewNavigationScrollDocument
    t.after(() => {
        globalThis.window = prevWindow
        globalThis.webkit = prevWebkit
        if (prevScrollDocument === undefined) delete document.__swiftUIWebViewNavigationScrollDocument
        else document.__swiftUIWebViewNavigationScrollDocument = prevScrollDocument
    })
    document.__swiftUIWebViewNavigationScrollDocument = 'doc-destroy-endcap'
    const mockWebkit = {
        messageHandlers: {
            ebookSlideController: { postMessage: message => bridgeMessages.push(message) },
            ebookNativeMarkReadState: { postMessage() {} },
        },
    }
    globalThis.webkit = mockWebkit
    globalThis.window = {
        document,
        webkit: mockWebkit,
    }

    const turn = await paginator.preparePageTurn(-1)
    assert.ok(turn)
    assert.equal(turn.update(0.5), true)
    await turn.commit()
    assert.equal(bridgeMessages.filter(m => m.phase === 'settled').length, 0, 'handoff should wait until pageTrackingDidPublish or destroy')

    paginator.destroy()
    const settledBeforeInvalidate = bridgeMessages.filter(m => m.action === 'endcapSlide' && m.phase === 'settled')
    assert.equal(settledBeforeInvalidate.length, 1, 'destroy must release pending endcap handoff immediately')
    assert.ok(bridgeMessages.every(message => message.scrollDocument === 'doc-destroy-endcap'))
    // A late pageTrackingDidPublish after destroy must not emit a duplicate settle.
    paginator.pageTrackingDidPublish(true)
    assert.equal(bridgeMessages.filter(m => m.action === 'endcapSlide' && m.phase === 'settled').length, 1)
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

test('beginSnapshotPeek and endSnapshotPeek silence scroll/relocate and restore exact offsets and chrome', async () => {
    const originalCreateElement = document.createElement
    const originalCreateRange = document.createRange
    const doc = makeLayoutDocument()
    doc.createRange = () => ({
        selectNodeContents() {},
        getBoundingClientRect: () => ({ width: 2400, height: 1000, left: 0, top: 0 }),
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
    container.clientWidth = 800
    container.clientHeight = 1000
    paginator.shadowRoot.nodes.get('top').clientHeight = 1000
    const header = paginator.shadowRoot.nodes.get('header')
    const footer = paginator.shadowRoot.nodes.get('footer')
    paginator.open({
        dir: 'ltr',
        sections: [{
            id: 'multi.xhtml',
            linear: 'yes',
            load: async () => 'ebook://ebook/processed-section?subpath=multi.xhtml',
            unload() {},
        }],
    })
    try {
        assert.equal(await paginator.goTo({ index: 0, anchor: 0 }), true)
        const settled = paginator.settledSlideMetricsSnapshot
        assert.ok(settled, 'Expected settledSlideMetricsSnapshot after goTo')
        assert.equal(settled.page, 1)
        assert.ok(settled.pages >= 5, `Expected multi-page chapter (got ${settled.pages})`)
        const originalScrollLeft = container.scrollLeft
        container.style.scrollBehavior = 'smooth'
        header.innerHTML = '<span>H1</span>'
        header.style.visibility = 'hidden'
        footer.innerHTML = '<span>F1</span>'
        footer.style.visibility = 'visible'

        let relocateCount = 0
        paginator.addEventListener('relocate', () => { relocateCount += 1 })

        // Sentinel indices (0 and pages - 1) must be rejected.
        assert.equal(paginator.beginSnapshotPeek(0).ok, false)
        assert.equal(paginator.beginSnapshotPeek(settled.pages - 1).ok, false)
        assert.equal(paginator.snapshotPeekActive, false)

        // Valid neighbor page (2) moves container silently without firing relocate.
        const peek = paginator.beginSnapshotPeek(2)
        assert.equal(peek.ok, true)
        assert.equal(peek.page, 2)
        assert.equal(paginator.snapshotPeekActive, true)
        assert.equal(container.style.scrollBehavior, 'auto')
        assert.equal(container.scrollLeft, 1600)
        assert.equal(container.scrollTop, 0)
        assert.equal(header.style.visibility, 'visible')
        container.dispatchEvent(new Event('scroll'))
        container.dispatchEvent(new Event('scrollend'))
        assert.equal(relocateCount, 0)

        // End peek keeping suppression armed until the 2-rAF fence finishes.
        const restored = paginator.endSnapshotPeek({ keepSuppressedUntilCleared: true })
        assert.equal(restored.ok, true)
        assert.equal(restored.restored, true)
        assert.equal(container.scrollLeft, originalScrollLeft)
        assert.equal(container.style.scrollBehavior, 'smooth')
        assert.equal(header.style.visibility, 'hidden')
        assert.equal(footer.style.visibility, 'visible')
        assert.equal(paginator.snapshotPeekActive, true)
        container.dispatchEvent(new Event('scroll'))
        assert.equal(relocateCount, 0)

        paginator.finishSnapshotPeekSuppression()
        assert.equal(paginator.snapshotPeekActive, false)

        // When saved state is already cleared while suppression is still active, calling
        // endSnapshotPeek({ keepSuppressedUntilCleared: false }) must clear snapshotPeekActive
        // and dispatch snapshotpeekend.
        let peekEndEvents = 0
        paginator.addEventListener('snapshotpeekend', () => { peekEndEvents += 1 })
        assert.equal(paginator.beginSnapshotPeek(2).ok, true)
        assert.equal(paginator.endSnapshotPeek({ keepSuppressedUntilCleared: true }).restored, true)
        assert.equal(paginator.snapshotPeekActive, true)
        assert.equal(peekEndEvents, 0)
        const cleared = paginator.endSnapshotPeek({ keepSuppressedUntilCleared: false })
        assert.equal(cleared.ok, true)
        assert.equal(cleared.restored, false)
        assert.equal(paginator.snapshotPeekActive, false)
        assert.equal(peekEndEvents, 1)
    } finally {
        paginator.destroy()
        document.createElement = originalCreateElement
        document.createRange = originalCreateRange
    }
})

test('native ebookSlideController bridge bypasses DOM cloning, sends zero touch update IPC, and commits via completeNativeSlideTurn', async () => {
    const originalCreateElement = document.createElement
    const originalCreateRange = document.createRange
    const originalWebkit = globalThis.webkit
    const originalWindowWebkit = globalThis.window?.webkit
    const originalWindowDocument = globalThis.window?.document
    const originalScrollDocument = document.__swiftUIWebViewNavigationScrollDocument
    document.__swiftUIWebViewNavigationScrollDocument = 'doc-native-slide-bypass'
    const messages = []
    const mockWebkit = {
        messageHandlers: {
            ebookSlideController: {
                postMessage(payload) { messages.push(payload) },
            },
        },
    }
    globalThis.webkit = mockWebkit
    if (globalThis.window) {
        globalThis.window.webkit = mockWebkit
        globalThis.window.document = document
    }

    const doc = makeLayoutDocument()
    doc.createRange = () => ({
        selectNodeContents() {},
        getBoundingClientRect: () => ({ width: 2400, height: 1000, left: 0, top: 0 }),
    })
    // Simulate a huge 50,000-element chapter — native bridge must NOT reject it with instant fallback!
    doc.getElementsByTagName = tag => (tag === '*' ? { length: 50_000 } : [])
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
    container.clientWidth = 800
    container.clientHeight = 1000
    container.scrollTop = 42 // verify orthogonal scroll axis gets zeroed on display/scroll
    paginator.shadowRoot.nodes.get('top').clientHeight = 1000
    paginator.open({
        dir: 'ltr',
        sections: [{
            id: 'huge.xhtml',
            linear: 'yes',
            load: async () => 'ebook://ebook/processed-section?subpath=huge.xhtml',
            unload() {},
        }],
    })
    try {
        assert.equal(paginator.hasNativeSlideBridge, true)
        assert.equal(await paginator.goTo({ index: 0, anchor: 0 }), true)
        assert.equal(container.scrollTop, 0, 'Expected orthogonal scrollTop to be zeroed in horizontal pagination')
        const expectedTotalPages = paginator.settledSlideMetricsSnapshot.pages
        assert.ok(expectedTotalPages >= 5, `Expected multi-page chapter (got ${expectedTotalPages})`)

        const turn = paginator.preparePageTurnSync(1, { isTouch: true, progress: 0.05 })
        assert.ok(turn, 'Expected native turn preparation')
        assert.equal(turn.nativeManaged, true)
        assert.equal(turn.instant, undefined)
        const beginMsg = messages.find(m => m.action === 'begin')
        assert.ok(beginMsg, 'Expected single begin IPC message')
        assert.equal(beginMsg.scrollDocument, 'doc-native-slide-bypass')
        assert.equal(beginMsg.kind, 'sameSection')
        assert.equal(beginMsg.page, 1)
        assert.equal(beginMsg.targetPage, 2)
        assert.equal(beginMsg.totalPages, expectedTotalPages)
        assert.equal(beginMsg.isTouch, true)

        // Touch drag updates must NOT post per-frame IPC messages.
        const countBeforeTouchUpdates = messages.length
        turn.update(0.25, { isTouch: true })
        turn.update(0.55, { isTouch: true })
        assert.equal(messages.length, countBeforeTouchUpdates)

        // Non-touch (mouse/trackpad) updates still post update messages.
        turn.update(0.65, { isTouch: false })
        assert.equal(messages.at(-1)?.action, 'update')

        // Complete via native callback; nativeSlideCommitActive must be true during relocate.
        assert.equal(paginator.nativeSlideCommitActive, false)
        let commitActiveDuringRelocate = false
        paginator.addEventListener('relocate', () => {
            commitActiveDuringRelocate = paginator.nativeSlideCommitActive
        }, { once: true })
        const outcome = await paginator.completeNativeSlideTurn(beginMsg.seq, true)
        assert.equal(commitActiveDuringRelocate, true)
        assert.equal(paginator.nativeSlideCommitActive, false)
        assert.equal(outcome.ok, true)
        assert.equal(outcome.committed, true)
        assert.equal(outcome.moved, true)
        assert.equal(paginator.settledSlideMetricsSnapshot?.page, 2)

        // completeNativeSlideTurn with { clearDeferredSwipe: true } must clear deferred swipes
        // queued during the async commit right before resolveFinish runs.
        const turn2 = paginator.preparePageTurnSync(1, { isTouch: true, progress: 0.05 })
        assert.ok(turn2)
        const beginMsg2 = messages.filter(m => m.action === 'begin').at(-1)
        const clearCalls = []
        const originalClear = paginator.clearDeferredSlideSwipe.bind(paginator)
        let clearCountWhenFinishResolved = 0
        paginator.clearDeferredSlideSwipe = opts => {
            clearCalls.push(opts)
            originalClear(opts)
        }
        const finishPromise = turn2.awaitNativeFinish({ commit: true, velocity: 0, fromTouch: true }).then(() => {
            clearCountWhenFinishResolved = clearCalls.length
        })
        const outcome2 = await paginator.completeNativeSlideTurn(beginMsg2.seq, true, { clearDeferredSwipe: true })
        await finishPromise
        assert.equal(outcome2.ok, true)
        assert.equal(outcome2.moved, true)
        assert.equal(clearCalls.length, 1)
        assert.deepEqual(clearCalls[0], { suppressActivePointer: false })
        assert.equal(clearCountWhenFinishResolved, 1)

        // A later contact may be queued while the previous commit awaits layout.
        const next = paginator.preparePageTurnSync(-1, { isTouch: true, progress: 0.05 })
        assert.ok(next)
        const seq = messages.filter(m => m.action === 'begin').at(-1).seq
        const clearedThrough = 1_800_000_000_010
        const keyed = await paginator.completeNativeSlideTurn(seq, true, {
            clearDeferredSwipe: true, maxTouchStartEpochMs: clearedThrough,
        })
        assert.equal(keyed.moved, true)
        assert.deepEqual(clearCalls.at(-1), { suppressActivePointer: false, maxTouchStartEpochMs: clearedThrough })
        const chained = await paginator.commitNativeChainedTurn({
            sectionIndex: 0, targetPage: 3, direction: 1, seq: -1, maxTouchStartEpochMs: clearedThrough,
        })
        assert.equal(chained.moved, true)
        assert.equal(clearCalls.length, 3)
        assert.deepEqual(clearCalls.at(-1), { suppressActivePointer: false, maxTouchStartEpochMs: clearedThrough })
    } finally {
        paginator.destroy()
        globalThis.webkit = originalWebkit
        if (globalThis.window) {
            globalThis.window.webkit = originalWindowWebkit
            globalThis.window.document = originalWindowDocument
        }
        if (originalScrollDocument === undefined) delete document.__swiftUIWebViewNavigationScrollDocument
        else document.__swiftUIWebViewNavigationScrollDocument = originalScrollDocument
        document.createElement = originalCreateElement
        document.createRange = originalCreateRange
    }
})

test('completeNativeSlideTurn clears deferred swipe before rejecting when commitTurn throws', async () => {
    const originalCreateElement = document.createElement
    const originalCreateRange = document.createRange
    const originalWebkit = globalThis.webkit
    const originalWindowWebkit = globalThis.window?.webkit
    const originalWindowDocument = globalThis.window?.document
    const originalScrollDocument = document.__swiftUIWebViewNavigationScrollDocument
    document.__swiftUIWebViewNavigationScrollDocument = 'doc-complete-slide-throws'
    const messages = []
    const mockWebkit = {
        messageHandlers: {
            ebookSlideController: {
                postMessage(payload) { messages.push(payload) },
            },
        },
    }
    globalThis.webkit = mockWebkit
    if (globalThis.window) {
        globalThis.window.webkit = mockWebkit
        globalThis.window.document = document
    }

    const doc = makeLayoutDocument()
    doc.createRange = () => ({
        selectNodeContents() {},
        getBoundingClientRect: () => ({ width: 800, height: 1000, left: 0, top: 0 }),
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
    container.clientWidth = 800
    container.clientHeight = 1000
    paginator.shadowRoot.nodes.get('top').clientHeight = 1000
    paginator.open({
        dir: 'ltr',
        sections: [
            {
                id: 'ch1.xhtml',
                linear: 'yes',
                load: async () => 'ebook://ebook/processed-section?subpath=ch1.xhtml',
                unload() {},
            },
            {
                id: 'ch2.xhtml',
                linear: 'yes',
                load: async () => { throw new Error('crossChapterLoadFailed') },
                unload() {},
            },
        ],
    })
    try {
        assert.equal(await paginator.goTo({ index: 0, anchor: 0 }), true)
        const turn = paginator.preparePageTurnSync(1, { isTouch: true, progress: 0.05 })
        assert.ok(turn, 'Expected native cross-chapter turn preparation')
        const beginMsg = messages.find(m => m.action === 'begin')
        assert.equal(beginMsg?.kind, 'crossChapter')

        const clearCalls = []
        const originalClear = paginator.clearDeferredSlideSwipe.bind(paginator)
        let clearCountWhenFinishRejected = 0
        paginator.clearDeferredSlideSwipe = opts => {
            clearCalls.push(opts)
            originalClear(opts)
        }
        let caughtError = null
        const finishPromise = turn.awaitNativeFinish({ commit: true, velocity: 0, fromTouch: true }).catch(err => {
            clearCountWhenFinishRejected = clearCalls.length
            caughtError = err
        })

        const outcome = await paginator.completeNativeSlideTurn(beginMsg.seq, true, {
            clearDeferredSwipe: true, maxTouchStartEpochMs: 1010,
        })
        await finishPromise

        assert.equal(outcome.ok, false)
        assert.equal(outcome.committed, true)
        assert.equal(outcome.moved, false)
        assert.equal(outcome.error, 'crossChapterLoadFailed')
        assert.equal(caughtError?.message, 'crossChapterLoadFailed')
        assert.equal(clearCalls.length, 1)
        assert.deepEqual(clearCalls[0], { suppressActivePointer: false, maxTouchStartEpochMs: 1010 })
        assert.equal(clearCountWhenFinishRejected, 1)
    } finally {
        paginator.destroy()
        globalThis.webkit = originalWebkit
        if (globalThis.window) {
            globalThis.window.webkit = originalWindowWebkit
            globalThis.window.document = originalWindowDocument
        }
        if (originalScrollDocument === undefined) delete document.__swiftUIWebViewNavigationScrollDocument
        else document.__swiftUIWebViewNavigationScrollDocument = originalScrollDocument
        document.createElement = originalCreateElement
        document.createRange = originalCreateRange
    }
})

test('preparePageTurn posts native begin before foregroundPageTurnActivity and cancels cleanly if invalidated', async () => {
    const originalCreateElement = document.createElement
    const originalCreateRange = document.createRange
    const originalWebkit = globalThis.webkit
    const originalWindowWebkit = globalThis.window?.webkit
    const originalWindowDocument = globalThis.window?.document
    const originalScrollDocument = document.__swiftUIWebViewNavigationScrollDocument
    document.__swiftUIWebViewNavigationScrollDocument = 'doc-prepare-before-activity'
    const events = []
    const messages = []
    const mockWebkit = {
        messageHandlers: {
            ebookSlideController: {
                postMessage(payload) { messages.push(payload); events.push(`bridge:${payload.action}`) },
            },
        },
    }
    globalThis.webkit = mockWebkit
    if (globalThis.window) {
        globalThis.window.webkit = mockWebkit
        globalThis.window.document = document
    }

    const doc = makeLayoutDocument()
    doc.createRange = () => ({
        selectNodeContents() {},
        getBoundingClientRect: () => ({ width: 2400, height: 1000, left: 0, top: 0 }),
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
    container.clientWidth = 800
    container.clientHeight = 1000
    paginator.shadowRoot.nodes.get('top').clientHeight = 1000
    paginator.open({
        dir: 'ltr',
        sections: [{
            id: 'multi.xhtml',
            linear: 'yes',
            load: async () => 'ebook://ebook/processed-section?subpath=multi.xhtml',
            unload() {},
        }],
    })
    try {
        assert.equal(await paginator.goTo({ index: 0, anchor: 0 }), true)
        events.length = 0
        paginator.addEventListener('foregroundPageTurnActivity', () => {
            events.push('activity')
            paginator.cancelPageTurn()
        }, { once: true })
        const turn = await paginator.preparePageTurn(1, { isTouch: true, progress: 0.05 })
        assert.equal(turn, null)
        assert.equal(paginator.pageTurnPreviewActive, false)
        assert.equal(events[0], 'bridge:begin')
        assert.equal(events[1], 'activity')
        assert.ok(events.includes('bridge:cancel'))
        assert.ok(messages.every(message => message.scrollDocument === 'doc-prepare-before-activity'))
    } finally {
        paginator.destroy()
        globalThis.webkit = originalWebkit
        if (globalThis.window) {
            globalThis.window.webkit = originalWindowWebkit
            globalThis.window.document = originalWindowDocument
        }
        if (originalScrollDocument === undefined) delete document.__swiftUIWebViewNavigationScrollDocument
        else document.__swiftUIWebViewNavigationScrollDocument = originalScrollDocument
        document.createElement = originalCreateElement
        document.createRange = originalCreateRange
    }
})

test('keepClosingPair skips reader-sentinel and mnb-kern siblings in Manabi-processed chapters', async () => {
    const originalCreateElement = document.createElement
    const originalCreateRange = document.createRange
    const makeEl = (tag, { attrs = {}, rect = { width: 20, height: 300, x: 0, y: 0 } } = {}) => {
        const attrMap = new Map(Object.entries(attrs))
        return {
            localName: tag,
            nodeType: 1,
            children: [],
            childNodes: [],
            style: {},
            dataset: {},
            classList: new FakeClassList(),
            previousElementSibling: null,
            nextElementSibling: null,
            get lastElementChild() { return this.children.at(-1) ?? null },
            getAttribute: name => attrMap.get(name) ?? null,
            setAttribute(name, value) { attrMap.set(name, String(value)) },
            removeAttribute(name) { attrMap.delete(name) },
            hasAttribute: name => attrMap.has(name),
            getBoundingClientRect: () => rect,
            matches(selector) {
                if (selector === 'p:lang(ja):not([class], [style])') {
                    return tag === 'p' && !attrMap.has('class') && !attrMap.has('style')
                }
                const parts = selector.split(',').map(s => s.trim())
                return parts.some(part => part === tag)
            },
        }
    }
    const linkSiblings = children => {
        for (let i = 0; i < children.length; i += 1) {
            children[i].previousElementSibling = children[i - 1] ?? null
            children[i].nextElementSibling = children[i + 1] ?? null
        }
    }

    const p1 = makeEl('p', { rect: { width: 20, height: 24, x: 0, y: 0 } })
    const p2 = makeEl('p', { rect: { width: 20, height: 24, x: 400, y: 0 } })
    const kern = makeEl('mnb-kern')
    const sentinelStart = makeEl('reader-sentinel', { attrs: { id: 'reader-sentinel-0' } })
    const sentinelEnd = makeEl('reader-sentinel', { attrs: { id: 'reader-sentinel-1' } })
    p1.getBoundingClientRect = () => (p1.hasAttribute('data-mnb-closing-pair')
        ? { width: 20, height: 24, x: 400, y: 0 }
        : { width: 20, height: 24, x: 0, y: 0 })

    const children = [sentinelStart, p1, kern, p2, sentinelEnd]
    linkSiblings(children)
    const doc = makeLayoutDocument()
    doc.body.textContent = '日本語の本文。'
    doc.body.dataset.mnbForcedWritingDirection = 'horizontal'
    doc.body.dataset.mnbFoliateWritingMode = 'horizontal-tb'
    doc.body.children = children
    Object.defineProperty(doc.body, 'lastElementChild', { get: () => doc.body.children.at(-1) ?? null })
    doc.body.querySelector = sel => (sel === '[data-mnb-closing-pair]'
        ? doc.body.children.find(c => c.hasAttribute('data-mnb-closing-pair')) ?? null
        : null)
    doc.defaultView.getComputedStyle = () => ({
        display: 'block',
        breakBefore: 'auto',
        breakAfter: 'auto',
        writingMode: 'horizontal-tb',
        lineHeight: '24px',
        direction: 'ltr',
    })
    doc.createRange = () => ({
        selectNodeContents() {},
        getBoundingClientRect: () => ({ width: 800, height: 800, left: 0, top: 0 }),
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
    container.getBoundingClientRect = () => ({ width: 400, height: 800, top: 0, left: 0 })
    paginator.shadowRoot.nodes.get('top').clientHeight = 800
    paginator.open({
        dir: 'ltr',
        sections: [
            {
                id: 'closing.xhtml',
                linear: 'yes',
                load: async () => 'ebook://ebook/processed-section?subpath=closing.xhtml',
                unload() {},
            },
            {
                id: 'closing-heading.xhtml',
                linear: 'yes',
                load: async () => 'ebook://ebook/processed-section?subpath=closing-heading.xhtml',
                unload() {},
            },
        ],
    })
    try {
        await paginator.goTo({ index: 0, anchor: 0 })
        assert.equal(p1.hasAttribute('data-mnb-closing-pair'), true)

        // A preceding heading separated by mnb-kern must still disqualify the pair.
        const heading = makeEl('h2')
        doc.body.children = [sentinelStart, heading, makeEl('mnb-kern'), p1, kern, p2, sentinelEnd]
        linkSiblings(doc.body.children)
        await paginator.goTo({ index: 1, anchor: 0, requireNavigationReceipt: true })
        assert.equal(p1.hasAttribute('data-mnb-closing-pair'), false)
    } finally {
        paginator.destroy()
        document.createElement = originalCreateElement
        document.createRange = originalCreateRange
    }
})

test('setImageSize uses doc.defaultView.getComputedStyle and restores vertical block caps on displaced figures', async () => {
    const originalCreateElement = document.createElement
    const originalCreateRange = document.createRange
    const originalGlobalGetComputedStyle = globalThis.getComputedStyle

    const makeStyle = () => {
        const props = new Map()
        return {
            maxHeight: '',
            maxWidth: '',
            getPropertyValue: name => props.get(name)?.value ?? '',
            getPropertyPriority: name => props.get(name)?.priority ?? '',
            setProperty(name, value, priority = '') { props.set(name, { value, priority }) },
        }
    }
    const figureAttrs = new Map()
    const img = {
        localName: 'img',
        nodeType: 1,
        style: makeStyle(),
        naturalWidth: 600,
        naturalHeight: 400,
        closest: sel => (sel === 'figure' ? figure : null),
    }
    const prose = {
        localName: 'p',
        nodeType: 1,
        clientHeight: 700,
        childNodes: [{ nodeType: 3, textContent: '日本語の本文が続きます。' }],
        querySelector: () => null,
        getClientRects: () => [{ top: 100 }],
    }
    const figure = {
        localName: 'figure',
        nodeType: 1,
        childElementCount: 1,
        childNodes: [img],
        style: {},
        nextElementSibling: prose,
        getAttribute: name => figureAttrs.get(name) ?? null,
        setAttribute(name, value) { figureAttrs.set(name, String(value)) },
        removeAttribute(name) { figureAttrs.delete(name) },
        hasAttribute: name => figureAttrs.has(name),
        querySelector: () => null,
        querySelectorAll: () => [img],
        matches: () => false,
        getBoundingClientRect: () => ({ top: 600 }),
    }
    img.parentElement = figure
    globalThis.getComputedStyle = el => {
        if (el === img || el === figure || el === prose) {
            throw new Error('outer-window getComputedStyle must not be called on iframe elements')
        }
        return originalGlobalGetComputedStyle(el)
    }

    const doc = makeLayoutDocument()
    doc.body.setAttribute('data-mnb-writing-direction', 'vertical')
    doc.body.textContent = '日本語の本文が続きます。'
    doc.body.dataset.mnbForcedWritingDirection = 'vertical'
    doc.body.dataset.mnbFoliateWritingDirection = 'vertical'
    doc.body.dataset.mnbFoliateWritingMode = 'vertical-rl'
    doc.body.querySelectorAll = sel => {
        if (sel === 'img, svg, video') return [img]
        if (sel === 'figure[data-mnb-wrap-illustration]') return figure.hasAttribute('data-mnb-wrap-illustration') ? [figure] : []
        return []
    }
    doc.createTreeWalker = () => {
        let yielded = false
        return {
            nextNode() {
                if (yielded) return null
                yielded = true
                return prose.childNodes[0]
            },
        }
    }
    doc.defaultView.CSS = { supports: () => true }
    doc.defaultView.getComputedStyle = el => {
        if (el === doc.documentElement || el === doc.body) {
            return { writingMode: 'vertical-rl', direction: 'ltr' }
        }
        if (el === prose) {
            return {
                writingMode: 'vertical-rl', display: 'block', clear: 'none', float: 'none',
                fontSize: '16px', letterSpacing: '0px', textIndent: '0px',
                paddingTop: '0px', paddingBottom: '0px', lineHeight: '24px',
            }
        }
        if (el === figure) {
            return {
                writingMode: 'vertical-rl', clear: 'none', float: 'none',
                fontSize: '16px', marginLeft: '0px', marginRight: '0px',
            }
        }
        return {
            writingMode: 'vertical-rl', clear: 'none', float: 'none',
            maxWidth: 'none', maxHeight: 'none',
        }
    }
    doc.createRange = () => ({
        selectNodeContents() {},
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
        dir: 'rtl',
        sections: [{
            id: 'vertical-fig.xhtml',
            linear: 'yes',
            load: async () => 'ebook://ebook/processed-section?subpath=vertical-fig.xhtml',
            unload() {},
        }],
    })
    try {
        await paginator.goTo({ index: 0, anchor: 0 })
        assert.equal(figure.hasAttribute('data-mnb-wrap-illustration'), false)
        assert.equal(img.style.maxHeight, '100%')
        assert.equal(img.style.maxWidth, '200px')
    } finally {
        paginator.destroy()
        globalThis.getComputedStyle = originalGlobalGetComputedStyle
        document.createElement = originalCreateElement
        document.createRange = originalCreateRange
    }
})

test('relocate resolves without hanging when document has zero reader-sentinel elements', async () => {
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
        getBoundingClientRect: () => ({ width: 0, height: 0, left: 0, top: 0 }),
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
    paginator.setAttribute('flow', 'scrolled')
    paginator.open({
        dir: 'ltr',
        sections: [{
            id: 'cover.xhtml',
            linear: 'yes',
            load: async () => 'ebook://ebook/processed-section?subpath=cover.xhtml',
            unload() {},
        }],
    })
    try {
        await paginator.goTo({ index: 0, anchor: 0 })
        // First settled scroll clears #justAnchored; second settled scroll runs #afterScroll('scroll')
        // -> #getVisibleRange() -> #getSentinelVisibilities() on a document with zero sentinels.
        container.dispatchEvent(new Event('scroll'))
        await new Promise(r => setTimeout(r, 500))
        const relocatedPromise = new Promise((resolve, reject) => {
            const timeout = setTimeout(() => reject(new Error('relocate hung with zero sentinels')), 1000)
            paginator.addEventListener('relocate', () => {
                clearTimeout(timeout)
                resolve(true)
            }, { once: true })
        })
        container.dispatchEvent(new Event('scroll'))
        assert.equal(await relocatedPromise, true)
    } finally {
        paginator.destroy()
        document.createElement = originalCreateElement
        document.createRange = originalCreateRange
        globalThis.requestAnimationFrame = originalRAF
    }
})

test('destroying paginator during pending iframe load settles goTo instead of hanging', async () => {
    const originalCreateElement = document.createElement
    let assignedIframe = null
    document.createElement = name => {
        const node = new FakeNode()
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

test('debounce trailing invocation uses the latest arguments and this context', async () => {
    const calls = []
    const fn = function (...args) {
        calls.push({ ctx: this, args })
    }
    const debounced = debounce(fn, 25)
    const firstCtx = { name: 'first' }
    const secondCtx = { name: 'second' }
    const thirdCtx = { name: 'third' }

    debounced.call(firstCtx, 'a', 1)
    debounced.call(secondCtx, 'b', 2)
    debounced.call(thirdCtx, 'c', 3)

    assert.deepEqual(calls, [{ ctx: firstCtx, args: ['a', 1] }])
    await new Promise(resolve => setTimeout(resolve, 60))
    assert.deepEqual(calls, [
        { ctx: firstCtx, args: ['a', 1] },
        { ctx: thirdCtx, args: ['c', 3] },
    ])

    // Cancel clears pending trailing call and arguments.
    calls.length = 0
    debounced.call(firstCtx, 'x')
    debounced.call(secondCtx, 'y')
    debounced.cancel()
    await new Promise(resolve => setTimeout(resolve, 60))
    assert.deepEqual(calls, [{ ctx: firstCtx, args: ['x'] }])
})

test('uncollapse clones collapsed text ranges without mutating the caller and handles boundary offsets', () => {
    const makeTextRange = (text, offset) => {
        const parent = { nodeType: 1, tagName: 'P' }
        const node = { nodeType: 3, length: text.length, parentNode: parent }
        const make = (start, end) => ({
            collapsed: start === end,
            startContainer: node,
            startOffset: start,
            endContainer: node,
            endOffset: end,
            setStart(c, o) { this.startContainer = c; this.startOffset = o; this.collapsed = this.startOffset === this.endOffset },
            setEnd(c, o) { this.endContainer = c; this.endOffset = o; this.collapsed = this.startOffset === this.endOffset },
            cloneRange() { return make(this.startOffset, this.endOffset) },
        })
        return { range: make(offset, offset), node, parent }
    }

    // 1-char text node at offset 0 expands to [0, 1] without mutating original
    const singleStart = makeTextRange('a', 0)
    const expandedStart = uncollapse(singleStart.range)
    assert.notEqual(expandedStart, singleStart.range)
    assert.equal(singleStart.range.collapsed, true)
    assert.equal(singleStart.range.startOffset, 0)
    assert.equal(singleStart.range.endOffset, 0)
    assert.equal(expandedStart.startOffset, 0)
    assert.equal(expandedStart.endOffset, 1)

    // 1-char text node at offset 1 expands backwards to [0, 1] without mutating original
    const singleEnd = makeTextRange('a', 1)
    const expandedEnd = uncollapse(singleEnd.range)
    assert.notEqual(expandedEnd, singleEnd.range)
    assert.equal(singleEnd.range.collapsed, true)
    assert.equal(singleEnd.range.startOffset, 1)
    assert.equal(singleEnd.range.endOffset, 1)
    assert.equal(expandedEnd.startOffset, 0)
    assert.equal(expandedEnd.endOffset, 1)

    // Multi-char text node at final character (offset = length - 1) expands to [length - 1, length]
    const multiLastChar = makeTextRange('abc', 2)
    const expandedLast = uncollapse(multiLastChar.range)
    assert.notEqual(expandedLast, multiLastChar.range)
    assert.equal(multiLastChar.range.collapsed, true)
    assert.equal(expandedLast.startOffset, 2)
    assert.equal(expandedLast.endOffset, 3)

    // Empty text node falls back to parentNode
    const empty = makeTextRange('', 0)
    assert.equal(uncollapse(empty.range), empty.parent)

    // Detached empty text node and non-Text nodes do not throw or return null
    const detachedTextRange = {
        collapsed: true,
        endOffset: 0,
        endContainer: { nodeType: 3, length: 0, parentNode: null },
    }
    assert.equal(uncollapse(detachedTextRange), detachedTextRange)

    const commentRange = {
        collapsed: true,
        endOffset: 0,
        endContainer: { nodeType: 8, parentNode: empty.parent },
    }
    assert.equal(uncollapse(commentRange), empty.parent)

    const detachedDocumentRange = {
        collapsed: true,
        endOffset: 0,
        endContainer: { nodeType: 9, parentNode: null },
    }
    assert.equal(uncollapse(detachedDocumentRange), detachedDocumentRange)
})
