"""Writing direction in the paginated viewer using the native-sidecar fixture.

Run with python3 -m unittest discover -s Tests/Browser -p test_writing_direction.py.
Set PAGE_TURN_BROWSER=webkit for desktop WebKit coverage.
Use Python Playwright 1.62 or newer with its matching browser installation.
"""
from functools import partial
from threading import Thread
import os
import unittest
from playwright.sync_api import sync_playwright
import test_book_endcap_shell as shell
from browser_wait import wait_for_reader
from prepared_book_fixture import prepared_segment


class WritingDirectionTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.server = shell.ViewerAssetServer(('127.0.0.1', 0), partial(shell.Handler, directory=str(shell.ROOT)))
        cls.addClassCleanup(cls.server.server_close)
        Thread(target=cls.server.serve_forever, daemon=True).start()
        cls.addClassCleanup(cls.server.shutdown)
        cls.pw = sync_playwright().start()
        cls.addClassCleanup(cls.pw.stop)
        engine = os.environ.get('PAGE_TURN_BROWSER', 'chromium')
        options = {'headless': True}
        if engine == 'webkit' and os.environ.get('WEBKIT_PATH'):
            options['executable_path'] = os.environ['WEBKIT_PATH']
        if engine == 'chromium':
            options.update(executable_path=os.environ.get('CHROMIUM_PATH'), args=['--disable-features=MacAppCodeSignClone'])
        cls.browser = getattr(cls.pw, engine).launch(**options)
        cls.addClassCleanup(cls.browser.close)

    def new_reader_page(self):
        page = self.browser.new_page(viewport={'width': 390, 'height': 844})
        errors = []
        page.on('pageerror', lambda error: errors.append(str(error)))

        def close_and_check_errors():
            try:
                page.close()
            finally:
                self.assertEqual(errors, [], 'Reader page emitted uncaught JavaScript errors')

        self.addCleanup(close_and_check_errors)
        return page

    def open_reader(self, presentation):
        page = self.new_reader_page()
        page.set_default_timeout(15000)
        page.add_init_script(shell.BRIDGE + """
            window.paginatorRoots = new WeakMap();
            const attach = Element.prototype.attachShadow;
            Element.prototype.attachShadow = function(options) {
                const root = attach.call(this, options);
                if (this.localName === 'foliate-paginator') paginatorRoots.set(this, root);
                return root;
            };
        """)
        page.goto(f'http://127.0.0.1:{self.server.server_port}/load/viewer-assets/foliate-js/ebook-viewer.html')
        wait_for_reader(page, 'typeof window.loadEBook === "function"')
        options = {'layoutMode': 'paginated', 'readerPresentationState': presentation}
        page.evaluate('options => loadEBook({url:location.origin+"/fixture.epub", ...options})', options)
        wait_for_reader(page, 'globalThis.reader?.view?.renderer?.getContents?.().length > 0 && reader.bookEndcap')
        page.evaluate('loadLastPosition({})')
        page.locator('#loading-indicator').wait_for(state='hidden', timeout=15000)
        wait_for_reader(page, 'reader.initialDisplaySettled')
        page.evaluate("""() => {
            window.paginator = reader.view.renderer;
            window.originalDocument = paginator.getContents()[0].doc;
        }""")
        return page

    def test_japanese_mixed_text_stays_inside_columns(self):
        token = 'ReaderFestival2026RegistrationCode' * 4

        def chapter(name):
            segment, metadata = prepared_segment(name, token)
            return f'''<html xmlns="http://www.w3.org/1999/xhtml" lang="ja">
                <head><title>{name}</title><style>
                    p {{font-size:22px;line-height:1.6}}
                    .publisher {{overflow-wrap:normal}}
                </style></head>
                <body data-is-ebook="true" class="readability-mode">
                    <p>受付は<ruby>明日<rt>あした</rt></ruby>までです。</p>
                    <p><a href="https://example.jp/"><span id="url">{token}</span></a></p>
                    <p>番号は<m-c>{segment}</m-c>です。</p>
                    <div id="direct">{token}</div>
                    <section class="publisher"><p><span>「受け付けました」</span></p></section>
                    <table><tr><td><p>会場</p></td></tr></table>
                    {'<p>またお会いしましょう。</p>' * 24}
                {metadata}</body></html>'''

        self.server.epub_fixtures = {'/fixture.epub': shell.make_epub(chapter)}
        self.addCleanup(self.server.epub_fixtures.clear)
        page = self.open_reader(presentation={'writingDirection': 'original', 'readerFontSize': 22})
        theme = shell.ROOT.parent / 'ManabiReaderCore/Sources/ManabiReaderCore/Resources/CSS/manabi_reader.css'
        if theme.is_file():
            page.evaluate("""css => {
                const doc = originalDocument
                const style = doc.createElementNS('http://www.w3.org/1999/xhtml', 'style')
                style.textContent = css
                doc.head.append(style)
            }""", theme.read_text())
        for direction in ('vertical', 'horizontal', 'original'):
            with self.subTest(direction=direction):
                page.evaluate('direction => setEbookViewerWritingDirection(direction)', direction)
                page.evaluate("""({direction, token}) => {
                    const doc = paginator.getContents()[0].doc
                    const column = parseFloat(getComputedStyle(doc.documentElement).columnWidth)
                    const extent = direction === 'vertical' ? 'height' : 'width'
                    for (const id of ['#url', 'm-m m-t', '#direct']) {
                        const el = doc.querySelector(id)
                        const range = doc.createRange()
                        range.selectNodeContents(el)
                        if (range.toString() !== token) throw Error('Changed selectable text')
                        const lengths = [...range.getClientRects()].map(r => r[extent])
                        if (direction === 'original') {
                            if (getComputedStyle(el).overflowWrap !== 'normal') throw Error('Stale override')
                        } else if (lengths.length < 2 || lengths.some(n => n > column + 1))
                            throw Error(id + ' exceeds ' + column + 'px column: ' + lengths)
                    }
                    for (const el of doc.querySelectorAll('.publisher span, ruby, rt, td p'))
                        if (getComputedStyle(el).overflowWrap !== 'normal')
                            throw Error('Changed publisher wrapping or ruby')
                }""", {'direction': direction, 'token': token})

    def test_japanese_heading_and_two_line_reply_at_page_edge(self):
        def chapter(name):
            return f'''<html xmlns="http://www.w3.org/1999/xhtml" lang="ja">
                <head><title>{name}</title><style>
                    p,h2 {{margin:0; font-size:22px; line-height:1.6}}
                    section {{orphans:1}}
                    #publisher {{break-before:column}}
                    #ornament::after {{content:"◆"}}
                    #rule::after {{content:""; border-bottom:1px solid}}
                </style></head>
                <body data-is-ebook="true">
                    <div id="lead">湖へ向かう道</div>
                    <h2 id="title">二　水辺の朝</h2>
                    <p id="opening">朝の湖には、昨日の雨が残っていた。</p>
                    <p id="reply">「明日も<br/>来ようね」</p>
                    <section><h2 id="chapter">第三章</h2><p id="publisher">秋の湖。</p>
                    <h2 id="ornament">朝の光</h2><p>風が吹いた。</p>
                    <h2 id="rule">朝の風</h2><p>白い舟が見える。</p></section>
                    {'<p>二人は坂道を下りた。</p>' * 24}
                </body></html>'''

        self.server.epub_fixtures = {'/fixture.epub': shell.make_epub(chapter)}
        self.addCleanup(self.server.epub_fixtures.clear)
        for direction in ('horizontal', 'vertical'):
            with self.subTest(direction=direction):
                page = self.open_reader(presentation={'writingDirection': direction, 'readerFontSize': 22})
                page.evaluate("""async vertical => {
                    const d = originalDocument, root = d.documentElement
                    await d.fonts.ready
                    const lead = d.getElementById('lead'), title = d.getElementById('title')
                    const opening = d.getElementById('opening'), reply = d.getElementById('reply')
                    const axis = vertical ? 'y' : 'x'
                    const extent = vertical ? root.clientWidth : root.clientHeight
                    const lines = el => {
                        const range = d.createRange()
                        range.selectNodeContents(el)
                        return Array.from(range.getClientRects()).filter(r => r.width && r.height)
                    }
                    const first = el => lines(el)[0][axis]
                    const firstPage = first(lead)
                    // Fit one line but not the pair, then make space for both.
                    for (const kind of ['heading', 'reply']) {
                        if (kind === 'reply') {
                            title.remove()
                            opening.remove()
                        }
                        for (const spare of [52, 156]) {
                            lead.style.blockSize = (extent - spare) + 'px'
                            const a = first(kind === 'heading' ? title : reply)
                            const b = kind === 'heading' ? first(opening) : lines(reply).at(-1)[axis]
                            if (Math.abs(a - b) > 2 || (Math.abs(a - firstPage) > 2) !== (spare === 52))
                                throw Error(kind + ' at page boundary ' + JSON.stringify({spare, a, b, firstPage}))
                        }
                    }
                    const publisher = d.getElementById('publisher')
                    const chapter = d.getElementById('chapter')
                    const ornament = getComputedStyle(d.getElementById('ornament'), '::after')
                    if (getComputedStyle(publisher).orphans !== '1'
                        || Math.abs(first(chapter) - first(publisher)) < 2
                        || getComputedStyle(chapter, '::after').content === '""'
                        || getComputedStyle(d.getElementById('rule'), '::after').display !== 'inline'
                        || !ornament.content.includes('◆') || ornament.display !== 'inline')
                        throw Error('Overrode publisher pagination or generated decoration')
                    lead.after(title, opening)
                    await setEbookViewerWritingDirection('original')
                    if (title.hasAttribute('data-mnb-keep-heading')
                        || getComputedStyle(title, '::after').content === '""')
                        throw Error('Heading allowance persisted in the original layout')
                }""", direction == 'vertical')

    def test_short_japanese_closing_pair_reflows_without_extra_page(self):
        for direction in ('vertical', 'horizontal'):
            with self.subTest(direction=direction):
                # Leave space for one 35px line in the phone column. The
                # larger window has room for both, with no forced break.
                lead = 284 if direction == 'vertical' else 639

                def chapter(name):
                    return f'''<html xmlns="http://www.w3.org/1999/xhtml" lang="ja">
                        <head><title>{name}</title><style>p {{margin:0; font-size:22px; line-height:1.6}}</style></head>
                        <body data-is-ebook="true"><section>
                            <div style="block-size:{lead}px">夏の夜</div>
                            <p>「また明日」</p><p>「うん」</p>
                        </section></body></html>'''

                self.server.epub_fixtures = {'/fixture.epub': shell.make_epub(chapter)}
                self.addCleanup(self.server.epub_fixtures.clear)
                page = self.open_reader(presentation={'writingDirection': direction, 'readerFontSize': 22})
                page.evaluate("""() => {
                    window.paired = second => {
                        const [lead, a, b] = [...originalDocument.querySelector('section').children]
                            .map(el => el.getBoundingClientRect())
                        const axis = getComputedStyle(originalDocument.body).writingMode.startsWith('vertical') ? 'y' : 'x'
                        return Math.abs(a[axis] - b[axis]) < 2 && (Math.abs(a[axis] - lead[axis]) > 50) === second
                    }
                }""")
                self.assertTrue(page.evaluate('paired(true)'), 'single closing line on the last page')
                page.set_viewport_size({'width': 500, 'height': 970})
                wait_for_reader(page, 'paired(false)')
                page.set_viewport_size({'width': 390, 'height': 844})
                wait_for_reader(page, 'paired(true)')

    def test_japanese_closing_pair_respects_publisher_and_page_size(self):
        for style in (
            'p:last-child {margin-inline-start:60%}',
            'p:last-child {break-before:column}',
            'p {line-height:400px}',
        ):
            with self.subTest(style=style):
                def chapter(name):
                    return f'''<html xmlns="http://www.w3.org/1999/xhtml" lang="ja">
                        <head><title>{name}</title><style>
                            p {{margin:0; font-size:22px; line-height:1.6}}
                            {style}
                        </style></head>
                        <body data-is-ebook="true">
                            <div style="block-size:100px">夏の夜</div>
                            <p>また明日。</p><p>完</p>
                        </body></html>'''

                self.server.epub_fixtures = {'/fixture.epub': shell.make_epub(chapter)}
                self.addCleanup(self.server.epub_fixtures.clear)
                page = self.open_reader(presentation={'writingDirection': 'horizontal', 'readerFontSize': 22})
                self.assertTrue(page.evaluate("""() => {
                    const first = originalDocument.querySelector('div').getBoundingClientRect()
                    const reply = originalDocument.querySelector('p').getBoundingClientRect()
                    return Math.abs(first.x - reply.x) < 2
                }"""), 'pushed the reply off the first page')

    def test_japanese_spacing_respects_publisher_digit_pairs_on_direction_changes(self):
        def chapter(name):
            return f'''<html xmlns="http://www.w3.org/1999/xhtml" lang="ja">
                <head><title>{name}</title><style>
                    .tcy {{ -webkit-text-combine: horizontal; text-combine-upright: all }}
                    .tight {{ text-autospace: no-autospace }}
                </style></head>
                <body data-is-ebook="true" style="font-family:Hiragino Sans">
                <p>第<span class="tcy">12</span>回</p>
                <p id="normal">春AI春</p><p class="tight">春AI春</p>
                <p style="break-before:column">次のページ</p></body></html>'''

        self.server.epub_fixtures = {'/fixture.epub': shell.make_epub(chapter)}
        self.addCleanup(self.server.epub_fixtures.clear)
        page = self.open_reader(presentation={'writingDirection': 'horizontal', 'readerFontSize': 20})
        for direction in ['horizontal', 'vertical', 'horizontal']:
            page.evaluate('mode => setEbookViewerWritingDirection(mode)', direction)
            page.evaluate("""vertical => {
                const doc = paginator.getContents()[0].doc
                const pair = doc.querySelector('.tcy')
                const em = parseFloat(getComputedStyle(pair).fontSize)
                if (pair.textContent !== '12' || pair.childElementCount ||
                    (vertical && Math.abs(pair.getBoundingClientRect().height - em) > 1))
                    throw Error('Publisher tate-chu-yoko was altered')
                if (!CSS.supports('text-autospace: normal')) return
                const advance = selector => {
                    const r = doc.createRange()
                    r.selectNodeContents(doc.querySelector(selector))
                    return r.getBoundingClientRect()[vertical ? 'height' : 'width']
                }
                const extra = advance('#normal') - advance('.tight')
                if (Math.abs(extra - (vertical ? 0 : em / 4)) > .25)
                    throw Error('Incorrect mixed-script spacing ' + extra)
            }""", direction == 'vertical')

    def test_book_writing_direction_reflows_pages_and_restores_each_chapter(self):
        def chapter(name):
            # Native processing can give a chapter both a direction hint and
            # publisher CSS. An override must take precedence over both.
            title, metadata = prepared_segment(name, '湖の朝')
            root_class = 'hltr' if name == 'one' else 'vrtl'
            mode = 'horizontal-tb' if name == 'one' else 'vertical-rl'
            direction = 'horizontal' if name == 'one' else 'vertical'
            body = ''.join(f'<p>第{i}段　山の向こうから朝日が差し込み、湖面が明るく輝き始めた。'
                           '遠くで小鳥の鳴く声が聞こえた。</p>' for i in range(80))
            return f'''<html xmlns="http://www.w3.org/1999/xhtml" lang="ja" class="{root_class}">
                <head><title>{name}</title></head>
                <body data-is-ebook="true" data-mnb-writing-direction="{direction}"
                    data-mnb-foliate-writing-mode="{mode}" style="writing-mode:{mode} !important">
                <h1>{title}</h1>
                <figure style="margin:0"><img width="245" alt="湖" src="data:image/svg+xml,%3Csvg%20xmlns='http://www.w3.org/2000/svg'%20width='400'%20height='200'%3E%3C/svg%3E"/></figure>
                {body}{metadata}</body></html>'''

        self.server.epub_fixtures = {'/fixture.epub': shell.make_epub(chapter)}
        self.addCleanup(self.server.epub_fixtures.clear)
        page = self.open_reader(presentation={'writingDirection': 'vertical', 'readerFontSize': 20})

        def check(mode, index=0):
            state = page.evaluate("""async () => {
                const d = paginator.getContents()[0].doc
                const m = await paginator.pageMetrics()
                return [paginator.displayedIndex, getComputedStyle(d.body).writingMode,
                    d.body.dataset.mnbFoliateWritingMode, paginator.scrolled, m.pages > 4,
                    m.page, paginator.bookDir]
            }""")
            self.assertEqual(state[:5], [index, mode, mode, False, True])
            return state[5:]

        self.assertEqual(check('vertical-rl')[0], 1)
        self.assertTrue(page.evaluate("""() => {
            const d = originalDocument
            const img = d.querySelector('img').getBoundingClientRect()
            const f = d.defaultView.frameElement.getBoundingClientRect()
            return img.width > 0 && img.left + f.left >= 0 && img.right + f.left <= innerWidth
                && img.top + f.top >= 0 && img.bottom + f.top <= innerHeight
        }"""))
        # These programmatic turns have no human delay between them.
        page.evaluate('paginator.next()')
        self.assertEqual(check('vertical-rl')[0], 2)
        page.evaluate('paginator.next(undefined, {bypassPostTurnDuplicateSuppression:true})')
        before = check('vertical-rl')
        self.assertEqual(before[0], 3)
        page.evaluate("""() => {
            const d = originalDocument, f = d.defaultView.frameElement.getBoundingClientRect()
            window.readingPoint = d.caretRangeFromPoint(innerWidth / 2 - f.left, innerHeight / 2 - f.top)
            // WebKit can place the caret just after the paragraph's final glyph.
            const text = readingPoint.startContainer
            if (text.nodeType !== Node.TEXT_NODE || !text.length) throw Error('No visible text at the center')
            const start = Math.min(readingPoint.startOffset, text.length - 1)
            readingPoint.setStart(text, start)
            readingPoint.setEnd(text, start + 1)
        }""")
        page.evaluate('setEbookViewerWritingDirection("horizontal")')
        self.assertEqual(check('horizontal-tb')[1], before[1])
        self.assertTrue(page.evaluate("""() => {
            const f = originalDocument.defaultView.frameElement.getBoundingClientRect()
            const point = readingPoint.getBoundingClientRect()
            return point.left + f.left >= 0 && point.right + f.left <= innerWidth
                && point.top + f.top >= 0 && point.bottom + f.top <= innerHeight
        }"""))
        page.evaluate('setEbookViewerWritingDirection("vertical")')
        self.assertEqual(check('vertical-rl'), before)
        page.evaluate('setEbookViewerWritingDirection("original")')
        check('horizontal-tb')
        self.assertTrue(page.evaluate("""() => originalDocument.body.style.writingMode === 'horizontal-tb'
            && originalDocument.body.style.getPropertyPriority('writing-mode') === 'important'
            && !originalDocument.body.hasAttribute('data-mnb-forced-writing-direction')"""))
        page.evaluate('setEbookViewerWritingDirection("horizontal")')
        page.evaluate('paginator.goTo({index:1,anchor:0})')
        check('horizontal-tb', 1)
        self.assertFalse(page.evaluate("paginator.getContents()[0].doc.documentElement.matches('.vrtl')"))
        page.evaluate('setEbookViewerWritingDirection("original")')
        check('vertical-rl', 1)
        self.assertTrue(page.evaluate("paginator.getContents()[0].doc.documentElement.matches('.vrtl')"))
        page.evaluate("""Promise.all(['horizontal','vertical','horizontal'].map(
            direction => setEbookViewerWritingDirection(direction)))""")
        check('horizontal-tb', 1)
        page.evaluate('paginator.goTo({index:1,anchor:1})')
        self.assertTrue(page.evaluate('paginator.atEnd()'))
        page.evaluate('paginator.next()')
        self.assertTrue(page.evaluate('reader.bookEndcap.visible'))
        page.evaluate('setEbookViewerWritingDirection("vertical")')
        self.assertTrue(page.evaluate('reader.bookEndcap.visible'))
        page.evaluate('paginator.prev()')
        self.assertFalse(page.evaluate('reader.bookEndcap.visible'))
        check('vertical-rl', 1)
        self.assertTrue(page.evaluate('paginator.atEnd()'))

    def test_switch_while_navigating_applies_to_the_destination(self):
        page = self.open_reader(presentation={'writingDirection': 'horizontal'})
        page.evaluate("""async () => {
            let release
            const target = new Promise(resolve => { release = resolve })
            const navigation = paginator.goTo(target)
            if (!paginator.navigationInFlight) throw Error('Expected pending navigation')
            const change = setEbookViewerWritingDirection('vertical')
            release({index:1, anchor:0})
            await Promise.all([navigation, change])
        }""")
        self.assertEqual(page.evaluate("""() => {
            const doc = paginator.getContents()[0].doc
            return [paginator.displayedIndex, paginator.navigationInFlight, paginator.scrolled,
                getComputedStyle(doc.querySelector('m-t')).writingMode]
        }"""), [1, False, False, 'vertical-rl'])

    def test_vertical_direction_keeps_captioned_figure_on_one_page(self):
        def chapter(name):
            # The image fits on page one but its caption would spill onto page two.
            intro = ('<div style="block-size:180px;margin:0">図版と解説</div>'
                     '<figure class="mnb-media-wrapper" style="break-inside:avoid;margin:0">'
                     '<img width="140" style="display:block" alt="湖" src="data:image/svg+xml,'
                     '%3Csvg%20xmlns=%27http://www.w3.org/2000/svg%27%20width=%27400%27%20height=%27400%27%3E%3C/svg%3E"/>'
                     '<figcaption>朝の湖のほとり</figcaption></figure>')
            return (shell.prepared_chapter(name)
                    .replace('<p>', '<div id="reader-content">' + intro + '<p>')
                    .replace('</p>', '</p></div>'))

        self.server.epub_fixtures = {'/fixture.epub': shell.make_epub(chapter)}
        self.addCleanup(self.server.epub_fixtures.clear)
        page = self.open_reader(presentation={'writingDirection': 'horizontal', 'readerFontSize': 20})
        # Reader injects a second media-wrapper reset into processed chapters.
        theme = shell.ROOT.parent / 'ManabiReaderCore/Sources/ManabiReaderCore/Resources/CSS/manabi_reader.css'
        if theme.is_file():
            page.evaluate("""css => {
                const doc = originalDocument
                const style = doc.createElementNS('http://www.w3.org/1999/xhtml', 'style')
                style.textContent = css
                doc.head.append(style)
                doc.body.classList.add('readability-mode')
                doc.body.dataset.isEbook = 'true'
            }""", theme.read_text())
        page.evaluate('setEbookViewerWritingDirection("vertical")')
        self.assertEqual(page.evaluate("getComputedStyle(originalDocument.querySelector('figure')).breakInside"), 'avoid')
        page.evaluate('paginator.next()')
        page.evaluate("""async () => {
            const doc = originalDocument
            const frame = doc.defaultView.frameElement.getBoundingClientRect()
            if ((await paginator.pageMetrics()).page !== 2) throw Error('Expected the second page')
            for (const item of [doc.querySelector('figure img'), doc.querySelector('figcaption')]) {
                const box = item.getBoundingClientRect()
                if (!box.width || !box.height || box.left + frame.left < 0 || box.top + frame.top < 0
                    || box.right + frame.left > innerWidth || box.bottom + frame.top > innerHeight)
                    throw Error(item.localName + ' separated from its figure')
            }
            // A one-element chapter keeps its figure as the content root.
            const figure = doc.querySelector('figure')
            doc.getElementById('reader-content').replaceWith(figure)
            for (const [key, value] of [['id', 'reader-content'], ['data-mnb-reader-content-root', 'true']]) {
                figure.setAttribute(key, value)
                if (getComputedStyle(figure).breakInside !== 'avoid')
                    throw Error('Reader reset split a root figure with ' + key)
                figure.removeAttribute(key)
            }
        }""")

    def test_writing_direction_keeps_publisher_limits_on_inline_images(self):
        def chapter(name):
            image = ('<img alt="晴れ" src="data:image/svg+xml,'
                     '%3Csvg%20xmlns=%27http://www.w3.org/2000/svg%27%20width=%27400%27%20height=%27400%27%3E%3C/svg%3E"/>')
            icons = ''.join(image.replace('<img', '<img ' + rule) for rule in (
                'style="max-width:1em"', 'style="max-height:1em"', 'class="weather"'))
            return (shell.prepared_chapter(name).replace('</style>', '.weather{max-height:1em;max-width:1em}</style>')
                    .replace('</p>', '天気予報' + icons + '</p>'))

        self.server.epub_fixtures = {'/fixture.epub': shell.make_epub(chapter)}
        self.addCleanup(self.server.epub_fixtures.clear)
        page = self.open_reader(presentation={'writingDirection': 'vertical', 'readerFontSize': 20})
        for direction in ['vertical', 'horizontal', 'original', 'vertical']:
            with self.subTest(direction=direction):
                page.evaluate('d => setEbookViewerWritingDirection(d)', direction)
                sizes = page.evaluate("""() => Array.from(originalDocument.images, img => {
                    const box = img.getBoundingClientRect()
                    const em = parseFloat(getComputedStyle(img).fontSize)
                    return [box.width / em, box.height / em]
                })""")
                self.assertEqual(len(sizes), 3)
                for width, height in sizes:
                    self.assertAlmostEqual(width, 1, delta=0.05)
                    self.assertAlmostEqual(height, 1, delta=0.05)

    def test_vertical_illustration_leaves_room_for_text_below(self):
        def chapter(name):
            image = ('<figure><img width="245" alt="湖" src="data:image/svg+xml,'
                     '%3Csvg%20xmlns=%27http://www.w3.org/2000/svg%27%20width=%27400%27%20height=%27200%27%3E%3C/svg%3E"/></figure>')
            prose = '<p>' + '遠くの山から湖の上へと霧が流れてきた。' * 20 + '</p>'
            return shell.prepared_chapter(name).replace('</p>', '</p>' + image + prose)

        self.server.epub_fixtures = {'/fixture.epub': shell.make_epub(chapter)}
        self.addCleanup(self.server.epub_fixtures.clear)
        page = self.open_reader(presentation={'writingDirection':'vertical', 'readerFontSize':20})
        for direction in ['vertical', 'horizontal', 'vertical', 'original']:
            page.evaluate('d => setEbookViewerWritingDirection(d)', direction)
            if direction != 'vertical':
                self.assertEqual(page.evaluate("getComputedStyle(originalDocument.querySelector('figure')).float"), 'none')
                continue
            page.evaluate('''() => {
                const d = originalDocument
                const img = d.querySelector('img').getBoundingClientRect()
                const frame = d.defaultView.frameElement.getBoundingClientRect()
                if (getComputedStyle(d.querySelector('figure')).breakInside !== 'avoid')
                    throw Error('Illustration can split across pages')
                if (img.top + frame.top < 0 || img.bottom + frame.top > innerHeight * .4
                    || img.left + frame.left < 0 || img.right + frame.left > innerWidth || img.width < 80)
                    throw Error('Illustration outside the opening page')
                const range = d.createRange()
                range.selectNodeContents(d.querySelector('figure + p'))
                const lines = [...range.getClientRects()].filter(box =>
                    box.left < img.right && box.right > img.left && box.top + frame.top < innerHeight)
                if (!lines.length || lines.some(box => box.top < img.bottom + 8))
                    throw Error('Missing or overlapping text under illustration')
            }''')

    def test_vertical_illustration_avoids_short_lines_and_publisher_layouts(self):
        def chapter(name):
            img = ('<img width="245" alt="湖" src="data:image/svg+xml,'
                   '%3Csvg%20xmlns=%27http://www.w3.org/2000/svg%27%20width=%27400%27%20height=%27200%27%3E%3C/svg%3E"/>')
            figure = '<figure>' + img + '</figure>'
            prose = '遠くの山から湖の上へと霧が流れてきた。' * 4
            cases = (figure.replace('<figure>', '<figure style="margin:0 0 0 30px">')
                     + '<p style="font-size:64px!important;line-height:76px!important">' + prose + '</p>'
                     + figure + '<p style="letter-spacing:42px">' + prose + '</p>'
                     + figure + '<p style="text-indent:60%">' + prose + '</p>'
                     + figure + '<p style="clear:both">' + prose + '</p>'
                     + figure + '<p style="max-inline-size:8em">' + prose + '</p>'
                     + figure + '<h2>第二章</h2>'
                     + '<figure>' + img + '<figcaption>朝の湖</figcaption></figure><p>' + prose + '</p>')
            return shell.prepared_chapter(name).replace('</p>', '</p>' + cases)

        self.server.epub_fixtures = {'/fixture.epub': shell.make_epub(chapter)}
        self.addCleanup(self.server.epub_fixtures.clear)
        page = self.open_reader(presentation={'writingDirection': 'vertical', 'readerFontSize': 20})
        self.assertEqual(page.evaluate("""() => Array.from(originalDocument.querySelectorAll('figure'),
            figure => getComputedStyle(figure).float)"""), ['none'] * 7)
        # Two lines at 76px plus a 30px gap must fit beside the first image.
        fitted, regular = page.evaluate("""() => Array.from(originalDocument.querySelectorAll('figure img'),
            image => image.getBoundingClientRect().width).slice(0, 2)""")
        self.assertGreater(fitted, 100)
        self.assertLessEqual(fitted + 30 + 2 * 76, 2 * regular + 1)
        # A previous float overrides the publisher margin. Repeating the
        # same large-type layout must use the restored margin on its first pass.
        page.evaluate("""() => {
            const p = originalDocument.querySelector('figure + p')
            p.dataset.largeStyle = p.style.cssText
            p.style.cssText = 'font-size:20px!important'
        }""")
        page.set_viewport_size({'width': 390, 'height': 900})
        wait_for_reader(page, """getComputedStyle(originalDocument.querySelector('figure')).float === 'left'""")
        page.evaluate("""() => {
            const p = originalDocument.querySelector('figure + p')
            p.style.cssText = p.dataset.largeStyle
        }""")
        page.set_viewport_size({'width': 390, 'height': 844})
        wait_for_reader(page, """getComputedStyle(originalDocument.querySelector('figure')).float === 'none'""")
        restored = page.evaluate("originalDocument.querySelector('figure img').getBoundingClientRect().width")
        self.assertAlmostEqual(restored, fitted, delta=1)

    def test_duplicate_open_cannot_desynchronize_the_live_direction(self):
        page = self.open_reader(presentation={'writingDirection': 'horizontal'})
        page.evaluate('setEbookViewerWritingDirection("horizontal")')
        page.evaluate('''loadEBook({url:location.origin+"/fixture.epub", layoutMode:"paginated",
            readerPresentationState:{writingDirection:"vertical"}})''')
        self.assertTrue(page.evaluate('reader.view.renderer === paginator'))
        page.evaluate('setEbookViewerWritingDirection("vertical")')
        self.assertEqual(page.evaluate('getComputedStyle(originalDocument.body).writingMode'), 'vertical-rl')

    def test_override_reaches_publisher_blocks_and_preserves_horizontal_islands(self):
        def chapter(name):
            return (shell.prepared_chapter(name)
                    .replace('</head>', '<style>#chapter p{writing-mode:vertical-rl !important}</style></head>')
                    .replace('<p>', '<main id="chapter" style="writing-mode:vertical-rl !important"><p>')
                    .replace('</p>', '</p><div data-mnb-horizontal-writing-island="true" '
                                     'style="writing-mode:horizontal-tb">ABC</div></main>'))

        self.server.epub_fixtures = {'/fixture.epub': shell.make_epub(chapter)}
        self.addCleanup(self.server.epub_fixtures.clear)
        page = self.open_reader(presentation={'writingDirection': 'horizontal'})
        self.assertEqual(page.evaluate('originalDocument.contentType'), 'application/xhtml+xml')
        for preference, expected in [('horizontal', 'horizontal-tb'), ('vertical', 'vertical-rl'),
                                     ('horizontal', 'horizontal-tb'), ('original', 'vertical-rl')]:
            page.evaluate('value => setEbookViewerWritingDirection(value)', preference)
            self.assertEqual(page.evaluate('''() => ['main','p','m-t','main div'].map(selector =>
                getComputedStyle(originalDocument.querySelector(selector)).writingMode)'''),
                [expected, expected, expected, 'horizontal-tb'])
        self.assertEqual(page.evaluate('''originalDocument.querySelector('main').style
            .getPropertyPriority('writing-mode')'''), 'important')

    def test_direction_fallback_respects_chapter_stylesheets(self):
        for mode in ['horizontal-tb', 'vertical-lr', None]:
            with self.subTest(mode=mode):
                def chapter(name):
                    text, metadata = prepared_segment(name, '山の向こうから朝日が差し込む。')
                    source = 'vertical-rl' if name == 'one' else mode
                    css = f'html,body{{writing-mode:{source}}}' if source else ''
                    return f'''<html xmlns="http://www.w3.org/1999/xhtml" lang="ja">
                        <head><title>{name}</title><style>{css}</style></head>
                        <body data-is-ebook="true"><p>{text}</p>{metadata}</body></html>'''

                self.server.epub_fixtures = {'/fixture.epub': shell.make_epub(chapter)}
                self.addCleanup(self.server.epub_fixtures.clear)
                page = self.open_reader(presentation={'writingDirection': 'horizontal'})
                page.evaluate('paginator.goTo({index:1,anchor:0})')
                for preference, expected in [('horizontal', 'horizontal-tb'), ('original', mode or 'vertical-rl'),
                                             ('vertical', 'vertical-rl'), ('original', mode or 'vertical-rl')]:
                    page.evaluate('value => setEbookViewerWritingDirection(value)', preference)
                    actual = page.evaluate("""() => {
                        const doc = paginator.getContents()[0].doc
                        return [getComputedStyle(doc.querySelector('p')).writingMode,
                            doc.body.dataset.mnbFoliateWritingMode]
                    }""")
                    self.assertEqual(actual, [expected, expected])

    def test_rotation_after_a_page_turn_keeps_the_reading_position(self):
        def chapter(name):
            first, metadata = prepared_segment(name, '湖の上に朝日が昇った。')
            text = ''.join(f'<p>第{i}段　湖の上に朝日が昇り、風に吹かれた小舟が岸へ近づいてきた。</p>'
                           for i in range(100))
            return f'''<html xmlns="http://www.w3.org/1999/xhtml" lang="ja">
                <head><title>{name}</title></head><body data-is-ebook="true"><p>{first}</p>{text}{metadata}</body></html>'''

        self.server.epub_fixtures = {'/fixture.epub': shell.make_epub(chapter)}
        self.addCleanup(self.server.epub_fixtures.clear)
        for direction in ['vertical', 'horizontal']:
            with self.subTest(direction=direction):
                page = self.open_reader(presentation={'writingDirection': direction, 'readerFontSize': 20})
                page.evaluate("""async () => {
                    for (let i = 0; i < 4; i++) await paginator.next(undefined, {bypassPostTurnDuplicateSuppression:true})
                    await new Promise(requestAnimationFrame)
                    const doc = originalDocument
                    const frame = doc.defaultView.frameElement
                    const area = paginatorRoots.get(paginator).querySelector('#container').getBoundingClientRect()
                    const box = frame.getBoundingClientRect()
                    const hit = doc.caretRangeFromPoint(area.x + area.width / 2 - box.x, area.y + area.height / 2 - box.y)
                    window.passage = hit.startContainer.parentElement.closest('p')
                    window.passageVisible = () => {
                        const bounds = frame.getBoundingClientRect()
                        const range = doc.createRange()
                        range.selectNodeContents(passage)
                        return [...range.getClientRects()].some(rect =>
                            rect.right + bounds.x > 28 && rect.left + bounds.x < innerWidth - 28
                            && rect.bottom + bounds.y > 38 && rect.top + bounds.y < innerHeight - 38)
                    }
                }""")
                before = page.evaluate('paginator.pageMetrics()')
                self.assertEqual(before['page'], 5)
                self.assertTrue(page.evaluate('passageVisible()'))
                for width, height in [(844, 390), (390, 844)]:
                    page.set_viewport_size({'width': width, 'height': height})
                    wait_for_reader(page, '''parseFloat(originalDocument.documentElement.style.width)
                        === paginatorRoots.get(paginator).querySelector('#container').clientWidth''')
                    wait_for_reader(page, 'passageVisible()')
                    page.evaluate('new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(resolve)))')
                    self.assertTrue(page.evaluate('passageVisible()'))
                self.assertEqual(page.evaluate('paginator.pageMetrics()')['page'], before['page'])

    def test_book_writing_direction_preserves_cover_insets(self):
        def chapter(name):
            return '''<html xmlns="http://www.w3.org/1999/xhtml"><head><title>Cover</title></head>
                <body data-is-ebook="true"><div data-mnb-reader-content-root="">
                <img width="1200" alt="Cover" src="data:image/svg+xml,%3Csvg%20xmlns='http://www.w3.org/2000/svg'%20width='1200'%20height='700'%3E%3C/svg%3E"/>
                </div></body></html>'''

        self.server.epub_fixtures = {'/fixture.epub': shell.make_epub(chapter)}
        self.addCleanup(self.server.epub_fixtures.clear)
        page = self.open_reader(presentation={'writingDirection': 'vertical'})
        for direction in ('vertical', 'horizontal', 'original'):
            page.evaluate('d => setEbookViewerWritingDirection(d)', direction)
            mode, left, right, top, bottom = page.evaluate("""() => {
                const doc = originalDocument
                const box = doc.body.getBoundingClientRect()
                const img = doc.querySelector('img').getBoundingClientRect()
                return [getComputedStyle(doc.body).writingMode, img.left - box.left,
                    box.right - img.right, img.top - box.top, box.bottom - img.bottom]
            }""")
            self.assertEqual(mode, 'horizontal-tb')
            self.assertGreater(left, 0)
            self.assertAlmostEqual(left, right, delta=2)
            self.assertAlmostEqual(top, bottom, delta=2)
