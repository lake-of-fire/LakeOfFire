"""Actual viewer first-display ownership; native lookup builder/frame IDs are explicit collaborators. Uses native-shaped target publication with prepared sidecars."""
import base64
import unittest
import zipfile
from io import BytesIO
from threading import Event
import test_book_endcap_shell as shell
from browser_wait import wait_for_reader

NATIVE_TARGET_BRIDGE = """
    window.nativeLoadingStates = [];
    window.webkit.messageHandlers.ebookNativeOverlayState = {postMessage(payload) {
        nativeMessages.push({name: 'ebookNativeOverlayState', payload});
        if (nativeLoadingStates.at(-1) !== payload.isLoading) nativeLoadingStates.push(payload.isLoading);
    }};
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

    @staticmethod
    def svg_readiness_init_script(*, without_decode=True):
        # Browser fixtures use a loopback origin and blob XHTML in place of
        # the native viewer's ebook scheme and processed-section route.
        script = (shell.ASSETS / 'ebook-svg-image-readiness.js').read_text()
        disable_decode = '''(() => {
            const prototype = globalThis.SVGImageElement?.prototype;
            if (prototype) Object.defineProperty(prototype, 'decode', { configurable: true, value: undefined });
        })();''' if without_decode else ''
        return disable_decode + script + '''(
            url => url.protocol === 'http:' && url.hostname === '127.0.0.1',
            url => url.protocol === 'blob:' && document.contentType !== 'image/svg+xml'
        );'''

    def defer_image_response(self, path, status, content_type, body):
        requested = Event()
        release = Event()
        fixtures = getattr(self.server, "image_fixtures", {})
        self.server.image_fixtures = fixtures
        fixtures[path] = (requested, release, status, content_type, body)
        self.addCleanup(fixtures.pop, path, None)
        self.addCleanup(release.set)
        return requested, release

    def open_unsegmented_first_chapter(
        self, name, markup, before_first_display=None, init_script_extra="", *, wrap_chapter=True, second_markup=None
    ):
        def chapter(chapter_name):
            if chapter_name == "two" and second_markup is None:
                return shell.prepared_chapter(chapter_name)
            content = second_markup if chapter_name == "two" else markup
            body = f'<div id="opening-chapter">{content}</div>' if wrap_chapter else content
            return (
                '<?xml version="1.0" encoding="UTF-8"?>'
                '<html xmlns="http://www.w3.org/1999/xhtml">'
                '<head><title>Opening chapter</title></head>'
                f'<body>{body}</body></html>'
            )

        path = f"/fixtures/initial-display-{name}.epub"
        self.server.epub_fixtures = getattr(self.server, "epub_fixtures", {})
        self.server.epub_fixtures[path] = shell.make_epub(chapter)
        self.addCleanup(self.server.epub_fixtures.pop, path)
        page = self.browser.new_page(viewport={"width": 390, "height": 844})
        self.addCleanup(page.close)
        page.add_init_script(shell.BRIDGE + NATIVE_TARGET_BRIDGE + init_script_extra)
        origin = f"http://127.0.0.1:{self.server.server_port}"
        page.goto(f"{origin}/load/viewer-assets/foliate-js/ebook-viewer.html")
        wait_for_reader(page, 'typeof window.loadEBook === "function"')
        page.evaluate('url => loadEBook({url, layoutMode: "paginated"})', origin + path)
        wait_for_reader(
            page,
            "globalThis.reader?.view?.renderer?.getContents?.().length > 0 && reader.bookEndcap",
        )
        if before_first_display is not None:
            before_first_display(page)
        page.evaluate("loadLastPosition({})")
        return page

    def open_fixed_layout_svg(self, name, markup, *, init_script='',
                              geometry='width="600" height="800" viewBox="0 0 600 800"'):
        output = BytesIO()
        with zipfile.ZipFile(BytesIO(shell.make_epub())) as source, zipfile.ZipFile(output, 'w') as archive:
            for entry in source.infolist():
                data = source.read(entry)
                if entry.filename == 'OPS/book.opf':
                    data = data.decode().replace('id="one" href="one.xhtml" media-type="application/xhtml+xml"',
                        'id="one" href="opening.svg" media-type="image/svg+xml"').replace(
                        '<itemref idref="two"/>', '').replace('</metadata>',
                        '<meta property="rendition:layout">pre-paginated</meta></metadata>').encode()
                archive.writestr(entry, data)
            archive.writestr('OPS/opening.svg', f'<svg xmlns="http://www.w3.org/2000/svg" {geometry}>'
                '<title>Description</title>'
                + markup + '</svg>')
        path = f'/fixtures/fixed-opening-{name}.epub'
        self.server.epub_fixtures = getattr(self.server, 'epub_fixtures', {})
        self.server.epub_fixtures[path] = output.getvalue()
        self.addCleanup(self.server.epub_fixtures.pop, path)
        page = self.browser.new_page(viewport={'width': 390, 'height': 844})
        self.addCleanup(page.close)
        page.add_init_script(shell.BRIDGE + init_script)
        page.goto(f'http://127.0.0.1:{self.server.server_port}/load/viewer-assets/foliate-js/ebook-viewer.html')
        wait_for_reader(page, 'typeof window.loadEBook === "function"')
        page.evaluate('(path) => loadEBook({url:location.origin+path, layoutMode:"paginated"})', path)
        page.evaluate('loadLastPosition({cfi:reader.view.book.sections[0].cfi, stateSettleTimeoutMs:1500})')
        wait_for_reader(page, 'reader.initialDisplaySettled && !document.body.classList.contains("loading")')
        return page

    def test_single_media_normalization_counts_visible_content(self):
        image_url = ('data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAIAAAACCAIAAAD91Jpz'
                     'AAAAGUlEQVR4AQEOAPH/ADNmzDNmzAAzZswzZswktgWViZI4ogAAAABJRU5ErkJggg==')
        image = f'<img src="{image_url}" width="80" height="80" alt="Cover"/>'
        svg = (
            '<svg xmlns="http://www.w3.org/2000/svg" width="80" height="80">'
            '<title>Book cover</title><desc>Illustration</desc><metadata>Publisher</metadata>'
            f'<image width="80" height="80" href="{image_url}"/></svg>'
        )
        cases = {
            'picture': (f'<div id="reader-content"><picture>{image}</picture></div>', True),
            'single-wrapper': (f'<div data-mnb-reader-content-root="true" class="mnb-media-wrapper">'
                               f'{image}</div>', True),
            'mixed-wrapper': (f'<div data-mnb-reader-content-root="true" class="mnb-media-wrapper">'
                              f'{image}<p>Caption</p></div>', False),
            'nested-wrapper': (f'<div data-mnb-reader-content-root="true">'
                               f'<p class="mnb-media-wrapper">{image}</p><p>Text</p></div>', False),
            'single-legacy-wrapper': (f'<div id="reader-content"><p class="mnb-media-wrapper">'
                                      f'{image}</p></div>', True),
            'svg': (svg.replace('<svg ', '<svg data-mnb-reader-content-root="true" '), True),
            'caption': (f'<div id="reader-content">{svg}<p>Chapter text</p></div>', False),
            'svg-text': ('<div id="reader-content">'
                         + svg.replace('</svg>', '<text y="20">Title</text></svg>') + '</div>', False),
            'siblings': (f'<div data-mnb-reader-content-root="true">'
                         f'<div id="reader-content">{image}</div>{image}</div>', False),
        }
        for name, (markup, expected) in cases.items():
            with self.subTest(name=name):
                page = self.open_unsegmented_first_chapter(
                    'media-layout-' + name, markup, wrap_chapter=False,
                    init_script_extra=self.svg_readiness_init_script(),
                )
                wait_for_reader(page, 'reader.initialDisplaySettled && !document.body.classList.contains("loading")')
                state = page.evaluate("""() => {
                    const doc = reader.view.renderer.getContents()[0].doc
                    const wrapper = doc.querySelector('.mnb-media-wrapper')
                    if (wrapper) {
                        doc.body.classList.add('reader-vertical-writing')
                        wrapper.style.breakInside = 'avoid'
                    }
                    return {
                        wrapperBreak: wrapper && doc.defaultView.getComputedStyle(wrapper).breakInside,
                        normalized: doc.body.classList.contains('reader-is-single-media-element-without-text'),
                        description: doc.querySelector('svg desc')?.textContent,
                    }
                }""")
                self.assertEqual(state['normalized'], expected, state)
                if name.endswith('-wrapper'):
                    self.assertEqual(state['wrapperBreak'], 'avoid' if expected else 'auto', state)
                if name == 'svg':
                    self.assertEqual(state['description'], 'Illustration')
                page.close()

    def test_fixed_layout_svg_keeps_bottom_corner_visible_after_rotation(self):
        for name, geometry, width, height in [
            ('absolute', 'width="1200" height="800"', 1200, 800),
            ('scaled', 'width="1200px" height="800px" viewBox="0 0 600 400"', 600, 400),
            ('css', 'width="2400" height="1600" style="width:1200px;height:800px" viewBox="0 0 600 400"', 600, 400),
            ('css-relative', 'width="2400" height="1600" style="width:100%;height:100%" viewBox="0 0 1200 800"', 1200, 800),
            ('width-only', 'width="1200" viewBox="0 0 600 400"', 600, 400),
            ('height-only', 'height="800" viewBox="0 0 600 400"', 600, 400),
            ('relative', 'width="100%" height="100%" viewBox="0 0 1200 800"', 1200, 800),
        ]:
            with self.subTest(name=name):
                page = self.open_fixed_layout_svg(name,
                    f'<rect id="corner" x="{width - 50}" y="{height - 50}" width="45" height="45"/>',
                    geometry=geometry)
                for landscape in [False, True]:
                    if landscape:
                        page.set_viewport_size({'width': 844, 'height': 390})
                        wait_for_reader(page, 'reader.view.renderer.clientWidth > reader.view.renderer.clientHeight')
                    bounds = page.evaluate("""async () => {
                        await new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(resolve)))
                        const renderer = reader.view.renderer
                        const {doc, iframe} = renderer.getContents()[0]
                        const corner = doc.getElementById('corner').getBoundingClientRect()
                        const frame = iframe.getBoundingClientRect()
                        const viewport = renderer.getBoundingClientRect()
                        return [doc.defaultView.innerWidth, doc.defaultView.innerHeight,
                            corner.right, corner.bottom, frame.width, frame.height, viewport.width, viewport.height]
                    }""")
                    w, h, right, bottom, frame_w, frame_h, available_w, available_h = bounds
                    self.assertEqual((w, h), (1200, 800))
                    self.assertTrue(w - 12 <= right <= w and h - 12 <= bottom <= h)
                    self.assertGreater(frame_w, 0)
                    self.assertAlmostEqual(frame_w / frame_h, 1.5, places=2)
                    self.assertLessEqual(frame_w, available_w + 1)
                    self.assertLessEqual(frame_h, available_h + 1)
                page.close()

    def test_fixed_layout_svg_spine_with_visible_cdata_releases_cover(self):
        page = self.open_fixed_layout_svg('cdata', '<text x="25" y="40"><![CDATA[Opening text.]]></text>')
        self.assertTrue(page.evaluate("""() => {
            const doc = reader.view.renderer.getContents().find(content => content.index === 0).doc
            const node = doc.querySelector('text').firstChild
            const range = doc.createRange()
            range.selectNodeContents(node)
            return doc.contentType === 'image/svg+xml' && node.nodeType === Node.CDATA_SECTION_NODE
                && range.getBoundingClientRect().width > 0
                && document.documentElement.dataset.mnbReaderRenderReady === '1'
        }"""))

    def test_fixed_layout_svg_spine_settles_embedded_images(self):
        valid = ('data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAIAAAACCAIAAAD91Jpz'
                 'AAAAGUlEQVR4AQEOAPH/ADNmzDNmzAAzZswzZswktgWViZI4ogAAAABJRU5ErkJggg==')
        for name, url, status, without_decode in [
            ('image', valid, 'loaded', False),
            ('broken', 'data:image/png;base64,bm90LWFuLWltYWdl', 'error', True),
        ]:
            with self.subTest(name=name):
                page = self.open_fixed_layout_svg(name, f'<image width="250" height="250" href="{url}"/>',
                    init_script=self.svg_readiness_init_script(without_decode=without_decode))
                result = page.evaluate("""() => {
                    const doc = reader.view.renderer.getContents().find(content => content.index === 0).doc
                    const page = doc.defaultView.frameElement.parentElement
                    const recovery = page.querySelector('[data-mnb-image-failure-recovery]')
                    return {
                        status: doc.defaultView.__manabiSVGImageReadiness.stateFor(doc.querySelector('image'))?.status,
                        recovery: recovery?.getBoundingClientRect().width > 0 ? recovery.textContent : null,
                        ready: document.documentElement.dataset.mnbReaderRenderReady
                    }
                }""")
                self.assertEqual(result, {'status': status, 'recovery': 'Image unavailable' if status == 'error' else None,
                                          'ready': '1'})
                if status == 'error':
                    page.evaluate("""url => reader.view.renderer.getContents()[0].doc
                        .querySelector('image').setAttribute('href', url)""", valid)
                    wait_for_reader(page, """(() => {
                        const doc = reader.view.renderer.getContents()[0].doc
                        return doc.defaultView.__manabiSVGImageReadiness.stateFor(doc.querySelector('image'))?.status === 'loaded'
                            && !doc.defaultView.frameElement.parentElement.querySelector('[data-mnb-image-failure-recovery]')
                    })()""")

    def test_delayed_visible_image_keeps_cover_until_image_load(self):
        page = self.open_unsegmented_first_chapter(
            "delayed-image",
            '<img id="delayed-opening-image" alt="" width="80" height="80"/>',
        )
        before_load = page.evaluate("""() => {
            const doc = reader.view.renderer.getContents()[0].doc;
            const image = doc.querySelector('#delayed-opening-image');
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
        self.assertEqual(page.evaluate('nativeLoadingStates'), [True])
        self.assertTrue(page.evaluate("""() => {
            const cover = document.getElementById('loading-indicator');
            return !cover.hidden && !cover.querySelector('.ispinner');
        }"""))

        image_url = "data:image/png;base64," + (
            "iVBORw0KGgoAAAANSUhEUgAAAAIAAAACCAIAAAD91JpzAAAAGUlEQVR4AQEOAPH/"
            "ADNmzDNmzAAzZswzZswktgWViZI4ogAAAABJRU5ErkJggg=="
        )
        page.evaluate("""(src) => {
            reader.view.renderer.getContents()[0].doc.querySelector('#delayed-opening-image').src = src;
        }""", image_url)
        wait_for_reader(page, """(() => {
            const image = reader.view.renderer.getContents()[0].doc.querySelector('#delayed-opening-image');
            return image.complete && image.naturalWidth > 0
                && reader.initialDisplaySettled
                && document.documentElement.dataset.mnbReaderRenderReady === '1'
                && !document.body.classList.contains('loading');
        })()""", timeout=15000)
        self.assertEqual(page.evaluate('nativeLoadingStates'), [True, False])

    def test_late_image_errors_on_second_chapter_wait_for_page_owned_recovery(self):
        origin = f"http://127.0.0.1:{self.server.server_port}"
        paths = ["/fixtures/later-first.png", "/fixtures/later-second.png"]
        responses = [self.defer_image_response(path, 404, "image/png", b"") for path in paths]
        images = "".join(f'<img loading="lazy" src="{origin}{path}" alt=""/>' for path in paths)
        page = self.open_unsegmented_first_chapter("later-image-failures", "<p>Opening text</p>", second_markup=images)
        wait_for_reader(page, 'reader.initialDisplaySettled && !document.body.classList.contains("loading")')
        page.evaluate("void reader.view.renderer.goTo({index: 1, anchor: () => 0})")
        wait_for_reader(page, """reader.view.renderer.displayedIndex === 1 && reader.hasReachedLoadingDidDisplayBoundary
            && document.body.classList.contains('loading')""")
        for requested, _ in responses:
            self.assertTrue(requested.wait(timeout=5))
        responses[0][1].set()
        wait_for_reader(page, "reader.view.renderer.getContents()[0].doc.querySelector('img').complete")
        page.evaluate("() => new Promise(done => requestAnimationFrame(() => requestAnimationFrame(done)))")
        self.assertTrue(page.evaluate('document.body.classList.contains("loading")'))

        self.assertEqual(page.evaluate('nativeLoadingStates'), [True, False, True])
        responses[1][1].set()
        wait_for_reader(page, """(() => {
            const doc = reader.view.renderer.getContents()[0].doc;
            return !document.body.classList.contains('loading')
                && doc.querySelector('[data-mnb-image-failure-recovery]')?.textContent === 'Image unavailable';
        })()""", timeout=5000)
        self.assertEqual(page.evaluate('nativeLoadingStates'), [True, False, True, False])
        page.evaluate("reader.view.renderer.goTo({index: 0, anchor: () => 0})")
        wait_for_reader(page, """reader.view.renderer.displayedIndex === 0
            && reader.view.renderer.getContents()[0].doc.body.textContent.includes('Opening text')
            && !document.body.classList.contains('loading')""")

    def test_failed_picture_source_without_img_src_shows_recovery(self):
        image_path = '/fixtures/picture-source-missing.png'
        requested, release = self.defer_image_response(image_path, 404, 'image/png', b'')
        origin = f'http://127.0.0.1:{self.server.server_port}'
        page = self.open_unsegmented_first_chapter(
            'failed-picture-source',
            '<picture><source/><img alt=""/></picture>',
            before_first_display=lambda page: page.evaluate("""url => {
                reader.view.renderer.getContents()[0].doc.querySelector('picture source').srcset = url;
            }""", origin + image_path),
        )
        self.assertTrue(requested.wait(timeout=5))
        wait_for_reader(page, 'reader.hasReachedLoadingDidDisplayBoundary === true')
        self.assertTrue(page.evaluate('document.body.classList.contains("loading")'))
        release.set()
        wait_for_reader(page, """(() => {
            const doc = reader.view.renderer.getContents()[0].doc;
            const image = doc.querySelector('picture img');
            return image.complete && image.naturalWidth === 0 && !!image.currentSrc
                && doc.querySelector('[data-mnb-image-failure-recovery]')?.textContent === 'Image unavailable'
                && reader.initialDisplaySettled && !document.body.classList.contains('loading');
        })()""", timeout=5000)

        replacement = (
            'data:image/png;base64,'
            'iVBORw0KGgoAAAANSUhEUgAAAAIAAAACCAIAAAD91JpzAAAAGUlEQVR4AQEOAPH/'
            'ADNmzDNmzAAzZswzZswktgWViZI4ogAAAABJRU5ErkJggg=='
        )
        page.evaluate("""url => {
            reader.view.renderer.getContents()[0].doc.querySelector('picture source').srcset = url;
        }""", replacement)
        wait_for_reader(page, """(() => {
            const doc = reader.view.renderer.getContents()[0].doc;
            return doc.querySelector('picture img').naturalWidth > 0
                && !doc.querySelector('[data-mnb-image-failure-recovery]');
        })()""", timeout=5000)

    def test_no_decode_single_broken_svg_releases_after_trusted_error(self):
        self.assert_no_decode_svg_recovers_after_replacement(namespace=None)

    def test_no_decode_svg_recovers_after_xlink_replacement(self):
        self.assert_no_decode_svg_recovers_after_replacement(namespace="http://www.w3.org/1999/xlink")

    def assert_no_decode_svg_recovers_after_replacement(self, namespace):
        failed_path = "/fixtures/no-decode-single-broken.svg.png"
        success_path = "/fixtures/no-decode-replacement.svg.png"
        failed_request, failed_release = self.defer_image_response(failed_path, 404, "image/png", b"")
        success_request, success_release = self.defer_image_response(
            success_path, 200, "image/png", base64.b64decode(
                "iVBORw0KGgoAAAANSUhEUgAAAAIAAAACCAIAAAD91JpzAAAAGUlEQVR4AQEOAPH/"
                "ADNmzDNmzAAzZswzZswktgWViZI4ogAAAABJRU5ErkJggg=="
            ),
        )
        origin = f"http://127.0.0.1:{self.server.server_port}"
        page = self.open_unsegmented_first_chapter(
            "no-decode-single-broken-svg-image",
            '<svg xmlns="http://www.w3.org/2000/svg" width="80" height="80">'
            '<title>Cover illustration</title><desc>Full page illustration</desc>'
            '<image id="single-broken-opening-svg-image" width="80" height="80"/>'
            '</svg>',
            init_script_extra=self.svg_readiness_init_script(),
        )
        wait_for_reader(page, "reader.hasReachedLoadingDidDisplayBoundary === true")
        self.assertTrue(page.evaluate('document.body.classList.contains("loading")'))
        self.assertNotEqual(page.evaluate("document.documentElement.dataset.mnbReaderRenderReady"), "1")
        set_image_href = """([src, namespace]) => {
            const image = reader.view.renderer.getContents()[0].doc.getElementById('single-broken-opening-svg-image');
            image.setAttributeNS(namespace, namespace ? 'xlink:href' : 'href', src);
        }"""
        page.evaluate(set_image_href, [origin + failed_path, namespace])
        self.assertTrue(failed_request.wait(timeout=5), "the broken SVG resource request did not start")
        self.assertIsNone(page.evaluate("""() => {
            const doc = reader.view.renderer.getContents()[0].doc;
            const image = doc.getElementById('single-broken-opening-svg-image');
            image.dispatchEvent(new Event('error'));
            return doc.defaultView.__manabiSVGImageReadiness.stateFor(image);
        }"""), "an untrusted synthetic error must not populate SVG readiness")
        self.assertTrue(page.evaluate('document.body.classList.contains("loading")'))
        failed_release.set()
        wait_for_reader(page, """(() => {
            const doc = reader.view.renderer.getContents()[0].doc;
            const image = doc.getElementById('single-broken-opening-svg-image');
            return doc.defaultView.__manabiSVGImageReadiness.stateFor(image)?.status === 'error'
                && doc.querySelector('[data-mnb-svg-image-failure-recovery]')?.textContent === 'Image unavailable'
                && reader.initialDisplaySettled
                && document.documentElement.dataset.mnbReaderRenderReady === '1'
                && !document.body.classList.contains('loading');
        })()""")
        page.evaluate(set_image_href, [origin + success_path, namespace])
        wait_for_reader(page, "!reader.view.renderer.getContents()[0].doc.querySelector('[data-mnb-svg-image-failure-recovery]')")
        self.assertTrue(success_request.wait(timeout=5), "the replacement SVG resource request did not start")
        success_release.set()
        wait_for_reader(page, """(() => {
            const doc = reader.view.renderer.getContents()[0].doc;
            const image = doc.getElementById('single-broken-opening-svg-image');
            return doc.defaultView.__manabiSVGImageReadiness.stateFor(image)?.status === 'loaded'
                && !doc.querySelector('[data-mnb-svg-image-failure-recovery]');
        })()""")

    def test_svg_failure_recovery_is_scoped_to_current_page(self):
        requested, release = self.defer_image_response(
            '/fixtures/relocation-broken.svg.png', 404, 'image/png', b''
        )
        image_url = f"http://127.0.0.1:{self.server.server_port}/fixtures/relocation-broken.svg.png"
        page = self.open_unsegmented_first_chapter(
            "svg-recovery-page-relocation",
            '<svg xmlns="http://www.w3.org/2000/svg" width="80" height="80">'
            '<image id="relocation-broken-image" width="80" height="80"/>'
            '</svg><div style="break-before:page;page-break-before:always">'
            '<p id="relocation-readable-page">Readable text after the failed cover.</p></div>',
            init_script_extra=self.svg_readiness_init_script(),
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
        wait_for_reader(page, """!reader.view.renderer.getContents()[0].doc
            .querySelector('[data-mnb-svg-image-failure-recovery]')""")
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
        first_requested, first_release = self.defer_image_response(
            '/fixtures/first-sibling-broken.svg.png', 404, 'image/png', b''
        )
        second_requested, second_release = self.defer_image_response(
            '/fixtures/second-sibling-broken.svg.png', 404, 'image/png', b''
        )
        replacement_requested, replacement_release = self.defer_image_response(
            '/fixtures/second-sibling-retry.svg.png', 404, 'image/png', b''
        )
        origin = f"http://127.0.0.1:{self.server.server_port}"
        page = self.open_unsegmented_first_chapter(
            "svg-recovery-sibling-href",
            '<svg xmlns="http://www.w3.org/2000/svg" width="120" height="60">'
            '<image id="first-broken-sibling" width="60" height="60"/>'
            '<image id="second-broken-sibling" x="60" width="60" height="60"/>'
            '</svg>',
            init_script_extra=self.svg_readiness_init_script(),
        )
        wait_for_reader(page, "reader.hasReachedLoadingDidDisplayBoundary === true")
        page.evaluate("""urls => {
            const doc = reader.view.renderer.getContents()[0].doc;
            doc.getElementById('first-broken-sibling').setAttribute('href', urls[0]);
            doc.getElementById('second-broken-sibling').setAttribute('href', urls[1]);
        }""", [origin + '/fixtures/first-sibling-broken.svg.png',
              origin + '/fixtures/second-sibling-broken.svg.png'])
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
            .getElementById('second-broken-sibling').setAttribute('href', src)""",
            origin + '/fixtures/second-sibling-retry.svg.png')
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

    def open_viewer_shell(self):
        page = self.browser.new_page(viewport={'width':390,'height':844})
        self.addCleanup(page.close)
        page.add_init_script(shell.BRIDGE + NATIVE_TARGET_BRIDGE + DISPLAY_COMPLETION_BRIDGE)
        page.goto(f'http://127.0.0.1:{self.server.server_port}/load/viewer-assets/foliate-js/ebook-viewer.html')
        wait_for_reader(page, 'typeof window.loadEBook === "function"')
        return page

    def open_ready_page(self):
        page = self.open_viewer_shell()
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

    def test_plain_title_must_be_visible_before_releasing_cover(self):
        page = self.open_ready_page()
        states = page.evaluate("""async () => {
            const renderer = reader.view.renderer;
            const doc = renderer.getContents()[0].doc;
            const title = doc.createElementNS('http://www.w3.org/1999/xhtml', 'p');
            title.textContent = 'Opening chapter';
            doc.body.replaceChildren(title);
            reader.hasSettledInitialPaginatorLayout = true;
            reader.setLoadingIndicator(true, 'test-title');
            delete document.documentElement.dataset.mnbReaderRenderReady;
            const states = [];
            for (const style of ['visibility:hidden', 'position:absolute;top:-2000px', '']) {
                title.style.cssText = style;
                window.manabiInvalidateVisiblePageSegmentSnapshot('font-family-change-child');
                renderer.dispatchEvent(new CustomEvent('didDisplay'));
                await displayCompletions.at(-1);
                states.push([document.body.classList.contains('loading'),
                    document.documentElement.dataset.mnbReaderRenderReady === '1']);
            }
            return states;
        }""")
        self.assertEqual(states, [[True, False], [True, False], [False, True]])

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
        self.assertEqual(page.evaluate('nativeLoadingStates.slice(-2)'), [False, True])

    def test_native_source_failure_releases_cover_and_allows_retry(self):
        page = self.open_viewer_shell()
        failure = page.evaluate("""async () => {
            try { await loadEBook({url:'ebook://invalid/book.epub'}); }
            catch (error) {
                return {message:error.message, inFlight:manabiLoadEBookInFlight,
                    loading:document.body.classList.contains('loading'), states:nativeLoadingStates};
            }
        }""")
        self.assertEqual(failure, {'message': 'Invalid native EPUB source', 'inFlight': False,
                                   'loading': False, 'states': [True, False]})
        page.evaluate('loadEBook({url:location.origin+"/fixture.epub",layoutMode:"paginated"})')
        page.evaluate('loadLastPosition({})')
        wait_for_reader(page, 'reader.initialDisplaySettled && !document.body.classList.contains("loading")')
        self.assertEqual(page.evaluate('nativeLoadingStates'), [True, False, True, False])

    def test_native_loading_only_messages_without_navigation_hud_wait_for_paint(self):
        page = self.open_ready_page()
        packets = page.evaluate("""() => {
            const hud = reader.navHUD;
            const start = nativeMessages.length;
            reader.navHUD = null;
            try {
                reader.setLoadingIndicator(true, 'test');
                reader.setLoadingIndicator(false, 'restore-before-paint');
                reader.setLoadingIndicator(false, 'didDisplay', {paintCommitted: true});
                return nativeMessages.slice(start).filter(x => x.name === 'ebookNativeOverlayState')
                    .map(x => x.payload);
            } finally { reader.navHUD = hud; }
        }""")
        self.assertEqual(packets, [
            {'isLoading': True, 'loadingOnly': True, 'source': 'loading-started'},
            {'isLoading': False, 'loadingOnly': True, 'source': 'loading-cleared'},
        ])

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
        self.assertEqual(page.evaluate('nativeLoadingStates.slice(-2)'), [True, False])
