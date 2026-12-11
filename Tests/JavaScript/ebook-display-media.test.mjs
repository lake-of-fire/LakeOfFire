import assert from 'node:assert/strict'
import test from 'node:test'
import { watchDisplayedImages } from '../../Sources/LakeOfFireReader/Resources/Resources/foliate-js/ebook-display-media.js'

const fixture = t => {
    const original = globalThis.MutationObserver
    t.after(() => {
        if (original === undefined) delete globalThis.MutationObserver
        else globalThis.MutationObserver = original
    })
    let disconnected = false
    globalThis.MutationObserver = class {
        observe() {}
        disconnect() { disconnected = true }
    }
    const frames = new Map()
    const win = Object.assign(new EventTarget(), {
        requestAnimationFrame(callback) { frames.set(1, callback); return 1 },
        cancelAnimationFrame(id) { frames.delete(id) },
    })
    const doc = { defaultView: win }
    let decode
    const image = Object.assign(new EventTarget(), {
        localName: 'image',
        ownerDocument: doc,
        isConnected: true,
        baseURI: 'ebook://ebook/processed-section',
        source: 'cover.png',
        getAttribute() { return this.source },
        decode() { return new Promise(resolve => { decode = resolve }) },
    })
    let refreshes = 0
    const watch = watchDisplayedImages(doc, { images: [image] }, () => { refreshes++ })
    t.after(watch.dispose)
    return { image, win, frames, decode, disconnected: () => disconnected, refreshes: () => refreshes }
}

for (const change of ['source', 'ownerDocument', 'detachment', 'pagehide']) {
    test('late SVG decode cannot release the display after ' + change, async t => {
        const f = fixture(t)
        if (change === 'source') f.image.source = 'replacement.png'
        if (change === 'ownerDocument') f.image.ownerDocument = {}
        if (change === 'detachment') f.image.isConnected = false
        if (change === 'pagehide') f.win.dispatchEvent(new Event('pagehide'))
        f.decode()
        await Promise.resolve()
        assert.equal(f.frames.size, 0)
        assert.equal(f.refreshes(), 0)
    })
}

test('a trusted decode schedules one frame and pagehide retires even a dispatched callback', async t => {
    const f = fixture(t)
    f.image.dispatchEvent(new Event('error'))
    assert.equal(f.frames.size, 0)
    f.decode()
    await Promise.resolve()
    assert.equal(f.frames.size, 1)
    const callback = f.frames.get(1)
    f.win.dispatchEvent(new Event('pagehide'))
    assert.equal(f.frames.size, 0)
    assert.equal(f.disconnected(), true)
    callback()
    assert.equal(f.refreshes(), 0)
})
