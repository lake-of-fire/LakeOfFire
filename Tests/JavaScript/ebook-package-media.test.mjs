import assert from 'node:assert/strict';
import test from 'node:test';
import {
    hydratePackageMedia,
    installPackageMediaHydration,
    isPackageMediaURL,
} from '../../Sources/LakeOfFireReader/Resources/Resources/foliate-js/ebook-package-media.js';

const packageURL = suffix =>
    `ebook://ebook/entry-source/source/g1-${'a'.repeat(64)}/OPS/Media/${suffix}`;

const makeElement = (src, owningMedia = null) => ({
    src,
    matches: selector => selector === 'audio, video' && owningMedia === null,
    closest: () => owningMedia,
});

test('package media URL validation is strict', () => {
    assert.equal(isPackageMediaURL(packageURL('voice.m4a')), true);
    assert.equal(isPackageMediaURL('ebook://ebook/entry/voice.m4a'), false);
    assert.equal(isPackageMediaURL('https://example.com/voice.m4a'), false);
    assert.equal(isPackageMediaURL('not a URL'), false);
});

test('media hydration coalesces fetches and retains fragments', async () => {
    const media = { loadCount: 0, load() { this.loadCount += 1; } };
    const audio = makeElement(`${packageURL('voice.m4a')}#t=1`, null);
    audio.load = media.load.bind(media);
    const source = makeElement(`${packageURL('voice.m4a')}#t=2`, audio);
    const fetches = [];
    const createdBlobs = [];
    const revokedBlobs = [];
    let pageHideListener;

    const results = await hydratePackageMedia({
        document: { querySelectorAll: () => [audio, source] },
        fetch: async url => {
            fetches.push(url);
            return {
                ok: true,
                blob: async () => ({ type: 'audio/mp4' }),
            };
        },
        createObjectURL: blob => {
            createdBlobs.push(blob);
            return 'blob:fixture';
        },
        revokeObjectURL: url => {
            revokedBlobs.push(url);
            if (revokedBlobs.length === 1) pageHideListener();
        },
        addPageHideListener: listener => { pageHideListener = listener; },
    });

    assert.deepEqual(results, [true, true]);
    assert.deepEqual(fetches, [packageURL('voice.m4a')]);
    assert.equal(createdBlobs.length, 1);
    assert.equal(audio.src, 'blob:fixture#t=1');
    assert.equal(source.src, 'blob:fixture#t=2');
    assert.equal(media.loadCount, 1);
    pageHideListener();
    assert.deepEqual(revokedBlobs, ['blob:fixture']);
});

test('media hydration ignores external sources', async () => {
    const audio = makeElement('https://example.com/voice.m4a');
    const results = await hydratePackageMedia({
        document: { querySelectorAll: () => [audio] },
        fetch: async () => {
            throw new Error('unexpected fetch');
        },
    });

    assert.deepEqual(results, [false]);
    assert.equal(audio.src, 'https://example.com/voice.m4a');
});

const sessionURL = suffix =>
    `ebook://ebook/entry-session/source/g1-${'b'.repeat(64)}/371cf379-d180-449d-bca2-13b902c3634d/OPS/Media/${suffix}`;

test('native session-backed media retains its exact capability during hydration', async () => {
    const audio = makeElement(`${sessionURL('voice.m4a')}#t=3`);
    let requested;
    assert.equal(isPackageMediaURL(audio.src), true);
    const result = await hydratePackageMedia({
        document: { querySelectorAll: () => [audio] },
        fetch: async url => { requested = url; return { ok: true, blob: async () => ({}) }; },
        createObjectURL: () => 'blob:session',
    });
    assert.deepEqual(result, [true]);
    assert.equal(requested, sessionURL('voice.m4a'));
    assert.equal(audio.src, 'blob:session#t=3');
});

test('package media does not borrow another native host or credential-bearing URL', () => {
    assert.equal(isPackageMediaURL(sessionURL('voice.m4a').replace('ebook://ebook/', 'ebook://other/')), false);
    assert.equal(isPackageMediaURL(sessionURL('voice.m4a').replace('ebook://ebook/', 'ebook://name@ebook/')), false);
});

