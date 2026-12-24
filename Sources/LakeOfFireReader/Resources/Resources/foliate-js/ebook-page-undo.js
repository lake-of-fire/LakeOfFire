import { bookScopeKey } from './book-reading-state.js'

// Fragments can change on the way back to the same section. A shared
// placeholder URL (about:blank, srcdoc) never identifies an EPUB chapter.
const sectionIdentity = document => {
    const url = document?.location?.href || document?.URL
    return typeof url === 'string' && /^[a-z][a-z0-9+.-]*:\/\/[^/]+\/[^#?]+/i.test(url)
        ? url.split('#', 1)[0] : null
}

// One native Mark acknowledgement, with a fixed deadline. Rebinding a
// chapter may change the document, never the receipt or its lifetime.
export class PageMarkUndoOffer {
    constructor(receipt, expiresAtMs) {
        Object.assign(this, receipt)
        this.sectionURL = sectionIdentity(receipt.document)
        this.stableSegmentIDSet = new Set(receipt.segments.map(segment => segment.stableSegmentID))
        this.visiblePageStableSegmentIDSet = new Set(receipt.visiblePageStableSegmentIDs)
        this.expiresAtMs = expiresAtMs
    }

    // A new chapter projection may arrive before relocation invalidates
    // the old iframe. In either order, the offer is inert until revalidated.
    detachChapter() {
        if (!this.nativeSidecarContentFingerprint && !this.sectionURL) return false
        this.document = null
        return true
    }

    retainOnInvalidation(details) {
        if (details?.chapterTransition || details?.chapterDocumentReplacement) return this.detachChapter()
        return details?.endcapTransition === true || details?.publicationReconciling === true
            || (details?.awaitingChapterCatalog === true && this.document === null)
    }

    // A detached receipt is inert on other chapters. A sample from the
    // original chapter must still match the exact reading pass and support.
    acceptProjection(state, { accountPresentation, document, endcapVisible }) {
        if (state.finished || !this.scope || accountPresentation !== this.accountPresentation
            || state.articleProgressID !== this.scope.articleProgressID
            || state.articleEpochID !== this.scope.articleEpochID
            || state.manualOverlayUnmarkEnabled !== true
            || state.manualSupportRevision !== this.manualSupportRevision) return false

        if (!state.scope) return endcapVisible && (!this.document || this.document === document)
        if (state.scope.chapterKey !== this.scope.chapterKey) return this.detachChapter()
        if (bookScopeKey(state.scope) !== bookScopeKey(this.scope)) return false
        if (this.document && this.document !== document) return false

        // A catalog can arrive before sidecar installation. Keep the offer
        // pending in that case. A known fingerprint mismatch revokes it.
        const fingerprint = document?.body?.dataset?.mnbNativeSidecarContentFingerprint
        if (fingerprint && this.nativeSidecarContentFingerprint
            && fingerprint !== this.nativeSidecarContentFingerprint) return false
        // Never let a URL overrule a fingerprint. Without one, require
        // a positive URL match as well as the scope and support checks.
        if (!this.nativeSidecarContentFingerprint && !this.document
            && (!this.sectionURL || sectionIdentity(document) !== this.sectionURL)) return false
        this.document = document
        return true
    }
}
