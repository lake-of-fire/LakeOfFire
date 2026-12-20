// A relocation owns its own completion. A second relocation can start before
// the first has painted, and must never be released by the first callback.
export class NativeSlidePaintGate {
    #pending = null;

    begin() {
        let resolve;
        const pending = new Promise(done => { resolve = done; });
        this.#pending = pending;
        const release = () => {
            if (this.#pending === pending) this.#pending = null;
            resolve();
        };
        // The caller always closes the scope in finally. A synchronous exit
        // releases immediately, a scheduled paint holds it through its last frame.
        return paint => {
            if (paint) void paint.finally(release);
            else release();
        };
    }

    async wait(timeoutMs = 400) {
        const pending = this.#pending;
        if (!pending) return;
        let timer = null;
        try {
            await Promise.race([
                pending,
                new Promise((resolve) => {
                    timer = setTimeout(resolve, Math.max(0, Number(timeoutMs) || 0));
                    timer?.unref?.();
                }),
            ]);
        } finally {
            if (timer !== null) clearTimeout(timer);
        }
    }
}
