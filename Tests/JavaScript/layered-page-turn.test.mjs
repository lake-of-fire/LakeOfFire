import assert from 'node:assert/strict'
import test from 'node:test'
import {
    edgeRubberBandOffset,
    isNearBlackPaperLuma,
    LayeredPageTurnController,
    pageTurnDirectionForSpine,
    paperLiftStrength,
    parseCSSColorLuma,
    settleDurationMs,
    settleProgress,
    shouldCommitSlideDrag,
    slideGeometry,
    wheelPageDistance,
} from '../../Sources/LakeOfFireReader/Resources/Resources/foliate-js/layered-page-turn.js'
import {
    canBufferPageTurnPreviewMutation,
    syncPageTurnPreviewSegmentMutations,
} from '../../Sources/LakeOfFireReader/Resources/Resources/foliate-js/page-turn-preview.js'

function computedStyle(element) {
    return {
        writingMode: 'horizontal-tb', direction: 'ltr', display: 'block',
        flexDirection: 'row', flexWrap: 'nowrap', ...element.style,
    }
}

function fixture({ reduced = false, deferred = false } = {}) {
    let now = 0
    let id = 0
    const frames = new Map()
    const timers = new Map()
    const makeDocument = () => Object.assign(new EventTarget(), {
        nodeType: 9, documentElement: { style: {} }, getSelection: () => ({ toString: () => '' }),
    })
    const doc = makeDocument()
    let currentDoc = doc
    const env = Object.assign(new EventTarget(), {
        document: Object.assign(new EventTarget(), { hidden: false }),
        performance: { now: () => now },
        matchMedia: () => ({ matches: reduced }),
        requestAnimationFrame: callback => { frames.set(++id, callback); return id },
        cancelAnimationFrame: id => frames.delete(id),
        setTimeout: callback => { timers.set(++id, callback); return id },
        clearTimeout: id => timers.delete(id),
    })
    const turns = []
    const captures = new Set()
    let release
    const renderer = Object.assign(new EventTarget(), {
        setPointerCapture: id => captures.add(id),
        hasPointerCapture: id => captures.has(id),
        releasePointerCapture: id => captures.delete(id),
        pageTurnDirection: 'ltr', getBoundingClientRect: () => ({ width: 800 }),
        getContents: () => [{ doc: currentDoc }], cancelPageTurn() { turns.at(-1)?.cancel() },
        preparePageTurn(direction) {
            const turn = { direction, updates: [], commits: [], cancelled: false,
                update(progress) { if (!this.cancelled) this.updates.push(progress) },
                commit(options) { this.commits.push(options); return true },
                cancel() { this.cancelled = true },
            }
            turns.push(turn)
            return deferred ? new Promise(resolve => { release = () => resolve(turn) }) : Promise.resolve(turn)
        },
    })
    const controller = new LayeredPageTurnController(renderer, env)
    async function flush() { for (let i = 0; i < 8; i++) await Promise.resolve() }
    async function frame(ms = 600) {
        now += ms
        const work = [...frames.values()]
        frames.clear()
        await Promise.all(work.map(callback => callback(now)))
        await flush()
    }
    function commitDocument(document = currentDoc) {
        currentDoc = document
        renderer.dispatchEvent(new Event('document-committed'))
    }
    function pointer(type, x, y = 0, extra = {}, surface = renderer) {
        const event = new Event(type, { cancelable: true })
        const { timeStamp, isTrusted, ...rest } = extra
        Object.assign(event, { pointerId: 1, pointerType: 'touch', button: 0, isPrimary: true,
            clientX: x, clientY: y, ...rest })
        if (timeStamp !== undefined) Object.defineProperty(event, 'timeStamp', { value: timeStamp })
        if (isTrusted !== undefined) Object.defineProperty(event, 'isTrusted', { value: isTrusted })
        env.document.dispatchEvent(event) // Model the document's capture phase.
        surface.dispatchEvent(event)
        return event
    }
    function touch(type, points) {
        const event = new Event(type, { cancelable: true })
        event.touches = points.map(([identifier, clientX, clientY]) => ({
            identifier, clientX, clientY,
        }))
        doc.dispatchEvent(event)
        return event
    }
    function click(extra = {}, target = env.document) {
        const event = new Event('click', { cancelable: true })
        Object.assign(event, { detail: 1, clientX: 100, clientY: 0, ...extra })
        target.dispatchEvent(event)
        return event
    }
    function wheel(x, y, elements = []) {
        const event = new Event('wheel', { cancelable: true })
        Object.assign(event, { deltaX: x, deltaY: y, deltaMode: 0 })
        if (elements.length) {
            event.composedPath = () => [...elements, doc]
            doc.dispatchEvent(event)
        } else renderer.dispatchEvent(event)
        return event
    }
    return { controller, renderer, doc, makeDocument, env, turns, captures, frame, flush, pointer, touch, click, wheel,
        commitDocument, release: () => release?.() }
}

test('losing the active pointer capture cancels paint and permits a fresh drag', async () => {
    const f = fixture()
    f.pointer('pointerdown', 700)
    f.pointer('pointermove', 100)
    await f.flush()
    f.captures.delete(1)
    f.pointer('lostpointercapture', 100)
    assert.equal(f.controller.active, false)
    assert.equal(f.turns[0].cancelled, true)
    assert.equal(f.turns[0].commits.length, 0)
    f.pointer('pointerdown', 700)
    f.pointer('pointermove', 100)
    await f.flush()
    f.pointer('pointerup', 100)
    await f.flush()
    await f.frame()
    assert.equal(f.turns[1].commits.length, 1)
    f.controller.destroy()
})

test('capture loss fences late preparation without waiting for pointerup', async () => {
    const f = fixture({ deferred: true })
    f.pointer('pointerdown', 700)
    f.pointer('pointermove', 100)
    f.captures.delete(1)
    f.pointer('lostpointercapture', 100)
    f.release()
    await f.flush()
    assert.equal(f.controller.active, false)
    assert.equal(f.turns[0].cancelled, true)
    assert.deepEqual(f.turns[0].updates, [])
    assert.equal(f.turns[0].commits.length, 0)
    f.controller.destroy()
})

test('implicit touch capture handoff preserves the capture held by the current target', async () => {
    const f = fixture()
    f.pointer('pointerdown', 700)
    f.pointer('pointermove', 100)
    await f.flush()
    assert.equal(f.captures.has(1), true)
    // A bubbling loss from the old implicit target can be retargeted to the
    // same shadow host that now owns explicit capture.
    f.pointer('lostpointercapture', 100)
    assert.equal(f.controller.active, true)
    assert.equal(f.turns[0].cancelled, false)
    f.pointer('pointerup', 100)
    await f.flush()
    await f.frame()
    assert.equal(f.turns[0].commits.length, 1)
    f.controller.destroy()
})

test('blur and destruction release owned pointer capture', async () => {
    for (const action of ['blur', 'destroy']) {
        const f = fixture()
        f.pointer('pointerdown', 700)
        f.pointer('pointermove', 100)
        await f.flush()
        assert.equal(f.captures.has(1), true)
        if (action === 'blur') f.env.dispatchEvent(new Event('blur'))
        else f.controller.destroy()
        assert.equal(f.captures.has(1), false)
        assert.equal(f.controller.active, false)
        f.controller.destroy()
    }
})

test('other pointer cancellation cannot cancel the current drag', async () => {
    const f = fixture()
    f.pointer('pointerdown', 700)
    f.pointer('pointermove', 100)
    await f.flush()
    f.pointer('pointercancel', 100, 0, { pointerId: 2 })
    f.pointer('lostpointercapture', 100, 0, { pointerId: 2 })
    assert.equal(f.controller.active, true)
    assert.equal(f.turns[0].cancelled, false)
    f.pointer('pointerup', 100)
    await f.flush()
    // Normal implicit capture loss follows pointerup and must not stop settle.
    f.pointer('lostpointercapture', 100)
    await f.frame()
    assert.equal(f.turns[0].commits.length, 1)
    f.controller.destroy()
})

test('an unrelated right-click cannot cancel an owned touch drag', async () => {
    const f = fixture()
    f.pointer('pointerdown', 700)
    f.pointer('pointermove', 100)
    await f.flush()
    f.pointer('pointerdown', 200, 0, {
        pointerId: 2, pointerType: 'mouse', isPrimary: true, button: 2,
    })
    assert.equal(f.controller.active, true)
    assert.equal(f.turns[0].cancelled, false)
    f.pointer('pointerup', 100)
    await f.flush()
    await f.frame()
    assert.equal(f.turns[0].commits.length, 1)
    f.controller.destroy()
})

test('a second touch cancels only the owned drag and a fresh touch can turn', async () => {
    const f = fixture()
    f.touch('touchstart', [[4, 700, 0]])
    f.pointer('pointerdown', 700)
    f.pointer('pointermove', 100)
    await f.flush()
    assert.equal(f.controller.active, true)
    f.touch('touchstart', [[4, 100, 0], [5, 120, 10]])
    assert.equal(f.controller.active, false)
    assert.equal(f.turns[0].cancelled, true)
    assert.equal(f.turns[0].commits.length, 0)

    f.touch('touchstart', [[6, 700, 0]])
    f.pointer('pointerdown', 700)
    f.pointer('pointermove', 100)
    await f.flush()
    assert.equal(f.controller.active, true)
    f.pointer('pointerup', 100)
    await f.flush()
    await f.frame()
    assert.equal(f.turns[1].commits.length, 1)
    f.controller.destroy()
})

test('forward and backward sheet poses mirror for RTL at quarter, half and three-quarter displacement', () => {
    for (const progress of [0, .25, .5, .75, 1]) {
        for (const direction of [-1, 1]) {
            const ltr = slideGeometry(progress, direction, 'ltr', 800, 0.125)
            const rtl = slideGeometry(progress, direction, 'rtl', 800, 0.125)
            assert.equal(rtl.currentX, -ltr.currentX)
            assert.equal(rtl.neighborX, -ltr.neighborX)
            assert.ok(Math.abs(ltr.currentShade - (direction < 0 ? 0.35 * progress : 0)) < 1e-12)
            assert.ok(Math.abs(ltr.neighborShade - (direction > 0 ? 0.35 * (1 - progress) : 0)) < 1e-12)
            assert.ok(Math.abs(ltr.currentLift - 0.125 * progress) < 1e-12)
            assert.equal(ltr.neighborLift, 0)
        }
    }
    assert.ok(Math.abs(slideGeometry(.5, 1, 'ltr', 800).neighborX - 140) < 1e-9)
    assert.ok(Math.abs(slideGeometry(.5, -1, 'ltr', 800).currentX - 140) < 1e-9)
    assert.equal(slideGeometry(NaN, 1, 'ltr', 800).progress, 0)
    assert.equal(slideGeometry(2, 1, 'ltr', 800).progress, 1)

    // Paper luminance lift adapts across Pure Black, Charcoal, Sepia, and White themes.
    assert.equal(parseCSSColorLuma('#000000'), 0)
    assert.equal(paperLiftStrength(parseCSSColorLuma('#000000')), 0.125)
    assert.equal(isNearBlackPaperLuma(parseCSSColorLuma('#000000')), true)
    const charcoalLuma = parseCSSColorLuma('#1c1c1e')
    assert.ok(charcoalLuma > 0.08 && charcoalLuma < 0.22)
    const charcoalLift = paperLiftStrength(charcoalLuma)
    assert.ok(charcoalLift > 0.05 && charcoalLift < 0.125)
    assert.equal(isNearBlackPaperLuma(charcoalLuma), false)
    assert.equal(paperLiftStrength(parseCSSColorLuma('#f8f1e3')), 0)
    assert.equal(paperLiftStrength(parseCSSColorLuma('#ffffff')), 0)
    assert.equal(parseCSSColorLuma('transparent'), null)
    assert.equal(parseCSSColorLuma('rgba(0, 0, 0, 0)'), null)
})

test('sheet direction follows book spine direction for both vertical writing modes', () => {
    for (const writingMode of ['vertical-rl', 'vertical-lr']) {
        assert.equal(pageTurnDirectionForSpine('ltr'), 'ltr', `${writingMode} in an LTR spine`)
        assert.equal(pageTurnDirectionForSpine('rtl'), 'rtl', `${writingMode} in an RTL spine`)
    }
})

test('wheel distance preserves Instant signs and normalizes delta units', () => {
    assert.equal(wheelPageDistance(3, 0, 1, 800), -48)
    assert.equal(wheelPageDistance(-1, 0, 2, 800), 800)
    assert.equal(wheelPageDistance(0, 10, 0, 800), 10)
})

test('a lookup opening between lift-off and the animation frame prevents a gesture commit', async () => {
    const f = fixture()
    try {
        f.pointer('pointerdown', 720)
        f.pointer('pointermove', 100)
        await f.flush()
        f.pointer('pointerup', 100)
        f.env.document.body = { dataset: { mnbEbookLookupPresented: 'true' } }
        await f.frame()
        assert.equal(f.turns[0].commits.length, 0)
        assert.equal(f.turns[0].cancelled, true)
        assert.equal(f.controller.active, false)
    } finally {
        f.controller.destroy()
    }
})

test('lookup cancels a claimed slide on movement or release without blocking explicit turns', async () => {
    for (const moveAgain of [true, false]) {
        const f = fixture({ reduced: true })
        const dataset = {}
        f.env.document.body = { dataset }
        try {
            f.pointer('pointerdown', 720)
            f.pointer('pointermove', 100)
            await f.flush()
            dataset.mnbLookupPopoverPresented = 'true'
            if (moveAgain) {
                f.pointer('pointermove', 90)
                delete dataset.mnbLookupPopoverPresented
            }
            f.pointer('pointerup', 90)
            await f.flush()
            await f.frame()
            assert.equal(f.turns[0].commits.length, 0)
            assert.equal(f.turns[0].cancelled, true)
            assert.equal(f.captures.size, 0)
            dataset.mnbLookupPopoverPresented = 'true'
            const turn = f.controller.turn(1, { allowBookEndcap: false })
            await f.flush()
            await f.frame()
            await turn
            assert.equal(f.turns[1].commits.length, 1)
        } finally {
            f.controller.destroy()
        }
    }
})

test('a wheel event during lookup discards the pending turn even if lookup closes immediately', async () => {
    const f = fixture()
    const dataset = {}
    f.env.document.body = { dataset }
    const timers = new Map()
    f.env.setTimeout = fn => { timers.set(1, fn); return 1 }
    f.env.clearTimeout = id => timers.delete(id)
    try {
        f.wheel(0, 500)
        await f.flush()
        dataset.mnbEbookLookupPresented = 'true'
        assert.equal(f.wheel(0, 1).defaultPrevented, false)
        delete dataset.mnbEbookLookupPresented
        for (const fn of timers.values()) fn()
        await f.frame()
        assert.equal(f.turns[0].commits.length, 0)
        assert.equal(f.turns[0].cancelled, true)
    } finally {
        f.controller.destroy()
    }
})

test('a lookup opened after contact blocks a new drag and a pending wheel commit', async () => {
    const f = fixture()
    const dataset = {}
    f.env.document.body = { dataset }
    let settleWheel
    f.env.setTimeout = fn => { settleWheel = fn; return 1 }
    try {
        f.pointer('pointerdown', 720)
        dataset.mnbEbookLookupPresented = 'true'
        f.pointer('pointermove', 100)
        f.pointer('pointerup', 100)
        assert.equal(f.turns.length, 0)
        delete dataset.mnbEbookLookupPresented
        f.wheel(0, 500)
        await f.flush()
        dataset.mnbEbookLookupPresented = 'true'
        settleWheel()
        await f.frame()
        assert.equal(f.turns[0].commits.length, 0)
        assert.equal(f.turns[0].cancelled, true)
    } finally {
        f.controller.destroy()
    }
})

test('wheel input leaves the page alone while lookup is presented', () => {
    const f = fixture()
    f.env.document.body = { dataset: { mnbEbookLookupPresented: 'true' } }
    try {
        assert.equal(f.wheel(0, 450).defaultPrevented, false)
        assert.equal(f.turns.length, 0)
        delete f.env.document.body.dataset.mnbEbookLookupPresented
        assert.equal(f.wheel(0, 450).defaultPrevented, true)
        assert.equal(f.turns.length, 1)
    } finally {
        f.controller.destroy()
    }
})

test('horizontal wheel direction matches Instant for either book direction', () => {
    for (const reading of ['ltr', 'rtl']) {
        for (const [delta, direction] of [[400, -1], [-400, 1]]) {
            const f = fixture()
            f.renderer.pageTurnDirection = reading
            assert.equal(f.wheel(delta, 0).defaultPrevented, true)
            assert.equal(f.turns[0].direction, direction)
            f.controller.destroy()
        }
    }
})

test('held drag paints without committing, short drag returns to origin', async () => {
    const f = fixture()
    f.pointer('pointerdown', 500)
    f.pointer('pointermove', 300)
    await f.flush()
    assert.deepEqual(f.turns[0].updates, [.25])
    assert.equal(f.turns[0].commits.length, 0)
    f.pointer('pointerup', 300)
    await f.flush()
    await f.frame()
    assert.equal(f.turns[0].commits.length, 0)
    assert.equal(f.turns[0].updates.at(-1), 0)
    assert.equal(f.controller.active, false)
    f.controller.destroy()
})

test('drag commits exactly once after settling and suppresses its following click', async () => {
    const f = fixture()
    f.pointer('pointerdown', 700)
    f.pointer('pointermove', 100)
    await f.flush()
    f.pointer('pointerup', 100)
    await f.flush()
    assert.equal(f.turns[0].commits.length, 0)
    await f.frame()
    assert.equal(f.turns[0].commits.length, 1)
    assert.equal(f.click({ detail: 0 }).defaultPrevented, false, 'Keyboard and assistive activation')
    assert.equal(f.click({ pointerId: 2 }).defaultPrevented, false, 'Other pointer')
    assert.equal(f.click({ pointerId: 1 }).defaultPrevented, true, 'Drag compatibility click')
    assert.equal(f.click({ pointerId: 1 }).defaultPrevented, false, 'Consumed only once')
    f.controller.destroy()
})

