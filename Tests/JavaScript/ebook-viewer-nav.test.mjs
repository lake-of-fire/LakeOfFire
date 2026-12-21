import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import test from 'node:test'
import vm from 'node:vm'

globalThis.document = { getElementById: () => null }
globalThis.requestAnimationFrame = callback => { callback(); return 0 }
globalThis.cancelAnimationFrame = () => {}

const { NavigationHUD, historyPageAnchor, historyRendererTarget } = await import(
    '../../Sources/LakeOfFireReader/Resources/Resources/foliate-js/ebook-viewer-nav.js'
)

const historyHUD = onJumpRequest => {
    const hud = new NavigationHUD({ onJumpRequest })
    // Leave location and history transitions real; this fixture has no chrome.
    hud._applyPageTurnNavigationVisibility = () => {}
    hud._updatePrimaryLine = () => {}
    hud._toggleCompletionStack = () => {}
    hud._updateSectionProgress = async () => {}
    hud._updateRelocateButtons = () => {}
    hud._updateRendererSnapshotFromDetail = () => null
    hud._refreshRendererSnapshot = async () => null
    return hud
}

test('a committed endcap return applies the same backward navigation policy', t => {
    const hud = historyHUD()
    hud.hideNavigationDueToScroll = true
    const messages = []
    const onVisibilityChange = (hidden, { source }) => messages.push({ hidden, source })
    hud.onHideNavigationDueToScrollChange = onVisibilityChange
    const flag = '__manabiPreserveHiddenNavigationThroughNextDisplay'
    const previousWindow = globalThis.window
    const previousFlag = globalThis[flag]
    t.after(() => {
        if (previousWindow === undefined) delete globalThis.window
        else globalThis.window = previousWindow
        if (previousFlag === undefined) delete globalThis[flag]
        else globalThis[flag] = previousFlag
    })
    globalThis[flag] = true
    globalThis.window = { webkit: { messageHandlers: {
        ebookNavigationVisibility: { postMessage: ({ hideNavigationDueToScroll: hidden, source }) => {
            messages.push({ hidden, source })
        } },
    } } }

    const source = 'book-endcap.backward'
    hud.applyPageTurnNavigationVisibility('backward', { source })
    assert.equal(hud.hideNavigationDueToScroll, true)
    assert.deepEqual(messages, [{ hidden: true, source }, { hidden: true, source }])

    globalThis.__manabiPreserveHiddenNavigationThroughNextDisplay = false
    messages.length = 0
    hud.applyPageTurnNavigationVisibility('backward', { source })
    assert.equal(hud.hideNavigationDueToScroll, false)
    assert.deepEqual(messages, [{ hidden: false, source }, { hidden: false, source }])
})

test('a relocation awaiting its snapshot cannot confirm a later failed history jump', async () => {
    let releaseSnapshot
    let snapshotStarted
    const started = new Promise(resolve => { snapshotStarted = resolve })
    const snapshot = new Promise(resolve => { releaseSnapshot = resolve })
    let finishJump
    const jumpResult = new Promise(resolve => { finishJump = resolve })
    const hud = historyHUD(() => jumpResult)
    const origin = { sectionIndex: 0, fraction: 0.1, cfi: 'origin' }
    hud.relocateStacks.back.push(origin)
    hud.currentLocationDescriptor = { sectionIndex: 2, fraction: 0.8, cfi: 'current' }
    hud._updateRendererSnapshotFromDetail = () => null
    hud._refreshRendererSnapshot = async () => {
        snapshotStarted()
        await snapshot
    }

    const olderRelocation = hud.handleRelocate({
        sectionIndex: 2, fraction: 0.81, cfi: 'current-adjusted', reason: 'anchor',
    })
    await started
    const jump = hud._handleRelocateJump('back')
    const pending = hud.pendingRelocateJump
    try {
        releaseSnapshot()
        await olderRelocation
        assert.equal(hud.pendingRelocateJump, pending)
        assert.deepEqual(hud.relocateStacks.back, [origin])
        assert.deepEqual(hud.relocateStacks.forward, [])
    } finally {
        finishJump(false)
        await jump
    }
    assert.equal(hud.pendingRelocateJump, null)
    assert.deepEqual(hud.relocateStacks.back, [origin])
    assert.deepEqual(hud.relocateStacks.forward, [])
})

test('a reflow can supersede page metrics without losing a confirmed history jump', async () => {
    const hud = historyHUD(async () => true)
    const target = { sectionIndex: 0, fraction: 0.1 }
    hud.relocateStacks.back.push(target)
    hud.currentLocationDescriptor = { sectionIndex: 2, fraction: 0.8 }
    await hud._handleRelocateJump('back')
    let finishSnapshot
    hud._refreshRendererSnapshot = () => new Promise(resolve => { finishSnapshot = resolve })
    const receipt = hud.handleRelocate({ ...target, reason: 'navigation',
        relocationID: hud.pendingRelocateJump.relocationID })
    hud._refreshRendererSnapshot = async () => null
    await hud.handleRelocate({ ...target, fraction: 0.12, reason: 'anchor' })
    finishSnapshot()
    await receipt

    assert.equal(hud.currentLocationDescriptor.fraction, 0.12)
    assert.equal(hud.pendingRelocateJump, null)
    assert.equal(hud._relocateButtonEnabled('forward'), true)
    assert.deepEqual(hud.relocateStacks.forward.map(entry => entry.sectionIndex), [2])
    assert.deepEqual(hud.relocateStacks.back, [])
})

test('a link after a confirmed Back branches from the destination even while its metrics are pending', async () => {
    const hud = historyHUD(async () => true)
    const target = { sectionIndex: 1, fraction: 0.4, cfi: 'middle' }
    hud.relocateStacks.back.push(target)
    hud.currentLocationDescriptor = { sectionIndex: 2, fraction: 0.8 }
    await hud._handleRelocateJump('back')
    let finishSnapshot
    hud._refreshRendererSnapshot = () => new Promise(resolve => { finishSnapshot = resolve })
    const receipt = hud.handleRelocate({ ...target, reason: 'navigation',
        relocationID: hud.pendingRelocateJump.relocationID })
    const link = hud.requestExplicitRelocateHistoryMutation('goToHref')
    hud._refreshRendererSnapshot = async () => null
    await hud.handleRelocate({ sectionIndex: 0, fraction: 0.1, reason: 'navigation',
        relocationID: link.relocationID })
    finishSnapshot()
    await receipt

    assert.equal(hud.currentLocationDescriptor.sectionIndex, 0)
    assert.deepEqual(hud.relocateStacks.back.map(entry => entry.cfi), ['middle'])
    assert.deepEqual(hud.relocateStacks.forward, [])
    assert.equal(hud.pendingRelocateJump, null)
})

test('scrolled chapters at the same completion fraction remain distinct history entries', async () => {
    const hud = historyHUD(async () => true)
    hud.getRenderer = () => ({ scrolled: true })
    await hud.handleRelocate({ sectionIndex: 0, fraction: 0.5, cfi: 'epubcfi(/6/2!/4/2/1:3)' })
    const jump = hud.requestExplicitRelocateHistoryMutation('goToHref')
    await hud.handleRelocate({ sectionIndex: 1, fraction: 0.5, cfi: 'epubcfi(/6/4!/4/2/1:9)',
        reason: 'navigation', relocationID: jump.relocationID })
    assert.deepEqual(hud.relocateStacks.back.map(entry => entry.sectionIndex), [0])
})

