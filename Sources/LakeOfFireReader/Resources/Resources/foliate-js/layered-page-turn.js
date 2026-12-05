// Adapted from manabi-reader-web's Foliate slide-geometry/PageTurnController
// (6d886361). Copyright (c) 2026, ッツ Reader Authors. All rights reserved.
// Redistribution and use in source and binary forms, with or without
// modification, are permitted provided that the following conditions are met:
// 1. Redistributions of source code must retain the above copyright notice,
//    this list of conditions and the following disclaimer.
// 2. Redistributions in binary form must reproduce the above copyright notice,
//    this list of conditions and the following disclaimer in the documentation
//    and/or other materials provided with the distribution.
// 3. Neither the name of the copyright holder nor the names of its contributors
//    may be used to endorse or promote products derived from this software
//    without specific prior written permission.
// THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS "AS IS"
// AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO, THE
// IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR PURPOSE
// ARE DISCLAIMED. IN NO EVENT SHALL THE COPYRIGHT HOLDER OR CONTRIBUTORS BE
// LIABLE FOR ANY DIRECT, INDIRECT, INCIDENTAL, SPECIAL, EXEMPLARY, OR
// CONSEQUENTIAL DAMAGES (INCLUDING, BUT NOT LIMITED TO, PROCUREMENT OF
// SUBSTITUTE GOODS OR SERVICES; LOSS OF USE, DATA, OR PROFITS; OR BUSINESS
// INTERRUPTION) HOWEVER CAUSED AND ON ANY THEORY OF LIABILITY, WHETHER IN
// CONTRACT, STRICT LIABILITY, OR TORT (INCLUDING NEGLIGENCE OR OTHERWISE)
// ARISING IN ANY WAY OUT OF THE USE OF THIS SOFTWARE, EVEN IF ADVISED OF THE
// POSSIBILITY OF SUCH DAMAGE.

export const FLICK_VELOCITY_THRESHOLD = 0.0009
export const FLICK_MIN_PROGRESS = 0.08
const FLICK_SAMPLE_WINDOW_MS = 100
const FLICK_MIN_DT_MS = 8
const FLICK_MAX_PAUSE_MS = 90
const MAX_TOUCH_CLAIM_DELAY_MS = 650

export function slideGeometry(value, turn, reading, width) {
    const progress = Number.isFinite(value) ? Math.max(0, Math.min(1, value)) : 0
    const extent = Number.isFinite(width) ? Math.max(0, width) : 0
    const sign = reading === 'rtl' ? 1 : -1
    return {
        progress,
        currentX: sign * extent * (turn === 1 ? progress : -0.15 * progress),
        neighborX: sign * extent * (turn === 1 ? -0.15 * (1 - progress) : 1 - progress),
        currentShade: turn === -1 ? 0.24 * progress : 0,
        neighborShade: turn === 1 ? 0.24 * (1 - progress) : 0,
    }
}

export function edgeRubberBandOffset(value, turn, reading, width) {
    const progress = Number.isFinite(value) ? Math.max(0, Math.min(1, value)) : 0
    const extent = Number.isFinite(width) ? Math.max(0, width) : 0
    const sign = (reading === 'rtl' ? 1 : -1) * (turn === 1 ? 1 : -1)
    return sign * extent * 0.14 * (1 - Math.exp(-progress * 3))
}

export function shouldCommitSlideDrag({ progress, velocity = 0 }) {
    const clamped = Number.isFinite(progress) ? Math.max(0, Math.min(1, progress)) : 0
    const speed = Number.isFinite(velocity) ? velocity : 0
    if (speed >= FLICK_VELOCITY_THRESHOLD && clamped >= FLICK_MIN_PROGRESS) return true
    if (speed <= -FLICK_VELOCITY_THRESHOLD) return false
    return clamped >= 0.5
}