test('page hide before a held media response cannot create or publish a leaked blob URL', async () => {
    const audio = makeElement(sessionURL('voice.m4a'));
    let release, hide, created = 0, loaded = 0, reads = 0;
    audio.load = () => { loaded += 1; };
    const result = hydratePackageMedia({
        document: { querySelectorAll: () => [audio] },
        fetch: () => new Promise(resolve => { release = resolve; }),
        addPageHideListener: listener => { hide = listener; },
        createObjectURL: () => { created += 1; return 'blob:unexpected'; },
    });
    hide();
    release({ ok: true, blob: async () => { reads += 1; return {}; } });
    assert.deepEqual(await result, [false]);
    assert.equal(reads, 0);
    assert.equal(created, 0);
    assert.equal(loaded, 0);
    assert.equal(audio.src, sessionURL('voice.m4a'));
});

test('page hide while response blob is pending prevents late object URL creation', async () => {
    const audio = makeElement(packageURL('voice.m4a'));
    let hide, releaseBlob, enteredBlob;
    let created = 0, loaded = 0;
    const revoked = [];
    const blob = new Promise(resolve => { releaseBlob = resolve; });
    const blobEntered = new Promise(resolve => { enteredBlob = resolve; });
    audio.load = () => { loaded += 1; };
    const result = hydratePackageMedia({
        document: { querySelectorAll: () => [audio] },
        fetch: async () => ({
            ok: true,
            blob: () => { enteredBlob(); return blob; },
        }),
        addPageHideListener: listener => { hide = listener; },
        createObjectURL: () => { created += 1; return 'blob:unexpected'; },
        revokeObjectURL: url => revoked.push(url),
    });
    await blobEntered;
    hide();
    hide();
    releaseBlob({});
    assert.deepEqual(await result, [false]);
    assert.equal(audio.src, packageURL('voice.m4a'));
    assert.equal(created, 0);
    assert.equal(loaded, 0);
    assert.deepEqual(revoked, []);
});

test('late response cannot publish to a detached media element', async () => {
    const audio = makeElement(packageURL('voice.m4a'));
    let release, hide, enteredFetch, loaded = 0;
    const fetchEntered = new Promise(resolve => { enteredFetch = resolve; });
    const created = [], revoked = [];
    audio.isConnected = true;
    audio.load = () => { loaded += 1; };
    const result = hydratePackageMedia({
        document: { querySelectorAll: () => [audio] },
        fetch: () => new Promise(resolve => { release = resolve; enteredFetch(); }),
        createObjectURL: () => { created.push('blob:detached'); return 'blob:detached'; },
        revokeObjectURL: url => revoked.push(url),
        addPageHideListener: listener => { hide = listener; },
    });
    await fetchEntered;
    audio.isConnected = false;
    release({ ok: true, blob: async () => ({}) });
    assert.deepEqual(await result, [false]);
    assert.equal(audio.src, packageURL('voice.m4a'));
    assert.equal(loaded, 0);
    assert.deepEqual(created, ['blob:detached']);
    assert.deepEqual(revoked, []);
    hide();
    hide();
    assert.deepEqual(revoked, ['blob:detached']);
});

test('page hide from the first load prevents a second owner publishing the same resource', async () => {
    const first = makeElement(sessionURL('voice.m4a#t=1'));
    const second = makeElement(sessionURL('voice.m4a#t=2'));
    let hide;
    const loads = [], revoked = [];
    first.load = () => { loads.push('first'); hide(); };
    second.load = () => { loads.push('second'); };
    const results = await hydratePackageMedia({
        document: { querySelectorAll: () => [first, second] },
        fetch: async () => ({ ok: true, blob: async () => ({}) }),
        createObjectURL: () => 'blob:shared',
        revokeObjectURL: url => revoked.push(url),
        addPageHideListener: listener => { hide = listener; },
    });
    assert.deepEqual(results, [true, false]);
    assert.equal(first.src, 'blob:shared#t=1');
    assert.equal(second.src, sessionURL('voice.m4a#t=2'));
    assert.deepEqual(loads, ['first']);
    hide();
    assert.deepEqual(revoked, ['blob:shared']);
});