test('a stale page snapshot cannot collapse distinct scroll offsets in the same chapter', async () => {
    const hud = historyHUD(async () => true)
    hud.getRenderer = () => ({ scrolled: true })
    hud.rendererPageSnapshot = { scrolled: false, sectionIndex: 0, current: 2, total: 3 }
    const chapter = { sectionIndex: 0, fraction: 0.5, cfi: 'epubcfi(/6/2)' }
    await hud.handleRelocate({ ...chapter, fractionInSection: 0.2 })
    const jump = hud.requestExplicitRelocateHistoryMutation('goToHref')
    await hud.handleRelocate({ ...chapter, fractionInSection: 0.7,
        reason: 'navigation', relocationID: jump.relocationID })
    assert.deepEqual(hud.relocateStacks.back.map(entry => historyPageAnchor(entry)), [0.2])
    assert.equal(historyPageAnchor(hud.currentLocationDescriptor), 0.7)
})

test('scrubbing and round trips retain text CFIs without mistaking spine CFIs for text', async () => {
    const hud = historyHUD(async () => true)
    hud.getRenderer = () => ({ scrolled: true })
    const origin = { sectionIndex: 0, fraction: 0.15, cfi: 'epubcfi(/6/2!/4/2/1:3)' }
    const destination = { sectionIndex: 1, fraction: 0.8, cfi: 'epubcfi(/6/4!/4/2/1:9)' }
    await hud.handleRelocate(origin)
    hud.beginProgressScrubSession(hud.getCurrentDescriptor())
    await hud.handleRelocate(destination)
    hud.endProgressScrubSession(hud.getCurrentDescriptor())
    assert.equal(hud.relocateStacks.back[0].cfi, origin.cfi)
    await hud._handleRelocateJump('back')
    await hud.handleRelocate({ ...origin, relocationID: hud.pendingRelocateJump.relocationID })
    assert.equal(hud.relocateStacks.forward[0].cfi, destination.cfi)
    // Non-linear sections are skipped by whole-book fraction navigation.
    await hud.handleRelocate({ sectionIndex: 0, fraction: 0.2, fractionInSection: 0.65, cfi: 'epubcfi(/6/2)' })
    await hud._handleRelocateJump('forward')
    await hud.handleRelocate({ ...destination, relocationID: hud.pendingRelocateJump.relocationID })
    const saved = hud.relocateStacks.back[0]
    assert.equal(saved.cfi, 'epubcfi(/6/2)')
    assert.equal(saved.sectionIndex, 0)
    assert.equal(historyPageAnchor(saved), 0.65)
    assert.equal(historyPageAnchor({ ...saved, cfi: origin.cfi }), null)
})

test('late refusal of an already confirmed jump cannot cancel its successor', async () => {
    let finishFirst
    const firstResult = new Promise(resolve => { finishFirst = resolve })
    const hud = historyHUD(() => firstResult)
    const origin = { sectionIndex: 0, fraction: 0.1 }
    const destination = { sectionIndex: 1, fraction: 0.7 }
    hud.relocateStacks.back.push(origin)
    hud.currentLocationDescriptor = destination
    const first = hud._handleRelocateJump('back')
    await hud.handleRelocate({ ...origin, reason: 'navigation',
        relocationID: hud.pendingRelocateJump.relocationID })
    hud.onJumpRequest = async () => true
    await hud._handleRelocateJump('forward')
    const second = hud.pendingRelocateJump
    assert.ok(second)
    finishFirst(false)
    await first
    assert.equal(hud.pendingRelocateJump, second)
    assert.equal(hud.isProcessingRelocateJump, true)
    await hud.handleRelocate({ ...destination, reason: 'navigation', relocationID: second.relocationID })
    assert.equal(hud.pendingRelocateJump, null)
    assert.equal(hud.relocateStacks.forward.length, 0)
    assert.equal(hud.relocateStacks.back.length, 1)
})

test('history can revisit a page after a temporary collapse to a single page', async () => {
    const hud = historyHUD(async () => true)
    const saved = { sectionIndex: 0, localSectionIndex: 2, rendererTotal: 5 }
    hud.relocateStacks.back.push(saved)
    hud.rendererPageSnapshot = { scrolled: false, current: 1, total: 1 }
    await hud.handleRelocate({ sectionIndex: 0, reason: 'anchor' })
    assert.equal(hud._relocateButtonEnabled('back'), false)
    assert.deepEqual(hud.relocateStacks.back, [saved])
    hud.rendererPageSnapshot = { scrolled: false, current: 1, total: 5 }
    await hud.handleRelocate({ sectionIndex: 0, reason: 'anchor' })
    assert.equal(hud._relocateButtonEnabled('back'), true)
})

test('history resolves a reflowed passage and falls back inside its own chapter', () => {
    const saved = { sectionIndex: 0, localSectionIndex: 2, rendererTotal: 5, cfi: 'epubcfi(/6/2!/4/2/1:5)' }
    const current = { sectionIndex: 0, localSectionIndex: 4, rendererTotal: 9 }
    const range = {}
    const view = { resolveCFI: () => ({ index: 0, anchor: doc => doc.range }) }
    const target = historyRendererTarget(saved, view, false, current)
    assert.equal(target.index, 0)
    assert.equal(target.anchor({ range }), range)
    assert.equal(target.anchor({ range: null }), 0.5)
    assert.equal(historyRendererTarget(saved, view, false, saved).anchor, 0.5)
    view.resolveCFI = () => ({ index: 1, anchor: () => range })
    assert.deepEqual(historyRendererTarget(saved, view, false, current), { index: 0, anchor: 0.5 })
    view.resolveCFI = () => { throw new Error('removed') }
    assert.equal(historyRendererTarget({ ...saved, scrolled: true, fractionInSection: 0.34 }, view, true).anchor, 0.34)
})

test('uneven reflow cannot hide a text destination behind a coincident page ratio', () => {
    const hud = historyHUD()
    const saved = { sectionIndex: 0, localSectionIndex: 2, rendererTotal: 5, cfi: 'epubcfi(/6/2!/4/2/1:5)' }
    hud.currentLocationDescriptor = { sectionIndex: 0, localSectionIndex: 4, rendererTotal: 9,
        cfi: 'epubcfi(/6/2!/4/2/1:99)' }
    hud.relocateStacks.back.push(saved)
    assert.equal(hud._relocateButtonEnabled('back'), true)
    assert.equal(hud._isSameDescriptor(saved, { ...hud.currentLocationDescriptor, localSectionIndex: 2 }), false)
    saved.cfi = 'epubcfi(/6/2)'
    assert.equal(hud._relocateButtonEnabled('back'), false)
})

test('repagination preserves a one-page chapter’s precise CFI destination', () => {
    const hud = historyHUD()
    hud.currentLocationDescriptor = { sectionIndex: 0, localSectionIndex: 0, rendererTotal: 4 }
    const saved = { sectionIndex: 0, localSectionIndex: 0, rendererTotal: 1, cfi: 'epubcfi(/6/2!/4/2/1:5)' }
    hud.relocateStacks.back.push(saved)
    assert.equal(hud._relocateButtonEnabled('back'), true)
    saved.cfi = null
    assert.equal(hud._relocateButtonEnabled('back'), false)
})

