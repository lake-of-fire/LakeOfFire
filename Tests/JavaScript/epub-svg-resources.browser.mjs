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

export async function runSVGStylesheetInstructions() {
    const svgNS = 'http://www.w3.org/2000/svg'
    const externalHref = '//invalid.invalid/OPS/ignored.css?sig=a%2Bb&amp;v=1#part'
    const source = `<?xml version="1.0"?>
<?xml-stylesheet type="text/css"  href="first.css" media="screen"?>
<!-- between stylesheet instructions -->
<?custom href="ignored.css"?>
<!DOCTYPE svg>
<?xml-stylesheet title="Literal href='ignored.css'" href='second%23%3F%252F.css?rev=2' type='text/css'?>
<?xml-stylesheet href="#within"?>
<?xml-stylesheet href="${externalHref}"?>
<?XML-stylesheet href="ignored.css"?>
<svg xmlns="${svgNS}"><?xml-stylesheet href="ignored.css"?><rect width="1" height="1"/></svg>
<?xml-stylesheet href="ignored.css"?>`
    const firstCSS = 'rect { fill: red }'
    const secondCSS = 'rect { stroke: blue }'
    const secondPath = 'OPS/second#?%2F.css'
    const entries = new Map([
        ['OPS/art.svg', source],
        ['OPS/first.css', firstCSS],
        [secondPath, secondCSS],
        ['OPS/ignored.css', 'rect { fill: green }'],
    ])
    const reads = []
    const manifest = [...entries.keys()].map(href => ({
        href, mediaType: href.endsWith('.svg') ? 'image/svg+xml' : 'text/css',
    }))
    const loader = new Loader({
        resources: { manifest },
        loadText: async href => { reads.push(href); return entries.get(href) },
        loadBlob: async () => { throw new Error('Unexpected binary archive read') },
    })
    try {
        const url = await loader.loadItem(manifest[0])
        const output = await (await fetch(url)).text()
        const doc = new DOMParser().parseFromString(output, 'image/svg+xml')
        check(!doc.querySelector('parsererror'), 'Rewritten SVG with stylesheet instructions remains valid XML')
        const children = Array.from(doc.childNodes)
        const prolog = children.slice(0, children.indexOf(doc.documentElement))
        const instructions = prolog.filter(node => node instanceof ProcessingInstruction)
        check(instructions.map(node => node.target).join(' ')
            === 'xml-stylesheet custom xml-stylesheet xml-stylesheet xml-stylesheet XML-stylesheet',
        'Prolog instruction order and target spellings are preserved')
        check(prolog.some(node => node.nodeType === Node.COMMENT_NODE) && doc.doctype?.name === 'svg',
            'Comment and doctype remain in the prolog')
        const first = instructions[0].data.match(/^type="text\/css"  href="(blob:[^"]+)" media="screen"$/)?.[1]
        const second = instructions[2].data.match(/^title="Literal href='ignored\.css'" href='(blob:[^']+)' type='text\/css'$/)?.[1]
        check(first, 'The first stylesheet resolves without changing pseudo-attribute whitespace or quotes')
        check(second, 'The second stylesheet resolves after other prolog nodes without changing its title')
        check(await (await fetch(first)).text() === firstCSS, 'The first stylesheet blob has the first archive member')
        check(await (await fetch(second)).text() === secondCSS, 'The second stylesheet blob has the exact escaped archive member')
        check(instructions[1].data === 'href="ignored.css"', 'Unrelated processing instructions remain authored')
        check(instructions[3].data === 'href="#within"', 'Same-document stylesheet references remain authored')
        check(instructions[4].data === `href="https:${externalHref}"`, 'External stylesheet query, escapes and fragment are preserved')
        check(instructions[5].data === 'href="ignored.css"', 'A differently cased target remains authored')
        check(doc.documentElement.firstChild?.data === 'href="ignored.css"', 'Nested processing instructions remain authored')
        check(doc.documentElement.nextSibling?.data === 'href="ignored.css"', 'Post-root processing instructions remain authored')
        check(reads.join(' ') === `OPS/art.svg OPS/first.css ${secondPath}`, 'Only the two packaged stylesheets are read')
        return { passed: true, reads }
    } finally { loader.destroy() }
}

export async function runResponsiveImageReferences() {
    const xhtmlNS = 'http://www.w3.org/1999/xhtml'
    const svgNS = 'http://www.w3.org/2000/svg'
    const local = 'cover%23%3F.png'
    const data = 'data:image/png;base64,a,b'
    const external = '//assets.example/art.png?sig=a%2Bb,more#part'
    const picture = (prefix = '') => `<${prefix}picture>
      <${prefix}source id="source" srcset="${local} 1x, ${external} 2x"/>
      <${prefix}img id="cover" src="${local}" srcset="${local} 1x, ${data} 2x"/>
    </${prefix}picture>`
    const inputs = [
        ['text/html', `<html><body>${picture()}
          <template id="inert"><img srcset="${local} 1x"></template></body></html>`],
        ['application/xhtml+xml', `<html xmlns="${xhtmlNS}"><body>${picture()}</body></html>`],
        ['image/svg+xml', `<svg xmlns="${svgNS}" xmlns:h="${xhtmlNS}">
          <foreignObject>${picture('h:')}</foreignObject><img id="foreign" srcset="${local} 1x"/>
        </svg>`],
    ]
    for (const [mediaType, source] of inputs) {
        const chapter = { href: 'OPS/chapter', mediaType }
        const cover = { href: 'OPS/cover#?.png', mediaType: 'image/png' }
        const reads = []
        const loader = new Loader({
            resources: { manifest: [chapter, cover] },
            loadText: async href => href === chapter.href ? source : null,
            loadBlob: async href => { reads.push(href); return new Blob(['packaged cover'], { type: cover.mediaType }) },
        })
        try {
            const url = await loader.loadItem(chapter)
            const output = await (await fetch(url)).text()
            const doc = new DOMParser().parseFromString(output, mediaType)
            check(!doc.querySelector('parsererror'), `${mediaType} remains parseable after srcset rewriting`)
            const image = doc.getElementById('cover')
            const imageURL = image?.getAttribute('src')
            check(imageURL?.startsWith('blob:'), `${mediaType} fallback image is packaged`)
            check(image.getAttribute('srcset') === `${imageURL} 1x, ${data} 2x`,
                `${mediaType} srcset shares the local image blob and retains the complete data URL`)
            check(doc.getElementById('source')?.getAttribute('srcset') === `${imageURL} 1x, https:${external} 2x`,
                `${mediaType} picture source rewrites local and scheme-relative candidates`)
            if (mediaType === 'text/html') {
                check(doc.getElementById('inert')?.content.firstElementChild?.getAttribute('srcset') === `${local} 1x`,
                    'Inert template content retains its authored candidates')
            } else if (mediaType === 'image/svg+xml') {
                check(doc.getElementById('foreign')?.getAttribute('srcset') === `${local} 1x`,
                    'An element in the SVG namespace is not an HTML responsive image')
            }
            check(reads.join(' ') === cover.href, `${mediaType} repeated image references perform one archive read`)
            check(await (await fetch(imageURL)).text() === 'packaged cover', 'Owned image blob contains the archive bytes')
            loader.unloadItem(chapter)
            check(await fetch(imageURL).catch(() => null) === null, 'Unloading the parent releases the shared image blob')
        } finally { loader.destroy() }
    }
    return { passed: true }
}

