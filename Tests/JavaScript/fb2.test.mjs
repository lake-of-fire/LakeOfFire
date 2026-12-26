import assert from 'node:assert/strict'
import test from 'node:test'

const NS_XLINK = 'http://www.w3.org/1999/xlink'

class FakeElement {
    constructor(tag, { attrs = {}, nsAttrs = {}, id = '', children = [], text = '' } = {}) {
        this.nodeType = 1
        this.nodeName = tag
        this.tagName = tag
        this.attrs = new Map(Object.entries(attrs))
        this.nsAttrs = new Map(Object.entries(nsAttrs))
        this.childNodes = []
        this.parentNode = null
        this._text = text
        this._root = null
        this.classList = {
            values: new Set(),
            add(v) { this.values.add(v) },
            contains(v) { return this.values.has(v) },
        }
        if (id) {
            this.attrs.set('id', id)
        }
        for (const child of children) this.append(child)
    }
    get id() { return this.attrs.get('id') ?? '' }
    set id(v) { this.attrs.set('id', String(v)) }
    get alt() { return this.attrs.get('alt') ?? '' }
    set alt(v) { this.attrs.set('alt', String(v)) }
    get title() { return this.attrs.get('title') ?? '' }
    set title(v) { this.attrs.set('title', String(v)) }
    get children() { return this.childNodes.filter(c => c.nodeType === 1) }
    get firstChild() { return this.childNodes[0] ?? null }
    get nextSibling() {
        if (!this.parentNode) return null
        const idx = this.parentNode.childNodes.indexOf(this)
        return idx >= 0 ? (this.parentNode.childNodes[idx + 1] ?? null) : null
    }
    get textContent() {
        if (this.childNodes.length === 0) return this._text
        return this.childNodes.map(c => c.textContent).join('')
    }
    append(child) {
        child.parentNode = this
        this.childNodes.push(child)
    }
    getAttribute(name) {
        return this.attrs.has(name) ? this.attrs.get(name) : null
    }
    getAttributeNS(ns, name) {
        const key = `${ns}:${name}`
        return this.nsAttrs.has(key) ? this.nsAttrs.get(key) : null
    }
    hasAttribute(name) {
        return this.attrs.has(name)
    }
    setAttribute(name, value) {
        this.attrs.set(name, String(value))
    }
    setAttributeNS(ns, name, value) {
        this.nsAttrs.set(`${ns}:${name}`, String(value))
    }
    getRootNode() {
        let cur = this
        while (cur.parentNode) cur = cur.parentNode
        return cur._doc ?? cur
    }
    querySelector(selector) {
        return this.querySelectorAll(selector)[0] ?? null
    }
    querySelectorAll(selector) {
        const results = []
        const visit = node => {
            for (const child of node.childNodes ?? []) {
                if (child.nodeType !== 1) continue
                if (matchesSelector(child, selector)) results.push(child)
                visit(child)
            }
        }
        visit(this)
        return results
    }
    get outerHTML() {
        const attrStr = [...this.attrs.entries()].map(([k, v]) => ` ${k}="${v}"`).join('')
        const inner = this.childNodes.map(c => c.nodeType === 1 ? c.outerHTML : c.textContent).join('')
        return `<${this.tagName}${attrStr}>${inner}</${this.tagName}>`
    }
    get innerHTML() {
        return this.childNodes.map(c => c.nodeType === 1 ? c.outerHTML : c.textContent).join('')
    }
}

class FakeText {
    constructor(text) {
        this.nodeType = 3
        this.textContent = text
        this.parentNode = null
    }
    get nextSibling() {
        if (!this.parentNode) return null
        const idx = this.parentNode.childNodes.indexOf(this)
        return idx >= 0 ? (this.parentNode.childNodes[idx + 1] ?? null) : null
    }
}

