import test from 'node:test'
import assert from 'node:assert/strict'
import * as CFI from '../../Sources/LakeOfFireReader/Resources/Resources/foliate-js/epubcfi.js'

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
