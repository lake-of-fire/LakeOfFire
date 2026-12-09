// Paint-only helpers. The paginator retains navigation, resource ownership,
// cancellation and cache decisions; this module never admits a live document.

// These paint inputs are not preserved by importNode and can change without
// DOM mutations. Decline the optional copy rather than show missing/stale paint.
export const supportsPageTurnPreviewDocument = doc => !doc.adoptedStyleSheets?.length
    && !doc.querySelector('canvas, video, audio, iframe, object, embed')

export const pageTurnPreviewThemeAttributes = Object.freeze([
    'data-mnb-color-scheme', 'data-mnb-light-theme', 'data-mnb-dark-theme',
])

export const synchronizePageTurnPreviewTheme = (source, preview) => {
    if (!source?.body || !preview?.body) return
    for (const name of pageTurnPreviewThemeAttributes) {
        const value = source.body.getAttribute(name)
        if (value !== null && preview.body.getAttribute(name) !== value) {
            preview.body.setAttribute(name, value)
        }
    }
    for (const [from, to] of [
        [source.documentElement, preview.documentElement], [source.body, preview.body],
    ]) {
        const value = from.style.getPropertyValue('color-scheme')
        if (value && to.style.getPropertyValue('color-scheme') !== value) {
            to.style.setProperty('color-scheme', value)
        }
    }
}

const PREVIEW_SYNC_SEGMENT_TAGS = new Set(['m-m', 'm-t'])
const PREVIEW_SYNC_SEGMENT_ATTRS = new Set(['style', 'class'])
const PREVIEW_SYNC_IGNORED_SOURCE_BODY_ATTRS = new Set([
    'data-mnb-tracking-status-applying',
    'data-mnb-reader-presentation-state-signature',
    'data-mnb-reader-presentation-state-reason',
])
const PREVIEW_SYNC_MIRRORED_SOURCE_BODY_ATTRS = new Set([
    'data-mnb-tracking-enabled',
    'data-mnb-jlpt-levels-enabled',
    'data-mnb-ebook-subscription-preview-page',
    'data-manabi-ebook-subscription-preview-page',
    'data-manabi-color-scheme',
    'data-manabi-light-theme',
    'data-manabi-dark-theme',
    'data-mnb-lookup-popover-presented',
    ...pageTurnPreviewThemeAttributes,
])

const isSourceBodyTarget = (target, viewerDocument, sourceDocument) => {
    if (!target) return false
    if (sourceDocument?.body) return target === sourceDocument.body
    return target !== viewerDocument?.body && (target.localName?.toLowerCase?.() ?? '') === 'body'
}

// Fast structural classifier used while a same-section preview iframe is still
// loading so transient tracking hydration writes can be buffered and replayed
// once ready instead of prematurely dirtying the cache.
export const canBufferPageTurnPreviewMutation = (record, viewerDocument, sourceDocument = null) => {
    if (record?.type !== 'attributes') return false
    const target = record.target
    const attr = record.attributeName
    if (target === viewerDocument?.body && pageTurnPreviewThemeAttributes.includes(attr)) return true
    if (isSourceBodyTarget(target, viewerDocument, sourceDocument)
        && (PREVIEW_SYNC_IGNORED_SOURCE_BODY_ATTRS.has(attr) || PREVIEW_SYNC_MIRRORED_SOURCE_BODY_ATTRS.has(attr))) {
        return true
    }
    const tag = target?.localName?.toLowerCase?.() ?? ''
    return PREVIEW_SYNC_SEGMENT_TAGS.has(tag) && PREVIEW_SYNC_SEGMENT_ATTRS.has(attr) && Boolean(target?.id)
}