function matchesSelector(el, selector) {
    const trimmed = selector.trim()
    if (trimmed === '[id]') return el.hasAttribute('id')
    if (trimmed === '[src]') return el.hasAttribute('src')
    const dataAttrMatch = trimmed.match(/^\[([a-z0-9-]+)="([^"]*)"\]$/i)
    if (dataAttrMatch) {
        return el.getAttribute(dataAttrMatch[1]) === dataAttrMatch[2]
    }
    if (trimmed.includes(' ')) {
        const parts = trimmed.split(/\s+/)
        if (parts[0] === ':scope' && parts[1] === '>') {
            return matchesSelector(el, parts.slice(2).join(' '))
        }
        return parts.every(p => p === '>' || matchesSelector(el, p))
    }
    if (trimmed.startsWith('.')) {
        return el.classList.contains(trimmed.slice(1))
    }
    return el.nodeName === trimmed
}

class FakeDocument {
    constructor(root) {
        this.root = root
        this.root._doc = this
        this.xmlEncoding = 'utf-8'
    }
    createElement(tag) { return new FakeElement(tag) }
    createTextNode(text) { return new FakeText(text) }
    createCDATASection(text) { return new FakeText(text) }
    createComment(text) { return { nodeType: 8, textContent: text } }
    getElementById(id) {
        let found = null
        const visit = node => {
            if (found) return
            for (const child of node.childNodes ?? []) {
                if (child.nodeType !== 1) continue
                if (child.id === id) { found = child; return }
                visit(child)
            }
        }
        visit(this.root)
        return found
    }
    querySelector(selector) {
        if (selector.includes(' ')) {
            const parts = selector.trim().split(/\s+/)
            let current = [this.root]
            for (const part of parts) {
                current = current.flatMap(el => el.querySelectorAll(part))
            }
            return current[0] ?? null
        }
        return this.root.querySelector(selector)
    }
    querySelectorAll(selector) {
        return this.root.querySelectorAll(selector)
    }
}

globalThis.document = {
    implementation: {
        createDocument() { return new FakeDocument(new FakeElement('html')) },
    },
}
const createdObjectURLs = []
globalThis.URL.createObjectURL = () => {
    const u = `blob:fake-${createdObjectURLs.length}`
    createdObjectURLs.push(u)
    return u
}
globalThis.URL.revokeObjectURL = () => {}

const { makeFB2 } = await import(
    '../../Sources/LakeOfFireReader/Resources/Resources/foliate-js/fb2.js'
)

function installFakeDOMParser(doc) {
    globalThis.DOMParser = class {
        parseFromString() { return doc }
    }
}

test('makeFB2 handles missing xlink:href on image, coverpage, and anchor without writing "null"', async () => {
    const coverImg = new FakeElement('image')
    const bodyImg = new FakeElement('image')
    const td = new FakeElement('td', { children: [new FakeText('cell')] })
    const tr = new FakeElement('tr', { children: [td] })
    const table = new FakeElement('table', { children: [tr] })
    const bareAnchor = new FakeElement('a', { children: [new FakeText('link')] })
    const p = new FakeElement('p', { children: [bodyImg, bareAnchor] })
    const section = new FakeElement('section', { id: 'sec-1', children: [p, table] })
    const body = new FakeElement('body', { children: [section] })
    const coverpage = new FakeElement('coverpage', { children: [coverImg] })
    const titleInfo = new FakeElement('title-info', {
        children: [
            new FakeElement('book-title', { text: 'Test FB2' }),
            coverpage,
        ],
    })
    const doc = new FakeDocument(new FakeElement('FictionBook', { children: [titleInfo, body] }))
    installFakeDOMParser(doc)

    const book = await makeFB2(new Blob(['<FictionBook/>']))
    try {
        assert.equal(book.getCover(), null)
        const secDoc = book.sections[0].createDocument()
        // Inspect serialized XHTML generated for section 0
        assert.equal(secDoc, doc)
    } finally {
        book.destroy()
    }

    // Also inspect converted elements directly via captured createObjectURL blobs.
    const origCreateObjectURL = globalThis.URL.createObjectURL
    const blobs = []
    globalThis.URL.createObjectURL = blob => { blobs.push(blob); return `blob:cap-${blobs.length}` }
    try {
        const book2 = await makeFB2(new Blob(['<FictionBook/>']))
        const html = await blobs[0].text()
        assert.equal(html.includes('="null"'), false, `unexpected "null" attribute in ${html}`)
        assert.equal(html.includes('src="null"'), false)
        assert.equal(html.includes('alt="null"'), false)
        assert.equal(html.includes('title="null"'), false)
        assert.equal(html.includes('href="null"'), false)
        assert.equal(html.includes('colspan="null"'), false)
        assert.equal(html.includes('rowspan="null"'), false)
        assert.equal(html.includes('align="null"'), false)
        assert.equal(html.includes('valign="null"'), false)
        assert.equal(book2.getCover(), null)
        book2.destroy()
    } finally {
        globalThis.URL.createObjectURL = origCreateObjectURL
    }
})