test('WebKit-style mouse clicks match only the drag release point and surface', async () => {
    const f = fixture()
    f.pointer('pointerdown', 700)
    f.pointer('pointermove', 100)
    await f.flush()
    f.pointer('pointerup', 100)
    assert.equal(f.click({ clientX: 200 }).defaultPrevented, false)
    assert.equal(f.click({}, f.doc).defaultPrevented, false)
    assert.equal(f.click().defaultPrevented, true)
    f.controller.destroy()
})

test('a newer separate press preserves a legacy mouse click at the same point', () => {
    const f = fixture()
    f.pointer('pointerdown', 700)
    f.pointer('pointermove', 100)
    f.pointer('pointerup', 100)
    f.pointer('pointerdown', 100, 0, { pointerId: 2 })
    f.pointer('pointerup', 100, 0, { pointerId: 2 })
    assert.equal(f.click().defaultPrevented, false)
    f.controller.destroy()
})

test('a cancelled drag still consumes the compatibility click from its release', async () => {
    for (const cancel of ['lostpointercapture', 'pointercancel', 'destroy']) {
        const f = fixture()
        f.pointer('pointerdown', 700)
        f.pointer('pointermove', 100)
        await f.flush()
        if (cancel === 'lostpointercapture') {
            f.renderer.releasePointerCapture(1)
            f.pointer(cancel, 100)
        } else if (cancel === 'destroy') {
            f.controller.destroy()
        } else {
            f.pointer(cancel, 100)
        }
        if (cancel !== 'pointercancel') f.pointer('pointerup', 100)
        assert.equal(f.controller.active, false)
        assert.equal(f.click({ detail: 0 }).defaultPrevented, false)
        assert.equal(f.click({ pointerId: 2 }).defaultPrevented, false)
        assert.equal(f.click({ pointerId: 1 }).defaultPrevented, true)
        if (cancel !== 'destroy') f.controller.destroy()
    }
})

test('catching a settling slide preserves its pose and can reverse into a cancelled turn', async () => {
    const f = fixture()
    f.pointer('pointerdown', 700)
    f.pointer('pointermove', 100)
    await f.flush()
    f.pointer('pointerup', 100)
    await f.flush()
    await f.frame(60)
    const held = f.controller.progress
    assert.ok(held > .75 && held < 1)
    f.pointer('pointerdown', 100)
    assert.equal(f.controller.progress, held)
    f.pointer('pointermove', 100 + held * 800 - 100)
    await f.flush()
    assert.ok(Math.abs(f.controller.progress - .125) < .001)
    f.pointer('pointerup', 100 + held * 800 - 100)
    await f.flush()
    await f.frame()
    assert.equal(f.turns[0].commits.length, 0)
    f.controller.destroy()
})

test('reversing across the origin retires the old preparation', async () => {
    const f = fixture()
    f.controller.move(.6)
    await f.flush()
    f.controller.move(-.3)
    await f.flush()
    assert.equal(f.turns[0].cancelled, true)
    assert.equal(f.turns[1].direction, -1)
    assert.deepEqual(f.turns[1].updates, [.3])
    f.controller.destroy()
})

test('late preparations cannot paint or commit after cancellation/destruction', async () => {
    const f = fixture({ deferred: true })
    f.controller.move(.8)
    const finished = f.controller.finish(true)
    f.controller.destroy()
    f.release()
    await f.flush()
    assert.equal(await finished, false)
    assert.equal(f.turns[0].cancelled, true)
    assert.deepEqual(f.turns[0].updates, [])
    assert.equal(f.turns[0].commits.length, 0)
    f.pointer('pointerdown', 700)
    f.pointer('pointermove', 0)
    assert.equal(f.turns.length, 1)
})

test('reduced motion commits without intermediate animation and returns the renderer result', async () => {
    const f = fixture({ reduced: true })
    const result = f.controller.turn(-1, { allowBookEndcap: false })
    await f.flush()
    await f.frame(1)
    assert.equal(await result, true)
    assert.deepEqual(f.turns[0].commits, [{ allowBookEndcap: false }])
    assert.equal(f.turns[0].updates.at(-1), 1)
    f.controller.destroy()
})

test('an explicit turn can navigate with selected text without clearing it during preparation', async () => {
    const f = fixture()
    f.doc.getSelection = () => ({ toString: () => 'selected text' })
    const result = f.controller.turn(1, { allowBookEndcap: false })
    await f.flush()
    assert.equal(f.turns.length, 1)
    assert.equal(f.doc.getSelection().toString(), 'selected text')
    assert.equal(f.turns[0].commits.length, 0)
    await f.frame()
    assert.equal(await result, true)
    assert.deepEqual(f.turns[0].commits, [{ allowBookEndcap: false }])
    f.controller.destroy()
})

test('multitouch does not cancel explicit turn preparation or lose its receipt', async () => {
    const f = fixture({ deferred: true })
    const options = { allowBookEndcap: false }
    const result = f.controller.turn(1, options)
    await f.flush()
    assert.equal(f.turns.length, 1)
    f.touch('touchstart', [[4, 100, 0], [5, 120, 10]])
    assert.equal(f.controller.explicitTurn, true)
    assert.equal(f.turns[0].cancelled, false)
    f.release()
    await f.flush()
    await f.frame()
    assert.equal(await result, true)
    assert.deepEqual(f.turns[0].commits, [options])
    f.controller.destroy()
})

test('a touch during an explicit turn reports native eligibility and leaves the turn receipt intact', async () => {
    const f = fixture({ deferred: true })
    const targets = []
    f.renderer.hasNativeSlideBridge = true
    f.renderer.reportNativeSlideTouchTarget = target => targets.push(target)
    f.doc.defaultView = { performance: { timeOrigin: 2_000 } }
    const options = { allowBookEndcap: false }
    const turn = f.controller.turn(1, options)
    await f.flush()

    const press = (type, pointerId, timeStamp, extra = {}) => f.pointer(type, 600, 200, {
        pointerId, timeStamp, isTrusted: true, ...extra,
    }, f.doc)

    press('pointerdown', 1, 10, { isTrusted: false })
    assert.deepEqual(targets, [])
    press('pointerdown', 2, 20)
    assert.deepEqual(targets, [{ startEpochMs: 2_020, x: 600, y: 200, allowLeft: true, allowRight: true }])
    assert.equal(f.controller.pointer, undefined)
    assert.equal(f.pointer('pointermove', 480, 200, { pointerId: 2 }, f.doc).defaultPrevented, false)
    press('pointercancel', 3, 30)
    assert.equal(targets.length, 1)
    f.controller.clearDeferredSwipe({ suppressActivePointer: true, maxTouchStartEpochMs: 2_010 })
    press('pointercancel', 2, 40)
    assert.deepEqual(targets.at(-1), { ...targets[0], allowLeft: false, allowRight: false })

    press('pointerdown', 4, 50)
    press('pointerup', 4, 60)
    assert.equal(targets.length, 3, 'UIKit can match a normally released flick after the DOM reply arrives')
    press('pointerdown', 5, 70)
    f.touch('touchstart', [[5, 600, 200], [6, 605, 205]])
    assert.deepEqual(targets.at(-1), { startEpochMs: 2_070, x: 600, y: 200, allowLeft: false, allowRight: false })
    press('pointerdown', 7, 80)
    f.commitDocument(f.makeDocument())
    assert.deepEqual(targets.at(-1), { startEpochMs: 2_080, x: 600, y: 200, allowLeft: false, allowRight: false })
    assert.equal(f.turns[0].cancelled, false)
    f.release()
    await f.flush()
    await f.frame()
    assert.equal(await turn, true)
    assert.deepEqual(f.turns[0].commits, [options])
    f.controller.destroy()
})

test('the mounted document reserves a horizontal touchmove in either event order', async () => {
    for (const touchFirst of [false, true]) {
        const f = fixture()
        const pointer = (type, x) => f.pointer(type, x, 0, {}, f.doc)
        const terminal = []
        f.env.__manabiTimelineTraceAll = true
        f.env.__manabiTimelineMark = (event, payload) => terminal.push({ event, ...payload })
        if (!touchFirst) pointer('pointerdown', 100)
        assert.equal(f.touch('touchstart', [[4, 100, 0]]).defaultPrevented, false)
        if (touchFirst) pointer('pointerdown', 100)
        assert.equal(f.touch('touchmove', [[4, 102, 0]]).defaultPrevented, false)
        if (!touchFirst) pointer('pointermove', 580)
        assert.equal(f.touch('touchmove', [[4, 580, 0]]).defaultPrevented, true)
        if (touchFirst) pointer('pointermove', 580)
        assert.equal(f.touch('touchend', []).defaultPrevented, false)
        pointer('pointerup', 600)
        await f.flush()
        await f.frame()
        assert.equal(f.turns.length, 1)
        assert.equal(f.turns[0].commits.length, 1)
        assert.deepEqual(terminal, [{
            event: 'slideDrag.end', terminal: 'pointerup', progress: 0.625, commitRequested: true,
        }])
        f.controller.destroy()
    }
})

test('touchmove keeps vertical, selected, control and scrolling gestures native', () => {
    const f = fixture()
    const pointer = (type, x) => f.pointer(type, x, 0, {}, f.doc)
    f.touch('touchstart', [[4, 400, 0]])
    pointer('pointerdown', 400)
    assert.equal(f.touch('touchmove', [[4, 410, 100]]).defaultPrevented, false)
    assert.equal(f.touch('touchmove', [[4, 500, 100]]).defaultPrevented, false)
    f.touch('touchend', [])
    pointer('pointerup', 500)

    const horizontalMoveIsReserved = () => {
        f.touch('touchstart', [[4, 400, 0]])
        pointer('pointerdown', 400)
        const reserved = f.touch('touchmove', [[4, 500, 0]]).defaultPrevented
        f.touch('touchend', [])
        pointer('pointerup', 500)
        return reserved
    }
    f.doc.getSelection = () => ({ toString: () => 'selected text' })
    assert.equal(horizontalMoveIsReserved(), false)
    f.doc.getSelection = () => ({ toString: () => '' })
    f.doc.closest = () => ({})
    assert.equal(horizontalMoveIsReserved(), false)
    delete f.doc.closest
    f.renderer.scrolled = true
    assert.equal(horizontalMoveIsReserved(), false)
    f.renderer.scrolled = false

    f.touch('touchstart', [[4, 400, 0]])
    pointer('pointerdown', 400)
    assert.equal(f.touch('touchmove', [[4, 500, 0]]).defaultPrevented, true)
    assert.equal(f.touch('touchstart', [[4, 500, 0], [5, 510, 10]]).defaultPrevented, false)
    assert.equal(f.touch('touchmove', [[4, 500, 0], [5, 530, 30]]).defaultPrevented, false)
    assert.equal(f.touch('touchmove', [[4, 600, 0]]).defaultPrevented, false)
    assert.equal(f.turns.length, 0)
    f.controller.destroy()
})

test('vertical gestures, selections, controls and pinch do not claim a page drag', async () => {
    const f = fixture()
    f.pointer('pointerdown', 400)
    assert.equal(f.pointer('pointermove', 410, 100).defaultPrevented, false)
    f.pointer('pointerup', 410)
    f.doc.getSelection = () => ({ toString: () => 'selected text' })
    f.pointer('pointerdown', 700)
    f.pointer('pointermove', 0)
    assert.equal(f.turns.length, 0)
    f.doc.getSelection = () => ({ toString: () => '' })
    f.env.visualViewport = { scale: 2 }
    f.pointer('pointerdown', 700)
    f.pointer('pointermove', 0)
    assert.equal(f.turns.length, 0)
    f.controller.destroy()
})


test('cancelling a finish waiting on a stalled preparation releases its caller immediately', async () => {
    const f = fixture({ deferred: true })
    f.controller.move(.8)
    const finished = f.controller.finish(true)
    f.controller.cancel()
    assert.equal(await finished, false)
    f.release()
    await f.flush()
    assert.equal(f.turns[0].commits.length, 0)
    f.controller.destroy()
})


test('a superseded wait cannot strand a newer finish during slow chapter preparation', async () => {
    const f = fixture({ deferred: true })
    f.controller.move(.8)
    const older = f.controller.finish(true)
    f.controller.interrupt()
    const newer = f.controller.finish(false)
    await f.flush()
    f.controller.cancel()
    assert.equal(await older, false)
    assert.equal(await newer, false)
    f.release()
    await f.flush()
    assert.equal(f.turns[0].commits.length, 0)
    f.controller.destroy()
})

test('release samples the final position even without a final pointermove', async () => {
    for (const [moveX, releaseX, commits] of [[400, 200, 1], [100, 500, 0]]) {
        const f = fixture()
        f.pointer('pointerdown', 700)
        f.pointer('pointermove', moveX)
        await f.flush()
        f.pointer('pointerup', releaseX)
        await f.flush()
        await f.frame()
        assert.equal(f.turns[0].commits.length, commits)
        f.controller.destroy()
    }
})

test('a fresh tap after a drag is not swallowed as its compatibility click', async () => {
    const f = fixture()
    f.pointer('pointerdown', 700)
    f.pointer('pointermove', 100)
    await f.flush()
    f.pointer('pointerup', 100)
    await f.flush()
    await f.frame()
    f.pointer('pointerdown', 100)
    f.pointer('pointerup', 100)
    assert.equal(f.click({ pointerId: 1 }).defaultPrevented, false)
    f.controller.destroy()
})

test('releasing an unclaimed margin press elsewhere cannot strand explicit navigation', async () => {
    const f = fixture()
    try {
        f.pointer('pointerdown', 700)
        const release = new Event('pointerup')
        Object.assign(release, { pointerId: 1 })
        f.env.document.dispatchEvent(release)
        const finished = f.controller.turn(1)
        await f.flush()
        assert.equal(f.turns.length, 1)
        await f.frame()
        assert.equal(await finished, true)
    } finally { f.controller.destroy() }
})

test('an outside release for another pointer cannot discard the current press', async () => {
    const f = fixture()
    try {
        f.pointer('pointerdown', 700)
        const release = new Event('pointerup')
        Object.assign(release, { pointerId: 2 })
        f.env.document.dispatchEvent(release)
        assert.equal(f.controller.pointer.id, 1)
        f.pointer('pointermove', 100)
        await f.flush()
        f.pointer('pointerup', 100)
        await f.flush()
        await f.frame()
        assert.equal(f.turns[0].commits.length, 1)
    } finally { f.controller.destroy() }
})

test('zero or nonfinite wheel input does not start a preview', () => {
    const f = fixture()
    assert.equal(f.wheel(0, 0).defaultPrevented, false)
    assert.equal(f.wheel(NaN, NaN).defaultPrevented, false)
    assert.equal(f.turns.length, 0)
    f.controller.destroy()
})

test('settling paint failures settle the caller, report the error and release the turn', async () => {
    const f = fixture()
    const errors = []
    f.renderer.addEventListener('pageturnerror', e => errors.push(e.detail))
    f.controller.move(.7)
    await f.flush()
    const failure = new Error('Paint failed')
    f.turns[0].update = () => { throw failure }
    const finished = f.controller.finish(true)
    await f.flush()
    await f.frame()
    assert.equal(await finished, false)
    assert.deepEqual(errors, [failure])
    assert.equal(f.turns[0].commits.length, 0)
    assert.equal(f.controller.active, false)
    f.controller.destroy()
})

test('an invalidated preview cannot commit when its next paint is refused', async () => {
    const f = fixture()
    f.controller.move(.7)
    await f.flush()
    f.turns[0].update = () => false
    const finished = f.controller.finish(true)
    await f.flush()
    await f.frame()
    assert.equal(await finished, false)
    assert.equal(f.turns[0].commits.length, 0)
    assert.equal(f.controller.active, false)
    f.controller.destroy()
})

test('cancelling visual motion during an admitted commit preserves its actual movement receipt', async () => {
    const f = fixture()
    f.controller.move(.7)
    await f.flush()
    let complete
    f.turns[0].commit = () => new Promise(resolve => { complete = resolve })
    const finished = f.controller.finish(true)
    let settled = false
    finished.then(() => { settled = true })
    await f.flush()
    const frame = f.frame()
    await f.flush()
    assert.equal(f.controller.committing, true)
    f.controller.cancel()
    await f.flush()
    assert.equal(settled, false)
    complete(true)
    await frame
    assert.equal(await finished, true)
    f.controller.destroy()
})

test('a commit error reaches the explicit caller even if it cancels visual motion', async () => {
    const f = fixture()
    const failure = new Error('Commit failed after possible movement')
    f.controller.move(.7)
    await f.flush()
    let fail
    f.turns[0].commit = () => new Promise((_, reject) => { fail = reject })
    const finished = f.controller.finish(true)
    const rejected = assert.rejects(finished, failure)
    await f.flush()
    const frame = f.frame()
    await f.flush()
    f.controller.cancel()
    fail(failure)
    await frame
    await rejected
    f.controller.destroy()
})


test('an instant renderer fallback commits without a settling delay', async () => {
    const f = fixture()
    const prepare = f.renderer.preparePageTurn
    f.renderer.preparePageTurn = async direction => {
        const turn = await prepare(direction)
        turn.instant = true
        return turn
    }
    const result = f.controller.turn(1)
    await f.flush()
    await f.frame(0)
    assert.equal(await result, true)
    assert.equal(f.turns[0].commits.length, 1)
    f.controller.destroy()
})

test('a fresh tap can navigate while a short drag is settling', async () => {
    const f = fixture()
    f.pointer('pointerdown', 700)
    f.pointer('pointermove', 500)
    await f.flush()
    f.pointer('pointerup', 500)
    await f.flush()
    f.pointer('pointerdown', 300)
    f.pointer('pointerup', 300)
    let result
    const options = { allowBookEndcap: false }
    f.renderer.addEventListener('click', () => { result = f.controller.turn(-1, options) })
    const click = new Event('click', { cancelable: true })
    f.renderer.dispatchEvent(click)
    assert.equal(click.defaultPrevented, false)
    assert.ok(result)
    await f.flush()
    await f.frame()
    assert.equal(await result, true)
    assert.equal(f.turns[0].commits.length, 0)
    assert.equal(f.turns[1].direction, -1)
    assert.deepEqual(f.turns[1].commits, [options])
    f.controller.destroy()
})

