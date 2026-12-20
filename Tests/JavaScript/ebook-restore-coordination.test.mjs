import assert from 'node:assert/strict'
import test from 'node:test'
import { SectionProgress } from '../../Sources/LakeOfFireReader/Resources/Resources/foliate-js/progress.js'
import { ebookProgressFractionForRelocate } from '../../Sources/LakeOfFireReader/Resources/Resources/foliate-js/ebook-reading-progress.js'

import {
    LatestRestoreTransactionCoordinator,
    announceEbookViewerInitialized,
    finishRestoreAfterPaint,
    normalizeInitialRestoreRequest,
    restoreLocatorKind,
    PendingInitialRestoreMailbox,
    isRestoreTransactionSupersededError,
    makeSyntheticRestoreLocator,
    parseSyntheticRestoreLocator,
    restoreSyntheticPosition,
    resolveRestoreLocator,
    fractionRestoreLocationSatisfied,
    runLocatorWithFractionFallback,
    runAcceptedRestoreNavigation,
    runRequiredRestoreNavigation,
    commitAfterMatchingRestoreTransactionsSettle,
} from '../../Sources/LakeOfFireReader/Resources/Resources/foliate-js/ebook-restore-coordination.js'

test('synthetic restore locators round trip normalized section state', () => {
    const locator = makeSyntheticRestoreLocator({ sectionIndex: 7, localSectionIndex: 2, rendererTotal: 5 })
    assert.equal(locator, 'mnb-loc-v1:7:2:5')
    assert.deepEqual(parseSyntheticRestoreLocator(locator), {
        sectionIndex: 7,
        localSectionIndex: 2,
        rendererTotal: 5,
        fractionInSection: 0.5,
    })
    assert.equal(normalizeInitialRestoreRequest({ requestID: '', cfi: 'epubcfi(/6/14!)' }), null)
    assert.deepEqual(normalizeInitialRestoreRequest({
        requestID: 'request-zero',
        cfi: '',
        fractionalCompletion: 0,
    }), {
        requestID: 'request-zero',
        requestedLocator: 'fraction',
        cfi: '',
        fractionalCompletion: 0,
    })
    assert.equal(normalizeInitialRestoreRequest({ requestID: 'request-2', cfi: '', fractionalCompletion: 2 }), null)
    assert.equal(normalizeInitialRestoreRequest({
        requestID: 'request-invalid-with-cfi',
        cfi: 'epubcfi(/6/14!)',
        fractionalCompletion: -0.1,
    }), null)
    assert.equal(normalizeInitialRestoreRequest({
        requestID: 'request-nan-with-cfi',
        cfi: 'epubcfi(/6/14!)',
        fractionalCompletion: Number.NaN,
    }), null)
})

test('synthetic restores scale to the new chapter size and require an owned receipt', async () => {
    for (const [oldPage, oldCount, newCount, expected] of [[8, 40, 20, 4], [4, 5, 17, 16], [0, 1, 9, 0]]) {
        const locator = parseSyntheticRestoreLocator(`mnb-loc-v1:7:${oldPage}:${oldCount}`)
        const accepted = await restoreSyntheticPosition({
            goTo({ index, anchor }, options) {
                assert.equal(index, 7)
                assert.equal(Math.round(anchor * (newCount - 1)), expected)
                assert.equal(options.requireNavigationReceipt, true)
                return false
            },
        }, locator)
        assert.equal(accepted, false)
    }
})

test('synthetic restore locators reject malformed values and clamp coordinates', () => {
    assert.equal(makeSyntheticRestoreLocator({ sectionIndex: -2, localSectionIndex: 99, rendererTotal: 4 }), 'mnb-loc-v1:0:3:4')
    assert.equal(makeSyntheticRestoreLocator({ sectionIndex: 1, localSectionIndex: 0 }), null)
    assert.equal(parseSyntheticRestoreLocator('epubcfi(/6/14!)'), null)
})

test('required restore navigation preserves a terminal failure', async () => {
    const failure = new Error('saved locator is invalid')
    const result = await runRequiredRestoreNavigation(async () => {
        throw failure
    })

    assert.equal(result.ok, false)
    assert.equal(result.value, null)
    assert.equal(result.error, failure)
})