test('makeFB2 resolveHref validates numeric TOC indices and known internal fragment IDs', async () => {
    const validAnchor = new FakeElement('a', {
        nsAttrs: { [`${NS_XLINK}:href`]: '#note-1' },
        children: [new FakeText('1')],
    })
    const section = new FakeElement('section', {
        id: 'sec-1',
        children: [
            new FakeElement('title', { children: [new FakeElement('p', { text: 'Chapter 1' })] }),
            new FakeElement('p', { children: [validAnchor] }),
        ],
    })
    const notesSection = new FakeElement('section', {
        id: 'note-1',
        children: [new FakeElement('p', { text: 'Footnote text' })],
    })
    const doc = new FakeDocument(new FakeElement('FictionBook', {
        children: [
            new FakeElement('title-info', { children: [new FakeElement('book-title', { text: 'Notes' })] }),
            new FakeElement('body', { children: [section] }),
            new FakeElement('body', { children: [notesSection] }),
        ],
    }))
    installFakeDOMParser(doc)

    const book = await makeFB2(new Blob(['<FictionBook/>']))
    try {
        // Invalid / external / non-numeric / unknown IDs
        assert.equal(book.resolveHref(null), null)
        assert.equal(book.resolveHref(''), null)
        assert.equal(book.resolveHref('https://example.com/page'), null)
        assert.equal(book.resolveHref('not-a-number#0'), null)
        assert.equal(book.resolveHref('1.5#0'), null)
        assert.equal(book.resolveHref('   #0'), null)
        assert.equal(book.resolveHref('-1#0'), null)
        assert.equal(book.resolveHref('99#0'), null)
        assert.equal(book.resolveHref('#missing-id'), null)

        // Top-level TOC link without fragment does not query [data-id="undefined"]
        const topLevelResolved = book.resolveHref('0')
        assert.equal(topLevelResolved.index, 0)
        assert.equal(topLevelResolved.anchor, null)

        // Valid TOC link with fragment
        const tocResolved = book.resolveHref('0#2')
        assert.equal(tocResolved.index, 0)
        assert.equal(typeof tocResolved.anchor, 'function')

        // Runtime CSS attribute escaping in both resolveHref anchor and getTOCFragment
        const queryDoc = { querySelector: sel => sel }
        const escapedTOCResolved = book.resolveHref('0#1"foo\\bar')
        assert.equal(escapedTOCResolved.index, 0)
        assert.equal(
            escapedTOCResolved.anchor(queryDoc),
            '[data-foliate-id="1\\"foo\\\\bar"]'
        )
        assert.equal(
            book.getTOCFragment(queryDoc, '0"foo\\bar\nline'),
            '[data-foliate-id="0\\"foo\\\\bar\\a line"]'
        )

        // Valid internal fragment ID in second body (section index 1)
        const internalResolved = book.resolveHref('#note-1')
        assert.equal(internalResolved.index, 1)
        assert.equal(typeof internalResolved.anchor, 'function')
    } finally {
        book.destroy()
    }
})
