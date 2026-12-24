// One optional page turn per committed Mark. The write and its Undo offer
// outlive this object. Interrupting a turn never changes either of them.
export class PageMarkAdvance {
    #pending = null

    get pending() { return this.#pending }

    cancel(turn = this.#pending) {
        if (!turn || this.#pending !== turn) return
        this.#pending = null
        const { timer, clearTimer } = turn
        if (timer != null) clearTimer(timer)
    }

    start({ schedule, clearTimer, isCurrent, publication, coverage, input, sample, render, waitForPaint, move }) {
        this.cancel()
        // Clearing the previous timer can itself admit a newer command.
        if (this.#pending) return
        const turn = { isCurrent, publication, coverage, input, sample, render, waitForPaint, move, clearTimer,
            phase: waitForPaint ? 'ready' : 'animating', timer: null }
        this.#pending = turn
        try {
            // The native control hands off after painting the settled page.
            // Only the standalone animation needs a fixed delay.
            if (waitForPaint) return this.reconsider()
            turn.timer = schedule(() => {
                if (turn !== this.#pending || turn.phase !== 'animating') return
                turn.timer = null
                turn.phase = 'ready'
                this.reconsider()
            }, 430)
            this.reconsider()
        } catch {
            this.cancel(turn)
        }
    }

    // Called after publication, on initial registration and at animation end.
    // A full withdrawal is terminal even during an animation or an input wait.
    reconsider() {
        const turn = this.#pending
        if (!turn) return
        if (turn.phase === 'ready') {
            turn.phase = 'preparing'
            void this.#prepare(turn).catch(() => this.cancel(turn))
            return
        }
        try {
            this.#eligiblePublication(turn)
        } catch {
            this.cancel(turn)
        }
    }

    #eligiblePublication(turn) {
        if (turn !== this.#pending) return null
        if (!turn.isCurrent()) {
            this.cancel(turn)
            return null
        }
        const publication = turn.publication()
        if (!publication) return null
        const coverage = turn.coverage(publication)
        if (turn !== this.#pending || publication !== turn.publication()) return null
        if (coverage === 'withdrawn' || !turn.isCurrent()) {
            this.cancel(turn)
            return null
        }
        return coverage === 'covered' && turn === this.#pending ? publication : null
    }

    async #prepare(turn) {
        // Only one preparation can be in flight. Resume on the exact input
        // promise or sample, then recheck both publication and slide ownership.
        let paintedSignature
        while (turn === this.#pending) {
            const publication = this.#eligiblePublication(turn)
            if (!publication) {
                turn.phase = 'ready'
                return
            }
            const input = turn.input()
            if (input) {
                paintedSignature = undefined
                if (!await input) return this.cancel(turn)
                continue
            }
            let signature
            if (turn.sample) {
                if (!await turn.sample()) return this.cancel(turn)
                if (this.#eligiblePublication(turn) !== publication || turn.input()) continue
                signature = turn.render()
                if (this.#eligiblePublication(turn) !== publication || turn.input()) continue
            }
            // Revalidate and resample every replacement publication, but an
            // identical control and marker already had their outgoing paint.
            if (turn.waitForPaint && (signature == null || signature !== paintedSignature)) {
                await turn.waitForPaint()
                paintedSignature = signature
                if (this.#eligiblePublication(turn) !== publication || turn.input()) continue
            }
            // Consume before navigation, which can synchronously start another
            // command. No late completion may cancel that newer turn.
            if (turn !== this.#pending) return
            this.cancel(turn)
            await turn.move()
            return
        }
    }
}