test('document replacement clears an outgoing document press without interrupting its committing receipt', async () => {
    const f = fixture()
    const outgoingDoc = f.doc
    f.pointer('pointerdown', 700)
    f.pointer('pointermove', 100)
    await f.flush()
    f.pointer('pointerup', 100)
    await f.flush()

    // A subthreshold press can begin on the outgoing document during settle.
    f.pointer('pointerdown', 500, 0, { pointerId: 2 }, outgoingDoc)
    const incomingDoc = f.makeDocument()
    const commit = f.turns[0].commit.bind(f.turns[0])
    f.turns[0].commit = options => {
        const receipt = commit(options)
        f.commitDocument(incomingDoc)
        return receipt
    }
    await f.frame()
    assert.deepEqual(f.turns[0].commits, [{}])

    // The old document no longer owns listeners, so this release is lost.
    const lostRelease = new Event('pointerup', { cancelable: true })
    Object.assign(lostRelease, { pointerId: 2 })
    outgoingDoc.dispatchEvent(lostRelease)
    assert.equal(f.controller.pointer, undefined)

    f.pointer('pointerdown', 700, 0, { pointerId: 3 }, incomingDoc)
    f.pointer('pointermove', 100, 0, { pointerId: 3 }, incomingDoc)
    await f.flush()
    assert.equal(f.controller.pointer?.id, 3)
    assert.equal(f.controller.pointer?.claimed, true)
    f.pointer('pointerup', 100, 0, { pointerId: 3 }, incomingDoc)
    await f.flush()
    await f.frame()
    assert.equal(f.turns[1].commits.length, 1)
    f.controller.destroy()
})

test('document rebinding preserves host-owned and same-document presses', () => {
    const f = fixture()
    f.touch('touchstart', [[7, 400, 0]])
    f.pointer('pointerdown', 400, 0, { pointerId: 2 }, f.doc)
    f.commitDocument(f.doc)
    assert.equal(f.controller.pointer?.id, 2)
    const fallbackMove = f.touch('touchmove', [[7, 390, 0]])
    assert.equal(fallbackMove.defaultPrevented, true)
    f.pointer('pointerup', 400, 0, { pointerId: 2 }, f.doc)
    assert.equal(f.controller.pointer, undefined)

    f.pointer('pointerdown', 400, 0, { pointerId: 3 }, f.renderer)
    f.commitDocument(f.makeDocument())
    assert.equal(f.controller.pointer?.id, 3)
    f.pointer('pointerup', 400, 0, { pointerId: 3 }, f.renderer)
    assert.equal(f.controller.pointer, undefined)
    f.controller.destroy()
})

test('a duplicate during explicit preparation leaves the first command and its options intact', async () => {
    const f = fixture({ deferred: true })
    const options = { allowBookEndcap: false }
    const first = f.controller.turn(1, options)
    assert.deepEqual(await f.controller.turn(1, {}, () => assert.fail('unexpected renderer call')),
        { ignored: true, reason: 'pageTurnInFlight' })
    f.pointer('pointerdown', 700)
    f.pointer('pointermove', 100)
    f.pointer('pointerup', 100)
    f.release()
    await f.flush()
    await f.frame()
    assert.equal(await first, true)
    assert.equal(f.turns.length, 1)
    assert.deepEqual(f.turns[0].commits, [options])
    f.controller.destroy()
})

test('an admitted commit delegates later explicit requests to renderer arbitration', async () => {
    const f = fixture()
    const first = f.controller.turn(1)
    await f.flush()
    let complete
    f.turns[0].commit = () => new Promise(resolve => { complete = resolve })
    const frame = f.frame()
    await f.flush()
    const receipt = { ignored: true, reason: 'rendererArbitrated' }
    assert.equal(await f.controller.turn(-1, {}, () => receipt), receipt)
    assert.equal(f.turns.length, 1)
    complete(true)
    await frame
    assert.equal(await first, true)
    f.controller.destroy()
})

test('a pan inside a chapter scroller stays native through release in either event order', () => {
    for (const first of ['pointermove', 'touchmove']) {
        const f = fixture()
        const scroller = { ownerDocument: f.doc, nodeType: 1, style: { overflowX: 'auto' },
            clientWidth: 200, scrollWidth: 600, scrollLeft: 0 }
        f.doc.defaultView = { getComputedStyle: computedStyle }
        const begin = () => {
            f.pointer('pointerdown', 700, 0, { composedPath: () => [scroller, f.doc] }, f.doc)
            f.touch('touchstart', [[1, 700, 0]])
        }
        const move = (type, x) => type === 'touchmove'
            ? f.touch(type, [[1, x, 0]]) : f.pointer(type, x, 0, {}, f.doc)
        try {
            begin()
            assert.equal(move(first, 620).defaultPrevented, false, first)
            // Native scrolling reaches its edge without releasing the finger.
            scroller.scrollLeft = 400
            assert.equal(move(first === 'touchmove' ? 'pointermove' : 'touchmove', 150).defaultPrevented, false)
            f.pointer('pointerup', 150, 0, {}, f.doc)
            f.touch('touchend', [])
            assert.equal(f.turns.length, 0)

            // A new drag at the same edge can now page.
            begin()
            assert.equal(move(first, 620).defaultPrevented, true, first)
        } finally { f.controller.destroy() }
    }
})

test('a pan inside a chapter scroller is not deferred while navigation is in flight', async () => {
    const f = fixture()
    const scroller = { ownerDocument: f.doc, nodeType: 1, style: { overflowX: 'auto' },
        clientWidth: 200, scrollWidth: 600, scrollLeft: 0 }
    f.doc.defaultView = { getComputedStyle: computedStyle }
    f.renderer.navigationInFlight = true
    try {
        f.pointer('pointerdown', 700, 0, {
            composedPath: () => [scroller, f.doc], timeStamp: 0,
        }, f.doc)
        f.touch('touchstart', [[1, 700, 0]])
        assert.equal(f.touch('touchmove', [[1, 620, 0]]).defaultPrevented, false)
        assert.equal(f.pointer('pointermove', 620, 0, { timeStamp: 20 }, f.doc).defaultPrevented, false)
        f.pointer('pointerup', 620, 0, { timeStamp: 30 }, f.doc)

        f.renderer.navigationInFlight = false
        f.renderer.dispatchEvent(new Event('snapshotpeekend'))
        await f.flush()
        assert.equal(f.turns.length, 0)
    } finally {
        f.controller.destroy()
    }
})

test('nested wheel scrolling uses the authored axis and remaining travel', () => {
    const f = fixture()
    f.doc.defaultView = { getComputedStyle: computedStyle }
    const scroller = {
        ownerDocument: f.doc, nodeType: 1,
        style: { overflowY: 'auto', overflowX: 'hidden', direction: 'ltr' },
        scrollHeight: 600, clientHeight: 200, scrollTop: 100,
    }
    const child = {
        ownerDocument: f.doc, nodeType: 1,
        style: { overflowY: 'visible', overflowX: 'visible', direction: 'ltr' },
    }
    for (const delta of [50, -50]) {
        assert.equal(f.wheel(0, delta, [child, scroller]).defaultPrevented, false)
    }
    assert.equal(f.turns.length, 0)
    scroller.scrollTop = 400
    assert.equal(f.wheel(0, 50, [child, scroller]).defaultPrevented, true)
    assert.equal(f.turns.length, 1)
    f.controller.destroy()
})

test('wheel respects authored scroll containment at a nested scroller boundary', () => {
    const f = fixture()
    f.doc.defaultView = { getComputedStyle: computedStyle }
    const scroller = {
        ownerDocument: f.doc, nodeType: 1,
        style: { overflowY: 'auto', overscrollBehaviorY: 'contain', overscrollBehaviorX: 'none' },
        scrollHeight: 600, clientHeight: 200, scrollTop: 400,
    }
    assert.equal(f.wheel(0, 450, [scroller]).defaultPrevented, false)
    scroller.style.overscrollBehaviorY = 'none'
    assert.equal(f.wheel(0, 450, [scroller]).defaultPrevented, false)
    assert.equal(f.turns.length, 0)
    scroller.style.overscrollBehaviorY = 'auto'
    assert.equal(f.wheel(0, 450, [scroller]).defaultPrevented, true)
    assert.equal(f.turns.length, 1)
    f.controller.destroy()
})

test('wheel containment applies to zero-range and hidden scroll containers on the chosen axis', () => {
    for (const [overflow, hasRange, vertical, defaultPrevented] of [
        ['auto', false, true, false],
        ['scroll', false, true, false],
        ['hidden', false, true, false],
        ['hidden', true, true, false],
        ['clip', false, true, true],
        ['visible', false, true, true],
        ['auto', false, false, true],
    ]) {
        const f = fixture()
        f.doc.defaultView = { getComputedStyle: computedStyle }
        const scroller = {
            ownerDocument: f.doc, nodeType: 1,
            style: { overflowX: overflow, overflowY: overflow, overscrollBehaviorY: 'contain' },
            scrollWidth: 200, clientWidth: 200, scrollLeft: 0,
            scrollHeight: hasRange ? 600 : 200, clientHeight: 200, scrollTop: 0,
        }
        try {
            const wheel = f.wheel(vertical ? 0 : 450, vertical ? 450 : 0, [scroller])
            assert.equal(wheel.defaultPrevented, defaultPrevented, overflow)
            assert.equal(f.turns.length, Number(defaultPrevented), overflow)
        } finally { f.controller.destroy() }
    }
})

test('horizontal RTL wheel scrolling honors negative scroll offsets', () => {
    const f = fixture()
    f.doc.defaultView = { getComputedStyle: computedStyle }
    const scroller = {
        ownerDocument: f.doc, nodeType: 1,
        style: { overflowX: 'scroll', direction: 'rtl' },
        scrollWidth: 600, clientWidth: 200, scrollLeft: 0,
    }
    assert.equal(f.wheel(-50, 0, [scroller]).defaultPrevented, false)
    assert.equal(f.wheel(50, 0, [scroller]).defaultPrevented, true)
    assert.equal(f.turns.length, 1)
    f.controller.destroy()
})

test('quick short flick commits while held short drag or reverse flick cancels', async () => {
    assert.equal(shouldCommitSlideDrag({ progress: 0.2, velocity: 0.002 }), true)
    assert.equal(shouldCommitSlideDrag({ progress: 0.05, velocity: 0.002 }), false)
    assert.equal(shouldCommitSlideDrag({ progress: 0.65, velocity: -0.002 }), false)
    assert.equal(shouldCommitSlideDrag({ progress: 0.5, velocity: 0 }), true)
    assert.equal(shouldCommitSlideDrag({ progress: 0.49, velocity: 0 }), false)

    // Fast 20% flick commits
    const flick = fixture()
    flick.pointer('pointerdown', 600, 0, { timeStamp: 100 })
    flick.pointer('pointermove', 520, 0, { timeStamp: 120 })
    flick.pointer('pointermove', 440, 0, { timeStamp: 145 })
    await flick.flush()
    flick.pointer('pointerup', 440, 0, { timeStamp: 150 })
    await flick.flush()
    await flick.frame(600)
    assert.equal(flick.turns[0].commits.length, 1)
    flick.controller.destroy()

    // Held 20% drag cancels (pause > 90ms zeroes velocity)
    const held = fixture()
    held.pointer('pointerdown', 600, 0, { timeStamp: 100 })
    held.pointer('pointermove', 440, 0, { timeStamp: 145 })
    await held.flush()
    held.pointer('pointerup', 440, 0, { timeStamp: 300 })
    await held.flush()
    await held.frame(600)
    assert.equal(held.turns[0].commits.length, 0)
    assert.equal(held.turns[0].updates.at(-1), 0)
    held.controller.destroy()

    // Drag past 50% then flick back cancels
    const reverse = fixture()
    reverse.pointer('pointerdown', 700, 0, { timeStamp: 100 })
    reverse.pointer('pointermove', 150, 0, { timeStamp: 200 })
    reverse.pointer('pointermove', 260, 0, { timeStamp: 240 })
    await reverse.flush()
    reverse.pointer('pointerup', 260, 0, { timeStamp: 245 })
    await reverse.flush()
    await reverse.frame(600)
    assert.equal(reverse.turns[0].commits.length, 0)
    assert.equal(reverse.turns[0].updates.at(-1), 0)
    reverse.controller.destroy()

    // Resting thumb for 400ms before a crisp flick still commits
    const rested = fixture()
    rested.pointer('pointerdown', 600, 0, { timeStamp: 100 })
    rested.pointer('pointermove', 540, 0, { timeStamp: 500 })
    rested.pointer('pointermove', 440, 0, { timeStamp: 540 })
    await rested.flush()
    rested.pointer('pointerup', 440, 0, { timeStamp: 545 })
    await rested.flush()
    await rested.frame(600)
    assert.equal(rested.turns[0].commits.length, 1)
    rested.controller.destroy()

    // 120Hz flick with a slower final 8ms lift-off frame still commits over the window
    const highRefresh = fixture()
    highRefresh.pointer('pointerdown', 600, 0, { timeStamp: 100 })
    highRefresh.pointer('pointermove', 560, 0, { timeStamp: 108 })
    highRefresh.pointer('pointermove', 500, 0, { timeStamp: 116 })
    highRefresh.pointer('pointermove', 440, 0, { timeStamp: 124 })
    highRefresh.pointer('pointermove', 438, 0, { timeStamp: 132 })
    await highRefresh.flush()
    highRefresh.pointer('pointerup', 438, 0, { timeStamp: 136 })
    await highRefresh.flush()
    await highRefresh.frame(600)
    assert.equal(highRefresh.turns[0].commits.length, 1)
    highRefresh.controller.destroy()

    // Held drag with 1px lift-off jitter after a 150ms pause still cancels
    const jitteredHold = fixture()
    jitteredHold.pointer('pointerdown', 600, 0, { timeStamp: 100 })
    jitteredHold.pointer('pointermove', 440, 0, { timeStamp: 140 })
    await jitteredHold.flush()
    jitteredHold.pointer('pointerup', 439, 0, { timeStamp: 290 })
    await jitteredHold.flush()
    await jitteredHold.frame(600)
    assert.equal(jitteredHold.turns[0].commits.length, 0)
    jitteredHold.controller.destroy()
})

test('rubber-band edge turn paints resistance and always snaps back without committing', async () => {
    assert.ok(edgeRubberBandOffset(0.5, -1, 'rtl', 400) < 0)
    assert.ok(Math.abs(edgeRubberBandOffset(1, -1, 'rtl', 400)) < 400 * 0.15)
    assert.equal(edgeRubberBandOffset(0.5, -1, 'rtl', 400), -edgeRubberBandOffset(0.5, -1, 'ltr', 400))
    assert.ok(settleDurationMs(0.9, 1, 0) < settleDurationMs(0, 1, 0))

    const f = fixture()
    const prepare = f.renderer.preparePageTurn
    f.renderer.preparePageTurn = async direction => {
        const turn = await prepare(direction)
        turn.rubberBand = true
        return turn
    }
    f.pointer('pointerdown', 100, 0, { timeStamp: 100 })
    f.pointer('pointermove', 700, 0, { timeStamp: 160 })
    await f.flush()
    f.pointer('pointerup', 700, 0, { timeStamp: 165 })
    await f.flush()
    await f.frame(600)
    assert.equal(f.turns[0].commits.length, 0)
    assert.equal(f.turns[0].updates.at(-1), 0)
    f.controller.destroy()
})

test('drags starting on side-nav buttons claim slide turns while taps and other buttons stay untouched', async () => {
    const f = fixture()
    const sideNav = Object.assign(new EventTarget(), {
        closest: selector => selector.includes('.side-nav') || selector.includes('button') ? sideNav : null,
        setPointerCapture: id => f.captures.add(id),
        hasPointerCapture: id => f.captures.has(id),
        releasePointerCapture: id => f.captures.delete(id),
    })
    f.env.document.querySelectorAll = selector => selector === '.side-nav' ? [sideNav] : []
    f.controller.destroy()
    const controller = new LayeredPageTurnController(f.renderer, f.env)
    try {
        // Ordinary button still refuses slide drags.
        const ordinaryButton = { closest: selector => selector.includes('button') ? ordinaryButton : null }
        assert.equal(controller.inputControl(ordinaryButton), true)
        assert.equal(controller.inputControl(sideNav), false)

        // Sub-threshold tap on side-nav does not claim a slide turn.
        f.pointer('pointerdown', 12, 100, { pointerId: 10 }, sideNav)
        f.pointer('pointermove', 15, 100, { pointerId: 10 }, sideNav)
        f.pointer('pointerup', 15, 100, { pointerId: 10 }, sideNav)
        assert.equal(f.turns.length, 0)

        // Horizontal drag starting on side-nav claims and commits.
        f.pointer('pointerdown', 780, 100, { pointerId: 11, timeStamp: 100 }, sideNav)
        f.pointer('pointermove', 200, 100, { pointerId: 11, timeStamp: 160 }, sideNav)
        await f.flush()
        f.pointer('pointerup', 200, 100, { pointerId: 11, timeStamp: 165 }, sideNav)
        await f.flush()
        await f.frame(600)
        assert.equal(f.turns.length, 1)
        assert.equal(f.turns[0].commits.length, 1)
    } finally {
        controller.destroy()
    }
})

