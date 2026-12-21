import assert from 'node:assert/strict'
import test from 'node:test'
import { webcrypto } from 'node:crypto'
import { installBookReadingRuntime } from '../../Sources/LakeOfFireReader/Resources/Resources/foliate-js/book-reading-runtime.js'

class FakeElement extends EventTarget {
    constructor() {
        super()
        this.style = {}
        this.dataset = {}
        this.children = []
        this.parentElement = null
    }
    append(child) {
        child.parentElement = this
        this.children.push(child)
    }
    remove() {
        const parent = this.parentElement
        if (!parent) return
        parent.children = parent.children.filter(child => child !== this)
        this.parentElement = null
    }
    setAttribute() {}
    getBoundingClientRect() {
        return globalThis.__fixedLayoutBounds ?? { width: 800, height: 1000 }
    }
}

class FakeShadowRoot extends FakeElement {
    replaceChildren(...children) {
        this.children = children
        for (const child of children) child.parentElement = this
    }
    querySelectorAll(selector) {
        if (selector !== 'iframe') return []
        return this.children.flatMap(element => element.children.filter(child => child instanceof FakeIFrame))
    }
}

class FakeIFrame extends FakeElement {
    constructor() {
        super()
        this.contentDocument = {
            documentElement: { nodeName: 'html' },
            querySelector: selector => {
                if (selector !== 'meta[name="viewport" i]') return null
                const content = globalThis.__fixedLayoutViewportBySource?.get?.(this._src)
                return content == null ? null : {
                    getAttribute: name => name === 'content' ? content : null,
                }
            },
        }
    }
    set src(value) {
        this._src = value
        const root = globalThis.__fixedLayoutDocumentRootBySource?.get?.(value)
        if (root) this.contentDocument.documentElement = root
        globalThis.__fixedLayoutOnFrameSource?.(value)
        if (globalThis.__fixedLayoutTriggerResizeDuringFrameLoad === true) {
            globalThis.__fixedLayoutResizeObserverCallback?.()
            globalThis.__fixedLayoutOnResizeDuringFrameLoad?.()
        }
        const behavior = globalThis.__fixedLayoutFrameLoadBehavior?.get?.(value) ?? 'load'
        if (behavior === 'pending') return
        if (behavior === 'missing-document') this.contentDocument = null
        queueMicrotask(() => this.dispatchEvent(new Event(behavior === 'error' ? 'error' : 'load')))
    }
    get src() { return this._src }
}

globalThis.HTMLElement = class extends FakeElement {
    attachShadow() { return new FakeShadowRoot() }
}
globalThis.ResizeObserver = class {
    constructor(callback) { globalThis.__fixedLayoutResizeObserverCallback = callback }
    observe() {}
    unobserve() {}
}
globalThis.CSSStyleSheet = class { replaceSync() {} }
globalThis.document = {
    createElement(name) { return name === 'iframe' ? new FakeIFrame() : new FakeElement() },
}
globalThis.customElements = { define() {} }

const { FixedLayout } = await import('../../Sources/LakeOfFireReader/Resources/Resources/foliate-js/fixed-layout.js')

// Use the real renderer and runtime together; only the host DOM/native state
// transport is fake. Relocations supply the runtime's destination receipt.
class BookActionElement extends FakeElement {
    attributes = new Map()
    classList = { add() {}, remove() {} }
    setAttribute(key, value) { this.attributes.set(key, value) }
    getAttribute(key) { return this.attributes.get(key) ?? null }
    removeAttribute(key) { this.attributes.delete(key) }
    querySelector() { return new BookActionElement() }
    focus() {}
}

async function fixedLayoutBookActionFixture(index, spread) {
    const layout = new FixedLayout(), loads = [], relocations = [], requests = []
    const book = {
        dir: 'ltr',
        rendition: { spread, viewport: { width: 1000, height: 1000 } },
        sections: [0, 1].map(index => ({
            id: `chapter-${index}.xhtml`, linear: 'yes',
            load: async () => { loads.push(index); return `book-action-page-${index}` },
        })),
    }
    layout.open(book)
    await layout.goTo({ index })
    for (const content of layout.getContents()) {
        content.doc.location = { href: `ebook://ebook/processed-section?subpath=chapter-${content.index}.xhtml` }
        content.doc.defaultView = {}
    }
    const view = new BookActionElement()
    view.renderer = layout
    view.book = book
    const host = new BookActionElement()
    const runtime = installBookReadingRuntime({
        reader: { view }, view,
        document: { createElement: () => new BookActionElement(), getElementById: () => host },
        window: { location: { href: 'ebook://ebook/load/book.epub' }, webkit: { messageHandlers: {
            ebookBookAction: { postMessage() {} },
            ebookBookReadingState: { postMessage: request => requests.push(request) },
        } } },
        documentStartedAtMs: 1, applyProjection() {}, invalidateProjection() {}, onVisibility() {},
    })
    layout.addEventListener('relocate', event => {
        relocations.push(event.detail)
        view.lastLocation = event.detail
        runtime.updateLocation(true)
    })
    const publish = (revision, articleEpochID, chapterEpochID) => {
        const scope = { articleProgressID: 'book', articleEpochID,
            chapterKey: (index === 0 ? 'a' : 'b').repeat(64), chapterEpochID }
        return runtime.state.apply(requests.at(-1).requestID, {
            ok: true, accountPresentation: '0:1',
            state: { revision, articleProgressID: 'book', articleEpochID, scope, finished: false,
                bookReadPresence: 'present', chapterReadPresence: 'present',
                readSegmentIdentifiers: [], sentenceIdentifiersRead: [] },
            context: { contextID: `context-${revision}`, articleProgressID: 'book', articleEpochID,
                scope, sectionLocation: book.sections[index].id, isEndPage: false },
        })
    }
    runtime.updateLocation()
    assert.equal(publish(1, 'E1', null), true)
    runtime.state.refresh()
    // Model the projection after the native Start Over write has committed.
    assert.equal(publish(2, 'E2', 'C2'), true)
    return { layout, runtime, view, loads, relocations }
}

for (const spread of [undefined, 'none']) {
    for (const [action, index] of [['startBookOver', 0], ['startChapterOver', 1]]) {
        test(`fixed layout ${spread ?? 'paired'} ${action} confirms the current destination`, async () => {
            const cryptoDescriptor = Object.getOwnPropertyDescriptor(globalThis, 'crypto')
            Object.defineProperty(globalThis, 'crypto', { configurable: true, value: webcrypto })
            let f
            try {
                f = await fixedLayoutBookActionFixture(index, spread)
                const { layout, runtime, view, loads, relocations } = f
                const doc = layout.getContents().find(content => content.index === index).doc
                const loaded = [...loads]
                const target = () => ({ accountPresentation: '0:1', action,
                    articleProgressID: 'book', articleEpochID: 'E2', chapterEpochID: 'C2',
                    sectionLocation: `chapter-${index}.xhtml`, locationRevision: runtime.state.locationRevision })
                let receipt
                assert.deepEqual(await runtime.navigate(target(), {
                    onCompleted: check => { receipt = check },
                }), { status: 'completed' })
                assert.equal(typeof receipt, 'function')
                assert.equal(receipt(), true)
                assert.equal(relocations.length, 1)
                assert.equal(relocations[0].index, index)
                assert.ok(relocations[0].relocationID)
                assert.equal(view.lastLocation, relocations[0])
                assert.equal(layout.getContents().find(content => content.index === index).doc, doc)
                assert.deepEqual(loads, loaded, 'Confirmation must not load or turn a page')
                view.lastLocation = { ...view.lastLocation }
                assert.equal(receipt(), false, 'Equal-valued replacement is not the owned relocation')

                let successorReceipt
                assert.deepEqual(await runtime.navigate(target(), {
                    onCompleted: check => { successorReceipt = check },
                }), { status: 'completed' })
                assert.notEqual(relocations[0].relocationID, relocations[1].relocationID)
                assert.equal(receipt(), false, 'A later same-destination producer retires the receipt')
                assert.equal(successorReceipt(), true)
                assert.deepEqual(loads, loaded)
                runtime.accountDidChange('1:1')
                assert.equal(successorReceipt(), false, 'An account change retires the owned receipt')
            } finally {
                f?.runtime.close()
                f?.layout.destroy()
                if (cryptoDescriptor) Object.defineProperty(globalThis, 'crypto', cryptoDescriptor)
                else delete globalThis.crypto
            }
        })
    }
}

