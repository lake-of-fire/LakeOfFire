import assert from 'node:assert/strict'
import test from 'node:test'
import {
    edgeRubberBandOffset,
    LayeredPageTurnController,
    pageTurnDirectionForSpine,
    settleDurationMs,
    settleProgress,
    shouldCommitSlideDrag,
    slideGeometry,
    wheelPageDistance,
} from '../../Sources/LakeOfFireReader/Resources/Resources/foliate-js/layered-page-turn.js'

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
    async function frame(ms = 220) {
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
        const { timeStamp, ...rest } = extra
        Object.assign(event, { pointerId: 1, pointerType: 'touch', button: 0, isPrimary: true,
            clientX: x, clientY: y, ...rest })
        if (timeStamp !== undefined) Object.defineProperty(event, 'timeStamp', { value: timeStamp })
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
            const ltr = slideGeometry(progress, direction, 'ltr', 800)
            const rtl = slideGeometry(progress, direction, 'rtl', 800)
            assert.equal(rtl.currentX, -ltr.currentX)
            assert.equal(rtl.neighborX, -ltr.neighborX)
            assert.equal(ltr.currentShade, direction < 0 ? .24 * progress : 0)
            assert.equal(ltr.neighborShade, direction > 0 ? .24 * (1 - progress) : 0)
        }
    }
    assert.equal(slideGeometry(.5, 1, 'ltr', 800).neighborX, 60)
    assert.equal(slideGeometry(.5, -1, 'ltr', 800).currentX, 60)
    assert.equal(slideGeometry(NaN, 1, 'ltr', 800).progress, 0)
    assert.equal(slideGeometry(2, 1, 'ltr', 800).progress, 1)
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
        assert.equal(f.touch('touchmove', [[4, 104, 0]]).defaultPrevented, false)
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
    await flick.frame(220)
    assert.equal(flick.turns[0].commits.length, 1)
    flick.controller.destroy()

    // Held 20% drag cancels (pause > 90ms zeroes velocity)
    const held = fixture()
    held.pointer('pointerdown', 600, 0, { timeStamp: 100 })
    held.pointer('pointermove', 440, 0, { timeStamp: 145 })
    await held.flush()
    held.pointer('pointerup', 440, 0, { timeStamp: 300 })
    await held.flush()
    await held.frame(220)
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
    await reverse.frame(220)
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
    await rested.frame(220)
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
    await highRefresh.frame(220)
    assert.equal(highRefresh.turns[0].commits.length, 1)
    highRefresh.controller.destroy()

    // Held drag with 1px lift-off jitter after a 150ms pause still cancels
    const jitteredHold = fixture()
    jitteredHold.pointer('pointerdown', 600, 0, { timeStamp: 100 })
    jitteredHold.pointer('pointermove', 440, 0, { timeStamp: 140 })
    await jitteredHold.flush()
    jitteredHold.pointer('pointerup', 439, 0, { timeStamp: 290 })
    await jitteredHold.flush()
    await jitteredHold.frame(220)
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
    await f.frame(220)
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
        await f.frame(220)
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
    await f.frame(220)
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
    await f.frame(220)
    assert.equal(syncTurns[0].commits.length, 1)
    f.controller.destroy()
})

test('settleProgress is monotonic, velocity-aware, and overshoot-free', () => {
    for (const [start, end, velocity] of [
        [0.2, 1, 0],
        [0.2, 1, 0.004],
        [0.6, 1, -0.001],
        [0.4, 0, -0.003],
        [0.4, 0, 0],
    ]) {
        assert.equal(settleProgress(0, start, end, velocity, 180), start)
        assert.equal(settleProgress(1, start, end, velocity, 180), end)
        let prev = start
        const increasing = end >= start
        for (let step = 1; step <= 20; step += 1) {
            const val = settleProgress(step / 20, start, end, velocity, 180)
            if (increasing) {
                assert.ok(val >= prev - 1e-12 && val <= end + 1e-12)
            } else {
                assert.ok(val <= prev + 1e-12 && val >= end - 1e-12)
            }
            prev = val
        }
    }
})