test('pending async preparation paints immediate frame-0 movement before preview resolves', async () => {
    const f = fixture({ deferred: true })
    const pendingPaints = []
    f.renderer.paintPendingPageTurn = (direction, progress) => {
        pendingPaints.push({ direction, progress })
        return true
    }
    f.pointer('pointerdown', 700, 0, { timeStamp: 100 })
    f.pointer('pointermove', 500, 0, { timeStamp: 120 })
    f.pointer('pointermove', 380, 0, { timeStamp: 140 })
    assert.equal(pendingPaints.length, 2)
    assert.deepEqual(pendingPaints[0], { direction: 1, progress: 0.25 })
    assert.deepEqual(pendingPaints[1], { direction: 1, progress: 0.4 })
    f.release()
    await f.flush()
    assert.deepEqual(f.turns[0].updates, [0.4])
    f.pointer('pointerup', 380, 0, { timeStamp: 145 })
    await f.flush()
    await f.frame(600)
    assert.equal(f.turns[0].commits.length, 1)
    f.controller.destroy()
})

test('synchronous preparation paints frame 0 immediately and caches drag layout width', async () => {
    const f = fixture()
    let rectCalls = 0
    f.renderer.getBoundingClientRect = () => {
        rectCalls += 1
        return { width: 800 }
    }
    const syncTurns = []
    f.renderer.preparePageTurnSync = direction => {
        const turn = {
            direction,
            isChapterLoading: true,
            updates: [],
            commits: [],
            cancelled: false,
            update(progress) { if (!this.cancelled) this.updates.push(progress) },
            commit(options) { this.commits.push(options); return true },
            cancel() { this.cancelled = true },
        }
        syncTurns.push(turn)
        return turn
    }
    f.pointer('pointerdown', 700, 0, { timeStamp: 100 })
    f.pointer('pointermove', 500, 0, { timeStamp: 120 })
    // Synchronous update arrived before any microtask flush.
    assert.equal(syncTurns.length, 1)
    assert.equal(f.turns.length, 0)
    assert.deepEqual(syncTurns[0].updates, [0.25])
    const rectCallsAfterClaim = rectCalls
    f.pointer('pointermove', 380, 0, { timeStamp: 136 })
    f.pointer('pointermove', 220, 0, { timeStamp: 152 })
    assert.equal(rectCalls, rectCallsAfterClaim, 'Cached dragWidth avoids getBoundingClientRect per pointermove')
    assert.deepEqual(syncTurns[0].updates, [0.25, 0.4, 0.6])
    f.pointer('pointerup', 220, 0, { timeStamp: 158 })
    await f.flush()
    await f.frame(600)
    assert.equal(syncTurns[0].commits.length, 1)
    f.controller.destroy()
})

test('settleProgress is monotonic, continuous across zero velocity, overshoot-free, and matches critically damped spring timing', () => {
    const fullDuration = settleDurationMs(0, 1)
    assert.ok(Math.abs(fullDuration - 594) <= 1)
    assert.ok(Math.abs(settleProgress(134 / fullDuration, 0, 1) - 0.5) < 0.015)
    assert.ok(Math.abs(settleProgress(307 / fullDuration, 0, 1) - 0.9) < 0.015)
    assert.ok(Math.abs(settleDurationMs(0.25, 1, 0.004) - 526) <= 1)
    assert.ok(Math.abs(settleDurationMs(1, 0) - 420) <= 1)

    for (const [start, end, velocity] of [
        [0.2, 1, null],
        [0.2, 1, 0],
        [0.2, 1, 0.004],
        [0.2, 1, 0.025],
        [0.6, 1, -0.001],
        [0.4, 0, -0.003],
        [0.4, 0, 0],
        [0.4, 0, null],
    ]) {
        const dur = settleDurationMs(start, end, velocity ?? 0)
        assert.equal(settleProgress(0, start, end, velocity, dur), start)
        assert.equal(settleProgress(1, start, end, velocity, dur), end)
        let prev = start
        const increasing = end >= start
        for (let step = 1; step <= 20; step += 1) {
            const val = settleProgress(step / 20, start, end, velocity, dur)
            if (increasing) {
                assert.ok(val >= prev - 1e-12 && val <= end + 1e-12)
            } else {
                assert.ok(val <= prev + 1e-12 && val >= end - 1e-12)
            }
            prev = val
        }
    }
    // Pointer releases are continuous through velocity = 0 without a jump.
    const neg = settleProgress(0.25, 0.3, 1, -0.0001, 480)
    const zero = settleProgress(0.25, 0.3, 1, 0, 480)
    const pos = settleProgress(0.25, 0.3, 1, 0.0001, 480)
    assert.ok(Math.abs(zero - neg) < 0.01, `Discontinuity below 0: neg=${neg} zero=${zero}`)
    assert.ok(Math.abs(pos - zero) < 0.01, `Discontinuity above 0: zero=${zero} pos=${pos}`)
})

test('preemptSettle finishes an in-flight settling animation on the next frame for snappy rapid flips', async () => {
    const f = fixture()
    const first = f.controller.turn(1)
    await f.flush()
    await f.frame(100)
    assert.equal(f.turns[0].commits.length, 0)
    assert.equal(f.controller.preemptSettle(), true)
    await f.frame(16)
    assert.equal(await first, true)
    assert.equal(f.turns[0].commits.length, 1)
    assert.equal(f.turns[0].updates.at(-1), 1)
    f.controller.destroy()
})

test('trackpad wheel ignores inertia during a native committed settle but resets a native cancelled settle', async () => {
    const f = fixture()
    const nativeTurns = []
    f.renderer.cancelPageTurn = () => { nativeTurns.at(-1)?.cancel() }
    f.renderer.preparePageTurnSync = direction => {
        let resolveFinish
        const turn = {
            direction,
            nativeManaged: true,
            updates: [],
            finishes: [],
            cancelled: false,
            update(progress) { this.updates.push(progress); return true },
            awaitNativeFinish(args) {
                this.finishes.push(args)
                return new Promise(resolve => { resolveFinish = resolve })
            },
            resolveNative: value => resolveFinish?.(value),
            cancel() { this.cancelled = true; resolveFinish?.(false) },
        }
        nativeTurns.push(turn)
        return turn
    }

    // 1. Committed native settle ignores trailing trackpad inertia wheel events.
    f.wheel(-500, 0) // delta = +500 / 800 = 0.625 (>= 0.5 -> commit)
    const finishPromise = f.controller.finish(true, {}, 0)
    await f.flush()
    assert.equal(nativeTurns.length, 1)
    const updatesBeforeInertia = nativeTurns[0].updates.length
    f.wheel(-80, 0)
    assert.equal(nativeTurns.length, 1)
    assert.equal(nativeTurns[0].cancelled, false)
    assert.equal(nativeTurns[0].updates.length, updatesBeforeInertia)
    nativeTurns[0].resolveNative(true)
    await finishPromise
    await f.flush()

    // 2. Cancelled native settle (settling back to 0) resets cleanly when a new wheel swipe starts.
    f.wheel(-200, 0) // progress = 0.25 (< 0.5 -> cancel)
    const cancelPromise = f.controller.finish(false, {}, 0)
    await f.flush()
    assert.equal(nativeTurns.length, 2)
    f.wheel(-120, 0)
    await f.flush()
    assert.equal(nativeTurns[1].cancelled, true)
    assert.equal(nativeTurns.length, 3)
    await cancelPromise

    // 3. Reaching full wheel travel (progress >= 1) settles immediately without waiting for inertia debounce.
    f.wheel(-800, 0)
    await f.flush()
    assert.equal(nativeTurns[2].finishes.length, 1)
    assert.equal(nativeTurns[2].finishes[0].commit, true)
    // Trailing inertia events after full-travel commit are ignored while settling.
    f.wheel(-200, 0)
    assert.equal(nativeTurns.length, 3)
    nativeTurns[2].resolveNative(true)
    await f.flush()
    f.controller.destroy()
})

test('syncPageTurnPreviewSegmentMutations mirrors tracking segment style/class without dirtying cache', () => {
    const makeEl = (tag, id = '') => {
        const attrs = new Map()
        return {
            localName: tag,
            id,
            style: { getPropertyValue: () => '', setProperty: () => {} },
            getAttribute: name => attrs.get(name) ?? null,
            setAttribute: (name, value) => attrs.set(name, String(value)),
            removeAttribute: name => attrs.delete(name),
        }
    }
    const viewerDoc = { documentElement: makeEl('html'), body: makeEl('body') }
    const srcSeg = makeEl('m-m', 'seg-1')
    srcSeg.setAttribute('style', 'background-image: linear-gradient(blue, blue);')
    srcSeg.setAttribute('class', 'mnb-fam')
    const dstSeg = makeEl('m-m', 'seg-1')
    const previewDoc = {
        documentElement: makeEl('html'),
        body: makeEl('body'),
        getElementById: id => (id === 'seg-1' ? dstSeg : null),
    }

    srcSeg.setAttribute('data-p', '1')
    assert.equal(syncPageTurnPreviewSegmentMutations([
        { type: 'attributes', target: srcSeg, attributeName: 'style' },
        { type: 'attributes', target: srcSeg, attributeName: 'class' },
        { type: 'attributes', target: srcSeg, attributeName: 'data-p' },
    ], viewerDoc, previewDoc), true)
    assert.equal(dstSeg.getAttribute('style'), 'background-image: linear-gradient(blue, blue);')
    assert.equal(dstSeg.getAttribute('class'), 'mnb-fam')
    assert.equal(dstSeg.getAttribute('data-p'), '1')

    // Removing style attribute clears mirror style too.
    srcSeg.removeAttribute('style')
    assert.equal(syncPageTurnPreviewSegmentMutations([
        { type: 'attributes', target: srcSeg, attributeName: 'style' },
    ], viewerDoc, previewDoc), true)
    assert.equal(dstSeg.getAttribute('style'), null)

    // Viewer theme attribute mutation stays clean and syncs preview body.
    viewerDoc.body.setAttribute('data-mnb-light-theme', 'beige')
    assert.equal(syncPageTurnPreviewSegmentMutations([
        { type: 'attributes', target: viewerDoc.body, attributeName: 'data-mnb-light-theme' },
    ], viewerDoc, previewDoc), true)
    assert.equal(previewDoc.body.getAttribute('data-mnb-light-theme'), 'beige')

    // Source body transient tracking flag is ignored and enabled flag is mirrored.
    const sourceDoc = { documentElement: makeEl('html'), body: makeEl('body') }
    sourceDoc.body.setAttribute('data-mnb-tracking-status-applying', 'true')
    sourceDoc.body.setAttribute('data-mnb-tracking-enabled', 'true')
    const applyingRec = { type: 'attributes', target: sourceDoc.body, attributeName: 'data-mnb-tracking-status-applying' }
    const enabledRec = { type: 'attributes', target: sourceDoc.body, attributeName: 'data-mnb-tracking-enabled' }
    assert.equal(canBufferPageTurnPreviewMutation(applyingRec, viewerDoc, sourceDoc), true)
    assert.equal(canBufferPageTurnPreviewMutation(enabledRec, viewerDoc, sourceDoc), true)
    assert.equal(syncPageTurnPreviewSegmentMutations([applyingRec, enabledRec], viewerDoc, previewDoc, sourceDoc), true)
    assert.equal(previewDoc.body.getAttribute('data-mnb-tracking-status-applying'), null)
    assert.equal(previewDoc.body.getAttribute('data-mnb-tracking-enabled'), 'true')

    // Subscription preview & theme/popover attrs mirror; presentation state signature/reason are ignored.
    sourceDoc.body.setAttribute('data-mnb-ebook-subscription-preview-page', 'true')
    sourceDoc.body.setAttribute('data-manabi-ebook-subscription-preview-page', 'false')
    sourceDoc.body.setAttribute('data-mnb-ebook-nav-paint', 'hidden')
    sourceDoc.body.setAttribute('data-mnb-ebook-paint-no-transition', 'true')
    sourceDoc.body.setAttribute('data-manabi-light-theme', 'beige')
    sourceDoc.body.setAttribute('data-mnb-lookup-popover-presented', 'true')
    sourceDoc.body.setAttribute('data-mnb-reader-presentation-state-signature', '{"sig":1}')
    sourceDoc.body.setAttribute('data-mnb-reader-presentation-state-reason', 'didDisplay')
    const extraRecs = [
        'data-mnb-ebook-subscription-preview-page',
        'data-manabi-ebook-subscription-preview-page',
        'data-mnb-ebook-nav-paint',
        'data-mnb-ebook-paint-no-transition',
        'data-manabi-light-theme',
        'data-mnb-lookup-popover-presented',
        'data-mnb-reader-presentation-state-signature',
        'data-mnb-reader-presentation-state-reason',
    ].map(attributeName => ({ type: 'attributes', target: sourceDoc.body, attributeName }))
    for (const rec of extraRecs) {
        assert.equal(canBufferPageTurnPreviewMutation(rec, viewerDoc, sourceDoc), true)
    }
    assert.equal(syncPageTurnPreviewSegmentMutations(extraRecs, viewerDoc, previewDoc, sourceDoc), true)
    assert.equal(previewDoc.body.getAttribute('data-mnb-ebook-subscription-preview-page'), 'true')
    assert.equal(previewDoc.body.getAttribute('data-manabi-ebook-subscription-preview-page'), 'false')
    assert.equal(previewDoc.body.getAttribute('data-mnb-ebook-nav-paint'), 'hidden')
    assert.equal(previewDoc.body.getAttribute('data-mnb-ebook-paint-no-transition'), 'true')
    assert.equal(previewDoc.body.getAttribute('data-manabi-light-theme'), 'beige')
    assert.equal(previewDoc.body.getAttribute('data-mnb-lookup-popover-presented'), 'true')
    assert.equal(previewDoc.body.getAttribute('data-mnb-reader-presentation-state-signature'), null)
    assert.equal(previewDoc.body.getAttribute('data-mnb-reader-presentation-state-reason'), null)

    // Non-segment / structural / unknown-id mutations return false to mark cache dirty.
    assert.equal(canBufferPageTurnPreviewMutation({ type: 'childList', target: srcSeg }, viewerDoc, sourceDoc), false)
    assert.equal(canBufferPageTurnPreviewMutation({ type: 'attributes', target: sourceDoc.body, attributeName: 'class' }, viewerDoc, sourceDoc), false)
    assert.equal(syncPageTurnPreviewSegmentMutations([
        { type: 'childList', target: srcSeg },
    ], viewerDoc, previewDoc, sourceDoc), false)
    assert.equal(syncPageTurnPreviewSegmentMutations([
        { type: 'attributes', target: sourceDoc.body, attributeName: 'class' },
    ], viewerDoc, previewDoc, sourceDoc), false)
    assert.equal(syncPageTurnPreviewSegmentMutations([
        { type: 'attributes', target: makeEl('m-m', 'missing'), attributeName: 'style' },
    ], viewerDoc, previewDoc, sourceDoc), false)
})

test('LayeredPageTurnController caches frame rect on pointerdown and avoids per-move layout reads', async () => {
    const { doc, renderer, controller, pointer, flush } = fixture()
    let frameRectReads = 0
    const frameElement = {
        getBoundingClientRect() {
            frameRectReads += 1
            return { left: 24, top: 48, width: 800, height: 1000 }
        },
    }
    doc.defaultView = { frameElement }
    doc.ownerDocument = doc

    pointer('pointerdown', 600, 200, { timeStamp: 10 }, doc)
    assert.equal(frameRectReads, 1)
    pointer('pointermove', 580, 200, { timeStamp: 20 }, doc)
    pointer('pointermove', 500, 200, { timeStamp: 30 }, doc)
    pointer('pointermove', 420, 200, { timeStamp: 40 }, doc)
    pointer('pointerup', 420, 200, { timeStamp: 50 }, doc)
    await flush()
    assert.equal(frameRectReads, 1, 'Expected frame.getBoundingClientRect() to be read only once on pointerdown')
    controller.destroy()
})

test('LayeredPageTurnController hands native-managed touch drags to awaitNativeFinish and ignores lostpointercapture', async () => {
    const { renderer, controller, pointer, flush } = fixture()
    let resolveNativeFinish = null
    const finishCalls = []
    const updateCalls = []
    let cancelCount = 0
    renderer.preparePageTurnSync = (direction, meta) => ({
        nativeManaged: true,
        direction,
        meta,
        update(progress, updateMeta) {
            updateCalls.push({ progress, isTouch: updateMeta?.isTouch })
            return true
        },
        awaitNativeFinish(args) {
            finishCalls.push(args)
            return new Promise(resolve => { resolveNativeFinish = resolve })
        },
        cancel() {
            cancelCount += 1
        },
    })

    pointer('pointerdown', 600, 200, { pointerType: 'touch', timeStamp: 0 })
    pointer('pointermove', 580, 200, { pointerType: 'touch', timeStamp: 16 })
    // Spurious WebKit lostpointercapture must not cancel a native-owned touch drag.
    pointer('lostpointercapture', 580, 200, { pointerType: 'touch', timeStamp: 20 })
    assert.equal(cancelCount, 0)
    pointer('pointermove', 400, 200, { pointerType: 'touch', timeStamp: 32 })
    assert.ok(updateCalls.length >= 1)
    assert.ok(updateCalls.every(call => call.isTouch === true))

    pointer('pointerup', 380, 200, { pointerType: 'touch', timeStamp: 48 })
    await flush()
    assert.equal(finishCalls.length, 1)
    assert.equal(finishCalls[0].fromTouch, true)
    assert.equal(cancelCount, 0)

    resolveNativeFinish(true)
    await flush()

    // pointercancel during an active native touch drag forwards force: true without leaking internal option keys.
    pointer('pointerdown', 600, 200, { pointerType: 'touch', timeStamp: 100 })
    pointer('pointermove', 560, 200, { pointerType: 'touch', timeStamp: 116 })
    pointer('pointercancel', 560, 200, { pointerType: 'touch', timeStamp: 124 })
    await flush()
    assert.equal(finishCalls.length, 2)
    assert.equal(finishCalls[1].commit, false)
    assert.equal(finishCalls[1].fromTouch, true)
    assert.equal(finishCalls[1].force, true)
    assert.deepEqual(finishCalls[1].options, {})
    resolveNativeFinish(false)
    await flush()
    controller.destroy()
})

