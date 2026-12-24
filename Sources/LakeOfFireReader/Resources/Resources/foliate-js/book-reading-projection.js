// A full ordered native publication replaces the local Mark overlay. Ordinary
// incremental Mark acknowledgements still use the existing merge path.
export const applyBookReadingProjection = (reader, state, apply) => {
    reader.optimisticReadSegmentIdentifiers.clear()
    reader.optimisticSentenceIdentifiersRead.clear()
    return apply({ ...reader.articleReadingProgress,
        readSegmentIdentifiers: state.readSegmentIdentifiers,
        sentenceIdentifiersRead: state.sentenceIdentifiersRead,
        ownedManualSegmentIDs: Array.isArray(state.ownedManualSegmentIDs) ? state.ownedManualSegmentIDs : [],
        ownedManualSentenceIDs: Array.isArray(state.ownedManualSentenceIDs) ? state.ownedManualSentenceIDs : [],
        manualSupportRevision: typeof state.manualSupportRevision === 'string' ? state.manualSupportRevision : null,
        manualOverlayUnmarkEnabled: state.manualOverlayUnmarkEnabled === true,
        chapterReadStatusesByLocation: state.chapterReadStatusesByLocation && typeof state.chapterReadStatusesByLocation === 'object'
            ? state.chapterReadStatusesByLocation
            : null,
        articleMarkedAsFinished: state.finished })
}
