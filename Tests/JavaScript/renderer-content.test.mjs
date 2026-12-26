import assert from 'node:assert/strict'
import test from 'node:test'

import {
    activeRendererContentsForLookup,
    getCurrentRendererDocument,
    getPrimaryRendererContent,
    getPrimaryRendererContentIndex,
    getPrimaryRendererDocument,
    isHTMLImageSettled,
    visibleHTMLImageResourceKey,
} from '../../Sources/LakeOfFireReader/Resources/Resources/foliate-js/renderer-content.js'

const content = index => ({ index, doc: { URL: `ebook://book/${index}.xhtml` } })

test('currentIndex selects the visible fixed-layout document instead of DOM order', () => {
    const renderer = {
        currentIndex: 1,
        getContents: () => [content(0), content(1)],
    }
    assert.equal(getPrimaryRendererContent(renderer)?.index, 1)
    assert.equal(getPrimaryRendererContentIndex(renderer), 1)
    assert.deepEqual(activeRendererContentsForLookup(renderer).map(item => item.index), [1])
})

test('displayedIndex wins while a pending navigation index still names a stale frame', () => {
    const stale = content(0)
    const displayed = { ...content(1), isDisplayed: true }
    const renderer = {
        currentIndex: 0,
        displayedIndex: 1,
        getContents: () => [stale, displayed],
    }

    assert.equal(getPrimaryRendererContent(renderer), displayed)
    assert.equal(getPrimaryRendererContentIndex(renderer), 1)
    assert.deepEqual(activeRendererContentsForLookup(renderer), [displayed])
    assert.equal(getCurrentRendererDocument(renderer, stale.doc), null)
})

test('explicitly non-displayed contents never become fallback lookup documents', () => {
    const staged = { ...content(3), isDisplayed: false }
    const renderer = { getContents: () => [staged] }

    assert.equal(getPrimaryRendererContent(renderer), null)
    assert.equal(getPrimaryRendererContentIndex(renderer), null)
    assert.deepEqual(activeRendererContentsForLookup(renderer), [])
})

test('declared currentIndex never falls back to a stale first document', () => {
    const renderer = {
        currentIndex: 2,
        getContents: () => [content(0), content(1)],
    }
    assert.equal(getPrimaryRendererContent(renderer), null)
    assert.deepEqual(activeRendererContentsForLookup(renderer), [])
})

test('renderers without currentIndex retain first-content compatibility', () => {
    const renderer = { getContents: () => [content(3), content(4)] }
    assert.equal(getPrimaryRendererContent(renderer)?.index, 3)
    assert.equal(getPrimaryRendererContentIndex(renderer), 3)
    assert.deepEqual(activeRendererContentsForLookup(renderer).map(item => item.index), [3])
})

test('invalid or throwing currentIndex access does not hide otherwise usable content', () => {
    const invalidRenderer = {
        currentIndex: Number.NaN,
        getContents: () => [content(5)],
    }
    assert.equal(getPrimaryRendererContent(invalidRenderer)?.index, 5)
    assert.equal(getPrimaryRendererContentIndex(invalidRenderer), 5)

    const fractionalRenderer = {
        currentIndex: 5.5,
        getContents: () => [content(5)],
    }
    assert.equal(getPrimaryRendererContent(fractionalRenderer)?.index, 5)
    assert.equal(getPrimaryRendererContentIndex(fractionalRenderer), 5)

    const throwingRenderer = {
        get currentIndex() { throw new Error('unavailable') },
        getContents: () => [content(6)],
    }
    assert.equal(getPrimaryRendererContent(throwingRenderer)?.index, 6)
    assert.equal(getPrimaryRendererContentIndex(throwingRenderer), 6)
})


test('authoritative currentIndex excludes unindexed auxiliary or stale frame contents', () => {
    const unindexed = { doc: { URL: 'ebook://book/auxiliary.xhtml' } }
    const renderer = {
        currentIndex: 8,
        getContents: () => [unindexed, content(8), content(7)],
    }
    assert.equal(getPrimaryRendererContent(renderer)?.index, 8)
    assert.deepEqual(activeRendererContentsForLookup(renderer).map(item => item.index), [8])
})

test('an explicit document is accepted only while it remains the renderer primary document', () => {
    const left = content(10)
    const right = content(11)
    const renderer = {
        currentIndex: 11,
        getContents: () => [left, right],
    }

    assert.equal(getPrimaryRendererDocument(renderer), right.doc)
    assert.equal(getCurrentRendererDocument(renderer, right.doc), right.doc)
    assert.equal(getCurrentRendererDocument(renderer, left.doc), null)
    assert.equal(getCurrentRendererDocument(renderer), right.doc)
})


test('responsive HTML image settlement uses the live candidate rather than an event', () => {
    const image = {
        complete: false,
        naturalWidth: 160,
        currentSrc: 'ebook://entry/replacement.png',
        hasAttribute: () => false,
    }
    assert.equal(isHTMLImageSettled(image), false)
    image.complete = true
    assert.equal(isHTMLImageSettled(image), true)
    image.naturalWidth = 0
    assert.equal(isHTMLImageSettled(image), true, 'a failed selected candidate can show recovery')
    image.currentSrc = ''
    assert.equal(isHTMLImageSettled(image), false, 'a source-less responsive placeholder is still pending')
})

test('picture resource identity includes source rules and the candidate selected by the browser', () => {
    const sourceAttributes = new Map([
        ['media', '(min-width: 600px)'], ['type', 'image/webp'], ['srcset', 'wide.webp 2x'],
    ])
    const source = { localName: 'source', getAttribute: key => sourceAttributes.get(key) ?? null }
    const attributes = new Map([['src', 'fallback.png'], ['sizes', '100vw']])
    const image = { currentSrc: 'ebook://entry/wide.webp', getAttribute: key => attributes.get(key) ?? null }
    image.parentElement = { localName: 'picture', children: [source, image] }

    const previous = visibleHTMLImageResourceKey(image)
    sourceAttributes.set('media', '(min-width: 900px)')
    assert.notEqual(visibleHTMLImageResourceKey(image), previous)
    sourceAttributes.set('media', '(min-width: 600px)')
    attributes.set('sizes', '50vw')
    assert.notEqual(visibleHTMLImageResourceKey(image), previous)
    attributes.set('sizes', '100vw')
    image.currentSrc = 'ebook://entry/fallback.png'
    assert.notEqual(visibleHTMLImageResourceKey(image), previous)
})