test('LayeredPageTurnController reverses mid-drag touch nativeManaged turn across origin', async () => {
    const { renderer, controller, pointer, flush } = fixture()
    const preparedTurns = []
    renderer.cancelPageTurn = () => {
        const active = preparedTurns.at(-1)
        if (active && !active.cancelled) active.cancel()
    }
    renderer.preparePageTurnSync = (direction, meta) => {
        const turn = {
            nativeManaged: true,
            seq: preparedTurns.length + 1,
            direction,
            meta,
            updates: [],
            cancelled: false,
            resolveFinish: null,
            update(progress, updateMeta) {
                if (!this.cancelled) this.updates.push({ progress, isTouch: updateMeta?.isTouch })
                return true
            },
            awaitNativeFinish() {
                return new Promise(resolve => { this.resolveFinish = resolve })
            },
            cancel() {
                this.cancelled = true
                this.resolveFinish?.(false)
            },
        }
        preparedTurns.push(turn)
        return turn
    }

    // Width is 800; LTR: moving left is +direction (+1), moving right is -direction (-1).
    pointer('pointerdown', 400, 200, { pointerType: 'touch', timeStamp: 0 })
    // +0.05 forward
    pointer('pointermove', 360, 200, { pointerType: 'touch', timeStamp: 16 })
    assert.equal(preparedTurns.length, 1)
    assert.equal(preparedTurns[0].direction, 1)
    assert.equal(preparedTurns[0].cancelled, false)

    // Reverse across 0 to -0.4 without lifting finger
    pointer('pointermove', 720, 200, { pointerType: 'touch', timeStamp: 32 })
    assert.equal(preparedTurns[0].cancelled, true, 'First native sequence must cancel on direction reversal')
    assert.equal(preparedTurns.length, 2, 'Second native sequence must prepare in reversed direction')
    assert.equal(preparedTurns[1].direction, -1)
    assert.equal(preparedTurns[1].updates.at(-1).progress, 0.4)
    assert.equal(controller.progress, 0.4)

    pointer('pointerup', 720, 200, { pointerType: 'touch', timeStamp: 48 })
    await flush()
    preparedTurns[1].resolveFinish?.(true)
    await flush()
    controller.destroy()
})

for (const direction of [1, -1]) {
    for (const end of ['lift', 'held', 'coalesced', 'paused', 'consumed', 'commit']) {
        test(`a claimed drag reverses toward ${direction} during neighbor peek (${end})`, async () => {
            const { renderer, controller, pointer, flush } = fixture()
            const starts = [], commits = [], cancelled = []
            renderer.cancelPageTurn = () => controller.prepared?.cancel()
            renderer.preparePageTurn = async () => null
            renderer.preparePageTurnSync = (dir, meta) => {
                if (renderer.snapshotPeekActive) return null
                starts.push({ dir, meta })
                return {
                    nativeManaged: true,
                    update: () => true,
                    cancel: () => cancelled.push(dir),
                    awaitNativeFinish: async ({ commit }) => { if (commit) commits.push(dir) },
                }
            }
            pointer('pointerdown', 400, 200, { timeStamp: 0 })
            const epoch = controller.pointer.startEpochMs
            pointer('pointermove', 400 + direction * 40, 200, { timeStamp: 16 })
            renderer.snapshotPeekActive = true
            const x = 400 - direction * 240
            if (end !== 'coalesced') pointer('pointermove', x, 200, { timeStamp: 32 })
            const finishCommit = end === 'commit' ? controller.beginNativeSlideCommit() : null
            if (end !== 'held' && !finishCommit) {
                pointer('pointerup', x, 200, { timeStamp: end === 'paused' ? 300 : 48 })
            }
            await flush()
            assert.deepEqual(cancelled, [-direction])
            assert.equal(starts.length, 1)
            if (end === 'consumed') controller.clearDeferredSwipe({ maxTouchStartEpochMs: epoch })
            renderer.snapshotPeekActive = false
            renderer.dispatchEvent(new Event('snapshotpeekend'))
            if (finishCommit) {
                pointer('pointermove', x, 200, { timeStamp: 40 })
                pointer('pointerup', x, 200, { timeStamp: 48 })
                assert.equal(starts.length, 1, 'Snapshot restoration alone cannot release a claimed reversal')
                finishCommit()
            }
            if (end === 'held') pointer('pointerup', x, 200, { timeStamp: 48 })
            await flush()
            const turns = end !== 'paused' && end !== 'consumed'
            assert.deepEqual(commits, turns ? [direction] : [])
            assert.equal(starts.length, turns ? 2 : 1)
            if (turns) {
                assert.equal(starts[1].meta.touchStartEpochMs, epoch)
                assert.equal(starts[1].meta.deferredTouchFlick, end !== 'held')
            }
            controller.destroy()
        })
    }
}

test('LayeredPageTurnController allows fresh drag or turn during uncommitted nativeManaged snap-back', async () => {
    const { renderer, controller, pointer, flush } = fixture()
    const preparedTurns = []
    renderer.cancelPageTurn = () => {
        const active = preparedTurns.at(-1)
        if (active && !active.cancelled) active.cancel()
    }
    renderer.preparePageTurnSync = (direction, meta) => {
        const turn = {
            nativeManaged: true,
            direction,
            meta,
            cancelled: false,
            finishArgs: null,
            resolveFinish: null,
            update() { return true },
            awaitNativeFinish(args) {
                this.finishArgs = args
                return new Promise(resolve => { this.resolveFinish = resolve })
            },
            cancel() {
                this.cancelled = true
                this.resolveFinish?.(false)
            },
        }
        preparedTurns.push(turn)
        return turn
    }

    // Short drag that snaps back (commit: false): committing must stay false while settling.
    pointer('pointerdown', 600, 200, { pointerType: 'touch', timeStamp: 0 })
    pointer('pointermove', 540, 200, { pointerType: 'touch', timeStamp: 40 })
    pointer('pointerup', 540, 200, { pointerType: 'touch', timeStamp: 200 })
    await flush()
    assert.equal(preparedTurns.length, 1)
    assert.equal(preparedTurns[0].finishArgs.commit, false)
    assert.equal(controller.settling, true)
    assert.equal(controller.committing, false)

    // Fresh explicit turn during snap-back cancels turn 1 and starts turn 2 cleanly.
    const nextTurnPromise = controller.turn(1)
    await flush()
    assert.equal(preparedTurns[0].cancelled, true)
    assert.equal(preparedTurns.length, 2)
    assert.equal(controller.committing, false)

    // Once native invokes onCommitStart, committing flips true and settling clears.
    preparedTurns[1].finishArgs.onCommitStart()
    assert.equal(controller.committing, true)
    assert.equal(controller.settling, false)

    preparedTurns[1].resolveFinish(true)
    assert.equal(await nextTurnPromise, true)
    assert.equal(controller.committing, false)
    controller.destroy()
})

test('touch drag during native settlingCommit preempts and defers instead of cancelling committed turn', async () => {
    const { controller, renderer, pointer, flush } = fixture()
    const preparedTurns = []
    renderer.cancelPageTurn = () => {
        const active = preparedTurns.at(-1)
        if (active && !active.cancelled) active.cancel()
    }
    renderer.preparePageTurnSync = () => {
        const turn = {
            nativeManaged: true,
            cancelled: false,
            preempted: 0,
            update() { return true },
            preemptNativeSettle() { this.preempted += 1 },
            awaitNativeFinish(args) {
                this.finishArgs = args
                return new Promise(resolve => { this.resolveFinish = resolve })
            },
            cancel() {
                this.cancelled = true
                this.resolveFinish?.(false)
            },
        }
        preparedTurns.push(turn)
        return turn
    }

    // Long drag that commits (commit: true): native settles toward commit while IPC is in flight.
    pointer('pointerdown', 600, 200, { pointerType: 'touch', timeStamp: 0 })
    pointer('pointermove', 200, 200, { pointerType: 'touch', timeStamp: 40 })
    pointer('pointerup', 200, 200, { pointerType: 'touch', timeStamp: 100 })
    await flush()
    assert.equal(preparedTurns.length, 1)
    assert.equal(preparedTurns[0].finishArgs.commit, true)
    assert.equal(controller.settling, true)
    assert.equal(controller.settlingCommit, true)
    assert.equal(controller.committing, false)

    // User immediately starts a second drag before onCommitStart IPC lands.
    pointer('pointerdown', 500, 200, { pointerType: 'touch', timeStamp: 110, pointerId: 2 })
    pointer('pointermove', 450, 200, { pointerType: 'touch', timeStamp: 120, pointerId: 2 })
    assert.equal(preparedTurns[0].cancelled, false, 'Must not cancel an already-committing native turn')
    assert.equal(preparedTurns[0].preempted, 1, 'Should preempt native settle animation')
    assert.equal(preparedTurns.length, 1, 'Must defer claiming until commit finishes')

    preparedTurns[0].finishArgs.onCommitStart()
    assert.equal(controller.phase, 'committing')
    assert.equal(controller.committing, true)
    assert.equal(controller.settling, false)
    assert.equal(controller.settlingCommit, false)
    // Calling interrupt() during an active commit must never clear the committing phase.
    controller.interrupt()
    assert.equal(controller.phase, 'committing')
    assert.equal(controller.committing, true)

    preparedTurns[0].resolveFinish(true)
    await flush()
    assert.equal(controller.phase, 'idle')
    assert.equal(controller.committing, false)
    controller.destroy()
})

test('cancel() during an active commit unwedges phase to idle on completion and committed turns pass cancelPageTurn(false)', async () => {
    // 1. Native-managed commit cancelled mid-flight (e.g. blur/resize) must not wedge _phase at 'committing'.
    const native = fixture()
    const cancelPageTurnArgs = []
    native.renderer.cancelPageTurn = (visualReset) => { cancelPageTurnArgs.push(visualReset) }
    const nativeTurns = []
    native.renderer.preparePageTurnSync = () => {
        const turn = {
            nativeManaged: true,
            update() { return true },
            preemptNativeSettle() {},
            awaitNativeFinish(args) {
                this.finishArgs = args
                return new Promise(resolve => { this.resolveFinish = resolve })
            },
            cancel() {},
        }
        nativeTurns.push(turn)
        return turn
    }
    native.pointer('pointerdown', 600, 200, { pointerType: 'touch', timeStamp: 0 })
    native.pointer('pointermove', 200, 200, { pointerType: 'touch', timeStamp: 40 })
    native.pointer('pointerup', 200, 200, { pointerType: 'touch', timeStamp: 100 })
    await native.flush()
    nativeTurns[0].finishArgs.onCommitStart()
    assert.equal(native.controller.phase, 'committing')
    // Simulate mid-commit cancel() incrementing generation before awaitNativeFinish resolves.
    native.controller.cancel()
    assert.deepEqual(cancelPageTurnArgs, [false], 'cancelPageTurn during active commit must pass false')
    nativeTurns[0].resolveFinish(true)
    await native.flush()
    assert.equal(native.controller.phase, 'idle', 'phase must unwind to idle even after generation changed mid-commit')
    assert.equal(native.controller.committing, false)
    // Subsequent drag must claim normally.
    native.pointer('pointerdown', 600, 200, { pointerType: 'touch', timeStamp: 200, pointerId: 2 })
    native.pointer('pointermove', 200, 200, { pointerType: 'touch', timeStamp: 240, pointerId: 2 })
    assert.equal(nativeTurns.length, 2, 'subsequent turn must not be wedged')
    native.controller.destroy()

    // 2. Normal JS-RAF committed turn passes cancelPageTurn(false), not true, and mid-commit cancel() also unwinds.
    const raf = fixture()
    const rafCancelArgs = []
    const origCancel = raf.renderer.cancelPageTurn.bind(raf.renderer)
    raf.renderer.cancelPageTurn = (visualReset) => {
        rafCancelArgs.push(visualReset)
        return origCancel(visualReset)
    }
    let resolveCommit
    const origPrepare = raf.renderer.preparePageTurn.bind(raf.renderer)
    raf.renderer.preparePageTurn = async direction => {
        const turn = await origPrepare(direction)
        turn.instant = true
        turn.commit = () => new Promise(resolve => { resolveCommit = resolve })
        return turn
    }
    const turnPromise = raf.controller.turn(1)
    await raf.flush()
    const framePromise = raf.frame(0)
    await raf.flush()
    assert.equal(raf.controller.phase, 'committing')
    resolveCommit(true)
    await framePromise
    assert.equal(await turnPromise, true)
    assert.equal(raf.controller.phase, 'idle')
    assert.deepEqual(rafCancelArgs, [false], 'committed RAF turn must call cancelPageTurn(false)')
    raf.controller.destroy()
})

test('stale prepared turn retry preserves drag progress and falls back to async preparePageTurn', async () => {
    const f = fixture()
    const seenRetryProgress = []
    let prepareCount = 0
    const origPrepare = f.renderer.preparePageTurn.bind(f.renderer)
    f.renderer.preparePageTurn = async (direction, meta) => {
        prepareCount += 1
        seenRetryProgress.push(meta?.progress ?? 0)
        const turn = await origPrepare(direction)
        if (prepareCount === 1) {
            const origUpdate = turn.update.bind(turn)
            let calls = 0
            turn.update = (progress, opts) => {
                calls += 1
                if (calls >= 2) return false
                return origUpdate(progress, opts)
            }
        }
        return turn
    }
    f.pointer('pointerdown', 600, 200, { pointerType: 'touch', timeStamp: 0 })
    f.pointer('pointermove', 350, 200, { pointerType: 'touch', timeStamp: 20 })
    await f.flush()
    assert.equal(prepareCount, 1)
    // Next move hits stale update() === false at > 50% progress; must preserve progress and retry.
    f.pointer('pointermove', 150, 200, { pointerType: 'touch', timeStamp: 40 })
    assert.ok(f.controller.progress > 0.5, `expected preserved progress > 0.5, got ${f.controller.progress}`)
    await f.flush()
    assert.equal(prepareCount, 2, 'stale prepared turn must trigger retry preparation')
    assert.ok(seenRetryProgress[1] > 0.5, `retry preparation must receive preserved progress, got ${seenRetryProgress[1]}`)
    f.controller.destroy()
})

test('document-committed mid-drag cancels active claimed turn instead of stranding prepared state', async () => {
    const f = fixture()
    f.pointer('pointerdown', 600, 200, { pointerType: 'touch', timeStamp: 0 }, f.doc)
    f.pointer('pointermove', 300, 200, { pointerType: 'touch', timeStamp: 20 }, f.doc)
    await f.flush()
    assert.ok(f.controller.prepared, 'expected active prepared turn mid-drag')
    assert.ok(f.controller.progress > 0)

    const replacementDoc = new EventTarget()
    replacementDoc.documentElement = { style: { touchAction: '' } }
    f.commitDocument(replacementDoc)

    assert.equal(f.controller.prepared, null, 'document swap mid-drag must cancel active prepared turn')
    assert.equal(f.controller.progress, 0, 'document swap mid-drag must reset progress to 0')
    f.controller.destroy()
})

test('rapid horizontal swipe started during in-flight commit preserves anchor and claims immediately when commit ends', async () => {
    const { controller, renderer, pointer, flush } = fixture()
    const preparedTurns = []
    renderer.preparePageTurnSync = () => {
        const turn = {
            nativeManaged: true,
            cancelled: false,
            preempted: 0,
            update() { return true },
            preemptNativeSettle() { this.preempted += 1 },
            awaitNativeFinish(args) {
                this.finishArgs = args
                return new Promise(resolve => { this.resolveFinish = resolve })
            },
            cancel() {
                this.cancelled = true
                this.resolveFinish?.(false)
            },
        }
        preparedTurns.push(turn)
        return turn
    }

    // First swipe enters native committing phase.
    pointer('pointerdown', 700, 200, { pointerId: 1, pointerType: 'touch', timeStamp: 0 })
    pointer('pointermove', 300, 200, { pointerId: 1, pointerType: 'touch', timeStamp: 20 })
    pointer('pointerup', 300, 200, { pointerId: 1, pointerType: 'touch', timeStamp: 30 })
    await flush()
    preparedTurns[0].finishArgs.onCommitStart()
    assert.equal(controller.committing, true)

    // User immediately starts a second horizontal swipe while commit is still finishing.
    pointer('pointerdown', 700, 200, { pointerId: 2, pointerType: 'touch', timeStamp: 40 })
    pointer('pointermove', 620, 200, { pointerId: 2, pointerType: 'touch', timeStamp: 60 })
    assert.equal(controller.pointer?.claimed, false)
    assert.equal(controller.pointer?.x, 700, 'deferred commit wait must preserve touch-down x anchor')

    // Commit finishes; deferred continuous swipe must auto-claim immediately when
    // finish() resolves without needing another move or lifting the finger.
    preparedTurns[0].resolveFinish(true)
    await flush()
    assert.equal(controller.committing, false)
    assert.equal(controller.pointer?.claimed, true, 'continuous swipe must auto-claim immediately after commit ends')
    assert.equal(preparedTurns.length, 2, 'new turn must start immediately when commit finishes')
    assert.ok(controller.progress > 0.05, `expected non-zero progress from preserved anchor, got ${controller.progress}`)
    controller.destroy()
})

test('fast horizontal flick released during in-flight commit queues and runs once commit completes', async () => {
    const { controller, renderer, pointer, flush } = fixture()
    const preparedTurns = []
    renderer.preparePageTurnSync = () => {
        const turn = {
            nativeManaged: true,
            cancelled: false,
            preempted: 0,
            update() { return true },
            preemptNativeSettle() { this.preempted += 1 },
            awaitNativeFinish(args) {
                this.finishArgs = args
                return new Promise(resolve => { this.resolveFinish = resolve })
            },
            cancel() {
                this.cancelled = true
                this.resolveFinish?.(false)
            },
        }
        preparedTurns.push(turn)
        return turn
    }

    // First swipe enters native committing phase.
    pointer('pointerdown', 700, 200, { pointerId: 1, pointerType: 'touch', timeStamp: 0 })
    pointer('pointermove', 300, 200, { pointerId: 1, pointerType: 'touch', timeStamp: 20 })
    pointer('pointerup', 300, 200, { pointerId: 1, pointerType: 'touch', timeStamp: 30 })
    await flush()
    preparedTurns[0].finishArgs.onCommitStart()
    assert.equal(controller.committing, true)

    // User executes and lifts a fast second swipe while commit is still finishing.
    pointer('pointerdown', 700, 200, { pointerId: 2, pointerType: 'touch', timeStamp: 40 })
    pointer('pointermove', 620, 200, { pointerId: 2, pointerType: 'touch', timeStamp: 55 })
    pointer('pointerup', 580, 200, { pointerId: 2, pointerType: 'touch', timeStamp: 70 })
    assert.equal(preparedTurns.length, 1)

    // Once commit finishes, the queued flick must immediately start the next turn.
    preparedTurns[0].resolveFinish(true)
    await flush()
    assert.equal(preparedTurns.length, 2, 'queued fast flick during commit must trigger next page turn')
    controller.destroy()
})

