"""Real ebook-viewer shell with generated EPUB and explicitly simulated native persistence.
No loading gate, CSP or renderer geometry is disabled to make this test pass.
"""
from functools import partial
from http.server import SimpleHTTPRequestHandler, ThreadingHTTPServer
from io import BytesIO
from html import escape
from urllib.parse import quote
from pathlib import Path
from threading import Event, Thread
import json
import os
import re
import sys
import unittest
import zipfile
from playwright.sync_api import sync_playwright
from browser_wait import wait_for_reader
from prepared_book_fixture import prepared_chapter
ROOT = Path(__file__).resolve().parents[2]
ASSETS = ROOT / 'Sources/LakeOfFireReader/Resources/Resources/foliate-js'

def make_epub(chapter_factory=prepared_chapter, *, missing_spine_entry=False, rtl=False,
              fixed_layout=False, nonlinear_cover=False, spread='none', repeat_items=()):
    output = BytesIO()
    with zipfile.ZipFile(output, 'w') as archive:
        archive.writestr('mimetype', 'application/epub+zip')
        archive.writestr('META-INF/container.xml', '''<?xml version="1.0"?>
<container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container"><rootfiles><rootfile full-path="OPS/book.opf" media-type="application/oebps-package+xml"/></rootfiles></container>''')
        opf = '''<?xml version="1.0"?>
<package xmlns="http://www.idpf.org/2007/opf" version="3.0" unique-identifier="id">
<metadata xmlns:dc="http://purl.org/dc/elements/1.1/"><dc:identifier id="id">book-actions-test</dc:identifier><dc:title>Book Actions Test</dc:title><dc:language>ja</dc:language><meta property="dcterms:modified">2026-09-19T00:00:00Z</meta></metadata>
<manifest><item id="nav" href="nav.xhtml" media-type="application/xhtml+xml" properties="nav"/><item id="one" href="one.xhtml" media-type="application/xhtml+xml"/><item id="two" href="two.xhtml" media-type="application/xhtml+xml"/></manifest><spine><itemref idref="one"/><itemref idref="two"/></spine></package>'''
        if fixed_layout:
            opf = opf.replace('</metadata>', '<meta property="rendition:layout">pre-paginated</meta>'
                              f'<meta property="rendition:spread">{spread}</meta></metadata>')
        if nonlinear_cover:
            opf = opf.replace('<itemref idref="one"/>', '<itemref idref="one" linear="no"/>')
        if missing_spine_entry:
            opf = opf.replace('<spine>', '<spine><itemref idref="missing"/>')
        if rtl:
            opf = opf.replace('<spine>', '<spine page-progression-direction="rtl">')
        if repeat_items:
            extra = ''.join(f'<itemref idref="{item}"/>' for item in repeat_items)
            opf = opf.replace('</spine>', extra + '</spine>')
        archive.writestr('OPS/book.opf', opf)
        archive.writestr('OPS/nav.xhtml', '''<html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops"><head><title>Contents</title></head><body><nav epub:type="toc"><ol><li><a href="one.xhtml">First Chapter</a></li><li><a href="two.xhtml">Last Chapter</a></li></ol></nav></body></html>''')
        for name in ['one', 'two']:
            chapter = chapter_factory(name)
            if fixed_layout:
                chapter = chapter.replace('</head>', '<meta name="viewport" content="width=600,height=800"/></head>')
            archive.writestr('OPS/' + name + '.xhtml', chapter)
    return output.getvalue()

def make_uri_epub(with_toc=True):
    directory = 'OPS/100%/draft#?'
    names = ['100%.xhtml', 'literal%20.xhtml', ' trailing.xhtml ', 'literal .xhtml',
             'chapter#draft.xhtml', 'chapter?draft.xhtml', 'literal%2F.xhtml', '日本語.xhtml', 'A.xhtml']
    output = BytesIO()
    with zipfile.ZipFile(output, 'w') as archive:
        archive.writestr('mimetype', 'application/epub+zip')
        archive.writestr('META-INF/container.xml',
            '<container xmlns="urn:oasis:names:tc:opendocument:xmlns:container"><rootfiles>'
            f'<rootfile full-path="{escape(directory, quote=True)}/book.opf" media-type="application/oebps-package+xml"/>'
            '</rootfiles></container>')
        manifest = ''.join(f'<item id="c{i}" href="{quote(name, safe="")}" media-type="application/xhtml+xml"/>'
                           for i, name in enumerate(names))
        if with_toc:
            manifest += '<item id="nav" href="nav.xhtml" properties="nav" media-type="application/xhtml+xml"/>'
        spine = ''.join(f'<itemref idref="c{i}"/>' for i in range(len(names)))
        archive.writestr(directory + '/book.opf',
            '<package xmlns="http://www.idpf.org/2007/opf" version="3.0" unique-identifier="uid">'
            '<metadata xmlns:dc="http://purl.org/dc/elements/1.1/"><dc:identifier id="uid">uri-book</dc:identifier>'
            '<dc:title>URI References</dc:title><dc:language>tr</dc:language></metadata>'
            f'<manifest>{manifest}</manifest><spine>{spine}</spine></package>')
        def navigation_ref(name):
            encoded = '%41.xhtml' if name == 'A.xhtml' else quote(name, safe='')
            return re.sub(r'%[0-9A-Fa-f]{2}', lambda value: value[0].lower(), encoded)
        nav = ''.join(f'<li><a href="{navigation_ref(name)}#uri-fragment">Chapter {i}</a></li>'
                      for i, name in enumerate(names))
        archive.writestr(directory + '/nav.xhtml',
            '<html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops">'
            f'<body><nav epub:type="toc"><ol>{nav}</ol></nav></body></html>')
        for i, name in enumerate(names):
            next_href = quote(names[(i + 1) % len(names)], safe='') + '#uri-fragment'
            content = prepared_chapter(f'chapter-{i}').replace('</body>',
                f'<p id="uri-fragment">target</p><p id="uri-language">I zzz</p>'
                f'<a id="uri-next" href="{next_href}">next</a></body>')
            archive.writestr(directory + '/' + name, content)
    return output.getvalue(), directory, names


class Handler(SimpleHTTPRequestHandler):
    def log_message(self, *args): pass
    def translate_path(self, path):
        prefix = '/load/viewer-assets/foliate-js/'
        clean = path.split('?', 1)[0]
        if clean.startswith(prefix):
            relative = Path(clean[len(prefix):])
            if '..' not in relative.parts: return str(ASSETS / relative)
        return super().translate_path(path)
    def do_GET(self):
        fixture = getattr(self.server, 'epub_fixtures', {}).get(self.path)
        if self.path == '/fixture.epub' or fixture is not None:
            data = fixture if fixture is not None else make_epub(); self.send_response(200)
            self.send_header('Content-Type', 'application/epub+zip')
            self.send_header('Content-Length', str(len(data)))
            self.end_headers(); self.wfile.write(data); return
        image_fixture = getattr(self.server, 'image_fixtures', {}).get(self.path)
        if image_fixture is not None:
            requested, release, status, content_type, data = image_fixture
            requested.set()
            if not release.wait(timeout=20):
                self.send_error(504)
                return
            self.send_response(status)
            self.send_header('Content-Type', content_type)
            self.send_header('Content-Length', str(len(data)))
            self.end_headers()
            if data:
                self.wfile.write(data)
            return
        super().do_GET()

BRIDGE = '''(() => {
    window.manabi_compactSegmentSidecarSchemaVersion = 14;
    window.nativeMessages = []; window.bookActionRequests = [];
    window.accountPresentation = '1:1';
    window.persistedProgress = {readSegmentIdentifiers:['previously-read-segment'],sentenceIdentifiersRead:['previously-read-sentence'],articleMarkedAsFinished:false};
    window.historicalReadIDs = ['previously-read-segment'];
    window.bookEpoch = 'initial'; window.chapterEpochs = {}; window.stateSequence = 0;
    let lastLocation = null;
    const handlers = {};
    for (const name of ['ebookViewerInitialized','ebookViewerLoaded','pageMetadataUpdated','updateReadingProgress','ebookNativeMarkReadState','markAllSectionsAsRead','finishedReadingBook','startOver','ebookNavigationVisibility','readerOnError']) {
        handlers[name] = {postMessage(payload) { nativeMessages.push({name,payload}); }};
    }
    handlers.markSectionAsRead = {postMessage(payload) {
        nativeMessages.push({name:'markSectionAsRead',payload});
        queueMicrotask(() => reader?.nativeMarkReadRequestCoordinator?.settle({
            requestID:payload.requestID,sectionId:payload.sectionId,
            manualReadPendingProtocol:1,
            manualReadPendingObservationToken:payload.manualReadPendingObservationToken,
            manualReadPendingState:'finished',
            success:false,errorCode:'simulatedReadRefusal'
        }));
    }};
    window.publishState = (request, nativeRefresh=false) => {
        lastLocation = request; window.lastNativeBookStateRequest = request;
        const key = 'a'.repeat(64);
        const scope = request.isEndPage ? null : {articleProgressID:'book',articleEpochID:bookEpoch,chapterKey:key,chapterEpochID:chapterEpochs[key] ?? null};
        const index = reader.view.renderer.displayedIndex;
        const sectionLocation = reader.view.book.sections[index]?.id;
        const state = {revision:++stateSequence,articleProgressID:'book',articleEpochID:bookEpoch,scope,finished:persistedProgress.articleMarkedAsFinished,
            bookReadPresence:persistedProgress.readSegmentIdentifiers.length?'present':'empty',chapterReadPresence:request.isEndPage?'empty':persistedProgress.readSegmentIdentifiers.length?'present':'empty',
            readSegmentIdentifiers:request.isEndPage?[]:persistedProgress.readSegmentIdentifiers,sentenceIdentifiersRead:request.isEndPage?[]:persistedProgress.sentenceIdentifiersRead};
        const context = {contextID:bookEpoch+'-'+(scope?.chapterEpochID??'0')+'-'+(request.isEndPage?'end':sectionLocation),articleProgressID:'book',articleEpochID:bookEpoch,scope,sectionLocation:request.isEndPage?null:sectionLocation,isEndPage:request.isEndPage};
        window.manabi_bookReadingStateDidUpdate(request.requestID,{ok:true,accountPresentation,state,context,nativeRefresh,location:{sectionURL:request.sectionURL,isEndPage:request.isEndPage,locationRevision:request.locationRevision}});
    };
    handlers.ebookBookReadingState = {postMessage(payload) { queueMicrotask(()=>publishState(payload)); }};
    handlers.ebookBookAction = {postMessage(payload) { bookActionRequests.push(payload); }};
    window.webkit = {messageHandlers:handlers};
    window.replyToBookAction = async(request,ok) => {
        let navigation;
        if(ok) {
            if(request.action==='finishBook') persistedProgress.articleMarkedAsFinished=true;
            else {
                if(request.action==='startBookOver') { bookEpoch=request.requestID;persistedProgress.articleMarkedAsFinished=false; }
                else chapterEpochs[request.context.scope.chapterKey]=request.requestID;
                persistedProgress.readSegmentIdentifiers=[];persistedProgress.sentenceIdentifiersRead=[];
            }
            publishState(lastLocation,true);
            if(request.action!=='finishBook') navigation=await reader.navigateBookReadingAction({
                action:request.action,accountPresentation,articleProgressID:'book',articleEpochID:bookEpoch,chapterEpochID:request.action==='startChapterOver'?request.requestID:null,
                sectionLocation:request.context.sectionLocation,locationRevision:request.context.locationRevision});
        }
        window.manabi_bookActionDidComplete(request.deliveryID,{requestID:request.requestID,accountPresentation,ok,committed:ok,
            finished:persistedProgress.articleMarkedAsFinished,navigation,...(ok?{}:{error:'Simulated native write failure'})});
    };
})();'''

class ViewerAssetServer(ThreadingHTTPServer):
    # A browser discovers the complete ES module graph concurrently. The
    # default five-connection backlog can reset those requests before our
    # loopback server accepts them, leaving the viewer script uninitialized.
    request_queue_size = 128


class BookEndcapShellTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.server = ViewerAssetServer(('127.0.0.1', 0), partial(Handler, directory=str(ROOT)))
        cls.addClassCleanup(cls.server.server_close)
        Thread(target=cls.server.serve_forever, daemon=True).start()
        cls.addClassCleanup(cls.server.shutdown)
        cls.pw = sync_playwright().start()
        cls.addClassCleanup(cls.pw.stop)
        launch_args = ['--disable-features=MacAppCodeSignClone'] if sys.platform == 'darwin' else []
        cls.browser = cls.pw.chromium.launch(
            executable_path=os.environ.get('CHROMIUM_PATH'), headless=True,
            args=launch_args)
        # unittest runs class cleanups even if setup or an earlier cleanup fails.
        # Reverse registration closes the browser before its Playwright runtime.
        cls.addClassCleanup(cls.browser.close)

    def test_epub_inline_css_comment_separated_declarations(self):
        # Real browser DOM traversal, serialization and CSS application through
        # shipping Loader callers; this Chromium case is not WebKit evidence.
        page = self.browser.new_page(viewport={'width': 800, 'height': 600})
        self.addCleanup(page.close)
        page.route('**/epub-inline-css', lambda route: route.fulfill(
            status=200, content_type='text/html', body='<!doctype html><title>CSS fixture</title>'))
        page.goto(f'http://127.0.0.1:{self.server.server_port}/epub-inline-css')
        result = page.evaluate(r"""async () => {
            const { Loader } = await import('/load/viewer-assets/foliate-js/epub.js')
            const check = (condition, message) => { if (!condition) throw new Error(message) }
            const baseSheet = `#from-style {
                content: "keep; { 10vw";
                /* lead */ page-break-before/**/: always;
                -epub-writing-mode /* a */ \t/**/ : vertical-rl;
                width: 1e1vw;
                --label: "page-break-before/**/: 10vw";
                --url: url("https://example.com/10vw");
            }
            ${String.raw`#exact { --mode\{: vertical-rl; -epub-writing-mode: var(--mode\{); }`}`
            const baseAttribute = `content: 'keep; { 10vw'; /* lead */ -epub-writing-mode/**/: vertical-rl;
                page-break-inside /* a */\t/**/: avoid; width: -1e-1vw;
                --label: page-break-before/**/:value;`
            const checked = []
            for (const mediaType of ['text/html', 'application/xhtml+xml']) {
                for (const [identifier, prefixed] of [
                    [String.raw`--mode\{`, true], [String.raw`--mode\7b `, true],
                    [String.raw`--mode\00007b`, true], [String.raw`--mode\\\{`, true],
                    [String.raw`--mode\5c \{`, true], ['--mode', false],
                ]) {
                    const breakIdentifier = identifier.replace('--mode', '--break')
                    let sheet = baseSheet.replace('#from-style {',
                        `#from-style { ${identifier}: vertical-rl; ${breakIdentifier}: always;`)
                    // Replace only the intended property value, preserving the
                    // escaped variable's authored name and declaration bytes.
                    sheet = sheet.replace('-epub-writing-mode /* a */ \t/**/ : vertical-rl;',
                        `-epub-writing-mode /* a */ \t/**/ : var(${identifier});`)
                        .replace('page-break-before/**/: always;',
                            `page-break-before/**/: var(${breakIdentifier});`)
                    let attribute = `${identifier}: vertical-rl; ` + baseAttribute
                        .replace('-epub-writing-mode/**/: vertical-rl;',
                            `-epub-writing-mode/**/: var(${identifier});`)
                    if (!prefixed) {
                        sheet = sheet.replace('-epub-writing-mode', 'writing-mode')
                        attribute = attribute.replace('-epub-writing-mode', 'writing-mode')
                    }
                    const expectedSheet = sheet
                        .replace('page-break-before/**/:', '-webkit-column-break-before/**/:')
                        .replace('-epub-writing-mode /* a */', 'writing-mode /* a */')
                        .replace('width: 1e1vw', 'width: 80px')
                        .replace('-epub-writing-mode: var(', 'writing-mode: var(')
                    const item = { href: 'OPS/chapter.xhtml', mediaType }
                    const source = `<!DOCTYPE html><html xmlns="http://www.w3.org/1999/xhtml"><head>
                        <title>Inline CSS</title><style>${sheet}</style></head><body>
                        <p id="from-style">Style element</p><p id="exact">Exact escaped-brace case</p>
                        <p id="from-attribute" style="${attribute}">Style attribute</p>
                        </body></html>`
                    // XML normalizes attribute whitespace during the caller's
                    // first parse; compare against that real DOM value.
                    const originalAttribute = new DOMParser().parseFromString(source, mediaType)
                        .querySelector('#from-attribute').getAttribute('style')
                    const expectedAttribute = originalAttribute
                        .replace('-epub-writing-mode/**/:', 'writing-mode/**/:')
                        .replace('page-break-inside /* a */', '-webkit-column-break-inside /* a */')
                        .replace('width: -1e-1vw', 'width: -0.8px')
                    const loader = new Loader({ resources: { manifest: [item] },
                        loadText: async () => source,
                        loadBlob: async () => { throw new Error('unexpected raw resource') },
                    })
                    const frame = document.createElement('iframe')
                    try {
                        const url = await loader.loadItem(item)
                        const output = await (await fetch(url)).text()
                        const parsed = new DOMParser().parseFromString(output, mediaType)
                        check(!parsed.querySelector('parsererror'), 'serialized chapter must parse')
                        check(parsed.querySelector('style').textContent === expectedSheet, 'style element preserves protected text/comments')
                        check(parsed.querySelector('#from-attribute').getAttribute('style') === expectedAttribute,
                            'style attribute preserves protected text/comments')
                        await new Promise((resolve, reject) => {
                            frame.onload = resolve
                            frame.onerror = () => reject(new Error('chapter frame failed'))
                            frame.src = url
                            document.body.append(frame)
                        })
                        const doc = frame.contentDocument
                        const styleTarget = doc.querySelector('#from-style')
                        const attributeTarget = doc.querySelector('#from-attribute')
                        const style = frame.contentWindow.getComputedStyle(styleTarget)
                        check(style.writingMode === 'vertical-rl', 'style element affects actual layout style')
                        check(frame.contentWindow.getComputedStyle(doc.querySelector('#exact')).writingMode === 'vertical-rl',
                            'exact escaped-brace case affects actual layout style')
                        check(style.width === '80px', 'viewport exponent dimension is adapted')
                        check(frame.contentWindow.getComputedStyle(attributeTarget).writingMode === 'vertical-rl',
                            'style attribute affects actual layout style')
                        // Prefixed inline aliases may serialize as empty even when
                        // parsed. Assert the effective canonical fragmentation policy.
                        check(frame.contentWindow.getComputedStyle(attributeTarget).getPropertyValue('break-inside') === 'avoid',
                            'style attribute preserves effective break avoidance')
                        check(style.getPropertyValue('break-before') === 'column',
                            'style element preserves the effective forced column break')
                    } finally {
                        frame.remove()
                        loader.destroy()
                    }
                }
                checked.push(mediaType)
            }
            return checked
        }""")
        self.assertEqual(result, ['text/html', 'application/xhtml+xml'])

    def test_css_layout_adaptation_preserves_selectors_and_scientific_dimensions(self):
        page = self.browser.new_page(viewport={'width': 390, 'height': 844})
        self.addCleanup(page.close)
        page.goto(f'http://127.0.0.1:{self.server.server_port}/load/viewer-assets/foliate-js/ebook-viewer.html')
        result = page.evaluate('''async () => {
            const {Loader} = await import('./epub.js');
            const loader = new Loader({resources:{manifest:[]},loadText:async()=>null,loadBlob:async()=>null});
            const frame = document.createElement('iframe');
            document.body.append(frame);
            try {
                const source = '@media (min-width: 0px) { .w10vw#page-break-before.has-epub-marker {'
                    + ' width: 1e2vw; height: 1e1vh; --epub-size: 2e1px; font-size: var(--epub-size);'
                    + ' -epub-writing-mode: horizontal-tb; page-break-before: always; } }';
                const css = await loader.replaceCSS(source,'OPS/book.css');
                const doc = frame.contentDocument;
                const style = doc.createElement('style');
                style.textContent = css;
                doc.head.append(style);
                const target = doc.createElement('div');
                target.id = 'page-break-before';
                target.className = 'w10vw has-epub-marker';
                doc.body.append(target);
                const computed = frame.contentWindow.getComputedStyle(target);
                return {css, width:parseFloat(computed.width), height:parseFloat(computed.height),
                    fontSize:computed.fontSize,writingMode:computed.writingMode,
                    breakBefore:computed.webkitColumnBreakBefore,
                    viewportWidth:innerWidth,viewportHeight:innerHeight};
            } finally { frame.remove(); loader.destroy(); }
        }''')
        self.assertIn('.w10vw#page-break-before.has-epub-marker', result['css'])
        self.assertIn('--epub-size: 2e1px', result['css'])
        self.assertAlmostEqual(result['width'], result['viewportWidth'], places=2)
        self.assertAlmostEqual(result['height'], result['viewportHeight'] / 10, places=1)
        self.assertEqual(result['fontSize'], '20px')
        self.assertEqual(result['writingMode'], 'horizontal-tb')
        self.assertEqual(result['breakBefore'], 'always')

    def test_saved_text_cfis_survive_wrapping_a_mixed_content_chapter(self):
        def chapter(name):
            return prepared_chapter(name).replace('\n<p>', '<div id="reader-content">\nOpening text. '
                '<section id="chapter" data-mnb-legacy-cfi-root="true"><p>').replace(
                '</p>', '</p></section> Closing credits.</div>')

        self.server.epub_fixtures = getattr(self.server, 'epub_fixtures', {})
        path = '/saved-mixed-content-cfis.epub'
        self.server.epub_fixtures[path] = make_epub(chapter)
        self.addCleanup(self.server.epub_fixtures.pop, path)
        page = self.browser.new_page()
        self.addCleanup(page.close)
        page.add_init_script(BRIDGE)
        page.goto(f'http://127.0.0.1:{self.server.server_port}/load/viewer-assets/foliate-js/ebook-viewer.html')
        wait_for_reader(page, 'typeof window.loadEBook === "function"')
        page.evaluate('(path) => loadEBook({url:location.origin+path, layoutMode:"paginated"})', path)
        wait_for_reader(page, 'reader?.initialDisplaySettled === true')
        result = page.evaluate("""() => {
            const view = reader.view
            const doc = view.renderer.getContents()[0].doc
            const previous = doc.cloneNode(true)
            const wrapper = previous.getElementById('reader-content')
            const formerRoot = previous.getElementById('chapter')
            wrapper.replaceWith(...wrapper.childNodes)
            formerRoot.id = 'reader-content'
            formerRoot.removeAttribute('data-mnb-legacy-cfi-root')
            const texts = (doc, root) => [root.previousSibling, doc.querySelector('m-t').firstChild, root.nextSibling]
            const current = texts(doc, doc.getElementById('chapter'))
            const old = texts(previous, formerRoot)
            const resolve = (source, nodes, target) => {
                const range = source.createRange()
                range.setStart(nodes[0], 1)
                range.setEnd(nodes[1], 3)
                const cfi = view.getCFI(0, range)
                return view.resolveCFI(cfi).anchor(target)
            }
            const checks = []
            for (const [source, nodes] of [[previous, old], [doc, current]]) {
                for (const [a, b] of [[0, 0], [1, 1], [2, 2], [0, 2]]) {
                    const restored = resolve(source, [nodes[a], nodes[b]], doc)
                    checks.push(restored.startContainer === current[a] && restored.startOffset === 1
                        && restored.endContainer === current[b] && restored.endOffset === 3)
                }
            }
            const unmarked = doc.cloneNode(true)
            unmarked.getElementById('chapter').removeAttribute('data-mnb-legacy-cfi-root')
            const ordinary = resolve(previous, [old[1], old[1]], unmarked)
            return {checks, unmarkedUsesOrdinaryPath: ordinary.startContainer !== unmarked.querySelector('m-t').firstChild}
        }""")
        self.assertEqual(result, {'checks': [True] * 8, 'unmarkedUsesOrdinaryPath': True})

    def test_saved_cfi_in_preserved_publisher_fragment_restores_through_native_bridge(self):
        def chapter(name):
            return prepared_chapter(name).replace('<p>', '<section id="chapter" data-mnb-reader-content-root="true">'
                '<p>Before.</p><main id="reader-content"><p>').replace('</p>\n<script', '</p></main></section>\n<script')

        self.server.epub_fixtures = getattr(self.server, 'epub_fixtures', {})
        path = '/saved-publisher-fragment.epub'
        self.server.epub_fixtures[path] = make_epub(chapter)
        self.addCleanup(self.server.epub_fixtures.pop, path)
        page = self.browser.new_page()
        self.addCleanup(page.close)
        page.add_init_script(BRIDGE)
        page.goto(f'http://127.0.0.1:{self.server.server_port}/load/viewer-assets/foliate-js/ebook-viewer.html')
        wait_for_reader(page, 'typeof window.loadEBook === "function"')
        page.evaluate('(path) => loadEBook({url:location.origin+path, layoutMode:"paginated"})', path)
        wait_for_reader(page, 'reader?.initialDisplaySettled === true')
        actual = page.evaluate("""async () => {
            const view = reader.view
            const previous = await view.book.sections[1].createDocument()
            const section = previous.getElementById('chapter')
            const fragment = previous.getElementById('reader-content')
            fragment.replaceWith(...fragment.childNodes)
            section.id = 'reader-content'
            const saved = node => {
                const range = previous.createRange()
                range.setStart(node, 0)
                range.collapse(true)
                return view.getCFI(1, range)
            }
            const savedRoot = saved(section)
            const savedText = saved(previous.querySelector('m-t').firstChild)
            await loadLastPosition({cfi:savedText, stateSettleTimeoutMs:1500})
            const doc = view.renderer.getContents().find(content => content.index === 1).doc
            const position = view.resolveCFI(savedText).anchor(doc)
            const root = view.resolveCFI(savedRoot).anchor(doc)
            const target = doc.getElementById('reader-content')
            const fragmentLink = view.resolveNavigation('OPS/two.xhtml#reader-content').anchor(doc)
            return {state:window.__manabiInitialRestoreResult.terminalState,
                text:position.startContainer === target.querySelector('m-t').firstChild,
                offset:position.startOffset, collapsed:position.collapsed,
                root:root.startContainer === doc.getElementById('chapter'), fragment:fragmentLink === target}
        }""")
        self.assertEqual(actual, {'state': 'satisfied', 'text': True, 'offset': 0, 'collapsed': True,
                                  'root': True, 'fragment': True})

    def test_search_cfis_target_processed_structure_from_raw_archive(self):
        processed = {f'OPS/{name}.xhtml': prepared_chapter(name) for name in ['one', 'two']}
        def raw_chapter(name):
            return re.sub(r'</?m-(?:s|m|t)\b[^>]*>', '', processed[f'OPS/{name}.xhtml'])
        self.server.epub_fixtures = getattr(self.server, 'epub_fixtures', {})
        path = '/search-processed-structure.epub'
        self.server.epub_fixtures[path] = make_epub(raw_chapter)
        self.addCleanup(self.server.epub_fixtures.pop, path)
        page = self.browser.new_page(viewport={'width':390, 'height':844})
        self.addCleanup(page.close)
        page.add_init_script(BRIDGE)
        page.add_init_script("""(() => {
            const processed = """ + json.dumps(processed) + """;
            const originalFetch = window.fetch.bind(window);
            window.processedDocumentRequests = [];
            window.fetch = (input, options) => {
                const url = new URL(typeof input === 'string' ? input : input.url, location.href);
                if (url.protocol === 'ebook:' && url.pathname === '/processed-section') {
                    const subpath = url.searchParams.get('subpath');
                    processedDocumentRequests.push(subpath);
                    return Promise.resolve(new Response(processed[subpath] ?? '', {
                        status:processed[subpath] ? 200 : 404,
                        headers:{'Content-Type':'text/html; charset=utf-8', 'X-Manabi-Processing-Authoritative':'true'}
                    }));
                }
                return originalFetch(input, options);
            };
        })();""")
        page.goto(f'http://127.0.0.1:{self.server.server_port}/load/viewer-assets/foliate-js/ebook-viewer.html')
        wait_for_reader(page, 'typeof window.loadEBook === "function"')
        page.evaluate('loadEBook({url:location.origin+"/search-processed-structure.epub",layoutMode:"paginated"})')
        wait_for_reader(page, 'reader?.initialDisplaySettled === true')
        result = page.evaluate("""async () => {
            const view = reader.view;
            const raw = new DOMParser().parseFromString(await view.book.loadText('OPS/one.xhtml'), 'application/xhtml+xml');
            const liveState = () => ({hrefs:[...__manabiLiveProcessedSectionHrefs],
                first:__manabiFirstLiveSectionHref, inflight:__manabiInflightLiveReplaceTextCount ?? 0});
            const liveBefore = liveState();
            await view.book.sections[1].createDocument();
            const detached = await view.book.sections[0].createDocument();
            const rendered = view.renderer.getContents().find(content => content.index === 0).doc;
            const hits = [];
            for await (const result of view.search({query:'猫',index:0})) {
                if (!result?.excerpt) continue;
                const range = view.resolveCFI(result.cfi).anchor(rendered);
                hits.push({text:range.toString(),match:result.excerpt.match,
                    inSegment:range.startContainer.parentElement.closest('m-t') !== null});
            }
            return {rawSegments:raw.querySelectorAll('m-m').length,
                detachedSegments:detached.querySelectorAll('m-m').length,
                renderedSegments:rendered.querySelectorAll('m-m').length, hits,
                liveBefore, liveAfter:liveState(), requests:[...processedDocumentRequests]};
        }""")
        self.assertEqual(result['liveAfter'], result['liveBefore'])
        self.assertIn('OPS/two.xhtml', result['requests'])
        self.assertEqual(result['rawSegments'], 0)
        self.assertEqual(result['detachedSegments'], 1)
        self.assertEqual(result['renderedSegments'], 1)
        self.assertEqual(result['hits'], [{'text':'猫','match':'猫','inSegment':True}])

    def test_search_svg_spine_documents_and_later_html_keep_valid_cfis(self):
        def chapter(name):
            text = prepared_chapter(name)
            return text.replace('</body>', '<p id="after-svg">HTMLneedle</p></body>') if name == 'two' else text
        output = BytesIO()
        with zipfile.ZipFile(BytesIO(make_epub(chapter))) as original, zipfile.ZipFile(output, 'w') as archive:
            for info in original.infolist():
                content = original.read(info)
                if info.filename == 'OPS/book.opf':
                    content = content.decode().replace('<item id="two"',
                        '<item id="graphic" href="graphic.svg" media-type="image/svg+xml"/><item id="two"')
                    content = content.replace('<itemref idref="two"/>', '<itemref idref="graphic"/><itemref idref="two"/>').encode()
                archive.writestr(info, content)
            archive.writestr('OPS/graphic.svg', '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 600 800">'
                '<title>titleneedle</title><desc>descneedle</desc><metadata>metadataneedle</metadata>'
                '<defs><text>defsneedle</text></defs><symbol><text>symbolneedle</text></symbol>'
                '<text id="svg-text" x="20" y="40">SVGneedle</text>'
                '<text id="svg-inline" x="20" y="80">read<tspan>ing</tspan></text>'
                '<text id="svg-label-one" x="20" y="120">joined</text>'
                '<text id="svg-label-two" x="20" y="160"><tspan>labels</tspan></text></svg>')
        self.server.epub_fixtures = getattr(self.server, 'epub_fixtures', {})
        path = '/search-svg-spine.epub'
        self.server.epub_fixtures[path] = output.getvalue()
        self.addCleanup(self.server.epub_fixtures.pop, path)
        page = self.browser.new_page(viewport={'width':390, 'height':844})
        self.addCleanup(page.close)
        page.add_init_script(BRIDGE)
        page.goto(f'http://127.0.0.1:{self.server.server_port}/load/viewer-assets/foliate-js/ebook-viewer.html')
        wait_for_reader(page, 'typeof window.loadEBook === "function"')
        page.evaluate('loadEBook({url:location.origin+"/search-svg-spine.epub",layoutMode:"paginated"})')
        wait_for_reader(page, 'reader?.initialDisplaySettled === true')
        result = page.evaluate("""async () => {
            const view = reader.view;
            const svg = await view.book.sections[1].createDocument();
            const html = await view.book.sections[2].createDocument();
            const matches = [];
            let done = false;
            for await (const result of view.search({query:'needle'})) {
                if (result === 'done') done = true;
                for (const hit of result?.subitems ?? []) {
                    const resolved = view.resolveCFI(hit.cfi);
                    const range = resolved.anchor(resolved.index === 1 ? svg : html);
                    matches.push({index:resolved.index,text:range.toString(),match:hit.excerpt.match,
                        parent:range.startContainer.parentElement.localName});
                }
            }
            const direct = [];
            for await (const hit of view.search({query:'SVGneedle',index:1})) {
                if (!hit?.excerpt) continue;
                direct.push(view.resolveCFI(hit.cfi).anchor(svg).toString());
            }
            const phrases = {};
            for (const query of ['reading','joinedlabels','joined']) {
                phrases[query] = [];
                for await (const hit of view.search({query,index:1,matchWholeWords:true})) {
                    if (!hit?.excerpt) continue;
                    const range = view.resolveCFI(hit.cfi).anchor(svg);
                    phrases[query].push({text:range.toString(),start:range.startContainer.parentElement.closest('text').id,
                        end:range.endContainer.parentElement.closest('text').id});
                }
            }
            return {svgBody:svg.body,svgRoot:svg.documentElement.localName,matches,direct,phrases,done};
        }""")
        self.assertIsNone(result['svgBody'])
        self.assertEqual(result['svgRoot'], 'svg')
        self.assertEqual(result['matches'], [{'index':1,'text':'needle','match':'needle','parent':'text'},
                                            {'index':2,'text':'needle','match':'needle','parent':'p'}])
        self.assertEqual(result['direct'], ['SVGneedle'])
        self.assertEqual(result['phrases'], {'reading':[{'text':'reading','start':'svg-inline','end':'svg-inline'}],
            'joinedlabels':[], 'joined':[{'text':'joined','start':'svg-label-one','end':'svg-label-one'}]})
        self.assertTrue(result['done'])

    def test_search_ruby_base_text_keeps_processed_cfi_structure(self):
        authored = ('<p id="generated-ruby">漢字を</p>'
                    '<p id="authored-ruby"><ruby>東京<rp>（</rp><rt>とうきょう</rt><rp>）</rp></ruby>へ</p>'
                    '<p id="complex-ruby"><ruby><rb>大阪</rb><rtc><rt>おおさか</rt></rtc></ruby>に</p>')
        generated = ('<m-s><m-m id="mnb-ruby"><ruby class="mnb-gen"><m-t>漢字</m-t>'
                     '<rt>かんじ</rt></ruby><m-t>を</m-t></m-m></m-s>')
        def raw_chapter(name):
            return prepared_chapter(name).replace('</body>', authored + '</body>')
        processed = {f'OPS/{name}.xhtml': raw_chapter(name).replace(
            '<p id="generated-ruby">漢字を</p>', f'<p id="generated-ruby">{generated}</p>') for name in ['one','two']}
        self.server.epub_fixtures = getattr(self.server, 'epub_fixtures', {})
        path = '/search-ruby.epub'
        self.server.epub_fixtures[path] = make_epub(raw_chapter)
        self.addCleanup(self.server.epub_fixtures.pop, path)
        page = self.browser.new_page(viewport={'width':390, 'height':844})
        self.addCleanup(page.close)
        page.add_init_script(BRIDGE)
        page.add_init_script("""(() => {
            const processed = """ + json.dumps(processed) + """;
            const originalFetch = window.fetch.bind(window);
            window.fetch = (input, options) => {
                const url = new URL(typeof input === 'string' ? input : input.url, location.href);
                if (url.protocol === 'ebook:' && url.pathname === '/processed-section') {
                    const html = processed[url.searchParams.get('subpath')];
                    return Promise.resolve(new Response(html ?? '', {status:html ? 200 : 404,
                        headers:{'Content-Type':'text/html; charset=utf-8','X-Manabi-Processing-Authoritative':'true'}}));
                }
                return originalFetch(input, options);
            };
        })();""")
        page.goto(f'http://127.0.0.1:{self.server.server_port}/load/viewer-assets/foliate-js/ebook-viewer.html')
        wait_for_reader(page, 'typeof window.loadEBook === "function"')
        page.evaluate('loadEBook({url:location.origin+"/search-ruby.epub",layoutMode:"paginated"})')
        wait_for_reader(page, 'reader?.initialDisplaySettled === true')
        result = page.evaluate("""async () => {
            const view = reader.view;
            const raw = new DOMParser().parseFromString(await view.book.loadText('OPS/one.xhtml'),'application/xhtml+xml');
            const detached = await view.book.sections[0].createDocument();
            const rendered = view.renderer.getContents().find(content=>content.index===0).doc;
            const annotationCount = doc=>doc.querySelectorAll('rt,rp,rtc').length;
            const before = [annotationCount(detached),annotationCount(rendered)];
            const run = async query => {
                const hits = [];
                for await (const hit of view.search({query,index:0})) {
                    if (!hit?.excerpt) continue;
                    const range = view.resolveCFI(hit.cfi).anchor(rendered);
                    const surface = range.cloneContents();
                    surface.querySelectorAll('rt,rp,rtc').forEach(node=>node.remove());
                    hits.push({match:hit.excerpt.match,surface:surface.textContent,
                        id:range.startContainer.parentElement.closest('p').id,
                        start:range.startContainer.parentElement.localName,end:range.endContainer.parentElement.localName,
                        startOffset:range.startOffset,endOffset:range.endOffset});
                }
                return hits;
            };
            const generated = await run('漢字を'), authored = await run('東京へ'), complex = await run('大阪に');
            const annotations = [];
            for (const query of ['かんじ','かんじを','とうきょう','おおさか','（','）']) annotations.push(...await run(query));
            return {rawGeneratedAnnotations:raw.querySelectorAll('#generated-ruby rt').length,
                before,after:[annotationCount(detached),annotationCount(rendered)],generated,authored,complex,annotations};
        }""")
        def match(text, element_id, start, end):
            return {'match':text,'surface':text,'id':element_id,'start':start,'end':end,'startOffset':0,'endOffset':1}
        self.assertEqual(result['rawGeneratedAnnotations'], 0)
        self.assertEqual(result['before'], [6,6])
        self.assertEqual(result['after'], result['before'])
        self.assertEqual(result['generated'], [match('漢字を','generated-ruby','m-t','m-t')])
        self.assertEqual(result['authored'], [match('東京へ','authored-ruby','ruby','p')])
        self.assertEqual(result['complex'], [match('大阪に','complex-ruby','rb','p')])
        self.assertEqual(result['annotations'], [])

    def test_search_unvisited_invalid_xhtml_uses_html_fallback(self):
        def chapter(name):
            text = prepared_chapter(name)
            if name == 'two':
                text = text.replace('</body>', '<p id="malformed-search">needle & searchable</p></body>')
            return text
        self.server.epub_fixtures = getattr(self.server, 'epub_fixtures', {})
        path = '/search-invalid-xhtml.epub'
        self.server.epub_fixtures[path] = make_epub(chapter)
        self.addCleanup(self.server.epub_fixtures.pop, path)
        page = self.browser.new_page(viewport={'width': 390, 'height': 844})
        self.addCleanup(page.close)
        page.add_init_script(BRIDGE)
        page.goto(f'http://127.0.0.1:{self.server.server_port}/load/viewer-assets/foliate-js/ebook-viewer.html')
        wait_for_reader(page, 'typeof window.loadEBook === "function"')
        page.evaluate('loadEBook({url:location.origin+"/search-invalid-xhtml.epub",layoutMode:"paginated"})')
        wait_for_reader(page, 'reader?.initialDisplaySettled === true')
        result = page.evaluate('''async () => {
            const view = reader.view;
            const item = view.book.resources.getItemByHref('OPS/two.xhtml');
            const initialType = item.mediaType;
            const source = await view.book.loadText(item.href);
            const invalidXML = !!new DOMParser().parseFromString(source,'application/xhtml+xml').querySelector('parsererror');
            const detached = await view.book.sections[1].createDocument();
            const matches = [];
            let done = false;
            for await (const result of view.search({query:'needle'})) {
                if (result === 'done') done = true;
                for (const match of result?.subitems ?? []) {
                    const resolved = view.resolveCFI(match.cfi);
                    const range = resolved.anchor(detached);
                    matches.push({match:match.excerpt.match,index:resolved.index,text:range.toString()});
                }
            }
            return {initialType,invalidXML,contentType:detached.contentType,
                body:!!detached.body,matches,done};
        }''')
        self.assertEqual(result['initialType'], 'application/xhtml+xml')
        self.assertTrue(result['invalidXML'])
        self.assertEqual(result['contentType'], 'text/html')
        self.assertTrue(result['body'])
        self.assertEqual(result['matches'], [{'match':'needle','index':1,'text':'needle'}])
        self.assertTrue(result['done'])

    def test_uri_navigation_snapshot_and_raw_warm_identity(self):
        for with_toc in (True, False):
            with self.subTest(with_toc=with_toc):
                archive, directory, names = make_uri_epub(with_toc)
                self.server.epub_fixtures = getattr(self.server, 'epub_fixtures', {})
                path = f'/uri-navigation-{with_toc}.epub'
                self.server.epub_fixtures[path] = archive
                self.addCleanup(self.server.epub_fixtures.pop, path)
                page = self.browser.new_page(viewport={'width': 390, 'height': 844})
                self.addCleanup(page.close)
                page.add_init_script(BRIDGE)
                page.goto(f'http://127.0.0.1:{self.server.server_port}/load/viewer-assets/foliate-js/ebook-viewer.html')
                wait_for_reader(page, 'typeof window.loadEBook === "function"')
                page.evaluate('(path) => loadEBook({url:location.origin+path,layoutMode:"paginated"})', path)
                wait_for_reader(page, 'reader?.initialDisplaySettled === true')
                canonical = [quote(directory + '/' + name, safe='/') for name in names]
                raw = [directory + '/' + name for name in names]
                self.assertEqual(page.evaluate('reader.view.book.sections.map(s => s.id)'), raw)
                self.assertEqual(page.evaluate('reader.view.book.sections.map(s => s.href)'), canonical)
                first = page.evaluate('reader.buildGoToSheetSnapshot()')
                self.assertEqual(first['currentChapterHref'], canonical[0])
                references = page.evaluate('''(canonical) => {
                    const section = reader.view.book.sections[0];
                    const name = canonical.slice(canonical.lastIndexOf('/') + 1);
                    const external = '//example.com/a%2Fb?token=x%2By#part';
                    const rejected = ['nested%2F/../', 'nested%5C/../'].map(prefix => {
                        try { section.resolveHref(prefix + name + '?edition=2'); return false; }
                        catch (error) { return error instanceof URIError; }
                    });
                    return {internal:section.resolveHref(name + '?next=nested%2Fpart#part%2Ftoken'),
                        external:section.resolveHref(external), rejected};
                }''', canonical[0])
                self.assertEqual(references, {
                    'internal': canonical[0] + '#part%2Ftoken',
                    'external': 'https://example.com/a%2Fb?token=x%2By#part',
                    'rejected': [True, True],
                })
                self.assertEqual(first['currentChapterTitle'], 'Chapter 0' if with_toc else '100%')
                self.assertTrue(all(item['percent'] is not None for item in first['chapters']))
                locale = page.evaluate('''async () => {
                    const matches = [];
                    for await (const item of reader.view.search({query:'ı', index:0, matchDiacritics:true})) {
                        if (item?.excerpt) matches.push(item.excerpt.match);
                    }
                    return matches;
                }''')
                self.assertEqual(locale, ['I'])
                for i in range(1, len(names)):
                    page.evaluate('''() => reader.view.renderer.getContents()[0].doc.getElementById('uri-next').click()''')
                    wait_for_reader(page, f'reader.view.renderer.displayedIndex === {i} && reader.view.lastLocation?.index === {i}')
                    snapshot = page.evaluate('reader.buildGoToSheetSnapshot()')
                    self.assertEqual(snapshot['currentChapterHref'], canonical[i])
                warm = page.evaluate('''(raw) => {
                    manabi_syncLiveSettledSections({hrefs:raw.slice(0,3), firstLiveHref:raw[0]});
                    return {hrefs:[...__manabiLiveProcessedSectionHrefs], first:__manabiFirstLiveSectionHref};
                }''', raw)
                self.assertEqual(warm, {'hrefs': sorted(raw[:3]), 'first': raw[0]})

    def test_search_preserves_inline_words_blocks_locale_and_cfi_ranges(self):
        def chapter(name):
            examples = ('<p id="search-inline">read<span>ing</span></p>'
                        '<p id="search-prefix">read</p><p id="search-suffix">ing</p>'
                        '<div id="search-empty">read<div></div>ing</div>'
                        '<p id="search-locale">I zzz</p>')
            return prepared_chapter(name).replace('</body>', examples + '</body>')

        self.server.epub_fixtures = getattr(self.server, 'epub_fixtures', {})
        path = '/search-boundaries.epub'
        self.server.epub_fixtures[path] = make_epub(chapter)
        self.addCleanup(self.server.epub_fixtures.pop, path)
        page = self.browser.new_page(viewport={'width': 390, 'height': 844})
        self.addCleanup(page.close)
        page.add_init_script(BRIDGE)
        page.goto(f'http://127.0.0.1:{self.server.server_port}/load/viewer-assets/foliate-js/ebook-viewer.html')
        wait_for_reader(page, 'typeof window.loadEBook === "function"')
        page.evaluate('loadEBook({url:location.origin+"/search-boundaries.epub",layoutMode:"paginated"})')
        wait_for_reader(page, 'reader?.initialDisplaySettled === true')
        results = page.evaluate('''async () => {
            const view = reader.view;
            const doc = await view.book.sections[0].createDocument();
            const run = async (query, options = {}) => {
                const matches = [];
                for await (const result of view.search({query, index:0, matchWholeWords:true, ...options})) {
                    if (!result?.excerpt) continue;
                    const resolved = view.resolveCFI(result.cfi);
                    const range = resolved.anchor(doc);
                    matches.push({match:result.excerpt.match, index:resolved.index,
                        start:range.startContainer.parentElement.closest('[id^="search-"]')?.id,
                        end:range.endContainer.parentElement.closest('[id^="search-"]')?.id,
                        startOffset:range.startOffset, endOffset:range.endOffset});
                }
                return matches;
            };
            return {joined:await run('reading'), partial:await run('read'),
                separated:await run('read ing'),
                locale:await run('ı', {matchWholeWords:false, matchDiacritics:true, defaultLocale:'tr'})};
        }''')
        def match(text, start, end, end_offset):
            return {'match': text, 'index': 0, 'start': start, 'end': end,
                    'startOffset': 0, 'endOffset': end_offset}
        self.assertEqual(results['joined'], [match('reading', 'search-inline', 'search-inline', 3)])
        self.assertEqual(results['partial'], [match('read', 'search-prefix', 'search-prefix', 4),
                                               match('read', 'search-empty', 'search-empty', 4)])
        self.assertEqual(results['separated'], [match('read\ning', 'search-prefix', 'search-suffix', 3),
                                                 match('read\ning', 'search-empty', 'search-empty', 3)])
        self.assertEqual(results['locale'], [match('I', 'search-locale', 'search-locale', 1)])

    def test_search_normalization_and_unicode_ranges(self):
        def chapter(name):
            examples = ('<p id="normalized-space">cat  <span>dog</span></p>'
                        '<p id="normalized-format">ca&#xAD;<span>t</span></p>'
                        '<p id="normalized-sharp">Stra<span>ße</span></p>'
                        '<p id="normalized-ligature">o<span>ﬃ</span>ce</p>'
                        '<p id="normalized-oe">c<span>œ</span>ur</p>'
                        '<p id="normalized-ae">c<span>æ</span>lum</p>')
            return prepared_chapter(name).replace('</body>', examples + '</body>')

        self.server.epub_fixtures = getattr(self.server, 'epub_fixtures', {})
        path = '/search-normalization.epub'
        self.server.epub_fixtures[path] = make_epub(chapter)
        self.addCleanup(self.server.epub_fixtures.pop, path)
        page = self.browser.new_page(viewport={'width':390, 'height':844})
        self.addCleanup(page.close)
        page.add_init_script(BRIDGE)
        page.goto(f'http://127.0.0.1:{self.server.server_port}/load/viewer-assets/foliate-js/ebook-viewer.html')
        wait_for_reader(page, 'typeof window.loadEBook === "function"')
        page.evaluate('loadEBook({url:location.origin+"/search-normalization.epub",layoutMode:"paginated"})')
        wait_for_reader(page, 'reader?.initialDisplaySettled === true')
        results = page.evaluate('''async () => {
            const view = reader.view;
            const doc = await view.book.sections[0].createDocument();
            const run = async (query, options = {}) => {
                const matches = [];
                for await (const result of view.search({query,index:0,defaultLocale:'de',...options})) {
                    if (!result?.excerpt) continue;
                    const range = view.resolveCFI(result.cfi).anchor(doc);
                    matches.push({match:result.excerpt.match, text:range.toString(),
                        start:range.startContainer.parentElement.closest('p')?.id,
                        end:range.endContainer.parentElement.closest('p')?.id,
                        startOffset:range.startOffset, endOffset:range.endOffset});
                }
                return matches;
            };
            return {space:await run('cat  dog'), format:await run('ca\u00ADt'),
                sharp:await run('strasse'), ligature:await run('office'),
                oe:await run('coeur',{defaultLocale:'fr'}), ae:await run('caelum',{defaultLocale:'en'}),
                strict:await run('strasse', {matchDiacritics:true})};
        }''')
        def match(text, element_id, end_offset):
            return {'match':text, 'text':text, 'start':element_id, 'end':element_id,
                    'startOffset':0, 'endOffset':end_offset}
        self.assertEqual(results['space'], [match('cat  dog', 'normalized-space', 3)])
        self.assertEqual(results['format'], [match('cat', 'normalized-space', 3),
                                             match('ca\u00ADt', 'normalized-format', 1)])
        self.assertEqual(results['sharp'], [match('Straße', 'normalized-sharp', 2)])
        self.assertEqual(results['ligature'], [match('oﬃce', 'normalized-ligature', 2)])
        self.assertEqual(results['oe'], [match('cœur', 'normalized-oe', 2)])
        self.assertEqual(results['ae'], [match('cælum', 'normalized-ae', 3)])
        self.assertEqual(results['strict'], [])

    def test_xml_chapter_language_precedence_search_ranges_and_rendering(self):
        cases = [
            ('root', 'xml:lang="tr"', '', 'ı', None, 'ltr'),
            ('body', 'lang="en"', 'xml:lang="tr"', 'ı', 'en', 'ltr'),
            ('conflict', 'xml:lang="tr" lang="en"', '', 'ı', 'en', 'ltr'),
            ('unknown-root', 'xml:lang=""', '', 'i', None, ''),
            ('unknown-body', 'lang="tr"', 'xml:lang=""', 'i', 'tr', ''),
            ('html-body', 'xml:lang="tr"', 'lang="en"', 'i', None, 'ltr'),
            ('arabic', 'xml:lang="ar"', '', 'i', None, 'rtl'),
        ]
        for key, root_attrs, body_attrs, expected_query, root_lang, direction in cases:
            with self.subTest(language=key):
                def chapter(name):
                    value = prepared_chapter(name).replace('<html ', '<html ' + root_attrs + ' ', 1)
                    value = value.replace('<body ', '<body ' + body_attrs + ' ', 1)
                    return value.replace('</body>', '<p id="xml-language">I</p></body>')
                self.server.epub_fixtures = getattr(self.server, 'epub_fixtures', {})
                path = f'/xml-language-{key}.epub'
                self.server.epub_fixtures[path] = make_epub(chapter)
                self.addCleanup(self.server.epub_fixtures.pop, path)
                page = self.browser.new_page(viewport={'width':390, 'height':844})
                self.addCleanup(page.close)
                page.add_init_script(BRIDGE)
                page.goto(f'http://127.0.0.1:{self.server.server_port}/load/viewer-assets/foliate-js/ebook-viewer.html')
                wait_for_reader(page, 'typeof window.loadEBook === "function"')
                page.evaluate('(path) => loadEBook({url:location.origin+path,layoutMode:"paginated"})', path)
                wait_for_reader(page, 'reader?.initialDisplaySettled === true')
                results = page.evaluate('''async () => {
                    const view = reader.view;
                    const doc = await view.book.sections[0].createDocument();
                    const run = async query => {
                        const matches = [];
                        for await (const result of view.search({query,index:0,matchDiacritics:true})) {
                            if (!result?.excerpt) continue;
                            const range = view.resolveCFI(result.cfi).anchor(doc);
                            if (range.startContainer.parentElement.closest('p')?.id !== 'xml-language') continue;
                            matches.push({match:result.excerpt.match,text:range.toString(),
                                start:range.startOffset,end:range.endOffset});
                        }
                        return matches;
                    };
                    const root = view.renderer.getContents()[0].doc.documentElement;
                    return {i:await run('i'), dotless:await run('ı'),
                        rootLanguage:root.getAttribute('lang'),direction:root.dir};
                }''')
                expected = [{'match':'I','text':'I','start':0,'end':1}]
                self.assertEqual(results['i'], expected if expected_query == 'i' else [])
                self.assertEqual(results['dotless'], expected if expected_query == 'ı' else [])
                self.assertEqual(results['rootLanguage'], root_lang)
                self.assertEqual(results['direction'], direction)
                page.close()

    def open_spine_fixture(self, initial_cfi=None, *, fraction=None, **book_options):
        self.server.epub_fixtures = getattr(self.server, 'epub_fixtures', {})
        self.server.epub_fixtures['/missing-spine-entry.epub'] = make_epub(
            missing_spine_entry=True, **book_options)
        self.addCleanup(self.server.epub_fixtures.pop, '/missing-spine-entry.epub')
        page = self.browser.new_page(viewport={'width':390, 'height':844})
        self.addCleanup(page.close)
        page.add_init_script(BRIDGE)
        page.goto(f'http://127.0.0.1:{self.server.server_port}/load/viewer-assets/foliate-js/ebook-viewer.html')
        wait_for_reader(page, 'typeof window.loadEBook === "function"')
        page.evaluate('''([cfi, fractionalCompletion]) => loadEBook({
            url:location.origin+"/missing-spine-entry.epub", layoutMode:"paginated",
            initialRestore: cfi || fractionalCompletion != null
                ? {cfi, fractionalCompletion, requestID:"open-chapter"} : null
        })''', [initial_cfi, fraction])
        wait_for_reader(page, 'reader?.initialDisplaySettled === true')
        return page

    def test_fixed_layout_opens_the_first_page_without_a_saved_position(self):
        page = self.open_spine_fixture(fixed_layout=True)
        self.assertTrue(page.evaluate('reader.view.isFixedLayout'))
        self.assertEqual(page.evaluate('reader.view.lastLocation.cfi'), 'epubcfi(/6/4)')
        self.assertEqual(page.evaluate('window.__manabiInitialRestoreResult.terminalState'), 'noTarget')
        self.assertTrue(page.evaluate('reader.hasLoadedLastPosition'))

    def test_fixed_layout_percentage_restores_on_the_requested_page(self):
        page = self.open_spine_fixture(fixed_layout=True, fraction=0)
        self.assertEqual(page.evaluate('reader.view.renderer.currentIndex'), 0)
        self.assertEqual(page.evaluate('window.__manabiInitialRestoreResult.terminalState'), 'satisfied')
        self.assertTrue(page.evaluate('reader.hasLoadedLastPosition'))
        for fraction, index in [(0.25, 0), (0.75, 1), (0, 0)]:
            page.evaluate('fractionalCompletion => loadLastPosition({cfi:"", fractionalCompletion, stateSettleTimeoutMs:500})', fraction)
            self.assertEqual(page.evaluate('reader.view.renderer.currentIndex'), index)
            self.assertEqual(page.evaluate('window.__manabiInitialRestoreResult.terminalState'), 'satisfied')

    def test_fixed_layout_missing_bookmark_can_fall_back_to_percentage(self):
        page = self.open_spine_fixture("epubcfi(/6/2)", fixed_layout=True, fraction=0.75)
        self.assertEqual(page.evaluate('reader.view.renderer.currentIndex'), 1)
        self.assertEqual(page.evaluate('window.__manabiInitialRestoreResult.terminalState'), 'satisfied')
        self.assertEqual(page.evaluate('window.__manabiInitialRestoreResult.resolvedLocator'), 'fraction')

    def test_fixed_layout_page_excluded_from_spreads_uses_percentage_fallback(self):
        page = self.open_spine_fixture("epubcfi(/6/4)", fixed_layout=True, fraction=0.75, nonlinear_cover=True, spread='both')
        for attempt in ['initial', 'later']:
            if attempt == 'later':
                page.evaluate('loadLastPosition({cfi:"epubcfi(/6/4)", fractionalCompletion:0.25, stateSettleTimeoutMs:500})')
            self.assertEqual(page.evaluate('reader.view.renderer.currentIndex'), 1, attempt)
            result = page.evaluate('window.__manabiInitialRestoreResult')
            self.assertEqual(result['terminalState'], 'satisfied', attempt)
            self.assertEqual(result['requestedLocator'], 'spine-cfi', attempt)
            self.assertEqual(result['resolvedLocator'], 'fraction', attempt)

    def test_fixed_layout_saved_page_wins_over_its_end_percentage(self):
        page = self.open_spine_fixture(fixed_layout=True)
        page.evaluate('reader.closeSideBar()')
        page.keyboard.press('ArrowRight')
        wait_for_reader(page, 'reader.view.renderer.currentIndex === 1')
        page.keyboard.press('ArrowLeft')
        saved = page.wait_for_function('''() => {
            const message = nativeMessages.find(({name, payload}) =>
                name === 'updateReadingProgress' && !payload.ebookLocationObservationOnly
                && payload.reason === 'page' && payload.sectionIndex === 0)
            if (!message) return false
            const {cfi, fractionalCompletion} = message.payload
            return {cfi, fractionalCompletion, requestID: 'reopen-fixed'}
        }''').json_value()
        self.assertEqual(saved['cfi'], 'epubcfi(/6/4)')
        self.assertEqual(saved['fractionalCompletion'], 0.5)
        page.reload()
        wait_for_reader(page, 'typeof window.loadEBook === "function"')
        page.evaluate('''initialRestore => loadEBook({
            url:location.origin+"/missing-spine-entry.epub", layoutMode:"paginated", initialRestore
        })''', saved)
        wait_for_reader(page, 'reader?.initialDisplaySettled')
        self.assertEqual(page.evaluate('reader.view.lastLocation.cfi'), saved['cfi'])
        self.assertEqual(page.evaluate('window.__manabiInitialRestoreResult.terminalState'), 'satisfied')
        self.assertTrue(page.evaluate('reader.hasLoadedLastPosition'))
        page.evaluate('reader.view.renderer.next()')
        self.assertEqual(page.evaluate('reader.view.renderer.currentIndex'), 1)
        page.evaluate('saved => loadLastPosition(saved)', saved)
        self.assertEqual(page.evaluate('reader.view.renderer.currentIndex'), 0)
        self.assertEqual(page.evaluate('window.__manabiInitialRestoreResult.terminalState'), 'satisfied')

    def test_fixed_layout_bookmark_can_confirm_the_current_page(self):
        page = self.open_spine_fixture(fixed_layout=True)
        for cfi in ['epubcfi(/6/4)', 'epubcfi(/6/4!/4/2/1:0)']:
            page.evaluate('cfi => loadLastPosition({cfi, stateSettleTimeoutMs:500})', cfi)
            self.assertEqual(page.evaluate('reader.view.renderer.currentIndex'), 0)
            self.assertEqual(page.evaluate('window.__manabiInitialRestoreResult.terminalState'), 'satisfied')

    def test_fixed_layout_missing_bookmark_displays_a_readable_fallback(self):
        page = self.open_spine_fixture("epubcfi(/6/2)", fixed_layout=True)
        self.assertTrue(page.evaluate('reader.view.isFixedLayout'))
        self.assertEqual(page.evaluate('reader.view.lastLocation.cfi'), 'epubcfi(/6/4)')
        self.assertEqual(page.evaluate('window.__manabiInitialRestoreResult.terminalState'), 'failed')
        self.assertFalse(page.evaluate('reader.hasLoadedLastPosition'))

    def test_chapter_bookmark_opens_the_original_spine_entry(self):
        page = self.open_spine_fixture("epubcfi(/6/4)")
        self.assertEqual(page.evaluate('reader.view.lastLocation.cfi'), 'epubcfi(/6/4)')
        self.assertEqual(page.evaluate('window.__manabiInitialRestoreResult.terminalState'), 'satisfied')
        self.assertTrue(page.evaluate('reader.hasLoadedLastPosition'))

    def test_missing_opening_bookmark_keeps_the_book_readable_without_saving_the_fallback(self):
        page = self.open_spine_fixture("epubcfi(/6/2)")
        self.assertEqual(page.evaluate('window.__manabiInitialRestoreResult.terminalState'), 'failed')
        self.assertEqual(page.evaluate('reader.view.lastLocation.cfi'), 'epubcfi(/6/4)')
        self.assertFalse(page.evaluate('reader.hasLoadedLastPosition'))
        self.assertFalse(page.evaluate('!!window.__manabiInitialRestoreHandled'))
        self.assertTrue(page.evaluate('manabiGoToReaderHref("OPS/two.xhtml")'))
        wait_for_reader(page, 'reader.view.renderer.displayedIndex === 1')

    def test_chapter_bookmarks_resolve_after_a_missing_spine_entry(self):
        page = self.open_spine_fixture()
        for step, section in [(6, 1), (4, 0)]:
            cfi = f'epubcfi(/6/{step})'
            page.evaluate('cfi => loadLastPosition({cfi, stateSettleTimeoutMs:1500})', cfi)
            self.assertEqual(page.evaluate('reader.view.renderer.displayedIndex'), section)
            self.assertEqual(page.evaluate('reader.view.lastLocation.cfi'), cfi)
            self.assertEqual(page.evaluate('window.__manabiInitialRestoreResult.terminalState'), 'satisfied')

    def test_missing_chapter_bookmark_does_not_restore_an_unrelated_chapter(self):
        page = self.open_spine_fixture()
        self.assertTrue(page.evaluate('manabiGoToReaderHref("OPS/two.xhtml")'))
        wait_for_reader(page, 'reader.view.renderer.displayedIndex === 1')
        rejected = page.evaluate('''async () => {
            try {
                await loadLastPosition({cfi:"epubcfi(/6/2)", stateSettleTimeoutMs:1500})
                return false
            } catch { return true }
        }''')
        self.assertTrue(rejected)
        self.assertEqual(page.evaluate('window.__manabiInitialRestoreResult.terminalState'), 'failed')
        self.assertEqual(page.evaluate('reader.view.renderer.displayedIndex'), 1)
        self.assertFalse(page.evaluate('reader.hasLoadedLastPosition'))

    def test_malformed_page_without_fallback_cannot_confirm_a_saved_position(self):
        page = self.open_spine_fixture('mnb-loc-v1:0:3:3')
        self.assertEqual(page.evaluate('reader.view.renderer.displayedIndex'), 0)
        self.assertFalse(page.evaluate('reader.hasLoadedLastPosition'))
        self.assertEqual(page.evaluate('window.__manabiInitialRestoreResult.terminalState'), 'failed')
        page.evaluate('loadLastPosition({cfi:"mnb-loc-v1:0:3:3",fractionalCompletion:0.8})')
        self.assertEqual(page.evaluate('reader.view.renderer.displayedIndex'), 1)
        self.assertTrue(page.evaluate('reader.hasLoadedLastPosition'))
        self.assertEqual(page.evaluate('window.__manabiInitialRestoreResult.resolvedLocator'), 'fraction')
        self.assertTrue(page.evaluate("""async () => {
            try { await loadLastPosition({cfi:"mnb-loc-v1:0:3:3", fractionalCompletion:-1}) }
            catch { return true }
            return false
        }"""))
        self.assertEqual(page.evaluate('reader.view.renderer.displayedIndex'), 1)
        self.assertFalse(page.evaluate('reader.hasLoadedLastPosition'))

    def test_retry_after_failed_bookmark_reports_the_recovered_position(self):
        page = self.open_spine_fixture(fraction=0)
        page.evaluate("""async () => {
            try { await loadLastPosition({cfi:"epubcfi(/6/2)", stateSettleTimeoutMs:500}) }
            catch { return }
            throw Error("missing bookmark unexpectedly accepted")
        }""")
        self.assertFalse(page.evaluate('reader.hasLoadedLastPosition'))
        page.evaluate('loadLastPosition({})')
        self.assertFalse(page.evaluate('reader.hasLoadedLastPosition'))
        self.assertEqual(page.evaluate('window.__manabiInitialRestoreResult.terminalState'), 'failed')
        page.evaluate('loadLastPosition({cfi:"",fractionalCompletion:0,stateSettleTimeoutMs:500})')
        self.assertTrue(page.evaluate('reader.hasLoadedLastPosition'))
        self.assertEqual(page.evaluate('window.__manabiInitialRestoreResult.terminalState'), 'satisfied')

    def test_percentage_restore_does_not_mask_a_chapter_only_request(self):
        page = self.open_toc_fixture(long_chapters=True)
        page.evaluate('reader.closeSideBar()')
        page.evaluate('loadLastPosition({cfi:"epubcfi(/6/2)", fractionalCompletion:0.85, stateSettleTimeoutMs:1500})')
        self.assertEqual(page.evaluate('reader.view.renderer.displayedIndex'), 1)
        page.evaluate('loadLastPosition({cfi:"epubcfi(/6/2)", stateSettleTimeoutMs:1500})')
        self.assertEqual(page.evaluate('reader.view.renderer.displayedIndex'), 0)
        self.assertEqual(page.evaluate('reader.view.lastLocation.fractionInSection'), 0)

    def open_endcap_with_back_history(self, *, fixed_layout):
        page = self.open_spine_fixture(fixed_layout=fixed_layout)
        page.evaluate('reader.closeSideBar()')
        self.assertTrue(page.evaluate('manabiGoToReaderPercent(88)'))
        wait_for_reader(page, 'reader.navHUD.currentLocationDescriptor?.sectionIndex === 1')
        page.evaluate('reader.view.next()')
        wait_for_reader(page, 'reader.bookEndcap.visible')
        return page

    def test_fixed_layout_last_page_jumps_leave_endcap_with_confirmation(self):
        page = self.open_endcap_with_back_history(fixed_layout=True)
        for jump in ['manabiGoToReaderPercent(100)', 'manabiGoToReaderHref("OPS/two.xhtml")',
                     'reader.view.goTo(1).then(Boolean)']:
            self.assertTrue(page.evaluate(jump), jump)
            self.assertFalse(page.evaluate('reader.bookEndcap.visible'))
            self.assertEqual(page.evaluate('reader.view.renderer.currentIndex'), 1)
            self.assertEqual(page.evaluate('reader.navHUD.relocateStacks.back.map(d => d.sectionIndex)'), [0])
            # The same request on the already visible page is still a no-op.
            self.assertFalse(page.evaluate(jump), jump)
            page.evaluate('reader.view.next()')
            wait_for_reader(page, 'reader.bookEndcap.visible')

    def test_fixed_layout_failed_back_keeps_endcap_until_retry(self):
        self.check_failed_back_from_endcap(fixed_layout=True)

    def test_hidden_chapter_fragment_does_not_dismiss_endcap(self):
        page = self.open_endcap_with_back_history(fixed_layout=False)
        # The script exists in the chapter but has no visible anchor rectangle.
        self.assertFalse(page.evaluate('manabiGoToReaderHref("OPS/one.xhtml#mnb-segment-metadata")'))
        self.assertTrue(page.evaluate('reader.bookEndcap.visible'))
        self.assertEqual(page.evaluate('reader.view.renderer.displayedIndex'), 1)
        self.assertEqual(page.evaluate('reader.navHUD.currentLocationDescriptor.sectionIndex'), 1)
        self.assertTrue(page.evaluate('manabiTriggerReaderRelocateJump("back")'))
        wait_for_reader(page, '!reader.navHUD.pendingRelocateJump')
        self.assertFalse(page.evaluate('reader.bookEndcap.visible'))
        self.assertEqual(page.evaluate('reader.view.renderer.displayedIndex'), 0)

    def test_paginated_failed_back_keeps_endcap_until_retry(self):
        self.check_failed_back_from_endcap(fixed_layout=False)

    def check_failed_back_from_endcap(self, *, fixed_layout):
        page = self.open_endcap_with_back_history(fixed_layout=fixed_layout)
        page.evaluate('''() => {
            const section = reader.view.book.sections[0]
            const load = section.load
            section.load = async () => {
                section.load = load
                throw new Error('Chapter temporarily unavailable')
            }
        }''')
        self.assertFalse(page.evaluate('manabiTriggerReaderRelocateJump("back")'))
        self.assertTrue(page.evaluate('reader.bookEndcap.visible'))
        self.assertFalse(page.evaluate('!!reader.navHUD.pendingRelocateJump'))
        self.assertEqual(page.evaluate('reader.navHUD.relocateStacks.back.map(d => d.sectionIndex)'), [0])
        self.assertTrue(page.evaluate('manabiTriggerReaderRelocateJump("back")'))
        wait_for_reader(page, '!reader.navHUD.pendingRelocateJump')
        self.assertFalse(page.evaluate('reader.bookEndcap.visible'))
        self.assertEqual(page.evaluate('reader.navHUD.currentLocationDescriptor.sectionIndex'), 0)
        self.assertEqual(page.evaluate('reader.navHUD.relocateStacks.forward.map(d => d.sectionIndex)'), [1])

    def test_repeated_bookmark_leaves_the_end_of_book_screen(self):
        page = self.open_toc_fixture()
        page.evaluate('reader.closeSideBar()')
        restore = 'loadLastPosition({cfi:"epubcfi(/6/4)", stateSettleTimeoutMs:1500})'
        page.evaluate(restore)
        wait_for_reader(page, 'reader.bookReadingRuntime.state.ready')
        page.locator('#btn-scroll-right').click(timeout=5000)
        wait_for_reader(page, 'reader.bookEndcap.visible')
        page.evaluate(restore)
        self.assertFalse(page.evaluate('reader.bookEndcap.visible'))
        self.assertEqual(page.evaluate('reader.view.renderer.displayedIndex'), 1)

    def test_repeated_restore_after_moving_returns_to_the_saved_page(self):
        page = self.open_toc_fixture(long_chapters=True)
        page.evaluate('reader.closeSideBar()')
        restore = 'loadLastPosition({cfi:"mnb-loc-v1:0:3:14", stateSettleTimeoutMs:1500})'
        position = 'reader.view.renderer.pageMetrics().then(({index, page}) => [index, page])'
        page.evaluate(restore)
        self.assertEqual(page.evaluate(position), [0, 4])
        for percent in [35, 84]:
            self.assertTrue(page.evaluate('percent => manabiGoToReaderPercent(percent)', percent))
            self.assertNotEqual(page.evaluate(position), [0, 4])
            page.evaluate(restore)
            self.assertEqual(page.evaluate(position), [0, 4])

    def test_skipped_spine_entry_preserves_href_and_cfi_navigation(self):
        page = self.open_spine_fixture()
        first_cfi = page.evaluate('reader.view.lastLocation.cfi')
        content_cfi = page.evaluate("""() => {
            const { doc } = reader.view.renderer.getContents()[0]
            const range = doc.createRange()
            range.selectNodeContents(doc.body.querySelector('p') || doc.body)
            range.collapse(true)
            return reader.view.getCFI(0, range)
        }""")
        self.assertEqual(page.evaluate('reader.view.book.sections.map(section => section.id)'),
                         ['OPS/one.xhtml', 'OPS/two.xhtml'])
        self.assertEqual(page.evaluate('reader.view.book.sections.map(section => reader.view.book.resources.cfis.indexOf(section.cfi))'),
                         [1, 2])
        self.assertEqual(page.evaluate('reader.view.book.sections.map(section => reader.view.resolveCFI(section.cfi).index)'),
                         [0, 1])
        self.assertEqual(page.evaluate('reader.view.resolveNavigation("OPS/two.xhtml").index'), 1)
        page.evaluate('reader.goToHref("OPS/two.xhtml", "goToHref")')
        wait_for_reader(page, 'reader.view.renderer.displayedIndex === 1')
        page.evaluate('(cfi) => reader.view.goTo(cfi)', first_cfi)
        wait_for_reader(page, 'reader.view.renderer.displayedIndex === 0')
        page.evaluate('reader.goToHref("OPS/two.xhtml", "goToHref")')
        wait_for_reader(page, 'reader.view.renderer.displayedIndex === 1')
        page.evaluate('(cfi) => reader.view.goTo(cfi)', content_cfi)
        wait_for_reader(page, 'reader.view.renderer.displayedIndex === 0')

    def test_schema14_preserves_visible_scope_text_from_sidecar(self):
        page = self.browser.new_page(viewport={'width':390, 'height':844})
        self.addCleanup(page.close)
        page.add_init_script(BRIDGE)
        page.goto(f'http://127.0.0.1:{self.server.server_port}/load/viewer-assets/foliate-js/ebook-viewer.html')
        wait_for_reader(page, 'typeof window.loadEBook === "function"')
        page.evaluate('loadEBook({url:location.origin+"/fixture.epub",layoutMode:"paginated"})')
        wait_for_reader(page, 'reader?.initialDisplaySettled === true')
        actual = page.evaluate("""() => {
            const doc = reader.view.renderer.getContents()[0].doc;
            const result = reader.visiblePageSegmentResult(doc, null, 'schema14-scope-test', {
                postLookupTargets: false, hydrateStatuses: false
            });
            const metadata = result.visibleSegments[0]?.segmentMetadata;
            return { text: metadata?.x, scope: metadata?.scopeText,
                paragraph: metadata?.paragraphScopeText };
        }""")
        expected = '昨日の午後、図書館で本を読みました。猫がいます。 one'
        self.assertEqual(actual, {'text': expected, 'scope': expected, 'paragraph': expected})

    def open_toc_fixture(self, *, long_chapters=False, rtl=False, layout='paginated'):
        if long_chapters:
            # Give each chapter multiple locations so the confirmed percent changes.
            paragraphs = '<p>読みます。</p>' * 125
            chapter = paragraphs + '<p id="middle">中間です。</p>' + paragraphs
            self.server.epub_fixtures = {'/fixture.epub': make_epub(
                lambda name: prepared_chapter(name).replace('</body>', chapter + '</body>'), rtl=rtl)}
            self.addCleanup(self.server.epub_fixtures.pop, '/fixture.epub')
        page = self.browser.new_page(viewport={'width': 390, 'height': 844})
        self.addCleanup(page.close)
        page.add_init_script(BRIDGE)
        page.goto(f'http://127.0.0.1:{self.server.server_port}/load/viewer-assets/foliate-js/ebook-viewer.html')
        wait_for_reader(page, 'typeof window.loadEBook === "function"')
        page.evaluate('layoutMode => loadEBook({url:location.origin+"/fixture.epub",layoutMode})', layout)
        wait_for_reader(page, 'reader?.initialDisplaySettled && document.querySelector("#toc-view [role=treeitem]")')
        page.evaluate('reader.openSideBar()')
        return page

    def test_sidebar_chapter_navigation_records_the_original_text_page(self):
        page = self.open_toc_fixture(long_chapters=True)
        self.assertTrue(page.evaluate('reader.view.goToFraction(0.15)'))
        wait_for_reader(page, 'reader.navHUD.currentLocationDescriptor?.localSectionIndex > 0')
        origin = page.evaluate('reader.navHUD.rendererTextPage')
        page.evaluate('document.querySelector(\'#toc-view [data-toc-href="OPS/two.xhtml"]\').click()')
        wait_for_reader(page, 'reader.navHUD.currentLocationDescriptor?.sectionIndex === 1')
        self.assertEqual(page.evaluate('reader.navHUD.relocateStacks.back.map(d => d.sectionIndex)'), [0])
        self.assertTrue(page.evaluate('manabiTriggerReaderRelocateJump("back")'))
        wait_for_reader(page, '!reader.navHUD.pendingRelocateJump')
        self.assertEqual(page.evaluate('reader.navHUD.rendererTextPage'), origin)
        self.assertEqual(page.evaluate('reader.navHUD.relocateStacks.forward.map(d => d.sectionIndex)'), [1])

    def test_an_internal_link_can_be_cancelled_then_retraced_once(self):
        def chapter(name):
            return prepared_chapter(name).replace('</body>', '<a id="next" href="two.xhtml">Next</a></body>')
        page = self.open_spine_fixture(chapter_factory=chapter)
        page.evaluate('''async () => {
            const view = reader.view;
            const link = view.renderer.getContents()[0].doc.getElementById('next');
            view.addEventListener('link', e => e.preventDefault(), {once:true});
            link.click();
            await Promise.resolve();
        }''')
        self.assertEqual(page.evaluate('reader.view.renderer.displayedIndex'), 0)
        self.assertEqual(page.evaluate('reader.navHUD.relocateStacks.back'), [])
        page.evaluate('reader.view.renderer.getContents()[0].doc.getElementById("next").click()')
        wait_for_reader(page, 'reader.navHUD.currentLocationDescriptor?.sectionIndex === 1')
        self.assertEqual(page.evaluate('reader.navHUD.relocateStacks.back.map(d => d.sectionIndex)'), [0])
        self.assertTrue(page.evaluate('manabiTriggerReaderRelocateJump("back")'))
        wait_for_reader(page, '!reader.navHUD.pendingRelocateJump')
        self.assertEqual(page.evaluate('reader.view.renderer.displayedIndex'), 0)
        self.assertEqual(page.evaluate('reader.navHUD.relocateStacks.forward.map(d => d.sectionIndex)'), [1])

    def test_relocation_publishes_the_measured_page_before_another_layout(self):
        page = self.open_toc_fixture(long_chapters=True, rtl=True)
        page.evaluate('reader.closeSideBar()')
        result = page.evaluate('''async () => {
            const {view, navHUD} = reader
            let atReceipt
            view.addEventListener('relocate', ({detail}) => {
                atReceipt = {
                    page: navHUD.rendererTextPage,
                    total: navHUD.sectionPageCounts.get(detail.sectionIndex),
                    position: navHUD.currentLocationDescriptor?.localSectionIndex,
                    receipt: navHUD.lastRelocateDetail === detail,
                }
            }, {once: true})
            await reader.goToPercent(25)
            const {page, pages} = await view.renderer.pageMetrics()
            return {atReceipt, page, pages}
        }''')
        self.assertGreater(result['page'], 1)
        self.assertEqual(result['atReceipt'], {
            'page': result['page'], 'total': result['pages'] - 2,
            'position': result['page'] - 1, 'receipt': True,
        })

    def test_chapter_only_restore_returns_to_the_start_of_the_open_chapter(self):
        page = self.open_toc_fixture(long_chapters=True)
        page.evaluate('reader.closeSideBar()')
        self.assertTrue(page.evaluate('manabiGoToReaderPercent(30)'))
        wait_for_reader(page, 'reader.navHUD.currentLocationDescriptor?.localSectionIndex > 0')
        page.evaluate('loadLastPosition({cfi:"epubcfi(/6/2)", stateSettleTimeoutMs:1500})')
        self.assertEqual(page.evaluate('window.__manabiInitialRestoreResult.terminalState'), 'satisfied')
        self.assertEqual(page.evaluate('reader.view.lastLocation.fractionInSection'), 0)

    def test_scrolled_restore_accepts_the_last_reachable_viewport(self):
        page = self.open_toc_fixture(long_chapters=True, layout='scrolled')
        page.evaluate('reader.closeSideBar()')
        page.evaluate('loadLastPosition({fractionalCompletion:1, stateSettleTimeoutMs:500})')
        self.assertTrue(page.evaluate('reader.hasLoadedLastPosition'))
        self.assertEqual(page.evaluate('reader.view.lastLocation.sectionIndex'), 1)
        metrics = page.evaluate('reader.view.renderer.pageMetrics()')
        self.assertGreater(metrics['start'], 0)
        self.assertAlmostEqual(metrics['start'] + metrics['size'], metrics['viewSize'], delta=1)

    def test_fraction_restore_checks_the_page_within_the_target_chapter(self):
        page = self.open_toc_fixture(long_chapters=True, rtl=True)
        page.evaluate('reader.closeSideBar()')
        result = page.evaluate('''async () => {
            const view = reader.view
            const navigate = view.goToFraction.bind(view)
            let attempts = 0
            view.goToFraction = async (fraction, options) => {
                // Simulate a first landing at 25% of chapter one instead of 25% of the book.
                if (++attempts === 1) return view.renderer.goTo({ index: 0, anchor: 0.25 }, options)
                return navigate(fraction, options)
            }
            await loadLastPosition({cfi:'epubcfi(/6/2)', fractionalCompletion:0.25, stateSettleTimeoutMs:500})
            return [window.__manabiInitialRestoreResult.terminalState, attempts]
        }''')
        self.assertEqual(result, ['satisfied', 2])

    def test_saved_rtl_page_turn_reopens_on_the_page_that_was_read(self):
        page = self.open_toc_fixture(long_chapters=True, rtl=True)
        page.evaluate('reader.closeSideBar()')
        page.evaluate('loadLastPosition({cfi:"",fractionalCompletion:0,stateSettleTimeoutMs:1500})')
        page.keyboard.press('ArrowLeft')
        wait_for_reader(page, '''nativeMessages.some(({name, payload}) =>
            name === "updateReadingProgress" && !payload.ebookLocationObservationOnly
            && payload.reason === "page")''')
        saved = page.evaluate('''() => {
            const {cfi, fractionalCompletion} = nativeMessages.filter(({name, payload}) =>
                name === 'updateReadingProgress' && !payload.ebookLocationObservationOnly).at(-1).payload
            return {cfi, fractionalCompletion, requestID: 'reopen-rtl'}
        }''')
        def position():
            return page.evaluate('''async () => {
                const {index, page, pages} = await reader.view.renderer.pageMetrics()
                return [index, page, pages]
            }''')
        original = position()
        self.assertEqual(original[:2], [0, 2])
        page.reload()
        wait_for_reader(page, 'typeof window.loadEBook === "function"')
        page.evaluate('''initialRestore => loadEBook({
            url:location.origin+"/fixture.epub", layoutMode:"paginated", initialRestore
        })''', saved)
        wait_for_reader(page, 'reader?.initialDisplaySettled && reader.hasLoadedLastPosition')
        self.assertEqual(position(), original)

    def test_rtl_percentage_jump_can_reach_the_opposite_page_in_the_same_chapter(self):
        page = self.open_toc_fixture(long_chapters=True, rtl=True)
        page.evaluate('reader.closeSideBar()')
        wait_for_reader(page, 'reader.navHUD.rendererPageSnapshot?.total > 6')
        self.assertTrue(page.evaluate('manabiGoToReaderPercent(49)'))
        self.assertTrue(page.evaluate('''async () => {
            const {index, page, pages} = await reader.view.renderer.pageMetrics()
            return index === 0 && page === pages - 2
        }'''))

    def test_failed_chapter_jump_restores_both_text_directions(self):
        self.check_failed_direction_change('direction: rtl')

    def test_failed_chapter_jump_restores_vertical_pagination(self):
        self.check_failed_direction_change('writing-mode: vertical-rl')

    def check_failed_direction_change(self, second_style):
        def chapter(name):
            paragraphs = '<p>読みます。</p>' * 120
            content = paragraphs + '<p id="middle">中間です。</p>' + paragraphs
            src = prepared_chapter(name).replace('</body>', content + '</body>')
            if name == 'two' and second_style == 'direction: rtl':
                return src.replace('<html ', '<html dir="rtl" ')
            style = second_style if name == 'two' else 'writing-mode: horizontal-tb'
            return src.replace('</style>', f'html,body {{ {style} !important }}</style>')

        page = self.open_spine_fixture(chapter_factory=chapter)
        page.evaluate('reader.closeSideBar()')
        for index, (source, target) in enumerate([('one', 'two'), ('two', 'one')]):
            self.assertTrue(page.evaluate('href => manabiGoToReaderHref(href)', f'OPS/{source}.xhtml#middle'))
            wait_for_reader(page, f'reader.navHUD.currentLocationDescriptor?.sectionIndex === {index} && reader.navHUD.rendererTextPage > 1')
            result = page.evaluate('''async href => {
                const renderer = reader.view.renderer
                const root = renderer.getContents()[0].doc.defaultView.frameElement.getRootNode()
                const container = root.getElementById('container')
                const snapshot = async () => {
                    const metrics = await renderer.pageMetrics()
                    return {
                        dir: renderer.dir, vertical: metrics.vertical,
                        verticalGrid: root.getElementById('top').classList.contains('mnb-vertical-paginated'),
                        left: container.scrollLeft, top: container.scrollTop,
                        index: metrics.index, page: metrics.page, label: reader.navHUD.rendererTextPage,
                    }
                }
                const before = await snapshot()
                const accepted = await manabiGoToReaderHref(href)
                return { before, accepted, after: await snapshot() }
            }''', f'OPS/{target}.xhtml#mnb-segment-metadata')
            self.assertFalse(result['accepted'])
            before = result['before']
            self.assertEqual(before['dir'], 'rtl' if index and second_style == 'direction: rtl' else 'ltr')
            self.assertEqual(before['vertical'], bool(index and second_style == 'writing-mode: vertical-rl'))
            self.assertEqual(result['after'], before)
            self.assertTrue(page.evaluate('reader.view.next()'))
            self.assertEqual(page.evaluate('async () => (await reader.view.renderer.pageMetrics()).page'), before['page'] + 1)
            self.assertTrue(page.evaluate('reader.view.prev()'))
            self.assertEqual(page.evaluate('async () => (await reader.view.renderer.pageMetrics()).page'), before['page'])

    def open_middle_for_rotation(self):
        page = self.open_toc_fixture(long_chapters=True)
        page.evaluate('reader.closeSideBar()')
        self.assertTrue(page.evaluate('manabiGoToReaderHref("OPS/one.xhtml#middle")'))
        wait_for_reader(page, 'reader.navHUD.rendererTextPage > 1')
        return page

    def test_superseded_chapter_start_does_not_replace_the_reflow_anchor(self):
        page = self.open_middle_for_rotation()
        original = page.evaluate('reader.navHUD.rendererTextPage')
        page.evaluate('''() => {
            const renderer = reader.view.renderer
            const {scrollToAnchor, pageMetrics} = renderer
            // Pause after choosing chapter two's start, before scrolling there.
            renderer.scrollToAnchor = function (...args) {
                this.scrollToAnchor = scrollToAnchor
                this.pageMetrics = async function (...metricsArgs) {
                    this.pageMetrics = pageMetrics
                    await new Promise(resolve => { window.resumeMetrics = resolve })
                    return pageMetrics.apply(this, metricsArgs)
                }
                return scrollToAnchor.apply(this, args)
            }
            window.jump = manabiGoToReaderHref('OPS/two.xhtml')
        }''')
        wait_for_reader(page, '!!window.resumeMetrics')
        self.assertFalse(page.evaluate('manabiGoToReaderHref("OPS/one.xhtml#mnb-segment-metadata")'))
        self.assertFalse(page.evaluate('() => { resumeMetrics(); return jump }'))
        self.assertEqual(page.evaluate('reader.navHUD.rendererTextPage'), original)
        page.set_viewport_size({'width': 844, 'height': 390})
        wait_for_reader(page, f'reader.navHUD.rendererTextPage !== {original}')
        after = self.rotation_position(page)
        self.assertEqual(after['index'], 0)
        self.assertTrue(after['visible'])

    def rotation_position(self, page):
        return page.evaluate('''async () => {
            const {view, navHUD} = reader
            const {page, size, start, index} = await view.renderer.pageMetrics()
            const doc = view.renderer.getContents()[0].doc
            const frame = doc.defaultView.frameElement
            const container = frame.getRootNode().getElementById('container')
            const offset = frame.getBoundingClientRect().left - container.getBoundingClientRect().left
            const marker = doc.getElementById('middle').getBoundingClientRect()
            return {
                index, page, size, start, width: container.clientWidth,
                visible: marker.width > 0 && marker.left + offset >= 0 && marker.right + offset <= container.clientWidth,
                label: navHUD.rendererTextPage, history: navHUD.relocateStacks.back.length,
            }
        }''')

    def test_rejected_chapter_jump_reflows_the_original_page_after_rotation(self):
        page = self.open_middle_for_rotation()
        for width, height in [(844, 390), (390, 844)]:
            before = self.rotation_position(page)
            self.assertTrue(before['visible'])
            # Keep both iframes mounted while the resize observer fires.
            page.evaluate('''() => {
                const renderer = reader.view.renderer
                const doc = renderer.getContents()[0].doc
                window.readerRoot = doc.defaultView.frameElement.getRootNode()
                const css = doc.getElementById('foliate-book-content-style')?.textContent ?? ''
                renderer.setBookContentStyles(new Promise(resolve => {
                    window.finishStyles = () => resolve(css)
                }))
                window.jump = manabiGoToReaderHref('OPS/two.xhtml#mnb-segment-metadata')
            }''')
            wait_for_reader(page, 'readerRoot.querySelectorAll("iframe").length > 1')
            page.set_viewport_size({'width': width, 'height': height})
            wait_for_reader(page, f'readerRoot.getElementById("container").clientWidth !== {before["width"]}')
            page.evaluate('new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(resolve)))')
            self.assertTrue(page.evaluate('reader.view.renderer.navigationInFlight'))
            self.assertFalse(page.evaluate('() => { finishStyles(); return jump }'))
            after = self.rotation_position(page)
            self.assertEqual(after['index'], 0)
            self.assertEqual(after['size'], after['width'])
            self.assertTrue(after['visible'])
            self.assertEqual(after['label'], after['page'])
            self.assertEqual(after['history'], before['history'])
        self.assertTrue(page.evaluate('reader.view.next()'))
        self.assertEqual(self.rotation_position(page)['start'], after['start'] + after['width'])
        self.assertTrue(page.evaluate('reader.view.prev()'))
        self.assertEqual(self.rotation_position(page), after)

    def test_hidden_fragment_preserves_current_chapter_and_history(self):
        page = self.open_toc_fixture(long_chapters=True)
        page.evaluate('reader.closeSideBar()')
        self.assertTrue(page.evaluate('manabiGoToReaderHref("OPS/one.xhtml#middle")'))
        wait_for_reader(page, 'reader.navHUD.currentLocationDescriptor?.localSectionIndex > 0')

        def position():
            return page.evaluate('''async () => {
                const {view, navHUD} = reader
                const metrics = await view.renderer.pageMetrics()
                return {
                    displayed: view.renderer.displayedIndex, section: metrics.index, page: metrics.page,
                    location: view.lastLocation.index, hudSection: navHUD.currentLocationDescriptor.sectionIndex,
                    hudPage: navHUD.rendererTextPage, back: navHUD.relocateStacks.back.length,
                    forward: navHUD.relocateStacks.forward.length,
                }
            }''')

        origin = position()
        for chapter in ['one', 'two']:
            with self.subTest(chapter=chapter):
                href = f'OPS/{chapter}.xhtml#mnb-segment-metadata'
                self.assertFalse(page.evaluate('href => manabiGoToReaderHref(href)', href))
                self.assertEqual(position(), origin)
        self.assertTrue(page.evaluate('reader.view.next()'))
        self.assertEqual(position()['page'], origin['page'] + 1)
        self.assertTrue(page.evaluate('reader.view.prev()'))
        self.assertEqual(position(), origin)
        self.assertTrue(page.evaluate('manabiGoToReaderHref("OPS/two.xhtml#middle")'))
        wait_for_reader(page, 'reader.navHUD.currentLocationDescriptor?.sectionIndex === 1')
        self.assertTrue(page.evaluate('manabiTriggerReaderRelocateJump("back")'))
        wait_for_reader(page, '!reader.navHUD.pendingRelocateJump')
        self.assertEqual(position(), {**origin, 'forward': 1})

    def test_fragment_on_boxless_wrapper_uses_visible_text(self):
        page = self.open_toc_fixture(long_chapters=True)
        page.evaluate('reader.closeSideBar()')
        wait_for_reader(page, 'reader.navHUD.rendererPageSnapshot?.total > 6')
        boxes = page.evaluate('''() => {
            const doc = reader.view.renderer.getContents()[0].doc
            const target = doc.getElementById('middle')
            target.style.setProperty('display', 'contents', 'important')
            return target.getClientRects().length
        }''')
        self.assertEqual(boxes, 0)
        self.assertTrue(page.evaluate('manabiGoToReaderHref("OPS/one.xhtml#middle")'))
        wait_for_reader(page, 'reader.navHUD.currentLocationDescriptor?.localSectionIndex > 0')
        self.assertTrue(page.evaluate('manabiTriggerReaderRelocateJump("back")'))
        wait_for_reader(page, '!reader.navHUD.pendingRelocateJump')
        self.assertEqual(page.evaluate('reader.navHUD.rendererTextPage'), 1)

    def test_same_chapter_navigation_resolves_fragments_and_chapter_start(self):
        page = self.open_toc_fixture(long_chapters=True)
        page.evaluate('reader.closeSideBar()')
        wait_for_reader(page, 'reader.navHUD.rendererPageSnapshot?.total > 6')
        self.assertTrue(page.evaluate('manabiGoToReaderHref("OPS/one.xhtml#middle")'))
        wait_for_reader(page, 'reader.navHUD.currentLocationDescriptor?.localSectionIndex > 0')
        self.assertTrue(page.evaluate('manabiGoToReaderHref("OPS/one.xhtml")'))
        wait_for_reader(page, 'reader.navHUD.currentLocationDescriptor?.localSectionIndex === 0')
        self.assertEqual(page.evaluate('reader.view.renderer.displayedIndex'), 0)

    def assert_fixed_layout_history(self, page):
        wait_for_reader(page, 'reader.navHUD.currentLocationDescriptor?.sectionIndex === 1')
        for direction, index in [('back', 0), ('forward', 1)] * 2:
            self.assertTrue(page.evaluate('direction => manabiTriggerReaderRelocateJump(direction)', direction), direction)
            wait_for_reader(page, '!reader.navHUD.pendingRelocateJump')
            self.assertEqual(page.evaluate('reader.view.renderer.currentIndex'), index, direction)
            self.assertEqual(page.evaluate('reader.view.lastLocation.cfi'), f'epubcfi(/6/{4 + 2 * index})')

    def test_fixed_layout_spread_progress_tracks_visible_end_without_moving_bookmark(self):
        def chapter(name):
            # Ensure the book spans multiple estimated text locations.
            return prepared_chapter(name).replace('</body>', '<!--' + 'x' * 4500 + '--></body>')

        page = self.open_spine_fixture(fixed_layout=True, rtl=True, spread='landscape',
                                       chapter_factory=chapter, repeat_items=('one', 'two'))
        page.evaluate('reader.closeSideBar()')

        def assert_progress(index, fraction):
            state = page.evaluate('''() => {
                const {lastLocation, renderer} = reader.view
                const hud = reader.navHUD
                return [renderer.currentIndex, lastLocation.cfi, lastLocation.fraction,
                    hud.currentLocationDescriptor.fraction, hud.getScrubberFraction(lastLocation),
                    hud.getScrubberFraction(), hud.lastPrimaryLabelDiagnostics.currentPercent]
            }''')
            self.assertEqual(state, [index, f'epubcfi(/6/{4 + 2 * index})',
                                     fraction, fraction, fraction, fraction, fraction * 100])

        def rotate(width, height, pages):
            page.set_viewport_size({'width': width, 'height': height})
            wait_for_reader(page, f'reader.view.renderer.getContents().filter(p => p.element.style.display === "block").length === {pages}')

        assert_progress(0, 0.25)
        rotate(844, 390, 2)
        assert_progress(0, 0.5)
        page.keyboard.press('ArrowLeft')
        saved = page.wait_for_function('''() => {
            const message = nativeMessages.find(({name, payload}) =>
                name === 'updateReadingProgress' && !payload.ebookLocationObservationOnly
                && payload.reason === 'page' && payload.sectionIndex === 2)
            if (!message) return false
            const {cfi, fractionalCompletion} = message.payload
            return {cfi, fractionalCompletion, requestID: 'reopen-spread'}
        }''').json_value()
        assert_progress(2, 1)
        self.assertEqual(saved['fractionalCompletion'], 1)
        self.assertEqual(saved['cfi'], 'epubcfi(/6/8)')
        page.evaluate('''() => {
            window.resizeRelocations = 0
            reader.view.addEventListener('relocate', () => resizeRelocations++)
        }''')
        rotate(390, 844, 1)
        assert_progress(2, 0.75)
        self.assertEqual(page.evaluate('resizeRelocations'), 0)
        page.reload()
        wait_for_reader(page, 'typeof window.loadEBook === "function"')
        page.evaluate('''initialRestore => loadEBook({
            url:location.origin+"/missing-spine-entry.epub", layoutMode:"paginated", initialRestore
        })''', saved)
        wait_for_reader(page, 'reader?.initialDisplaySettled && reader.hasLoadedLastPosition')
        assert_progress(2, 0.75)
        rotate(844, 390, 2)
        assert_progress(2, 1)

    def test_fixed_layout_navigation_before_resize_observer_uses_new_spread(self):
        page = self.open_spine_fixture(fixed_layout=True, spread='landscape', repeat_items=('one', 'two'))
        page.evaluate('reader.closeSideBar()')
        result = page.evaluate('''async () => {
            const view = reader.view
            const renderer = view.renderer
            const resize = (width, height) => {
                Object.assign(renderer.style, {width, height, flex: 'none'})
            }
            const turns = []
            view.addEventListener('relocate', e => turns.push(e.detail.sectionIndex))
            // Force layout and navigate in the same task, before ResizeObserver runs.
            resize('750px', '300px')
            await view.goTo(view.lastLocation.cfi)
            const paired = [view.lastLocation.fraction, reader.navHUD.getScrubberFraction()]
            resize('300px', '600px')
            await view.next()
            resize('750px', '300px')
            await view.prev()
            return {paired, turns, index: renderer.currentIndex}
        }''')
        self.assertEqual(result, {'paired': [0.5, 0.5], 'turns': [1], 'index': 1})

    def test_fixed_layout_rtl_spreads_keep_physical_page_order_on_turns(self):
        page = self.open_spine_fixture(fixed_layout=True, spread='both', rtl=True, repeat_items=('one',))
        page.evaluate('reader.closeSideBar()')

        def assert_paired_pages():
            pages = page.evaluate('''() => reader.view.renderer.getContents().map(({ index, iframe }) => {
                const { left, right, width, height } = iframe.getBoundingClientRect()
                return { index, left, right, width, height }
            }).sort((a, b) => a.index - b.index)''')
            self.assertEqual([p['index'] for p in pages], [0, 1])
            self.assertTrue(all(p['width'] > 0 and p['height'] > 0 for p in pages))
            self.assertLessEqual(pages[1]['right'], pages[0]['left'] + 0.5)

        self.assertEqual(page.evaluate('reader.view.book.dir'), 'rtl')
        self.assertEqual(page.evaluate('reader.view.lastLocation.cfi'), 'epubcfi(/6/4)')
        assert_paired_pages()
        page.keyboard.press('ArrowLeft')
        wait_for_reader(page, 'reader.view.renderer.currentIndex === 2')
        self.assertEqual(page.evaluate('reader.view.renderer.getContents().map(page => page.index)'), [2])
        self.assertEqual(page.evaluate('reader.view.lastLocation.cfi'), 'epubcfi(/6/8)')
        # The unpaired final page still occupies the right side of the spread.
        self.assertTrue(page.evaluate('''() => {
            const renderer = reader.view.renderer
            const bounds = renderer.getBoundingClientRect()
            const [page] = renderer.getContents()
            return page.iframe.getBoundingClientRect().left >= bounds.left + bounds.width / 2 - 1
                && page.element.parentElement.querySelectorAll('iframe').length === 1
        }'''))
        page.keyboard.press('ArrowRight')
        wait_for_reader(page, 'reader.view.renderer.currentIndex === 1')
        assert_paired_pages()

    def test_fixed_layout_history_repeats_between_sides_of_a_spread(self):
        page = self.open_spine_fixture(fixed_layout=True, spread='both')
        page.evaluate('reader.closeSideBar()')
        self.assertEqual(page.evaluate('reader.view.renderer.getContents().map(page => page.index)'), [0, 1])
        self.assertEqual(page.evaluate('reader.view.lastLocation.fraction'), 1)
        self.assertTrue(page.evaluate('manabiGoToReaderHref("OPS/two.xhtml")'))
        self.assert_fixed_layout_history(page)

    def test_fixed_layout_history_returns_to_the_page_before_scrubbing(self):
        page = self.open_spine_fixture(fixed_layout=True)
        page.evaluate('reader.closeSideBar()')
        self.assertTrue(page.evaluate('manabiBeginReaderProgressScrub("owner")'))
        self.assertTrue(page.evaluate('manabiEndReaderProgressScrub(0.8, false, "owner")'))
        self.assert_fixed_layout_history(page)

    def test_fixed_layout_scrub_release_confirms_the_previewed_page(self):
        page = self.open_spine_fixture(fixed_layout=True)
        page.evaluate('reader.closeSideBar()')
        self.assertTrue(page.evaluate('manabiBeginReaderProgressScrub("owner")'))
        self.assertTrue(page.evaluate('manabiScheduleReaderFractionGoTo(0.8, "owner")'))
        wait_for_reader(page, 'reader.navHUD.currentLocationDescriptor?.sectionIndex === 1')
        self.assertTrue(page.evaluate('manabiEndReaderProgressScrub(0.81, false, "owner")'))
        self.assertEqual(page.evaluate('reader.navHUD.relocateStacks.back.map(d => d.sectionIndex)'), [0])
        self.assert_fixed_layout_history(page)

    def test_fixed_layout_preview_at_exact_page_end_matches_release(self):
        page = self.open_spine_fixture(fixed_layout=True, rtl=True)
        page.evaluate('reader.closeSideBar()')
        boundary = page.evaluate('reader.navHUD.currentLocationDescriptor.fraction')
        self.assertTrue(page.evaluate('manabiBeginReaderProgressScrub("owner")'))
        self.assertTrue(page.evaluate('f => manabiScheduleReaderFractionGoTo(f, "owner")', boundary))
        wait_for_reader(page, 'reader.navHUD.currentLocationDescriptor?.sectionIndex === 1')
        self.assertTrue(page.evaluate('f => manabiEndReaderProgressScrub(f, false, "owner")', boundary))
        self.assert_fixed_layout_history(page)

    def test_paginated_scrub_release_confirms_the_previewed_page(self):
        page = self.open_toc_fixture(long_chapters=True)
        page.evaluate('reader.closeSideBar()')
        wait_for_reader(page, 'reader.lastPercentValue === 0')
        self.assertTrue(page.evaluate('manabiBeginReaderProgressScrub("owner")'))
        self.assertTrue(page.evaluate('manabiScheduleReaderFractionGoTo(0.8, "owner")'))
        wait_for_reader(page, 'reader.navHUD.currentLocationDescriptor?.sectionIndex === 1')
        destination = page.evaluate('reader.navHUD.rendererTextPage')
        self.assertTrue(page.evaluate('manabiEndReaderProgressScrub(0.8, false, "owner")'))
        self.assertFalse(page.evaluate('!!reader.navHUD.scrubSession'))
        self.assertEqual(page.evaluate('reader.navHUD.relocateStacks.back.map(d => d.sectionIndex)'), [0])
        for direction, index, number in [('back', 0, 1), ('forward', 1, destination)]:
            self.assertTrue(page.evaluate('direction => manabiTriggerReaderRelocateJump(direction)', direction))
            wait_for_reader(page, '!reader.navHUD.pendingRelocateJump')
            self.assertEqual(page.evaluate('reader.view.renderer.displayedIndex'), index)
            self.assertEqual(page.evaluate('reader.navHUD.rendererTextPage'), number)

    def test_paginated_scrub_release_on_original_page_preserves_history(self):
        page = self.open_toc_fixture(long_chapters=True)
        page.evaluate('reader.closeSideBar()')
        wait_for_reader(page, 'reader.lastPercentValue === 0')
        page.evaluate('reader.navHUD.relocateStacks.forward.push({ fraction: 0.6 })')
        self.assertTrue(page.evaluate('manabiBeginReaderProgressScrub("owner")'))
        self.assertTrue(page.evaluate('manabiScheduleReaderFractionGoTo(0.8, "owner")'))
        wait_for_reader(page, 'reader.navHUD.currentLocationDescriptor?.sectionIndex === 1')
        self.assertTrue(page.evaluate('manabiEndReaderProgressScrub(0.005, false, "owner")'))
        wait_for_reader(page, 'reader.navHUD.currentLocationDescriptor?.sectionIndex === 0')
        self.assertEqual(page.evaluate('reader.navHUD.rendererTextPage'), 1)
        self.assertEqual(page.evaluate('reader.navHUD.relocateStacks.back'), [])
        self.assertEqual(page.evaluate('reader.navHUD.relocateStacks.forward.map(d => d.fraction)'), [0.6])

    def test_fixed_layout_drag_back_supersedes_a_loading_preview(self):
        page = self.open_spine_fixture(fixed_layout=True)
        page.evaluate('reader.closeSideBar()')
        page.evaluate('''() => {
            const section = reader.view.book.sections[1]
            const load = section.load.bind(section)
            section.load = async () => {
                await new Promise(resolve => { window.resumePreview = resolve })
                return load()
            }
        }''')
        self.assertTrue(page.evaluate('manabiBeginReaderProgressScrub("owner")'))
        self.assertTrue(page.evaluate('manabiScheduleReaderFractionGoTo(0.8, "owner")'))
        wait_for_reader(page, 'typeof window.resumePreview === "function"')
        self.assertTrue(page.evaluate('manabiScheduleReaderFractionGoTo(0.1, "owner")'))
        # The return preview must supersede the slow load before release.
        page.wait_for_function('() => !reader.view.renderer.navigationInFlight', timeout=3000)
        page.evaluate('resumePreview()')
        self.assertEqual(page.evaluate('reader.view.renderer.currentIndex'), 0)
        self.assertTrue(page.evaluate('manabiEndReaderProgressScrub(0.1, false, "owner")'))
        self.assertEqual(page.evaluate('reader.navHUD.relocateStacks.back'), [])

    def test_fixed_layout_scrub_at_exact_page_end_records_a_back_jump(self):
        page = self.open_spine_fixture(fixed_layout=True)
        page.evaluate('reader.closeSideBar()')
        boundary = page.evaluate('reader.navHUD.currentLocationDescriptor.fraction')
        self.assertTrue(page.evaluate('manabiBeginReaderProgressScrub("owner")'))
        self.assertTrue(page.evaluate('f => manabiEndReaderProgressScrub(f, false, "owner")', boundary))
        self.assert_fixed_layout_history(page)

    def test_history_round_trip_between_single_page_chapters(self):
        page = self.open_toc_fixture()
        page.evaluate('reader.closeSideBar()')
        wait_for_reader(page, 'reader.navHUD.currentLocationDescriptor?.rendererTotal === 1')
        self.assertTrue(page.evaluate('manabiBeginReaderProgressScrub("owner")'))
        self.assertTrue(page.evaluate('manabiEndReaderProgressScrub(0.8, false, "owner")'))
        wait_for_reader(page, 'reader.navHUD.currentLocationDescriptor?.sectionIndex === 1')
        for direction, index in [('back', 0), ('forward', 1), ('back', 0)]:
            self.assertTrue(page.evaluate('direction => manabiTriggerReaderRelocateJump(direction)', direction))
            wait_for_reader(page, '!reader.navHUD.pendingRelocateJump')
            self.assertEqual(page.evaluate('reader.view.renderer.displayedIndex'), index, direction)

    def test_history_restores_the_same_page_in_a_right_to_left_book(self):
        page = self.open_toc_fixture(long_chapters=True, rtl=True)
        page.evaluate('reader.closeSideBar()')
        self.assertEqual(page.evaluate('reader.view.renderer.bookDir'), 'rtl')
        def position():
            return page.evaluate('''async () => {
                const metrics = await reader.view.renderer.pageMetrics()
                return [metrics.index, metrics.page, metrics.pages]
            }''')
        self.assertTrue(page.evaluate('reader.view.goToFraction(0.12)'))
        wait_for_reader(page, 'reader.navHUD.currentLocationDescriptor?.fraction > 0.1')
        origin = position()
        self.assertGreater(origin[2], 6)
        self.assertTrue(page.evaluate('manabiGoToReaderPercent(79)'))
        wait_for_reader(page, 'reader.navHUD.currentLocationDescriptor?.sectionIndex === 1')
        destination = position()
        for direction, expected in [('back', origin), ('forward', destination)]:
            self.assertTrue(page.evaluate('direction => manabiTriggerReaderRelocateJump(direction)', direction))
            wait_for_reader(page, '!reader.navHUD.pendingRelocateJump')
            self.assertEqual(position(), expected, direction)

    def open_repaginated_history_fixture(self, *, forward):
        page = self.open_toc_fixture(long_chapters=True)
        page.evaluate('reader.closeSideBar()')
        wait_for_reader(page, 'reader.navHUD.currentLocationDescriptor?.rendererTotal > 5')
        self.assertTrue(page.evaluate('manabiGoToReaderPercent(25)'))
        wait_for_reader(page, 'reader.navHUD.currentLocationDescriptor?.localSectionIndex > 0')
        saved = page.evaluate('reader.navHUD.currentLocationDescriptor')
        self.assertTrue(page.evaluate('manabiGoToReaderPercent(75)'))
        wait_for_reader(page, 'reader.navHUD.currentLocationDescriptor?.sectionIndex === 1')
        if forward:
            for _ in range(2):
                self.assertTrue(page.evaluate('manabiTriggerReaderRelocateJump("back")'))
                wait_for_reader(page, '!reader.navHUD.pendingRelocateJump')
        page.set_viewport_size({'width': 844, 'height': 390})
        wait_for_reader(page, f'reader.navHUD.currentLocationDescriptor?.rendererTotal > {saved["rendererTotal"]}')
        return page, saved

    def test_forward_skips_current_destination_after_repagination(self):
        page, saved = self.open_repaginated_history_fixture(forward=True)
        # Return to the saved position through a preview, preserving Forward.
        self.assertTrue(page.evaluate('manabiBeginReaderProgressScrub("owner")'))
        fraction = 0.5 * saved['localSectionIndex'] / (saved['rendererTotal'] - 1)
        self.assertTrue(page.evaluate('f => manabiScheduleReaderFractionGoTo(f, "owner")', fraction))
        wait_for_reader(page, f'reader.navHUD.currentLocationDescriptor?.localSectionIndex > {saved["localSectionIndex"]}')
        self.assertTrue(page.evaluate('f => manabiEndReaderProgressScrub(f, true, "owner")', fraction))
        self.assertTrue(page.evaluate('manabiTriggerReaderRelocateJump("forward")'))
        wait_for_reader(page, '!reader.navHUD.pendingRelocateJump')
        self.assertEqual(page.evaluate('reader.navHUD.currentLocationDescriptor.sectionIndex'), 1)
        self.assertFalse(page.evaluate('reader.navHUD._relocateButtonEnabled("forward")'))

    def test_back_keeps_distinct_destination_at_old_page_number_after_repagination(self):
        page, saved = self.open_repaginated_history_fixture(forward=False)
        # The fixture has two equal chapters. The old page number is now
        # much closer to the beginning than the saved position.
        total = page.evaluate('reader.navHUD.currentLocationDescriptor.rendererTotal')
        fraction = 0.5 * saved['localSectionIndex'] / (total - 1)
        self.assertTrue(page.evaluate('f => reader.view.goToFraction(f)', fraction))
        wait_for_reader(page, 'reader.navHUD.currentLocationDescriptor?.sectionIndex === 0')
        self.assertEqual(page.evaluate('reader.navHUD.currentLocationDescriptor.localSectionIndex'),
                         saved['localSectionIndex'])
        self.assertTrue(page.evaluate('manabiTriggerReaderRelocateJump("back")'))
        wait_for_reader(page, '!reader.navHUD.pendingRelocateJump')
        current = page.evaluate('reader.navHUD.currentLocationDescriptor')
        self.assertEqual(current['sectionIndex'], 0)
        anchor = saved['localSectionIndex'] / (saved['rendererTotal'] - 1)
        self.assertEqual(current['localSectionIndex'], int(anchor * (current['rendererTotal'] - 1) + 0.5))

    def open_forward_history_fixture(self, *, fixed_layout):
        page = self.open_spine_fixture(fixed_layout=fixed_layout, repeat_items=('one', 'two'))
        page.evaluate('reader.closeSideBar()')
        for percent, section in [(35, 1), (87, 3)]:
            self.assertTrue(page.evaluate('p => manabiGoToReaderPercent(p)', percent))
            wait_for_reader(page, f'reader.navHUD.currentLocationDescriptor?.sectionIndex === {section}')
        for section in [1, 0]:
            self.assertTrue(page.evaluate('manabiTriggerReaderRelocateJump("back")'))
            wait_for_reader(page, f'!reader.navHUD.pendingRelocateJump && reader.navHUD.currentLocationDescriptor?.sectionIndex === {section}')
        self.assertEqual(page.evaluate('reader.navHUD.relocateStacks.forward.map(d => d.sectionIndex)'), [3, 1])
        return page

    def assert_forward_skips_displayed_page(self, page):
        self.assertTrue(page.evaluate('manabiTriggerReaderRelocateJump("forward")'))
        wait_for_reader(page, '!reader.navHUD.pendingRelocateJump')
        self.assertEqual(page.evaluate('reader.navHUD.currentLocationDescriptor.sectionIndex'), 3)
        self.assertFalse(page.evaluate('reader.navHUD._relocateButtonEnabled("forward")'))
        self.assertTrue(page.evaluate('manabiTriggerReaderRelocateJump("back")'))
        wait_for_reader(page, '!reader.navHUD.pendingRelocateJump')
        self.assertEqual(page.evaluate('reader.navHUD.currentLocationDescriptor.sectionIndex'), 1)

    def test_manual_page_turn_reaches_first_forward_entry(self):
        self.check_forward_after_page_turn(fixed_layout=False)

    def test_fixed_layout_page_turn_reaches_first_forward_entry(self):
        self.check_forward_after_page_turn(fixed_layout=True)

    def check_forward_after_page_turn(self, *, fixed_layout):
        page = self.open_forward_history_fixture(fixed_layout=fixed_layout)
        self.assertTrue(page.evaluate('reader.view.next()'))
        wait_for_reader(page, 'reader.navHUD.currentLocationDescriptor?.sectionIndex === 1')
        # A forward page turn hides the controls in the paginator.
        page.evaluate('reader.navHUD.setHideNavigationDueToScroll(false)')
        self.assertTrue(page.evaluate('reader.navHUD._relocateButtonEnabled("forward")'))
        self.assert_forward_skips_displayed_page(page)

    def test_cancelled_preview_does_not_block_forward_history(self):
        page = self.open_forward_history_fixture(fixed_layout=True)
        self.assertTrue(page.evaluate('manabiBeginReaderProgressScrub("owner")'))
        self.assertTrue(page.evaluate('manabiScheduleReaderFractionGoTo(0.35, "owner")'))
        wait_for_reader(page, 'reader.navHUD.currentLocationDescriptor?.sectionIndex === 1')
        self.assertTrue(page.evaluate('manabiEndReaderProgressScrub(0.35, true, "owner")'))
        self.assertEqual(page.evaluate('reader.navHUD.relocateStacks.forward.map(d => d.sectionIndex)'), [3, 1])
        self.assert_forward_skips_displayed_page(page)

    def test_unavailable_or_refused_history_jumps_report_failure(self):
        page = self.open_toc_fixture()
        self.assertFalse(page.evaluate('manabiTriggerReaderRelocateJump("back")'))
        self.assertTrue(page.evaluate('manabiGoToReaderHref("OPS/two.xhtml")'))
        wait_for_reader(page, 'reader.navHUD.relocateStacks.back.length === 1')
        page.evaluate('''() => { reader.navHUD.onJumpRequest = async () => false }''')
        self.assertFalse(page.evaluate('manabiTriggerReaderRelocateJump("back")'))
        self.assertEqual(page.evaluate('reader.navHUD.relocateStacks.back.length'), 1)
        self.assertFalse(page.evaluate('!!reader.navHUD.pendingRelocateJump'))

    def test_sidebar_selects_the_current_chapter_on_open_and_relocation(self):
        page = self.open_toc_fixture()
        def selected():
            return page.locator('#toc-view [role=treeitem]').evaluate_all('''items => items.map(item =>
                [item.dataset.tocHref, item.getAttribute('aria-current'), item.tabIndex])''')
        self.assertEqual(selected(), [['OPS/one.xhtml', 'page', 0], ['OPS/two.xhtml', None, -1]])
        page.evaluate('reader.view.goTo("OPS/two.xhtml")')
        wait_for_reader(page, 'reader.view.lastLocation?.tocItem?.href === "OPS/two.xhtml"')
        self.assertEqual(selected(), [['OPS/one.xhtml', None, -1], ['OPS/two.xhtml', 'page', 0]])
        page.evaluate('reader.closeSideBar()')
        page.evaluate('reader.view.goTo("OPS/one.xhtml")')
        wait_for_reader(page, 'reader.view.lastLocation?.tocItem?.href === "OPS/one.xhtml"')
        page.evaluate('reader.openSideBar()')
        self.assertEqual(selected(), [['OPS/one.xhtml', 'page', 0], ['OPS/two.xhtml', None, -1]])

    def test_sidebar_percent_jump_can_retry_after_refusal_or_error(self):
        page = self.open_toc_fixture()
        errors = []
        page.on('pageerror', lambda error: errors.append(str(error)))
        wait_for_reader(page, 'reader.lastPercentValue === 0')
        page.evaluate('''() => {
            window.jumps = []
            reader.view.goToFraction = async fraction => {
                jumps.push(fraction)
                if (jumps.length === 2) throw new Error('failed jump')
                return false
            }
        }''')
        field = page.locator('#percent-jump-input')
        button = page.locator('#percent-jump-button')
        field.fill('67')
        for _ in range(2):
            button.click(timeout=3000)
            self.assertEqual(page.evaluate('reader.lastPercentValue'), 0)
            self.assertEqual(field.input_value(), '67')
            self.assertTrue(button.is_enabled())
        self.assertEqual(page.evaluate('jumps'), [0.67, 0.67])
        self.assertEqual(errors, [])

    def test_sidebar_percent_jump_preserves_new_edits_during_navigation(self):
        page = self.open_toc_fixture(long_chapters=True)
        wait_for_reader(page, 'reader.lastPercentValue === 0')
        page.evaluate('''() => {
            const navigate = reader.view.goToFraction.bind(reader.view)
            reader.view.goToFraction = async (...args) => {
                await new Promise(resolve => { window.resumeJump = resolve })
                return navigate(...args)
            }
        }''')
        field = page.locator('#percent-jump-input')
        button = page.locator('#percent-jump-button')
        field.fill('90')
        button.click(timeout=3000)
        field.fill('23')
        self.assertTrue(button.is_disabled())
        page.evaluate('resumeJump()')
        wait_for_reader(page, '''reader.view.renderer.displayedIndex === 1 &&
            reader.lastPercentValue > 0 && !document.querySelector('#percent-jump-button').disabled''')
        self.assertEqual(field.input_value(), '23')
        page.evaluate('reader.closeSideBar(); reader.openSideBar()')
        self.assertEqual(field.input_value(), str(page.evaluate('reader.lastPercentValue')))
        self.assertTrue(button.is_disabled())

    def test_refused_jump_survives_a_late_relocation(self):
        page = self.open_toc_fixture(long_chapters=True)
        wait_for_reader(page, 'reader.lastPercentValue === 0')
        page.evaluate('''() => {
            const update = reader.updateNavButtons.bind(reader)
            reader.updateNavButtons = async options => {
                await update(options)
                if (options?.relocateSequence != null) {
                    await new Promise(resolve => { window.finishRelocation = resolve })
                }
            }
            reader.view.goToFraction = async () => false
            reader.view.goTo("OPS/two.xhtml")
        }''')
        wait_for_reader(page, 'typeof window.finishRelocation === "function"')
        field = page.locator('#percent-jump-input')
        button = page.locator('#percent-jump-button')
        field.fill('17')
        button.click(timeout=3000)
        page.evaluate('finishRelocation()')
        wait_for_reader(page, 'reader.lastPercentValue > 0')
        self.assertEqual(field.input_value(), '17')
        self.assertTrue(button.is_enabled())

    def test_unsuccessful_scrubs_preserve_position_and_navigation_history(self):
        page = self.open_toc_fixture(long_chapters=True)
        wait_for_reader(page, 'reader.lastPercentValue === 0')
        result = page.evaluate('''async () => {
            const hud = reader.navHUD
            hud.relocateStacks.forward.push({ fraction: 0.6 })
            const state = () => ({
                label: hud.lastPrimaryLabelDiagnostics.label,
                back: hud.relocateStacks.back.map(x => x.fraction),
                forward: hud.relocateStacks.forward.map(x => x.fraction),
                pending: hud.pendingReleasedScrubDescriptor?.fraction ?? null,
                active: !!hud.scrubSession,
            })
            const initial = state()
            const outcomes = []
            for (const mode of ['cancel', 'refuse', 'throw']) {
                reader.view.goToFraction = async () => {
                    if (mode === 'throw') throw new Error('failed release')
                    return false
                }
                manabiBeginReaderProgressScrub(mode)
                const ok = await manabiEndReaderProgressScrub(0.8, mode === 'cancel', mode)
                outcomes.push({ ok, state: state() })
            }
            return { initial, outcomes }
        }''')
        for index, outcome in enumerate(result['outcomes']):
            self.assertEqual(outcome['state'], result['initial'])
            self.assertEqual(outcome['ok'], index == 0)

    def test_successful_scrub_records_one_back_jump(self):
        page = self.open_toc_fixture(long_chapters=True)
        wait_for_reader(page, 'reader.lastPercentValue === 0')
        origin = page.evaluate('reader.navHUD.currentLocationDescriptor.fraction')
        self.assertTrue(page.evaluate('manabiBeginReaderProgressScrub("owner")'))
        self.assertTrue(page.evaluate('manabiEndReaderProgressScrub(0.8, false, "owner")'))
        wait_for_reader(page, 'reader.view.renderer.displayedIndex === 1 && reader.lastPercentValue > 0')
        self.assertEqual(page.evaluate('reader.navHUD.relocateStacks.back.map(x => x.fraction)'), [origin])
        self.assertFalse(page.evaluate('!!reader.navHUD.scrubSession'))

    def test_delayed_scrub_relocation_does_not_duplicate_back_history(self):
        page = self.open_toc_fixture(long_chapters=True)
        wait_for_reader(page, 'reader.lastPercentValue === 0')
        result = page.evaluate('''async () => {
            const hud = reader.navHUD
            const origin = hud.currentLocationDescriptor.fraction
            let finishSnapshot, relocation
            const snapshot = new Promise(resolve => { finishSnapshot = resolve })
            hud._updateRendererSnapshotFromDetail = () => null
            hud._refreshRendererSnapshot = () => snapshot
            reader.view.goToFraction = async (fraction, { relocationID }) => {
                relocation = hud.handleRelocate({
                    sectionIndex: 1, fraction, reason: 'navigation', relocationID
                })
                return true
            }
            manabiBeginReaderProgressScrub('owner')
            await manabiEndReaderProgressScrub(0.8, false, 'owner')
            finishSnapshot()
            await relocation
            return { origin, back: hud.relocateStacks.back.map(x => x.fraction) }
        }''')
        self.assertEqual(result['back'], [result['origin']])

    def test_newer_jump_supersedes_queued_navigation(self):
        page = self.open_toc_fixture(long_chapters=True)
        wait_for_reader(page, 'reader.lastPercentValue === 0')
        calls = page.evaluate('''async () => {
            const calls = []
            reader.view.goToFraction = async fraction => { calls.push(fraction); return true }
            // Allow both the 120 ms location and 250 ms fraction timers to fire.
            const settle = () => new Promise(resolve => setTimeout(resolve, 350))
            const last = reader.navHUD.getLocationTotalHint()
            manabiScheduleReaderLocationGoTo(last)
            await manabiGoToReaderPercent(25)
            await settle()
            manabiScheduleReaderPercentGoTo(85)
            manabiScheduleReaderPageGoTo(last)
            await settle()
            manabiScheduleReaderPageGoTo(last)
            manabiScheduleReaderFractionGoTo(0.75)
            await settle()
            reader.view.goTo = async href => { calls.push(href); return true }
            manabiScheduleReaderLocationGoTo(last)
            document.querySelector('#toc-view [data-toc-href="OPS/two.xhtml"]').click()
            await settle()
            return calls
        }''')
        self.assertEqual(calls, [0.25, 1, 0.75, 'OPS/two.xhtml'])

    def test_jump_bridge_rejects_invalid_targets_without_moving(self):
        page = self.open_toc_fixture()
        result = page.evaluate('''async () => {
            const calls = []
            reader.view.goToFraction = async fraction => { calls.push(fraction); return true }
            reader.scheduleGoToFraction = () => calls.push('scheduled fraction')
            reader.scheduleGoToPageNumber = () => calls.push('scheduled location')
            window.__manabiRequireUserInputBeforePositionSave = true
            for (const value of [null, '', '  ', false, [], NaN, Infinity, -Infinity]) {
                await manabiGoToReaderPercent(value)
                await manabiGoToReaderLocation(value)
                await manabiGoToReaderPage(value)
                manabiScheduleReaderPercentGoTo(value)
                manabiScheduleReaderLocationGoTo(value)
                manabiScheduleReaderPageGoTo(value)
                manabiScheduleReaderFractionGoTo(value)
            }
            const guarded = window.__manabiRequireUserInputBeforePositionSave
            await manabiGoToReaderPercent('12.5')
            await manabiGoToReaderLocation(2)
            reader.navHUD.lastKnownLocationTotal = null
            reader.navHUD.lastPrimaryLabelDiagnostics = null
            reader.navHUD.currentLocationDescriptor = null
            const unknown = await manabiGoToReaderLocation(7)
            return { calls, guarded, unknown }
        }''')
        self.assertEqual(result, {'calls': [0.125, 1], 'guarded': True, 'unknown': False})

    def test_sidebar_keyboard_navigation_does_not_turn_the_book(self):
        page = self.open_toc_fixture()
        page.focus('#side-bar-close-button')
        for key in ['ArrowRight', 'l', 'ArrowLeft', 'h']:
            consumed = page.evaluate('''key => !document.activeElement.dispatchEvent(
                new KeyboardEvent('keydown', { key, bubbles: true, cancelable: true }))''', key)
            self.assertTrue(consumed, key)
        self.assertFalse(page.evaluate('window.manabiHandlePhysicalArrowKey("right")'))
        page.keyboard.press('Tab')
        self.assertEqual(page.evaluate('document.activeElement.id'), 'percent-jump-input')
        self.assertTrue(page.evaluate('''document.activeElement.dispatchEvent(
            new KeyboardEvent('keydown', { key: 'ArrowLeft', bubbles: true, cancelable: true }))'''))
        page.keyboard.press('Tab')
        self.assertEqual(page.evaluate('document.activeElement.dataset.tocHref'), 'OPS/one.xhtml')
        page.keyboard.press('ArrowDown')
        self.assertEqual(page.evaluate('document.activeElement.dataset.tocHref'), 'OPS/two.xhtml')
        self.assertEqual(page.evaluate('reader.view.renderer.displayedIndex'), 0)
        page.keyboard.press('Escape')
        page.locator('#side-bar').wait_for(state='hidden', timeout=3000)
        page.keyboard.press('ArrowRight')
        wait_for_reader(page, 'reader.view.renderer.displayedIndex === 1')

    def test_initial_zero_fraction_restore_is_satisfied_at_first_page(self):
        page = self.browser.new_page(viewport={'width':390, 'height':844})
        self.addCleanup(page.close)
        page.add_init_script(BRIDGE)
        page.goto(f'http://127.0.0.1:{self.server.server_port}/load/viewer-assets/foliate-js/ebook-viewer.html')
        wait_for_reader(page, 'typeof window.loadEBook === "function"')
        page.evaluate('''loadEBook({url:location.origin+"/fixture.epub",layoutMode:"paginated",
            initialRestore:{requestID:"initial-zero",cfi:"",fractionalCompletion:0}})''')
        page.locator('#loading-indicator').wait_for(state='hidden', timeout=15000)
        self.assertEqual(page.evaluate('reader.view.renderer.displayedIndex'), 0)
        self.assertEqual(page.evaluate('reader.view.lastLocation.fractionInSection'), 0)
        self.assertGreater(page.evaluate('reader.view.lastLocation.fraction'), 0.003)
        self.assertTrue(page.evaluate('reader.hasLoadedLastPosition'))
        self.assertEqual(page.evaluate('window.__manabiInitialRestoreResult.terminalState'), 'satisfied')

        # Deferred TOC parsing must keep the receipt for the displayed page.
        wait_for_reader(page, 'reader.view.lastLocation.tocItem?.label === "First Chapter"')
        self.assertEqual(page.evaluate("""async () => {
            const view = reader.view
            const navigate = view.goToFraction.bind(view)
            let attempts = 0
            view.goToFraction = (...args) => { attempts++; return navigate(...args) }
            await loadLastPosition({ cfi: "", fractionalCompletion: 0, stateSettleTimeoutMs: 1500 })
            return attempts
        }"""), 0)

    def test_actual_viewer_end_page_does_not_mark_skipped_content(self):
        page = self.browser.new_page(viewport={'width':390, 'height':844})
        self.addCleanup(page.close)
        errors = []; page.on('pageerror', lambda error: errors.append(str(error)))
        page.add_init_script(BRIDGE)
        page.goto(f'http://127.0.0.1:{self.server.server_port}/load/viewer-assets/foliate-js/ebook-viewer.html')
        wait_for_reader(page, 'typeof window.loadEBook === "function"')
        page.evaluate('loadEBook({url:location.origin+"/fixture.epub",layoutMode:"paginated"})')
        wait_for_reader(page, 'globalThis.reader?.view?.renderer?.getContents?.().length > 0 && reader.bookEndcap')
        # Completion describes this short chapter's visible page end, even
        # when fraction navigation correctly selected the beginning.
        page.evaluate('loadLastPosition({cfi:"",fractionalCompletion:0,stateSettleTimeoutMs:1500})')
        self.assertGreater(page.evaluate('reader.view.lastLocation.fraction'), 0.003)
        self.assertEqual(page.evaluate('window.__manabiInitialRestoreResult.terminalState'), 'satisfied')
        self.assertTrue(page.evaluate('reader.hasLoadedLastPosition'))
        # A repeated same-page restore still needs an owned renderer receipt.
        page.evaluate('loadLastPosition({cfi:"",fractionalCompletion:0,stateSettleTimeoutMs:1500})')
        self.assertEqual(page.evaluate('window.__manabiInitialRestoreResult.terminalState'), 'satisfied')
        try:
            page.locator('#loading-indicator').wait_for(state='hidden', timeout=15000)
        except Exception:
            print('REVEAL DIAGNOSTICS', page.evaluate('''() => ({
                initial:reader.initialDisplaySettled,events:window.__manabiTimelineEvents,
                errors:window.nativeMessages.filter(x=>x.name==='readerOnError'),
                contents:reader.view.renderer.getContents().map(x=>({index:x.index,url:x.doc?.URL,text:x.doc?.body?.innerText,html:x.doc?.body?.innerHTML}))
            })'''))
            raise
        wait_for_reader(page, 'reader.bookReadingRuntime.state.ready')
        page.evaluate('reader.view.renderer.goTo({index:1,anchor:()=>1})')
        page.evaluate('reader.updateNavButtons()')
        wait_for_reader(page, 'reader.bookReadingRuntime.state.ready')
        page.locator('#loading-indicator').wait_for(state='hidden')
        metrics_before = page.evaluate('reader.view.renderer.pageMetrics()')
        topology_before = page.evaluate('JSON.stringify({sections:reader.view.book.sections.map(x=>x.id),toc:reader.view.book.toc})')
        marks_before = page.evaluate('JSON.stringify(persistedProgress)')
        page.evaluate('reader.markVisiblePageAsRead("browser-regression")')
        self.assertEqual(page.evaluate('bookActionRequests.length'), 0)
        self.assertFalse(page.evaluate('reader.bookEndcap.visible'))
        page.locator('#btn-scroll-right').click()
        page.get_by_role('button', name='Finish Book', exact=True).wait_for()
        metrics_after = page.evaluate('reader.view.renderer.pageMetrics()')
        self.assertEqual(metrics_after['pages'], metrics_before['pages'])
        self.assertEqual(metrics_after['size'], metrics_before['size'])
        self.assertEqual(page.evaluate('JSON.stringify({sections:reader.view.book.sections.map(x=>x.id),toc:reader.view.book.toc})'), topology_before)
        self.assertEqual(page.evaluate('bookActionRequests.length'), 0)
        page.get_by_role('button', name='Finish Book', exact=True).click()
        self.assertEqual(page.evaluate('bookActionRequests.length'), 1)
        self.assertEqual(page.evaluate('bookActionRequests[0].action'), 'finishBook')
        self.assertEqual(page.evaluate('JSON.stringify(persistedProgress)'), marks_before)
        self.assertEqual(page.get_by_role('heading', name='End of Book', exact=True).count(), 1)
        page.evaluate('replyToBookAction(bookActionRequests[0],false)')
        page.get_by_role('alert').wait_for()
        page.get_by_role('button', name='Finish Book', exact=True).click()
        page.evaluate('replyToBookAction(bookActionRequests[1],true)')
        page.get_by_role('heading', name='You finished!', exact=True).wait_for()
        self.assertEqual(page.evaluate('persistedProgress.readSegmentIdentifiers'), ['previously-read-segment'])
        self.assertEqual(page.evaluate('persistedProgress.sentenceIdentifiersRead'), ['previously-read-sentence'])
        self.assertFalse(page.evaluate('nativeMessages.some(x=>["markAllSectionsAsRead","finishedReadingBook","startOver"].includes(x.name))'))
        page.locator('#btn-scroll-left').click()
        wait_for_reader(page, '!reader.bookEndcap.visible')
        self.assertEqual(page.evaluate('async () => (await reader.view.renderer.pageMetrics()).page'), metrics_before['page'])
        page.locator('#btn-scroll-right').click()
        page.get_by_role('button', name='Start Book Over', exact=True).click()
        self.assertEqual(page.evaluate('bookActionRequests[2].action'), 'startBookOver')
        self.assertTrue(page.evaluate('reader.bookEndcap.visible'))
        page.evaluate('replyToBookAction(bookActionRequests[2],true)')
        wait_for_reader(page, '!reader.bookEndcap.visible')
        self.assertEqual(page.evaluate('reader.view.renderer.displayedIndex'), 0)
        self.assertEqual(page.evaluate('persistedProgress.readSegmentIdentifiers'), [])
        self.assertEqual(page.evaluate('historicalReadIDs'), ['previously-read-segment'])
        self.assertEqual(page.evaluate('JSON.stringify({sections:reader.view.book.sections.map(x=>x.id),toc:reader.view.book.toc})'), topology_before)
        self.assertEqual(errors, [])

if __name__ == '__main__': unittest.main(verbosity=2)