test('a confirmed jump preserves collapsed destinations in traversal order after reflow', async () => {
    const hud = historyHUD(async () => true)
    const earlier = { sectionIndex: 0, localSectionIndex: 0, rendererTotal: 1 }
    const first = { sectionIndex: 1, localSectionIndex: 1, rendererTotal: 5 }
    const second = { ...first, localSectionIndex: 3 }
    hud.relocateStacks.back.push(earlier, first, second)
    hud.rendererPageSnapshot = { scrolled: false, current: 1, total: 1 }
    await hud.handleRelocate({ sectionIndex: 1, reason: 'anchor' })

    const jump = async (direction, section, local, total) => {
        assert.equal(await hud._handleRelocateJump(direction), true)
        const pending = hud.pendingRelocateJump
        assert.equal(pending.targetDescriptor.sectionIndex, section)
        assert.equal(pending.targetDescriptor.localSectionIndex, local)
        hud.rendererPageSnapshot = { scrolled: false, current: local + 1, total }
        await hud.handleRelocate({ sectionIndex: section, reason: 'navigation',
            relocationID: pending.relocationID })
    }
    await jump('back', 0, 0, 1)
    // Return to the original layout before revisiting the saved pages.
    await jump('forward', 1, 1, 5)
    await jump('forward', 1, 3, 5)
})

for (const direction of ['back', 'forward']) {
    test(`${direction} skips the displayed page only on a confirmed jump`, async () => {
        const hud = historyHUD(async () => false)
        hud.getRenderer = () => ({ localName: 'foliate-fxl' })
        const displayed = { sectionIndex: 2, localSectionIndex: 0, rendererTotal: 1, fraction: 1 }
        // Two pages of the same spread can share their completion percentage.
        const target = { ...displayed, sectionIndex: 1 }
        const stack = hud.relocateStacks[direction]
        hud.currentLocationDescriptor = displayed
        stack.push(displayed)
        assert.equal(hud._relocateButtonEnabled(direction), false)
        stack.unshift(target)
        assert.equal(hud._relocateButtonEnabled(direction), true)
        assert.equal(await hud._handleRelocateJump(direction), false)
        assert.deepEqual(stack, [target, displayed])

        hud.onJumpRequest = async descriptor => descriptor.sectionIndex === target.sectionIndex
        assert.equal(await hud._handleRelocateJump(direction), true)
        assert.deepEqual(stack, [target, displayed])
        await hud.handleRelocate({ ...target, reason: 'navigation',
            relocationID: hud.pendingRelocateJump.relocationID })
        assert.deepEqual(stack, [])
        const opposite = hud.relocateStacks[direction === 'back' ? 'forward' : 'back']
        assert.deepEqual(opposite.map(d => d.sectionIndex), [displayed.sectionIndex])
    })

    test(`${direction} history commits only the matching relocation receipt`, async () => {
        let finishJump
        let relocationID
        const jumpResult = new Promise(resolve => { finishJump = resolve })
        const hud = historyHUD((_descriptor, options) => {
            relocationID = options.relocationID
            return jumpResult
        })
        const target = { sectionIndex: 0, fraction: 0.1, cfi: 'target' }
        const current = { sectionIndex: 2, fraction: 0.8, cfi: 'current' }
        hud.relocateStacks[direction].push(target)
        hud.currentLocationDescriptor = current
        const jump = hud._handleRelocateJump(direction)
        const pending = hud.pendingRelocateJump
        try {
            for (const receipt of [undefined, 'unrelated-relocation']) {
                await hud.handleRelocate({
                    ...target, reason: 'anchor', relocationID: receipt,
                })
                assert.equal(hud.pendingRelocateJump, pending)
                assert.deepEqual(hud.relocateStacks[direction], [target])
                assert.deepEqual(hud.relocateStacks[direction === 'back' ? 'forward' : 'back'], [])
            }
            await hud.handleRelocate({
                ...target, reason: 'navigation', relocationID,
            })
            assert.equal(hud.pendingRelocateJump, null)
            assert.equal(hud.isProcessingRelocateJump, false)
            assert.deepEqual(hud.relocateStacks[direction], [])
            const opposite = hud.relocateStacks[direction === 'back' ? 'forward' : 'back']
            assert.equal(opposite.length, 1)
            assert.equal(opposite[0].fraction, current.fraction)
            assert.equal(hud.currentLocationDescriptor.fraction, target.fraction)
        } finally {
            finishJump(true)
            await jump
        }
    })
}

test('current progress takes precedence over cached scrubber and previous page values', () => {
    const hud = new NavigationHUD()
    assert.equal(hud.getScrubberFraction({ location: { current: 1, total: 5 } }), 0.25)
    assert.equal(hud.getScrubberFraction({ location: { current: 3, total: 5 } }), 0.75)
    assert.equal(hud.getScrubberFraction(), 0.75)
    assert.equal(hud.getScrubberFraction({}), 0.75)
    assert.equal(hud.getScrubberFraction({ location: { current: NaN, total: 5 } }), 0.75)
    hud.currentLocationDescriptor = { fraction: 0.75 }
    assert.equal(hud.getPrimaryDisplayLabel({ fraction: 0.4 }), '40%')
    assert.equal(hud.getScrubberFraction({ fraction: 0.4 }), 0.4)
    assert.equal(hud.getScrubberFraction({ fraction: 0 }), 0)
    assert.equal(hud.getScrubberFraction(), 0)
})

test('RTL paginator progress uses logical reading-order page numbers', () => {
    const hud = new NavigationHUD({
        getRenderer: () => ({ scrolled: false, bookDir: 'rtl' }),
    })
    hud.setIsRTL(true)
    const normalized = hud._normalizeRendererPageInfo(9, 13, {
        scrolled: false,
        bookDir: 'rtl',
    })
    hud.rendererPageSnapshot = normalized

    assert.equal(normalized.current, 3)
    assert.equal(normalized.total, 11)
    assert.equal(normalized.rawCurrent, 9)
    assert.equal(hud._makeLocationDescriptor({ sectionIndex: 0 }).localSectionIndex, 8)
    assert.equal(hud._fractionForPercent({ fraction: 0.8 }), 0.8)

    // Two-page renderers have no leading and trailing sentinel pages.
    hud.rendererPageSnapshot = hud._normalizeRendererPageInfo(1, 2, { scrolled: false, bookDir: 'rtl' })
    assert.equal(hud.rendererPageSnapshot.current, 2)
    assert.equal(hud._makeLocationDescriptor({ sectionIndex: 0 }).localSectionIndex, 0)
})

test('history distinguishes unknown page counts from one-page sections', () => {
    const hud = new NavigationHUD()
    for (const total of [null, 0, NaN]) {
        hud.rendererPageSnapshot = hud._normalizeRendererPageInfo(4, total, { scrolled: false })
        const descriptor = hud._makeLocationDescriptor({ sectionIndex: 1, fraction: 0.6 })
        assert.equal(descriptor.rendererTotal, null)
        assert.equal(descriptor.localSectionIndex, 3)
    }
})