test('late media response cannot overwrite an explicitly replaced source', async () => {
    const audio = makeElement(sessionURL('voice.m4a'));
    let release, hide, loaded = 0;
    const revoked = [];
    audio.load = () => { loaded += 1; };
    const result = hydratePackageMedia({
        document: { querySelectorAll: () => [audio] },
        fetch: () => new Promise(resolve => { release = resolve; }),
        createObjectURL: () => 'blob:old-source',
        revokeObjectURL: url => revoked.push(url),
        addPageHideListener: listener => { hide = listener; },
    });
    audio.src = 'https://example.com/replacement.m4a';
    release({ ok: true, blob: async () => ({}) });
    assert.deepEqual(await result, [false]);
    assert.equal(audio.src, 'https://example.com/replacement.m4a');
    assert.equal(loaded, 0);
    hide();
    assert.deepEqual(revoked, ['blob:old-source']);
});

test('reentrant document closure during blob creation releases it without publishing', async () => {
    const audio = makeElement(sessionURL('voice.m4a'));
    let hide;
    const revoked = [];
    const result = await hydratePackageMedia({
        document: { querySelectorAll: () => [audio] },
        fetch: async () => ({ ok: true, blob: async () => ({}) }),
        createObjectURL: () => { hide(); return 'blob:closing'; },
        revokeObjectURL: url => revoked.push(url),
        addPageHideListener: listener => { hide = listener; },
    });
    assert.deepEqual(result, [false]);
    assert.deepEqual(revoked, ['blob:closing']);
    assert.equal(audio.src, sessionURL('voice.m4a'));
});

for (const failureStage of ['fetch', 'response', 'blob']) {
    test(`a ${failureStage} failure does not prevent a delayed valid media source from loading`, async () => {
        const media = { loadCount: 0, load() { this.loadCount += 1; } };
        const missing = makeElement(packageURL('missing.m4a'), media);
        const valid = makeElement(packageURL('valid.m4a'), media);
        const failure = new Error(`injected ${failureStage} failure`);
        let releaseValid;
        let sawFailure;
        const failedRequest = new Promise(resolve => { sawFailure = resolve; });
        const hydration = hydratePackageMedia({
            document: { querySelectorAll: () => [missing, valid] },
            fetch: async url => {
                if (url === missing.src) {
                    sawFailure();
                    if (failureStage === 'fetch') throw failure;
                    return {
                        ok: failureStage !== 'response', status: 404,
                        blob: async () => { throw failure; },
                    };
                }
                return new Promise(resolve => { releaseValid = resolve; });
            },
            createObjectURL: () => 'blob:valid',
        });
        const rejected = assert.rejects(hydration, failureStage === 'response'
            ? /Failed to load ebook media: 404/
            : error => error === failure);
        await failedRequest;
        // Let the failure settle before the second source becomes available.
        await new Promise(resolve => setImmediate(resolve));
        releaseValid({ ok: true, blob: async () => ({}) });
        await rejected;
        await new Promise(resolve => setImmediate(resolve));

        assert.equal(valid.src, 'blob:valid');
        assert.equal(missing.src, packageURL('missing.m4a'));
        assert.equal(media.loadCount, 1, 'The valid alternative must be offered to the media element');
    });
}

