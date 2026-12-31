import SwiftUI
import LakeOfFireWeb
import LakeOfFireFiles
import LakeOfFireContentUI
import LakeOfFireContent
import LakeOfFireCore
import RealmSwift
import LakeKit
import SwiftUIWebView
import WebKit
import SwiftSoup
import Combine
import RealmSwiftGaps
import Perception
#if os(iOS)
import UIKit
#endif

#if os(iOS)
private func currentWindowTopSafeAreaInset() -> CGFloat {
    UIApplication.shared.connectedScenes
        .compactMap { $0 as? UIWindowScene }
        .flatMap(\.windows)
        .first { $0.isKeyWindow }?
        .safeAreaInsets.top ?? 0
}
#endif

enum EBookViewportStabilityCoordinator {
    static let suspiciousTopSafeAreaChangeThreshold: CGFloat = 32

    static func acceptedSampledTopInset(
        current: CGFloat,
        previous: CGFloat?,
        isLandscapePhone: Bool,
        wasLandscapePhone: Bool,
        preservesPreviousWhenDecreasing: Bool = false,
        windowTopSafeAreaInset: CGFloat = 0
    ) -> CGFloat {
        let clampedCurrent = min(max(0, current), 88)
        let clampedWindowTopInset = min(max(0, windowTopSafeAreaInset), 88)
        if isLandscapePhone != wasLandscapePhone {
            if !isLandscapePhone, clampedWindowTopInset > clampedCurrent {
                return clampedWindowTopInset
            }
            if isLandscapePhone, clampedWindowTopInset < clampedCurrent {
                return clampedWindowTopInset
            }
            return clampedCurrent
        }
        guard let previous, previous > 0 else {
            if isLandscapePhone,
               let previous,
               previous == 0,
               clampedCurrent > clampedWindowTopInset,
               clampedCurrent > suspiciousTopSafeAreaChangeThreshold {
                return previous
            }
            return clampedCurrent
        }
        if preservesPreviousWhenDecreasing,
           clampedCurrent < previous {
            return previous
        }
        if isLandscapePhone,
           clampedCurrent <= clampedWindowTopInset {
            return clampedCurrent
        }
        if clampedCurrent <= 0 {
            return previous
        }
        if !isLandscapePhone,
           clampedCurrent > previous,
           clampedCurrent <= clampedWindowTopInset {
            return clampedCurrent
        }
        if abs(clampedCurrent - previous) > suspiciousTopSafeAreaChangeThreshold {
            return previous
        }
        return clampedCurrent
    }
}

private struct ReaderObscuredGeometry: Equatable {
    let safeAreaInsets: EdgeInsets
    let isLandscapePhone: Bool
}

private struct ReaderStatusBarFadeOverlay: ViewModifier {
    var topFadeHeight: CGFloat
    var backgroundColor: Color

    func body(content: Content) -> some View {
        content.overlay(alignment: .top) {
            if topFadeHeight > 0 {
                LinearGradient(
                    stops: [
                        .init(color: backgroundColor, location: 0),
                        .init(color: backgroundColor.opacity(0), location: 1),
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .frame(height: topFadeHeight)
                .ignoresSafeArea(.all, edges: .top)
                .allowsHitTesting(false)
            }
        }
    }
}

func readerThemeBackgroundColor(
    colorScheme: ColorScheme,
    lightModeTheme: LightModeTheme,
    darkModeTheme: DarkModeTheme
) -> Color {
    switch colorScheme {
    case .dark:
        switch darkModeTheme {
        case .black:
            return .black
        case .gray:
            return Color(red: Double(0x31) / 255, green: Double(0x32) / 255, blue: Double(0x34) / 255)
        }
    default:
        switch lightModeTheme {
        case .white:
            return .white
        case .beige:
            return Color(red: Double(0xf7) / 255, green: Double(0xf0) / 255, blue: Double(0xd8) / 255)
        }
    }
}

private extension View {
    func readerStatusBarFade(top: CGFloat, backgroundColor: Color) -> some View {
        modifier(ReaderStatusBarFadeOverlay(topFadeHeight: top, backgroundColor: backgroundColor))
    }

#if os(iOS)
    @ViewBuilder
    func readerStatusBarFadeForCurrentDevice(top: CGFloat, backgroundColor: Color) -> some View {
        let idiom = UIDevice.current.userInterfaceIdiom
        if idiom == .phone {
            readerStatusBarFade(top: top, backgroundColor: backgroundColor)
        } else {
            self
        }
    }

    @ViewBuilder
    func readerWebViewSafeAreaExpansionForCurrentDevice() -> some View {
        if UIDevice.current.userInterfaceIdiom == .phone {
            ignoresSafeArea(.all, edges: .all)
        } else if #available(iOS 26, *) {
            // Keep the WebView inside its iPad split-view column while letting
            // its themed background continue beneath vertical reader chrome.
            // The sampled WebKit obscured insets still keep document content
            // below the native controls.
            ignoresSafeArea(.container, edges: .vertical)
        } else {
            self
        }
    }
#elseif os(macOS)
    @ViewBuilder
    func readerWebViewSafeAreaExpansionForCurrentDevice() -> some View {
        if #available(macOS 26, *) {
            ignoresSafeArea(.all, edges: .top)
        } else {
            self
        }
    }
#endif
}




typealias ReaderSettingsJavaScriptEvaluator = @MainActor (_ js: String, _ duplicateInMultiTargetFrames: Bool) async throws -> Void


@MainActor
func readerPaginationTrackingSettingsKey(
    readerFontSize: Double?,
    lightModeTheme: LightModeTheme,
    darkModeTheme: DarkModeTheme
) -> String {
    "pagination-size:v1|font:\(readerFontSize ?? 0)|light:\(lightModeTheme.rawValue)|dark:\(darkModeTheme.rawValue)"
}

@MainActor
func applyAdaptiveReaderWidth(
    readerFontSize: Double?,
    reason: String,
    requestGeometryBake: Bool,
    hasAsyncCaller: Bool,
    evaluateJavaScript: ReaderSettingsJavaScriptEvaluator
) async {
    guard hasAsyncCaller else {
        return
    }
    let maxWidthOverride = readerAdaptiveMaxWidthOverrideCSSValue(readerFontSize: readerFontSize)
    do {
        try await evaluateJavaScript(
            """
            (() => {
                const mark = (event, payload = '') => {
                    const label = `MANABI swiftSettings.adaptiveWidth.${event}${payload ? ' ' + payload : ''}`;
                    try { performance.mark(label); } catch (_) {}
                    try { console.timeStamp?.(label); } catch (_) {}
                };
                mark('start', 'reason=\(reason) maxWidth=\(maxWidthOverride)');
                const value = '\(maxWidthOverride)';
                const style = document.body?.style;
                let changed = false;
                if (style && style.getPropertyValue('--mnb-reader-max-width-override') !== value) {
                    style.setProperty('--mnb-reader-max-width-override', value);
                    if (document.body.dataset) {
                        delete document.body.dataset.mnbMessageHandlerSettingsApplicationSignature
                        delete document.body.dataset.mnbMessageHandlerSettingsSignature
                        delete document.body.dataset.mnbReaderFontSizeSignature
                    }
                    delete globalThis.__manabiReaderFontSizeSyncSignature
                    changed = true;
                }
                mark('finish', `reason=\(reason) maxWidth=\(maxWidthOverride) changed=${changed}`);
            })();
            //# sourceURL=lake-reader-adaptive-width-sync.js

            """,
            true
        )
        if requestGeometryBake {
            await requestReaderTrackingSectionGeometryBake(reason: reason, evaluateJavaScript: evaluateJavaScript)
        }
    } catch is CancellationError {
        return
    } catch {
        print("Adaptive reader width update failed: \(error)")
    }
}

@MainActor
func syncReaderPaginationTrackingSettingsKey(
    readerFontSize: Double?,
    lightModeTheme: LightModeTheme,
    darkModeTheme: DarkModeTheme,
    reason: String,
    hasAsyncCaller: Bool,
    evaluateJavaScript: ReaderSettingsJavaScriptEvaluator
) async {
    guard hasAsyncCaller else {
        return
    }
    let key = readerPaginationTrackingSettingsKey(
        readerFontSize: readerFontSize,
        lightModeTheme: lightModeTheme,
        darkModeTheme: darkModeTheme
    )
    do {
        try await evaluateJavaScript(
            "window.paginationTrackingSettingsKey = '" + key + "';",
            true
        )
    } catch {
    }
}

@MainActor
func requestReaderTrackingSectionGeometryBake(
    reason: String,
    evaluateJavaScript: ReaderSettingsJavaScriptEvaluator
) async {
    do {
        try await evaluateJavaScript(
            "window.reader?.view?.renderer?.requestTrackingSectionGeometryBake?.({ reason: '\(reason)', restoreLocation: true, immediate: true });",
            true
        )
    } catch {
        print("Geometry bake request failed: \(error)")
    }
}

