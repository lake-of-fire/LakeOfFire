import assert from 'node:assert/strict'
import test from 'node:test'

import { SectionProgress } from '../../Sources/LakeOfFireReader/Resources/Resources/foliate-js/progress.js'

const section = (size, linear = 'yes') => ({ size, linear })

test('maps exact boundaries to the following linear section', () => {
    const progress = new SectionProgress([section(100), section(100), section(200)], 10, 10)

    assert.deepEqual(progress.getSection(0), [0, 0])
    assert.deepEqual(progress.getSection(0.25), [1, 0])
    assert.deepEqual(progress.getSection(0.5), [2, 0])
    assert.deepEqual(progress.getSection(1), [2, 1])
})

test('skips repeated zero-sized and non-linear sections', () => {
    const progress = new SectionProgress([
        section(0),
        section(100),
        section(50, 'no'),
        section(0),
        section(100),
        section(0),
    ], 10, 10)

    assert.deepEqual(progress.getSection(0), [1, 0])
    assert.deepEqual(progress.getSection(0.5), [4, 0])
    assert.deepEqual(progress.getSection(1), [4, 1])
})

test('returns a deterministic neutral section for empty and all-zero spines', () => {
    const empty = new SectionProgress([], 10, 10)
    const allZero = new SectionProgress([
        section(0),
        section(-1),
        section(Number.NaN),
        section(Number.POSITIVE_INFINITY),
        section(100, 'no'),
    ], 10, 10)

    assert.deepEqual(empty.getSection(0.5), [0, 0])
    assert.deepEqual(allZero.getSection(0.5), [0, 0])
    assert.equal(empty.getProgress(0, 0).fraction, 0)
    assert.equal(allZero.getProgress(0, 0).fraction, 0)
})

test('clamps non-finite and out-of-range fractions', () => {
    const progress = new SectionProgress([section(0), section(100), section(100)], 10, 10)

    assert.deepEqual(progress.getSection(Number.NaN), [1, 0])
    assert.deepEqual(progress.getSection(Number.NEGATIVE_INFINITY), [1, 0])
    assert.deepEqual(progress.getSection(Number.POSITIVE_INFINITY), [2, 1])
    assert.deepEqual(progress.getSection(-10), [1, 0])
    assert.deepEqual(progress.getSection(10), [2, 1])
})

test('keeps forward progress and remaining time in range during overscroll', () => {
    const progress = new SectionProgress([section(100), section(100)], 10, 10)

    assert.deepEqual(progress.getProgress(1, -0.2, -0.5), {
        fraction: 0.5,
        section: { current: 1, total: 2 },
        location: { current: 10, next: 10, total: 20 },
        time: { section: 10, total: 10 },
    })
    assert.deepEqual(progress.getProgress(1, 1.2, 0.25), {
        fraction: 1,
        section: { current: 1, total: 2 },
        location: { current: 20, next: 20, total: 20 },
        time: { section: 0, total: 0 },
    })
})

test('page extent advances progress only within the reported section', () => {
    const progress = new SectionProgress([section(100), section(100)], 10, 10)

    assert.deepEqual(progress.getProgress(0, 0.5, 0.25), {
        fraction: 0.375,
        section: { current: 0, total: 2 },
        location: { current: 5, next: 7, total: 20 },
        time: { section: 5, total: 15 },
    })
    assert.deepEqual(progress.getProgress(0, 0.75, 0.5), {
        fraction: 0.5,
        section: { current: 0, total: 2 },
        location: { current: 7, next: 10, total: 20 },
        time: { section: 2.5, total: 12.5 },
    })
})

test('does not derive progress from non-finite geometry', () => {
    const progress = new SectionProgress([section(100)], 10, 10)

    for (const value of [Number.NaN, Number.NEGATIVE_INFINITY, Number.POSITIVE_INFINITY]) {
        assert.equal(progress.getProgress(0, value, 0.25), null)
        assert.equal(progress.getProgress(0, 0.25, value), null)
    }
    assert.equal(progress.getProgress(0, 0.25).fraction, 0.25)
})