test('location descriptors use the shared conservative renderer index policy', () => {
    const renderer = {
        currentIndex: 0,
        getContents() {
            return [{ index: 7 }]
        },
    }
    const hud = new NavigationHUD({ getRenderer: () => renderer })
    Object.defineProperty(renderer, 'currentIndex', {
        configurable: true,
        get() {
            throw new Error('transient renderer index failure')
        },
    })

    assert.equal(hud._makeLocationDescriptor({ fraction: 0.25 }).sectionIndex, 7)

    Object.defineProperty(renderer, 'currentIndex', {
        configurable: true,
        value: Number.NaN,
    })
    renderer.getContents = () => [{ index: 4 }]
    assert.equal(hud._makeLocationDescriptor({ fraction: 0.5 }).sectionIndex, 4)

    hud.getRenderer = () => { throw new Error('renderer unavailable') }
    hud.lastSectionIndexSeen = 9
    assert.equal(hud._makeLocationDescriptor({ fraction: 0.75 }).sectionIndex, 9)
})

test('explicit relocation ownership requires the exact relocation receipt', () => {
    const hud = new NavigationHUD()
    const visibilityUpdates = []
    hud.setHideNavigationDueToScroll = (hidden, source, details) => {
        visibilityUpdates.push({ hidden, source, details })
    }
    globalThis.window = {
        webkit: {
            messageHandlers: {
                ebookNavigationVisibility: { postMessage() {} },
            },
        },
    }

    const first = hud.requestExplicitRelocateHistoryMutation(
        'goToHref',
        'relocate-first'
    )
    const second = hud.requestExplicitRelocateHistoryMutation(
        'goToPercent',
        'relocate-second'
    )

    assert.equal(hud.cancelExplicitRelocateHistoryMutation(first), true)
    hud._applyPageTurnNavigationVisibility({
        reason: 'navigation',
        relocationID: first.relocationID,
    })
    hud._applyPageTurnNavigationVisibility({ reason: 'navigation' })
    assert.equal(visibilityUpdates.length, 0)

    hud._applyPageTurnNavigationVisibility({
        reason: 'navigation',
        relocationID: second.relocationID,
    })
    assert.equal(visibilityUpdates.length, 1)
    assert.equal(visibilityUpdates[0].details.explicitRelocateSource, 'goToPercent')

    assert.equal(hud.cancelExplicitRelocateHistoryMutation(second), true)
    hud._applyPageTurnNavigationVisibility({
        reason: 'navigation',
        relocationID: second.relocationID,
    })
    assert.equal(visibilityUpdates.length, 1)
    assert.equal(hud._explicitRelocateHistoryMutations.size, 0)
})

test('a refused newer relocation does not erase an older in-flight owner', () => {
    const hud = new NavigationHUD()
    const visibilityUpdates = []
    hud.setHideNavigationDueToScroll = (_hidden, _source, details) => {
        visibilityUpdates.push(details.explicitRelocateSource)
    }
    globalThis.window = {
        webkit: {
            messageHandlers: {
                ebookNavigationVisibility: { postMessage() {} },
            },
        },
    }

    const older = hud.requestExplicitRelocateHistoryMutation(
        'goToHref',
        'relocate-older'
    )
    const newer = hud.requestExplicitRelocateHistoryMutation(
        'goToPercent',
        'relocate-newer'
    )

    assert.equal(hud.cancelExplicitRelocateHistoryMutation(newer), true)
    hud._applyPageTurnNavigationVisibility({
        reason: 'navigation',
        relocationID: older.relocationID,
    })

    assert.deepEqual(visibilityUpdates, ['goToHref'])
    assert.equal(hud.cancelExplicitRelocateHistoryMutation(older), true)
    assert.equal(hud._explicitRelocateHistoryMutations.size, 0)
})

test('a same-page reversal owns visibility while delayed metrics still publish the original location', async () => {
    const hud = new NavigationHUD()
    const visibility = [], history = []
    let release
    hud.setHideNavigationDueToScroll = (hidden, source, context) => visibility.push([hidden, source, context.reason])
    hud._refreshRendererSnapshot = () => new Promise(resolve => { release = resolve })
    hud._updatePrimaryLine = hud._toggleCompletionStack = hud._updateRelocateButtons = () => {}
    hud._updateSectionProgress = async () => {}
    hud._handleRelocateHistory = detail => history.push(detail.sectionIndex)
    const original = hud.handleRelocate({ index: 2, pageTurnDirection: 'forward', reason: 'page' })
    hud.handleSamePageSwipe('backward')
    release(null)
    await original
    assert.deepEqual(history, [2])
    assert.deepEqual(visibility, [[false, 'relocate.page-turn', 'same-page-swipe']])
    hud.handleSamePageSwipe('invalid')
    assert.equal(visibility.length, 1)
})

test('a real turn advances the paint identity on both native channels while an echo preserves it', () => {
    const original = globalThis.window
    const visibility = [], overlays = []
    try {
        globalThis.window = { webkit: { messageHandlers: {
            ebookNavigationVisibility: { postMessage: value => visibility.push(value) },
            ebookNativeOverlayState: { postMessage: value => overlays.push(value) },
        } } }
        const hud = new NavigationHUD()
        hud.hideNavigationDueToScroll = false
        for (const index of [0, 1]) {
            hud._applyPageTurnNavigationVisibility({ reason: 'page', pageTurnDirection: 'backward' })
            const id = visibility[index]?.navigationPaintID
            assert.ok(id)
            assert.equal(visibility[index].webNavigationVisibilityID, id)
            hud.setHideNavigationDueToScroll(false, 'relocate.page-turn', { bridgeSource: 'relocate.page-turn' })
            hud._postNativeOverlayState('echo')
            assert.equal(overlays.at(-1).navigationPaintID, id)
        }
        assert.notEqual(visibility[0].navigationPaintID, visibility[1].navigationPaintID)
    } finally { globalThis.window = original }
})

test('delayed Swift visibility pushes cannot override a newer swipe', () => {
    const viewer = readFileSync(new URL(
        '../../Sources/LakeOfFireReader/Resources/Resources/foliate-js/ebook-viewer.js', import.meta.url,
    ), 'utf8')
    const bridgeStart = viewer.indexOf('const setNativeHideNavigationState =')
    const bridgeEnd = viewer.indexOf('const isCompactNavigationSheetSidePaginationDisabled =', bridgeStart)
    const changes = []
    const hud = new NavigationHUD({ onHideNavigationDueToScrollChange: hidden => changes.push(hidden) })
    const context = vm.createContext({ reader: { navHUD: hud }, document: {}, window: {} })
    vm.runInContext(viewer.slice(bridgeStart, bridgeEnd), context)
    const setHidden = context.window.manabiSetHideNavigationDueToScroll

    hud.handleSamePageSwipe('forward')
    const forward = hud.webNavigationVisibilityID
    assert.equal(setHidden(false, 'swift.bindingPush', null), true)
    hud.handleSamePageSwipe('backward')
    const backward = hud.webNavigationVisibilityID
    for (const source of ['swift.bindingPush', 'swiftHideNavigationChanged', 'pageMotion.compactFamilyChanged']) {
        assert.equal(setHidden(true, source, forward), false)
    }
    assert.equal(hud.hideNavigationDueToScroll, false)
    assert.equal(hud.navigationPaintID, backward)
    assert.deepEqual(changes, [true, false])

    hud.handleSamePageSwipe('forward')
    const latest = hud.webNavigationVisibilityID
    assert.equal(setHidden(false, 'swiftHideNavigationChanged', backward), true)
    // Even the same value from an earlier turn would run the paint callback.
    assert.equal(setHidden(true, 'swift.bindingPush', forward), true)
    assert.deepEqual(changes, [true, false, true])
    assert.equal(hud.navigationPaintID, latest)

    // Native controls may override the current visibility without minting new
    // web ownership. A later native binding change still sees the same owner.
    context.__manabiLastForwardPageTurnHideAtMs = Date.now()
    assert.equal(setHidden(false, 'swift.bindingPush', latest), false)
    assert.equal(hud.hideNavigationDueToScroll, false)
    assert.notEqual(hud.navigationPaintID, latest)
    assert.equal(hud.webNavigationVisibilityID, latest)
    assert.equal(setHidden(true, 'swiftHideNavigationChanged', latest), true)
    assert.equal(hud.hideNavigationDueToScroll, true)
    assert.equal(setHidden(false, 'explicitReveal.nativeButton'), false)
    assert.equal(hud.hideNavigationDueToScroll, false)
})