test('fixed layout superseded same-destination BookAction cannot issue an old receipt', async () => {
    const layout = new FixedLayout(), relocations = []
    layout.open({ dir: 'ltr', rendition: { spread: 'none', viewport: { width: 1000, height: 1000 } },
        sections: [{ linear: 'yes', load: async () => 'owned-current-page' }] })
    try {
        await layout.goTo({ index: 0 })
        layout.addEventListener('relocate', event => relocations.push(event.detail))
        let resolve
        const pending = layout.goTo(new Promise(done => { resolve = done }), { relocationID: 'old' })
        assert.equal(await layout.goTo({ index: 0, bookAction: true }, { relocationID: 'fresh' }), true)
        resolve({ index: 0, bookAction: true })
        assert.equal((await pending).superseded, true)
        assert.deepEqual(relocations.map(event => event.relocationID), ['fresh'])
        assert.equal(await layout.prev(undefined, { relocationID: 'terminal-prev' }), false)
        assert.equal(await layout.next(undefined, { relocationID: 'terminal-next', allowBookEndcap: false }), false)
        assert.deepEqual(relocations.map(event => event.relocationID), ['fresh'])
        assert.equal(await layout.goTo({ index: 0 }, { relocationID: 'ordinary' }), false)
        assert.equal(relocations.length, 1)
    } finally { layout.destroy() }
})

async function fixedLayoutEndcapFixture(t, loadBeginning) {
    const layout = new FixedLayout()
    t.after(() => layout.destroy())
    layout.open({
        dir: 'ltr',
        rendition: { spread: 'none', viewport: { width: 1000, height: 1000 } },
        sections: [
            { linear: 'yes', load: loadBeginning },
            { linear: 'yes', load: async () => 'middle-page' },
            { linear: 'yes', load: async () => 'last-page' },
        ],
    })
    assert.equal(await layout.goTo({ index: 2 }), true)
    const events = []
    const endcap = layout.bookEndcap = {
        visible: true,
        leave() {
            if (!this.visible) return false
            this.visible = false
            events.push(['leave', layout.currentIndex])
            this.onLeave?.()
            return true
        },
    }
    layout.addEventListener('relocate', ({ detail }) => {
        events.push(['relocate', detail.index, detail.relocationID, endcap.visible])
    })
    return { layout, endcap, events }
}

test('fixed layout confirms an explicit restore without treating an ordinary same-page jump as movement', async t => {
    const { layout, endcap, events } = await fixedLayoutEndcapFixture(t, async () => {
        throw new Error('beginning load failed')
    })
    const options = { requireNavigationReceipt: true, relocationID: 'restore' }
    assert.equal(await layout.goTo({ index: 0 }, options), false)
    assert.equal(endcap.visible, true)
    assert.deepEqual(events, [])

    assert.equal(await layout.goTo({ index: 2 }, options), true)
    assert.deepEqual(events, [['leave', 2], ['relocate', 2, 'restore', false]])
    assert.equal(await layout.goTo({ index: 2 }, { relocationID: 'ordinary' }), false)
    assert.equal(events.length, 2)
})

test('fixed layout keeps the endcap on failed Book Action navigation and leaves on committed retry', async t => {
    let attempts = 0
    const { layout, endcap, events } = await fixedLayoutEndcapFixture(t, async () => {
        if (++attempts === 1) throw new Error('beginning load failed')
        return 'beginning-page'
    })
    const target = { index: 0, bookAction: true }
    assert.equal(await layout.goTo(target, { relocationID: 'failed' }), false)
    assert.equal(endcap.visible, true)
    assert.equal(layout.currentIndex, 2)
    assert.deepEqual(events, [])

    assert.equal(await layout.goTo(target, { relocationID: 'retry' }), true)
    assert.deepEqual(events, [['leave', 0], ['relocate', 0, 'retry', false]])

    endcap.visible = true
    events.length = 0
    assert.equal(await layout.goTo(target, { relocationID: 'same-spread' }), true)
    assert.deepEqual(events, [['leave', 0], ['relocate', 0, 'same-spread', false]])
})

test('fixed layout lets ordinary navigation supersede a Book Action staging behind the endcap', async t => {
    let beginLoad
    let finishLoad
    const loadStarted = new Promise(resolve => { beginLoad = resolve })
    const source = new Promise(resolve => { finishLoad = resolve })
    t.after(() => finishLoad('late-beginning-page'))
    const { layout, endcap, events } = await fixedLayoutEndcapFixture(t, () => {
        beginLoad()
        return source
    })
    const pending = layout.goTo({ index: 0, bookAction: true }, { relocationID: 'old' })
    await loadStarted
    assert.equal(endcap.visible, true)
    const successor = layout.goTo({ index: 1 }, { relocationID: 'user' })
    assert.equal((await pending).superseded, true)
    assert.equal(await successor, true)
    finishLoad('late-beginning-page')
    await new Promise(resolve => setImmediate(resolve))
    assert.deepEqual(events, [['leave', 2], ['relocate', 1, 'user', false]])
    assert.equal(layout.currentIndex, 1)
})

test('fixed layout rechecks ownership when leaving the endcap reenters navigation', async t => {
    const { layout, endcap, events } = await fixedLayoutEndcapFixture(t, async () => 'beginning-page')
    let successor
    endcap.onLeave = () => { successor = layout.goTo({ index: 1 }, { relocationID: 'user' }) }
    const result = await layout.goTo({ index: 0, bookAction: true }, { relocationID: 'old' })
    assert.equal(result.superseded, true)
    assert.equal(await successor, true)
    assert.deepEqual(events, [['leave', 0], ['relocate', 1, 'user', false]])
})

test('fixed layout reports the selected page when relocating within an existing spread', async () => {
    const sections = [
        { linear: 'yes', load: async () => 'page-0' },
        { linear: 'yes', load: async () => 'page-1' },
    ]
    const layout = new FixedLayout()
    const relocations = []
    layout.addEventListener('relocate', event => relocations.push(event.detail))
    layout.open({
        dir: 'ltr',
        rendition: { viewport: { width: 1000, height: 1000 } },
        sections,
    })

    assert.equal(await layout.goTo({ index: 0 }), true)
    assert.equal(layout.index, 0)
    assert.equal(relocations.length, 1)

    assert.equal(await layout.goTo({ index: 1 }), true)

    assert.equal(layout.index, 1)
    assert.equal(layout.currentIndex, 1)
    assert.equal(layout.getContents().find(content => content.index === 1)?.index, 1)
    assert.equal(layout.getContents().find(content => content.index === 0)?.element.style.display, 'none')
    assert.equal(layout.getContents().find(content => content.index === 1)?.element.style.display, 'block')
    assert.equal(relocations.at(-1)?.index, 1)
    assert.equal(relocations.length, 2)

    assert.equal(await layout.goTo({ index: 1 }), false)
    assert.equal(relocations.length, 2)
})

test('fixed layout exposes the requested document identity during child load callbacks', async () => {
    const sections = [
        { linear: 'yes', load: async () => 'page-0' },
        { linear: 'yes', load: async () => 'page-1' },
        { linear: 'yes', load: async () => 'page-2' },
        { linear: 'yes', load: async () => 'page-3' },
    ]
    const layout = new FixedLayout()
    layout.open({
        dir: 'ltr',
        rendition: { viewport: { width: 1000, height: 1000 } },
        sections,
    })

    assert.equal(await layout.goTo({ index: 0 }), true)
    const observations = []
    layout.addEventListener('load', event => {
        if (event.detail.index >= 2) {
            observations.push({
                loadedIndex: event.detail.index,
                currentIndex: layout.currentIndex,
            })
        }
    })

    assert.equal(await layout.goTo({ index: 3 }), true)
    assert.deepEqual(observations, [
        { loadedIndex: 2, currentIndex: 3 },
        { loadedIndex: 3, currentIndex: 3 },
    ])
    assert.equal(layout.currentIndex, 3)
})