export function settleDurationMs(start, end, velocity = 0) {
    const remaining = Number.isFinite(start) && Number.isFinite(end)
        ? Math.max(0, Math.min(1, Math.abs(end - start)))
        : 1
    const base = 120 + remaining * 100
    const speedBoost = Number.isFinite(velocity) ? Math.min(60, Math.abs(velocity) * 20000) : 0
    return Math.round(Math.max(110, Math.min(220, base - speedBoost)))
}

export function settleProgress(t, start, end, velocity = 0, duration = 180) {
    const clampedT = Number.isFinite(t) ? Math.max(0, Math.min(1, t)) : 1
    if (clampedT <= 0) return start
    if (clampedT >= 1 || start === end) return end
    const delta = end - start
    // Monotone cubic Hermite with zero end slope (m1 = 0). Keeping normalized
    // initial slope s0 in [1.5, 3] guarantees zero overshoot while preserving
    // release momentum; s0 = 3 reproduces the crisp cubic ease-out 1-(1-t)^3.
    let s0 = 3
    if (Number.isFinite(velocity) && velocity !== 0 && Number.isFinite(duration) && duration > 0) {
        const normalized = (velocity * duration) / delta
        s0 = normalized > 0 ? Math.max(2, Math.min(3, normalized)) : 1.5
    }
    const t2 = clampedT * clampedT
    const t3 = t2 * clampedT
    const eased = t3 * (s0 - 2) + t2 * (3 - 2 * s0) + clampedT * s0
    return start + delta * eased
}

export function pageTurnDirectionForSpine(bookDirection) {
    return bookDirection === 'rtl' ? 'rtl' : 'ltr'
}

// The unchanged Instant wheel path in paginator.js retains this historical sign.
export const horizontalWheelPageDelta = deltaX => -deltaX

export function wheelPageDistance(x, y, mode, width) {
    const horizontal = Math.abs(x) >= Math.abs(y)
    const delta = horizontal ? horizontalWheelPageDelta(x) : y
    return delta * (mode === 1 ? 16 : mode === 2 ? width : 1)
}

function scrollRangeIsNegative(style, horizontal) {
    const vertical = style.writingMode !== 'horizontal-tb'
    const inline = horizontal !== vertical
    const rtl = style.direction === 'rtl'
    let negative = inline
        ? rtl !== (style.writingMode === 'sideways-lr')
        : vertical && style.writingMode.endsWith('-rl')

    if (style.display === 'flex' || style.display === 'inline-flex') {
        const mainAxis = inline === style.flexDirection.startsWith('row')
        const reversed = mainAxis
            ? style.flexDirection.endsWith('-reverse')
            : style.flexWrap === 'wrap-reverse'
        if (reversed) negative = !negative
    }
    return negative
}

function nestedScrollOwnsInput(path, doc, deltaX, deltaY) {
    if (!doc?.defaultView) return false
    const horizontal = Math.abs(deltaX) >= Math.abs(deltaY)
    const delta = horizontal ? deltaX : deltaY
    for (const element of path) {
        if (element.nodeType !== 1 || element.ownerDocument !== doc
            || element === doc.body || element === doc.documentElement) continue
        const style = doc.defaultView.getComputedStyle(element)
        const overflow = horizontal ? style.overflowX : style.overflowY
        const scrollable = overflow === 'auto' || overflow === 'scroll' || overflow === 'overlay'
        if (!scrollable && overflow !== 'hidden') continue
        // Hidden scroll containers and containers without remaining range can
        // still require scrolling to stop at their boundary.
        const boundary = horizontal ? style.overscrollBehaviorX : style.overscrollBehaviorY
        if (boundary === 'contain' || boundary === 'none') return true
        if (!scrollable) continue
        const extent = horizontal ? element.scrollWidth - element.clientWidth : element.scrollHeight - element.clientHeight
        if (!(extent > 0)) continue
        const offset = horizontal ? element.scrollLeft : element.scrollTop
        const negative = scrollRangeIsNegative(style, horizontal)
        const min = negative ? -extent : 0
        const max = negative ? 0 : extent
        if (delta < 0 ? offset > min : offset < max) return true
    }
    return false
}

