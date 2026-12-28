import assert from 'node:assert/strict'
import test from 'node:test'

import { applyObservedWritingDirectionToDocument } from '../../Sources/LakeOfFireReader/Resources/Resources/foliate-js/paginator-writing-direction.js'
import { resolveEbookArchiveStylesheetPath } from '../../Sources/LakeOfFireReader/Resources/Resources/foliate-js/ebook-direct-section.js'

const makeClassList = initial => {
    const values = new Set(initial)
    return {
        add: value => values.add(value),
        contains: value => values.has(value),
    }
}

const makeDocument = ({ direction = null, verticalClass = false, rootClasses = [] } = {}) => {
    const attributes = new Map()
    if (direction) attributes.set('data-mnb-writing-direction', direction)
    const body = {
        dataset: direction ? { mnbWritingDirection: direction } : {},
        classList: makeClassList(verticalClass ? ['reader-vertical-writing'] : []),
        getAttribute: name => attributes.get(name) ?? null,
    }
    const documentElement = {
        classList: makeClassList(rootClasses),
        getAttribute: () => null,
    }
    return { body, documentElement, getElementById: () => null }
}

test('preserves an explicit document writing direction', () => {
    const document = makeDocument({ direction: 'vertical', verticalClass: true })
    const applied = applyObservedWritingDirectionToDocument(document, {
        __manabiObservedBookWritingDirection: 'horizontal',
    })

    assert.equal(applied, false)
    assert.equal(document.body.dataset.mnbWritingDirection, 'vertical')
    assert.equal(document.body.classList.contains('reader-vertical-writing'), true)
})

test('preserves an explicit horizontal html.hltr title page when returning from a vertical chapter', () => {
    const document = makeDocument({ rootClasses: ['hltr'] })
    const applied = applyObservedWritingDirectionToDocument(document, {
        __manabiObservedBookWritingDirection: 'vertical',
        __manabiObservedBookWritingMode: 'vertical-rl',
    })

    assert.equal(applied, false)
    assert.equal(document.documentElement.classList.contains('vrtl'), false)
    assert.equal(document.body.classList.contains('reader-vertical-writing'), false)
    assert.equal(document.body.dataset.mnbFoliateWritingDirection, undefined)
})

test('a processed section direction takes precedence over the previous chapter', () => {
    const doc = makeDocument()
    doc.location = { search: '?mnbWritingMode=horizontal-tb&mnbWritingDirection=horizontal' }
    assert.equal(applyObservedWritingDirectionToDocument(doc, {
        __manabiObservedBookWritingDirection: 'vertical',
        __manabiObservedBookWritingMode: 'vertical-rl',
    }), false)
    assert.equal(doc.documentElement.classList.contains('vrtl'), false)
})

test('applies an observed vertical direction only when the document has no local signal', () => {
    const document = makeDocument()
    const applied = applyObservedWritingDirectionToDocument(document, {
        __manabiObservedBookWritingDirection: 'vertical',
        __manabiObservedBookWritingMode: 'vertical-rl',
    })

    assert.equal(applied, true)
    assert.equal(document.body.dataset.mnbFoliateWritingDirection, 'vertical')
    assert.equal(document.body.dataset.mnbFoliateWritingMode, 'vertical-rl')
    assert.equal(document.body.classList.contains('reader-vertical-writing'), true)
    assert.equal(document.documentElement.classList.contains('vrtl'), true)
})

test('inlineStylesheetImports ignores commented-out @import rules (Denshokyo style-check.css pattern)', async () => {
    const fs = await import('node:fs')
    const url = new URL('../../Sources/LakeOfFireReader/Resources/Resources/foliate-js/ebook-viewer.js', import.meta.url)
    const source = fs.readFileSync(url, 'utf8')
    const start = source.indexOf('const inlineStyleTargetsRootWritingMode =')
    const end = source.indexOf('const computeRawSectionWritingDirectionFromText =')
    assert.ok(start >= 0 && end > start, 'Expected writing-mode CSS helpers in ebook-viewer.js')
    const { inlineStylesheetImports, inlineStyleTargetsRootWritingMode } = new Function(
        'resolveEbookArchiveStylesheetPath',
        `${source.slice(start, end)}\nreturn { inlineStylesheetImports, inlineStyleTargetsRootWritingMode };`
    )(resolveEbookArchiveStylesheetPath)

    const loaded = []
    const css = [
        '@charset "UTF-8";',
        '@import "text.css";',
        '/* @import "style-check.css"; */',
        '/* multiline\n@import url("ignored.css");\n*/',
    ].join('\n')
    const expanded = await inlineStylesheetImports(css, 'item/style/book-style.css', async href => {
        loaded.push(href)
        if (href === 'item/style/text.css') return 'html.vrtl { writing-mode: vertical-rl; }'
        return null
    })
    assert.deepEqual(loaded, ['item/style/text.css'])
    assert.match(expanded, /writing-mode:\s*vertical-rl/)
    assert.doesNotMatch(expanded, /style-check\.css/)

    assert.equal(inlineStyleTargetsRootWritingMode('html:lang(ja) { writing-mode: vertical-rl; }'), true)
    assert.equal(inlineStyleTargetsRootWritingMode('@supports (writing-mode: vertical-rl) { html { writing-mode: vertical-rl; } }'), true)
    assert.equal(inlineStyleTargetsRootWritingMode('@supports (writing-mode: vertical-rl) { .tcy { writing-mode: horizontal-tb; } }'), false)
    assert.equal(inlineStyleTargetsRootWritingMode('/* html { writing-mode: vertical-rl; } */ body { color: black; }'), false)
})

