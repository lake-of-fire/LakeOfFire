import assert from 'node:assert/strict'
import fs from 'node:fs'
import path from 'node:path'
import test from 'node:test'
import { fileURLToPath } from 'node:url'
import vm from 'node:vm'

const rootDir = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '../..')
const foliateDir = path.join(rootDir, 'Sources/LakeOfFireReader/Resources/Resources/foliate-js')
const paginatorSource = fs.readFileSync(path.join(foliateDir, 'paginator.js'), 'utf8')
const ebookViewerSource = fs.readFileSync(path.join(foliateDir, 'ebook-viewer.js'), 'utf8')
const readabilitySource = fs.readFileSync(
    path.join(rootDir, 'Sources/LakeOfFireContent/Resources/User Scripts/readability_initialization.template.js'),
    'utf8'
)

test('getBodylessComputedStyle snapshots writingMode/direction before removing iframe and tolerates headless docs', async () => {
    const start = paginatorSource.indexOf('async function getBodylessComputedStyle(')
    const end = paginatorSource.indexOf('function getDirectionFromDocument(', start)
    assert.ok(start > 0 && end > start)
    const slice = paginatorSource.slice(start, end)

    let iframeRemoved = false
    const makeFakeDoc = ({ includeHead = true, includeBody = true } = {}) => ({
        head: includeHead ? {
            cloneNode: () => ({
                querySelector: () => null,
                querySelectorAll: () => [],
            }),
        } : null,
        body: includeBody ? {
            dir: '',
            cloneNode: () => ({ dir: '' }),
        } : null,
        documentElement: {
            dir: '',
            attributes: [],
            getAttribute: () => '',
            setAttribute() {},
        },
        replaceWith() {},
    })

    const fakeIframe = {
        style: {},
        src: '',
        onload: null,
        contentDocument: {
            body: { dir: '' },
            documentElement: { dir: '' },
        },
        contentWindow: {
            getComputedStyle: () => ({
                get writingMode() { return iframeRemoved ? '' : 'vertical-rl' },
                get direction() { return iframeRemoved ? '' : 'rtl' },
            }),
        },
        remove() { iframeRemoved = true },
    }
    const sandbox = {
        Blob,
        URL: {
            createObjectURL: () => 'blob:fake',
            revokeObjectURL() {},
        },
        requestAnimationFrame: (cb) => cb(),
        manabiPerfNow: () => 0,
        manabiBlobResourceInfo: () => null,
        manabiTimelineMeasure() {},
        MANABI_ENABLE_PAGINATOR_DIAGNOSTICS: false,
        XMLSerializer: class { serializeToString() { return '<html></html>' } },
        document: {
            implementation: {
                createHTMLDocument: () => ({
                    head: { replaceWith() {} },
                    body: { replaceWith() {} },
                    documentElement: { setAttribute() {} },
                }),
            },
            createElement: () => {
                queueMicrotask(() => fakeIframe.onload?.())
                return fakeIframe
            },
            body: { appendChild() {} },
            documentElement: { appendChild() {} },
        },
    }
    vm.createContext(sandbox)
    const helpers = vm.runInContext(`(() => { ${slice}; return { getBodylessComputedStyle, getDirection }; })()`, sandbox)

    const fullResult = await helpers.getBodylessComputedStyle(makeFakeDoc())
    assert.equal(iframeRemoved, true)
    const fullDir = JSON.parse(JSON.stringify(await helpers.getDirection(fullResult)))
    assert.deepEqual(fullDir, { vertical: true, verticalRTL: true, rtl: true })

    iframeRemoved = false
    const headlessResult = await helpers.getBodylessComputedStyle(makeFakeDoc({ includeHead: false, includeBody: false }))
    const headlessDir = JSON.parse(JSON.stringify(await helpers.getDirection(headlessResult)))
    assert.deepEqual(headlessDir, { vertical: true, verticalRTL: true, rtl: true })
})

test('paginator disconnects pending sentinel IntersectionObserver and resolves on destroy', async () => {
    const start = paginatorSource.indexOf('    async #getSentinelVisibilities() {')
    const end = paginatorSource.indexOf('    #isSingleMediaElementWithoutText(', start)
    assert.ok(start > 0 && end > start)
    const methodSlice = paginatorSource.slice(start, end)

    let disconnectCalls = 0
    class NeverFiringIntersectionObserver {
        observe() {}
        disconnect() { disconnectCalls += 1 }
    }
    const sandbox = {
        requestAnimationFrame: (cb) => cb(),
        IntersectionObserver: NeverFiringIntersectionObserver,
    }
    vm.createContext(sandbox)
    const PaginatorHarness = vm.runInContext(`class PaginatorHarness {
        #destroyed = false;
        #elementVisibilityObserver = null;
        #elementMutationObserver = null;
        #pendingSentinelObservations = new Set();
        #view = {
            document: {
                body: {
                    getElementsByTagName: () => [{ id: 's-1' }],
                },
            },
        };
        #container = null;
        #expandedVisibleSentinelIDs(_els, set) { return Array.from(set); }
        ${methodSlice}
        runGetSentinelVisibilities() { return this.#getSentinelVisibilities(); }
        destroy() {
            this.#destroyed = true;
            this.#disconnectElementVisibilityObserver();
        }
    }; PaginatorHarness`, sandbox)

    const harness = new PaginatorHarness()
    const pending = harness.runGetSentinelVisibilities()
    await Promise.resolve()
    harness.destroy()
    const result = await pending
    assert.deepEqual(Array.from(result), [])
    assert.ok(disconnectCalls >= 1, 'destroy must disconnect pending sentinel IntersectionObserver')
})