@MainActor
func requestReaderTypographyPaginationRefresh(
    reason: String,
    evaluateJavaScript: ReaderSettingsJavaScriptEvaluator
) async {
    do {
        try await evaluateJavaScript(
            """
            return await (async function() {
                const renderer = globalThis.reader?.view?.renderer;
                if (renderer?.renderIfTypographyChanged) {
                    return await renderer.renderIfTypographyChanged('\(reason)');
                }
                return { rendered: false, reason: 'missing-renderer' };
            })();
            //# sourceURL=lake-reader-typography-refresh.js

            """,
            true
        )
    } catch {
        print("Typography pagination refresh failed: \(error)")
    }
}

@MainActor
func applyReaderFontSize(
    _ size: Double,
    readerFontSize: Double?,
    lightModeTheme: LightModeTheme,
    darkModeTheme: DarkModeTheme,
    reason: String,
    hasAsyncCaller: Bool,
    evaluateJavaScript: ReaderSettingsJavaScriptEvaluator
) async {
    guard hasAsyncCaller else {
        return
    }
    do {
        try await evaluateJavaScript(
            """
            (function() {
                const mark = (event, payload = '') => {
                    const label = `MANABI swiftSettings.fontSize.${event}${payload ? ' ' + payload : ''}`;
                    try { performance.mark(label); } catch (_) {}
                    try { console.timeStamp?.(label); } catch (_) {}
                };
                mark('start', 'reason=\(reason) size=\(size)');
                const fontSizePx = \(size);
                const fontSize = `${fontSizePx}px`;
                const applyFontSize = (doc) => {
                    const body = doc?.body;
                    if (!body) { return false; }
                    if (body.style.fontSize === fontSize) { return false; }
                    body.style.fontSize = fontSize;
                    if (body.dataset) {
                        delete body.dataset.mnbMessageHandlerSettingsApplicationSignature
                        delete body.dataset.mnbMessageHandlerSettingsSignature
                        delete body.dataset.mnbReaderFontSizeSignature
                    }
                    if (doc.defaultView) {
                        delete doc.defaultView.__manabiReaderFontSizeSyncSignature
                    }
                    return true;
                };
                globalThis.__manabiReaderFontSizePx = fontSizePx;
                globalThis.manabiReaderFontSizeCSS = fontSize;
                const hasInstalledApplier = globalThis.__manabiReaderFontSizeApplierInstalled === true
                    && typeof globalThis.manabiApplyReaderFontSizeToEbookDocuments === 'function';
                if (!hasInstalledApplier) {
                    globalThis.manabiApplyReaderFontSizeToEbookDocuments = (reason = 'manual', explicitDoc = null) => {
                        let appliedCount = 0;
                        const docs = [];
                        if (explicitDoc) { docs.push(explicitDoc); }
                        try {
                            const contents = globalThis.reader?.view?.renderer?.getContents?.() || [];
                            for (const content of contents) {
                                const doc = content?.doc ?? content?.document ?? null;
                                if (doc && !docs.includes(doc)) { docs.push(doc); }
                            }
                        } catch (_) {}
                        for (const doc of docs) {
                            if (applyFontSize(doc)) { appliedCount += 1; }
                        }
                        if (appliedCount > 0) {
                            delete globalThis.__manabiReaderFontSizeSyncSignature;
                        }
                        return { reason, appliedCount, fontSize };
                    };
                }
                let appliedCount = 0;
                if (hasInstalledApplier) {
                    try {
                        appliedCount += globalThis.manabiApplyReaderFontSizeToEbookDocuments('lake-reader-font-size', document, fontSizePx)?.appliedCount ?? 0;
                    } catch (_) {}
                } else {
                    appliedCount = applyFontSize(document) ? 1 : 0;
                    try {
                        appliedCount += globalThis.manabiApplyReaderFontSizeToEbookDocuments?.('lake-reader-font-size')?.appliedCount ?? 0;
                    } catch (_) {}
                }
                mark('finish', `reason=\(reason) size=\(size) appliedCount=${appliedCount}`);
                return { appliedCount, fontSize };
            })();
            //# sourceURL=lake-reader-font-size-sync.js

            """,
            true
        )
        await syncReaderPaginationTrackingSettingsKey(
            readerFontSize: readerFontSize,
            lightModeTheme: lightModeTheme,
            darkModeTheme: darkModeTheme,
            reason: "font-size-change",
            hasAsyncCaller: hasAsyncCaller,
            evaluateJavaScript: evaluateJavaScript
        )
        await requestReaderTypographyPaginationRefresh(reason: reason, evaluateJavaScript: evaluateJavaScript)
        await requestReaderTrackingSectionGeometryBake(reason: reason, evaluateJavaScript: evaluateJavaScript)
    } catch is CancellationError {
        return
    } catch {
        print("Font size update failed: \(error)")
    }
}

/// Shared by Reader bootstrap and live settings. Document appearance is owned
/// by generated Reader/ebook content; original pages retain publisher styling.
public enum ReaderThemeJavaScript {
    public static let source =
        """
        (function() {
            const __reason = typeof themeSyncReason !== 'undefined' ? themeSyncReason : 'refresh';
            const __requestedScheme = typeof colorScheme !== "undefined" ? colorScheme : arguments?.colorScheme;
            const __currentScheme = document.body?.dataset?.mnbColorScheme;
            const __colorScheme = __requestedScheme === 'auto'
                ? (__currentScheme === 'dark' || __currentScheme === 'light' ? __currentScheme
                    : (globalThis.matchMedia?.('(prefers-color-scheme: dark)')?.matches ? 'dark' : 'light'))
                : __requestedScheme;
            const __lightModeTheme = typeof lightModeTheme !== "undefined" ? lightModeTheme : arguments?.lightModeTheme;
            const __darkModeTheme = typeof darkModeTheme !== "undefined" ? darkModeTheme : arguments?.darkModeTheme;
            const __applyTheme = (doc) => {
                const body = doc?.body;
                if (!body) { return false; }
                // Keep publisher canvas, controls and authored color-scheme untouched.
                // Theme datasets remain available to Manabi lookup UI on original pages.
                const ownsDocumentAppearance = body.classList?.contains('readability-mode') === true
                    || body.classList?.contains('ebook-viewer') === true
                    || body.dataset.isEbook === 'true';
                let changed = false;
                if (body.dataset.mnbColorScheme !== __colorScheme) {
                    body.dataset.mnbColorScheme = __colorScheme;
                    changed = true;
                }
                if (body.dataset.mnbLightTheme !== __lightModeTheme) {
                    body.dataset.mnbLightTheme = __lightModeTheme;
                    changed = true;
                }
                if (body.dataset.mnbDarkTheme !== __darkModeTheme) {
                    body.dataset.mnbDarkTheme = __darkModeTheme;
                    changed = true;
                }
                if (ownsDocumentAppearance && doc.documentElement?.style?.getPropertyValue?.('color-scheme') !== __colorScheme) {
                    doc.documentElement?.style?.setProperty?.('color-scheme', __colorScheme);
                    changed = true;
                }
                if (ownsDocumentAppearance && body.style?.getPropertyValue?.('color-scheme') !== __colorScheme) {
                    body.style?.setProperty?.('color-scheme', __colorScheme);
                    changed = true;
                }
                if (changed && body.dataset) {
                    delete body.dataset.mnbMessageHandlerSettingsApplicationSignature
                    delete body.dataset.mnbMessageHandlerSettingsSignature
                }
                return changed;
            };
            globalThis.manabiReaderColorScheme = __colorScheme;
            globalThis.manabiReaderLightModeTheme = __lightModeTheme;
            globalThis.manabiReaderDarkModeTheme = __darkModeTheme;
            globalThis.manabiApplyReaderThemeToEbookDocuments = (reason = 'manual', explicitDoc = null) => {
                let appliedCount = 0;
                const docs = [];
                if (explicitDoc) { docs.push(explicitDoc); }
                try {
                    const contents = globalThis.reader?.view?.renderer?.getContents?.() || [];
                    for (const content of contents) {
                        const doc = content?.doc ?? content?.document ?? null;
                        if (doc && !docs.includes(doc)) { docs.push(doc); }
                    }
                } catch (_) {}
                for (const doc of docs) {
                    if (__applyTheme(doc)) {
                        appliedCount += 1;
                    }
                }
                return { reason, appliedCount, colorScheme: __colorScheme, lightModeTheme: __lightModeTheme, darkModeTheme: __darkModeTheme };
            };
            let appliedCount = __applyTheme(document) ? 1 : 0;
            appliedCount += globalThis.manabiApplyReaderThemeToEbookDocuments(__reason)?.appliedCount ?? 0;
            if (appliedCount > 0) {
                try { globalThis.manabiInvalidateEBookSlideSnapshots?.(`theme:${__reason}`, true); } catch (_) {}
            }
            return {
                colorScheme: __colorScheme,
                lightModeTheme: __lightModeTheme,
                darkModeTheme: __darkModeTheme,
                appliedCount,
                href: window.location?.href || null,
            };
        })();
        //# sourceURL=reader-theme-sync.js

        """
}