test('fixed layout publishes exact document commit and unload ownership', async () => {
    const sections = [
        { linear: 'yes', load: async () => 'lifecycle-page-0' },
        { linear: 'yes', load: async () => 'lifecycle-page-1' },
    ]
    const layout = new FixedLayout()
    const events = []
    for (const type of ['load', 'document-committed', 'document-unload']) {
        layout.addEventListener(type, event => {
            events.push({
                type,
                index: event.detail.index,
                committed: event.detail.committed,
                reason: event.detail.reason,
            })
        })
    }
    layout.open({
        dir: 'ltr',
        rendition: { spread: 'none', viewport: { width: 1000, height: 1000 } },
        sections,
    })

    assert.equal(await layout.goTo({ index: 0 }), true)
    assert.equal(await layout.goTo({ index: 1 }), true)
    layout.destroy()

    assert.deepEqual(events, [
        { type: 'load', index: 0, committed: undefined, reason: undefined },
        { type: 'document-committed', index: 0, committed: undefined, reason: undefined },
        { type: 'document-unload', index: 0, committed: true, reason: 'fixed-layout.spread.replaced' },
        { type: 'load', index: 1, committed: undefined, reason: undefined },
        { type: 'document-committed', index: 1, committed: undefined, reason: undefined },
        { type: 'document-unload', index: 1, committed: true, reason: 'fixed-layout.destroy' },
    ])
})

test('fixed layout does not publish a failed staged document', async () => {
    globalThis.__fixedLayoutFrameLoadBehavior = new Map([
        ['failed-lifecycle-page', 'error'],
    ])
    const layout = new FixedLayout()
    const events = []
    for (const type of ['load', 'document-committed', 'document-unload']) {
        layout.addEventListener(type, event => {
            events.push([type, event.detail.index])
        })
    }
    layout.open({
        dir: 'ltr',
        rendition: { spread: 'none', viewport: { width: 1000, height: 1000 } },
        sections: [
            { linear: 'yes', load: async () => 'stable-lifecycle-page' },
            { linear: 'yes', load: async () => 'failed-lifecycle-page' },
        ],
    })

    assert.equal(await layout.goTo({ index: 0 }), true)
    assert.equal(await layout.goTo({ index: 1 }), false)
    assert.deepEqual(events, [
        ['load', 0],
        ['document-committed', 0],
    ])
    assert.equal(layout.currentIndex, 0)
    globalThis.__fixedLayoutFrameLoadBehavior = new Map()
})

test('fixed layout returns false without relocating at terminal edges', async () => {
    const sections = [{ linear: 'yes', load: async () => 'page-0' }]
    const layout = new FixedLayout()
    const relocations = []
    layout.addEventListener('relocate', event => relocations.push(event.detail))
    layout.open({
        dir: 'ltr',
        rendition: { spread: 'none', viewport: { width: 1000, height: 1000 } },
        sections,
    })

    assert.equal(await layout.goTo({ index: 0 }), true)
    assert.equal(await layout.next(), false)
    assert.equal(await layout.prev(), false)
    assert.deepEqual(relocations.map(event => event.index), [0])
})

for (const {
    direction,
    expectedNextIndex,
} of [
    { direction: 'ltr', expectedNextIndex: 1 },
    { direction: 'rtl', expectedNextIndex: 1 },
]) {
    test(`fixed layout ${direction} portrait navigation reports only real side changes`, async () => {
        const sections = [
            { linear: 'yes', load: async () => 'page-0' },
            { linear: 'yes', load: async () => 'page-1' },
        ]
        const layout = new FixedLayout()
        const relocations = []
        layout.addEventListener('relocate', event => relocations.push(event.detail))
        layout.open({
            dir: direction,
            rendition: { viewport: { width: 1000, height: 1000 } },
            sections,
        })

        assert.equal(await layout.goTo({ index: 0 }), true)
        assert.equal(await layout.next(), true)
        assert.equal(layout.index, expectedNextIndex)
        assert.equal(await layout.next(), false)
        assert.equal(await layout.prev(), true)
        assert.equal(layout.index, 0)
        assert.equal(await layout.prev(), false)
        assert.deepEqual(relocations.map(event => event.index), [0, 1, 0])
    })
}

test('fixed layout removes synthetic empty spreads at the real book edge', async () => {
    const sections = [
        { linear: 'yes', pageSpread: 'center', load: async () => 'page-0' },
    ]
    const layout = new FixedLayout()
    const relocations = []
    layout.addEventListener('relocate', event => relocations.push(event.detail))
    layout.open({
        dir: 'ltr',
        rendition: { viewport: { width: 1000, height: 1000 } },
        sections,
    })

    assert.equal(await layout.goTo({ index: 0 }), true)
    assert.equal(await layout.prev(), false)
    assert.equal(await layout.next(), false)
    assert.equal(layout.currentIndex, 0)
    assert.deepEqual(relocations.map(event => event.index), [0])
})

for (const {
    direction,
    trailingSide,
} of [
    { direction: 'ltr', trailingSide: 'right' },
    { direction: 'rtl', trailingSide: 'left' },
]) {
    test(`fixed layout ${direction} enters the real side of a one-sided spread`, async () => {
        const sections = [
            { linear: 'yes', pageSpread: 'center', load: async () => 'page-0' },
            { linear: 'yes', pageSpread: trailingSide, load: async () => 'page-1' },
        ]
        const layout = new FixedLayout()
        const relocations = []
        layout.addEventListener('relocate', event => relocations.push(event.detail))
        layout.open({
            dir: direction,
            rendition: { viewport: { width: 1000, height: 1000 } },
            sections,
        })

        assert.equal(await layout.goTo({ index: 0 }), true)
        assert.equal(await layout.next(), true)
        assert.equal(layout.currentIndex, 1)
        const [destination] = layout.getContents()
        assert.deepEqual(layout.getContents().map(content => content.index), [1])
        assert.equal(destination.element.style.display, 'block')
        const slots = destination.element.parentElement.children
        assert.equal(slots.length, 2)
        const blank = slots[trailingSide === 'right' ? 0 : 1]
        assert.equal(blank.children.length, 0)
        assert.equal(blank.style.display, 'none')
        assert.equal(await layout.next(), false)
        assert.equal(await layout.prev(), true)
        assert.equal(layout.currentIndex, 0)
        assert.equal(await layout.prev(), false)
        assert.deepEqual(relocations.map(event => event.index), [0, 1, 0])
    })
}



test('fixed layout returns false for malformed, rejected, out-of-range, and unmapped targets', async () => {
    const sections = [
        { linear: 'yes', load: async () => 'page-0' },
        { linear: 'no', load: async () => 'non-linear' },
    ]
    const layout = new FixedLayout()
    layout.open({
        dir: 'ltr',
        rendition: { viewport: { width: 1000, height: 1000 } },
        sections,
    })

    assert.equal(await layout.goTo(null), false)
    assert.equal(await layout.goTo(Promise.reject(new Error('bad target'))), false)
    assert.equal(await layout.goTo({ index: 0.5 }), false)
    assert.equal(await layout.goTo({ index: -1 }), false)
    assert.equal(await layout.goTo({ index: 2 }), false)
    assert.equal(await layout.goTo({ index: 1 }), false)
    assert.equal(await layout.goToSpread(Number.NaN, 'center'), false)
    assert.equal(await layout.goToSpread(0.5, 'center'), false)
})


test('fixed layout preserves spread-none explicit navigation to non-linear sections', async () => {
    const sections = [
        { linear: 'yes', load: async () => 'page-0' },
        { linear: 'no', load: async () => 'auxiliary-page' },
    ]
    const layout = new FixedLayout()
    const relocations = []
    layout.addEventListener('relocate', event => relocations.push(event.detail))
    layout.open({
        dir: 'ltr',
        rendition: { spread: 'none', viewport: { width: 1000, height: 1000 } },
        sections,
    })

    assert.equal(await layout.goTo({ index: 0 }), true)
    assert.equal(await layout.goTo({ index: 1 }), true)
    assert.equal(layout.currentIndex, 1)
    assert.deepEqual(relocations.map(event => event.index), [0, 1])
})