for (const direction of [1, -1]) {
    test(`native peek during a claimed drag keeps direction ${direction} through restoration`, async () => {
        const { doc, controller, renderer, pointer } = fixture()
        let left = -800
        let reads = 0
        doc.defaultView = { frameElement: { getBoundingClientRect() {
            reads++
            return { left, top: 0 }
        } } }
        doc.ownerDocument = doc
        const starts = []
        renderer.preparePageTurnSync = dir => {
            starts.push(dir)
            return { nativeManaged: true, update: () => true, cancel() {} }
        }
        const drag = (travel, timeStamp) => pointer(travel ? 'pointermove' : 'pointerdown',
            400 - left - direction * travel, 200, { pointerType: 'touch', timeStamp }, doc)
        drag(0, 0)
        drag(50, 20)
        renderer.snapshotPeekActive = true
        left -= direction * 800
        drag(100, 40)
        drag(120, 55)
        renderer.snapshotPeekActive = false
        left = -800
        drag(150, 70)
        assert.equal(reads, 4, 'One origin per contact, peek move and restoration')
        assert.deepEqual(starts, [direction])
        assert.equal(controller.progress, 150 / renderer.getBoundingClientRect().width)
        controller.destroy()
    })
}

test('rapid swipe started before commit scrolls iframe refreshes frameLeft0 instead of flipping direction backwards', async () => {
    const { doc, controller, renderer, pointer, flush } = fixture()
    let frameLeft = 0
    const frameElement = {
        getBoundingClientRect() {
            return { left: frameLeft, top: 0, width: 800, height: 1000 }
        },
    }
    doc.defaultView = { frameElement }
    doc.ownerDocument = doc

    const preparedTurns = []
    renderer.preparePageTurnSync = (direction) => {
        const turn = {
            nativeManaged: true,
            direction,
            cancelled: false,
            update() { return true },
            preemptNativeSettle() {},
            awaitNativeFinish(args) {
                this.finishArgs = args
                return new Promise(resolve => { this.resolveFinish = resolve })
            },
            cancel() {
                this.cancelled = true
                this.resolveFinish?.(false)
            },
        }
        preparedTurns.push(turn)
        return turn
    }

    // Swipe #1 enters committing phase on Page 1 (frameLeft = 0).
    pointer('pointerdown', 700, 200, { pointerId: 1, pointerType: 'touch', timeStamp: 0 }, doc)
    pointer('pointermove', 300, 200, { pointerId: 1, pointerType: 'touch', timeStamp: 20 }, doc)
    pointer('pointerup', 300, 200, { pointerId: 1, pointerType: 'touch', timeStamp: 30 }, doc)
    await flush()
    preparedTurns[0].finishArgs.onCommitStart()

    // User puts finger down for Swipe #2 at screenX = 700 BEFORE Swipe #1 scrolls container.
    pointer('pointerdown', 700, 200, { pointerId: 2, pointerType: 'touch', timeStamp: 40 }, doc)
    pointer('pointermove', 650, 200, { pointerId: 2, pointerType: 'touch', timeStamp: 50 }, doc)

    // Swipe #1 commits and scrolls the paginator container left by 800px (frameLeft: 0 -> -800).
    // Now screenX = 600 corresponds to iframe local clientX = 600 - (-800) = 1400!
    frameLeft = -800
    preparedTurns[0].resolveFinish(true)
    await flush()

    assert.equal(preparedTurns.length, 2)
    assert.equal(preparedTurns[1].direction, 1, 'Swipe #2 must preserve forward direction (+1)')

    // Next move at screenX = 540 -> iframe clientX = 540 - (-800) = 1340.
    // Stale frameLeft0 = 0 would compute x = 1340 (dx = +640, WRONG direction -1!).
    pointer('pointermove', 1340, 200, { pointerId: 2, pointerType: 'touch', timeStamp: 70 }, doc)
    assert.equal(preparedTurns.length, 2, 'must not cancel/reverse Swipe #2 after container scroll')
    assert.equal(controller.direction, 1)
    assert.ok(controller.progress > 0.15, `expected forward progress > 0.15, got ${controller.progress}`)
    controller.destroy()
})

test('swipe started during snapshotPeekActive defers and auto-claims cleanly on snapshotpeekend', async () => {
    const { controller, renderer, pointer, flush } = fixture()
    renderer.snapshotPeekActive = true
    const preparedTurns = []
    renderer.preparePageTurnSync = (direction) => {
        if (renderer.snapshotPeekActive) return null
        const turn = {
            nativeManaged: true,
            direction,
            update() { return true },
            awaitNativeFinish() { return new Promise(() => {}) },
            cancel() {},
        }
        preparedTurns.push(turn)
        return turn
    }

    pointer('pointerdown', 700, 200, { pointerId: 1, pointerType: 'touch', timeStamp: 0 })
    pointer('pointermove', 620, 200, { pointerId: 1, pointerType: 'touch', timeStamp: 20 })
    assert.equal(controller.pointer?.claimed, false)
    assert.equal(preparedTurns.length, 0)

    renderer.snapshotPeekActive = false
    renderer.dispatchEvent(new Event('snapshotpeekend'))
    await flush()

    assert.equal(controller.pointer?.claimed, true)
    assert.equal(preparedTurns.length, 1)
    assert.equal(preparedTurns[0].direction, 1)
    controller.destroy()
})

test('clearDeferredSwipe prevents double turn after native-chained swipe and allows next fresh touch', async () => {
    const { controller, renderer, pointer, flush } = fixture()
    renderer.snapshotPeekActive = true
    const preparedTurns = []
    renderer.preparePageTurnSync = (direction) => {
        if (renderer.snapshotPeekActive) return null
        const turn = {
            nativeManaged: true,
            direction,
            update() { return true },
            awaitNativeFinish() { return new Promise(() => {}) },
            cancel() {},
        }
        preparedTurns.push(turn)
        return turn
    }

    // Touch #1 starts during peek; native claims it via chaining and calls clearDeferredSwipe({ suppressActivePointer: true }).
    pointer('pointerdown', 700, 200, { pointerId: 1, pointerType: 'touch', timeStamp: 0 })
    pointer('pointermove', 620, 200, { pointerId: 1, pointerType: 'touch', timeStamp: 20 })
    controller.clearDeferredSwipe({ suppressActivePointer: true })
    pointer('pointermove', 540, 200, { pointerId: 1, pointerType: 'touch', timeStamp: 40 })
    pointer('pointerup', 540, 200, { pointerId: 1, pointerType: 'touch', timeStamp: 50 })

    // When peek ends, JS must NOT replay a queued flick or claim Touch #1.
    renderer.snapshotPeekActive = false
    renderer.dispatchEvent(new Event('snapshotpeekend'))
    await flush()
    assert.equal(preparedTurns.length, 0)

    // Subsequent fresh Touch #2 drags normally.
    pointer('pointerdown', 700, 200, { pointerId: 2, pointerType: 'touch', timeStamp: 100 })
    pointer('pointermove', 620, 200, { pointerId: 2, pointerType: 'touch', timeStamp: 120 })
    assert.equal(controller.pointer?.claimed, true)
    assert.equal(preparedTurns.length, 1)
    assert.equal(preparedTurns[0].direction, 1)
    controller.destroy()
})

test('pointercancel or dropped pointerup on native-chained suppressed touch never cancels in-flight commit or blocks next touch', async () => {
    const { controller, renderer, doc, pointer, touch, flush } = fixture()
    let cancelCount = 0
    renderer.cancelPageTurn = () => { cancelCount += 1 }

    let resolveNativeFinish
    const preparedTurns = []
    renderer.preparePageTurnSync = (direction) => {
        const turn = {
            nativeManaged: true,
            direction,
            update() { return true },
            awaitNativeFinish({ onCommitStart }) {
                onCommitStart?.()
                return new Promise(resolve => { resolveNativeFinish = resolve })
            },
            cancel() {},
        }
        preparedTurns.push(turn)
        return turn
    }

    // Start and commit Turn #1 so controller enters committing phase.
    pointer('pointerdown', 700, 200, { pointerId: 1, pointerType: 'touch', timeStamp: 0 }, doc)
    pointer('pointermove', 620, 200, { pointerId: 1, pointerType: 'touch', timeStamp: 10 }, doc)
    pointer('pointerup', 560, 200, { pointerId: 1, pointerType: 'touch', timeStamp: 20 }, doc)
    await flush()
    assert.equal(controller.committing, true)
    cancelCount = 0

    // Touch #2 starts during commit, is suppressed by native chaining, receives touchmove
    // (must remain defaultPrevented) and then pointercancel (must NOT call cancel() on Turn #1).
    touch('touchstart', [[20, 700, 200]])
    pointer('pointerdown', 700, 200, { pointerId: 2, pointerType: 'touch', timeStamp: 30 }, doc)
    controller.clearDeferredSwipe({ suppressActivePointer: true })
    const touchMoveEvent = touch('touchmove', [[20, 620, 200]])
    assert.equal(touchMoveEvent.defaultPrevented, true)

    pointer('pointercancel', 620, 200, { pointerId: 2, pointerType: 'touch', timeStamp: 40 }, doc)
    touch('touchcancel', [])
    assert.equal(cancelCount, 0)
    assert.equal(controller.committing, true)
    assert.equal(controller.pointer, undefined)

    // Finish Turn #1 cleanly.
    resolveNativeFinish(true)
    await flush()
    assert.equal(controller.committing, false)

    // Touch #3 is suppressed by native chaining and its pointerup/pointercancel is dropped;
    // a fresh primary Touch #4 must automatically release the stale suppressed pointer and drag.
    pointer('pointerdown', 700, 200, { pointerId: 3, pointerType: 'touch', timeStamp: 100 }, doc)
    controller.clearDeferredSwipe({ suppressActivePointer: true })
    assert.equal(controller.pointer?.suppressedByNativeChain, true)

    pointer('pointerdown', 700, 200, { pointerId: 4, pointerType: 'touch', timeStamp: 200 }, doc)
    pointer('pointermove', 620, 200, { pointerId: 4, pointerType: 'touch', timeStamp: 210 }, doc)
    assert.equal(controller.pointer?.id, 4)
    assert.equal(controller.pointer?.claimed, true)
    assert.equal(preparedTurns.length, 2)
    controller.destroy()
})

test('clearDeferredSwipe({ suppressActivePointer: false }) clears queued flick without suppressing fresh unowned pointer', async () => {
    const { controller, renderer, pointer, flush } = fixture()
    renderer.snapshotPeekActive = true
    const preparedTurns = []
    renderer.preparePageTurnSync = (direction, meta) => {
        if (renderer.snapshotPeekActive) return null
        const turn = {
            nativeManaged: true,
            direction,
            meta,
            update() { return true },
            awaitNativeFinish() { return new Promise(() => {}) },
            cancel() {},
        }
        preparedTurns.push(turn)
        return turn
    }

    // Touch #1 flicks during peek and queues a deferred flick.
    pointer('pointerdown', 700, 200, { pointerId: 1, pointerType: 'touch', timeStamp: 0 })
    pointer('pointermove', 620, 200, { pointerId: 1, pointerType: 'touch', timeStamp: 15 })
    pointer('pointerup', 560, 200, { pointerId: 1, pointerType: 'touch', timeStamp: 25 })

    // Fresh Touch #2 lands right as an unconditional commit-side clearDeferredSwipe({ suppressActivePointer: false }) runs.
    pointer('pointerdown', 700, 200, { pointerId: 2, pointerType: 'touch', timeStamp: 40 })
    controller.clearDeferredSwipe({ suppressActivePointer: false })
    assert.notEqual(controller.pointer?.suppressedByNativeChain, true)

    // Peek ends: queued flick must NOT replay, and Touch #2 must still claim and drag normally.
    renderer.snapshotPeekActive = false
    renderer.dispatchEvent(new Event('snapshotpeekend'))
    await flush()
    assert.equal(preparedTurns.length, 0)

    pointer('pointermove', 620, 200, { pointerId: 2, pointerType: 'touch', timeStamp: 55 })
    assert.equal(controller.pointer?.claimed, true)
    assert.equal(preparedTurns.length, 1)
    assert.equal(preparedTurns[0].direction, 1)
    controller.destroy()
})

test('clearDeferredSwipe({ suppressActivePointer: true }) suppresses already-claimed touch pointer and cancels local preview', async () => {
    const { controller, renderer, doc, pointer, touch, flush } = fixture()
    let cancelCount = 0
    renderer.cancelPageTurn = () => { cancelCount += 1 }
    const preparedTurns = []
    renderer.preparePageTurnSync = (direction, meta) => {
        const turn = {
            nativeManaged: true,
            direction,
            meta,
            update() { return true },
            awaitNativeFinish() { return new Promise(() => {}) },
            cancel() {},
        }
        preparedTurns.push(turn)
        return turn
    }

    // Touch #1 is already claimed in JS before native chaining takes over.
    touch('touchstart', [[10, 700, 200]])
    pointer('pointerdown', 700, 200, { pointerId: 1, pointerType: 'touch', timeStamp: 0 }, doc)
    pointer('pointermove', 620, 200, { pointerId: 1, pointerType: 'touch', timeStamp: 16 }, doc)
    assert.equal(controller.pointer?.claimed, true)
    assert.equal(preparedTurns.length, 1)

    // Native explicit suppression cancels local preview and marks pointer suppressed without releasing it.
    controller.clearDeferredSwipe({ suppressActivePointer: true })
    assert.equal(controller.pointer?.claimed, false)
    assert.equal(controller.pointer?.suppressedByNativeChain, true)
    assert.equal(cancelCount, 1)

    // Subsequent moves and lostpointercapture must not re-claim or emit another begin/cancel storm.
    pointer('lostpointercapture', 600, 200, { pointerId: 1, pointerType: 'touch', timeStamp: 24 }, doc)
    assert.equal(controller.pointer?.suppressedByNativeChain, true)
    const touchMoveEvent = touch('touchmove', [[10, 540, 200]])
    assert.equal(touchMoveEvent.defaultPrevented, true)
    pointer('pointermove', 540, 200, { pointerId: 1, pointerType: 'touch', timeStamp: 32 }, doc)
    assert.equal(preparedTurns.length, 1)
    assert.equal(controller.pointer?.claimed, false)

    pointer('pointerup', 520, 200, { pointerId: 1, pointerType: 'touch', timeStamp: 48 }, doc)
    touch('touchend', [])
    await flush()
    assert.equal(controller.pointer, undefined)

    // Fresh Touch #2 drags normally.
    pointer('pointerdown', 700, 200, { pointerId: 2, pointerType: 'touch', timeStamp: 100 }, doc)
    pointer('pointermove', 620, 200, { pointerId: 2, pointerType: 'touch', timeStamp: 116 }, doc)
    assert.equal(controller.pointer?.claimed, true)
    assert.equal(preparedTurns.length, 2)
    controller.destroy()
})

test('explicit command survives nested commit and peek fences and uses only the settled viewport', async () => {
    const { controller, renderer, turns, flush, frame } = fixture({ reduced: true })
    renderer.snapshotPeekActive = true
    const finish = controller.beginNativeSlideCommit()
    const command = controller.turn(1, { allowBookEndcap: false })
    await flush()
    assert.equal(turns.length, 0)
    renderer.snapshotPeekActive = false
    renderer.dispatchEvent(new Event('snapshotpeekend'))
    await flush()
    assert.equal(turns.length, 0)
    finish()
    await flush()
    await frame()
    assert.equal(await command, true)
    assert.equal(turns.length, 1)
    assert.deepEqual(turns[0].commits, [{ allowBookEndcap: false }])
    controller.destroy()
})

test('a held touch resumed before the commit reply carries its original epoch without becoming a flick', async () => {
    const { controller, renderer, pointer } = fixture()
    let metadata
    renderer.preparePageTurnSync = (_, meta) => {
        metadata = meta
        return { update: () => true, cancel() {} }
    }
    const finish = controller.beginNativeSlideCommit()
    pointer('pointerdown', 700, 200, { timeStamp: 0 })
    const epoch = controller.pointer.startEpochMs
    pointer('pointermove', 692, 200, { timeStamp: 10 })
    assert.equal(metadata, undefined)
    finish()
    assert.equal(metadata?.isTouch, true)
    assert.equal(metadata.deferredTouchFlick, false)
    assert.equal(metadata.touchStartEpochMs, epoch)
    controller.destroy()
})

test('a resumed touch keeps its epoch if an expired preview requires another preparation', () => {
    const { controller, renderer, pointer } = fixture()
    const epochs = []
    renderer.preparePageTurnSync = (_, meta) => {
        epochs.push(meta.touchStartEpochMs)
        let first = true
        return { update() { const current = first; first = false; return current } }
    }
    const finish = controller.beginNativeSlideCommit()
    pointer('pointerdown', 700, 200, { timeStamp: 0 })
    const epoch = controller.pointer.startEpochMs
    pointer('pointermove', 680, 200, { timeStamp: 10 })
    finish()
    pointer('pointermove', 650, 200, { timeStamp: 20 })
    assert.deepEqual(epochs, [epoch, epoch])
    controller.destroy()
})

