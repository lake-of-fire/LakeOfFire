const findIndices = (arr, f) => arr
.map((x, i, a) => f(x, i, a) ? i : null).filter(x => x != null)
const splitAt = (arr, is) => [-1, ...is, arr.length].reduce(({ xs, a }, b) =>
                                                            ({ xs: xs?.concat([arr.slice(a + 1, b)]) ?? [], a: b }), {}).xs
const concatArrays = (a, b) => !a?.length ? (b ?? [])
: !b?.length ? a
: a.slice(0, -1).concat([a[a.length - 1].concat(b[0])]).concat(b.slice(1))

const isNumber = /\d/
export const isCFI = /^epubcfi\((.*)\)$/
const escapeCFI = str => str.replace(/[\^[\](),;=]/g, '^$&')

const wrap = x => isCFI.test(x) ? x : `epubcfi(${x})`
const unwrap = x => x.match(isCFI)?.[1] ?? x
const lift = f => (...xs) =>
`epubcfi(${f(...xs.map(x => x.match(isCFI)?.[1] ?? x))})`
export const joinIndir = lift((...xs) => xs.join('!'))

const tokenizer = str => {
    const tokens = []
    let state, escape, value = ''
    const push = x => (tokens.push(x), state = null, value = '')
    const cat = x => (value += x, escape = false)
    for (const char of Array.from(str.trim()).concat('')) {
        if (char === '^' && !escape) {
            escape = true
            continue
        }
        if (state === '!') push(['!'])
            else if (state === ',') push([','])
                else if (state === '/' || state === ':') {
                    if (isNumber.test(char)) {
                        cat(char)
                        continue
                    } else push([state, parseInt(value)])
                        } else if (state === '~') {
                            if (isNumber.test(char) || char === '.') {
                                cat(char)
                                continue
                            } else push(['~', parseFloat(value)])
                                } else if (state === '@') {
                                    if (char === ':') {
                                        push(['@', parseFloat(value)])
                                        state = '@'
                                        continue
                                    }
                                    if (isNumber.test(char) || char === '.') {
                                        cat(char)
                                        continue
                                    } else push(['@', parseFloat(value)])
                                        } else if (state === '[') {
                                            if (char === ';' && !escape) {
                                                push(['[', value])
                                                state = ';'
                                            } else if (char === ',' && !escape) {
                                                push(['[', value])
                                                state = '['
                                            } else if (char === ']' && !escape) push(['[', value])
                                                else cat(char)
                                                    continue
                                                    } else if (state?.startsWith(';')) {
                                                        if (char === '=' && !escape) {
                                                            state = `;${value}`
                                                            value = ''
                                                        } else if (char === ';' && !escape) {
                                                            push([state, value])
                                                            state = ';'
                                                        } else if (char === ']' && !escape) push([state, value])
                                                            else cat(char)
                                                                continue
                                                                }
        if (char === '/' || char === ':' || char === '~' || char === '@'
            || char === '[' || char === '!' || char === ',') state = char
            }
    return tokens
}

const findTokens = (tokens, x) => findIndices(tokens, ([t]) => t === x)

const parser = tokens => {
    const parts = []
    let state
    for (const [type, val] of tokens) {
        if (type === '/') parts.push({ index: val })
            else {
                const last = parts[parts.length - 1]
                if (!last) continue
                if (type === ':') last.offset = val
                    else if (type === '~') last.temporal = val
                        else if (type === '@') last.spatial = (last.spatial ?? []).concat(val)
                            else if (type === ';s') last.side = val
                                else if (type === '[') {
                                    if (state === '/' && val) last.id = val
                                        else {
                                            last.text = (last.text ?? []).concat(val)
                                            continue
                                        }
                                }
            }
        state = type
    }
    return parts
}

// split at step indirections, then parse each part
const parserIndir = tokens =>
splitAt(tokens, findTokens(tokens, '!')).map(parser)

export const parse = cfi => {
    const tokens = tokenizer(unwrap(cfi))
    const commas = findTokens(tokens, ',')
    if (!commas.length) return parserIndir(tokens)
        const [parent, start, end] = splitAt(tokens, commas).map(parserIndir)
        return { parent, start, end }
}

const partToString = ({ index, id, offset, temporal, spatial, text, side }) => {
    const param = side ? `;s=${side}` : ''
    return `/${index}`
    + (id ? `[${escapeCFI(id)}${param}]` : '')
    // "CFI expressions [..] SHOULD include an explicit character offset"
    + (offset != null && index % 2 ? `:${offset}` : '')
    + (temporal ? `~${temporal}` : '')
    + (spatial ? `@${spatial.join(':')}` : '')
    + (text || (!id && side) ? '['
       + (text?.map(escapeCFI)?.join(',') ?? '')
       + param + ']' : '')
}