for (const direction of ['ltr', 'rtl']) {
    test(`fixed layout ${direction} physical navigation skips spread-none non-linear sections`, async () => {
        const nonLinearLoads = []
        const sections = [
            { linear: 'yes', load: async () => 'page-0' },
            {
                linear: 'no',
                load: async () => {
                    nonLinearLoads.push(1)
                    return 'auxiliary-page-1'
                },
            },
            {
                linear: 'no',
                load: async () => {
                    nonLinearLoads.push(2)
                    return 'auxiliary-page-2'
                },
            },
            { linear: 'yes', load: async () => 'page-3' },
        ]
        const layout = new FixedLayout()
        const relocations = []
        layout.addEventListener('relocate', event => {
            relocations.push(event.detail.index)
        })
        layout.open({
            dir: direction,
            rendition: { spread: 'none', viewport: { width: 1000, height: 1000 } },
            sections,
        })

        assert.equal(await layout.goTo({ index: 0 }), true)
        assert.equal(await layout.next(), true)
        assert.equal(layout.currentIndex, 3)
        assert.equal(await layout.next(), false)
        assert.deepEqual(nonLinearLoads, [])

        assert.equal(await layout.prev(), true)
        assert.equal(layout.currentIndex, 0)
        assert.equal(await layout.prev(), false)
        assert.deepEqual(nonLinearLoads, [])

        assert.equal(await layout.goTo({ index: 1 }), true)
        assert.equal(layout.currentIndex, 1)
        assert.equal(await layout.next(), true)
        assert.equal(layout.currentIndex, 3)

        assert.equal(await layout.goTo({ index: 2 }), true)
        assert.equal(layout.currentIndex, 2)
        assert.equal(await layout.prev(), true)
        assert.equal(layout.currentIndex, 0)

        assert.deepEqual(nonLinearLoads, [1, 2])
        assert.deepEqual(relocations, [0, 3, 0, 1, 3, 2, 0])
        layout.destroy()
    })
}

test('fixed layout treats a missing section source as a proved pre-mutation no-op', async () => {
    const sections = [
        { linear: 'yes', pageSpread: 'center', load: async () => 'page-0' },
        { linear: 'yes', pageSpread: 'center', load: async () => null },
    ]
    const layout = new FixedLayout()
    const relocations = []
    layout.addEventListener('relocate', event => relocations.push(event.detail))
    layout.open({
        dir: 'ltr',
        rendition: { viewport: { width: 1000, height: 1000 } },
        sections,
    })

    assert.equal(await layout.goTo({ index: 0 }), true)
    assert.equal(await layout.next(), false)
    assert.equal(layout.currentIndex, 0)
    assert.equal(layout.getContents().find(content => content.index === 0)?.element.style.display, 'block')
    assert.deepEqual(relocations.map(event => event.index), [0])
})

test('fixed layout direct spread navigation rejects a missing or mismatched side', async () => {
    const sections = [
        { linear: 'yes', pageSpread: 'center', load: async () => 'page-0' },
        { linear: 'yes', pageSpread: 'right', load: async () => 'page-1' },
    ]
    const layout = new FixedLayout()
    layout.open({
        dir: 'ltr',
        rendition: { viewport: { width: 1000, height: 1000 } },
        sections,
    })

    assert.equal(await layout.goToSpread(0, 'left'), false)
    assert.equal(await layout.goToSpread(1, 'left'), false)
    assert.equal(await layout.goToSpread(1, 'right'), true)
    assert.equal(layout.currentIndex, 1)
})

test('fixed layout preserves visible and logical identity when destination loading fails before mutation', async () => {
    let successfulLoadUnloadCount = 0
    const sections = [
        { linear: 'yes', pageSpread: 'center', load: async () => 'page-0' },
        {
            linear: 'yes',
            pageSpread: 'left',
            load: async () => 'page-1',
            unload: () => { successfulLoadUnloadCount += 1 },
        },
        {
            linear: 'yes',
            pageSpread: 'right',
            load: async () => { throw new Error('load failed') },
        },
    ]
    const layout = new FixedLayout()
    const relocations = []
    layout.addEventListener('relocate', event => relocations.push(event.detail))
    layout.open({
        dir: 'ltr',
        rendition: { viewport: { width: 1000, height: 1000 } },
        sections,
    })

    assert.equal(await layout.goTo({ index: 0 }), true)
    assert.equal(await layout.next(), false)
    assert.equal(layout.currentIndex, 0)
    assert.equal(layout.getContents().find(content => content.index === 0)?.element.style.display, 'block')
    assert.deepEqual(relocations.map(event => event.index), [0])
    assert.equal(successfulLoadUnloadCount, 1)
})

test('fixed layout keeps a pre-mutation load failure authoritative when cleanup throws', async () => {
    const sections = [
        { linear: 'yes', pageSpread: 'center', load: async () => 'page-0' },
        {
            linear: 'yes',
            pageSpread: 'left',
            load: async () => 'page-1',
            unload: () => { throw new Error('cleanup failed') },
        },
        {
            linear: 'yes',
            pageSpread: 'right',
            load: async () => { throw new Error('load failed') },
        },
    ]
    const layout = new FixedLayout()
    const relocations = []
    layout.addEventListener('relocate', event => relocations.push(event.detail))
    layout.open({
        dir: 'ltr',
        rendition: { viewport: { width: 1000, height: 1000 } },
        sections,
    })

    assert.equal(await layout.goTo({ index: 0 }), true)
    assert.equal(await layout.next(), false)
    assert.equal(layout.currentIndex, 0)
    assert.equal(layout.getContents().find(content => content.index === 0)?.element.style.display, 'block')
    assert.deepEqual(relocations.map(event => event.index), [0])
})

test('fixed layout treats staged frame construction failure as authoritative no-move', async () => {
    globalThis.__fixedLayoutFrameLoadBehavior = new Map([
        ['missing-document', 'missing-document'],
    ])
    let activeUnloadCount = 0
    let failedDestinationUnloadCount = 0
    try {
        const sections = [
            {
                linear: 'yes',
                pageSpread: 'center',
                load: async () => 'page-0',
                unload: () => { activeUnloadCount += 1 },
            },
            {
                linear: 'yes',
                pageSpread: 'center',
                load: async () => 'missing-document',
                unload: () => { failedDestinationUnloadCount += 1 },
            },
        ]
        const layout = new FixedLayout()
        const relocations = []
        layout.addEventListener('relocate', event => relocations.push(event.detail))
        layout.open({
            dir: 'ltr',
            rendition: { viewport: { width: 1000, height: 1000 } },
            sections,
        })

        assert.equal(await layout.goTo({ index: 0 }), true)
        assert.equal(await layout.next(), false)
        assert.equal(layout.currentIndex, 0)
        assert.deepEqual(layout.getContents().map(content => content.index), [0])
        assert.equal(layout.getContents()[0]?.element.style.display, 'block')
        assert.deepEqual(relocations.map(event => event.index), [0])
        assert.equal(activeUnloadCount, 0)
        assert.equal(failedDestinationUnloadCount, 1)
    } finally {
        globalThis.__fixedLayoutFrameLoadBehavior = null
    }
})