@MainActor
func applyReaderTheme(
    colorScheme: ColorScheme,
    lightModeTheme: LightModeTheme,
    darkModeTheme: DarkModeTheme,
    reason: String,
    hasAsyncCaller: Bool,
    evaluateJavaScript: ReaderSettingsJavaScriptEvaluator
) async {
    guard hasAsyncCaller else { return }
    let colorSchemeValue = colorScheme == .dark ? "dark" : "light"
    do {
        let reasonJSON = String(decoding: try JSONEncoder().encode(reason), as: UTF8.self)
        try await evaluateJavaScript(
            """
            (function() {
                const themeSyncReason = \(reasonJSON);
                const colorScheme = '\(colorSchemeValue)';
                const lightModeTheme = '\(lightModeTheme.rawValue)';
                const darkModeTheme = '\(darkModeTheme.rawValue)';
                return \(ReaderThemeJavaScript.source)
            })();
            //# sourceURL=lake-reader-theme-sync.js

            """,
            true
        )
    } catch is CancellationError {
        return
    } catch {
        print("Reader theme update failed: \(error)")
    }
}

@MainActor
func applyInitialReaderPresentationSettings(
    readerFontSize: Double?,
    colorScheme: ColorScheme,
    lightModeTheme: LightModeTheme,
    darkModeTheme: DarkModeTheme,
    hasAsyncCaller: Bool,
    evaluateJavaScript: ReaderSettingsJavaScriptEvaluator
) async {
    await syncReaderPaginationTrackingSettingsKey(
        readerFontSize: readerFontSize,
        lightModeTheme: lightModeTheme,
        darkModeTheme: darkModeTheme,
        reason: "initial",
        hasAsyncCaller: hasAsyncCaller,
        evaluateJavaScript: evaluateJavaScript
    )
    await applyAdaptiveReaderWidth(
        readerFontSize: readerFontSize,
        reason: "reader-width-initial",
        requestGeometryBake: readerFontSize == nil,
        hasAsyncCaller: hasAsyncCaller,
        evaluateJavaScript: evaluateJavaScript
    )
    await applyReaderTheme(
        colorScheme: colorScheme,
        lightModeTheme: lightModeTheme,
        darkModeTheme: darkModeTheme,
        reason: "initial",
        hasAsyncCaller: hasAsyncCaller,
        evaluateJavaScript: evaluateJavaScript
    )
    if let readerFontSize {
        await applyReaderFontSize(
            readerFontSize,
            readerFontSize: readerFontSize,
            lightModeTheme: lightModeTheme,
            darkModeTheme: darkModeTheme,
            reason: "font-size-initial",
            hasAsyncCaller: hasAsyncCaller,
            evaluateJavaScript: evaluateJavaScript
        )
    }
}

@MainActor
private func ebookToolbarBottomOffset(
    obscuredBottomInset: CGFloat,
    additionalBottomSafeAreaInset: CGFloat
) -> CGFloat {
    let obscuredBottomInset = max(0, obscuredBottomInset)
    let additionalBottomSafeAreaInset = max(0, additionalBottomSafeAreaInset)
    guard additionalBottomSafeAreaInset > 0 else { return obscuredBottomInset }
    // Keep the EPUB toolbar above the minimized-detent clearance, but bias it slightly downward
    // so the centered chapter-progress label is not needlessly floating above the sheet.
    let fullClearanceOffset = max(obscuredBottomInset, additionalBottomSafeAreaInset)
    return max(0, fullClearanceOffset - 4)
}

@MainActor
@discardableResult
func syncEbookViewerChromeInsets(
    key: ReaderEBookChromeInsetSynchronization.Key,
    synchronization: ReaderEBookChromeInsetSynchronization,
    isCurrent: @escaping ReaderEBookChromeInsetSynchronization.Check,
    evaluateJavaScript: @MainActor (_ script: String, _ continueWhile: @escaping ReaderEBookChromeInsetSynchronization.Check) async throws -> Void
) async -> Bool {
    guard key.pageURL.isEBookURL else { return false }
    let obscuredTopInset = key.top
    let toolbarBottomOffset = key.toolbarBottom
    let obscuredBottomInset = key.bottom
    let obscuredTopInsetCSS = "\(obscuredTopInset)px"
    let toolbarBottomOffsetCSS = "\(toolbarBottomOffset)px"
    let obscuredBottomInsetCSS = "\(obscuredBottomInset)px"
    return await synchronization.deliver(key: key, isCurrent: isCurrent) { revision, current in
        try await evaluateJavaScript(
            """
            (function() {
              const postMay8 = (_stage, _payload = {}) => {};
              const hasApplyFunction = typeof window.manabiApplyChromeInsets === 'function';
              const obscuredTopInset = '\(obscuredTopInsetCSS)';
              const toolbarBottomOffset = '\(toolbarBottomOffsetCSS)';
              const obscuredBottomInset = '\(obscuredBottomInsetCSS)';
              postMay8('before', {
                hasApplyFunction,
                previousInsets: window.__swiftUIWebViewObscuredInsets || null,
                obscuredTopInset,
                toolbarBottomOffset,
                obscuredBottomInset,
                revision: \(revision),
              });
              const appliedInsets = {
                obscuredTopInset,
                toolbarBottomOffset,
                obscuredBottomInset,
                source: 'native',
                revision: \(revision),
              };
              window.__swiftUIWebViewObscuredInsets = appliedInsets;
              if (hasApplyFunction) {
                window.manabiApplyChromeInsets(appliedInsets, 'native-sync');
                postMay8('after.applyFunction', { appliedInsets });
                return;
              }
              const targets = [document.documentElement, document.body].filter(Boolean);
              for (const target of targets) {
                target.style.setProperty('--mnb-reader-stage-top-inset', obscuredTopInset);
                target.style.setProperty('--mnb-toolbar-bottom-offset', toolbarBottomOffset);
              }
              const readerStage = document.getElementById('reader-stage');
              if (readerStage) {
                readerStage.style.top = obscuredTopInset;
                readerStage.style.bottom = 'var(--mnb-reader-stage-bottom-inset, 0px)';
              }
              postMay8('after.fallbackStyle', { appliedInsets });
            })();
            //# sourceURL=lake-reader-chrome-insets-sync.js

            """,
            current
        )
    }
}

