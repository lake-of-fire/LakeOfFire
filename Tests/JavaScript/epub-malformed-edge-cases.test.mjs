import assert from 'node:assert/strict'
import test from 'node:test'
import { element, xmlDocument } from './xml-fixture.mjs'

globalThis.DOMParser = class {}

const { EPUB } = await import(
    '../../Sources/LakeOfFireReader/Resources/Resources/foliate-js/epub.js'
)

const NS = {
    opf: 'http://www.idpf.org/2007/opf',
    container: 'urn:oasis:names:tc:opendocument:xmlns:container',
    ncx: 'http://www.daisy.org/z3986/2005/ncx/',
}

const makeFixtureBook = (documents, { loadBlob = async () => null } = {}) => {
    globalThis.DOMParser = class {
        parseFromString(text) {
            return documents.get(text) ?? null
        }
    }
    return new EPUB({
        loadText: async path => (documents.has(path) ? path : null),
        loadBlob,
        getSize: () => 0,
    })
}

test('EPUB.init tolerates OPF missing <metadata>, <manifest>, and <spine>', async () => {
    const documents = new Map([
        ['META-INF/container.xml', xmlDocument(element('container', NS.container, {}, [
            element('rootfile', NS.container, {
                'full-path': 'OPS/book.opf',
                'media-type': 'application/oebps-package+xml',
            }),
        ]))],
        ['OPS/book.opf', xmlDocument(element('package', NS.opf, { version: '3.0' }, []))],
    ])
    const book = makeFixtureBook(documents)
    try {
        await book.init()
        assert.deepEqual(book.resources.manifest, [])
        assert.deepEqual(book.resources.spine, [])
        assert.equal(book.resources.pageProgressionDirection, null)
    } finally {
        book.destroy()
    }
})

test('EPUB.init tolerates manifest items missing href, guide references missing type, and NCX navPoint without <content>', async () => {
    const documents = new Map([
        ['META-INF/container.xml', xmlDocument(element('container', NS.container, {}, [
            element('rootfile', NS.container, {
                'full-path': 'OPS/book.opf',
                'media-type': 'application/oebps-package+xml',
            }),
        ]))],
        ['OPS/book.opf', xmlDocument(element('package', NS.opf, { version: '2.0' }, [
            element('manifest', NS.opf, {}, [
                element('item', NS.opf, { id: 'broken', 'media-type': 'application/xhtml+xml' }),
                element('item', NS.opf, { id: 'ncx', href: 'toc.ncx', 'media-type': 'application/x-dtbncx+xml' }),
            ]),
            element('spine', NS.opf, { toc: 'ncx' }, []),
            element('guide', NS.opf, {}, [
                element('reference', NS.opf, { title: 'Untitled', href: 'chap1.xhtml' }),
            ]),
        ]))],
        ['OPS/toc.ncx', xmlDocument(element('ncx', NS.ncx, {}, [
            element('navMap', NS.ncx, {}, [
                element('navPoint', NS.ncx, { id: 'part-1' }, [
                    element('navLabel', NS.ncx, {}, [
                        element('text', NS.ncx, {}, [], 'Part One'),
                    ], 'Part One'),
                    element('navPoint', NS.ncx, { id: 'chap-1' }, [
                        element('navLabel', NS.ncx, {}, [
                            element('text', NS.ncx, {}, [], 'Chapter 1'),
                        ], 'Chapter 1'),
                        element('content', NS.ncx, { src: 'chap1.xhtml' }),
                    ]),
                ]),
            ]),
        ]))],
    ])
    const book = makeFixtureBook(documents)
    try {
        await book.init()
        assert.equal(book.resources.manifest[0].href, null)
        assert.deepEqual(book.resources.guide[0].type, [])
        assert.equal(book.toc.length, 1)
        assert.equal(book.toc[0].label, 'Part One')
        assert.equal(book.toc[0].href, null)
        assert.equal(book.toc[0].subitems[0].href, 'OPS/chap1.xhtml')
    } finally {
        book.destroy()
    }
})

test('EPUB.loadMediaOverlay and EPUB.getCover return null when targets are absent', async () => {
    const book = new EPUB({
        loadText: async () => null,
        loadBlob: async () => null,
        getSize: () => 0,
    })
    book.resources = {
        getItemByID: () => undefined,
        cover: { href: 'OPS/cover.jpg', mediaType: 'image/jpeg' },
    }
    try {
        assert.equal(await book.loadMediaOverlay({ mediaOverlay: 'missing-overlay' }), null)
        assert.equal(await book.getCover(), null)
    } finally {
        book.destroy()
    }
})
