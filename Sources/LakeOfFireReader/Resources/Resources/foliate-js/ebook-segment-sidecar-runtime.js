import {
    compactEbookSegmentMetadataPayloadIsCurrent,
    compactEbookSegmentSchemaVersionsAreCompatible,
    compactEbookSegmentSidecarVersion,
    expandCompactEbookSegmentResolution,
    expandCompactEbookSegmentIDToken,
} from './ebook-segment-identity.js';

export const stableSegmentID = (sentenceID, segmentHash) => (
    typeof sentenceID === 'string' && sentenceID.length > 0
    && typeof segmentHash === 'string' && segmentHash.length > 0
        ? `${sentenceID}-${segmentHash}`
        : null
);

export const manabiSegmentSidecarParserVersion = compactEbookSegmentSidecarVersion;
export const manabiSegmentSidecarNativeVersion = Number.isSafeInteger(
    globalThis.manabi_compactSegmentSidecarSchemaVersion
)
    ? globalThis.manabi_compactSegmentSidecarSchemaVersion
    : null;
export const manabiSegmentSidecarSchemaIsCompatible = compactEbookSegmentSchemaVersionsAreCompatible(
    manabiSegmentSidecarNativeVersion
);
export const manabiCanParseCompactSegmentSidecar = (payload) => (
    manabiSegmentSidecarSchemaIsCompatible
    && compactEbookSegmentMetadataPayloadIsCurrent(payload)
);
globalThis.manabi_segmentSidecarSchemaDiagnostics = Object.freeze({
    parserVersion: manabiSegmentSidecarParserVersion,
    nativeVersion: manabiSegmentSidecarNativeVersion,
    nativeSchemaIsCompatible: manabiSegmentSidecarSchemaIsCompatible,
    acceptsPayload: manabiCanParseCompactSegmentSidecar,
});

export const manabiSidecarTableValue = (table, index, fallback = null) => (
    Number.isInteger(index) && Array.isArray(table) && index >= 0 && index < table.length
        ? table[index]
        : fallback
);

export const manabiSidecarTableArray = (tables, shortKey) => (
    Array.isArray(tables?.[shortKey])
        ? tables[shortKey]
        : []
);

export const manabiExpandSegmentIDToken = expandCompactEbookSegmentIDToken;

export const manabiExpandCompactSegmentMetadata = (segment, tables) => {
    const segmentHash = manabiSidecarTableValue(tables.h, segment?.[1], null);
    const sentenceID = manabiSidecarTableValue(tables.sid, segment?.[9], null);
    const paragraphID = manabiSidecarTableValue(tables.pid, segment?.[10], null);
    const jmdictEntryIDs = manabiSidecarTableValue(tables.j, segment?.[2], []);
    const jmnedictEntryIDs = manabiSidecarTableValue(tables.n, segment?.[3], []);
    const resolution = expandCompactEbookSegmentResolution(
        manabiSidecarTableValue(tables.res, segment?.[11], null),
        jmdictEntryIDs,
        jmnedictEntryIDs
    );
    return {
        i: manabiExpandSegmentIDToken(segment?.[0]),
        h: segmentHash,
        sid: stableSegmentID(sentenceID, segmentHash),
        sentenceID,
        paragraphID,
        pid: paragraphID,
        j: jmdictEntryIDs,
        n: jmnedictEntryIDs,
        s: manabiSidecarTableValue(tables.s, segment?.[4], null),
        ns: manabiSidecarTableValue(tables.ns, segment?.[5], null),
        p: manabiSidecarTableValue(tables.p, segment?.[6], null),
        l: segment?.[7],
        x: manabiSidecarTableValue(tables.x, segment?.[8], null),
        scopeText: manabiSidecarTableValue(tables.x, segment?.[12], null),
        paragraphScopeText: manabiSidecarTableValue(tables.x, segment?.[13], null),
        selectedLexicon: resolution?.selectedLexicon ?? null,
        selectedEntryID: resolution?.selectedEntryID ?? null,
        canonicalSearchString: resolution?.canonicalSearchString ?? null,
        requiresCommittedDictionarySelection: true,
    };
};