test('required restore navigation returns its terminal value', async () => {
    const value = { sectionIndex: 4, fraction: 0.5 }

    assert.deepEqual(await runRequiredRestoreNavigation(async () => value), {
        ok: true,
        value,
        error: null,
    })
})


test('accepted restore navigation requires a literal renderer acceptance receipt', async () => {
    assert.deepEqual(await runAcceptedRestoreNavigation(async () => true), {
        ok: true,
        value: true,
        error: null,
    })

    for (const receipt of [false, undefined, null, { ignored: true }, { moved: false }]) {
        const result = await runAcceptedRestoreNavigation(async () => receipt)
        assert.equal(result.ok, false)
        assert.equal(result.value, receipt)
        assert.equal(result.error?.code, 'restore-navigation-not-accepted')
        assert.equal(result.error?.receipt, receipt ?? null)
    }
})


test('latest restore transaction supersedes an older suspended operation promptly', async () => {
    const coordinator = new LatestRestoreTransactionCoordinator()
    const older = coordinator.begin({ label: 'older' })
    let resolveOlder = null
    const olderResult = coordinator.wait(older, () => new Promise(resolve => {
        resolveOlder = resolve
    })).then(
        value => ({ value }),
        error => ({ error })
    )

    const newer = coordinator.begin({ label: 'newer' })
    const settledOlder = await olderResult

    assert.equal(isRestoreTransactionSupersededError(settledOlder.error), true)
    assert.equal(settledOlder.error.reason, 'superseded-by-newer-restore')
    assert.equal(coordinator.isCurrent(older), false)
    assert.equal(coordinator.isCurrent(newer), true)

    resolveOlder?.('late-value')
    assert.equal(coordinator.finish(older), false)
    assert.equal(coordinator.finish(newer), true)
})

test('supersession before the scheduled operation starts prevents its side effect', async () => {
    const coordinator = new LatestRestoreTransactionCoordinator()
    const older = coordinator.begin()
    let started = false
    const result = coordinator.wait(older, () => {
        started = true
        return 'unexpected'
    }).then(
        value => ({ value }),
        error => ({ error })
    )

    const newer = coordinator.begin()
    const settled = await result

    assert.equal(started, false)
    assert.equal(isRestoreTransactionSupersededError(settled.error), true)
    assert.equal(coordinator.isCurrent(newer), true)
    assert.equal(coordinator.finish(newer), true)
})

test('a cancelled restore absorbs a late operation rejection without affecting the newer owner', async () => {
    const coordinator = new LatestRestoreTransactionCoordinator()
    const older = coordinator.begin({ label: 'older' })
    let rejectOlder = null
    const olderResult = coordinator.wait(older, () => new Promise((_, reject) => {
        rejectOlder = reject
    })).then(
        value => ({ value }),
        error => ({ error })
    )

    const newer = coordinator.begin({ label: 'newer' })
    const settledOlder = await olderResult
    assert.equal(isRestoreTransactionSupersededError(settledOlder.error), true)

    rejectOlder?.(new Error('late navigation failure'))
    await new Promise(resolve => setImmediate(resolve))

    assert.equal(coordinator.isCurrent(newer), true)
    assert.equal(coordinator.finish(newer), true)
})

test('cancelling an exact restore owner does not finish a newer owner', async () => {
    const coordinator = new LatestRestoreTransactionCoordinator()
    const older = coordinator.begin()
    const newer = coordinator.begin()

    assert.equal(coordinator.cancel(older, 'late-cancel'), false)
    assert.equal(coordinator.isCurrent(newer), true)
    assert.equal(coordinator.finish(older), false)
    assert.equal(coordinator.finish(newer), true)
})

test('restore transaction wait preserves owned failures', async () => {
    const coordinator = new LatestRestoreTransactionCoordinator()
    const owner = coordinator.begin()
    const failure = new Error('navigation failed')

    await assert.rejects(
        coordinator.wait(owner, async () => {
            throw failure
        }),
        error => error === failure
    )
    assert.equal(coordinator.isCurrent(owner), true)
    assert.equal(coordinator.finish(owner), true)
})

