import assert from 'node:assert/strict'
import test from 'node:test'
import { installEbookViewerInitialization } from '../../Sources/LakeOfFireReader/Resources/Resources/foliate-js/ebook-viewer-initialization.js'

function fixture() {
    const window = new EventTarget()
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
    const { window, messages, installHandler, signal } = fixture()
    installEbookViewerInitialization(window)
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
    const { window, messages, installHandler, signal } = fixture()
    installHandler()
    installEbookViewerInitialization(window)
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
    const { window, messages, installHandler, signal } = fixture()
    signal('A')
    installHandler()
    installEbookViewerInitialization(window)
    assert.deepEqual(messages, [{ hostID: 'A' }])
    assert.equal(window.manabiMarkEbookViewerInitializedAck(), true)
})

test('an unavailable bridge does not consume the host invitation', () => {
    const { window, messages, installHandler, signal } = fixture()
    installEbookViewerInitialization(window)
    signal('A')
    assert.equal(window.manabiMarkEbookViewerInitializedAck('A'), false)
    installHandler()
    signal('A')
    assert.deepEqual(messages, [{ hostID: 'A' }])
})

test('an obsolete ACK cannot claim a replacement invitation', () => {
    const { window, messages, installHandler, signal } = fixture()
    installHandler()
    installEbookViewerInitialization(window)
    signal('A')
    signal('B')
    assert.equal(window.manabiMarkEbookViewerInitializedAck('A'), false)
    assert.equal(window.manabiMarkEbookViewerInitializedAck('B'), true)
    assert.deepEqual(messages, [{ hostID: 'A' }, { hostID: 'B' }])
})

test('pagehide retires both an unsent and an unacknowledged invitation', () => {
    for (const alreadyPosted of [false, true]) {
        const { window, messages, installHandler, signal } = fixture()
        installHandler()
        installEbookViewerInitialization(window)
        if (alreadyPosted) signal('A')
        window.dispatchEvent(new Event('pagehide'))
        signal('B')
        assert.equal(window.manabiMarkEbookViewerInitializedAck('A'), false)
        assert.equal(messages.length, Number(alreadyPosted))
    }
})

test('a failed bridge post leaves the current host eligible for retry', () => {
    const { window, messages, installHandler, signal } = fixture()
    signal('A')
    window.webkit = { messageHandlers: {
        ebookViewerInitialized: { postMessage() { throw new Error('bridge disconnected') } },
    } }
    installEbookViewerInitialization(window)
    assert.equal(window.manabiMarkEbookViewerInitializedAck('A'), false)
    installHandler()
    assert.equal(window.manabiRetryEbookViewerInitializedIfNeeded(), true)
    assert.equal(window.manabiRetryEbookViewerInitializedIfNeeded(), false)
    assert.deepEqual(messages, [{ hostID: 'A' }])
    assert.equal(window.manabiMarkEbookViewerInitializedAck('A'), true)
})


test('a disconnected bridge retries once and only for its active host', () => {
    for (const outcome of ['recovered', 'replaced', 'hidden', 'started', 'disconnected']) {
        const { window, messages, installHandler, signal } = fixture()
        const callbacks = []
        window.setTimeout = callback => callbacks.push(callback)
        let attempts = 0
        window.webkit = { messageHandlers: {
            ebookViewerInitialized: { postMessage() { attempts++; throw new Error('disconnected') } },
        } }
        signal('A')
        installEbookViewerInitialization(window)
        assert.equal(callbacks.length, 1)
        if (outcome !== 'disconnected') installHandler()
        if (outcome === 'replaced') signal('B')
        if (outcome === 'hidden') window.dispatchEvent(new Event('pagehide'))
        if (outcome === 'started') window.manabiLoadEBookStarted = true
        callbacks.shift()()
        assert.deepEqual(messages, outcome === 'recovered' ? [{ hostID: 'A' }]
            : outcome === 'replaced' ? [{ hostID: 'B' }] : [], outcome)
        assert.equal(attempts, outcome === 'disconnected' ? 2 : 1)
        assert.equal(callbacks.length, 0)
    }
})
