const packageEntryPathPrefixes = ['/entry-source/', '/entry-session/'];
const mediaSourceSelector = 'audio[src], video[src], audio source[src], video source[src]';

export const isPackageMediaURL = value => {
    try {
        const url = new URL(value);
        return url.protocol === 'ebook:' && url.hostname === 'ebook'
            && url.username === '' && url.password === '' && url.port === ''
            && packageEntryPathPrefixes.some(prefix => url.pathname.startsWith(prefix));
    } catch {
        return false;
    }
};

const hydrate = async ({
    document: doc = globalThis.document,
    fetch: fetchResource = globalThis.fetch,
    createObjectURL = blob => globalThis.URL.createObjectURL(blob),
    revokeObjectURL = url => globalThis.URL.revokeObjectURL(url),
    addPageHideListener = listener =>
        (doc?.defaultView ?? globalThis).addEventListener?.('pagehide', listener, { once: true }),
} = {}, session = {}) => {
    if (!doc?.querySelectorAll || !fetchResource) return [];

    const objectURLPromises = new Map();
    const ownedObjectURLs = new Set();
    const controller = typeof AbortController === 'function' ? new AbortController() : null;
    addPageHideListener?.(() => {
        if (session.closed) return;
        session.closed = true;
        controller?.abort();
        for (const objectURL of ownedObjectURLs) revokeObjectURL(objectURL);
        ownedObjectURLs.clear();
    });
    const objectURLFor = sourceURL => {
        const url = new URL(sourceURL);
        const fragment = url.hash;
        url.hash = '';
        const resourceURL = url.href;
        let promise = objectURLPromises.get(resourceURL);
        if (!promise) {
            promise = fetchResource(resourceURL, { signal: controller?.signal })
                .then(response => {
                    // A scheme handler can still deliver a response after cancellation.
                    if (session.closed) return null;
                    if (!response.ok) {
                        throw new Error(`Failed to load ebook media: ${response.status}`);
                    }
                    return response.blob();
                })
                .catch(error => {
                    // Aborting a chapter can reject either the request or the body read.
                    if (session.closed) return null;
                    throw error;
                })
                .then(blob => {
                    if (session.closed) return null;
                    const objectURL = createObjectURL(blob);
                    ownedObjectURLs.add(objectURL);
                    if (session.closed) {
                        ownedObjectURLs.delete(objectURL);
                        revokeObjectURL(objectURL);
                        return null;
                    }
                    return objectURL;
                });
            objectURLPromises.set(resourceURL, promise);
        }
        return promise.then(objectURL => objectURL === null ? null : `${objectURL}${fragment}`);
    };

    // A media subtree can be adopted by another document while remaining connected.
    const isCurrentElement = element => element.isConnected !== false
        && (!element.ownerDocument || element.ownerDocument === doc);
    const mediaOwner = element => element.matches?.('audio, video')
        ? element : element.closest?.('audio, video')
    const workItems = Array.from(doc.querySelectorAll(mediaSourceSelector), element => {
        const sourceURL = element.src;
        if (!isPackageMediaURL(sourceURL)) return { element, sourceURL };
        const owningMedia = mediaOwner(element)
        return { element, sourceURL, owningMedia };
    });
    const ownerGroups = new Map();
    for (const item of workItems) {
        if (!item.owningMedia) continue;
        let group = ownerGroups.get(item.owningMedia);
        if (!group) {
            group = { remaining: 0, published: new Map(), expectedSource: item.owningMedia.src }
            ownerGroups.set(item.owningMedia, group);
        }
        group.remaining++;
        item.ownerGroup = group;
    }

    const outcomes = await Promise.allSettled(workItems.map(async item => {
        try {
            if (session.closed || !isPackageMediaURL(item.sourceURL)) return false;
            const objectURL = await objectURLFor(item.sourceURL);
            // A closed/replaced document or explicitly changed media source does
            // not inherit a late response from its former package capability.
            if (session.closed || objectURL === null || !isCurrentElement(item.element)
                || item.element.src !== item.sourceURL
                || mediaOwner(item.element) !== item.owningMedia
                || (item.ownerGroup && (!isCurrentElement(item.owningMedia)
                    || item.owningMedia.src !== item.ownerGroup.expectedSource))) return false
            item.element.src = objectURL;
            if (item.ownerGroup) {
                item.ownerGroup.published.set(item.element, objectURL)
                if (item.element === item.owningMedia) item.ownerGroup.expectedSource = objectURL
            }
            return true;
        } finally {
            if (item.ownerGroup) {
                const group = item.ownerGroup
                group.remaining--
                // Confirm that a hydrated source still belongs to the same live owner.
                if (group.remaining === 0 && !session.closed
                    && isCurrentElement(item.owningMedia)
                    && item.owningMedia.src === group.expectedSource
                    && Array.from(group.published).some(([element, url]) =>
                        isCurrentElement(element) && element.src === url
                        && mediaOwner(element) === item.owningMedia)) {
                    item.owningMedia.load?.()
                }
            }
        }
    }));

    const failures = outcomes.filter(outcome => outcome.status === 'rejected');
    if (failures.length === 1) throw failures[0].reason;
    if (failures.length > 1) throw new AggregateError(
        failures.map(outcome => outcome.reason), 'Failed to hydrate ebook package media');
    return outcomes.map(outcome => outcome.value);
};

export const hydratePackageMedia = options => hydrate(options);

export const installPackageMediaHydration = async ({
    document: doc = globalThis.document,
    ...options
} = {}) => {
    const root = doc?.documentElement;
    const session = { closed: false };
    const publish = state => {
        if (!session.closed && root?.dataset && root === doc.documentElement) {
            root.dataset.mnbPackageMediaState = state;
        }
    };
    publish('loading');
    try {
        const results = await hydrate({ document: doc, ...options }, session);
        publish('ready');
        return results;
    } catch (error) {
        publish('error');
        throw error;
    }
};

if (globalThis.document) {
    const hydration = installPackageMediaHydration();
    globalThis.manabiEbookPackageMediaHydration = hydration;
    hydration.catch(error => {
        console.error('Failed to hydrate ebook package media', error);
    });
}