// This listener follows the claimed press, including a release after loss of
// capture, resize or a style change. A keyboard/assistive click has detail 0.
function guardDragClick(pointer, env) {
    const events = new AbortController()
    const options = { capture: true, signal: events.signal }
    let timer
    let released = false
    let legacyRelease
    const dispose = () => {
        env.clearTimeout(timer)
        events.abort()
    }
    const expireAfter = ms => {
        if (events.signal.aborted) return
        env.clearTimeout(timer)
        timer = env.setTimeout(dispose, ms)
    }
    const pointerDown = event => {
        if (event.pointerId === pointer.id) dispose()
        else legacyRelease = null
    }
    const pointerEnd = event => {
        legacyRelease = null
        if (event.pointerId !== pointer.id) return
        released = true
        legacyRelease = { target: event.target, x: event.clientX, y: event.clientY }
        expireAfter(500)
    }
    const click = event => {
        if (!released || !(event.detail > 0)) return
        // Older WebKit delivers MouseEvent rather than PointerEvent. Use the
        // release target and point only if no newer press or release intervened.
        const matches = Number.isInteger(event.pointerId) && event.pointerId >= 0
            ? event.pointerId === pointer.id
            : legacyRelease?.target === event.target
                && Math.abs(event.clientX - legacyRelease.x) <= 1
                && Math.abs(event.clientY - legacyRelease.y) <= 1
        if (!matches) return
        dispose()
        event.preventDefault()
        event.stopImmediatePropagation()
    }
    for (const doc of new Set([env.document, pointer.target?.ownerDocument ?? env.document])) {
        doc.addEventListener('pointerdown', pointerDown, options)
        doc.addEventListener('pointerup', pointerEnd, options)
        doc.addEventListener('pointercancel', pointerEnd, options)
        doc.addEventListener('click', click, options)
    }
    return () => {
        // A cancelled visual turn can still receive the physical release. Bound
        // the wait if the pointer leaves the WebView or the reader is destroyed.
        if (!released) expireAfter(5000)
    }
}

// Preparation only paints; the renderer's existing navigation transaction owns
// the eventual commit. Every pending callback is fenced by this generation.
export class LayeredPageTurnController {
    constructor(renderer, environment = globalThis) {
        this.renderer = renderer
        this.env = environment
        this.lifetime = new AbortController()
        this.generation = 0
        this.progress = 0
        this.direction = 1
        this.bind(renderer, this.lifetime.signal)
        this.sideNavs = new Set(this.env.document?.querySelectorAll?.('.side-nav') ?? [])
        for (const nav of this.sideNavs) this.bind(nav, this.lifetime.signal)
        renderer.addEventListener('document-committed', () => this.bindDocument(), { signal: this.lifetime.signal })
        // An unclaimed mouse press has no capture. Its release can land on
        // surrounding chrome instead of either reader input surface.
        const releaseUnclaimedPointer = event => {
            if (this.pointer?.id === event.pointerId && !this.pointer.claimed) this.releasePointer()
        }
        for (const type of ['pointerup', 'pointercancel']) {
            this.env.document.addEventListener(type, releaseUnclaimedPointer,
                { signal: this.lifetime.signal, capture: true })
        }
        this.env.addEventListener('blur', () => this.cancel(), { signal: this.lifetime.signal })
        this.env.addEventListener('resize', () => this.cancel(), { signal: this.lifetime.signal })
        this.env.document.addEventListener('visibilitychange', () => {
            if (this.env.document.hidden) this.cancel()
        }, { signal: this.lifetime.signal })
        this.bindDocument()
    }

