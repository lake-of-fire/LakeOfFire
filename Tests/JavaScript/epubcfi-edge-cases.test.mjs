import test from 'node:test'
import assert from 'node:assert/strict'
import * as CFI from '../../Sources/LakeOfFireReader/Resources/Resources/foliate-js/epubcfi.js'
import { Overlayer } from '../../Sources/LakeOfFireReader/Resources/Resources/foliate-js/overlayer.js'

function makeNode({ nodeType, localName = '', nodeValue = '', id = '', childNodes = [], ownerDocument = null }) {
    const node = {
        nodeType,
        localName,
        nodeValue,
        id,
        childNodes,
        parentNode: null,
        ownerDocument,
        get firstChild() { return this.childNodes[0] ?? null },
        get lastChild() { return this.childNodes[this.childNodes.length - 1] ?? null },
    }
    for (const child of childNodes) {
        child.parentNode = node
    }
    return node
}

function makeDocument(bodyChildren) {
    const ranges = []
    const doc = {
        getElementById() { return null },
        createRange() {
            const range = {
                startContainer: null,
                startOffset: null,
                endContainer: null,
                endOffset: null,
                setStart(node, offset) { this.startContainer = node; this.startOffset = offset },
                setEnd(node, offset) { this.endContainer = node; this.endOffset = offset },
                setStartBefore(node) { this.startBefore = node },
                setStartAfter(node) { this.startAfter = node },
                setEndBefore(node) { this.endBefore = node },
                setEndAfter(node) { this.endAfter = node },
            }
            ranges.push(range)
            return range
        },
        documentElement: null,
    }
    const attachDoc = (node) => {
        node.ownerDocument = doc
        for (const child of node.childNodes) attachDoc(child)
    }
    const body = makeNode({ nodeType: 1, localName: 'body', childNodes: bodyChildren })
    const html = makeNode({ nodeType: 1, localName: 'html', childNodes: [body] })
    attachDoc(html)
    doc.documentElement = html
    return doc
}

test('epubcfi.toRange skips reader-sentinel without mutating const index', () => {
    const text = makeNode({ nodeType: 3, nodeValue: 'こんにちは' })
    const p = makeNode({ nodeType: 1, localName: 'p', childNodes: [text] })
    const sentinel = makeNode({ nodeType: 1, localName: 'reader-sentinel', id: 'reader-sentinel-0' })
    const doc = makeDocument([sentinel, p])

    // /2 = body (index 2 in indexed children), /2 = first element child of body (sentinel -> skips to p), /1:2 = text offset 2
    const parsed = CFI.parse('epubcfi(/2/2/1:2)')
    const range = CFI.toRange(doc, parsed)
    assert.ok(range, 'Expected range after skipping reader-sentinel')
    assert.equal(range.startContainer, text)
    assert.equal(range.startOffset, 2)
})

test('Japanese spacing markers preserve text offsets and subsequent element CFIs', () => {
    const left = makeNode({ nodeType: 3, nodeValue: '朝。' })
    const right = makeNode({ nodeType: 3, nodeValue: '」次の朝' })
    const marker = makeNode({ nodeType: 1, localName: 'mnb-kern' })
    const word = makeNode({ nodeType: 1, localName: 'm-m' })
    const p = makeNode({ nodeType: 1, localName: 'p', childNodes: [left, marker, right, word] })
    const doc = makeDocument([p])
    const saved = 'epubcfi(/2/2/1:3)'
    const range = CFI.toRange(doc, CFI.parse(saved))
    assert.equal(range.startContainer, right)
    assert.equal(range.startOffset, 1)
    assert.equal(CFI.fromRange({ ...range, collapsed: true }), saved)
    assert.equal(CFI.toRange(doc, CFI.parse('epubcfi(/2/2/2)')).startContainer, word)
})