test('matching restore settlement waits for the exact active owner and follows replacement owners', async () => {
    const coordinator = new LatestRestoreTransactionCoordinator()
    const first = coordinator.begin({ reader: 'reader-a', loadToken: 1 })
    let currentLoad = true
    let resolved = false
    const waiting = commitAfterMatchingRestoreTransactionsSettle({
        coordinator,
        matches: owner => owner.context.reader === 'reader-a' && owner.context.loadToken === 1,
        isCurrent: () => currentLoad,
        commit: () => true,
    }).then(value => {
        resolved = true
        return value
    })

    await Promise.resolve()
    assert.equal(resolved, false)

    const second = coordinator.begin({ reader: 'reader-a', loadToken: 1 })
    await first.settled
    await Promise.resolve()
    assert.equal(resolved, false)

    assert.equal(coordinator.finish(second), true)
    assert.equal(await waiting, true)
})

test('matching restore settlement exits when its enclosing load is superseded', async () => {
    const coordinator = new LatestRestoreTransactionCoordinator()
    const owner = coordinator.begin({ reader: 'reader-a', loadToken: 1 })
    let currentLoad = true
    const waiting = commitAfterMatchingRestoreTransactionsSettle({
        coordinator,
        matches: candidate => candidate === owner,
        isCurrent: () => currentLoad,
        commit: () => true,
    })

    currentLoad = false
    assert.equal(coordinator.cancel(owner, 'load-superseded'), true)
    assert.equal(await waiting, false)
})


test('matching restore settlement commits without an asynchronous gap after the final owner check', async () => {
    const coordinator = new LatestRestoreTransactionCoordinator()
    const order = []

    queueMicrotask(() => {
        order.push('replacement-started')
        coordinator.begin({ reader: 'reader-a', loadToken: 1 })
    })

    const committed = await commitAfterMatchingRestoreTransactionsSettle({
        coordinator,
        matches: owner => owner.context.reader === 'reader-a' && owner.context.loadToken === 1,
        commit: () => {
            order.push('ready-committed')
            assert.equal(coordinator.current, null)
            return true
        },
    })

    assert.equal(committed, true)
    assert.deepEqual(order, ['ready-committed', 'replacement-started'])
    coordinator.cancelCurrent('test-cleanup')
})

test('pending initial restore mailbox is exact-load, latest-value, and close owned', () => {
    const mailbox = new PendingInitialRestoreMailbox({ loadToken: 7, url: 'book-a.epub' })
    const first = { cfi: 'first' }
    const latest = { cfi: 'latest' }

    assert.equal(mailbox.matches({ loadToken: 7, url: 'book-a.epub' }), true)
    assert.equal(mailbox.matches({ loadToken: 8, url: 'book-a.epub' }), false)
    assert.equal(mailbox.matches({ loadToken: 7, url: 'book-b.epub' }), false)
    assert.equal(mailbox.queue(first), true)
    assert.equal(mailbox.queue(latest), true)
    assert.equal(mailbox.hasPending, true)
    assert.equal(mailbox.take(), latest)
    assert.equal(mailbox.hasPending, false)
    assert.equal(mailbox.queue(first), true)
    assert.equal(mailbox.closeAndTake(), first)
    assert.equal(mailbox.queue(latest), false)
    assert.equal(mailbox.take(), null)
    assert.equal(mailbox.closeAndTake(), null)
    assert.equal(mailbox.close(), false)
})

test('restore routing gives explicit locators priority over fractional completion', () => {
    assert.equal(restoreLocatorKind({ cfi: 'mnb-loc-v1:7:2:5', fractionalCompletion: 0.7 }), 'synthetic')
    assert.equal(restoreLocatorKind({ cfi: 'epubcfi(/6/14!)', fractionalCompletion: 0.7 }), 'cfi')
    assert.equal(restoreLocatorKind({ cfi: '', fractionalCompletion: 0.7 }), 'fraction')
    assert.equal(restoreLocatorKind({ cfi: '', fractionalCompletion: 0 }), 'fraction')
    assert.equal(restoreLocatorKind({ cfi: '', fractionalCompletion: 1 }), 'fraction')
    assert.equal(restoreLocatorKind({ cfi: '', fractionalCompletion: -0.01 }), 'none')
    assert.equal(restoreLocatorKind({ cfi: '', fractionalCompletion: 1.01 }), 'none')
})