const toInnerString = parsed => parsed.parent
? [parsed.parent, parsed.start, parsed.end].map(toInnerString).join(',')
: parsed.map(parts => parts.map(partToString).join('')).join('!')

const toString = parsed => wrap(toInnerString(parsed))

export const collapse = (x, toEnd) => typeof x === 'string'
? toString(collapse(parse(x), toEnd))
: x?.parent ? concatArrays(x.parent, x[toEnd ? 'end' : 'start']) : x

// create range CFI from two CFIs
const buildRange = (from, to) => {
    if (typeof from === 'string') from = parse(from)
        if (typeof to === 'string') to = parse(to)
            from = collapse(from)
            to = collapse(to, true)
            // ranges across multiple documents are not allowed; handle local paths only
            const localFrom = from[from.length - 1], localTo = to[to.length - 1]
            const localParent = [], localStart = [], localEnd = []
            let pushToParent = true
            const len = Math.max(localFrom.length, localTo.length)
            for (let i = 0; i < len; i++) {
                const a = localFrom[i], b = localTo[i]
                const aHasQualifier = a?.offset != null || a?.temporal != null
                    || a?.spatial != null || a?.side != null
                const bHasQualifier = b?.offset != null || b?.temporal != null
                    || b?.spatial != null || b?.side != null
                pushToParent &&= a?.index === b?.index && !aHasQualifier && !bHasQualifier
                if (pushToParent) localParent.push(a)
                    else {
                        if (a) localStart.push(a)
                            if (b) localEnd.push(b)
                                }
            }
    // copy non-local paths from `from`
    const parent = from.slice(0, -1).concat([localParent])
    return toString({ parent, start: [localStart], end: [localEnd] })
}

export const compare = (a, b) => {
    if (typeof a === 'string') a = parse(a)
        if (typeof b === 'string') b = parse(b)
            if (a.start || b.start) return compare(collapse(a), collapse(b))
                || compare(collapse(a, true), collapse(b, true))
                
                for (let i = 0; i < Math.max(a.length, b.length); i++) {
                    const p = a[i] ?? [], q = b[i] ?? []
                    const maxIndex = Math.max(p.length, q.length) - 1
                    for (let i = 0; i <= maxIndex; i++) {
                        const x = p[i], y = q[i]
                        if (!x) return -1
                            if (!y) return 1
                                if (x.index > y.index) return 1
                                    if (x.index < y.index) return -1
                                        if (i === maxIndex) {
                                            // TODO: compare temporal & spatial offsets
                                            const xOffset = x.offset ?? -1
                                            const yOffset = y.offset ?? -1
                                            if (xOffset > yOffset) return 1
                                                if (xOffset < yOffset) return -1
                                                    }
                    }
                }
    return 0
}

const isTextNode = ({ nodeType }) => nodeType === 3 || nodeType === 4
const isElementNode = ({ nodeType }) => nodeType === 1

// The empty Japanese spacing marker only changes advance. Adjacent
// text fragments must remain a single CFI text chunk across versions.
const isLayoutMarker = node => node.localName?.toLowerCase() === 'reader-sentinel'
    || (node.localName === 'mnb-kern' && !node.firstChild)

// child nodes are organized such that the result is always
//     [element, text, element, text, ..., element],
// regardless of the actual structure in the document;
// so multiple text nodes need to be combined, and nonexistent ones counted;
// see "Step Reference to Child Element or Character Data (/)" in EPUB CFI spec
const indexChildNodes = (node, childNodes = node?.childNodes) => {
    if (!childNodes) return ['before', 'after']
    const nodes = Array.from(childNodes)
    // "content other than element and character data is ignored"
    .filter(node =>
            (isTextNode(node) || (isElementNode(node) && !isLayoutMarker(node))))
    .reduce((arr, node) => {
        let last = arr[arr.length - 1]
        if (!last) arr.push(node)
            // "there is one chunk between each pair of child elements"
            else if (isTextNode(node)) {
                if (Array.isArray(last)) last.push(node)
                    else if (isTextNode(last)) arr[arr.length - 1] = [last, node]
                        else arr.push(node)
                            } else {
                                if (isElementNode(last)) arr.push(null, node)
                                    else arr.push(node)
                                        }
        return arr
    }, [])
    // Empty and marker-only parents have no text at odd step 1.
    if (!nodes.length) return ['before', null, 'after']
    // "the first chunk is located before the first child element"
    if (isElementNode(nodes[0])) nodes.unshift('first')
        // "the last chunk is located after the last child element"
        if (isElementNode(nodes[nodes.length - 1])) nodes.push('last')
            // "'virtual' elements"
            nodes.unshift('before') // "0 is a valid index"
            nodes.push('after') // "n+2 is a valid index"
            return nodes
            }