// Mirror pure word-tracking highlight attribute mutations (inline style/class on
// identified <m-m>/<m-t> segments, plus tracking/theme flags on source/viewer
// body) directly into the cached preview document so routine post-turn hydration
// does not invalidate and re-clone the entire chapter iframe on every page turn.
export const syncPageTurnPreviewSegmentMutations = (
    records,
    viewerDocument,
    previewDocument,
    sourceDocument = null,
) => {
    if (!records?.length) return true
    if (!previewDocument?.body) return false
    let syncTheme = false
    const pendingBodyAttrs = new Map()
    const pendingSegments = new Map()
    for (const record of records) {
        if (record.type !== 'attributes') return false
        const target = record.target
        const attr = record.attributeName
        if (target === viewerDocument?.body && pageTurnPreviewThemeAttributes.includes(attr)) {
            syncTheme = true
            continue
        }
        if (isSourceBodyTarget(target, viewerDocument, sourceDocument)) {
            if (PREVIEW_SYNC_IGNORED_SOURCE_BODY_ATTRS.has(attr)) continue
            if (PREVIEW_SYNC_MIRRORED_SOURCE_BODY_ATTRS.has(attr)) {
                pendingBodyAttrs.set(attr, target)
                continue
            }
            return false
        }
        const tag = target?.localName?.toLowerCase?.() ?? ''
        const id = target?.id
        if (!PREVIEW_SYNC_SEGMENT_TAGS.has(tag)
            || !PREVIEW_SYNC_SEGMENT_ATTRS.has(attr)
            || !id) {
            return false
        }
        const mirror = previewDocument.getElementById(id)
        if (!mirror || (mirror.localName?.toLowerCase?.() ?? '') !== tag) return false
        let attrs = pendingSegments.get(target)
        if (!attrs) {
            attrs = { mirror, style: false, class: false }
            pendingSegments.set(target, attrs)
        }
        attrs[attr] = true
    }
    if (syncTheme) synchronizePageTurnPreviewTheme(viewerDocument, previewDocument)
    for (const [attr, sourceBody] of pendingBodyAttrs) {
        const value = sourceBody.getAttribute(attr)
        if (value == null) previewDocument.body.removeAttribute(attr)
        else if (previewDocument.body.getAttribute(attr) !== value) previewDocument.body.setAttribute(attr, value)
    }
    for (const [source, { mirror, style, class: syncClass }] of pendingSegments) {
        if (style) {
            const cssText = source.getAttribute('style')
            if (cssText == null) mirror.removeAttribute('style')
            else if (mirror.getAttribute('style') !== cssText) mirror.setAttribute('style', cssText)
        }
        if (syncClass) {
            const className = source.getAttribute('class')
            if (className == null) mirror.removeAttribute('class')
            else if (mirror.getAttribute('class') !== className) mirror.setAttribute('class', className)
        }
    }
    return true
}

const stylesheetNodes = root => Array.from(root.querySelectorAll('style, link[rel~="stylesheet"]'))
const snapshotStylesheet = (sheet, ancestors = new Set()) => {
    if (!sheet) return null
    const state = { disabled: sheet.disabled, media: sheet.media.mediaText, rules: null }
    if (ancestors.has(sheet)) return state
    ancestors.add(sheet)
    try {
        state.rules = Array.from(sheet.cssRules)
            .filter(rule => !unsupportedImport(rule))
            .map(rule => ({ text: rule.cssText, imported: rule.type === CSSRule.IMPORT_RULE
                ? snapshotStylesheet(rule.styleSheet, ancestors) : null }))
    }
    catch (error) {
        // Cross-origin publication sheets can paint without exposing CSSOM.
        if (error.name !== 'SecurityError') throw error
    }
    finally { ancestors.delete(sheet) }
    return state
}

