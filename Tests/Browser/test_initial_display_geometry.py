"""Actual viewer first-display ownership; native lookup builder/frame IDs are explicit collaborators. Uses native-shaped target publication with prepared sidecars."""
import base64
import unittest
from threading import Event
from pathlib import Path
import textwrap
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

    def defer_image_response(self, path, status, content_type, body, *, released=False):
        requested = Event()
        release = Event()
        if released:
            release.set()
        fixtures = getattr(self.server, "image_fixtures", {})
        self.server.image_fixtures = fixtures
        fixtures[path] = (requested, release, status, content_type, body)
        self.addCleanup(fixtures.pop, path, None)
        self.addCleanup(release.set)
        return requested, release

    @staticmethod
    def no_decode_svg_readiness_init_script():
        swift_path = shell.ROOT / "Sources/LakeOfFireReader/Reader/ReaderWebMediaBridge.swift"
        source = swift_path.read_text()
        marker = "private static let svgImageReadinessScript = #\"\"\"\n"
        start = source.index(marker) + len(marker)
        end = source.index("\n    \"\"\"#", start)
        script = textwrap.dedent(source[start:end])
        native_route_guard = (
            "if (url.protocol !== 'ebook:' || url.hostname !== 'ebook' "
            "|| url.pathname !== '/processed-section') return;"
        )
        if native_route_guard not in script:
            raise AssertionError("SVG bootstrap native-route guard changed")
        script = script.replace(native_route_guard, "")
        disable_decode = """(() => {
            const prototype = globalThis.SVGImageElement?.prototype;
            if (prototype) Object.defineProperty(prototype, 'decode', { configurable: true, value: undefined });
        })();"""
        return disable_decode + script

    def delayed_image_response(self, path, *, status=200, content_type="image/png", body=None, released=False):
        if body is None:
            body = base64.b64decode(
                "iVBORw0KGgoAAAANSUhEUgAAAAIAAAACCAIAAAD91JpzAAAAGUlEQVR4AQEOAPH/"
                "ADNmzDNmzAAzZswzZswktgWViZI4ogAAAABJRU5ErkJggg=="
            )
        requested, release = self.defer_image_response(
            path, status, content_type, body, released=released
        )
        return requested, release, f"http://127.0.0.1:{self.server.server_port}{path}"

    def open_unsegmented_first_chapter(self, name, markup, additional_init_script=""):
        def chapter(chapter_name):
            if chapter_name == "two":
                return shell.prepared_chapter(chapter_name)
            return (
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
        page.add_init_script(shell.BRIDGE + NATIVE_TARGET_BRIDGE + additional_init_script)
        origin = f"http://127.0.0.1:{self.server.server_port}"
        page.goto(f"{origin}/load/viewer-assets/foliate-js/ebook-viewer.html")
        wait_for_reader(page, 'typeof window.loadEBook === "function"')
        page.evaluate('url => loadEBook({url, layoutMode: "paginated"})', origin + path)
        wait_for_reader(page, "reader?.view?.renderer?.getContents?.().length > 0 && reader.bookEndcap")
        page.evaluate("loadLastPosition({})")
        return page

    def test_first_display_reveals_visible_unsegmented_content(self):
        image_url = (
            "data:image/png;base64,"
            "iVBORw0KGgoAAAANSUhEUgAAAAIAAAACCAIAAAD91JpzAAAAGUlEQVR4AQEOAPH/"
            "ADNmzDNmzAAzZswzZswktgWViZI4ogAAAABJRU5ErkJggg=="
        )
        image = f'<img src="{image_url}" alt="" width="80" height="80"/>'
        cases = {
            "svg-image": (
                '<svg xmlns="http://www.w3.org/2000/svg" xmlns:xlink="http://www.w3.org/1999/xlink"'
                ' width="80" height="80" viewBox="0 0 80 80">'
                f'<image width="80" height="80" xlink:href="{image_url}"/></svg>'
            ),
            "multiple-images": image + image,
            "plain-text": "<p>First chapter in plain text.</p>",
        }
        for name, markup in cases.items():
            with self.subTest(chapter=name):
                page = self.open_unsegmented_first_chapter(name, markup)
                wait_for_reader(
                    page,
                    """reader.view.renderer.displayedIndex === 0 && reader.initialDisplaySettled
                        && document.documentElement.dataset.mnbReaderRenderReady === '1'
                        && !document.body.classList.contains('loading')""",
                )
                self.assertTrue(page.evaluate(
                    """!!reader.view.renderer.getContents()[0]?.doc.getElementById('opening-chapter')"""
                ))
                self.assertFalse(page.evaluate(
                    "nativeMessages.some(x => x.name === 'nativeLookupHitTargetsUpdated' && x.payload.targets?.length)"
                ))
                page.evaluate("reader.view.next(undefined, {allowBookEndcap: false})")
                wait_for_reader(page, "reader.view.renderer.displayedIndex === 1")

    def test_hidden_and_offscreen_first_chapter_does_not_reveal_reader(self):
        page = self.open_unsegmented_first_chapter(
            "invisible",
            '<p id="hidden-opening" style="visibility:hidden">Hidden text.</p>'
            '<p id="offscreen-opening" style="position:absolute;top:-2000px">Offscreen text.</p>',
        )
        wait_for_reader(page, """(() => {
            const renderer = reader.view.renderer;
            const doc = renderer.getContents()[0]?.doc;
            const hidden = doc?.getElementById('hidden-opening');
            const offscreen = doc?.getElementById('offscreen-opening');
            return renderer.displayedIndex === 0 && reader.hasReachedLoadingDidDisplayBoundary
                && hidden?.getBoundingClientRect().height > 0
                && doc.defaultView.getComputedStyle(hidden).visibility === 'hidden'
                && offscreen?.getBoundingClientRect().bottom < 0;
        })()""")
        page.evaluate("new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(resolve)))")
        self.assertFalse(page.evaluate("reader.initialDisplaySettled"))
        self.assertTrue(page.evaluate("document.body.classList.contains('loading')"))
        self.assertNotEqual(page.evaluate("document.documentElement.dataset.mnbReaderRenderReady"), "1")

    def test_delayed_opening_image_keeps_cover_until_it_is_loaded(self):
        page = self.open_unsegmented_first_chapter(
            "delayed-image",
            '<img id="delayed-opening-image" alt="" width="80" height="80"/>',
        )
        wait_for_reader(page, "reader.hasReachedLoadingDidDisplayBoundary")
        self.assertTrue(page.evaluate("document.body.classList.contains('loading')"))
        self.assertFalse(page.evaluate("reader.initialDisplaySettled"))
        self.assertNotEqual(page.evaluate("document.documentElement.dataset.mnbReaderRenderReady"), "1")

        image_url = (
            "data:image/png;base64,"
            "iVBORw0KGgoAAAANSUhEUgAAAAIAAAACCAIAAAD91JpzAAAAGUlEQVR4AQEOAPH/"
            "ADNmzDNmzAAzZswzZswktgWViZI4ogAAAABJRU5ErkJggg=="
        )
        page.evaluate("""src => {
            const doc = reader.view.renderer.getContents()[0].doc;
            doc.getElementById('delayed-opening-image').src = src;
        }""", image_url)
        wait_for_reader(page, """(() => {
            const doc = reader.view.renderer.getContents()[0].doc;
            const image = doc.getElementById('delayed-opening-image');
            return image.complete && image.naturalWidth > 0 && reader.initialDisplaySettled
                && document.documentElement.dataset.mnbReaderRenderReady === '1'
                && !document.body.classList.contains('loading');
        })()""")

    def test_visible_intrinsic_opening_image_waits_for_size(self):
        self.assert_opening_image_settles(
            "intrinsic-image", '<img id="opening-image" alt=""/>',
            "data:image/png;base64,"
            "iVBORw0KGgoAAAANSUhEUgAAAAIAAAACCAIAAAD91JpzAAAAGUlEQVR4AQEOAPH/"
            "ADNmzDNmzAAzZswzZswktgWViZI4ogAAAABJRU5ErkJggg==",
            expect_decoded=True,
        )

    def test_visible_failed_opening_image_unblocks_page_turn(self):
        page = self.assert_opening_image_settles(
            "failed-image", '<img id="opening-image" alt="Cover illustration unavailable" width="80" height="80"/>',
            "data:image/png;base64,YmFk", expect_decoded=False,
        )
        page.evaluate("reader.view.next(undefined, {allowBookEndcap: false})")
        wait_for_reader(page, "reader.view.renderer.displayedIndex === 1")

    def assert_opening_image_settles(self, name, markup, source, *, expect_decoded):
        page = self.open_unsegmented_first_chapter(name, markup)
        wait_for_reader(page, "reader.hasReachedLoadingDidDisplayBoundary")
        self.assertTrue(page.evaluate("document.body.classList.contains('loading')"))
        if expect_decoded:
            self.assertEqual(page.evaluate(
                "reader.view.renderer.getContents()[0].doc.getElementById('opening-image')"
                ".getBoundingClientRect().width"
            ), 0)
        page.evaluate("""src => {
            const doc = reader.view.renderer.getContents()[0].doc;
            doc.getElementById('opening-image').src = src;
        }""", source)
        wait_for_reader(page, """(() => {
            const doc = reader.view.renderer.getContents()[0].doc;
            return doc.getElementById('opening-image').complete
                && reader.initialDisplaySettled
                && document.documentElement.dataset.mnbReaderRenderReady === '1'
                && !document.body.classList.contains('loading');
        })()""")
        self.assertEqual(page.evaluate(
            "reader.view.renderer.getContents()[0].doc.getElementById('opening-image').naturalWidth > 0"
        ), expect_decoded)
        return page
    def test_delayed_svg_image_keeps_cover_until_decode(self):
        image_url = (
            "data:image/png;base64,"
            "iVBORw0KGgoAAAANSUhEUgAAAAIAAAACCAIAAAD91JpzAAAAGUlEQVR4AQEOAPH/"
            "ADNmzDNmzAAzZswzZswktgWViZI4ogAAAABJRU5ErkJggg=="
        )
        decode_gate = """(() => {
            const prototype = globalThis.SVGImageElement?.prototype;
            if (!prototype) return;
            const originalDecode = prototype.decode;
            prototype.decode = function(...args) {
                if (this.id !== 'delayed-opening-svg-image') {
                    return typeof originalDecode === 'function'
                        ? originalDecode.apply(this, args) : Promise.resolve();
                }
                const image = this;
                window.__manabiSVGDecodeStarted = true;
                if (!window.__manabiSVGDecodePromise) {
                    window.__manabiSVGDecodePromise = new Promise((resolve, reject) => {
                        window.__manabiReleaseSVGDecode = () => {
                            if (typeof originalDecode !== 'function') {
                                resolve();
                                return;
                            }
                            originalDecode.apply(image, args).then(resolve, reject);
                        };
                    });
                }
                return window.__manabiSVGDecodePromise;
            };
        })();"""
        markup = (
            '<svg xmlns="http://www.w3.org/2000/svg" width="80" height="80">'
            f'<image id="delayed-opening-svg-image" width="80" height="80" href="{image_url}"/>'
            '</svg>'
        )
        page = self.open_unsegmented_first_chapter(
            "delayed-svg-image", markup, additional_init_script=decode_gate
        )
        wait_for_reader(page, "reader.hasReachedLoadingDidDisplayBoundary")
        wait_for_reader(page, "reader.view.renderer.getContents()[0].doc.defaultView.__manabiSVGDecodeStarted === true")
        self.assertTrue(page.evaluate("document.body.classList.contains('loading')"))
        self.assertFalse(page.evaluate("reader.initialDisplaySettled"))
        self.assertNotEqual(page.evaluate("document.documentElement.dataset.mnbReaderRenderReady"), "1")

        page.evaluate("reader.view.renderer.getContents()[0].doc.defaultView.__manabiReleaseSVGDecode()")
        wait_for_reader(page, """reader.initialDisplaySettled
            && document.documentElement.dataset.mnbReaderRenderReady === '1'
            && !document.body.classList.contains('loading')""")

    def test_no_decode_svg_readiness_tracks_delayed_displayed_element(self):
        requested, release, image_url = self.delayed_image_response('/fixtures/no-decode-delayed.svg.png')
        page = self.open_unsegmented_first_chapter(
            "no-decode-delayed-svg-image",
            '<svg xmlns="http://www.w3.org/2000/svg" width="80" height="80">'
            '<image id="delayed-opening-svg-image" width="80" height="80"/>'
            '</svg>',
            additional_init_script=self.no_decode_svg_readiness_init_script(),
        )
        wait_for_reader(page, "reader.hasReachedLoadingDidDisplayBoundary === true")
        self.assertTrue(page.evaluate('document.body.classList.contains("loading")'))
        self.assertFalse(page.evaluate('reader.initialDisplaySettled'))
        page.evaluate("""src => {
            const image = reader.view.renderer.getContents()[0].doc.getElementById('delayed-opening-svg-image');
            image.setAttribute('href', src);
        }""", image_url)
        self.assertTrue(requested.wait(timeout=5), "the displayed SVG resource request did not start")
        page.evaluate("""() => {
            const doc = reader.view.renderer.getContents()[0].doc;
            const image = doc.getElementById('delayed-opening-svg-image');
            image.dispatchEvent(new Event('load'));
        }""")
        self.assertIsNone(page.evaluate("""() => {
            const doc = reader.view.renderer.getContents()[0].doc;
            return doc.defaultView.__manabiSVGImageReadiness.stateFor(
                doc.getElementById('delayed-opening-svg-image')
            );
        }"""), "an untrusted synthetic load must not populate SVG readiness")
        self.assertTrue(page.evaluate('document.body.classList.contains("loading")'))
        release.set()
        wait_for_reader(page, """(() => {
            const doc = reader.view.renderer.getContents()[0].doc;
            const image = doc.getElementById('delayed-opening-svg-image');
            const state = doc.defaultView.__manabiSVGImageReadiness.stateFor(image);
            return state?.status === 'loaded' && reader.initialDisplaySettled
                && document.documentElement.dataset.mnbReaderRenderReady === '1'
                && !document.body.classList.contains('loading');
        })()""")

    def test_no_decode_svg_readiness_recognizes_cached_displayed_element(self):
        requested, _release, image_url = self.delayed_image_response(
            '/fixtures/no-decode-cached.svg.png', released=True
        )
        page = self.open_unsegmented_first_chapter(
            "no-decode-cached-svg-image",
            '<svg xmlns="http://www.w3.org/2000/svg" width="80" height="80">'
            f'<image id="cached-opening-svg-image" width="80" height="80" href="{image_url}"/>'
            '</svg>',
            additional_init_script=self.no_decode_svg_readiness_init_script(),
        )
        self.assertTrue(requested.wait(timeout=5), "the cached SVG resource request did not start")
        wait_for_reader(page, """(() => {
            const doc = reader.view.renderer.getContents()[0].doc;
            const image = doc.getElementById('cached-opening-svg-image');
            const state = doc.defaultView.__manabiSVGImageReadiness.stateFor(image);
            return state?.status === 'loaded' && reader.initialDisplaySettled
                && document.documentElement.dataset.mnbReaderRenderReady === '1'
                && !document.body.classList.contains('loading');
        })()""")

    def test_no_decode_broken_svg_stays_fenced_until_visible_text_fallback(self):
        requested, release, image_url = self.delayed_image_response(
            '/fixtures/no-decode-broken.svg.png', status=404, body=b'', released=True
        )
        page = self.open_unsegmented_first_chapter(
            "no-decode-broken-svg-image",
            '<svg xmlns="http://www.w3.org/2000/svg" width="80" height="80">'
            '<image id="broken-opening-svg-image" width="80" height="80"/>'
            '</svg><p id="svg-text-fallback" style="display:none">日本語の本文</p>',
            additional_init_script=self.no_decode_svg_readiness_init_script(),
        )
        wait_for_reader(page, "reader.hasReachedLoadingDidDisplayBoundary === true")
        self.assertTrue(page.evaluate('document.body.classList.contains("loading")'))
        page.evaluate("""src => {
            const image = reader.view.renderer.getContents()[0].doc.getElementById('broken-opening-svg-image');
            image.setAttribute('href', src);
        }""", image_url)
        self.assertTrue(requested.wait(timeout=5), "the broken SVG resource request did not start")
        release.set()
        wait_for_reader(page, """(() => {
            const doc = reader.view.renderer.getContents()[0].doc;
            const image = doc.getElementById('broken-opening-svg-image');
            return doc.defaultView.__manabiSVGImageReadiness.stateFor(image)?.status === 'error';
        })()""")
        self.assertTrue(page.evaluate('document.body.classList.contains("loading")'))
        self.assertNotEqual(page.evaluate("document.documentElement.dataset.mnbReaderRenderReady"), "1")
        page.evaluate("""() => {
            const doc = reader.view.renderer.getContents()[0].doc;
            doc.getElementById('svg-text-fallback').style.display = 'block';
            reader.settleInitialDisplayFromVisibleContent('test-svg-error-text-fallback');
        }""")
        wait_for_reader(page, """reader.initialDisplaySettled
            && document.documentElement.dataset.mnbReaderRenderReady === '1'
            && !document.body.classList.contains('loading')""")

    def test_no_decode_single_broken_svg_releases_after_trusted_error(self):
        requested, release, image_url = self.delayed_image_response(
            '/fixtures/no-decode-single-broken.svg.png', status=404, body=b''
        )
        replacement_requested, replacement_release, replacement_url = self.delayed_image_response(
            '/fixtures/no-decode-replacement.svg.png'
        )
        page = self.open_unsegmented_first_chapter(
            "no-decode-single-broken-svg-image",
            '<svg xmlns="http://www.w3.org/2000/svg" width="80" height="80">'
            '<title>Cover illustration</title><desc>Full page illustration</desc>'
            '<image id="single-broken-opening-svg-image" width="80" height="80"/>'
            '</svg>',
            additional_init_script=self.no_decode_svg_readiness_init_script(),
        )
        wait_for_reader(page, "reader.hasReachedLoadingDidDisplayBoundary === true")
        self.assertTrue(page.evaluate('document.body.classList.contains("loading")'))
        page.evaluate("""src => {
            const image = reader.view.renderer.getContents()[0].doc.getElementById(
                'single-broken-opening-svg-image'
            );
            image.setAttribute('href', src);
        }""", image_url)
        self.assertTrue(requested.wait(timeout=5), "the broken SVG resource request did not start")
        page.evaluate("""() => {
            const doc = reader.view.renderer.getContents()[0].doc;
            doc.getElementById('single-broken-opening-svg-image')
                .dispatchEvent(new Event('error'));
        }""")
        self.assertIsNone(page.evaluate("""() => {
            const doc = reader.view.renderer.getContents()[0].doc;
            return doc.defaultView.__manabiSVGImageReadiness.stateFor(
                doc.getElementById('single-broken-opening-svg-image')
            );
        }"""), "an untrusted synthetic error must not populate SVG readiness")
        self.assertTrue(page.evaluate('document.body.classList.contains("loading")'))
        release.set()
        wait_for_reader(page, """(() => {
            const doc = reader.view.renderer.getContents()[0].doc;
            const image = doc.getElementById('single-broken-opening-svg-image');
            return doc.defaultView.__manabiSVGImageReadiness.stateFor(image)?.status === 'error'
                && doc.querySelector('[data-mnb-svg-image-failure-recovery]')?.textContent === 'Image unavailable'
                && reader.initialDisplaySettled
                && document.documentElement.dataset.mnbReaderRenderReady === '1'
                && !document.body.classList.contains('loading');
        })()""")
        page.evaluate("""src => {
            reader.view.renderer.getContents()[0].doc
                .getElementById('single-broken-opening-svg-image').setAttribute('href', src);
        }""", replacement_url)
        wait_for_reader(page, "!reader.view.renderer.getContents()[0].doc.querySelector('[data-mnb-svg-image-failure-recovery]')")
        self.assertTrue(replacement_requested.wait(timeout=5), "the replacement SVG resource request did not start")
        replacement_release.set()
        wait_for_reader(page, """(() => {
            const doc = reader.view.renderer.getContents()[0].doc;
            const image = doc.getElementById('single-broken-opening-svg-image');
            return doc.defaultView.__manabiSVGImageReadiness.stateFor(image)?.status === 'loaded'
                && !doc.querySelector('[data-mnb-svg-image-failure-recovery]');
        })()""")

    def test_svg_failure_recovery_is_scoped_to_current_page(self):
        requested, release, image_url = self.delayed_image_response(
            '/fixtures/relocation-broken.svg.png', status=404, body=b''
        )
        page = self.open_unsegmented_first_chapter(
            "svg-recovery-page-relocation",
            '<svg xmlns="http://www.w3.org/2000/svg" width="80" height="80">'
            '<image id="relocation-broken-image" width="80" height="80"/>'
            '</svg><div style="break-before:page;page-break-before:always">'
            '<p id="relocation-readable-page">Readable text after the failed cover.</p></div>',
            additional_init_script=self.no_decode_svg_readiness_init_script(),
        )
        wait_for_reader(page, "reader.hasReachedLoadingDidDisplayBoundary === true")
        page.evaluate("""src => reader.view.renderer.getContents()[0].doc
            .getElementById('relocation-broken-image').setAttribute('href', src)""", image_url)
        self.assertTrue(requested.wait(timeout=5), "the broken SVG resource request did not start")
        release.set()
        wait_for_reader(page, """(() => {
            const doc = reader.view.renderer.getContents()[0].doc;
            return doc.querySelector('[data-mnb-svg-image-failure-recovery]')
                && reader.initialDisplaySettled;
        })()""")
        starting_page = page.evaluate('reader.navHUD.rendererPageSnapshot.current')
        self.assertIsInstance(starting_page, int)
        page.evaluate('() => reader.view.renderer.next()')
        wait_for_reader(page, f"reader.navHUD.rendererPageSnapshot.current > {starting_page}")
        page.wait_for_timeout(250)
        state = page.evaluate("""(() => {
            const doc = reader.view.renderer.getContents()[0].doc;
            const paragraph = doc.getElementById('relocation-readable-page');
            const rect = paragraph?.getBoundingClientRect();
            return {
                hasRecovery: !!doc.querySelector('[data-mnb-svg-image-failure-recovery]'),
                page: reader.navHUD.rendererPageSnapshot.current,
                total: reader.navHUD.rendererPageSnapshot.total,
                rect: rect ? { top: rect.top, bottom: rect.bottom, height: rect.height } : null,
                loading: document.body.classList.contains('loading'),
            };
        })()""")
        self.assertFalse(state['hasRecovery'], state)
        self.assertTrue(
            state['rect'] and state['rect']['bottom'] > 0 and state['rect']['top'] < 844,
            state,
        )

    def test_sibling_svg_href_replacement_does_not_clear_owned_failure(self):
        first_requested, first_release, first_url = self.delayed_image_response(
            '/fixtures/first-sibling-broken.svg.png', status=404, body=b''
        )
        second_requested, second_release, second_url = self.delayed_image_response(
            '/fixtures/second-sibling-broken.svg.png', status=404, body=b''
        )
        replacement_requested, replacement_release, replacement_url = self.delayed_image_response(
            '/fixtures/second-sibling-retry.svg.png', status=404, body=b''
        )
        page = self.open_unsegmented_first_chapter(
            "svg-recovery-sibling-href",
            '<svg xmlns="http://www.w3.org/2000/svg" width="120" height="60">'
            '<image id="first-broken-sibling" width="60" height="60"/>'
            '<image id="second-broken-sibling" x="60" width="60" height="60"/>'
            '</svg>',
            additional_init_script=self.no_decode_svg_readiness_init_script(),
        )
        wait_for_reader(page, "reader.hasReachedLoadingDidDisplayBoundary === true")
        page.evaluate("""urls => {
            const doc = reader.view.renderer.getContents()[0].doc;
            doc.getElementById('first-broken-sibling').setAttribute('href', urls[0]);
            doc.getElementById('second-broken-sibling').setAttribute('href', urls[1]);
        }""", [first_url, second_url])
        self.assertTrue(first_requested.wait(timeout=5), "first SVG request did not start")
        self.assertTrue(second_requested.wait(timeout=5), "second SVG request did not start")
        first_release.set()
        wait_for_reader(page, """(() => {
            const doc = reader.view.renderer.getContents()[0].doc;
            return doc.defaultView.__manabiSVGImageReadiness.stateFor(
                doc.getElementById('first-broken-sibling')
            )?.status === 'error';
        })()""")
        second_release.set()
        wait_for_reader(page, """(() => {
            const doc = reader.view.renderer.getContents()[0].doc;
            return doc.querySelector('[data-mnb-svg-image-failure-recovery]')?.textContent === 'Image unavailable';
        })()""")
        page.evaluate("""src => reader.view.renderer.getContents()[0].doc
            .getElementById('second-broken-sibling').setAttribute('href', src)""", replacement_url)
        self.assertTrue(replacement_requested.wait(timeout=5), "replacement SVG request did not start")
        wait_for_reader(page, """(() => {
            const doc = reader.view.renderer.getContents()[0].doc;
            return doc.defaultView.__manabiSVGImageReadiness.stateFor(
                doc.getElementById('second-broken-sibling')
            ) === null && doc.querySelector('[data-mnb-svg-image-failure-recovery]')
                ?.textContent === 'Image unavailable';
        })()""")
        replacement_release.set()
        wait_for_reader(page, """(() => {
            const doc = reader.view.renderer.getContents()[0].doc;
            return doc.defaultView.__manabiSVGImageReadiness.stateFor(
                doc.getElementById('second-broken-sibling')
            )?.status === 'error' && doc.querySelector('[data-mnb-svg-image-failure-recovery]')
                ?.textContent === 'Image unavailable';
        })()""")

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
