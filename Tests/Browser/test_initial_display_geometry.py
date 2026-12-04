"""Actual viewer first-display ownership; native lookup builder/frame IDs are explicit collaborators. Uses native-shaped target publication with prepared sidecars."""
import base64
import unittest
import test_book_endcap_shell as shell
from browser_wait import wait_for_reader

NATIVE_TARGET_BRIDGE = """
    const fixtureFrameID = crypto.randomUUID();
    window.manabiCurrentFrameUUID = () => fixtureFrameID;
    window.manabi_nativeLookupHitTargetForSegment = (node, rects) => ({elementId:node.id,rects});
    window.webkit.messageHandlers.nativeLookupHitTargetsUpdated = {postMessage(payload) {window.top.nativeMessages.push({name:'nativeLookupHitTargetsUpdated',payload});}};
"""
DISPLAY_COMPLETION_BRIDGE = """
    window.displayCompletions = [];
    const originalAdd = EventTarget.prototype.addEventListener;
    EventTarget.prototype.addEventListener = function(type, callback, options) {
        if (type === 'didDisplay' && callback?.constructor?.name === 'AsyncFunction') {
            const originalCallback = callback;
            callback = function(event) {
                const result = originalCallback.call(this, event);
                window.displayCompletions.push(result);
                return result;
            };
        }
        return originalAdd.call(this, type, callback, options);
    };
"""

