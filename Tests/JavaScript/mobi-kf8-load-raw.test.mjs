import assert from 'node:assert/strict'
import test from 'node:test'

globalThis.DOMParser = class {}

const { MOBI } = await import(
    '../../Sources/LakeOfFireReader/Resources/Resources/foliate-js/mobi.js'
)

const encoder = new TextEncoder()

function makeRecord0(numTextRecords) {
    // 16-byte PalmDOC + 248-byte MOBI/KF8 header + 12-byte empty EXTH
    const buf = new ArrayBuffer(16 + 248 + 12)
    const view = new DataView(buf)
    const bytes = new Uint8Array(buf)
    // PalmDOC: compression=1 (none), numTextRecords
    view.setUint16(0, 1)
    view.setUint16(8, numTextRecords)
    // MOBI header at offset 16
    bytes.set(encoder.encode('MOBI'), 16)
    view.setUint32(20, 248) // header length
    view.setUint32(28, 65001) // UTF-8
    view.setUint32(36, 8) // KF8 version
    view.setUint32(128, 0b100_0000) // EXTH present
    view.setUint32(192, numTextRecords + 1) // fdst record index
    view.setUint32(244, 0xffffffff) // no NCX
    view.setUint32(248, numTextRecords + 2) // frag record index
    view.setUint32(252, numTextRecords + 3) // skel record index
    view.setUint32(260, 0xffffffff) // no guide
    // Empty EXTH header at offset 264
    bytes.set(encoder.encode('EXTH'), 264)
    view.setUint32(268, 12)
    view.setUint32(272, 0)
    return bytes
}

function makeFDSTRecord(totalLength) {
    const buf = new ArrayBuffer(20)
    const view = new DataView(buf)
    const bytes = new Uint8Array(buf)
    bytes.set(encoder.encode('FDST'), 0)
    view.setUint32(8, 1)
    view.setUint32(12, 0)
    view.setUint32(16, totalLength)
    return bytes
}

function makeEmptyINDXRecord() {
    const buf = new ArrayBuffer(192 + 12)
    const view = new DataView(buf)
    const bytes = new Uint8Array(buf)
    bytes.set(encoder.encode('INDX'), 0)
    view.setUint32(4, 192)
    view.setUint32(20, 192 + 12)
    view.setUint32(24, 0)
    view.setUint32(28, 65001)
    view.setUint32(52, 0)
    bytes.set(encoder.encode('TAGX'), 192)
    view.setUint32(196, 12)
    view.setUint32(200, 0)
    return bytes
}

function makePDBFile(records) {
    const headerSize = 78 + records.length * 8
    const totalSize = records.reduce((sum, r) => sum + r.byteLength, headerSize)
    const buf = new ArrayBuffer(totalSize)
    const view = new DataView(buf)
    const bytes = new Uint8Array(buf)
    view.setUint16(76, records.length)
    let offset = headerSize
    for (let i = 0; i < records.length; i++) {
        view.setUint32(78 + i * 8, offset)
        bytes.set(records[i], offset)
        offset += records[i].byteLength
    }
    return new Blob([bytes])
}

function deferred() {
    let resolve, reject
    const promise = new Promise((res, rej) => { resolve = res; reject = rej })
    return { promise, resolve, reject }
}

async function openKF8Fixture(chunks) {
    const records = [
        makeRecord0(chunks.length),
        ...chunks.map(chunk => encoder.encode(chunk)),
        makeFDSTRecord(chunks.join('').length),
        makeEmptyINDXRecord(),
        makeEmptyINDXRecord(),
    ]
    const mobi = new MOBI({ unzlib: async x => x })
    const kf8 = await mobi.open(makePDBFile(records))
    return { mobi, kf8 }
}

test('KF8.loadRaw serializes concurrent head and tail reads and stops cleanly at EOF', async () => {
    const chunks = ['AAAA', 'BBBB', 'CCCC', 'DDDD']
    const { mobi, kf8 } = await openKF8Fixture(chunks)
    const gate0 = deferred()
    const gate3 = deferred()
    const callOrder = []

    mobi.loadText = async index => {
        callOrder.push(index)
        if (index === 0) await gate0.promise
        if (index === 3) await gate3.promise
        return encoder.encode(chunks[index])
    }

    // Concurrent head reads: without serialization, index 1 would finish before index 0.
    const head1 = kf8.loadRaw(0, 4)
    const head2 = kf8.loadRaw(0, 8)
    await Promise.resolve()
    gate0.resolve()
    const [h1, h2] = await Promise.all([head1, head2])
    assert.equal(new TextDecoder().decode(h1), 'AAAA')
    assert.equal(new TextDecoder().decode(h2), 'AAAABBBB')
    assert.deepEqual(callOrder, [0, 1])

    // Concurrent tail reads must preserve exact reverse-concatenated byte order.
    const tail1 = kf8.loadRaw(12, 16)
    const tail2 = kf8.loadRaw(8, 16)
    await Promise.resolve()
    gate3.resolve()
    const [t1, t2] = await Promise.all([tail1, tail2])
    assert.equal(new TextDecoder().decode(t1), 'DDDD')
    assert.equal(new TextDecoder().decode(t2), 'CCCCDDDD')
    assert.deepEqual(callOrder, [0, 1, 3, 2])

    // Reading past EOF stops at numTextRecords instead of looping forever.
    const pastEOF = await kf8.loadRaw(0, 999)
    assert.equal(new TextDecoder().decode(pastEOF), 'AAAABBBBCCCCDDDD')
})

test('KF8.loadRaw does not skip a record or poison the queue when loadText rejects', async () => {
    const chunks = ['1111', '2222']
    const { mobi, kf8 } = await openKF8Fixture(chunks)
    let failOnce = true
    mobi.loadText = async index => {
        if (index === 0 && failOnce) {
            failOnce = false
            throw new Error('transient read error')
        }
        return encoder.encode(chunks[index])
    }

    await assert.rejects(() => kf8.loadRaw(0, 4), /transient read error/)
    const recovered = await kf8.loadRaw(0, 8)
    assert.equal(new TextDecoder().decode(recovered), '11112222')
})

test('KF8.loadRaw clamps negative start/end and truncated tail slices instead of wrapping from end', async () => {
    const chunks = ['AAAA', 'BBBB']
    const { mobi, kf8 } = await openKF8Fixture(chunks)
    // Simulate a truncated file whose declared fullRawLength exceeds available text records.
    mobi.loadText = async index => encoder.encode(chunks[index])
    const negative = await kf8.loadRaw(-5, 4)
    assert.equal(new TextDecoder().decode(negative), 'AAAA')
    const reversed = await kf8.loadRaw(4, 2)
    assert.equal(reversed.byteLength, 0)

    // Create a second KF8 whose FDST declares length 20 while only 8 bytes of text records exist.
    const records = [
        makeRecord0(2),
        encoder.encode('AAAA'),
        encoder.encode('BBBB'),
        makeFDSTRecord(20),
        makeEmptyINDXRecord(),
        makeEmptyINDXRecord(),
    ]
    const truncatedMobi = new MOBI({ unzlib: async x => x })
    const truncatedKF8 = await truncatedMobi.open(makePDBFile(records))
    truncatedMobi.loadText = async index => encoder.encode(chunks[index])
    // Requests near declared EOF where tail loading stops at index < 0 (rawTailStart = 12 > start = 8).
    const truncatedTail = await truncatedKF8.loadRaw(8, 12)
    assert.equal(truncatedTail.byteLength, 0)
})