test('epubcfi.toRange clamps overflowing text offset instead of throwing', () => {
    const text = makeNode({ nodeType: 3, nodeValue: '猫' })
    const p = makeNode({ nodeType: 1, localName: 'p', childNodes: [text] })
    const doc = makeDocument([p])

    const parsed = CFI.parse('epubcfi(/2/2/1:99)')
    const range = CFI.toRange(doc, parsed)
    assert.ok(range, 'Expected clamped range for overflowing offset')
    assert.equal(range.startContainer, text)
    assert.equal(range.startOffset, 1)
})

test('epubcfi.toRange returns null cleanly when step index is out of bounds', () => {
    const p = makeNode({ nodeType: 1, localName: 'p', childNodes: [] })
    const doc = makeDocument([p])

    const parsed = CFI.parse('epubcfi(/2/98/2/1:0)')
    const range = CFI.toRange(doc, parsed)
    assert.equal(range, null)
})

test('epubcfi.fromRange handles ranges anchored directly on documentElement without throwing', () => {
    const svgRoot = makeNode({ nodeType: 1, localName: 'svg', childNodes: [] })
    const doc = { nodeType: 9, documentElement: svgRoot, childNodes: [svgRoot], body: null }
    svgRoot.ownerDocument = doc
    svgRoot.parentNode = doc

    const cfi = CFI.fromRange({
        startContainer: svgRoot,
        startOffset: 0,
        endContainer: svgRoot,
        endOffset: 0,
        collapsed: true,
    })
    assert.equal(typeof cfi, 'string')
})

test('epubcfi.toRange returns null cleanly when local step array is empty', () => {
    const p = makeNode({ nodeType: 1, localName: 'p', childNodes: [] })
    const doc = makeDocument([p])

    assert.equal(CFI.toRange(doc, [[]]), null)
})

test('epubcfi.compare strictly orders offset CFIs after offset-less CFIs on the same step', () => {
    const base = 'epubcfi(/6/4!/4/2/1)'
    const zeroOffset = 'epubcfi(/6/4!/4/2/1:0)'
    const tenOffset = 'epubcfi(/6/4!/4/2/1:10)'
    assert.equal(CFI.compare(base, base), 0)
    assert.equal(CFI.compare(tenOffset, base), 1)
    assert.equal(CFI.compare(base, tenOffset), -1)
    assert.equal(CFI.compare(zeroOffset, base), 1)
    assert.equal(CFI.compare(base, zeroOffset), -1)
    assert.equal(CFI.compare(tenOffset, zeroOffset), 1)
})

test('epubcfi.toElement resolves string and parsed CFIs and returns null when missing', () => {
    const p = makeNode({ nodeType: 1, localName: 'p', childNodes: [] })
    const doc = makeDocument([p])

    assert.equal(CFI.toElement(doc, 'epubcfi(/2/2)'), p)
    assert.equal(CFI.toElement(doc, CFI.parse('epubcfi(/2/2)')), p)
    assert.equal(CFI.toElement(doc, 'epubcfi(/2/98)'), null)
})

test('epubcfi.toRange resolves offset-less text chunk CFI to offset 0 of first text node', () => {
    const t1 = makeNode({ nodeType: 3, nodeValue: 'abc' })
    const t2 = makeNode({ nodeType: 3, nodeValue: 'def' })
    const p = makeNode({ nodeType: 1, localName: 'p', childNodes: [t1, t2] })
    const doc = makeDocument([p])

    const range = CFI.toRange(doc, CFI.parse('epubcfi(/2/2/1)'))
    assert.ok(range)
    assert.equal(range.startContainer, t1)
    assert.equal(range.startOffset, 0)
    assert.equal(range.endContainer, t1)
    assert.equal(range.endOffset, 0)

    // Negative finite offsets must clamp to 0 instead of returning a negative Range offset.
    const parsedNegative = CFI.parse('epubcfi(/2/2/1:0)')
    parsedNegative[0][parsedNegative[0].length - 1].offset = -5
    const clampedRange = CFI.toRange(doc, parsedNegative)
    assert.ok(clampedRange)
    assert.equal(clampedRange.startContainer, t1)
    assert.equal(clampedRange.startOffset, 0)
    assert.equal(clampedRange.endContainer, t1)
    assert.equal(clampedRange.endOffset, 0)
})