// DOM mutation observation does not see CSSOM edits, media or disabled changes.
// Hash those live paint inputs in a single streaming pass to avoid allocating
// large intermediate JSON strings on chapters with big EPUB stylesheets.
export const pageTurnPreviewStylesheetKey = doc => {
    let h1 = 0x811c9dc5
    let h2 = 0x01000193
    let count = 0
    const mix = text => {
        const str = String(text ?? '')
        count += str.length + 1
        for (let i = 0; i < str.length; i++) {
            const c = str.charCodeAt(i)
            h1 = Math.imul(h1 ^ c, 0x01000193)
            h2 = Math.imul(h2 ^ ((c + i) & 0xffff), 0x85ebca6b)
        }
        h1 = Math.imul(h1 ^ 0x1f, 0x01000193)
        h2 = Math.imul(h2 ^ 0x1f, 0x85ebca6b)
    }
    const hashSheet = (sheet, ancestors = new Set()) => {
        if (!sheet) { mix('null'); return }
        mix(sheet.disabled ? '1' : '0')
        mix(sheet.media?.mediaText ?? '')
        if (ancestors.has(sheet)) { mix('cycle'); return }
        ancestors.add(sheet)
        try {
            const rules = sheet.cssRules
            mix(String(rules.length))
            for (let i = 0; i < rules.length; i++) {
                const rule = rules[i]
                if (unsupportedImport(rule)) continue
                mix(rule.cssText)
                if (rule.type === CSSRule.IMPORT_RULE) {
                    hashSheet(rule.styleSheet, ancestors)
                }
            }
        } catch (error) {
            if (error.name !== 'SecurityError') throw error
            mix('opaque')
        } finally { ancestors.delete(sheet) }
    }
    const nodes = stylesheetNodes(doc)
    mix(String(nodes.length))
    for (const node of nodes) {
        mix(node.disabled || node.sheet?.disabled ? '1' : '0')
        if (node.sheet) hashSheet(node.sheet)
        else if (node.localName === 'style') mix(node.textContent)
        else mix(node.getAttribute('href') ?? '')
    }
    return `${(h1 >>> 0).toString(16)}:${(h2 >>> 0).toString(16)}:${count}`
}

const copyStylesheetState = (source, root) => {
    const copies = stylesheetNodes(root)
    const snapshots = []
    stylesheetNodes(source).forEach((node, index) => {
        const copy = copies[index]
        // Disabled inline sheets lose their state on importNode. Omit inactive
        // CSS from this inert copy, including the later direction-measurement
        // clone, rather than letting it briefly affect layout or fetch imports.
        if (node.disabled || node.sheet?.disabled) copy.remove()
        else {
            const state = snapshotStylesheet(node.sheet)
            if (node.localName === 'style') copy.textContent = state?.rules?.map(rule => rule.text).join('\n') ?? node.textContent
            if (state?.rules) snapshots.push({ node: copy, state })
        }
    })
    return snapshots
}

const restoreStylesheetState = async (snapshots, doc, waitForStylesheets, isCurrent) => {
    const changedRoots = new Set()
    let level = snapshots
    while (level.length) {
        for (const entry of level) {
            const sheet = entry.node ? entry.node.sheet : entry.sheet
            if (!sheet) throw new Error('pageTurnPreviewStylesheetUnavailable')
            entry.sheet = sheet
            entry.root ??= sheet
            if (sheet.disabled !== entry.state.disabled) {
                sheet.disabled = entry.state.disabled
                changedRoots.add(entry.root)
            }
            // CSSStyleSheet.media can diverge from its owner's media attribute.
            // Keep the markup intact and restore the live CSSOM condition too.
            if (sheet.media.mediaText !== entry.state.media) {
                sheet.media.mediaText = entry.state.media
                changedRoots.add(entry.root)
            }
            const { rules } = entry.state
            if (entry.state.disabled || !rules) continue
            const current = Array.from(sheet.cssRules, rule => rule.cssText)
            if (current.length === rules.length && current.every((text, index) => text === rules[index].text)) continue
            changedRoots.add(entry.root)
            // Edit each loaded sheet in place, preserving that sheet's href as
            // the base for relative images/fonts/imports at every import depth.
            while (sheet.cssRules.length) sheet.deleteRule(sheet.cssRules.length - 1)
            rules.forEach((rule, index) => sheet.insertRule(rule.text, index))
        }
        // Replacing a parent's imports can create new child sheets. Wait for
        // them before resolving their current CSSOM objects and restoring edits.
        await waitForStylesheets(doc)
        if (!isCurrent()) return false
        level = level.flatMap(({ sheet, state, root }) => {
            if (state.disabled || !state.rules) return []
            return state.rules.flatMap((rule, index) => rule.imported
                ? [{ sheet: sheet.cssRules[index]?.styleSheet, state: rule.imported, root }] : [])
        })
    }
    // Some engines expose a restored import's parsed rules before updating its
    // parent's cascade. Re-enable only changed roots once their children are
    // ready; the sheets and their loaded resources keep their existing identity.
    for (const sheet of changedRoots) {
        sheet.disabled = true
        sheet.disabled = false
    }
    return true
}