test('ready media loads before an unrelated resource settles', async () => {
    const ready = makeElement(packageURL('ready.m4a'));
    const delayed = makeElement(packageURL('delayed.m4a'));
    let readyLoads = 0, delayedLoads = 0;
    ready.load = () => { readyLoads += 1; };
    delayed.load = () => { delayedLoads += 1; };
    let releaseDelayed, createdReady;
    const readyBlobCreated = new Promise(resolve => { createdReady = resolve; });
    const hydration = hydratePackageMedia({
        document: { querySelectorAll: () => [ready, delayed] },
        fetch: async url => url === ready.src
            ? { ok: true, blob: async () => ({ ready: true }) }
            : new Promise(resolve => { releaseDelayed = resolve; }),
        createObjectURL: blob => {
            if (blob.ready) createdReady();
            return blob.ready ? 'blob:ready' : 'blob:delayed';
        },
    });
    await readyBlobCreated;
    await new Promise(resolve => setImmediate(resolve));
    try {
        assert.equal(readyLoads, 1, 'Unrelated network work must not block playable media');
        assert.equal(delayedLoads, 0);
    } finally {
        releaseDelayed({ ok: true, blob: async () => ({}) });
        assert.deepEqual(await hydration, [true, true]);
    }
    assert.equal(readyLoads, 1);
    assert.equal(delayedLoads, 1);
});

test('one owner waits for its own alternatives but not a different held owner', async () => {
    const owner = makeElement('')
    let loads = 0
    owner.load = () => { loads += 1 }
    const first = makeElement(packageURL('first.m4a'), owner)
    const second = makeElement(packageURL('second.m4a'), owner)
    const unrelated = makeElement(packageURL('unrelated.m4a'))
    const releases = new Map()
    const hydration = hydratePackageMedia({
        document: { querySelectorAll: () => [first, second, unrelated] },
        fetch: url => new Promise(resolve => releases.set(url, resolve)),
        createObjectURL: blob => `blob:${blob.name}`,
    })
    const release = name => releases.get(packageURL(`${name}.m4a`))?.({
        ok: true, blob: async () => ({ name }),
    })

    try {
        release('first')
        await new Promise(resolve => setImmediate(resolve))
        assert.equal(first.src, 'blob:first')
        assert.equal(loads, 0)
        release('second')
        await new Promise(resolve => setImmediate(resolve))
        assert.equal(loads, 1)
    } finally {
        release('first')
        release('second')
        release('unrelated')
        await hydration
    }
    assert.equal(loads, 1)
})

for (const change of ['owner-source', 'owner-detach', 'source-move', 'source-replace', 'pagehide']) {
    test(`held sibling settlement does not reload stale media after ${change}`, async () => {
        const owner = makeElement('')
        let loads = 0, hide
        owner.load = () => { loads += 1 }
        const first = makeElement(sessionURL('first.m4a'), owner)
        const second = makeElement(sessionURL('second.m4a'), owner)
        let release
        const hydration = hydratePackageMedia({
            document: { querySelectorAll: () => [first, second] },
            fetch: async url => url === sessionURL('first.m4a')
                ? { ok: true, blob: async () => ({}) }
                : new Promise(resolve => { release = resolve }),
            createObjectURL: () => 'blob:hydrated',
            revokeObjectURL: () => {},
            addPageHideListener: listener => { hide = listener },
        })

        try {
            await new Promise(resolve => setImmediate(resolve))
            assert.equal(first.src, 'blob:hydrated')
            assert.equal(loads, 0)
            if (change === 'owner-source') owner.src = 'https://example.com/new.m4a'
            if (change === 'owner-detach') owner.isConnected = false
            if (change === 'source-move') {
                const replacementOwner = makeElement('')
                first.closest = second.closest = () => replacementOwner
            }
            if (change === 'source-replace') {
                first.src = 'https://example.com/first.m4a'
                second.src = 'https://example.com/second.m4a'
            }
            if (change === 'pagehide') hide()
        } finally {
            release?.({ ok: true, blob: async () => ({}) })
            await hydration
        }

        assert.equal(loads, 0)
        const expectedSource = change === 'source-replace'
            ? 'https://example.com/second.m4a' : sessionURL('second.m4a')
        assert.equal(second.src, expectedSource)
    })
}