test('mailbox close-and-take atomically owns the final queued restore', () => {
    const mailbox = new PendingInitialRestoreMailbox({ loadToken: 3, url: 'book.epub' })
    const finalRestore = { cfi: 'final' }

    assert.equal(mailbox.queue(finalRestore), true)
    assert.equal(mailbox.closeAndTake(), finalRestore)
    assert.equal(mailbox.isClosed, true)
    assert.equal(mailbox.hasPending, false)
    assert.equal(mailbox.queue({ cfi: 'late' }), false)
    assert.equal(mailbox.closeAndTake(), null)
})


test('completion fractions never replace precise saved locators, including chapter ends', () => {
    for (const fraction of [0.05, 0.1, 0.25, 0.5, 1]) {
        const cfi = 'epubcfi(/6/2!/4/2/1:0)'
        const selected = resolveRestoreLocator({ cfi, fractionalCompletion: fraction })
        assert.equal(selected.kind, 'cfi')
        assert.equal(selected.cfi, cfi)
        assert.equal(selected.usesFraction, false)
        assert.equal(selected.fraction, fraction)
    }
    const synthetic = resolveRestoreLocator({ cfi: 'mnb-loc-v1:0:9:10', fractionalCompletion: 0.5 })
    assert.equal(synthetic.kind, 'synthetic')
    assert.equal(synthetic.synthetic.localSectionIndex, 9)
    assert.equal(synthetic.usesFraction, false)
    assert.equal(resolveRestoreLocator({ fractionalCompletion: 0.5 }).kind, 'fraction')
    assert.equal(resolveRestoreLocator({ cfi: 'epubcfi(/6/2)', fractionalCompletion: 0.5 }).usesFraction, true)
})

test('an accepted locator is preserved when layout changes its completion fraction', async () => {
    let fractionCalls = 0
    const selected = resolveRestoreLocator({ cfi: 'epubcfi(/6/2!/4/2/1:0)', fractionalCompletion: 0.5 })
    const accepted = await runLocatorWithFractionFallback({
        navigateLocator: async () => ({ index: 0, anchor: () => 'same sentence' }),
        navigateFraction: async () => { fractionCalls += 1; return true },
        isCurrent: () => true,
    })
    assert.equal(accepted, true)
    assert.equal(selected.usesFraction, false)
    assert.equal(fractionCalls, 0)
})

test('missing or rejected locators use one fraction fallback', async () => {
    for (const failure of [null, false, new Error('invalid CFI')]) {
        let fractionCalls = 0
        let fallbackStarted = false
        assert.equal(await runLocatorWithFractionFallback({
            navigateLocator: async () => { if (failure instanceof Error) throw failure; return failure },
            navigateFraction: async () => { fractionCalls += 1; return true },
            onFallback: () => { fallbackStarted = true },
            isCurrent: () => true,
        }), true)
        assert.equal(fractionCalls, 1)
        assert.equal(fallbackStarted, true)
    }
})

test('renderer and resolved view locator success receipts preserve the saved locator', async () => {
    for (const receipt of [true, { index: 0, anchor: () => 0 }]) {
        let fractionCalls = 0
        assert.equal(await runLocatorWithFractionFallback({
            navigateLocator: async () => receipt,
            navigateFraction: async () => { fractionCalls += 1; return true },
            isCurrent: () => true,
        }), true)
        assert.equal(fractionCalls, 0)
    }
})

test('a busy locator attempt uses at most one fraction fallback and keeps its failure', async () => {
    for (const fallbackReceipt of [true, false, { ignored: true, reason: 'rendererNavigationInFlight' }]) {
        let fractionCalls = 0
        assert.equal(await runLocatorWithFractionFallback({
            navigateLocator: async () => ({ ignored: true, reason: 'rendererNavigationInFlight' }),
            navigateFraction: async () => { fractionCalls += 1; return fallbackReceipt },
            isCurrent: () => true,
        }), fallbackReceipt === true)
        assert.equal(fractionCalls, 1)
    }
})