test('a partial reversal controls visibility without changing the physical page direction', () => {
    const hud = new NavigationHUD()
    const calls = []
    hud.setHideNavigationDueToScroll = (hidden, source, context) => calls.push([hidden, context.direction, context.reportedDirection])
    hud._applyPageTurnNavigationVisibility({ reason: 'page', pageTurnDirection: 'forward', swipeDirection: 'backward' })
    assert.deepEqual(calls, [[false, 'backward', 'forward']])
})

test('a preserved Mark Read destination reports accepted hidden state after a same-page reveal veto', () => {
    const originalWindow = globalThis.window
    const previous = globalThis.__manabiPreserveHiddenNavigationThroughNextDisplay
    const messages = []
    try {
        globalThis.window = { webkit: { messageHandlers: {
            ebookNavigationVisibility: { postMessage: message => messages.push(message) },
        } } }
        const hud = new NavigationHUD()
        hud.hideNavigationDueToScroll = true
        globalThis.__manabiPreserveHiddenNavigationThroughNextDisplay = true
        hud.handleSamePageSwipe('backward')
        assert.equal(hud.hideNavigationDueToScroll, true)
        assert.equal(messages.length, 1)
        assert.equal(messages[0].hideNavigationDueToScroll, true)
        assert.equal(messages[0].navigationPaintID, hud.navigationPaintID)
    } finally {
        globalThis.__manabiPreserveHiddenNavigationThroughNextDisplay = previous
        globalThis.window = originalWindow
    }
})

test('an older asynchronous relocate cannot publish after a newer relocate', async () => {
    let resolveFirstRefresh
    let markFirstRefreshStarted
    const firstRefreshStarted = new Promise(resolve => {
        markFirstRefreshStarted = resolve
    })
    const firstRefresh = new Promise(resolve => {
        resolveFirstRefresh = resolve
    })
    let refreshCount = 0
    const applied = []
    const hud = new NavigationHUD({ getRenderer: () => ({ currentIndex: 0 }) })
    hud._updateRendererSnapshotFromDetail = () => null
    hud._refreshRendererSnapshot = async () => {
        refreshCount += 1
        if (refreshCount === 1) {
            markFirstRefreshStarted()
            await firstRefresh
        }
    }
    hud._applyPageTurnNavigationVisibility = detail => applied.push([
        'visibility',
        detail.index,
    ])
    hud._handleRelocateHistory = detail => applied.push(['history', detail.index])
    hud._updatePrimaryLine = detail => applied.push(['label', detail.index])
    hud._toggleCompletionStack = () => {}
    hud._updateSectionProgress = async () => {}
    hud._updateRelocateButtons = () => {}
    hud._pruneBackStackIfReturnedToOrigin = () => {}

    hud.requestExplicitRelocateHistoryMutation('goToHref', 'relocate-older')
    hud.requestExplicitRelocateHistoryMutation('goToPercent', 'relocate-newer')
    const older = hud.handleRelocate({
        index: 1,
        reason: 'navigation',
        relocationID: 'relocate-older',
    })
    await firstRefreshStarted
    await hud.handleRelocate({
        index: 2,
        reason: 'navigation',
        relocationID: 'relocate-newer',
    })
    resolveFirstRefresh()
    await older

    assert.deepEqual(applied, [
        ['visibility', 2],
        ['history', 2],
        ['label', 2],
    ])
    assert.equal(hud.lastRelocateDetail.index, 2)
    assert.equal(hud._explicitRelocateHistoryMutations.size, 0)
})

test('a newer relocate invalidates older section progress before awaiting its snapshot', async () => {
    let resolveOlderCalculation
    let markOlderCalculationStarted
    const olderCalculationStarted = new Promise(resolve => {
        markOlderCalculationStarted = resolve
    })
    const olderCalculation = new Promise(resolve => {
        resolveOlderCalculation = resolve
    })
    let resolveNewerSnapshot
    let markNewerSnapshotStarted
    const newerSnapshotStarted = new Promise(resolve => {
        markNewerSnapshotStarted = resolve
    })
    const newerSnapshot = new Promise(resolve => {
        resolveNewerSnapshot = resolve
    })

    const labels = []
    let calculationCount = 0
    const hud = new NavigationHUD({ getRenderer: () => ({ currentIndex: 1 }) })
    hud.navSectionProgress = {
        leading: { hidden: false },
        trailing: { hidden: false },
    }
    hud.lastRelocateDetail = { index: 1, sectionIndex: 1, reason: 'navigation' }
    hud._calculatePagesLeftInSection = async () => {
        calculationCount += 1
        if (calculationCount === 1) {
            markOlderCalculationStarted()
            return await olderCalculation
        }
        return {
            pagesLeft: 2,
            currentPageNumber: 1,
            totalPages: 3,
            source: 'newer',
        }
    }
    hud._updateTitleLocationLabel = value => labels.push(value)
    hud._isLastLinearSection = () => false
    hud._updateRendererSnapshotFromDetail = () => null
    hud._refreshRendererSnapshot = async () => {
        markNewerSnapshotStarted()
        await newerSnapshot
    }
    hud._applyPageTurnNavigationVisibility = () => {}
    hud._handleRelocateHistory = () => {}
    hud._updatePrimaryLine = () => {}
    hud._toggleCompletionStack = () => {}
    hud._updateRelocateButtons = () => {}
    hud._pruneBackStackIfReturnedToOrigin = () => {}

    const older = hud._updateSectionProgress({
        refreshSnapshot: false,
        source: 'older',
    })
    await olderCalculationStarted

    const newer = hud.handleRelocate({
        index: 2,
        sectionIndex: 2,
        reason: 'navigation',
    })
    await newerSnapshotStarted

    resolveOlderCalculation({
        pagesLeft: 8,
        currentPageNumber: 1,
        totalPages: 9,
        source: 'older',
    })
    await older
    assert.deepEqual(labels, [])

    resolveNewerSnapshot()
    await newer
    assert.equal(labels.length, 1)
    assert.equal(labels[0].pagesLeftLabel, '2 pages left in chapter')
    assert.equal(hud.lastRelocateDetail.sectionIndex, 2)
})