const unsupportedImport = rule => rule.type === CSSRule.IMPORT_RULE
    && rule.supportsText && !CSS.supports(`(${rule.supportsText})`)

const discardUnsupportedInlineImports = node => {
    if (node.localName !== 'style' || !node.sheet) return
    const rules = Array.from(node.sheet.cssRules)
    if (!rules.some(unsupportedImport)) return
    // Only the inert copy changes. Updating text as well as CSSOM keeps later
    // direction-measurement clones from restoring ignored imports whose fetch
    // can still delay a document's load in WebKit/Chromium.
    node.textContent = rules.filter(rule => !unsupportedImport(rule)).map(rule => rule.cssText).join('\n')
}

const stylesheetImportState = sheet => {
    const imports = []
    const visited = new Set()
    const visit = sheet => {
        if (!sheet) return false
        if (sheet.disabled) return true
        if (visited.has(sheet)) return true
        visited.add(sheet)
        let rules
        try { rules = sheet.cssRules } catch (error) {
            // Opaque publication CSS can paint without exposing its rules.
            if (error.name === 'SecurityError') return true
            throw error
        }
        let ready = true
        for (const rule of rules) {
            if (rule.type !== CSSRule.IMPORT_RULE) continue
            // A false condition contributes no paint. Its null styleSheet can
            // mean ignored CSS rather than pending CSS in sandboxed WebKit.
            if (unsupportedImport(rule)) continue
            imports.push(rule, rule.styleSheet, rule.styleSheet?.disabled)
            if (!visit(rule.styleSheet)) ready = false
        }
        return ready
    }
    return { sheet, ready: visit(sheet), imports }
}

const nextPreviewFrame = signal => new Promise(resolve => {
    if (signal?.aborted) { resolve(false); return }
    let frame, finished = false
    const finish = ready => {
        if (finished) return
        finished = true
        cancelAnimationFrame(frame)
        signal?.removeEventListener('abort', onAbort)
        resolve(ready)
    }
    const onAbort = () => finish(false)
    signal?.addEventListener('abort', onAbort, { once: true })
    frame = requestAnimationFrame(() => finish(true))
})

const createStylesheetReadiness = (isCurrent, signal) => {
    const readiness = new WeakMap()
    return root => Promise.all(Array.from(root.querySelectorAll('style, link[rel~="stylesheet"]'))
        // Inactive placeholders cannot contribute paint or reliably emit an
        // event: this includes blank links and styles in a non-CSS language.
        .filter(node => {
            if (node.disabled) return false
            if (node.localName !== 'style') return node.getAttribute('href')?.trim()
            const type = node.getAttribute('type')?.trim().toLowerCase()
            return !type || type === 'text/css'
        })
        .map(node => {
            const inline = node.localName === 'style'
            const readState = () => {
                discardUnsupportedInlineImports(node)
                return stylesheetImportState(node.sheet)
            }
            const state = readState()
            const identity = inline ? node.textContent : node.href
            const existing = readiness.get(node)
            // CSSOM insertRule/deleteRule do not update textContent. Include
            // the import graph and sheet identity when reusing a settled wait.
            if (existing?.identity === identity && existing.sheet === state.sheet
                && existing.disabled === node.disabled
                && existing.imports.length === state.imports.length
                && existing.imports.every((value, index) => value === state.imports[index])) return existing.promise
            // Retargeting can briefly leave the previous sheet associated with
            // a link. Inline CSS exposes its sheet before @imports finish, so
            // also inspect its import tree before accepting a frame probe.
            const previousSheet = !inline && existing?.identity !== identity ? existing?.sheet : null
            const hasCurrentSheet = state => state.sheet && state.sheet !== previousSheet && state.ready
            const entry = { identity, ...state, disabled: node.disabled, promise: null }
            if (hasCurrentSheet(state)) {
                entry.promise = Promise.resolve()
                readiness.set(node, entry)
                return entry.promise
            }
            entry.promise = new Promise((resolve, reject) => {
                let frame, finished = false
                const finish = (error = null, cancelled = false) => {
                    if (finished) return
                    finished = true
                    cancelAnimationFrame(frame)
                    node.removeEventListener('load', onLoad)
                    node.removeEventListener('error', onError)
                    signal?.removeEventListener('abort', onAbort)
                    if (error) { reject(error); return }
                    if (cancelled) { resolve(); return }
                    try {
                        Object.assign(entry, readState(), {
                            identity: inline ? node.textContent : node.href, disabled: node.disabled,
                        })
                        resolve()
                    } catch (error) { reject(error) }
                }
                const onLoad = () => {
                    try {
                        // A queued load for the previous import graph cannot
                        // authorize a new CSSOM resource that is still pending.
                        if (hasCurrentSheet(readState())) finish()
                    } catch (error) { finish(error) }
                }
                const onError = () => finish()
                const onAbort = () => finish(null, true)
                const check = () => {
                    // Sandboxed WebKit can expose an applied sheet without
                    // dispatching its load callback. Keep scripts prohibited;
                    // the paginator deadline still bounds unavailable sheets.
                    try {
                        if (!isCurrent()) finish(null, true)
                        else if (node.disabled || hasCurrentSheet(readState())) finish()
                        else frame = requestAnimationFrame(check)
                    } catch (error) { finish(error) }
                }
                node.addEventListener('load', onLoad)
                node.addEventListener('error', onError)
                signal?.addEventListener('abort', onAbort, { once: true })
                if (signal?.aborted) onAbort()
                else frame = requestAnimationFrame(check)
            })
            readiness.set(node, entry)
            return entry.promise
        }))
}