fileprivate struct ThemeModifier: ViewModifier {
    @ScaledMetric(relativeTo: .body) private var defaultFontSize: CGFloat = Font.pointSize(for: Font.TextStyle.body) + 4
    let readerFontSize: Double?
    let lightModeTheme: LightModeTheme
    let darkModeTheme: DarkModeTheme
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.scenePhase) private var scenePhase
    @EnvironmentObject var scriptCaller: WebViewScriptCaller
    @EnvironmentObject var readerViewModel: ReaderViewModel

    private var resolvedReaderFontSize: Double {
        readerFontSize ?? Double(defaultFontSize)
    }

    private var initialReaderPresentationSettingsTaskID: String {
        [
            readerViewModel.state.pageURL.absoluteString,
            String(readerViewModel.state.hasReaderRenderReady),
            String(scriptCaller.hasAsyncCaller),
            String(resolvedReaderFontSize),
            colorScheme == .dark ? "dark" : "light",
            lightModeTheme.rawValue,
            darkModeTheme.rawValue,
        ].joined(separator: "|")
    }

    private var isCurrentPageEBook: Bool {
        readerViewModel.state.pageURL.scheme == "ebook"
    }

    private var isCurrentPageAboutBlank: Bool {
        let url = readerViewModel.state.pageURL
        return url.scheme?.caseInsensitiveCompare("about") == .orderedSame
            && url.host == nil
            && url.path.caseInsensitiveCompare("blank") == .orderedSame
    }

    private func applyFontSize(_ size: Double, reason: String) async {
        await applyReaderFontSize(
            size,
            readerFontSize: size,
            lightModeTheme: lightModeTheme,
            darkModeTheme: darkModeTheme,
            reason: reason,
            hasAsyncCaller: scriptCaller.hasAsyncCaller
        ) { js, duplicateInMultiTargetFrames in
            _ = try await scriptCaller.evaluateJavaScript(
                js,
                duplicateInMultiTargetFrames: duplicateInMultiTargetFrames
            )
        }
    }

    @MainActor
    private func applyTheme(reason: String) async {
        await applyReaderTheme(
            colorScheme: colorScheme,
            lightModeTheme: lightModeTheme,
            darkModeTheme: darkModeTheme,
            reason: reason,
            hasAsyncCaller: scriptCaller.hasAsyncCaller
        ) { js, duplicateInMultiTargetFrames in
            _ = try await scriptCaller.evaluateJavaScript(
                js,
                duplicateInMultiTargetFrames: duplicateInMultiTargetFrames
            )
        }
    }

    func body(content: Content) -> some View {
        content
            .onChange(of: lightModeTheme) { newValue in
                guard !isCurrentPageAboutBlank else { return }
                Task { @MainActor in
                    await applyReaderTheme(
                        colorScheme: colorScheme,
                        lightModeTheme: newValue,
                        darkModeTheme: darkModeTheme,
                        reason: "light-theme-change",
                        hasAsyncCaller: scriptCaller.hasAsyncCaller
                    ) { js, duplicateInMultiTargetFrames in
                        _ = try await scriptCaller.evaluateJavaScript(
                            js,
                            duplicateInMultiTargetFrames: duplicateInMultiTargetFrames
                        )
                    }
                    await requestReaderTrackingSectionGeometryBake(reason: "light-theme-change") { js, duplicateInMultiTargetFrames in
                        _ = try await scriptCaller.evaluateJavaScript(
                            js,
                            duplicateInMultiTargetFrames: duplicateInMultiTargetFrames
                        )
                    }
                }
            }
            .onChange(of: darkModeTheme) { newValue in
                guard !isCurrentPageAboutBlank else { return }
                Task { @MainActor in
                    await applyReaderTheme(
                        colorScheme: colorScheme,
                        lightModeTheme: lightModeTheme,
                        darkModeTheme: newValue,
                        reason: "dark-theme-change",
                        hasAsyncCaller: scriptCaller.hasAsyncCaller
                    ) { js, duplicateInMultiTargetFrames in
                        _ = try await scriptCaller.evaluateJavaScript(
                            js,
                            duplicateInMultiTargetFrames: duplicateInMultiTargetFrames
                        )
                    }
                    await requestReaderTrackingSectionGeometryBake(reason: "dark-theme-change") { js, duplicateInMultiTargetFrames in
                        _ = try await scriptCaller.evaluateJavaScript(
                            js,
                            duplicateInMultiTargetFrames: duplicateInMultiTargetFrames
                        )
                    }
                }
            }
            .onChange(of: colorScheme) { newValue in
                guard !isCurrentPageAboutBlank else { return }
                Task { @MainActor in
                    await applyReaderTheme(
                        colorScheme: newValue,
                        lightModeTheme: lightModeTheme,
                        darkModeTheme: darkModeTheme,
                        reason: "color-scheme-change",
                        hasAsyncCaller: scriptCaller.hasAsyncCaller
                    ) { js, duplicateInMultiTargetFrames in
                        _ = try await scriptCaller.evaluateJavaScript(
                            js,
                            duplicateInMultiTargetFrames: duplicateInMultiTargetFrames
                        )
                    }
                }
            }
            .onChange(of: scenePhase) { scenePhase in
                guard scenePhase == .active, !isCurrentPageAboutBlank else { return }
                Task { @MainActor in
                    await applyTheme(reason: "scene-active")
                }
            }
            .task(id: initialReaderPresentationSettingsTaskID) { @MainActor in
                guard !isCurrentPageEBook, !isCurrentPageAboutBlank else { return }
                await applyInitialReaderPresentationSettings(
                    readerFontSize: resolvedReaderFontSize,
                    colorScheme: colorScheme,
                    lightModeTheme: lightModeTheme,
                    darkModeTheme: darkModeTheme,
                    hasAsyncCaller: scriptCaller.hasAsyncCaller
                ) { js, duplicateInMultiTargetFrames in
                    _ = try await scriptCaller.evaluateJavaScript(
                        js,
                        duplicateInMultiTargetFrames: duplicateInMultiTargetFrames
                    )
                }
            }
            .onChange(of: readerFontSize) { newValue in
                guard !isCurrentPageAboutBlank else { return }
                let newValue = newValue ?? resolvedReaderFontSize
                Task { @MainActor in
                    await applyAdaptiveReaderWidth(
                        readerFontSize: newValue,
                        reason: "reader-width-change",
                        requestGeometryBake: false,
                        hasAsyncCaller: scriptCaller.hasAsyncCaller
                    ) { js, duplicateInMultiTargetFrames in
                        _ = try await scriptCaller.evaluateJavaScript(
                            js,
                            duplicateInMultiTargetFrames: duplicateInMultiTargetFrames
                        )
                    }
                    await applyFontSize(newValue, reason: "font-size-change")
                }
            }
    }
}

fileprivate struct PageMetadataModifier: ViewModifier {
    @EnvironmentObject var readerContent: ReaderContent
    @EnvironmentObject var readerViewModel: ReaderViewModel
    
    @MainActor
    private func metadataCommitFence() -> @Sendable () -> Bool {
        let selection = readerContent.makeSelectionCommitFence(requiring: readerContent.currentSelectionID)
        let caller = readerViewModel.scriptCaller
        guard let binding = caller.currentJavaScriptBindingToken else { return selection }
        guard let current = caller.makeJavaScriptBindingCommitFence(requiring: binding) else { return { false } }
        return { selection() && current() }
    }

    func body(content: Content) -> some View {
        content
            .onChange(of: readerViewModel.state.pageImageURL) { pageImageURL in
                guard !readerContent.isReaderProvisionallyNavigating else { return }
                guard let imageURL = pageImageURL,
                      let contentItem = readerContent.content,
                      contentItem.realm != nil else { return }
                let contentURL = contentItem.url
                guard contentURL == readerViewModel.state.pageURL else { return }
                let permitsCommit = metadataCommitFence()
                Task { @RealmBackgroundActor in
                    guard permitsCommit() else { return }
                    try await ReaderContentLoader.updateContent(
                        url: contentURL, permitsCommit: permitsCommit, shouldVisit: { $0.imageUrl == nil }
                    ) { item in
                        guard item.imageUrl == nil else { return false }
                        item.imageUrl = imageURL
                        return true
                    }
                }
            }
            .onChange(of: readerViewModel.state.pageTitle) { pageTitle in
                let viewModel = readerViewModel
                let expectedURL = viewModel.state.pageURL
                let permitsCommit = metadataCommitFence()
                Task { @MainActor in
                    guard permitsCommit(), viewModel.state.pageTitle == pageTitle else { return }
                    try await viewModel.pageMetadataUpdated(title: pageTitle, expectedDocumentURL: expectedURL,
                                                            permitsCommit: permitsCommit)
                }
            }
    }
}

fileprivate struct ReaderStateChangeModifier: ViewModifier {
    @EnvironmentObject var readerContent: ReaderContent
    @EnvironmentObject var readerViewModel: ReaderViewModel
    
    func body(content: Content) -> some View {
        content
            .onChange(of: readerViewModel.state) { [oldState = readerViewModel.state] state in
                if readerContent.isReaderProvisionallyNavigating != state.isProvisionallyNavigating {
                    readerContent.isReaderProvisionallyNavigating = state.isProvisionallyNavigating
                }
                
                //            if !state.isLoading && !state.isProvisionallyNavigating, oldState.pageURL != state.pageURL, readerContent.content.url != state.pageURL {
                // May be from replaceState or pushState
                // TODO: Improve replaceState support
                //                onNavigationCommitted(state: state)
                //            }
            }
    }
}

fileprivate struct ReaderHeaderMediaSyncID: Equatable {
    let readerPageURL: URL
    let contentCompoundKey: String?
    let hasAuthoredVoiceAudio: Bool
    let hasPlayableVoiceAudio: Bool
    let hasRecordedAudio: Bool
    let hasPreparedAITTS: Bool
    let isPlaying: Bool
    let playbackSource: String
    let lastRenderedURL: URL?
    let webViewPageURL: URL
    let hasReaderRenderReady: Bool
}

