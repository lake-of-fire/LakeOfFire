import CoreGraphics
import XCTest
@testable import LakeOfFireReader

final class ReaderHTTPErrorRecoveryPolicyTests: XCTestCase {
    func testHTTPErrorStatusDetectionOnlyTreats4xxAnd5xxAsErrors() {
        XCTAssertFalse(ReaderHTTPErrorRecoveryPolicy.isHTTPErrorStatus(nil))
        XCTAssertFalse(ReaderHTTPErrorRecoveryPolicy.isHTTPErrorStatus(200))
        XCTAssertFalse(ReaderHTTPErrorRecoveryPolicy.isHTTPErrorStatus(399))
        XCTAssertTrue(ReaderHTTPErrorRecoveryPolicy.isHTTPErrorStatus(400))
        XCTAssertTrue(ReaderHTTPErrorRecoveryPolicy.isHTTPErrorStatus(404))
        XCTAssertTrue(ReaderHTTPErrorRecoveryPolicy.isHTTPErrorStatus(500))
    }

    func testReaderStateIsPreservedOnlyForMainFrameHTTPErrorResponses() {
        XCTAssertTrue(
            ReaderHTTPErrorRecoveryPolicy.shouldPreserveReaderState(
                isMainFrame: true,
                statusCode: 404
            )
        )
        XCTAssertTrue(
            ReaderHTTPErrorRecoveryPolicy.shouldPreserveReaderState(
                isMainFrame: true,
                statusCode: 500
            )
        )
        XCTAssertFalse(
            ReaderHTTPErrorRecoveryPolicy.shouldPreserveReaderState(
                isMainFrame: true,
                statusCode: 200
            )
        )
        XCTAssertFalse(
            ReaderHTTPErrorRecoveryPolicy.shouldPreserveReaderState(
                isMainFrame: false,
                statusCode: 404
            )
        )
        XCTAssertFalse(
            ReaderHTTPErrorRecoveryPolicy.shouldPreserveReaderState(
                isMainFrame: true,
                statusCode: nil
            )
        )
    }

    func testShowOriginalKeepsReaderModeRecoverableWhenCapturedReadabilityContentExists() {
        let update = ReaderHTTPErrorRecoveryPolicy.showOriginalFlagUpdate(
            currentFlags: ReaderHTTPErrorRecoveryPolicy.ReaderModeFlags(
                isReaderModeByDefault: true,
                isReaderModeAvailable: false,
                isReaderModeOfferHidden: false
            ),
            hasCapturedReadabilityContent: true
        )

        XCTAssertEqual(
            update.flags,
            ReaderHTTPErrorRecoveryPolicy.ReaderModeFlags(
                isReaderModeByDefault: false,
                isReaderModeAvailable: true,
                isReaderModeOfferHidden: true
            )
        )
        XCTAssertTrue(update.didChange)
    }

    func testShowOriginalDoesNotInventReaderRecoveryWithoutCapturedOrStoredFullContent() {
        let update = ReaderHTTPErrorRecoveryPolicy.showOriginalFlagUpdate(
            currentFlags: ReaderHTTPErrorRecoveryPolicy.ReaderModeFlags(
                isReaderModeByDefault: true,
                isReaderModeAvailable: false,
                isReaderModeOfferHidden: false
            ),
            hasCapturedReadabilityContent: false,
            hasStoredFullContent: false
        )

        XCTAssertEqual(
            update.flags,
            ReaderHTTPErrorRecoveryPolicy.ReaderModeFlags(
                isReaderModeByDefault: false,
                isReaderModeAvailable: false,
                isReaderModeOfferHidden: false
            )
        )
        XCTAssertTrue(update.didChange)
    }

    func testShowOriginalKeepsReaderModeRecoverableForStoredFullContent() {
        let update = ReaderHTTPErrorRecoveryPolicy.showOriginalFlagUpdate(
            currentFlags: ReaderHTTPErrorRecoveryPolicy.ReaderModeFlags(
                isReaderModeByDefault: true,
                isReaderModeAvailable: false,
                isReaderModeOfferHidden: false
            ),
            hasCapturedReadabilityContent: false,
            hasStoredFullContent: true
        )

        XCTAssertEqual(
            update.flags,
            ReaderHTTPErrorRecoveryPolicy.ReaderModeFlags(
                isReaderModeByDefault: false,
                isReaderModeAvailable: true,
                isReaderModeOfferHidden: true
            )
        )
        XCTAssertTrue(update.didChange)
    }

