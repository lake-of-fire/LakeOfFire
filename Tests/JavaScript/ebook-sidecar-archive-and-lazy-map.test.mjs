import assert from 'node:assert/strict'
import fs from 'node:fs'
import test from 'node:test'
import { fileURLToPath } from 'node:url'
import path from 'node:path'
import vm from 'node:vm'

const foliateDir = path.resolve(
    path.dirname(fileURLToPath(import.meta.url)),
    '../../Sources/LakeOfFireReader/Resources/Resources/foliate-js'
)

globalThis.manabi_compactSegmentSidecarSchemaVersion = 14

const {
    ManabiLazySegmentMetadataMap,
    ManabiLazySegmentScopeMap,
} = await import('../../Sources/LakeOfFireReader/Resources/Resources/foliate-js/ebook-segment-sidecar-runtime.js')

const makeSchema14Payload = () => ({
    v: 14,
    t: {
        h: ['h1', 'h2', 'h3'],
        j: [[1001, 1002], [1001]],
        n: [[2001, 2002]],
        s: ['読む', '愛', '次'],
        ns: ['読む', '愛', '次'],
        p: ['v', 'n', 'n'],
        x: ['読む', '愛', '次', '「 読む', '愛。', '次。'],
        sid: ['s1'],
        pid: ['p1'],
        res: [
            { se: { namespace: 'jmdict', entryID: 1002 }, e: null, s: '読む' },
            { se: { namespace: 'jmnedict', entryID: 2002 }, e: null, s: '愛' },
            { se: { namespace: 'jmdict', entryID: 1001 }, e: null, s: '次' },
        ],
    },
    s: [
        ['!runtime-a', 0, 0, null, 0, 0, 0, null, 0, 0, 0, 0, 3, null],
        ['!runtime-b', 1, null, 0, 1, 1, 1, null, 1, 0, 0, 1, 4, null],
        ['!runtime-c', 2, 1, null, 2, 2, 2, null, 2, 0, 0, 2, 5, null],
    ],
})

test('ManabiLazySegmentMetadataMap materializes tuples across values, entries, iterator, and forEach', () => {
    const payload = makeSchema14Payload()
    const map = new ManabiLazySegmentMetadataMap(payload)

    const values = Array.from(map.values())
    assert.equal(values.length, 3)
    assert.equal(typeof values[0].sid, 'string')
    assert.equal(values[0].selectedLexicon, 'jmdict')
    assert.equal(values[0].selectedEntryID, 1002)
    assert.equal(values[0].scopeText, '「 読む')

    const freshMap = new ManabiLazySegmentMetadataMap(payload)
    const entries = Array.from(freshMap.entries())
    assert.equal(entries.length, 3)
    assert.equal(entries[1][0], 'runtime-b')
    assert.equal(entries[1][1].selectedLexicon, 'jmnedict')
    assert.equal(entries[1][1].selectedEntryID, 2002)

    const iterMap = new ManabiLazySegmentMetadataMap(payload)
    const iterated = []
    for (const [k, v] of iterMap) iterated.push([k, v.i])
    assert.deepEqual(iterated, [
        ['runtime-a', 'runtime-a'],
        ['runtime-b', 'runtime-b'],
        ['runtime-c', 'runtime-c'],
    ])

    const eachMap = new ManabiLazySegmentMetadataMap(payload)
    const seen = []
    eachMap.forEach((v, k) => seen.push([k, v.selectedEntryID]))
    assert.deepEqual(seen, [
        ['runtime-a', 1002],
        ['runtime-b', 2002],
        ['runtime-c', 1001],
    ])
})

test('ebook-viewer ManabiLazySentenceArchiveMap preserves scopeText, committed selections, and Map contract', () => {
    const source = fs.readFileSync(path.join(foliateDir, 'ebook-viewer.js'), 'utf8')
    const start = source.indexOf('const manabiResolveSelectedIdentity =')
    const end = source.indexOf('const directSegmentMetadataBootstrap =')
    assert.ok(start > 0 && end > start, 'Expected archive helper block in ebook-viewer.js')
    const slice = source.slice(start, end)

    const context = vm.createContext({
        ManabiLazySegmentMetadataMap,
        ManabiLazySegmentScopeMap,
        manabiSidecarNumberArray: (value) => Array.isArray(value) ? value.filter(Number.isSafeInteger) : [],
        manabiEscapedExampleSentenceHTML: (text) => String(text).replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;'),
    })
    vm.runInContext(
        `${slice}\nglobalThis.__testExports = { ManabiLazySentenceArchiveMap, manabiSentenceArchiveEntryFromSidecarSegments };`,
        context
    )

    const { ManabiLazySentenceArchiveMap } = context.__testExports
    const payload = makeSchema14Payload()
    const byID = new ManabiLazySegmentMetadataMap(payload)
    const segmentIDsBySentenceID = new ManabiLazySegmentScopeMap(byID.compactSegments, byID.tables.sid, 9)
    const archive = new ManabiLazySentenceArchiveMap(segmentIDsBySentenceID, byID)

    assert.equal(archive.size, 1)
    assert.equal(archive.has('s1'), true)
    assert.deepEqual(Array.from(archive.keys()), ['s1'])

    const entry = archive.get('s1')
    assert.equal(entry.text, '「 読む愛。次。')
    assert.equal(entry.sentenceHTML, '「 読む愛。次。')
    assert.deepEqual(Array.from(entry.sentenceJMDictIDs), [1002, 1001])
    assert.deepEqual(JSON.parse(JSON.stringify(entry.vocabularyCandidateGroups)), [
        { jmdictEntryIds: [1002], jmnedictEntryIds: [] },
        { jmdictEntryIds: [], jmnedictEntryIds: [2002] },
        { jmdictEntryIds: [1001], jmnedictEntryIds: [] },
    ])
    assert.equal(entry.segments.length, 3)
    assert.equal(entry.segments[0].displayText, '読む')
    assert.equal(entry.segments[0].scopeText, '「 読む')
    assert.equal(entry.segments[0].runtimeElementID, 'runtime-a')
    assert.equal(entry.segments[0].selectedLexicon, 'jmdict')
    assert.equal(entry.segments[0].selectedEntryID, 1002)
    assert.equal(entry.segments[0].stableSegmentID, entry.segments[0].segmentIdentifier)
    assert.equal(Array.from(archive.values()).length, 1)
})
