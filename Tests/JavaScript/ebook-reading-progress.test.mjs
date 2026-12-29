import assert from 'node:assert/strict'
import test from 'node:test'

import { ebookProgressFractionForRelocate, isForwardEbookPageTurn } from '../../Sources/LakeOfFireReader/Resources/Resources/foliate-js/ebook-reading-progress.js'

test('persists the exact relocate fraction instead of rounded display progress', () => {
    assert.equal(ebookProgressFractionForRelocate({
        relocateFraction: 0.42,
        authoritativeFraction: 0.012963,
    }), 0.42)
})

test('falls back to authoritative progress and clamps the storage domain', () => {
    assert.equal(ebookProgressFractionForRelocate({
        relocateFraction: Number.NaN,
        authoritativeFraction: 0.25,
    }), 0.25)
    assert.equal(ebookProgressFractionForRelocate({
        relocateFraction: -0.2,
        authoritativeFraction: 0.5,
    }), 0)
    assert.equal(ebookProgressFractionForRelocate({
        relocateFraction: 1.2,
        authoritativeFraction: 0.5,
    }), 1)
})

test('forward page turns include adjacent chapters and exclude jumps and restores', () => {
    for (const reason of ['page', 'navigation']) {
        assert.equal(isForwardEbookPageTurn({ reason, pageTurnDirection: 'forward' }), true)
        assert.equal(isForwardEbookPageTurn({ reason, pageTurnDirection: 'backward' }), false)
        assert.equal(isForwardEbookPageTurn({ reason }), false)
    }
    assert.equal(isForwardEbookPageTurn({ reason: 'anchor', pageTurnDirection: 'forward' }), false)
    assert.equal(isForwardEbookPageTurn(null), false)
})