test('a saved highlight follows a paragraph ID when an earlier paragraph is inserted', () => {
    const makeParagraph = (id, nodeValue) => makeNode({
        nodeType: 1, localName: 'p', id, childNodes: [makeNode({ nodeType: 3, nodeValue })],
    })
    const original = makeParagraph('chapter,2', '日本語の本')
    makeDocument([makeParagraph('intro', '最初の段落'), original])
    const saved = CFI.fromRange({
        startContainer: original.firstChild, startOffset: 0,
        endContainer: original.firstChild, endOffset: 3, collapsed: false,
    })
    const target = makeParagraph('chapter,2', '日本語の本')
    const doc = makeDocument([makeParagraph('added', '前書き'), makeParagraph('intro', '最初の段落'), target])
    doc.getElementById = id => id === target.id ? target : null
    const restored = CFI.toRange(doc, CFI.parse(saved))
    assert.equal(restored.startContainer, target.firstChild)
    assert.equal(restored.endContainer, target.firstChild)
    assert.equal(restored.startContainer.nodeValue.slice(restored.startOffset, restored.endOffset), '日本語')
})

test('a missing ID assertion still permits positional recovery', () => {
    const text = makeNode({ nodeType: 3, nodeValue: '本' })
    const doc = makeDocument([makeNode({ nodeType: 1, localName: 'p', childNodes: [text] })])
    const range = CFI.toRange(doc, CFI.parse('epubcfi(/2/2[renamed]/1:1)'))
    assert.equal(range.startContainer, text)
    assert.equal(range.startOffset, 1)
})

test('restoring into an empty or marker-only paragraph returns no stale text range', () => {
    for (const children of [[], [makeNode({ nodeType: 1, localName: 'mnb-kern' })],
        [makeNode({ nodeType: 1, localName: 'reader-sentinel' })], [makeNode({ nodeType: 8 })]]) {
        const p = makeNode({ nodeType: 1, localName: 'p', childNodes: children })
        const doc = makeDocument([p])
        assert.equal(CFI.toRange(doc, CFI.parse('epubcfi(/2/2/1:3)')), null)
        assert.equal(CFI.toRange(doc, CFI.parse('epubcfi(/2/2/2/1:0)')), null)
        assert.equal(CFI.toElement(doc, 'epubcfi(/2/2/4)'), null)
        assert.equal(CFI.toElement(doc, 'epubcfi(/2/2)'), p)
    }
})

test('CDATA offsets round trip across a mixed text chunk and clamp at its end', () => {
    const prefix = makeNode({ nodeType: 3, nodeValue: '序' })
    const data = makeNode({ nodeType: 4, nodeValue: '🐈日本語' })
    const doc = makeDocument([makeNode({ nodeType: 1, localName: 'p', childNodes: [prefix, data] })])
    const saved = CFI.fromRange({
        startContainer: data, startOffset: 2, endContainer: data, endOffset: 5, collapsed: false,
    })
    const restored = CFI.toRange(doc, CFI.parse(saved))
    assert.equal(restored.startContainer, data)
    assert.equal(restored.endContainer, data)
    assert.equal(data.nodeValue.slice(restored.startOffset, restored.endOffset), '日本語')
    const overflow = CFI.toRange(doc, CFI.parse('epubcfi(/2/2/1:99)'))
    assert.equal(overflow.startOffset, data.nodeValue.length)
})

