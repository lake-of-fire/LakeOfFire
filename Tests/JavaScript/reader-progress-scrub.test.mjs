import assert from 'node:assert/strict';
import test from 'node:test';
import { createReaderProgressScrubController } from '../../Sources/LakeOfFireReader/Resources/Resources/foliate-js/reader-progress-scrub.js';

globalThis.document = { getElementById: () => null };
globalThis.requestAnimationFrame = callback => { callback(); return 0 };
globalThis.cancelAnimationFrame = () => {};
const { NavigationHUD } = await import('../../Sources/LakeOfFireReader/Resources/Resources/foliate-js/ebook-viewer-nav.js');

const fixture = () => {
    const hud = new NavigationHUD();
    hud.currentLocationDescriptor = { fraction: 0.1 };
    const scheduled = [];
    let cancellations = 0;
    const scheduleGoToFraction = (...args) => scheduled.push(args);
    scheduleGoToFraction.cancel = () => { cancellations += 1 };
    const reader = { navHUD: hud, view: {}, scheduleGoToFraction };
    let currentReader = reader;
    const navigations = [];
    const controller = createReaderProgressScrubController({
        getReader: () => currentReader,
        navigate: (view, fraction, relocationID, isCurrent, signal) => new Promise((resolve, reject) => {
            navigations.push({ view, fraction, relocationID, isCurrent, signal, resolve, reject });
        }),
    });
    return { controller, hud, reader, scheduled, navigations,
        cancellations: () => cancellations,
        replaceReader: value => { currentReader = value },
    };
};

test('retirement cancels an admitted preview and clears its authentic HUD scrub session', () => {
    const f = fixture();
    assert.equal(f.controller.schedule('sheet', 'first', 0.4), true);
    assert.deepEqual(f.scheduled, [[0.4, 'first']]);
    assert.equal(f.hud.scrubSession.active, true);
    assert.equal(f.controller.retire(['first']), true);
    assert.equal(f.cancellations(), 1);
    assert.equal(f.hud.scrubSession, null);
    assert.equal(f.controller.ownsPreview('first'), false);
    assert.equal(f.controller.schedule('sheet', 'first', 0.5), false);
    assert.equal(f.scheduled.length, 1);
});

test('a retired suspended release cannot finalize a newer scrub', async () => {
    const f = fixture();
    f.controller.schedule('sheet', 'first', 0.4);
    const release = f.controller.end('sheet', 'first', 0.4);
    f.controller.retire(['first']);
    f.controller.schedule('sheet', 'second', 0.7);
    const successor = f.hud.scrubSession;
    f.navigations[0].resolve(true);
    assert.equal(await release, false);
    assert.equal(f.hud.scrubSession, successor);
    assert.equal(f.controller.ownsPreview('second'), true);
});

test('a release with delayed HUD metrics records only the original scrub position', async () => {
    const f = fixture();
    const metrics = Promise.withResolvers();
    f.hud._updateRendererSnapshotFromDetail = () => null;
    f.hud._refreshRendererSnapshot = () => metrics.promise;
    f.hud._updateSectionProgress = async () => {};

    assert.equal(f.controller.schedule('sheet', 'drag', 0.4), true);
    f.hud.currentLocationDescriptor = { fraction: 0.4 };
    const release = f.controller.end('sheet', 'drag', 0.8);
    const { relocationID, resolve } = f.navigations[0];
    const relocation = f.hud.handleRelocate({ reason: 'navigation', relocationID, fraction: 0.8 });
    resolve(true);
    assert.equal(await release, true);
    assert.equal(f.hud.scrubSession, null);
    assert.deepEqual(f.hud.relocateStacks.back.map(entry => entry.fraction), [0.1]);

    metrics.resolve(null);
    await relocation;
    assert.equal(f.hud.currentLocationDescriptor.fraction, 0.8);
    assert.deepEqual(f.hud.relocateStacks.back.map(entry => entry.fraction), [0.1]);
});

test('late retirement only cancels the exact captured owners', () => {
    const f = fixture();
    f.controller.schedule('sheet', 'first', 0.4);
    f.controller.schedule('sheet', 'second', 0.7);
    const successor = f.hud.scrubSession;
    const cancellationCount = f.cancellations();
    assert.equal(f.controller.retire(['first']), false);
    assert.equal(f.cancellations(), cancellationCount);
    assert.equal(f.hud.scrubSession, successor);
    assert.equal(f.controller.ownsPreview('second'), true);
});

test('retirement before a queued preview prevents that owner from being revived', () => {
    const f = fixture();
    f.controller.retire(['queued']);
    assert.equal(f.controller.begin('sheet', 'queued'), false);
    assert.equal(f.controller.schedule('sheet', 'queued', 0.8), false);
    assert.equal(f.hud.scrubSession, null);
    assert.equal(f.scheduled.length, 0);
});

test('changed late release keeps the owner but supersedes the earlier completion', async () => {
    const f = fixture();
    f.controller.schedule('sheet', 'first', 0.4);
    const earlier = f.controller.end('sheet', 'first', 0.4);
    assert.equal(f.controller.schedule('sheet', 'first', 0.3), false);
    const latest = f.controller.end('sheet', 'first', 0.3);
    const active = f.hud.scrubSession;
    f.navigations[0].resolve(true);
    assert.equal(await earlier, false);
    assert.equal(f.hud.scrubSession, active);
    f.navigations[1].resolve(true);
    assert.equal(await latest, true);
    assert.equal(f.hud.scrubSession, null);
});