test('does not derive progress for an invalid section index', () => {
    const progress = new SectionProgress([section(100), section(0)], 10, 10)

    for (const index of [-1, 2, 0.5, '1', undefined, Number.NaN, Number.POSITIVE_INFINITY]) {
        assert.equal(progress.getProgress(index, 0.25), null)
    }
    assert.equal(progress.getProgress(0, 0.25).fraction, 0.25)
    assert.deepEqual(progress.getProgress(1, 0.25).section, { current: 1, total: 2 })
})

test('round trips monotonic progress across positive sections', () => {
    const progress = new SectionProgress([
        section(75),
        section(0),
        section(125),
        section(300),
    ], 10, 10)
    const samples = [
        [0, 0.2],
        [0, 0.8],
        [2, 0.25],
        [2, 0.75],
        [3, 0.1],
        [3, 0.9],
    ]

    let previousFraction = -1
    for (const [index, fractionInSection] of samples) {
        const fraction = progress.getProgress(index, fractionInSection).fraction
        assert.ok(fraction > previousFraction)
        previousFraction = fraction
        const [resolvedIndex, resolvedFraction] = progress.getSection(fraction)
        assert.equal(resolvedIndex, index)
        assert.ok(Math.abs(resolvedFraction - fractionInSection) < 1e-12)
    }
})

test('the last page reaches the exact end location even with fractional page sizes', () => {
    const progress = new SectionProgress([section(15000)], 1500, 1600)
    for (const pages of [9, 13, 21]) {
        const result = progress.getProgress(0, (pages - 1) / pages, 1 / pages)
        assert.equal(result.fraction, 1)
        assert.equal(result.location.next, result.location.total)
    }
})

test('a two-page spread measures through its last visible section and anchors the selected one', () => {
    const progress = new SectionProgress([section(100), section(400, 'no'), section(200), section(100)], 10, 10)
    const spread = progress.getProgress(0, 0, 1, 2)
    assert.equal(spread.fraction, 0.75)
    assert.equal(spread.section.current, 0)
    assert.deepEqual(spread.location, { current: 0, next: 30, total: 40 })
    assert.equal(progress.getProgress(2, 0, 1, 3).fraction, 1)
    assert.equal(progress.getProgress(2, 0, 1, 0).fraction, 0.75)
    assert.equal(progress.getProgress(0, 0, 1, 99).fraction, 0.25)
})

test('a page extending past its section never advances into the next chapter or past the book', () => {
    const progress = new SectionProgress([section(100), section(100)], 10, 10)
    const first = progress.getProgress(0, 0.9, 0.25)
    assert.equal(first.fraction, 0.5)
    assert.deepEqual(first.location, { current: 9, next: 10, total: 20 })
    const last = progress.getProgress(1, 1, 0.25)
    assert.equal(last.fraction, 1)
    assert.deepEqual(last.location, { current: 20, next: 20, total: 20 })
})

test('invalid relocation metrics keep locations and remaining time within the section', () => {
    const progress = new SectionProgress([section(100), section(100)], 10, 10)
    for (const fraction of [undefined, NaN, -Infinity, Infinity])
        assert.equal(progress.getProgress(1, fraction), null)
    assert.deepEqual(progress.getProgress(1, -0.1), progress.getProgress(1, 0))
    assert.deepEqual(progress.getProgress(1, 1.2), progress.getProgress(1, 1))
    assert.deepEqual(progress.getProgress(0, 0.5, -0.1), progress.getProgress(0, 0.5))
})

test('progress at exact intermediate locations does not round down a full location', () => {
    for (const pages of [7, 9, 10, 17, 29]) {
        const progress = new SectionProgress([section(pages * 1500)], 1500, 1600)
        for (let page = 0; page < pages; page++) {
            const { location } = progress.getProgress(0, page / pages, 1 / pages)
            assert.deepEqual(location, { current: page, next: page + 1, total: pages })
        }
    }
})