fileprivate struct ReaderMediaPlayerViewModifier: ViewModifier {
    @EnvironmentObject var readerContent: ReaderContent
    @EnvironmentObject var readerMediaPlayerViewModel: ReaderMediaPlayerViewModel
    @EnvironmentObject var readerModeViewModel: ReaderModeViewModel
    @EnvironmentObject var readerViewModel: ReaderViewModel
    @EnvironmentObject var scriptCaller: WebViewScriptCaller
    
    func body(content: Content) -> some View {
        content
            .task(id: readerHeaderMediaSyncID) {
                await syncReaderHeaderMediaButton(reason: "task")
            }
            .onChange(of: readerMediaPlayerViewModel.audioURLs) { audioURLs in
                Task { @MainActor in
                    guard readerMediaPlayerViewModel.playbackSource == .recordedAudio,
                          readerMediaPlayerViewModel.audioURLs == audioURLs else { return }
                    if !readerMediaPlayerViewModel.hasRecordedAudio {
                        readerMediaPlayerViewModel.isMediaPlayerPresented = false
                    }
                    await syncReaderHeaderMediaButton(reason: "audioURLs")
                }
            }
            .onChange(of: readerMediaPlayerViewModel.isPlaying) { _ in
                Task { @MainActor in
                    await syncReaderHeaderMediaButton(reason: "isPlaying")
                }
            }
            .onChange(of: readerMediaPlayerViewModel.playbackSource) { _ in
                Task { @MainActor in
                    await syncReaderHeaderMediaButton(reason: "playbackSource")
                }
            }
            .onChange(of: readerModeViewModel.lastRenderedURL) { _ in
                Task { @MainActor in
                    await syncReaderHeaderMediaButton(reason: "readerModeRendered")
                }
            }
            .onChange(of: readerViewModel.state.pageURL) { _ in
                Task { @MainActor in
                    await syncReaderHeaderMediaButton(reason: "webViewPageURL")
                }
            }
            .onChange(of: readerViewModel.state.hasReaderRenderReady) { _ in
                Task { @MainActor in
                    await syncReaderHeaderMediaButton(reason: "renderReady")
                }
            }
    }

    private var readerHeaderMediaSyncID: ReaderHeaderMediaSyncID {
        let content = readerContent.validCachedContent
        return ReaderHeaderMediaSyncID(
            readerPageURL: readerContent.pageURL,
            contentCompoundKey: content?.compoundKey,
            hasAuthoredVoiceAudio: content?.hasAuthoredVoiceAudio ?? false,
            hasPlayableVoiceAudio: content?.hasAudio ?? false,
            hasRecordedAudio: readerMediaPlayerViewModel.hasRecordedAudio,
            hasPreparedAITTS: readerMediaPlayerViewModel.hasPreparedAITTS,
            isPlaying: readerMediaPlayerViewModel.isPlaying,
            playbackSource: readerMediaPlayerViewModel.playbackSource.rawValue,
            lastRenderedURL: readerModeViewModel.lastRenderedURL,
            webViewPageURL: readerViewModel.state.pageURL,
            hasReaderRenderReady: readerViewModel.state.hasReaderRenderReady
        )
    }

    @MainActor
    private func syncReaderHeaderMediaButton(reason: String) async {
        guard scriptCaller.hasAsyncCaller else {
            return
        }
        let isPlaying = readerMediaPlayerViewModel.isPlaying
        let webViewPageURL = readerViewModel.state.pageURL
        let content = readerContent.validCachedContent
        let contentURL = content?.url ?? readerContent.pageURL
        let contentCanonicalURL = contentURL.canonicalReaderContentURLForHotfix()
        let renderedCanonicalURL = readerModeViewModel.lastRenderedURL?.canonicalReaderContentURLForHotfix()
        let isReaderModeContent = (content?.isReaderModeByDefault ?? false)
            || readerModeViewModel.isReaderMode
            || readerModeViewModel.pendingReaderModeURL != nil
            || renderedCanonicalURL == contentCanonicalURL
        let availability = ReaderAudioAvailabilitySnapshot(
            contentURL: content?.url,
            pageURL: webViewPageURL,
            isReaderModeContent: isReaderModeContent,
            recordedAudioURLs: content?.hasAuthoredVoiceAudio == true
                ? content?.playableVoiceAudioURLs ?? []
                : readerMediaPlayerViewModel.audioURLs
        )
        let hasRecordedAudio = availability.hasRecordedAudio
        let ttsAvailable = availability.canReadAloud
        let usesTTS = readerMediaPlayerViewModel.playbackSource == .aiTextToSpeech || (!hasRecordedAudio && ttsAvailable)
        let mediaAvailable = availability.hasAnyPlayableAudio
            || readerMediaPlayerViewModel.hasPreparedAITTS
        if isReaderModeContent {
            guard !webViewPageURL.isReaderURLLoaderURL else {
                return
            }
            guard renderedCanonicalURL == contentCanonicalURL || readerViewModel.state.hasReaderRenderReady else {
                return
            }
        }
        do {
            try await scriptCaller.evaluateJavaScript(
                """
                window.manabiSyncReaderHeaderMediaButton?.({
                    mediaAvailable: \(mediaAvailable ? "true" : "false"),
                    isPlaying: \(isPlaying ? "true" : "false"),
                    usesTTS: \(usesTTS ? "true" : "false"),
                    reason: '\(reason)'
                });
                """,
                duplicateInMultiTargetFrames: true
            )
        } catch {
        }
    }
}

fileprivate struct ReaderLoadingOverlayModifier: ViewModifier {
    let isEnabled: Bool

    @EnvironmentObject var readerContent: ReaderContent
    @EnvironmentObject var readerModeViewModel: ReaderModeViewModel
    @EnvironmentObject var readerViewModel: ReaderViewModel
    
    func body(content: Content) -> some View {
        WithPerceptionTracking {
            if isEnabled {
                let currentCanonicalURL = readerContent.pageURL
                    .canonicalReaderContentURLForHotfix()
                let renderedCanonicalURL = readerModeViewModel.lastRenderedURL?
                    .canonicalReaderContentURLForHotfix()
                let webViewPageURL = readerViewModel.state.pageURL
                let webViewShowingNonLoaderPage =
                    !webViewPageURL.isNativeReaderView
                    && !webViewPageURL.isReaderURLLoaderURL
                let expectsReaderModeCompletion =
                    (readerContent.content?.isReaderModeByDefault ?? false)
                    || readerModeViewModel.pendingReaderModeURL != nil
                    || readerModeViewModel.expectedSyntheticReaderLoaderURL
                        != nil
                    || readerModeViewModel.isReaderModeLoading
                    || readerContent.isRenderingReaderHTML
                let webViewHasReaderRenderReady = readerViewModel.state
                    .hasReaderRenderReady
                let hasRenderedCurrentPage =
                    renderedCanonicalURL == currentCanonicalURL
                    && renderedCanonicalURL != nil
                    && webViewShowingNonLoaderPage
                let hasVisibleContent =
                    hasRenderedCurrentPage
                    || (
                        webViewShowingNonLoaderPage
                        && expectsReaderModeCompletion
                        && webViewHasReaderRenderReady
                    )
                    || (
                        readerContent.content != nil
                        && webViewShowingNonLoaderPage
                        && !readerContent.isReaderProvisionallyNavigating
                        && !readerContent.isRenderingReaderHTML
                    )
                let shouldShowOverlay =
                    readerModeViewModel.isReaderModeLoading
                    && !hasVisibleContent
                let failure = readerModeViewModel.currentPreparationFailure()
                content.modifier(
                    ReaderLoadingProgressOverlayViewModifier(
                        isLoading: shouldShowOverlay,
                        failureMessage: failure?.message,
                        retry: {
                            if let failure { readerModeViewModel.retryPreparation(failureID: failure.id) }
                        }
                    )
                )
            } else {
                content
            }
        }
//            .overlay { Text(readerModeViewModel.isReaderModeLoading ? "read" : "") }
//            .overlay {
//                Text(readerModeViewModel.isReaderModeLoading.description)
//                    .font(.title)
//            }
    }
}

public struct WebViewNavigatorEnvironmentKey: EnvironmentKey {
    public static var defaultValue = WebViewNavigator()
}

public extension EnvironmentValues {
    // the new key path to access your object (\.object)
    var webViewNavigator: WebViewNavigator {
        get { self[WebViewNavigatorEnvironmentKey.self] }
        set { self[WebViewNavigatorEnvironmentKey.self] = newValue }
    }

    var readerReservedTopChromeInset: CGFloat {
        get { self[ReaderReservedTopChromeInsetEnvironmentKey.self] }
        set { self[ReaderReservedTopChromeInsetEnvironmentKey.self] = newValue }
    }
}

public struct ReaderReservedTopChromeInsetEnvironmentKey: EnvironmentKey {
    public static let defaultValue: CGFloat = 0
}

enum ReaderContentSelectionOpenAction: Equatable {
    case recordHistoryVisit
    case navigate

    static func resolve(
        contentURL: URL,
        currentPageURL: URL
    ) -> ReaderContentSelectionOpenAction {
        contentURL.matchesReaderURL(currentPageURL)
            ? .recordHistoryVisit
            : .navigate
    }
}

/// Separates a refused load from a request accepted by the navigator.
/// Acceptance includes requests queued before native attachment.
public enum ReaderContentLoadResult: Equatable, Sendable {
    case suppressed
    case issued(WebViewNavigator.NavigationDispatchReceipt)
}