test('a connected media subtree adopted by another document rejects its old response', async () => {
    const audio = makeElement(sessionURL('voice.m4a'));
    const originalDocument = { querySelectorAll: () => [audio] };
    audio.ownerDocument = originalDocument;
    audio.isConnected = true;
    let loads = 0;
    audio.load = () => { loads += 1; };
    const result = hydratePackageMedia({
        document: originalDocument,
        fetch: async () => ({ ok: true, blob: async () => ({}) }),
        createObjectURL: () => 'blob:outgoing',
    });
    audio.ownerDocument = {};
    assert.deepEqual(await result, [false]);
    assert.equal(audio.src, sessionURL('voice.m4a'));
    assert.equal(loads, 0);
});

test('independent media failures retain both causes in source order', async () => {
    const media = ['one.m4a', 'two.m4a'].map(name => makeElement(packageURL(name)));
    const errors = media.map(item => new Error(item.src));
    await assert.rejects(hydratePackageMedia({
        document: { querySelectorAll: () => media },
        fetch: async url => { throw errors[media.findIndex(item => item.src === url)]; },
    }), error => {
        assert.ok(error instanceof AggregateError);
        assert.deepEqual(error.errors, errors);
        return true;
    });
});

test('closing the chapter aborts shared body work without publishing late readiness or failure', async () => {
    const first = makeElement(sessionURL('voice.m4a#t=1'));
    const second = makeElement(sessionURL('voice.m4a#t=2'));
    const root = { dataset: {} };
    const chapter = new EventTarget();
    const document = { documentElement: root, defaultView: chapter, querySelectorAll: () => [first, second] };
    let started, rejectBody, requestSignal, requests = 0;
    const reading = new Promise(resolve => { started = resolve; });
    const hydration = installPackageMediaHydration({
        document,
        fetch: async (_url, { signal } = {}) => {
            requests += 1;
            requestSignal = signal;
            return { ok: true, blob: () => new Promise((_, reject) => {
                rejectBody = reject;
                started();
            }) };
        },
    });
    await reading;
    assert.equal(root.dataset.mnbPackageMediaState, 'loading');
    chapter.dispatchEvent(new Event('pagehide'));
    root.dataset.mnbPackageMediaState = 'retired';
    rejectBody(new Error('chapter body cancelled'));
    assert.deepEqual(await hydration, [false, false]);
    assert.equal(requests, 1);
    assert.equal(requestSignal.aborted, true);
    assert.equal(root.dataset.mnbPackageMediaState, 'retired');
    assert.equal(first.src, sessionURL('voice.m4a#t=1'));
    assert.equal(second.src, sessionURL('voice.m4a#t=2'));
});

for (const fails of [false, true]) {
    test(`live chapter reports media ${fails ? 'failure' : 'readiness'}`, async () => {
        const audio = makeElement(packageURL('voice.m4a'));
        const root = { dataset: {} };
        const hydration = installPackageMediaHydration({
            document: { documentElement: root, querySelectorAll: () => [audio] },
            fetch: async () => ({ ok: !fails, status: 404, blob: async () => ({}) }),
            createObjectURL: () => 'blob:playing',
        });
        assert.equal(root.dataset.mnbPackageMediaState, 'loading');
        if (fails) await assert.rejects(hydration, /Failed to load ebook media: 404/);
        else assert.deepEqual(await hydration, [true]);
        assert.equal(root.dataset.mnbPackageMediaState, fails ? 'error' : 'ready');
    });

    test(`media ${fails ? 'failure' : 'completion'} cannot update a replacement chapter root`, async () => {
        const audio = makeElement(packageURL('voice.m4a'));
        const doc = { documentElement: { dataset: {} }, querySelectorAll: () => [audio] };
        let release;
        const hydration = installPackageMediaHydration({
            document: doc,
            fetch: () => new Promise(resolve => { release = resolve; }),
            createObjectURL: () => 'blob:outgoing',
        });
        doc.documentElement = { dataset: { mnbPackageMediaState: 'successor' } };
        audio.isConnected = false;
        release({ ok: !fails, status: 404, blob: async () => ({}) });
        if (fails) await assert.rejects(hydration, /Failed to load ebook media: 404/);
        else assert.deepEqual(await hydration, [false]);
        assert.equal(doc.documentElement.dataset.mnbPackageMediaState, 'successor');
    });
}