test('fixed layout keeps resize observations scoped to the active spread while staging', async () => {
    const sections = [
        { linear: 'yes', pageSpread: 'center', load: async () => 'page-0' },
        { linear: 'yes', pageSpread: 'left', load: async () => 'page-1' },
        { linear: 'yes', pageSpread: 'right', load: async () => 'page-2' },
    ]
    const layout = new FixedLayout()
    layout.open({
        dir: 'ltr',
        rendition: { viewport: { width: 1000, height: 1000 } },
        sections,
    })

    assert.equal(await layout.goTo({ index: 0 }), true)
    const stagingObservations = []
    globalThis.__fixedLayoutOnResizeDuringFrameLoad = () => {
        stagingObservations.push({
            currentIndex: layout.currentIndex,
            contentIndexes: layout.getContents().map(content => content.index),
        })
    }
    globalThis.__fixedLayoutTriggerResizeDuringFrameLoad = true
    try {
        assert.equal(await layout.next(), true)
        assert.deepEqual(stagingObservations, [
            { currentIndex: 0, contentIndexes: [0] },
            { currentIndex: 0, contentIndexes: [0] },
        ])
        assert.equal(layout.currentIndex, 1)
        assert.equal(layout.getContents().length, 2)
    } finally {
        globalThis.__fixedLayoutTriggerResizeDuringFrameLoad = false
        globalThis.__fixedLayoutOnResizeDuringFrameLoad = null
    }
})

test('fixed layout leaves the active spread intact when a later staged frame fails', async () => {
    globalThis.__fixedLayoutFrameLoadBehavior = new Map([
        ['frame-error-second', 'error'],
    ])
    const failedDestinationUnloadCounts = [0, 0]
    try {
        const sections = [
            { linear: 'yes', load: async () => 'page-0' },
            { linear: 'yes', load: async () => 'page-1' },
            {
                linear: 'yes',
                load: async () => 'page-2',
                unload: () => { failedDestinationUnloadCounts[0] += 1 },
            },
            {
                linear: 'yes',
                load: async () => 'frame-error-second',
                unload: () => { failedDestinationUnloadCounts[1] += 1 },
            },
        ]
        const layout = new FixedLayout()
        const relocations = []
        layout.addEventListener('relocate', event => relocations.push(event.detail))
        layout.open({
            dir: 'ltr',
            rendition: { viewport: { width: 1000, height: 1000 } },
            sections,
        })

        assert.equal(await layout.goTo({ index: 0 }), true)
        const publishedDestinationIndexes = []
        layout.addEventListener('load', event => {
            if (event.detail.index >= 2) publishedDestinationIndexes.push(event.detail.index)
        })

        assert.equal(await layout.goTo({ index: 3 }), false)
        assert.deepEqual(publishedDestinationIndexes, [])
        assert.equal(layout.currentIndex, 0)
        assert.deepEqual(layout.getContents().map(content => content.index), [0, 1])
        assert.deepEqual(relocations.map(event => event.index), [0])
        assert.deepEqual(failedDestinationUnloadCounts, [1, 1])
    } finally {
        globalThis.__fixedLayoutFrameLoadBehavior = null
    }
})

test('fixed layout converts staged iframe error events into truthful no-movement', async () => {
    globalThis.__fixedLayoutFrameLoadBehavior = new Map([
        ['frame-error', 'error'],
    ])
    try {
        const sections = [
            { linear: 'yes', pageSpread: 'center', load: async () => 'page-0' },
            { linear: 'yes', pageSpread: 'center', load: async () => 'frame-error' },
        ]
        const layout = new FixedLayout()
        layout.open({
            dir: 'ltr',
            rendition: { viewport: { width: 1000, height: 1000 } },
            sections,
        })

        assert.equal(await layout.goTo({ index: 0 }), true)
        assert.equal(await layout.next(), false)
        assert.equal(layout.currentIndex, 0)
        assert.deepEqual(layout.getContents().map(content => content.index), [0])
    } finally {
        globalThis.__fixedLayoutFrameLoadBehavior = null
    }
})


for (const [metadata, expectedWidth] of [
    ['width = 1200, height = 800', 1200],
    ['Height=800; WIDTH = 1200px', 1200],
    ['width=1200 height=800', 1200],
    ['width=100%,height=800', 900],
    ['width=1200oops,height=800', 900],
]) {
    test(`fixed layout resolves document viewport ${metadata} before the book fallback`, async t => {
        globalThis.__fixedLayoutViewportBySource = new Map([['page', metadata]])
        t.after(() => { globalThis.__fixedLayoutViewportBySource = null })
        const layout = new FixedLayout()
        t.after(() => layout.destroy())
        layout.open({
            rendition: { spread: 'none', viewport: 'width = 900, height = 800' },
            sections: [{ linear: 'yes', load: async () => 'page' }],
        })
        assert.equal(await layout.goTo({ index: 0 }), true)
        const [content] = layout.getContents()
        assert.equal(content.iframe.style.width, `${expectedWidth}px`)
        assert.equal(content.iframe.style.height, '800px')
    })
}

test('fixed layout ignores invalid document viewport metadata in favor of a valid rendition viewport', async () => {
    globalThis.__fixedLayoutBounds = { width: 600, height: 900 }
    globalThis.__fixedLayoutViewportBySource = new Map([
        ['page-invalid-meta', 'width=device-width,height=900'],
    ])
    try {
        const layout = new FixedLayout()
        layout.open({
            dir: 'ltr',
            rendition: {
                spread: 'none',
                viewport: 'width=1200,height=900',
            },
            sections: [
                { linear: 'yes', load: async () => 'page-invalid-meta' },
            ],
        })

        assert.equal(await layout.goTo({ index: 0 }), true)
        const content = layout.getContents()[0]
        assert.equal(content?.iframe.style.transform, 'scale(0.5)')
        assert.equal(content?.element.style.width, '600px')
        assert.equal(content?.element.style.height, '450px')
    } finally {
        globalThis.__fixedLayoutBounds = null
        globalThis.__fixedLayoutViewportBySource = null
    }
})

test('fixed layout parses a string rendition viewport when the document has no viewport metadata', async () => {
    globalThis.__fixedLayoutBounds = { width: 600, height: 900 }
    try {
        const layout = new FixedLayout()
        layout.open({
            dir: 'ltr',
            rendition: {
                spread: 'none',
                viewport: 'width=1200,height=900',
            },
            sections: [
                { linear: 'yes', load: async () => 'page-0' },
            ],
        })

        assert.equal(await layout.goTo({ index: 0 }), true)
        const content = layout.getContents()[0]
        assert.equal(content?.iframe.style.transform, 'scale(0.5)')
        assert.equal(content?.element.style.width, '600px')
        assert.equal(content?.element.style.height, '450px')
    } finally {
        globalThis.__fixedLayoutBounds = null
    }
})

test('fixed layout releases replaced and destroyed section load references', async () => {
    const unloadCounts = [0, 0]
    const sections = [
        {
            linear: 'yes',
            pageSpread: 'center',
            load: async () => 'page-0',
            unload: () => { unloadCounts[0] += 1 },
        },
        {
            linear: 'yes',
            pageSpread: 'center',
            load: async () => 'page-1',
            unload: () => { unloadCounts[1] += 1 },
        },
    ]
    const layout = new FixedLayout()
    layout.open({
        dir: 'ltr',
        rendition: { viewport: { width: 1000, height: 1000 } },
        sections,
    })

    assert.equal(await layout.goTo({ index: 0 }), true)
    assert.deepEqual(unloadCounts, [0, 0])

    assert.equal(await layout.next(), true)
    assert.deepEqual(unloadCounts, [1, 0])

    layout.destroy()
    assert.deepEqual(unloadCounts, [1, 1])

    layout.destroy()
    assert.deepEqual(unloadCounts, [1, 1])
})

