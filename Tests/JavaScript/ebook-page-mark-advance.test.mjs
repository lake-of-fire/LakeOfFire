import assert from 'node:assert/strict'
import test from 'node:test'
import { PageMarkAdvance } from '../../Sources/LakeOfFireReader/Resources/Resources/foliate-js/ebook-page-mark-advance.js'

const flush = () => new Promise(resolve => setImmediate(resolve))
function fixture() {
    const advance = new PageMarkAdvance()
    const events = []
    let publication = { status: 'covered' }
    function start(id, options = {}) {
        let animate
        advance.start({
            schedule: callback => { animate = callback; return id },
            clearTimer: () => {},
            isCurrent: () => true,
            publication: () => publication,
            coverage: sample => sample.status,
            input: () => null,
            sample: async () => true,
            render: () => events.push('render ' + id),
            move: () => events.push('move ' + id),
            ...options,
        })
        return animate
    }
    function publish(status) {
        publication = { status }
        advance.reconsider()
    }
    return { advance, events, start, publish }
}

test('a new publication during measurement resamples before handing off once', async () => {
    const f = fixture()
    let release
    let samples = 0
    f.start(1, { sample: () => ++samples === 1 ? new Promise(resolve => { release = resolve }) : true })()
    f.publish('covered')
    assert.equal(samples, 1, 'Only one origin measurement at a time')
    release(true)
    await flush()
    assert.equal(samples, 2)
    assert.deepEqual(f.events, ['render 1', 'move 1'])
    assert.equal(f.advance.pending, null)
})

test('withdrawal while waiting for a slide is terminal even if coverage returns', async () => {
    const f = fixture()
    let release
    const input = new Promise(resolve => { release = resolve })
    f.start(1, { input: () => input })()
    f.publish('withdrawn')
    f.publish('covered')
    release(true)
    await flush()
    assert.equal(f.advance.pending, null)
    assert.deepEqual(f.events, [])
})

test('a rejected old sample cannot cancel a later page action', async () => {
    const f = fixture()
    let reject
    f.start(1, { sample: () => new Promise((_, fail) => { reject = fail }) })()
    const animate = f.start(2)
    reject(new Error('page left'))
    await flush()
    animate()
    await flush()
    assert.deepEqual(f.events, ['render 2', 'move 2'])
})

test('disposing a timer cannot overwrite a reentrant successor', async () => {
    const f = fixture()
    let successor
    f.start(1, { clearTimer: () => { successor = f.start(3) } })
    const interrupted = f.start(2)
    interrupted?.()
    successor()
    await flush()
    assert.deepEqual(f.events, ['render 3', 'move 3'])
})

test('a changed Undo appearance requires a fresh paint before the slide', async () => {
    const f = fixture()
    const paints = []
    let appearance = 'undoable'
    f.start(1, {
        render: () => appearance,
        waitForPaint: () => new Promise(resolve => paints.push(resolve)),
    })
    await flush()
    appearance = 'read'
    f.publish('covered')
    paints.shift()()
    await flush()
    assert.deepEqual(f.events, [])
    assert.equal(paints.length, 1)
    paints.shift()()
    await flush()
    assert.deepEqual(f.events, ['move 1'])
})
