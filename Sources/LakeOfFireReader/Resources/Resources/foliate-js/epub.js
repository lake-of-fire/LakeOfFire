import { selectedEbookPackageDocument } from './ebook-native-source-request.js'
import * as CFI from './epubcfi.js'

const NS = {
    CONTAINER: 'urn:oasis:names:tc:opendocument:xmlns:container',
    XHTML: 'http://www.w3.org/1999/xhtml',
    OPF: 'http://www.idpf.org/2007/opf',
    EPUB: 'http://www.idpf.org/2007/ops',
    DC: 'http://purl.org/dc/elements/1.1/',
    DCTERMS: 'http://purl.org/dc/terms/',
    ENC: 'http://www.w3.org/2001/04/xmlenc#',
    NCX: 'http://www.daisy.org/z3986/2005/ncx/',
    XLINK: 'http://www.w3.org/1999/xlink',
    SMIL: 'http://www.w3.org/ns/SMIL',
    SVG: 'http://www.w3.org/2000/svg',
}

// Navigation and script links remain authored. Match prefixed SVG names by namespace.
const svgResourceElements = new Set([
    'image', 'use', 'feImage', 'linearGradient', 'radialGradient', 'pattern', 'textPath', 'mpath',
])

const MIME = {
    XML: 'application/xml',
    NCX: 'application/x-dtbncx+xml',
    XHTML: 'application/xhtml+xml',
    HTML: 'text/html',
    CSS: 'text/css',
    SVG: 'image/svg+xml',
    JS: /\/(x-)?(javascript|ecmascript)/,
}

// Rendering and detached search/navigation documents must interpret malformed
// XHTML identically. Preserve SVG/XML parsing rather than treating those as HTML.
const parseContentDocument = (parser, source, mediaType) => {
    let doc = parser.parseFromString(source, mediaType)
    const parserError = mediaType === MIME.XHTML ? doc.querySelector('parsererror') : null
    if (parserError) {
        console.warn(parserError.innerText)
        mediaType = MIME.HTML
        doc = parser.parseFromString(source, mediaType)
    }
    return { doc, mediaType }
}

// convert to camel case
const camel = x => x.toLowerCase().replace(/[-:](.)/g, (_, g) => g.toUpperCase())

// strip and collapse ASCII whitespace
// https://infra.spec.whatwg.org/#strip-and-collapse-ascii-whitespace
const normalizeWhitespace = str => str ? str
    .replace(/[\t\n\f\r ]+/g, ' ')
    .replace(/^[\t\n\f\r ]+/, '')
    .replace(/[\t\n\f\r ]+$/, '') : ''

const filterAttribute = (attr, value, isList) => isList ?
    el => el.getAttribute(attr)?.split(/\s/)?.includes(value) :
    typeof value === 'function' ?
    el => value(el.getAttribute(attr)) :
    el => el.getAttribute(attr) === value

const getAttributes = (...xs) => el =>
    el ? Object.fromEntries(xs.map(x => [camel(x), el.getAttribute(x)])) : null

const getElementText = el => normalizeWhitespace(el?.textContent)

const childGetter = (doc, ns) => {
    // ignore the namespace if it doesn't appear in document at all
    const useNS = doc.lookupNamespaceURI(null) === ns || doc.lookupPrefix(ns)
    const f = useNS ?
        (el, name) => el => el.namespaceURI === ns && el.localName === name :
        (el, name) => el => el.localName === name
    return {
        $: (el, name) => [...el.children].find(f(el, name)),
        $$: (el, name) => [...el.children].filter(f(el, name)),
        $$$: useNS ?
            (el, name) => [...el.getElementsByTagNameNS(ns, name)] : (el, name) => [...el.getElementsByTagName(name)],
    }
}

const isExternal = uri => /^(?!blob:)[a-z][a-z\d+.-]*:/i.test(uri)

const archiveURLBase = 'https://invalid.invalid/'
const normalizeURLReference = url => url
    .replace(/^[\u0000-\u0020]+|[\u0000-\u0020]+$/g, '')
    .replace(/[\t\n\r]/g, '')

// Archive identities are raw names. URI references stay encoded until an
// exact storage lookup; a literal "%20" must never become a space twice.
const archivePathToURI = path => path.split('/').map(encodeURIComponent).join('/')
const decodeArchivePath = path => path.split('/').map(component => {
    const decoded = decodeURIComponent(component)
    if (/[\\/]/.test(decoded)) throw new URIError('Encoded archive path separator')
    return decoded
}).join('/')
const uriToArchivePath = href => {
    const { resourceHref } = splitInternalResourceReference(href)
    if (isExternal(resourceHref)) return resourceHref
    return decodeArchivePath(resourceHref)
}

// relativeTo is always a raw archive path, never an already encoded URI.
const resolveURL = (url, relativeTo) => {
    if (isExternal(url)) return url
    const reference = normalizeURLReference(url)
    if (isExternal(reference) || /^blob:/i.test(reference)) return reference
    try {
        // An authored authority is external even if it names the synthetic host.
        if (reference.startsWith('//')) return new URL(reference, archiveURLBase).href
        if (/^[\\/]{2}/.test(reference)) throw new URIError('Invalid archive URI reference')
        // Check before URL dot-segment normalization can discard the component.
        if (/%(?:2f|5c)/i.test(splitInternalResourceReference(reference).resourceHref))
            throw new URIError('Encoded archive path separator')
        const url = new URL(reference, archiveURLBase + archivePathToURI(relativeTo))
        return `${archivePathToURI(decodeArchivePath(url.pathname.slice(1)))}${url.hash}`
    } catch (error) {
        if (error instanceof TypeError)
            throw new URIError('Invalid archive URI reference')
        throw error
    }
}