test('a duplicate publisher ID does not displace an already matching paragraph', () => {
    const paragraphs = ['最初', '二番目'].map(nodeValue => makeNode({
        nodeType: 1, localName: 'p', id: 'repeated',
        childNodes: [makeNode({ nodeType: 3, nodeValue })],
    }))
    const doc = makeDocument(paragraphs)
    doc.getElementById = id => paragraphs.find(p => p.id === id)
    const text = paragraphs[1].firstChild
    const saved = CFI.fromRange({ startContainer: text, startOffset: 1, collapsed: true })
    const restored = CFI.toRange(doc, CFI.parse(saved))
    assert.equal(restored.startContainer, text)
    assert.equal(restored.startOffset, 1)
})

test('a saved highlight follows a shifted paragraph with a repeated ID within its section', () => {
    const paragraph = (id, nodeValue) => makeNode({
        nodeType: 1, localName: 'p', id, childNodes: [makeNode({ nodeType: 3, nodeValue })],
    })
    const section = (id, ...childNodes) => makeNode({ nodeType: 1, localName: 'section', id, childNodes })
    const original = paragraph('intro', '日本語の本')
    makeDocument([section('first', paragraph('intro', '最初の段落')), section('second', original)])
    const saved = CFI.fromRange({
        startContainer: original.firstChild, startOffset: 0,
        endContainer: original.firstChild, endOffset: 3, collapsed: false,
    })

    const first = paragraph('intro', '最初の段落')
    const target = paragraph('intro', '日本語の本')
    const doc = makeDocument([
        section('first', first),
        section('second', paragraph('new', '追加の段落'), target),
    ])
    doc.getElementById = id => id === first.id ? first : null
    const restored = CFI.toRange(doc, CFI.parse(saved))
    assert.equal(restored.startContainer, target.firstChild)
    assert.equal(restored.endContainer, target.firstChild)
    assert.equal(target.firstChild.nodeValue.slice(restored.startOffset, restored.endOffset), '日本語')
})

test('a surviving descendant ID can recover a path whose parent no longer exists', () => {
    const text = makeNode({ nodeType: 3, nodeValue: '章' })
    const target = makeNode({ nodeType: 1, localName: 'p', id: 'chapter', childNodes: [text] })
    const doc = makeDocument([target])
    doc.getElementById = id => id === target.id ? target : null
    const restored = CFI.toRange(doc, CFI.parse('epubcfi(/2/8/2[chapter]/1:1)'))
    assert.equal(restored.startContainer, text)
    assert.equal(restored.startOffset, 1)
})

test('epubcfi.toRange handles shifted range CFIs without ! indirection and empty shifted base CFIs', () => {
    const text = makeNode({ nodeType: 3, nodeValue: 'こんにちは' })
    const p = makeNode({ nodeType: 1, localName: 'p', childNodes: [text] })
    const doc = makeDocument([p])

    // Simulate view.js resolveCFI shifting the fake spine step off a range CFI with no `!`.
    const rangeParts = CFI.parse('epubcfi(/6/4,/2/2/1:1,/2/2/1:4)')
    assert.equal(CFI.fake.toIndex(rangeParts.parent.shift()), 1)
    assert.equal(rangeParts.parent.length, 0)
    const range = CFI.toRange(doc, rangeParts)
    assert.ok(range)
    assert.equal(range.startContainer, text)
    assert.equal(range.startOffset, 1)
    assert.equal(range.endContainer, text)
    assert.equal(range.endOffset, 4)

    // Simulate view.js resolveCFI shifting the only step off a base fake CFI.
    const baseParts = CFI.parse('epubcfi(/6/4)')
    assert.equal(CFI.fake.toIndex(baseParts.shift()), 1)
    assert.equal(CFI.toRange(doc, baseParts), null)
    assert.equal(CFI.toRange(doc, null), null)
    assert.equal(CFI.toRange(doc, undefined), null)
})

test('epubcfi.fromElements returns empty array for empty input', () => {
    assert.deepEqual(CFI.fromElements([]), [])
})