    get active() { return !!(this.pending || this.prepared || this.committing) }
    width() { return Math.max(1, this.renderer.getBoundingClientRect().width) }
    selected() { return !!this.renderer.getContents()[0]?.doc?.getSelection()?.toString() }
    inputControl(target) {
        if (this.sideNavs.size) {
            const nav = target?.closest?.('.side-nav')
            if (nav && this.sideNavs.has(nav)) return false
        }
        return !!target?.closest?.('button, input, textarea, select, [contenteditable], video, audio')
    }
    capturePointer(target, pointerId) {
        // A pointer can be cancelled between event delivery and capture.
        try { target.setPointerCapture?.(pointerId) } catch (_error) {}
    }
    releasePointer() {
        const pointer = this.pointer
        // Clear ownership first: releasing capture can deliver a loss event.
        this.pointer = undefined
        pointer?.awaitDragRelease?.()
        try {
            if (pointer?.target?.hasPointerCapture?.(pointer.id)) {
                pointer.target.releasePointerCapture(pointer.id)
            }
        } catch (_error) {}
    }
    point(event) {
        const frame = event.target?.ownerDocument?.defaultView?.frameElement
        const rect = frame?.getBoundingClientRect()
        return { x: event.clientX + (rect?.left ?? 0), y: event.clientY + (rect?.top ?? 0) }
    }
    pointerProgress(pointer, event) {
        const reading = pointer.reading ?? this.renderer.pageTurnDirection
        const width = pointer.dragWidth ?? this.width()
        const sign = reading === 'rtl' ? 1 : -1
        return pointer.base + sign * (this.point(event).x - pointer.x) / width
    }
    recordDragSample(pointer, signed, timeStamp) {
        if (!Number.isFinite(signed) || !Number.isFinite(timeStamp)) return
        const samples = pointer.samples ?? (pointer.samples = [])
        samples.push({ signed, time: timeStamp })
        const cutoff = timeStamp - FLICK_SAMPLE_WINDOW_MS
        while (samples.length > 2 && samples[0].time < cutoff) samples.shift()
    }
    releaseVelocity(pointer, releaseTime) {
        const samples = pointer.samples
        if (!samples || samples.length < 2 || !Number.isFinite(releaseTime)) return 0
        const latest = samples.at(-1)
        if (releaseTime - latest.time > FLICK_MAX_PAUSE_MS) return 0
        const cutoff = releaseTime - FLICK_SAMPLE_WINDOW_MS
        const trailingSign = Math.sign(latest.signed - samples[samples.length - 2].signed)
        let startIdx = samples.length - 2
        while (startIdx > 0 && samples[startIdx - 1].time >= cutoff) {
            const stepSign = Math.sign(samples[startIdx].signed - samples[startIdx - 1].signed)
            // Stop at a direction reversal so a forward drag followed by a
            // reverse flick does not average out the reversal.
            if (trailingSign !== 0 && stepSign !== 0 && stepSign !== trailingSign) break
            startIdx--
        }
        const earliest = samples[startIdx]
        const dt = latest.time - earliest.time
        if (dt < FLICK_MIN_DT_MS || dt > FLICK_SAMPLE_WINDOW_MS * 2) return 0
        const deltaProgress = (latest.signed - earliest.signed) * this.direction
        return deltaProgress / dt
    }
    claimDrag(pointer, point, timeStamp) {
        if (pointer.claimed) return true
        const dx = point.x - pointer.x
        const dy = point.y - pointer.y
        if (Math.hypot(dx, dy) < 8) return false
        if (timeStamp - pointer.time > MAX_TOUCH_CLAIM_DELAY_MS || Math.abs(dy) >= Math.abs(dx) || this.selected()) {
            this.pointer = undefined
            return false
        }
        // A finger moves in the opposite direction to the content scroll offset.
        // Once the chapter owns a pan, leave it there through release.
        if (pointer.scrollPath && nestedScrollOwnsInput(pointer.scrollPath, pointer.surface, -dx, -dy)) {
            this.pointer = undefined
            return false
        }
        if (this.committing || this.renderer.navigationInFlight) {
            this.releasePointer()
            return false
        }
        // A fresh tap must still be able to activate its page control. Only
        // interrupt the painted pose when movement establishes a drag.
        pointer.base = this.direction * this.progress
        pointer.dragWidth = this.width()
        pointer.reading = this.renderer.pageTurnDirection
        // Only seed from pointerdown when movement began immediately; a rested
        // thumb starts velocity tracking from its first real move sample.
        pointer.samples = timeStamp - pointer.time <= FLICK_SAMPLE_WINDOW_MS
            ? [{ signed: pointer.base, time: pointer.time }]
            : []
        this.interrupt()
        pointer.claimed = true
        pointer.awaitDragRelease = guardDragClick(pointer, this.env)
        this.capturePointer(pointer.target, pointer.id)
        return true
    }
    traceTouchDragEnd(pointer, terminal, commitRequested = false) {
        if (pointer.type === 'touch' && pointer.claimed && this.env.__manabiTimelineTraceAll === true) {
            this.env.__manabiTimelineMark?.('slideDrag.end', { terminal, progress: this.progress, commitRequested })
        }
    }
    settle(commit, velocity = 0) {
        // Pointer/wheel listeners have no caller to receive a navigation error.
        // finish publishes it; explicit turn() callers also receive rejection.
        void this.finish(commit, {}, velocity).catch(() => {})
    }
    bindDocument() {
        const previousDoc = this.boundDocument
        const doc = this.renderer.getContents()[0]?.doc
        if (doc === previousDoc) return
        this.documentEvents?.abort()
        this.documentEvents = new AbortController()
        if (previousDoc !== doc && this.pointer?.surface === previousDoc) this.releasePointer()
        this.boundDocument = doc
        if (doc) {
            const previous = doc.documentElement.style.touchAction
            doc.documentElement.style.touchAction = 'pan-y pinch-zoom'
            this.documentEvents.signal.addEventListener('abort', () => {
                doc.documentElement.style.touchAction = previous
            }, { once: true })
            this.bind(doc, this.documentEvents.signal)
        }
    }
    bind(target, signal) {
        target.addEventListener('pointerdown', event => {
            const pointer = this.pointer
            if (pointer) {
                // Ignore unrelated presses while another input owns the
                // gesture. Only a second touch interrupts an owned touch drag.
                if (pointer.type === 'touch' && event.pointerType === 'touch'
                    && !event.isPrimary && pointer.id !== event.pointerId) this.cancel()
                return
            }
            if (!event.isPrimary) return
            if (event.button !== 0 || this.explicitTurn || this.committing || this.renderer.scrolled || this.renderer.navigationInFlight
                || this.inputControl(event.target) || this.selected()
                || (this.env.visualViewport?.scale ?? 1) > 1) return
            // Mouse text drags remain native; margins can turn the page.
            if (event.pointerType === 'mouse' && target.nodeType === 9) return
            const point = this.point(event)
            this.pointer = { id: event.pointerId, ...point, time: event.timeStamp,
                claimed: false, target: event.target, type: event.pointerType, surface: target,
                scrollPath: event.pointerType === 'touch' && target.nodeType === 9 ? event.composedPath() : null }
        }, { signal })
        target.addEventListener('pointermove', event => {
            const pointer = this.pointer
            if (!pointer || pointer.id !== event.pointerId
                || !this.claimDrag(pointer, this.point(event), event.timeStamp)) return
            event.preventDefault()
            const signed = this.pointerProgress(pointer, event)
            this.recordDragSample(pointer, signed, event.timeStamp)
            this.move(signed)
        }, { signal, passive: false })
        target.addEventListener('pointerup', event => {
            const pointer = this.pointer
            if (!pointer || pointer.id !== event.pointerId) return
            this.releasePointer()
            if (pointer.claimed) {
                // A final coalesced movement need not arrive as pointermove.
                // Ignore sub-2px lift-off jitter so a paused finger does not
                // defeat the pause guard.
                const signed = this.pointerProgress(pointer, event)
                const lastSample = pointer.samples?.at(-1)
                if (!lastSample || Math.abs(signed - lastSample.signed) > 0.005) {
                    this.recordDragSample(pointer, signed, event.timeStamp)
                }
                this.move(signed)
                const velocity = this.releaseVelocity(pointer, event.timeStamp)
                const commit = shouldCommitSlideDrag({ progress: this.progress, velocity })
                this.traceTouchDragEnd(pointer, event.type, commit)
                this.settle(commit, velocity)
            }
        }, { signal })
        const cancelOwnedPointer = event => {
            const pointer = this.pointer
            if (pointer?.id !== event.pointerId) return
            this.traceTouchDragEnd(pointer, event.type)
            this.cancel()
        }
        target.addEventListener('pointercancel', cancelOwnedPointer, { signal })
        target.addEventListener('lostpointercapture', event => {
            const pointer = this.pointer
            // Touch implicitly captures the actual paper node. Claiming it on
            // the retargeted shadow host then emits loss from that old node.
            // Keep the drag if our current target still owns the capture.
            if (pointer?.id === event.pointerId
                && !pointer.target.hasPointerCapture?.(pointer.id)) cancelOwnedPointer(event)
        }, { signal })
        let touchIdentifier
        target.addEventListener('touchstart', event => {
            touchIdentifier = event.touches.length === 1 ? event.touches[0].identifier : undefined
            if (event.touches.length > 1 && this.pointer?.type === 'touch') this.cancel()
        }, { signal, passive: true })
        target.addEventListener('touchmove', event => {
            const pointer = this.pointer
            const touch = event.touches[0]
            if (!event.cancelable || touchIdentifier === undefined || event.touches.length !== 1
                || touch.identifier !== touchIdentifier || pointer?.type !== 'touch'
                || pointer.surface !== target || this.renderer.scrolled) return
            // WebKit can start the outer scroll view despite touch-action and
            // pointermove cancellation. Use the same axis lock here because a
            // touchmove can arrive before its corresponding pointermove.
            if (this.claimDrag(pointer, this.point(touch), event.timeStamp)) event.preventDefault()
        }, { signal, passive: false })
        const clearTouch = event => {
            if (event.touches.length === 0) touchIdentifier = undefined
        }
        target.addEventListener('touchend', clearTouch, { signal, passive: true })
        target.addEventListener('touchcancel', clearTouch, { signal, passive: true })
        target.addEventListener('wheel', event => {
            if (event.ctrlKey || event.metaKey || event.defaultPrevented || this.inputControl(event.target)
                || this.selected() || this.pointer || this.explicitTurn || this.committing
                || this.renderer.scrolled || this.renderer.navigationInFlight
                || (this.env.visualViewport?.scale ?? 1) > 1) return
            const delta = wheelPageDistance(event.deltaX, event.deltaY, event.deltaMode, this.width())
            if (!Number.isFinite(delta) || delta === 0) return
            if (nestedScrollOwnsInput(event.composedPath(), this.renderer.getContents()[0]?.doc,
                event.deltaX, event.deltaY)) return
            event.preventDefault()
            this.interrupt()
            this.move(this.direction * this.progress + delta / this.width())
            this.env.clearTimeout(this.wheelTimer)
            this.wheelTimer = this.env.setTimeout(() => this.settle(this.progress >= 0.5), 180)
        }, { signal, passive: false })
    }
    move(signed) {
        const direction = signed < 0 ? -1 : 1
        if (direction !== this.direction) this.resetTurn()
        this.direction = direction
        this.progress = Math.min(1, Math.abs(signed))
        if (!this.pending && !this.prepared) {
            const syncTurn = this.renderer.preparePageTurnSync?.(direction)
            if (syncTurn) {
                this.prepared = syncTurn
            } else {
                const generation = this.generation
                this.pending = Promise.resolve(this.renderer.preparePageTurn(direction)).then(turn => {
                    if (generation !== this.generation) { turn?.cancel(); return null }
                    this.prepared = turn
                    turn?.update(this.progress)
                    return turn
                }).catch(error => {
                    if (generation === this.generation) {
                        this.cancel()
                        this.renderer.dispatchEvent(new CustomEvent('pageturnerror', { detail: error }))
                    }
                    return null
                })
            }
        }
        if (this.prepared) this.prepared.update(this.progress)
        else if (this.pending) this.renderer.paintPendingPageTurn?.(direction, this.progress)
    }
    interrupt() {
        this.env.cancelAnimationFrame(this.frame)
        this.env.clearTimeout(this.wheelTimer)
        this.animation = (this.animation ?? 0) + 1
        this.settling = false
        this.resolvePendingFinish?.(null)
        this.resolvePendingFinish = null
        // Once the renderer starts its transaction, cancelling the visual
        // preview cannot change that transaction's eventual movement receipt.
        if (!this.committing) this.resolveFinish?.(false)
        this.resolveFinish = null
    }
    async turn(direction, options = {}, direct) {
        // Once navigation has begun, the renderer owns duplicate suppression,
        // queueing and the receipt. During explicit preparation, keep the
        // originating command and its options together.
        if ((this.committing || this.renderer.navigationInFlight) && direct) return direct()
        if (this.explicitTurn || this.committing) return { ignored: true, reason: 'pageTurnInFlight' }
        if (this.active || this.pointer) this.cancel()
        // Explicit reduced-motion turns need no paint copy. A hidden viewer
        // also cannot rely on requestAnimationFrame to commit navigation.
        if (direct && (this.env.document.hidden || this.env.matchMedia('(prefers-reduced-motion: reduce)').matches)) {
            return direct()
        }
        // Lookup boundary turns retain the selection until movement is proven.
        this.explicitTurn = true
        try {
            this.move(direction * 0.001)
            return await this.finish(true, options)
        } finally { this.explicitTurn = false }
    }
    async finish(commit, options = {}, velocity = 0) {
        if (this.settling || this.committing) return false
        this.settling = true
        const generation = this.generation
        const animation = this.animation = (this.animation ?? 0) + 1
        this.env.clearTimeout(this.wheelTimer)
        const prepared = this.prepared ?? await Promise.race([
            this.pending,
            new Promise(resolve => { this.resolvePendingFinish = resolve }),
        ])
        if (generation !== this.generation || animation !== this.animation) return false
        this.resolvePendingFinish = null
        if (!prepared) { this.cancel(); return false }
        const start = this.progress
        const shouldCommit = commit && prepared.rubberBand !== true
        const end = shouldCommit ? 1 : 0
        const duration = settleDurationMs(start, end, velocity)
        const reduced = prepared.instant === true
            || (prepared.rubberBand === true && start <= 0.01)
            || this.env.matchMedia('(prefers-reduced-motion: reduce)').matches
        const started = this.env.performance.now()
        return new Promise((resolve, reject) => {
            this.resolveFinish = resolve
            const step = async now => {
                if (generation !== this.generation || animation !== this.animation) return
                let finished = false
                let commitStarted = false
                try {
                    const t = reduced || this.env.document.hidden ? 1 : Math.min(1, (now - started) / duration)
                    this.progress = settleProgress(t, start, end, velocity, duration)
                    if (prepared.update(this.progress) === false) {
                        finished = true
                        resolve(false)
                    } else if (t < 1) this.frame = this.env.requestAnimationFrame(step)
                    else {
                        finished = true
                        this.committing = commitStarted = shouldCommit
                        resolve(shouldCommit ? await prepared.commit(options) : false)
                    }
                } catch (error) {
                    finished = true
                    this.renderer.dispatchEvent(new CustomEvent('pageturnerror', { detail: error }))
                    // A commit may fail after movement. Preserve that error so
                    // the reader's normal transaction can classify the result.
                    if (commitStarted) reject(error)
                    else resolve(false)
                } finally {
                    if (finished) {
                        this.committing = false
                        if (generation === this.generation) this.resetTurn()
                    }
                }
            }
            this.frame = this.env.requestAnimationFrame(step)
        })
    }
    resetTurn() {
        this.generation += 1
        this.interrupt()
        this.renderer.cancelPageTurn(!this.committing)
        this.prepared = null
        this.pending = null
        this.progress = 0
    }
    cancel() { this.releasePointer(); this.resetTurn() }
    destroy() {
        this.cancel()
        this.lifetime.abort()
        this.documentEvents?.abort()
    }
}