test('a busy locator attempt without a fraction fallback fails restoration', async () => {
    await assert.rejects(runLocatorWithFractionFallback({
        navigateLocator: async () => ({ ignored: true, reason: 'rendererNavigationInFlight' }),
        navigateFraction: null,
        isCurrent: () => true,
    }), /Saved locator was not accepted/)
})

test('a successful locator completion cannot satisfy a superseded restore', async () => {
    for (const receipt of [true, { index: 0, anchor: () => 0 }]) {
        let current = true
        let fractionCalls = 0
        await assert.rejects(runLocatorWithFractionFallback({
            navigateLocator: async () => { current = false; return receipt },
            navigateFraction: async () => { fractionCalls += 1; return true },
            isCurrent: () => current,
        }), isRestoreTransactionSupersededError)
        assert.equal(fractionCalls, 0)
    }
})

test('renderer ownership loss cannot start a fraction fallback even while the restore is current', async () => {
    for (const receipt of [
        { ignored: true, reason: 'rendererNavigationSuperseded' },
        { ignored: true, superseded: true, reason: 'fixedLayoutNavigationSuperseded' },
        { ignored: true, reason: 'rendererDestroyed' },
    ]) {
        let fractionCalls = 0
        await assert.rejects(runLocatorWithFractionFallback({
            navigateLocator: async () => receipt,
            navigateFraction: async () => { fractionCalls += 1; return true },
            isCurrent: () => true,
        }), isRestoreTransactionSupersededError)
        assert.equal(fractionCalls, 0)
    }
})

test('fallback callbacks cannot launch navigation after retiring their restore', async () => {
    let current = true
    let fractionCalls = 0
    await assert.rejects(runLocatorWithFractionFallback({
        navigateLocator: async () => ({ ignored: true, reason: 'rendererNavigationInFlight' }),
        navigateFraction: async () => { fractionCalls += 1; return true },
        onFallback: () => { current = false },
        isCurrent: () => current,
    }), isRestoreTransactionSupersededError)
    assert.equal(fractionCalls, 0)
})

test('a successful fraction fallback cannot satisfy a superseded restore', async () => {
    let current = true
    await assert.rejects(runLocatorWithFractionFallback({
        navigateLocator: async () => false,
        navigateFraction: async () => { current = false; return true },
        isCurrent: () => current,
    }), isRestoreTransactionSupersededError)
})

test('superseded locator completion cannot start a fallback navigation', async () => {
    let fractionCalls = 0
    await assert.rejects(runLocatorWithFractionFallback({
        navigateLocator: async () => null,
        navigateFraction: async () => { fractionCalls += 1; return true },
        isCurrent: () => false,
    }), isRestoreTransactionSupersededError)
    assert.equal(fractionCalls, 0)
})


test('save and reopen retains the locator when progress records the visible page end', async () => {
    const progress = new SectionProgress([{ size: 100, linear: 'yes' }, { size: 100, linear: 'yes' }], 10, 10)
    for (const page of [1, 2, 5, 10]) {
        const location = progress.getProgress(0, (page - 1) / 10, 1 / 10)
        const saved = { cfi: `epubcfi(/6/2!/4/2/1:${page})`, fractionalCompletion: ebookProgressFractionForRelocate({ relocateFraction: location.fraction }) }
        assert.ok(Math.abs(saved.fractionalCompletion - page / 20) < 1e-12)
        const selected = resolveRestoreLocator(saved)
        let restoredCFI = null
        let fractionNavigations = 0
        await runLocatorWithFractionFallback({
            navigateLocator: async () => { restoredCFI = selected.cfi; return { index: 0 } },
            navigateFraction: async () => { fractionNavigations += 1; return true },
            isCurrent: () => true,
        })
        assert.equal(restoredCFI, saved.cfi)
        assert.equal(selected.usesFraction, false)
        assert.equal(fractionNavigations, 0)
    }
})