    func testEBookViewportStabilityCoordinatorStabilizesLandscapeChromeTogglesAndPortraitRotation() {
        // Steady-state landscape phone resists chrome hide/show reflow.
        XCTAssertEqual(
            EBookViewportStabilityCoordinator.acceptedSampledTopInset(
                current: 0,
                previous: 44,
                isLandscapePhone: true,
                wasLandscapePhone: true,
                preservesPreviousWhenDecreasing: true,
                windowTopSafeAreaInset: 0
            ),
            44
        )
        XCTAssertEqual(
            EBookViewportStabilityCoordinator.acceptedSampledTopInset(
                current: 20,
                previous: 44,
                isLandscapePhone: true,
                wasLandscapePhone: true,
                preservesPreviousWhenDecreasing: true,
                windowTopSafeAreaInset: 0
            ),
            44
        )
        XCTAssertEqual(
            EBookViewportStabilityCoordinator.acceptedSampledTopInset(
                current: 44,
                previous: 0,
                isLandscapePhone: true,
                wasLandscapePhone: true,
                preservesPreviousWhenDecreasing: false,
                windowTopSafeAreaInset: 0
            ),
            0
        )

        // Portrait -> landscape orientation transition adopts the new orientation inset.
        XCTAssertEqual(
            EBookViewportStabilityCoordinator.acceptedSampledTopInset(
                current: 0,
                previous: 59,
                isLandscapePhone: true,
                wasLandscapePhone: false,
                preservesPreviousWhenDecreasing: true,
                windowTopSafeAreaInset: 0
            ),
            0
        )

        // Landscape -> portrait transition adopts portrait window safe area immediately.
        XCTAssertEqual(
            EBookViewportStabilityCoordinator.acceptedSampledTopInset(
                current: 0,
                previous: 0,
                isLandscapePhone: false,
                wasLandscapePhone: true,
                preservesPreviousWhenDecreasing: false,
                windowTopSafeAreaInset: 59
            ),
            59
        )

        // Post-rotation portrait stabilization allows upward climb to windowTopSafeAreaInset
        // even when delta exceeds suspiciousTopSafeAreaChangeThreshold (32).
        XCTAssertEqual(
            EBookViewportStabilityCoordinator.acceptedSampledTopInset(
                current: 59,
                previous: 20,
                isLandscapePhone: false,
                wasLandscapePhone: false,
                preservesPreviousWhenDecreasing: false,
                windowTopSafeAreaInset: 59
            ),
            59
        )

        // Portrait nav-bar jump above windowTopSafeAreaInset is still rejected.
        XCTAssertEqual(
            EBookViewportStabilityCoordinator.acceptedSampledTopInset(
                current: 88,
                previous: 47,
                isLandscapePhone: false,
                wasLandscapePhone: false,
                preservesPreviousWhenDecreasing: false,
                windowTopSafeAreaInset: 47
            ),
            47
        )
    }

    func testEBookViewportStabilityCoordinatorUnlatchesPortraitToLandscapeStaleTopInset() {
        // Portrait -> landscape transition caps a stale 59pt frame to the landscape
        // windowTopSafeAreaInset (0pt) immediately when the window has updated.
        XCTAssertEqual(
            EBookViewportStabilityCoordinator.acceptedSampledTopInset(
                current: 59,
                previous: 59,
                isLandscapePhone: true,
                wasLandscapePhone: false,
                preservesPreviousWhenDecreasing: false,
                windowTopSafeAreaInset: 0
            ),
            0
        )

        // When even the window still reports stale 59pt during the orientation transition
        // frame, the subsequent settled landscape 0pt frame must unlatch to 0pt rather
        // than sticking at 59pt in the portrait-protection branch.
        let transitionInset = EBookViewportStabilityCoordinator.acceptedSampledTopInset(
            current: 59,
            previous: 59,
            isLandscapePhone: true,
            wasLandscapePhone: false,
            preservesPreviousWhenDecreasing: false,
            windowTopSafeAreaInset: 59
        )
        XCTAssertEqual(transitionInset, 59)

        let settledInset = EBookViewportStabilityCoordinator.acceptedSampledTopInset(
            current: 0,
            previous: transitionInset,
            isLandscapePhone: true,
            wasLandscapePhone: true,
            preservesPreviousWhenDecreasing: false,
            windowTopSafeAreaInset: 0
        )
        XCTAssertEqual(settledInset, 0)

        // Steady-state landscape chrome toggle: showing chrome (44pt above 0pt window safe area)
        // stays stabilized at 0pt, and hiding chrome while preserving previous (44pt -> 0pt)
        // still preserves 44pt when `preservesPreviousWhenDecreasing` is true.
        XCTAssertEqual(
            EBookViewportStabilityCoordinator.acceptedSampledTopInset(
                current: 44,
                previous: settledInset,
                isLandscapePhone: true,
                wasLandscapePhone: true,
                preservesPreviousWhenDecreasing: false,
                windowTopSafeAreaInset: 0
            ),
            0
        )
        XCTAssertEqual(
            EBookViewportStabilityCoordinator.acceptedSampledTopInset(
                current: 0,
                previous: 44,
                isLandscapePhone: true,
                wasLandscapePhone: true,
                preservesPreviousWhenDecreasing: true,
                windowTopSafeAreaInset: 0
            ),
            44
        )
    }

    func testLoadingOverlayHideDelayRespectsImmediateHideAndMinimumVisibleDuration() {
        let minVisible: UInt64 = 250_000_000
        let debounce: UInt64 = 45_000_000

        XCTAssertEqual(
            ReaderLoadingOverlayTimingPolicy.hideDelayNanoseconds(
                elapsedNanoseconds: 400_000_000,
                minimumVisibleNanoseconds: minVisible,
                hideDebounceNanoseconds: debounce,
                hidesImmediately: true
            ),
            0
        )
        XCTAssertEqual(
            ReaderLoadingOverlayTimingPolicy.hideDelayNanoseconds(
                elapsedNanoseconds: 400_000_000,
                minimumVisibleNanoseconds: minVisible,
                hideDebounceNanoseconds: debounce,
                hidesImmediately: false
            ),
            debounce
        )
        XCTAssertEqual(
            ReaderLoadingOverlayTimingPolicy.hideDelayNanoseconds(
                elapsedNanoseconds: 100_000_000,
                minimumVisibleNanoseconds: minVisible,
                hideDebounceNanoseconds: debounce,
                hidesImmediately: true
            ),
            150_000_000
        )
        XCTAssertEqual(
            ReaderLoadingOverlayTimingPolicy.hideDelayNanoseconds(
                elapsedNanoseconds: 220_000_000,
                minimumVisibleNanoseconds: minVisible,
                hideDebounceNanoseconds: debounce,
                hidesImmediately: false
            ),
            debounce
        )
    }
}
