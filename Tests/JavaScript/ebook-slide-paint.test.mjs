import assert from 'node:assert/strict'
import test from 'node:test'
import { NativeSlidePaintGate } from '../../Sources/LakeOfFireReader/Resources/Resources/foliate-js/ebook-slide-paint.js'
import { createVisibleStatusHydrator, statusHydrationRadius } from '../../Sources/LakeOfFireReader/Resources/Resources/foliate-js/ebook-visible-status-hydration.js'

test('a late frame releases its own relocation without uncovering the next one', async () => {
    const gate = new NativeSlidePaintGate()
    const first = gate.begin()
    const waitingForFirst = gate.wait()
    let painted
    first(new Promise(resolve => { painted = resolve }))
    const second = gate.begin()
    painted()
    await waitingForFirst
    let released = false
    const waitingForSecond = gate.wait().then(() => { released = true })
    await new Promise(resolve => setImmediate(resolve))
    assert.equal(released, false)
    second()
    await waitingForSecond
    assert.equal(released, true)
})

test('native slides hydrate only the visible page without expanding the lookup payload', () => {
    const renderer = { getAttribute: () => 'slide', nativeSlideCommitActive: true }
    const nodes = Array.from({ length: 181 }, (_, id) => ({ id }))
    const center = { node: nodes[90] }
    const result = { visibleSegments: [center], preparedVisiblePayload: true }
    let visits = 0
    const calls = []
    const doc = { defaultView: {
        manabi_hydrateVisibleTrackingStatuses(items, reason, options) {
            calls.push({ items, options })
        },
    } }
    const hydrate = createVisibleStatusHydrator({
        isDocumentLike: value => value === doc,
        segmentMetadataBootstrap: () => ({}),
        orderedSegmentNodesForDocument: () => ({ nodes, indexByNode: new Map([[center.node, 90]]) }),
        prepareVisibleSegmentsResult: items => items,
        hydrationItemForSegmentNode: node => { visits++; return { node } },
        visibleTrackingSignatureForResult: (_doc, _result, parts) => parts.join('|'),
        performanceNowMs: () => 0,
        manabiTimelineMeasure() {},
    })
    const paint = requested => hydrate(doc, result, 'test', {
        adjacentSegmentCount: statusHydrationRadius(renderer, requested),
    })
    paint()
    assert.equal(visits, 0)
    assert.equal(calls[0].items, result.visibleSegments)
    assert.equal(calls[0].options.synchronous, true)
    renderer.nativeSlideCommitActive = false
    renderer.hasNativeSlideBridge = true
    paint()
    assert.equal(visits, 0, 'a native status refresh must not restore the adjacent highlight window')
    renderer.hasNativeSlideBridge = false
    paint(0)
    assert.equal(visits, 0, 'an explicit visible-only request survives the end of the commit')
    assert.equal(calls.length, 1, 'identical visible paint is reused')
    paint()
    assert.equal(visits, 180)
    assert.equal(calls[1].items.length, 181)
    assert.equal(calls[1].options.strictVisibleSegmentCount, 1)
    assert.equal(calls[1].items[0], center)
    assert.deepEqual(result.visibleSegments, [center])
    assert.equal(statusHydrationRadius({ getAttribute: () => 'scroll' }), 0)
})
