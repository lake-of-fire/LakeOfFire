import assert from 'node:assert/strict'
import test from 'node:test'

import {
    compactEbookSegmentMetadataPayloadIsCurrent,
    compactEbookSegmentSidecarVersion,
    expandCompactEbookSegmentResolution,
    ebookSegmentIdentity,
    ebookSegmentIdentifierAliases,
    stableEbookSegmentIdentityVersion,
} from '../../Sources/LakeOfFireReader/Resources/Resources/foliate-js/ebook-segment-identity.js'

test('accepts only exact current-schema segment tuples', () => {
    const payload = {
        v: 14,
        t: {
            h: ['hash'],
            j: [[1001]],
            n: [],
            s: ['読む'],
            ns: [],
            p: ['動詞'],
            x: ['読む'],
            sid: ['sentence'],
            pid: ['paragraph'],
            res: [{ se: { namespace: 'jmdict', entryID: 1001 }, s: '読む' }],
        },
        s: [['Ab09', 0, 0, null, 0, null, 0, null, 0, 0, 0, 0]],
    }

    assert.equal(compactEbookSegmentSidecarVersion, 14)
    assert.equal(stableEbookSegmentIdentityVersion, 1)
    assert.equal(compactEbookSegmentMetadataPayloadIsCurrent(payload), true)
    assert.equal(compactEbookSegmentMetadataPayloadIsCurrent({ ...payload, v: 9 }), false)
    assert.equal(compactEbookSegmentMetadataPayloadIsCurrent({
        ...payload,
        s: [[...payload.s[0], false]],
    }), false)
    assert.equal(compactEbookSegmentMetadataPayloadIsCurrent({
        ...payload,
        s: [['Ab09', 0, true, null, 0, null, 0, null, 0, 0, 0, 0]],
    }), false)
    assert.equal(compactEbookSegmentMetadataPayloadIsCurrent({
        ...payload,
        s: [payload.s[0], ['!mnb-sAb09', 0, 0, null, 0, null, 0, null, 0, 0, 0, 0]],
    }), false)

    assert.deepEqual(
        expandCompactEbookSegmentResolution(payload.t.res[0], [1001], []),
        {
            selectedLexicon: 'jmdict',
            selectedEntryID: 1001,
            canonicalSearchString: '読む',
        }
    )
    assert.deepEqual(
        expandCompactEbookSegmentResolution(
            { se: { namespace: 'jmnedict', entryID: 2001 }, s: '愛' },
            [1001],
            [2001]
        ),
        {
            selectedLexicon: 'jmnedict',
            selectedEntryID: 2001,
            canonicalSearchString: '愛',
        }
    )
    assert.equal(compactEbookSegmentMetadataPayloadIsCurrent({
        ...payload,
        t: {
            ...payload.t,
            res: [{ se: { namespace: 'jmnedict', entryID: 2001 }, s: '愛' }],
        },
    }), false)
})

test('typed resolution is authoritative and supplied legacy JMDict IDs stay valid', () => {
    const jmdictEntryIDs = [1001, 1002]
    const jmnedictEntryIDs = [2001, 2002]

    assert.deepEqual(
        expandCompactEbookSegmentResolution(
            { se: { namespace: 'jmnedict', entryID: 2001 }, e: 1001, s: '愛' },
            jmdictEntryIDs,
            jmnedictEntryIDs
        ),
        {
            selectedLexicon: 'jmnedict',
            selectedEntryID: 2001,
            canonicalSearchString: '愛',
        }
    )
    assert.deepEqual(
        expandCompactEbookSegmentResolution({ e: 1002, s: '読む' }, jmdictEntryIDs, jmnedictEntryIDs),
        {
            selectedLexicon: 'jmdict',
            selectedEntryID: 1002,
            canonicalSearchString: '読む',
        }
    )

    for (const resolution of [
        { se: { namespace: 'jmnedict', entryID: 0 }, e: 1001, s: '愛' },
        { se: { namespace: 'other', entryID: 1001 }, e: 1001, s: '読む' },
        { se: { namespace: 'jmdict', entryID: 9999 }, e: 1001, s: '読む' },
        { se: { namespace: 'jmnedict', entryID: 2001 }, e: 0, s: '愛' },
        { se: { namespace: 'jmnedict', entryID: 2001 }, e: 9999, s: '愛' },
    ]) {
        assert.equal(expandCompactEbookSegmentResolution(
            resolution,
            jmdictEntryIDs,
            jmnedictEntryIDs
        ), null)
    }

    const payload = {
        v: compactEbookSegmentSidecarVersion,
        t: {
            h: ['hash'],
            j: [jmdictEntryIDs],
            n: [jmnedictEntryIDs],
            s: ['読む'],
            ns: ['愛'],
            p: ['名詞'],
            x: ['読む'],
            sid: ['sentence'],
            pid: ['paragraph'],
            res: [{ se: { namespace: 'other', entryID: 1001 }, e: 1001, s: '読む' }],
        },
        s: [['!segment', 0, 0, 0, 0, 0, 0, null, 0, 0, 0, 0]],
    }
    assert.equal(compactEbookSegmentMetadataPayloadIsCurrent(payload), false)
})