for (const { label, spread, pageSpread, viewports } of [
    { label: 'spread none', spread: 'none', viewports: ['landscape', 'portrait'] },
    { label: 'centered spine item under spread both', spread: 'both', pageSpread: 'center',
        viewports: ['portrait', 'landscape'] },
]) {
    test(`fixed layout fits ${label} to the viewport before and after rotation`, async () => {
        const dimensions = {
            landscape: { width: 1200, height: 800, scale: 1 },
            portrait: { width: 600, height: 1000, scale: 0.5 },
        }
        globalThis.__fixedLayoutBounds = dimensions[viewports[0]]
        const layout = new FixedLayout()
        try {
            const loads = [], relocations = []
            layout.addEventListener('relocate', event => relocations.push(event.detail.index))
            layout.open({
                dir: 'ltr',
                rendition: { spread, viewport: { width: 1200, height: 800 } },
                sections: [0, 1].map(index => ({
                    linear: 'yes',
                    pageSpread: index === 0 ? pageSpread : undefined,
                    load: async () => { loads.push(index); return `page-${index}` },
                })),
            })

            assert.equal(await layout.goTo({ index: 0 }), true)
            const [original] = layout.getContents()
            for (const viewport of viewports) {
                const { width, height, scale } = dimensions[viewport]
                if (viewport !== viewports[0]) {
                    globalThis.__fixedLayoutBounds = { width, height }
                    globalThis.__fixedLayoutResizeObserverCallback()
                }
                const contents = layout.getContents()
                assert.deepEqual(contents.map(content => content.index), [0])
                const [page] = contents
                assert.equal(page.iframe, original.iframe)
                assert.equal(page.element.style.display, 'block')
                assert.equal(page.iframe.style.transform, `scale(${scale})`)
                assert.equal(page.element.style.width, `${1200 * scale}px`)
                assert.equal(page.element.style.height, `${800 * scale}px`)
                assert.equal(layout.currentIndex, 0)
                assert.deepEqual(loads, [0])
                assert.deepEqual(relocations, [0])
            }
        } finally {
            layout.destroy()
            globalThis.__fixedLayoutBounds = null
        }
    })
}

test('fixed layout portrait side navigation recomputes scale for the selected page viewport', async () => {
    globalThis.__fixedLayoutBounds = { width: 600, height: 900 }
    globalThis.__fixedLayoutViewportBySource = new Map([
        ['page-0', 'width=600,height=900'],
        ['page-1', 'width=1200,height=900'],
    ])
    try {
        const sections = [
            { linear: 'yes', load: async () => 'page-0' },
            { linear: 'yes', load: async () => 'page-1' },
        ]
        const layout = new FixedLayout()
        layout.open({
            dir: 'ltr',
            rendition: { viewport: { width: 1000, height: 1000 } },
            sections,
        })

        assert.equal(await layout.goTo({ index: 0 }), true)
        const left = layout.getContents().find(content => content.index === 0)
        const right = layout.getContents().find(content => content.index === 1)
        assert.equal(left?.element.style.display, 'block')
        assert.equal(right?.element.style.display, 'none')
        assert.equal(left?.iframe.style.transform, 'scale(1)')
        assert.equal(right?.iframe.style.transform, 'scale(1)')

        assert.equal(await layout.next(), true)
        assert.equal(layout.currentIndex, 1)
        assert.equal(left?.element.style.display, 'none')
        assert.equal(right?.element.style.display, 'block')
        assert.equal(left?.iframe.style.transform, 'scale(0.5)')
        assert.equal(right?.iframe.style.transform, 'scale(0.5)')
        assert.equal(right?.element.style.width, '600px')
    } finally {
        globalThis.__fixedLayoutBounds = null
        globalThis.__fixedLayoutViewportBySource = null
    }
})

for (const spread of ['none', 'both']) {
    test(`fixed layout fits a centered page to the whole landscape viewport with spread=${spread}`, async t => {
        globalThis.__fixedLayoutBounds = { width: 1000, height: 800 }
        t.after(() => { globalThis.__fixedLayoutBounds = null })
        const layout = new FixedLayout()
        t.after(() => layout.destroy())
        layout.open({
            dir: 'ltr',
            rendition: { spread, viewport: { width: 1200, height: 800 } },
            sections: [{ linear: 'yes', pageSpread: 'center', load: async () => 'wide-page' }],
        })
        assert.equal(await layout.goTo({ index: 0 }), true)
        const [page] = layout.getContents()
        assert.equal(page.element.style.width, '1000px')
        assert.equal(page.iframe.style.transform, `scale(${1000 / 1200})`)
    })
}

test('portrait-only spreads switch to individual pages in landscape', async t => {
    globalThis.__fixedLayoutBounds = { width: 800, height: 1000 }
    t.after(() => { globalThis.__fixedLayoutBounds = null })
    const layout = new FixedLayout()
    t.after(() => layout.destroy())
    layout.open({
        dir: 'ltr',
        rendition: { spread: 'portrait', viewport: { width: 600, height: 800 } },
        sections: [0, 1].map(index => ({ linear: 'yes', load: async () => 'page-' + index })),
    })
    const visible = () => layout.getContents().filter(page => page.element.style.display === 'block').map(page => page.index)
    assert.equal(await layout.goTo({ index: 0 }), true)
    assert.deepEqual(visible(), [0, 1])
    globalThis.__fixedLayoutBounds = { width: 1000, height: 800 }
    globalThis.__fixedLayoutResizeObserverCallback()
    assert.deepEqual(visible(), [0])
    assert.equal(await layout.next(), true)
    assert.deepEqual(visible(), [1])
    assert.equal(await layout.prev(), true)
    assert.deepEqual(visible(), [0])
    assert.equal(await layout.next(), true)
    assert.deepEqual(visible(), [1])
})

test('fixed layout landscape turns operate on complete spreads without false side movement', async () => {
    globalThis.__fixedLayoutBounds = { width: 1200, height: 800 }
    try {
        const sections = [
            { linear: 'yes', load: async () => 'page-0' },
            { linear: 'yes', load: async () => 'page-1' },
        ]
        const layout = new FixedLayout()
        const relocations = []
        layout.addEventListener('relocate', event => relocations.push(event.detail))
        layout.open({
            dir: 'ltr',
            rendition: { viewport: { width: 1000, height: 1000 } },
            sections,
        })

        assert.equal(await layout.goTo({ index: 0 }), true)
        assert.deepEqual(
            layout.getContents().map(content => content.element.style.display),
            ['block', 'block']
        )
        assert.deepEqual(
            layout.getContents().map(content => content.element.style.width),
            ['600px', '600px']
        )
        assert.equal(await layout.next(), false)
        assert.equal(await layout.prev(), false)
        assert.deepEqual(relocations.map(event => event.index), [0])
    } finally {
        globalThis.__fixedLayoutBounds = null
    }
})

test('fixed layout reserves the blank half beside a one-sided landscape spread', async () => {
    globalThis.__fixedLayoutBounds = { width: 1200, height: 800 }
    const layout = new FixedLayout()
    try {
        layout.open({
            dir: 'ltr',
            rendition: { spread: 'both', viewport: { width: 1200, height: 800 } },
            sections: [{ linear: 'yes', pageSpread: 'left', load: async () => 'page-0' }],
        })

        assert.equal(await layout.goTo({ index: 0 }), true)
        const contents = layout.getContents()
        // Blank slots reserve layout space but are not navigable spine items.
        assert.deepEqual(contents.map(content => content.index), [0])
        assert.equal(contents[0].element.style.width, '600px')
        assert.equal(layout.visibleEndIndex, 0)
    } finally {
        layout.destroy()
        globalThis.__fixedLayoutBounds = null
    }
})


test('fixed layout prevents an older delayed navigation from replacing a newer destination', async () => {
    let resolveDelayedSource
    const delayedSource = new Promise(resolve => { resolveDelayedSource = resolve })
    let resolveDelayedLoadStarted
    const delayedLoadStarted = new Promise(resolve => { resolveDelayedLoadStarted = resolve })
    let delayedUnloadCount = 0
    const sections = [
        { linear: 'yes', load: async () => 'page-0' },
        {
            linear: 'yes',
            load: async () => {
                resolveDelayedLoadStarted()
                return await delayedSource
            },
            unload: () => { delayedUnloadCount += 1 },
        },
        { linear: 'yes', load: async () => 'page-2' },
    ]
    const layout = new FixedLayout()
    const relocations = []
    const publishedIndexes = []
    layout.addEventListener('relocate', event => relocations.push(event.detail.index))
    layout.addEventListener('load', event => publishedIndexes.push(event.detail.index))
    layout.open({
        dir: 'ltr',
        rendition: {
            spread: 'none',
            viewport: { width: 1000, height: 1000 },
        },
        sections,
    })

    assert.equal(await layout.goTo({ index: 0 }), true)
    const olderNavigation = layout.goTo({ index: 1 })
    await delayedLoadStarted

    assert.equal(await layout.goTo({ index: 2 }), true)
    const olderResult = await olderNavigation
    assert.equal(olderResult?.ignored, true)
    assert.equal(olderResult?.superseded, true)
    assert.equal(olderResult?.reason, 'fixedLayoutNavigationSuperseded')
    assert.equal(layout.currentIndex, 2)
    assert.deepEqual(relocations, [0, 2])
    assert.deepEqual(publishedIndexes, [0, 2])

    resolveDelayedSource('page-1')
    await new Promise(resolve => setImmediate(resolve))
    assert.equal(delayedUnloadCount, 1)
    assert.equal(layout.currentIndex, 2)
    assert.deepEqual(relocations, [0, 2])
})

