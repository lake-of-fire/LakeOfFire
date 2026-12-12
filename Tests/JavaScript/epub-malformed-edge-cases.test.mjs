import assert from 'node:assert/strict'
import test from 'node:test'
import { element, xmlDocument } from './xml-fixture.mjs'

globalThis.DOMParser = class {}

const { EPUB, Loader } = await import(
    '../../Sources/LakeOfFireReader/Resources/Resources/foliate-js/epub.js'
)

const NS = {
    opf: 'http://www.idpf.org/2007/opf',
    container: 'urn:oasis:names:tc:opendocument:xmlns:container',
    ncx: 'http://www.daisy.org/z3986/2005/ncx/',
}

const makeFixtureBook = (documents, { loadBlob = async () => null } = {}) => {
    const book = new EPUB({
        loadText: async path => (documents.has(path) ? path : null),
        loadBlob,
        getSize: () => 0,
    })
    book.parser = { parseFromString: text => documents.get(text) }
    return book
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
                element('item', NS.opf, { id: 'missing-ncx', 'media-type': 'application/x-dtbncx+xml' }),
                element('item', NS.opf, { id: 'ncx', href: 'toc.ncx', 'media-type': 'application/x-dtbncx+xml' }),
            ]),
            element('spine', NS.opf, { toc: 'missing-ncx' }, []),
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
        getItemByID: id => id === 'absent-file' ? { href: 'OPS/absent.smil' } : undefined,
        cover: { href: 'OPS/cover.jpg', mediaType: 'image/jpeg' },
    }
    try {
        assert.equal(await book.loadMediaOverlay({ mediaOverlay: 'missing-overlay' }), null)
        assert.equal(await book.loadMediaOverlay({ mediaOverlay: 'absent-file' }), null)
        assert.equal(await book.getCover(), null)
    } finally {
        book.destroy()
    }
})

// Keep the original OPF spine for persisted CFIs even when a section is unusable.
const packageWithBrokenItem = (includeBrokenSection = true, extraItemRefs = []) => new Map([
    ['META-INF/container.xml', xmlDocument(element('container', NS.container, {}, [
        element('rootfile', NS.container, {
            'full-path': 'OPS/book.opf', 'media-type': 'application/oebps-package+xml',
        }),
    ]))],
    ['OPS/book.opf', xmlDocument(element('package', NS.opf, {}, [
        element('metadata', NS.opf, {}, [element('meta', NS.opf, { name: 'cover', content: 'art' })]),
        element('manifest', NS.opf, {}, [
            element('item', NS.opf, { id: 'broken', properties: 'cover-image', 'media-type': 'image/png' }),
            element('item', NS.opf, { id: 'art', href: 'cover.jpg', 'media-type': 'image/jpeg' }),
            element('item', NS.opf, { id: 'chapter', href: 'chapter.xhtml', 'media-type': 'application/xhtml+xml' }),
        ]),
        element('spine', NS.opf, {}, [
            ...(includeBrokenSection ? [element('itemref', NS.opf, { idref: 'broken' })] : []),
            element('itemref', NS.opf, { idref: 'chapter' }),
            ...extraItemRefs,
        ]),
    ]))],
])

test('a missing resource path skips only that spine entry and preserves later locations', async () => {
    const book = makeFixtureBook(packageWithBrokenItem())
    const sizes = []
    book.getSize = href => { sizes.push(href); return 100 }
    try {
        await book.init()
        assert.deepEqual(sizes, ['OPS/chapter.xhtml'])
        assert.equal(book.sections.length, 1)
        assert.equal(book.sections[0].cfi, book.resources.cfis[1])
        assert.equal(book.resolveHref('OPS/chapter.xhtml').index, 0)
        assert.equal(book.resolveCFI(book.resources.cfis[1]).index, 0)
        assert.equal(book.resolveCFI(book.resources.cfis[0]).index, -1)
    } finally { book.destroy() }
})

test('a saved CFI returns to the correct occurrence of a repeated chapter', async () => {
    const book = makeFixtureBook(packageWithBrokenItem(true, [
        element('itemref', NS.opf, { idref: 'chapter' }),
    ]))
    try {
        await book.init()
        const [first, second] = book.sections
        assert.equal(first.href, second.href)
        assert.notEqual(first.cfi, second.cfi)
        assert.equal(book.resolveCFI(first.cfi).index, 0)
        assert.equal(book.resolveCFI(second.cfi).index, 1)
        // Older exporters asserted the manifest ID instead of the itemref ID.
        assert.equal(book.resolveCFI('epubcfi(/6/6[chapter]!/4/2/1:3)').index, 1)
        // A plain link carries no spine position and still opens the first occurrence.
        assert.equal(book.resolveHref(second.href).index, 0)
    } finally { book.destroy() }
})

test('an unusable cover-image entry does not hide a valid legacy cover', async () => {
    const documents = packageWithBrokenItem(false)
    const book = makeFixtureBook(documents, {
        loadBlob: async href => {
            assert.equal(href, 'OPS/cover.jpg')
            return new Uint8Array([1, 2, 3])
        },
    })
    try {
        await book.init()
        const cover = await book.getCover()
        assert.equal(cover?.type, 'image/jpeg')
        assert.equal(cover.size, 3)
    } finally { book.destroy() }
})

test('script asset rewriting skips missing paths while resolving valid siblings', async () => {
    const loader = new Loader({
        resources: { manifest: [{ href: null }, { href: 'OPS/cover.jpg', mediaType: 'image/jpeg' }] },
        loadBlob: async href => {
            assert.equal(href, 'OPS/cover.jpg')
            return new Uint8Array([1, 2, 3])
        },
    })
    try {
        const script = await loader.replaceString('const src = "cover.jpg"', 'OPS/app.js')
        assert.match(script, /^const src = "blob:/)
    } finally { loader.destroy() }
})

test('a malformed optional guide link leaves usable landmarks and chapters available', async () => {
    const documents = packageWithBrokenItem(false)
    const root = documents.get('OPS/book.opf').documentElement
    root.children.push(element('guide', NS.opf, {}, [
        element('reference', NS.opf, { type: 'cover', href: 'bad%zz.jpg' }),
        element('reference', NS.opf, { type: 'text', href: 'chapter.xhtml#begin' }),
    ]))
    const book = makeFixtureBook(documents)
    try {
        await book.init()
        assert.equal(book.landmarks[0].href, null)
        assert.equal(book.landmarks[1].href, 'OPS/chapter.xhtml#begin')
        assert.equal(book.resolveHref(book.landmarks[1].href).index, 0)
    } finally { book.destroy() }
})