export const preparePageTurnPreviewDocument = async (doc, source, baseURL, isCurrent, afterLoad, signal = null) => {
    const current = () => !signal?.aborted && isCurrent()
    if (!current()) return false
    // An iframe's initial about:blank document uses quirks mode. Importing the
    // chapter root does not change it, so margins can jump on commit. Parse only
    // a blank shell in the source mode, then import the content once.
    const doctype = source.contentType === 'text/html' && source.doctype
        ? new XMLSerializer().serializeToString(source.doctype)
        : source.compatMode === 'BackCompat' ? '' : '<!doctype html>'
    doc.open()
    doc.write(`${doctype}<html><head></head><body></body></html>`)
    doc.close()
    const root = doc.importNode(source.documentElement, true)
    const stylesheetSnapshots = copyStylesheetState(source, root)
    // Give input/painting a turn between copying and laying out long chapters.
    if (!await nextPreviewFrame(signal) || !current()) return false
    root.querySelectorAll('script, iframe, object, embed, base, meta[http-equiv]').forEach(el => el.remove())
    const head = root.querySelector('head') ?? root.insertBefore(doc.createElement('head'), root.firstChild)
    const base = doc.createElement('base')
    base.href = baseURL
    const csp = doc.createElement('meta')
    csp.httpEquiv = 'Content-Security-Policy'
    // The containing iframe's sandbox and this CSP both prohibit scripts,
    // including inline handlers. No sidecars are bootstrapped in this document.
    csp.content = "script-src 'none'; object-src 'none'; frame-src 'none'"
    head.prepend(csp, base)

    const waitForStylesheets = createStylesheetReadiness(current, signal)
    // Install listeners before connecting publication CSS, including
    // cached stylesheets which can settle immediately on insertion.
    const stylesheets = waitForStylesheets(root)
    doc.replaceChild(root, doc.documentElement)
    await stylesheets
    if (!current()) return false
    if (!await restoreStylesheetState(stylesheetSnapshots, doc, waitForStylesheets, current)) return false
    // A newly restored import can expose CSSOM before its cascade invalidation
    // completes. Start reader paint hooks on the next frame, after that load turn.
    if (!await nextPreviewFrame(signal) || !current()) return false
    await afterLoad?.(doc)
    if (!current()) return false
    // Reader paint preparation can forward CSS absent from the cached chapter.
    // Reuse settled publication promises (including failures) and wait for new
    // or changed resources before measuring columns.
    await waitForStylesheets(doc)
    if (!await nextPreviewFrame(signal)) return false
    return current()
}