const partsToNode = (node, parts) => {
    if (!node || !Array.isArray(parts) || parts.length === 0) return null
    const doc = node.ownerDocument
    for (let i = 0; i < parts.length; i++) {
        const { index, id } = parts[i]
        const children = node ? indexChildNodes(node) : []
        let child = children[index]
        if (id && child?.id !== id) {
            // Prefer a match under the resolved parent when a publisher reused an ID.
            const asserted = children.find(candidate => candidate?.id === id) ?? doc.getElementById(id)
            if (asserted && !isLayoutMarker(asserted)) child = asserted
        }
        if (i < parts.length - 1) {
            // Only elements can have child steps. A later ID can still
            // recover the path if an intermediate wrapper disappeared.
            node = child && isElementNode(child) ? child : null
            continue
        }
        if (!child) return null
        if (child === 'first') return { node: node.firstChild ?? node }
        if (child === 'last') return { node: node.lastChild ?? node }
        if (child === 'before') return { node, before: true }
        if (child === 'after') return { node, after: true }
        node = child
    }
    return pointInChunk(node, parts[parts.length - 1].offset)
}

const pointInChunk = (node, offset) => {
    if (!Array.isArray(node)) return { node, offset }
    const targetOffset = Number.isFinite(offset) ? Math.max(0, offset) : 0
    // get underlying text node and offset from the chunk
    let sum = 0
    for (const n of node) {
        const { length } = n.nodeValue
        if (sum + length >= targetOffset) return { node: n, offset: targetOffset - sum }
        sum += length
    }
    const last = node[node.length - 1]
    return last ? { node: last, offset: last.nodeValue.length } : null
}

const nodeToParts = (node, offset) => {
    if (!node || !node.parentNode || node === node.ownerDocument?.documentElement || node.parentNode === node.ownerDocument) {
        return []
    }
    if (node.nodeType === 1 && isLayoutMarker(node)) {
        return nodeToParts(node.parentNode, offset);
    }
    const { parentNode, id } = node
    const indexed = indexChildNodes(parentNode)
    const index = indexed.findIndex(x =>
                                    Array.isArray(x) ? x.some(x => x === node) : x === node)
    // adjust offset as if merging the text nodes in the chunk
    const chunk = indexed[index]
    if (Array.isArray(chunk)) {
        let sum = 0
        for (const x of chunk) {
            if (x === node) {
                sum += offset
                break
            } else sum += x.nodeValue.length
                }
        offset = sum
    }
    const tagName = node.nodeType === 1 ? node.localName?.toLowerCase() : ''
    const part = { id, index, offset }
    // Generated reader IDs are per-render implementation details; do not persist them in CFI.
    if (
        part.id?.startsWith('mnb-') ||
        /^_m[0-9A-Za-z]+x[0-9A-Za-z]+$/.test(part.id || '') ||
        tagName?.startsWith('mnb-') ||
        tagName === 'reader-sentinel'
        ) {
            delete part.id
        }
    const result = parentNode !== node.ownerDocument.documentElement
    ? nodeToParts(parentNode).concat(part)
    : [part];
    return result;
}

export const fromRange = range => {
    const { startContainer, startOffset, endContainer, endOffset } = range
    const start = nodeToParts(startContainer, startOffset)
    if (range.collapsed) return toString([start])
        const end = nodeToParts(endContainer, endOffset)
        return buildRange([start], [end])
        }

const isTextPoint = point => point?.node && isTextNode(point.node)
    && Number.isInteger(point.offset) && point.offset >= 0 && point.offset <= point.node.length

const isLegacyChapterPath = parts => Array.isArray(parts)
    && parts[1]?.index === 2 && parts[1]?.id === 'reader-content'
const isTextPath = parts => {
    if (!Array.isArray(parts) || parts.length === 0) return false
    const last = parts[parts.length - 1]
    return Number.isInteger(last?.offset) && last.index % 2 === 1
}

const legacyPoint = (originalRoot, wrapper, unwrappedFragment, path) => {
    const inChapter = isLegacyChapterPath(path)
    if (!inChapter && originalRoot === wrapper) return
    let node = inChapter ? originalRoot : wrapper
    const suffix = path.slice(inChapter ? 2 : 1)
    for (const { index, id } of suffix) {
        if (!node?.childNodes?.length) return
        // The old processor unwrapped the publisher's nested #reader-content.
        const children = unwrappedFragment?.parentElement === node
            ? Array.from(node.childNodes).flatMap(child => child === unwrappedFragment ? Array.from(child.childNodes) : [child])
            : node.childNodes
        node = indexChildNodes(node, children)[index]
        if (!node || (id && id !== node.id)) return
    }
    const point = pointInChunk(node, path[path.length - 1].offset ?? 0)
    if (isTextPath(path) ? isTextPoint(point) : point?.node?.nodeType === 1) return point
}

