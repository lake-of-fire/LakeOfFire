import { Loader } from '../../Sources/LakeOfFireReader/Resources/Resources/foliate-js/epub.js'

const check = (condition, message) => { if (!condition) throw new Error(message) }

// Run in a browser: parsing, XML serialization, blob fetching and image decoding
// use the real platform. Only archive reads are controlled.
export async function runSVGResourceReferences() {
    const svgNS = 'http://www.w3.org/2000/svg'
    const source = `<!-- cover -->
    <?xml-stylesheet type="text/css" title="A href='decoy.css'" href="base.css"?>
    <?editor href="decoy.css"?>
    <?xml-stylesheet href='more.css' type="text/css"?>
    <?xml-stylesheet href='red&amp;blue.css#day&apos;s&amp;night'?>
    <?xml-stylesheet href="red&#x26;amp;blue.css"?>
    <?xml-stylesheet href="https://example.invalid/style.css?a=1&amp;b=2"?>
    <svg xmlns="${svgNS}" xmlns:xlink="http://www.w3.org/1999/xlink" xmlns:s="${svgNS}" xmlns:foreign="urn:foreign">
      <image id="modern" href="pixel.svg"/>
      <image id="legacy" xlink:href="pixel.svg"/>
      <image id="precedence" href="pixel.svg" xlink:href="missing.svg"/>
      <use id="external" href="sprite.svg#shape"/>
      <use id="local" href="#shape"/>
      <filter id="filter"><feImage id="filterImage" href="pixel.svg"/></filter>
      <a id="navigation" href="chapter.xhtml#target"><text>Next</text></a>
      <s:image id="prefixed" href="pixel.svg"/>
      <linearGradient id="gradient" href="sprite.svg#shape"/>
      <radialGradient id="radial" href="sprite.svg#shape"/>
      <s:pattern id="pattern" href="sprite.svg#shape"/>
      <textPath id="textPath" href="sprite.svg#shape"/>
      <mpath id="motion" href="sprite.svg#shape"/>
      <foreign:image id="foreign" href="missing.svg"/>
      <script id="script" href="missing.svg"/>
      <image id="unavailable" href="unavailable.svg#picture"/>
      <use id="legacyUnavailable" xlink:href="unavailable.svg#shape"/>
      <a id="legacyNavigation" xlink:href="pixel.svg"><text>Open</text></a>
      <g id="shape"><rect width="1" height="1"/></g>
    </svg>`
    const pixels = `<svg xmlns="${svgNS}" width="1" height="1"><rect width="1" height="1" fill="red"/></svg>`
    const texts = new Map([
        ['OPS/art.svg', source],
        ['OPS/base.css', 'svg { color: red }'],
        ['OPS/more.css', 'svg { color: blue }'],
        ['OPS/red&blue.css', 'text { fill: green }'],
        ['OPS/red&amp;blue.css', 'text { fill: purple }'],
        ['OPS/decoy.css', 'svg { color: green }'],
        ['OPS/unavailable.svg', null],
        ['OPS/pixel.svg', pixels],
        ['OPS/sprite.svg', `<svg xmlns="${svgNS}"><g id="shape"><rect width="1" height="1"/></g></svg>`],
    ])
    const reads = []
    const loader = new Loader({
        resources: { manifest: [...texts.keys()].map(href => ({
            href, mediaType: href.endsWith('.css') ? 'text/css' : 'image/svg+xml',
        })) },
        loadText: async href => { reads.push(href); return texts.get(href) },
        loadBlob: async () => { throw new Error('Unexpected binary archive read') },
    })
    try {
        const url = await loader.loadItem({ href: 'OPS/art.svg', mediaType: 'image/svg+xml' })
        const output = await (await fetch(url)).text()
        const doc = new DOMParser().parseFromString(output, 'image/svg+xml')
        check(!doc.querySelector('parsererror'), 'Rewritten SVG remains valid XML')
        const [first, editor, second, ampersand, literal, remote] =
            [...doc.childNodes].filter(node => node.nodeType === 7)
        check(first.data.endsWith('"') && first.data.includes(' href="blob:'), 'First CSS file resolves')
        check(second.data.startsWith("href='blob:"), 'Second CSS file resolves')
        const ampersandURL = ampersand.data.match(/^href='(blob:[^'#]+)#day&apos;s&amp;night'$/)?.[1]
        const literalURL = literal.data.match(/^href="(blob:[^"]+)"$/)?.[1]
        check(ampersandURL && literalURL && ampersandURL !== literalURL,
            'Stylesheet instructions escape their fragment and resolve distinct decoded filenames')
        check((await (await fetch(ampersandURL)).text()).includes('green'), 'Decode the ampersand filename')
        check((await (await fetch(literalURL)).text()).includes('purple'), 'Decode the literal entity filename once')
        check(remote.data === 'href="https://example.invalid/style.css?a=1&amp;b=2"',
            'Leave an unchanged remote stylesheet instruction verbatim')
        check(editor.data === 'href="decoy.css"' && !reads.includes('OPS/decoy.css'),
            'Other instructions and quoted pseudo-attributes remain untouched')
        const href = id => doc.getElementById(id).getAttribute('href')
        check(href('modern')?.startsWith('blob:'), 'SVG image href must resolve from the archive')
        check(href('precedence') === href('modern'), 'Modern href takes precedence over legacy xlink')
        check(href('filterImage') === href('modern'), 'Filter image href must share the packaged resource')
        check(href('external')?.startsWith('blob:') && href('external').endsWith('#shape'),
            'External SVG use resolves the archive resource and preserves its fragment')
        check(href('prefixed') === href('modern'), 'Prefixed SVG resource names resolve in their namespace')
        for (const id of ['gradient', 'radial', 'pattern', 'textPath', 'motion']) {
            check(href(id) === href('external'), 'Broader SVG resource users preserve shared fragment URLs: ' + id)
        }
        check(href('foreign') === 'missing.svg', 'Foreign resource-like elements remain authored')
        check(href('script') === 'missing.svg', 'Script href remains authored')
        check(href('unavailable') === 'unavailable.svg#picture', 'Null replacements preserve the original reference')
        const xlink = id => doc.getElementById(id).getAttributeNS('http://www.w3.org/1999/xlink', 'href')
        check(xlink('legacyUnavailable') === 'unavailable.svg#shape', 'Unavailable legacy references stay authored')
        check(xlink('legacyNavigation') === 'pixel.svg', 'Legacy navigation is not an image dependency')
        check(href('local') === '#shape', 'Local fragment references remain local')
        check(href('navigation') === 'chapter.xhtml#target', 'SVG navigation links remain authored')
        check(doc.getElementById('legacy').getAttributeNS('http://www.w3.org/1999/xlink', 'href')
            === href('modern'), 'Legacy resource links continue to resolve')
        check(reads.filter(path => path === 'OPS/pixel.svg').length === 1, 'Repeated resources share one cached URL')
        check(!reads.includes('OPS/missing.svg'), 'Ignored legacy href must not load')
        const image = new Image()
        image.src = href('modern')
        await image.decode()
        check(image.naturalWidth === 1 && image.naturalHeight === 1, 'Rewritten image bytes decode')
        return { passed: true, reads }
    } finally { loader.destroy() }
}

