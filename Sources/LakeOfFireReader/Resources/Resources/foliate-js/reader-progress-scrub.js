// Native Go To previews and releases share one renderer-side owner. A retired
// release may finish navigation, but cannot finalize a successor's HUD session.
export const createReaderProgressScrubController = ({ getReader, navigate, onRelease, schedulePreview }) => {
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
        && state.active === active && reader.navHUD === active.hud && reader.view === active.view
        && (!active.ready || active.hud.scrubSession === active.session
            || (active.release != null && !active.hud.scrubSession));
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
        if (active.ready && reader.navHUD === active.hud && reader.view === active.view
            && active.hud?.scrubSession === active.session) {
            reader.scheduleGoToFraction?.cancel?.();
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
        if (!isActive(reader, state, active) || !hud?.scrubSession?.active) {
            if (state.active === active) retireActive(reader, state);
            return null;
        }
        active.session = hud.scrubSession;
        active.session.ownerID = ownerID;
        active.session.sheetID = sheetID;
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
            if (owner.active.hud.scrubSession !== owner.active.session) return false;
            if (schedulePreview) schedulePreview(owner.reader, fraction, owner.active.session);
            else owner.reader.scheduleGoToFraction?.(fraction, ownerID);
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
            const numeric = fraction == null || (typeof fraction === 'string' && !fraction.trim())
                ? NaN : Number(fraction);
            const clamped = Number.isFinite(numeric) ? Math.max(0, Math.min(1, numeric)) : null;
            let committed = false;
            if (!cancel && clamped != null && view) {
                // The active HUD session records the origin itself. Its
                // receipt may reveal controls but must not push history again.
                const source = hud?.scrubSession === active.session ? 'scrub-session-release' : 'scrub-release';
                release.receipt = hud?.requestExplicitRelocateHistoryMutation?.(source);
            }
            try {
                if (!cancel && clamped != null && view) {
                    const relocationID = release.receipt?.relocationID ?? null;
                    committed = await navigate(view, clamped, relocationID, isCurrent, signal) === true;
                    if (!committed) hud?.cancelExplicitRelocateHistoryMutation?.(release.receipt);
                }
            } catch (error) {
                hud?.cancelExplicitRelocateHistoryMutation?.(release.receipt);
                throw error;
            } finally {
                if (isCurrent() && hud?.scrubSession === active.session) {
                    const id = release.receipt?.relocationID;
                    const confirmed = committed && id && view?.lastLocation?.relocationID === id;
                    const page = confirmed && (view.isFixedLayout || view.renderer?.scrolled === true)
                        ? hud._makeLocationDescriptor?.(view.lastLocation)
                        : confirmed && view.renderer?.scrolled === false && hud.lastRelocateDetail?.relocationID === id
                            ? hud.getCurrentLocationDescriptor() : null;
                    const descriptor = committed
                        ? (page ?? hud._descriptorFromFraction?.(clamped) ?? { fraction: clamped })
                        : hud.getCurrentLocationDescriptor?.();
                    hud.endProgressScrubSession?.(descriptor, {
                        cancel: !committed, releaseFraction: committed ? clamped : null,
                    });
                }
            }
            return isCurrent() && (committed || !!cancel);
        },
    };
};