public extension WebViewNavigator {
    @MainActor
    func openReaderContentSelection(
        _ content: any ReaderContentProtocol,
        currentPageURL: URL,
        readerModeViewModel: ReaderModeViewModel?,
        source: String = "WebViewNavigator.openReaderContentSelection"
    ) async throws {
        try Task.checkCancellation()
        // An already-mounted selection still replaces any pending resolver.
        beginNavigationIntent()
        switch ReaderContentSelectionOpenAction.resolve(
            contentURL: content.url,
            currentPageURL: currentPageURL
        ) {
        case .recordHistoryVisit:
            try await ReaderContentLoader.recordHistoryVisit(
                for: content,
                source: "\(source).alreadyLoaded"
            )
        case .navigate:
            try await load(
                content: content,
                readerModeViewModel: readerModeViewModel
            )
        }
    }

    /// Injects browser history (unlike loadHTMLWithBaseURL)
    @MainActor
    func load(
        content: any ReaderContentProtocol,
        readerFileManager: ReaderFileManager = ReaderFileManager.shared,
        readerModeViewModel: ReaderModeViewModel?,
        shouldLoad: @MainActor () -> Bool = { true },
        willDispatchLoad: @MainActor () -> Void = {},
        didDispatchLoad: @MainActor () -> Void = {}
    ) async throws {
        try await loadResolvedContent(
            content: content,
            readerModeViewModel: readerModeViewModel,
            shouldLoad: shouldLoad,
            willDispatchLoad: willDispatchLoad,
            didDispatchLoad: didDispatchLoad,
            resolveURL: {
                try await ReaderContentLoader.load(content: content, readerFileManager: readerFileManager)
            }
        )
    }

    /// The receipt callback runs synchronously when the navigator accepts the
    /// request. Check current receipt and source ownership before revealing it.
    @MainActor
    func load(
        content: any ReaderContentProtocol,
        readerFileManager: ReaderFileManager = ReaderFileManager.shared,
        readerModeViewModel: ReaderModeViewModel?,
        shouldLoad: @MainActor () -> Bool = { true },
        willDispatchLoad: @MainActor () -> Void = {},
        forceReload: Bool = false,
        continuing recoveryIntent: NavigationIntent? = nil,
        didDispatchLoad: @MainActor (NavigationDispatchReceipt) -> Void
    ) async throws -> ReaderContentLoadResult {
        try await loadResolvedContent(
            content: content,
            readerModeViewModel: readerModeViewModel,
            shouldLoad: shouldLoad,
            willDispatchLoad: willDispatchLoad,
            forceReload: forceReload,
            continuing: recoveryIntent,
            revalidateAdmissionBeforeDispatch: true,
            didDispatchLoad: didDispatchLoad,
            resolveURL: {
                try await ReaderContentLoader.load(content: content, readerFileManager: readerFileManager)
            }
        )
    }

    @MainActor
    internal func loadResolvedContent(
        content: any ReaderContentProtocol,
        readerModeViewModel: ReaderModeViewModel?,
        shouldLoad: @MainActor () -> Bool,
        willDispatchLoad: @MainActor () -> Void = {},
        didDispatchLoad: @MainActor () -> Void,
        resolveURL: @MainActor () async throws -> URL?
    ) async throws {
        guard !Task.isCancelled else { return }
        do {
            _ = try await loadResolvedContent(
                content: content,
                readerModeViewModel: readerModeViewModel,
                shouldLoad: shouldLoad,
                willDispatchLoad: willDispatchLoad,
                didDispatchLoad: { _ in didDispatchLoad() },
                resolveURL: resolveURL
            )
        } catch is CancellationError where Task.isCancelled {
            // Retiring the presenting task is a normal end to a legacy load.
            return
        }
    }

    /// Shared execution path; the resolver permits deterministic suspension tests
    /// without replacing navigation or presentation effects with a model.
    @MainActor
    internal func loadResolvedContent(
        content: any ReaderContentProtocol,
        readerModeViewModel: ReaderModeViewModel?,
        shouldLoad: @MainActor () -> Bool,
        willDispatchLoad: @MainActor () -> Void = {},
        forceReload: Bool = false,
        continuing recoveryIntent: NavigationIntent? = nil,
        revalidateAdmissionBeforeDispatch: Bool = false,
        didDispatchLoad: @MainActor (NavigationDispatchReceipt) -> Void = { _ in },
        resolveURL: @MainActor () async throws -> URL?
    ) async throws -> ReaderContentLoadResult {
        try Task.checkCancellation()
        // Reserve before resolving so a newer selection of the same URL wins.
        // Recovery continues the lost document's intent.
        let intent = recoveryIntent ?? beginNavigationIntent()
        guard isCurrent(intent) else { return .suppressed }
        let beginSnapshot = debugLoadSnapshot
        let resolvedURL: URL?
        do {
            resolvedURL = try await resolveURL()
        } catch {
            if revalidateAdmissionBeforeDispatch && !isCurrent(intent) { return .suppressed }
            throw error
        }
        guard let url = resolvedURL else { return .suppressed }
        try Task.checkCancellation()
        // Legacy callers use shouldLoad to publish a one-shot accepted hint.
        guard isCurrent(intent), shouldLoad(), isCurrent(intent) else { return .suppressed }
        let loadSnapshot = debugLoadSnapshot
        let targetStillCurrent =
            loadSnapshot.currentWebViewURL == url.absoluteString
            || loadSnapshot.lastRequestURL == url.absoluteString
            || loadSnapshot.lastDataLoadBaseURL == url.absoluteString
            || loadSnapshot.lastHTMLBaseURL == url.absoluteString
        if targetStillCurrent && loadSnapshot.isLoading && !forceReload { return .suppressed }
        let navigatorMovedSinceBegin =
            beginSnapshot.currentWebViewURL != loadSnapshot.currentWebViewURL
            || beginSnapshot.lastRequestURL != loadSnapshot.lastRequestURL
            || beginSnapshot.lastDataLoadBaseURL != loadSnapshot.lastDataLoadBaseURL
            || beginSnapshot.lastHTMLBaseURL != loadSnapshot.lastHTMLBaseURL
        if navigatorMovedSinceBegin && !targetStillCurrent { return .suppressed }

        if let readerModeViewModel {
            if url.isHTTP || url.isFileURL || url.isSnippetURL || url.isReaderURLLoaderURL {
                readerModeViewModel.readerModeLoading(content.isReaderModeByDefault || url.isReaderURLLoaderURL)
            }
            if let onWillLoad = readerModeViewModel.onWillLoadReaderContentURL {
                guard isCurrent(intent) else { return .suppressed }
                if revalidateAdmissionBeforeDispatch {
                    try Task.checkCancellation()
                    guard shouldLoad(), isCurrent(intent) else { return .suppressed }
                }
                onWillLoad(url)
            }
        }
        guard isCurrent(intent) else { return .suppressed }
        if revalidateAdmissionBeforeDispatch {
            try Task.checkCancellation()
            guard shouldLoad(), isCurrent(intent) else { return .suppressed }
        }
        willDispatchLoad()
        guard isCurrent(intent) else { return .suppressed }
        if revalidateAdmissionBeforeDispatch {
            try Task.checkCancellation()
            guard shouldLoad(), isCurrent(intent) else { return .suppressed }
        }
        switch dispatch(URLRequest(url: url), for: intent) {
        case .refused:
            return .suppressed
        case .issued(let receipt):
            didDispatchLoad(receipt)
            return .issued(receipt)
        }
    }
}

public struct Reader: View {
    var persistentWebViewID: String? = nil
    var forceReaderModeWhenAvailable = false
//    var obscuredInsets: EdgeInsets? = nil
    var bounces = true
    var additionalTopSafeAreaInset: CGFloat? = nil
    var additionalLeadingSafeAreaInset: CGFloat? = nil
    var additionalBottomSafeAreaInset: CGFloat? = nil
    var ebookChromeBottomSafeAreaInset: CGFloat? = nil
    var ignoresSampledTopObscuredInset = false
    var hidesTopScrollEdgeEffect = false
    var showsLoadingOverlay = true
    let schemeHandlers: [(WKURLSchemeHandler, String)]
    let onNavigationCommitted: ((WebViewState) async throws -> Void)?
    let onNavigationFinished: ((WebViewState) -> Void)?
    let onNavigationFailed: ((WebViewState) -> Void)?
    let onDocumentContextInvalidated: (@MainActor (WebViewState, WebViewDocumentContextInvalidationReason) -> Void)?
    let onURLChanged: ((WebViewState) async throws -> Void)?
    let onScrollBottomStateChanged: (@MainActor (Bool) -> Void)?
    let shouldSuppressNativeDownwardNavigationHide: (@MainActor @Sendable () -> Bool)?
    @Binding var hideNavigationDueToScroll: Bool
    @Binding var textSelection: String?
    var buildMenu: BuildMenuType?
    