class InitialDisplayGeometryTests(unittest.TestCase):
    setUpClass = classmethod(shell.BookEndcapShellTests.setUpClass.__func__)

    def open_unsegmented_first_chapter(self, name, markup, before_load=None):
        def chapter(chapter_name):
            if chapter_name == "two":
                return shell.prepared_chapter(chapter_name)
            return (
                '<?xml version="1.0" encoding="UTF-8"?>'
                '<html xmlns="http://www.w3.org/1999/xhtml">'
                '<head><title>Opening chapter</title></head>'
                f'<body><div id="opening-chapter">{markup}</div></body></html>'
            )

        path = f"/fixtures/initial-display-{name}.epub"
        self.server.epub_fixtures = getattr(self.server, "epub_fixtures", {})
        self.server.epub_fixtures[path] = shell.make_epub(chapter)
        self.addCleanup(self.server.epub_fixtures.pop, path)
        page = self.browser.new_page(viewport={"width": 390, "height": 844})
        self.addCleanup(page.close)
        page.add_init_script(shell.BRIDGE + NATIVE_TARGET_BRIDGE)
        if before_load:
            before_load(page)
        origin = f"http://127.0.0.1:{self.server.server_port}"
        page.goto(f"{origin}/load/viewer-assets/foliate-js/ebook-viewer.html")
        wait_for_reader(page, 'typeof window.loadEBook === "function"')
        page.evaluate('url => loadEBook({url, layoutMode: "paginated"})', origin + path)
        wait_for_reader(
            page,
            "globalThis.reader?.view?.renderer?.getContents?.().length > 0 && reader.bookEndcap",
        )
        page.evaluate("loadLastPosition({})")
        return page

    def test_initial_display_reveals_visible_unsegmented_chapter(self):
        image_url = (
            "data:image/png;base64,"
            "iVBORw0KGgoAAAANSUhEUgAAAAIAAAACCAIAAAD91JpzAAAAGUlEQVR4AQEOAPH/"
            "ADNmzDNmzAAzZswzZswktgWViZI4ogAAAABJRU5ErkJggg=="
        )
        image = f'<img src="{image_url}" alt="" width="80" height="80"/>'
        cases = {
            "svg-image": (
                '<svg xmlns="http://www.w3.org/2000/svg" '
                'xmlns:xlink="http://www.w3.org/1999/xlink" '
                'width="80" height="80" viewBox="0 0 80 80">'
                f'<image width="80" height="80" xlink:href="{image_url}"/>'
                '</svg>',
                "svg image",
                1,
            ),
            "multiple-images": (image + image, "img", 2),
            "plain-text": ("<p>First chapter in plain text.</p>", "p", 1),
        }
        for name, (markup, selector, count) in cases.items():
            with self.subTest(chapter=name):
                page = self.open_unsegmented_first_chapter(name, markup)
                page.wait_for_function(
                    """([selector, count]) => {
                        const renderer = reader.view.renderer;
                        if (renderer.displayedIndex !== 0) return false;
                        const doc = renderer.getContents()[0]?.doc;
                        const opening = doc?.querySelector('#opening-chapter');
                        if (!opening || opening.querySelector('m-m')) return false;
                        const nodes = [...opening.querySelectorAll(selector)];
                        return nodes.length === count && nodes.every(node => {
                            if (node.localName === 'img' && !node.naturalWidth) return false;
                            if (node.localName === 'p' &&
                                node.textContent !== 'First chapter in plain text.') return false;
                            const range = doc.createRange();
                            range.selectNodeContents(node);
                            const rect = node.localName === 'p'
                                ? range.getBoundingClientRect() : node.getBoundingClientRect();
                            return rect.width > 0 && rect.height > 0
                                && rect.left < doc.defaultView.innerWidth && rect.right > 0
                                && rect.top < doc.defaultView.innerHeight && rect.bottom > 0;
                        });
                    }""",
                    arg=[selector, count],
                )
                wait_for_reader(
                    page,
                    """reader.initialDisplaySettled
                        && document.documentElement.dataset.mnbReaderRenderReady === '1'
                        && !document.body.classList.contains('loading')""",
                )
                self.assertFalse(page.evaluate(
                    "nativeMessages.some(x => x.name === 'nativeLookupHitTargetsUpdated' && x.payload.targets?.length > 0)"
                ))
                page.evaluate("reader.view.next(undefined, {allowBookEndcap: false})")
                wait_for_reader(
                    page,
                    """(() => {
                        const renderer = reader.view.renderer;
                        return renderer.displayedIndex === 1 &&
                            renderer.getContents()[0]?.doc.body.textContent.includes(
                                '昨日の午後、図書館で本を読みました。猫がいます。 two'
                            );
                    })()""",
                )

    def test_delayed_visible_image_keeps_cover_until_image_load(self):
        held_routes = []
        def hold_image_response(page):
            page.route("**/delayed-opening.png", lambda route: held_routes.append(route))

        page = self.open_unsegmented_first_chapter(
            "delayed-image",
            '<img src="delayed-opening.png" alt="" width="80" height="80"/>',
            before_load=hold_image_response,
        )
        page.wait_for_timeout(100)
        self.assertEqual(len(held_routes), 1)
        before_load = page.evaluate("""() => {
            const doc = reader.view.renderer.getContents()[0].doc;
            const image = doc.querySelector('#opening-chapter img');
            return {
                complete: image.complete,
                naturalWidth: image.naturalWidth,
                ready: document.documentElement.dataset.mnbReaderRenderReady,
                loading: document.body.classList.contains('loading'),
                settled: reader.initialDisplaySettled,
            };
        }""")
        self.assertFalse(before_load['complete'] and before_load['naturalWidth'] > 0)
        self.assertNotEqual(before_load['ready'], '1')
        self.assertTrue(before_load['loading'])
        self.assertFalse(before_load['settled'])

        png = base64.b64decode(
            "iVBORw0KGgoAAAANSUhEUgAAAAIAAAACCAIAAAD91JpzAAAAGUlEQVR4AQEOAPH/"
            "ADNmzDNmzAAzZswzZswktgWViZI4ogAAAABJRU5ErkJggg=="
        )
        held_routes[0].fulfill(status=200, content_type='image/png', body=png)
        page.wait_for_function("""() => {
            const image = reader.view.renderer.getContents()[0].doc.querySelector('#opening-chapter img');
            return image.complete && image.naturalWidth > 0
                && reader.initialDisplaySettled
                && document.documentElement.dataset.mnbReaderRenderReady === '1'
                && !document.body.classList.contains('loading');
        }""", timeout=15000)

    def test_hidden_and_offscreen_chapter_content_does_not_reveal_reader(self):
        page = self.open_unsegmented_first_chapter(
            "invisible",
            '<p id="hidden-opening" style="visibility:hidden">Hidden text.</p>'
            '<p id="offscreen-opening" style="position:absolute;top:-2000px">Offscreen text.</p>',
        )
        wait_for_reader(
            page,
            """(() => {
                const renderer = reader.view.renderer;
                if (renderer.displayedIndex !== 0) return false;
                const doc = renderer.getContents()[0]?.doc;
                const hidden = doc?.getElementById('hidden-opening');
                const offscreen = doc?.getElementById('offscreen-opening');
                return reader.hasReachedLoadingDidDisplayBoundary && hidden?.getBoundingClientRect().height > 0
                    && doc.defaultView.getComputedStyle(hidden).visibility === 'hidden'
                    && offscreen?.getBoundingClientRect().bottom < 0;
            })()""",
        )
        page.evaluate(
            "new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(resolve)))"
        )
        self.assertTrue(page.evaluate("document.body.classList.contains('loading')"))
        self.assertFalse(page.evaluate("reader.initialDisplaySettled"))
        self.assertNotEqual(
            page.evaluate("document.documentElement.dataset.mnbReaderRenderReady"), "1"
        )

    def test_geometry_refresh_during_first_display_reaches_publication_boundary(self):
        page = self.browser.new_page(viewport={'width':390,'height':844})
        self.addCleanup(page.close)
        try:
            page.add_init_script(shell.BRIDGE + """
                const fixtureFrameID = crypto.randomUUID();
                window.manabiCurrentFrameUUID = () => fixtureFrameID;
                window.manabi_nativeLookupHitTargetForSegment = (node, rects) => ({elementId:node.id,rects});
                window.webkit.messageHandlers.nativeLookupHitTargetsUpdated = {postMessage(payload) {window.top.nativeMessages.push({name:'nativeLookupHitTargetsUpdated',payload});}};
                window.displayGeometryInvalidation = null;
                const originalAdd = EventTarget.prototype.addEventListener;
                EventTarget.prototype.addEventListener = function(type, callback, options) {
                    if (type === 'didDisplay' && callback?.constructor?.name === 'AsyncFunction') {
                        const originalCallback = callback;
                        callback = function(event) {
                            const result = originalCallback.call(this, event);
                            if (!window.displayGeometryInvalidation && typeof window.manabiInvalidateVisiblePageSegmentSnapshot === 'function') {
                                const before = reader.visiblePageCollectionGeneration;
                                window.manabiInvalidateVisiblePageSegmentSnapshot('font-family-change-child');
                                window.displayGeometryInvalidation = {before,after:reader.visiblePageCollectionGeneration};
                                EventTarget.prototype.addEventListener = originalAdd;
                            }
                            return result;
                        };
                    }
                    return originalAdd.call(this, type, callback, options);
                };
            """)
            page.goto(f'http://127.0.0.1:{self.server.server_port}/load/viewer-assets/foliate-js/ebook-viewer.html')
            wait_for_reader(page, 'typeof window.loadEBook === "function"')
            page.evaluate('loadEBook({url:location.origin+"/fixture.epub",layoutMode:"paginated"})')
            wait_for_reader(page, 'globalThis.reader?.view?.renderer?.getContents?.().length > 0 && reader.bookEndcap')
            page.evaluate('loadLastPosition({})')
            wait_for_reader(page, '!!window.displayGeometryInvalidation')
            wait_for_reader(page, "reader.hasReachedLoadingDidDisplayBoundary === true && nativeMessages.some(x=>x.name==='nativeLookupHitTargetsUpdated' && x.payload.isExplicitReset === false && x.payload.targets.length > 0)", timeout=15000)
            self.assertEqual(page.evaluate('document.documentElement.dataset.mnbReaderRenderReady'), '1')
            self.assertTrue(page.evaluate('reader.initialDisplaySettled'))
        finally:
            print('DISPLAY GEOMETRY STATE',page.evaluate("""() => ({invalidation:window.displayGeometryInvalidation,ready:document.documentElement.dataset.mnbReaderRenderReady,bodyClasses:document.body.className,settled:globalThis.reader?.initialDisplaySettled,boundary:globalThis.reader?.hasReachedLoadingDidDisplayBoundary,restoreAttempt:globalThis.reader?.hasCompletedLastPositionLoadAttempt,targets:(window.nativeMessages??[]).filter(x=>x.name==='nativeLookupHitTargetsUpdated').map(x=>({reason:x.payload.reason,count:x.payload.targets?.length})),errors:(window.nativeMessages??[]).filter(x=>x.name==='readerOnError')})"""))

    def open_ready_page(self):
        page = self.browser.new_page(viewport={'width':390,'height':844})
        self.addCleanup(page.close)
        page.add_init_script(shell.BRIDGE + NATIVE_TARGET_BRIDGE + DISPLAY_COMPLETION_BRIDGE)
        page.goto(f'http://127.0.0.1:{self.server.server_port}/load/viewer-assets/foliate-js/ebook-viewer.html')
        wait_for_reader(page, 'typeof window.loadEBook === "function"')
        page.evaluate('loadEBook({url:location.origin+"/fixture.epub",layoutMode:"paginated"})')
        wait_for_reader(page, 'globalThis.reader?.view?.renderer?.getContents?.().length > 0 && reader.bookEndcap')
        page.evaluate('loadLastPosition({})')
        try:
            wait_for_reader(page, "reader.hasReachedLoadingDidDisplayBoundary && nativeMessages.some(x=>x.name==='nativeLookupHitTargetsUpdated' && x.payload.targets.length>0)")
        except Exception:
            print('SETUP STATE', page.evaluate("""() => ({ready:document.documentElement.dataset.mnbReaderRenderReady,boundary:reader.hasReachedLoadingDidDisplayBoundary,settled:reader.initialDisplaySettled,attempt:reader.hasCompletedLastPositionLoadAttempt,loading:document.body.className,restore:globalThis.__manabiRestoreInProgress,displayCount:displayCompletions.length,targets:nativeMessages.filter(x=>x.name==='nativeLookupHitTargetsUpdated'),doc:reader.view.renderer.getContents().map(x=>({index:x.index,displayed:x.isDisplayed,body:x.doc?.body?.innerText}))})"""))
            raise
        page.evaluate('Promise.all(displayCompletions)')
        return page

    def pause_display(self, page):
        page.evaluate("""() => {
            window.testRenderer = reader.view.renderer;
            window.testDocument = testRenderer.getContents()[0].doc;
            window.originalSettle = testRenderer.renderIfContainerSizeChanged;
            testRenderer.renderIfContainerSizeChanged = () => new Promise(resolve => {window.releaseDisplay = () => resolve({rendered:false,reason:'test-held'});});
            reader.hasSettledInitialPaginatorLayout = false;
            reader.hasReachedLoadingDidDisplayBoundary = false;
            reader.setLoadingIndicator(true, 'test-display');
            delete document.documentElement.dataset.mnbReaderRenderReady;
            testRenderer.dispatchEvent(new CustomEvent('didDisplay'));
            window.heldDisplay = displayCompletions.at(-1);
            testRenderer.renderIfContainerSizeChanged = originalSettle;
        }""")

    def test_closed_reader_rejects_held_display(self):
        page = self.open_ready_page()
        self.pause_display(page)
        result = page.evaluate("""async () => {
            reader.close('test-held-display');
            releaseDisplay(); await heldDisplay;
            return {boundary:reader.hasReachedLoadingDidDisplayBoundary,ready:document.documentElement.dataset.mnbReaderRenderReady};
        }""")
        self.assertFalse(result['boundary'])
        self.assertNotEqual(result.get('ready'), '1')

    def test_replaced_document_rejects_held_display(self):
        page = self.open_ready_page()
        self.pause_display(page)
        result = page.evaluate("""async () => {
            const originalContents = testRenderer.getContents;
            const replacement = document.implementation.createHTMLDocument('replacement');
            testRenderer.getContents = () => [{doc:replacement,index:0}];
            try {
                releaseDisplay(); await heldDisplay;
                return {boundary:reader.hasReachedLoadingDidDisplayBoundary,ready:document.documentElement.dataset.mnbReaderRenderReady,loading:document.body.classList.contains('loading')};
            } finally {testRenderer.getContents = originalContents;}
        }""")
        self.assertFalse(result['boundary'])
        self.assertNotEqual(result.get('ready'), '1')
        self.assertTrue(result['loading'])

    def test_newer_display_rejects_held_completion(self):
        page = self.open_ready_page()
        self.pause_display(page)
        page.evaluate("""async () => {
            reader.hasSettledInitialPaginatorLayout = true;
            testRenderer.dispatchEvent(new CustomEvent('didDisplay'));
            await displayCompletions.at(-1);
        }""")
        self.assertTrue(page.evaluate('reader.hasReachedLoadingDidDisplayBoundary'))
        # A sentinel cover belongs to subsequent work. Releasing the older
        # callback must not clear it after the newer display has completed.
        page.evaluate("""async () => {
            reader.setLoadingIndicator(true, 'new-owner-cover');
            reader.hasReachedLoadingDidDisplayBoundary = false;
            delete document.documentElement.dataset.mnbReaderRenderReady;
            releaseDisplay(); await heldDisplay;
        }""")
        self.assertTrue(page.evaluate("document.body.classList.contains('loading')"))
        self.assertFalse(page.evaluate('reader.hasReachedLoadingDidDisplayBoundary'))
        self.assertNotEqual(page.evaluate('document.documentElement.dataset.mnbReaderRenderReady'), '1')

    def test_geometry_change_at_paint_resamples_visibility(self):
        page = self.open_ready_page()
        result = page.evaluate("""async () => {
            const renderer = reader.view.renderer;
            const doc = renderer.getContents()[0].doc;
            const originalRAF = window.requestAnimationFrame;
            window.requestAnimationFrame = callback => originalRAF(timestamp => {
                window.requestAnimationFrame = originalRAF;
                doc.body.style.display = 'none';
                window.manabiInvalidateVisiblePageSegmentSnapshot('font-family-change-child');
                callback(timestamp);
            });
            reader.hasSettledInitialPaginatorLayout = true;
            reader.hasReachedLoadingDidDisplayBoundary = false;
            reader.setLoadingIndicator(true, 'test-paint');
            delete document.documentElement.dataset.mnbReaderRenderReady;
            try {
                renderer.dispatchEvent(new CustomEvent('didDisplay'));
                await displayCompletions.at(-1);
                return {boundary:reader.hasReachedLoadingDidDisplayBoundary,ready:document.documentElement.dataset.mnbReaderRenderReady,loading:document.body.classList.contains('loading')};
            } finally {
                window.requestAnimationFrame = originalRAF;
                doc.body.style.removeProperty('display');
            }
        }""")
        self.assertTrue(result['boundary'])
        self.assertNotEqual(result.get('ready'), '1')
        self.assertTrue(result['loading'])

    def test_new_document_navigation_rejects_held_display_before_commit(self):
        page = self.open_ready_page()
        self.pause_display(page)
        result = page.evaluate("""async () => {
            testRenderer.dispatchEvent(new CustomEvent('goTo', {detail:{willLoadNewIndex:true}}));
            releaseDisplay(); await heldDisplay;
            return {boundary:reader.hasReachedLoadingDidDisplayBoundary,ready:document.documentElement.dataset.mnbReaderRenderReady,loading:document.body.classList.contains('loading')};
        }""")
        self.assertFalse(result['boundary'])
        self.assertNotEqual(result.get('ready'), '1')
        self.assertTrue(result['loading'])

    def test_terminal_load_error_rejects_held_display(self):
        page = self.open_ready_page()
        self.pause_display(page)
        result = page.evaluate("""async () => {
            reader.setLoadingIndicator(false, 'loadEBook.error', {terminal:true});
            reader.close('loadEBook.error');
            delete document.documentElement.dataset.mnbReaderRenderReady;
            releaseDisplay(); await heldDisplay;
            return {boundary:reader.hasReachedLoadingDidDisplayBoundary,ready:document.documentElement.dataset.mnbReaderRenderReady};
        }""")
        self.assertFalse(result['boundary'])
        self.assertNotEqual(result.get('ready'), '1')