test('an older renderer snapshot request cannot overwrite a newer snapshot', async () => {
    let resolveOlderMetrics
    let markOlderMetricsStarted
    const olderMetricsStarted = new Promise(resolve => {
        markOlderMetricsStarted = resolve
    })
    const olderMetrics = new Promise(resolve => {
        resolveOlderMetrics = resolve
    })
    let metricsCallCount = 0
    const renderer = {
        scrolled: true,
        page() {},
        pages() {},
        async pageMetrics() {
            metricsCallCount += 1
            if (metricsCallCount === 1) {
                markOlderMetricsStarted()
                return await olderMetrics
            }
            return { page: 8, pages: 10 }
        },
    }
    const hud = new NavigationHUD({ getRenderer: () => renderer })

    const olderRefresh = hud._refreshRendererSnapshot()
    await olderMetricsStarted
    const newerSnapshot = await hud._refreshRendererSnapshot()

    assert.equal(newerSnapshot.current, 8)
    assert.equal(hud.rendererPageSnapshot.current, 8)
    assert.equal(hud.nativeOverlayPageSnapshot.current, 8)

    resolveOlderMetrics({ page: 2, pages: 10 })
    assert.equal(await olderRefresh, null)
    assert.equal(hud.rendererPageSnapshot.current, 8)
    assert.equal(hud.nativeOverlayPageSnapshot.current, 8)
})

test('destroy invalidates pending navigation HUD publication and owned work', async () => {
    let resolveRefresh
    let markRefreshStarted
    const refreshStarted = new Promise(resolve => {
        markRefreshStarted = resolve
    })
    const refresh = new Promise(resolve => {
        resolveRefresh = resolve
    })
    const applied = []
    const hud = new NavigationHUD({ getRenderer: () => ({ currentIndex: 0 }) })
    hud._updateRendererSnapshotFromDetail = () => null
    hud._refreshRendererSnapshot = async () => {
        markRefreshStarted()
        await refresh
    }
    hud._applyPageTurnNavigationVisibility = () => applied.push('visibility')
    hud._handleRelocateHistory = () => applied.push('history')
    hud._updatePrimaryLine = () => applied.push('label')
    hud._toggleCompletionStack = () => {}
    hud._updateSectionProgress = async () => {}
    hud._updateRelocateButtons = () => {}
    hud._pruneBackStackIfReturnedToOrigin = () => {}

    hud.requestExplicitRelocateHistoryMutation('goToHref', 'relocate-pending')
    const pendingRelocate = hud.handleRelocate({
        index: 1,
        reason: 'navigation',
        relocationID: 'relocate-pending',
    })
    await refreshStarted

    assert.equal(hud.destroy(), true)
    assert.equal(hud.destroy(), false)
    assert.equal(hud.getRenderer, null)
    assert.equal(hud.onJumpRequest, null)
    assert.equal(hud._explicitRelocateHistoryMutations.size, 0)

    resolveRefresh()
    await pendingRelocate

    assert.deepEqual(applied, [])
    assert.equal(hud.lastRelocateDetail, null)
})

test('a consumed scrub receipt cannot publish HUD history after retirement', async () => {
    let resumeSnapshot;
    const snapshot = new Promise(resolve => { resumeSnapshot = resolve; });
    const hud = new NavigationHUD({ getRenderer: () => ({ currentIndex: 0 }) });
    hud._updateRendererSnapshotFromDetail = () => null;
    hud._refreshRendererSnapshot = () => snapshot;
    const published = [];
    hud._applyPageTurnNavigationVisibility = () => published.push('visibility');
    hud._handleRelocateHistory = () => published.push('history');
    hud._updatePrimaryLine = () => published.push('label');
    hud._toggleCompletionStack = () => {};
    hud._updateSectionProgress = async () => {};
    hud._updateRelocateButtons = () => {};
    hud._pruneBackStackIfReturnedToOrigin = () => {};
    const controller = new AbortController();
    const receipt = hud.requestExplicitRelocateHistoryMutation('scrub-release', null, controller.signal);
    const pending = hud.handleRelocate({ index: 1, reason: 'navigation', relocationID: receipt.relocationID });
    assert.equal(hud._explicitRelocateHistoryMutations.has(receipt.relocationID), false);
    assert.equal(hud.cancelExplicitRelocateHistoryMutation(receipt), false);
    controller.abort();
    resumeSnapshot();
    await pending;
    assert.deepEqual(published, []);
});

test('unavailable chapter measurements leave history anchored by CFI alone', async () => {
    for (const pageMetrics of [async () => null, async () => { throw new Error('renderer detached') }]) {
        const hud = historyHUD()
        delete hud._refreshRendererSnapshot
        delete hud._updateRendererSnapshotFromDetail
        hud._scheduleRendererSnapshotRefresh = () => {}
        const renderer = { scrolled: false, page() {}, pages() {}, pageMetrics }
        hud.getRenderer = () => renderer
        await hud.handleRelocate({ sectionIndex: 0, scrolled: false, pageNumber: 4, pageCount: 9, cfi: 'before' })
        assert.ok(hud.rendererPageSnapshot)
        const pending = hud.handleRelocate({ sectionIndex: 1, cfi: 'after' })
        hud.setNavContext({ sections: [{}, {}] })
        await pending
        assert.equal(hud.currentLocationDescriptor.cfi, 'after')
        assert.equal(hud.currentLocationDescriptor.localSectionIndex, null)
        assert.equal(hud.currentLocationDescriptor.rendererTotal, null)
        assert.equal(hud.nativeOverlayPageSnapshot, null)
        assert.equal(await hud._calculatePagesLeftInSection({ refreshSnapshot: false }), null)
    }
})

test('old chapter progress cannot supersede a pending relocation measurement', async () => {
    const hud = historyHUD()
    delete hud._refreshRendererSnapshot
    delete hud._updateRendererSnapshotFromDetail
    hud._scheduleRendererSnapshotRefresh = () => {}
    let finish
    let calls = 0
    const renderer = {
        scrolled: false, page() {}, pages() {},
        pageMetrics: () => ++calls === 1 ? new Promise(resolve => { finish = resolve })
            : Promise.resolve({ index: 0, page: 4, pages: 9 }),
    }
    hud.getRenderer = () => renderer
    await hud.handleRelocate({ sectionIndex: 0, scrolled: false, pageNumber: 4, pageCount: 9, cfi: 'before' })
    const pending = hud.handleRelocate({ sectionIndex: 1, cfi: 'after' })
    assert.equal(await hud._calculatePagesLeftInSection(), null)
    finish({ index: 1, page: 2, pages: 8 })
    await pending
    assert.equal(calls, 1)
    assert.equal(hud.currentLocationDescriptor.localSectionIndex, 1)
    assert.equal(hud.currentLocationDescriptor.sectionIndex, 1)
})

test('legacy page queries cannot publish a different chapter after suspension', async () => {
    const renderer = { currentIndex: 1, scrolled: false, page: async () => 3, pages: async () => 8 }
    const hud = new NavigationHUD({ getRenderer: () => renderer })
    const reading = hud._refreshRendererSnapshot(null, 1)
    renderer.currentIndex = 2
    assert.equal(await reading, null)
    assert.equal(hud.rendererPageSnapshot, null)
})