export const manabiCompactSegmentMetadataTables = (payload) => ({
    h: manabiSidecarTableArray(payload.t, 'h'),
    j: manabiSidecarTableArray(payload.t, 'j'),
    n: manabiSidecarTableArray(payload.t, 'n'),
    s: manabiSidecarTableArray(payload.t, 's'),
    ns: manabiSidecarTableArray(payload.t, 'ns'),
    p: manabiSidecarTableArray(payload.t, 'p'),
    x: manabiSidecarTableArray(payload.t, 'x'),
    sid: manabiSidecarTableArray(payload.t, 'sid'),
    pid: manabiSidecarTableArray(payload.t, 'pid'),
    res: manabiSidecarTableArray(payload.t, 'res'),
});

export const manabiSegmentMetadataAliases = (segment) => {
    const aliases = [];
    const add = (identifier) => {
        if (typeof identifier !== 'string' || identifier.length === 0) return;
        if (!aliases.includes(identifier)) aliases.push(identifier);
    };
    add(segment?.i);
    add(segment?.sid);
    return aliases;
};

export class ManabiLazySegmentMetadataMap extends Map {
    constructor(payload) {
        super();
        this.compactSegments = [];
        this.tables = null;
        this.indexedSegmentCount = 0;
        this.materializedSegmentCount = 0;
        this.stableAliasesIndexed = false;
        if (!manabiCanParseCompactSegmentSidecar(payload)) {
            return;
        }
        this.compactSegments = payload.s;
        this.tables = manabiCompactSegmentMetadataTables(payload);
        for (let tupleIndex = 0; tupleIndex < payload.s.length; tupleIndex += 1) {
            const compactSegment = payload.s[tupleIndex];
            const elementID = manabiExpandSegmentIDToken(compactSegment?.[0]);
            if (!elementID) continue;
            const reference = tupleIndex + 1;
            super.set(elementID, reference);
            this.indexedSegmentCount += 1;
        }
    }

    ensureStableAliasesIndexed() {
        if (this.stableAliasesIndexed || !this.tables) return;
        this.stableAliasesIndexed = true;
        for (let tupleIndex = 0; tupleIndex < this.compactSegments.length; tupleIndex += 1) {
            const compactSegment = this.compactSegments[tupleIndex];
            const segmentHash = manabiSidecarTableValue(this.tables.h, compactSegment?.[1], null);
            const sentenceID = manabiSidecarTableValue(this.tables.sid, compactSegment?.[9], null);
            const stableID = stableSegmentID(sentenceID, segmentHash);
            if (stableID && !super.has(stableID)) super.set(stableID, tupleIndex + 1);
        }
    }

    get(identifier) {
        let value = super.get(identifier);
        if (value === undefined) {
            this.ensureStableAliasesIndexed();
            value = super.get(identifier);
        }
        if (!Number.isInteger(value)) return value;
        const compactSegment = this.compactSegments[value - 1];
        if (!compactSegment || !this.tables) return undefined;
        const metadata = manabiExpandCompactSegmentMetadata(compactSegment, this.tables);
        for (const alias of manabiSegmentMetadataAliases(metadata)) {
            super.set(alias, metadata);
        }
        this.materializedSegmentCount += 1;
        return metadata;
    }

    has(identifier) {
        return this.get(identifier) !== undefined;
    }

    *entries() {
        const keys = Array.from(super.keys());
        for (const key of keys) {
            const value = this.get(key);
            if (value !== undefined) {
                yield [key, value];
            }
        }
    }

    *values() {
        for (const [, value] of this.entries()) {
            yield value;
        }
    }

    [Symbol.iterator]() {
        return this.entries();
    }

    forEach(callback, thisArg) {
        if (typeof callback !== 'function') {
            throw new TypeError('Expected a callback function');
        }
        for (const [key, value] of this.entries()) {
            Reflect.apply(callback, thisArg, [value, key, this]);
        }
    }
}