    @EnvironmentObject private var readerContent: ReaderContent
    @EnvironmentObject private var readerViewModel: ReaderViewModel
    @EnvironmentObject private var scriptCaller: WebViewScriptCaller
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.readerReservedTopChromeInset) private var reservedTopChromeInset
    @AppStorage("lightModeTheme") private var lightModeTheme: LightModeTheme = .white
    @AppStorage("darkModeTheme") private var darkModeTheme: DarkModeTheme = .black
    @AppStorage("readerFontSize") private var readerFontSize: Double?
    
    @StateObject private var ebookChromeInsetSynchronization = ReaderEBookChromeInsetSynchronization()
    @StateObject private var titleSynchronization = ReaderTitleSynchronization()
    @State private var titleProjectionEventRevision: UInt64 = 0
    @State private var obscuredInsets: EdgeInsets? = nil
    @State private var obscuredGeometryWasLandscapePhone = false
    
    public init(
        persistentWebViewID: String? = nil,
        forceReaderModeWhenAvailable: Bool = false,
//        obscuredInsets: EdgeInsets? = nil,
        bounces: Bool = true,
        additionalTopSafeAreaInset: CGFloat? = nil,
        additionalLeadingSafeAreaInset: CGFloat? = nil,
        additionalBottomSafeAreaInset: CGFloat? = nil,
        ebookChromeBottomSafeAreaInset: CGFloat? = nil,
        ignoresSampledTopObscuredInset: Bool = false,
        hidesTopScrollEdgeEffect: Bool = false,
        showsLoadingOverlay: Bool = true,
        schemeHandlers: [(WKURLSchemeHandler, String)] = [],
        onNavigationCommitted: ((WebViewState) async throws -> Void)? = nil,
        onNavigationFinished: ((WebViewState) -> Void)? = nil,
        onNavigationFailed: ((WebViewState) -> Void)? = nil,
        onDocumentContextInvalidated: (@MainActor (WebViewState, WebViewDocumentContextInvalidationReason) -> Void)? = nil,
        onURLChanged: ((WebViewState) async throws -> Void)? = nil,
        onScrollBottomStateChanged: (@MainActor (Bool) -> Void)? = nil,
        shouldSuppressNativeDownwardNavigationHide: (@MainActor @Sendable () -> Bool)? = nil,
        hideNavigationDueToScroll: Binding<Bool> = .constant(false),
        textSelection: Binding<String?>? = nil,
        buildMenu: BuildMenuType? = nil
    ) {
        self.persistentWebViewID = persistentWebViewID
        self.forceReaderModeWhenAvailable = forceReaderModeWhenAvailable
//        self.obscuredInsets = obscuredInsets
        self.bounces = bounces
        self.additionalTopSafeAreaInset = additionalTopSafeAreaInset
        self.additionalLeadingSafeAreaInset = additionalLeadingSafeAreaInset
        self.additionalBottomSafeAreaInset = additionalBottomSafeAreaInset
        self.ebookChromeBottomSafeAreaInset = ebookChromeBottomSafeAreaInset
        self.ignoresSampledTopObscuredInset = ignoresSampledTopObscuredInset
        self.hidesTopScrollEdgeEffect = hidesTopScrollEdgeEffect
        self.showsLoadingOverlay = showsLoadingOverlay
        self.schemeHandlers = schemeHandlers
        self.onNavigationCommitted = onNavigationCommitted
        self.onNavigationFinished = onNavigationFinished
        self.onNavigationFailed = onNavigationFailed
        self.onDocumentContextInvalidated = onDocumentContextInvalidated
        self.onURLChanged = onURLChanged
        self.onScrollBottomStateChanged = onScrollBottomStateChanged
        self.shouldSuppressNativeDownwardNavigationHide = shouldSuppressNativeDownwardNavigationHide
        _hideNavigationDueToScroll = hideNavigationDueToScroll
        _textSelection = textSelection ?? .constant(nil)
        self.buildMenu = buildMenu
    }
    
    public var body: some View {
        let pageURL = readerContent.content?.url ?? readerContent.pageURL
        let statusBarFadeBackgroundColor = readerThemeBackgroundColor(
            colorScheme: colorScheme,
            lightModeTheme: lightModeTheme,
            darkModeTheme: darkModeTheme
        )
        let sampledTopInset = max(0, obscuredInsets?.top ?? 0)
        let effectiveSampledTopInset: CGFloat = {
            guard ignoresSampledTopObscuredInset else { return sampledTopInset }
#if os(iOS)
            let fallbackTopInset = max(0, currentWindowTopSafeAreaInset())
            let clampedSampledInset = sampledTopInset > 0 ? min(sampledTopInset, 88) : 0
            return max(fallbackTopInset, clampedSampledInset)
#else
            return 0
#endif
        }()
        let rawSampledBottomInset = max(0, obscuredInsets?.bottom ?? 0)
        let sampledBottomInset = pageURL.isEBookURL ? 0 : rawSampledBottomInset
        let effectiveObscuredInsets: EdgeInsets? = {
            if ignoresSampledTopObscuredInset {
                return EdgeInsets(
                    top: effectiveSampledTopInset,
                    leading: obscuredInsets?.leading ?? 0,
                    bottom: sampledBottomInset,
                    trailing: obscuredInsets?.trailing ?? 0
                )
            }
            guard pageURL.isEBookURL else {
                return obscuredInsets
            }
            return EdgeInsets(
                top: effectiveSampledTopInset,
                leading: obscuredInsets?.leading ?? 0,
                bottom: sampledBottomInset,
                trailing: obscuredInsets?.trailing ?? 0
            )
        }()
        let explicitTopInset = max(
            0,
            additionalTopSafeAreaInset ?? 0,
            reservedTopChromeInset
        )
        let effectiveTopInset = pageURL.isEBookURL
            ? max(explicitTopInset, effectiveSampledTopInset)
            : explicitTopInset
        let additionalLeadingInset = max(0, additionalLeadingSafeAreaInset ?? 0)
        let additionalBottomInset = pageURL.isEBookURL
            ? 0
            : max(0, additionalBottomSafeAreaInset ?? 0)
        let ebookChromeBottomInset = max(
            sampledBottomInset,
            additionalBottomInset,
            max(0, ebookChromeBottomSafeAreaInset ?? 0)
        )
        let ebookChromeExtraBottomInset = max(0, ebookChromeBottomInset - sampledBottomInset)
        let effectiveBottomInset = pageURL.isEBookURL
            ? ebookChromeBottomInset
            : max(sampledBottomInset, additionalBottomInset)
        let toolbarReferenceBottomInset = pageURL.isEBookURL
            ? ebookChromeBottomInset
            : effectiveBottomInset
        let effectiveToolbarBottomOffset = ebookToolbarBottomOffset(
            obscuredBottomInset: toolbarReferenceBottomInset,
            additionalBottomSafeAreaInset: additionalBottomInset
        )
        let titleSnapshot = readerContent.captureTitleSnapshot()
        let titleTaskID = ReaderTitleSynchronizationTaskID(
            source: titleSnapshot?.identity, binding: scriptCaller.currentJavaScriptBindingToken,
            nativePageURL: readerContent.pageURL, renderedURL: readerViewModel.state.pageURL,
            renderReady: readerViewModel.state.hasReaderRenderReady,
            provisionallyNavigating: readerContent.isReaderProvisionallyNavigating
                || readerViewModel.state.isProvisionallyNavigating,
            eventRevision: titleProjectionEventRevision)
        let insetNativePageURL = readerContent.pageURL
        let insetBinding = scriptCaller.currentJavaScriptBindingToken
        let insetRenderedURL = readerViewModel.state.pageURL
        let insetCachedContentURL = readerContent.cachedContentURL
        let chromeInsetKey = insetBinding.map {
            ReaderEBookChromeInsetSynchronization.Key(
                pageURL: pageURL, renderedURL: insetRenderedURL,
                cachedContentURL: insetCachedContentURL, binding: $0,
                top: max(0, effectiveTopInset), toolbarBottom: max(0, effectiveToolbarBottomOffset),
                bottom: max(0, effectiveBottomInset), resyncID: readerViewModel.ebookChromeInsetsResyncID)
        }
        let chromeInsetsTaskID = ReaderEBookChromeInsetsTaskID(
            key: chromeInsetKey, nativePageURL: insetNativePageURL,
            additionalLeadingInset: additionalLeadingInset,
            hasAsyncCaller: scriptCaller.hasAsyncCaller,
            renderReady: readerViewModel.state.hasReaderRenderReady,
            provisionallyNavigating: readerViewModel.state.isProvisionallyNavigating
                || readerContent.isReaderProvisionallyNavigating)
        //            VStack(spacing: 0) {
        ReaderWebView(
            persistentWebViewID: persistentWebViewID,
            obscuredInsets: effectiveObscuredInsets,
            usesEBookChromeInsets: pageURL.isEBookURL,
            bounces: bounces,
            additionalTopSafeAreaInset: effectiveTopInset,
            additionalLeadingSafeAreaInset: additionalLeadingInset,
            additionalBottomSafeAreaInset: pageURL.isEBookURL ? 0 : additionalBottomSafeAreaInset,
            hidesTopScrollEdgeEffect: hidesTopScrollEdgeEffect,
            schemeHandlers: schemeHandlers,
            onNavigationCommitted: onNavigationCommitted,
            onNavigationFinished: onNavigationFinished,
            onNavigationFailed: onNavigationFailed,
            onDocumentContextInvalidated: onDocumentContextInvalidated,
            onURLChanged: onURLChanged,
            onScrollBottomStateChanged: onScrollBottomStateChanged,
            shouldSuppressNativeDownwardNavigationHide: shouldSuppressNativeDownwardNavigationHide,
            hideNavigationDueToScroll: $hideNavigationDueToScroll,
            textSelection: $textSelection,
            buildMenu: buildMenu,
            lightModeTheme: lightModeTheme,
            darkModeTheme: darkModeTheme
        )
#if os(iOS)
        .readerStatusBarFadeForCurrentDevice(
            top: pageURL.isEBookURL ? 0 : effectiveSampledTopInset,//    + 8 + 2)
            backgroundColor: statusBarFadeBackgroundColor
        )
#endif
        .readerWebViewSafeAreaExpansionForCurrentDevice()
        .background {
            GeometryReader { geometry in
                WithPerceptionTracking {
#if os(iOS)
                    let isLandscapePhone = UIDevice.current.userInterfaceIdiom == .phone
                        && geometry.size.width > geometry.size.height
#else
                    let isLandscapePhone = false
#endif
                    let obscuredGeometry = ReaderObscuredGeometry(
                        safeAreaInsets: geometry.safeAreaInsets,
                        isLandscapePhone: isLandscapePhone
                    )
                    let currentPageURL = pageURL
                    let currentObscuredInsets = obscuredInsets
                    let currentHideNavigationDueToScroll = hideNavigationDueToScroll
                    Color.clear
#if DEBUG
                        // WKWebView's macOS accessibility frame reports its
                        // unobscured document viewport even when SwiftUI has
                        // expanded the rendered surface beneath native chrome.
                        // Expose the post-expansion geometry so UI tests can
                        // verify the surface separately from document insets.
                        .accessibilityElement(children: .ignore)
                        .accessibilityIdentifier("ReaderWebView.Surface")
#endif
                        .onAppear {
                            let safeAreaInsets = obscuredGeometry.safeAreaInsets
                            var sampledInsets = EdgeInsets(
                                top: max(0, safeAreaInsets.top),
                                leading: max(0, safeAreaInsets.leading),
                                bottom: max(0, safeAreaInsets.bottom),
                                trailing: max(0, safeAreaInsets.trailing)
                            )
                            if currentPageURL.isEBookURL {
#if os(iOS)
                                let windowTopSafeAreaInset = currentWindowTopSafeAreaInset()
#else
                                let windowTopSafeAreaInset: CGFloat = 0
#endif
                                sampledInsets.top = EBookViewportStabilityCoordinator.acceptedSampledTopInset(
                                    current: sampledInsets.top,
                                    previous: currentObscuredInsets?.top,
                                    isLandscapePhone: obscuredGeometry.isLandscapePhone,
                                    wasLandscapePhone: obscuredGeometryWasLandscapePhone,
                                    preservesPreviousWhenDecreasing: currentHideNavigationDueToScroll,
                                    windowTopSafeAreaInset: windowTopSafeAreaInset
                                )
                            } else if explicitTopInset > 0,
                                      sampledInsets.top > explicitTopInset {
                                sampledInsets.top = explicitTopInset
                            }
                            obscuredGeometryWasLandscapePhone = obscuredGeometry.isLandscapePhone
                            obscuredInsets = sampledInsets
                        }
                        .onChange(of: obscuredGeometry) { obscuredGeometry in
                            let safeAreaInsets = obscuredGeometry.safeAreaInsets
                            var sampledInsets = EdgeInsets(
                                top: max(0, safeAreaInsets.top),
                                leading: max(0, safeAreaInsets.leading),
                                bottom: max(0, safeAreaInsets.bottom),
                                trailing: max(0, safeAreaInsets.trailing)
                            )
                            let previousInsets = obscuredInsets
                            if currentPageURL.isEBookURL {
#if os(iOS)
                                let windowTopSafeAreaInset = currentWindowTopSafeAreaInset()
#else
                                let windowTopSafeAreaInset: CGFloat = 0
#endif
                                sampledInsets.top = EBookViewportStabilityCoordinator.acceptedSampledTopInset(
                                    current: sampledInsets.top,
                                    previous: previousInsets?.top,
                                    isLandscapePhone: obscuredGeometry.isLandscapePhone,
                                    wasLandscapePhone: obscuredGeometryWasLandscapePhone,
                                    preservesPreviousWhenDecreasing: currentHideNavigationDueToScroll,
                                    windowTopSafeAreaInset: windowTopSafeAreaInset
                                )
                            } else {
                                if explicitTopInset > 0,
                                   sampledInsets.top > explicitTopInset {
                                    sampledInsets.top = explicitTopInset
                                }
                                if let previousInsets,
                                   previousInsets.top > 0,
                                   sampledInsets.top > previousInsets.top {
                                    sampledInsets.top = previousInsets.top
                                }
                            }
                            obscuredGeometryWasLandscapePhone = obscuredGeometry.isLandscapePhone
                            obscuredInsets = sampledInsets
                        }
                }
            }
        }
        //            }
        //#if os(iOS)
        //            .edgesIgnoringSafeArea([.top, .bottom])
        //            .ignoresSafeArea(.all, edges: [.top, .bottom])
        //#endif
//                .ignoresSafeArea(.all, edges: [.top, .bottom])
        .modifier(ReaderLoadingOverlayModifier(
            isEnabled: showsLoadingOverlay
        ))
        .modifier(ReaderMessageHandlersViewModifier(
            forceReaderModeWhenAvailable: forceReaderModeWhenAvailable,
            hideNavigationDueToScroll: $hideNavigationDueToScroll
        ))
        .modifier(ReaderStateChangeModifier())
        .modifier(ThemeModifier(
            readerFontSize: readerFontSize,
            lightModeTheme: lightModeTheme,
            darkModeTheme: darkModeTheme
        ))
        .modifier(PageMetadataModifier())
        .modifier(ReaderMediaPlayerViewModifier())
        .task(id: chromeInsetsTaskID) { @MainActor in
            guard !Task.isCancelled else { return }
            guard let key = chromeInsetsTaskID.key, key.pageURL.isEBookURL,
                  chromeInsetsTaskID.hasAsyncCaller, !chromeInsetsTaskID.provisionallyNavigating else {
                ebookChromeInsetSynchronization.retire()
                return
            }
            let caller = scriptCaller
            let content = readerContent
            let viewModel = readerViewModel
            await syncEbookViewerChromeInsets(
                key: key, synchronization: ebookChromeInsetSynchronization,
                isCurrent: {
                    caller.currentJavaScriptBindingToken == key.binding
                        && content.pageURL == chromeInsetsTaskID.nativePageURL
                        && content.cachedContentURL == key.cachedContentURL
                        && viewModel.state.pageURL == key.renderedURL
                        && viewModel.ebookChromeInsetsResyncID == key.resyncID
                        && !content.isReaderProvisionallyNavigating
                        && !viewModel.state.isProvisionallyNavigating
                }
            ) { js, current in
                _ = try await caller.evaluateJavaScriptInMultiTargetFrames(
                    js, propagatesFrameErrors: true, continueWhile: current)
            }
        }
        .onDisappear { ebookChromeInsetSynchronization.retire() }
        .onReceive(readerContent.titleSnapshotSubject) { _ in
            // Capture the title and its owner together in the next body evaluation.
            titleProjectionEventRevision &+= 1
        }
        .task(id: titleTaskID) { @MainActor in
            guard !Task.isCancelled else { return }
            guard let snapshot = titleSnapshot, let binding = titleTaskID.binding,
                  titleTaskID.renderedURL.matchesReaderURL(snapshot.contentURL),
                  !titleTaskID.provisionallyNavigating else {
                titleSynchronization.retire()
                return
            }
            let caller = scriptCaller
            let content = readerContent
            let viewModel = readerViewModel
            _ = await titleSynchronization.deliver(snapshot: snapshot, binding: binding,
                renderReady: titleTaskID.renderReady,
                isCurrent: {
                    caller.currentJavaScriptBindingToken == binding
                        && content.pageURL == titleTaskID.nativePageURL
                        && viewModel.state.pageURL == titleTaskID.renderedURL
                        && !content.isReaderProvisionallyNavigating
                        && !viewModel.state.isProvisionallyNavigating
                }
            ) { script, arguments, current in
                _ = try await caller.evaluateJavaScriptInMultiTargetFrames(
                    script, arguments: arguments, propagatesFrameErrors: true, continueWhile: current)
            }
        }
        .onDisappear { titleSynchronization.retire() }

    }
}