test('buildMarkAllSectionsAsReadPayload reads cross-realm Map instances from iframe bootstrap', () => {
    const start = ebookViewerSource.indexOf('    buildMarkAllSectionsAsReadPayload(')
    const end = ebookViewerSource.indexOf('    async markAllSectionsAsRead(', start)
    assert.ok(start > 0 && end > start)
    const methodSlice = ebookViewerSource.slice(start, end)

    const foreign = vm.runInNewContext(`({
        segmentIDsBySentenceID: new Map([['sent-1', ['seg-1']]]),
        sentenceArchive: new Map([['sent-2', { sentenceHTML: '<span>hi</span>' }]]),
        byID: new Map([['rt-1', {
            i: 'rt-1',
            sid: 'seg-stable-1',
            sentenceID: 'sent-3',
            s: '読む',
            x: '読む',
        }]]),
    })`)
    assert.equal(foreign.segmentIDsBySentenceID instanceof Map, false)

    const fakeDoc = {
        body: { dataset: {} },
        querySelectorAll: () => [],
    }
    const sandbox = {
        getPrimaryRendererContent: () => ({ doc: fakeDoc }),
        isDocumentLike: () => true,
        segmentMetadataBootstrap: () => foreign,
        manabiReaderSegmentSelector: 'm-m',
        manabiReaderSentenceSelector: '.mnb-sen',
        stableEbookSegmentIdentityVersion: 1,
        segmentEntryIDsForMetadata: () => [1001],
    }
    vm.createContext(sandbox)
    const ReaderHarness = vm.runInContext(`class ReaderHarness {
        view = { renderer: {} };
        #applyCommittedMarkReadPayload() { return null; }
        ${methodSlice}
    }; ReaderHarness`, sandbox)
    const reader = new ReaderHarness()
    const payload = reader.buildMarkAllSectionsAsReadPayload()
    const ids = new Set(payload?.sentenceIdentifiers ?? [])
    assert.ok(ids.has('sent-1'))
    assert.ok(ids.has('sent-2'))
    assert.ok(ids.has('sent-3'))
    assert.ok(payload?.segments?.some(s => s.stableSegmentID === 'seg-stable-1'))
})

test('readability observer enables subtree, avoids leaking global cls, and avoids duplicate frame ping intervals', () => {
    let observedConfig = null
    let mutationCallback = null
    let intervalCount = 0
    let clearedIntervals = 0
    const windowListeners = new Map()
    const sandbox = {
        window: null,
        document: {
            readyState: 'complete',
            body: {
                classList: { contains: (c) => c === 'readability-mode' },
                dataset: {},
            },
            addEventListener() {},
        },
        crypto: { randomUUID: () => 'test-uuid' },
        getOriginURL: () => 'https://example.com/article',
        manabi_installReadabilityLocationObserver() {},
        manabi_requestAutomaticReadability() {},
        manabi_debouncedReadability() {},
        MutationObserver: class {
            constructor(cb) { mutationCallback = cb }
            observe(_target, config) { observedConfig = config }
        },
        setInterval: () => ++intervalCount,
        clearInterval: () => { clearedIntervals += 1 },
        webkit: { messageHandlers: { readabilityFramePing: { postMessage() {} } } },
    }
    sandbox.window = {
        frameElement: {},
        parent: {},
        addEventListener(type, fn) { windowListeners.set(type, fn) },
        webkit: sandbox.webkit,
    }
    vm.createContext(sandbox)

    const start = readabilitySource.indexOf('        var observer = new MutationObserver(')
    const end = readabilitySource.lastIndexOf('    }', readabilitySource.indexOf('    initialize()', start))
    assert.ok(start > 0 && end > start)
    const slice = readabilitySource.slice(start, end)
    vm.runInContext(`'use strict';\n${slice}`, sandbox)

    assert.equal(observedConfig?.subtree, true, 'MutationObserver on document must observe subtree')
    assert.doesNotThrow(() => mutationCallback([{
        type: 'attributes',
        attributeName: 'class',
        target: { classList: ['mnb-highlight'], textContent: 'hello' },
    }]))
    assert.equal('cls' in sandbox, false)
    assert.equal(intervalCount, 1)

    // Persisted BFCache pageshow without pagehide must not stack a second interval.
    sandbox.window.onpageshow({ persisted: true })
    assert.equal(intervalCount, 1)

    // After pagehide clears the interval, persisted pageshow recreates a single interval.
    windowListeners.get('pagehide')()
    assert.equal(clearedIntervals, 1)
    sandbox.window.onpageshow({ persisted: true })
    assert.equal(intervalCount, 2)
})