test('release with no dispatched preview still establishes and ends its HUD session', async () => {
    const f = fixture();
    const release = f.controller.end('sheet', 'release-only', 0.4);
    assert.equal(f.hud.scrubSession.active, true);
    f.navigations[0].resolve(true);
    assert.equal(await release, true);
    assert.equal(f.hud.scrubSession, null);
});

test('document replacement fences a suspended release and retirement', async () => {
    const f = fixture();
    const release = f.controller.end('old-sheet', 'old', 0.4);
    const newerHUD = new NavigationHUD();
    newerHUD.currentLocationDescriptor = { fraction: 0.5 };
    f.replaceReader({ navHUD: newerHUD, view: {}, scheduleGoToFraction() {} });
    f.controller.begin('new-sheet', 'new');
    const successor = newerHUD.scrubSession;
    assert.equal(f.controller.retire(['old']), false);
    f.navigations[0].resolve(true);
    assert.equal(await release, false);
    assert.equal(newerHUD.scrubSession, successor);
});

test('document replacement rejects a queued preview held by the retired reader', () => {
    const f = fixture();
    f.controller.schedule('old-sheet', 'old', 0.4);
    assert.equal(f.controller.ownsPreview('old', f.reader), true);
    const newerHUD = new NavigationHUD();
    const newerReader = { navHUD: newerHUD, view: {}, scheduleGoToFraction() {} };
    f.replaceReader(newerReader);
    f.controller.begin('new-sheet', 'new');
    assert.equal(f.controller.ownsPreview('old', f.reader), false);
    assert.equal(f.controller.ownsPreview('new', newerReader), true);
});

test('failure from a retired release leaves a newer HUD session intact', async () => {
    const f = fixture();
    const release = f.controller.end('sheet', 'old', 0.4);
    f.controller.schedule('sheet', 'new', 0.8);
    const successor = f.hud.scrubSession;
    f.navigations[0].reject(new Error('retired renderer failed'));
    await assert.rejects(release, /retired renderer failed/);
    assert.equal(f.hud.scrubSession, successor);
});

test('a newly admitted owner supersedes automatic navigation once', () => {
    const f = fixture();
    let observed = 0;
    f.reader.observeNativeNavigationIntent = () => { observed += 1; };
    assert.equal(f.controller.begin('sheet', 'first'), true);
    assert.equal(f.controller.schedule('sheet', 'first', 0.4), true);
    assert.equal(f.controller.schedule('sheet', 'first', 0.5), true);
    assert.equal(observed, 1);
    f.controller.retire(['first']);
    assert.equal(f.controller.begin('sheet', 'first'), false);
    assert.equal(f.controller.schedule('sheet', 'second', 0.6), true);
    assert.equal(observed, 2);
});

test('automatic navigation notification cannot let a reentrant reader replacement open the old HUD', () => {
    const f = fixture();
    const successorHUD = new NavigationHUD();
    f.reader.observeNativeNavigationIntent = () => {
        f.replaceReader({ navHUD: successorHUD, view: {} });
        f.controller.begin('replacement-sheet', 'successor');
    };
    assert.equal(f.controller.schedule('original-sheet', 'original', 0.4), false);
    assert.deepEqual(f.scheduled, []);
    assert.equal(f.hud.scrubSession ?? null, null);
    assert.equal(successorHUD.scrubSession.active, true);
    assert.equal(f.controller.ownsPreview('successor'), true);
});

test('a queued release exposes only its captured view and loses navigation admission on retirement', async () => {
    const f = fixture();
    f.controller.schedule('sheet', 'first', 0.4);
    assert.equal(f.controller.ownsPreview('first', f.reader), true);
    const release = f.controller.end('sheet', 'first', 0.4);
    assert.equal(f.controller.ownsPreview('first', f.reader), false);
    const navigation = f.navigations[0];
    assert.equal(navigation.view, f.reader.view);
    assert.equal(navigation.isCurrent(), true);
    f.controller.retire(['first']);
    assert.equal(navigation.isCurrent(), false);
    navigation.resolve(false);
    assert.equal(await release, false);
});

test('retirement revokes a dispatched release receipt before the successor starts', async () => {
    const f = fixture();
    const release = f.controller.end('sheet', 'first', 0.4);
    const first = f.navigations[0];
    assert.equal(f.hud._explicitRelocateHistoryMutations.has(first.relocationID), true);
    assert.equal(first.signal.aborted, false);
    f.controller.begin('sheet', 'second');
    const successor = f.hud.scrubSession;
    assert.equal(first.signal.aborted, true);
    assert.equal(f.hud._explicitRelocateHistoryMutations.has(first.relocationID), false);
    first.resolve(true);
    assert.equal(await release, false);
    assert.equal(f.hud.scrubSession, successor);
});

test('a same-owner replacement aborts only the previous release receipt', async () => {
    const f = fixture();
    const earlier = f.controller.end('sheet', 'owner', 0.4);
    const latest = f.controller.end('sheet', 'owner', 0.7);
    const [first, second] = f.navigations;
    assert.equal(first.signal.aborted, true);
    assert.equal(second.signal.aborted, false);
    assert.equal(f.hud._explicitRelocateHistoryMutations.has(first.relocationID), false);
    assert.equal(f.hud._explicitRelocateHistoryMutations.has(second.relocationID), true);
    first.resolve(false);
    assert.equal(await earlier, false);
    assert.equal(f.hud._explicitRelocateHistoryMutations.has(second.relocationID), true);
    second.resolve(true);
    assert.equal(await latest, true);
});