test('cancel retires explicit input waiting for a native commit without touching the new page', async () => {
    const { controller, turns } = fixture()
    const finish = controller.beginNativeSlideCommit()
    const command = controller.turn(1)
    controller.cancel()
    finish()
    assert.equal((await command).ignored, true)
    assert.equal(turns.length, 0)
    controller.destroy()
})

test('wheel and explicit turns during a peek preserve the original deferred touch for async preparation', async () => {
    const { controller, renderer, env, pointer, wheel, turns, flush, frame } = fixture({ reduced: true })
    renderer.snapshotPeekActive = true
    let now = 1_800_000_000_000
    env.Date = { now: () => now }
    let prepared
    const prepare = renderer.preparePageTurn
    renderer.preparePageTurn = (direction, meta) => {
        prepared = meta
        return prepare(direction)
    }
    pointer('pointerdown', 700, 200, { timeStamp: 0 })
    now += 25
    pointer('pointermove', 620, 200, { timeStamp: 15 })
    pointer('pointerup', 540, 200, { timeStamp: 25 })
    assert.equal(wheel(-900, 0).defaultPrevented, false)
    const ignored = await controller.turn(-1, {}, () => assert.fail('direct navigation during a peek'))
    assert.equal(ignored.ignored, true)
    assert.equal(turns.length, 0)
    renderer.snapshotPeekActive = false
    renderer.dispatchEvent(new Event('snapshotpeekend'))
    await flush()
    await frame()
    assert.equal(turns.length, 1)
    assert.equal(turns[0].direction, 1)
    assert.equal(prepared.deferredTouchFlick, true)
    assert.equal(prepared.touchStartEpochMs, now - 25)
    assert.deepEqual(turns[0].commits, [{}])
    controller.destroy()
})

test('cancelling while native paint is pending discards the queued contact', async () => {
    const { controller, renderer, pointer, flush, turns } = fixture()
    const finishCommit = controller.beginNativeSlideCommit()
    pointer('pointerdown', 700, 200, { timeStamp: 0 })
    pointer('pointermove', 620, 200, { timeStamp: 15 })
    pointer('pointerup', 540, 200, { timeStamp: 25 })
    assert.equal(controller.queuedDeferredFlickDirection, 1)
    controller.cancel()
    finishCommit()
    renderer.dispatchEvent(new Event('snapshotpeekend'))
    await flush()
    assert.equal(turns.length, 0)
    assert.equal(controller.queuedDeferredFlickDirection, null)
    controller.destroy()
})

test('deferred touch flick replay tags preparePageTurnSync with deferredTouchFlick', async () => {
    const { controller, renderer, pointer, flush } = fixture()
    renderer.snapshotPeekActive = true
    const preparedMeta = []
    renderer.preparePageTurnSync = (direction, meta) => {
        if (renderer.snapshotPeekActive) return null
        preparedMeta.push({ direction, meta })
        return {
            nativeManaged: true,
            direction,
            update() { return true },
            awaitNativeFinish() { return Promise.resolve(true) },
            cancel() {},
        }
    }

    pointer('pointerdown', 700, 200, { pointerId: 1, pointerType: 'touch', timeStamp: 0 })
    pointer('pointermove', 620, 200, { pointerId: 1, pointerType: 'touch', timeStamp: 15 })
    pointer('pointerup', 540, 200, { pointerId: 1, pointerType: 'touch', timeStamp: 25 })

    renderer.snapshotPeekActive = false
    renderer.dispatchEvent(new Event('snapshotpeekend'))
    await flush()

    assert.equal(preparedMeta.length, 1)
    assert.equal(preparedMeta[0].direction, 1)
    assert.equal(preparedMeta[0].meta?.deferredTouchFlick, true)
    assert.equal(preparedMeta[0].meta?.isTouch, false)
    controller.destroy()
})

test('nestedScrollOwnsInput still wins before blockedByCommit and blockedByNativeCommitSettle', async () => {
    const { controller, renderer, doc, pointer, flush } = fixture()
    doc.defaultView = { getComputedStyle: computedStyle }
    const scroller = {
        nodeType: 1,
        ownerDocument: doc,
        scrollWidth: 1200,
        clientWidth: 400,
        scrollHeight: 200,
        clientHeight: 200,
        scrollLeft: 200,
        scrollTop: 0,
        style: { overflowX: 'auto', overflowY: 'hidden', overscrollBehaviorX: 'auto', overscrollBehaviorY: 'auto' },
    }
    const preparedTurns = []
    renderer.preparePageTurnSync = (direction) => {
        const turn = {
            nativeManaged: true,
            direction,
            update() { return true },
            preemptNativeSettle() {},
            awaitNativeFinish(args) {
                this.finishArgs = args
                return new Promise(resolve => { this.resolveFinish = resolve })
            },
            cancel() {},
        }
        preparedTurns.push(turn)
        return turn
    }

    // Enter committing phase from Turn #1.
    pointer('pointerdown', 700, 200, { pointerId: 1, pointerType: 'touch', timeStamp: 0 }, doc)
    pointer('pointermove', 300, 200, { pointerId: 1, pointerType: 'touch', timeStamp: 15 }, doc)
    pointer('pointerup', 300, 200, { pointerId: 1, pointerType: 'touch', timeStamp: 25 }, doc)
    await flush()
    preparedTurns[0].finishArgs.onCommitStart()
    assert.equal(controller.committing, true)

    // Touch #2 starts inside a horizontally scrollable nested container while Turn #1 is committing.
    // nestedScrollOwnsInput MUST release the pointer before blockedByCommit marks deferredCommit.
    const down = new Event('pointerdown', { cancelable: true })
    Object.assign(down, { pointerId: 2, pointerType: 'touch', button: 0, isPrimary: true, clientX: 500, clientY: 200 })
    down.composedPath = () => [scroller, doc]
    doc.dispatchEvent(down)
    assert.ok(controller.pointer)

    const move = new Event('pointermove', { cancelable: true })
    Object.assign(move, { pointerId: 2, pointerType: 'touch', button: 0, isPrimary: true, clientX: 460, clientY: 200 })
    Object.defineProperty(move, 'timeStamp', { value: 40 })
    doc.dispatchEvent(move)
    assert.equal(move.defaultPrevented, false)
    assert.equal(controller.pointer, undefined, 'nested scroller must win over deferredCommit during commit')

    // Finish Turn #1 and verify no stray turn was queued.
    preparedTurns[0].resolveFinish(true)
    await flush()
    assert.equal(preparedTurns.length, 1)
    controller.destroy()
})

test('stale clearDeferredSwipe with earlier maxTouchStartEpochMs does not suppress a newer touch, and non-touch pointers are never suppressed', async () => {
    const { controller, renderer, env, pointer } = fixture()
    let fakeEpochMs = 1_000_000
    env.Date = { now: () => fakeEpochMs }
    const preparedTurns = []
    renderer.preparePageTurnSync = (direction) => {
        const turn = {
            nativeManaged: true,
            direction,
            update() { return true },
            awaitNativeFinish() { return new Promise(() => {}) },
            cancel() {},
        }
        preparedTurns.push(turn)
        return turn
    }

    // Touch #1 starts at epoch 1_000_000, ends, and Touch #2 starts at epoch 1_000_060.
    const touch1Epoch = fakeEpochMs
    pointer('pointerdown', 700, 200, { pointerId: 1, pointerType: 'touch', timeStamp: 0 })
    pointer('pointerup', 620, 200, { pointerId: 1, pointerType: 'touch', timeStamp: 10 })

    fakeEpochMs = touch1Epoch + 60
    pointer('pointerdown', 700, 200, { pointerId: 2, pointerType: 'touch', timeStamp: 60 })

    // Late async IPC from Touch #1 carries Touch #1's start epoch; it MUST NOT suppress Touch #2.
    controller.clearDeferredSwipe({ suppressActivePointer: true, maxTouchStartEpochMs: touch1Epoch })
    assert.notEqual(controller.pointer?.suppressedByNativeChain, true)
    pointer('pointermove', 600, 200, { pointerId: 2, pointerType: 'touch', timeStamp: 80 })
    assert.equal(controller.pointer?.claimed, true)
    assert.equal(preparedTurns.length, 1)
    controller.cancel()

    // Reused pointerId after dropped pointerup on a suppressed touch must be released on primary pointerdown.
    fakeEpochMs += 500
    pointer('pointerdown', 700, 200, { pointerId: 7, pointerType: 'touch', timeStamp: 800 })
    controller.clearDeferredSwipe({ suppressActivePointer: true, maxTouchStartEpochMs: fakeEpochMs })
    assert.equal(controller.pointer?.suppressedByNativeChain, true)
    fakeEpochMs += 200
    pointer('pointerdown', 700, 200, { pointerId: 7, pointerType: 'touch', timeStamp: 1000 })
    assert.notEqual(controller.pointer?.suppressedByNativeChain, true)
    assert.equal(controller.pointer?.id, 7)
    pointer('pointerup', 700, 200, { pointerId: 7, pointerType: 'touch', timeStamp: 1010 })

    // Non-touch (mouse/pen) pointers must never be suppressed by clearDeferredSwipe.
    pointer('pointerdown', 700, 200, { pointerId: 9, pointerType: 'mouse', timeStamp: 1100 })
    controller.clearDeferredSwipe({ suppressActivePointer: true })
    assert.notEqual(controller.pointer?.suppressedByNativeChain, true)
    pointer('pointermove', 600, 200, { pointerId: 9, pointerType: 'mouse', timeStamp: 1120 })
    assert.equal(controller.pointer?.claimed, true)
    controller.clearDeferredSwipe({ suppressActivePointer: true })
    assert.notEqual(controller.pointer?.suppressedByNativeChain, true)
    assert.equal(controller.pointer?.claimed, true)
    controller.destroy()
})

test('explicit turn() clears stale queuedDeferredFlickDirection and stale clearDeferredSwipe preserves newer queued flick', async () => {
    const { controller, renderer, env, pointer, flush } = fixture()
    let fakeEpochMs = 2_000_000
    env.Date = { now: () => fakeEpochMs }
    const preparedTurns = []
    renderer.preparePageTurnSync = (direction, meta) => {
        if (renderer.snapshotPeekActive) return null
        let resolveFinish
        const turn = {
            nativeManaged: true,
            direction,
            meta,
            update() { return true },
            awaitNativeFinish() {
                return new Promise(resolve => { resolveFinish = resolve })
            },
            resolveFinish: value => resolveFinish(value),
            cancel() {},
        }
        preparedTurns.push(turn)
        return turn
    }

    // Touch #1 starts earlier; Touch #2 flicks during snapshotPeekActive and queues a deferred flick.
    const touch1Epoch = fakeEpochMs
    renderer.snapshotPeekActive = true
    fakeEpochMs = touch1Epoch + 300
    pointer('pointerdown', 700, 200, { pointerId: 1, pointerType: 'touch', timeStamp: 300 })
    pointer('pointermove', 620, 200, { pointerId: 1, pointerType: 'touch', timeStamp: 315 })
    pointer('pointerup', 560, 200, { pointerId: 1, pointerType: 'touch', timeStamp: 325 })
    assert.equal(controller.queuedDeferredFlickDirection, 1)
    assert.equal(controller.queuedDeferredFlickStartEpochMs, touch1Epoch + 300)

    // Stale async IPC from Touch #1 MUST NOT wipe Touch #2's newer queued deferred flick.
    controller.clearDeferredSwipe({ suppressActivePointer: true, maxTouchStartEpochMs: touch1Epoch })
    assert.equal(controller.queuedDeferredFlickDirection, 1)
    assert.equal(controller.queuedDeferredFlickStartEpochMs, touch1Epoch + 300)

    // A committed peek ends before the native turn updates the page.
    // Replaying inside snapshotpeekend would prepare from the old page.
    const finishCommit = controller.beginNativeSlideCommit()
    renderer.snapshotPeekActive = false
    renderer.dispatchEvent(new Event('snapshotpeekend'))
    await flush()
    assert.equal(preparedTurns.length, 0)
    assert.equal(controller.queuedDeferredFlickStartEpochMs, touch1Epoch + 300)
    const explicit = controller.turn(-1, {}, () => assert.fail('direct turn during commit handoff'))
    assert.equal(controller.queuedDeferredFlickStartEpochMs, touch1Epoch + 300)
    assert.equal((await explicit).ignored, true)
    finishCommit()
    await flush()
    assert.equal(preparedTurns.length, 1)
    assert.equal(preparedTurns[0].direction, 1)
    assert.equal(preparedTurns[0].meta?.deferredTouchFlick, true)
    assert.equal(preparedTurns[0].meta.touchStartEpochMs, touch1Epoch + 300)
    preparedTurns[0].resolveFinish(true)
    await flush()

    // Queue another deferred flick during peek, then run an explicit (non-deferred) turn().
    renderer.snapshotPeekActive = true
    fakeEpochMs += 500
    pointer('pointerdown', 700, 200, { pointerId: 2, pointerType: 'touch', timeStamp: 800 })
    pointer('pointermove', 620, 200, { pointerId: 2, pointerType: 'touch', timeStamp: 815 })
    pointer('pointerup', 560, 200, { pointerId: 2, pointerType: 'touch', timeStamp: 825 })
    assert.equal(controller.queuedDeferredFlickDirection, 1)

    renderer.snapshotPeekActive = false
    const explicitTurnPromise = controller.turn(-1)
    assert.equal(controller.queuedDeferredFlickDirection, null)
    assert.equal(controller.queuedDeferredFlickIsTouch, false)
    assert.equal(controller.queuedDeferredFlickStartEpochMs, null)
    assert.equal(preparedTurns.length, 2)
    assert.equal(preparedTurns[1].direction, -1)
    preparedTurns[1].resolveFinish(true)
    await explicitTurnPromise
    await flush()

    // Completing the explicit turn MUST NOT replay the cleared stale deferred flick.
    assert.equal(preparedTurns.length, 2)
    controller.destroy()
})

test('nestedScrollOwnsInput reversal after deferredCommit clears deferredCommit and does not preventDefault', async () => {
    const { controller, renderer, doc, pointer, touch } = fixture()
    doc.defaultView = { getComputedStyle: computedStyle }
    const scroller = {
        nodeType: 1,
        ownerDocument: doc,
        scrollWidth: 1200,
        clientWidth: 400,
        scrollHeight: 200,
        clientHeight: 200,
        scrollLeft: 0, // at left edge: moving finger right cannot scroll left, moving finger left CAN scroll right
        scrollTop: 0,
        style: { overflowX: 'auto', overflowY: 'hidden', overscrollBehaviorX: 'auto', overscrollBehaviorY: 'auto' },
    }
    renderer.navigationInFlight = true
    try {
        touch('touchstart', [[1, 500, 200]])
        const down = new Event('pointerdown', { cancelable: true })
        Object.assign(down, { pointerId: 1, pointerType: 'touch', button: 0, isPrimary: true, clientX: 500, clientY: 200 })
        down.composedPath = () => [scroller, doc]
        doc.dispatchEvent(down)

        // Move right (+20px -> -dx = -20 -> cannot scroll left at scrollLeft=0): sets pointer.deferredCommit = true.
        const moveAgainstEdge = new Event('pointermove', { cancelable: true })
        Object.assign(moveAgainstEdge, { pointerId: 1, pointerType: 'touch', button: 0, isPrimary: true, clientX: 520, clientY: 200 })
        Object.defineProperty(moveAgainstEdge, 'timeStamp', { value: 16 })
        doc.dispatchEvent(moveAgainstEdge)
        assert.equal(moveAgainstEdge.defaultPrevented, true)
        assert.equal(controller.pointer?.deferredCommit, true)

        // Reverse left (-20px from start -> -dx = +20 -> scroller CAN scroll right):
        // claimDrag must release pointer AND clear deferredCommit so touchmove/pointermove is NOT preventDefaulted.
        const touchReverse = touch('touchmove', [[1, 480, 200]])
        assert.equal(touchReverse.defaultPrevented, false)
        assert.equal(controller.pointer, undefined)

        // Same check when a deferredCommit pointer switches to vertical movement.
        const down2 = new Event('pointerdown', { cancelable: true })
        Object.assign(down2, { pointerId: 2, pointerType: 'touch', button: 0, isPrimary: true, clientX: 500, clientY: 200 })
        down2.composedPath = () => [doc]
        doc.dispatchEvent(down2)

        const moveHoriz = new Event('pointermove', { cancelable: true })
        Object.assign(moveHoriz, { pointerId: 2, pointerType: 'touch', button: 0, isPrimary: true, clientX: 520, clientY: 200 })
        Object.defineProperty(moveHoriz, 'timeStamp', { value: 40 })
        doc.dispatchEvent(moveHoriz)
        assert.equal(moveHoriz.defaultPrevented, true)
        assert.equal(controller.pointer?.deferredCommit, true)

        const moveVert = new Event('pointermove', { cancelable: true })
        Object.assign(moveVert, { pointerId: 2, pointerType: 'touch', button: 0, isPrimary: true, clientX: 505, clientY: 240 })
        Object.defineProperty(moveVert, 'timeStamp', { value: 56 })
        doc.dispatchEvent(moveVert)
        assert.equal(moveVert.defaultPrevented, false)
        assert.equal(controller.pointer, undefined)
    } finally {
        controller.destroy()
    }
})