test('fraction restores match the renderer page rather than its completion fraction', () => {
    const progress = new SectionProgress([{ size: 100, linear: 'yes' }, { size: 100, linear: 'yes' }], 10, 10)
    for (const requestedFraction of [0, 0.01, 0.085, 0.25, 0.49, 0.5, 0.585, 0.75, 1]) {
        const [index, anchor] = progress.getSection(requestedFraction)
        const textPages = 4
        const fractionInSection = Math.round(anchor * (textPages - 1)) / textPages
        const location = {
            ...progress.getProgress(index, fractionInSection, 1 / textPages),
            fractionInSection,
            pageFraction: 1 / textPages,
        }
        const state = { requestedFraction, target: { index, anchor }, location, paginated: true }
        assert.equal(fractionRestoreLocationSatisfied(state), true)
        assert.equal(fractionRestoreLocationSatisfied({
            ...state, location: { ...location, section: { current: 1 - index } },
        }), false)
        assert.equal(fractionRestoreLocationSatisfied({
            ...state, location: { ...location, fractionInSection: (fractionInSection + 0.25) % 1 },
        }), false)
    }
    const firstPage = progress.getProgress(0, 0, 1 / 4)
    assert.equal(firstPage.fraction, 0.125)
    assert.ok(Math.abs(firstPage.fraction) > 0.003)
})

test('fraction restore matching rejects absent geometry and retains scrolled tolerance', () => {
    const state = { requestedFraction: 0, target: { index: 0, anchor: 0 },
        location: { sectionIndex: 0, fraction: 0.5 }, paginated: true }
    assert.equal(fractionRestoreLocationSatisfied(state), false)
    assert.equal(fractionRestoreLocationSatisfied({ ...state,
        location: { ...state.location, fractionInSection: 0, pageFraction: 1 } }), true)
    assert.equal(fractionRestoreLocationSatisfied({ ...state,
        paginated: false, location: { sectionIndex: 0, fraction: 0.002 } }), true)
    assert.equal(fractionRestoreLocationSatisfied({ ...state,
        paginated: false, location: { sectionIndex: 0, fraction: 0.01 } }), false)
})

function invitationFixture() {
    const { host: window } = initializationHost()
    delete window.manabiEbookHostID
    const messages = []
    const installHandler = () => {
        window.webkit = { messageHandlers: {
            ebookViewerInitialized: { postMessage: message => messages.push(message) },
        } }
    }
    const signal = hostID => {
        window.manabiEbookHostID = hostID
        window.manabiEbookViewerHostReady?.()
    }
    return { window, messages, installHandler, signal }
}

test('module waits for a late host and posts once even before ACK', () => {
    const { window, messages, installHandler, signal } = invitationFixture()
    announceEbookViewerInitialized(window)
    assert.deepEqual(messages, [])
    installHandler()
    signal('A')
    signal('A')
    assert.deepEqual(messages, [{ hostID: 'A' }])
    assert.equal(window.manabiMarkEbookViewerInitializedAck('A'), true)
    signal('A')
    assert.equal(messages.length, 1)
})

test('a host replaced during preparation yields to the new owner until load starts', () => {
    const { window, messages, installHandler, signal } = invitationFixture()
    installHandler()
    announceEbookViewerInitialized(window)
    signal('A')
    assert.equal(window.manabiMarkEbookViewerInitializedAck('A'), true)
    signal('B')
    assert.equal(window.manabiMarkEbookViewerInitializedAck('A'), false)
    assert.equal(window.manabiMarkEbookViewerInitializedAck('B'), true)
    window.manabiLoadEBookStarted = true
    signal('C')
    window.manabiLoadEBookReady = true
    signal('D')
    assert.deepEqual(messages, [{ hostID: 'A' }, { hostID: 'B' }])
})

test('early host invitation survives module loading and absent handler', () => {
    const { window, messages, installHandler, signal } = invitationFixture()
    signal('A')
    installHandler()
    announceEbookViewerInitialized(window)
    assert.deepEqual(messages, [{ hostID: 'A' }])
    assert.equal(window.manabiMarkEbookViewerInitializedAck(), true)
})

