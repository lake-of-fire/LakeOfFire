export const writingDirectionInputsForDocument = (
    doc,
    observed = globalThis,
) => {
    const body = doc?.body
    const documentElement = doc?.documentElement
    if (!body || !documentElement) return null
    const bootstrapText = doc.getElementById?.('mnb-writing-direction-bootstrap')?.textContent ?? ''
    const params = doc.location?.search ? new URLSearchParams(doc.location.search) : null
    const bodyStyle = body.getAttribute('style') ?? ''
    const rootStyle = documentElement.getAttribute('style') ?? ''
    return {
        href: doc.location?.href ?? null,
        bodyDirection: body.getAttribute('data-mnb-writing-direction') ?? null,
        foliateDirection: body.getAttribute('data-mnb-foliate-writing-direction') ?? params?.get('mnbWritingDirection') ?? null,
        foliateWritingMode: body.getAttribute('data-mnb-foliate-writing-mode') ?? params?.get('mnbWritingMode') ?? null,
        bodyHasVerticalClass: body.classList?.contains?.('reader-vertical-writing') === true,
        rootHasVrtlClass: documentElement.classList?.contains?.('vrtl') === true,
        rootHasExplicitDirectionClass:
            documentElement.classList?.contains?.('vrtl') === true
            || documentElement.classList?.contains?.('vltr') === true
            || documentElement.classList?.contains?.('hltr') === true
            || documentElement.classList?.contains?.('hrtl') === true,
        bodyStyleWritingMode: bodyStyle.match(/writing-mode\s*:\s*([^;]+)/i)?.[1]?.trim?.() ?? null,
        rootStyleWritingMode: rootStyle.match(/writing-mode\s*:\s*([^;]+)/i)?.[1]?.trim?.() ?? null,
        bootstrapWritingMode: bootstrapText.match(/writing-mode\s*:\s*([^;]+)/i)?.[1]?.trim?.() ?? null,
        observedBookWritingMode: observed.__manabiObservedBookWritingMode ?? null,
        observedBookDirection: observed.__manabiObservedBookWritingDirection ?? null,
    }
}

export const documentHasLocalWritingDirectionSignal = (doc, observed = globalThis) => {
    const inputs = writingDirectionInputsForDocument(doc, observed)
    if (!inputs) return true
    return !!(
        inputs.bodyDirection
        || inputs.foliateDirection
        || inputs.foliateWritingMode
        || inputs.bodyHasVerticalClass
        || inputs.rootHasVrtlClass
        || inputs.rootHasExplicitDirectionClass
        || inputs.bodyStyleWritingMode
        || inputs.rootStyleWritingMode
        || inputs.bootstrapWritingMode
    )
}

export const applyObservedWritingDirectionToDocument = (doc, observed = globalThis) => {
    const body = doc?.body
    const documentElement = doc?.documentElement
    if (!body?.dataset || !documentElement) return false
    if (documentHasLocalWritingDirectionSignal(doc, observed)) return false
    if (observed.__manabiObservedBookWritingDirection !== 'vertical') return false
    const writingMode = observed.__manabiObservedBookWritingMode === 'vertical-lr'
        ? 'vertical-lr'
        : 'vertical-rl'
    // The previous chapter is a fallback, never an override. Let the cascade
    // resolve even linked publisher CSS, including an explicit horizontal-tb
    // (otherwise indistinguishable from the browser's default).
    if (doc.head && doc.defaultView?.getComputedStyle) {
        const fallback = doc.createElementNS('http://www.w3.org/1999/xhtml', 'style')
        fallback.textContent = `:where(html) { writing-mode: ${writingMode} }`
        doc.head.prepend(fallback)
        if (doc.defaultView.getComputedStyle(body).writingMode !== writingMode) {
            fallback.remove()
            return false
        }
    }
    body.dataset.mnbFoliateWritingDirection = 'vertical'
    body.dataset.mnbFoliateWritingMode = writingMode
    body.classList.add('reader-vertical-writing')
    if (writingMode === 'vertical-rl') documentElement.classList.add('vrtl')
    return true
}

export const normalizeBookWritingDirection = value =>
    value === 'horizontal' || value === 'vertical' ? value : 'original'

// The processed chapter and the observed book default are shared across
// preferences. Only override the live document, after resolving its source.
export const chapterWritingDirection = (doc, original) => {
    const { body, documentElement } = doc
    const roots = [documentElement, body]
    const styles = roots.map(({ style }) => [
        style.getPropertyValue('writing-mode'), style.getPropertyPriority('writing-mode'),
    ])
    const sourceDirection = body.getAttribute('data-mnb-writing-direction')
    // Lookup and highlight styling also consult the publisher's root classes.
    const sourceClasses = ['vrtl', 'vltr', 'hltr', 'hrtl'].filter(name => documentElement.classList.contains(name))
    let checkedBlocks = false
    let current = 'original'
    let resolved = original
    return preference => {
        const next = normalizeBookWritingDirection(preference)
        if (next === current) return resolved
        // book-content.css handles ordinary block declarations. Inline
        // !important rules outrank it. Inspect these once, and only
        // for readers who actually request an override.
        if (!checkedBlocks) {
            checkedBlocks = true
            for (const block of body.querySelectorAll('[style*="writing-mode" i]')) {
                if (!block.style.getPropertyPriority('writing-mode')
                    || !block.matches('#reader-content, [data-mnb-reader-content-root], main, article, section, div, p, ' +
                        'h1, h2, h3, h4, h5, h6, blockquote, ul, ol, li, dl, dt, dd')
                    || block.closest('[data-mnb-horizontal-writing-island="true"], .mnb-media-wrapper, figure, button, [role="button"]')) continue
                roots.push(block)
                styles.push([block.style.getPropertyValue('writing-mode'), 'important'])
            }
        }
        current = next
        for (const name of sourceClasses) {
            const compatible = next === 'vertical' ? name === 'vrtl' : name.startsWith('h')
            documentElement.classList.toggle(name, next === 'original' || compatible)
        }
        if (next === 'original') {
            roots.forEach(({ style }, i) => style.setProperty('writing-mode', ...styles[i]))
            if (sourceDirection === null) body.removeAttribute('data-mnb-writing-direction')
            else body.dataset.mnbWritingDirection = sourceDirection
            body.removeAttribute('data-mnb-forced-writing-direction')
            resolved = original
            return resolved
        }
        const vertical = next === 'vertical'
        const writingMode = vertical ? 'vertical-rl' : 'horizontal-tb'
        for (const root of roots) root.style.setProperty('writing-mode', writingMode, 'important')
        body.dataset.mnbForcedWritingDirection = next
        body.dataset.mnbWritingDirection = next
        resolved = { ...original, vertical, verticalRTL: vertical, writingMode }
        return resolved
    }
}
