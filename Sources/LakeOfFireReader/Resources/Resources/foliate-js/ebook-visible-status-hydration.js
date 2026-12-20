// Native slides paint each neighboring snapshot separately. Expanding the live
// page here would put those neighbors back into every navigation highlight fade.
const adjacentSegmentsPerSide = 90;

export function statusHydrationRadius(renderer, requested) {
    if (renderer?.nativeSlideCommitActive === true) return 0;
    if (requested != null) return requested;
    // Later status refreshes must keep the same window as the native commit.
    // Only the Web-only slider relies on prepainting adjacent live content.
    if (renderer?.hasNativeSlideBridge) return 0;
    return renderer?.getAttribute?.('page-turn') === 'slide' ? adjacentSegmentsPerSide : 0;
}

// Keep the strict visible items first and leave the lookup and Mark Read payload
// untouched. Only the tracking renderer consumes the expanded copy.
export function createVisibleStatusHydrator({
    isDocumentLike, segmentMetadataBootstrap, orderedSegmentNodesForDocument,
    prepareVisibleSegmentsResult, hydrationItemForSegmentNode, visibleTrackingSignatureForResult,
    performanceNowMs, manabiTimelineMeasure,
}) {
    function expandForHydration(doc, visibleSegmentsResult, adjacentSegmentCount) {
        const visibleSegments = visibleSegmentsResult?.visibleSegments ?? [];
        if (!isDocumentLike(doc) || visibleSegments.length === 0 || adjacentSegmentCount <= 0) {
            return visibleSegmentsResult;
        }
        const existingBootstrap = visibleSegmentsResult?.segmentMetadataBootstrap;
        const bootstrap = existingBootstrap && existingBootstrap.renderabilityOnly !== true
            ? existingBootstrap
            : segmentMetadataBootstrap(doc);
        prepareVisibleSegmentsResult(visibleSegmentsResult, doc);
        const orderedSegments = orderedSegmentNodesForDocument(doc);
        const indexByNode = orderedSegments.indexByNode;
        const visibleIndexes = visibleSegments
            .map((item) => indexByNode.get(item?.node))
            .filter((index) => Number.isFinite(index));
        if (visibleIndexes.length === 0) {
            return visibleSegmentsResult;
        }
        const firstIndex = Math.min(...visibleIndexes);
        const lastIndex = Math.max(...visibleIndexes);
        const windowStart = Math.max(0, firstIndex - adjacentSegmentCount);
        const windowEnd = Math.min(orderedSegments.nodes.length - 1, lastIndex + adjacentSegmentCount);
        const seenNodes = new Set();
        const expandedSegments = [];
        for (const item of visibleSegments) {
            if (!item?.node || seenNodes.has(item.node)) {
                continue;
            }
            seenNodes.add(item.node);
            expandedSegments.push(item);
        }
        let addedCount = 0;
        for (let index = windowStart; index <= windowEnd; index += 1) {
            const node = orderedSegments.nodes[index];
            if (!node || seenNodes.has(node)) {
                continue;
            }
            const item = hydrationItemForSegmentNode(node, bootstrap);
            if (!item) {
                continue;
            }
            seenNodes.add(node);
            expandedSegments.push(item);
            addedCount += 1;
        }
        if (addedCount === 0) {
            return visibleSegmentsResult;
        }
        return {
            ...visibleSegmentsResult,
            visibleSegments: expandedSegments,
            segmentMetadataBootstrap: bootstrap,
            preparedVisiblePayload: true,
            hydrationStrictVisibleSegmentCount: visibleSegments.length,
            hydrationExpandedSegmentCount: expandedSegments.length,
            hydrationAdjacentAddedSegmentCount: addedCount,
            hydrationAdjacentSegmentCount: adjacentSegmentCount,
        };
    }

    return function hydrateVisibleTrackingStatusesForVisibleSegments(doc, visibleSegmentsResult, reason = 'unspecified', {
        synchronous = true,
        adjacentSegmentCount = 0,
        allowPartialTrackedWords = false,
        retainHiddenEbookStatusClasses = false,
    } = {}) {
        const startedAt = performanceNowMs();
        const view = doc?.defaultView ?? null;
        const hydrator = view?.manabi_hydrateVisibleTrackingStatuses ?? null;
        if (typeof hydrator !== 'function') {
            return null;
        }
        const expandedHydrationResult = expandForHydration(doc, visibleSegmentsResult, adjacentSegmentCount);
        const hydrationResult = expandedHydrationResult?.preparedVisiblePayload === true
            ? expandedHydrationResult
            : prepareVisibleSegmentsResult(expandedHydrationResult, doc);
        const visibleSegments = hydrationResult?.visibleSegments ?? [];
        const signature = visibleTrackingSignatureForResult(doc, hydrationResult, [
            `strict=${hydrationResult?.hydrationStrictVisibleSegmentCount ?? visibleSegments.length}`,
            `expanded=${hydrationResult?.hydrationExpandedSegmentCount ?? visibleSegments.length}`,
            `adjacent=${hydrationResult?.hydrationAdjacentSegmentCount ?? 0}`,
            `partial=${allowPartialTrackedWords === true}`,
            `retainHidden=${retainHiddenEbookStatusClasses === true}`,
        ]);
        if (doc.__manabiLastVisibleStatusHydrationRequestSignature === signature) {
            const coverage = {
                visibleSegmentCount: visibleSegments.length,
                skipped: true,
                skippedByParent: true,
                signatureLength: signature.length,
                mutatedCount: 0,
                wouldMutateCount: 0,
            };
            manabiTimelineMeasure('visibleStatusHydration.call', startedAt, {
                reason,
                visibleSegmentCount: visibleSegments.length,
                skipped: true,
                skippedByParent: true,
                signatureLength: signature.length,
            }, 0);
            return coverage;
        }
        doc.__manabiLastVisibleStatusHydrationRequestSignature = signature;
        let coverage = null;
        try {
            coverage = hydrator(visibleSegments, reason, {
                synchronous,
                allowPartialTrackedWords,
                retainHiddenEbookStatusClasses,
                strictVisibleSegmentCount: hydrationResult?.hydrationStrictVisibleSegmentCount,
            }) ?? null;
        } catch {
            if (doc) {
                doc.__manabiLastVisibleStatusHydrationRequestSignature = null;
            }
            return null;
        } finally {
            manabiTimelineMeasure('visibleStatusHydration.call', startedAt, {
                reason,
                visibleSegmentCount: visibleSegments.length,
                skipped: coverage?.skipped ?? null,
                signatureLength: coverage?.signatureLength ?? null,
                mutatedCount: coverage?.mutatedCount ?? null,
                wouldMutateCount: coverage?.wouldMutateCount ?? null,
                synchronous,
                scheduled: coverage?.scheduled ?? null,
                allowPartialTrackedWords,
                retainHiddenEbookStatusClasses,
                strictVisibleSegmentCount: hydrationResult?.hydrationStrictVisibleSegmentCount ?? visibleSegments.length,
                expandedSegmentCount: hydrationResult?.hydrationExpandedSegmentCount ?? visibleSegments.length,
                adjacentAddedSegmentCount: hydrationResult?.hydrationAdjacentAddedSegmentCount ?? 0,
                adjacentSegmentCount: hydrationResult?.hydrationAdjacentSegmentCount ?? 0,
            }, coverage?.skipped ? 0 : 50);
        }
        return coverage;
    };
}