test('stale suppressedByNativeChain pointer after dropped pointerup does not block wheel or cancel explicit turn()', async () => {
    const { controller, renderer, doc, pointer, flush } = fixture()
    let cancelCount = 0
    renderer.cancelPageTurn = () => { cancelCount += 1 }
    const preparedTurns = []
    renderer.preparePageTurnSync = (direction) => {
        let resolveFinish
        const turn = {
            nativeManaged: true,
            direction,
            update() { return true },
            awaitNativeFinish() { return new Promise(resolve => { resolveFinish = resolve }) },
            resolveFinish: value => resolveFinish(value),
            cancel() { cancelCount += 1 },
        }
        preparedTurns.push(turn)
        return turn
    }

    // Touch #1 is suppressed by native chaining and its pointerup is dropped.
    pointer('pointerdown', 700, 200, { pointerId: 1, pointerType: 'touch', timeStamp: 0 }, doc)
    controller.clearDeferredSwipe({ suppressActivePointer: true })
    assert.equal(controller.pointer?.suppressedByNativeChain, true)
    cancelCount = 0

    // Explicit turn() must release the stale suppressed pointer cleanly without calling cancel().
    const turnPromise = controller.turn(1)
    assert.equal(controller.pointer, undefined)
    assert.equal(cancelCount, 0)
    assert.equal(preparedTurns.length, 1)
    preparedTurns[0].resolveFinish(true)
    await turnPromise
    await flush()

    // Repeat with another stale suppressed pointer and verify wheel input still triggers a turn.
    pointer('pointerdown', 700, 200, { pointerId: 2, pointerType: 'touch', timeStamp: 100 }, doc)
    controller.clearDeferredSwipe({ suppressActivePointer: true })
    assert.equal(controller.pointer?.suppressedByNativeChain, true)

    const wheelEvent = new Event('wheel', { cancelable: true })
    Object.assign(wheelEvent, { deltaX: 120, deltaY: 0, deltaMode: 0, ctrlKey: false, metaKey: false })
    wheelEvent.composedPath = () => [doc]
    doc.dispatchEvent(wheelEvent)
    assert.equal(wheelEvent.defaultPrevented, true)
    assert.equal(controller.pointer, undefined)
    assert.equal(preparedTurns.length, 2)
    controller.destroy()
})


test('native touch eligibility comes from the trusted iframe target and authored horizontal scroll range', () => {
    const { controller, renderer, doc, env, pointer, commitDocument, makeDocument } = fixture()
    const targets = []
    renderer.hasNativeSlideBridge = true
    renderer.reportNativeSlideTouchTarget = target => targets.push(target)
    env.performance.timeOrigin = 1_000
    const styleReads = []
    doc.defaultView = {
        getComputedStyle(element) {
            styleReads.push(element)
            return computedStyle(element)
        },
        performance: { timeOrigin: 2_000 },
    }
    const scroller = {
        nodeType: 1,
        ownerDocument: doc,
        scrollWidth: 800,
        clientWidth: 400,
        scrollLeft: 200,
        style: { overflowX: 'auto', overscrollBehaviorX: 'auto' },
    }
    const wrapper = { nodeType: 1, ownerDocument: doc }
    const input = (type, timeStamp, path = [scroller, wrapper, doc], extra = {}) => pointer(type, 500, 100, {
        timeStamp, isTrusted: true, composedPath: () => path, ...extra,
    }, doc)

    // A nested scroller well inside its range owns both swipe directions.
    input('pointerdown', 50)
    input('pointerup', 60)
    assert.deepEqual(targets, [])
    assert.deepEqual(styleReads, [scroller])

    // An uncontained edge allows a swipe away from the available scroll range.
    scroller.scrollLeft = 0
    styleReads.length = 0
    input('pointerdown', 70)
    assert.deepEqual(targets, [{ startEpochMs: 2_070, x: 500, y: 100, allowLeft: false, allowRight: true }])
    assert.deepEqual(styleReads, [scroller, wrapper])
    input('pointercancel', 90)
    assert.deepEqual(targets.at(-1), { startEpochMs: 2_070, x: 500, y: 100, allowLeft: false, allowRight: false })

    scroller.style.overscrollBehaviorX = 'contain'
    input('pointerdown', 100)
    input('pointerup', 110)
    input('pointerdown', 120, [doc], { isTrusted: false })
    input('pointerup', 130)
    assert.equal(targets.length, 2)

    // Plain chapter content permits both directions. Rebinding revokes the old target.
    input('pointerdown', 140, [doc])
    assert.deepEqual(targets.at(-1), { startEpochMs: 2_140, x: 500, y: 100, allowLeft: true, allowRight: true })
    commitDocument(makeDocument())
    assert.deepEqual(targets.at(-1), { startEpochMs: 2_140, x: 500, y: 100, allowLeft: false, allowRight: false })
    controller.destroy()
})

test('a fresh primary touch can replace a stale unclaimed touch after a dropped terminal event', () => {
    const { controller, renderer, doc, pointer } = fixture()
    const targets = []
    renderer.hasNativeSlideBridge = true
    renderer.reportNativeSlideTouchTarget = target => targets.push(target)
    doc.defaultView = { performance: { timeOrigin: 2_000 } }
    const press = (type, pointerId, timeStamp, extra = {}) => pointer(type, 600, 200, {
        pointerId, timeStamp, isTrusted: true, ...extra,
    }, doc)

    press('pointerdown', 1, 10)
    press('pointerdown', 2, 20, { pointerType: 'mouse' })
    assert.equal(controller.pointer?.id, 1)
    press('pointerdown', 3, 30, { isTrusted: false })
    assert.equal(controller.pointer?.id, 1)
    press('pointerdown', 4, 40)
    assert.equal(controller.pointer?.id, 4)
    assert.deepEqual(targets.map(({ startEpochMs, allowLeft, allowRight }) =>
        [startEpochMs, allowLeft, allowRight]), [[2_010, true, true], [2_040, true, true]])
    press('pointercancel', 1, 50)
    assert.equal(controller.pointer?.id, 4)
    press('pointerup', 4, 60)
    assert.equal(controller.pointer, undefined)
    assert.equal(targets.length, 2)
    controller.destroy()
})

test('trusted contacts reclaim the native target after WebKit drops an owned touch release', async () => {
    for (const direction of [-1, 1]) {
        const { controller, renderer, doc, pointer, flush } = fixture()
        const targets = []
        renderer.hasNativeSlideBridge = true
        renderer.reportNativeSlideTouchTarget = target => targets.push(target)
        doc.defaultView = { performance: { timeOrigin: 2_000 } }
        const start = 400
        const send = (type, x, timeStamp, pointerId = 1) => pointer(type, x, 200, {
            pointerId, timeStamp, isTrusted: true, composedPath: () => [doc],
        }, doc)

        send('pointerdown', start, 10)
        send('pointermove', start + 60 * direction, 40)
        await flush()
        assert.equal(controller.pointer?.claimed, true)

        // The native transaction can outlive the DOM release. A distinct
        // primary touch still needs eligibility, even when Safari reuses its ID.
        const finishNativeCommit = controller.beginNativeSlideCommit()
        for (const [time, id] of [[140, 1], [280, 2], [420, 2]]) {
            send('pointerdown', start, time, id)
            assert.deepEqual(targets.at(-1), {
                startEpochMs: 2_000 + time, x: start, y: 200, allowLeft: true, allowRight: true,
            })
            const move = send('pointermove', start + 80 * direction, time + 40, id)
            assert.equal(move.defaultPrevented, true)
            assert.equal(controller.pointer?.claimed, false)
            assert.equal(controller.pointer?.deferredCommit, true)
            send('pointerup', start + 80 * direction, time + 100, id)
        }
        assert.equal(controller.queuedDeferredFlickDirection, -direction)
        controller.clearDeferredSwipe()
        finishNativeCommit()
        controller.destroy()
    }
})

test('a new trusted primary touch cannot cancel an older UIKit-owned settle', () => {
    const { controller, renderer, doc, pointer } = fixture()
    const targets = []
    renderer.hasNativeSlideBridge = true
    renderer.reportNativeSlideTouchTarget = target => targets.push(target)
    doc.defaultView = { performance: { timeOrigin: 2_000 } }
    const nativeTurn = { nativeManaged: true, update() {} }
    renderer.preparePageTurnSync = () => nativeTurn
    let cancelCount = 0
    renderer.cancelPageTurn = () => { cancelCount++ }
    const send = (type, x, timeStamp) => pointer(type, x, 200, {
        timeStamp, isTrusted: true, composedPath: () => [doc],
    }, doc)

    send('pointerdown', 700, 10)
    send('pointermove', 620, 40)
    assert.equal(controller.pointer?.claimed, true)
    assert.equal(controller.prepared, nativeTurn)
    const preparationCancels = cancelCount

    // UIKit already received lift-off and started settling, but its WebKit
    // pointerup and commit dispatch have not arrived.
    send('pointerdown', 700, 140)
    assert.equal(targets.at(-1).startEpochMs, 2_140)
    assert.equal(controller.pointer?.claimed, false)
    assert.equal(controller.prepared, nativeTurn)
    assert.equal(cancelCount, preparationCancels)
    controller.destroy()
})

test('a deferred flick reversed at release yields to the authored nested scroller', () => {
    const { controller, renderer, doc, pointer } = fixture()
    renderer.navigationInFlight = true
    doc.defaultView = { getComputedStyle: computedStyle }
    const scroller = {
        nodeType: 1, ownerDocument: doc,
        scrollWidth: 800, clientWidth: 400, scrollLeft: 0,
        style: { overflowX: 'auto' },
    }
    pointer('pointerdown', 500, 100, { timeStamp: 0, composedPath: () => [scroller, doc] }, doc)
    pointer('pointermove', 550, 100, { timeStamp: 16 }, doc)
    assert.equal(controller.pointer?.deferredCommit, true)
    pointer('pointerup', 440, 100, { timeStamp: 32 }, doc)
    assert.equal(controller.queuedDeferredFlickDirection, null)
    controller.destroy()
})

test('startEpochMs anchors to Date.now via performance.now delta to resist post-sleep timeOrigin drift', () => {
    const { controller, renderer, doc, env, pointer } = fixture()
    const targets = []
    renderer.hasNativeSlideBridge = true
    renderer.reportNativeSlideTouchTarget = target => targets.push(target)
    // Simulate a device waking from sleep where timeOrigin + timeStamp (1_100)
    // permanently trails wall-clock Date.now() (50_000).
    env.Date = { now: () => 50_000 }
    doc.defaultView = {
        getComputedStyle: computedStyle,
        performance: { timeOrigin: 1_000, now: () => 120 },
    }
    pointer('pointerdown', 500, 100, {
        timeStamp: 100,
        isTrusted: true,
        composedPath: () => [doc],
    }, doc)
    assert.deepEqual(targets, [{
        startEpochMs: 49_980,
        x: 500,
        y: 100,
        allowLeft: true,
        allowRight: true,
    }])
    controller.destroy()
})

test('wheel on overflowing book endcap scrolls vertically, ignores inert forward turns, and allows backward turn', () => {
    const { controller, renderer } = fixture()
    const endcapDoc = {
        nodeType: 9,
        body: {},
        documentElement: {},
        defaultView: { getComputedStyle: computedStyle },
    }
    const endcap = Object.assign(new EventTarget(), {
        nodeType: 1,
        ownerDocument: endcapDoc,
        scrollHeight: 900,
        clientHeight: 400,
        scrollTop: 120,
        scrollWidth: 400,
        clientWidth: 400,
        scrollLeft: 0,
        style: { overflowY: 'auto', overflowX: 'hidden', overscrollBehaviorY: 'auto', touchAction: '' },
    })
    const prepared = []
    renderer.bookEndcap = { visible: true }
    renderer.preparePageTurnSync = direction => {
        const turn = { direction, update() { return true }, commit: async () => true, cancel() {} }
        prepared.push(turn)
        return turn
    }
    controller.bindEndcap(endcap)

    // Vertical scroll inside overflowing endcap belongs to the endcap, not page-turn.
    const scrollUp = new Event('wheel', { cancelable: true })
    Object.assign(scrollUp, { deltaX: 0, deltaY: -40, deltaMode: 0, ctrlKey: false, metaKey: false })
    scrollUp.composedPath = () => [endcap, endcapDoc]
    endcap.dispatchEvent(scrollUp)
    assert.equal(scrollUp.defaultPrevented, false)
    assert.equal(prepared.length, 0)

    // At the bottom of the endcap, forward wheel (delta > 0) is still inert and ignored.
    endcap.scrollTop = 500
    const forwardWheel = new Event('wheel', { cancelable: true })
    Object.assign(forwardWheel, { deltaX: 0, deltaY: 80, deltaMode: 0, ctrlKey: false, metaKey: false })
    forwardWheel.composedPath = () => [endcap, endcapDoc]
    endcap.dispatchEvent(forwardWheel)
    assert.equal(forwardWheel.defaultPrevented, false)
    assert.equal(prepared.length, 0)

    // At the top of the endcap, horizontal backward wheel (deltaX > 0 -> delta < 0) turns back.
    endcap.scrollTop = 0
    const backwardWheel = new Event('wheel', { cancelable: true })
    Object.assign(backwardWheel, { deltaX: 80, deltaY: 0, deltaMode: 0, ctrlKey: false, metaKey: false })
    backwardWheel.composedPath = () => [endcap, endcapDoc]
    endcap.dispatchEvent(backwardWheel)
    assert.equal(backwardWheel.defaultPrevented, true)
    assert.equal(prepared.length, 1)
    assert.equal(prepared[0].direction, -1)
    const progressAfterBackward = controller.progress
    assert.ok(progressAfterBackward > 0)

    // Reversing mid-drag with a smaller forward wheel (deltaX < 0 -> delta > 0) reduces backward progress.
    const partialReverseWheel = new Event('wheel', { cancelable: true })
    Object.assign(partialReverseWheel, { deltaX: -40, deltaY: 0, deltaMode: 0, ctrlKey: false, metaKey: false })
    partialReverseWheel.composedPath = () => [endcap, endcapDoc]
    endcap.dispatchEvent(partialReverseWheel)
    assert.equal(partialReverseWheel.defaultPrevented, true)
    assert.equal(prepared.length, 1)
    assert.equal(controller.direction, -1)
    assert.ok(controller.progress > 0 && controller.progress < progressAfterBackward)

    // Reversing past 0 clamps at 0 and cancels cleanly without preparing a forward turn.
    const fullReverseWheel = new Event('wheel', { cancelable: true })
    Object.assign(fullReverseWheel, { deltaX: -120, deltaY: 0, deltaMode: 0, ctrlKey: false, metaKey: false })
    fullReverseWheel.composedPath = () => [endcap, endcapDoc]
    endcap.dispatchEvent(fullReverseWheel)
    assert.equal(fullReverseWheel.defaultPrevented, true)
    assert.equal(prepared.length, 1)
    assert.equal(controller.progress, 0)
    assert.equal(controller.prepared, null)

    // Once cancelled back to 0 on the endcap, subsequent forward wheel is ignored again.
    const postCancelForward = new Event('wheel', { cancelable: true })
    Object.assign(postCancelForward, { deltaX: -80, deltaY: 0, deltaMode: 0, ctrlKey: false, metaKey: false })
    postCancelForward.composedPath = () => [endcap, endcapDoc]
    endcap.dispatchEvent(postCancelForward)
    assert.equal(postCancelForward.defaultPrevented, false)
    assert.equal(prepared.length, 1)

    controller.destroy()
})

test('bindEndcap is idempotent, manages touchAction lifecycle, and cleans up pointers on rebind', () => {
    const { controller, pointer } = fixture()
    const makeEndcap = (initialTouchAction = 'auto') => Object.assign(new EventTarget(), {
        nodeType: 1,
        style: { touchAction: initialTouchAction },
    })
    const first = makeEndcap('manipulation')
    const second = makeEndcap('')

    controller.bindEndcap(first)
    assert.equal(first.style.touchAction, 'pan-y pinch-zoom')

    // Start an unclaimed pointer on first endcap, then re-call bindEndcap(first) — must be a no-op.
    pointer('pointerdown', 400, 200, { pointerId: 11, pointerType: 'touch', timeStamp: 10 }, first)
    assert.equal(controller.pointer?.surface, first)
    controller.bindEndcap(first)
    assert.equal(controller.pointer?.surface, first)
    assert.equal(first.style.touchAction, 'pan-y pinch-zoom')

    // Rebinding to a different endcap restores the old touchAction and releases its pointer.
    controller.bindEndcap(second)
    assert.equal(first.style.touchAction, 'manipulation')
    assert.equal(second.style.touchAction, 'pan-y pinch-zoom')
    assert.equal(controller.pointer, undefined)

    // Destroying restores the bound endcap's touchAction.
    controller.destroy()
    assert.equal(second.style.touchAction, '')
})

test('turn forwards isSideButton only in preparation metadata and omits it for non-side-button turns', async () => {
    const { controller, renderer, flush, frame } = fixture()
    const preparedMeta = []
    renderer.preparePageTurnSync = (direction, meta) => {
        preparedMeta.push({ direction, meta })
        return {
            nativeManaged: true,
            direction,
            update() { return true },
            awaitNativeFinish() { return Promise.resolve(true) },
            cancel() {},
        }
    }

    const sideTurn = controller.turn(1, { ignoreIfNavigationInFlight: true, isSideButton: true })
    await flush()
    await frame()
    assert.equal(await sideTurn, true)
    assert.equal(preparedMeta.length, 1)
    assert.equal(preparedMeta[0].meta?.isSideButton, true)

    const boundaryTurn = controller.turn(1, { allowBookEndcap: false })
    await flush()
    await frame()
    assert.equal(await boundaryTurn, true)
    assert.equal(preparedMeta.length, 2)
    assert.equal('isSideButton' in (preparedMeta[1].meta ?? {}), false)

    controller.destroy()
})

test('pointerdown is ignored while a lookup popover is presented and works once cleared', () => {
    const { controller, env, pointer } = fixture()
    const attrs = new Map()
    const dataset = {}
    env.document.body = {
        dataset,
        getAttribute: name => attrs.get(name) ?? null,
    }

    dataset.mnbEbookLookupPresented = 'true'
    pointer('pointerdown', 360, 200, { pointerId: 21, pointerType: 'touch', timeStamp: 10 })
    assert.equal(controller.pointer, undefined)
    delete dataset.mnbEbookLookupPresented

    attrs.set('data-mnb-lookup-popover-presented', 'true')
    pointer('pointerdown', 360, 200, { pointerId: 22, pointerType: 'touch', timeStamp: 20 })
    assert.equal(controller.pointer, undefined)
    attrs.delete('data-mnb-lookup-popover-presented')

    pointer('pointerdown', 360, 200, { pointerId: 23, pointerType: 'touch', timeStamp: 30 })
    assert.equal(controller.pointer?.id, 23)

    controller.destroy()
})
