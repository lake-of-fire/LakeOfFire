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
export const SLIDE_PARALLAX_RATIO = 0.35
export const SLIDE_UNDER_SHADE_MAX = 0.35
export const SLIDE_OUTGOING_LIFT_MAX = 0.125
export const SLIDE_SPRING_OMEGA = 22.0
export const SLIDE_SPRING_SETTLE_EPSILON = 0.001
// Keep committed turns and cancelled drags in sync with EBookSlideGeometry.
const COMMIT_SPRING_OMEGA = 12.5
const COMMIT_SPRING_EPSILON = 0.005
const SLIDE_SPRING_MAX_DURATION_SEC = 0.65
const FLICK_SAMPLE_WINDOW_MS = 100
const FLICK_MIN_DT_MS = 8
const FLICK_MAX_PAUSE_MS = 90
const MAX_TOUCH_CLAIM_DELAY_MS = 650

export function isLookupPopoverPresented(env = globalThis) {
    const body = env?.document?.body
    return body?.getAttribute?.('data-mnb-ebook-lookup-presented') === 'true'
        || body?.dataset?.mnbEbookLookupPresented === 'true'
        || body?.getAttribute?.('data-mnb-lookup-popover-presented') === 'true'
        || body?.dataset?.mnbLookupPopoverPresented === 'true'
}