test('Overlayer.copyImage returns an empty SVG group when rects is empty', () => {
    const originalDocument = globalThis.document
    globalThis.document = {
        createElementNS(ns, tag) {
            return { ns, tag, attrs: {}, setAttribute(k, v) { this.attrs[k] = v } }
        },
    }
    try {
        const el = Overlayer.copyImage([], { src: 'image.png' })
        assert.equal(el.tag, 'g')
    } finally {
        globalThis.document = originalDocument
    }
})

test('epubcfi.parse ignores leading qualifier tokens without a step', () => {
    for (const cfi of ['epubcfi(:0)', 'epubcfi([id])', 'epubcfi(@0:0)', 'epubcfi(~1)', 'epubcfi(/6/4;s=b)']) {
        assert.doesNotThrow(() => CFI.parse(cfi), cfi)
    }
    assert.deepEqual(CFI.parse('epubcfi(:0)'), [[]])
    assert.deepEqual(CFI.parse('epubcfi([id])'), [[]])
    assert.deepEqual(CFI.parse('epubcfi(@0:0)'), [[]])
})

test('epubcfi.fromRange keeps offset 0 in start/end rather than pushing into parent', () => {
    const text = makeNode({ nodeType: 3, nodeValue: 'abcdef' })
    makeDocument([makeNode({ nodeType: 1, localName: 'p', childNodes: [text] })])

    const zeroToZero = CFI.fromRange({
        startContainer: text,
        startOffset: 0,
        endContainer: text,
        endOffset: 0,
        collapsed: false,
    })
    assert.equal(zeroToZero.includes(',,'), false, `unexpected empty start/end in ${zeroToZero}`)
    assert.equal(zeroToZero, 'epubcfi(/2/2,/1:0,/1:0)')

    const zeroToFive = CFI.fromRange({
        startContainer: text,
        startOffset: 0,
        endContainer: text,
        endOffset: 5,
        collapsed: false,
    })
    assert.equal(zeroToFive.includes(',,'), false, `unexpected empty start/end in ${zeroToFive}`)
    assert.equal(zeroToFive, 'epubcfi(/2/2,/1:0,/1:5)')
})

test('epubcfi.fake.toIndex returns undefined for empty step arrays', () => {
    assert.equal(CFI.fake.toIndex([]), undefined)
    assert.equal(CFI.fake.toIndex(null), undefined)
    assert.equal(CFI.fake.toIndex(undefined), undefined)
    assert.equal(CFI.fake.toIndex([{}]), undefined)
    assert.equal(CFI.fake.toIndex([{ index: Number.NaN }]), undefined)
})

test('epubcfi.fromCalibrePos safely collapses range CFIs and guards short paths', () => {
    assert.equal(
        CFI.fromCalibrePos('epubcfi(/2/4,/2/1:0,/2/1:5)'),
        'epubcfi(/6/2!/2/1:0)'
    )
    assert.equal(CFI.fromCalibrePos('epubcfi(/2)'), null)
})

test('epubcfi.buildRange keeps differing temporal, spatial, and side assertions out of parent', () => {
    assert.equal(
        CFI.fromCalibreHighlight({
            spine_index: 0,
            start_cfi: '/2/4/2~1',
            end_cfi: '/2/4/2~2',
        }),
        'epubcfi(/6/2!/4,/2~1,/2~2)'
    )
    assert.equal(
        CFI.fromCalibreHighlight({
            spine_index: 0,
            start_cfi: '/2/4/2@0:0',
            end_cfi: '/2/4/2@1:1',
        }),
        'epubcfi(/6/2!/4,/2@0:0,/2@1:1)'
    )
    assert.equal(
        CFI.fromCalibreHighlight({
            spine_index: 0,
            start_cfi: '/2/4/2[;s=b]',
            end_cfi: '/2/4/2[;s=a]',
        }),
        'epubcfi(/6/2!/4,/2[;s=b],/2[;s=a])'
    )
})
