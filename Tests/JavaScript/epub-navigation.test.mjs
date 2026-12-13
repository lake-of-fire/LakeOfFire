import assert from 'node:assert/strict'
import test from 'node:test'
import { element as el, xmlDocument as xml } from './xml-fixture.mjs'

globalThis.DOMParser = class {}
const { EPUB } = await import('../../Sources/LakeOfFireReader/Resources/Resources/foliate-js/epub.js')

const ns = {
    container: 'urn:oasis:names:tc:opendocument:xmlns:container',
    epub: 'http://www.idpf.org/2007/ops',
    opf: 'http://www.idpf.org/2007/opf',
    xhtml: 'http://www.w3.org/1999/xhtml',
}

// Model the parsed XHTML DOM's separate childNodes, children and textContent.
const text = textContent => ({ nodeType: 3, textContent })
const html = (name, attributes = {}, childNodes = []) => {
    const children = childNodes.filter(node => node.nodeType === 1)
    const textContent = childNodes.map(node => node.textContent).join('')
    return { ...el(name, ns.xhtml, attributes, children, textContent), childNodes }
}

const link = (fragment, childNodes, attributes = {}) =>
    html('a', { href: `../chapter.xhtml#${fragment}`, ...attributes }, childNodes)

const item = (label, subitems = []) => html('li', {}, subitems.length
    ? [label, html('ol', {}, subitems)] : [label])

const nav = (type, items) => ({
    ...html('nav', {}, [html('ol', {}, items)]),
    getAttributeNS: (namespace, name) => namespace === ns.epub && name === 'type' ? type : null,
})

const readBook = async (navs, inspect) => {
    const container = xml(el('container', ns.container, {}, [
        el('rootfile', ns.container, {
            'full-path': 'OPS/book.opf', 'media-type': 'application/oebps-package+xml',
        }),
    ]))
    const opf = xml(el('package', ns.opf, {}, [
        el('metadata', ns.opf),
        el('manifest', ns.opf, {}, [
            el('item', ns.opf, { id: 'nav', href: 'navigation/toc.xhtml',
                'media-type': 'application/xhtml+xml', properties: 'nav' }),
            el('item', ns.opf, { id: 'chapter', href: 'chapter.xhtml',
                'media-type': 'application/xhtml+xml' }),
        ]),
        el('spine', ns.opf, {}, [el('itemref', ns.opf, { idref: 'chapter' })]),
    ]))
    const contents = xml(html('html', {}, [html('body', {}, navs)]))
    const entries = new Map([
        ['META-INF/container.xml', container],
        ['OPS/book.opf', opf],
        ['OPS/navigation/toc.xhtml', contents],
    ])
    const book = new EPUB({
        loadText: async path => entries.has(path) ? path : null,
        loadBlob: async () => null,
        getSize: () => 0,
    })
    book.parser = { parseFromString: path => entries.get(path) }

    try {
        await book.init()
        inspect(book)
    } finally {
        book.destroy()
    }
}

test('EPUB Contents uses alternative text for image-only links', async () => {
    await readBook([nav('toc', [
        item(link('cover', [html('img', { alt: '表紙', title: 'Cover illustration' })])),
        item(link('map', [html('img', { title: '地図' })])),
        item(link('appendix', [html('canvas')], { title: 'Appendix' })),
    ])], book => {
        assert.deepEqual(book.toc, [
            { label: '表紙', href: 'OPS/chapter.xhtml#cover', subitems: null },
            { label: '地図', href: 'OPS/chapter.xhtml#map', subitems: null },
            { label: 'Appendix', href: 'OPS/chapter.xhtml#appendix', subitems: null },
        ])
    })
})

test('EPUB nested headings and links keep text and image alternatives in source order', async () => {
    const heading = html('span', {}, [text('\n Part  '), html('img', { alt: 'II' }), text('\n')])
    const chapter = link('start', [
        text('\t第'), html('em', {}, [html('img', { alt: '一' })]), text('章  '),
        html('img', { alt: '', title: 'decorative marker' }),
        html('span', { title: 'formatting tooltip' }),
        html('span', { title: 'extra detail' }, [text('はじめに')]),
    ])
    await readBook([nav('toc', [item(heading, [item(chapter)])])], book => {
        assert.deepEqual(book.toc, [{
            label: 'Part II', href: null,
            subitems: [{ label: '第一章 はじめに', href: 'OPS/chapter.xhtml#start', subitems: null }],
        }])
    })
})

test('EPUB page lists use image labels and plain text stays normalized', async () => {
    await readBook([
        nav('toc', [item(link('start', [
            text('\n  Plain '), html('em', {}, [text('chapter')]), text('  text '),
        ], { title: 'tooltip' }))]),
        nav('page-list', [item(link('p12', [html('img', { alt: '12' })]))]),
    ], book => {
        assert.equal(book.toc[0].label, 'Plain chapter text')
        assert.deepEqual(book.pageList, [
            { label: '12', href: 'OPS/chapter.xhtml#p12', subitems: null },
        ])
    })
})

for (const [description, embedded, title, expected] of [
    ['missing alternative under inline markup', html('em', {}, [html('canvas', { title: '  ' })]),
        '\tChapter   Map ', 'Chapter Map'],
    ['missing alternative and blank link title', html('canvas'), ' \t ', 'Chapter'],
    ['embedded alternative', html('canvas', { title: 'Map' }), 'Link tooltip', 'Chapter Map'],
    ['embedded text fallback', html('object', { title: 'Description' }, [text('Map')]),
        'Link tooltip', 'Chapter Map'],
    ['embedded title that resolves an unlabeled fallback image',
        html('object', { title: 'Map' }, [html('img')]), 'Link tooltip', 'Chapter Map'],
    ['embedded title that replaces partial fallback text',
        html('object', { title: 'Map' }, [text('Placeholder'), html('img')]),
        'Link tooltip', 'Chapter Map'],
    ['decorative responsive image', html('picture', {}, [
        html('source'), html('img', { alt: '', title: 'Decoration' }),
    ]), 'Link tooltip', 'Chapter'],
]) {
    test(`EPUB mixed label handles ${description}`, async () => {
        await readBook([nav('toc', [
            item(link('start', [text('Chapter '), embedded], { title })),
        ])], book => {
            assert.deepEqual(book.toc, [
                { label: expected, href: 'OPS/chapter.xhtml#start', subitems: null },
            ])
        })
    })
}

test('EPUB mixed headings and page labels can use their enclosing title', async () => {
    const heading = html('span', { title: '  Maps and plans ' }, [text('Maps'), html('canvas')])
    await readBook([
        nav('toc', [item(heading, [item(link('start', [text('Chapter')]))])]),
        nav('page-list', [item(link('p12', [text('Page'), html('canvas')], { title: '12' }))]),
    ], book => {
        assert.deepEqual(book.toc, [{
            label: 'Maps and plans', href: null,
            subitems: [{ label: 'Chapter', href: 'OPS/chapter.xhtml#start', subitems: null }],
        }])
        assert.deepEqual(book.pageList, [
            { label: '12', href: 'OPS/chapter.xhtml#p12', subitems: null },
        ])
    })
})
