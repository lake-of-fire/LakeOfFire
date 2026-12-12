"""Actual viewer first-display ownership; native lookup builder/frame IDs are explicit collaborators. Uses native-shaped target publication with prepared sidecars."""
import base64
import unittest
import textwrap
import zipfile
from io import BytesIO
import test_book_endcap_shell as shell
from threading import Event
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

    @staticmethod
    def svg_readiness_init_script(*, without_decode=True):
        swift_path = shell.ROOT / "Sources/LakeOfFireReader/Reader/ReaderSVGImageReadinessBridge.swift"
        source = swift_path.read_text()
        marker = 'private static let source = #"""\n'
        start = source.index(marker) + len(marker)
        end = source.index('\n    """#', start)
        script = textwrap.dedent(source[start:end])
        # The test viewer's origin stands in for ebook://ebook and its XHTML
        # sections use blob URLs. Keep the standalone SVG frame ownership gate.
        script = script.replace("value.protocol === 'ebook:' && value.hostname === 'ebook'",
                                "value.protocol === 'http:' && value.hostname === '127.0.0.1'")
        script = script.replace("isEbookURL(url) && url.pathname === '/processed-section'",
                                "url.protocol === 'blob:' && document.contentType !== 'image/svg+xml'")
        disable_decode = """(() => {
            const prototype = globalThis.SVGImageElement?.prototype;
            if (prototype) Object.defineProperty(prototype, 'decode', { configurable: true, value: undefined });
        })();"""
        return (disable_decode if without_decode else "") + script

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

    def test_initial_display_normalizes_single_media_at_named_reader_root(self):
        image_url = (
            "data:image/png;base64,"
            "iVBORw0KGgoAAAANSUhEUgAAAAIAAAACCAIAAAD91JpzAAAAGUlEQVR4AQEOAPH/"
            "ADNmzDNmzAAzZswzZswktgWViZI4ogAAAABJRU5ErkJggg=="
        )
        image = f'<img src="{image_url}" alt="" width="80" height="80"/>'
        marker = 'data-mnb-reader-content-root="true"'
        wrapped_image = f'<div id="cover" {marker} class="mnb-media-wrapper">{image}</div>'
        accessible_svg = (
            '<svg id="accessible-cover" xmlns="http://www.w3.org/2000/svg" '
            'xmlns:xlink="http://www.w3.org/1999/xlink" width="80" height="80" '
            'role="img" aria-labelledby="cover-title" aria-describedby="cover-description">'
            '<title id="cover-title">The Night Garden</title>'
            '<desc id="cover-description">Illustrated cover</desc>'
            '<metadata>Publisher cover metadata</metadata>'
            f'<image width="80" height="80" xlink:href="{image_url}"/></svg>'
        )
        cases = {
            "legacy-id": (f'<div id="reader-content">{image}</div>', True),
            "named-wrapper": (wrapped_image, True),
            "image-root": (image.replace("<img ", f'<img id="cover" {marker} ', 1), True),
            "picture-root": (f'<picture id="cover" {marker}>{image}</picture>', True),
            "svg-root": (
                f'<svg id="cover" {marker} xmlns="http://www.w3.org/2000/svg" '
                'xmlns:xlink="http://www.w3.org/1999/xlink" width="80" height="80">'
                f'<image width="80" height="80" xlink:href="{image_url}"/></svg>',
                True,
            ),
            "accessible-svg-root": (
                accessible_svg.replace('<svg ', f'<svg {marker} ', 1),
                True,
            ),
            "accessible-svg-with-caption": (
                f'<div id="chapter" {marker}>{accessible_svg}<p>Chapter text.</p></div>',
                False,
            ),
            "accessible-svg-with-visible-svg-text": (
                accessible_svg.replace('<svg ', f'<svg {marker} ', 1).replace(
                    '</svg>', '<text x="4" y="20">Visible text</text></svg>',
                ),
                False,
            ),
            "sibling-image": (
                f'<div id="chapter" {marker}><div id="reader-content">{image}</div>{image}</div>',
                False,
            ),
            "sibling-text": (
                f'<div id="chapter" {marker} class="mnb-media-wrapper">'
                f'<div id="reader-content">{image}</div><p>Chapter text.</p></div>',
                False,
            ),
        }
        for name, (markup, is_single_media) in cases.items():
            with self.subTest(chapter=name):
                page = self.open_unsegmented_first_chapter(name, markup, wrap_chapter=False)
                wait_for_reader(
                    page,
                    """reader.initialDisplaySettled && reader.view.renderer.displayedIndex === 0
                        && document.documentElement.dataset.mnbReaderRenderReady === '1'""",
                )
                style = page.evaluate("""() => {
                    const doc = reader.view.renderer.getContents()[0].doc;
                    const root = doc.querySelector('[data-mnb-reader-content-root]')
                        || doc.getElementById('reader-content');
                    const accessibleCover = doc.getElementById('accessible-cover');
                    const rect = accessibleCover?.getBoundingClientRect();
                    const bodyStyle = doc.defaultView.getComputedStyle(doc.body);
                    const bodyRect = doc.body.getBoundingClientRect();
                    const coverGeometry = rect && {
                        left: rect.left, top: rect.top, width: rect.width, height: rect.height,
                        pageCenterX: bodyRect.left + bodyRect.width / 2,
                        pageCenterY: bodyRect.top + bodyRect.height / 2,
                        bodyDisplay: bodyStyle.display,
                        title: doc.getElementById('cover-title')?.textContent,
                        description: doc.getElementById('cover-description')?.textContent,
                    };
                    // Exercise the shipped vertical stylesheet in both paginator states.
                    doc.body.classList.add('reader-vertical-writing');
                    root.style.breakInside = 'avoid';
                    return {
                        normalized: doc.body.classList.contains('reader-is-single-media-element-without-text'),
                        wrapperBreakInside: doc.defaultView.getComputedStyle(root).breakInside,
                        coverGeometry,
                    };
                }""")
                self.assertEqual(style["normalized"], is_single_media, style)
                if is_single_media:
                    metrics = page.evaluate("reader.view.renderer.pageMetrics()")
                    self.assertEqual((metrics["page"], metrics["pages"]), (0, 1), metrics)
                if name == "accessible-svg-root":
                    cover = style["coverGeometry"]
                    self.assertEqual(cover["bodyDisplay"], "flex", cover)
                    self.assertEqual(cover["title"], "The Night Garden")
                    self.assertEqual(cover["description"], "Illustrated cover")
                    self.assertGreater(cover["width"], 0, cover)
                    self.assertGreater(cover["height"], 0, cover)
                    self.assertAlmostEqual(
                        cover["left"] + cover["width"] / 2, cover["pageCenterX"],
                        delta=2, msg=str(cover),
                    )
                    self.assertAlmostEqual(
                        cover["top"] + cover["height"] / 2, cover["pageCenterY"],
                        delta=2, msg=str(cover),
                    )
                if name == "named-wrapper":
                    self.assertEqual(style["wrapperBreakInside"], "avoid")
                if name == "sibling-text":
                    self.assertEqual(style["wrapperBreakInside"], "auto")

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

    def test_failed_visible_cover_alt_reaches_ready_and_second_chapter(self):
        cover_path = "/fixtures/missing-cover.png"
        requested, release = self.defer_image_response(cover_path, 404, "image/png", b"")
        sized_path = '/fixtures/sized-empty-alt-cover.png'
        sized_requested, sized_release = self.defer_image_response(sized_path, 404, 'image/png', b'')
        missing_cover = f'http://127.0.0.1:{self.server.server_port}{cover_path}'
        sized_cover = f'http://127.0.0.1:{self.server.server_port}{sized_path}'
        page = self.open_unsegmented_first_chapter(
            "failed-cover",
            '<img id="failed-cover" alt="Cover illustration unavailable" width="80" height="80"/>'
            '<img id="sized-empty-alt-cover" alt="" width="80" height="80"/>',
            before_first_display=lambda page: page.evaluate("""urls => {
                const doc = reader.view.renderer.getContents()[0].doc;
                doc.querySelector('#failed-cover').src = urls[0];
                doc.querySelector('#sized-empty-alt-cover').src = urls[1];
            }""", [missing_cover, sized_cover]),
        )
        self.assertTrue(requested.wait(timeout=5))
        self.assertTrue(sized_requested.wait(timeout=5))
        wait_for_reader(page, "reader.hasReachedLoadingDidDisplayBoundary === true")
        release.set()
        sized_release.set()
        wait_for_reader(
            page,
            "reader.view.renderer.getContents()[0].doc.querySelector('#failed-cover').complete"
            " && reader.view.renderer.getContents()[0].doc.querySelector('#failed-cover').naturalWidth === 0"
            " && reader.view.renderer.getContents()[0].doc.querySelector('#sized-empty-alt-cover').complete"
            " && reader.view.renderer.getContents()[0].doc.querySelector('#sized-empty-alt-cover').naturalWidth === 0",
        )
        wait_for_reader(
            page,
            "document.documentElement.dataset.mnbReaderRenderReady === '1'"
            " && !document.body.classList.contains('loading')",
            timeout=5000,
        )
        self.assertIsNone(page.evaluate("""() => reader.view.renderer.getContents()[0].doc
            .querySelector('[data-mnb-image-failure-recovery]')"""))
        page.evaluate("reader.view.renderer.goTo({index: 1, anchor: () => 1})")
        wait_for_reader(
            page,
            """reader.view.renderer.displayedIndex === 1
                && reader.view.renderer.getContents()[0]?.doc.body.textContent.includes(
                    '昨日の午後、図書館で本を読みました。猫がいます。 two'
                )""",
        )

    def test_failed_empty_alt_html_without_size_shows_owned_recovery_and_clears_on_relocation(self):
        image_path = '/fixtures/empty-alt-no-size-cover.png'
        requested, release = self.defer_image_response(image_path, 404, 'image/png', b'')
        origin = f'http://127.0.0.1:{self.server.server_port}'
        recovery_observer = """(() => {
            const observer = new MutationObserver(records => {
                for (const record of records) for (const node of record.addedNodes) {
                    const recovery = node.nodeType === Node.ELEMENT_NODE
                        ? (node.matches('[data-mnb-image-failure-recovery]') ? node
                            : node.querySelector?.('[data-mnb-image-failure-recovery]'))
                        : null;
                    if (recovery) {
                        window.__recoveryAtReveal = {
                            loading: window.top.document.body.classList.contains('loading'),
                            ready: window.top.document.documentElement.dataset.mnbReaderRenderReady || null,
                        };
                    }
                }
            });
            observer.observe(document, { childList: true, subtree: true });
        })();"""
        page = self.open_unsegmented_first_chapter(
            'failed-empty-alt-html-no-size',
            '<div data-mnb-reader-content-root="true"><img id="empty-alt-cover" alt=""/></div>',
            before_first_display=lambda page: page.evaluate("""src => {
                reader.view.renderer.getContents()[0].doc.getElementById('empty-alt-cover').src = src;
            }""", origin + image_path),
            init_script_extra=recovery_observer,
            wrap_chapter=False,
        )
        self.assertTrue(requested.wait(timeout=5), 'the failed HTML image request did not start')
        wait_for_reader(page, 'reader.hasReachedLoadingDidDisplayBoundary === true')
        self.assertTrue(page.evaluate('document.body.classList.contains("loading")'))
        release.set()
        wait_for_reader(page, """(() => {
            const doc = reader.view.renderer.getContents()[0].doc;
            const image = doc.getElementById('empty-alt-cover');
            return image.complete && image.naturalWidth === 0
                && doc.querySelector('[data-mnb-image-failure-recovery]')?.textContent === 'Image unavailable';
        })()""")
        recovery_at_reveal = page.evaluate(
            "reader.view.renderer.getContents()[0].doc.defaultView.__recoveryAtReveal"
        )
        self.assertEqual(recovery_at_reveal, {"loading": True, "ready": None})
        wait_for_reader(page, """reader.initialDisplaySettled
            && document.documentElement.dataset.mnbReaderRenderReady === '1'
            && !document.body.classList.contains('loading')""")

        page.evaluate('reader.view.renderer.goTo({index: 1, anchor: () => 1})')
        wait_for_reader(page, """reader.view.renderer.displayedIndex === 1
            && reader.view.renderer.getContents()[0].doc.body.textContent.includes('two')
            && !reader.view.renderer.getContents()[0].doc
                .querySelector('[data-mnb-image-failure-recovery]')""")

    def test_failed_empty_alt_html_before_first_display_shows_recovery_before_reveal(self):
        image_path = '/fixtures/empty-alt-before-first-display-404.png'
        requested = Event()
        release = Event()
        release.set()
        fixtures = getattr(self.server, 'image_fixtures', {})
        self.server.image_fixtures = fixtures
        fixtures[image_path] = (requested, release, 404, 'image/png', b'')
        self.addCleanup(fixtures.pop, image_path, None)
        self.addCleanup(release.set)
        origin = f'http://127.0.0.1:{self.server.server_port}'
        did_display_gate = """(() => {
            const originalAdd = EventTarget.prototype.addEventListener;
            let release;
            const gate = new Promise(resolve => { release = resolve; });
            globalThis.__manabiReleaseDidDisplay = release;
            EventTarget.prototype.addEventListener = function(type, callback, options) {
                if (type === 'didDisplay' && callback?.constructor?.name === 'AsyncFunction') {
                    const originalCallback = callback;
                    callback = async function(event) {
                        await gate;
                        return originalCallback.call(this, event);
                    };
                }
                return originalAdd.call(this, type, callback, options);
            };
        })();"""
        recovery_observer = """(() => {
            const observer = new MutationObserver(records => {
                for (const record of records) for (const node of record.addedNodes) {
                    const recovery = node.nodeType === Node.ELEMENT_NODE
                        ? (node.matches('[data-mnb-image-failure-recovery]') ? node
                            : node.querySelector?.('[data-mnb-image-failure-recovery]'))
                        : null;
                    if (recovery) {
                        window.__recoveryAtReveal = {
                            loading: window.top.document.body.classList.contains('loading'),
                            ready: window.top.document.documentElement.dataset.mnbReaderRenderReady || null,
                        };
                    }
                }
            });
            observer.observe(document, { childList: true, subtree: true });
        })();"""

        def verify_failed_before_first_display(page):
            self.assertTrue(requested.wait(timeout=5), 'the immediate 404 request did not start')
            wait_for_reader(page, """(() => {
                const image = reader.view.renderer.getContents()[0].doc.getElementById('early-failed-cover');
                return image.complete && image.naturalWidth === 0
                    && reader.hasReachedLoadingDidDisplayBoundary !== true;
            })()""")
            for frame in page.frames:
                frame.evaluate('globalThis.__manabiReleaseDidDisplay?.()')

        page = self.open_unsegmented_first_chapter(
            'empty-alt-html-fails-before-first-display',
            f'<div data-mnb-reader-content-root="true"><img id="early-failed-cover" alt="" src="{origin}{image_path}"/></div>',
            before_first_display=verify_failed_before_first_display,
            init_script_extra=did_display_gate + recovery_observer,
            wrap_chapter=False,
        )
        wait_for_reader(page, 'reader.hasReachedLoadingDidDisplayBoundary === true')
        wait_for_reader(page, """(() => {
            const doc = reader.view.renderer.getContents()[0].doc;
            return doc.querySelector('[data-mnb-image-failure-recovery]')?.textContent === 'Image unavailable';
        })()""")
        recovery_at_reveal = page.evaluate(
            "reader.view.renderer.getContents()[0].doc.defaultView.__recoveryAtReveal"
        )
        self.assertEqual(recovery_at_reveal, {'loading': True, 'ready': None})
        wait_for_reader(page, """reader.initialDisplaySettled
            && document.documentElement.dataset.mnbReaderRenderReady === '1'
            && !document.body.classList.contains('loading')""")

        page.evaluate('reader.view.renderer.goTo({index: 1, anchor: () => 1})')
        wait_for_reader(page, """reader.view.renderer.displayedIndex === 1
            && reader.view.renderer.getContents()[0].doc.body.textContent.includes('two')
            && !reader.view.renderer.getContents()[0].doc
                .querySelector('[data-mnb-image-failure-recovery]')""")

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

        responses[1][1].set()
        wait_for_reader(page, """(() => {
            const doc = reader.view.renderer.getContents()[0].doc;
            return !document.body.classList.contains('loading')
                && doc.querySelector('[data-mnb-image-failure-recovery]')?.textContent === 'Image unavailable';
        })()""", timeout=5000)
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

    def test_failed_html_and_svg_wait_for_page_owned_recovery_then_clear_on_page_turn(self):
        html_path = '/fixtures/authored-root-failed-html.png'
        svg_path = '/fixtures/authored-root-held-svg.png'
        html_requested, html_release = self.defer_image_response(html_path, 404, 'image/png', b'')
        svg_requested, svg_release = self.defer_image_response(svg_path, 404, 'image/png', b'')
        origin = f'http://127.0.0.1:{self.server.server_port}'
        recovery_observer = """(() => {
            const observer = new MutationObserver(records => {
                for (const record of records) for (const node of record.addedNodes) {
                    const recovery = node.nodeType === Node.ELEMENT_NODE
                        ? (node.matches('[data-mnb-svg-image-failure-recovery]') ? node
                            : node.querySelector?.('[data-mnb-svg-image-failure-recovery]'))
                        : null;
                    if (recovery) {
                        window.__recoveryAtReveal = {
                            loading: window.top.document.body.classList.contains('loading'),
                            ready: window.top.document.documentElement.dataset.mnbReaderRenderReady || null,
                        };
                    }
                }
            });
            observer.observe(document, { childList: true, subtree: true });
        })();"""
        page = self.open_unsegmented_first_chapter(
            'authored-root-html-svg-failure',
            '<div id="cover-root" data-mnb-reader-content-root="true">'
            '<img id="failed-html-cover" alt=""/>'
            '<svg xmlns="http://www.w3.org/2000/svg" width="80" height="80">'
            '<image id="held-svg-cover" width="80" height="80"/>'
            '</svg></div><div style="break-before:page;page-break-before:always">'
            '<p id="after-cover">Readable second page.</p></div>',
            before_first_display=lambda page: page.evaluate("""urls => {
                const doc = reader.view.renderer.getContents()[0].doc;
                doc.getElementById('failed-html-cover').src = urls[0];
                doc.getElementById('held-svg-cover').setAttribute('href', urls[1]);
            }""", [origin + html_path, origin + svg_path]),
            init_script_extra=self.svg_readiness_init_script() + recovery_observer,
        )
        self.assertTrue(html_requested.wait(timeout=5), 'the HTML image request did not start')
        self.assertTrue(svg_requested.wait(timeout=5), 'the SVG image request did not start')
        wait_for_reader(page, 'reader.hasReachedLoadingDidDisplayBoundary === true')
        html_release.set()
        wait_for_reader(page, """(() => {
            const doc = reader.view.renderer.getContents()[0].doc;
            const image = doc.getElementById('failed-html-cover');
            return image.complete && image.naturalWidth === 0;
        })()""")
        self.assertTrue(page.evaluate('document.body.classList.contains("loading")'))
        self.assertIsNone(page.evaluate("""() => reader.view.renderer.getContents()[0].doc
            .querySelector('[data-mnb-svg-image-failure-recovery]')"""))

        svg_release.set()
        wait_for_reader(page, """(() => {
            const doc = reader.view.renderer.getContents()[0].doc;
            const image = doc.getElementById('held-svg-cover');
            return doc.defaultView.__manabiSVGImageReadiness.stateFor(image)?.status === 'error'
                && doc.querySelector('[data-mnb-svg-image-failure-recovery]')?.textContent === 'Image unavailable';
        })()""")
        recovery_at_reveal = page.evaluate(
            "reader.view.renderer.getContents()[0].doc.defaultView.__recoveryAtReveal"
        )
        self.assertEqual(recovery_at_reveal, {"loading": True, "ready": None})
        wait_for_reader(page, """reader.initialDisplaySettled
            && document.documentElement.dataset.mnbReaderRenderReady === '1'
            && !document.body.classList.contains('loading')""")

        page.evaluate('() => reader.view.renderer.next()')
        wait_for_reader(page, """reader.navHUD.rendererPageSnapshot.current > 0
            && reader.view.renderer.getContents()[0].doc.querySelector('#after-cover')
            && !reader.view.renderer.getContents()[0].doc
                .querySelector('[data-mnb-svg-image-failure-recovery]')""")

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

    def test_delayed_intrinsic_only_image_settles_after_first_display(self):
        image_path = "/fixtures/delayed-intrinsic-image.png"
        image_url = f'http://127.0.0.1:{self.server.server_port}{image_path}'
        image_bytes = base64.b64decode(
            "iVBORw0KGgoAAAANSUhEUgAAAAIAAAACCAIAAAD91JpzAAAAGUlEQVR4AQEOAPH/"
            "ADNmzDNmzAAzZswzZswktgWViZI4ogAAAABJRU5ErkJggg=="
        )
        requested, release = self.defer_image_response(
            image_path, 200, "image/png", image_bytes
        )
        page = self.open_unsegmented_first_chapter(
            "delayed-intrinsic-image",
            '<img id="intrinsic-opening-image" alt=""/>',
            before_first_display=lambda page: page.evaluate(
                "src => { reader.view.renderer.getContents()[0].doc.querySelector('#intrinsic-opening-image').src = src; }",
                image_url,
            ),
            init_script_extra=DISPLAY_COMPLETION_BRIDGE,
        )
        self.assertTrue(requested.wait(timeout=5))
        wait_for_reader(page, "reader.hasReachedLoadingDidDisplayBoundary === true")
        before_load = page.evaluate("""() => {
            const doc = reader.view.renderer.getContents()[0].doc;
            const image = doc.querySelector('#intrinsic-opening-image');
            const rect = image.getBoundingClientRect();
            return {
                complete: image.complete,
                width: rect.width,
                height: rect.height,
                ready: document.documentElement.dataset.mnbReaderRenderReady,
                loading: document.body.classList.contains('loading'),
            };
        }""")
        self.assertFalse(before_load['complete'])
        self.assertEqual(before_load['width'], 0)
        self.assertEqual(before_load['height'], 0)
        self.assertNotEqual(before_load['ready'], '1')
        self.assertTrue(before_load['loading'])
        page.evaluate("reader.view.renderer.dispatchEvent(new CustomEvent('didDisplay'))")
        page.evaluate("async () => await displayCompletions.at(-1)")
        self.assertTrue(page.evaluate("document.body.classList.contains('loading')"))
        release.set()
        wait_for_reader(
            page,
            "reader.view.renderer.getContents()[0].doc.querySelector('#intrinsic-opening-image').complete"
            " && reader.view.renderer.getContents()[0].doc.querySelector('#intrinsic-opening-image').naturalWidth > 0"
            " && document.documentElement.dataset.mnbReaderRenderReady === '1'"
            " && !document.body.classList.contains('loading')",
            timeout=5000,
        )

    def test_failed_intrinsic_image_does_not_release_while_another_visible_image_is_pending(self):
        image_path = "/fixtures/failed-intrinsic-image.png"
        image_url = f'http://127.0.0.1:{self.server.server_port}{image_path}'
        requested, release = self.defer_image_response(
            image_path, 404, "image/png", b""
        )
        healthy_path = "/fixtures/pending-healthy-intrinsic-image.png"
        healthy_url = f'http://127.0.0.1:{self.server.server_port}{healthy_path}'
        healthy_body = base64.b64decode(
            "iVBORw0KGgoAAAANSUhEUgAAAAIAAAACCAIAAAD91JpzAAAAGUlEQVR4AQEOAPH/"
            "ADNmzDNmzAAzZswzZswktgWViZI4ogAAAABJRU5ErkJggg=="
        )
        healthy_requested, healthy_release = self.defer_image_response(
            healthy_path, 200, "image/png", healthy_body
        )
        page = self.open_unsegmented_first_chapter(
            "failed-intrinsic-image",
            '<main id="reader-content"><img id="failed-intrinsic-image" alt=""/></main>'
            '<img id="pending-healthy-image" alt=""/>',
            before_first_display=lambda page: page.evaluate("""urls => {
                const doc = reader.view.renderer.getContents()[0].doc;
                doc.querySelector('#opening-chapter').setAttribute('data-mnb-reader-content-root', 'true');
                doc.querySelector('#failed-intrinsic-image').src = urls[0];
                doc.querySelector('#pending-healthy-image').src = urls[1];
            }""", [image_url, healthy_url]),
            init_script_extra=DISPLAY_COMPLETION_BRIDGE,
        )
        self.assertTrue(requested.wait(timeout=5))
        self.assertTrue(healthy_requested.wait(timeout=5))
        wait_for_reader(page, "reader.hasReachedLoadingDidDisplayBoundary === true")
        before_load = page.evaluate("""() => {
            const image = reader.view.renderer.getContents()[0].doc.querySelector('#failed-intrinsic-image');
            const rect = image.getBoundingClientRect();
            return {complete:image.complete,width:rect.width,height:rect.height,
                ready:document.documentElement.dataset.mnbReaderRenderReady};
        }""")
        self.assertFalse(before_load['complete'])
        self.assertEqual(before_load['width'], 0)
        self.assertEqual(before_load['height'], 0)
        self.assertNotEqual(before_load['ready'], '1')
        page.evaluate("reader.view.renderer.dispatchEvent(new CustomEvent('didDisplay'))")
        page.evaluate("async () => await displayCompletions.at(-1)")

        release.set()
        wait_for_reader(
            page,
            "reader.view.renderer.getContents()[0].doc.querySelector('#failed-intrinsic-image').complete"
            " && reader.view.renderer.getContents()[0].doc.querySelector('#failed-intrinsic-image').naturalWidth === 0"
            " && reader.view.renderer.getContents()[0].doc.querySelector('#failed-intrinsic-image').currentSrc !== ''",
        )
        still_waiting = page.evaluate("""() => {
            const doc = reader.view.renderer.getContents()[0].doc;
            const healthy = doc.querySelector('#pending-healthy-image');
            const rect = healthy.getBoundingClientRect();
            const markerRoot = doc.querySelector('[data-mnb-reader-content-root]');
            const authoredRoot = doc.getElementById('reader-content');
            return {complete:healthy.complete,width:rect.width,height:rect.height,
                selectsMarkerRoot:(doc.querySelector('[data-mnb-reader-content-root], #reader-content') === markerRoot),
                markerContainsOutsidePendingImage:markerRoot.contains(healthy) && markerRoot !== authoredRoot,
                ready:document.documentElement.dataset.mnbReaderRenderReady,
                loading:document.body.classList.contains('loading'),
                settled:reader.initialDisplaySettled};
        }""")
        self.assertFalse(still_waiting['complete'])
        self.assertEqual(still_waiting['width'], 0)
        self.assertEqual(still_waiting['height'], 0)
        self.assertTrue(still_waiting['selectsMarkerRoot'])
        self.assertTrue(still_waiting['markerContainsOutsidePendingImage'])
        self.assertNotEqual(still_waiting['ready'], '1')
        self.assertTrue(still_waiting['loading'])
        self.assertFalse(still_waiting['settled'])

        healthy_release.set()
        wait_for_reader(
            page,
            "reader.view.renderer.getContents()[0].doc.querySelector('#pending-healthy-image').complete"
            " && reader.view.renderer.getContents()[0].doc.querySelector('#pending-healthy-image').naturalWidth > 0"
            " && document.documentElement.dataset.mnbReaderRenderReady === '1'"
            " && !document.body.classList.contains('loading')",
            timeout=5000,
        )

    def test_hidden_and_offscreen_chapter_content_does_not_reveal_reader(self):
        image_body = base64.b64decode(
            "iVBORw0KGgoAAAANSUhEUgAAAAIAAAACCAIAAAD91JpzAAAAGUlEQVR4AQEOAPH/"
            "ADNmzDNmzAAzZswzZswktgWViZI4ogAAAABJRU5ErkJggg=="
        )
        hidden_path = "/fixtures/hidden-pending-image.png"
        offscreen_path = "/fixtures/offscreen-pending-image.png"
        hidden_requested, hidden_release = self.defer_image_response(
            hidden_path, 200, "image/png", image_body
        )
        offscreen_requested, offscreen_release = self.defer_image_response(
            offscreen_path, 200, "image/png", image_body
        )
        image_urls = [
            f'http://127.0.0.1:{self.server.server_port}{path}'
            for path in (hidden_path, offscreen_path)
        ]
        page = self.open_unsegmented_first_chapter(
            "invisible",
            '<p id="hidden-opening" style="visibility:hidden">Hidden text.</p>'
            '<p id="offscreen-opening" style="position:absolute;top:-2000px">Offscreen text.</p>'
            '<div style="display:none"><img id="hidden-pending-image" alt=""/></div>'
            '<img id="offscreen-pending-image" alt="" style="position:absolute;top:-2000px"/>',
            before_first_display=lambda page: page.evaluate("""urls => {
                const doc = reader.view.renderer.getContents()[0].doc;
                doc.querySelector('#hidden-pending-image').src = urls[0];
                doc.querySelector('#offscreen-pending-image').src = urls[1];
            }""", image_urls),
            init_script_extra=DISPLAY_COMPLETION_BRIDGE,
        )
        self.assertTrue(hidden_requested.wait(timeout=5))
        self.assertTrue(offscreen_requested.wait(timeout=5))
        page.evaluate("reader.view.renderer.dispatchEvent(new CustomEvent('didDisplay'))")
        page.evaluate("async () => await displayCompletions.at(-1)")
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
        hidden_release.set()
        offscreen_release.set()
        wait_for_reader(
            page,
            "reader.view.renderer.getContents()[0].doc.querySelector('#hidden-pending-image').complete"
            " && reader.view.renderer.getContents()[0].doc.querySelector('#offscreen-pending-image').complete",
        )
        self.assertTrue(page.evaluate("document.body.classList.contains('loading')"))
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