test('an unavailable bridge does not consume the host invitation', () => {
    const { window, messages, installHandler, signal } = invitationFixture()
    announceEbookViewerInitialized(window)
    signal('A')
    assert.equal(window.manabiMarkEbookViewerInitializedAck('A'), false)
    installHandler()
    signal('A')
    assert.deepEqual(messages, [{ hostID: 'A' }])
})

test('an obsolete ACK cannot claim a replacement invitation', () => {
    const { window, messages, installHandler, signal } = invitationFixture()
    installHandler()
    announceEbookViewerInitialized(window)
    signal('A')
    signal('B')
    assert.equal(window.manabiMarkEbookViewerInitializedAck('A'), false)
    assert.equal(window.manabiMarkEbookViewerInitializedAck('B'), true)
    assert.deepEqual(messages, [{ hostID: 'A' }, { hostID: 'B' }])
})

test('pagehide retires both an unsent and an unacknowledged invitation', () => {
    for (const alreadyPosted of [false, true]) {
        const { window, messages, installHandler, signal } = invitationFixture()
        installHandler()
        announceEbookViewerInitialized(window)
        if (alreadyPosted) signal('A')
        window.dispatchEvent(new Event('pagehide'))
        signal('B')
        assert.equal(window.manabiMarkEbookViewerInitializedAck('A'), false)
        assert.equal(messages.length, Number(alreadyPosted))
    }
})

function initializationHost() {
    const host = new EventTarget()
    host.manabiEbookHostID = 'A'
    const timers = new Map()
    let nextID = 0
    host.setTimeout = (action, delay) => {
        timers.set(++nextID, { action, delay })
        return nextID
    }
    host.clearTimeout = id => timers.delete(id)
    const fire = () => {
        const [id, { action, delay }] = timers.entries().next().value
        timers.delete(id)
        action()
        return delay
    }
    return { host, timers, fire }
}

test('viewer retries a lost receipt until native acknowledges the attached document', () => {
    const { host, timers, fire } = initializationHost()
    announceEbookViewerInitialized(host)
    const messages = []
    host.webkit = { messageHandlers: { ebookViewerInitialized: { postMessage(message) {
        messages.push(message)
        host.manabiMarkEbookViewerInitializedAck()
    } } } }
    assert.equal(fire(), 250)
    assert.deepEqual(messages, [{ hostID: 'A' }])
    assert.equal(timers.size, 0)
})

test('viewer bounds retries when the bridge throws, and retires queued deliveries on pagehide or ack', () => {
    for (const outcome of ['exhausted', 'pagehide', 'ack']) {
        const { host, timers, fire } = initializationHost()
        const messages = []
        host.webkit = { messageHandlers: { ebookViewerInitialized: { postMessage(message) {
            messages.push(message)
            if (outcome !== 'ack') throw new Error('detached')
        } } } }
        announceEbookViewerInitialized(host)
        assert.deepEqual(messages, [{ hostID: 'A' }])
        if (outcome === 'exhausted') {
            assert.deepEqual([fire(), fire(), fire(), fire()], [250, 600, 1200, 2500])
            assert.equal(messages.length, 5)
        } else {
            const queued = timers.values().next().value.action
            if (outcome === 'pagehide') host.dispatchEvent(new Event('pagehide'))
            else host.manabiMarkEbookViewerInitializedAck()
            queued()
            assert.equal(messages.length, 1)
        }
        assert.equal(timers.size, 0)
    }
})

test('terminal restore clears after paint, gives up on stuck navigation, and never clears a replacement', () => {
    for (const result of ['paint', 'timeout', 'replaced']) {
        const frames = [], clears = []
        let current = true, navigating = true
        finishRestoreAfterPaint({
            isCurrent: () => current,
            navigationInFlight: () => navigating,
            requestFrame: frame => frames.push(frame),
            clear: options => clears.push(options),
        })
        frames.shift()()
        assert.deepEqual(clears, [])
        current = result !== 'replaced'
        navigating = result === 'timeout'
        for (let index = 0; index < 10 && frames.length; index++) frames.shift()()
        assert.equal(frames.length, 0)
        assert.deepEqual(clears, !current ? [] : [navigating ? { terminal: true } : { paintCommitted: true }])
    }
})