export const createPageTurnPreviewSurface = (top, content, head, foot) => {
    const sheet = top.cloneNode(false)
    sheet.classList.add('mnb-slide-sheet')
    sheet.classList.remove('reader-loading')
    sheet.style.visibility = 'hidden'
    sheet.setAttribute('aria-hidden', 'true')
    sheet.inert = true
    const container = content.cloneNode(false)
    const header = head.cloneNode(true)
    const footer = foot.cloneNode(true)
    const paper = document.createElement('div')
    paper.className = 'mnb-slide-paper'
    sheet.append(paper, header, container, footer)
    const lift = document.createElement('div')
    lift.className = 'mnb-slide-lift'
    lift.style.opacity = '0'
    lift.setAttribute('aria-hidden', 'true')
    const shade = document.createElement('div')
    shade.className = 'mnb-slide-shade'
    shade.style.opacity = '0'
    const neighborShade = shade.cloneNode()
    sheet.append(neighborShade)
    const edgeShadow = document.createElement('div')
    edgeShadow.className = 'mnb-slide-edge-shadow'
    edgeShadow.style.opacity = '0'
    edgeShadow.setAttribute('aria-hidden', 'true')
    return { sheet, container, header, footer, lift, shade, neighborShade, edgeShadow }
}

// Cross-chapter turns peek a themed page with a centered spinner instead of
// preloading and rendering the neighbor chapter's DOM during the swipe.
export const createPageTurnChapterLoadingSurface = top => {
    const sheet = top.cloneNode(false)
    sheet.classList.add('mnb-slide-sheet', 'mnb-slide-chapter-loading')
    sheet.classList.remove('reader-loading')
    sheet.style.visibility = 'hidden'
    sheet.setAttribute('aria-hidden', 'true')
    sheet.inert = true
    const paper = document.createElement('div')
    paper.className = 'mnb-slide-paper'
    paper.setAttribute('aria-hidden', 'true')
    const spinnerHost = document.createElement('div')
    spinnerHost.className = 'mnb-slide-chapter-spinner'
    spinnerHost.setAttribute('aria-hidden', 'true')
    const spinner = document.createElement('div')
    spinner.className = 'mnb-slide-ispinner'
    for (let i = 0; i < 8; i += 1) {
        const blade = document.createElement('div')
        blade.className = 'mnb-slide-ispinner-blade'
        spinner.append(blade)
    }
    spinnerHost.append(spinner)
    const lift = document.createElement('div')
    lift.className = 'mnb-slide-lift'
    lift.style.opacity = '0'
    lift.setAttribute('aria-hidden', 'true')
    const shade = document.createElement('div')
    shade.className = 'mnb-slide-shade'
    shade.style.opacity = '0'
    const neighborShade = shade.cloneNode()
    sheet.append(paper, spinnerHost, neighborShade)
    const edgeShadow = document.createElement('div')
    edgeShadow.className = 'mnb-slide-edge-shadow'
    edgeShadow.style.opacity = '0'
    edgeShadow.setAttribute('aria-hidden', 'true')
    return { sheet, spinnerHost, lift, shade, neighborShade, edgeShadow }
}

export const disposePageTurnPreviewSurface = preview => {
    if (!preview) return null
    let cleanupError = null
    for (const dispose of [
        () => preview.observer?.disconnect(),
        () => preview.view?.destroy(),
        () => preview.sheet?.remove(),
        () => preview.lift?.remove(),
        () => preview.shade?.remove(),
        () => preview.edgeShadow?.remove(),
    ]) {
        try { dispose() } catch (error) { cleanupError ??= error }
    }
    return cleanupError
}

export const applySlidePreviewDirection = (sheet, directionInfo, {
    flow,
    enableColumnizationOptimizations,
    prepareLayoutMeasurement,
}) => {
    const previewDirection = {
        vertical: !!directionInfo?.vertical,
        verticalRTL: !!directionInfo?.verticalRTL,
        rtl: !!directionInfo?.rtl,
    }
    sheet.classList.toggle('vertical', previewDirection.vertical)
    prepareLayoutMeasurement({
        top: sheet,
        vertical: previewDirection.vertical,
        flow,
        enableColumnizationOptimizations,
    })
    sheet.setAttribute('dir', previewDirection.rtl ? 'rtl' : 'ltr')
    return previewDirection
}

