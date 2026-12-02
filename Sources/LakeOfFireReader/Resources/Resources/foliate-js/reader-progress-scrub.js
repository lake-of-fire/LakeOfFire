// Native Go To previews and releases share one renderer-side owner. A retired
// release may finish navigation, but cannot finalize a successor's HUD session.
export const createReaderProgressScrubController = ({ getReader, navigate, onRelease }) => {
    const readers = new WeakMap();
    const stateFor = reader => {
        let state = readers.get(reader);
        if (!state) {
            state = { active: null, retired: new Set() };
            readers.set(reader, state);
        }
        return state;
    };
    const isActive = (reader, state, active) => getReader() === reader
        && state.active === active && reader.navHUD === active.hud && reader.view === active.view;
    const cancelRelease = (active, release = active.release) => {
        if (!release) return;
        active.hud?.cancelExplicitRelocateHistoryMutation?.(release.receipt);
        release.controller.abort();
    };
    const retireActive = (reader, state) => {
        const active = state.active;
        if (!active) return;
        state.active = null;
        state.retired.add(active.ownerID);
        cancelRelease(active);
        reader.scheduleGoToFraction?.cancel?.();
        if (active.ready && reader.navHUD === active.hud) {
            const hud = active.hud;
            hud?.endProgressScrubSession?.(hud.getCurrentLocationDescriptor?.() ?? null, { cancel: true });
        }
    };
    const begin = (sheetID, ownerID) => {
        const reader = getReader();
        if (!reader || !sheetID || !ownerID) return null;
        const state = stateFor(reader);
        if (state.retired.has(ownerID)) return null;
        if (state.active?.ownerID === ownerID) {
            const active = state.active;
            return active.sheetID === sheetID && active.ready && isActive(reader, state, active)
                ? { reader, state, active } : null;
        }
        retireActive(reader, state);
        const active = { sheetID, ownerID, hud: reader.navHUD, view: reader.view, ready: false, release: null };
        state.active = active;
        // Starting a new scrub supersedes automatic navigation. The notification
        // can reenter and replace the reader, HUD, or owner before we open the session.
        reader.observeNativeNavigationIntent?.();
        if (!isActive(reader, state, active)) {
            if (state.active === active) retireActive(reader, state);
            return null;
        }
        const hud = active.hud;
        hud?.beginProgressScrubSession?.(hud.getCurrentLocationDescriptor?.() ?? null);
        active.ready = true;
        return { reader, state, active };
    };
    return {
        begin(sheetID, ownerID) {
            return begin(sheetID, ownerID) != null;
        },
        ownsPreview(ownerID, reader = getReader()) {
            const state = readers.get(reader);
            const active = state?.active;
            return !!active && active.ownerID === ownerID && active.ready && active.release == null
                && isActive(reader, state, active);
        },
        schedule(sheetID, ownerID, fraction) {
            const owner = begin(sheetID, ownerID);
            if (!owner || owner.active.release != null) return false;
            owner.reader.scheduleGoToFraction?.(fraction, ownerID);
            return true;
        },
        retire(ownerIDs) {
            const reader = getReader();
            if (!reader) return false;
            const state = stateFor(reader);
            const owners = new Set(ownerIDs ?? []);
            for (const ownerID of owners) state.retired.add(ownerID);
            if (!owners.has(state.active?.ownerID)) return false;
            retireActive(reader, state);
            return true;
        },
        async end(sheetID, ownerID, fraction, cancel = false) {
            const owner = begin(sheetID, ownerID);
            if (!owner) return false;
            const { reader, state, active } = owner;
            const { hud, view } = active;
            reader.scheduleGoToFraction?.cancel?.();
            const previousRelease = active.release;
            const release = { controller: new AbortController(), receipt: null };
            active.release = release;
            cancelRelease(active, previousRelease);
            const { signal } = release.controller;
            const isCurrent = () => !signal.aborted && isActive(reader, state, active)
                && active.release === release;
            onRelease?.(cancel);
            if (!isCurrent()) return false;
            const numeric = Number(fraction);
            const clamped = Number.isFinite(numeric) ? Math.max(0, Math.min(1, numeric)) : null;
            const finalDescriptor = clamped != null
                ? (hud?._descriptorFromFraction?.(clamped) ?? { fraction: clamped })
                : (hud?.getCurrentLocationDescriptor?.() ?? null);
            if (!cancel && clamped != null && view) {
                release.receipt = hud?.requestExplicitRelocateHistoryMutation?.('scrub-release', null, signal);
            }
            try {
                if (!cancel && clamped != null && view) {
                    const relocationID = release.receipt?.relocationID ?? null;
                    const accepted = await navigate(view, clamped, relocationID, isCurrent, signal);
                    if (accepted !== true) hud?.cancelExplicitRelocateHistoryMutation?.(release.receipt);
                }
            } catch (error) {
                hud?.cancelExplicitRelocateHistoryMutation?.(release.receipt);
                throw error;
            } finally {
                if (isCurrent()) {
                    // Keep the owner until retirement so a late changed binding
                    // can issue another release without reviving a retired owner.
                    hud?.endProgressScrubSession?.(finalDescriptor, {
                        cancel: !!cancel, releaseFraction: clamped,
                    });
                }
            }
            return isCurrent();
        },
    };
};