export function parseCSSColorLuma(css) {
    if (typeof css !== 'string') return null
    const raw = css.trim().toLowerCase()
    if (!raw || raw === 'transparent' || raw === 'clear') return null
    let r = null, g = null, b = null, a = 1
    if (raw.startsWith('#')) {
        const hex = raw.slice(1)
        if (/^[0-9a-f]{3}$/.test(hex) || /^[0-9a-f]{4}$/.test(hex)) {
            r = parseInt(hex[0] + hex[0], 16) / 255
            g = parseInt(hex[1] + hex[1], 16) / 255
            b = parseInt(hex[2] + hex[2], 16) / 255
            if (hex.length === 4) a = parseInt(hex[3] + hex[3], 16) / 255
        } else if (/^[0-9a-f]{6}$/.test(hex) || /^[0-9a-f]{8}$/.test(hex)) {
            r = parseInt(hex.slice(0, 2), 16) / 255
            g = parseInt(hex.slice(2, 4), 16) / 255
            b = parseInt(hex.slice(4, 6), 16) / 255
            if (hex.length === 8) a = parseInt(hex.slice(6, 8), 16) / 255
        }
    } else if (raw.startsWith('rgb(') || raw.startsWith('rgba(')) {
        const inner = raw.slice(raw.indexOf('(') + 1, raw.lastIndexOf(')'))
        const parts = inner.replace(/\//g, ' ').split(/[\s,]+/).filter(Boolean)
        if (parts.length >= 3) {
            const parseChan = s => s.endsWith('%') ? parseFloat(s) / 100 : parseFloat(s) / 255
            r = parseChan(parts[0])
            g = parseChan(parts[1])
            b = parseChan(parts[2])
            if (parts.length >= 4) {
                a = parts[3].endsWith('%') ? parseFloat(parts[3]) / 100 : parseFloat(parts[3])
            }
        }
    } else if (raw.startsWith('color(') && raw.endsWith(')')) {
        const inner = raw.slice(6, -1).trim()
        const slashParts = inner.split('/')
        const tokens = slashParts[0].trim().split(/\s+/).filter(Boolean)
        if (tokens.length >= 4 && (tokens[0] === 'srgb' || tokens[0] === 'display-p3')) {
            const parseUnit = s => s.endsWith('%') ? parseFloat(s) / 100 : parseFloat(s)
            r = parseUnit(tokens[1])
            g = parseUnit(tokens[2])
            b = parseUnit(tokens[3])
            if (slashParts.length > 1) {
                const alphaStr = slashParts[1].trim()
                a = alphaStr.endsWith('%') ? parseFloat(alphaStr) / 100 : parseFloat(alphaStr)
            }
        }
    }
    if (!Number.isFinite(r) || !Number.isFinite(g) || !Number.isFinite(b) || !Number.isFinite(a) || a <= 0.01) {
        return null
    }
    const cr = Math.max(0, Math.min(1, r))
    const cg = Math.max(0, Math.min(1, g))
    const cb = Math.max(0, Math.min(1, b))
    return 0.2126 * cr + 0.7152 * cg + 0.0722 * cb
}

export function paperLiftStrength(luma) {
    if (!Number.isFinite(luma)) return 0
    if (luma <= 0.06) return SLIDE_OUTGOING_LIFT_MAX
    if (luma >= 0.22) return 0
    return SLIDE_OUTGOING_LIFT_MAX * ((0.22 - luma) / (0.22 - 0.06))
}

export function isNearBlackPaperLuma(luma) {
    return Number.isFinite(luma) && luma < 0.08
}

export function slideGeometry(value, turn, reading, width, paperLiftMax = 0) {
    const progress = Number.isFinite(value) ? Math.max(0, Math.min(1, value)) : 0
    const extent = Number.isFinite(width) ? Math.max(0, width) : 0
    const sign = reading === 'rtl' ? 1 : -1
    const liftMax = Number.isFinite(paperLiftMax)
        ? Math.max(0, Math.min(SLIDE_OUTGOING_LIFT_MAX, paperLiftMax))
        : 0
    return {
        progress,
        currentX: sign * extent * (turn === 1 ? progress : -SLIDE_PARALLAX_RATIO * progress),
        neighborX: sign * extent * (turn === 1 ? -SLIDE_PARALLAX_RATIO * (1 - progress) : 1 - progress),
        currentShade: turn === -1 ? SLIDE_UNDER_SHADE_MAX * progress : 0,
        neighborShade: turn === 1 ? SLIDE_UNDER_SHADE_MAX * (1 - progress) : 0,
        currentLift: liftMax * progress,
        neighborLift: 0,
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

function clampedSpringInitialVelocitySec(delta, velocityPerMs, omega) {
    if (!Number.isFinite(delta) || delta === 0) return 0
    if (velocityPerMs === null || velocityPerMs === undefined || !Number.isFinite(velocityPerMs)) return 0
    const v0 = velocityPerMs * 1000
    const limit = omega * delta
    return delta > 0
        ? Math.max(0, Math.min(limit, v0))
        : Math.max(limit, Math.min(0, v0))
}

export function settleDurationMs(start, end, velocity = 0) {
    const delta = Number.isFinite(start) && Number.isFinite(end) ? end - start : 1
    const absDelta = Math.min(1, Math.abs(delta))
    const omega = end === 1 ? COMMIT_SPRING_OMEGA : SLIDE_SPRING_OMEGA
    const epsilon = end === 1 ? COMMIT_SPRING_EPSILON : SLIDE_SPRING_SETTLE_EPSILON
    if (absDelta <= epsilon) return 0
    const absV0 = Math.abs(clampedSpringInitialVelocitySec(delta, velocity, omega))
    const remaining = seconds => (absDelta + (omega * absDelta - absV0) * seconds) * Math.exp(-omega * seconds)
    let lo = 0
    let hi = SLIDE_SPRING_MAX_DURATION_SEC
    if (remaining(hi) > epsilon) {
        return Math.round(hi * 1000)
    }
    for (let i = 0; i < 20; i += 1) {
        const mid = 0.5 * (lo + hi)
        if (remaining(mid) > epsilon) {
            lo = mid
        } else {
            hi = mid
        }
    }
    return Math.round(hi * 1000)
}

export function settleProgress(t, start, end, velocity = null, duration = null) {
    const clampedT = Number.isFinite(t) ? Math.max(0, Math.min(1, t)) : 1
    if (clampedT <= 0) return start
    if (clampedT >= 1 || start === end) return end
    const delta = end - start
    const durationMs = Number.isFinite(duration) && duration > 0
        ? duration
        : settleDurationMs(start, end, velocity)
    if (durationMs <= 0) return end
    const totalSec = durationMs / 1000
    const omega = end === 1 ? COMMIT_SPRING_OMEGA : SLIDE_SPRING_OMEGA
    const v0 = clampedSpringInitialVelocitySec(delta, velocity, omega)
    const coeffB = omega * delta - v0
    const evalRaw = tau => end - (delta + coeffB * tau) * Math.exp(-omega * tau)
    const endRaw = evalRaw(totalSec)
    const span = endRaw - start
    if (Math.abs(span) <= 1e-12) return end
    const raw = evalRaw(clampedT * totalSec)
    const normalized = (raw - start) / span
    return start + delta * Math.max(0, Math.min(1, normalized))
}

export function pageTurnDirectionForSpine(bookDirection) {
    return bookDirection === 'rtl' ? 'rtl' : 'ltr'
}

// The Instant wheel path in paginator.js uses this historical horizontal sign.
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

const SCROLL_TOWARD_MIN = 1
const SCROLL_TOWARD_MAX = 2

function nestedScrollOwnership(path, doc, horizontal, directions) {
    if (!path || !doc?.defaultView) return 0
    let owned = 0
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
        if (boundary === 'contain' || boundary === 'none') return directions
        if (!scrollable) continue
        const extent = horizontal ? element.scrollWidth - element.clientWidth : element.scrollHeight - element.clientHeight
        if (!(extent > 0)) continue
        const offset = horizontal ? element.scrollLeft : element.scrollTop
        const negative = scrollRangeIsNegative(style, horizontal)
        const min = negative ? -extent : 0
        const max = negative ? 0 : extent
        if (offset > min) owned |= SCROLL_TOWARD_MIN
        if (offset < max) owned |= SCROLL_TOWARD_MAX
        if ((owned & directions) === directions) return directions
    }
    return owned & directions
}

export function nestedScrollOwnsInput(path, doc, deltaX, deltaY) {
    const horizontal = Math.abs(deltaX) >= Math.abs(deltaY)
    const delta = horizontal ? deltaX : deltaY
    return nestedScrollOwnership(path, doc, horizontal, delta < 0 ? SCROLL_TOWARD_MIN : SCROLL_TOWARD_MAX) !== 0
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
    #nativeOnlyPointer
    #primaryTouchDownEvents = new WeakSet()
    #nativeCommitDepth = 0
    #pendingSlideInput = null

    // A speculative peek temporarily changes page geometry. Hold commands
    // until both the peek and any enclosing native commit have released it.
    get #slideInputHeld() {
        return this.#nativeCommitDepth > 0 || this.renderer.snapshotPeekActive === true
    }
    get pendingSlideInput() {
        if (!this.#slideInputHeld) return null
        if (!this.#pendingSlideInput) {
            let resolve
            const ready = new Promise(done => { resolve = done })
            this.#pendingSlideInput = { ready, resolve }
        }
        return this.#pendingSlideInput.ready
    }
    #releaseSlideInput(ready) {
        const pending = this.#pendingSlideInput
        this.#pendingSlideInput = null
        pending?.resolve(ready)
    }

    // The renderer can end a peek before its new page is committed. Keep
    // input queued until the new metrics and navigation state are available.
    beginNativeSlideCommit() {
        this.#nativeCommitDepth++
        return () => {
            this.#nativeCommitDepth--
            if (!this.lifetime.signal.aborted) this.#resumeDeferredSwipeAfterTurn()
        }
    }
    get #blocksSwipe() {
        return this.#slideInputHeld || this.renderer.navigationInFlight
    }

    constructor(renderer, environment = globalThis) {
        this.renderer = renderer
        this.env = environment
        this.lifetime = new AbortController()
        this.generation = 0
        this.progress = 0
        this.direction = 1
        this._phase = 'idle'
        this.bind(renderer, this.lifetime.signal)
        this.sideNavs = new Set(this.env.document?.querySelectorAll?.('.side-nav') ?? [])
        for (const nav of this.sideNavs) this.bind(nav, this.lifetime.signal)
        renderer.addEventListener('document-committed', () => this.bindDocument(), { signal: this.lifetime.signal })
        renderer.addEventListener('snapshotpeekend', () => {
            if (this.pointer) {
                this.pointer.frameRectNeedsRefresh = true
            }
            this.#resumeDeferredSwipeAfterTurn()
        }, { signal: this.lifetime.signal })
        renderer.addEventListener('relocate', () => {
            if (this.pointer) {
                this.pointer.frameRectNeedsRefresh = true
            }
        }, { signal: this.lifetime.signal })
        // An unclaimed mouse press has no capture. Its release can land on
        // surrounding chrome instead of either reader input surface.
        const releaseUnclaimedPointer = event => {
            this.#endNativeOnlyPointer(event)
            if (this.pointer?.id === event.pointerId && !this.pointer.claimed) {
                if (event.type === 'pointerup') {
                    this.#maybeQueueDeferredFlick(this.pointer, event)
                }
                this.releasePointer(event.type === 'pointercancel')
            }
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
    #reportNativeTouchTarget(pointer, event) {
        if (pointer.type !== 'touch' || !event.isTrusted || !this.renderer.hasNativeSlideBridge) return
        const { scrollPath, surface, startEpochMs, x, y } = pointer
        const owned = nestedScrollOwnership(scrollPath, surface, true, SCROLL_TOWARD_MIN | SCROLL_TOWARD_MAX)
        const allowLeft = (owned & SCROLL_TOWARD_MAX) === 0
        const allowRight = (owned & SCROLL_TOWARD_MIN) === 0
        if (!allowLeft && !allowRight) return
        pointer.nativeTouchTarget = { startEpochMs, x, y }
        this.renderer.reportNativeSlideTouchTarget({ ...pointer.nativeTouchTarget, allowLeft, allowRight })
    }
    #revokeNativeTouchTarget(pointer) {
        if (!pointer?.nativeTouchTarget || pointer.suppressedByNativeChain) return
        this.renderer.reportNativeSlideTouchTarget({ ...pointer.nativeTouchTarget, allowLeft: false, allowRight: false })
        pointer.nativeTouchTarget = undefined
    }
    #releaseNativeOnlyPointer(cancelTouchTarget) {
        const pointer = this.#nativeOnlyPointer
        this.#nativeOnlyPointer = undefined
        if (cancelTouchTarget) this.#revokeNativeTouchTarget(pointer)
    }
    #endNativeOnlyPointer(event) {
        if (this.#nativeOnlyPointer?.id === event.pointerId) {
            this.#releaseNativeOnlyPointer(event.type !== 'pointerup')
        }
    }
    releasePointer(cancelTouchTarget = false) {
        const pointer = this.pointer
        // Clear ownership first: releasing capture can deliver a loss event.
        this.pointer = undefined
        if (cancelTouchTarget) this.#revokeNativeTouchTarget(pointer)
        pointer?.awaitDragRelease?.()
        try {
            if (pointer?.target?.hasPointerCapture?.(pointer.id)) {
                pointer.target.releasePointerCapture(pointer.id)
            }
        } catch (_error) {}
    }
    point(event, pointer = null) {
        const frame = event.target?.ownerDocument?.defaultView?.frameElement ?? null
        if (frame && pointer && pointer.frame === frame) {
            const translateX = Number(this.renderer?.currentSlideTopTranslateX) || 0
            // An already claimed drag can start a native neighbor peek.
            // Its iframe then scrolls under a stationary finger. Use the
            // current origin through the first event after restoration.
            if (this.renderer.snapshotPeekActive) pointer.frameRectNeedsRefresh = true
            if (pointer.frameRectNeedsRefresh) {
                const rect = frame.getBoundingClientRect()
                const scrollStillChanging = this.committing
                    || this.settlingCommit
                    || this.#blocksSwipe
                if (!scrollStillChanging) {
                    pointer.frameLeft0 = (rect?.left ?? 0) - translateX
                    pointer.frameTop0 = rect?.top ?? 0
                    pointer.frameRectNeedsRefresh = false
                }
                return { x: event.clientX + (rect?.left ?? 0), y: event.clientY + (rect?.top ?? 0) }
            }
            return { x: event.clientX + pointer.frameLeft0 + translateX, y: event.clientY + pointer.frameTop0 }
        }
        const rect = frame?.getBoundingClientRect()
        return { x: event.clientX + (rect?.left ?? 0), y: event.clientY + (rect?.top ?? 0) }
    }
    pointerProgress(pointer, point) {
        const reading = pointer.reading ?? this.renderer.pageTurnDirection
        const width = pointer.dragWidth ?? this.width()
        const sign = reading === 'rtl' ? 1 : -1
        return pointer.base + sign * (point.x - pointer.x) / width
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
    cancelGestureForLookup() {
        // Explicit lookup boundary commands retain the selection until relocation.
        this.#discardQueuedFlick()
        if (this.pointer && !this.pointer.claimed) this.releasePointer(true)
        if (!this.explicitTurn && !this.committing && (this.active || this.pointer?.claimed)) {
            this.cancel()
        }
    }
    claimDrag(pointer, point, timeStamp) {
        if (pointer.suppressedByNativeChain) return false
        if (isLookupPopoverPresented(this.env)) {
            this.cancelGestureForLookup()
            return false
        }
        if (pointer.claimed) return true
        const dx = point.x - pointer.x
        const dy = point.y - pointer.y
        if (Math.hypot(dx, dy) < 4) return false
        // A finger moves in the opposite direction to the content scroll offset.
        // Respect the chapter's pan even when a page turn is settling.
        if (pointer.scrollPath && nestedScrollOwnsInput(pointer.scrollPath, pointer.surface, -dx, -dy)) {
            pointer.deferredCommit = false
            this.releasePointer(true)
            return false
        }
        const blockedByCommit = this.committing
            || this.#blocksSwipe
        const blockedByNativeCommitSettle = this.prepared?.nativeManaged === true
            && this.settling
            && this.settlingCommit
        if (blockedByCommit || blockedByNativeCommitSettle) {
            if (Math.abs(dy) >= Math.abs(dx) || this.selected()) {
                pointer.deferredCommit = false
                this.releasePointer(true)
                return false
            }
            if (blockedByNativeCommitSettle) {
                // Native settle is committing: preempt animation if still running and
                // defer claiming until the commit finishes instead of cancelling it.
                this.preemptSettleNow?.()
            }
            // Keep pointer.x/y anchored and mark deferredCommit so touchmove/pointermove
            // still call preventDefault() (preventing iOS WebKit from stealing the touch
            // via pointercancel) and finish() can immediately claim or replay a fast flick.
            pointer.deferredCommit = true
            pointer.frameRectNeedsRefresh = true
            pointer.lastPoint = point
            pointer.lastTime = timeStamp
            pointer.time = timeStamp
            return false
        }
        if (timeStamp - pointer.time > MAX_TOUCH_CLAIM_DELAY_MS || Math.abs(dy) >= Math.abs(dx) || this.selected()) {
            pointer.deferredCommit = false
            this.releasePointer(true)
            return false
        }
        // A fresh tap must still be able to activate its page control. Only
        // interrupt the painted pose when movement establishes a drag.
        if (this.prepared?.nativeManaged === true && this.settling) {
            // Native settle is bouncing back to 0 without streaming progress back to JS;
            // reset the stale native turn so a rapid reversal starts cleanly from 0.
            this.interrupt()
            this.resetTurn()
            pointer.base = 0
        } else {
            pointer.base = this.direction * this.progress
            this.interrupt()
        }
        pointer.dragWidth = this.width()
        pointer.reading = this.renderer.pageTurnDirection
        // Only seed from pointerdown when movement began immediately; a rested
        // thumb starts velocity tracking from its first real move sample.
        pointer.samples = timeStamp - pointer.time <= FLICK_SAMPLE_WINDOW_MS
            ? [{ signed: pointer.base, time: pointer.time }]
            : []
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
    settle(commit, velocity = 0, options = {}) {
        // Pointer/wheel listeners have no caller to receive a navigation error.
        // finish publishes it; explicit turn() callers also receive rejection.
        void this.finish(commit, options, velocity).catch(() => {})
    }
    bindDocument() {
        const previousDoc = this.boundDocument
        const doc = this.renderer.getContents()[0]?.doc
        if (doc === previousDoc) return
        this.documentEvents?.abort()
        this.documentEvents = new AbortController()
        if (previousDoc && previousDoc !== doc && this.pointer?.surface === previousDoc) {
            if (this.pointer.claimed) this.cancel()
            else this.releasePointer(true)
        }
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
    bindEndcap(element) {
        const previousEndcap = this.boundEndcap
        if (element === previousEndcap) return
        this.endcapEvents?.abort()
        if (previousEndcap && previousEndcap !== element && this.pointer?.surface === previousEndcap) {
            if (this.pointer.claimed) this.cancel()
            else this.releasePointer(true)
        }
        this.boundEndcap = element
        if (!element) return
        const events = this.endcapEvents = new AbortController()
        this.lifetime.signal.addEventListener('abort', () => events.abort(), { once: true, signal: events.signal })
        if (element.style) {
            const previousTouchAction = element.style.touchAction
            element.style.touchAction = 'pan-y pinch-zoom'
            events.signal.addEventListener('abort', () => {
                element.style.touchAction = previousTouchAction
            }, { once: true })
        }
        this.bind(element, events.signal)
    }
    bind(target, signal) {
        signal.addEventListener('abort', () => {
            if (this.#nativeOnlyPointer?.surface === target) this.#releaseNativeOnlyPointer(true)
        }, { once: true })
        target.addEventListener('pointerdown', event => {
            const pointer = this.pointer
            const trustedPrimaryTouch = event.isTrusted && event.isPrimary && event.pointerType === 'touch'
            if (trustedPrimaryTouch) {
                if (this.#primaryTouchDownEvents.has(event)) return
                this.#primaryTouchDownEvents.add(event)
            }
            if (pointer) {
                const replacesStaleTouch = trustedPrimaryTouch && pointer.type === 'touch'
                if (replacesStaleTouch || (pointer.suppressedByNativeChain && event.isPrimary)) {
                    // A trusted primary touch is a new contact, even if the
                    // browser dropped the old release or reused the pointer ID.
                    // Leave any settling/committing turn alone and avoid a
                    // revocation that could match the new UIKit contact.
                    this.releasePointer()
                    if (pointer.claimed && !this.settling && !this.committing) {
                        if (this.prepared?.nativeManaged && this.prepared.awaitNativeFinish) {
                            // UIKit already owns lift-off. Await its decision through
                            // the normal touch path without sending finish or cancel.
                            // That clears the old pose before resuming a held drag.
                            this.settle(true, 0, { __fromTouch: true })
                        } else if (!this.prepared?.nativeManaged) {
                            this.resetTurn()
                        }
                    }
                } else {
                    // Ignore unrelated presses while another input owns the
                    // gesture. Only a second touch interrupts an owned touch drag.
                    if (pointer.type === 'touch' && event.pointerType === 'touch'
                        && !event.isPrimary && pointer.id !== event.pointerId) {
                        if (pointer.suppressedByNativeChain) this.releasePointer()
                        else this.cancel()
                    }
                    return
                }
            }
            if (!event.isPrimary) return
            if (trustedPrimaryTouch && this.#nativeOnlyPointer) this.#releaseNativeOnlyPointer(false)
            if (this.explicitTurn && (!trustedPrimaryTouch || !this.renderer.hasNativeSlideBridge)) return
            if (event.button !== 0 || this.renderer.scrolled
                || this.inputControl(event.target) || this.selected()
                || isLookupPopoverPresented(this.env)
                || (this.env.visualViewport?.scale ?? 1) > 1) return
            // Mouse text drags remain native; margins can turn the page.
            if (event.pointerType === 'mouse' && target.nodeType === 9) return
            const frame = event.target?.ownerDocument?.defaultView?.frameElement ?? null
            const frameRect = frame?.getBoundingClientRect?.()
            const point = { x: event.clientX + (frameRect?.left ?? 0), y: event.clientY + (frameRect?.top ?? 0) }
            const eventWindow = event.view ?? event.target?.ownerDocument?.defaultView ?? target.defaultView ?? this.env
            const nowEpochMs = (this.env.Date ?? Date).now()
            const perfNow = eventWindow.performance?.now?.()
            const eventEpochMs = Number.isFinite(perfNow) && Number.isFinite(event.timeStamp)
                ? nowEpochMs + Math.min(0, event.timeStamp - perfNow)
                : (Number.isFinite(eventWindow.performance?.timeOrigin) && Number.isFinite(event.timeStamp)
                    ? eventWindow.performance.timeOrigin + event.timeStamp
                    : NaN)
            const startEpochMs = Number.isFinite(eventEpochMs) ? eventEpochMs : nowEpochMs
            const scrollPath = event.pointerType === 'touch' && target.nodeType === 9 ? event.composedPath() : null
            if (this.explicitTurn) {
                // UIKit can chain this press while the command still owns
                // the JavaScript turn. Track eligibility through cancellation.
                const nativePointer = { id: event.pointerId, type: event.pointerType, surface: target,
                    scrollPath, startEpochMs, ...point }
                this.#reportNativeTouchTarget(nativePointer, event)
                if (nativePointer.nativeTouchTarget) this.#nativeOnlyPointer = nativePointer
                return
            }
            const translateX = Number(this.renderer?.currentSlideTopTranslateX) || 0
            const frameLeft0 = (frameRect?.left ?? 0) - translateX
            const frameTop0 = frameRect?.top ?? 0
            const startedDuringTransition = this.committing
                || this.settlingCommit
                || this.#blocksSwipe
            this.#discardQueuedFlick()
            this.pointer = { id: event.pointerId, ...point, time: event.timeStamp, startEpochMs,
                claimed: false, deferredCommit: false, frameRectNeedsRefresh: startedDuringTransition,
                lastPoint: null, lastTime: null,
                target: event.target, type: event.pointerType, surface: target,
                frame, frameLeft0, frameTop0,
                scrollPath }
            this.#reportNativeTouchTarget(this.pointer, event)
        }, { signal })
        target.addEventListener('pointermove', event => {
            const pointer = this.pointer
            if (!pointer || pointer.id !== event.pointerId) return
            if (pointer.suppressedByNativeChain) return
            const movePoint = this.point(event, pointer)
            if (!this.claimDrag(pointer, movePoint, event.timeStamp)) {
                if (this.pointer === pointer && pointer.deferredCommit) event.preventDefault()
                return
            }
            event.preventDefault()
            const signed = this.pointerProgress(pointer, movePoint)
            this.recordDragSample(pointer, signed, event.timeStamp)
            this.#moveDrag(pointer, signed)
        }, { signal, passive: false })
        target.addEventListener('pointerup', event => {
            this.#endNativeOnlyPointer(event)
            const pointer = this.pointer
            if (!pointer || pointer.id !== event.pointerId) return
            if (pointer.claimed && isLookupPopoverPresented(this.env)) {
                this.cancelGestureForLookup()
                return
            }
            this.releasePointer()
            if (pointer.claimed) {
                // A final coalesced movement need not arrive as pointermove.
                // Ignore sub-2px lift-off jitter so a paused finger does not
                // defeat the pause guard.
                const endPoint = this.point(event, pointer)
                const signed = this.pointerProgress(pointer, endPoint)
                const lastSample = pointer.samples?.at(-1)
                if (!lastSample || Math.abs(signed - lastSample.signed) > 0.005) {
                    this.recordDragSample(pointer, signed, event.timeStamp)
                }
                const isTouch = pointer.type === 'touch'
                this.#moveDrag(pointer, signed)
                const velocity = this.releaseVelocity(pointer, event.timeStamp)
                const commit = shouldCommitSlideDrag({ progress: this.progress, velocity })
                this.traceTouchDragEnd(pointer, event.type, commit)
                if (pointer.deferredProgress != null) {
                    // A reversal can arrive as the final coalesced sample.
                    // Use the normal velocity/pause decision for claimed drags.
                    if (commit && !this.selected() && (!pointer.scrollPath || !nestedScrollOwnsInput(
                        pointer.scrollPath, pointer.surface, pointer.x - endPoint.x, pointer.y - endPoint.y))) {
                        this.#queueDeferredFlick(pointer, this.direction)
                    }
                    this.progress = 0
                    return
                }
                this.settle(commit, velocity, isTouch ? { __fromTouch: true } : {})
            } else if (pointer.deferredCommit && !pointer.suppressedByNativeChain) {
                this.#maybeQueueDeferredFlick(pointer, event)
            }
        }, { signal })
        const cancelOwnedPointer = event => {
            this.#endNativeOnlyPointer(event)
            const pointer = this.pointer
            if (pointer?.id !== event.pointerId) return
            if (pointer.suppressedByNativeChain) {
                if (event.type === 'lostpointercapture') return
                this.releasePointer()
                return
            }
            if (!pointer.claimed && pointer.deferredCommit && (this.committing || this.settlingCommit)) {
                this.releasePointer(true)
                return
            }
            // When the native iOS passive touch tracker owns an active touch slide,
            // it drives movement and cancellation directly from UIKit touchesCancelled.
            if (pointer.type === 'touch' && pointer.claimed && this.prepared?.nativeManaged === true) {
                if (event.type === 'lostpointercapture') return
                this.releasePointer(true)
                this.settle(false, 0, { __fromTouch: true, __forceNativeFinish: true })
                return
            }
            this.traceTouchDragEnd(pointer, event.type)
            this.cancel()
        }
        target.addEventListener('pointercancel', cancelOwnedPointer, { signal })
        target.addEventListener('lostpointercapture', event => {
            this.#endNativeOnlyPointer(event)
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
            if (event.touches.length > 1 && this.#nativeOnlyPointer?.surface === target) {
                this.#releaseNativeOnlyPointer(true)
            }
            if (event.touches.length > 1 && this.pointer?.type === 'touch') {
                if (this.pointer.suppressedByNativeChain) this.releasePointer()
                else this.cancel()
            }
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
            if (this.claimDrag(pointer, this.point(touch, pointer), event.timeStamp)
                || (this.pointer === pointer && (pointer.deferredCommit || pointer.suppressedByNativeChain))) {
                event.preventDefault()
            }
        }, { signal, passive: false })
        const clearTouch = event => {
            if (event.touches.length === 0) touchIdentifier = undefined
            if (this.#nativeOnlyPointer?.surface === target
                && (event.type === 'touchcancel' || event.touches.length === 0)) {
                this.#releaseNativeOnlyPointer(event.type === 'touchcancel')
            }
            if (event.type === 'touchcancel' && this.pointer?.surface === target)
                this.#revokeNativeTouchTarget(this.pointer)
        }
        target.addEventListener('touchend', clearTouch, { signal, passive: true })
        target.addEventListener('touchcancel', clearTouch, { signal, passive: true })
        target.addEventListener('wheel', event => {
            if (isLookupPopoverPresented(this.env)) {
                this.cancelGestureForLookup()
                return
            }
            if (event.ctrlKey || event.metaKey || event.defaultPrevented || this.inputControl(event.target)
                || this.selected()
                || (this.pointer && !this.pointer.suppressedByNativeChain)
                || this.explicitTurn || this.committing || this.#blocksSwipe || this.renderer.scrolled
                || (this.env.visualViewport?.scale ?? 1) > 1) return
            if (this.pointer?.suppressedByNativeChain) this.releasePointer()
            const delta = wheelPageDistance(event.deltaX, event.deltaY, event.deltaMode, this.width())
            if (!Number.isFinite(delta) || delta === 0) return
            if (this.renderer.bookEndcap?.visible && delta > 0
                && !(this.direction === -1 && this.progress > 0)) return
            const wheelDoc = target?.nodeType === 9 ? target : (target?.ownerDocument ?? this.renderer.getContents()[0]?.doc)
            if (nestedScrollOwnsInput(event.composedPath(), wheelDoc,
                event.deltaX, event.deltaY)) return
            event.preventDefault()
            if (this.prepared?.nativeManaged === true && this.settling) {
                // Ignore trackpad inertia events while a committed native slide is
                // settling; if settling back to 0 (cancel), reset cleanly for a fresh swipe.
                if (this.settlingCommit) return
                this.interrupt()
                this.resetTurn()
            } else {
                this.interrupt()
            }
            let signed = this.direction * this.progress + delta / this.width()
            if (this.renderer.bookEndcap?.visible && signed >= 0) {
                this.resetTurn()
                return
            }
            this.move(signed)
            if (this.progress >= 1 && this.prepared?.rubberBand !== true) {
                // Commit immediately at full travel instead of waiting out trailing trackpad inertia.
                this.settle(true, 0)
            } else {
                this.wheelTimer = this.env.setTimeout(() => {
                    this.settle(this.progress >= 0.5 && !isLookupPopoverPresented(this.env))
                }, 180)
            }
        }, { signal, passive: false })
    }
    #preparationMetadata({ isTouch = false, deferredTouchFlick = false, touchStartEpochMs, allowBookEndcap = true, isSideButton = false }) {
        const meta = { isTouch, deferredTouchFlick, progress: this.progress }
        if ((isTouch || deferredTouchFlick) && Number.isFinite(touchStartEpochMs)) meta.touchStartEpochMs = touchStartEpochMs
        if (!allowBookEndcap) meta.allowBookEndcap = false
        if (isSideButton === true) meta.isSideButton = true
        return meta
    }
    #moveDrag(pointer, signed) {
        const ready = this.move(signed, {
            isTouch: pointer.type === 'touch',
            touchStartEpochMs: pointer.resumedTouchEpoch,
        })
        pointer.deferredProgress = ready ? null : signed
        if (!ready) pointer.resumedTouchEpoch = pointer.startEpochMs
    }
    move(signed, options = {}) {
        const direction = signed < 0 ? -1 : 1
        if (direction !== this.direction) this.resetTurn()
        this.direction = direction
        this.progress = Math.min(1, Math.abs(signed))
        if (!this.pending && !this.prepared && !this.#prepareMove(direction, options)) return false
        if (this.prepared) {
            const isTouch = options.isTouch === true
            if (this.prepared.update(this.progress, { isTouch }) === false) {
                const targetProgress = this.progress
                this.resetTurn()
                this.direction = direction
                this.progress = targetProgress
                if (!this.#prepareMove(direction, options)) return false
                this.prepared?.update(this.progress, { isTouch })
            }
        } else if (this.pending) this.renderer.paintPendingPageTurn?.(direction, this.progress)
        return true
    }
    #prepareMove(direction, options) {
        // Keep updating the current pose during a peek, but a reversal or
        // retry needs settled metrics from both the peek and its commit.
        if (this.#slideInputHeld) return false
        const meta = this.#preparationMetadata(options)
        const turn = this.renderer.preparePageTurnSync?.(direction, meta)
        if (turn) {
            this.prepared = turn
            return true
        }
        const generation = this.generation
        const pending = Promise.resolve(this.renderer.preparePageTurn(direction, meta)).then(turn => {
            if (this.pending === pending) this.pending = undefined
            if (generation !== this.generation) { turn?.cancel(); return null }
            this.prepared = turn
            turn?.update(this.progress, { isTouch: meta.isTouch })
            return turn
        }).catch(error => {
            if (this.pending === pending) this.pending = undefined
            if (generation === this.generation) {
                this.cancel()
                this.renderer.dispatchEvent(new CustomEvent('pageturnerror', { detail: error }))
            }
            return null
        })
        this.pending = pending
        return true
    }
    get phase() { return this._phase }
    get committing() { return this._phase === 'committing' }
    get settling() {
        return this._phase === 'settling-pending'
            || this._phase === 'settling-cancel'
            || this._phase === 'settling-commit'
    }
    get settlingCommit() { return this._phase === 'settling-commit' }
    #beginSettlePhase() {
        if (this._phase !== 'idle') return false
        this._phase = 'settling-pending'
        return true
    }
    #classifySettlePhase(shouldCommit) {
        if (!this.settling) return
        this._phase = shouldCommit ? 'settling-commit' : 'settling-cancel'
    }
    #beginCommitPhase() {
        this._phase = 'committing'
    }
    #clearSettlePhase() {
        if (this.settling) this._phase = 'idle'
    }
    #finishTurnPhase() {
        this._phase = 'idle'
        if (this.pointer) {
            this.pointer.frameRectNeedsRefresh = true
        }
    }
    #discardQueuedFlick() {
        this.queuedDeferredFlickDirection = null
        this.queuedDeferredFlickIsTouch = false
        this.queuedDeferredFlickStartEpochMs = null
    }
    #maybeQueueDeferredFlick(pointer, event) {
        if (!pointer?.deferredCommit || pointer.suppressedByNativeChain || isLookupPopoverPresented(this.env)) return
        if (!(this.committing || this.settlingCommit || this.#blocksSwipe)) return
        const endPoint = this.point(event, pointer)
        const dx = endPoint.x - pointer.x
        const dy = endPoint.y - pointer.y
        if (Math.abs(dx) >= 20 && Math.abs(dx) > Math.abs(dy)
            && (!pointer.scrollPath || !nestedScrollOwnsInput(pointer.scrollPath, pointer.surface, -dx, -dy))) {
            const reading = this.renderer.pageTurnDirection
            const signed = (reading === 'rtl' ? 1 : -1) * dx
            this.#queueDeferredFlick(pointer, signed < 0 ? -1 : 1)
        }
    }
    #queueDeferredFlick(pointer, direction) {
        this.queuedDeferredFlickDirection = direction
        this.queuedDeferredFlickIsTouch = pointer.type === 'touch'
        this.queuedDeferredFlickStartEpochMs = Number.isFinite(pointer.startEpochMs) ? pointer.startEpochMs : null
    }
    #resumeDeferredSwipeAfterTurn() {
        if (!this.#slideInputHeld) {
            this.#releaseSlideInput(!this.pointer?.deferredCommit && this.pointer?.deferredProgress == null
                && this.queuedDeferredFlickDirection == null)
        }
        if (this._phase !== 'idle' || this.#blocksSwipe || this.renderer.scrolled) return
        const pointer = this.pointer
        // The original preparation was retired when the drag crossed zero.
        // A still-held contact resumes at the latest pose, without re-claiming.
        if (pointer?.claimed && pointer.deferredProgress != null) {
            this.#moveDrag(pointer, pointer.deferredProgress)
            return
        }
        if (pointer && !pointer.claimed && pointer.deferredCommit && pointer.lastPoint) {
            if (pointer.frame && pointer.frameRectNeedsRefresh) {
                const rect = pointer.frame.getBoundingClientRect?.()
                if (rect) {
                    const translateX = Number(this.renderer?.currentSlideTopTranslateX) || 0
                    pointer.frameLeft0 = rect.left - translateX
                    pointer.frameTop0 = rect.top
                    pointer.frameRectNeedsRefresh = false
                }
            }
            pointer.deferredCommit = false
            const resumePoint = pointer.lastPoint
            const resumeTime = pointer.lastTime ?? pointer.time
            if (this.claimDrag(pointer, resumePoint, resumeTime)) {
                const signed = this.pointerProgress(pointer, resumePoint)
                this.recordDragSample(pointer, signed, resumeTime)
                pointer.resumedTouchEpoch = pointer.startEpochMs
                this.#moveDrag(pointer, signed)
            }
            return
        }
        const queuedDirection = this.queuedDeferredFlickDirection
        const queuedIsTouch = this.queuedDeferredFlickIsTouch === true
        if (queuedDirection === 1 || queuedDirection === -1) {
            const touchStartEpochMs = this.queuedDeferredFlickStartEpochMs
            this.#discardQueuedFlick()
            if (!this.pointer && !this.explicitTurn && !isLookupPopoverPresented(this.env)) {
                const options = queuedIsTouch ? { __deferredTouchFlick: true, touchStartEpochMs } : {}
                void this.turn(queuedDirection, options).catch(() => {})
            }
        }
    }
    interrupt() {
        this.env.cancelAnimationFrame(this.frame)
        this.env.clearTimeout(this.wheelTimer)
        this.animation = (this.animation ?? 0) + 1
        this.#clearSettlePhase()
        this.preemptSettleNow = null
        this.resolvePendingFinish?.(null)
        this.resolvePendingFinish = null
        // Once the renderer starts its transaction, cancelling the visual
        // preview cannot change that transaction's eventual movement receipt.
        if (!this.committing) this.resolveFinish?.(false)
        this.resolveFinish = null
    }
    async turn(direction, options = {}, direct) {
        // A contact already queued for this handoff retains its ownership.
        // Otherwise wait for the actual release, including for reduced motion.
        let pending
        while ((pending = this.pendingSlideInput)) {
            if (this.pointer?.deferredCommit || this.queuedDeferredFlickDirection != null || !await pending) {
                return { ignored: true, reason: 'pageTurnInFlight' }
            }
        }
        const isDeferredTouchFlick = options?.__deferredTouchFlick === true
        if (!isDeferredTouchFlick) this.#discardQueuedFlick()
        // Once navigation has begun, the renderer owns duplicate suppression,
        // queueing and the receipt. During explicit preparation, keep the
        // originating command and its options together.
        if ((this.committing || this.renderer.navigationInFlight) && direct) return direct()
        if (this.explicitTurn || this.committing) return { ignored: true, reason: 'pageTurnInFlight' }
        if (this.active || (this.pointer && !this.pointer.suppressedByNativeChain)) this.cancel()
        else if (this.pointer?.suppressedByNativeChain) this.releasePointer()
        // Explicit reduced-motion turns need no paint copy. A hidden viewer
        // also cannot rely on requestAnimationFrame to commit navigation.
        if (direct && (this.env.document.hidden || this.env.matchMedia('(prefers-reduced-motion: reduce)').matches)) {
            return direct()
        }
        const isSideButton = options?.isSideButton === true
        const cleanTurnOptions = (isDeferredTouchFlick || isSideButton) ? { ...options } : options
        if (isDeferredTouchFlick) {
            delete cleanTurnOptions.__deferredTouchFlick
            delete cleanTurnOptions.touchStartEpochMs
        }
        if (isSideButton) {
            delete cleanTurnOptions.isSideButton
        }
        // Lookup boundary turns retain the selection until movement is proven.
        this.explicitTurn = true
        try {
            this.move(direction * 0.001, {
                deferredTouchFlick: isDeferredTouchFlick,
                touchStartEpochMs: isDeferredTouchFlick ? options.touchStartEpochMs : null,
                allowBookEndcap: options?.allowBookEndcap,
                isSideButton,
            })
            return await this.finish(true, cleanTurnOptions, null)
        } finally { this.explicitTurn = false }
    }
    async finish(commit, options = {}, velocity = null) {
        if (!this.#beginSettlePhase()) return false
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
        this.#classifySettlePhase(shouldCommit)
        const fromTouch = options?.__fromTouch === true
        const forceNativeFinish = options?.__forceNativeFinish === true
        const cleanOptions = (fromTouch || forceNativeFinish) ? { ...options } : options
        if (fromTouch) delete cleanOptions.__fromTouch
        if (forceNativeFinish) delete cleanOptions.__forceNativeFinish
        if (prepared.nativeManaged === true && typeof prepared.awaitNativeFinish === 'function') {
            this.preemptSettleNow = () => { prepared.preemptNativeSettle?.() }
            let enteredCommit = false
            try {
                return await prepared.awaitNativeFinish({
                    commit: shouldCommit,
                    velocity,
                    fromTouch,
                    force: forceNativeFinish,
                    options: cleanOptions,
                    onCommitStart: () => {
                        if (generation !== this.generation) return
                        enteredCommit = true
                        this.#beginCommitPhase()
                        this.preemptSettleNow = null
                    },
                })
            } catch (error) {
                this.renderer.dispatchEvent(new CustomEvent('pageturnerror', { detail: error }))
                throw error
            } finally {
                this.preemptSettleNow = null
                if (generation === this.generation) {
                    this.resetTurn()
                    this.#finishTurnPhase()
                    this.#resumeDeferredSwipeAfterTurn()
                } else if (enteredCommit && this.committing) {
                    this.#finishTurnPhase()
                    this.#resumeDeferredSwipeAfterTurn()
                }
            }
        }
        const end = shouldCommit ? 1 : 0
        const duration = settleDurationMs(start, end, velocity)
        const reduced = prepared.instant === true
            || duration <= 0
            || (prepared.rubberBand === true && start <= 0.01)
            || this.env.matchMedia('(prefers-reduced-motion: reduce)').matches
        const queuedAt = this.env.performance.now()
        let started = null
        let preempted = false
        return new Promise((resolve, reject) => {
            this.resolveFinish = resolve
            const step = async now => {
                if (generation !== this.generation || animation !== this.animation) return
                if (shouldCommit && !this.explicitTurn && isLookupPopoverPresented(this.env)) {
                    this.cancelGestureForLookup()
                    return
                }
                let finished = false
                let commitStarted = false
                try {
                    if (started === null) {
                        const dt = now - queuedAt
                        if (dt >= 0 && dt <= 34) {
                            started = now - Math.min(16.67, Math.max(8.33, dt))
                        } else if (dt < 0) {
                            started = now
                        } else {
                            started = queuedAt
                        }
                    }
                    const t = reduced || preempted || this.env.document.hidden
                        ? 1
                        : Math.min(1, Math.max(0, (now - started) / duration))
                    this.progress = settleProgress(t, start, end, velocity, duration)
                    if (prepared.update(this.progress) === false) {
                        finished = true
                        resolve(false)
                    } else if (t < 1) this.frame = this.env.requestAnimationFrame(step)
                    else {
                        finished = true
                        commitStarted = shouldCommit
                        if (shouldCommit) this.#beginCommitPhase()
                        this.preemptSettleNow = null
                        resolve(shouldCommit ? await prepared.commit(cleanOptions) : false)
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
                        this.preemptSettleNow = null
                        if (generation === this.generation) {
                            this.resetTurn()
                            this.#finishTurnPhase()
                            this.#resumeDeferredSwipeAfterTurn()
                        } else if (commitStarted && this.committing) {
                            this.#finishTurnPhase()
                            this.#resumeDeferredSwipeAfterTurn()
                        }
                    }
                }
            }
            this.preemptSettleNow = () => {
                if (preempted || !this.settling || this.committing) return
                preempted = true
            }
            this.frame = this.env.requestAnimationFrame(step)
        })
    }
    clearDeferredSwipe({ suppressActivePointer = false, maxTouchStartEpochMs = null } = {}) {
        const nativeOnlyPointer = this.#nativeOnlyPointer
        if (suppressActivePointer && nativeOnlyPointer
            && (!Number.isFinite(maxTouchStartEpochMs) || nativeOnlyPointer.startEpochMs <= maxTouchStartEpochMs)) {
            nativeOnlyPointer.suppressedByNativeChain = true
        }
        const shouldClearQueuedFlick = maxTouchStartEpochMs == null
            || !Number.isFinite(maxTouchStartEpochMs)
            || this.queuedDeferredFlickStartEpochMs == null
            || !Number.isFinite(this.queuedDeferredFlickStartEpochMs)
            || this.queuedDeferredFlickStartEpochMs <= maxTouchStartEpochMs
        if (shouldClearQueuedFlick) this.#discardQueuedFlick()
        const pointer = this.pointer
        if (!pointer) return
        if (typeof maxTouchStartEpochMs === 'number'
            && Number.isFinite(maxTouchStartEpochMs)
            && Number.isFinite(pointer.startEpochMs)
            && pointer.startEpochMs > maxTouchStartEpochMs) {
            return
        }
        const canSuppressTouchPointer = suppressActivePointer && pointer.type === 'touch'
        if (!pointer.claimed) {
            pointer.deferredCommit = false
            pointer.lastPoint = null
            pointer.lastTime = null
            if (canSuppressTouchPointer) {
                pointer.suppressedByNativeChain = true
            }
            return
        }
        if (canSuppressTouchPointer) {
            pointer.claimed = false
            pointer.deferredCommit = false
            pointer.lastPoint = null
            pointer.lastTime = null
            pointer.suppressedByNativeChain = true
            if (!this.committing && !this.settlingCommit) {
                this.resetTurn()
            }
        }
    }
    preemptSettle() {
        if (!this.settling || this.committing) return false
        if (typeof this.preemptSettleNow === 'function') {
            this.preemptSettleNow()
            return true
        }
        return false
    }
    resetTurn() {
        this.generation += 1
        this.interrupt()
        this.renderer.cancelPageTurn(!this.committing)
        this.prepared = null
        this.pending = null
        this.progress = 0
    }
    cancel() {
        this.#releaseSlideInput(false)
        this.#discardQueuedFlick()
        this.#releaseNativeOnlyPointer(true)
        this.releasePointer(true)
        this.resetTurn()
    }
    destroy() {
        this.cancel()
        this.lifetime.abort()
        this.documentEvents?.abort()
    }
}