export const computeSlidePreviewLayout = ({
    activeLayout,
    directionInfo,
    container,
    cssDefaults,
    enableColumnizationOptimizations,
    isSingleMedia,
    inlineCharacterAdvance,
    minInlineCharsForMulticolumn,
}) => {
    const vertical = !!directionInfo?.vertical
    const flow = activeLayout.flow
    const isPaginatedVertical = vertical && flow !== 'scrolled'
    const rect = container?.getBoundingClientRect?.()
    const width = rect && rect.width > 0 ? rect.width : activeLayout.width
    const height = rect && rect.height > 0 ? rect.height : activeLayout.height
    const topMargin = enableColumnizationOptimizations
        ? (isPaginatedVertical ? cssDefaults.verticalPaginatedTopMarginPx : cssDefaults.topMarginPx)
        : activeLayout.topMargin
    const bottomMargin = enableColumnizationOptimizations
        ? (isPaginatedVertical ? cssDefaults.verticalPaginatedBottomMarginPx : cssDefaults.bottomMarginPx)
        : activeLayout.bottomMargin
    const size = vertical ? height : width
    const g = cssDefaults.gapPct / 100
    const rawGap = -g / (g - 1) * size
    const gap = enableColumnizationOptimizations
        ? (isPaginatedVertical
            ? cssDefaults.verticalPaginatedGapPx
            : Math.max(rawGap, cssDefaults.minGapPx))
        : activeLayout.gap
    const baseLayout = { ...activeLayout, width, height, topMargin, bottomMargin, gap }
    if (isSingleMedia) return { ...baseLayout, divisor: 1, columnWidth: cssDefaults.maxInlineSizePx }
    const portrait = height > width
    const maxColumns = portrait
        ? (vertical ? cssDefaults.maxColumnCount : cssDefaults.maxColumnCountPortrait)
        : (vertical ? cssDefaults.maxColumnCountPortrait : cssDefaults.maxColumnCount)
    const forceSpread = maxColumns > 1 && (vertical || width > height)
    const candidate = Math.max(1, forceSpread ? maxColumns
        : Math.min(maxColumns, Math.ceil(size / cssDefaults.maxInlineSizePx)))
    const divisor = candidate > 1 && (size / candidate - gap) / inlineCharacterAdvance < minInlineCharsForMulticolumn
        ? 1 : candidate
    return { ...baseLayout, divisor, columnWidth: size / divisor - gap }
}

const EDGE_SHADOW_WIDTH_PX = 20

export const paintPageTurnPreview = (top, surface, pose, direction, reading = 'ltr', width = 0, options = null) => {
    top.style.transform = `translate3d(${pose.currentX}px,0,0)`
    surface.sheet.style.transform = `translate3d(${pose.neighborX}px,0,0)`
    top.style.zIndex = direction > 0 ? '2' : '1'
    surface.sheet.style.zIndex = direction > 0 ? '1' : '2'
    if (surface.lift) {
        surface.lift.style.opacity = String(pose.currentLift ?? 0)
    }
    surface.shade.style.opacity = pose.currentShade
    surface.neighborShade.style.opacity = pose.neighborShade
    // The current page fully covers its neighbor at rest. Hiding the shaded
    // copy avoids an antialiased outline around the rounded corners.
    surface.sheet.style.visibility = pose.progress > 0 ? 'visible' : 'hidden'
    if (surface.edgeShadow) {
        const visible = pose.progress > 0 && pose.progress < 1 && width > 0
        if (visible) {
            const topSheetX = direction > 0 ? pose.currentX : pose.neighborX
            const rtl = reading === 'rtl'
            const edgeX = rtl ? topSheetX - EDGE_SHADOW_WIDTH_PX : topSheetX + width
            const fade = Math.min(1, pose.progress * 10, (1 - pose.progress) * 10)
            surface.edgeShadow.dataset.side = rtl ? 'left' : 'right'
            surface.edgeShadow.dataset.nearBlack = options?.nearBlack ? 'true' : 'false'
            surface.edgeShadow.style.transform = `translate3d(${edgeX}px,0,0)`
            surface.edgeShadow.style.opacity = String(fade)
        } else {
            surface.edgeShadow.style.opacity = '0'
        }
    }
}

export const paintEdgeRubberBand = (top, offsetX) => {
    top.style.transform = offsetX === 0 ? '' : `translate3d(${offsetX}px,0,0)`
}