export class ManabiLazySegmentScopeMap extends Map {
    constructor(compactSegments, scopeTable, scopeTupleIndex) {
        super();
        this.compactSegments = compactSegments;
        this.scopeTable = scopeTable;
        this.scopeTupleIndex = scopeTupleIndex;
        this.isIndexed = false;
    }

    ensureIndexed() {
        if (this.isIndexed) return;
        // Sentence and paragraph pickers are user-driven. Build their deterministic sidecar
        // indexes on first use instead of allocating arrays for the whole section before paint.
        this.isIndexed = true;
        for (const compactSegment of this.compactSegments) {
            const scopeID = manabiSidecarTableValue(
                this.scopeTable,
                compactSegment?.[this.scopeTupleIndex],
                null
            );
            const elementID = manabiExpandSegmentIDToken(compactSegment?.[0]);
            if (typeof scopeID !== 'string' || scopeID.length === 0 || !elementID) continue;
            const existingSegmentIDs = super.get(scopeID);
            if (existingSegmentIDs) {
                existingSegmentIDs.push(elementID);
            } else {
                super.set(scopeID, [elementID]);
            }
        }
    }

    get size() {
        this.ensureIndexed();
        return super.size;
    }

    get(identifier) {
        this.ensureIndexed();
        return super.get(identifier);
    }

    has(identifier) {
        this.ensureIndexed();
        return super.has(identifier);
    }

    keys() {
        this.ensureIndexed();
        return super.keys();
    }

    values() {
        this.ensureIndexed();
        return super.values();
    }

    entries() {
        this.ensureIndexed();
        return super.entries();
    }

    forEach(callbackFn, thisArg) {
        this.ensureIndexed();
        return super.forEach(callbackFn, thisArg);
    }

    [Symbol.iterator]() {
        this.ensureIndexed();
        return super[Symbol.iterator]();
    }
}

export const manabiSegmentMetadataSidecarSnapshot = (doc) => {
    if (!doc) return { sidecars: [], sidecarTexts: [], sidecarPayloads: [], sidecarSignature: 'none' };
    const canonicalSidecar = doc.getElementById?.('mnb-segment-metadata') ?? null;
    // Processed EPUB sections have one canonical Swift-emitted sidecar. Keep this
    // bootstrap O(1); the general reader script owns dynamic multi-sidecar content.
    const sidecars = canonicalSidecar ? [canonicalSidecar] : [];
    const externalEntry = canonicalSidecar ? null : (doc.manabiExternalSegmentSidecar ?? null);
    const cachedSnapshot = doc.__manabiFoliateSegmentMetadataSidecarSnapshot;
    if (cachedSnapshot?.sidecars?.length === sidecars.length
        && sidecars.every((sidecar, index) => cachedSnapshot.sidecars[index] === sidecar)
        && cachedSnapshot.externalEntry === externalEntry) {
        return cachedSnapshot;
    }
    const sidecarTexts = sidecars.length > 0
        ? sidecars.map(sidecar => sidecar.textContent || '')
        : (externalEntry?.payload ? [''] : []);
    // The Swift-produced sidecar node is immutable for the lifetime of its EPUB document, and
    // cache reuse above is already guarded by node identity. Use an identity generation instead
    // of hashing its large JSON text on the first visible load.
    if (canonicalSidecar) {
        doc.__manabiFoliateSegmentMetadataSidecarGeneration =
            (doc.__manabiFoliateSegmentMetadataSidecarGeneration || 0) + 1;
    }
    const sidecarSignature = externalEntry?.signature
        ? `external:${externalEntry.signature}`
        : (canonicalSidecar
            ? `canonical:${doc.__manabiFoliateSegmentMetadataSidecarGeneration}`
            : 'none');
    const snapshot = {
        sidecars,
        sidecarTexts,
        sidecarPayloads: externalEntry?.payload ? [externalEntry.payload] : [],
        sidecarSignature,
        externalEntry,
    };
    doc.__manabiFoliateSegmentMetadataSidecarSnapshot = snapshot;
    return snapshot;
};

export const manabiSidecarNumberArray = (value) => Array.isArray(value)
    ? value.filter(item => typeof item === 'number' && Number.isFinite(item))
    : [];