const readerLocationPoints = (root, paths) => {
    if (!paths.every(path => isLegacyChapterPath(path) || (path.length === 2 && isTextPath(path)))) return
    if (paths.some(path => path.some(part => part.text || part.side || part.temporal != null || part.spatial))) return
    const doc = root.ownerDocument
    const namedRoot = doc.getElementById('reader-content')
    if (!namedRoot) return
    const wrapper = namedRoot.parentElement === doc.body
        ? namedRoot : namedRoot.closest('body > [data-mnb-reader-content-root]')
    if (!wrapper) return
    const hasPublisherFragment = wrapper !== namedRoot
    if (!hasPublisherFragment || !paths.some(isLegacyChapterPath)) {
        if (!paths.every(isTextPath)) return
        try {
            const current = paths.map(path => partsToNode(root, path))
            // Old and new text paths can be identical. Keep a still-valid current range.
            if (current.every(isTextPoint)) return current
        } catch { /* The older path can be absent from this rendering. */ }
    }
    const displaced = wrapper.querySelector(':scope > [data-mnb-legacy-cfi-root]')
    if (!displaced && !hasPublisherFragment) return
    const originalRoot = displaced ?? wrapper
    const unwrappedFragment = hasPublisherFragment && namedRoot !== originalRoot ? namedRoot : null
    try {
        const body = nodeToParts(doc.body)[0]
        if (!paths.every(([part]) => part.index === body.index && (!part.id || part.id === body.id))) return
        const points = paths.map(path => legacyPoint(originalRoot, wrapper, unwrappedFragment, path))
        if (points.every(Boolean)) return points
    } catch { /* Changed chapter content may no longer contain the original position. */ }
}

export const toRange = (doc, parts) => {
    const root = doc.documentElement
    const paths = [collapse(parts)?.[0], collapse(parts, true)?.[0]]
    if (!paths[0] || !paths[1]) return null
    const [start, end] = readerLocationPoints(root, paths) ?? paths.map(path => partsToNode(root, path))
    if (!start?.node || !end?.node) return null
    const clampOffset = (node, offset) => {
        const raw = Number.isFinite(offset) ? offset : 0
        const max = isTextNode(node) ? (node.nodeValue?.length ?? 0) : (node.childNodes?.length ?? 0)
        return Math.max(0, Math.min(max, raw))
    }
    const range = doc.createRange()
    if (start.before) range.setStartBefore(start.node)
        else if (start.after) range.setStartAfter(start.node)
            else range.setStart(start.node, clampOffset(start.node, start.offset))
                if (end.before) range.setEndBefore(end.node)
                    else if (end.after) range.setEndAfter(end.node)
                        else range.setEnd(end.node, clampOffset(end.node, end.offset))
                            return range
                            }

// faster way of getting CFIs for sorted elements in a single parent
export const fromElements = elements => {
    if (!elements?.length) return []
    const results = []
    const { parentNode } = elements[0]
    const parts = nodeToParts(parentNode)
    for (const [index, node] of indexChildNodes(parentNode).entries()) {
        const el = elements[results.length]
        if (node === el)
            results.push(toString([parts.concat({ id: el.id, index })]))
            }
    return results
}

export const toElement = (doc, parts) => {
    const parsed = typeof parts === 'string' ? parse(parts) : parts
    const collapsed = collapse(parsed)
    const flat = Array.isArray(collapsed?.[0]) ? collapsed[0] : collapsed
    return partsToNode(doc.documentElement, flat)?.node ?? null
}

// turn indices into standard CFIs when you don't have an actual package document
export const fake = {
    fromIndex: index => `/6/${(index + 1) * 2}`,
    toIndex: parts => {
        if (!Array.isArray(parts) || !parts.length) return undefined
        const index = parts[parts.length - 1]?.index
        return typeof index === 'number' && Number.isFinite(index)
            ? index / 2 - 1
            : undefined
    },
}

// get CFI from Calibre bookmarks
// see https://github.com/johnfactotum/foliate/issues/849
export const fromCalibrePos = pos => {
    const collapsed = collapse(parse(pos))
    const [parts] = Array.isArray(collapsed) ? collapsed : []
    if (!Array.isArray(parts) || parts.length < 2) return null
    const [item, , ...rest] = parts
    return toString([[{ index: 6 }, item], rest])
}
export const fromCalibreHighlight = ({ spine_index, start_cfi, end_cfi }) => {
    const pre = fake.fromIndex(spine_index) + '!'
    return buildRange(pre + start_cfi.slice(2), pre + end_cfi.slice(2))
}