test('delayed page metrics from a different chapter cannot replace the relocation CFI', async () => {
    const hud = historyHUD()
    delete hud._refreshRendererSnapshot
    let finish
    const renderer = {
        scrolled: false, page() {}, pages() {},
        pageMetrics: () => new Promise(resolve => { finish = resolve }),
    }
    hud.getRenderer = () => renderer
    hud.rendererPageSnapshot = { current: 4, total: 9, scrolled: false }
    const pending = hud.handleRelocate({ sectionIndex: 1, fraction: 0.4, cfi: 'chapter-one' })
    finish({ index: 2, page: 7, pages: 12 })
    await pending
    assert.equal(hud.currentLocationDescriptor.cfi, 'chapter-one')
    assert.equal(hud.currentLocationDescriptor.sectionIndex, 1)
    assert.equal(hud.currentLocationDescriptor.localSectionIndex, null)
    assert.equal(hud.currentLocationDescriptor.rendererTotal, null)
})

test('section progress ignores metrics from a chapter ahead of the last relocation', async () => {
    const renderer = {
        scrolled: false, page() {}, pages() {},
        pageMetrics: async () => ({ index: 2, page: 7, pages: 12 }),
    }
    const hud = new NavigationHUD({ getRenderer: () => renderer })
    hud.lastRelocateDetail = { sectionIndex: 1, cfi: 'chapter-one' }
    assert.equal(await hud._calculatePagesLeftInSection(), null)
    assert.equal(hud.rendererPageSnapshot, null)
})

const startLinkWithDeferredMetrics = (hud, destination) => {
    const link = hud.requestExplicitRelocateHistoryMutation('goToHref')
    let finishSnapshot
    const refresh = hud._refreshRendererSnapshot
    hud._refreshRendererSnapshot = () => new Promise(resolve => { finishSnapshot = resolve })
    const receipt = hud.handleRelocate({ ...destination, reason: 'navigation',
        relocationID: link.relocationID })
    hud._refreshRendererSnapshot = refresh
    return snapshot => {
        if (snapshot) hud.rendererPageSnapshot = snapshot
        finishSnapshot(snapshot)
        return receipt
    }
}

test('a later relocation preserves a confirmed link exactly once without borrowing its receipt', async () => {
    for (const next of [
        { reason: 'anchor', sectionIndex: 1 },
        { reason: 'anchor', sectionIndex: 2 },
        { reason: 'anchor', sectionIndex: 1, relocationID: 'unknown' },
        { reason: 'page', sectionIndex: 1, pageTurnDirection: 'forward' },
    ]) {
        const hud = historyHUD()
        await hud.handleRelocate({ sectionIndex: 0, fraction: 0.1, cfi: 'origin' })
        hud.relocateStacks.forward.push({ sectionIndex: 3, fraction: 0.9 })
        const sources = []
        hud._applyPageTurnNavigationVisibility = (_, source) => sources.push(source)
        const finish = startLinkWithDeferredMetrics(hud, { sectionIndex: 1, fraction: 0.5 })
        await hud.handleRelocate({ ...next, fraction: 0.52 })
        await finish()
        assert.deepEqual(sources, [null])
        assert.equal(hud.currentLocationDescriptor.fraction, 0.52)
        assert.deepEqual(hud.relocateStacks.back.map(entry => entry.cfi), ['origin'])
        assert.deepEqual(hud.relocateStacks.forward, [])
        assert.equal(hud._explicitRelocateHistoryMutations.size, 0)
    }
})

test('two confirmed links can be retraced while the first link is awaiting metrics', async () => {
    const hud = historyHUD(async () => true)
    hud.getRenderer = () => ({ scrolled: false })
    hud.rendererPageSnapshot = { scrolled: false, current: 1, total: 5 }
    const origin = { sectionIndex: 0, fraction: 0.1, cfi: 'origin' }
    const middle = { sectionIndex: 0, fraction: 0.5, cfi: 'middle' }
    await hud.handleRelocate(origin)
    const finish = startLinkWithDeferredMetrics(hud, middle)
    const second = hud.requestExplicitRelocateHistoryMutation('goToHref')
    await hud.handleRelocate({ sectionIndex: 1, fraction: 0.8, cfi: 'last', reason: 'navigation',
        relocationID: second.relocationID })
    await finish()
    assert.equal(hud.currentLocationDescriptor.cfi, 'last')
    assert.deepEqual(hud.relocateStacks.back.map(entry => entry.cfi), ['origin', 'middle'])
    assert.equal(hud.relocateStacks.back[1].localSectionIndex, null)
    for (const [target, page] of [[middle, 3], [origin, 1]]) {
        assert.equal(await hud._handleRelocateJump('back'), true)
        const jump = hud.pendingRelocateJump
        assert.equal(jump.targetDescriptor.cfi, target.cfi)
        hud.rendererPageSnapshot = { scrolled: false, current: page, total: 5 }
        await hud.handleRelocate({ ...target, reason: 'navigation', relocationID: jump.relocationID })
    }
    assert.deepEqual(hud.relocateStacks.back, [])
    assert.deepEqual(hud.relocateStacks.forward.map(entry => entry.cfi), ['last', 'middle'])
})

test('a link that stays on the measured page preserves Forward', async () => {
    const hud = historyHUD()
    hud.getRenderer = () => ({ scrolled: false })
    hud._refreshRendererSnapshot = async () => (hud.rendererPageSnapshot = { scrolled: false, current: 1, total: 5 })
    await hud.handleRelocate({ sectionIndex: 0, fraction: 0.1, cfi: 'origin' })
    const forward = { sectionIndex: 1, fraction: 0.7 }
    hud.relocateStacks.forward.push(forward)
    const link = hud.requestExplicitRelocateHistoryMutation('goToHref')
    await hud.handleRelocate({ sectionIndex: 0, fraction: 0.102, cfi: 'same-page', reason: 'navigation',
        relocationID: link.relocationID })
    assert.deepEqual(hud.relocateStacks.back, [])
    assert.deepEqual(hud.relocateStacks.forward, [forward])

    const finish = startLinkWithDeferredMetrics(hud, { sectionIndex: 0, fraction: 0.103, cfi: 'next-anchor' })
    await hud.handleRelocate({ sectionIndex: 0, fraction: 0.104, reason: 'anchor' })
    await finish()
    assert.deepEqual(hud.relocateStacks.back, [])
    assert.deepEqual(hud.relocateStacks.forward, [forward])
    assert.equal(hud.currentLocationDescriptor.fraction, 0.104)
})

test('Forward during a same-chapter link waits to learn whether the page changed', async () => {
    for (const page of [1, 2]) {
        const hud = historyHUD(async () => true)
        hud.getRenderer = () => ({ scrolled: false })
        hud.rendererPageSnapshot = { scrolled: false, current: 1, total: 5 }
        await hud.handleRelocate({ sectionIndex: 0, fraction: 0.1, cfi: 'origin' })
        hud.relocateStacks.forward.push({ sectionIndex: 1, fraction: 0.7, cfi: 'forward' })
        const finish = startLinkWithDeferredMetrics(hud, { sectionIndex: 0, fraction: 0.11, cfi: 'anchor' })
        const jump = hud._handleRelocateJump('forward')
        await finish({ scrolled: false, current: page, total: 5 })
        assert.equal(await jump, page === 1)
        if (page === 1) {
            assert.equal(hud.pendingRelocateJump.targetDescriptor.cfi, 'forward')
            assert.equal(hud.pendingRelocateJump.preJumpDescriptor.cfi, 'anchor')
        } else {
            assert.deepEqual(hud.relocateStacks.forward, [])
            assert.deepEqual(hud.relocateStacks.back.map(entry => entry.cfi), ['origin'])
        }
    }
})