const segmentNode = id => ({
    id,
    getAttribute: name => name === 'id' ? id : null,
})

test('uses only sidecar sid as durable segment identity', () => {
    const metadata = {
        i: 'metadata-element-id',
        sid: 'stable-id',
        h: 'segment-hash',
    }
    const identity = ebookSegmentIdentity(segmentNode('runtime-id'), metadata)

    assert.equal(identity.segmentIdentifier, 'stable-id')
    assert.equal(identity.hasSidecarStableID, true)
    assert.deepEqual(ebookSegmentIdentifierAliases(segmentNode('runtime-id'), metadata), ['stable-id'])
})

test('does not promote runtime, metadata, or hash IDs when sid is absent', () => {
    const identity = ebookSegmentIdentity(segmentNode('runtime-id'), {
        i: 'metadata-element-id',
        h: 'segment-hash',
    })

    assert.equal(identity.segmentIdentifier, null)
    assert.equal(identity.stableID, null)
    assert.equal(identity.hasSidecarStableID, false)
    assert.deepEqual(ebookSegmentIdentifierAliases(segmentNode('runtime-id'), identity), [])
})


test('schema 14 accepts scope text tuples and rejects malformed or old layouts', () => {
    const payload = {
        v: 14,
        t: { h: ['hash'], j: [], n: [], s: [], ns: [], p: [],
            x: ['桃', '  桃。\n隣の文。  '], sid: ['sentence'], pid: ['paragraph'] },
        s: [['!runtime', 0, null, null, null, null, null, null, 0, 0, 0, null, 1, 1]],
    }
    assert.equal(compactEbookSegmentMetadataPayloadIsCurrent(payload), true)
    for (const version of [12, 13, 15]) {
        assert.equal(compactEbookSegmentMetadataPayloadIsCurrent({ ...payload, v: version }), false)
    }
    for (const size of [11, 12, 13, 14]) {
        assert.equal(compactEbookSegmentMetadataPayloadIsCurrent({ ...payload,
            s: [payload.s[0].slice(0, size)] }), true)
    }
    for (const index of [12, 13]) {
        for (const invalid of [true, -1, 2, 0.5, '1']) {
            const tuple = payload.s[0].slice()
            tuple[index] = invalid
            assert.equal(compactEbookSegmentMetadataPayloadIsCurrent({ ...payload, s: [tuple] }), false)
        }
    }
    assert.equal(compactEbookSegmentMetadataPayloadIsCurrent({ ...payload,
        s: [[...payload.s[0], null]] }), false)
})

test('ManabiLazySegmentMetadataMap.ensureStableAliasesIndexed does not clobber already-materialized entries', async () => {
    const previousSchemaVersion = globalThis.manabi_compactSegmentSidecarSchemaVersion
    globalThis.manabi_compactSegmentSidecarSchemaVersion = compactEbookSegmentSidecarVersion
    try {
        const { ManabiLazySegmentMetadataMap } = await import(
            '../../Sources/LakeOfFireReader/Resources/Resources/foliate-js/ebook-segment-sidecar-runtime.js?ensure-stable-aliases'
        )
        const payload = {
            v: compactEbookSegmentSidecarVersion,
            t: {
                h: ['hash1', 'hash2'],
                j: [[1001], [1002]],
                n: [],
                s: ['読む', '書く'],
                ns: [],
                p: ['動詞'],
                x: ['読む', '書く'],
                sid: ['sen-1'],
                pid: ['par-1'],
                res: [
                    { se: { namespace: 'jmdict', entryID: 1001 }, s: '読む' },
                    { se: { namespace: 'jmdict', entryID: 1002 }, s: '書く' },
                ],
            },
            s: [
                ['!seg-1', 0, 0, null, 0, null, 0, null, 0, 0, 0, 0],
                ['!seg-2', 1, 1, null, 1, null, 0, null, 1, 0, 0, 1],
            ],
        }
        const map = new ManabiLazySegmentMetadataMap(payload)
        const first = map.get('seg-1')
        assert.ok(first)
        assert.equal(map.materializedSegmentCount, 1)
        assert.equal(map.stableAliasesIndexed, false)

        // Looking up an unknown ID triggers ensureStableAliasesIndexed().
        assert.equal(map.get('missing-id'), undefined)
        assert.equal(map.stableAliasesIndexed, true)

        // Already-materialized stable alias for seg-1 must remain the exact object without re-materializing.
        const sameFirst = map.get(first.sid)
        assert.equal(sameFirst, first)
        assert.equal(map.materializedSegmentCount, 1)
    } finally {
        globalThis.manabi_compactSegmentSidecarSchemaVersion = previousSchemaVersion
    }
})