test('fixed layout supersession settles a staged iframe that never loads', async () => {
    globalThis.__fixedLayoutFrameLoadBehavior = new Map([
        ['pending-frame', 'pending'],
    ])
    let supersededUnloadCount = 0
    try {
        const sections = [
            { linear: 'yes', load: async () => 'page-0' },
            {
                linear: 'yes',
                load: async () => 'pending-frame',
                unload: () => { supersededUnloadCount += 1 },
            },
            { linear: 'yes', load: async () => 'page-2' },
        ]
        const layout = new FixedLayout()
        const relocations = []
        layout.addEventListener('relocate', event => relocations.push(event.detail.index))
        layout.open({
            dir: 'ltr',
            rendition: {
                spread: 'none',
                viewport: { width: 1000, height: 1000 },
            },
            sections,
        })

        assert.equal(await layout.goTo({ index: 0 }), true)
        let resolveFrameStarted
        const frameStarted = new Promise(resolve => { resolveFrameStarted = resolve })
        globalThis.__fixedLayoutOnFrameSource = source => {
            if (source === 'pending-frame') resolveFrameStarted()
        }
        const stagedNavigation = layout.goTo({ index: 1 })
        await frameStarted

        assert.equal(await layout.goTo({ index: 2 }), true)
        const stagedResult = await stagedNavigation
        assert.equal(stagedResult?.ignored, true)
        assert.equal(stagedResult?.reason, 'fixedLayoutNavigationSuperseded')
        assert.equal(supersededUnloadCount, 1)
        assert.equal(layout.currentIndex, 2)
        assert.deepEqual(relocations, [0, 2])
    } finally {
        globalThis.__fixedLayoutFrameLoadBehavior = null
        globalThis.__fixedLayoutOnFrameSource = null
    }
})

test('fixed layout destruction settles pending staged navigation and releases both owners', async () => {
    globalThis.__fixedLayoutFrameLoadBehavior = new Map([
        ['pending-frame-destroy', 'pending'],
    ])
    const unloadCounts = [0, 0]
    try {
        const sections = [
            {
                linear: 'yes',
                load: async () => 'page-0',
                unload: () => { unloadCounts[0] += 1 },
            },
            {
                linear: 'yes',
                load: async () => 'pending-frame-destroy',
                unload: () => { unloadCounts[1] += 1 },
            },
        ]
        const layout = new FixedLayout()
        layout.open({
            dir: 'ltr',
            rendition: {
                spread: 'none',
                viewport: { width: 1000, height: 1000 },
            },
            sections,
        })

        assert.equal(await layout.goTo({ index: 0 }), true)
        let resolveFrameStarted
        const frameStarted = new Promise(resolve => { resolveFrameStarted = resolve })
        globalThis.__fixedLayoutOnFrameSource = source => {
            if (source === 'pending-frame-destroy') resolveFrameStarted()
        }
        const pendingNavigation = layout.next()
        await frameStarted
        layout.destroy()

        const result = await pendingNavigation
        assert.equal(result?.ignored, true)
        assert.equal(result?.superseded, true)
        assert.equal(result?.reason, 'fixedLayoutDestroyed')
        assert.deepEqual(unloadCounts, [1, 1])
        assert.deepEqual(layout.getContents(), [])
    } finally {
        globalThis.__fixedLayoutFrameLoadBehavior = null
        globalThis.__fixedLayoutOnFrameSource = null
    }
})

test('fixed layout shares one section resource across superseded duplicate destinations', async () => {
    let resolveDestinationSource
    const destinationSource = new Promise(resolve => { resolveDestinationSource = resolve })
    let resolveLoadStarted
    const loadStarted = new Promise(resolve => { resolveLoadStarted = resolve })
    let destinationLoadCount = 0
    let destinationUnloadCount = 0
    const sections = [
        { linear: 'yes', load: async () => 'page-0' },
        {
            linear: 'yes',
            load: async () => {
                destinationLoadCount += 1
                resolveLoadStarted()
                return await destinationSource
            },
            unload: () => { destinationUnloadCount += 1 },
        },
    ]
    const layout = new FixedLayout()
    layout.open({
        dir: 'ltr',
        rendition: {
            spread: 'none',
            viewport: { width: 1000, height: 1000 },
        },
        sections,
    })

    assert.equal(await layout.goTo({ index: 0 }), true)
    const olderNavigation = layout.goTo({ index: 1 })
    await loadStarted
    const newerNavigation = layout.goTo({ index: 1 })

    resolveDestinationSource('shared-destination')
    const [olderResult, newerResult] = await Promise.all([
        olderNavigation,
        newerNavigation,
    ])

    assert.equal(olderResult?.ignored, true)
    assert.equal(olderResult?.reason, 'fixedLayoutNavigationSuperseded')
    assert.equal(newerResult, true)
    assert.equal(destinationLoadCount, 1)
    assert.equal(destinationUnloadCount, 0)
    assert.equal(layout.currentIndex, 1)

    layout.destroy()
    assert.equal(destinationUnloadCount, 1)
})

test('fixed layout does not publish an obsolete relocation after a load observer navigates again', async () => {
    const sections = [
        { linear: 'yes', pageSpread: 'center', load: async () => 'page-0' },
        { linear: 'yes', pageSpread: 'left', load: async () => 'page-1' },
        { linear: 'yes', pageSpread: 'right', load: async () => 'page-2' },
    ]
    const layout = new FixedLayout()
    const relocations = []
    layout.addEventListener('relocate', event => relocations.push(event.detail.index))
    layout.open({
        dir: 'ltr',
        rendition: { viewport: { width: 1000, height: 1000 } },
        sections,
    })

    assert.equal(await layout.goTo({ index: 0 }), true)
    let reentered = false
    layout.addEventListener('load', event => {
        if (event.detail.index !== 1 || reentered) return
        reentered = true
        void layout.next()
    })

    assert.equal(await layout.goTo({ index: 1 }), true)
    assert.equal(layout.currentIndex, 2)
    assert.deepEqual(relocations, [0, 2])
})

test('fixed layout stops publishing committed frame loads after synchronous teardown', async () => {
    const sections = [
        { linear: 'yes', pageSpread: 'center', load: async () => 'page-0' },
        { linear: 'yes', pageSpread: 'left', load: async () => 'page-1' },
        { linear: 'yes', pageSpread: 'right', load: async () => 'page-2' },
    ]
    const layout = new FixedLayout()
    const relocations = []
    layout.addEventListener('relocate', event => relocations.push(event.detail.index))
    layout.open({
        dir: 'ltr',
        rendition: { viewport: { width: 1000, height: 1000 } },
        sections,
    })

    assert.equal(await layout.goTo({ index: 0 }), true)
    const loadedIndexes = []
    layout.addEventListener('load', event => {
        loadedIndexes.push(event.detail.index)
        if (event.detail.index === 1) layout.destroy()
    })

    assert.equal(await layout.goTo({ index: 1 }), true)
    assert.deepEqual(loadedIndexes, [1])
    assert.deepEqual(relocations, [0])
    assert.deepEqual(layout.getContents(), [])
})