test('computeRawSectionWritingDirectionFromText expands @import inside <style> and clones body styles', async () => {
    const fs = await import('node:fs')
    const url = new URL('../../Sources/LakeOfFireReader/Resources/Resources/foliate-js/ebook-viewer.js', import.meta.url)
    const source = fs.readFileSync(url, 'utf8')
    const start = source.indexOf('const inlineStyleTargetsRootWritingMode =')
    const end = source.indexOf('const computeRawSectionWritingDirection =', start)
    assert.ok(start >= 0 && end > start, 'Expected computeRawSectionWritingDirectionFromText in ebook-viewer.js')

    const makeEl = (tag, attrs = {}, textContent = '') => {
        const attrMap = new Map(Object.entries(attrs))
        const children = []
        const el = {
            tagName: tag.toUpperCase(),
            children,
            textContent,
            get firstChild() { return children[0] ?? null },
            get attributes() {
                return Array.from(attrMap.entries()).map(([name, value]) => ({ name, value }))
            },
            getAttribute(name) { return attrMap.has(name) ? attrMap.get(name) : null },
            setAttribute(name, value) { attrMap.set(name, String(value)) },
            appendChild(child) { children.push(child); return child },
            insertBefore(child, ref) {
                const idx = children.indexOf(ref)
                if (idx >= 0) children.splice(idx, 0, child)
                else children.unshift(child)
                return child
            },
            remove() {},
            cloneNode(deep) {
                const copy = makeEl(tag, Object.fromEntries(attrMap), el.textContent)
                if (deep) {
                    for (const child of children) copy.appendChild(child.cloneNode(true))
                }
                return copy
            },
            querySelector(sel) { return el.querySelectorAll(sel)[0] ?? null },
            querySelectorAll(sel) {
                const out = []
                const visit = node => {
                    for (const child of node.children) {
                        if (
                            (sel === 'style' && child.tagName === 'STYLE')
                            || (sel === 'script' && child.tagName === 'SCRIPT')
                            || (sel === 'base[href]' && child.tagName === 'BASE' && child.getAttribute('href'))
                            || (sel === 'link[href]' && child.tagName === 'LINK' && child.getAttribute('href'))
                        ) {
                            out.push(child)
                        }
                        visit(child)
                    }
                }
                visit(el)
                return out
            },
            get outerHTML() {
                const attrsStr = Array.from(attrMap.entries()).map(([k, v]) => ` ${k}="${v}"`).join('')
                const inner = children.length ? children.map(c => c.outerHTML).join('') : el.textContent
                return `<${tag}${attrsStr}>${inner}</${tag}>`
            },
        }
        return el
    }

    const probedHTMLs = []
    const blobPayloads = new Map()
    let blobSeq = 0
    class MockURL extends URL {
        static createObjectURL(blob) {
            const id = `blob:mock-${++blobSeq}`
            blobPayloads.set(id, blob.parts.join(''))
            return id
        }
        static revokeObjectURL() {}
    }
    class MockBlob {
        constructor(parts, opts) { this.parts = parts; this.opts = opts }
    }
    class MockDOMParser {
        parseFromString(html) {
            const head = makeEl('head')
            const body = makeEl('body')
            const root = makeEl('html')
            root.appendChild(head)
            root.appendChild(body)
            const styleRegex = /<style[^>]*>([\s\S]*?)<\/style>/gi
            const bodyStart = html.indexOf('<body')
            let m
            while ((m = styleRegex.exec(html)) !== null) {
                const styleNode = makeEl('style', {}, m[1])
                if (bodyStart >= 0 && m.index > bodyStart) body.appendChild(styleNode)
                else head.appendChild(styleNode)
            }
            const linkRegex = /<link\s+([^>]+)>/gi
            while ((m = linkRegex.exec(html)) !== null) {
                const attrs = {}
                for (const am of m[1].matchAll(/([\w-]+)="([^"]*)"/g)) attrs[am[1]] = am[2]
                const linkNode = makeEl('link', attrs)
                if (bodyStart >= 0 && m.index > bodyStart) body.appendChild(linkNode)
                else head.appendChild(linkNode)
            }
            return {
                documentElement: root,
                head,
                body,
                querySelector(sel) { return root.querySelector(sel) },
                querySelectorAll(sel) { return root.querySelectorAll(sel) },
            }
        }
    }
    const mockDocument = {
        implementation: {
            createHTMLDocument() {
                const head = makeEl('head')
                const body = makeEl('body')
                const docEl = makeEl('html')
                docEl.appendChild(head)
                docEl.appendChild(body)
                head.replaceWith = next => { docEl.children[0] = next }
                body.replaceWith = next => { docEl.children[1] = next }
                return { documentElement: docEl, head, body, createElement: tag => makeEl(tag) }
            },
        },
        documentElement: {
            appendChild(iframe) {
                queueMicrotask(() => {
                    const html = blobPayloads.get(iframe.src) ?? ''
                    probedHTMLs.push(html)
                    const isVert = /writing-mode\s*:\s*vertical-rl/i.test(html)
                        || Array.from(html.matchAll(/href="(blob:mock-\d+)"/g)).some(m =>
                            /writing-mode\s*:\s*vertical-rl/i.test(blobPayloads.get(m[1]) ?? '')
                        )
                    iframe.contentWindow = {
                        getComputedStyle: () => ({ writingMode: isVert ? 'vertical-rl' : 'horizontal-tb' }),
                    }
                    iframe.contentDocument = { documentElement: {}, body: {} }
                    iframe._fire('load')
                })
            },
        },
        createElement(tag) {
            const listeners = new Map()
            return {
                tagName: tag.toUpperCase(),
                style: {},
                addEventListener(type, fn) { listeners.set(type, fn) },
                removeEventListener(type) { listeners.delete(type) },
                _fire(type) { listeners.get(type)?.() },
                remove() {},
            }
        },
    }

    const normalizedComputedWritingMode = style => style?.writingMode?.trim?.().toLowerCase?.() ?? ''
    const computeRawSectionWritingDirectionFromText = new Function(
        'resolveEbookArchiveStylesheetPath', 'DOMParser', 'document', 'URL', 'Blob', 'normalizedComputedWritingMode',
        `${source.slice(start, end)}\nreturn computeRawSectionWritingDirectionFromText;`
    )(resolveEbookArchiveStylesheetPath, MockDOMParser, mockDocument, MockURL, MockBlob, normalizedComputedWritingMode)

    // Case 1: <style>@import "vertical.css";</style> expands and resolves vertical-rl (via fast static CSS without needing an iframe).
    const res1 = await computeRawSectionWritingDirectionFromText(
        'OEBPS/ch1.xhtml',
        '<html><head><style>@import "vertical.css";</style></head><body><p>本文</p></body></html>',
        async href => (href === 'OEBPS/vertical.css' ? 'html { writing-mode: vertical-rl; }' : null)
    )
    assert.deepEqual(res1, { direction: 'vertical', writingMode: 'vertical-rl' })
    assert.equal(probedHTMLs.length, 0)

    // Case 2: <style> inside <body> with @media falls back to the iframe probe (with body style cloned into <head>).
    const res2 = await computeRawSectionWritingDirectionFromText(
        'OEBPS/ch2.xhtml',
        '<html><head></head><body><style>@media all { html { writing-mode: vertical-rl; } }</style><p>本文</p></body></html>',
        async () => null
    )
    assert.deepEqual(res2, { direction: 'vertical', writingMode: 'vertical-rl' })
    assert.equal(probedHTMLs.length, 1)

    // Case 3: <link rel="Stylesheet"> with @media uses setAttribute('href', blobURL) and case-insensitive rel matching.
    const res3 = await computeRawSectionWritingDirectionFromText(
        'OEBPS/ch3.xhtml',
        '<html><head><link rel="Stylesheet" href="v.css"></head><body><p>本文</p></body></html>',
        async href => (href === 'OEBPS/v.css' ? '@media screen { body { writing-mode: vertical-rl; } }' : null)
    )
    assert.deepEqual(res3, { direction: 'vertical', writingMode: 'vertical-rl' })
    assert.equal(probedHTMLs.length, 2)
})
