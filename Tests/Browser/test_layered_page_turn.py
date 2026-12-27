"""Real Foliate sheets in the viewer; uses the maintained native-sidecar fixture.

Run with python3 -m unittest discover -s Tests/Browser -p test_layered_page_turn.py.
Set PAGE_TURN_BROWSER=webkit for desktop WebKit coverage.
Use Python Playwright 1.62 or newer with its matching browser installation.
"""
from functools import partial
from threading import Thread
import json
import os
import unittest
from playwright.sync_api import sync_playwright
import test_book_endcap_shell as shell
from browser_wait import wait_for_reader


class LayeredPageTurnTests(unittest.TestCase):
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

    def open_reader(self, rtl=False, presentation=None, layout='paginated', page_turn=None):
        page = self.new_reader_page()
        page.set_default_timeout(15000)
        if presentation is not None:
            page.add_init_script('globalThis.__manabiReaderPresentationState=' + json.dumps(presentation))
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
        options = {'layoutMode': layout}
        if page_turn is not None:
            options['pageTurnStyle'] = page_turn
        page.evaluate('options => loadEBook({url:location.origin+"/fixture.epub", ...options})', options)
        wait_for_reader(page, 'globalThis.reader?.view?.renderer?.getContents?.().length > 0 && reader.bookEndcap')
        page.evaluate('loadLastPosition({})')
        page.locator('#loading-indicator').wait_for(state='hidden', timeout=15000)
        wait_for_reader(page, 'reader.initialDisplaySettled')
        page.evaluate("""rtl => {
            window.paginator = reader.view.renderer;
            window.originalDocument = paginator.getContents()[0].doc;
            window.relocations = []; window.commits = []; window.pageTurnErrors = [];
            paginator.addEventListener('pageturnerror', e => pageTurnErrors.push(String(e.detail)));
            paginator.addEventListener('relocate', e => relocations.push({index:e.detail.index,reason:e.detail.reason}));
            paginator.addEventListener('document-committed', e => commits.push(e.detail.index));
            if (rtl) paginator.bookDir = 'rtl';
            window.pointer = (type, x, y=100) => paginator.dispatchEvent(new PointerEvent(type, {
                pointerId: 1, pointerType:'touch', isPrimary:true, button:0,
                clientX:x,clientY:y,bubbles:true,cancelable:true
            }));
        }""", rtl)
        return page

    def prepare(self, page, direction=1):
        page.evaluate('setEbookViewerPageTurnStyle("slide")')
        page.evaluate('async direction => { window.turn = await paginator.preparePageTurn(direction); return !!turn; }', direction)
        self.assertTrue(page.evaluate('!!turn'))

    def open_multipage_reader(self, *args, **kwargs):
        # Paginate the complete fixture on initial load. Appending a paragraph
        # after layout leaves the typography signature unchanged, and WebKit
        # needs a column break for the second Foliate page.
        def chapter(name):
            return shell.prepared_chapter(name).replace(
                '</body>', '<p style="break-before:column"><m-t>Page 2</m-t></p></body>')

        self.server.epub_fixtures = {'/fixture.epub': shell.make_epub(chapter)}
        self.addCleanup(self.server.epub_fixtures.clear)
        page = self.open_reader(*args, **kwargs)
        metrics = page.evaluate('paginator.pageMetrics()')
        self.assertGreaterEqual(metrics['pages'], 4, f'Expected multipage section 0, got {metrics}')
        return page

    def set_inset_reader_layout(self, page):
        # Model a stable inset text viewport without enabling the retired JS
        # chrome-inset bridge. Relocation must not reset this fixture layout.
        page.add_style_tag(content="""
            body { --mnb-reader-stage-top-inset: 59px !important;
                --mnb-toolbar-bottom-offset: 34px !important; }
            #reader-stage { top: 59px !important; }
        """)
        page.evaluate('new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(resolve)))')

    def test_native_corner_radii_inherit_into_swipe_sheets(self):
        for rtl in [False, True]:
            with self.subTest(rtl=rtl):
                page = self.open_multipage_reader(rtl)
                page.evaluate('setEbookViewerPageTurnStyle("slide")')
                self.prepare(page)
                page.evaluate('turn.update(.4)')

                def corners():
                    return page.evaluate("""() => {
                        const root = paginatorRoots.get(paginator);
                        return [paginator, root.querySelector('#top:not(.mnb-slide-sheet)'),
                            root.querySelector('.mnb-slide-sheet'), ...root.querySelectorAll('.mnb-slide-paper, .mnb-slide-shade')]
                            .map(node => {
                                const style = getComputedStyle(node);
                                return [style.borderTopLeftRadius, style.borderTopRightRadius,
                                    style.borderBottomRightRadius, style.borderBottomLeftRadius];
                            });
                    }""")

                # Older iOS and Mac do not supply native radii at any viewport size.
                self.assertEqual(corners(), [['0px'] * 4] * 7)
                for value, expected in [
                    ('61px 47px 29px 0px', ['61px', '47px', '29px', '0px']),
                    ('0px', ['0px'] * 4),
                    ('32px 12px 0px 8px', ['32px', '12px', '0px', '8px']),
                ]:
                    page.evaluate("value => document.documentElement.style.setProperty('--reader-page-radius', value)", value)
                    actual = corners()
                    self.assertEqual(len(actual), 7)
                    self.assertEqual(actual, [expected] * 7)
                # Reused preview surfaces inherit the latest geometry too.
                page.evaluate("window.preparedSlideSheet = paginatorRoots.get(paginator).querySelector('.mnb-slide-sheet'); turn.cancel()")
                self.prepare(page)
                self.assertTrue(page.evaluate("paginatorRoots.get(paginator).querySelector('.mnb-slide-sheet') === preparedSlideSheet"))
                self.assertEqual(corners(), [['32px', '12px', '0px', '8px']] * 7)
                page.evaluate("document.documentElement.style.removeProperty('--reader-page-radius')")
                self.assertEqual(corners(), [['0px'] * 4] * 7)
                page.set_viewport_size({'width': 844, 'height': 390})
                wait_for_reader(page, '!paginator.hasAttribute("data-turn-progress")')
                self.assertEqual(page.evaluate('getComputedStyle(paginator).borderTopLeftRadius'), '0px')
                page.set_viewport_size({'width': 390, 'height': 844})
                self.assertEqual(page.evaluate('getComputedStyle(paginator).borderTopLeftRadius'), '0px')

    def test_slide_paper_fills_window_without_reflowing_safe_text(self):
        for rtl in [False, True]:
            with self.subTest(rtl=rtl):
                page = self.open_multipage_reader(rtl, presentation={'colorScheme': 'dark'} if rtl else None, page_turn='instant')
                self.set_inset_reader_layout(page)
                # Wait for the resize observer to expand both columns before
                # comparing the inset layout with and without slide animation.
                page.evaluate('paginator.render()')
                wait_for_reader(page, '''paginator.getContents()[0].iframe.getBoundingClientRect().width
                    >= 2 * paginatorRoots.get(paginator).querySelector('#container').clientWidth - 1''')
                page.evaluate("""async () => {
                    window.sampleFrameLayout = iframe => {
                        const doc = iframe.contentDocument;
                        const text = doc.querySelector('m-t').firstChild;
                        const range = doc.createRange(); range.setStart(text,0); range.setEnd(text,1);
                        const glyph = range.getBoundingClientRect(), frame = iframe.getBoundingClientRect();
                        return [frame.x,frame.y,frame.width,frame.height,
                            frame.x+glyph.x,frame.y+glyph.y,glyph.width,glyph.height];
                    };
                    window.sampleTextLayout = () => sampleFrameLayout(paginator.getContents()[0].iframe);
                    window.beforeSlideLayout = sampleTextLayout();
                    setEbookViewerPageTurnStyle('slide');
                    await new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(resolve)));
                }""")
                before = page.evaluate('beforeSlideLayout')
                paper_color = page.evaluate('getComputedStyle(paginatorRoots.get(paginator).querySelector(".mnb-slide-paper")).backgroundColor')
                self.assertGreater(before[1], 59, 'Text remains below native chrome and the top gutter')
                self.assertEqual(page.evaluate('sampleTextLayout()'), before)
                self.prepare(page)
                for progress in [0, .25, .5, .75, 1]:
                    result = page.evaluate("""progress => {
                        turn.update(progress);
                        const root = paginatorRoots.get(paginator);
                        const layers = [...root.querySelectorAll('.mnb-slide-paper, .mnb-slide-shade')]
                            .map(node => {
                                const rect = node.getBoundingClientRect();
                                return {top:rect.top,bottom:rect.bottom,width:rect.width};
                            });
                        return {layers,width:innerWidth,height:innerHeight,
                            paperColors:[...root.querySelectorAll('.mnb-slide-paper')].map(node => getComputedStyle(node).backgroundColor),
                            clipping:[document.getElementById('reader-stage'), reader.view, paginator,
                                root.querySelector('#top:not(.mnb-slide-sheet)')]
                                .map(node => getComputedStyle(node).overflow)};
                    }""", progress)
                    self.assertEqual(len(result['layers']), 4, page.evaluate('({ pageTurnErrors, instant: turn.instant })'))
                    self.assertEqual(result['paperColors'], [paper_color] * 2)
                    self.assertEqual(result['clipping'], ['visible'] * 4)
                    for layer in result['layers']:
                        self.assertAlmostEqual(layer['top'], 0, delta=.5)
                        self.assertAlmostEqual(layer['bottom'], result['height'], delta=.5)
                        self.assertAlmostEqual(layer['width'], result['width'], delta=.5)
                page.evaluate('turn.cancel()')
                self.assertEqual(page.evaluate('sampleTextLayout()'), before)
                self.prepare(page)
                endpoint = page.evaluate("""async () => {
                    turn.update(1);
                    const preview = sampleFrameLayout(paginatorRoots.get(paginator).querySelector('.mnb-slide-sheet iframe'));
                    const moved = await turn.commit({allowBookEndcap:false});
                    await new Promise(requestAnimationFrame);
                    return {preview, committed:sampleTextLayout(), moved};
                }""")
                self.assertTrue(endpoint['moved'])
                self.assertEqual(page.evaluate('getComputedStyle(paginatorRoots.get(paginator).querySelector(".mnb-slide-paper")).backgroundColor'), paper_color)
                for preview, committed in zip(endpoint['preview'], endpoint['committed']):
                    self.assertAlmostEqual(preview, committed, delta=.5, msg='Inset text must not jump on commit')
                page.evaluate('setEbookViewerPageTurnStyle("instant")')
                self.assertEqual(page.evaluate('sampleTextLayout()'), endpoint['committed'])
                self.assertFalse(page.evaluate('reader.view.hasAttribute("data-slide-pages")'))
                self.assertEqual(page.evaluate('getComputedStyle(document.getElementById("reader-stage")).overflow'), 'hidden')

    def test_read_aloud_waits_for_the_visible_page_during_background_snapshot_capture(self):
        page = self.open_multipage_reader(page_turn='slide')
        wait_for_reader(page, 'reader.canRunSilentSnapshotHarvest().ok')
        sample = page.evaluate("""async () => {
            const before = await reader.readAloudPage(originalDocument);
            const peek = paginator.beginSnapshotPeek(2);
            if (!peek.ok) throw Error(peek.reason);
            let resolved = false;
            const read = Promise.resolve(reader.readAloudPage(originalDocument))
                .then(page => { resolved = true; return page; });
            await new Promise(resolve => requestAnimationFrame(resolve));
            const duringPeek = resolved;
            paginator.endSnapshotPeek();
            return { before, duringPeek, after: await read };
        }""")
        self.assertTrue(sample['before']['sentenceIdentifiers'], sample)
        self.assertFalse(sample['duringPeek'], sample)
        self.assertEqual(sample['after'], sample['before'])

    def test_harvest_waits_for_the_actual_read_bar_and_word_fades(self):
        page = self.open_multipage_reader()
        page.evaluate('setEbookViewerPageTurnStyle("slide")')
        wait_for_reader(page, 'reader.canRunSilentSnapshotHarvest().ok')
        samples = page.evaluate("""async () => {
            const body = document.body;
            const marker = document.getElementById('page-read-marker-top');
            body.dataset.pageReadMarkerAxis = 'block';
            body.dataset.pageReadMarkerTransition = 'instant';
            body.dataset.pageReadMarkerRead = 'false';
            void marker.offsetWidth;
            body.dataset.pageReadMarkerTransition = 'animated';
            body.dataset.pageReadMarkerRead = 'true';
            const bar = marker.getAnimations();
            const duringBar = reader.canRunSilentSnapshotHarvest().reason;
            await Promise.all(bar.map(a => a.finished));
            const afterBar = reader.canRunSilentSnapshotHarvest().ok;

            const doc = originalDocument;
            doc.defaultView.CSS.registerProperty({
                name: '--mnb-seg-nav-color', syntax: '<color>', inherits: false, initialValue: 'transparent'
            });
            const word = doc.querySelector('m-m');
            word.style.transition = '--mnb-seg-nav-color 300ms linear';
            word.style.setProperty('--mnb-seg-nav-color', 'transparent');
            void word.offsetWidth;
            word.style.setProperty('--mnb-seg-nav-color', 'green');
            const words = word.getAnimations();
            const duringWord = reader.canRunSilentSnapshotHarvest().reason;
            await Promise.all(words.map(a => a.finished));
            return [bar.length, duringBar, afterBar, words.length, duringWord,
                reader.canRunSilentSnapshotHarvest().ok];
        }""")
        self.assertGreater(samples[0], 0)
        self.assertGreater(samples[3], 0)
        self.assertEqual(samples[1:3], ['paintInFlight', True])
        self.assertEqual(samples[4:], ['paintInFlight', True])

    def test_slide_paper_tracks_production_theme_during_drag_and_cleanup(self):
        page = self.open_reader()
        # Use the same palette stylesheet native injects into the viewer, not
        # a copy of its CSS rules or a guessed browser Canvas color.
        theme_css = shell.ROOT.parent / 'ManabiReaderCore/Sources/ManabiReaderCore/Resources/CSS/manabi_reader.css'
        page.add_style_tag(path=str(theme_css))
        page.evaluate('setEbookViewerPageTurnStyle("slide")')
        for scheme, light, dark, expected in [
            ('light', 'beige', 'black', 'rgb(247, 240, 216)'),
            ('dark', 'beige', 'gray', 'rgb(49, 50, 52)'),
            ('dark', 'beige', 'black', 'rgb(0, 0, 0)'),
            ('light', 'white', 'black', 'rgb(255, 255, 255)'),
        ]:
            with self.subTest(scheme=scheme, light=light, dark=dark):
                self.prepare(page)
                page.evaluate("""({scheme,light,dark}) => {
                    turn.update(.4);
                    Object.assign(document.body.dataset, {
                        mnbColorScheme:scheme, mnbLightTheme:light, mnbDarkTheme:dark,
                    });
                }""", {'scheme': scheme, 'light': light, 'dark': dark})
                colors = page.evaluate("""() => [...paginatorRoots.get(paginator).querySelectorAll('.mnb-slide-paper')]
                    .map(paper => getComputedStyle(paper).backgroundColor)""")
                self.assertEqual(colors, [expected, expected])
                page.evaluate('turn.cancel()')
                self.assertEqual(page.evaluate("getComputedStyle(paginatorRoots.get(paginator).querySelector('.mnb-slide-paper')).backgroundColor"), expected)
        self.prepare(page)
        page.evaluate("Object.assign(document.body.dataset, {mnbColorScheme:'light',mnbLightTheme:'beige'}); turn.update(1)")
        self.assertTrue(page.evaluate('turn.commit({allowBookEndcap:false})'))
        self.assertEqual(page.evaluate("getComputedStyle(paginatorRoots.get(paginator).querySelector('.mnb-slide-paper')).backgroundColor"), 'rgb(247, 240, 216)')

    def test_theme_updates_reach_held_preview_text_and_next_preparation(self):
        page = self.open_multipage_reader(presentation={
            'colorScheme': 'light', 'lightModeTheme': 'white', 'darkModeTheme': 'black',
        })
        theme_css = shell.ROOT.parent / 'ManabiReaderCore/Sources/ManabiReaderCore/Resources/CSS/manabi_reader.css'
        page.add_style_tag(path=str(theme_css))
        page.evaluate("""async css => {
            const install = doc => {
                const style=doc.createElement('style'); style.textContent=css; doc.head.append(style);
                doc.body.classList.add('readability-mode');
            };
            install(originalDocument);
            paginator.addEventListener('pageturnpreviewload', e => install(e.detail.doc));
            // Model the native theme writer's mutations of viewer and live
            // publication only. The preview must synchronize its own paint.
            window.applyFixtureTheme = ({scheme,light,dark}) => {
                for(const doc of [document, originalDocument]) {
                    Object.assign(doc.body.dataset,{mnbColorScheme:scheme,mnbLightTheme:light,mnbDarkTheme:dark});
                    doc.documentElement.style.setProperty('color-scheme',scheme);
                    doc.body.style.setProperty('color-scheme',scheme);
                }
            };
            applyFixtureTheme({scheme:'light',light:'white',dark:'black'});
            await new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(resolve)));
        }""", theme_css.read_text())
        previous_color = 'rgb(0, 0, 0)'
        for scheme, light, dark, color in [
            ('dark', 'white', 'black', 'rgb(217, 217, 217)'),
            ('light', 'beige', 'black', 'rgb(90, 76, 54)'),
            ('dark', 'beige', 'gray', 'rgb(217, 217, 217)'),
            ('light', 'white', 'gray', 'rgb(0, 0, 0)'),
        ]:
            with self.subTest(scheme=scheme, light=light, dark=dark):
                self.prepare(page)
                self.assertEqual(page.evaluate("getComputedStyle(paginatorRoots.get(paginator).querySelector('.mnb-slide-sheet iframe').contentDocument.querySelector('m-t')).color"), previous_color)
                result = page.evaluate("""async theme => {
                    turn.update(.4);
                    applyFixtureTheme(theme);
                    await new Promise(requestAnimationFrame);
                    const root=paginatorRoots.get(paginator), sheet=root.querySelector('.mnb-slide-sheet');
                    const doc=sheet.querySelector('iframe').contentDocument;
                    return {preview:getComputedStyle(doc.querySelector('m-t')).color,
                        live:getComputedStyle(originalDocument.querySelector('m-t')).color,
                        mode:doc.defaultView.getComputedStyle(doc.documentElement).colorScheme,
                        inert:sheet.inert, hidden:sheet.getAttribute('aria-hidden'),
                        index:paginator.displayedIndex, commits:commits.length, relocations:relocations.length};
                }""", {'scheme': scheme, 'light': light, 'dark': dark})
                self.assertEqual(result['preview'], color)
                self.assertEqual(result['live'], color)
                self.assertEqual(result['mode'], scheme)
                self.assertTrue(result['inert'])
                self.assertEqual(result['hidden'], 'true')
                self.assertEqual((result['index'], result['commits'], result['relocations']), (0, 0, 0))
                page.evaluate('turn.cancel()')
                previous_color = color

    def test_trusted_margin_drags_turn_both_directions_without_covering_controls(self):
        for rtl in [False, True]:
            for edge, y in [('top', 12), ('bottom', 832)]:
                with self.subTest(rtl=rtl, edge=edge):
                    page = self.open_reader(rtl)
                    self.set_inset_reader_layout(page)
                    page.evaluate('setEbookViewerPageTurnStyle("slide")')
                    page.evaluate("""() => {
                        window.pointerTrace = [];
                        for (const type of ['pointerdown','pointermove','pointerup','pointercancel','lostpointercapture']) {
                            document.addEventListener(type, event => pointerTrace.push({type,
                                target:event.target?.localName, x:event.clientX, y:event.clientY,
                                pointerId:event.pointerId, captured:event.target?.hasPointerCapture?.(event.pointerId) ?? false,
                            }), true);
                        }
                    }""")
                    for direction, index in [(1, 1), (-1, 0)]:
                        start, end = (60, 340) if rtl == (direction == 1) else (330, 50)
                        hit = page.evaluate("""({x,y}) => {
                            const hit=document.elementFromPoint(x,y);
                            return {reader:hit===reader.view,tag:hit?.localName,id:hit?.id};
                        }""", {'x': start, 'y': y})
                        self.assertTrue(hit['reader'], f'The full-window page margin must receive input: {hit}')
                        page.mouse.move(start, y)
                        page.mouse.down()
                        try:
                            page.mouse.move((start+end)/2, y, steps=3)
                            try:
                                wait_for_reader(page, 'Math.abs(Number(paginator.dataset.turnProgress)) > .2', timeout=3000)
                            except AssertionError as error:
                                state = page.evaluate("""() => ({pageTurnErrors,
                                    index:paginator.displayedIndex, location:paginator.lastLocation && {
                                        index:paginator.lastLocation.index, reason:paginator.lastLocation.reason,
                                        cfi:paginator.lastLocation.cfi,
                                    }, navigationInFlight:paginator.navigationInFlight,
                                    previewActive:paginator.pageTurnPreviewActive,
                                    turnProgress:paginator.dataset.turnProgress ?? null, pointerTrace,
                                })""")
                                raise AssertionError(f'{error}; live page-turn state: {state}') from error
                            page.mouse.move(end, y, steps=3)
                        finally:
                            page.mouse.up()
                        wait_for_reader(page, f'paginator.displayedIndex === {index} && !paginator.pageTurnPreviewActive')
                    self.assertEqual(page.evaluate('commits'), [1, 0])
                    # Native-like chrome remains above the full-window paper.
                    page.evaluate("""() => {
                        const button=document.createElement('button');
                        button.textContent='Fixture chrome';
                        Object.assign(button.style,{position:'fixed',top:'0',left:'145px',width:'100px',height:'26px',zIndex:'50'});
                        button.addEventListener('click',()=>window.fixtureChromeClicks=(window.fixtureChromeClicks??0)+1);
                        document.body.append(button);
                    }""")
                    page.get_by_role('button', name='Fixture chrome', exact=True).click()
                    self.assertEqual(page.evaluate('fixtureChromeClicks'), 1)
                    self.assertEqual(page.evaluate('commits'), [1, 0])

    def test_unclaimed_margin_press_released_on_chrome_does_not_block_next_turn(self):
        page = self.open_reader()
        self.set_inset_reader_layout(page)
        page.evaluate("""() => {
            setEbookViewerPageTurnStyle('slide');
            const button=document.createElement('button');
            button.textContent='Fixture next';
            Object.assign(button.style,{position:'fixed',top:'0',left:'340px',width:'50px',height:'26px',zIndex:'50'});
            window.fixtureNextResult=null;
            button.onclick=()=>{
                fixtureNextResult='pending';
                paginator.next(undefined,{allowBookEndcap:false}).then(result=>fixtureNextResult=result);
            };
            document.body.append(button);
        }""")
        self.assertTrue(page.evaluate('document.elementFromPoint(338,12)===reader.view'))
        page.mouse.move(338, 12)
        page.mouse.down()
        try:
            # Cross into chrome without claiming the eight-pixel drag slop.
            page.mouse.move(342, 12)
        finally:
            page.mouse.up()
        self.assertFalse(page.evaluate('paginator.pageTurnPreviewActive'))
        page.get_by_role('button', name='Fixture next', exact=True).click()
        wait_for_reader(page, 'fixtureNextResult!==null && fixtureNextResult!=="pending"')
        self.assertTrue(page.evaluate('fixtureNextResult===true'), page.evaluate('fixtureNextResult'))
        self.assertEqual(page.evaluate('paginator.displayedIndex'), 1)
        self.assertEqual(page.evaluate('commits'), [1])

    def test_preview_geometry_and_cancel_keep_committed_state(self):
        for rtl in [False, True]:
            with self.subTest(rtl=rtl):
                page = self.open_multipage_reader(rtl)
                self.prepare(page)
                width = page.evaluate('paginator.getBoundingClientRect().width')
                self.assertEqual(page.evaluate("""() => {
                    turn.update(0);
                    return getComputedStyle(paginatorRoots.get(paginator).querySelector('.mnb-slide-sheet')).visibility;
                }"""), 'hidden')
                for progress in [.25, .5, .75]:
                    pose = page.evaluate("""progress => {
                        turn.update(progress);
                        const root = paginatorRoots.get(paginator);
                        const sheet = root.querySelector('.mnb-slide-sheet');
                        const top = root.querySelector('#top:not(.mnb-slide-sheet)');
                        return {current:new DOMMatrix(getComputedStyle(top).transform).m41,
                            neighbor:new DOMMatrix(getComputedStyle(sheet).transform).m41,
                            shade:Number(getComputedStyle(sheet.querySelector('.mnb-slide-shade')).opacity),
                            inert:sheet.inert, index:paginator.displayedIndex,
                            sameDocument:paginator.getContents()[0].doc === originalDocument,
                            relocations:relocations.length, commits:commits.length,
                            frameCount:root.querySelectorAll('iframe').length,
                            sandbox:sheet.querySelector('iframe').getAttribute('sandbox')};
                    }""", progress)
                    sign = 1 if rtl else -1
                    self.assertAlmostEqual(pose['current'], sign * width * progress, delta=.1)
                    self.assertAlmostEqual(pose['neighbor'], -sign * width * .35 * (1-progress), delta=.1)
                    self.assertAlmostEqual(pose['shade'], .35 * (1-progress), delta=.001)
                    self.assertTrue(pose['inert'])
                    self.assertEqual(pose['sandbox'], 'allow-same-origin')
                    self.assertTrue(pose['sameDocument'])
                    self.assertEqual(pose['index'], 0)
                    self.assertEqual(pose['relocations'], 0)
                    self.assertEqual(pose['commits'], 0)
                    self.assertEqual(pose['frameCount'], 2)
                page.evaluate('turn.cancel()')
                self.assertEqual(page.evaluate('paginatorRoots.get(paginator).querySelectorAll("iframe").length'), 2)
                self.assertFalse(page.evaluate('paginator.pageTurnPreviewActive'))
                self.assertEqual(page.evaluate('paginatorRoots.get(paginator).querySelector(".mnb-slide-sheet").style.visibility'), 'hidden')
                self.assertEqual(page.evaluate('relocations.length'), 0)
                self.assertTrue(page.evaluate('paginator.getContents()[0].doc === originalDocument'))

    def test_preview_reuses_one_inert_surface_and_retires_stale_visuals(self):
        page = self.open_multipage_reader()
        self.prepare(page)
        page.evaluate("""() => {
            window.firstPreview = paginatorRoots.get(paginator).querySelector('.mnb-slide-sheet iframe').contentDocument;
            turn.cancel();
        }""")
        self.prepare(page)
        self.assertTrue(page.evaluate('paginatorRoots.get(paginator).querySelector(".mnb-slide-sheet iframe").contentDocument === firstPreview'))
        self.assertEqual(page.evaluate("""async () => {
            document.body.dataset.mnbColorScheme='dark';
            document.documentElement.style.setProperty('color-scheme','dark');
            document.body.style.setProperty('color-scheme','dark');
            await new Promise(requestAnimationFrame);
            return firstPreview.defaultView.getComputedStyle(firstPreview.documentElement).colorScheme;
        }"""), 'dark')
        page.evaluate("""() => {
            turn.cancel();
            originalDocument.body.classList.add('changed-visual-cache');
        }""")
        self.prepare(page)
        self.assertFalse(page.evaluate('paginatorRoots.get(paginator).querySelector(".mnb-slide-sheet iframe").contentDocument === firstPreview'))
        self.assertEqual(page.evaluate('paginatorRoots.get(paginator).querySelectorAll("iframe").length'), 2)
        page.evaluate('turn.cancel(); setEbookViewerPageTurnStyle("instant")')
        self.assertEqual(page.evaluate('paginatorRoots.get(paginator).querySelectorAll("iframe").length'), 1)
        self.assertEqual(page.evaluate('commits.length + relocations.length'), 0)

    def test_cross_chapter_slide_shows_spinner_sheet_without_preloading_neighbor(self):
        for rtl in [False, True]:
            with self.subTest(rtl=rtl):
                page = self.open_reader(rtl)
                width = page.evaluate('paginator.getBoundingClientRect().width')
                page.evaluate("""() => {
                    const section = paginator.sections[1];
                    const originalLoad = section.load.bind(section);
                    window.neighborLoads = 0;
                    window.holdNeighborLoad = false;
                    window.releaseNeighborLoad = null;
                    section.load = async () => {
                        window.neighborLoads++;
                        if (window.holdNeighborLoad) {
                            await new Promise(resolve => { window.releaseNeighborLoad = resolve; });
                        }
                        return await originalLoad();
                    };
                }""")
                self.prepare(page)
                for progress in [.25, .5, .75]:
                    pose = page.evaluate("""progress => {
                        turn.update(progress);
                        const root = paginatorRoots.get(paginator);
                        const sheet = root.querySelector('.mnb-slide-sheet');
                        const top = root.querySelector('#top:not(.mnb-slide-sheet)');
                        return {
                            isChapterLoading: turn.isChapterLoading === true,
                            hasChapterLoadingClass: sheet?.classList.contains('mnb-slide-chapter-loading') === true,
                            hasSpinner: !!sheet?.querySelector('.mnb-slide-chapter-spinner'),
                            bladeCount: sheet?.querySelectorAll('.mnb-slide-ispinner-blade').length ?? 0,
                            current: new DOMMatrix(getComputedStyle(top).transform).m41,
                            neighbor: new DOMMatrix(getComputedStyle(sheet).transform).m41,
                            shade: Number(getComputedStyle(sheet.querySelector('.mnb-slide-shade')).opacity),
                            inert: sheet.inert,
                            frameCount: root.querySelectorAll('iframe').length,
                            neighborLoads: window.neighborLoads,
                            index: paginator.displayedIndex,
                            commits: commits.length,
                            relocations: relocations.length,
                        };
                    }""", progress)
                    sign = 1 if rtl else -1
                    self.assertTrue(pose['isChapterLoading'])
                    self.assertTrue(pose['hasChapterLoadingClass'])
                    self.assertTrue(pose['hasSpinner'])
                    self.assertEqual(pose['bladeCount'], 8)
                    self.assertAlmostEqual(pose['current'], sign * width * progress, delta=.1)
                    self.assertAlmostEqual(pose['neighbor'], -sign * width * .35 * (1 - progress), delta=.1)
                    self.assertAlmostEqual(pose['shade'], .35 * (1 - progress), delta=.001)
                    self.assertTrue(pose['inert'])
                    self.assertEqual(pose['frameCount'], 1)
                    self.assertEqual(pose['neighborLoads'], 0)
                    self.assertEqual((pose['index'], pose['commits'], pose['relocations']), (0, 0, 0))
                page.evaluate('turn.cancel()')
                self.assertEqual(page.evaluate('window.neighborLoads'), 0)
                self.assertFalse(page.evaluate('paginator.pageTurnPreviewActive'))
                self.assertIsNone(page.evaluate('paginatorRoots.get(paginator).querySelector(".mnb-slide-sheet")'))

                page.evaluate('window.holdNeighborLoad = true')
                self.prepare(page)
                # Do not return the promise to Playwright. This test releases
                # the held chapter load only after checking the spinner.
                page.evaluate('window.pendingCommit = turn.commit({allowBookEndcap:false}); void 0')
                wait_for_reader(page, 'typeof window.releaseNeighborLoad === "function"')
                in_flight = page.evaluate("""() => {
                    const sheet = paginatorRoots.get(paginator).querySelector('.mnb-slide-sheet.mnb-slide-chapter-loading');
                    return {
                        covering: paginator.pageTurnPreviewCovering,
                        zIndex: sheet?.style.zIndex ?? null,
                        neighborLoads: window.neighborLoads,
                    };
                }""")
                self.assertEqual(in_flight, {'covering': True, 'zIndex': '3', 'neighborLoads': 1})
                committed = page.evaluate("""async () => {
                    window.releaseNeighborLoad();
                    const moved = await window.pendingCommit;
                    return {
                        moved,
                        index: paginator.displayedIndex,
                        commits,
                        active: paginator.pageTurnPreviewActive,
                        covering: paginator.pageTurnPreviewCovering,
                        sheetExists: !!paginatorRoots.get(paginator).querySelector('.mnb-slide-sheet'),
                        frames: paginatorRoots.get(paginator).querySelectorAll('iframe').length,
                    };
                }""")
                self.assertEqual(committed, {
                    'moved': True, 'index': 1, 'commits': [1],
                    'active': False, 'covering': False, 'sheetExists': False, 'frames': 1,
                })

    def test_incoming_preview_matches_committed_text_geometry(self):
        scenarios = [
            ('application/xhtml+xml', '', None),
            ('text/html', '<!doctype html>', None),
            ('text/html', '', None),
            ('application/xhtml+xml', '', {'readerFontSize': 24, 'readerBoldText': True, 'colorScheme': 'dark'}),
        ]
        for media_type, doctype, presentation in scenarios:
            with self.subTest(media_type=media_type, doctype=doctype, presentation=presentation):
                page = self.open_reader(presentation=presentation)
                page.evaluate("""async ({mediaType,doctype}) => {
                    const section=paginator.sections[0];
                    const src=await section.load();
                    const html=await (await fetch(src)).text();
                    section.unload();
                    const multipage = html.replace('</body>', '<p style="break-before:column"><m-t>Second</m-t></p></body>');
                    window.geometryFixtureURL=URL.createObjectURL(new Blob([
                        doctype+multipage.replace(/<!doctype[^>]*>/i,'')
                    ],{type:mediaType}));
                    section.load=async()=>geometryFixtureURL;
                    section.unload=()=>{};
                    await paginator.goTo({index:1,anchor:()=>0});
                    await paginator.goTo({index:0,anchor:()=>0});
                    commits=[]; relocations=[];
                }""", {'mediaType': media_type, 'doctype': doctype})
                self.prepare(page)
                result = page.evaluate("""async () => {
                    const root=paginatorRoots.get(paginator);
                    const measure=iframe => {
                        const doc=iframe.contentDocument, text=doc.querySelector('m-t').firstChild;
                        const range=doc.createRange(); range.setStart(text,0); range.setEnd(text,1);
                        const glyph=range.getBoundingClientRect(), frame=iframe.getBoundingClientRect();
                        const style=doc.defaultView.getComputedStyle(text.parentElement);
                        return {mode:doc.compatMode,x:frame.x+glyph.x,y:frame.y+glyph.y,
                            width:glyph.width,height:glyph.height,
                            font:style.font,lineHeight:style.lineHeight};
                    };
                    turn.update(1);
                    await new Promise(requestAnimationFrame);
                    const preview=measure(root.querySelector('.mnb-slide-sheet iframe'));
                    const moved=await turn.commit({allowBookEndcap:false});
                    await new Promise(requestAnimationFrame);
                    const committed=measure(paginator.getContents()[0].iframe);
                    return {preview,committed,moved};
                }""")
                page.evaluate('paginator.destroy(); URL.revokeObjectURL(geometryFixtureURL)')
                self.assertTrue(result['moved'])
                self.assertEqual(result['preview']['mode'], result['committed']['mode'])
                for key in ['x', 'y', 'width', 'height']:
                    self.assertAlmostEqual(result['preview'][key], result['committed'][key], delta=.5,
                                           msg=f'Incoming text must not jump at commit ({key}): {result}')

    def test_preview_scripts_and_inline_handlers_never_execute(self):
        page = self.open_multipage_reader()
        page.evaluate("""() => {
            const doc = paginator.getContents()[0].doc;
            const parsed = new DOMParser().parseFromString(
                '<!doctype html><html><head><script>parent.previewScriptExecuted=true</script></head></html>',
                'text/html'
            );
            doc.head.append(doc.importNode(parsed.querySelector('script'), true));
            doc.body.setAttribute('onload', 'parent.previewHandlerExecuted=true');
        }""")
        self.prepare(page)
        script_count = page.evaluate("""() => {
            const doc = paginatorRoots.get(paginator).querySelector('.mnb-slide-sheet iframe').contentDocument;
            doc.body.dispatchEvent(new Event('load'));
            const count = doc.querySelectorAll('script').length;
            turn.cancel();
            return count;
        }""")
        self.assertEqual(script_count, 0)
        self.assertFalse(page.evaluate('!!window.previewScriptExecuted || !!window.previewHandlerExecuted'))

    def test_source_mutation_during_preparation_is_not_cached_for_the_next_drag(self):
        page = self.open_long_reader()
        result = page.evaluate("""async () => {
            const paginator=view.renderer;
            paginator.setPageTurnStyle('slide');
            const original=paginator.getContents()[0].doc;
            original.body.dataset.slideVisualState='before';
            const root=paginatorRoots.get(paginator);
            const mutation=new MutationObserver(() => {
                if (!root.querySelector('.mnb-slide-sheet iframe')) return;
                mutation.disconnect();
                // The snapshot was imported before its first rendering frame.
                original.body.dataset.slideVisualState='after';
            });
            mutation.observe(root,{childList:true,subtree:true});
            const first=await paginator.preparePageTurn(1);
            const firstDoc=root.querySelector('.mnb-slide-sheet iframe').contentDocument;
            const firstValue=firstDoc.body.dataset.slideVisualState;
            first.cancel();
            const next=await paginator.preparePageTurn(1);
            const nextDoc=root.querySelector('.mnb-slide-sheet iframe').contentDocument;
            const result={firstValue,nextValue:nextDoc.body.dataset.slideVisualState,
                reused:firstDoc===nextDoc,sameDocument:paginator.getContents()[0].doc===original};
            next.cancel();
            return result;
        }""")
        self.assertEqual(result['firstValue'], 'before')
        self.assertEqual(result['nextValue'], 'after')
        self.assertFalse(result['reused'])
        self.assertTrue(result['sameDocument'])

    def test_content_selection_and_link_taps_keep_native_browser_behavior(self):
        page = self.open_reader()
        page.evaluate("""() => {
            setEbookViewerPageTurnStyle('slide');
            const doc = originalDocument;
            const text = doc.createTextNode('Selected text');
            doc.body.append(text);
            const range = doc.createRange(); range.selectNodeContents(text);
            doc.getSelection().addRange(range);
            pointer('pointerdown',350); pointer('pointermove',50); pointer('pointerup',50);
        }""")
        self.assertFalse(page.evaluate('paginator.pageTurnPreviewActive'))
        self.assertEqual(page.evaluate('commits.length'), 0)
        page.evaluate("""() => {
            const doc = originalDocument;
            doc.getSelection().removeAllRanges();
            const link = doc.createElement('a'); link.textContent = 'Fixture link'; link.href = '#fixture';
            Object.assign(link.style, {position:'fixed',left:'50px',top:'100px',zIndex:'99999'});
            link.addEventListener('click', event => { window.fixtureLinkClicks = (window.fixtureLinkClicks ?? 0) + 1; event.preventDefault(); });
            doc.body.append(link);
        }""")
        # A trusted browser click reaches the EPUB's normal link handling.
        document_url = page.evaluate('originalDocument.URL')
        content_frame = next(frame for frame in page.frames if frame.url == document_url)
        content_frame.get_by_text('Fixture link', exact=True).click()
        self.assertEqual(page.evaluate('fixtureLinkClicks'), 1)
        self.assertFalse(page.evaluate('paginator.pageTurnPreviewActive'))
        self.assertEqual(page.evaluate('commits.length'), 0)

    def test_lookup_boundary_turn_with_selection_moves_once_and_keeps_preparation_inert(self):
        page = self.open_reader()
        page.evaluate("""() => {
            setEbookViewerPageTurnStyle('slide');
            window.selectFixtureText = () => {
                const doc=paginator.getContents()[0].doc;
                const range=doc.createRange();
                range.selectNodeContents(doc.querySelector('m-t'));
                doc.getSelection().removeAllRanges();
                doc.getSelection().addRange(range);
                return doc.getSelection().toString();
            };
            window.selectedDuringPreparation=[];
            paginator.addEventListener('pageturnpreviewstart', () => {
                selectedDuringPreparation.push(paginator.getContents()[0].doc.getSelection().toString());
            });
        }""")
        for direction, index in [('next', 1), ('previous', 0)]:
            with self.subTest(direction=direction):
                selected = page.evaluate('selectFixtureText()')
                self.assertTrue(selected)
                result = page.evaluate("""async direction => {
                    commits=[]; relocations=[]; selectedDuringPreparation=[];
                    const receipt=await reader.performLookupNavigationPageTurn({
                        kind:'word', direction, navigationToken:'selected-boundary-'+direction,
                    });
                    return {receipt,index:paginator.displayedIndex,commits,selectedDuringPreparation,
                        active:paginator.pageTurnPreviewActive};
                }""", direction)
                self.assertTrue(result['receipt']['moved'], result)
                self.assertFalse(result['receipt']['opened'])
                self.assertEqual(result['receipt']['movementDisposition'], 'moved')
                self.assertEqual(result['index'], index)
                self.assertEqual(result['commits'], [index])
                self.assertEqual(result['selectedDuringPreparation'], [selected])
                self.assertFalse(result['active'])

    def test_terminal_lookup_boundary_keeps_selection_and_reports_no_movement(self):
        page = self.open_reader()
        result = page.evaluate("""async () => {
            setEbookViewerPageTurnStyle('slide');
            const doc=paginator.getContents()[0].doc;
            const range=doc.createRange(); range.selectNodeContents(doc.querySelector('m-t'));
            doc.getSelection().addRange(range);
            const selected=doc.getSelection().toString();
            const receipt=await reader.performLookupNavigationPageTurn({
                kind:'word', direction:'previous', navigationToken:'selected-terminal',
            });
            return {receipt,selected,after:doc.getSelection().toString(),
                sameDocument:paginator.getContents()[0].doc===doc,
                active:paginator.pageTurnPreviewActive,index:paginator.displayedIndex,commits,relocations};
        }""")
        self.assertTrue(result['selected'])
        self.assertEqual(result['after'], result['selected'])
        self.assertEqual(result['receipt']['movementDisposition'], 'no-move', result)
        self.assertFalse(result['receipt']['moved'])
        self.assertFalse(result['receipt']['opened'])
        self.assertTrue(result['sameDocument'])
        self.assertFalse(result['active'])
        self.assertEqual((result['index'], result['commits'], result['relocations']), (0, [], []))

    def test_large_chapter_uses_one_instant_turn_without_allocating_a_preview(self):
        page = self.open_long_reader()
        result = page.evaluate("""async () => {
            const paginator = view.renderer;
            paginator.setPageTurnStyle('slide');
            const originalDocument = paginator.getContents()[0].doc;
            const beforeMetrics = await paginator.pageMetrics();
            const hidden = originalDocument.createElement('div');
            hidden.hidden = true;
            hidden.innerHTML = '<span></span>'.repeat(21000);
            originalDocument.body.append(hidden);
            const turn = await paginator.preparePageTurn(1);
            const before = {
                instant: turn?.instant === true,
                painted: paginator.hasAttribute('data-turn-progress'),
                frames: paginatorRoots.get(paginator).querySelectorAll('iframe').length,
                sameDocument: paginator.getContents()[0].doc === originalDocument,
            };
            const moved = await turn.commit({allowBookEndcap:false});
            const afterMetrics = await paginator.pageMetrics();
            return {
                before,
                moved,
                beforePage: beforeMetrics.page,
                afterPage: afterMetrics.page,
                sameDocument: paginator.getContents()[0].doc === originalDocument,
                frames: paginatorRoots.get(paginator).querySelectorAll('iframe').length,
            };
        }""")
        self.assertEqual(result['before'], {'instant': True, 'painted': False, 'frames': 1, 'sameDocument': True})
        self.assertTrue(result['moved'])
        self.assertTrue(result['sameDocument'])
        self.assertEqual(result['afterPage'], result['beforePage'] + 1)
        self.assertEqual(result['frames'], 1)

    def test_normal_open_slides_and_saved_instant_uses_the_same_navigation(self):
        for preference, expected in [(None, 'slide'), ('instant', 'instant'), ('invalid', 'slide')]:
            with self.subTest(preference=preference):
                page = self.open_reader(page_turn=preference)
                result = page.evaluate("""async () => {
                    const style = paginator.getAttribute('page-turn');
                    const expanded = reader.view.hasAttribute('data-slide-pages');
                    let previews = 0;
                    paginator.addEventListener('pageturnpreviewstart', () => previews++);
                    const moved = await reader.view.next(undefined, {allowBookEndcap:false});
                    return {style, expanded, previews, moved, commits, index:paginator.displayedIndex};
                }""")
                self.assertTrue(result['moved'])
                self.assertEqual(result['style'], expected)
                self.assertEqual(result['expanded'], expected == 'slide')
                self.assertEqual(result['previews'], int(expected == 'slide'))
                self.assertEqual(result['commits'], [1])
                self.assertEqual(result['index'], 1)

    def test_reduced_motion_page_command_moves_without_preparing_a_preview(self):
        page = self.open_reader()
        page.emulate_media(reduced_motion='reduce')
        result = page.evaluate("""async () => {
            const before = paginator.getAttribute('page-turn');
            let previews = 0;
            paginator.addEventListener('pageturnpreviewstart', () => previews++);
            const options = { allowBookEndcap: false };
            const forward = await reader.view.next(undefined, options);
            const backward = await reader.view.prev(undefined, options);
            return { before, previews, forward, backward, commits, index: paginator.displayedIndex };
        }""")
        self.assertEqual(result, {
            'before': 'slide', 'previews': 0, 'forward': True, 'backward': True,
            'commits': [1, 0], 'index': 0,
        })

    def test_horizontal_wheel_direction_matches_instant_and_slide(self):
        for rtl in [False, True]:
            for style in ['instant', 'slide']:
                for start, target, delta in [(0, 1, -300), (1, 0, 300)]:
                    with self.subTest(rtl=rtl, style=style, start=start):
                        page = self.open_reader(rtl=rtl, page_turn=style)
                        if start:
                            page.evaluate('paginator.goTo({index:1,anchor:()=>0})')
                            wait_for_reader(page, 'paginator.displayedIndex === 1')
                        page.evaluate("""delta => {
                            commits.length = 0;
                            paginator.dispatchEvent(new WheelEvent('wheel', {
                                deltaX: delta, bubbles: true, cancelable: true,
                            }));
                        }""", delta)
                        wait_for_reader(page, f'paginator.displayedIndex === {target}'
                            ' && !paginator.navigationInFlight && !paginator.pageTurnPreviewActive')
                        self.assertEqual(page.evaluate('commits'), [target])

    def test_nested_wheel_uses_physical_scroll_boundaries(self):
        page = self.open_reader(page_turn='slide')
        cases = [
            ('horizontal-tb', 'ltr', '', '', 'x', False),
            ('horizontal-tb', 'rtl', '', '', 'x', True),
            ('vertical-rl', 'ltr', '', '', 'x', True),
            ('vertical-lr', 'rtl', '', '', 'x', False),
            ('vertical-rl', 'rtl', '', '', 'y', True),
            ('horizontal-tb', 'ltr', 'column-reverse', '', 'y', True),
            ('vertical-rl', 'ltr', 'row-reverse', '', 'y', True),
            ('horizontal-tb', 'ltr', 'column', 'wrap-reverse', 'x', True),
        ]
        for writing_mode, direction, flex_direction, flex_wrap, axis, negative_range in cases:
            with self.subTest(writing_mode=writing_mode, direction=direction,
                              flex_direction=flex_direction, flex_wrap=flex_wrap, axis=axis):
                result = page.evaluate("""([writingMode, direction, flexDirection, flexWrap, axis]) => {
                    const doc = paginator.getContents()[0].doc;
                    const scroller = doc.createElement('div');
                    Object.assign(scroller.style, {
                        position: 'absolute', top: '0', left: '0',
                        width: '80px', height: '80px', overflow: 'auto',
                        writingMode, direction, overscrollBehavior: 'auto',
                        display: flexDirection ? 'flex' : 'block',
                    });
                    if (flexDirection) scroller.style.flexDirection = flexDirection;
                    if (flexWrap) scroller.style.flexWrap = flexWrap;
                    const wrapping = flexWrap === 'wrap-reverse';
                    const childCount = wrapping ? 4 : 1;
                    for (let i = 0; i < childCount; i++) {
                        const child = doc.createElement('div');
                        Object.assign(child.style, {
                            width: wrapping ? '60px' : '240px',
                            height: wrapping ? '40px' : '240px', flex: 'none',
                        });
                        scroller.append(child);
                    }
                    doc.body.append(scroller);
                    try {
                        const offset = axis === 'x' ? 'scrollLeft' : 'scrollTop';
                        const wheelAxis = axis === 'x' ? 'deltaX' : 'deltaY';
                        const prevented = [];
                        const endpoints = [];
                        for (const edge of [-1, 1]) {
                            scroller[offset] = edge * 10000;
                            const endpoint = scroller[offset];
                            endpoints.push(endpoint);
                            for (const delta of [-edge, edge]) {
                                scroller[offset] = endpoint;
                                const event = new doc.defaultView.WheelEvent('wheel', {
                                    [wheelAxis]: delta, bubbles: true, cancelable: true,
                                });
                                scroller.firstElementChild.dispatchEvent(event);
                                prevented.push(event.defaultPrevented);
                                if (event.defaultPrevented) {
                                    paginator.setPageTurnStyle('instant');
                                    paginator.setPageTurnStyle('slide');
                                }
                            }
                        }
                        return {endpoints, prevented};
                    } finally { scroller.remove(); }
                }""", [writing_mode, direction, flex_direction, flex_wrap, axis])
                low, high = result['endpoints']
                self.assertLess(low, high, 'Nested fixture must have physical scroll range')
                self.assertEqual(low < 0, negative_range,
                                 f'physical endpoints={result["endpoints"]}')
                self.assertEqual(high == 0, negative_range,
                                 f'physical endpoints={result["endpoints"]}')
                self.assertEqual(result['prevented'], [False, True, False, True],
                                 f'physical endpoints={result["endpoints"]}')

    def test_renderer_capabilities_match_reflowable_and_fixed_layout(self):
        page = self.open_reader()
        self.assertEqual(page.evaluate('paginator.supportedPageTurnStyles'), ['instant', 'slide'])
        self.assertEqual(page.evaluate("""async () => {
            await import('./fixed-layout.js');
            return document.createElement('foliate-fxl').supportedPageTurnStyles;
        }"""), ['instant'])
        self.assertTrue(page.evaluate('nativeMessages.some(x => x.name === "ebookViewerLoaded" && x.payload.pageTurnStyles?.includes("slide"))'))

    def test_scrolled_initial_layout_declines_slide_paint_and_input(self):
        page = self.open_reader(layout='scrolled', page_turn='slide')
        result = page.evaluate("""() => {
            pointer('pointerdown',350); pointer('pointermove',50); pointer('pointerup',50);
            return {styles:paginator.supportedPageTurnStyles,style:paginator.getAttribute('page-turn'),
                expanded:reader.view.hasAttribute('data-slide-pages'),active:paginator.pageTurnPreviewActive,
                touchAction:originalDocument.documentElement.style.touchAction,commits};
        }""")
        self.assertEqual(result['styles'], ['instant'])
        self.assertEqual(result['style'], 'instant')
        self.assertFalse(result['expanded'])
        self.assertFalse(result['active'])
        self.assertEqual(result['touchAction'], '')
        self.assertEqual(result['commits'], [])

    def test_renderer_lifecycle_resets_effective_slide_style(self):
        page = self.open_reader()
        result = page.evaluate("""() => {
            const renderer=document.createElement('foliate-paginator');
            document.body.append(renderer);
            try {
                renderer.open({dir:'ltr',sections:[]});
                renderer.setPageTurnStyle('slide');
                const enabled=renderer.getAttribute('page-turn');
                renderer.open({dir:'ltr',sections:[]});
                const reopened=renderer.getAttribute('page-turn');
                renderer.setPageTurnStyle('instant');
                const instant=renderer.getAttribute('page-turn');
                renderer.setPageTurnStyle('slide');
                renderer.destroy();
                return {enabled,reopened,instant,destroyed:renderer.getAttribute('page-turn')};
            } finally { renderer.destroy(); renderer.remove(); }
        }""")
        self.assertEqual(result, {'enabled':'slide','reopened':'instant','instant':'instant','destroyed':'instant'})

    def test_chapter_commit_uses_existing_document_and_relocation_boundaries(self):
        page = self.open_reader()
        self.prepare(page)
        self.assertTrue(page.evaluate('async () => { turn.update(1); return await turn.commit({allowBookEndcap:false}); }'))
        self.assertEqual(page.evaluate('paginator.displayedIndex'), 1)
        self.assertEqual(page.evaluate('commits'), [1])
        self.assertTrue(page.evaluate('relocations.length > 0 && relocations.every(x => x.index === 1)'))
        self.assertFalse(page.evaluate('paginator.getContents()[0].doc === originalDocument'))
        self.assertEqual(page.evaluate('paginatorRoots.get(paginator).querySelectorAll("iframe").length'), 1)
        self.assertEqual(page.evaluate('nativeMessages.filter(x=>x.name === "markSectionAsRead").length'), 0)
        # The backward sheet covers the current page with the inverse shade.
        page.evaluate('originalDocument = paginator.getContents()[0].doc; relocations=[]; commits=[];')
        self.prepare(page, -1)
        pose = page.evaluate("""() => {
            turn.update(.5); const root=paginatorRoots.get(paginator);
            return {shade:Number(getComputedStyle(root.querySelector('#top:not(.mnb-slide-sheet) > .mnb-slide-shade')).opacity),
                previousOnTop:Number(root.querySelector('.mnb-slide-sheet').style.zIndex)};
        }""")
        self.assertAlmostEqual(pose['shade'], .175, delta=.001)
        self.assertEqual(pose['previousOnTop'], 2)
        page.evaluate('turn.cancel()')
        self.assertEqual(page.evaluate('paginator.displayedIndex'), 1)
        self.assertEqual(page.evaluate('relocations.length'), 0)

    def test_catching_settle_and_reversing_cancels_without_navigation(self):
        page = self.open_reader()
        page.evaluate('setEbookViewerPageTurnStyle("slide"); pointer("pointerdown",350); pointer("pointermove",50);')
        wait_for_reader(page, 'Number(paginator.dataset.turnProgress) > .7')
        page.evaluate("""() => {
            // Catch the admitted settle in the same input task. Polling a narrow
            // animation interval can miss it when a busy WebKit skips frames.
            pointer('pointerup',50);
            const held=Number(paginator.dataset.turnProgress);
            pointer('pointerdown',50);
            pointer('pointermove',50+held*paginator.getBoundingClientRect().width-40);
            pointer('pointerup',50+held*paginator.getBoundingClientRect().width-40);
        }""")
        wait_for_reader(page, '!paginator.hasAttribute("data-turn-progress")')
        self.assertEqual(page.evaluate('paginator.displayedIndex'), 0)
        self.assertEqual(page.evaluate('relocations.length'), 0)
        self.assertEqual(page.evaluate('commits.length'), 0)

    def test_finished_drag_commits_once(self):
        page = self.open_reader()
        page.evaluate('setEbookViewerPageTurnStyle("slide"); pointer("pointerdown",350); pointer("pointermove",50);')
        wait_for_reader(page, 'Number(paginator.dataset.turnProgress) > .7')
        page.evaluate('pointer("pointerup",50)')
        wait_for_reader(page, 'paginator.displayedIndex === 1 && !paginator.pageTurnPreviewActive')
        self.assertEqual(page.evaluate('commits'), [1])
        self.assertEqual(page.evaluate('paginatorRoots.get(paginator).querySelectorAll("iframe").length'), 1)

    def test_cross_chapter_commit_releases_an_unclaimed_outgoing_document_press(self):
        page = self.open_reader()
        result = page.evaluate("""() => {
            setEbookViewerPageTurnStyle('slide');
            const outgoingDoc = paginator.getContents()[0].doc;
            window.outgoingPageDocument = outgoingDoc;
            pointer('pointerdown', 350);
            pointer('pointermove', 50);
            pointer('pointerup', 50);

            // The first drag is settling. A short press on its outgoing
            // document remains unclaimed while the cross-chapter commit swaps
            // that document and removes its listeners.
            const options = {pointerId:2, pointerType:'touch', isPrimary:true, button:0,
                clientX:200, clientY:100, bubbles:true, cancelable:true};
            outgoingDoc.dispatchEvent(new PointerEvent('pointerdown', options));
            const shortMove = new PointerEvent('pointermove', {...options, clientX:202});
            outgoingDoc.dispatchEvent(shortMove);
            return shortMove.defaultPrevented;
        }""")
        self.assertFalse(result, 'The concurrent press should remain subthreshold')
        wait_for_reader(page, 'paginator.displayedIndex === 1 && !paginator.pageTurnPreviewActive'
            ' && !paginator.navigationInFlight && paginator.getContents()[0].doc !== originalDocument')
        second_drag = page.evaluate("""() => {
            outgoingPageDocument.dispatchEvent(new PointerEvent('pointerup', {pointerId:2, bubbles:true}));
            const options = {pointerId:3, pointerType:'touch', isPrimary:true, button:0, clientY:100,
                bubbles:true, cancelable:true};
            paginator.dispatchEvent(new PointerEvent('pointerdown', {...options, clientX:50}));
            const move = new PointerEvent('pointermove', {...options, clientX:350});
            paginator.dispatchEvent(move);
            return {claimed:move.defaultPrevented, scrolled:paginator.scrolled,
                navigationInFlight:paginator.navigationInFlight};
        }""")
        self.assertTrue(second_drag['claimed'], f'Fresh page drag was ignored: {second_drag}')
        page.wait_for_timeout(500)
        second_state = page.evaluate("""() => ({progress:paginator.dataset.turnProgress,
            pageTurnPreviewActive:paginator.pageTurnPreviewActive,
            navigationInFlight:paginator.navigationInFlight, index:paginator.displayedIndex,
            commits, errors:pageTurnErrors})""")
        self.assertGreater(abs(float(second_state['progress'] or 0)), .7,
                           f'Fresh page drag did not retain its preview: {second_state}')
        page.evaluate("""() => {
            paginator.dispatchEvent(new PointerEvent('pointerup', {pointerId:3, clientX:350,
                bubbles:true, cancelable:true}));
        }""")
        wait_for_reader(page, 'paginator.displayedIndex === 0 && !paginator.pageTurnPreviewActive')
        self.assertEqual(page.evaluate('commits'), [1, 0])

    def test_native_pointer_capture_loss_and_cancellation_release_drag(self):
        for interruption in ['lost', 'blur', 'instant']:
            with self.subTest(interruption=interruption):
                page = self.open_reader()
                self.set_inset_reader_layout(page)
                page.evaluate("""() => {
                    setEbookViewerPageTurnStyle('slide');
                    paginator.addEventListener('gotpointercapture', e => window.capturedPointer=e.pointerId);
                }""")
                page.mouse.move(330, 12)
                page.mouse.down()
                try:
                    page.mouse.move(220, 12, steps=3)
                    wait_for_reader(page, 'globalThis.capturedPointer !== undefined && Number(paginator.dataset.turnProgress) > .2')
                    if interruption == 'lost':
                        page.evaluate('paginator.releasePointerCapture(capturedPointer)')
                    elif interruption == 'blur':
                        page.evaluate('dispatchEvent(new Event("blur"))')
                    else:
                        page.evaluate('setEbookViewerPageTurnStyle("instant")')
                    self.assertFalse(page.evaluate('paginator.hasPointerCapture(capturedPointer)'), 'Cancelled drag must release capture')
                    page.mouse.move(200, 12)
                    wait_for_reader(page, '!paginator.pageTurnPreviewActive', timeout=3000)
                finally:
                    page.mouse.up()
                self.assertEqual(page.evaluate('commits'), [])
                page.evaluate('setEbookViewerPageTurnStyle("slide")')
                page.mouse.move(330, 12)
                page.mouse.down()
                try:
                    page.mouse.move(220, 12, steps=3)
                    wait_for_reader(page, 'Number(paginator.dataset.turnProgress) > .2')
                    page.mouse.move(50, 12, steps=3)
                finally:
                    page.mouse.up()
                wait_for_reader(page, 'paginator.displayedIndex === 1 && !paginator.pageTurnPreviewActive')
                self.assertEqual(page.evaluate('commits'), [1])

    def test_trusted_touch_scrolls_wide_chapter_content_without_turning(self):
        if os.environ.get('PAGE_TURN_BROWSER', 'chromium') != 'chromium':
            self.skipTest('Trusted touch injection uses the Chromium input protocol')
        page = self.open_reader(page_turn='slide')
        box = page.evaluate("""() => {
            const doc = paginator.getContents()[0].doc;
            const scroller = doc.createElement('div');
            Object.assign(scroller.style, {position:'fixed', top:'120px', left:'20px',
                width:'280px', height:'80px', overflowX:'auto', direction:'ltr',
                writingMode:'horizontal-tb', zIndex:'10'});
            const wide = doc.createElement('div');
            Object.assign(wide.style, {width:'1200px', height:'60px'});
            scroller.append(wide);
            doc.body.append(scroller);
            window.chapterScroller = scroller;
            window.touchPreviews = 0;
            paginator.addEventListener('pageturnpreviewstart', () => touchPreviews++);
            const rect = scroller.getBoundingClientRect();
            const frame = doc.defaultView.frameElement.getBoundingClientRect();
            return {start:frame.left + rect.right - 15, end:frame.left + rect.left + 15,
                y:frame.top + rect.top + rect.height / 2};
        }""")
        session = page.context.new_cdp_session(page)
        try:
            def send(kind, x):
                points = [] if x is None else [{'x':x, 'y':box['y']}]
                session.send('Input.dispatchTouchEvent', {'type':kind, 'touchPoints':points})
            send('touchStart', box['start'])
            try:
                send('touchMove', box['start'] - 50)
                send('touchMove', box['end'])
            finally:
                send('touchEnd', None)
            wait_for_reader(page, 'chapterScroller.scrollLeft > 0')
            self.assertEqual(page.evaluate('({previews:touchPreviews, index:paginator.displayedIndex, commits})'),
                             {'previews':0, 'index':0, 'commits':[]})
        finally:
            session.detach()

    def test_trusted_touch_drag_in_content_commits_once(self):
        if os.environ.get('PAGE_TURN_BROWSER', 'chromium') != 'chromium':
            self.skipTest('Trusted touch injection uses the Chromium input protocol')
        for y in [12, 400, 832]:
            with self.subTest(y=y):
                page = self.open_reader()
                self.set_inset_reader_layout(page)
                page.evaluate('setEbookViewerPageTurnStyle("slide")')
                session = page.context.new_cdp_session(page)
                try:
                    session.send('Input.dispatchTouchEvent', {'type': 'touchStart', 'touchPoints': [{'x': 330, 'y': y}]})
                    session.send('Input.dispatchTouchEvent', {'type': 'touchMove', 'touchPoints': [{'x': 220, 'y': y}]})
                    wait_for_reader(page, 'Number(paginator.dataset.turnProgress) > .2')
                    session.send('Input.dispatchTouchEvent', {'type': 'touchMove', 'touchPoints': [{'x': 50, 'y': y}]})
                    wait_for_reader(page, 'Number(paginator.dataset.turnProgress) > .65')
                    session.send('Input.dispatchTouchEvent', {'type': 'touchEnd', 'touchPoints': []})
                    wait_for_reader(page, 'paginator.displayedIndex === 1 && !paginator.pageTurnPreviewActive')
                    self.assertEqual(page.evaluate('commits'), [1])
                finally:
                    session.detach()

    def test_trusted_touch_recovers_when_a_previous_release_is_lost_during_native_commit(self):
        if os.environ.get('PAGE_TURN_BROWSER', 'chromium') != 'chromium':
            self.skipTest('Trusted touch injection uses the Chromium input protocol')
        for direction in [-1, 1]:
            with self.subTest(direction=direction):
                page = self.open_long_reader()
                before = page.evaluate("""async () => {
                    window.paginator = view.renderer;
                    await paginator.goTo({index:0, anchor:() => .5});
                    paginator.setPageTurnStyle('slide');
                    window.touchTargets = [];
                    window.dropTouchRelease = false;
                    Object.defineProperty(paginator, 'hasNativeSlideBridge', { value: true });
                    paginator.reportNativeSlideTouchTarget = target => touchTargets.push(target);
                    const chapter = paginator.getContents()[0].doc.defaultView;
                    window.touchRelocations = [];
                    paginator.addEventListener('relocate', event => touchRelocations.push(event.detail));
                    for (const type of ['pointerup', 'pointercancel', 'lostpointercapture']) {
                        chapter.addEventListener(type, event => {
                            if (dropTouchRelease) event.stopImmediatePropagation();
                        }, true);
                    }
                    return paginator.pageMetrics();
                }""")
                session = page.context.new_cdp_session(page)
                start = 195 - direction * 95

                def touch(kind, x=None):
                    points = [] if x is None else [{'x': x, 'y': 400}]
                    session.send('Input.dispatchTouchEvent', {'type': kind, 'touchPoints': points})

                try:
                    touch('touchStart', start)
                    touch('touchMove', start + direction * 70)
                    wait_for_reader(page, 'Math.abs(Number(paginator.dataset.turnProgress)) > .1')
                    page.evaluate('window.finishCommit = paginator.beginNativeSlideCommit(); dropTouchRelease = true')
                    touch('touchEnd')
                    page.evaluate('dropTouchRelease = false')

                    # Each subsequent contact must send its own target before
                    # the old commit completes, including a held drag.
                    for count in range(2, 5):
                        touch('touchStart', start)
                        touch('touchMove', start + direction * 120)
                        wait_for_reader(page, f'touchTargets.length === {count}')
                        touch('touchMove', start + direction * 245)
                        self.assertEqual(page.evaluate('touchTargets.at(-1).allowLeft && touchTargets.at(-1).allowRight'), True)
                        if count < 4:
                            touch('touchEnd')
                    page.evaluate('finishCommit()')
                    wait_for_reader(page, 'Math.abs(Number(paginator.dataset.turnProgress)) > .6')
                    touch('touchEnd')
                    wait_for_reader(page, '!paginator.pageTurnPreviewActive')
                    self.assertEqual(page.evaluate('async () => (await paginator.pageMetrics()).page'), before['page'] - direction)
                    self.assertEqual(page.evaluate('touchRelocations.length'), 1)
                    self.assertEqual(page.evaluate('new Set(touchTargets.map(target => target.startEpochMs)).size'), 4)
                finally:
                    session.detach()

    def test_lost_release_does_not_bias_a_short_reverse_drag_after_native_commit(self):
        if os.environ.get('PAGE_TURN_BROWSER', 'chromium') != 'chromium':
            self.skipTest('Trusted touch injection uses the Chromium input protocol')
        for direction in [-1, 1]:
            with self.subTest(direction=direction):
                page = self.open_long_reader()
                before = page.evaluate("""async () => {
                    window.paginator = view.renderer;
                    await paginator.goTo({index:0, anchor:() => .5});
                    window.messages = [];
                    window.webkit = {messageHandlers: {ebookSlideController: {
                        postMessage: message => messages.push(message)
                    }}};
                    paginator.setPageTurnStyle('slide');
                    window.begins = () => messages.filter(m => m.action === 'begin');
                    const chapter = paginator.getContents()[0].doc.defaultView;
                    for (const type of ['pointerup', 'pointercancel', 'lostpointercapture']) {
                        chapter.addEventListener(type, event => {
                            if (window.dropRelease) event.stopImmediatePropagation();
                        }, true);
                    }
                    return (await paginator.pageMetrics()).page;
                }""")
                session = page.context.new_cdp_session(page)

                def touch(kind, x=None):
                    points = [] if x is None else [{'x': x, 'y': 400}]
                    session.send('Input.dispatchTouchEvent', {'type': kind, 'touchPoints': points})

                try:
                    touch('touchStart', 195)
                    touch('touchMove', 195 - direction * 100)
                    wait_for_reader(page, 'begins().length === 1')
                    page.evaluate('window.finishCommit = paginator.beginNativeSlideCommit(); window.dropRelease = true')
                    touch('touchEnd')
                    page.evaluate('window.dropRelease = false')
                    touch('touchStart', 195)
                    touch('touchMove', 195 + direction * 50)
                    wait_for_reader(page, 'messages.filter(m => m.action === "touchTarget").length === 2')
                    self.assertFalse(page.evaluate('messages.some(m => m.action === "cancel")'))
                    result = page.evaluate('paginator.completeNativeSlideTurn(begins()[0].seq, true)')
                    self.assertTrue(result['moved'])
                    page.evaluate('finishCommit()')
                    wait_for_reader(page, 'begins().length === 2')
                    second = page.evaluate('begins()[1]')
                    self.assertEqual(second['page'], before + direction)
                    self.assertEqual(second['direction'], -direction)
                    self.assertAlmostEqual(second['progress'], 50 / 390, delta=.01)
                    touch('touchEnd')
                    page.evaluate('paginator.completeNativeSlideTurn(begins()[1].seq, false)')
                finally:
                    session.detach()

    def test_trusted_touch_reversal_across_origin_keeps_capture_and_moves_one_page(self):
        if os.environ.get('PAGE_TURN_BROWSER', 'chromium') != 'chromium':
            self.skipTest('Trusted touch injection uses the Chromium input protocol')
        for vertical, direction, vertical_lr in [(False, 'ltr', False), (True, 'rtl', False), (True, 'ltr', True)]:
            with self.subTest(vertical=vertical, direction=direction, vertical_lr=vertical_lr):
                page = self.open_long_reader(vertical, direction=direction, vertical_lr=vertical_lr)
                before = page.evaluate("""async () => {
                    window.paginator=view.renderer;
                    await paginator.goTo({index:0,anchor:()=>.5});
                    paginator.setPageTurnStyle('slide');
                    window.originalDocument=paginator.getContents()[0].doc;
                    window.turnRelocations=[];
                    paginator.addEventListener('relocate',e=>turnRelocations.push(e.detail));
                    originalDocument.addEventListener('gotpointercapture',e=>{
                        window.captureTarget=e.target; window.captureID=e.pointerId;
                    });
                    return await paginator.pageMetrics();
                }""")
                self.assertGreater(before['page'], 1)
                self.assertLess(before['page'], before['pages'] - 2)
                # The publication's spine controls a physical swipe, including vertical-lr.
                start, forward, reverse = (290, 350, 40) if direction == 'rtl' else (100, 40, 350)
                session = page.context.new_cdp_session(page)
                try:
                    session.send('Input.dispatchTouchEvent', {'type': 'touchStart', 'touchPoints': [{'x': start, 'y': 400}]})
                    session.send('Input.dispatchTouchEvent', {'type': 'touchMove', 'touchPoints': [{'x': forward, 'y': 400}]})
                    wait_for_reader(page, 'Number(paginator.dataset.turnProgress) > .1')
                    session.send('Input.dispatchTouchEvent', {'type': 'touchMove', 'touchPoints': [{'x': reverse, 'y': 400}]})
                    wait_for_reader(page, 'Number(paginator.dataset.turnProgress) < -.6')
                    self.assertTrue(page.evaluate('captureTarget.hasPointerCapture(captureID)'))
                    self.assertEqual(page.evaluate('turnRelocations.length'), 0)
                    session.send('Input.dispatchTouchEvent', {'type': 'touchEnd', 'touchPoints': []})
                    wait_for_reader(page, '!paginator.pageTurnPreviewActive')
                    after = page.evaluate("""async () => ({
                        metrics:await paginator.pageMetrics(),
                        sameDocument:paginator.getContents()[0].doc===originalDocument,
                        captured:captureTarget.hasPointerCapture(captureID),
                        relocations:turnRelocations.map(({reason,index})=>({reason,index})),
                    })""")
                    self.assertEqual(len(after['relocations']), 1, after)
                    self.assertEqual(after['metrics']['page'], before['page'] - 1)
                    self.assertTrue(after['sameDocument'])
                    self.assertFalse(after['captured'])
                finally:
                    session.detach()

    def test_reflow_retires_preview(self):
        page = self.open_reader()
        self.prepare(page)
        page.evaluate('turn.update(.6)')
        page.set_viewport_size({'width': 430, 'height': 844})
        wait_for_reader(page, '!paginator.hasAttribute("data-turn-progress")')
        self.assertFalse(page.evaluate('turn.commit()'))
        self.assertEqual(page.evaluate('paginator.displayedIndex'), 0)

    def test_setting_change_retires_preview(self):
        page = self.open_reader()
        self.prepare(page)
        page.evaluate('turn.update(.6); setEbookViewerPageTurnStyle("instant")')
        self.assertFalse(page.evaluate('turn.commit()'))
        self.assertEqual(page.evaluate('paginator.getAttribute("page-turn")'), 'instant')
        self.assertEqual(page.evaluate('paginatorRoots.get(paginator).querySelectorAll("iframe").length'), 1)

    def hold_native_chapter_load(self, page):
        page.evaluate("""() => {
            const section = paginator.sections[1];
            const load = section.load.bind(section);
            const unload = section.unload.bind(section);
            window.chapterTurn = {loads: 0, unloads: 0, goTos: 0, loaded: false, finish: null};
            section.load = async () => {
                chapterTurn.loads++;
                if (chapterTurn.loads === 1) await new Promise((resolve, reject) => {
                    chapterTurn.release = resolve;
                    chapterTurn.fail = () => reject(new Error('Prepared chapter failed'));
                });
                const src = await load();
                chapterTurn.loaded = true;
                return src;
            };
            section.unload = () => { chapterTurn.unloads++; return unload(); };
            paginator.addEventListener('goTo', () => chapterTurn.goTos++);
            window.webkit.messageHandlers.ebookSlideController = {
                postMessage(message) {
                    if (message.action === 'finish') chapterTurn.finish = message;
                },
            };
            setEbookViewerPageTurnStyle('slide');
        }""")

    def test_native_cross_chapter_settle_loads_one_section_until_commit_or_cancellation(self):
        for commit in (True, False):
            with self.subTest(commit=commit):
                page = self.open_reader()
                self.hold_native_chapter_load(page)
                page.evaluate('chapterTurn.pending = paginator.next(); void 0')
                wait_for_reader(page, 'chapterTurn.finish?.commit === true && !!chapterTurn.release')
                self.assertEqual(page.evaluate("""() => ({
                    loads: chapterTurn.loads,
                    goTos: chapterTurn.goTos,
                    index: paginator.displayedIndex,
                    source: paginator.getContents()[0].doc === originalDocument,
                    frames: paginatorRoots.get(paginator).querySelectorAll('iframe').length,
                })"""), {'loads': 1, 'goTos': 0, 'index': 0, 'source': True, 'frames': 1})
                if commit:
                    page.evaluate('chapterTurn.release()')
                    wait_for_reader(page, 'chapterTurn.loaded')
                result = page.evaluate("""async commit => {
                    const receipt = await window.manabiCompleteNativeSlideTurn(chapterTurn.finish.seq, commit);
                    const moved = await chapterTurn.pending;
                    return { moved: !!moved, receipt: receipt.moved, display: paginator.displayedIndex,
                        commits, loads: chapterTurn.loads, goTos: chapterTurn.goTos };
                }""", commit)
                self.assertEqual(result, {
                    'moved': commit, 'receipt': commit, 'display': int(commit),
                    'commits': [1] if commit else [], 'loads': 1, 'goTos': int(commit),
                })
                if commit:
                    self.assertEqual(page.evaluate('chapterTurn.unloads'), 0)
                else:
                    self.assertEqual(page.evaluate('chapterTurn.unloads'), 0)
                    page.evaluate('chapterTurn.release()')
                    wait_for_reader(page, 'chapterTurn.loaded && chapterTurn.unloads === 1')
                    self.assertEqual(page.evaluate('paginator.displayedIndex'), 0)

    def test_native_cross_chapter_preview_falls_back_if_preparation_fails_or_stalls(self):
        for stalled in (False, True):
            with self.subTest(stalled=stalled):
                page = self.open_reader()
                self.hold_native_chapter_load(page)
                page.evaluate('chapterTurn.pending = paginator.next(); void 0')
                wait_for_reader(page, 'chapterTurn.finish?.commit === true && !!chapterTurn.release')
                self.assertGreater(page.evaluate('chapterTurn.finish.seq'), 0)
                page.evaluate("""() => {
                    chapterTurn.receipt = window.manabiCompleteNativeSlideTurn(chapterTurn.finish.seq, true);
                }""")
                wait_for_reader(page, 'chapterTurn.goTos === 1')
                self.assertEqual(page.evaluate('[chapterTurn.loads, paginator.displayedIndex]'), [1, 0])
                if not stalled:
                    page.evaluate('chapterTurn.fail()')
                result = page.evaluate("""async () => {
                    const receipt = await chapterTurn.receipt;
                    return [receipt.moved, !!(await chapterTurn.pending), chapterTurn.loads,
                        chapterTurn.goTos, commits, paginator.displayedIndex];
                }""")
                self.assertEqual(result, [True, True, 2, 1, [1], 1])
                if stalled:
                    page.evaluate('chapterTurn.release()')
                    wait_for_reader(page, 'chapterTurn.unloads === 1')
                self.assertEqual(page.evaluate('paginator.displayedIndex'), 1)

    def test_native_chained_cross_chapter_commit_claims_matching_pending_load(self):
        page = self.open_reader()
        self.hold_native_chapter_load(page)
        admission = page.evaluate("""async () => {
            const request = {seq: -31, sectionIndex: 0, direction: 1};
            const preview = await paginator.preparePageTurn(1);
            const busy = paginator.prepareNativeChapterTurn(request);
            preview.cancel();
            return [busy,
                paginator.prepareNativeChapterTurn({...request, sectionIndex: 1}),
                paginator.prepareNativeChapterTurn({...request, seq: 31}),
                paginator.prepareNativeChapterTurn(request),
                paginator.prepareNativeChapterTurn(request),
                paginator.prepareNativeChapterTurn({...request, seq: -32}),
                paginator.cancelNativeChapterTurn(-32)];
        }""")
        self.assertEqual(admission, [False, False, False, True, True, False, False])
        wait_for_reader(page, '!!chapterTurn.release')
        self.assertEqual(page.evaluate('[chapterTurn.loads, chapterTurn.goTos, paginator.displayedIndex]'), [1, 0, 0])
        page.evaluate("""() => {
            chapterTurn.pending = window.manabiCommitNativeChainedTurn({seq: -31, sectionIndex: 0, direction: 1, kind: 'crossChapter'});
        }""")
        wait_for_reader(page, 'chapterTurn.goTos === 1')
        self.assertEqual(page.evaluate('[chapterTurn.loads, paginator.displayedIndex]'), [1, 0])
        page.evaluate('chapterTurn.release()')
        receipt = page.evaluate('chapterTurn.pending')
        self.assertTrue(receipt['moved'])
        self.assertEqual(receipt['sectionIndex'], 1)
        self.assertEqual(page.evaluate('[chapterTurn.loads, chapterTurn.unloads, commits]'), [1, 0, [1]])

    def test_native_chained_cross_chapter_recovers_after_failed_or_abandoned_preparation(self):
        for mode in ('failed', 'cancelled', 'expired', 'styleChange', 'stalledInFlight', 'directNavigation'):
            with self.subTest(mode=mode):
                page = self.open_reader()
                self.hold_native_chapter_load(page)
                self.assertTrue(page.evaluate('paginator.prepareNativeChapterTurn({seq: -41, sectionIndex: 0, direction: 1})'))
                wait_for_reader(page, '!!chapterTurn.release')
                if mode == 'failed':
                    page.evaluate('chapterTurn.fail()')
                elif mode == 'cancelled':
                    self.assertTrue(page.evaluate('paginator.cancelNativeChapterTurn(-41)'))
                elif mode == 'styleChange':
                    page.evaluate('setEbookViewerPageTurnStyle("instant"); setEbookViewerPageTurnStyle("slide")')
                if mode in ('cancelled', 'expired', 'styleChange'):
                    page.evaluate('chapterTurn.release()')
                    wait_for_reader(page, 'chapterTurn.loaded && chapterTurn.unloads === 1')
                self.assertEqual(page.evaluate('[chapterTurn.loads, chapterTurn.goTos, paginator.displayedIndex]'), [1, 0, 0])
                if mode == 'directNavigation':
                    self.assertTrue(page.evaluate('paginator.goTo({index: 1, anchor: 0})'))
                else:
                    receipt = page.evaluate("window.manabiCommitNativeChainedTurn({seq: -41, sectionIndex: 0, direction: 1, kind: 'crossChapter'})")
                    self.assertTrue(receipt['moved'])
                    self.assertEqual(receipt['sectionIndex'], 1)
                if mode in ('stalledInFlight', 'directNavigation'):
                    page.evaluate('chapterTurn.release()')
                    wait_for_reader(page, 'chapterTurn.unloads === 1')
                self.assertEqual(page.evaluate('[chapterTurn.loads, chapterTurn.goTos, commits, paginator.displayedIndex]'), [2, 1, [1], 1])

    def test_cross_chapter_commit_failure_cleans_up_spinner_sheet(self):
        page = self.open_reader()
        result = page.evaluate("""async () => {
            setEbookViewerPageTurnStyle('slide');
            const section = paginator.sections[1];
            const originalLoad = section.load;
            section.load = async () => { throw new Error('Chapter load failed'); };
            let failedEventReason = null;
            paginator.addEventListener('goToFailed', e => { failedEventReason = e.detail?.reason ?? null; });
            const turn = await paginator.preparePageTurn(1);
            turn.update(1);
            let commitError = null;
            try {
                await turn.commit({allowBookEndcap:false});
            } catch (error) {
                commitError = error?.message ?? String(error);
            } finally {
                section.load = originalLoad;
            }
            const root = paginatorRoots.get(paginator);
            const top = root.querySelector('#top:not(.mnb-slide-sheet)');
            return {
                commitError,
                failedEventReason,
                active: paginator.pageTurnPreviewActive,
                covering: paginator.pageTurnPreviewCovering,
                sheetExists: !!root.querySelector('.mnb-slide-sheet'),
                transform: top.style.transform,
                zIndex: top.style.zIndex,
                index: paginator.displayedIndex,
                frames: root.querySelectorAll('iframe').length,
            };
        }""")
        self.assertEqual(result['commitError'], 'Chapter load failed')
        self.assertEqual(result['failedEventReason'], 'Chapter load failed')
        self.assertFalse(result['active'])
        self.assertFalse(result['covering'])
        self.assertFalse(result['sheetExists'])
        self.assertEqual(result['transform'], '')
        self.assertEqual(result['zIndex'], '')
        self.assertEqual(result['index'], 0)
        self.assertEqual(result['frames'], 1)

    def test_paint_hook_cssom_import_waits_even_when_inline_text_is_unchanged(self):
        page = self.open_reader()
        held_requests = []
        page.route('**/hook-cssom-preview.css', lambda route: held_requests.append(route))
        page.evaluate("""async () => {
            const {preparePageTurnPreviewDocument}=await import('./page-turn-preview.js');
            const frame=document.createElement('iframe');
            frame.sandbox='allow-same-origin'; document.body.append(frame);
            window.cssomPreviewFrame=frame;
            const source=new DOMParser().parseFromString(
                '<!doctype html><html><head><style id="hook-style">:root { --hook-ready: before; }</style></head><body>Page</body></html>',
                'text/html');
            window.cssomPreviewReady=false;
            window.cssomPreviewPreparation=preparePageTurnPreviewDocument(
                frame.contentDocument,source,location.href,()=>frame.isConnected,doc=>{
                    doc.getElementById('hook-style').sheet.insertRule(
                        '@import url("'+location.origin+'/hook-cssom-preview.css");',0);
                }).then(ready=>cssomPreviewReady=ready);
        }""")
        wait_for_reader(page, 'cssomPreviewFrame.contentDocument.querySelector("style")?.sheet?.cssRules[0]?.type === CSSRule.IMPORT_RULE')
        page.evaluate('new Promise(resolve=>requestAnimationFrame(()=>requestAnimationFrame(resolve)))')
        before = page.evaluate('cssomPreviewReady')
        for route in held_requests:
            route.fulfill(status=200, content_type='text/css', body=':root { --import-was-applied: yes; }')
        result = page.evaluate("""async () => {
            const ready=await cssomPreviewPreparation;
            const applied=getComputedStyle(cssomPreviewFrame.contentDocument.documentElement)
                .getPropertyValue('--import-was-applied').trim();
            cssomPreviewFrame.remove();
            return {ready,applied};
        }""")
        self.assertTrue(held_requests)
        self.assertFalse(before, 'A CSSOM import inserted by a paint hook is a new resource despite unchanged textContent')
        self.assertEqual(result, {'ready': True, 'applied': 'yes'})

    def test_retargeted_reader_font_stylesheet_is_not_treated_as_already_loaded(self):
        page = self.open_long_reader()
        held_requests = []
        page.route('**/preview-old-font.css', lambda route: route.fulfill(status=200, content_type='text/css', body='body { color: black; }'))
        page.route('**/preview-new-font.css', lambda route: held_requests.append(route))
        result = page.evaluate("""async () => {
            const paginator = view.renderer;
            const {copyCustomReaderFontStyleToDocument}=await import('/load/viewer-assets/foliate-js/ebook-font-forwarding.js');
            const doc = paginator.getContents()[0].doc;
            const oldLink = doc.createElement('link');
            oldLink.id = 'mnb-custom-fonts-inline';
            oldLink.rel = 'stylesheet';
            oldLink.href = location.origin + '/preview-old-font.css';
            await new Promise((resolve, reject) => {
                oldLink.onload = resolve; oldLink.onerror = reject; doc.head.append(oldLink);
            });
            const source=document.createElement('link');
            source.rel='stylesheet'; source.href=location.origin+'/preview-new-font.css';
            let retargeted=false, hookEntered=false;
            const errors=[];
            paginator.addEventListener('pageturnerror', e => errors.push(e.detail?.message));
            const forward=({detail:{doc}}) => {
                hookEntered=true;
                retargeted=copyCustomReaderFontStyleToDocument(source,doc,'preview-font-test');
            };
            paginator.addEventListener('pageturnpreviewload',forward);
            paginator.setPageTurnStyle('slide');
            try {
                const before = await paginator.pageMetrics();
                window.turn=await paginator.preparePageTurn(1);
                return {retargeted,hookEntered,errors,instant:turn?.instant===true,active:paginator.pageTurnPreviewActive,
                    beforePage:before.page};
            } finally {
                paginator.removeEventListener('pageturnpreviewload',forward);
            }
        }""")
        self.assertTrue(result['retargeted'], result)
        self.assertTrue(held_requests, 'Expected the forwarded replacement stylesheet to request its resource')
        for route in held_requests:
            route.fulfill(status=200, content_type='text/css', body='body { color: red; }')
        self.assertTrue(result['instant'], 'An old link load cannot authorize painting with its new font sheet pending')
        self.assertFalse(result['active'])
        self.assertTrue(page.evaluate('turn.commit({allowBookEndcap:false})'))
        self.assertEqual(page.evaluate('async () => (await view.renderer.pageMetrics()).page'), result['beforePage'] + 1)

    def test_same_section_preview_failure_falls_back_and_isolates_generations(self):
        page = self.open_long_reader()
        result = page.evaluate("""async () => {
            const paginator = view.renderer;
            paginator.setPageTurnStyle('slide');
            const doc = paginator.getContents()[0].doc;
            const originalGetElements = doc.getElementsByTagName.bind(doc);
            const before = await paginator.pageMetrics();
            const errors = [];
            paginator.addEventListener('pageturnerror', e => errors.push(e.detail?.message));
            const failNextElementCount = () => {
                doc.getElementsByTagName = tag => {
                    doc.getElementsByTagName = originalGetElements;
                    if (tag === '*') throw new Error('Same-section preview clone failed');
                    return originalGetElements(tag);
                };
            };
            try {
                failNextElementCount();
                const cancelledTurn = await paginator.preparePageTurn(1);
                const fallbackInstant = cancelledTurn?.instant === true;
                cancelledTurn.cancel();
                const movedAfterCancel = await cancelledTurn.commit({allowBookEndcap:false});

                let replacement;
                paginator.addEventListener('pageturnerror', () => {
                    replacement = paginator.preparePageTurn(1);
                }, { once: true });
                failNextElementCount();
                const obsolete = await paginator.preparePageTurn(1);
                const current = await replacement;
                const movedObsolete = await obsolete.commit({allowBookEndcap:false});
                const movedCurrent = await current.commit({allowBookEndcap:false});
                const after = await paginator.pageMetrics();
                return {
                    fallbackInstant,
                    movedAfterCancel,
                    movedObsolete,
                    movedCurrent,
                    errors,
                    beforePage: before.page,
                    afterPage: after.page,
                    active: paginator.pageTurnPreviewActive,
                };
            } finally {
                doc.getElementsByTagName = originalGetElements;
            }
        }""")
        self.assertTrue(result['fallbackInstant'])
        self.assertFalse(result['movedAfterCancel'])
        self.assertFalse(result['movedObsolete'])
        self.assertTrue(result['movedCurrent'])
        self.assertEqual(result['errors'], ['Same-section preview clone failed', 'Same-section preview clone failed'])
        self.assertEqual(result['afterPage'], result['beforePage'] + 1)
        self.assertFalse(result['active'])

    def test_terminal_turn_releases_preview_without_moving(self):
        page = self.open_reader()
        page.evaluate('paginator.goTo({index:1,anchor:()=>1})')
        page.evaluate('originalDocument=paginator.getContents()[0].doc; commits=[]; relocations=[];')
        self.prepare(page)
        result = page.evaluate("""async () => ({
            moved:await turn.commit({allowBookEndcap:false}),active:paginator.pageTurnPreviewActive,
            sameDocument:paginator.getContents()[0].doc===originalDocument,commits,relocations
        })""")
        self.assertFalse(result['moved'])
        self.assertFalse(result['active'])
        self.assertTrue(result['sameDocument'])
        self.assertEqual(result['commits'], [])
        self.assertEqual(result['relocations'], [])

    def test_blur_during_commit_does_not_report_no_movement(self):
        page = self.open_reader()
        page.evaluate("""() => {
            setEbookViewerPageTurnStyle('slide');
            const metrics=paginator.pageMetrics.bind(paginator);
            let held=false;
            paginator.pageMetrics=async () => {
                if (paginator.navigationInFlight && !held) {
                    held=true;
                    await new Promise(resolve=>window.releaseCommit=resolve);
                }
                return metrics();
            };
            window.commitResult='pending';
            paginator.next(undefined,{allowBookEndcap:false}).then(result=>window.commitResult=result);
        }""")
        wait_for_reader(page, 'typeof window.releaseCommit === "function"')
        page.evaluate('window.dispatchEvent(new Event("blur"))')
        self.assertEqual(page.evaluate('commitResult'), 'pending')
        page.evaluate('releaseCommit()')
        wait_for_reader(page, 'commitResult !== "pending"')
        self.assertTrue(page.evaluate('commitResult'))
        self.assertEqual(page.evaluate('paginator.displayedIndex'), 1)

    def test_japanese_spacing_and_publisher_tate_chu_yoko(self):
        def chapter(name):
            return f'''<html xmlns="http://www.w3.org/1999/xhtml" lang="ja">
                <head><title>{name}</title><style>
                    .tcy {{ -webkit-text-combine: horizontal; text-combine-upright: all }}
                    .panel {{ writing-mode:vertical-rl; display:inline-block }}
                    .tight {{ text-autospace: no-autospace }}
                </style></head>
                <body data-is-ebook="true" style="font-family:Hiragino Sans">
                <p>第<span class="tcy">12</span>回</p>
                <p><span class="panel">第<span class="tcy" id="local">34</span>回</span></p>
                <p id="normal">春AI春</p><p class="tight">春AI春</p>
                <p style="break-before:column">次のページ</p></body></html>'''

        self.server.epub_fixtures = {'/fixture.epub': shell.make_epub(chapter)}
        self.addCleanup(self.server.epub_fixtures.clear)
        page = self.open_reader(presentation={'writingDirection': 'horizontal', 'readerFontSize': 20})
        for direction in ['horizontal', 'vertical', 'horizontal']:
            page.evaluate('mode => setEbookViewerWritingDirection(mode)', direction)
            self.prepare(page)
            page.evaluate("""async vertical => {
                turn.update(.5)
                await new Promise(requestAnimationFrame)
                const sheet = paginatorRoots.get(paginator).querySelector('.mnb-slide-sheet iframe')
                for (const doc of [originalDocument, sheet.contentDocument]) {
                    const pair = doc.querySelector('.tcy')
                    const em = parseFloat(getComputedStyle(pair).fontSize)
                    if (pair.textContent !== '12' || pair.childElementCount !== 0 ||
                        (vertical && Math.abs(pair.getBoundingClientRect().height - em) > 1))
                        throw Error('Publisher tate-chu-yoko was altered')
                    const local = doc.querySelector('#local')
                    if (Math.abs(local.getBoundingClientRect().height - em) > 1)
                        throw Error('Nested vertical text lost its combined digits')
                    if (!CSS.supports('text-autospace: normal')) continue
                    const advance = selector => {
                        const r = doc.createRange()
                        r.selectNodeContents(doc.querySelector(selector))
                        return r.getBoundingClientRect()[vertical ? 'height' : 'width']
                    }
                    const extra = advance('#normal') - advance('.tight')
                    if (Math.abs(extra - (vertical ? 0 : em / 4)) > .25)
                        throw Error('Incorrect mixed-script spacing ' + extra)
                }
                await turn.cancel()
            }""", direction == 'vertical')


    def test_book_writing_direction_reflows_pages_and_restores_each_chapter(self):
        def chapter(name):
            # Native processing can give a chapter both a direction hint and
            # publisher CSS. An override must take precedence over both.
            root_class = 'hltr' if name == 'one' else 'vrtl'
            mode = 'horizontal-tb' if name == 'one' else 'vertical-rl'
            direction = 'horizontal' if name == 'one' else 'vertical'
            body = ''.join(f'<p>第{i}段　山の向こうから朝日が差し込み、湖面が明るく輝き始めた。'
                           '遠くで小鳥の鳴く声が聞こえた。</p>' for i in range(80))
            return f'''<html xmlns="http://www.w3.org/1999/xhtml" lang="ja" class="{root_class}">
                <head><title>{name}</title></head>
                <body data-is-ebook="true" data-mnb-writing-direction="{direction}"
                    data-mnb-foliate-writing-mode="{mode}" style="writing-mode:{mode} !important">
                <h1>湖の朝</h1>
                <figure style="margin:0"><img width="245" alt="湖" src="data:image/svg+xml,%3Csvg%20xmlns='http://www.w3.org/2000/svg'%20width='400'%20height='200'%3E%3C/svg%3E"/></figure>
                {body}</body></html>'''

        self.server.epub_fixtures = {'/fixture.epub': shell.make_epub(chapter)}
        self.addCleanup(self.server.epub_fixtures.clear)
        page = self.open_reader(presentation={'writingDirection': 'vertical', 'readerFontSize': 20})

        def check(mode, index=0):
            state = page.evaluate("""async () => {
                const d = paginator.getContents()[0].doc
                const m = await paginator.pageMetrics()
                return [paginator.displayedIndex, getComputedStyle(d.body).writingMode,
                    d.body.dataset.mnbFoliateWritingMode, paginator.scrolled, m.pages > 4,
                    m.page, paginator.pageTurnDirection]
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
        page.evaluate('paginator.next()')
        self.assertEqual(check('vertical-rl')[0], 2)
        page.evaluate('paginator.next()')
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
        self.prepare(page)
        page.evaluate('turn.update(.4)')
        self.assertTrue(page.evaluate('paginator.pageTurnPreviewActive'))
        page.evaluate('setEbookViewerWritingDirection("vertical")')
        self.assertFalse(page.evaluate('paginator.pageTurnPreviewActive'))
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

    def test_endcap_interactive_card_and_cancel(self):
        page = self.open_reader(page_turn='slide')
        page.evaluate('paginator.goTo({index:1,anchor:1})')
        page.evaluate("""() => {
            window.cap = reader.bookEndcap;
            window.sheet = cap.publication;
            window.inspectTurn = async direction => {
                window.turn = await paginator.preparePageTurn(direction);
                turn.update(.5);
                return [cap.visible, getComputedStyle(cap.element).display,
                    sheet.getBoundingClientRect().x, cap.element.getBoundingClientRect().x];
            };
        }""")
        for direction in (1, -1):
            visible, display, paper, end = page.evaluate('inspectTurn', direction)
            self.assertEqual(visible, direction < 0)
            self.assertEqual(display, 'grid')
            self.assertLess(paper * end, 0)
            self.assertAlmostEqual(abs(paper), 195, delta=2)
            page.evaluate('turn.cancel()')
            self.assertEqual(page.evaluate('cap.visible'), visible)
            self.assertFalse(page.evaluate('!!sheet.style.transform || !!cap.element.style.transform'))
            if direction == 1:
                page.evaluate("""() => {
                    sheet.setAttribute('data-native-slide', '')
                    document.documentElement.style.setProperty('--mnb-reader-stage-top-inset', '16px')
                    window.doc = paginator.getContents()[0].doc
                    window.sign = paginator.pageTurnDirection === 'rtl' ? 1 : -1
                    window.drag = (type, offset) => {
                        const frame = doc.defaultView.frameElement.getBoundingClientRect()
                        doc.body.dispatchEvent(new doc.defaultView.PointerEvent(type, {
                            pointerId:1, pointerType:'touch', isPrimary:true, button:0,
                            clientX:195 + sign * (offset - 120) - frame.left, clientY:120,
                            bubbles:true, cancelable:true
                        }))
                    }
                    drag('pointerdown', 0)
                    drag('pointermove', 70)
                }""")
                wait_for_reader(page, 'cap.element.hasAttribute("data-preview")')
                slide_geometry = page.evaluate("""() => {
                    const backdrop = document.querySelector('#reader-stage > .manabi-endcap-chapter-backdrop');
                    const shade = cap.element.querySelector('.manabi-endcap-shade');
                    const backdropRect = backdrop?.getBoundingClientRect();
                    const sheetRect = sheet.getBoundingClientRect();
                    const shadeRect = shade?.getBoundingClientRect();
                    return {
                        hasBackdrop: !!backdrop,
                        backdropTop: backdropRect?.top ?? 999,
                        backdropBottom: backdropRect?.bottom ?? 0,
                        backdropLeftDelta: backdropRect ? Math.abs(backdropRect.left - sheetRect.left) : 999,
                        backdropZ: backdrop ? Number(getComputedStyle(backdrop).zIndex) : 0,
                        sheetZ: Number(getComputedStyle(sheet).zIndex),
                        endcapZ: Number(getComputedStyle(cap.element).zIndex),
                        endcapOverflow: getComputedStyle(cap.element).overflow,
                        shadeTop: shadeRect?.top ?? 999,
                        shadeBottom: shadeRect?.bottom ?? 0,
                        viewportHeight: window.innerHeight,
                    };
                }""")
                self.assertTrue(slide_geometry['hasBackdrop'])
                self.assertLessEqual(slide_geometry['backdropTop'], 0.5)
                self.assertGreaterEqual(slide_geometry['backdropBottom'], slide_geometry['viewportHeight'] - 0.5)
                self.assertLessEqual(slide_geometry['backdropLeftDelta'], 0.5)
                self.assertGreater(slide_geometry['backdropZ'], slide_geometry['endcapZ'])
                self.assertGreater(slide_geometry['sheetZ'], slide_geometry['backdropZ'])
                self.assertEqual(slide_geometry['endcapOverflow'], 'visible')
                self.assertLessEqual(slide_geometry['shadeTop'], 0.5)
                self.assertGreaterEqual(slide_geometry['shadeBottom'], slide_geometry['viewportHeight'] - 0.5)
                for offset in (125, 240):
                    page.evaluate("x => drag('pointermove', x)", offset)
                    self.assertAlmostEqual(page.evaluate('sign * paginator.currentSlideTopTranslateX'), offset, delta=2)
                page.evaluate("drag('pointerup', 250)")
                wait_for_reader(page, 'cap.visible && !paginator.pageTurnPreviewActive')
                self.assertIsNone(page.evaluate("document.querySelector('#reader-stage > .manabi-endcap-chapter-backdrop')"))
                self.assertEqual(page.evaluate('getComputedStyle(cap.element).overflow'), 'auto')
                self.assertEqual(page.evaluate('getComputedStyle(cap.heading).fontWeight'), '500')
            else:
                page.evaluate("""() => {
                    const sign = paginator.pageTurnDirection === 'rtl' ? -1 : 1;
                    for (const [type, offset] of [['pointerdown',0],['pointermove',240],['pointerup',250]])
                        cap.element.dispatchEvent(new PointerEvent(type, {
                            pointerId:2, pointerType:'touch', isPrimary:true, button:0,
                            clientX:195 + sign * (offset - 120), clientY:120, bubbles:true, cancelable:true
                        }));
                }""")
                wait_for_reader(page, '!cap.visible && !paginator.pageTurnPreviewActive')
        self.assertTrue(page.evaluate('paginator.atEnd()'))
        self.assertEqual(page.evaluate('pageTurnErrors'), [])

    def test_endcap_preview_keeps_ui_type_and_primary_button_paint(self):
        page = self.open_reader(page_turn='slide')
        page.evaluate('paginator.goTo({index:1,anchor:1})')
        preview, awaiting_native, admitted, busy, action_count, ui_family = page.evaluate("""async () => {
            const cap = reader.bookEndcap;
            const probe = document.createElement('span');
            probe.style.fontFamily = 'var(--mnb-ui-font-family)';
            document.body.append(probe);
            document.body.style.fontFamily = '"Times New Roman", serif';
            document.body.style.fontSize = '35px';
            const readStyle = () => {
                const heading = getComputedStyle(cap.heading), button = getComputedStyle(cap.button);
                return [heading.fontFamily, button.fontFamily, heading.fontSize, button.fontSize,
                    button.fontWeight, button.backgroundColor, button.opacity, cap.button.disabled];
            };
            const turn = await paginator.preparePageTurn(1);
            turn.update(.5);
            cap.setReady(false);
            const preview = readStyle();
            await turn.commit();
            cap.setReady(false);
            const awaitingNative = readStyle();
            await cap.activate();
            cap.setReady(true);
            const admitted = readStyle();
            cap.setExternalBusy(true);
            await Promise.all(cap.button.getAnimations().map(animation => animation.finished));
            const busy = readStyle();
            return [preview, awaitingNative, admitted, busy, bookActionRequests.length,
                getComputedStyle(probe).fontFamily];
        }""")
        self.assertEqual(preview[:2], [ui_family, ui_family])
        self.assertGreater(float(preview[2].removesuffix('px')), float(preview[3].removesuffix('px')))
        self.assertLess(float(preview[2].removesuffix('px')), 35)
        self.assertEqual(preview, awaiting_native)
        self.assertEqual(preview[:-1], admitted[:-1])
        self.assertEqual((preview[-2], admitted[-2], busy[-2]), ('1', '1', '0.55'))
        self.assertEqual((preview[-1], admitted[-1], busy[-1]), (True, False, True))
        self.assertEqual(action_count, 0)

    def test_endcap_bridge_tracks_both_turns_and_retires_cancelled_motion(self):
        page = self.open_reader(page_turn='slide')
        page.evaluate('paginator.goTo({index:1,anchor:1})')
        cancelled, forward, reverse, stale_update = page.evaluate("""async () => {
            const motion = [];
            const take = () => motion.splice(0);
            webkit.messageHandlers.ebookSlideController = { postMessage(payload) {
                if (payload.action === 'endcapSlide') motion.push(payload);
            } };
            const cancelledTurn = await paginator.preparePageTurn(1);
            cancelledTurn.update(.6);
            cancelledTurn.update(.6);
            cancelledTurn.update(.2);
            cancelledTurn.cancel();
            const cancelled = take();
            const forwardTurn = await paginator.preparePageTurn(1);
            const staleUpdate = cancelledTurn.update(.7);
            forwardTurn.update(.5);
            await forwardTurn.commit();
            const forward = take();
            // A stale sample from the previous page must not retire the
            // reverse card before this return's controls are available.
            paginator.pageTrackingDidPublish(true);
            const reverseTurn = await paginator.preparePageTurn(-1);
            reverseTurn.update(.5);
            await reverseTurn.commit();
            if (motion.at(-1).phase !== 'moving' || motion.at(-1).progress !== 1)
                throw Error('Last-page controls disappeared before publication');
            paginator.pageTrackingDidPublish(false);
            if (motion.at(-1).phase !== 'moving') throw Error('Unavailable packet retired the card');
            paginator.pageTrackingDidPublish(true);
            paginator.pageTrackingDidPublish(true);
            return [cancelled, forward, take(), staleUpdate];
        }""")
        self.assertFalse(stale_update)
        self.assertEqual([event.get('progress') for event in cancelled], [0, .6, .2, None])
        for events, direction, visible in ((cancelled, 1, False), (forward, 1, True), (reverse, -1, False)):
            self.assertEqual({event['seq'] for event in events}, {events[0]['seq']})
            self.assertEqual({event['direction'] for event in events}, {direction})
            self.assertTrue(all(event['phase'] == 'moving' for event in events[:-1]))
            self.assertEqual(events[-1]['phase'], 'settled')
            self.assertEqual(events[-1]['endcapVisible'], visible)
        self.assertLess(cancelled[0]['seq'], forward[0]['seq'])
        self.assertLess(forward[0]['seq'], reverse[0]['seq'])
        self.assertAlmostEqual(forward[1]['chapterOffsetX'], -195, delta=2)
        self.assertAlmostEqual(reverse[1]['chapterOffsetX'], -195, delta=2)
        self.assertGreater(forward[1]['endcapOffsetX'], 0)
        self.assertGreater(reverse[1]['endcapOffsetX'], 0)

    def test_endcap_backdrop_obscured_insets_themes_and_destroy_cleanup(self):
        page = self.open_reader(page_turn='slide')
        page.evaluate('paginator.goTo({index:1,anchor:1})')
        result = page.evaluate("""async () => {
            const cap = reader.bookEndcap;
            const sheet = cap.publication;
            const motion = [];
            webkit.messageHandlers.ebookSlideController = { postMessage(payload) {
                if (payload.action === 'endcapSlide') motion.push(payload);
            } };

            const inspectTheme = async (attrs, nativeSlide) => {
                for (const key of ['data-mnb-color-scheme', 'data-mnb-light-theme', 'data-mnb-dark-theme'])
                    document.body.removeAttribute(key);
                for (const [k, v] of Object.entries(attrs)) document.body.setAttribute(k, v);
                if (nativeSlide) sheet.setAttribute('data-native-slide', '');
                else sheet.removeAttribute('data-native-slide');
                motion.length = 0;
                const turn = await paginator.preparePageTurn(1);
                turn.update(0.4);
                const backdrop = document.querySelector('#reader-stage > .manabi-endcap-chapter-backdrop');
                const style = backdrop ? getComputedStyle(backdrop) : null;
                const rect = backdrop?.getBoundingClientRect();
                const shadeRect = cap.element.querySelector('.manabi-endcap-shade')?.getBoundingClientRect();
                const info = {
                    bg: style?.backgroundColor ?? null,
                    shadow: style?.boxShadow ?? null,
                    top: rect?.top ?? 999,
                    bottom: rect?.bottom ?? 0,
                    shadeTop: shadeRect?.top ?? 999,
                    shadeBottom: shadeRect?.bottom ?? 0,
                    viewportHeight: window.innerHeight,
                    themeBackground: motion[0]?.themeBackground ?? null,
                };
                turn.cancel();
                return info;
            };

            // 1. obscuredTopInset == 0 / obscuredBottomInset == 0 across themes
            const lightNoNative = await inspectTheme(
                { 'data-mnb-color-scheme': 'light', 'data-mnb-light-theme': 'white' }, false);
            const beigeNative = await inspectTheme(
                { 'data-mnb-color-scheme': 'light', 'data-mnb-light-theme': 'beige' }, true);
            const darkGrayNative = await inspectTheme(
                { 'data-mnb-color-scheme': 'dark', 'data-mnb-dark-theme': 'gray' }, true);
            const darkBlackNative = await inspectTheme(
                { 'data-mnb-color-scheme': 'dark', 'data-mnb-dark-theme': 'black' }, true);

            // 2. obscuredTopInset > 0 & obscuredBottomInset > 0
            document.documentElement.style.setProperty('--mnb-webview-obscured-top-inset', '59px');
            document.documentElement.style.setProperty('--mnb-webview-obscured-bottom-inset', '34px');
            const withObscured = await inspectTheme(
                { 'data-mnb-color-scheme': 'dark', 'data-mnb-dark-theme': 'gray' }, true);
            document.documentElement.style.removeProperty('--mnb-webview-obscured-top-inset');
            document.documentElement.style.removeProperty('--mnb-webview-obscured-bottom-inset');

            // 3. Transparent backgrounds normalize themeBackground to null (never empty string)
            const contentDoc = paginator.getContents()[0]?.doc;
            const bgTargets = [
                document.body,
                document.documentElement,
                contentDoc?.body,
                contentDoc?.documentElement,
            ].filter(Boolean);
            const prevStyles = bgTargets.map(el => [
                el,
                el.style.getPropertyValue('background-color'),
                el.style.getPropertyPriority('background-color'),
                el.style.getPropertyValue('--theme-background-color'),
                el.style.getPropertyPriority('--theme-background-color'),
            ]);
            for (const el of bgTargets) {
                el.style.setProperty('background-color', 'rgba(255, 255, 255, 0)', 'important');
                el.style.setProperty('--theme-background-color', 'transparent', 'important');
            }
            motion.length = 0;
            const transparentTurn = await paginator.preparePageTurn(1);
            const transparentThemeBg = motion[0] ? motion[0].themeBackground : 'missing';
            transparentTurn.cancel();
            for (const [el, val, prio, varVal, varPrio] of prevStyles) {
                if (val) el.style.setProperty('background-color', val, prio);
                else el.style.removeProperty('background-color');
                if (varVal) el.style.setProperty('--theme-background-color', varVal, varPrio);
                else el.style.removeProperty('--theme-background-color');
            }

            // 4. Mid-slide paginator.destroy() cleans up backdrop, shade, and data-endcap-sliding
            const midTurn = await paginator.preparePageTurn(1);
            midTurn.update(0.35);
            const beforeDestroyBackdrop = !!document.querySelector('#reader-stage > .manabi-endcap-chapter-backdrop');
            const beforeDestroySliding = cap.element.hasAttribute('data-endcap-sliding');
            paginator.destroy();
            const afterDestroyBackdrop = !!document.querySelector('#reader-stage > .manabi-endcap-chapter-backdrop');
            const afterDestroyShade = !!cap.element.querySelector('.manabi-endcap-shade');
            const afterDestroySliding = cap.element.hasAttribute('data-endcap-sliding');
            const afterDestroyCard = sheet.classList.contains('manabi-endcap-card');

            return {
                lightNoNative, beigeNative, darkGrayNative, darkBlackNative, withObscured,
                transparentThemeBg,
                beforeDestroyBackdrop, beforeDestroySliding,
                afterDestroyBackdrop, afterDestroyShade, afterDestroySliding, afterDestroyCard,
            };
        }""")
        self.assertAlmostEqual(result['lightNoNative']['top'], 0, delta=0.5)
        self.assertAlmostEqual(result['lightNoNative']['bottom'], result['lightNoNative']['viewportHeight'], delta=0.5)
        self.assertEqual(result['lightNoNative']['bg'], 'rgb(255, 255, 255)')
        self.assertIn('16px', result['lightNoNative']['shadow'])
        self.assertEqual(result['lightNoNative']['themeBackground'], 'rgb(255, 255, 255)')

        self.assertEqual(result['beigeNative']['bg'], 'rgb(247, 240, 216)')
        self.assertIn('0.5px', result['beigeNative']['shadow'])
        self.assertNotIn('16px', result['beigeNative']['shadow'])
        self.assertEqual(result['beigeNative']['themeBackground'], 'rgb(247, 240, 216)')

        self.assertEqual(result['darkGrayNative']['bg'], 'rgb(49, 50, 52)')
        self.assertIn('0.22', result['darkGrayNative']['shadow'])
        self.assertEqual(result['darkGrayNative']['themeBackground'], 'rgb(49, 50, 52)')

        self.assertEqual(result['darkBlackNative']['bg'], 'rgb(0, 0, 0)')
        self.assertIn('0.26', result['darkBlackNative']['shadow'])
        self.assertEqual(result['darkBlackNative']['themeBackground'], 'rgb(0, 0, 0)')

        self.assertAlmostEqual(result['withObscured']['top'], -59, delta=0.5)
        self.assertAlmostEqual(result['withObscured']['bottom'], result['withObscured']['viewportHeight'] + 34, delta=0.5)
        self.assertLessEqual(result['withObscured']['shadeTop'], -58.5)
        self.assertGreaterEqual(result['withObscured']['shadeBottom'], result['withObscured']['viewportHeight'] + 33.5)

        self.assertIsNone(result['transparentThemeBg'])
        self.assertTrue(result['beforeDestroyBackdrop'])
        self.assertTrue(result['beforeDestroySliding'])
        self.assertFalse(result['afterDestroyBackdrop'])
        self.assertFalse(result['afterDestroyShade'])
        self.assertFalse(result['afterDestroySliding'])
        self.assertFalse(result['afterDestroyCard'])

    def test_endcap_resting_and_native_sheet_suppress_backdrop_shadow_and_tap_turns_clean_up(self):
        page = self.open_reader(page_turn='slide')
        page.evaluate('paginator.goTo({index:1,anchor:1})')
        result = page.evaluate("""async () => {
            const cap = reader.bookEndcap;
            const sheet = cap.publication;
            const motion = [];
            webkit.messageHandlers.ebookSlideController = { postMessage(payload) {
                if (payload.action === 'endcapSlide') motion.push(payload);
            } };

            // 1. Verify resting suppression (progress == 0 and 1) and native-sheet suppression across themes.
            document.body.setAttribute('data-mnb-color-scheme', 'dark');
            document.body.setAttribute('data-mnb-dark-theme', 'black');
            sheet.setAttribute('data-native-slide', '');
            const turn = await paginator.preparePageTurn(1);
            const backdrop = document.querySelector('#reader-stage > .manabi-endcap-chapter-backdrop');
            const atZero = {
                resting: backdrop?.hasAttribute('data-resting') ?? false,
                shadow: backdrop ? getComputedStyle(backdrop).boxShadow : null,
            };
            turn.update(0.4);
            const midWithoutNativeSheet = {
                resting: backdrop?.hasAttribute('data-resting') ?? false,
                shadow: backdrop ? getComputedStyle(backdrop).boxShadow : null,
            };
            document.documentElement.dataset.mnbNativeEndcapSheet = '1';
            const midWithNativeSheet = {
                shadow: backdrop ? getComputedStyle(backdrop).boxShadow : null,
            };
            delete document.documentElement.dataset.mnbNativeEndcapSheet;
            turn.update(1);
            const atOne = {
                resting: backdrop?.hasAttribute('data-resting') ?? false,
                shadow: backdrop ? getComputedStyle(backdrop).boxShadow : null,
            };
            turn.cancel();

            // 2. Verify #reader-stage stacking context keeps backdrop below visible #nav-bar (macOS/non-iOS).
            sheet.removeAttribute('data-native-slide');
            const navBar = document.getElementById('nav-bar');
            const stage = document.getElementById('reader-stage');
            const prevNavVis = navBar?.style.visibility ?? '';
            if (navBar) navBar.style.visibility = 'visible';
            const macTurn = await paginator.preparePageTurn(1);
            macTurn.update(0.35);
            const stacking = {
                stageZ: stage ? Number(getComputedStyle(stage).zIndex) : null,
                navBarZ: navBar ? Number(getComputedStyle(navBar).zIndex) : null,
                backdropInStage: Boolean(stage?.querySelector(':scope > .manabi-endcap-chapter-backdrop')),
                navBarSiblingOfStage: navBar?.parentElement === stage?.parentElement,
            };
            macTurn.cancel();
            if (navBar) navBar.style.visibility = prevNavVis;

            // 3. Verify tap turns (next -> End of Book, prev -> last page) clean up cleanly and emit settled.
            motion.length = 0;
            await paginator.next();
            const afterTapNext = {
                endcapVisible: cap.visible,
                hasBackdrop: Boolean(document.querySelector('#reader-stage > .manabi-endcap-chapter-backdrop')),
                hasShade: Boolean(cap.element.querySelector('.manabi-endcap-shade')),
                hasSliding: cap.element.hasAttribute('data-endcap-sliding'),
                lastPhase: motion.at(-1)?.phase ?? null,
                lastVisible: motion.at(-1)?.endcapVisible ?? null,
            };

            motion.length = 0;
            await paginator.prev();
            paginator.pageTrackingDidPublish(true);
            const afterTapPrev = {
                endcapVisible: cap.visible,
                hasBackdrop: Boolean(document.querySelector('#reader-stage > .manabi-endcap-chapter-backdrop')),
                hasShade: Boolean(cap.element.querySelector('.manabi-endcap-shade')),
                hasSliding: cap.element.hasAttribute('data-endcap-sliding'),
                lastPhase: motion.at(-1)?.phase ?? null,
                lastVisible: motion.at(-1)?.endcapVisible ?? null,
            };

            return {
                atZero, midWithoutNativeSheet, midWithNativeSheet, atOne,
                stacking, afterTapNext, afterTapPrev,
            };
        }""")
        self.assertTrue(result['atZero']['resting'])
        self.assertEqual(result['atZero']['shadow'], 'none')
        self.assertFalse(result['midWithoutNativeSheet']['resting'])
        self.assertIn('0.26', result['midWithoutNativeSheet']['shadow'])
        self.assertEqual(result['midWithNativeSheet']['shadow'], 'none')
        self.assertTrue(result['atOne']['resting'])
        self.assertEqual(result['atOne']['shadow'], 'none')

        self.assertEqual(result['stacking']['stageZ'], 1)
        self.assertGreater(result['stacking']['navBarZ'], result['stacking']['stageZ'])
        self.assertTrue(result['stacking']['backdropInStage'])
        self.assertTrue(result['stacking']['navBarSiblingOfStage'])

        self.assertTrue(result['afterTapNext']['endcapVisible'])
        self.assertFalse(result['afterTapNext']['hasBackdrop'])
        self.assertFalse(result['afterTapNext']['hasShade'])
        self.assertFalse(result['afterTapNext']['hasSliding'])
        self.assertEqual(result['afterTapNext']['lastPhase'], 'settled')
        self.assertTrue(result['afterTapNext']['lastVisible'])

        self.assertFalse(result['afterTapPrev']['endcapVisible'])
        self.assertFalse(result['afterTapPrev']['hasBackdrop'])
        self.assertFalse(result['afterTapPrev']['hasShade'])
        self.assertFalse(result['afterTapPrev']['hasSliding'])
        self.assertEqual(result['afterTapPrev']['lastPhase'], 'settled')
        self.assertFalse(result['afterTapPrev']['lastVisible'])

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

    def test_illustrated_page_keeps_lookup_geometry_before_sparse_sample(self):
        def chapter(name):
            words = [f'<m-m id="word{i}"><m-t>空</m-t></m-m>' for i in range(100)]
            art = '<figure style="height:100px;margin:0"><figcaption>白い帆</figcaption></figure>'
            content = '<p>' + ''.join(words[:16]) + '</p>' + art + '<p>' + ''.join(words[16:])
            return shell.prepared_chapter(name).replace('<p>', content)

        self.server.epub_fixtures = {'/fixture.epub': shell.make_epub(chapter)}
        self.addCleanup(self.server.epub_fixtures.clear)
        page = self.open_reader(presentation={'writingDirection': 'horizontal', 'readerFontSize': 20})
        page.evaluate("""() => {
            const doc = originalDocument
            // Image and whitespace can leave samples only in the lower paragraph.
            // Exercise geometry alone, without manufacturing dictionary metadata.
            const sample = doc.getElementById('word25')
            const frame = doc.defaultView.frameElement.getBoundingClientRect()
            const rect = sample.getBoundingClientRect()
            if (!rect.width || rect.bottom + frame.top > innerHeight) throw Error('Sample outside page')
            const saved = doc.elementFromPoint
            try {
                doc.elementFromPoint = () => sample
                const result = reader.visiblePageSegmentResult(doc, null, 'illustration-gap', {
                    includeSegmentMetadata: false, viewportSampleDensity: 'sparse',
                    hydrateStatuses: false, postLookupTargets: false, prepareLookupIndex: false,
                })
                if (!result.visibleSegments.some(item => item.node.id === 'word0'))
                    throw Error('Opening word missing from visible targets')
            } finally {
                doc.elementFromPoint = saved
            }
        }""")

    def test_short_caption_leaves_reading_space_under_its_figure(self):
        def chapter(name):
            art = ('<figure class="mnb-media-wrapper"><img alt="湖" src="data:image/svg+xml,'
                   '%3Csvg%20xmlns=%27http://www.w3.org/2000/svg%27%20width=%27720%27%20height=%27360%27%3E%3C/svg%3E"/>'
                   '<figcaption>朝の光に浮かぶ白い帆</figcaption></figure>')
            prose = '<p>' + '遠くの山から湖の上へと霧が流れてきた。' * 12 + '</p>'
            # EbookHTMLResponseMetadata hides native chapters until pagination.
            bootstrap = '<style id="mnb-paginator-layout-bootstrap">html{display:none!important}</style>'
            return (shell.prepared_chapter(name).replace('</head>', bootstrap + '</head>')
                    .replace('</p>', '</p></div>')
                    .replace('<p>', '<div id="reader-content">' + art + prose + '<p>'))

        self.server.epub_fixtures = {'/fixture.epub': shell.make_epub(chapter)}
        self.addCleanup(self.server.epub_fixtures.clear)
        page = self.open_reader(presentation={'writingDirection': 'vertical', 'readerFontSize': 20})
        for direction in ['vertical', 'horizontal', 'original', 'vertical']:
            page.evaluate('d => setEbookViewerWritingDirection(d)', direction)
            if direction != 'vertical':
                self.assertEqual(page.evaluate("getComputedStyle(originalDocument.querySelector('figure')).float"), 'none')
                self.assertEqual(page.evaluate("getComputedStyle(originalDocument.querySelector('figcaption')).maxHeight"), 'none')
                continue
            page.evaluate("""() => {
                const doc = originalDocument
                const frame = doc.defaultView.frameElement.getBoundingClientRect()
                const box = selector => doc.querySelector(selector).getBoundingClientRect()
                const figure = box('figure'), caption = box('figcaption'), image = box('img')
                if (!caption.width || !image.width || caption.right > image.left + 1 ||
                    caption.left + frame.left < 0 || image.right + frame.left > innerWidth ||
                    figure.bottom + frame.top > innerHeight / 2) throw Error('Caption or art out of place')
                const textSize = parseFloat(getComputedStyle(doc.querySelector('figure + p')).fontSize)
                const captionSize = parseFloat(getComputedStyle(doc.querySelector('figcaption')).fontSize)
                if (captionSize >= textSize || caption.height > image.height + 2 * textSize
                    || Math.abs(image.top + image.bottom - caption.top - caption.bottom) > 4)
                    throw Error('Caption leaves an empty column below the illustration')
                const range = doc.createRange()
                range.selectNodeContents(doc.querySelector('figure + p'))
                const below = [...range.getClientRects()].filter(r => r.left < figure.right && r.right > figure.left
                    && r.top + frame.top < innerHeight)
                if (!below.length || below.some(r => r.top < Math.max(image.bottom, caption.bottom) + 8))
                    throw Error('Text missing or overlapping caption')
            }""")

        page.set_viewport_size({'width': 834, 'height': 1112})
        wait_for_reader(page, """(() => {
            const doc = originalDocument
            const image = doc.querySelector('figure img').getBoundingClientRect()
            const caption = doc.querySelector('figcaption').getBoundingClientRect()
            return image.height > caption.height &&
                Math.abs(image.top + image.bottom - caption.top - caption.bottom) < 4
        })()""")

    def test_caption_ruby_does_not_push_art_past_the_following_paragraph(self):
        def chapter(name):
            art = ('<figure class="mnb-media-wrapper"><img alt="湖" src="data:image/svg+xml,'
                   '%3Csvg%20xmlns=%27http://www.w3.org/2000/svg%27%20width=%27720%27%20height=%27360%27%3E%3C/svg%3E"/>'
                   '<figcaption><m-c><m-s><m-m><ruby>朝<rt>あさ</rt></ruby>の<ruby>光<rt>ひかり</rt></ruby></m-m>に'
                   '<m-m><ruby>浮<rt>う</rt></ruby>かぶ</m-m><m-m><ruby>白<rt>しろ</rt></ruby>い</m-m>'
                   '<m-m><ruby>帆<rt>ほ</rt></ruby></m-m></m-s></m-c></figcaption></figure>')
            # Leave room for one caption column, but not a second ruby lane.
            lead = '<p style="width:90px">桃を一つ、カバンに入れた。まだ空が白み始めたばかりのころ、私は宿を出て湖へ向かった。</p>'
            prose = '<p>向こう岸から白い帆の舟が一隻、朝の光を受けながらゆっくりと近づいてくる。</p>'
            return (shell.prepared_chapter(name).replace('</p>', '</p></div>')
                    .replace('<p>', '<div id="reader-content">' + lead + art + prose * 8 + '<p>'))

        self.server.epub_fixtures = {'/fixture.epub': shell.make_epub(chapter)}
        self.addCleanup(self.server.epub_fixtures.clear)
        page = self.open_reader(presentation={'writingDirection': 'horizontal', 'readerFontSize': 20})
        theme = shell.ROOT.parent / 'ManabiReaderCore/Sources/ManabiReaderCore/Resources/CSS/manabi_reader.css'
        page.set_viewport_size({'width': 375, 'height': 812})
        page.evaluate("""async css => {
            const doc = originalDocument
            const style = doc.createElementNS('http://www.w3.org/1999/xhtml', 'style')
            style.textContent = css
            doc.head.append(style)
            doc.body.classList.add('readability-mode')
            doc.body.dataset.mnbFuriganaEnabled = 'true'
            await doc.querySelector('img').decode()
            await setEbookViewerWritingDirection('vertical')
            const figure = doc.querySelector('figure')
            const prose = figure.nextElementSibling
            const first = doc.createRange()
            first.setStart(prose.firstChild, 0)
            first.setEnd(prose.firstChild, 1)
            const image = figure.querySelector('img').getBoundingClientRect()
            const caption = figure.querySelector('figcaption').getBoundingClientRect()
            const frame = doc.defaultView.frameElement.getBoundingClientRect()
            if (image.bottom + frame.top > innerHeight || caption.bottom + frame.top > innerHeight
                || first.getBoundingClientRect().top < image.top - innerHeight / 2)
                throw Error('Illustration paginated after the prose it precedes')
        }""", theme.read_text())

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
                     + '<figure>' + img + '<figcaption>山の上から眺めた朝の湖。右手に見えるのが、隣町へ通じる古い橋である。</figcaption></figure><p>' + prose + '</p>')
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

    def test_failed_direction_retry_restores_snapshots_and_allows_same_preference(self):
        page = self.open_reader(presentation={'writingDirection': 'horizontal'}, page_turn='slide')
        result = page.evaluate("""async () => {
            const originalMetrics = paginator.pageMetrics
            const invalidate = window.manabiInvalidateEBookSlideSnapshots
            const rebuilds = []
            window.manabiInvalidateEBookSlideSnapshots = (reason, reschedule, options) => {
                if (reason === 'writing-direction-change' && reschedule)
                    rebuilds.push(getComputedStyle(originalDocument.body).writingMode)
                return invalidate(reason, reschedule, options)
            }
            try {
                paginator.pageMetrics = async () => {
                    paginator.pageMetrics = originalMetrics
                    throw Error('metrics unavailable')
                }
                const failure = await setEbookViewerWritingDirection('vertical').catch(e => e.message)
                const retry = setEbookViewerWritingDirection('vertical')
                const duplicate = setEbookViewerWritingDirection('vertical')
                await Promise.all([retry, duplicate])
                await setEbookViewerWritingDirection('vertical')
                return { failure, rebuilds, coalesced: !!retry && retry === duplicate,
                    mode: getComputedStyle(originalDocument.body).writingMode }
            } finally {
                paginator.pageMetrics = originalMetrics
                window.manabiInvalidateEBookSlideSnapshots = invalidate
            }
        }""")
        self.assertEqual(result, {'failure': 'metrics unavailable', 'coalesced': True,
                                  'rebuilds': ['horizontal-tb', 'vertical-rl'], 'mode': 'vertical-rl'})

    def test_rapid_direction_reselection_rebuilds_snapshots_only_after_final_reflow(self):
        page = self.open_reader(presentation={'writingDirection': 'horizontal'})
        result = page.evaluate("""async () => {
            const rebuilds = []
            const invalidate = window.manabiInvalidateEBookSlideSnapshots
            window.manabiInvalidateEBookSlideSnapshots = (reason, reschedule, options) => {
                if (reason === 'writing-direction-change' && reschedule) {
                    rebuilds.push(getComputedStyle(originalDocument.body).writingMode)
                }
                return invalidate(reason, reschedule, options)
            }
            const pageMetrics = paginator.pageMetrics
            let admitRelayout
            let resumeRelayout
            const started = new Promise(resolve => { admitRelayout = resolve })
            const suspended = new Promise(resolve => { resumeRelayout = resolve })
            paginator.pageMetrics = async function(...args) {
                paginator.pageMetrics = pageMetrics
                admitRelayout()
                await suspended
                return pageMetrics.apply(this, args)
            }
            try {
                const first = setEbookViewerWritingDirection('vertical')
                await started
                const second = setEbookViewerWritingDirection('horizontal')
                const last = setEbookViewerWritingDirection('vertical')
                const duplicate = setEbookViewerWritingDirection('vertical')
                resumeRelayout()
                await Promise.all([first, second, last, duplicate])
                return { rebuilds, coalesced: last === duplicate,
                    mode: getComputedStyle(originalDocument.body).writingMode,
                    sameDocument: paginator.getContents()[0].doc === originalDocument }
            } finally {
                paginator.pageMetrics = pageMetrics
                window.manabiInvalidateEBookSlideSnapshots = invalidate
            }
        }""")
        self.assertEqual(result, {'rebuilds': ['vertical-rl'], 'coalesced': True,
                                  'mode': 'vertical-rl', 'sameDocument': True})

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
                    source = 'vertical-rl' if name == 'one' else mode
                    css = f'html,body{{writing-mode:{source}}}' if source else ''
                    return f'''<html xmlns="http://www.w3.org/1999/xhtml" lang="ja">
                        <head><title>{name}</title><style>{css}</style></head>
                        <body data-is-ebook="true"><p>山の向こうから朝日が差し込む。</p></body></html>'''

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
            text = ''.join(f'<p>第{i}段　湖の上に朝日が昇り、風に吹かれた小舟が岸へ近づいてきた。</p>'
                           for i in range(100))
            return f'''<html xmlns="http://www.w3.org/1999/xhtml" lang="ja">
                <head><title>{name}</title></head><body data-is-ebook="true">{text}</body></html>'''

        self.server.epub_fixtures = {'/fixture.epub': shell.make_epub(chapter)}
        self.addCleanup(self.server.epub_fixtures.clear)
        for direction in ['vertical', 'horizontal']:
            with self.subTest(direction=direction):
                page = self.open_reader(presentation={'writingDirection': direction, 'readerFontSize': 20})
                page.evaluate("""async () => {
                    for (let i = 0; i < 4; i++) await paginator.next()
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

    def test_mixed_writing_mode_slide_preview_paints_and_releases_after_commit(self):
        page = self.open_reader()
        page.evaluate("""async () => {
            const section=paginator.sections[1];
            const src=await section.load();
            const html=await (await fetch(src)).text();
            section.unload();
            const vertical=html.replace('<body ', '<body style="writing-mode:vertical-rl" data-mnb-writing-direction="vertical" ');
            const url=URL.createObjectURL(new Blob([vertical],{type:'text/html'}));
            section.load=async()=>url;
            section.unload=()=>{};
        }""")
        self.prepare(page)
        result = page.evaluate("""async () => {
            const root = paginatorRoots.get(paginator);
            const sheet = root.querySelector('.mnb-slide-sheet');
            const isChapterLoading = turn.isChapterLoading === true
                && sheet?.classList.contains('mnb-slide-chapter-loading') === true
                && !!sheet?.querySelector('.mnb-slide-chapter-spinner');
            const painted = paginator.hasAttribute('data-turn-progress');
            const moved = await turn.commit({allowBookEndcap:false});
            const committedDoc = paginator.getContents()[0]?.doc;
            return {
                instant: !!turn.instant,
                painted,
                isChapterLoading,
                moved,
                active: paginator.pageTurnPreviewActive,
                index: paginator.displayedIndex,
                frames: root.querySelectorAll('iframe').length,
                committedWritingMode: committedDoc ? getComputedStyle(committedDoc.body).writingMode : null,
            };
        }""")
        self.assertFalse(result['instant'])
        self.assertTrue(result['painted'])
        self.assertTrue(result['isChapterLoading'])
        self.assertTrue(result['moved'])
        self.assertFalse(result['active'])
        self.assertEqual(result['index'], 1)
        self.assertEqual(result['frames'], 1)
        self.assertEqual(result['committedWritingMode'], 'vertical-rl')

    def open_long_reader(self, vertical=False, *, direction='ltr', vertical_lr=False):
        page = self.new_reader_page()
        page.add_init_script("""
            window.paginatorRoots = new WeakMap();
            const attach=Element.prototype.attachShadow;
            Element.prototype.attachShadow=function(options) {
                const root=attach.call(this,options);
                if(this.localName==='foliate-paginator') paginatorRoots.set(this,root);
                return root;
            };
        """)
        page.goto(f'http://127.0.0.1:{self.server.server_port}/Tests/Browser/book-endcap.html?long=true&vertical={str(vertical).lower()}&dir={direction}&verticalLR={str(vertical_lr).lower()}')
        page.wait_for_function('window.ready === true')
        return page

    def test_vertical_lr_ltr_spine_swipe_moves_the_next_sheet_left(self):
        page = self.open_long_reader(True, direction='ltr', vertical_lr=True)
        before = page.evaluate("""async () => {
            window.paginator = view.renderer;
            paginator.setPageTurnStyle('slide');
            const doc = paginator.getContents()[0].doc;
            window.swipe = (type, x) => paginator.dispatchEvent(new PointerEvent(type, {
                pointerId:7, pointerType:'touch', isPrimary:true, button:0,
                clientX:x, clientY:300, bubbles:true, cancelable:true
            }));
            return {mode:getComputedStyle(doc.documentElement).writingMode, page:(await paginator.pageMetrics()).page};
        }""")
        self.assertEqual(before['mode'], 'vertical-lr')
        page.evaluate("swipe('pointerdown', 350); swipe('pointermove', 85)")
        wait_for_reader(page, 'Number(paginator.dataset.turnProgress) > .6')
        offset = page.evaluate("""() => {
            const sheet = paginatorRoots.get(paginator).querySelector('#top:not(.mnb-slide-sheet)');
            return new DOMMatrix(getComputedStyle(sheet).transform).m41;
        }""")
        self.assertLess(offset, 0)
        page.evaluate("swipe('pointerup', 85)")
        wait_for_reader(page, '!paginator.pageTurnPreviewActive')
        self.assertEqual(page.evaluate('async () => (await paginator.pageMetrics()).page'), before['page'] + 1)

    def test_japanese_mixed_text_stays_inside_columns(self):
        token = 'ReaderFestival2026RegistrationCode' * 4

        def chapter(name):
            return f'''<html xmlns="http://www.w3.org/1999/xhtml" lang="ja">
                <head><title>{name}</title><style>
                    p {{font-size:22px;line-height:1.6}}
                    .publisher {{overflow-wrap:normal}}
                </style></head>
                <body data-is-ebook="true" class="readability-mode">
                    <p>受付は<ruby>明日<rt>あした</rt></ruby>までです。</p>
                    <p><a href="https://example.jp/"><span id="url">{token}</span></a></p>
                    <p>番号は<m-c><m-s><m-m><m-t id="code">{token}</m-t></m-m></m-s></m-c>です。</p>
                    <div id="direct">{token}</div>
                    <section class="publisher"><p><span>「受け付けました」</span></p></section>
                    <table><tr><td><p>会場</p></td></tr></table>
                    {'<p>またお会いしましょう。</p>' * 24}
                </body></html>'''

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
                    for (const id of ['url', 'code', 'direct']) {
                        const el = doc.getElementById(id)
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
                </style></head>
                <body data-is-ebook="true">
                    <div id="lead">湖へ向かう道</div>
                    <h2 id="title">二　水辺の朝</h2>
                    <p id="opening">朝の湖には、昨日の雨が残っていた。</p>
                    <p id="reply">「明日も<br/>来ようね」</p>
                    <section><h2 id="chapter">第三章</h2><p id="publisher">秋の湖。</p>
                    <h2 id="ornament">朝の光</h2><p>風が吹いた。</p></section>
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
                        || !ornament.content.includes('◆') || ornament.display !== 'inline')
                        throw Error('Overrode publisher pagination or generated decoration')
                    lead.after(title, opening)
                    await setEbookViewerWritingDirection('original')
                    if (getComputedStyle(title, '::after').content === '""')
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

    def test_long_horizontal_and_vertical_chapters_advance_one_page(self):
        for vertical in [False, True]:
            with self.subTest(vertical=vertical):
                page = self.open_long_reader(vertical)
                result = page.evaluate("""async () => {
                    const paginator=view.renderer;
                    paginator.setPageTurnStyle('slide');
                    const original=paginator.getContents()[0].doc;
                    const before=await paginator.pageMetrics();
                    const relocated=[];
                    paginator.addEventListener('relocate',e=>relocated.push(e.detail));
                    const turn=await paginator.preparePageTurn(1);
                    if(!turn) throw new Error('Missing within-chapter preview');
                    turn.update(.5);
                    const top=paginatorRoots.get(paginator).querySelector('#top:not(.mnb-slide-sheet)');
                    const matrix=new DOMMatrix(getComputedStyle(top).transform);
                    const midpoint={x:matrix.m41,y:matrix.m42,relocations:relocated.length};
                    const moved=await turn.commit({allowBookEndcap:false});
                    const after=await paginator.pageMetrics();
                    const previewDoc=paginatorRoots.get(paginator).querySelector('.mnb-slide-sheet iframe')?.contentDocument;
                    const nextPreview=await paginator.preparePageTurn(1);
                    const reused=!!previewDoc && paginatorRoots.get(paginator).querySelector('.mnb-slide-sheet iframe')?.contentDocument===previewDoc;
                    nextPreview.cancel();
                    return {before,after,midpoint,moved,reused,sameDocument:paginator.getContents()[0].doc===original,
                        relocations:relocated.length};
                }""")
                self.assertGreater(result['before']['pages'], 3)
                self.assertEqual(result['midpoint']['relocations'], 0)
                self.assertAlmostEqual(abs(result['midpoint']['x']), 195, delta=.1)
                self.assertEqual(result['midpoint']['y'], 0)
                self.assertTrue(result['moved'])
                self.assertTrue(result['sameDocument'])
                self.assertTrue(result['reused'])
                self.assertEqual(result['after']['page'], result['before']['page'] + 1)
                self.assertEqual(result['relocations'], 1)

    def test_uncloneable_paint_uses_one_instant_turn_and_recovers_slide(self):
        for kind in ['canvas', 'adopted', 'video', 'audio', 'iframe', 'object', 'embed']:
            with self.subTest(kind=kind):
                page = self.open_long_reader()
                result = page.evaluate("""async kind => {
                    const paginator=view.renderer;
                    paginator.setPageTurnStyle('slide');
                    const doc=paginator.getContents()[0].doc;
                    const root=paginatorRoots.get(paginator);
                    const before=await paginator.pageMetrics();
                    const events=[];
                    paginator.addEventListener('relocate',event=>events.push(event.detail));
                    // Begin with a reusable preview, then add state which
                    // cannot be copied. Adopted sheets emit no DOM mutation.
                    const initial=await paginator.preparePageTurn(1);
                    const initiallyAnimated=initial?.instant!==true;
                    initial?.cancel();
                    let node;
                    if(kind==='adopted') {
                        const sheet=new doc.defaultView.CSSStyleSheet();
                        sheet.replaceSync('p { background: rgb(91,57,24) !important; }');
                        doc.adoptedStyleSheets=[sheet];
                    } else {
                        node=doc.createElement(kind);
                        Object.assign(node.style,{position:'absolute',top:'0',left:'0',width:'64px',height:'64px'});
                        if(kind==='canvas') {
                            node.width=64;node.height=64;
                            const context=node.getContext('2d');
                            context.fillStyle='red';context.fillRect(0,0,64,64);
                        }
                        doc.body.append(node);
                    }
                    for(let i=0;i<3;i++) await new Promise(requestAnimationFrame);
                    const fallback=await paginator.preparePageTurn(1);
                    const declined=fallback?.instant===true;
                    fallback?.cancel();
                    const unchanged=(await paginator.pageMetrics()).page===before.page && events.length===0;
                    const next=await paginator.preparePageTurn(1);
                    const moved=await next?.commit({allowBookEndcap:false});
                    const after=await paginator.pageMetrics();
                    const turns=events.length;
                    if(kind==='adopted') doc.adoptedStyleSheets=[];
                    else node.remove();
                    for(let i=0;i<3;i++) await new Promise(requestAnimationFrame);
                    const recovered=await paginator.preparePageTurn(1);
                    const animatedAgain=!!recovered && recovered.instant!==true;
                    recovered?.cancel();
                    const frames=root.querySelectorAll('iframe').length;
                    paginator.destroy();
                    return {initiallyAnimated,declined,unchanged,moved,turns,
                        before:before.page,after:after.page,animatedAgain,frames};
                }""", kind)
                self.assertTrue(result['initiallyAnimated'])
                self.assertTrue(result['declined'], result)
                self.assertTrue(result['unchanged'], result)
                self.assertTrue(result['moved'], result)
                self.assertEqual(result['turns'], 1, result)
                self.assertEqual(result['after'], result['before'] + 1)
                self.assertTrue(result['animatedAgain'], result)
                self.assertEqual(result['frames'], 2)

    def test_live_stylesheet_disabled_state_survives_copy_and_cache_reuse(self):
        page = self.open_long_reader()
        result = page.evaluate("""async () => {
            const paginator=view.renderer;
            paginator.setPageTurnStyle('slide');
            const doc=paginator.getContents()[0].doc;
            const style=doc.createElement('style');
            style.textContent='p { background-color: rgb(91, 57, 24) !important; }';
            doc.head.append(style);
            const samples=[];
            // CSSStyleSheet.disabled does not mutate the owning DOM element.
            // Repeated preparation must observe both transitions, including
            // the one made while the prior surface is cached.
            for (const disabled of [true, false, true]) {
                style.sheet.disabled=disabled;
                const live=doc.defaultView.getComputedStyle(doc.querySelector('p')).backgroundColor;
                const turn=await paginator.preparePageTurn(1);
                const preview=paginatorRoots.get(paginator).querySelector('.mnb-slide-sheet iframe')?.contentDocument;
                const painted=preview?.defaultView.getComputedStyle(preview.querySelector('p')).backgroundColor;
                samples.push({disabled,live,painted,instant:turn?.instant===true});
                turn?.cancel();
            }
            paginator.destroy();
            return samples;
        }""")
        self.assertEqual([sample['live'] for sample in result], ['rgba(0, 0, 0, 0)', 'rgb(91, 57, 24)', 'rgba(0, 0, 0, 0)'])
        for sample in result:
            self.assertFalse(sample['instant'])
            self.assertEqual(sample['painted'], sample['live'], sample)

    def test_live_stylesheet_media_cssom_survives_copy_and_cache_reuse(self):
        for inline in [True, False]:
            with self.subTest(inline=inline):
                page = self.open_long_reader()
                page.route('**/slide-media/paint.css', lambda route: route.fulfill(
                    status=200, content_type='text/css',
                    body='p { background-color: rgb(91, 57, 24) !important; }'))
                result = page.evaluate("""async inline => {
                    const paginator=view.renderer;
                    paginator.setPageTurnStyle('slide');
                    const doc=paginator.getContents()[0].doc;
                    const node=doc.createElement(inline?'style':'link');
                    node.media='all';
                    if (inline) {
                        node.textContent='p { background-color: rgb(91, 57, 24) !important; }';
                        doc.head.append(node);
                    } else {
                        node.rel='stylesheet'; node.href=location.origin+'/slide-media/paint.css';
                        await new Promise((resolve,reject)=>{
                            node.onload=resolve; node.onerror=reject; doc.head.append(node);
                        });
                    }
                    const sample=doc=>doc.defaultView.getComputedStyle(doc.querySelector('p')).backgroundColor;
                    const samples=[];
                    for (const media of ['not all','all','not all','all']) {
                        // MediaList changes do not mutate the owning node or
                        // notify the preview's DOM mutation observer.
                        node.sheet.media.mediaText=media;
                        const live=sample(doc);
                        const turn=await paginator.preparePageTurn(1);
                        const preview=paginatorRoots.get(paginator).querySelector('.mnb-slide-sheet iframe')?.contentDocument;
                        samples.push({media,attribute:node.getAttribute('media'),live,
                            painted:preview?sample(preview):null,instant:turn?.instant===true});
                        turn?.cancel();
                    }
                    paginator.destroy();
                    return samples;
                }""", inline)
                self.assertEqual([sample['live'] for sample in result],
                                 ['rgba(0, 0, 0, 0)', 'rgb(91, 57, 24)'] * 2)
                for sample in result:
                    self.assertEqual(sample['attribute'], 'all')
                    self.assertFalse(sample['instant'])
                    self.assertEqual(sample['painted'], sample['live'], sample)

    def test_live_inline_cssom_edits_survive_copy_and_cache_reuse(self):
        page = self.open_long_reader()
        result = page.evaluate("""async () => {
            const paginator=view.renderer;
            paginator.setPageTurnStyle('slide');
            const doc=paginator.getContents()[0].doc;
            const style=doc.createElement('style');
            style.textContent='p { background-color: transparent !important; }';
            doc.head.append(style);
            const samples=[];
            for (const color of ['rgb(91, 57, 24)', 'rgb(57, 91, 24)', null]) {
                if (style.sheet.cssRules.length) style.sheet.deleteRule(0);
                if (color !== null) style.sheet.insertRule('p { background-color: '+color+' !important; }');
                const live=doc.defaultView.getComputedStyle(doc.querySelector('p')).backgroundColor;
                const turn=await paginator.preparePageTurn(1);
                const preview=paginatorRoots.get(paginator).querySelector('.mnb-slide-sheet iframe')?.contentDocument;
                const painted=preview?.defaultView.getComputedStyle(preview.querySelector('p')).backgroundColor;
                samples.push({live,painted,instant:turn?.instant===true});
                turn?.cancel();
            }
            paginator.destroy();
            return samples;
        }""")
        self.assertEqual([sample['live'] for sample in result], ['rgb(91, 57, 24)', 'rgb(57, 91, 24)', 'rgba(0, 0, 0, 0)'])
        for sample in result:
            self.assertFalse(sample['instant'])
            self.assertEqual(sample['painted'], sample['live'], sample)

    def test_live_linked_cssom_edits_preserve_resource_base_and_cache_state(self):
        page = self.open_long_reader()
        page.route('**/slide-css/styles.css', lambda route: route.fulfill(
            status=200, content_type='text/css', body='p { --linked-sheet-ready: yes; }'))
        page.route('**/slide-css/paper.svg', lambda route: route.fulfill(
            status=200, content_type='image/svg+xml',
            body='<svg xmlns="http://www.w3.org/2000/svg" width="1" height="1"/>'))
        result = page.evaluate("""async () => {
            const paginator=view.renderer;
            paginator.setPageTurnStyle('slide');
            const doc=paginator.getContents()[0].doc;
            const link=doc.createElement('link');
            link.rel='stylesheet'; link.href=location.origin+'/slide-css/styles.css';
            await new Promise((resolve,reject)=>{
                link.onload=resolve; link.onerror=reject; doc.head.append(link);
            });
            const sample=doc=>{
                const style=doc.defaultView.getComputedStyle(doc.querySelector('p'));
                return {color:style.color,background:style.backgroundImage};
            };
            const samples=[];
            for (const color of ['rgb(91, 57, 24)', 'rgb(57, 91, 24)', null]) {
                if (link.sheet.cssRules.length>1) link.sheet.deleteRule(1);
                if (color!==null) link.sheet.insertRule('p {color:'+color+' !important;'
                    +'background-image:url("./paper.svg") !important;}',1);
                const live=sample(doc);
                const turn=await paginator.preparePageTurn(1);
                const preview=paginatorRoots.get(paginator).querySelector('.mnb-slide-sheet iframe')?.contentDocument;
                samples.push({live,painted:preview?sample(preview):null,instant:turn?.instant===true});
                turn?.cancel();
            }
            paginator.destroy();
            return samples;
        }""")
        self.assertEqual(result[0]['live']['color'], 'rgb(91, 57, 24)')
        self.assertEqual(result[1]['live']['color'], 'rgb(57, 91, 24)')
        self.assertTrue(result[0]['live']['background'].endswith('/slide-css/paper.svg")'))
        self.assertEqual(result[2]['live']['background'], 'none')
        for sample in result:
            self.assertFalse(sample['instant'])
            self.assertEqual(sample['painted'], sample['live'], sample)

    def test_live_linked_cssom_import_is_ready_before_preview_paint_hooks(self):
        page = self.open_long_reader()
        page.route('**/slide-import/styles.css', lambda route: route.fulfill(
            status=200, content_type='text/css', body='p { --linked-sheet-ready: yes; }'))
        requests = []
        held_requests = []
        released = False
        preparing_preview = False

        def serve_import(route):
            requests.append(route.request.url)
            if not preparing_preview or released:
                route.fulfill(status=200, content_type='text/css',
                              body=':root { --linked-import-ready: yes; }')
            else:
                held_requests.append(route)

        page.route('**/slide-import/imported.css', serve_import)
        page.evaluate("""async () => {
            const paginator=view.renderer;
            const doc=paginator.getContents()[0].doc;
            const link=doc.createElement('link');
            link.rel='stylesheet'; link.href=location.origin+'/slide-import/styles.css';
            await new Promise((resolve,reject)=>{
                link.onload=resolve; link.onerror=reject; doc.head.append(link);
            });
            window.linkedImportSource=doc;
            window.linkedImportSourceLink=link;
            window.importPaint=null;
            paginator.addEventListener('pageturnpreviewload',({detail:{doc}})=>{
                importPaint=doc.defaultView.getComputedStyle(doc.documentElement).getPropertyValue('--linked-import-ready').trim();
            });
        }""")
        wait_for_reader(page, 'linkedImportSource.defaultView.getComputedStyle(linkedImportSource.querySelector("p")).getPropertyValue("--linked-sheet-ready").trim()==="yes"', timeout=5000)
        page.evaluate('linkedImportSourceLink.sheet.insertRule(\'@import "./imported.css";\',0)')
        wait_for_reader(page, 'linkedImportSourceLink.sheet.cssRules[0].styleSheet?.cssRules.length > 0', timeout=5000)
        page.evaluate('view.renderer.setPageTurnStyle("slide")')
        preparing_preview = True
        with page.expect_request(lambda request: request.url.endswith('/slide-import/imported.css')):
            page.evaluate('window.linkedImportPreparation=view.renderer.preparePageTurn(1); void 0')
        before = page.evaluate('importPaint')
        released = True
        for route in held_requests:
            route.fulfill(status=200, content_type='text/css',
                          body=':root { --linked-import-ready: yes; }')
        result = page.evaluate("""async () => {
            const turn=await linkedImportPreparation;
            const result={paint:importPaint,instant:turn?.instant===true};
            turn?.cancel(); view.renderer.destroy();
            return result;
        }""")
        self.assertGreaterEqual(len(requests), 2)
        self.assertTrue(held_requests)
        self.assertIsNone(before, 'Restored CSSOM imports must settle before paint hooks run')
        self.assertEqual(result, {'paint': 'yes', 'instant': False})

    def test_nested_import_cssom_edits_preserve_live_paint_and_cache_state(self):
        for inline in [False, True]:
            with self.subTest(inline=inline):
                page = self.open_long_reader()
                for path, css in [
                    ('root.css', '@import "./middle/middle.css";'),
                    ('middle/middle.css', '@import "./leaf/paint.css";'),
                    ('middle/leaf/paint.css', 'p { background-color: rgb(10, 20, 30); '
                     'background-image: url("./paper.svg") !important; }'),
                ]:
                    page.route('**/nested-swipe/' + path, lambda route, *, css=css: route.fulfill(
                        status=200, content_type='text/css', body=css))
                page.route('**/nested-swipe/middle/leaf/paper.svg', lambda route: route.fulfill(
                    status=200, content_type='image/svg+xml',
                    body='<svg xmlns="http://www.w3.org/2000/svg" width="1" height="1"/>'))
                page.evaluate("""async inline => {
                    const doc=view.renderer.getContents()[0].doc;
                    const node=doc.createElement(inline?'style':'link');
                    const url=location.origin+'/nested-swipe/root.css';
                    if(inline) node.textContent='@import url("'+url+'");';
                    else { node.rel='stylesheet'; node.href=url; }
                    doc.head.append(node);
                    window.importSource=doc;
                    window.importRoot=node;
                }""", inline)
                wait_for_reader(page, 'importSource.defaultView.getComputedStyle(importSource.querySelector("p")).backgroundColor==="rgb(10, 20, 30)"')
                result = page.evaluate("""async () => {
                    const paginator=view.renderer;
                    paginator.setPageTurnStyle('slide');
                    const sample=doc=>{
                        const style=doc.defaultView.getComputedStyle(doc.querySelector('p'));
                        return {color:style.backgroundColor,image:style.backgroundImage};
                    };
                    let leaf=importRoot.sheet;
                    while(leaf.cssRules[0].type===CSSRule.IMPORT_RULE) leaf=leaf.cssRules[0].styleSheet;
                    const results=[];
                    for(const color of ['rgb(91, 57, 24)','rgb(57, 91, 24)','rgb(10, 20, 30)']) {
                        // The root @import text and all DOM nodes stay unchanged.
                        leaf.cssRules[0].style.setProperty('background-color',color,'important');
                        const live=sample(importSource);
                        const turn=await paginator.preparePageTurn(1);
                        const preview=paginatorRoots.get(paginator).querySelector('.mnb-slide-sheet iframe')?.contentDocument;
                        results.push({expected:color,live,painted:preview?sample(preview):null,instant:turn?.instant===true});
                        turn?.cancel();
                    }
                    paginator.destroy();
                    return results;
                }""")
                for sample in result:
                    self.assertEqual(sample['live']['color'], sample['expected'])
                    self.assertTrue(sample['live']['image'].endswith('/nested-swipe/middle/leaf/paper.svg")'))
                    self.assertFalse(sample['instant'])
                    self.assertEqual(sample['painted'], sample['live'], sample)

    def test_preview_cancellation_releases_work_without_another_animation_frame(self):
        for stage in ['copy', 'stylesheet']:
            with self.subTest(stage=stage):
                page = self.new_reader_page()
                page.route('**/cancel-preview.html', lambda route: route.fulfill(
                    status=200, content_type='text/html', body='<!doctype html><html><body></body></html>'))
                held_requests = []
                page.route('**/cancel-preview.css', lambda route: held_requests.append(route))
                page.goto(f'http://127.0.0.1:{self.server.server_port}/cancel-preview.html')
                page.evaluate("""async stage => {
                    const {preparePageTurnPreviewDocument}=await import('/load/viewer-assets/foliate-js/page-turn-preview.js');
                    const frame=document.createElement('iframe');
                    frame.sandbox='allow-same-origin'; document.body.append(frame);
                    const source=new DOMParser().parseFromString('<!doctype html><html><head>'
                        +(stage==='stylesheet'?'<link rel="stylesheet" href="/cancel-preview.css">':'')
                        +'</head><body>Preview cancellation</body></html>','text/html');
                    const raf=window.requestAnimationFrame,cancel=window.cancelAnimationFrame;
                    const frames=new Map(); let sequence=0;
                    window.requestAnimationFrame=callback=>{frames.set(++sequence,callback);return sequence;};
                    window.cancelAnimationFrame=id=>frames.delete(id);
                    const abort=new AbortController();
                    window.pausedPreview={frames,abort,frame,hooks:0};
                    window.restorePausedPreview=()=>{
                        abort.abort(); frames.clear();
                        window.requestAnimationFrame=raf; window.cancelAnimationFrame=cancel;
                        frame.remove();
                    };
                    pausedPreview.preparation=preparePageTurnPreviewDocument(frame.contentDocument,source,
                        location.origin+'/',()=>!abort.signal.aborted,()=>pausedPreview.hooks++,abort.signal);
                    if(stage==='stylesheet') {
                        // Let the copy frame run, then pause stylesheet polling.
                        const [id,callback]=frames.entries().next().value;
                        frames.delete(id); callback(performance.now());
                    }
                }""", stage)
                try:
                    if stage == 'stylesheet':
                        wait_for_reader(page, 'pausedPreview.frames.size===1 && pausedPreview.frame.contentDocument.querySelector("link")')
                    result = page.evaluate("""async () => {
                        const before=pausedPreview.frames.size;
                        pausedPreview.abort.abort();
                        const settled=await Promise.race([
                            pausedPreview.preparation.then(value=>({done:true,value})),
                            new Promise(resolve=>setTimeout(()=>resolve({done:false}),100)),
                        ]);
                        return {before,remaining:pausedPreview.frames.size,hooks:pausedPreview.hooks,...settled};
                    }""")
                    self.assertEqual(result, {'before': 1, 'remaining': 0, 'hooks': 0, 'done': True, 'value': False})
                finally:
                    for route in held_requests:
                        route.fulfill(status=200, content_type='text/css', body='body { color: blue; }')
                    page.evaluate('restorePausedPreview()')


if __name__ == '__main__':
    unittest.main()