test('a stale page measurement cannot launch a history jump after a newer relocation', async () => {
    const hud = historyHUD(async () => true)
    hud.rendererPageSnapshot = { scrolled: false, current: 1, total: 5 }
    await hud.handleRelocate({ sectionIndex: 0, fraction: 0.1, cfi: 'origin' })
    hud.relocateStacks.back.push({ sectionIndex: 2, fraction: 0.8 })
    const finish = startLinkWithDeferredMetrics(hud, { sectionIndex: 0, fraction: 0.11, cfi: 'anchor' })
    const jump = hud._handleRelocateJump('back')
    await hud.handleRelocate({ sectionIndex: 1, fraction: 0.7, reason: 'page', pageTurnDirection: 'forward' })
    await finish()
    assert.equal(await jump, false)
    assert.equal(hud.pendingRelocateJump, null)
    assert.equal(hud.currentLocationDescriptor.sectionIndex, 1)
})

test('a confirmed link is available to Back and to scrubbing before its page metrics settle', async () => {
    for (const action of ['back', 'scrub']) {
        const hud = historyHUD(async () => true)
        const origin = { sectionIndex: 0, fraction: 0.1, cfi: 'origin' }
        await hud.handleRelocate(origin)
        const finish = startLinkWithDeferredMetrics(hud, { sectionIndex: 1, fraction: 0.5, cfi: 'middle' })
        if (action === 'back') {
            assert.equal(await hud._handleRelocateJump('back'), true)
            await finish()
            const jump = hud.pendingRelocateJump
            assert.equal(jump.targetDescriptor.cfi, 'origin')
            await hud.handleRelocate({ ...origin, relocationID: jump.relocationID })
            assert.deepEqual(hud.relocateStacks.forward.map(entry => entry.cfi), ['middle'])
        } else {
            hud.beginProgressScrubSession(hud.getCurrentDescriptor())
            assert.equal(hud.scrubSession.originDescriptor.cfi, 'middle')
            hud.endProgressScrubSession(null, { cancel: true })
            await finish({ scrolled: false, current: 3, total: 5 })
            assert.deepEqual(hud.relocateStacks.back.map(entry => entry.cfi), ['origin'])
            assert.equal(hud.lastRelocateDetail.cfi, 'middle')
            assert.equal(hud.currentLocationDescriptor.localSectionIndex, 2)
        }
    }
})

test('a positionless passive anchor after a link awaiting metrics preserves link position when snapshot resolves', async () => {
    for (const consumeDuringAwait of [false, true]) {
        const hud = historyHUD(async () => true)
        hud.getRenderer = () => ({ scrolled: false })
        hud.rendererPageSnapshot = { scrolled: false, current: 1, total: 5 }
        const origin = { sectionIndex: 0, fraction: 0.1, cfi: 'epubcfi(/6/2!/4/2/1:0)' }
        await hud.handleRelocate(origin)

        const destination = {
            sectionIndex: 1,
            cfi: 'epubcfi(/6/4!/4/2/1:42)',
            fraction: 0.55,
            fractionInSection: 0.35,
        }
        const finishLink = startLinkWithDeferredMetrics(hud, destination)

        let finishAnchorSnapshot
        hud._refreshRendererSnapshot = () => new Promise(resolve => { finishAnchorSnapshot = resolve })
        const anchorRelocate = hud.handleRelocate({ sectionIndex: 1, reason: 'anchor' })

        if (consumeDuringAwait) {
            hud.beginProgressScrubSession(hud.getCurrentDescriptor())
            hud.endProgressScrubSession(null, { cancel: true })
        }

        const measured = { scrolled: false, current: 3, total: 5 }
        hud.rendererPageSnapshot = measured
        finishAnchorSnapshot(measured)
        await anchorRelocate
        await finishLink(measured)

        assert.equal(hud.lastRelocateDetail.cfi, destination.cfi)
        assert.equal(hud.lastRelocateDetail.fraction, destination.fraction)
        assert.equal(hud.lastRelocateDetail.fractionInSection, destination.fractionInSection)
        assert.equal(hud.currentLocationDescriptor.cfi, destination.cfi)
        assert.equal(hud.currentLocationDescriptor.fraction, destination.fraction)
        assert.equal(hud.currentLocationDescriptor.fractionInSection, destination.fractionInSection)
        assert.equal(hud.currentLocationDescriptor.localSectionIndex, 2)
        assert.equal(hud.currentLocationDescriptor.rendererTotal, 5)
        assert.deepEqual(hud.relocateStacks.back.map(entry => entry.cfi), [origin.cfi])
    }
})

test('relocate jump rejected by hidden nav or in-flight jump does not consume pending link measurement', async () => {
    const hud = historyHUD(async () => true)
    hud.getRenderer = () => ({ scrolled: false })
    hud.rendererPageSnapshot = { scrolled: false, current: 1, total: 5 }
    const origin = {
        sectionIndex: 1,
        localSectionIndex: 0,
        rendererTotal: 5,
        cfi: 'epubcfi(/6/4!/4/2/1:0)',
        fraction: 0.2,
        fractionInSection: 0,
    }
    hud.currentLocationDescriptor = origin
    hud.lastRelocateDetail = origin
    hud.relocateStacks.back = [{
        sectionIndex: 0,
        cfi: 'epubcfi(/6/2!/4/2/1:0)',
        fraction: 0.05,
        fractionInSection: 0.05,
    }]

    const destination = {
        sectionIndex: 1,
        cfi: 'epubcfi(/6/4!/4/2/1:42)',
        fraction: 0.55,
        fractionInSection: 0.35,
    }
    const finishLink = startLinkWithDeferredMetrics(hud, destination)

    hud.hideNavigationDueToScroll = true
    const hiddenResult = await hud._handleRelocateJump('back')
    assert.equal(hiddenResult, false)
    assert.equal(hud.relocateStacks.back.length, 1, 'Rejected jump must not consume pending link into back stack')

    hud.hideNavigationDueToScroll = false
    hud.pendingRelocateJump = { direction: 'back', confirmed: false }
    const busyResult = await hud._handleRelocateJump('back')
    assert.equal(busyResult, false)
    assert.equal(hud.relocateStacks.back.length, 1, 'Busy jump guard must not consume pending link')

    hud.pendingRelocateJump = null
    await finishLink({ scrolled: false, current: 3, total: 5 })
    assert.equal(hud.currentLocationDescriptor.cfi, destination.cfi)
    assert.deepEqual(hud.relocateStacks.back.map(entry => entry.cfi), [
        'epubcfi(/6/2!/4/2/1:0)',
        origin.cfi,
    ])
})

test('a cancelled receipt awaiting measurement cannot become a later scrub origin', async () => {
    const hud = historyHUD()
    await hud.handleRelocate({ sectionIndex: 0, fraction: 0.1, cfi: 'origin' })
    const controller = new AbortController()
    const link = hud.requestExplicitRelocateHistoryMutation('goToHref', null, controller.signal)
    let resolve
    hud._refreshRendererSnapshot = () => new Promise(done => { resolve = done })
    const pending = hud.handleRelocate({ sectionIndex: 1, cfi: 'cancelled', relocationID: link.relocationID })
    controller.abort()
    hud.beginProgressScrubSession(hud.getCurrentDescriptor())
    resolve(null)
    await pending
    assert.equal(hud.scrubSession.originDescriptor.cfi, 'origin')
    assert.deepEqual(hud.relocateStacks.back, [])
})