const resolveArchiveResourcePath = (href, base) => {
    if (typeof href !== 'string') return null
    const reference = normalizeURLReference(href)
    if (!reference || /^[?#]/.test(reference)) return null
    try {
        const resolved = resolveURL(reference, base)
        if (isExternal(resolved) || /^blob:/i.test(resolved)) return null
        return uriToArchivePath(resolved)
    } catch (error) {
        if (error instanceof URIError) return null
        throw error
    }
}

const xmlStylesheetHref = data => {
    // Consume quoted pseudo-attributes in order so text inside another value
    // cannot be mistaken for the stylesheet href.
    const attributes = /(?:^|[\t\n\r ]+)([^=\t\n\r "'<>]+)[\t\n\r ]*=[\t\n\r ]*(["'])(.*?)\2/gsy
    for (const match of data.matchAll(attributes)) {
        const [attribute, name, quote, value] = match
        if (name === 'href') return { value, quote, start: match.index + attribute.length - value.length - 1 }
    }
}

const isSrcsetWhitespace = code => code === 0x20 || code === 0x09
    || code === 0x0a || code === 0x0c || code === 0x0d

const manabiEpubReaderLoadLog = (stage, payload = {}) => {
    try {
        void stage
        void payload
    } catch (_error) {}
}

const manabiPerfNow = () => {
    try {
        return performance?.now?.() ?? Date.now()
    } catch (_error) {
        return Date.now()
    }
}

const manabiRoundMs = value => Number.isFinite(value) ? Math.round(value) : null

// like `path.relative()` in Node.js
const pathRelative = (from, to) => {
    if (!from) return to
    const as = from.replace(/\/$/, '').split('/')
    const bs = to.replace(/\/$/, '').split('/')
    const i = (as.length > bs.length ? as : bs).findIndex((_, i) => as[i] !== bs[i])
    return i < 0 ? '' : Array(as.length - i).fill('..').concat(bs.slice(i)).join('/')
}

const pathDirname = str => str.slice(0, str.lastIndexOf('/') + 1)

// replace asynchronously and sequentially
// same techinque as https://stackoverflow.com/a/48032528
const replaceSeries = async (str, regex, f) => {
    const matches = []
    str.replace(regex, (...args) => (matches.push(args), null))
    const results = []
    for (const args of matches) results.push(await f(...args))
    return str.replace(regex, () => results.shift())
}

const regexEscape = str => str.replace(/[-/\\^$*+?.()|[\]{}]/g, '\\$&')

// Keep strings, comments and complete URL tokens out of layout substitutions.
// Quoted strings consume one escaped character at a time. Unquoted URLs also
// consume the whitespace terminator of a hex escape as part of the URL.
const cssEscapePattern = /\\(?:\r\n|[\s\S])/.source
const cssUnquotedURLPattern = /(?:\\[0-9a-f]{1,6}(?:\r\n|[\t\n\f\r ])|\\[^\n\r\f]|[^"'()\\\s])*/.source
const cssStringPattern = String.raw`"(?:${cssEscapePattern}|[^"\\\n\r\f])*"|'(?:${cssEscapePattern}|[^'\\\n\r\f])*'`
const cssCommentPattern = /\/\*[\s\S]*?(?:\*\/|$)/.source
const cssIdentifierEscapePattern = /\\(?:[0-9a-f]{1,6}(?:\r\n|[\t\n\f\r ])?|[^\n\r\f])/.source
const cssIdentifierPattern = String.raw`(?:[-_a-z\u0080-\uffff]|${cssIdentifierEscapePattern})(?:[-\w\u0080-\uffff]|${cssIdentifierEscapePattern})*`
const cssNumberPattern = /[+-]?(?:\d*\.\d+|\d+)(?:e[+-]?\d+)?/.source
const cssViewportDimension = new RegExp(`^(${cssNumberPattern})(vw|vh)$`, 'i')
const cssPropertyColon = new RegExp(String.raw`^(?:\s|${cssCommentPattern})*:`)
const cssGroupingRule = /^@(?:media|supports|container|layer|document|scope|starting-style|(?:-\w+-)?keyframes)$/i
const cssTokens = new RegExp([
    cssCommentPattern,
    String.raw`@import(?:[\t\n\f\r ]|${cssCommentPattern})*(${cssStringPattern})`,
    String.raw`url\([\t\n\f\r ]*(${cssStringPattern}|${cssUnquotedURLPattern})[\t\n\f\r ]*\)`,
    cssStringPattern,
    // Consume complete dimensions and names. A unit-like suffix in a class,
    // hash, custom property, animation name or longer unit is not a viewport unit.
    String.raw`${cssNumberPattern}(?:${cssIdentifierPattern}|%)?`,
    String.raw`#(?:[-\w\u0080-\uffff]|${cssIdentifierEscapePattern})+`,
    String.raw`@?${cssIdentifierPattern}`,
    /\s+/.source,
    /[\s\S]/.source,
].join('|'), 'gi')

// A nested type selector may also begin with an identifier and colon. Its
// following rule block distinguishes it from a property declaration. Protected
// strings/comments/URLs remain single tokens while looking for that delimiter.
const cssDeclarationFollows = (source, start) => {
    const tokens = new RegExp(cssTokens.source, cssTokens.flags)
    tokens.lastIndex = start
    let depth = 0
    for (const match of source.matchAll(tokens)) {
        const token = match[0]
        if (token === '(' || token === '[') depth++
        else if (token === ')' || token === ']') {
            if (!depth) return true
            depth--
        }
        else if (!depth && token === '{') return false
        else if (!depth && (token === ';' || token === '}')) return true
    }
    return true
}

const decodeCSSURL = token => {
    const value = /^["']/.test(token) ? token.slice(1, -1) : token
    return value.replace(/\\(?:([0-9a-f]{1,6})(?:\r\n|[\t\n\f\r ])?|(\r\n|[\n\r\f])|([\s\S]))/gi,
        (_, hex, newline, character) => {
            if (!hex) return newline ? '' : character
            const codePoint = parseInt(hex, 16)
            return !codePoint || codePoint > 0x10ffff
                || (codePoint >= 0xd800 && codePoint <= 0xdfff)
                ? '\ufffd' : String.fromCodePoint(codePoint)
        })
}

const quoteCSSURL = url => '"' + url.replace(/["\\\n\r\f]/g, character => ({
    '"': '\\"', '\\': '\\\\', '\n': '\\a ', '\r': '\\d ', '\f': '\\c ',
})[character]) + '"'

const LANGS = {
    attrs: ['dir', 'xml:lang']
}
const ALTS = {
    name: 'alternate-script',
    many: true,
    ...LANGS,
    props: ['file-as']
}
const CONTRIB = {
    many: true,
    ...LANGS,
    props: [{
        name: 'role',
        many: true,
        attrs: ['scheme']
    }, 'file-as', ALTS],
}
const METADATA = [{
        name: 'title',
        many: true,
        ...LANGS,
        props: ['title-type', 'display-seq', 'file-as', ALTS],
    },
    {
        name: 'identifier',
        many: true,
        props: [{
            name: 'identifier-type',
            attrs: ['scheme']
        }],
    },
    {
        name: 'language',
        many: true
    },
    {
        name: 'creator',
        ...CONTRIB
    },
    {
        name: 'contributor',
        ...CONTRIB
    },
    {
        name: 'publisher',
        ...LANGS,
        props: ['file-as', ALTS]
    },
    {
        name: 'description',
        ...LANGS,
        props: [ALTS]
    },
    {
        name: 'rights',
        ...LANGS,
        props: [ALTS]
    },
    {
        name: 'date'
    },
    {
        name: 'dcterms:modified',
        type: 'meta'
    },
    {
        name: 'subject',
        many: true,
        ...LANGS,
        props: ['term', 'authority', ALTS]
    },
    {
        name: 'belongs-to-collection',
        type: 'meta',
        many: true,
        ...LANGS,
        props: [
            'collection-type', 'group-position', 'dcterms:identifier', 'file-as',
            ALTS, {
                name: 'belongs-to-collection',
                recursive: true
            },
        ],
    },
]

const getMetadata = opf => {
    const {
        $,
        $$
    } = childGetter(opf, NS.OPF)
    const $metadata = $(opf.documentElement, 'metadata')
    const els = $metadata ? Array.from($metadata.children) : []
    const refinementsByID = new Map()
    for (const el of els) {
        const reference = el.getAttribute('refines')
        if (!reference?.startsWith('#')) continue
        let id
        // XML parsing leaves URL fragments encoded. Decode once, without
        // normalizing or decoding the literal XML ID being referenced.
        try { id = decodeURIComponent(reference.slice(1)) }
        catch (error) {
            if (!(error instanceof URIError)) throw error
            continue
        }
        if (!id) continue
        const refinements = refinementsByID.get(id)
        if (refinements) refinements.push(el)
        else refinementsByID.set(id, [el])
    }
    const activeValues = new Set()
    const getValue = (obj, el) => {
        if (!el) return null
        const {
            props = [], attrs = []
        } = obj
        const value = getElementText(el)
        if (!props.length && !attrs.length) return value
        activeValues.add(el)
        try {
            const id = el.getAttribute('id')
            // Invalid duplicate IDs can expose collection cycles. Omit only
            // this path's back-edges, retaining other roots and refinements.
            const refines = (refinementsByID.get(id) ?? [])
                .filter(el => !activeValues.has(el))
            const result = Object.fromEntries([
                    ['value', value]
                ]
                .concat(props.map(prop => {
                    const {
                        many,
                        recursive
                    } = prop
                    const name = typeof prop === 'string' ? prop : prop.name
                    const filter = filterAttribute('property', name)
                    const subobj = recursive ? obj : prop
                    return [camel(name), many ?
                        refines.filter(filter).map(el => getValue(subobj, el)) :
                        getValue(subobj, refines.find(filter))
                    ]
                }))
                .concat(attrs.map(attr => [camel(attr), el.getAttribute(attr)])))
            // EPUB 2 stored contributor details as namespaced attributes.
            // Hybrid packages can provide newer refinements for either field.
            if (obj.name === 'creator' || obj.name === 'contributor') {
                const role = el.getAttributeNS?.(NS.OPF, 'role')?.trim()
                if (!result.role.length && role) result.role = [{ value: role, scheme: null }]
                result.fileAs ??= el.getAttributeNS?.(NS.OPF, 'file-as')?.trim() || null
            }
            return result
        } finally {
            activeValues.delete(el)
        }
    }
    const arr = els.filter(filterAttribute('refines', null))
    const metadata = Object.fromEntries(METADATA.map(obj => {
        const {
            type,
            name,
            many
        } = obj
        const filter = type === 'meta' ?
            el => el.namespaceURI === NS.OPF && el.getAttribute('property') === name :
            el => el.namespaceURI === NS.DC && el.localName === name
        return [camel(name), many ? arr.filter(filter).map(el => getValue(obj, el)) :
            getValue(obj, arr.find(filter))
        ]
    }))

    const getProperties = prefix => Object.fromEntries(($metadata ? $$($metadata, 'meta') : [])
        .filter(filterAttribute('refines', null))
        .filter(filterAttribute('property', x => x?.startsWith(prefix)))
        .map(el => [el.getAttribute('property').replace(prefix, ''),
            getElementText(el)
        ]))
    const rendition = getProperties('rendition:')
    const media = getProperties('media:')
    return {
        metadata,
        rendition,
        media
    }
}

const resolveOptionalReference = (href, resolve) => {
    if (!href) return null
    try { return resolve(href) }
    catch (error) {
        if (error instanceof URIError) return null
        throw error
    }
}

const embeddedNavigationContent = new Set([
    'audio', 'canvas', 'embed', 'iframe', 'img', 'math', 'object', 'svg', 'video',
])

const getNavigationLabel = element => {
    if (!element) return ''

    const collectText = node => {
        if (node.nodeType === 3 || node.nodeType === 4) {
            return { text: node.textContent, missingAlternative: false }
        }
        if (node.nodeType !== 1) return { text: '', missingAlternative: false }

        let text = node.textContent
        let missingAlternative = false
        if (node.children.length) {
            text = ''
            for (const child of node.childNodes) {
                const result = collectText(child)
                text += result.text
                missingAlternative ||= result.missingAlternative
            }
        }
        if (!embeddedNavigationContent.has(node.localName)
            || (!missingAlternative && normalizeWhitespace(text))) {
            return { text, missingAlternative }
        }

        // An explicit empty alt is intentional and takes precedence over title.
        const alt = node.getAttribute('alt')
        if (alt !== null) return { text: alt, missingAlternative: false }
        const title = node.getAttribute('title')
        if (normalizeWhitespace(title)) return { text: title, missingAlternative: false }
        return { text, missingAlternative: true }
    }

    const { text, missingAlternative } = collectText(element)
    const label = normalizeWhitespace(text)
    return missingAlternative || !label
        ? normalizeWhitespace(element.getAttribute('title')) || label
        : label
}

const parseNav = (doc, resolve = f => f) => {
    const {
        $,
        $$,
        $$$
    } = childGetter(doc, NS.XHTML)
    const resolveHref = href => resolveOptionalReference(href, resolve)
    const parseLI = getType => $li => {
        const $a = $($li, 'a') ?? $($li, 'span')
        const $ol = $($li, 'ol')
        const href = resolveHref($a?.getAttribute('href'))
        const label = getNavigationLabel($a)
        const result = {
            label,
            href,
            subitems: parseOL($ol)
        }
        if (getType) result.type = $a?.getAttributeNS(NS.EPUB, 'type')?.split(/\s/)
        return result
    }
    const parseOL = ($ol, getType) => $ol ? $$($ol, 'li').map(parseLI(getType)) : null
    const parseNav = ($nav, getType) => parseOL($($nav, 'ol'), getType)

    const $$nav = $$$(doc, 'nav')
    let toc = null,
        pageList = null,
        landmarks = null,
        others = []
    for (const $nav of $$nav) {
        const type = $nav.getAttributeNS(NS.EPUB, 'type')?.split(/\s/) ?? []
        if (type.includes('toc')) toc ??= parseNav($nav)
        else if (type.includes('page-list')) pageList ??= parseNav($nav)
        else if (type.includes('landmarks')) landmarks ??= parseNav($nav, true)
        else others.push({
            label: getElementText($nav.firstElementChild),
            type,
            list: parseNav($nav),
        })
    }
    return {
        toc,
        pageList,
        landmarks,
        others
    }
}

const parseNCX = (doc, resolve = f => f) => {
    const {
        $,
        $$
    } = childGetter(doc, NS.NCX)
    const resolveHref = href => resolveOptionalReference(href, resolve)
    const parseItem = el => {
        const $label = $(el, 'navLabel')
        const $content = $(el, 'content')
        const label = getElementText($label)
        const href = resolveHref($content?.getAttribute('src'))
        if (el.localName === 'navPoint') {
            const els = $$(el, 'navPoint')
            return {
                label,
                href,
                subitems: els.length ? els.map(parseItem) : null
            }
        }
        return {
            label,
            href
        }
    }
    const parseList = (el, itemName) => $$(el, itemName).map(parseItem)
    const getSingle = (container, itemName) => {
        const $container = $(doc.documentElement, container)
        return $container ? parseList($container, itemName) : null
    }
    return {
        toc: getSingle('navMap', 'navPoint'),
        pageList: getSingle('pageList', 'pageTarget'),
        others: $$(doc.documentElement, 'navList').map(el => ({
            label: getElementText($(el, 'navLabel')),
            list: parseList(el, 'navTarget'),
        })),
    }
}

const parseClock = str => {
    if (!str) return
    const parts = str.split(':').map(x => parseFloat(x))
    if (parts.length === 3) {
        const [h, m, s] = parts
        return h * 60 * 60 + m * 60 + s
    }
    if (parts.length === 2) {
        const [m, s] = parts
        return m * 60 + s
    }
    const unit = str.replace(/^[\d.]+/, '')
    const n = parseFloat(str)
    const f = unit === 'h' ? 60 * 60 :
        unit === 'min' ? 60 :
        unit === 'ms' ? .001 :
        1
    return n * f
}

const parseSMIL = (doc, resolve = f => f) => {
    const {
        $,
        $$$
    } = childGetter(doc, NS.SMIL)
    const resolveHref = href => resolveOptionalReference(href, resolve)
    return $$$(doc, 'par').map($par => {
        const textSource = $($par, 'text')?.getAttribute('src') ?? ''
        const { fragment } = splitInternalResourceReference(textSource)
        let id
        try { id = fragment ? decodeURIComponent(fragment.slice(1)) : undefined }
        catch (error) { if (!(error instanceof URIError)) throw error }
        const $audio = $($par, 'audio')
        return $audio ? {
            id,
            audio: {
                src: resolveHref($audio.getAttribute('src')),
                clipBegin: parseClock($audio.getAttribute('clipBegin')),
                clipEnd: parseClock($audio.getAttribute('clipEnd')),
            },
        } : {
            id
        }
    })
}

const isUUID = /([0-9a-f]{8})-([0-9a-f]{4})-([0-9a-f]{4})-([0-9a-f]{4})-([0-9a-f]{12})/i

const getUUID = opf => {
    for (const el of opf.getElementsByTagNameNS(NS.DC, 'identifier')) {
        const [id] = getElementText(el).split(':').slice(-1)
        if (isUUID.test(id)) return id
    }
    return ''
}

const getIdentifier = opf => getElementText(
    opf.getElementById(opf.documentElement.getAttribute('unique-identifier')) ??
    opf.getElementsByTagNameNS(NS.DC, 'identifier')[0])

// https://www.w3.org/publishing/epub32/epub-ocf.html#sec-resource-obfuscation
const deobfuscate = async (key, length, blob) => {
    const array = new Uint8Array(await blob.slice(0, length).arrayBuffer())
    length = Math.min(length, array.length)
    for (var i = 0; i < length; i++) array[i] = array[i] ^ key[i % key.length]
    return new Blob([array, blob.slice(length)], {
        type: blob.type
    })
}

const WebCryptoSHA1 = async (str) => {
    const data = new TextEncoder().encode(str)
    const buffer = await globalThis.crypto.subtle.digest('SHA-1', data)
    return new Uint8Array(buffer)
}

const deobfuscators = (sha1 = WebCryptoSHA1) => ({
    'http://www.idpf.org/2008/embedding': {
        key: opf => sha1(getIdentifier(opf)
            // eslint-disable-next-line no-control-regex
            .replaceAll(/[\u0020\u0009\u000d\u000a]/g, '')),
        decode: (key, blob) => deobfuscate(key, 1040, blob),
    },
    'http://ns.adobe.com/pdf/enc#RC': {
        key: opf => {
            const uuid = getUUID(opf).replaceAll('-', '')
            return Uint8Array.from({
                    length: 16
                }, (_, i) =>
                parseInt(uuid.slice(i * 2, i * 2 + 2), 16))
        },
        decode: (key, blob) => deobfuscate(key, 1024, blob),
    },
})

class Encryption {
    #uris = new Map()
    #decoders = new Map()
    #algorithms
    constructor(algorithms) {
        this.#algorithms = algorithms
    }
    async init(encryption, opf) {
        if (!encryption) return
        const data = Array.from(
            encryption.getElementsByTagNameNS(NS.ENC, 'EncryptedData'), el => ({
                algorithm: el.getElementsByTagNameNS(NS.ENC, 'EncryptionMethod')[0]
                    ?.getAttribute('Algorithm'),
                uri: el.getElementsByTagNameNS(NS.ENC, 'CipherReference')[0]
                    ?.getAttribute('URI'),
            }))
        for (const {
                algorithm,
                uri
            }
            of data) {
            if (typeof uri !== 'string' || !uri) continue
            let path
            try { path = uriToArchivePath(resolveURL(uri, '')) }
            catch (error) {
                // Optional obfuscation metadata cannot make otherwise readable
                // chapters unavailable or turn an encoded separator into an alias.
                if (error instanceof URIError) continue
                throw error
            }
            if (!this.#decoders.has(algorithm)) {
                const algo = this.#algorithms[algorithm]
                if (!algo) {
                    console.warn('Unknown encryption algorithm')
                    continue
                }
                const key = await algo.key(opf)
                this.#decoders.set(algorithm, blob => algo.decode(key, blob))
            }
            this.#uris.set(path, algorithm)
        }
    }
    getDecoder(uri) {
        return this.#decoders.get(this.#uris.get(uri)) ?? (x => x)
    }
}

class Resources {
    #spineItemRefs
    constructor({
        opf,
        resolveHref
    }) {
        this.opf = opf
        const {
            $,
            $$,
            $$$
        } = childGetter(opf, NS.OPF)

        const $manifest = $(opf.documentElement, 'manifest')
        const $spine = $(opf.documentElement, 'spine')
        this.#spineItemRefs = $spine ? $$($spine, 'itemref') : []

        this.manifest = ($manifest ? $$($manifest, 'item') : [])
            .map(getAttributes('href', 'id', 'media-type', 'properties', 'media-overlay'))
            .map(item => {
                item.href = item.href ? uriToArchivePath(resolveHref(item.href)) : null
                item.properties = item.properties?.split(/\s/)
                return item
            })
        this.spine = this.#spineItemRefs
            .map(getAttributes('idref', 'id', 'linear', 'properties'))
            .map(item => (item.properties = item.properties?.split(/\s/), item))
        this.pageProgressionDirection = $spine
            ?.getAttribute('page-progression-direction') ?? null

        this.navPath = this.getItemByProperty('nav')?.href
        this.ncxPath = (this.getItemByID($spine?.getAttribute('toc')) ??
            this.manifest.find(item => item.href && item.mediaType === MIME.NCX))?.href

        const $guide = $(opf.documentElement, 'guide')
        if ($guide) this.guide = $$($guide, 'reference')
            .map(getAttributes('type', 'title', 'href'))
            .map(({
                type,
                title,
                href
            }) => ({
                label: title,
                type: type ? type.split(/\s/) : [],
                href: resolveOptionalReference(href, resolveHref),
            }))

        this.cover = this.getItemByProperty('cover-image')
            // EPUB 2 compat
            ??
            this.getItemByID($$$(opf, 'meta')
                .find(filterAttribute('name', 'cover'))
                ?.getAttribute('content')) ??
            this.getItemByHref(uriToArchivePath(this.guide
                ?.find(ref => ref.type.includes('cover'))?.href ?? ''))

        this.cfis = this.#spineItemRefs.length ? CFI.fromElements(this.#spineItemRefs) : []
    }
    getItemByID(id) {
        if (!id) return
        return this.manifest.find(item => item.href && item.id === id)
    }
    getItemByHref(href) {
        return this.manifest.find(item => item.href === href)
    }
    getItemByProperty(prop) {
        return this.manifest.find(item => item.href && item.properties?.includes(prop))
    }
    resolveCFI(cfi) {
        const parts = CFI.parse(cfi)
        const top = (parts.parent ?? parts).shift()
        let $itemref = CFI.toElement(this.opf, top)
        // Only retry a bad ID assertion when it resolves outside the spine itemrefs.
        // mainly because Epub.js used to generate wrong ID assertions
        // https://github.com/futurepress/epub.js/issues/1236
        if ($itemref && $itemref.localName !== 'itemref' && Array.isArray(top) && top.length > 0) {
            top[top.length - 1].id = null
            $itemref = CFI.toElement(this.opf, top)
        }
        // A CFI identifies one occurrence, even when several spine
        // entries reference the same manifest resource.
        const index = this.#spineItemRefs.indexOf($itemref)
        // A section-only CFI is emitted before a rendered range is available.
        // It still names the section start after its OPF path is consumed.
        const sectionStart = Array.isArray(parts) && parts.every(path => path.length === 0)
        const anchor = sectionStart ? () => 0 : doc => CFI.toRange(doc, parts)
        return {
            index,
            anchor
        }
    }
}

const splitInternalResourceReference = href => {
    const queryIndex = href.indexOf('?')
    const fragmentIndex = href.indexOf('#')
    let resourceEnd = href.length
    if (queryIndex >= 0) resourceEnd = Math.min(resourceEnd, queryIndex)
    if (fragmentIndex >= 0) resourceEnd = Math.min(resourceEnd, fragmentIndex)
    return {
        resourceHref: href.slice(0, resourceEnd),
        fragment: fragmentIndex >= 0 ? href.slice(fragmentIndex) : '',
    }
}

// ProcessingInstruction.data keeps XML references verbatim. Decode the quoted
// pseudo-attribute once, before interpreting URI fragments and percent escapes.
const stylesheetHref = (value, quote) => {
    if (!value.includes('&')) return value
    const xml = new DOMParser().parseFromString(`<link href=${quote}${value}${quote}/>`, MIME.XML)
    return xml.querySelector('parsererror') ? null : xml.documentElement.getAttribute('href')
}

// A replacement URL can still carry the publisher's fragment. PI data is
// serialized verbatim, so protect its quote delimiter and the PI terminator.
const escapeStylesheetHref = (value, quote) => value
    .replaceAll('&', '&amp;').replaceAll('<', '&lt;').replaceAll('>', '&gt;')
    .replaceAll(quote, quote === '"' ? '&quot;' : '&apos;')

export class Loader {
    #cache = new Map()
    #children = new Map()
    #refCount = new Map()
    #pendingLoads = new Map()
    #loadDependencies = new Map()
    #destroyed = false
    allowScript = false
    constructor({
        loadText,
        loadBlob,
        resources,
        replaceText,
        replaceURL
    }) {
        this.loadText = loadText
        this.loadBlob = loadBlob
        this.manifest = resources.manifest
        this.assets = resources.manifest
        this.replaceText = replaceText
        this.replaceURL = replaceURL
        // needed only when replacing in (X)HTML w/o parsing (see below)
        //.filter(({ mediaType }) => ![MIME.XHTML, MIME.HTML].includes(mediaType))
    }
    createURL(href, data, type, parent, cacheKey = href) {
        if (this.#destroyed || data == null) return ''
        const url = URL.createObjectURL(new Blob([data], {
            type
        }))
        try {
            globalThis.__manabiBlobResourceMap ??= new Map()
            globalThis.__manabiBlobResourceMap.set(url, {
                href,
                type,
                parent: parent ?? null,
                bytes: data?.byteLength ?? data?.length ?? null,
            })
        } catch (_error) {}
        this.#cache.set(cacheKey, url)
        this.#refCount.set(cacheKey, 1)
        if (parent) {
            const childList = this.#children.get(parent)
            if (childList) childList.push(cacheKey)
            else this.#children.set(parent, [cacheKey])
        }
        return url
    }
    createDirectURL(href, url, parent) {
        if (this.#destroyed || !url) return ''
        this.#cache.set(href, url)
        this.#refCount.set(href, 1)
        if (parent) {
            const childList = this.#children.get(parent)
            if (childList) childList.push(href)
            else this.#children.set(parent, [href])
        }
        return url
    }
    ref(href, parent) {
        if (this.#destroyed || !this.#cache.has(href)) return null
        if (!parent) {
            this.#refCount.set(href, this.#refCount.get(href) + 1)
            return this.#cache.get(href)
        }
        const childList = this.#children.get(parent)
        if (!childList?.includes(href)) {
            this.#refCount.set(href, this.#refCount.get(href) + 1)
            //console.log(`referencing ${href}, now ${this.#refCount.get(href)}`)
            if (childList) childList.push(href)
            else this.#children.set(parent, [href])
        }
        return this.#cache.get(href)
    }
    unref(href) {
        if (!this.#refCount.has(href)) return
        const count = this.#refCount.get(href) - 1
        //console.log(`unreferencing ${href}, now ${count}`)
        if (count < 1) {
            //console.log(`unloading ${href}`)
            const url = this.#cache.get(href)
            try {
                globalThis.__manabiBlobResourceMap?.delete?.(url)
            } catch (_error) {}
            if (typeof url === 'string' && url.startsWith('blob:')) URL.revokeObjectURL(url)
            this.#cache.delete(href)
            this.#refCount.delete(href)
            // unref children
            const childList = this.#children.get(href)
            if (childList)
                while (childList.length) this.unref(childList.pop())
            this.#children.delete(href)
        } else this.#refCount.set(href, count)
    }
    #rollbackUncommittedChildren(parent, retainedChildren) {
        const childList = this.#children.get(parent)
        if (!childList?.length) return
        const retained = []
        for (const child of childList) {
            if (retainedChildren.has(child)) retained.push(child)
            else this.unref(child)
        }
        if (retained.length) this.#children.set(parent, retained)
        else this.#children.delete(parent)
    }
    // load manifest item, recursively loading all resources as needed
    #dependsOn(from, target, visited = new Set()) {
        if (from === target) return true
        if (visited.has(from)) return false
        visited.add(from)
        for (const child of this.#loadDependencies.get(from)?.keys() ?? []) {
            if (this.#dependsOn(child, target, visited)) return true
        }
        return false
    }
    async loadItem(item, parents = []) {
        if (this.#destroyed || !item) return null
        const parent = parents[parents.length - 1]
        if (!parent) return this.#loadItemCoalesced(item, parents)
        if (this.#dependsOn(item.href, parent)) {
            // Use the existing raw-resource recursion escape without publishing
            // over the canonical URL owned by the pending outer request.
            return this.#loadItemUncoalesced(item, parents, true)
        }
        let dependencies = this.#loadDependencies.get(parent)
        if (!dependencies) this.#loadDependencies.set(parent, dependencies = new Map())
        dependencies.set(item.href, (dependencies.get(item.href) ?? 0) + 1)
        try {
            return await this.#loadItemCoalesced(item, parents)
        } finally {
            const count = dependencies.get(item.href) - 1
            if (count) dependencies.set(item.href, count)
            else dependencies.delete(item.href)
            if (!dependencies.size) this.#loadDependencies.delete(parent)
        }
    }
    async #loadItemCoalesced(item, parents = []) {
        if (this.#destroyed || !item) return null
        const { href } = item
        const parent = parents[parents.length - 1]
        if (this.#cache.has(href)) return this.ref(href, parent)

        // Concurrent section, prefetch, and replacement requests must share the
        // one href-keyed cache publication. Otherwise a late stale request can
        // overwrite the current URL and its eventual unload can revoke the URL
        // still owned by a newer request. Recursive self-references deliberately
        // bypass the pending request so they retain the existing cycle breaker.
        const canCoalesce = parents.every(candidate => candidate !== href)
        if (canCoalesce) {
            const pending = this.#pendingLoads.get(href)
            if (pending) {
                const url = await pending
                if (this.#destroyed || !url) return null
                return this.ref(href, parent)
            }
            const retainedChildren = new Set(this.#children.get(href) ?? [])
            const load = (async () => {
                try {
                    const value = await this.#loadItemUncoalesced(item, parents)
                    if (!value || !this.#cache.has(href)) {
                        this.#rollbackUncommittedChildren(href, retainedChildren)
                    }
                    return value
                } catch (error) {
                    this.#rollbackUncommittedChildren(href, retainedChildren)
                    throw error
                }
            })()
            this.#pendingLoads.set(href, load)
            try {
                return await load
            } finally {
                if (this.#pendingLoads.get(href) === load) {
                    this.#pendingLoads.delete(href)
                }
            }
        }
        return this.#loadItemUncoalesced(item, parents)
    }
    async #loadItemUncoalesced(item, parents = [], forceRaw = false) {
        if (this.#destroyed || !item) return null
        const {
            href,
            mediaType
        } = item
        const isScript = MIME.JS.test(mediaType)
        if (isScript && !this.allowScript) return null
        const parent = parents[parents.length - 1]
        if (this.#cache.has(href)) return this.ref(href, parent)

        const isRecursiveReference = forceRaw || parents.some(candidate => candidate === href)
        const shouldReplace =
            (isScript || [MIME.XHTML, MIME.HTML, MIME.CSS, MIME.SVG].includes(mediaType))
            // prevent circular references
            && !isRecursiveReference
        if (shouldReplace) return this.loadReplaced(item, parents)
        const blob = await this.loadBlob(href)
        if (this.#destroyed) return null
        // A circular dependency needs a raw resource URL to break recursion, but it
        // must not overwrite the href-keyed publication owned by the outer load.
        // Track the dependency under an exact transient key so parent unload still
        // revokes it after the final replacement URL is released.
        const cacheKey = isRecursiveReference ? Symbol(`recursive:${href}`) : href
        return this.createURL(href, blob, mediaType, parent, cacheKey)
    }
    async loadHref(href, base, parents = []) {
        if (this.#destroyed) return null
        if (typeof href !== 'string' || !href || isExternal(href)) return href
        const reference = normalizeURLReference(href)
        if (!reference || /^[?#]/.test(reference)) return href
        let resolved
        let path
        try {
            resolved = resolveURL(href, base)
            if (isExternal(resolved)) return resolved
            path = uriToArchivePath(resolved)
        }
        catch (error) {
            if (error instanceof URIError) return href
            throw error
        }
        const item = this.manifest.find(item => item.href === path)
        if (!item) return href
        const url = await this.loadItem(item, parents.concat(base))
        const { fragment } = splitInternalResourceReference(href)
        return url && fragment ? `${url}${fragment}` : url
    }
    async replaceSrcset(value, base, parents = []) {
        if (this.#destroyed) return null
        let cursor = 0
        let copiedThrough = 0
        let result = ''

        // Locate URL tokens using HTML's srcset splitting rules. The browser
        // still validates the descriptors and selects a candidate.
        while (cursor < value.length) {
            while (cursor < value.length && (isSrcsetWhitespace(value.charCodeAt(cursor)) || value[cursor] === ','))
                cursor += 1
            if (cursor === value.length) break
            const start = cursor
            while (cursor < value.length && !isSrcsetWhitespace(value.charCodeAt(cursor))) cursor += 1
            let end = cursor
            while (end > start && value[end - 1] === ',') end -= 1
            const href = value.slice(start, end)
            if (!/^blob:/i.test(href)) {
                const url = await this.loadHref(href, base, parents)
                if (this.#destroyed) return null
                if (url && url !== href) {
                    result += value.slice(copiedThrough, start) + url
                    copiedThrough = end
                }
            }
            if (end !== cursor) continue

            let inParentheses = false
            while (cursor < value.length) {
                const character = value[cursor++]
                if (inParentheses) {
                    if (character === ')') inParentheses = false
                } else if (character === ',') break
                else if (character === '(') inParentheses = true
            }
        }
        return result + value.slice(copiedThrough)
    }
    async loadReplaced(item, parents = []) {
        if (this.#destroyed) return null
        const {
            href,
            mediaType
        } = item
        const loadStartedAt = manabiPerfNow()
        manabiEpubReaderLoadLog('epub.loadReplaced.start', {
            href,
            mediaType,
            parent: parents[parents.length - 1] ?? null,
            parentCount: parents.length,
        })
        const parent = parents[parents.length - 1]
        if (this.replaceURL && [MIME.XHTML, MIME.HTML].includes(mediaType)) {
            const directURL = await this.replaceURL(href, mediaType,
                reference => resolveArchiveResourcePath(reference, href))
            if (this.#destroyed) return null
            if (!directURL) {
                const error = new Error(`Direct processed section URL required for ${href}`)
                manabiEpubReaderLoadLog('epub.loadReplaced.directURL.error', {
                    href,
                    mediaType,
                    elapsedMs: manabiRoundMs(manabiPerfNow() - loadStartedAt),
                    error: error.message,
                })
                throw error
            }
            manabiEpubReaderLoadLog('epub.loadReplaced.directURL', {
                href,
                mediaType,
                elapsedMs: manabiRoundMs(manabiPerfNow() - loadStartedAt),
            })
            return this.createDirectURL(href, directURL, parent)
        }
        const str = await this.loadText(href)
        if (this.#destroyed) return null
        manabiEpubReaderLoadLog('epub.loadReplaced.text', {
            href,
            mediaType,
            chars: str?.length ?? 0,
            elapsedMs: manabiRoundMs(manabiPerfNow() - loadStartedAt),
        })
        if (str == null) return null

        // note that one can also just use `replaceString` for everything:
        // ```
        // const replaced = await this.replaceString(str, href, parents)
        // return this.createURL(href, replaced, mediaType, parent)
        // ```
        // which is basically what Epub.js does, which is simpler, but will
        // break things like iframes (because you don't want to replace links)
        // or text that just happen to be paths

        // Call replaceText with the original, unmodified text BEFORE any DOM parsing/rewriting
        let replacedStr = str
        if (this.replaceText) {
            replacedStr = await this.replaceText(href, str, mediaType)
            if (this.#destroyed) return null
            manabiEpubReaderLoadLog('epub.loadReplaced.replaceText', {
                href,
                mediaType,
                chars: replacedStr?.length ?? 0,
                elapsedMs: manabiRoundMs(manabiPerfNow() - loadStartedAt),
            })
        }

        if (replacedStr == null) {
            return null
        }

        // parse and replace in HTML
        if ([MIME.XHTML, MIME.HTML, MIME.SVG].includes(mediaType)) {
            const { doc, mediaType: effectiveMediaType } =
                parseContentDocument(new DOMParser(), replacedStr, mediaType)
            // Only top-level stylesheet instructions before the root apply.
            if ([MIME.XHTML, MIME.SVG].includes(effectiveMediaType)) {
                for (let child = doc.firstChild; child && child !== doc.documentElement; child = child.nextSibling) {
                    if (!(child instanceof ProcessingInstruction) || child.target !== 'xml-stylesheet') continue
                    const data = child.data
                    const stylesheet = xmlStylesheetHref(data)
                    if (!stylesheet) continue
                    const { value, start, quote } = stylesheet
                    const source = stylesheetHref(value, quote)
                    if (source == null) continue
                    const url = await this.loadHref(source, href, parents)
                    if (this.#destroyed) return null
                    if (url && url !== source) child.data = data.slice(0, start)
                        + escapeStylesheetHref(url, quote) + data.slice(start + value.length)
                }
            }
            // replace hrefs (excluding anchors)
            const replace = async (el, attr) => {
                const loaded = await this.loadHref(el.getAttribute(attr), href, parents)
                if (loaded != null) el.setAttribute(attr, loaded)
            }
            for (const el of doc.querySelectorAll('link[href]')) await replace(el, 'href')
            manabiEpubReaderLoadLog('epub.loadReplaced.links', {
                href,
                mediaType,
                elapsedMs: manabiRoundMs(manabiPerfNow() - loadStartedAt),
            })
            for (const el of doc.querySelectorAll('[src]')) await replace(el, 'src')
            manabiEpubReaderLoadLog('epub.loadReplaced.srcs', {
                href,
                mediaType,
                elapsedMs: manabiRoundMs(manabiPerfNow() - loadStartedAt),
            })
            for (const el of doc.querySelectorAll('[poster]')) await replace(el, 'poster')
            for (const el of doc.querySelectorAll('object[data]')) await replace(el, 'data')
            for (const el of doc.querySelectorAll('img[srcset], picture > source[srcset]')) {
                if (el.namespaceURI !== NS.XHTML
                    || (el.localName === 'source' && el.parentElement?.namespaceURI !== NS.XHTML)) continue
                const srcset = el.getAttribute('srcset')
                const replacement = await this.replaceSrcset(srcset, href, parents)
                if (replacement === null) return null
                if (replacement !== srcset) el.setAttribute('srcset', replacement)
            }
            for (const el of Array.from(doc.getElementsByTagName('*'))) {
                if (el.namespaceURI !== NS.SVG || !svgResourceElements.has(el.localName)) continue
                if (el.hasAttribute('href')) {
                    await replace(el, 'href')
                } else if (el.hasAttributeNS(NS.XLINK, 'href')) {
                    const path = el.getAttributeNS(NS.XLINK, 'href')
                    const loaded = await this.loadHref(path, href, parents)
                    if (loaded != null) el.setAttributeNS(NS.XLINK, 'xlink:href', loaded)
                }
            }
            // replace inline styles
            for (const el of doc.getElementsByTagName('style'))
                if (el.textContent) el.textContent =
                    await this.replaceCSS(el.textContent, href, parents)
            for (const el of doc.querySelectorAll('[style]'))
                el.setAttribute('style',
                    await this.replaceCSS(el.getAttribute('style'), href, parents, true))
            // TODO: replace inline scripts? probably not worth the trouble
            const textResult = new XMLSerializer().serializeToString(doc)
            manabiEpubReaderLoadLog('epub.loadReplaced.finish', {
                href,
                mediaType: effectiveMediaType,
                chars: textResult.length,
                elapsedMs: manabiRoundMs(manabiPerfNow() - loadStartedAt),
            })
            const url = this.createURL(href, textResult, effectiveMediaType, parent)
            if (url && effectiveMediaType !== mediaType) {
                item.mediaType = effectiveMediaType
            }
            return url
        }

        const result = mediaType === MIME.CSS ?
            await this.replaceCSS(replacedStr, href, parents) :
            await this.replaceString(replacedStr, href, parents)
        manabiEpubReaderLoadLog('epub.loadReplaced.finish', {
            href,
            mediaType,
            chars: result?.length ?? 0,
            elapsedMs: manabiRoundMs(manabiPerfNow() - loadStartedAt),
        })
        return this.createURL(href, result, mediaType, parent)
    }
    async replaceCSS(str, href, parents = [], declarationsOnly = false) {
        const w = window?.innerWidth ?? 800
        const h = window?.innerHeight ?? 600
        // A rule prelude and its declaration list have different name positions.
        // Track only their lexical delimiters; keep authored text and unsupported
        // syntax intact instead of round-tripping through the browser's CSSOM.
        const scopes = [{ declarations: declarationsOnly, head: null, parens: 0, brackets: 0 }]
        let result = ''
        for (const match of str.matchAll(cssTokens)) {
            let token = match[0]
            const scope = scopes[scopes.length - 1]
            if (/^\s+$/.test(token) || token.startsWith('/*')) {
                result += token
                continue
            }
            const reference = match[1] ?? match[2]
            if (reference !== undefined) {
                const originalURL = decodeCSSURL(reference)
                const url = await this.loadHref(originalURL, href, parents)
                if (url != null && url !== originalURL) {
                    token = match[1] !== undefined
                        ? token.slice(0, -reference.length) + quoteCSSURL(url)
                        : `url(${quoteCSSURL(url)})`
                }
                scope.head ??= match[1] !== undefined ? '@import' : 'url'
            } else {
                const dimension = token.match(cssViewportDimension)
                if (dimension) {
                    const size = dimension[2].toLowerCase() === 'vw' ? w : h
                    token = Number(dimension[1]) * size / 100 + 'px'
                } else if ((scope.declarations && scope.head === null
                    || scope.head?.toLowerCase() === '@supports' && scope.previous === '(')
                    && cssPropertyColon.test(str.slice(match.index + match[0].length))) {
                    // Only actual property names are adapted. Custom properties,
                    // selectors and value identifiers keep their original spelling.
                    if (!token.startsWith('--')
                        && (/^-epub-/i.test(token) || /^page-break-(after|before|inside)$/i.test(token))
                        && cssDeclarationFollows(str, match.index + match[0].length)) {
                        token = token.replace(/^-epub-/i, '')
                            .replace(/^page-break-(after|before|inside)$/i,
                                (_, suffix) => `-webkit-column-break-${suffix.toLowerCase()}`)
                    }
                }
                if (token === '{') {
                    // Nested blocks in a custom-property value remain values.
                    const valueBlock = scope.valueBlock || scope.value && scope.head?.startsWith('--')
                    scopes.push({ declarations: !valueBlock && (cssGroupingRule.test(scope.head ?? '')
                        ? scope.declarations : true),
                        head: null, parens: 0, brackets: 0, valueBlock })
                } else if (token === '}') {
                    if (scopes.length > 1) {
                        const completed = scopes.pop()
                        if (!completed.valueBlock) {
                            const parent = scopes[scopes.length - 1]
                            parent.head = null
                            parent.value = false
                        }
                    }
                } else if (token === ';' && !scope.parens && !scope.brackets) {
                    scope.head = null
                    scope.value = false
                } else {
                    if (token === '(') scope.parens++
                    else if (token === ')') scope.parens = Math.max(0, scope.parens - 1)
                    else if (token === '[') scope.brackets++
                    else if (token === ']') scope.brackets = Math.max(0, scope.brackets - 1)
                    else if (token === ':' && !scope.parens && !scope.brackets) scope.value = true
                    scope.head ??= match[0]
                }
            }
            scope.previous = match[0]
            result += token
        }
        return result
    }
    // find & replace exact relative paths for all assets without parsing
    replaceString(str, href, parents = []) {
        const assetMap = new Map()
        for (const asset of this.assets) {
            // do not replace references to the file itself
            if (!asset.href || asset.href === href) continue
            // href was decoded and resolved when parsing the manifest
            const relative = pathRelative(pathDirname(href), asset.href)
            const rootRelative = '/' + asset.href
            const urls = new Set([
                archivePathToURI(relative),
                archivePathToURI(rootRelative),
            ])
            // Keep legacy unescaped names only when they cannot be confused
            // with URI escapes, a query or a fragment belonging to another item.
            for (const path of [relative, rootRelative]) {
                if (!/[%#?]/.test(path)) urls.add(path)
            }
            for (const url of urls) {
                if (url && !assetMap.has(url)) assetMap.set(url, asset)
            }
        }
        const urls = Array.from(assetMap.keys()).sort((a, b) => b.length - a.length)
        if (!urls.length) return str
        // Match a complete URL path token rather than a manifest path embedded in
        // an external URL or as the prefix of a different, longer resource name.
        const pathCharacterClass = `A-Za-z0-9._~%!$&()*+,;=:@/-`
        const regex = new RegExp(
            `(^|[^${pathCharacterClass}])(${urls.map(regexEscape).join('|')})(?![${pathCharacterClass}])([?#][^\\s"'\\x60<>]*)?`,
            'g'
        )
        return replaceSeries(str, regex, async (match, prefix, url, suffix = '') => {
            const replacement = await this.loadItem(
                assetMap.get(url),
                parents.concat(href)
            )
            if (replacement == null) return match
            const { fragment } = splitInternalResourceReference(suffix)
            return `${prefix}${replacement}${fragment}`
        })
    }
    unloadItem(item) {
        this.unref(item?.href)
    }
    destroy() {
        if (this.#destroyed) return false
        this.#destroyed = true
        const replacementOwners = new Set([this.replaceText, this.replaceURL].filter(Boolean))
        this.replaceText = null
        this.replaceURL = null
        for (const owner of replacementOwners) {
            try {
                owner.destroy?.()
            } catch (_error) {}
        }
        for (const url of this.#cache.values()) {
            try {
                globalThis.__manabiBlobResourceMap?.delete?.(url)
            } catch (_error) {}
            if (typeof url === 'string' && url.startsWith('blob:')) {
                try {
                    URL.revokeObjectURL(url)
                } catch (_error) {}
            }
        }
        this.#cache.clear()
        this.#children.clear()
        this.#refCount.clear()
        this.#pendingLoads.clear()
        this.manifest = []
        this.assets = []
        return true
    }
}


const getHTMLFragment = (doc, id) => doc.getElementById(id) ??
    doc.querySelector(`[name="${CSS.escape(id)}"]`)

const getPageSpread = properties => {
    // No-spread and its center alias disable pairing regardless of where a
    // lateral placement token appears in the item's unordered property list.
    if (properties.includes('rendition:spread-none')
        || properties.includes('rendition:page-spread-center')) return 'center'
    for (const p of properties) {
        if (p === 'page-spread-left' || p === 'rendition:page-spread-left')
            return 'left'
        if (p === 'page-spread-right' || p === 'rendition:page-spread-right')
            return 'right'
    }
}

export class EPUB {
    parser = new DOMParser()
    #loader
    #sourceDestroy
    #nativePackageDocumentPath
    #destroyed = false
    #encryption
    constructor({
        loadText,
        loadBlob,
        getSize,
        replaceText,
        replaceURL,
        sha1,
        packageDocumentPath = null,
        destroy: destroySource,
    }) {
        this.#nativePackageDocumentPath = packageDocumentPath
        this.loadText = loadText
        this.loadBlob = loadBlob
        this.getSize = getSize
        this.replaceText = replaceText
        this.replaceURL = replaceURL
        this.#sourceDestroy = typeof destroySource === 'function' ? destroySource : null
        this.#encryption = new Encryption(deobfuscators(sha1))
    }
    #assertActive() {
        if (!this.#destroyed) return
        const error = new Error('EPUB has been destroyed')
        error.name = 'AbortError'
        throw error
    }
    async #loadXML(uri) {
        this.#assertActive()
        const str = await this.loadText(uri)
        this.#assertActive()
        if (!str) return null
        const doc = this.parser.parseFromString(str, MIME.XML)
        if (doc.querySelector('parsererror'))
            throw new Error(`XML parsing error: ${uri}
${doc.querySelector('parsererror').innerText}`)
        return doc
    }
    async init() {
        this.#assertActive()
        const $container = await this.#loadXML('META-INF/container.xml')
        if (!$container) throw new Error('Failed to load container file')

        const opfs = Array.from(
                $container.getElementsByTagNameNS(NS.CONTAINER, 'rootfile'),
                getAttributes('full-path', 'media-type'))
            .filter(file => file.mediaType === 'application/oebps-package+xml')

        if (!opfs.length) throw new Error('No package document defined in container')
        const opfPath = selectedEbookPackageDocument(opfs, this.#nativePackageDocumentPath)
        const opf = await this.#loadXML(opfPath)
        if (!opf) throw new Error('Failed to load package document')

        const $encryption = await this.#loadXML('META-INF/encryption.xml')
        await this.#encryption.init($encryption, opf)
        this.#assertActive()

        this.resources = new Resources({
            opf,
            resolveHref: url => resolveURL(url, opfPath),
        })
        this.#loader = new Loader({
            loadText: this.loadText,
            loadBlob: uri => Promise.resolve(this.loadBlob(uri))
                .then(blob => blob == null || this.#destroyed
                    ? null : this.#encryption.getDecoder(uri)(blob)),
            resources: this.resources,
            replaceText: this.replaceText,
            replaceURL: this.replaceURL,
        })
        this.sections = this.resources.spine.map((spineItem, index) => {
            const {
                idref,
                linear,
                properties = []
            } = spineItem
            const item = this.resources.getItemByID(idref)
            if (!item) {
                console.warn(`Could not find item with ID "${idref}" in manifest`)
                return null
            }
            return {
                id: item.href,
                href: archivePathToURI(item.href),
                load: () => this.#loader.loadItem(item),
                unload: () => this.#loader.unloadItem(item),
                createDocument: () => this.loadDocument(item),
                size: this.getSize(item.href),
                cfi: this.resources.cfis[index],
                linear,
                pageSpread: getPageSpread(properties),
                resolveHref: href => resolveURL(href, item.href),
                loadMediaOverlay: () => this.loadMediaOverlay(item),
            }
        }).filter(s => s)

        const {
            navPath,
            ncxPath
        } = this.resources
        if (navPath) try {
            const resolve = url => resolveURL(url, navPath)
            const nav = parseNav(await this.#loadXML(navPath), resolve)
            this.toc = nav.toc
            this.pageList = nav.pageList
            this.landmarks = nav.landmarks
        } catch (e) {
            this.#assertActive()
            console.warn(e)
        }
        this.#assertActive()
        if (!this.toc && ncxPath) try {
            const resolve = url => resolveURL(url, ncxPath)
            const ncx = parseNCX(await this.#loadXML(ncxPath), resolve)
            this.toc = ncx.toc
            this.pageList = ncx.pageList
        } catch (e) {
            this.#assertActive()
            console.warn(e)
        }
        this.#assertActive()
        this.landmarks ??= this.resources.guide

        const {
            metadata,
            rendition,
            media
        } = getMetadata(opf)
        this.rendition = rendition
        this.media = media
        media.duration = parseClock(media.duration)
        this.dir = this.resources.pageProgressionDirection

        this.rawMetadata = metadata // useful for debugging, i guess
        const title = metadata.title.find(item => item.titleType === 'main' && item.value)
            ?? metadata.title.find(item => item.value)
        this.metadata = {
            title: title?.value,
            subtitle: metadata?.title?.find(x => x.titleType === 'subtitle')?.value,
            sortAs: title?.fileAs,
            language: metadata?.language,
            identifier: getIdentifier(opf),
            description: metadata?.description?.value,
            publisher: metadata?.publisher?.value,
            published: metadata?.date,
            modified: metadata?.dctermsModified,
            subject: metadata.subject
                .filter(({ value, term }) => value || term)
                .map(({ value, term, authority }) => ({
                    name: value,
                    code: term,
                    scheme: authority,
                })),
            rights: metadata?.rights?.value,
        }
        const relators = {
            art: 'artist',
            aut: 'author',
            bkp: 'producer',
            clr: 'colorist',
            edt: 'editor',
            ill: 'illustrator',
            trl: 'translator',
            pbl: 'publisher',
        }
        const mapContributor = defaultKey => obj => {
            const keys = [...new Set(obj.role?.map(({
                    value,
                    scheme
                }) =>
                (!scheme || scheme === 'marc:relators' ? relators[value] : null) ??
                defaultKey))]
            const value = {
                name: obj.value,
                sortAs: obj.fileAs
            }
            return [keys?.length ? keys : [defaultKey], value]
        }
        metadata?.creator?.map(mapContributor('author'))
            ?.concat(metadata?.contributor?.map?.(mapContributor('contributor')))
            ?.forEach(([keys, value]) => keys.forEach(key => {
                // A DC publisher is a string until role metadata also names a
                // publisher. Preserve both values in the contributor form.
                if (key === 'publisher' && typeof this.metadata.publisher === 'string'
                    && this.metadata.publisher) {
                    this.metadata.publisher = [{
                        name: this.metadata.publisher,
                        sortAs: metadata.publisher?.fileAs,
                    }]
                }
                if (this.metadata[key]) this.metadata[key].push(value)
                else this.metadata[key] = [value]
            }))

        this.#assertActive()
        return this
    }
    async loadDocument(item) {
        this.#assertActive()
        let str = await this.loadText(item.href)
        this.#assertActive()
        // Search/navigation CFIs must address the same native-produced structure
        // as the displayed section, including its sentence and segment wrappers.
        // Metadata reads above remain raw package reads.
        if (this.replaceText && [MIME.XHTML, MIME.HTML].includes(item.mediaType)) {
            str = await this.replaceText(item.href, str, item.mediaType, { forSearch: true })
            this.#assertActive()
        }
        if (str == null) throw new Error(`Failed to load section document: ${item.href}`)
        return parseContentDocument(this.parser, str, item.mediaType).doc
    }
    async loadMediaOverlay(item) {
        this.#assertActive()
        const id = item?.mediaOverlay
        if (!id) return null
        const media = this.resources?.getItemByID(id)
        if (!media?.href) return null
        const doc = await this.#loadXML(media.href)
        if (!doc) return null
        const parsed = parseSMIL(doc, url => resolveURL(url, media.href))
        return parsed
    }
    #sectionIndexFromSpineIndex(spineIndex) {
        // CFI steps address the original OPF spine. A missing manifest item
        // can be omitted from sections without changing those persisted steps.
        const sectionCFI = this.resources.cfis[spineIndex]
        return sectionCFI == null
            ? -1
            : this.sections.findIndex(section => section.cfi === sectionCFI)
    }
    resolveCFI(cfi) {
        const resolved = this.resources.resolveCFI(cfi)
        return { ...resolved, index: this.#sectionIndexFromSpineIndex(resolved.index) }
    }
    resolveHref(href) {
        const [path, hash] = this.splitTOCHref(href)
        const item = this.resources.getItemByHref(path)
        if (!item) return null
        const spineIndex = this.resources.spine.findIndex(({ idref }) => idref === item.id)
        const index = this.#sectionIndexFromSpineIndex(spineIndex)
        const anchor = hash ? doc => getHTMLFragment(doc, hash) : () => 0
        return {
            index,
            anchor
        }
    }
    splitTOCHref(href) {
        if (typeof href !== 'string') return []
        try {
            const { fragment } = splitInternalResourceReference(href)
            return [uriToArchivePath(href), fragment ? decodeURIComponent(fragment.slice(1)) : undefined]
        } catch (error) {
            if (error instanceof URIError) return []
            throw error
        }
    }
    getTOCFragment(doc, id) {
        return doc.getElementById(id) ??
            doc.querySelector(`[name="${CSS.escape(id)}"]`)
    }
    isExternal(uri) {
        return isExternal(uri)
    }
    async getCover() {
        this.#assertActive()
        const cover = this.resources?.cover
        if (!cover?.href) return null
        const data = await this.loadBlob(cover.href)
        this.#assertActive()
        if (data == null) return null
        return new Blob([data], {
            type: cover.mediaType
        })
    }
    async getCalibreBookmarks() {
        this.#assertActive()
        const txt = await this.loadText('META-INF/calibre_bookmarks.txt')
        this.#assertActive()
        const magic = 'encoding=json+base64:'
        if (txt?.startsWith(magic)) {
            const bytes = Uint8Array.from(atob(txt.slice(magic.length)), character => character.charCodeAt(0))
            const json = new TextDecoder().decode(bytes)
            return JSON.parse(json)
        }
    }
    destroy() {
        if (this.#destroyed) return false
        this.#destroyed = true
        const loader = this.#loader
        this.#loader = null
        try {
            loader?.destroy?.()
        } catch (_error) {}
        const destroySource = this.#sourceDestroy
        this.#sourceDestroy = null
        try {
            const result = destroySource?.()
            Promise.resolve(result).catch(() => {})
        } catch (_error) {}
        return true
    }
}