test('fixed layout refuses a physical turn without superseding direct navigation ownership', async () => {
    let resolveDestination
    let markDestinationStarted
    const destinationStarted = new Promise(resolve => {
        markDestinationStarted = resolve
    })
    const destinationSource = new Promise(resolve => {
        resolveDestination = resolve
    })
    const layout = new FixedLayout()
    layout.open({
        dir: 'ltr',
        rendition: {
            spread: 'none',
            viewport: { width: 1000, height: 1000 },
        },
        sections: [
            { linear: 'yes', load: async () => 'page-0' },
            {
                linear: 'yes',
                load: async () => {
                    markDestinationStarted()
                    return await destinationSource
                },
            },
        ],
    })

    assert.equal(await layout.goTo({ index: 0 }), true)
    const directNavigation = layout.goTo({ index: 1 }, {
        relocationID: 'direct-relocation',
    })
    await destinationStarted
    assert.equal(layout.navigationInFlight, true)

    const refusedTurn = await layout.prev(undefined, {
        ignoreIfNavigationInFlight: true,
    })
    assert.equal(refusedTurn?.ignored, true)
    assert.equal(refusedTurn?.superseded, undefined)
    assert.equal(refusedTurn?.reason, 'rendererNavigationInFlight')
    assert.equal(layout.navigationInFlight, true)

    resolveDestination('page-1')
    assert.equal(await directNavigation, true)
    assert.equal(layout.navigationInFlight, false)
    assert.equal(layout.currentIndex, 1)
})

test('fixed layout publishes the exact direct relocation identifier', async () => {
    const layout = new FixedLayout()
    const relocations = []
    layout.addEventListener('relocate', event => relocations.push(event.detail))
    layout.open({
        dir: 'ltr',
        rendition: {
            spread: 'none',
            viewport: { width: 1000, height: 1000 },
        },
        sections: [
            { linear: 'yes', load: async () => 'page-0' },
            { linear: 'yes', load: async () => 'page-1' },
        ],
    })

    assert.equal(await layout.goTo({ index: 0 }, {
        relocationID: 'relocation-zero',
    }), true)
    assert.equal(await layout.goTo({ index: 1 }, {
        relocationID: 'relocation-one',
    }), true)

    assert.deepEqual(relocations.map(detail => ({
        index: detail.index,
        relocationID: detail.relocationID,
    })), [
        { index: 0, relocationID: 'relocation-zero' },
        { index: 1, relocationID: 'relocation-one' },
    ])
})


test('terminal endcap preserves spine identity and rejects lookup-owned navigation', async () => {
    const sections = [{linear:'yes',load:async()=>'page-0'},{linear:'no',load:async()=>'supplement'}]
    const layout = new FixedLayout()
    let entered=0, left=0, relocations=0
    let departureDirection
    layout.open({dir:'ltr',rendition:{viewport:{width:1000,height:1000}},sections})
    await layout.goTo({index:0})
    layout.addEventListener('relocate',()=>relocations++)
    layout.bookEndcap = {
        visible: false,
        enter() {
            if (this.visible) return false
            entered++
            this.visible = true
            return true
        },
        leave({ pageTurnDirection } = {}) {
            left++
            departureDirection = pageTurnDirection
            this.visible = false
        },
    }
    assert.equal(await layout.next(undefined,{allowBookEndcap:false}),false)
    assert.equal(entered,0)
    const result=await layout.next()
    assert.equal(result.endcapNavigation,true)
    assert.equal(result.authoritativeNoMove,true)
    assert.equal(layout.currentIndex,0)
    assert.equal(entered,1)
    assert.equal(await layout.next(),false)
    assert.equal((await layout.prev(undefined,{allowBookEndcap:false})).authoritativeNoMove,true)
    assert.equal(left,0)
    assert.equal((await layout.prev()).endcapNavigation,true)
    assert.equal(left,1)
    assert.equal(departureDirection, 'backward')
    assert.equal(layout.currentIndex,0)
    assert.equal(sections.length,2)
    assert.equal(relocations,0)
    layout.destroy()
})


for (const nodeName of ['svg', 's:svg']) {
    for (const viewBox of [
        '0 0 1200 800',
        '0,0,1200,800',
        '0, 0 1200,800',
        ' \t0 ,\n0,\t1200 , 800\r ',
        '-10.5,+.25,1.2e3,8E2',
    ]) {
        test(`fixed layout sizes ${nodeName} with viewBox ${JSON.stringify(viewBox)}`, async () => {
            const layout = new FixedLayout()
            globalThis.__fixedLayoutBounds = { width: 600, height: 900 }
            globalThis.__fixedLayoutDocumentRootBySource = new Map([['svg-page', {
                nodeName,
                localName: 'svg',
                namespaceURI: 'http://www.w3.org/2000/svg',
                getAttribute: name => name === 'viewBox' ? viewBox : null,
            }]])
            try {
                layout.open({
                    dir: 'ltr',
                    rendition: { spread: 'none', viewport: { width: 1000, height: 1000 } },
                    sections: [{ linear: 'yes', load: async () => 'svg-page' }],
                })
                assert.equal(await layout.goTo({ index: 0 }), true)
                const content = layout.getContents()[0]
                assert.equal(content.iframe.style.width, '1200px')
                assert.equal(content.iframe.style.height, '800px')
                assert.equal(content.iframe.style.transform, 'scale(0.5)')
                assert.equal(content.element.style.width, '600px')
                assert.equal(content.element.style.height, '400px')
            } finally {
                layout.destroy()
                globalThis.__fixedLayoutBounds = null
                globalThis.__fixedLayoutDocumentRootBySource = null
            }
        })
    }
}

for (const viewBox of [
    null, '', '0,0,1200', '0,0,1200,800,1', '0,,1200,800',
    '0,0,1200px,800', '0,0,0,800', '0,0,-1200,800',
    '0,0,1200,0', '0,0,1200,-800', '0,0,1e999,800',
    'NaN,0,1200,800', '0,0,NaN,800', '0 0 1200px 800',
    '0 0 1200 800 1', 'NaN 0 1200 800',
    '\u00a00 0 1200 800', '0 0 1200 800\u00a0',
    '\f0 0 1200 800', '0 0 1200 800\f',
    '\ufeff0 0 1200 800', '0 0 1200 800\ufeff',
]) {
    test(`fixed layout retains rendition fallback for invalid SVG viewBox ${JSON.stringify(viewBox)}`, async () => {
        const layout = new FixedLayout()
        globalThis.__fixedLayoutBounds = { width: 600, height: 900 }
        globalThis.__fixedLayoutDocumentRootBySource = new Map([['invalid-svg-page', {
            nodeName: 'svg',
            localName: 'svg',
            namespaceURI: 'http://www.w3.org/2000/svg',
            getAttribute: name => name === 'viewBox' ? viewBox : null,
        }]])
        try {
            layout.open({
                dir: 'ltr',
                rendition: { spread: 'none', viewport: { width: 1000, height: 1000 } },
                sections: [{ linear: 'yes', load: async () => 'invalid-svg-page' }],
            })
            assert.equal(await layout.goTo({ index: 0 }), true)
            const content = layout.getContents()[0]
            assert.equal(content.iframe.style.width, '1000px')
            assert.equal(content.iframe.style.height, '1000px')
            assert.equal(content.iframe.style.transform, 'scale(0.6)')
            assert.equal(content.element.style.width, '600px')
            assert.equal(content.element.style.height, '600px')
        } finally {
            layout.destroy()
            globalThis.__fixedLayoutBounds = null
            globalThis.__fixedLayoutDocumentRootBySource = null
        }
    })
}

test('fixed layout reports display after relocation only for a retained spread', async () => {
    const layout = new FixedLayout()
    const events = []
    assert.equal(layout.currentIndex, -1)
    layout.open({
        dir: 'ltr',
        rendition: { spread: 'none', viewport: { width: 1000, height: 1000 } },
        sections: [0, 1].map(index => ({ linear: 'yes', load: async () => 'page-' + index })),
    })
    layout.addEventListener('relocate', ({ detail }) => {
        events.push(['relocate', detail.index])
        if (detail.index === 1) layout.destroy()
    })
    layout.addEventListener('didDisplay', () => events.push(['display', layout.currentIndex]))
    try {
        assert.equal(await layout.goTo({ index: 0 }), true)
        await layout.next()
        assert.deepEqual(events, [['relocate', 0], ['display', 0], ['relocate', 1]])
    } finally {
        layout.destroy()
    }
})
