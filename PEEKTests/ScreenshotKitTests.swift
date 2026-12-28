import AppKit
import Carbon.HIToolbox
import CoreImage
import Foundation
import SwiftUI
import XCTest
@preconcurrency import Translation
@testable import PEEK

final class ScreenshotKitTests: XCTestCase {
    func testScrollCaptureRuntimeCapabilitiesUseVisualFallbackInSandbox() {
        let capabilities = ScrollCaptureRuntimeCapabilities(
            isAppSandboxEnabled: true,
            isAccessibilityTrusted: true
        )

        XCTAssertFalse(capabilities.supportsCrossProcessAccessibilityInspection)
        XCTAssertEqual(capabilities.targetInspectionMode, .visualCompatibility)
    }

    func testScrollCaptureRuntimeCapabilitiesRequireAccessibilityTrust() {
        let unavailable = ScrollCaptureRuntimeCapabilities(
            isAppSandboxEnabled: false,
            isAccessibilityTrusted: false
        )
        let available = ScrollCaptureRuntimeCapabilities(
            isAppSandboxEnabled: false,
            isAccessibilityTrusted: true
        )

        XCTAssertFalse(unavailable.supportsCrossProcessAccessibilityInspection)
        XCTAssertEqual(unavailable.targetInspectionMode, .visualCompatibility)
        XCTAssertTrue(available.supportsCrossProcessAccessibilityInspection)
        XCTAssertEqual(available.targetInspectionMode, .accessibility)
    }

    func testScrollCaptureRuntimeCapabilitiesFailClosedWhenSandboxStateIsUnknown() {
        let capabilities = ScrollCaptureRuntimeCapabilities(
            appSandboxState: .unknown,
            isAccessibilityTrusted: true
        )

        XCTAssertFalse(capabilities.supportsCrossProcessAccessibilityInspection)
        XCTAssertEqual(capabilities.targetInspectionMode, .visualCompatibility)
    }

    func testPrivacyPolicyLanguageUsesAppChoiceAndSupportedSystemFallback() {
        XCTAssertEqual(
            PrivacyPolicyLanguage.resolve(
                appLanguage: .simplifiedChinese,
                preferredLanguages: ["en-US"]
            ),
            .simplifiedChinese
        )
        XCTAssertEqual(
            PrivacyPolicyLanguage.resolve(
                appLanguage: .english,
                preferredLanguages: ["zh-Hans"]
            ),
            .english
        )
        XCTAssertEqual(
            PrivacyPolicyLanguage.resolve(
                appLanguage: .system,
                preferredLanguages: ["fr-FR", "zh-Hans"]
            ),
            .simplifiedChinese
        )
        XCTAssertEqual(
            PrivacyPolicyLanguage.resolve(
                appLanguage: .system,
                preferredLanguages: ["de-DE", "en-GB"]
            ),
            .english
        )
    }

    func testBundledPrivacyPoliciesAreLocalizedAndComplete() throws {
        let testBundle = Bundle(for: type(of: self))
        let hostAppURL = testBundle.bundleURL
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let hostAppBundle = try XCTUnwrap(Bundle(url: hostAppURL))
        let chinese = try PrivacyPolicyDocument.load(
            appLanguage: .simplifiedChinese,
            preferredLanguages: ["en"],
            bundle: hostAppBundle
        )
        let english = try PrivacyPolicyDocument.load(
            appLanguage: .english,
            preferredLanguages: ["zh-Hans"],
            bundle: hostAppBundle
        )

        XCTAssertEqual(chinese.language, .simplifiedChinese)
        XCTAssertEqual(english.language, .english)
        XCTAssertTrue(chinese.blocks.contains(.heading(level: 1, text: "PEEK 隐私政策")))
        XCTAssertTrue(english.blocks.contains(.heading(level: 1, text: "PEEK Privacy Policy")))

        let chineseSections = chinese.blocks.filter {
            if case .heading(level: 2, text: _) = $0 { return true }
            return false
        }
        let englishSections = english.blocks.filter {
            if case .heading(level: 2, text: _) = $0 { return true }
            return false
        }
        XCTAssertEqual(chineseSections.count, 10)
        XCTAssertEqual(englishSections.count, 10)

        let allText = (chinese.blocks + english.blocks).map { block -> String in
            switch block {
            case .heading(_, let text), .paragraph(let text), .bullet(let text):
                return text
            }
        }.joined(separator: "\n")
        XCTAssertFalse(allText.contains("github.com/ShawnShoper/peek/blob/master/PRIVACY.md"))
    }

    func testPrivacyPolicyMarkdownParserKeepsHeadingsParagraphsAndBullets() {
        let blocks = PrivacyPolicyMarkdownParser.parse("""
        # Title

        A paragraph that
        continues here.

        - First item
        - Second item
        """)

        XCTAssertEqual(blocks, [
            .heading(level: 1, text: "Title"),
            .paragraph("A paragraph that continues here."),
            .bullet("First item"),
            .bullet("Second item"),
        ])
    }

    @MainActor
    func testAppearanceModesApplyAndClearApplicationOverride() {
        let application = NSApplication.shared
        let previousAppearance = application.appearance
        defer { application.appearance = previousAppearance }

        let inheritedWindow = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 120, height: 80),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        inheritedWindow.appearance = NSAppearance(named: .darkAqua)

        XCTAssertNil(PEEKAppearanceMode.system.appKitAppearanceName)
        XCTAssertEqual(PEEKAppearanceMode.light.appKitAppearanceName, .aqua)
        XCTAssertEqual(PEEKAppearanceMode.dark.appKitAppearanceName, .darkAqua)

        PEEKAppearanceController.apply(.dark)
        XCTAssertEqual(application.appearance?.name, .darkAqua)
        XCTAssertNil(inheritedWindow.appearance)
        PEEKAppearanceController.apply(.light)
        XCTAssertEqual(application.appearance?.name, .aqua)
        PEEKAppearanceController.apply(.system)
        XCTAssertNil(application.appearance)
    }

    func testScreenshotHotkeyDoesNotAddPresentationDelay() {
        XCTAssertEqual(
            ScreenshotCapturePresentationDelay.hotKeyNanoseconds,
            0
        )
        XCTAssertEqual(
            ScreenshotCapturePresentationDelay.uiDismissalNanoseconds,
            160_000_000
        )
    }

    @MainActor
    func testScreenshotCaptureRequestCancellationIsScopedToOneRequest() {
        let cancelledRequest = ScreenshotCaptureRequestToken()
        let nextRequest = ScreenshotCaptureRequestToken()

        cancelledRequest.cancel()

        XCTAssertTrue(cancelledRequest.isCancelled)
        XCTAssertThrowsError(try cancelledRequest.checkCancellation()) { error in
            XCTAssertTrue(error is CancellationError)
        }
        XCTAssertFalse(nextRequest.isCancelled)
        XCTAssertNoThrow(try nextRequest.checkCancellation())
        XCTAssertNotEqual(cancelledRequest.id, nextRequest.id)
    }

    @MainActor
    func testScrollHandoffUsesEachEditorsSelectionAndLeavesNextEscapeIdle() async {
        let indexActivity = RecordingCaptureIndexActivityController()
        let service = ScreenshotService(indexActivityController: indexActivity)
        let image = NSImage(size: NSSize(width: 16, height: 16))
        let inlineRect = CGRect(x: 12, y: 34, width: 64, height: 40)
        let resultRect = CGRect(x: 120, y: 340, width: 160, height: 80)

        let inlineNext = await service.captureWithEditor(message: "inline") { request in
            service.handleEditorAction(.scrollCaptureRequestedInSelection(image, inlineRect), request: request)
        }
        XCTAssertEqual(inlineNext, inlineRect)
        XCTAssertFalse(service.isCapturing)

        let resultNext = await service.captureWithEditor(message: "scroll result") { request in
            service.handleEditorAction(.scrollCaptureRequested(image), request: request, sourceSelectionRect: resultRect)
        }
        XCTAssertEqual(resultNext, resultRect)

        // Escape closes the overlay without firing an editor action.
        let escapedNext = await service.captureWithEditor(message: "new region") { _ in }
        XCTAssertNil(escapedNext)
        XCTAssertEqual(indexActivity.beginCaptureCount, 3)
        XCTAssertEqual(indexActivity.endCaptureCount, 3)
    }

    @MainActor
    func testCancelDropsEditorScrollRequestAndIgnoresLateActionInNewCapture() async {
        let service = ScreenshotService(indexActivityController: RecordingCaptureIndexActivityController())
        let image = NSImage(size: NSSize(width: 16, height: 16))
        let rect = CGRect(x: 12, y: 34, width: 64, height: 40)
        let cancelledNext = await service.captureWithEditor(message: "scroll result") { previous in
            service.handleEditorAction(.scrollCaptureRequested(image), request: previous, sourceSelectionRect: rect)
            service.cancelActiveCapture()

            let next = await service.captureWithEditor(message: "fresh selection") { current in
                service.handleEditorAction(.scrollCaptureRequestedInSelection(image, rect), request: previous)
                XCTAssertFalse(current.editorActionOccurred)
            }
            XCTAssertNil(next)
        }
        XCTAssertNil(cancelledNext)
        XCTAssertFalse(service.isCapturing)
    }

    @MainActor
    func testCancelledPreparationCannotStartScrollingWhileIdleOrInANewCapture() async {
        let service = ScreenshotService(indexActivityController: RecordingCaptureIndexActivityController())
        let frames = CountingScrollFrameCapturer()
        let session = ScrollCaptureSession(
            configuration: .init(captureRect: CGRect(x: 0, y: 0, width: 100, height: 100)),
            capturer: frames
        )
        func assertCannotStart(_ request: ScreenshotCaptureRequestToken) async {
            do {
                _ = try await service.runScrollSession(session, for: request)
                XCTFail("Cancelled preparation must not start a frame capture")
            } catch is CancellationError {
                // The obsolete request is rejected before the first frame.
            } catch {
                XCTFail("Unexpected error: \(error)")
            }
            XCTAssertFalse(service.isScrolling)
        }

        _ = await service.captureWithEditor(message: "old selection") { old in
            service.cancelActiveCapture()
            await assertCannotStart(old)
            _ = await service.captureWithEditor(message: "new selection") { _ in
                await assertCannotStart(old)
                XCTAssertTrue(service.isCapturing)
                XCTAssertEqual(service.lastMessage, "new selection")
            }
        }
        let count = await frames.captureCount
        XCTAssertEqual(count, 0)
    }

    @MainActor
    func testFinishingACancelledScrollSessionPreservesItsActiveReplacement() async {
        let service = ScreenshotService(indexActivityController: RecordingCaptureIndexActivityController())
        let config = ScrollCaptureConfiguration(captureRect: CGRect(x: 0, y: 0, width: 100, height: 100))
        func startSession(_ name: String) -> (XCTestExpectation, AsyncStream<Void>.Continuation, Task<Void, Never>) {
            let started = expectation(description: name)
            let gate = AsyncStream<Void>.makeStream()
            let frames = PausedScrollFrameCapturer(started: started, gate: gate.stream)
            let session = ScrollCaptureSession(configuration: config, capturer: frames)
            let task = Task { @MainActor in
                _ = await service.captureWithEditor(message: name) { request in
                    _ = try? await service.runScrollSession(session, for: request)
                }
            }
            return (started, gate.continuation, task)
        }

        let (oldStarted, releaseOld, oldTask) = startSession("old scroll")
        await fulfillment(of: [oldStarted], timeout: 3)
        service.cancelActiveCapture()
        let (newStarted, releaseNew, newTask) = startSession("new scroll")
        await fulfillment(of: [newStarted], timeout: 3)

        releaseOld.finish()
        await oldTask.value
        XCTAssertTrue(service.isScrolling)
        XCTAssertTrue(service.isCapturing)

        service.cancelActiveCapture()
        releaseNew.finish()
        await newTask.value
        XCTAssertFalse(service.isScrolling)
        XCTAssertFalse(service.isCapturing)
    }

    @MainActor
    func testScreenshotCoordinatorRejectsPreCancelledRequestBeforeOverlayPreparation() async throws {
        let coordinator = ScreenshotCaptureCoordinator()
        let request = ScreenshotCaptureRequestToken()
        request.cancel()

        let capture = try await coordinator.captureRegion(
            requestPermissionIfNeeded: false,
            presentationDelayNanoseconds: 0,
            requestToken: request
        )

        XCTAssertNil(capture)
        XCTAssertFalse(coordinator.isCapturing)
    }

    @MainActor
    func testScreenshotServiceDoesNotWaitForIndexActivityBeforeStartingCapture() async {
        let indexActivity = RecordingCaptureIndexActivityController()
        let coordinator = ScreenshotCaptureCoordinator(
            captureDesktop: {
                try await Task.sleep(nanoseconds: 100_000_000)
                throw CancellationError()
            },
            hasScreenRecordingPermission: { true }
        )
        let service = ScreenshotService(
            indexActivityController: indexActivity,
            captureCoordinator: coordinator
        )
        let captureTask = Task { @MainActor in
            await service.captureRegion(presentationDelayNanoseconds: 0)
        }

        while indexActivity.beginCaptureCount == 0 {
            await Task.yield()
        }
        XCTAssertTrue(service.isCapturing)

        service.cancelActiveCapture()
        XCTAssertFalse(
            service.isCapturing,
            "Cancelling preparation must clear menu state immediately"
        )
        await captureTask.value

        XCTAssertFalse(service.isCapturing)
        XCTAssertEqual(indexActivity.beginCaptureCount, 1)
        XCTAssertEqual(indexActivity.endCaptureCount, 1)
    }

    @MainActor
    func testScreenshotServicePreparationWatchdogClearsStuckCaptureState() async {
        let indexActivity = RecordingCaptureIndexActivityController()
        let coordinator = ScreenshotCaptureCoordinator(captureDesktop: {
            try await Task.sleep(nanoseconds: 5_000_000_000)
            throw CancellationError()
        }, hasScreenRecordingPermission: { true })
        let service = ScreenshotService(
            indexActivityController: indexActivity,
            captureCoordinator: coordinator,
            capturePreparationTimeoutNanoseconds: 20_000_000
        )
        let captureTask = Task { @MainActor in
            await service.captureRegion(presentationDelayNanoseconds: 0)
        }

        while service.isCapturing == false {
            await Task.yield()
        }
        while service.isCapturing {
            try? await Task.sleep(nanoseconds: 5_000_000)
        }

        XCTAssertFalse(coordinator.isCapturing)
        XCTAssertTrue(service.lastMessage?.contains("自动恢复") == true)
        XCTAssertEqual(indexActivity.beginCaptureCount, 1)
        XCTAssertEqual(indexActivity.endCaptureCount, 1)

        captureTask.cancel()
        await captureTask.value
        XCTAssertFalse(service.isCapturing)
    }

    func testScreenshotDiagnosticSessionUsesMonotonicElapsedTime() {
        let session = ScreenshotCaptureDiagnosticSession(
            source: "test",
            action: "region",
            startedAtNanoseconds: 1_000_000_000
        )

        XCTAssertEqual(
            session.elapsedMilliseconds(at: 1_025_500_000),
            25.5,
            accuracy: 0.001
        )
        XCTAssertEqual(session.elapsedMilliseconds(at: 999_000_000), 0)
        XCTAssertEqual(
            ScreenshotCaptureDiagnostics.milliseconds(
                from: 2_000_000,
                to: 3_250_000
            ),
            1.25,
            accuracy: 0.001
        )
    }

    func testScreenshotDiagnosticSessionRecordsOnlyOneFirstFrame() {
        let session = ScreenshotCaptureDiagnosticSession(
            source: "test",
            action: "region"
        )

        XCTAssertTrue(session.claimFirstFrame())
        XCTAssertFalse(session.claimFirstFrame())
    }

    func testScreenshotDiagnosticCarbonEventAgeClampsInvalidClocks() {
        XCTAssertEqual(
            ScreenshotCaptureDiagnostics.carbonEventAgeMilliseconds(
                eventTime: 100,
                systemUptime: 100.125
            ),
            125,
            accuracy: 0.001
        )
        XCTAssertEqual(
            ScreenshotCaptureDiagnostics.carbonEventAgeMilliseconds(
                eventTime: 101,
                systemUptime: 100
            ),
            0
        )
    }

    @MainActor
    func testSettingsWindowPresenterRecognizesOnlyOwnedSettingsWindow() {
        let settingsWindow = NSWindow()
        settingsWindow.identifier = PEEKSettingsWindowPresenter.windowIdentifier
        let unrelatedWindow = NSWindow()
        unrelatedWindow.identifier = NSUserInterfaceItemIdentifier("PEEK.search")

        XCTAssertTrue(PEEKSettingsWindowPresenter.isSettingsWindow(settingsWindow))
        XCTAssertFalse(PEEKSettingsWindowPresenter.isSettingsWindow(unrelatedWindow))
    }

    @MainActor
    func testSettingsWindowControllerUsesOwnedPublicWindowConfiguration() throws {
        let controller = PEEKSettingsWindowPresenter.makeWindowController(
            rootView: AnyView(EmptyView())
        )
        let window = try XCTUnwrap(controller.window)
        defer { window.close() }

        XCTAssertEqual(window.identifier, PEEKSettingsWindowPresenter.windowIdentifier)
        XCTAssertEqual(window.title, AppBrand.displayName)
        XCTAssertFalse(window.isReleasedWhenClosed)
        XCTAssertFalse(window.isRestorable)
        XCTAssertTrue(window.styleMask.contains(.titled))
        XCTAssertTrue(window.styleMask.contains(.closable))
        XCTAssertTrue(window.styleMask.contains(.miniaturizable))
        XCTAssertTrue(window.styleMask.contains(.resizable))
        XCTAssertEqual(window.minSize, NSSize(width: 980, height: 640))
    }

    @MainActor
    func testSettingsWindowPresenterClosesOnlyVisibleSettingsWindow() {
        let settingsWindow = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 320, height: 240),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        settingsWindow.isReleasedWhenClosed = false
        settingsWindow.identifier = PEEKSettingsWindowPresenter.windowIdentifier
        let unrelatedWindow = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 320, height: 240),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        unrelatedWindow.isReleasedWhenClosed = false
        unrelatedWindow.identifier = NSUserInterfaceItemIdentifier("PEEK.search")
        settingsWindow.orderFront(nil)
        unrelatedWindow.orderFront(nil)
        defer { unrelatedWindow.close() }

        XCTAssertTrue(
            PEEKSettingsWindowPresenter.closeIfVisible(
                in: [settingsWindow, unrelatedWindow]
            )
        )
        XCTAssertFalse(settingsWindow.isVisible)
        XCTAssertTrue(unrelatedWindow.isVisible)
        XCTAssertFalse(
            PEEKSettingsWindowPresenter.closeIfVisible(
                in: [settingsWindow, unrelatedWindow]
            )
        )
    }

    @MainActor
    func testClosingSettingsInvalidatesPendingFocusRetry() {
        let settingsWindow = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 320, height: 240),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        settingsWindow.isReleasedWhenClosed = false
        settingsWindow.identifier = PEEKSettingsWindowPresenter.windowIdentifier
        settingsWindow.orderFront(nil)

        let pendingGeneration = PEEKSettingsWindowPresenter.beginPresentationAttempt()
        XCTAssertTrue(
            PEEKSettingsWindowPresenter.isCurrentPresentationAttempt(pendingGeneration)
        )

        XCTAssertTrue(
            PEEKSettingsWindowPresenter.closeIfVisible(in: [settingsWindow])
        )
        XCTAssertFalse(
            PEEKSettingsWindowPresenter.isCurrentPresentationAttempt(pendingGeneration)
        )
        XCTAssertFalse(settingsWindow.isVisible)
    }

    @MainActor
    func testCurrentPresentationAttemptReopensHiddenSettingsWindow() {
        let settingsWindow = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 320, height: 240),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        settingsWindow.isReleasedWhenClosed = false
        settingsWindow.identifier = PEEKSettingsWindowPresenter.windowIdentifier
        settingsWindow.orderOut(nil)
        defer { settingsWindow.close() }

        let currentGeneration = PEEKSettingsWindowPresenter.beginPresentationAttempt()
        XCTAssertTrue(
            PEEKSettingsWindowPresenter.focusSettingsWindowIfCurrent(
                currentGeneration,
                in: [settingsWindow],
                activateApplication: false
            )
        )
        XCTAssertTrue(settingsWindow.isVisible)
    }

    @MainActor
    func testStalePresentationAttemptCannotReopenHiddenSettingsWindow() {
        let settingsWindow = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 320, height: 240),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        settingsWindow.isReleasedWhenClosed = false
        settingsWindow.identifier = PEEKSettingsWindowPresenter.windowIdentifier
        let unrelatedWindow = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 320, height: 240),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        unrelatedWindow.isReleasedWhenClosed = false
        unrelatedWindow.identifier = NSUserInterfaceItemIdentifier("PEEK.search")
        defer {
            settingsWindow.close()
            unrelatedWindow.close()
        }

        let staleGeneration = PEEKSettingsWindowPresenter.beginPresentationAttempt()
        _ = PEEKSettingsWindowPresenter.beginPresentationAttempt()
        XCTAssertFalse(
            PEEKSettingsWindowPresenter.focusSettingsWindowIfCurrent(
                staleGeneration,
                in: [settingsWindow, unrelatedWindow],
                activateApplication: false
            )
        )
        XCTAssertFalse(settingsWindow.isVisible)
        XCTAssertFalse(unrelatedWindow.isVisible)

        let currentGeneration = PEEKSettingsWindowPresenter.beginPresentationAttempt()
        XCTAssertFalse(
            PEEKSettingsWindowPresenter.focusSettingsWindowIfCurrent(
                currentGeneration,
                in: [unrelatedWindow],
                activateApplication: false
            )
        )
        XCTAssertFalse(unrelatedWindow.isVisible)
    }

    @MainActor
    func testSettingsRouteCoordinatorRetainsNewestRouteUntilConsumed() {
        let coordinator = PEEKSettingsRouteCoordinator()

        coordinator.request(.search)
        let firstRevision = coordinator.revision
        coordinator.request(.translation)

        XCTAssertGreaterThan(coordinator.revision, firstRevision)
        XCTAssertEqual(coordinator.consumePendingDestination(), .translation)
        XCTAssertNil(coordinator.consumePendingDestination())
    }

    func testSettingsIndexRefreshRunsOnlyForVisibleSearchSettings() {
        XCTAssertTrue(
            PEEKSettingsIndexRefreshPolicy.shouldRefresh(
                windowIsVisible: true,
                destination: .search
            )
        )
        XCTAssertFalse(
            PEEKSettingsIndexRefreshPolicy.shouldRefresh(
                windowIsVisible: false,
                destination: .search
            )
        )
        XCTAssertFalse(
            PEEKSettingsIndexRefreshPolicy.shouldRefresh(
                windowIsVisible: true,
                destination: .general
            )
        )
    }

    @MainActor
    func testSearchPanelPresentationLeavesVisibleSettingsWindowOpen() async {
        let settingsWindow = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 320, height: 240),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        settingsWindow.isReleasedWhenClosed = false
        settingsWindow.identifier = PEEKSettingsWindowPresenter.windowIdentifier
        settingsWindow.orderFront(nil)

        let controller = SearchPanelController()
        let provider = AnySearchPanelProvider { _, _, _ in
            AsyncThrowingStream { continuation in
                continuation.finish()
            }
        }
        controller.show(provider: provider)

        await withCheckedContinuation { continuation in
            DispatchQueue.main.async {
                continuation.resume()
            }
        }

        XCTAssertTrue(settingsWindow.isVisible)
        controller.destroy()
        settingsWindow.close()
    }

    @MainActor
    func testSearchPanelDismissalActionRunsOnNextMainEventLoopTurn() async {
        let controller = SearchPanelController()
        var events = ["scheduled"]

        await withCheckedContinuation { continuation in
            controller.closeThenPerform {
                events.append("action")
                continuation.resume()
            }
            events.append("returned")
        }

        XCTAssertEqual(events, ["scheduled", "returned", "action"])
        controller.destroy()
    }

    func testSettingsQuitShortcutMatchesOnlyPlainCommandQ() {
        XCTAssertTrue(
            PEEKSettingsQuitShortcutPolicy.matches(
                charactersIgnoringModifiers: "q",
                modifierFlags: [.command]
            )
        )
        XCTAssertTrue(
            PEEKSettingsQuitShortcutPolicy.matches(
                charactersIgnoringModifiers: "Q",
                modifierFlags: [.command, .capsLock]
            )
        )
        XCTAssertFalse(
            PEEKSettingsQuitShortcutPolicy.matches(
                charactersIgnoringModifiers: "q",
                modifierFlags: [.command, .option]
            )
        )
        XCTAssertFalse(
            PEEKSettingsQuitShortcutPolicy.matches(
                charactersIgnoringModifiers: "w",
                modifierFlags: [.command]
            )
        )
    }

    func testPEEKBrandUsesExpectedDisplayNameAndTemplateMenuIcon() throws {
        XCTAssertEqual(AppBrand.displayName, "PEEK")
        let hostAppURL = Bundle(for: Self.self).bundleURL
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let hostAppBundle = try XCTUnwrap(Bundle(url: hostAppURL))
        XCTAssertEqual(
            hostAppBundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String,
            "PEEK"
        )
        let menuIcon = try XCTUnwrap(
            hostAppBundle.image(
                forResource: NSImage.Name(AppBrand.menuBarIconAssetName)
            )
        )
        XCTAssertTrue(menuIcon.isTemplate)
    }

    func testOCRLayoutFormatterPreservesIndentationBlankLinesAndColumns() {
        let imageSize = CGSize(width: 1_000, height: 1_000)
        func observation(_ text: String, _ rect: CGRect) -> PEEKOCRObservation {
            PEEKOCRObservation(
                id: UUID(),
                text: text,
                confidence: 0.99,
                normalizedBoundingBox: CGRect(
                    x: rect.minX / imageSize.width,
                    y: (imageSize.height - rect.maxY) / imageSize.height,
                    width: rect.width / imageSize.width,
                    height: rect.height / imageSize.height
                )
            )
        }

        let result = PEEKOCRLayoutFormatter.formattedText(
            observations: [
                observation("func demo() {", CGRect(x: 100, y: 80, width: 208, height: 40)),
                observation("let value = 42", CGRect(x: 168, y: 140, width: 224, height: 40)),
                observation("}", CGRect(x: 100, y: 200, width: 16, height: 40)),
                observation("Name", CGRect(x: 100, y: 330, width: 64, height: 40)),
                observation("Value", CGRect(x: 500, y: 330, width: 80, height: 40))
            ],
            imageSize: imageSize
        )

        XCTAssertTrue(result.contains("func demo() {\n    let value = 42\n}"))
        XCTAssertTrue(result.contains("}\n\nName"))
        let columnsLine = result.split(separator: "\n").first { $0.contains("Name") }
        let unwrappedColumnsLine = String(columnsLine ?? "")
        XCTAssertTrue(unwrappedColumnsLine.contains("Name"))
        XCTAssertTrue(unwrappedColumnsLine.contains("Value"))
        XCTAssertGreaterThanOrEqual(
            unwrappedColumnsLine.components(separatedBy: "Name")[1]
                .components(separatedBy: "Value")[0]
                .count,
            8
        )
    }

    func testOCRLayoutFormatterBuildsReadableRTFClipboardPayload() throws {
        let source = "标题\n    保留缩进\nColumn A        Column B"
        let data = try XCTUnwrap(PEEKOCRLayoutFormatter.richTextData(source))
        let decoded = try NSAttributedString(
            data: data,
            options: [.documentType: NSAttributedString.DocumentType.rtf],
            documentAttributes: nil
        )

        XCTAssertEqual(decoded.string, source)
        XCTAssertTrue(data.count > source.utf8.count)
    }

    func testQRCodePayloadClassifierSeparatesTextAndSafeWebURLs() throws {
        XCTAssertEqual(
            PEEKQRCodePayloadClassifier.classify(string: "  普通文本  "),
            .text("普通文本")
        )
        XCTAssertEqual(
            PEEKQRCodePayloadClassifier.classify(
                string: "https://example.com/path?q=二维码"
            ),
            .url(try XCTUnwrap(URL(string: "https://example.com/path?q=二维码")))
        )
        XCTAssertEqual(
            PEEKQRCodePayloadClassifier.classify(string: "javascript:alert(1)"),
            .text("javascript:alert(1)")
        )
        XCTAssertEqual(
            PEEKQRCodePayloadClassifier.classify(string: "https://example.com/photo.png"),
            .url(try XCTUnwrap(URL(string: "https://example.com/photo.png")))
        )
    }

    @MainActor
    func testQRCodePayloadClassifierDecodesEmbeddedPNG() throws {
        let pngData = try makeTestPNGData()
        let dataURL = "data:image/png;base64,\(pngData.base64EncodedString())"
        guard case let .image(decodedData, mimeType)? =
            PEEKQRCodePayloadClassifier.classify(string: dataURL) else {
            return XCTFail("Expected embedded image payload")
        }
        XCTAssertEqual(decodedData, pngData)
        XCTAssertEqual(mimeType, "image/png")
    }

    @MainActor
    func testQRCodePayloadClassifierUsesRawImageDataBeforeString() throws {
        let pngData = try makeTestPNGData()
        guard case let .image(decodedData, _)? =
            PEEKQRCodePayloadClassifier.classify(
                string: "fallback text",
                data: pngData
            ) else {
            return XCTFail("Expected raw image payload")
        }
        XCTAssertEqual(decodedData, pngData)
        XCTAssertNil(PEEKQRCodePayloadClassifier.classify(string: nil, data: Data()))
    }

    func testQRCodeServiceRecognizesGeneratedTextQRCode() async throws {
        let message = "PEEK 二维码测试"
        let filter = try XCTUnwrap(CIFilter(name: "CIQRCodeGenerator"))
        filter.setValue(Data(message.utf8), forKey: "inputMessage")
        filter.setValue("M", forKey: "inputCorrectionLevel")
        let output = try XCTUnwrap(filter.outputImage)
            .transformed(by: CGAffineTransform(scaleX: 12, y: 12))
        let representation = NSCIImageRep(ciImage: output)
        let image = NSImage(size: representation.size)
        image.addRepresentation(representation)
        var proposedRect = NSRect(origin: .zero, size: image.size)
        guard image.cgImage(
            forProposedRect: &proposedRect,
            context: nil,
            hints: nil
        ) != nil else {
            throw XCTSkip("Core Image QR rendering is unavailable in this XCTest host")
        }

        let service = PEEKQRCodeService()
        let containsQRCode = try await service.containsQRCode(image: image)
        XCTAssertTrue(containsQRCode)
        let result = try await service.recognize(image: image)

        XCTAssertEqual(result.observations.count, 1)
        XCTAssertEqual(result.observations[0].payload, .text(message))
    }

    @MainActor
    func testQRCodeProbeUsesBackgroundDetectionResultForHintDecision() async throws {
        let image = NSImage(size: CGSize(width: 96, height: 96), flipped: false) { rect in
            NSColor.white.setFill()
            rect.fill()
            return true
        }

        let detected = try await PEEKQRCodeService(qrCodeProbe: { _ in true })
            .containsQRCode(image: image)
        let notDetected = try await PEEKQRCodeService(qrCodeProbe: { _ in false })
            .containsQRCode(image: image)

        XCTAssertTrue(detected)
        XCTAssertFalse(notDetected)
    }

    func testCaptureErrorsProvideActionableRecoveryMessages() {
        XCTAssertEqual(
            ScreenshotCaptureError.screenRecordingPermissionDenied.errorDescription,
            "未获得屏幕录制权限，请在系统设置中授权后重试"
        )
        XCTAssertTrue(
            ScreenshotCaptureError.screenRecordingPermissionRequiresRestart
                .errorDescription?
                .contains("重新启动") == true
        )
        XCTAssertTrue(
            ScreenshotCaptureError.selectionTimedOut
                .errorDescription?
                .contains("60 秒") == true
        )
        XCTAssertTrue(
            ScreenshotCaptureError.preparationTimedOut
                .errorDescription?
                .contains("自动恢复") == true
        )
    }

    func testScreenCapturePixelDimensionsAdaptToEveryDisplayScale() {
        XCTAssertEqual(
            screenCapturePixelDimensions(
                logicalSize: CGSize(width: 2_560, height: 1_440),
                pointPixelScale: 2
            ),
            ScreenCapturePixelDimensions(width: 5_120, height: 2_880)
        )
        XCTAssertEqual(
            screenCapturePixelDimensions(
                logicalSize: CGSize(width: 3_440, height: 1_440),
                pointPixelScale: 1
            ),
            ScreenCapturePixelDimensions(width: 3_440, height: 1_440)
        )
        XCTAssertEqual(
            screenCapturePixelDimensions(
                logicalSize: CGSize(width: 801, height: 601),
                pointPixelScale: 1.5
            ),
            ScreenCapturePixelDimensions(width: 1_202, height: 902)
        )
    }

    func testFrozenDesktopUsesDisplayScreenshotWithoutApplicationFiltering() {
        XCTAssertTrue(screenCaptureUsesDesktopScreenshot(
            sourceRect: nil,
            excludingCurrentApplication: false
        ))
    }

    func testLiveRegionCaptureKeepsExistingFilter() {
        let region = CGRect(x: -1_280, y: 120, width: 640, height: 480)
        for excludingCurrentApplication in [false, true] {
            XCTAssertFalse(screenCaptureUsesDesktopScreenshot(
                sourceRect: region,
                excludingCurrentApplication: excludingCurrentApplication
            ))
        }
    }

    func testApplicationExclusionNeverUsesUnfilteredDesktopScreenshot() {
        XCTAssertFalse(screenCaptureUsesDesktopScreenshot(
            sourceRect: nil,
            excludingCurrentApplication: true
        ))
    }

    func testDesktopScreenshotPreservesDisplayPixelDimensions() throws {
        guard #available(macOS 26.0, *) else {
            throw XCTSkip("The display-space screenshot configuration requires macOS 26")
        }
        for (size, scale, expected) in [
            (CGSize(width: 2_560, height: 1_440), CGFloat(2),
             ScreenCapturePixelDimensions(width: 5_120, height: 2_880)),
            (CGSize(width: 3_440, height: 1_440), CGFloat(1),
             ScreenCapturePixelDimensions(width: 3_440, height: 1_440)),
            (CGSize(width: 801, height: 601), CGFloat(1.5),
             ScreenCapturePixelDimensions(width: 1_202, height: 902))
        ] {
            let configuration = makeDesktopScreenshotConfiguration(
                pixelDimensions: screenCapturePixelDimensions(
                    logicalSize: size,
                    pointPixelScale: scale
                )
            )
            XCTAssertEqual(configuration.width, expected.width)
            XCTAssertEqual(configuration.height, expected.height)
        }
    }

    func testDesktopScreenshotExcludesCursorAndDoesNotExportOrCropTwice() throws {
        guard #available(macOS 26.0, *) else {
            throw XCTSkip("The display-space screenshot configuration requires macOS 26")
        }
        let configuration = makeDesktopScreenshotConfiguration(
            pixelDimensions: ScreenCapturePixelDimensions(width: 5_120, height: 2_880)
        )
        XCTAssertFalse(configuration.showsCursor)
        XCTAssertEqual(configuration.dynamicRange, .sdr)
        XCTAssertNil(configuration.fileURL)
        XCTAssertTrue(configuration.sourceRect.isNull)
        XCTAssertTrue(configuration.destinationRect.isNull)
    }

    func testLongImageEditorKeepsToolbarBelowSystemTitleBar() {
        XCTAssertTrue(ScreenshotEditorWindowLayout.styleMask.contains(.titled))
        XCTAssertFalse(
            ScreenshotEditorWindowLayout.styleMask.contains(.fullSizeContentView),
            "The annotation bar must not be laid out underneath the title bar"
        )
    }

    func testLongImageEditorFitsCurrentDisplayVisibleFrame() {
        let compactDisplay = CGRect(x: 0, y: 0, width: 1_024, height: 700)
        let contentSize = ScreenshotEditorWindowLayout.contentSize(for: compactDisplay)
        let minimumSize = ScreenshotEditorWindowLayout.minimumSize(for: compactDisplay)

        XCTAssertLessThanOrEqual(contentSize.width, compactDisplay.width - 48)
        XCTAssertLessThanOrEqual(contentSize.height, compactDisplay.height - 96)
        XCTAssertLessThanOrEqual(minimumSize.width, contentSize.width)
        XCTAssertLessThanOrEqual(minimumSize.height, contentSize.height)
    }

    func testScreenCapturePixelDimensionsSafelyHandleInvalidScale() {
        let logicalSize = CGSize(width: 640, height: 480)
        XCTAssertEqual(
            screenCapturePixelDimensions(
                logicalSize: logicalSize,
                pointPixelScale: .nan
            ),
            ScreenCapturePixelDimensions(width: 640, height: 480)
        )
        XCTAssertEqual(
            screenCapturePixelDimensions(
                logicalSize: logicalSize,
                pointPixelScale: 0
            ),
            ScreenCapturePixelDimensions(width: 640, height: 480)
        )
    }

    func testScreenCapturePointPixelScalePrefersDisplayModeBackingPixels() {
        // On the built-in Retina display CGDisplayPixelsWide/High can report
        // the same 2560x1440 logical framebuffer as CGDisplayBounds. The
        // current display mode still exposes the real 5120x2880 backing size.
        XCTAssertEqual(
            screenCapturePointPixelScale(
                logicalSize: CGSize(width: 2_560, height: 1_440),
                modePixelSize: CGSize(width: 5_120, height: 2_880),
                fallbackPixelSize: CGSize(width: 2_560, height: 1_440)
            ),
            2
        )

        // A neighboring non-Retina display continues to resolve to 1x.
        XCTAssertEqual(
            screenCapturePointPixelScale(
                logicalSize: CGSize(width: 3_440, height: 1_440),
                modePixelSize: CGSize(width: 3_440, height: 1_440),
                fallbackPixelSize: CGSize(width: 3_440, height: 1_440)
            ),
            1
        )

        // Quartz bounds are orientation-aware, while a 90/270-degree display
        // mode can retain its native pixel orientation.
        XCTAssertEqual(
            screenCapturePointPixelScale(
                logicalSize: CGSize(width: 1_440, height: 2_560),
                modePixelSize: CGSize(width: 5_120, height: 2_880),
                fallbackPixelSize: CGSize(width: 1_440, height: 2_560)
            ),
            2
        )

        // Keep the legacy source as a bounded fallback if the display mode is
        // temporarily unavailable or does not yield a uniform scale.
        XCTAssertEqual(
            screenCapturePointPixelScale(
                logicalSize: CGSize(width: 1_920, height: 1_080),
                modePixelSize: CGSize(width: 3_840, height: 1_000),
                fallbackPixelSize: CGSize(width: 1_920, height: 1_080)
            ),
            1
        )
        XCTAssertNil(
            screenCapturePointPixelScale(
                logicalSize: .zero,
                modePixelSize: CGSize(width: 5_120, height: 2_880),
                fallbackPixelSize: nil
            )
        )
    }

    func testScreenCaptureDisplayGeometryAcceptsMixedRetinaMultiDisplayCoordinates() {
        let retina = ScreenCaptureDisplayGeometry(
            displayID: 7,
            frame: CGRect(x: 0, y: 0, width: 2_560, height: 1_440),
            logicalSize: CGSize(width: 2_560, height: 1_440),
            pointPixelScale: 2
        )
        let external = ScreenCaptureDisplayGeometry(
            displayID: 1,
            frame: CGRect(x: 2_560, y: -180, width: 3_440, height: 1_440),
            logicalSize: CGSize(width: 3_440, height: 1_440),
            pointPixelScale: 1
        )

        XCTAssertTrue(
            screenCaptureDisplayGeometryMatches(
                cached: retina,
                current: retina,
                expectedLogicalFrame: CGRect(x: 0, y: 900, width: 2_560, height: 1_440)
            )
        )
        XCTAssertTrue(
            screenCaptureDisplayGeometryMatches(
                cached: external,
                current: external,
                // AppKit's global Y origin is intentionally different from
                // Quartz/ScreenCaptureKit; only the logical size is comparable.
                expectedLogicalFrame: CGRect(x: 2_560, y: 180, width: 3_440, height: 1_440)
            )
        )
    }

    func testScreenCaptureDisplayGeometryRejectsSameIDLayoutScaleAndSizeChanges() {
        let cached = ScreenCaptureDisplayGeometry(
            displayID: 7,
            frame: CGRect(x: 0, y: 0, width: 1_920, height: 1_080),
            logicalSize: CGSize(width: 1_920, height: 1_080),
            pointPixelScale: 2
        )

        XCTAssertTrue(
            screenCaptureDisplayGeometryMatches(
                cached: cached,
                current: cached,
                expectedLogicalFrame: CGRect(x: 0, y: 900, width: 1_920, height: 1_080)
            )
        )
        XCTAssertFalse(
            screenCaptureDisplayGeometryMatches(
                cached: cached,
                current: ScreenCaptureDisplayGeometry(
                    displayID: 7,
                    frame: CGRect(x: 1_920, y: 0, width: 1_920, height: 1_080),
                    logicalSize: cached.logicalSize,
                    pointPixelScale: 2
                )
            )
        )
        XCTAssertEqual(
            screenCaptureDisplayGeometryMismatch(
                cached: cached,
                current: ScreenCaptureDisplayGeometry(
                    displayID: 7,
                    frame: CGRect(x: 1_920, y: 0, width: 1_920, height: 1_080),
                    logicalSize: cached.logicalSize,
                    pointPixelScale: 2
                )
            ),
            .frameOrigin
        )
        XCTAssertFalse(
            screenCaptureDisplayGeometryMatches(
                cached: cached,
                current: ScreenCaptureDisplayGeometry(
                    displayID: 7,
                    frame: cached.frame,
                    logicalSize: cached.logicalSize,
                    pointPixelScale: 1
                )
            )
        )
        XCTAssertEqual(
            screenCaptureDisplayGeometryMismatch(
                cached: cached,
                current: ScreenCaptureDisplayGeometry(
                    displayID: 7,
                    frame: cached.frame,
                    logicalSize: cached.logicalSize,
                    pointPixelScale: 1
                )
            ),
            .pointPixelScale
        )
        XCTAssertFalse(
            screenCaptureDisplayGeometryMatches(
                cached: cached,
                current: ScreenCaptureDisplayGeometry(
                    displayID: 7,
                    frame: cached.frame,
                    logicalSize: CGSize(width: 1_680, height: 1_050),
                    pointPixelScale: 2
                )
            )
        )
        XCTAssertEqual(
            screenCaptureDisplayGeometryMismatch(
                cached: cached,
                current: ScreenCaptureDisplayGeometry(
                    displayID: 7,
                    frame: cached.frame,
                    logicalSize: CGSize(width: 1_680, height: 1_050),
                    pointPixelScale: 2
                )
            ),
            .logicalSize
        )
        XCTAssertFalse(
            screenCaptureDisplayGeometryMatches(
                cached: cached,
                current: cached,
                expectedLogicalFrame: CGRect(x: 0, y: 0, width: 1_680, height: 1_050)
            )
        )
        XCTAssertEqual(
            screenCaptureDisplayGeometryMismatch(
                cached: cached,
                current: cached,
                expectedLogicalFrame: CGRect(x: 0, y: 0, width: 1_680, height: 1_050)
            ),
            .expectedLogicalSize
        )
    }

    func testScreenCaptureDisplayGeometryMismatchRetainsStrictLayoutChecks() {
        let cached = ScreenCaptureDisplayGeometry(
            displayID: 7,
            frame: CGRect(x: -2_560, y: 120, width: 2_560, height: 1_440),
            logicalSize: CGSize(width: 2_560, height: 1_440),
            pointPixelScale: 2
        )

        XCTAssertEqual(
            screenCaptureDisplayGeometryMismatch(
                cached: cached,
                current: ScreenCaptureDisplayGeometry(
                    displayID: 8,
                    frame: cached.frame,
                    logicalSize: cached.logicalSize,
                    pointPixelScale: cached.pointPixelScale
                )
            ),
            .displayID
        )
        XCTAssertEqual(
            screenCaptureDisplayGeometryMismatch(
                cached: cached,
                current: ScreenCaptureDisplayGeometry(
                    displayID: cached.displayID,
                    frame: CGRect(x: -2_560, y: 120, width: 3_008, height: 1_692),
                    logicalSize: cached.logicalSize,
                    pointPixelScale: cached.pointPixelScale
                )
            ),
            .frameSize
        )
    }

    func testScreenCaptureMetadataCacheSingleFlightsConcurrentLoads() async throws {
        let counter = ScreenCaptureMetadataLoadCounter()
        let cache = ScreenCaptureMetadataCache<Int>(maximumAge: 60) {
            let value = await counter.increment()
            try await Task.sleep(nanoseconds: 40_000_000)
            return value
        }

        async let first = cache.snapshot()
        async let second = cache.snapshot()
        async let third = cache.snapshot()
        let snapshots = try await (first, second, third)

        XCTAssertEqual(snapshots.0.value, 1)
        XCTAssertEqual(snapshots.1.value, 1)
        XCTAssertEqual(snapshots.2.value, 1)
        XCTAssertEqual(snapshots.0.generation, snapshots.1.generation)
        XCTAssertEqual(snapshots.1.generation, snapshots.2.generation)
        let loadCount = await counter.value
        XCTAssertEqual(loadCount, 1)
    }

    func testScreenCaptureMetadataRefreshIsSingleFlightForStaleGeneration() async throws {
        let counter = ScreenCaptureMetadataLoadCounter()
        let cache = ScreenCaptureMetadataCache<Int>(maximumAge: 60) {
            let value = await counter.increment()
            try await Task.sleep(nanoseconds: 30_000_000)
            return value
        }
        let stale = try await cache.snapshot()

        async let first = cache.refreshed(after: stale.generation)
        async let second = cache.refreshed(after: stale.generation)
        let refreshed = try await (first, second)

        XCTAssertEqual(refreshed.0.value, 2)
        XCTAssertEqual(refreshed.1.value, 2)
        XCTAssertNotEqual(refreshed.0.generation, stale.generation)
        XCTAssertEqual(refreshed.0.generation, refreshed.1.generation)
        let loadCount = await counter.value
        XCTAssertEqual(loadCount, 2)
    }

    func testOlderLifecycleTaskCannotInvalidateNewerPrewarm() async throws {
        let counter = ScreenCaptureMetadataLoadCounter()
        let cache = ScreenCaptureMetadataCache<Int>(maximumAge: .infinity) {
            await counter.increment()
        }

        let newerTransitionAccepted = await cache.applyLifecycleTransition(
            generation: 2,
            invalidateCachedValue: true
        )
        XCTAssertTrue(newerTransitionAccepted)
        let newerPrewarm = try await cache.snapshot()

        let olderTransitionAccepted = await cache.applyLifecycleTransition(
            generation: 1,
            invalidateCachedValue: true
        )
        XCTAssertFalse(olderTransitionAccepted)
        let retained = try await cache.snapshot()

        XCTAssertEqual(retained.value, newerPrewarm.value)
        XCTAssertEqual(retained.generation, newerPrewarm.generation)
        let loadCount = await counter.value
        XCTAssertEqual(loadCount, 1)
    }

    func testWindowCandidateFetchTimesOutWithoutWaitingForBlockedWindowServerWork() async {
        let singleFlight = ScreenshotWindowCandidateSingleFlight()
        let startedAt = ProcessInfo.processInfo.systemUptime
        let result = await fetchScreenshotWindowCandidates(
            singleFlight: singleFlight,
            timeoutNanoseconds: 20_000_000
        ) {
            Thread.sleep(forTimeInterval: 0.4)
            return [
                ScreenshotWindowCandidate(
                    windowID: 91,
                    ownerPID: 42,
                    frame: CGRect(x: 10, y: 10, width: 320, height: 240),
                    ownerName: "Late Window",
                    title: nil
                )
            ]
        }
        let elapsed = ProcessInfo.processInfo.systemUptime - startedAt

        XCTAssertTrue(result.timedOut)
        XCTAssertTrue(result.candidates.isEmpty)
        XCTAssertLessThan(elapsed, 0.2)
    }

    func testWindowCandidateFetchReturnsFastProviderResult() async {
        let singleFlight = ScreenshotWindowCandidateSingleFlight()
        let candidate = ScreenshotWindowCandidate(
            windowID: 92,
            ownerPID: 43,
            frame: CGRect(x: 20, y: 20, width: 640, height: 480),
            ownerName: "Ready Window",
            title: "Document"
        )
        let result = await fetchScreenshotWindowCandidates(
            singleFlight: singleFlight,
            timeoutNanoseconds: 200_000_000
        ) {
            [candidate]
        }

        XCTAssertFalse(result.timedOut)
        XCTAssertEqual(result.candidates, [candidate])
    }

    func testWindowCandidateFetchDoesNotAccumulateBlockedProvidersAfterTimeout() async {
        let singleFlight = ScreenshotWindowCandidateSingleFlight()
        let counter = SynchronousInvocationCounter()

        async let first = fetchScreenshotWindowCandidates(
            singleFlight: singleFlight,
            timeoutNanoseconds: 25_000_000
        ) {
            counter.increment()
            Thread.sleep(forTimeInterval: 0.3)
            return []
        }
        try? await Task.sleep(nanoseconds: 5_000_000)
        async let second = fetchScreenshotWindowCandidates(
            singleFlight: singleFlight,
            timeoutNanoseconds: 25_000_000
        ) {
            counter.increment()
            return []
        }

        let results = await (first, second)
        XCTAssertTrue(results.0.timedOut)
        XCTAssertTrue(results.1.timedOut)
        XCTAssertEqual(counter.value, 1)
    }

    func testScrollFrameCapturerUsesInjectedModernBackendAndExcludesPEEKWindows() async throws {
        let expectedRect = CGRect(x: 120, y: 80, width: 64, height: 48)
        let expectedImage = try makeSolidPixelBuffer(
            width: 64,
            height: 48,
            value: 140
        ).makeCGImage()
        let backend = RecordingScreenImageCapturer(image: expectedImage)
        let capturer = QuartzScrollFrameCapturer(
            screenCapturer: backend,
            permissionGranted: { true }
        )

        let result = try await capturer.capture(rect: expectedRect)

        XCTAssertEqual(result.width, expectedImage.width)
        XCTAssertEqual(result.height, expectedImage.height)
        let capturedRects = await backend.capturedRects()
        XCTAssertEqual(capturedRects, [expectedRect])
        let exclusionFlags = await backend.currentApplicationExclusionFlags()
        XCTAssertEqual(exclusionFlags, [true])
    }

    func testScrollFrameCapturerFailsBeforeBackendWhenPermissionDenied() async throws {
        let image = try makeSolidPixelBuffer(width: 2, height: 2, value: 0)
            .makeCGImage()
        let backend = RecordingScreenImageCapturer(image: image)
        let capturer = QuartzScrollFrameCapturer(
            screenCapturer: backend,
            permissionGranted: { false }
        )

        do {
            _ = try await capturer.capture(
                rect: CGRect(x: 0, y: 0, width: 2, height: 2)
            )
            XCTFail("Expected permission failure")
        } catch {
            XCTAssertEqual(
                error as? ScrollCaptureError,
                .screenRecordingPermissionDenied
            )
        }
        let capturedRects = await backend.capturedRects()
        XCTAssertTrue(capturedRects.isEmpty)
    }

    func testSelectionClickAndDragThresholdDoNotConflict() {
        let start = CGPoint(x: 120, y: 80)
        XCTAssertFalse(
            screenshotSelectionGestureIsDrag(
                from: start,
                to: CGPoint(x: 123.99, y: 80)
            )
        )
        XCTAssertTrue(
            screenshotSelectionGestureIsDrag(
                from: start,
                to: CGPoint(x: 124, y: 80)
            )
        )
        XCTAssertTrue(
            screenshotSelectionGestureIsDrag(
                from: start,
                to: CGPoint(x: 123, y: 83)
            )
        )
    }

    func testPixelCoordinateUsesRetinaScaleAndAppKitTopConversion() {
        let frame = CGRect(x: -100, y: 50, width: 100, height: 50)
        XCTAssertEqual(
            screenshotPixelCoordinate(
                at: CGPoint(x: -100, y: 100),
                screenFrame: frame,
                pixelWidth: 200,
                pixelHeight: 100
            ),
            ScreenshotPixelCoordinate(x: 0, y: 0)
        )
        XCTAssertEqual(
            screenshotPixelCoordinate(
                at: CGPoint(x: 0, y: 50),
                screenFrame: frame,
                pixelWidth: 200,
                pixelHeight: 100
            ),
            ScreenshotPixelCoordinate(x: 199, y: 99)
        )
        XCTAssertEqual(
            screenshotPixelCoordinate(
                at: CGPoint(x: -50, y: 75),
                screenFrame: frame,
                pixelWidth: 200,
                pixelHeight: 100
            ),
            ScreenshotPixelCoordinate(x: 100, y: 50)
        )
    }

    func testPixelColorFormatsRGBAndHexForClipboard() throws {
        let color = try XCTUnwrap(
            ScreenshotPixelColor(
                color: NSColor(
                    srgbRed: 47.0 / 255,
                    green: 128.0 / 255,
                    blue: 237.0 / 255,
                    alpha: 1
                )
            )
        )
        XCTAssertEqual(color.hexString, "#2F80ED")
        XCTAssertEqual(color.rgbString, "RGB(47, 128, 237)")
        XCTAssertEqual(color.clipboardString, "RGB(47, 128, 237)  #2F80ED")
    }

    func testEditorZoomKeepsFitAtOneAndClampsPanAtTwoTimes() {
        let viewport = CGRect(x: 0, y: 0, width: 400, height: 300)
        let fit = screenshotEditorDisplayedImageRect(
            imageSize: CGSize(width: 200, height: 100),
            viewportBounds: viewport,
            contentInset: 20,
            zoomScale: 1,
            panOffset: CGSize(width: 500, height: -500)
        )
        XCTAssertEqual(fit, CGRect(x: 20, y: 60, width: 360, height: 180))

        let zoomed = screenshotEditorDisplayedImageRect(
            imageSize: CGSize(width: 200, height: 100),
            viewportBounds: viewport,
            contentInset: 20,
            zoomScale: 2,
            panOffset: CGSize(width: 500, height: -500)
        )
        XCTAssertEqual(zoomed, CGRect(x: 20, y: -80, width: 720, height: 360))
    }

    func testGlobalScreenshotHotkeyDefaultsAndDescriptions() {
        let defaultModifiers = UInt32(cmdKey | optionKey)
        XCTAssertEqual(
            ScreenshotHotKeyConfiguration.defaults.region,
            ScreenshotHotKey(keyCode: UInt32(kVK_ANSI_2), modifiers: defaultModifiers)
        )
        XCTAssertEqual(
            ScreenshotHotKeyConfiguration.defaults.scrolling,
            ScreenshotHotKey(keyCode: UInt32(kVK_ANSI_3), modifiers: defaultModifiers)
        )
        XCTAssertEqual(
            ScreenshotHotKeyConfiguration.defaults.ocr,
            ScreenshotHotKey(keyCode: UInt32(kVK_ANSI_4), modifiers: defaultModifiers)
        )
        XCTAssertEqual(
            ScreenshotHotKeyConfiguration.defaults.translation,
            ScreenshotHotKey(keyCode: UInt32(kVK_ANSI_T), modifiers: defaultModifiers)
        )
        XCTAssertEqual(ScreenshotGlobalHotKeyAction.region.defaultShortcut.displayString, "⌥⌘2")
        XCTAssertEqual(ScreenshotGlobalHotKeyAction.scrolling.defaultShortcut.displayString, "⌥⌘3")
        XCTAssertEqual(ScreenshotGlobalHotKeyAction.ocr.defaultShortcut.displayString, "⌥⌘4")
        XCTAssertEqual(
            ScreenshotGlobalHotKeyAction.translation.defaultShortcut.displayString,
            "⌥⌘T"
        )
        XCTAssertTrue(ScreenshotHotKeyConfiguration.defaults.isValid)
    }

    func testTranslationPanelLayoutCentersAndFitsSmallDisplays() {
        let large = TranslationPanelLayout.centeredFrame(
            in: CGRect(x: -1_440, y: 0, width: 1_440, height: 900)
        )
        XCTAssertEqual(large.width, TranslationPanelLayout.width)
        XCTAssertEqual(large.height, TranslationPanelLayout.height)
        XCTAssertEqual(large.midX, -720, accuracy: 0.5)
        XCTAssertEqual(large.midY, 450, accuracy: 0.5)

        let compact = TranslationPanelLayout.centeredFrame(
            in: CGRect(x: 0, y: 0, width: 900, height: 620)
        )
        XCTAssertEqual(compact.width, 852)
        XCTAssertEqual(compact.height, 572)
        XCTAssertTrue(CGRect(x: 0, y: 0, width: 900, height: 620).contains(compact))
    }

    func testTranslationPanelDismissesOnlyAfterVisiblePanelLosesKeyStatus() {
        XCTAssertFalse(
            TranslationPanelDismissalPolicy.shouldDismissAfterKeyChange(
                isVisible: true,
                isKeyWindow: true
            )
        )
        XCTAssertFalse(
            TranslationPanelDismissalPolicy.shouldDismissAfterKeyChange(
                isVisible: false,
                isKeyWindow: false
            )
        )
        XCTAssertTrue(
            TranslationPanelDismissalPolicy.shouldDismissAfterKeyChange(
                isVisible: true,
                isKeyWindow: false
            )
        )
    }

    func testTranslationRequestPolicyTrimsAndRejectsWhitespace() {
        XCTAssertFalse(TranslationRequestPolicy.shouldTranslate(" \n\t "))
        XCTAssertTrue(TranslationRequestPolicy.shouldTranslate("Hello"))

        let oversized = String(repeating: "A", count: 5_200)
        XCTAssertEqual(
            TranslationRequestPolicy.normalizedText(oversized).count,
            TranslationRequestPolicy.maximumCharacterCount
        )
        XCTAssertEqual(TranslationRequestPolicy.availabilityTimeoutNanoseconds, 5_000_000_000)
        XCTAssertEqual(TranslationRequestPolicy.sessionActivationTimeoutNanoseconds, 2_500_000_000)
        XCTAssertEqual(TranslationRequestPolicy.translationTimeoutNanoseconds, 10_000_000_000)
        XCTAssertTrue(
            TranslationRequestPolicy.shouldSubmit(
                text: "Hello",
                pendingText: nil,
                isTranslating: false
            )
        )
        XCTAssertFalse(
            TranslationRequestPolicy.shouldSubmit(
                text: "Hello",
                pendingText: "Hello",
                isTranslating: true
            )
        )
        XCTAssertTrue(
            TranslationRequestPolicy.shouldSubmit(
                text: "Hello again",
                pendingText: "Hello",
                isTranslating: true
            )
        )
    }

    func testTranslationRequestPolicyRejectsStaleGenerationAndChangedText() {
        XCTAssertTrue(
            TranslationRequestPolicy.isCurrent(
                requestGeneration: 7,
                requestText: "Hello",
                currentGeneration: 7,
                currentText: "Hello"
            )
        )
        XCTAssertFalse(
            TranslationRequestPolicy.isCurrent(
                requestGeneration: 7,
                requestText: "Hello",
                currentGeneration: 8,
                currentText: "Hello"
            )
        )
        XCTAssertFalse(
            TranslationRequestPolicy.isCurrent(
                requestGeneration: 7,
                requestText: "Hello",
                currentGeneration: 7,
                currentText: "Hello world"
            )
        )
        XCTAssertTrue(TranslationPanelPhase.failed("timeout").isRetryableFailure)
        XCTAssertFalse(TranslationPanelPhase.translating.isRetryableFailure)
        XCTAssertFalse(TranslationPanelPhase.stale.isRetryableFailure)
        XCTAssertFalse(TranslationPanelPhase.unchanged.isRetryableFailure)
    }

    func testTranslationLanguageDescriptorsDeduplicateAndSort() {
        let descriptors = TranslationLanguagePresentation.descriptors(
            for: ["zh-Hans", "en", "en"],
            locale: Locale(identifier: "en")
        )
        XCTAssertEqual(Set(descriptors.map(\.identifier)), Set(["zh-Hans", "en"]))
        XCTAssertEqual(
            descriptors.map(\.displayName),
            descriptors.map(\.displayName).sorted {
                $0.localizedStandardCompare($1) == .orderedAscending
            }
        )
    }

    func testTranslationRoutingKeepsConfiguredTargetLanguage() {
        XCTAssertEqual(
            TranslationLanguagePresentation.preferredSystemTargetIdentifier(
                from: ["zh-Hans-CN", "en-CN"]
            ),
            "zh-Hans-CN"
        )
        XCTAssertEqual(
            TranslationLanguagePresentation.automaticTargetIdentifier(
                sourceIdentifier: "zh-Hans",
                preferredTargetIdentifier: "zh-Hans-CN"
            ),
            "zh-Hans-CN"
        )
        XCTAssertEqual(
            TranslationLanguagePresentation.automaticTargetIdentifier(
                sourceIdentifier: "en-US",
                preferredTargetIdentifier: "en-CN"
            ),
            "en-CN"
        )
        XCTAssertEqual(
            TranslationLanguagePresentation.automaticTargetIdentifier(
                sourceIdentifier: "en",
                preferredTargetIdentifier: "zh-Hans-CN"
            ),
            "zh-Hans-CN"
        )
    }

    func testTranslationRoutingDetectsShortEnglishAndChineseText() {
        XCTAssertEqual(
            TranslationLanguagePresentation.automaticSourceIdentifier(for: "Hello world"),
            "en"
        )
        XCTAssertEqual(
            TranslationLanguagePresentation.automaticSourceIdentifier(for: "tesla"),
            "en"
        )
        XCTAssertEqual(
            TranslationLanguagePresentation.automaticSourceIdentifier(for: "Tesla"),
            "en"
        )
        XCTAssertEqual(
            TranslationLanguagePresentation.automaticSourceIdentifier(for: "OpenAI"),
            "en"
        )
        XCTAssertEqual(
            TranslationLanguagePresentation.automaticSourceIdentifier(for: "iPhone"),
            "en"
        )
        XCTAssertEqual(
            TranslationLanguagePresentation.automaticSourceIdentifier(for: "bonjour"),
            "fr"
        )
        XCTAssertEqual(
            TranslationLanguagePresentation.automaticSourceIdentifier(for: "goedemorgen"),
            "nl"
        )
        XCTAssertEqual(
            TranslationLanguagePresentation.automaticSourceIdentifier(for: "你好世界"),
            "zh-Hans"
        )
        XCTAssertNil(
            TranslationLanguagePresentation.automaticSourceIdentifier(for: "12345")
        )
    }

    func testTranslationRoutingDistinguishesChineseScriptsWithoutSharedCharacterFalsePositives() {
        // Characters shared by Simplified and Traditional Chinese are ambiguous;
        // they must retain the stable Simplified Chinese default while typing.
        for text in ["搜", "搜答", "搜答案", "答案", "文件", "今天", "你好世界"] {
            XCTAssertEqual(
                TranslationLanguagePresentation.automaticSourceIdentifier(for: text),
                "zh-Hans",
                "Shared-character input unexpectedly changed script for: \(text)"
            )
        }

        for text in ["显示", "输入", "语言", "档案", "资料", "繁体中文", "开启网页", "台湾"] {
            XCTAssertEqual(
                TranslationLanguagePresentation.automaticSourceIdentifier(for: text),
                "zh-Hans",
                "Simplified Chinese input was misclassified: \(text)"
            )
        }

        for text in ["顯示", "輸入", "語言", "檔案", "資料", "繁體中文", "開啟網頁", "台灣"] {
            XCTAssertEqual(
                TranslationLanguagePresentation.automaticSourceIdentifier(for: text),
                "zh-Hant",
                "Traditional Chinese input was misclassified: \(text)"
            )
        }

        let progressiveInput = [
            ("搜", "zh-Hans"),
            ("搜答", "zh-Hans"),
            ("搜答案", "zh-Hans"),
            ("搜答案显", "zh-Hans"),
            ("搜答案显示", "zh-Hans"),
            ("搜答案顯", "zh-Hant"),
            ("搜答案顯示", "zh-Hant")
        ]
        for (text, expectedIdentifier) in progressiveInput {
            XCTAssertEqual(
                TranslationLanguagePresentation.automaticSourceIdentifier(for: text),
                expectedIdentifier,
                "Progressive input produced an unstable script for: \(text)"
            )
        }
    }

    func testTranslationResponseCannotOverrideSubmittedLanguageSnapshot() {
        XCTAssertEqual(
            TranslationResponseLanguagePolicy.sourceIdentifier(
                submittedIdentifier: "en",
                responseIdentifier: "nl"
            ),
            "en"
        )
        XCTAssertEqual(
            TranslationResponseLanguagePolicy.sourceIdentifier(
                submittedIdentifier: nil,
                responseIdentifier: "nl"
            ),
            "nl"
        )
        XCTAssertEqual(
            TranslationResponseLanguagePolicy.targetIdentifier(
                submittedIdentifier: "zh-Hans",
                responseIdentifier: "zh-Hant"
            ),
            "zh-Hans"
        )
    }

    func testTranslationLanguageEquivalencePreservesOnlyMatchingLanguageAndScript() {
        XCTAssertTrue(
            TranslationLanguageEquivalencePolicy.areEquivalent(
                sourceIdentifier: "en-US",
                targetIdentifier: "en-CN"
            )
        )
        XCTAssertTrue(
            TranslationLanguageEquivalencePolicy.areEquivalent(
                sourceIdentifier: "zh-Hans",
                targetIdentifier: "zh-Hans-CN"
            )
        )
        XCTAssertFalse(
            TranslationLanguageEquivalencePolicy.areEquivalent(
                sourceIdentifier: "zh-Hant",
                targetIdentifier: "zh-Hans-CN"
            )
        )
        XCTAssertFalse(
            TranslationLanguageEquivalencePolicy.areEquivalent(
                sourceIdentifier: "en",
                targetIdentifier: "zh-Hans"
            )
        )
        XCTAssertFalse(
            TranslationLanguageEquivalencePolicy.areEquivalent(
                sourceIdentifier: nil,
                targetIdentifier: "zh-Hans"
            )
        )
    }

    func testTranslationRoutingUsesDominantScriptForMixedLanguageText() {
        XCTAssertTrue(
            TranslationLanguagePresentation.automaticSourceIdentifier(for: "你好啊 GPT")?
                .hasPrefix("zh") == true
        )
        XCTAssertEqual(
            TranslationLanguagePresentation.automaticSourceIdentifier(for: "Привет GPT"),
            "ru"
        )
        XCTAssertEqual(
            TranslationLanguagePresentation.automaticSourceIdentifier(for: "Hello мир"),
            "en"
        )
        XCTAssertEqual(
            TranslationLanguagePresentation.automaticSourceIdentifier(for: "今日は OpenAI"),
            "ja"
        )
        XCTAssertEqual(
            TranslationLanguagePresentation.automaticSourceIdentifier(for: "안녕하세요 GPT"),
            "ko"
        )
        XCTAssertEqual(
            TranslationLanguagePresentation.automaticSourceIdentifier(for: "مرحبا GPT"),
            "ar"
        )
        XCTAssertEqual(
            TranslationLanguagePresentation.automaticSourceIdentifier(for: "GPT"),
            "en"
        )
    }

    func testTranslationCloudConfigurationRequiresOnlyProviderSpecificFields() {
        XCTAssertFalse(
            TranslationCloudConfigurationPolicy.isComplete(
                provider: .baidu,
                appID: "",
                hasSecret: true
            )
        )
        XCTAssertTrue(
            TranslationCloudConfigurationPolicy.isComplete(
                provider: .baidu,
                appID: "app-id",
                hasSecret: true
            )
        )
        XCTAssertTrue(
            TranslationCloudConfigurationPolicy.isComplete(
                provider: .google,
                appID: nil,
                hasSecret: true
            )
        )
        XCTAssertFalse(
            TranslationCloudConfigurationPolicy.isComplete(
                provider: .google,
                appID: nil,
                hasSecret: false
            )
        )
    }

    func testTranslationCloudLanguageMappingUsesOfficialProviderCodes() {
        XCTAssertEqual(
            TranslationCloudLanguageMapper.code(
                for: "zh-Hans",
                provider: .baidu,
                isSource: false
            ),
            "zh"
        )
        XCTAssertEqual(
            TranslationCloudLanguageMapper.code(
                for: "ja",
                provider: .baidu,
                isSource: false
            ),
            "jp"
        )
        XCTAssertEqual(
            TranslationCloudLanguageMapper.code(
                for: "zh-Hant-TW",
                provider: .google,
                isSource: false
            ),
            "zh-TW"
        )
        XCTAssertNil(
            TranslationCloudLanguageMapper.code(
                for: nil,
                provider: .google,
                isSource: true
            )
        )
    }

    func testRegionalSystemLanguagesKeepTheirLanguageInLabelsAndCloudRequests() {
        let displayLocale = Locale(identifier: "en")
        let cases = [("en-HK", "en", "en"), ("en-TW", "en", "en"),
                     ("en-CN", "en", "en"), ("ja-HK", "ja", "jp")]
        for (identifier, googleCode, baiduCode) in cases {
            let target = TranslationLanguagePresentation.preferredSystemTargetIdentifier(from: [identifier])
            XCTAssertEqual(
                TranslationLanguagePresentation.localizedName(for: target, locale: displayLocale),
                displayLocale.localizedString(forIdentifier: Locale.Language(identifier: identifier).minimalIdentifier),
                identifier
            )
            XCTAssertEqual(TranslationCloudLanguageMapper.code(for: target, provider: .google, isSource: false), googleCode, identifier)
            XCTAssertEqual(TranslationCloudLanguageMapper.code(for: target, provider: .baidu, isSource: true), baiduCode, identifier)
        }
    }

    func testChineseScriptPrecedesRegionForLabelsCloudRequestsAndEquivalence() {
        let displayLocale = Locale(identifier: "en")
        let cases = [
            ("zh", "zh-Hans"), ("zh-CN", "zh-Hans"), ("zh-Hans-HK", "zh-Hans"),
            ("zh-Hant-CN", "zh-Hant"), ("zh-TW", "zh-Hant"), ("zh_HK", "zh-Hant"),
            ("zh-MO", "zh-Hant")
        ]
        for (identifier, expectedScript) in cases {
            let traditional = expectedScript == "zh-Hant"
            XCTAssertEqual(
                TranslationLanguagePresentation.localizedName(for: identifier, locale: displayLocale),
                displayLocale.localizedString(forIdentifier: expectedScript), identifier
            )
            XCTAssertEqual(TranslationCloudLanguageMapper.code(for: identifier, provider: .google, isSource: false),
                           traditional ? "zh-TW" : "zh-CN", identifier)
            XCTAssertEqual(TranslationCloudLanguageMapper.code(for: identifier, provider: .baidu, isSource: false),
                           traditional ? "cht" : "zh", identifier)
            XCTAssertTrue(TranslationLanguageEquivalencePolicy.areEquivalent(
                sourceIdentifier: identifier, targetIdentifier: expectedScript
            ), identifier)
            XCTAssertFalse(TranslationLanguageEquivalencePolicy.areEquivalent(
                sourceIdentifier: identifier, targetIdentifier: traditional ? "zh-Hans" : "zh-Hant"
            ), identifier)
        }
    }

    func testBaiduSignatureUsesExpectedMD5Digest() {
        XCTAssertEqual(
            TranslationCloudClient.md5("2015063000000001apple143566028812345678"),
            "f89f9594663708c1605f3d736d01d2d4"
        )
    }

    func testGoogleTranslationRequestKeepsAPIKeyOutOfURL() throws {
        let apiKey = "test-secret-key?with=url-sensitive-characters"
        let request = try TranslationCloudRequestBuilder.googleTranslationV2(
            text: "Hello, PEEK",
            sourceIdentifier: "en-US",
            targetIdentifier: "zh-Hans",
            apiKey: apiKey
        )

        XCTAssertEqual(
            request.url?.absoluteString,
            "https://translation.googleapis.com/language/translate/v2"
        )
        XCTAssertNil(request.url?.query)
        XCTAssertFalse(request.url?.absoluteString.contains(apiKey) == true)
        XCTAssertEqual(request.value(forHTTPHeaderField: "x-goog-api-key"), apiKey)
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.timeoutInterval, 12)
        XCTAssertEqual(
            request.value(forHTTPHeaderField: "Content-Type"),
            "application/json; charset=utf-8"
        )

        let bodyData = try XCTUnwrap(request.httpBody)
        let body = try XCTUnwrap(
            JSONSerialization.jsonObject(with: bodyData) as? [String: String]
        )
        XCTAssertEqual(body["q"], "Hello, PEEK")
        XCTAssertEqual(body["source"], "en")
        XCTAssertEqual(body["target"], "zh-CN")
        XCTAssertEqual(body["format"], "text")
        XCTAssertFalse(String(decoding: bodyData, as: UTF8.self).contains(apiKey))
    }

    func testGoogleTranslationRequestOmitsAutomaticSourceAndRejectsEmptyAPIKey() throws {
        let request = try TranslationCloudRequestBuilder.googleTranslationV2(
            text: "Hello",
            sourceIdentifier: nil,
            targetIdentifier: "de",
            apiKey: "  google-key  "
        )
        let bodyData = try XCTUnwrap(request.httpBody)
        let body = try XCTUnwrap(
            JSONSerialization.jsonObject(with: bodyData) as? [String: String]
        )

        XCTAssertNil(body["source"])
        XCTAssertEqual(body["target"], "de")
        XCTAssertEqual(request.value(forHTTPHeaderField: "x-goog-api-key"), "google-key")
        XCTAssertThrowsError(
            try TranslationCloudRequestBuilder.googleTranslationV2(
                text: "Hello",
                sourceIdentifier: nil,
                targetIdentifier: "de",
                apiKey: " \n "
            )
        ) { error in
            XCTAssertEqual(
                error.localizedDescription,
                TranslationCloudError.invalidConfiguration.localizedDescription
            )
        }
    }

    @available(macOS 15.0, *)
    func testTranslationAvailabilityPolicyDoesNotCreateSessionBeforeLanguagePackIsInstalled() {
        XCTAssertEqual(
            TranslationAvailabilityPolicy.outcome(for: .installed),
            .ready
        )
        XCTAssertEqual(
            TranslationAvailabilityPolicy.outcome(for: .supported),
            .requiresDownload
        )
        XCTAssertEqual(
            TranslationAvailabilityPolicy.outcome(for: .unsupported),
            .unsupported
        )
    }

    @available(macOS 15.0, *)
    func testTranslationConfigurationInvalidationChangesSameLanguagePairVersion() {
        let source = Locale.Language(identifier: "en")
        let target = Locale.Language(identifier: "zh-Hans")
        var configuration = TranslationSession.Configuration(source: source, target: target)
        let originalVersion = configuration.version

        configuration.invalidate()

        XCTAssertEqual(configuration.source, source)
        XCTAssertEqual(configuration.target, target)
        XCTAssertNotEqual(configuration.version, originalVersion)
    }

    func testTranslationLanguageSettingsLinkTargetsTranslationPreferences() {
        XCTAssertEqual(
            TranslationLanguageSettings.url.absoluteString,
            "x-apple.systempreferences:com.apple.Localization-Settings.extension?translation"
        )
    }

    func testHotkeyAcceptsSupportedKeysWithRequiredModifiers() {
        let shortcuts = [
            ScreenshotHotKey(
                keyCode: UInt32(kVK_ANSI_A),
                modifiers: UInt32(cmdKey)
            ),
            ScreenshotHotKey(
                keyCode: UInt32(kVK_F12),
                modifiers: UInt32(optionKey | shiftKey)
            ),
            ScreenshotHotKey(
                keyCode: UInt32(kVK_Space),
                modifiers: UInt32(controlKey)
            )
        ]

        XCTAssertTrue(shortcuts.allSatisfy(\.isValid))
        XCTAssertEqual(shortcuts[0].displayString, "⌘A")
        XCTAssertEqual(shortcuts[1].displayString, "⌥⇧F12")
        XCTAssertEqual(shortcuts[2].displayString, "⌃空格")
    }

    func testHotkeyRejectsMissingRequiredModifierUnknownKeyAndUnsupportedFlags() {
        let shortcuts = [
            ScreenshotHotKey(
                keyCode: UInt32(kVK_ANSI_A),
                modifiers: 0
            ),
            ScreenshotHotKey(
                keyCode: UInt32(kVK_ANSI_A),
                modifiers: UInt32(shiftKey)
            ),
            ScreenshotHotKey(
                keyCode: UInt32.max,
                modifiers: UInt32(cmdKey)
            ),
            ScreenshotHotKey(
                keyCode: UInt32(kVK_ANSI_A),
                modifiers: UInt32(cmdKey) | UInt32(1 << 31)
            )
        ]

        XCTAssertTrue(shortcuts.allSatisfy { !$0.isValid })
    }

    func testHotkeyConfigurationRejectsInvalidShortcut() {
        let invalidShortcut = ScreenshotHotKey(
            keyCode: UInt32(kVK_ANSI_R),
            modifiers: UInt32(shiftKey)
        )
        let configuration = ScreenshotHotKeyConfiguration(
            region: invalidShortcut,
            scrolling: nil,
            ocr: nil
        )

        XCTAssertThrowsError(try configuration.validate()) { error in
            XCTAssertEqual(
                error as? ScreenshotHotKeyConfigurationError,
                .invalidShortcut(.region)
            )
        }
        XCTAssertFalse(configuration.isValid)
    }

    func testHotkeyConfigurationRejectsApplicationDuplicate() {
        let duplicate = ScreenshotHotKey(
            keyCode: UInt32(kVK_ANSI_D),
            modifiers: UInt32(controlKey | optionKey)
        )
        let configuration = ScreenshotHotKeyConfiguration(
            region: duplicate,
            scrolling: duplicate,
            ocr: nil
        )

        XCTAssertThrowsError(try configuration.validate()) { error in
            XCTAssertEqual(
                error as? ScreenshotHotKeyConfigurationError,
                .duplicateShortcut(.region, .scrolling)
            )
        }
        XCTAssertFalse(configuration.isValid)
    }

    func testHotkeyConfigurationRejectsPEEKMenuShortcut() {
        let configuration = ScreenshotHotKeyConfiguration(
            region: ScreenshotHotKey(
                keyCode: UInt32(kVK_ANSI_Q),
                modifiers: UInt32(cmdKey)
            ),
            scrolling: nil,
            ocr: nil
        )

        XCTAssertThrowsError(try configuration.validate()) { error in
            XCTAssertEqual(
                error as? ScreenshotHotKeyConfigurationError,
                .applicationReservedShortcut(.region)
            )
        }
    }

    @MainActor
    func testSystemHotkeyDetectorOnlyReturnsEnabledEntries() {
        let enabledShortcut: NSDictionary = [
            kHISymbolicHotKeyEnabled as String: true,
            kHISymbolicHotKeyCode as String: NSNumber(value: kVK_ANSI_3),
            kHISymbolicHotKeyModifiers as String: NSNumber(value: cmdKey | shiftKey)
        ]
        let disabledShortcut: NSDictionary = [
            kHISymbolicHotKeyEnabled as String: false,
            kHISymbolicHotKeyCode as String: NSNumber(value: kVK_ANSI_4),
            kHISymbolicHotKeyModifiers as String: NSNumber(value: cmdKey | shiftKey)
        ]

        let shortcuts = ScreenshotSystemHotKeyConflictDetector.enabledShortcuts(
            from: [enabledShortcut, disabledShortcut] as NSArray
        )

        XCTAssertEqual(shortcuts, [ScreenshotHotKey(
            keyCode: UInt32(kVK_ANSI_3),
            modifiers: UInt32(cmdKey | shiftKey)
        )])
    }

    func testNilShortcutDisablesActionAndSurvivesCodingRoundTrip() throws {
        var configuration = ScreenshotHotKeyConfiguration.defaults
        configuration[.scrolling] = nil

        XCTAssertNoThrow(try configuration.validate())
        XCTAssertNil(configuration[.scrolling])

        let encoded = try JSONEncoder().encode(configuration)
        let decoded = try JSONDecoder().decode(
            ScreenshotHotKeyConfiguration.self,
            from: encoded
        )
        XCTAssertEqual(decoded, configuration)
        XCTAssertNil(decoded.scrolling)
    }

    @MainActor
    func testHotkeyConfigurationReloadsFromIsolatedUserDefaultsSuite() throws {
        let (userDefaults, suiteName) = try makeIsolatedUserDefaults()
        defer { userDefaults.removePersistentDomain(forName: suiteName) }

        let configuration = ScreenshotHotKeyConfiguration(
            region: ScreenshotHotKey(
                keyCode: UInt32(kVK_ANSI_R),
                modifiers: UInt32(controlKey | shiftKey)
            ),
            scrolling: nil,
            ocr: ScreenshotHotKey(
                keyCode: UInt32(kVK_F10),
                modifiers: UInt32(cmdKey | optionKey)
            )
        )
        userDefaults.set(
            try JSONEncoder().encode(configuration),
            forKey: ScreenshotGlobalHotKeyManager.storageKey
        )

        let reloadedManager = ScreenshotGlobalHotKeyManager(userDefaults: userDefaults)

        XCTAssertEqual(reloadedManager.configuration, configuration)
        XCTAssertEqual(reloadedManager.shortcut(for: .region), configuration.region)
        XCTAssertNil(reloadedManager.shortcut(for: .scrolling))
        XCTAssertEqual(reloadedManager.shortcut(for: .ocr), configuration.ocr)
    }

    @MainActor
    func testDisablingHotkeyPersistsNilAndReloadsFromIsolatedSuite() throws {
        let (userDefaults, suiteName) = try makeIsolatedUserDefaults()
        defer { userDefaults.removePersistentDomain(forName: suiteName) }
        let manager = ScreenshotGlobalHotKeyManager(userDefaults: userDefaults)

        manager.disable(.scrolling)

        let persistedData = try XCTUnwrap(
            userDefaults.data(forKey: ScreenshotGlobalHotKeyManager.storageKey)
        )
        let persistedConfiguration = try JSONDecoder().decode(
            ScreenshotHotKeyConfiguration.self,
            from: persistedData
        )
        let reloadedManager = ScreenshotGlobalHotKeyManager(userDefaults: userDefaults)
        XCTAssertNil(persistedConfiguration.scrolling)
        XCTAssertNil(reloadedManager.shortcut(for: .scrolling))
        XCTAssertEqual(
            reloadedManager.shortcut(for: .region),
            ScreenshotGlobalHotKeyAction.region.defaultShortcut
        )
        XCTAssertEqual(
            reloadedManager.shortcut(for: .ocr),
            ScreenshotGlobalHotKeyAction.ocr.defaultShortcut
        )
    }

    @MainActor
    func testDamagedOrInvalidPersistedHotkeysFallBackToDefaults() throws {
        let (userDefaults, suiteName) = try makeIsolatedUserDefaults()
        defer { userDefaults.removePersistentDomain(forName: suiteName) }

        userDefaults.set(
            Data("not valid hotkey json".utf8),
            forKey: ScreenshotGlobalHotKeyManager.storageKey
        )
        let damagedDataManager = ScreenshotGlobalHotKeyManager(userDefaults: userDefaults)
        XCTAssertEqual(damagedDataManager.configuration, .defaults)

        let duplicate = ScreenshotGlobalHotKeyAction.region.defaultShortcut
        let invalidConfiguration = ScreenshotHotKeyConfiguration(
            region: duplicate,
            scrolling: duplicate,
            ocr: nil
        )
        userDefaults.set(
            try JSONEncoder().encode(invalidConfiguration),
            forKey: ScreenshotGlobalHotKeyManager.storageKey
        )
        let invalidDataManager = ScreenshotGlobalHotKeyManager(userDefaults: userDefaults)
        XCTAssertEqual(invalidDataManager.configuration, .defaults)
    }

    func testHotkeyRegistrationFailureIncludesOSStatus() {
        XCTAssertEqual(
            ScreenshotHotKeyRegistrationState.failure(-9876).localizedDescription,
            "快捷键注册失败（OSStatus -9876）"
        )
    }

    func testKnownCarbonRegistrationFailuresHaveReadableDescriptions() {
        let existsStatus = OSStatus(eventHotKeyExistsErr)
        let invalidStatus = OSStatus(eventHotKeyInvalidErr)

        XCTAssertEqual(
            ScreenshotHotKeyRegistrationState.failure(existsStatus).localizedDescription,
            "快捷键已被系统或其他应用占用"
        )
        XCTAssertEqual(
            ScreenshotHotKeyRegistrationState.failure(invalidStatus).localizedDescription,
            "快捷键无效，无法注册"
        )
        XCTAssertEqual(
            ScreenshotGlobalHotKeyManagerError.registrationFailed(
                .region,
                existsStatus
            ).errorDescription,
            "“区域截图”快捷键已被系统或其他应用占用"
        )
        XCTAssertEqual(
            ScreenshotGlobalHotKeyManagerError.registrationFailed(
                .scrolling,
                invalidStatus
            ).errorDescription,
            "“滚动截图”快捷键无效，无法注册"
        )
        XCTAssertEqual(
            ScreenshotHotKeyRegistrationState.systemConflict.localizedDescription,
            "快捷键与 macOS 系统快捷键冲突"
        )
        XCTAssertEqual(
            ScreenshotGlobalHotKeyManagerError.systemShortcutConflict(.ocr).errorDescription,
            "“截图 OCR”快捷键与已启用的 macOS 系统快捷键冲突"
        )
    }

    func testFrontmostWindowCandidateFiltersOwnerAndPreservesWindowOrder() {
        let backWindow = ScreenshotWindowCandidate(
            windowID: 301,
            ownerPID: 30,
            frame: CGRect(x: 40, y: 40, width: 400, height: 300),
            ownerName: "Back",
            title: "Back window"
        )
        let frontTargetWindow = ScreenshotWindowCandidate(
            windowID: 201,
            ownerPID: 20,
            frame: CGRect(x: 20, y: 20, width: 500, height: 400),
            ownerName: "Target",
            title: "Front target window"
        )
        let backTargetWindow = ScreenshotWindowCandidate(
            windowID: 202,
            ownerPID: 20,
            frame: CGRect(x: 80, y: 80, width: 300, height: 200),
            ownerName: "Target",
            title: "Back target window"
        )

        let result = frontmostScreenshotWindowCandidate(
            ownerPID: 20,
            in: [backWindow, frontTargetWindow, backTargetWindow]
        )

        XCTAssertEqual(result, frontTargetWindow)
        XCTAssertNil(frontmostScreenshotWindowCandidate(
            ownerPID: 99,
            in: [backWindow, frontTargetWindow, backTargetWindow]
        ))
    }

    func testInitialSelectionAcceptsStandardizedRectOnOneScreen() {
        let screens = [
            CGRect(x: 0, y: 0, width: 1_000, height: 800),
            CGRect(x: 1_000, y: 0, width: 800, height: 600)
        ]
        let rawRect = CGRect(x: 450, y: 350, width: -300, height: -200)

        let result = validatedInitialScreenshotSelection(
            rawRect,
            desktopBounds: screens[0].union(screens[1]),
            screenFrames: screens
        )

        XCTAssertEqual(result, CGRect(x: 150, y: 150, width: 300, height: 200))
    }

    func testInitialSelectionRejectsInvalidAndCrossScreenRects() {
        let screens = [
            CGRect(x: 0, y: 0, width: 1_000, height: 800),
            CGRect(x: 1_000, y: 0, width: 800, height: 600)
        ]
        let desktopBounds = screens[0].union(screens[1])

        XCTAssertNil(validatedInitialScreenshotSelection(
            CGRect(x: 20, y: 20, width: 7, height: 100),
            desktopBounds: desktopBounds,
            screenFrames: screens
        ))
        XCTAssertNil(validatedInitialScreenshotSelection(
            CGRect(x: CGFloat.infinity, y: 20, width: 100, height: 100),
            desktopBounds: desktopBounds,
            screenFrames: screens
        ))
        XCTAssertNil(validatedInitialScreenshotSelection(
            CGRect(x: -10, y: 20, width: 100, height: 100),
            desktopBounds: desktopBounds,
            screenFrames: screens
        ))
        XCTAssertNil(validatedInitialScreenshotSelection(
            CGRect(x: 900, y: 100, width: 200, height: 300),
            desktopBounds: desktopBounds,
            screenFrames: screens
        ))
        XCTAssertNil(validatedInitialScreenshotSelection(
            nil,
            desktopBounds: desktopBounds,
            screenFrames: screens
        ))
    }

    func testAutomaticHoverSelectionUsesSmallestNestedRegion() {
        let window = CGRect(x: 100, y: 100, width: 800, height: 600)
        let outerRegion = CGRect(x: 140, y: 130, width: 700, height: 520)
        let innerRegion = CGRect(x: 220, y: 180, width: 320, height: 260)

        let result = automaticHoverScreenshotSelection(
            at: CGPoint(x: 300, y: 260),
            windowRect: window,
            regionRects: [outerRegion, innerRegion]
        )

        XCTAssertEqual(result, innerRegion)
    }

    func testAutomaticHoverSelectionUsesWindowOutsideAllRegions() {
        let window = CGRect(x: 100, y: 100, width: 800, height: 600)

        let result = automaticHoverScreenshotSelection(
            at: CGPoint(x: 120, y: 120),
            windowRect: window,
            regionRects: [
                CGRect(x: 180, y: 160, width: 620, height: 480),
                CGRect(x: 240, y: 210, width: 300, height: 220)
            ]
        )

        XCTAssertEqual(result, window)
    }

    func testAutomaticHoverSelectionReturnsNilOutsideWindow() {
        let result = automaticHoverScreenshotSelection(
            at: CGPoint(x: 50, y: 50),
            windowRect: CGRect(x: 100, y: 100, width: 800, height: 600),
            // Even a malformed frozen region outside the anchored window
            // must not override the window boundary.
            regionRects: [CGRect(x: 20, y: 20, width: 80, height: 80)]
        )

        XCTAssertNil(result)
    }

    func testAutomaticHoverSelectionMovesFromAXRegionToWholeWindowWithinSameAppWindow() {
        let window = CGRect(x: 100, y: 100, width: 800, height: 600)
        let region = CGRect(x: 180, y: 160, width: 620, height: 480)

        XCTAssertEqual(
            automaticHoverScreenshotSelection(
                at: CGPoint(x: 300, y: 260),
                windowRect: window,
                regionRects: [region]
            ),
            region
        )
        XCTAssertEqual(
            automaticHoverScreenshotSelection(
                at: CGPoint(x: 120, y: 120),
                windowRect: window,
                regionRects: [region]
            ),
            window
        )
    }

    func testInlineToolbarAnchorsBelowSelectionAndStaysOnScreen() {
        let frame = screenshotInlineToolbarFrame(
            selectionRect: CGRect(x: 500, y: 300, width: 400, height: 260),
            toolbarSize: CGSize(width: 720, height: 52),
            screenFrame: CGRect(x: 0, y: 0, width: 1_200, height: 800)
        )

        XCTAssertEqual(frame, CGRect(x: 180, y: 240, width: 720, height: 52))
    }

    func testInlineToolbarMovesAboveSelectionWhenBottomSpaceIsInsufficient() {
        let frame = screenshotInlineToolbarFrame(
            selectionRect: CGRect(x: 40, y: 12, width: 320, height: 180),
            toolbarSize: CGSize(width: 500, height: 52),
            screenFrame: CGRect(x: 0, y: 0, width: 1_000, height: 700)
        )

        XCTAssertEqual(frame, CGRect(x: 8, y: 200, width: 500, height: 52))
    }

    func testInlineToolbarWidthIsClampedForSmallDisplays() {
        let frame = screenshotInlineToolbarFrame(
            selectionRect: CGRect(x: -1_100, y: 100, width: 500, height: 300),
            toolbarSize: CGSize(width: 900, height: 60),
            screenFrame: CGRect(x: -1_280, y: 0, width: 640, height: 480)
        )

        XCTAssertEqual(frame.minX, -1_272)
        XCTAssertEqual(frame.width, 624)
        XCTAssertGreaterThanOrEqual(frame.minY, 8)
        XCTAssertLessThanOrEqual(frame.maxY, 472)
    }

    func testCompletedSelectionCanMoveAsAWholeAndStaysOnItsDisplay() {
        let original = CGRect(x: 300, y: 240, width: 420, height: 260)
        let screen = CGRect(x: 0, y: 0, width: 1_200, height: 800)

        XCTAssertEqual(
            screenshotConstrainedSelectionMove(
                original: original,
                translation: CGSize(width: 80, height: -40),
                screenFrame: screen
            ),
            CGRect(x: 380, y: 200, width: 420, height: 260)
        )
        XCTAssertEqual(
            screenshotConstrainedSelectionMove(
                original: original,
                translation: CGSize(width: -900, height: 900),
                screenFrame: screen
            ),
            CGRect(x: 0, y: 540, width: 420, height: 260)
        )
    }

    @MainActor
    func testSelectionMoveUpdatesGeometryUntilExplicitConfirmation() throws {
        let screen = CGRect(x: 0, y: 0, width: 1_440, height: 900)
        let desktop = ScreenshotDesktopGeometry(
            displays: [ScreenshotDisplayGeometry(displayID: 1, screenFrame: screen)],
            desktopBounds: screen,
            windowCandidates: [],
            appKitReferenceTop: screen.maxY
        )
        let model = ScreenshotSelectionModel(desktop: desktop)
        var confirmedRects: [CGRect] = []
        var toolbarRects: [CGRect] = []
        model.onFinish = { confirmedRects.append($0) }
        model.onSelectionReady = { toolbarRects.append($0) }

        model.mouseDown(at: CGPoint(x: 100, y: 120), clickCount: 1)
        model.mouseDragged(to: CGPoint(x: 500, y: 420))
        _ = model.mouseUp(at: CGPoint(x: 500, y: 420))
        XCTAssertEqual(model.selectionRect, CGRect(x: 100, y: 120, width: 400, height: 300))
        XCTAssertTrue(confirmedRects.isEmpty, "mouse-up must not finalize the result")
        XCTAssertEqual(
            toolbarRects,
            [CGRect(x: 100, y: 120, width: 400, height: 300)],
            "mouse-up should present the toolbar over the frozen snapshot"
        )

        model.mouseDown(at: CGPoint(x: 300, y: 260), clickCount: 1)
        model.mouseDragged(to: CGPoint(x: 360, y: 300))
        _ = model.mouseUp(at: CGPoint(x: 360, y: 300))
        XCTAssertEqual(model.selectionRect, CGRect(x: 160, y: 160, width: 400, height: 300))
        XCTAssertTrue(confirmedRects.isEmpty, "moving remains a geometry-only operation")
        XCTAssertEqual(toolbarRects.last, CGRect(x: 160, y: 160, width: 400, height: 300))

        model.finishCurrentSelection()
        XCTAssertEqual(confirmedRects, [CGRect(x: 160, y: 160, width: 400, height: 300)])
    }

    func testInlineToolbarDefaultsToMoveAndImageToolsRequireFrozenPixels() {
        XCTAssertFalse(screenshotInlineToolRequiresCapture(.select))
        XCTAssertTrue(screenshotInlineToolRequiresCapture(.rectangle))
        XCTAssertTrue(screenshotInlineToolRequiresCapture(.arrow))
        XCTAssertTrue(screenshotInlineToolRequiresCapture(.mosaic))
        XCTAssertTrue(screenshotInlineToolRequiresCapture(.text))
    }

    @MainActor
    func testSelectionCursorTracksCreateMoveEdgesCornersAndActiveDrag() {
        let screen = CGRect(x: 0, y: 0, width: 1_440, height: 900)
        let desktop = ScreenshotDesktopGeometry(
            displays: [ScreenshotDisplayGeometry(displayID: 1, screenFrame: screen)],
            desktopBounds: screen,
            windowCandidates: [],
            appKitReferenceTop: screen.maxY
        )
        let model = ScreenshotSelectionModel(desktop: desktop)
        XCTAssertNil(model.pointerLocation)
        XCTAssertEqual(model.cursorKind(at: CGPoint(x: 200, y: 200)), .precision)

        model.mouseDown(at: CGPoint(x: 100, y: 120), clickCount: 1)
        model.mouseDragged(to: CGPoint(x: 500, y: 420))
        XCTAssertEqual(model.cursorKind(at: CGPoint(x: 500, y: 420)), .precision)
        _ = model.mouseUp(at: CGPoint(x: 500, y: 420))

        XCTAssertEqual(model.cursorKind(at: CGPoint(x: 300, y: 260)), .move)
        XCTAssertEqual(model.cursorKind(at: CGPoint(x: 220, y: 420)), .resize(.north))
        XCTAssertEqual(model.cursorKind(at: CGPoint(x: 100, y: 260)), .resize(.west))
        XCTAssertEqual(model.cursorKind(at: CGPoint(x: 500, y: 420)), .resize(.northEast))
        // Selection-only capture waits for Enter after mouse-up.
        XCTAssertEqual(model.cursorKind(at: CGPoint(x: 700, y: 600)), .standard)
        model.pointerExited()
        XCTAssertNil(model.pointerLocation)
        XCTAssertEqual(model.cursorKind(at: CGPoint(x: 700, y: 600)), .standard)
        XCTAssertEqual(model.cursorKind(at: CGPoint(x: 300, y: 260)), .move)

        model.mouseDown(at: CGPoint(x: 300, y: 260), clickCount: 1)
        XCTAssertEqual(model.cursorKind(at: CGPoint(x: 900, y: 700)), .move)
        model.mouseDragged(to: CGPoint(x: 340, y: 300))
        _ = model.mouseUp(at: CGPoint(x: 340, y: 300))
    }

    @MainActor
    func testInlineSelectionOverlayUsesArrowAtToolbarAndOutsidePointsAfterRegionDrag() throws {
        let screen = CGRect(x: 0, y: 0, width: 1_440, height: 900)
        let desktop = ScreenshotDesktopGeometry(
            displays: [ScreenshotDisplayGeometry(displayID: 1, screenFrame: screen)],
            desktopBounds: screen,
            windowCandidates: [],
            appKitReferenceTop: screen.maxY
        )
        let model = ScreenshotSelectionModel(desktop: desktop)
        // Region capture opens the inline editor on mouse-up. Its default
        // select tool immediately re-enables interaction on the frozen overlay.
        model.onSelectionReady = { [weak model] _ in
            model?.beginEditing()
            model?.setSelectionInteractionEnabled(true)
        }
        model.mouseDown(at: CGPoint(x: 500, y: 300), clickCount: 1)
        model.mouseDragged(to: CGPoint(x: 900, y: 560))
        _ = model.mouseUp(at: CGPoint(x: 900, y: 560))
        let selection = try XCTUnwrap(model.selectionRect)
        let toolbar = screenshotInlineToolbarFrame(
            selectionRect: selection,
            toolbarSize: CGSize(width: 640, height: 44),
            screenFrame: screen
        )
        let toolbarCenter = CGPoint(x: toolbar.midX, y: toolbar.midY)
        let canvasCenter = CGPoint(x: selection.midX, y: selection.midY)
        let outside = CGPoint(x: 1_100, y: 700)

        XCTAssertNil(model.pointerLocation)
        XCTAssertEqual(model.cursorKind(at: toolbarCenter), .standard)
        XCTAssertEqual(model.cursorKind(at: outside), .standard)
        XCTAssertEqual(model.cursorKind(at: canvasCenter), .move)
        let eastEdge = CGPoint(x: selection.maxX + 4, y: selection.midY)
        let northEastCorner = CGPoint(x: selection.maxX + 4, y: selection.maxY + 4)
        XCTAssertEqual(model.cursorKind(at: eastEdge), .resize(.east))
        XCTAssertEqual(model.cursorKind(at: northEastCorner), .resize(.northEast))

        model.setSelectionInteractionEnabled(false)
        XCTAssertNil(model.pointerLocation)
        XCTAssertEqual(model.cursorKind(at: toolbarCenter), .standard)
        XCTAssertEqual(model.cursorKind(at: outside), .standard)
        model.setSelectionInteractionEnabled(true)
        XCTAssertNil(model.pointerLocation)
        XCTAssertEqual(model.cursorKind(at: outside), .standard)
        XCTAssertEqual(model.cursorKind(at: canvasCenter), .move)
    }

    @MainActor
    func testSelectionCanResizeFromAnywhereAlongAnEdge() {
        let screen = CGRect(x: 0, y: 0, width: 1_440, height: 900)
        let desktop = ScreenshotDesktopGeometry(
            displays: [ScreenshotDisplayGeometry(displayID: 1, screenFrame: screen)],
            desktopBounds: screen,
            windowCandidates: [],
            appKitReferenceTop: screen.maxY
        )
        let model = ScreenshotSelectionModel(desktop: desktop)
        model.mouseDown(at: CGPoint(x: 100, y: 120), clickCount: 1)
        model.mouseDragged(to: CGPoint(x: 500, y: 420))
        _ = model.mouseUp(at: CGPoint(x: 500, y: 420))

        model.mouseDown(at: CGPoint(x: 220, y: 420), clickCount: 1)
        model.mouseDragged(to: CGPoint(x: 220, y: 470))
        _ = model.mouseUp(at: CGPoint(x: 220, y: 470))

        XCTAssertEqual(model.selectionRect, CGRect(x: 100, y: 120, width: 400, height: 350))
    }

    @MainActor
    func testToolbarSelectionModeKeepsMoveResizeAndOutsideReselectReachable() {
        let screen = CGRect(x: 0, y: 0, width: 1_440, height: 900)
        let desktop = ScreenshotDesktopGeometry(
            displays: [ScreenshotDisplayGeometry(displayID: 1, screenFrame: screen)],
            desktopBounds: screen,
            windowCandidates: [],
            appKitReferenceTop: screen.maxY
        )
        let model = ScreenshotSelectionModel(desktop: desktop)
        var previews: [CGRect] = []
        var commits: [CGRect] = []
        model.onSelectionPreview = { previews.append($0) }
        model.onSelectionReady = { commits.append($0) }

        model.mouseDown(at: CGPoint(x: 100, y: 120), clickCount: 1)
        model.mouseDragged(to: CGPoint(x: 500, y: 420))
        _ = model.mouseUp(at: CGPoint(x: 500, y: 420))
        model.beginEditing()

        XCTAssertFalse(model.isEditing)
        XCTAssertEqual(model.cursorKind(at: CGPoint(x: 300, y: 260)), .move)

        model.mouseDown(at: CGPoint(x: 300, y: 260), clickCount: 1)
        model.mouseDragged(to: CGPoint(x: 340, y: 290))
        _ = model.mouseUp(at: CGPoint(x: 340, y: 290))
        XCTAssertEqual(model.selectionRect, CGRect(x: 140, y: 150, width: 400, height: 300))

        model.mouseDown(at: CGPoint(x: 540, y: 300), clickCount: 1)
        XCTAssertEqual(model.cursorKind(at: CGPoint(x: 760, y: 520)), .resize(.east))
        model.mouseDragged(to: CGPoint(x: 600, y: 300))
        _ = model.mouseUp(at: CGPoint(x: 600, y: 300))
        XCTAssertEqual(model.selectionRect, CGRect(x: 140, y: 150, width: 460, height: 300))

        let reselectStart = CGPoint(x: 760, y: 520)
        XCTAssertEqual(model.cursorKind(at: reselectStart), .standard)
        model.mouseDown(at: reselectStart, clickCount: 1)
        XCTAssertEqual(model.cursorKind(at: reselectStart), .precision)
        model.mouseDragged(to: CGPoint(x: 1_000, y: 700))
        XCTAssertEqual(model.cursorKind(at: CGPoint(x: 1_000, y: 700)), .precision)
        _ = model.mouseUp(at: CGPoint(x: 1_000, y: 700))
        XCTAssertEqual(model.selectionRect, CGRect(x: 760, y: 520, width: 240, height: 180))
        XCTAssertEqual(model.cursorKind(at: CGPoint(x: 300, y: 260)), .standard)
        XCTAssertEqual(commits.last, model.selectionRect)
        XCTAssertEqual(previews.last, model.selectionRect)

        model.setSelectionInteractionEnabled(false)
        XCTAssertTrue(model.isEditing)
        XCTAssertEqual(model.cursorKind(at: CGPoint(x: 800, y: 560)), .standard)
        model.setSelectionInteractionEnabled(true)
        XCTAssertFalse(model.isEditing)
        XCTAssertEqual(model.cursorKind(at: CGPoint(x: 800, y: 560)), .move)
    }

    func testSelectionResizeGeometryUsesEveryEdgeAndClampsToBounds() {
        let original = CGRect(x: 100, y: 120, width: 400, height: 300)
        let bounds = CGRect(x: 0, y: 0, width: 800, height: 600)

        XCTAssertEqual(
            screenshotResizedSelection(
                original: original,
                handle: .northEast,
                targetPoint: CGPoint(x: 620, y: 520),
                bounds: bounds
            ),
            CGRect(x: 100, y: 120, width: 520, height: 400)
        )
        XCTAssertEqual(
            screenshotResizedSelection(
                original: original,
                handle: .southWest,
                targetPoint: CGPoint(x: -80, y: -40),
                bounds: bounds
            ),
            CGRect(x: 0, y: 0, width: 500, height: 420)
        )
        XCTAssertEqual(
            screenshotResizedSelection(
                original: original,
                handle: .east,
                targetPoint: CGPoint(x: 104, y: 240),
                bounds: bounds
            ),
            CGRect(x: 100, y: 120, width: 8, height: 300)
        )
    }

    func testInlineEditorCursorFollowsSelectedToolAndDefaultsToMove() {
        XCTAssertEqual(screenshotEditorCursorKind(for: .select), .move)
        XCTAssertEqual(screenshotEditorCursorKind(for: .rectangle), .drawing)
        XCTAssertEqual(screenshotEditorCursorKind(for: .pen), .drawing)
        XCTAssertEqual(screenshotEditorCursorKind(for: .mosaic), .mosaic)
        XCTAssertEqual(screenshotEditorCursorKind(for: .text), .text)
    }

    func testMosaicCursorTracksBrushWidthAndDisplayScale() {
        XCTAssertEqual(
            screenshotMosaicCursorDiameter(lineWidth: 3, displayedImageScale: 1),
            18,
            accuracy: 0.001
        )
        XCTAssertEqual(
            screenshotMosaicCursorDiameter(lineWidth: 6, displayedImageScale: 1.5),
            54,
            accuracy: 0.001
        )
        XCTAssertEqual(
            screenshotMosaicCursorDiameter(lineWidth: 20, displayedImageScale: 2),
            64,
            accuracy: 0.001
        )
    }

    func testMultilineScreenshotTextBoundsIncludeEveryLine() {
        let style = ScreenshotAnnotationStyle(color: .systemRed, lineWidth: 3, fontSize: 22)
        let oneLine = screenshotAnnotationTextSize("第一行", style: style)
        let twoLines = screenshotAnnotationTextSize("第一行\n第二行", style: style)

        XCTAssertGreaterThan(twoLines.height, oneLine.height * 1.7)
        XCTAssertGreaterThan(twoLines.width, 0)
    }

    @MainActor
    func testMoveCursorUsesWechatStyleBlackGlyphWithOnePointTwoPixelWhiteShadow() throws {
        let image = makeScreenshotFourWayMoveCursorImage()
        XCTAssertFalse(image.isTemplate)
        XCTAssertEqual(image.size.width, 24, accuracy: 0.001)
        XCTAssertEqual(image.size.height, 24, accuracy: 0.001)
        let bitmap = try XCTUnwrap(
            NSBitmapImageRep(data: try XCTUnwrap(image.tiffRepresentation))
        )
        var hasDarkPixel = false
        var hasWhiteShadowPixel = false
        var hasWhiteHaloPixel = false
        var opaquePixelCount = 0
        for y in 0 ..< bitmap.pixelsHigh {
            for x in 0 ..< bitmap.pixelsWide {
                guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB),
                      color.alphaComponent > 0.02 else {
                    continue
                }
                let brightness = (
                    color.redComponent + color.greenComponent + color.blueComponent
                ) / 3
                hasWhiteShadowPixel = hasWhiteShadowPixel
                    || (
                        brightness > 0.75
                            && color.alphaComponent > 0.05
                            && color.alphaComponent < 0.8
                    )
                guard color.alphaComponent > 0.8 else { continue }
                opaquePixelCount += 1
                hasDarkPixel = hasDarkPixel || brightness < 0.15
                hasWhiteHaloPixel = hasWhiteHaloPixel
                    || (
                        brightness > 0.85
                            && abs(color.redComponent - color.greenComponent) < 0.08
                            && abs(color.greenComponent - color.blueComponent) < 0.08
                    )
            }
        }
        XCTAssertTrue(hasDarkPixel)
        XCTAssertTrue(hasWhiteShadowPixel)
        XCTAssertFalse(hasWhiteHaloPixel)
        XCTAssertGreaterThan(opaquePixelCount, 70)
        XCTAssertLessThan(opaquePixelCount, 210)
        let center = try XCTUnwrap(
            bitmap.colorAt(x: bitmap.pixelsWide / 2, y: bitmap.pixelsHigh / 2)?
                .usingColorSpace(.deviceRGB)
        )
        XCTAssertGreaterThan(center.alphaComponent, 0.9)
        XCTAssertLessThan(center.redComponent, 0.15)
        XCTAssertLessThan(center.greenComponent, 0.15)
        XCTAssertLessThan(center.blueComponent, 0.15)
    }

    func testInlineEditorDefaultsAnnotationColorToSystemRed() throws {
        let actual = try XCTUnwrap(
            screenshotEditorDefaultAnnotationColor.usingColorSpace(.deviceRGB)
        )
        let expected = try XCTUnwrap(NSColor.systemRed.usingColorSpace(.deviceRGB))
        XCTAssertTrue(actual.isEqual(expected))
    }

    @MainActor
    func testOverlayCloseDetachesImageHierarchyEvenWhenPanelIsRetained() throws {
        let panel = ScreenshotOverlayPanel(contentRect: CGRect(x: 0, y: 0, width: 48, height: 48),
                                          styleMask: [.borderless], backing: .buffered, defer: false)
        weak var released: NSView?
        autoreleasepool {
            let view = NSImageView()
            view.image = NSImage(size: CGSize(width: 48, height: 48))
            panel.contentView = view
            released = view
            XCTAssertNotNil(released)
            panel.releaseContentAndClose()
        }
        XCTAssertNil(panel.contentView)
        XCTAssertNil(released)
    }

    @MainActor
    func testCommittedInlineSelectionExportsWithoutAnotherCrop() async throws {
        let rect = CGRect(x: 40, y: -50, width: 12, height: 8)
        let image = try makeSolidScreenshotImage(.systemBlue, size: rect.size)
        let document = ScreenshotAnnotationDocument(baseImage: image)
        let work = try screenshotInlineRenderWork(
            selectionRect: rect, capturedRect: rect, renderSelection: { _ in
                XCTFail("Committed pixels should be reused")
                throw ScreenshotCaptureError.imageRenderingFailed
            }, document: document)
        let rendered = try await ScreenshotAnnotationRenderWorker.shared.render(work)
        XCTAssertEqual(rendered.cgImage.width, 12)
        XCTAssertEqual(rendered.cgImage.height, 8)
    }

    @MainActor
    func testMovedInlineSelectionRendersLatestFrozenRectangleInsteadOfOriginalBase() async throws {
        let originalBase = try makeSolidScreenshotImage(
            NSColor(deviceRed: 1, green: 0, blue: 0, alpha: 1),
            size: CGSize(width: 8, height: 6)
        )
        let movedBase = try makeSolidScreenshotImage(
            NSColor(deviceRed: 0, green: 0, blue: 1, alpha: 1),
            size: CGSize(width: 8, height: 6)
        )
        let document = ScreenshotAnnotationDocument(baseImage: originalBase)
        let movedRect = CGRect(x: 320, y: 180, width: 8, height: 6)
        var requestedRects: [CGRect] = []

        let work = try screenshotInlineRenderWork(
            selectionRect: movedRect,
            capturedRect: CGRect(origin: .zero, size: movedRect.size),
            renderSelection: { rect in
                requestedRects.append(rect)
                return movedBase
            },
            document: document
        )

        let rendered = try await ScreenshotAnnotationRenderWorker.shared.render(work).image
        XCTAssertEqual(requestedRects, [movedRect])
        let bitmap = try XCTUnwrap(NSBitmapImageRep(data: try XCTUnwrap(
            rendered.tiffRepresentation
        )))
        let center = try XCTUnwrap(
            bitmap.colorAt(x: bitmap.pixelsWide / 2, y: bitmap.pixelsHigh / 2)?
                .usingColorSpace(.deviceRGB)
        )
        XCTAssertLessThan(center.redComponent, 0.15)
        XCTAssertGreaterThan(center.blueComponent, 0.85)
    }

    @MainActor
    func testInlineSelectionCanvasIsTransparentAtOneXAndOnlyDrawsFrozenPixelsForZoom() throws {
        let base = try makeSolidScreenshotImage(
            NSColor(deviceRed: 1, green: 0, blue: 0, alpha: 1),
            size: CGSize(width: 12, height: 10)
        )
        let document = ScreenshotAnnotationDocument(baseImage: base)
        let canvas = ScreenshotEditorCanvas(document: document)
        canvas.frame = CGRect(x: 0, y: 0, width: 12, height: 10)
        canvas.imageContentInset = 0
        canvas.drawsImageShadow = false
        canvas.canvasBackgroundColor = .clear
        canvas.drawsBaseImage = false
        var drawCount = 0
        canvas.liveBaseImageDrawer = { destination in
            drawCount += 1
            base.draw(in: destination)
        }
        canvas.onZoomChanged = { scale in
            canvas.showsLiveBaseImage = scale > 1.001
        }

        let transparent = try renderedViewCenterColor(canvas, outputScale: 1)
        XCTAssertEqual(drawCount, 0)
        XCTAssertLessThan(transparent.alphaComponent, 0.01)

        canvas.zoomIn()
        let zoomed = try renderedViewCenterColor(canvas, outputScale: 1)
        XCTAssertEqual(drawCount, 1)
        XCTAssertGreaterThan(zoomed.redComponent, 0.85)
        XCTAssertGreaterThan(zoomed.alphaComponent, 0.99)
    }

    func testLiveSelectionPreviewSourceRectUsesLogicalCoordinatesAtOneAndTwoX() {
        let screen = CGRect(x: 100, y: 40, width: 800, height: 600)
        let selection = CGRect(x: 260, y: 190, width: 320, height: 180)

        // The preview wraps the native 1x/2x CGImage at the display's logical
        // size, so the sampled source stays in points and does not double Retina
        // coordinates a second time.
        XCTAssertEqual(
            screenshotSelectionPreviewSourceRect(
                selectionRect: selection,
                screenFrame: screen
            ),
            CGRect(x: 160, y: 150, width: 320, height: 180)
        )
    }

    func testLiveSelectionPreviewSourceRectHandlesNegativeDisplayOrigin() {
        XCTAssertEqual(
            screenshotSelectionPreviewSourceRect(
                selectionRect: CGRect(x: -1_120, y: 180, width: 420, height: 260),
                screenFrame: CGRect(x: -1_280, y: -80, width: 1_280, height: 800)
            ),
            CGRect(x: 160, y: 260, width: 420, height: 260)
        )
    }

    @MainActor
    func testLiveSelectionPreviewUpdatesVisibleContentBeforeFinalRenderAtOneAndTwoX() throws {
        for scale in [1, 2] {
            let display = try makeStripedPreviewDisplay(
                scale: scale,
                screenFrame: CGRect(x: -4, y: -2, width: 4, height: 2)
            )
            let preview = ScreenshotFrozenSelectionPreviewView(
                display: display,
                selectionRect: CGRect(x: -4, y: -2, width: 1, height: 2)
            )
            preview.frame = CGRect(x: 0, y: 0, width: 1, height: 2)

            let first = try renderedViewCenterColor(preview, outputScale: scale)
            XCTAssertGreaterThan(first.redComponent, 0.9, "\(scale)x initial crop")
            XCTAssertLessThan(first.blueComponent, 0.1, "\(scale)x initial crop")

            // No commit or document base-image replacement occurs here. The
            // view must sample the new frozen-screen region immediately.
            preview.updateSelection(CGRect(x: -1, y: -2, width: 1, height: 2))
            let moved = try renderedViewCenterColor(preview, outputScale: scale)
            XCTAssertLessThan(moved.redComponent, 0.1, "\(scale)x moved crop")
            XCTAssertGreaterThan(moved.blueComponent, 0.9, "\(scale)x moved crop")
        }
    }

    @MainActor
    func testLiveSelectionCanvasSharesZoomAndPanGeometryWithAnnotations() throws {
        let display = try makeStripedPreviewDisplay(
            scale: 2,
            screenFrame: CGRect(x: -4, y: -2, width: 4, height: 2)
        )
        let preview = ScreenshotFrozenSelectionPreviewView(
            display: display,
            selectionRect: display.screenFrame
        )
        let baseImage = NSImage(size: display.screenFrame.size)
        let document = ScreenshotAnnotationDocument(baseImage: baseImage)
        let canvas = ScreenshotEditorCanvas(document: document)
        canvas.frame = CGRect(x: 0, y: 0, width: 2, height: 2)
        canvas.imageContentInset = 0
        canvas.drawsImageShadow = false
        canvas.canvasBackgroundColor = .clear
        canvas.drawsBaseImage = false
        var drawnDestinations: [CGRect] = []
        canvas.liveBaseImageDrawer = { destination in
            drawnDestinations.append(destination)
            preview.drawSelection(in: destination)
        }
        canvas.onZoomChanged = { scale in
            canvas.showsLiveBaseImage = scale > 1.001
        }
        for _ in 0 ..< 4 {
            canvas.zoomIn()
        }

        canvas.pan(by: CGSize(width: -100, height: 0))
        let leftPanColor = try renderedViewCenterColor(canvas, outputScale: 2)
        let leftPanDestination = try XCTUnwrap(drawnDestinations.last)
        XCTAssertEqual(
            leftPanDestination,
            screenshotEditorDisplayedImageRect(
                imageSize: baseImage.size,
                viewportBounds: canvas.bounds,
                contentInset: 0,
                zoomScale: canvas.zoomScale,
                panOffset: CGSize(width: -100, height: 0)
            )
        )
        XCTAssertGreaterThan(leftPanColor.blueComponent, 0.9)

        canvas.pan(by: CGSize(width: 200, height: 0))
        let rightPanColor = try renderedViewCenterColor(canvas, outputScale: 2)
        let rightPanDestination = try XCTUnwrap(drawnDestinations.last)
        XCTAssertEqual(
            rightPanDestination,
            screenshotEditorDisplayedImageRect(
                imageSize: baseImage.size,
                viewportBounds: canvas.bounds,
                contentInset: 0,
                zoomScale: canvas.zoomScale,
                panOffset: CGSize(width: 100, height: 0)
            )
        )
        XCTAssertGreaterThan(rightPanColor.redComponent, 0.9)
    }

    func testQRCodeHintCentersBelowButtonAndClampsInsideToolbar() {
        XCTAssertEqual(
            screenshotQRCodeHintLeadingOffset(
                buttonMidX: 320,
                hintWidth: 224,
                toolbarWidth: 640
            ),
            208
        )
        XCTAssertEqual(
            screenshotQRCodeHintLeadingOffset(
                buttonMidX: 24,
                hintWidth: 224,
                toolbarWidth: 640
            ),
            0
        )
        XCTAssertEqual(
            screenshotQRCodeHintLeadingOffset(
                buttonMidX: 626,
                hintWidth: 224,
                toolbarWidth: 640
            ),
            416
        )
    }

    func testToolbarTooltipPrefersAboveAndClampsInsideScreen() {
        XCTAssertEqual(
            screenshotToolbarTooltipFrame(
                anchorFrame: CGRect(x: 100, y: 100, width: 34, height: 34),
                tooltipSize: CGSize(width: 100, height: 28),
                screenFrame: CGRect(x: 0, y: 0, width: 500, height: 300)
            ),
            CGRect(x: 67, y: 141, width: 100, height: 28)
        )
        XCTAssertEqual(
            screenshotToolbarTooltipFrame(
                anchorFrame: CGRect(x: 470, y: 270, width: 34, height: 24),
                tooltipSize: CGSize(width: 120, height: 28),
                screenFrame: CGRect(x: 0, y: 0, width: 500, height: 300)
            ),
            CGRect(x: 380, y: 235, width: 120, height: 28)
        )
    }

    @MainActor
    func testPaletteButtonsDoNotTakeKeyboardFocusOrDrawFocusRing() {
        let button = NSButton()

        configureScreenshotPaletteButtonFocus(button)

        XCTAssertTrue(button.refusesFirstResponder)
        XCTAssertEqual(button.focusRingType, .none)
    }

    func testCustomColorPanelIsPlacedAboveScreenshotToolbar() {
        let toolbarLevel = NSWindow.Level(
            rawValue: NSWindow.Level.screenSaver.rawValue + 2
        )

        XCTAssertGreaterThan(
            screenshotFloatingColorPanelLevel(toolbarLevel: toolbarLevel).rawValue,
            toolbarLevel.rawValue
        )
    }

    @MainActor
    func testScreenshotClipboardWriterBuildsEagerPNGAndTIFFPayloads() throws {
        let representation = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: 32,
            pixelsHigh: 24,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ))
        for y in 0..<24 {
            for x in 0..<32 {
                representation.setColor(
                    NSColor(deviceRed: 0.1, green: 0.45, blue: 0.95, alpha: 1),
                    atX: x,
                    y: y
                )
            }
        }
        let image = NSImage(size: CGSize(width: 32, height: 24))
        image.addRepresentation(representation)
        let payloads = screenshotPasteboardPayloads(for: image)

        XCTAssertEqual(Set(payloads.map(\.type)), Set([.png, .tiff]))
        XCTAssertTrue(payloads.allSatisfy { !$0.data.isEmpty })
        XCTAssertNotNil(payloads.first(where: { $0.type == .png }).flatMap {
            NSBitmapImageRep(data: $0.data)
        })
    }

    @MainActor
    func testShapeFillControlChangesRenderedRectangleInterior() throws {
        let base = NSImage(size: CGSize(width: 40, height: 40))
        base.lockFocus()
        NSColor.white.setFill()
        CGRect(x: 0, y: 0, width: 40, height: 40).fill()
        base.unlockFocus()

        var filledStyle = ScreenshotAnnotationStyle(
            color: .systemRed,
            lineWidth: 2,
            fontSize: 18,
            shapeFill: .filled
        )
        let filledImage = try XCTUnwrap(ScreenshotAnnotationRenderer.render(
            baseImage: base,
            annotations: [.rectangle(CGRect(x: 6, y: 6, width: 28, height: 28), filledStyle)]
        ))

        filledStyle.shapeFill = .outline
        let outlineImage = try XCTUnwrap(ScreenshotAnnotationRenderer.render(
            baseImage: base,
            annotations: [.rectangle(CGRect(x: 6, y: 6, width: 28, height: 28), filledStyle)]
        ))

        let filledBitmap = try XCTUnwrap(NSBitmapImageRep(data: try XCTUnwrap(
            filledImage.tiffRepresentation
        )))
        let outlineBitmap = try XCTUnwrap(NSBitmapImageRep(data: try XCTUnwrap(
            outlineImage.tiffRepresentation
        )))
        let filledCenter = try XCTUnwrap(filledBitmap.colorAt(x: 20, y: 20))
        let outlineCenter = try XCTUnwrap(outlineBitmap.colorAt(x: 20, y: 20))

        XCTAssertLessThan(filledCenter.greenComponent, 0.95)
        XCTAssertGreaterThan(outlineCenter.greenComponent, 0.99)
    }

    @MainActor
    func testMosaicAnnotationPixelatesSelectedStrokeArea() throws {
        let baseBitmap = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: 48,
            pixelsHigh: 48,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ))
        baseBitmap.size = CGSize(width: 48, height: 48)
        for y in 0 ..< 48 {
            for x in 0 ..< 48 {
                baseBitmap.setColor(NSColor(
                    deviceRed: CGFloat(x) / 47,
                    green: CGFloat(y) / 47,
                    blue: (x + y).isMultiple(of: 2) ? 0.1 : 0.9,
                    alpha: 1
                ), atX: x, y: y)
            }
        }
        let base = NSImage(size: baseBitmap.size)
        base.addRepresentation(baseBitmap)
        let style = ScreenshotAnnotationStyle(
            color: .black,
            // Mosaic expands the configured width by 6x. Keep the synthetic
            // stroke narrow enough that (4, 4) is genuinely outside its clip.
            lineWidth: 2,
            fontSize: 18,
            shapeFill: .outline
        )
        let rendered = try XCTUnwrap(ScreenshotAnnotationRenderer.render(
            baseImage: base,
            annotations: [.mosaic(
                [CGPoint(x: 12, y: 24), CGPoint(x: 36, y: 24)],
                style
            )]
        ))
        let originalBitmap = baseBitmap
        let renderedBitmap = try XCTUnwrap(
            rendered.representations.compactMap { $0 as? NSBitmapImageRep }.max {
                $0.pixelsWide * $0.pixelsHigh < $1.pixelsWide * $1.pixelsHigh
            }
        )

        XCTAssertNotEqual(
            originalBitmap.colorAt(x: 24, y: 24),
            renderedBitmap.colorAt(x: 24, y: 24)
        )
        let originalOutside = try XCTUnwrap(originalBitmap.colorAt(x: 4, y: 4)?.usingColorSpace(.deviceRGB))
        let renderedOutside = try XCTUnwrap(renderedBitmap.colorAt(x: 4, y: 4)?.usingColorSpace(.deviceRGB))
        XCTAssertEqual(originalOutside.redComponent, renderedOutside.redComponent, accuracy: 0.03)
        XCTAssertEqual(originalOutside.greenComponent, renderedOutside.greenComponent, accuracy: 0.03)
        XCTAssertEqual(originalOutside.blueComponent, renderedOutside.blueComponent, accuracy: 0.03)
        XCTAssertEqual(originalOutside.alphaComponent, renderedOutside.alphaComponent, accuracy: 0.01)
    }

    func testVerifiedAXRegionUsesAppKitCaptureRectAndQuartzScrollPoint() throws {
        let window = ScrollCaptureWindowSnapshot(
            ownerPID: 42,
            windowID: 420,
            quartzFrame: CGRect(x: 100, y: 100, width: 800, height: 600),
            title: "Browser"
        )
        let accessibility = ScrollCaptureAccessibilitySnapshot(
            ownerPID: 42,
            focusedWindowQuartzFrame: window.quartzFrame,
            focusedWindowTitle: "AX Browser",
            scrollRegions: [
                ScrollCaptureAccessibilityRegion(
                    quartzFrame: CGRect(x: 130, y: 160, width: 700, height: 480),
                    role: .webArea,
                    depth: 2
                ),
                ScrollCaptureAccessibilityRegion(
                    quartzFrame: CGRect(x: 150, y: 180, width: 300, height: 300),
                    role: .scrollArea,
                    depth: 3
                ),
                ScrollCaptureAccessibilityRegion(
                    quartzFrame: CGRect(x: 110, y: 120, width: 760, height: 540),
                    role: .scrollArea,
                    depth: 8
                ),
                ScrollCaptureAccessibilityRegion(
                    quartzFrame: CGRect(x: 120, y: 140, width: 740, height: 500),
                    role: .scrollArea,
                    depth: 1,
                    isVisible: false
                )
            ]
        )

        let result = try XCTUnwrap(ScrollCaptureTargetResolver.resolve(
            frontmostPID: 42,
            currentPID: 7,
            screenFrames: [CGRect(x: 0, y: 0, width: 1_200, height: 900)],
            maximumAccessibilityDepth: 6,
            accessibilitySnapshot: accessibility,
            windowSnapshots: [window]
        ))

        XCTAssertEqual(result.ownerPID, 42)
        XCTAssertEqual(result.windowID, 420)
        XCTAssertEqual(result.source, .accessibilityWebArea)
        XCTAssertTrue(result.isVerifiedScrollRegion)
        XCTAssertEqual(result.windowFrame, CGRect(x: 100, y: 200, width: 800, height: 600))
        XCTAssertEqual(result.captureRect, CGRect(x: 130, y: 260, width: 700, height: 480))
        // The capture rectangle is AppKit lower-left coordinates, while the
        // event target remains the AX/Quartz upper-left coordinate center.
        XCTAssertEqual(result.scrollPoint, CGPoint(x: 480, y: 400))
        XCTAssertEqual(result.title, "AX Browser")
        XCTAssertFalse(result.wasClippedToSingleScreen)
    }

    func testHoveredAXScrollRegionOverridesLargerHeuristicRegion() throws {
        let focusedWindow = CGRect(x: 100, y: 100, width: 800, height: 600)
        let hoveredRegion = ScrollCaptureAccessibilityRegion(
            quartzFrame: CGRect(x: 160, y: 180, width: 300, height: 260),
            role: .scrollArea,
            depth: 4
        )
        let accessibility = ScrollCaptureAccessibilitySnapshot(
            ownerPID: 42,
            focusedWindowQuartzFrame: focusedWindow,
            scrollRegions: [
                ScrollCaptureAccessibilityRegion(
                    quartzFrame: CGRect(x: 120, y: 140, width: 740, height: 500),
                    role: .webArea,
                    depth: 2
                ),
                hoveredRegion
            ],
            hoveredScrollRegion: hoveredRegion,
            didHitTestFocusedWindow: true
        )

        let result = try XCTUnwrap(ScrollCaptureTargetResolver.resolve(
            frontmostPID: 42,
            currentPID: 7,
            screenFrames: [CGRect(x: 0, y: 0, width: 1_200, height: 900)],
            accessibilitySnapshot: accessibility,
            windowSnapshots: []
        ))

        XCTAssertEqual(result.source, .accessibilityScrollArea)
        XCTAssertTrue(result.isVerifiedScrollRegion)
        XCTAssertEqual(result.captureRect, CGRect(x: 160, y: 460, width: 300, height: 260))
        XCTAssertEqual(result.hoverSelectionRects, [result.captureRect])
        XCTAssertEqual(result.scrollPoint, CGPoint(x: 310, y: 310))
    }

    func testSuccessfulWindowHitWithoutHoveredScrollRegionFallsBackToWholeWindow() throws {
        let focusedWindow = CGRect(x: 100, y: 100, width: 800, height: 600)
        let accessibility = ScrollCaptureAccessibilitySnapshot(
            ownerPID: 42,
            focusedWindowQuartzFrame: focusedWindow,
            scrollRegions: [
                ScrollCaptureAccessibilityRegion(
                    quartzFrame: CGRect(x: 140, y: 160, width: 680, height: 480),
                    role: .webArea,
                    depth: 2
                )
            ],
            hoveredScrollRegion: nil,
            didHitTestFocusedWindow: true
        )

        let result = try XCTUnwrap(ScrollCaptureTargetResolver.resolve(
            frontmostPID: 42,
            currentPID: 7,
            screenFrames: [CGRect(x: 0, y: 0, width: 1_200, height: 900)],
            accessibilitySnapshot: accessibility,
            windowSnapshots: []
        ))

        XCTAssertEqual(result.source, .accessibilityFocusedWindow)
        XCTAssertFalse(result.isVerifiedScrollRegion)
        XCTAssertEqual(result.captureRect, CGRect(x: 100, y: 200, width: 800, height: 600))
        XCTAssertTrue(result.hoverSelectionRects.isEmpty)
    }

    func testHoveredNearWholeWindowWebAreaRemainsAutomaticPreselection() throws {
        let focusedWindow = CGRect(x: 100, y: 100, width: 700, height: 500)
        let hoveredWebArea = ScrollCaptureAccessibilityRegion(
            quartzFrame: focusedWindow.insetBy(dx: 2, dy: 2),
            role: .webArea,
            depth: 4
        )
        let accessibility = ScrollCaptureAccessibilitySnapshot(
            ownerPID: 42,
            focusedWindowQuartzFrame: focusedWindow,
            scrollRegions: [hoveredWebArea],
            hoveredScrollRegion: hoveredWebArea,
            didHitTestFocusedWindow: true
        )

        let result = try XCTUnwrap(ScrollCaptureTargetResolver.resolve(
            frontmostPID: 42,
            currentPID: 7,
            screenFrames: [CGRect(x: 0, y: 0, width: 1_000, height: 800)],
            accessibilitySnapshot: accessibility,
            windowSnapshots: []
        ))

        XCTAssertEqual(result.source, .accessibilityWebArea)
        XCTAssertTrue(result.isVerifiedScrollRegion)
        XCTAssertEqual(result.captureRect, CGRect(x: 102, y: 202, width: 696, height: 496))
        XCTAssertEqual(result.scrollPoint, CGPoint(x: 450, y: 350))
    }

    func testPointerSelectsPointedWindowForSameAppAndCurrentAppFrontmostFallback() throws {
        let sameAppResult = try XCTUnwrap(ScrollCaptureTargetResolver.resolve(
            frontmostPID: 42,
            currentPID: 7,
            screenFrames: [CGRect(x: 0, y: 0, width: 1_000, height: 800)],
            accessibilitySnapshot: nil,
            pointerQuartzPoint: CGPoint(x: 700, y: 300),
            windowSnapshots: [
                ScrollCaptureWindowSnapshot(
                    ownerPID: 42,
                    windowID: 421,
                    quartzFrame: CGRect(x: 100, y: 100, width: 400, height: 500)
                ),
                ScrollCaptureWindowSnapshot(
                    ownerPID: 42,
                    windowID: 422,
                    quartzFrame: CGRect(x: 600, y: 150, width: 300, height: 400)
                )
            ]
        ))

        XCTAssertEqual(sameAppResult.ownerPID, 42)
        XCTAssertEqual(sameAppResult.windowID, 422)
        XCTAssertEqual(sameAppResult.source, .quartzWindow)

        let currentAppFrontmostResult = try XCTUnwrap(ScrollCaptureTargetResolver.resolve(
            frontmostPID: 7,
            currentPID: 7,
            screenFrames: [CGRect(x: 0, y: 0, width: 1_000, height: 800)],
            accessibilitySnapshot: nil,
            pointerQuartzPoint: CGPoint(x: 400, y: 300),
            windowSnapshots: [
                ScrollCaptureWindowSnapshot(
                    ownerPID: 7,
                    windowID: 70,
                    quartzFrame: CGRect(x: 0, y: 0, width: 1_000, height: 800)
                ),
                ScrollCaptureWindowSnapshot(
                    ownerPID: 99,
                    windowID: 990,
                    quartzFrame: CGRect(x: 300, y: 200, width: 400, height: 300)
                ),
                ScrollCaptureWindowSnapshot(
                    ownerPID: 88,
                    windowID: 880,
                    quartzFrame: CGRect(x: 100, y: 100, width: 800, height: 600)
                )
            ]
        ))

        XCTAssertEqual(currentAppFrontmostResult.ownerPID, 99)
        XCTAssertEqual(currentAppFrontmostResult.windowID, 990)
        XCTAssertEqual(currentAppFrontmostResult.source, .quartzWindow)
    }

    @MainActor
    func testLiveResolverTimesOutBlockedAXProviderAndReturnsQuartzWindowWithoutWaiting() async throws {
        let screenFrame = CGRect(x: 0, y: 0, width: 1_200, height: 900)
        let windowQuartzFrame = CGRect(x: 80, y: 80, width: 640, height: 480)
        let window = ScrollCaptureWindowSnapshot(
            ownerPID: 42_424,
            windowID: 424,
            quartzFrame: windowQuartzFrame,
            title: "Quartz fallback"
        )
        let lateAXSnapshot = ScrollCaptureAccessibilitySnapshot(
            ownerPID: window.ownerPID,
            focusedWindowQuartzFrame: window.quartzFrame,
            focusedWindowTitle: "Late AX result",
            scrollRegions: [
                ScrollCaptureAccessibilityRegion(
                    quartzFrame: window.quartzFrame.insetBy(dx: 20, dy: 20),
                    role: .webArea,
                    depth: 2
                )
            ]
        )
        let resolver = ScrollCaptureTargetResolver(
            accessibilityTimeoutNanoseconds: 20_000_000,
            accessibilitySnapshotProvider: { _, _, _ in
                Thread.sleep(forTimeInterval: 0.6)
                return lateAXSnapshot
            },
            windowSnapshotProvider: { [window] in [window] }
        )

        let startedAt = Date()
        let resolvedTarget = await resolver.resolve(
            frontmostPID: window.ownerPID,
            currentPID: 7,
            screenFrames: [screenFrame]
        )
        let result = try XCTUnwrap(resolvedTarget)
        let elapsed = Date().timeIntervalSince(startedAt)

        XCTAssertLessThan(
            elapsed,
            0.3,
            "Resolver must return on its timeout instead of awaiting the blocked AX provider"
        )
        XCTAssertEqual(result.ownerPID, window.ownerPID)
        XCTAssertEqual(result.windowID, window.windowID)
        XCTAssertEqual(result.source, .quartzWindow)
        XCTAssertFalse(result.isVerifiedScrollRegion)
        XCTAssertEqual(result.title, window.title)
        XCTAssertEqual(result.captureRect, result.windowFrame)
        XCTAssertTrue(result.hoverSelectionRects.isEmpty)
    }

    func testScrollTargetPrefersDeeperAccessibilityCandidateWhenFramesMatch() throws {
        let sharedRegion = CGRect(x: 150, y: 180, width: 600, height: 420)
        let accessibility = ScrollCaptureAccessibilitySnapshot(
            ownerPID: 42,
            focusedWindowQuartzFrame: CGRect(x: 100, y: 100, width: 800, height: 600),
            scrollRegions: [
                ScrollCaptureAccessibilityRegion(
                    quartzFrame: sharedRegion,
                    role: .webArea,
                    depth: 1
                ),
                ScrollCaptureAccessibilityRegion(
                    quartzFrame: sharedRegion,
                    role: .scrollArea,
                    depth: 4
                )
            ]
        )

        let result = try XCTUnwrap(ScrollCaptureTargetResolver.resolve(
            frontmostPID: 42,
            currentPID: 7,
            screenFrames: [CGRect(x: 0, y: 0, width: 1_000, height: 800)],
            accessibilitySnapshot: accessibility,
            windowSnapshots: []
        ))

        XCTAssertEqual(result.source, .accessibilityScrollArea)
        XCTAssertTrue(result.isVerifiedScrollRegion)
        XCTAssertEqual(result.captureRect, CGRect(x: 150, y: 200, width: 600, height: 420))
        XCTAssertEqual(result.scrollPoint, CGPoint(x: 450, y: 390))
    }

    func testWholeWindowAccessibilityRegionIsOnlyFocusedWindowFallback() throws {
        let focusedWindow = CGRect(x: 100, y: 100, width: 700, height: 500)
        let accessibility = ScrollCaptureAccessibilitySnapshot(
            ownerPID: 42,
            focusedWindowQuartzFrame: focusedWindow,
            scrollRegions: [
                ScrollCaptureAccessibilityRegion(
                    quartzFrame: focusedWindow,
                    role: .scrollArea,
                    depth: 1
                )
            ]
        )

        let result = try XCTUnwrap(ScrollCaptureTargetResolver.resolve(
            frontmostPID: 42,
            currentPID: 7,
            screenFrames: [CGRect(x: 0, y: 0, width: 1_000, height: 800)],
            accessibilitySnapshot: accessibility,
            windowSnapshots: []
        ))

        XCTAssertEqual(result.source, .accessibilityFocusedWindow)
        XCTAssertFalse(result.isVerifiedScrollRegion)
        XCTAssertEqual(result.captureRect, CGRect(x: 100, y: 200, width: 700, height: 500))
    }

    func testDeepNearWholeWindowWebAreaIsNotVerified() throws {
        let focusedWindow = CGRect(x: 100, y: 100, width: 700, height: 500)
        let accessibility = ScrollCaptureAccessibilitySnapshot(
            ownerPID: 42,
            focusedWindowQuartzFrame: focusedWindow,
            scrollRegions: [
                ScrollCaptureAccessibilityRegion(
                    quartzFrame: focusedWindow.insetBy(dx: 2, dy: 2),
                    role: .webArea,
                    depth: 4
                )
            ]
        )

        let result = try XCTUnwrap(ScrollCaptureTargetResolver.resolve(
            frontmostPID: 42,
            currentPID: 7,
            screenFrames: [CGRect(x: 0, y: 0, width: 1_000, height: 800)],
            accessibilitySnapshot: accessibility,
            windowSnapshots: []
        ))

        XCTAssertEqual(result.source, .accessibilityFocusedWindow)
        XCTAssertFalse(result.isVerifiedScrollRegion)
        XCTAssertEqual(result.captureRect, CGRect(x: 100, y: 200, width: 700, height: 500))
    }

    func testNearWholeWindowFallbackRetainsStableWindowAnchor() throws {
        let focusedWindow = CGRect(x: 100, y: 100, width: 700, height: 500)
        let window = ScrollCaptureWindowSnapshot(
            ownerPID: 42,
            windowID: 420,
            quartzFrame: focusedWindow,
            title: "Browser"
        )
        let accessibility = ScrollCaptureAccessibilitySnapshot(
            ownerPID: 42,
            focusedWindowQuartzFrame: focusedWindow,
            focusedWindowTitle: "AX Browser",
            scrollRegions: [
                ScrollCaptureAccessibilityRegion(
                    quartzFrame: focusedWindow.insetBy(dx: 2, dy: 2),
                    role: .webArea,
                    depth: 4
                )
            ]
        )

        let result = try XCTUnwrap(ScrollCaptureTargetResolver.resolve(
            frontmostPID: 42,
            currentPID: 7,
            screenFrames: [CGRect(x: 0, y: 0, width: 1_000, height: 800)],
            accessibilitySnapshot: accessibility,
            windowSnapshots: [window]
        ))

        XCTAssertEqual(result.ownerPID, 42)
        XCTAssertEqual(result.windowID, 420)
        XCTAssertEqual(result.windowFrame, CGRect(x: 100, y: 200, width: 700, height: 500))
        XCTAssertEqual(result.source, .accessibilityFocusedWindow)
        XCTAssertFalse(result.isVerifiedScrollRegion)
    }

    func testManualSelectionPointResolvesTopmostExternalWindowAnchor() throws {
        let result = try XCTUnwrap(ScrollCaptureTargetResolver.resolveWindow(
            containingAppKitPoint: CGPoint(x: 400, y: 350),
            currentPID: 7,
            screenFrames: [CGRect(x: 0, y: 0, width: 1_000, height: 800)],
            windowSnapshots: [
                ScrollCaptureWindowSnapshot(
                    ownerPID: 7,
                    windowID: 70,
                    quartzFrame: CGRect(x: 0, y: 0, width: 1_000, height: 800)
                ),
                ScrollCaptureWindowSnapshot(
                    ownerPID: 42,
                    windowID: 421,
                    quartzFrame: CGRect(x: 250, y: 200, width: 500, height: 400),
                    title: "Front"
                ),
                ScrollCaptureWindowSnapshot(
                    ownerPID: 42,
                    windowID: 422,
                    quartzFrame: CGRect(x: 100, y: 100, width: 800, height: 600),
                    title: "Back"
                )
            ]
        ))

        XCTAssertEqual(result.ownerPID, 42)
        XCTAssertEqual(result.windowID, 421)
        XCTAssertEqual(result.windowFrame, CGRect(x: 250, y: 200, width: 500, height: 400))
        XCTAssertEqual(result.source, .quartzWindow)
        XCTAssertFalse(result.isVerifiedScrollRegion)
    }

    func testWindowAnchorSelectionCoverageAccepts100And98PercentButRejects9799Percent() {
        let anchor = ScrollCaptureWindowAnchor(
            ownerPID: 42,
            windowID: 420,
            quartzFrame: CGRect(x: 0, y: 0, width: 10_000, height: 1_000)
        )
        let liveWindow = ScrollCaptureWindowSnapshot(
            ownerPID: 42,
            windowID: 420,
            quartzFrame: anchor.quartzFrame
        )
        let cases: [(outsideWidth: CGFloat, shouldPass: Bool)] = [
            (0, true),
            (200, true),
            (201, false)
        ]

        for testCase in cases {
            let selection = CGRect(
                x: -testCase.outsideWidth,
                y: 0,
                width: 10_000,
                height: 1_000
            )
            let operation = {
                try ScrollCaptureWindowAnchorValidator.validate(
                    anchor: anchor,
                    selectionQuartzRect: selection,
                    scrollPoint: CGPoint(x: 5_000, y: 500),
                    currentPID: 7,
                    frontmostPID: 42,
                    windowSnapshots: [liveWindow]
                )
            }

            if testCase.shouldPass {
                XCTAssertNoThrow(try operation(), "outside width: \(testCase.outsideWidth)")
            } else {
                XCTAssertThrowsError(try operation()) { error in
                    XCTAssertEqual(error as? ScrollCaptureError, .scrollTargetChanged)
                }
            }
        }
    }

    func testWindowAnchorRejectsPIDAndWindowIDChanges() {
        let anchor = ScrollCaptureWindowAnchor(
            ownerPID: 42,
            windowID: 420,
            quartzFrame: CGRect(x: 100, y: 100, width: 800, height: 600)
        )
        let changedWindows = [
            ScrollCaptureWindowSnapshot(
                ownerPID: 43,
                windowID: 420,
                quartzFrame: anchor.quartzFrame
            ),
            ScrollCaptureWindowSnapshot(
                ownerPID: 42,
                windowID: 421,
                quartzFrame: anchor.quartzFrame
            )
        ]

        for liveWindow in changedWindows {
            assertWindowAnchorValidationFails(
                anchor: anchor,
                windowSnapshots: [liveWindow]
            )
        }
    }

    func testWindowAnchorFrameToleranceAcceptsTwoPointsAndRejectsLargerChange() {
        let anchor = ScrollCaptureWindowAnchor(
            ownerPID: 42,
            windowID: 420,
            quartzFrame: CGRect(x: 100, y: 100, width: 800, height: 600)
        )
        let withinTolerance = ScrollCaptureWindowSnapshot(
            ownerPID: 42,
            windowID: 420,
            quartzFrame: CGRect(x: 102, y: 98, width: 802, height: 598)
        )

        XCTAssertNoThrow(try ScrollCaptureWindowAnchorValidator.validate(
            anchor: anchor,
            selectionQuartzRect: CGRect(x: 150, y: 150, width: 700, height: 500),
            scrollPoint: CGPoint(x: 500, y: 400),
            currentPID: 7,
            frontmostPID: 42,
            windowSnapshots: [withinTolerance]
        ))

        let beyondTolerance = ScrollCaptureWindowSnapshot(
            ownerPID: 42,
            windowID: 420,
            quartzFrame: CGRect(x: 102.01, y: 100, width: 800, height: 600)
        )
        assertWindowAnchorValidationFails(
            anchor: anchor,
            windowSnapshots: [beyondTolerance]
        )
    }

    func testWindowAnchorRejectsWhenAnotherWindowCoversScrollPoint() {
        let anchor = ScrollCaptureWindowAnchor(
            ownerPID: 42,
            windowID: 420,
            quartzFrame: CGRect(x: 100, y: 100, width: 800, height: 600)
        )
        let coveringWindow = ScrollCaptureWindowSnapshot(
            ownerPID: 99,
            windowID: 990,
            quartzFrame: CGRect(x: 450, y: 350, width: 300, height: 250)
        )
        let targetWindow = ScrollCaptureWindowSnapshot(
            ownerPID: 42,
            windowID: 420,
            quartzFrame: anchor.quartzFrame
        )

        assertWindowAnchorValidationFails(
            anchor: anchor,
            windowSnapshots: [coveringWindow, targetWindow]
        )
    }

    func testWindowAnchorRejectsWhenTargetApplicationIsNoLongerFrontmost() {
        let anchor = ScrollCaptureWindowAnchor(
            ownerPID: 42,
            windowID: 420,
            quartzFrame: CGRect(x: 100, y: 100, width: 800, height: 600)
        )
        let targetWindow = ScrollCaptureWindowSnapshot(
            ownerPID: 42,
            windowID: 420,
            quartzFrame: anchor.quartzFrame
        )

        assertWindowAnchorValidationFails(
            anchor: anchor,
            frontmostPID: 99,
            windowSnapshots: [targetWindow]
        )
    }

    func testScrollTargetFallsBackFromUnusableAccessibilityToFrontmostQuartzWindow() throws {
        let frontTargetWindow = ScrollCaptureWindowSnapshot(
            ownerPID: 42,
            windowID: 421,
            quartzFrame: CGRect(x: 120, y: 100, width: 700, height: 500),
            title: "Front target"
        )
        let backTargetWindow = ScrollCaptureWindowSnapshot(
            ownerPID: 42,
            windowID: 422,
            quartzFrame: CGRect(x: 160, y: 140, width: 500, height: 400),
            title: "Back target"
        )
        let wrongProcessAccessibility = ScrollCaptureAccessibilitySnapshot(
            ownerPID: 99,
            focusedWindowQuartzFrame: CGRect(x: 100, y: 100, width: 600, height: 400),
            scrollRegions: []
        )

        let result = try XCTUnwrap(ScrollCaptureTargetResolver.resolve(
            frontmostPID: 42,
            currentPID: 7,
            screenFrames: [CGRect(x: 0, y: 0, width: 1_000, height: 800)],
            accessibilitySnapshot: wrongProcessAccessibility,
            windowSnapshots: [
                ScrollCaptureWindowSnapshot(
                    ownerPID: 88,
                    windowID: 880,
                    quartzFrame: CGRect(x: 20, y: 20, width: 900, height: 700)
                ),
                frontTargetWindow,
                backTargetWindow
            ]
        ))

        XCTAssertEqual(result.ownerPID, 42)
        XCTAssertEqual(result.windowID, 421)
        XCTAssertEqual(result.source, .quartzWindow)
        XCTAssertFalse(result.isVerifiedScrollRegion)
        XCTAssertEqual(result.title, "Front target")
    }

    func testScrollTargetUsesFocusedWindowWhenAccessibilityHasNoValidRegion() throws {
        let accessibility = ScrollCaptureAccessibilitySnapshot(
            ownerPID: 42,
            focusedWindowQuartzFrame: CGRect(x: 100, y: 100, width: 700, height: 500),
            focusedWindowTitle: "Focused",
            scrollRegions: [
                ScrollCaptureAccessibilityRegion(
                    quartzFrame: CGRect(x: 120, y: 120, width: 500, height: 350),
                    role: .scrollArea,
                    depth: 9
                )
            ]
        )

        let result = try XCTUnwrap(ScrollCaptureTargetResolver.resolve(
            frontmostPID: 42,
            currentPID: 7,
            screenFrames: [CGRect(x: 0, y: 0, width: 1_000, height: 800)],
            maximumAccessibilityDepth: 6,
            accessibilitySnapshot: accessibility,
            windowSnapshots: []
        ))

        XCTAssertEqual(result.source, .accessibilityFocusedWindow)
        XCTAssertFalse(result.isVerifiedScrollRegion)
        XCTAssertEqual(result.windowID, 0)
        XCTAssertEqual(result.captureRect, CGRect(x: 100, y: 200, width: 700, height: 500))
    }

    func testScrollTargetFallbackFiltersCurrentAndIneligibleWindowsInServerOrder() throws {
        let currentPID: pid_t = 7
        let snapshots = [
            ScrollCaptureWindowSnapshot(
                ownerPID: currentPID,
                windowID: 70,
                quartzFrame: CGRect(x: 10, y: 10, width: 800, height: 600)
            ),
            ScrollCaptureWindowSnapshot(
                ownerPID: 20,
                windowID: 200,
                quartzFrame: CGRect(x: 20, y: 20, width: 760, height: 560),
                layer: 1
            ),
            ScrollCaptureWindowSnapshot(
                ownerPID: 30,
                windowID: 300,
                quartzFrame: CGRect(x: 30, y: 30, width: 720, height: 520),
                title: "First eligible"
            ),
            ScrollCaptureWindowSnapshot(
                ownerPID: 40,
                windowID: 400,
                quartzFrame: CGRect(x: 40, y: 40, width: 680, height: 480),
                title: "Second eligible"
            )
        ]

        for frontmostPID in [nil, currentPID] as [pid_t?] {
            let result = try XCTUnwrap(ScrollCaptureTargetResolver.resolve(
                frontmostPID: frontmostPID,
                currentPID: currentPID,
                screenFrames: [CGRect(x: 0, y: 0, width: 1_000, height: 800)],
                accessibilitySnapshot: nil,
                windowSnapshots: snapshots
            ))
            XCTAssertEqual(result.ownerPID, 30)
            XCTAssertEqual(result.windowID, 300)
            XCTAssertEqual(result.source, .quartzWindow)
            XCTAssertFalse(result.isVerifiedScrollRegion)
            XCTAssertEqual(result.title, "First eligible")
        }
    }

    func testScrollTargetClipsCrossScreenWindowToLargestSingleScreen() throws {
        let result = try XCTUnwrap(ScrollCaptureTargetResolver.resolve(
            frontmostPID: 42,
            currentPID: 7,
            screenFrames: [
                CGRect(x: 0, y: 0, width: 1_000, height: 800),
                CGRect(x: 1_000, y: 0, width: 800, height: 600)
            ],
            accessibilitySnapshot: nil,
            windowSnapshots: [
                ScrollCaptureWindowSnapshot(
                    ownerPID: 42,
                    windowID: 420,
                    quartzFrame: CGRect(x: 850, y: 100, width: 600, height: 500)
                )
            ]
        ))

        XCTAssertEqual(result.captureRect, CGRect(x: 1_000, y: 200, width: 450, height: 400))
        XCTAssertEqual(result.scrollPoint, CGPoint(x: 1_225, y: 400))
        XCTAssertFalse(result.isVerifiedScrollRegion)
        XCTAssertTrue(result.wasClippedToSingleScreen)
    }

    func testScrollCaptureConfigurationPreservesExplicitScrollPoint() throws {
        let explicitPoint = CGPoint(x: 777.25, y: 888.75)
        var configuration = ScrollCaptureConfiguration(
            captureRect: CGRect(x: 10.2, y: 20.2, width: 99.4, height: 79.6)
        )
        configuration.scrollPoint = explicitPoint

        let validated = try configuration.validated()

        XCTAssertEqual(validated.captureRect, configuration.captureRect.integral)
        XCTAssertEqual(validated.scrollPoint, explicitPoint)
    }

    func testScrollCaptureConfigurationRejectsNonFiniteScrollPoint() {
        let invalidPoints = [
            CGPoint(x: CGFloat.infinity, y: 10),
            CGPoint(x: 10, y: -CGFloat.infinity),
            CGPoint(x: CGFloat.nan, y: 10),
            CGPoint(x: 10, y: CGFloat.nan)
        ]

        for point in invalidPoints {
            var configuration = ScrollCaptureConfiguration(
                captureRect: CGRect(x: 0, y: 0, width: 200, height: 120)
            )
            configuration.scrollPoint = point

            XCTAssertThrowsError(try configuration.validated()) { error in
                XCTAssertEqual(
                    error as? ScrollCaptureError,
                    .invalidConfiguration("滚动目标坐标无效")
                )
            }
        }
    }

    func testOverlapSearchConfigurationRejectsGapBeforeShortMovementRange() {
        var configuration = ScrollOverlapSearchConfiguration()
        configuration.maximumOverlapRatio = 0.80
        configuration.maximumShortMovementRatio = 0.05

        XCTAssertThrowsError(try configuration.validate()) { error in
            XCTAssertEqual(
                error as? ScrollCaptureError,
                .invalidConfiguration("短距离滚动识别参数无效")
            )
        }
    }

    func testScrollCaptureModeResolverUsesValidatedWindowAnchorWithoutAXSemanticRegion() throws {
        let mode = try ScrollCaptureModeResolver.resolve(
            automaticRequested: true,
            accessibilityGranted: true,
            hasValidatedWindowAnchor: true,
            configuredAmount: 700,
            captureHeight: 600
        )

        guard case .automatic(let configuration) = mode else {
            return XCTFail("A validated window anchor must enable automatic scrolling")
        }
        XCTAssertEqual(configuration.amount, 150)
        XCTAssertEqual(configuration.consecutiveDuplicateLimit, 2)
    }

    func testScrollCaptureModeResolverDoesNotApplyHiddenMinimumForSmallSelections() throws {
        let mode = try ScrollCaptureModeResolver.resolve(
            automaticRequested: true,
            accessibilityGranted: true,
            hasValidatedWindowAnchor: true,
            configuredAmount: 700,
            captureHeight: 120
        )

        guard case .automatic(let configuration) = mode else {
            return XCTFail("A validated window anchor must enable automatic scrolling")
        }
        XCTAssertEqual(configuration.amount, 30)
    }

    func testScrollCaptureModeResolverPreservesConfiguredAmountAsCeiling() throws {
        let mode = try ScrollCaptureModeResolver.resolve(
            automaticRequested: true,
            accessibilityGranted: true,
            hasValidatedWindowAnchor: true,
            configuredAmount: 120,
            captureHeight: 600
        )

        guard case .automatic(let configuration) = mode else {
            return XCTFail("A validated window anchor must enable automatic scrolling")
        }
        XCTAssertEqual(configuration.amount, 120)
    }

    func testScrollCaptureModeResolverRejectsMissingPermissionAndWindowAnchor() {
        XCTAssertThrowsError(try ScrollCaptureModeResolver.resolve(
            automaticRequested: true,
            accessibilityGranted: false,
            hasValidatedWindowAnchor: true,
            configuredAmount: 700,
            captureHeight: 600
        )) { error in
            XCTAssertEqual(error as? ScrollCaptureError, .accessibilityPermissionDenied)
        }

        XCTAssertThrowsError(try ScrollCaptureModeResolver.resolve(
            automaticRequested: true,
            accessibilityGranted: true,
            hasValidatedWindowAnchor: false,
            configuredAmount: 700,
            captureHeight: 600
        )) { error in
            XCTAssertEqual(
                error as? ScrollCaptureError,
                .invalidConfiguration(
                    "无法确认选区所属窗口，请将选区完整放在一个窗口内后重试"
                )
            )
        }
    }

    func testScrollCaptureModeResolverReturnsManualWhenAutomaticIsDisabled() throws {
        let mode = try ScrollCaptureModeResolver.resolve(
            automaticRequested: false,
            accessibilityGranted: false,
            hasValidatedWindowAnchor: false,
            configuredAmount: 0,
            captureHeight: 0
        )

        guard case .manual = mode else {
            return XCTFail("Disabling automatic scrolling must select manual mode")
        }
    }

    func testScrollCapturePreferenceDefaultsToAutomatic() {
        let suiteName = "ScreenshotKitTests.scroll-preference-default.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            return XCTFail("Unable to create isolated defaults")
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }

        XCTAssertTrue(ScrollCapturePreferenceResolver.automaticScrollingEnabled(
            defaults: defaults,
            attemptOverride: nil
        ))
    }

    func testScrollCaptureRecoveryOverrideDoesNotChangePersistentPreference() {
        let suiteName = "ScreenshotKitTests.scroll-preference-override.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            return XCTFail("Unable to create isolated defaults")
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }
        defaults.set(true, forKey: ScrollCapturePreferenceResolver.automaticScrollingKey)

        XCTAssertFalse(ScrollCapturePreferenceResolver.automaticScrollingEnabled(
            defaults: defaults,
            attemptOverride: false
        ))
        XCTAssertTrue(ScrollCapturePreferenceResolver.automaticScrollingEnabled(
            defaults: defaults,
            attemptOverride: nil
        ))
        XCTAssertTrue(defaults.bool(
            forKey: ScrollCapturePreferenceResolver.automaticScrollingKey
        ))
    }

    func testScrollWheelPulsePlannerPreservesRequestedTotal() {
        let pulses = ScrollWheelPulsePlanner.amounts(for: 700)

        XCTAssertEqual(pulses.reduce(0, +), 700)
        XCTAssertTrue(pulses.allSatisfy { (1 ... 96).contains($0) })
        XCTAssertLessThanOrEqual((pulses.max() ?? 0) - (pulses.min() ?? 0), 1)
    }

    func testScrollWheelPulsePlannerAvoidsTinyTrailingPulse() {
        XCTAssertEqual(
            ScrollWheelPulsePlanner.amounts(for: 210, maximumEventAmount: 96),
            [70, 70, 70]
        )
        XCTAssertTrue(ScrollWheelPulsePlanner.amounts(for: 0).isEmpty)
        XCTAssertTrue(ScrollWheelPulsePlanner.amounts(for: -1).isEmpty)
    }

    func testAdaptiveScrollStepPlannerContractsFallbackTransactions() {
        XCTAssertEqual(
            AdaptiveScrollStepPlanner.amount(
                configuredAmount: 120,
                viewportHeight: 600,
                position: nil,
                consecutiveNoMovementTransactions: 0
            ),
            120
        )
        XCTAssertEqual(
            AdaptiveScrollStepPlanner.amount(
                configuredAmount: 120,
                viewportHeight: 600,
                position: nil,
                consecutiveNoMovementTransactions: 1
            ),
            60
        )
        XCTAssertEqual(
            AdaptiveScrollStepPlanner.amount(
                configuredAmount: 120,
                viewportHeight: 600,
                position: nil,
                consecutiveNoMovementTransactions: 2
            ),
            30
        )
    }

    func testAdaptiveScrollStepPlannerUsesSemanticTailProgress() throws {
        let nearEnd = try XCTUnwrap(ScrollPositionSnapshot(
            value: 0.95,
            minimum: 0,
            maximum: 1
        ))
        let finalTail = try XCTUnwrap(ScrollPositionSnapshot(
            value: 0.99,
            minimum: 0,
            maximum: 1
        ))
        let atEnd = try XCTUnwrap(ScrollPositionSnapshot(
            value: 1,
            minimum: 0,
            maximum: 1
        ))

        XCTAssertEqual(
            AdaptiveScrollStepPlanner.amount(
                configuredAmount: 120,
                viewportHeight: 600,
                position: nearEnd,
                consecutiveNoMovementTransactions: 0
            ),
            60
        )
        XCTAssertEqual(
            AdaptiveScrollStepPlanner.amount(
                configuredAmount: 120,
                viewportHeight: 600,
                position: finalTail,
                consecutiveNoMovementTransactions: 0
            ),
            30
        )
        XCTAssertEqual(
            AdaptiveScrollStepPlanner.amount(
                configuredAmount: 120,
                viewportHeight: 600,
                position: atEnd,
                consecutiveNoMovementTransactions: 0
            ),
            0
        )
    }

    func testAutomaticScrollSessionRequiresThreeFallbackNoMovementTransactions() async throws {
        let frame = try makePixelBuffer(startingAtRow: 0, width: 96, height: 200)
            .makeCGImage()
        let capturer = SequenceScrollFrameCapturer(images: [frame, frame, frame, frame])
        let driver = RecordingAutomaticScrollDriver()
        let session = ScrollCaptureSession(
            configuration: ScrollCaptureConfiguration(
                captureRect: CGRect(x: 0, y: 0, width: 96, height: 200),
                mode: .automatic(AutomaticScrollConfiguration(
                    amount: 120,
                    consecutiveDuplicateLimit: 2
                )),
                captureInterval: 0.1,
                maximumFrames: 8,
                maximumDuration: 10
            ),
            capturer: capturer,
            scrollDriver: driver
        )

        let result = try await session.start()
        let calls = await driver.calls

        XCTAssertEqual(result.stopReason, .endDetected)
        XCTAssertEqual(result.acceptedFrameCount, 1)
        XCTAssertEqual(result.capturedFrameCount, 4)
        XCTAssertEqual(calls.map(\.amount), [120, 60, 30])
    }

    func testScrollCaptureMemoryBudgetScalesWithPhysicalMemoryAndCapsAt512MiB() {
        let gibibyte = UInt64(1_024 * 1_024 * 1_024)
        let mebibyte = 1_024 * 1_024

        XCTAssertEqual(
            ScrollCaptureMemoryBudget.recommended(
                physicalMemoryBytes: 4 * gibibyte
            ).maximumEstimatedPeakBytes,
            192 * mebibyte
        )
        XCTAssertEqual(
            ScrollCaptureMemoryBudget.recommended(
                physicalMemoryBytes: 8 * gibibyte
            ).maximumEstimatedPeakBytes,
            256 * mebibyte
        )
        XCTAssertEqual(
            ScrollCaptureMemoryBudget.recommended(
                physicalMemoryBytes: 16 * gibibyte
            ).maximumEstimatedPeakBytes,
            384 * mebibyte
        )
        XCTAssertEqual(
            ScrollCaptureMemoryBudget.recommended(
                physicalMemoryBytes: 64 * gibibyte
            ).maximumEstimatedPeakBytes,
            512 * mebibyte
        )
    }

    func testHighOverlapRetinaCaptureStopsAtMemoryBudgetAndStitchesSafePrefix() async throws {
        let pixelWidth = 256
        let pixelHeight = 256
        let displacement = 16
        let frames = try [0, displacement, displacement * 2, displacement * 3].map {
            try makePixelBuffer(
                startingAtRow: $0,
                width: pixelWidth,
                height: pixelHeight
            )
        }
        let capturer = SequenceScrollFrameCapturer(
            images: try frames.map { try $0.makeCGImage() }
        )
        let session = ScrollCaptureSession(
            configuration: ScrollCaptureConfiguration(
                // A 2x backing image exercises Retina byte accounting rather
                // than estimating memory from this logical-point rectangle.
                captureRect: CGRect(x: 0, y: 0, width: 128, height: 128),
                mode: .manual,
                captureInterval: 0.1,
                maximumFrames: frames.count,
                maximumDuration: 10,
                memoryBudget: ScrollCaptureMemoryBudget(
                    maximumRetainedFrameBytes: 900_000,
                    maximumEstimatedPeakBytes: 1_400_000
                )
            ),
            capturer: capturer,
            scrollDriver: NoOpAutomaticScrollDriver()
        )

        let result = try await session.start()
        let output = try ScrollPixelBuffer(cgImage: result.image)
        let expected = try makePixelBuffer(
            startingAtRow: 0,
            width: pixelWidth,
            height: pixelHeight + displacement * 2
        )

        XCTAssertEqual(result.stopReason, .memoryLimit)
        XCTAssertEqual(result.capturedFrameCount, 4)
        XCTAssertEqual(result.acceptedFrameCount, 3)
        XCTAssertEqual(result.overlaps.map(\.newContentPixels), [displacement, displacement])
        XCTAssertEqual(output.width, expected.width)
        XCTAssertEqual(output.height, expected.height)
        XCTAssertEqual(output.rgbaData, expected.rgbaData)
        XCTAssertTrue(result.warnings.contains { $0.contains("内存保护上限") })
    }

    func testOversizedFirstFrameUsesOriginalImageWithoutAllocatingStitchOutput() async throws {
        let pixels = try makePixelBuffer(
            startingAtRow: 0,
            width: 256,
            height: 256
        )
        let originalImage = try pixels.makeCGImage()
        let capturer = SequenceScrollFrameCapturer(images: [originalImage])
        let session = ScrollCaptureSession(
            configuration: ScrollCaptureConfiguration(
                captureRect: CGRect(x: 0, y: 0, width: 128, height: 128),
                mode: .manual,
                captureInterval: 0.1,
                maximumFrames: 2,
                maximumDuration: 10,
                memoryBudget: ScrollCaptureMemoryBudget(
                    maximumRetainedFrameBytes: 300_000,
                    maximumEstimatedPeakBytes: 600_000
                )
            ),
            capturer: capturer,
            scrollDriver: NoOpAutomaticScrollDriver()
        )

        let result = try await session.start()
        let captureCount = await capturer.captureCount

        XCTAssertEqual(result.stopReason, .memoryLimit)
        XCTAssertEqual(result.capturedFrameCount, 1)
        XCTAssertEqual(result.acceptedFrameCount, 1)
        XCTAssertTrue(result.image === originalImage)
        XCTAssertEqual(captureCount, 1)
        XCTAssertTrue(result.warnings.contains { $0.contains("未分配拼接缓冲区") })
    }

    func testVerticalImageStitcherObservesCancellationBeforeCopyingRows() async throws {
        let frame = try makePixelBuffer(
            startingAtRow: 0,
            width: 256,
            height: 256
        )
        let task = Task.detached { () throws -> ScrollPixelBuffer in
            // Make cancellation deterministic even if the detached task starts
            // before the test thread calls `cancel()`.
            while !Task.isCancelled {
                await Task.yield()
            }
            return try VerticalImageStitcher().stitch(
                pixelBuffers: [frame],
                overlaps: []
            )
        }
        task.cancel()

        do {
            _ = try await task.value
            XCTFail("A cancelled stitch must not allocate or copy the output")
        } catch is CancellationError {
            // Expected.
        } catch {
            XCTFail("Unexpected cancellation error: \(error)")
        }
    }

    func testAutomaticScrollSessionStopsAfterAcceptingSemanticBottomFrame() async throws {
        let first = try makePixelBuffer(startingAtRow: 0, width: 96, height: 200)
        let second = try makePixelBuffer(startingAtRow: 48, width: 96, height: 200)
        let viewport = CoupledScrollViewport(captureVariantsByScrollStep: try [
            [first.makeCGImage()],
            [second.makeCGImage()]
        ])
        let driver = PositionAwareAutomaticScrollDriver(
            viewport: viewport,
            positions: try [
                XCTUnwrap(ScrollPositionSnapshot(value: 0.5, minimum: 0, maximum: 1)),
                XCTUnwrap(ScrollPositionSnapshot(value: 1, minimum: 0, maximum: 1))
            ]
        )
        let session = ScrollCaptureSession(
            configuration: ScrollCaptureConfiguration(
                captureRect: CGRect(x: 0, y: 0, width: 96, height: 200),
                mode: .automatic(AutomaticScrollConfiguration(amount: 120)),
                captureInterval: 0.1,
                maximumFrames: 8,
                maximumDuration: 10
            ),
            capturer: CoupledScrollFrameCapturer(viewport: viewport),
            scrollDriver: driver
        )

        let result = try await session.start()
        let calls = await viewport.scrollCalls

        XCTAssertEqual(result.stopReason, .endDetected)
        XCTAssertEqual(result.acceptedFrameCount, 2)
        XCTAssertEqual(result.overlaps.map(\.newContentPixels), [48])
        XCTAssertEqual(calls.map(\.amount), [120])
    }

    func testScrollCaptureSessionCancelledBeforeStartDoesNotCaptureFrame() async {
        let capturer = CountingScrollFrameCapturer()
        let session = ScrollCaptureSession(
            configuration: ScrollCaptureConfiguration(
                captureRect: CGRect(x: 0, y: 0, width: 200, height: 120)
            ),
            capturer: capturer,
            scrollDriver: NoOpAutomaticScrollDriver()
        )

        await session.cancel()

        do {
            _ = try await session.start()
            XCTFail("Expected cancellation before the first frame capture")
        } catch is CancellationError {
            // Expected: a pre-start cancellation must be sticky until observed.
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        let captureCount = await capturer.captureCount
        XCTAssertEqual(captureCount, 0)
    }

    func testAutomaticScrollSessionCallsDriverWithConfiguredPointAndAmount() async throws {
        let first = try makePixelBuffer(startingAtRow: 0, height: 100)
        let second = try makePixelBuffer(startingAtRow: 48, height: 100)
        let capturer = SequenceScrollFrameCapturer(images: [
            try first.makeCGImage(),
            try second.makeCGImage()
        ])
        let driver = RecordingAutomaticScrollDriver()
        let scrollPoint = CGPoint(x: 320, y: 240)
        let session = ScrollCaptureSession(
            configuration: ScrollCaptureConfiguration(
                captureRect: CGRect(x: 0, y: 0, width: 64, height: 100),
                scrollPoint: scrollPoint,
                mode: .automatic(AutomaticScrollConfiguration(
                    amount: 420,
                    consecutiveDuplicateLimit: 2
                )),
                captureInterval: 0.1,
                maximumFrames: 2,
                maximumDuration: 10
            ),
            capturer: capturer,
            scrollDriver: driver
        )

        let result = try await session.start()
        let calls = await driver.calls

        XCTAssertEqual(result.acceptedFrameCount, 2)
        XCTAssertEqual(calls, [AutomaticScrollCall(point: scrollPoint, amount: 420)])
    }

    func testAutomaticScrollSessionKeepsSafeAmountWhenAppConsumesOnlyPartOfRequest() async throws {
        let width = 96
        let height = 200
        let offsets = [0, 20, 40, 60]
        var imagesByOffset: [Int: CGImage] = [:]
        for offset in offsets {
            imagesByOffset[offset] = try makePixelBuffer(
                startingAtRow: offset,
                width: width,
                height: height
            ).makeCGImage()
        }
        let viewport = AmountCoupledScrollViewport(
            imagesByOffset: imagesByOffset,
            maximumOffset: 60,
            maximumConsumedPerCall: 20
        )
        let session = ScrollCaptureSession(
            configuration: ScrollCaptureConfiguration(
                captureRect: CGRect(x: 0, y: 0, width: width, height: height),
                mode: .automatic(AutomaticScrollConfiguration(amount: 80)),
                captureInterval: 0.1,
                maximumFrames: offsets.count,
                maximumDuration: 10
            ),
            capturer: AmountCoupledScrollFrameCapturer(viewport: viewport),
            scrollDriver: AmountCoupledAutomaticScrollDriver(viewport: viewport)
        )

        let result = try await session.start()
        let calls = await viewport.scrollCalls

        XCTAssertEqual(result.acceptedFrameCount, offsets.count)
        XCTAssertEqual(result.overlaps.map(\.newContentPixels), [20, 20, 20])
        XCTAssertEqual(
            calls.map(\.amount),
            [80, 80, 80],
            "A clamped native view must not make the next request grow beyond the safe baseline"
        )
    }

    func testAutomaticScrollSessionFinishesWithSingleFrameWhenContentNeverMoves() async throws {
        let frame = try makePixelBuffer(startingAtRow: 0, height: 100)
        let image = try frame.makeCGImage()
        let capturer = SequenceScrollFrameCapturer(images: [image, image, image, image])
        let driver = RecordingAutomaticScrollDriver()
        let session = ScrollCaptureSession(
            configuration: ScrollCaptureConfiguration(
                captureRect: CGRect(x: 0, y: 0, width: 64, height: 100),
                mode: .automatic(AutomaticScrollConfiguration(
                    amount: 400,
                    consecutiveDuplicateLimit: 2
                )),
                captureInterval: 0.1,
                maximumFrames: 5,
                maximumDuration: 10
            ),
            capturer: capturer,
            scrollDriver: driver
        )

        let result = try await session.start()
        let output = try ScrollPixelBuffer(cgImage: result.image)
        let captureCount = await capturer.captureCount
        let calls = await driver.calls

        XCTAssertEqual(result.stopReason, .endDetected)
        XCTAssertEqual(result.capturedFrameCount, 4)
        XCTAssertEqual(result.acceptedFrameCount, 1)
        XCTAssertTrue(result.overlaps.isEmpty)
        XCTAssertEqual(output.rgbaData, frame.rgbaData)
        XCTAssertEqual(captureCount, 4)
        XCTAssertEqual(calls.map(\.amount), [400, 200, 100])
    }

    func testAutomaticScrollSessionTreatsDuplicatesAsEndAfterContentMoved() async throws {
        let first = try makePixelBuffer(startingAtRow: 0, height: 100)
        let second = try makePixelBuffer(startingAtRow: 48, height: 100)
        let firstImage = try first.makeCGImage()
        let secondImage = try second.makeCGImage()
        let capturer = SequenceScrollFrameCapturer(images: [
            firstImage,
            secondImage,
            secondImage,
            secondImage,
            secondImage
        ])
        let driver = RecordingAutomaticScrollDriver()
        let session = ScrollCaptureSession(
            configuration: ScrollCaptureConfiguration(
                captureRect: CGRect(x: 0, y: 0, width: 64, height: 100),
                mode: .automatic(AutomaticScrollConfiguration(
                    amount: 400,
                    consecutiveDuplicateLimit: 2
                )),
                captureInterval: 0.1,
                maximumFrames: 5,
                maximumDuration: 10
            ),
            capturer: capturer,
            scrollDriver: driver
        )

        let result = try await session.start()

        XCTAssertEqual(result.stopReason, .endDetected)
        XCTAssertEqual(result.capturedFrameCount, 5)
        XCTAssertEqual(result.acceptedFrameCount, 2)
        XCTAssertEqual(result.overlaps.count, 1)
        let calls = await driver.calls
        XCTAssertEqual(calls.map(\.amount), [400, 400, 200, 100])
    }

    func testAutomaticScrollSessionStillThrowsWhenScrollTargetChanges() async throws {
        let frame = try makePixelBuffer(startingAtRow: 0, height: 100)
        let capturer = SequenceScrollFrameCapturer(images: [try frame.makeCGImage()])
        let session = ScrollCaptureSession(
            configuration: ScrollCaptureConfiguration(
                captureRect: CGRect(x: 0, y: 0, width: 64, height: 100),
                mode: .automatic(AutomaticScrollConfiguration(amount: 400)),
                captureInterval: 0.1,
                maximumFrames: 5,
                maximumDuration: 10
            ),
            capturer: capturer,
            scrollDriver: ThrowingAutomaticScrollDriver(error: .scrollTargetChanged)
        )

        do {
            _ = try await session.start()
            XCTFail("A changed scroll target is a real failure and must not look like document end")
        } catch let error as ScrollCaptureError {
            XCTAssertEqual(error, .scrollTargetChanged)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        let captureCount = await capturer.captureCount
        XCTAssertEqual(captureCount, 1)
    }

    func testAutomaticScrollSessionAcceptsSparseTextThreePercentMovement() async throws {
        let width = 320
        let height = 240
        let displacement = 7
        let first = try makeSparseTextPixelBuffer(
            startingAtRow: 0,
            width: width,
            height: height
        )
        let second = try makeSparseTextPixelBuffer(
            startingAtRow: displacement,
            width: width,
            height: height
        )
        let capturer = SequenceScrollFrameCapturer(images: try [
            first.makeCGImage(),
            second.makeCGImage()
        ])
        let driver = RecordingAutomaticScrollDriver()
        let session = ScrollCaptureSession(
            configuration: ScrollCaptureConfiguration(
                captureRect: CGRect(x: 0, y: 0, width: width, height: height),
                mode: .automatic(AutomaticScrollConfiguration(amount: 120)),
                captureInterval: 0.1,
                maximumFrames: 2,
                maximumDuration: 10
            ),
            capturer: capturer,
            scrollDriver: driver
        )

        let result = try await session.start()
        let calls = await driver.calls

        XCTAssertEqual(result.stopReason, .maximumFrames)
        XCTAssertEqual(result.capturedFrameCount, 2)
        XCTAssertEqual(result.acceptedFrameCount, 2)
        XCTAssertEqual(result.overlaps.map(\.overlapPixels), [height - displacement])
        XCTAssertEqual(result.overlaps.map(\.newContentPixels), [displacement])
        XCTAssertEqual(calls.count, 1)
    }

    func testAutomaticScrollSessionFinishesAfterShortTailThenDuplicateFrames() async throws {
        let width = 96
        let height = 200
        let displacement = 6
        let first = try makePixelBuffer(startingAtRow: 0, width: width, height: height)
        let tail = try makePixelBuffer(
            startingAtRow: displacement,
            width: width,
            height: height
        )
        let firstImage = try first.makeCGImage()
        let tailImage = try tail.makeCGImage()
        let capturer = SequenceScrollFrameCapturer(images: [
            firstImage,
            tailImage,
            tailImage,
            tailImage,
            tailImage
        ])
        let driver = RecordingAutomaticScrollDriver()
        let session = ScrollCaptureSession(
            configuration: ScrollCaptureConfiguration(
                captureRect: CGRect(x: 0, y: 0, width: width, height: height),
                mode: .automatic(AutomaticScrollConfiguration(
                    amount: 120,
                    consecutiveDuplicateLimit: 2
                )),
                captureInterval: 0.1,
                maximumFrames: 6,
                maximumDuration: 10
            ),
            capturer: capturer,
            scrollDriver: driver
        )

        let result = try await session.start()
        let calls = await driver.calls
        let stitched = try ScrollPixelBuffer(cgImage: result.image)
        let expected = try makePixelBuffer(
            startingAtRow: 0,
            width: width,
            height: height + displacement
        )

        XCTAssertEqual(result.stopReason, .endDetected)
        XCTAssertEqual(result.capturedFrameCount, 5)
        XCTAssertEqual(result.acceptedFrameCount, 2)
        XCTAssertEqual(result.overlaps.map(\.overlapPixels), [height - displacement])
        XCTAssertEqual(stitched.rgbaData, expected.rgbaData)
        XCTAssertEqual(calls.map(\.amount), [120, 120, 60, 30])
    }

    func testAutomaticScrollSessionKeepsModerateTailWhenEstablishedRegionDrifts() async throws {
        let width = 96
        let height = 120
        let fixedTop = 16
        let mainDisplacement = 42
        let tailDisplacement = 25
        let first = try makeSyntheticScrollFrame(
            startingAtRow: 0,
            width: width,
            height: height,
            fixedTop: fixedTop
        )
        let second = try makeSyntheticScrollFrame(
            startingAtRow: mainDisplacement,
            width: width,
            height: height,
            fixedTop: fixedTop
        )
        let third = try makeSyntheticScrollFrame(
            startingAtRow: mainDisplacement * 2,
            width: width,
            height: height,
            fixedTop: fixedTop
        )
        let tail = try makeSyntheticScrollFrame(
            startingAtRow: mainDisplacement * 2 + tailDisplacement,
            width: width,
            height: height,
            fixedTop: fixedTop - 1
        )

        guard case .safe(let initialRegion) = try ScrollMovingRegionDetector().detect(
            previous: first,
            next: second,
            overlapPixels: height - mainDisplacement
        ) else {
            return XCTFail("The initial fixed edge must establish a safe moving region")
        }
        guard case .safe(let driftedRegion) = try ScrollMovingRegionDetector().detect(
            previous: third,
            next: tail,
            overlapPixels: height - (tailDisplacement + 1)
        ) else {
            return XCTFail("The one-pixel edge drift fixture must remain geometrically detectable")
        }
        XCTAssertEqual(initialRegion.cropRect.y, fixedTop)
        XCTAssertEqual(driftedRegion.cropRect.y, fixedTop - 1)

        let tailImage = try tail.makeCGImage()
        let viewport = CoupledScrollViewport(captureVariantsByScrollStep: try [
            [first.makeCGImage()],
            [second.makeCGImage()],
            [third.makeCGImage()],
            [tailImage, tailImage],
            [tailImage],
            [tailImage],
            [tailImage]
        ])
        let session = ScrollCaptureSession(
            configuration: ScrollCaptureConfiguration(
                captureRect: CGRect(x: 0, y: 0, width: width, height: height),
                mode: .automatic(AutomaticScrollConfiguration(
                    amount: Int32(mainDisplacement),
                    consecutiveDuplicateLimit: 2
                )),
                captureInterval: 0.1,
                maximumFrames: 8,
                maximumDuration: 10
            ),
            capturer: CoupledScrollFrameCapturer(viewport: viewport),
            scrollDriver: CoupledAutomaticScrollDriver(viewport: viewport)
        )

        let result = try await session.start()
        let output = try ScrollPixelBuffer(cgImage: result.image)
        let recoveredTailViewport = try tail.cropped(to: initialRegion.cropRect)
        let recoveredTailDisplacement = tailDisplacement + 1
        let expectedFinalRows = try recoveredTailViewport.cropped(to: ScrollPixelRect(
            x: 0,
            y: recoveredTailViewport.height - recoveredTailDisplacement,
            width: recoveredTailViewport.width,
            height: recoveredTailDisplacement
        ))
        let actualFinalRows = try output.cropped(to: ScrollPixelRect(
            x: 0,
            y: output.height - recoveredTailDisplacement,
            width: output.width,
            height: recoveredTailDisplacement
        ))
        let calls = await viewport.scrollCalls

        XCTAssertEqual(result.stopReason, .endDetected)
        XCTAssertEqual(result.acceptedFrameCount, 4)
        XCTAssertEqual(result.capturedFrameCount, 8)
        XCTAssertEqual(
            result.overlaps.map(\.newContentPixels),
            [mainDisplacement, mainDisplacement, recoveredTailDisplacement]
        )
        XCTAssertEqual(
            output.height,
            height - fixedTop + mainDisplacement * 2 + recoveredTailDisplacement
        )
        XCTAssertEqual(
            actualFinalRows.rgbaData,
            expectedFinalRows.rgbaData,
            "The final partial viewport must be retained pixel-for-pixel"
        )
        XCTAssertEqual(calls.map(\.amount), [42, 42, 42, 42, 21, 10])
    }

    func testAutomaticScrollSessionKeepsSparseThreePixelTailBeforeStableDuplicates() async throws {
        let width = 320
        let height = 240
        let mainDisplacement = 220
        let tailDisplacement = 3
        let first = try makeSparseTailDocumentPixelBuffer(
            startingAtRow: 0,
            width: width,
            height: height
        )
        let second = try makeSparseTailDocumentPixelBuffer(
            startingAtRow: mainDisplacement,
            width: width,
            height: height
        )
        let tail = try makeSparseTailDocumentPixelBuffer(
            startingAtRow: mainDisplacement + tailDisplacement,
            width: width,
            height: height
        )
        let estimator = ScrollOverlapEstimator()
        let samePositionDifference = try estimator.normalizedDifferenceAtSamePosition(
            second,
            tail
        )
        XCTAssertGreaterThan(samePositionDifference, 0)
        XCTAssertLessThanOrEqual(
            samePositionDifference,
            estimator.configuration.shortMovementMaximumNormalizedDifference / 2,
            "The fixture must remain a low-difference sparse tail, not a normal full-page scroll"
        )

        let tailImage = try tail.makeCGImage()
        let capturer = SequenceScrollFrameCapturer(images: try [
            first.makeCGImage(),
            second.makeCGImage(),
            tailImage,
            tailImage,
            tailImage,
            tailImage,
            tailImage
        ])
        let driver = RecordingAutomaticScrollDriver()
        let session = ScrollCaptureSession(
            configuration: ScrollCaptureConfiguration(
                captureRect: CGRect(x: 0, y: 0, width: width, height: height),
                mode: .automatic(AutomaticScrollConfiguration(
                    amount: 220,
                    consecutiveDuplicateLimit: 2
                )),
                captureInterval: 0.1,
                maximumFrames: 8,
                maximumDuration: 10
            ),
            capturer: capturer,
            scrollDriver: driver
        )

        let result = try await session.start()
        let stitched = try ScrollPixelBuffer(cgImage: result.image)
        let expected = try makeSparseTailDocumentPixelBuffer(
            startingAtRow: 0,
            width: width,
            height: height + mainDisplacement + tailDisplacement
        )

        XCTAssertEqual(result.stopReason, .endDetected)
        XCTAssertEqual(result.acceptedFrameCount, 3)
        XCTAssertEqual(
            result.overlaps.map(\.newContentPixels),
            [mainDisplacement, tailDisplacement]
        )
        XCTAssertEqual(stitched.rgbaData, expected.rgbaData)
    }

    func testAutomaticScrollSessionKeepsSparseSmoothTailThroughIntermediateFrames() async throws {
        let width = 320
        let height = 240
        let mainDisplacement = 220
        let partialTailDisplacement = 2
        let settledTailDisplacement = 5
        let first = try makeSparseTailDocumentPixelBuffer(
            startingAtRow: 0,
            width: width,
            height: height
        )
        let second = try makeSparseTailDocumentPixelBuffer(
            startingAtRow: mainDisplacement,
            width: width,
            height: height
        )
        let partialTail = try makeSparseTailDocumentPixelBuffer(
            startingAtRow: mainDisplacement + partialTailDisplacement,
            width: width,
            height: height
        )
        let settledTail = try makeSparseTailDocumentPixelBuffer(
            startingAtRow: mainDisplacement + settledTailDisplacement,
            width: width,
            height: height
        )
        let settledTailImage = try settledTail.makeCGImage()
        let capturer = SequenceScrollFrameCapturer(images: try [
            first.makeCGImage(),
            second.makeCGImage(),
            partialTail.makeCGImage(),
            settledTailImage,
            settledTailImage,
            settledTailImage,
            settledTailImage,
            settledTailImage
        ])
        let driver = RecordingAutomaticScrollDriver()
        let session = ScrollCaptureSession(
            configuration: ScrollCaptureConfiguration(
                captureRect: CGRect(x: 0, y: 0, width: width, height: height),
                mode: .automatic(AutomaticScrollConfiguration(
                    amount: 220,
                    consecutiveDuplicateLimit: 2
                )),
                captureInterval: 0.1,
                maximumFrames: 8,
                maximumDuration: 10
            ),
            capturer: capturer,
            scrollDriver: driver
        )

        let result = try await session.start()
        let calls = await driver.calls
        let stitched = try ScrollPixelBuffer(cgImage: result.image)
        let expected = try makeSparseTailDocumentPixelBuffer(
            startingAtRow: 0,
            width: width,
            height: height + mainDisplacement + settledTailDisplacement
        )

        XCTAssertEqual(result.stopReason, .endDetected)
        XCTAssertEqual(result.capturedFrameCount, 8)
        XCTAssertEqual(result.acceptedFrameCount, 3)
        XCTAssertEqual(
            result.overlaps.map(\.newContentPixels),
            [mainDisplacement, settledTailDisplacement]
        )
        XCTAssertEqual(stitched.rgbaData, expected.rgbaData)
        XCTAssertEqual(
            calls.count,
            5,
            "The 2 px transition must be recaptured in place; only the settled 5 px tail may scroll again"
        )
    }

    func testAutomaticScrollSessionContinuesAcrossConsecutiveThreePercentMovements() async throws {
        let width = 96
        let height = 200
        let displacement = 6
        let offsets = [0, displacement, displacement * 2, displacement * 3]
        let viewport = CoupledScrollViewport(
            captureVariantsByScrollStep: try offsets.map { offset in
                [try makePixelBuffer(
                    startingAtRow: offset,
                    width: width,
                    height: height
                ).makeCGImage()]
            }
        )
        let session = ScrollCaptureSession(
            configuration: ScrollCaptureConfiguration(
                captureRect: CGRect(x: 0, y: 0, width: width, height: height),
                mode: .automatic(AutomaticScrollConfiguration(amount: 120)),
                captureInterval: 0.1,
                maximumFrames: offsets.count,
                maximumDuration: 10
            ),
            capturer: CoupledScrollFrameCapturer(viewport: viewport),
            scrollDriver: CoupledAutomaticScrollDriver(viewport: viewport)
        )

        let result = try await session.start()
        let stitched = try ScrollPixelBuffer(cgImage: result.image)
        let expected = try makePixelBuffer(
            startingAtRow: 0,
            width: width,
            height: height + displacement * 3
        )
        let calls = await viewport.scrollCalls
        let captureCounts = await viewport.captureCountsByScrollStep

        XCTAssertEqual(result.stopReason, .maximumFrames)
        XCTAssertEqual(result.acceptedFrameCount, offsets.count)
        XCTAssertEqual(result.capturedFrameCount, offsets.count)
        XCTAssertEqual(
            result.overlaps.map(\.newContentPixels),
            [displacement, displacement, displacement]
        )
        XCTAssertEqual(stitched.rgbaData, expected.rgbaData)
        XCTAssertEqual(calls.count, offsets.count - 1)
        XCTAssertEqual(
            captureCounts,
            [1, 1, 1, 1],
            "Ordinary consecutive short movements must keep scrolling instead of settling every step as a possible tail"
        )
    }

    func testAutomaticScrollSessionStabilizesOnlyFirstContractedTailStep() async throws {
        let width = 96
        let height = 200
        let mainDisplacement = 80
        let shortDisplacement = 6
        let offsets = [
            0,
            mainDisplacement,
            mainDisplacement + shortDisplacement,
            mainDisplacement + shortDisplacement * 2
        ]
        let viewport = CoupledScrollViewport(
            captureVariantsByScrollStep: try offsets.map { offset in
                [try makePixelBuffer(
                    startingAtRow: offset,
                    width: width,
                    height: height
                ).makeCGImage()]
            }
        )
        let session = ScrollCaptureSession(
            configuration: ScrollCaptureConfiguration(
                captureRect: CGRect(x: 0, y: 0, width: width, height: height),
                mode: .automatic(AutomaticScrollConfiguration(amount: 120)),
                captureInterval: 0.1,
                maximumFrames: offsets.count,
                maximumDuration: 10
            ),
            capturer: CoupledScrollFrameCapturer(viewport: viewport),
            scrollDriver: CoupledAutomaticScrollDriver(viewport: viewport)
        )

        let result = try await session.start()
        let stitched = try ScrollPixelBuffer(cgImage: result.image)
        let expected = try makePixelBuffer(
            startingAtRow: 0,
            width: width,
            height: height + mainDisplacement + shortDisplacement * 2
        )
        let calls = await viewport.scrollCalls
        let captureCounts = await viewport.captureCountsByScrollStep

        XCTAssertEqual(result.stopReason, .maximumFrames)
        XCTAssertEqual(result.acceptedFrameCount, offsets.count)
        XCTAssertEqual(result.capturedFrameCount, offsets.count + 1)
        XCTAssertEqual(
            result.overlaps.map(\.newContentPixels),
            [mainDisplacement, shortDisplacement, shortDisplacement]
        )
        XCTAssertEqual(stitched.rgbaData, expected.rgbaData)
        XCTAssertEqual(calls.count, offsets.count - 1)
        XCTAssertEqual(
            captureCounts,
            [1, 1, 2, 1],
            "Only the first strong contraction after a larger step is a tail candidate; an accepted short step becomes the next local baseline"
        )
    }

    func testAutomaticScrollSessionRetriesWheelAfterFirstEventIsNotConsumed() async throws {
        let width = 96
        let height = 200
        let displacement = 48
        let first = try makePixelBuffer(startingAtRow: 0, width: width, height: height)
        let moved = try makePixelBuffer(
            startingAtRow: displacement,
            width: width,
            height: height
        )
        let animationRect = ScrollPixelRect(x: 34, y: 72, width: 14, height: 12)
        let unconsumedEventVariants = try (1 ... 5).map { phase in
            try makeLocalizedAnimationVariant(
                of: first,
                rect: animationRect,
                phase: phase
            ).makeCGImage()
        }
        let viewport = CoupledScrollViewport(captureVariantsByScrollStep: try [
            [first.makeCGImage()],
            unconsumedEventVariants,
            [moved.makeCGImage()]
        ])
        let session = ScrollCaptureSession(
            configuration: ScrollCaptureConfiguration(
                captureRect: CGRect(x: 0, y: 0, width: width, height: height),
                mode: .automatic(AutomaticScrollConfiguration(amount: 120)),
                captureInterval: 0.1,
                maximumFrames: 2,
                maximumDuration: 10
            ),
            capturer: CoupledScrollFrameCapturer(viewport: viewport),
            scrollDriver: CoupledAutomaticScrollDriver(viewport: viewport)
        )

        let result = try await session.start()
        let stitched = try ScrollPixelBuffer(cgImage: result.image)
        let expected = try makePixelBuffer(
            startingAtRow: 0,
            width: width,
            height: height + displacement
        )
        let calls = await viewport.scrollCalls
        let captureCounts = await viewport.captureCountsByScrollStep

        XCTAssertEqual(result.stopReason, .maximumFrames)
        XCTAssertEqual(result.acceptedFrameCount, 2)
        XCTAssertEqual(result.overlaps.map(\.newContentPixels), [displacement])
        XCTAssertEqual(stitched.rgbaData, expected.rgbaData)
        XCTAssertEqual(
            calls.count,
            2,
            "A quiet local animation after an unconsumed wheel event must trigger a bounded wheel retry, not lock the session at one position"
        )
        XCTAssertGreaterThan(captureCounts[1], 0)
        XCTAssertLessThanOrEqual(
            captureCounts[1],
            5,
            "The same-position diagnosis must remain bounded before retrying the wheel event"
        )
    }

    func testAutomaticShortMovementDoesNotRequireFullFrameRGBAStability() async throws {
        let width = 96
        let height = 200
        let displacement = 6
        let first = try makePixelBuffer(startingAtRow: 0, width: width, height: height)
        let moved = try makePixelBuffer(
            startingAtRow: displacement,
            width: width,
            height: height
        )
        let caretRect = ScrollPixelRect(x: 8, y: 8, width: 1, height: 1)
        let movingVariants = try (1 ... 5).map { phase in
            try makeLocalizedAnimationVariant(
                of: moved,
                rect: caretRect,
                phase: phase
            ).makeCGImage()
        }
        let viewport = CoupledScrollViewport(captureVariantsByScrollStep: try [
            [first.makeCGImage()],
            movingVariants
        ])
        let session = ScrollCaptureSession(
            configuration: ScrollCaptureConfiguration(
                captureRect: CGRect(x: 0, y: 0, width: width, height: height),
                mode: .automatic(AutomaticScrollConfiguration(amount: 120)),
                captureInterval: 0.1,
                maximumFrames: 2,
                maximumDuration: 10
            ),
            capturer: CoupledScrollFrameCapturer(viewport: viewport),
            scrollDriver: CoupledAutomaticScrollDriver(viewport: viewport)
        )

        let result = try await session.start()
        let stitched = try ScrollPixelBuffer(cgImage: result.image)
        let expected = try makePixelBuffer(
            startingAtRow: 0,
            width: width,
            height: height + displacement
        )
        let captureCounts = await viewport.captureCountsByScrollStep
        let calls = await viewport.scrollCalls

        XCTAssertEqual(result.stopReason, .maximumFrames)
        XCTAssertEqual(result.acceptedFrameCount, 2)
        XCTAssertEqual(result.capturedFrameCount, 2)
        XCTAssertEqual(result.overlaps.map(\.newContentPixels), [displacement])
        XCTAssertEqual(stitched.rgbaData, expected.rgbaData)
        XCTAssertEqual(calls.count, 1)
        XCTAssertEqual(
            captureCounts,
            [1, 1],
            "A harmless viewport-local caret change must not require two whole frames to be byte-identical before a real short scroll is accepted"
        )
    }

    func testAutomaticScrollSessionStopDuringWaitStillCapturesCurrentTailFrame() async throws {
        let width = 96
        let height = 200
        let tailDisplacement = 24
        let first = try makePixelBuffer(startingAtRow: 0, width: width, height: height)
        let tail = try makePixelBuffer(
            startingAtRow: tailDisplacement,
            width: width,
            height: height
        )
        let capturer = SequenceScrollFrameCapturer(images: try [
            first.makeCGImage(),
            tail.makeCGImage()
        ])
        let driver = SignallingAutomaticScrollDriver()
        let session = ScrollCaptureSession(
            configuration: ScrollCaptureConfiguration(
                captureRect: CGRect(x: 0, y: 0, width: width, height: height),
                mode: .automatic(AutomaticScrollConfiguration(amount: 120)),
                captureInterval: 1,
                maximumFrames: 6,
                maximumDuration: 10
            ),
            capturer: capturer,
            scrollDriver: driver
        )

        let captureTask = Task { try await session.start() }
        await driver.waitUntilScrollCallCount(1)
        await session.stop()
        let result = try await captureTask.value
        let callCount = await driver.callCount
        let stitched = try ScrollPixelBuffer(cgImage: result.image)
        let expected = try makePixelBuffer(
            startingAtRow: 0,
            width: width,
            height: height + tailDisplacement
        )

        XCTAssertEqual(result.stopReason, .userStopped)
        XCTAssertEqual(result.capturedFrameCount, 2)
        XCTAssertEqual(result.acceptedFrameCount, 2)
        XCTAssertEqual(result.overlaps.map(\.newContentPixels), [tailDisplacement])
        XCTAssertEqual(stitched.rgbaData, expected.rgbaData)
        XCTAssertEqual(callCount, 1, "Stopping during the wait must not send another wheel event")
    }

    func testAutomaticScrollSessionStopBeforeStartStillCapturesCurrentViewportOnce() async throws {
        let frame = try makePixelBuffer(startingAtRow: 0, width: 96, height: 120)
        let capturer = SequenceScrollFrameCapturer(images: [try frame.makeCGImage()])
        let driver = RecordingAutomaticScrollDriver()
        let session = ScrollCaptureSession(
            configuration: ScrollCaptureConfiguration(
                captureRect: CGRect(x: 0, y: 0, width: 96, height: 120),
                mode: .automatic(AutomaticScrollConfiguration(amount: 80)),
                captureInterval: 0.1,
                maximumFrames: 4,
                maximumDuration: 10
            ),
            capturer: capturer,
            scrollDriver: driver
        )

        await session.stop()
        let result = try await session.start()
        let captureCount = await capturer.captureCount
        let calls = await driver.calls

        XCTAssertEqual(result.stopReason, .userStopped)
        XCTAssertEqual(result.capturedFrameCount, 1)
        XCTAssertEqual(result.acceptedFrameCount, 1)
        XCTAssertEqual(captureCount, 1)
        XCTAssertTrue(calls.isEmpty, "A stop queued before start must never issue a wheel event")
    }

    func testNearFullOverlapSearchFinishesWithoutAcceptingStationarySparsePage() async throws {
        let frame = try makeSparseTextPixelBuffer(
            startingAtRow: 0,
            width: 320,
            height: 240
        )
        let image = try frame.makeCGImage()
        let capturer = SequenceScrollFrameCapturer(images: [image, image, image, image])
        let session = ScrollCaptureSession(
            configuration: ScrollCaptureConfiguration(
                captureRect: CGRect(x: 0, y: 0, width: 320, height: 240),
                mode: .automatic(AutomaticScrollConfiguration(
                    amount: 120,
                    consecutiveDuplicateLimit: 2
                )),
                captureInterval: 0.1,
                maximumFrames: 5,
                maximumDuration: 10
            ),
            capturer: capturer,
            scrollDriver: RecordingAutomaticScrollDriver()
        )

        let result = try await session.start()
        let output = try ScrollPixelBuffer(cgImage: result.image)

        XCTAssertEqual(result.stopReason, .endDetected)
        XCTAssertEqual(result.acceptedFrameCount, 1)
        XCTAssertTrue(result.overlaps.isEmpty)
        XCTAssertEqual(
            output.rgbaData,
            frame.rgbaData,
            "Stationary sparse pixels must remain a single unmodified viewport"
        )
    }

    func testLocalizedAnimationEndsCaptureWithoutEnteringOutput() async throws {
        let width = 160
        let height = 200
        let base = try makePixelBuffer(startingAtRow: 0, width: width, height: height)
        let animationRect = ScrollPixelRect(x: 48, y: 62, width: 64, height: 54)
        let settledAnimation = try makeLocalizedAnimationVariant(
            of: base,
            rect: animationRect,
            phase: 3
        )
        let frames = try [
            base,
            makeLocalizedAnimationVariant(of: base, rect: animationRect, phase: 1),
            makeLocalizedAnimationVariant(of: base, rect: animationRect, phase: 2),
            settledAnimation,
            settledAnimation,
            settledAnimation,
            settledAnimation,
        ]
        let capturer = SequenceScrollFrameCapturer(
            images: try frames.map { try $0.makeCGImage() }
        )
        let driver = RecordingAutomaticScrollDriver()
        let session = ScrollCaptureSession(
            configuration: ScrollCaptureConfiguration(
                captureRect: CGRect(x: 0, y: 0, width: width, height: height),
                mode: .automatic(AutomaticScrollConfiguration(
                    amount: 120,
                    consecutiveDuplicateLimit: 2
                )),
                captureInterval: 0.1,
                maximumFrames: 4,
                maximumDuration: 10
            ),
            capturer: capturer,
            scrollDriver: driver
        )

        let result = try await session.start()
        let output = try ScrollPixelBuffer(cgImage: result.image)

        let calls = await driver.calls
        XCTAssertEqual(result.stopReason, .endDetected)
        XCTAssertEqual(result.acceptedFrameCount, 1)
        XCTAssertTrue(result.overlaps.isEmpty)
        XCTAssertEqual(
            output.rgbaData,
            base.rgbaData,
            "A rejected animation candidate must never enter the successful output"
        )
        XCTAssertLessThanOrEqual(calls.count, 2)
    }

    func testStableLocalizedAnimationEndsCaptureWithoutEnteringOutput() async throws {
        let width = 160
        let height = 200
        let base = try makePixelBuffer(startingAtRow: 0, width: width, height: height)
        let animationRect = ScrollPixelRect(x: 48, y: 62, width: 64, height: 54)
        let stableAnimation = try makeLocalizedAnimationVariant(
            of: base,
            rect: animationRect,
            phase: 1
        )
        let stableImage = try stableAnimation.makeCGImage()
        let capturer = SequenceScrollFrameCapturer(images: try [
            base.makeCGImage(),
            stableImage,
            stableImage,
            stableImage,
            stableImage
        ])
        let driver = RecordingAutomaticScrollDriver()
        let session = ScrollCaptureSession(
            configuration: ScrollCaptureConfiguration(
                captureRect: CGRect(x: 0, y: 0, width: width, height: height),
                mode: .automatic(AutomaticScrollConfiguration(
                    amount: 120,
                    consecutiveDuplicateLimit: 2
                )),
                captureInterval: 0.1,
                maximumFrames: 6,
                maximumDuration: 10
            ),
            capturer: capturer,
            scrollDriver: driver
        )

        let result = try await session.start()
        let output = try ScrollPixelBuffer(cgImage: result.image)

        let calls = await driver.calls
        XCTAssertEqual(result.stopReason, .endDetected)
        XCTAssertEqual(result.acceptedFrameCount, 1)
        XCTAssertTrue(result.overlaps.isEmpty)
        XCTAssertEqual(
            output.rgbaData,
            base.rgbaData,
            "Even a stable rejected candidate must not replace the accepted viewport"
        )
        XCTAssertEqual(
            calls.count,
            2,
            "A stable local animation must be classified as stationary noise and allow one bounded wheel retry"
        )
    }

    func testAutomaticScrollSessionKeepsShortTailWithFixedBottomBar() async throws {
        let width = 96
        let contentHeight = 104
        let fixedBottom = 16
        let viewportHeight = contentHeight + fixedBottom
        let mainDisplacement = 48
        let tailDisplacement = 3
        let first = try makeSyntheticScrollFrame(
            startingAtRow: 0,
            width: width,
            height: viewportHeight,
            fixedBottom: fixedBottom
        )
        let second = try makeSyntheticScrollFrame(
            startingAtRow: mainDisplacement,
            width: width,
            height: viewportHeight,
            fixedBottom: fixedBottom
        )
        let tail = try makeSyntheticScrollFrame(
            startingAtRow: mainDisplacement + tailDisplacement,
            width: width,
            height: viewportHeight,
            fixedBottom: fixedBottom
        )
        let tailImage = try tail.makeCGImage()
        let capturer = SequenceScrollFrameCapturer(images: try [
            first.makeCGImage(),
            second.makeCGImage(),
            tailImage,
            tailImage,
            tailImage,
            tailImage,
            tailImage
        ])
        let session = ScrollCaptureSession(
            configuration: ScrollCaptureConfiguration(
                captureRect: CGRect(x: 0, y: 0, width: width, height: viewportHeight),
                mode: .automatic(AutomaticScrollConfiguration(
                    amount: Int32(mainDisplacement),
                    consecutiveDuplicateLimit: 2
                )),
                captureInterval: 0.1,
                maximumFrames: 8,
                maximumDuration: 10
            ),
            capturer: capturer,
            scrollDriver: RecordingAutomaticScrollDriver()
        )

        let result = try await session.start()
        let stitched = try ScrollPixelBuffer(cgImage: result.image)
        let expected = try makePixelBuffer(
            startingAtRow: 0,
            width: width,
            height: contentHeight + mainDisplacement + tailDisplacement
        )

        XCTAssertEqual(result.stopReason, .endDetected)
        XCTAssertEqual(result.acceptedFrameCount, 3)
        XCTAssertEqual(
            result.overlaps.map(\.newContentPixels),
            [mainDisplacement, tailDisplacement]
        )
        XCTAssertEqual(stitched.rgbaData, expected.rgbaData)
        XCTAssertTrue(result.warnings.contains("已自动裁除固定标题栏或侧栏"))
    }

    func testAutomaticScrollSessionRecapturesTransientFrameWithoutScrollingAgain() async throws {
        let first = try makePixelBuffer(startingAtRow: 0, height: 100)
        let transient = try makeSolidPixelBuffer(width: 64, height: 100, value: 245)
        let stableSecond = try makePixelBuffer(startingAtRow: 60, height: 100)
        let capturer = SequenceScrollFrameCapturer(images: try [
            first.makeCGImage(),
            transient.makeCGImage(),
            stableSecond.makeCGImage()
        ])
        let driver = RecordingAutomaticScrollDriver()
        let session = ScrollCaptureSession(
            configuration: ScrollCaptureConfiguration(
                captureRect: CGRect(x: 0, y: 0, width: 64, height: 100),
                mode: .automatic(AutomaticScrollConfiguration(amount: 35)),
                captureInterval: 0.1,
                maximumFrames: 2,
                maximumDuration: 10
            ),
            capturer: capturer,
            scrollDriver: driver
        )

        let result = try await session.start()
        let captureCount = await capturer.captureCount
        let calls = await driver.calls

        XCTAssertEqual(result.stopReason, .maximumFrames)
        XCTAssertEqual(result.capturedFrameCount, 3)
        XCTAssertEqual(result.acceptedFrameCount, 2)
        XCTAssertEqual(result.overlaps.map(\.overlapPixels), [40])
        XCTAssertEqual(captureCount, 3)
        XCTAssertEqual(calls.count, 1, "Same-position recovery must not issue another scroll")
    }

    func testAutomaticScrollSessionWaitsForStableViewportWithoutCompoundingScroll() async throws {
        let first = try makePixelBuffer(startingAtRow: 0, height: 100)
        let recovered = try makePixelBuffer(startingAtRow: 48, height: 100)
        let capturer = SequenceScrollFrameCapturer(images: try [
            first.makeCGImage(),
            makeSolidPixelBuffer(width: 64, height: 100, value: 245).makeCGImage(),
            makeSolidPixelBuffer(width: 64, height: 100, value: 225).makeCGImage(),
            makeSolidPixelBuffer(width: 64, height: 100, value: 205).makeCGImage(),
            recovered.makeCGImage(),
        ])
        let driver = RecordingAutomaticScrollDriver()
        let session = ScrollCaptureSession(
            configuration: ScrollCaptureConfiguration(
                captureRect: CGRect(x: 0, y: 0, width: 64, height: 100),
                mode: .automatic(AutomaticScrollConfiguration(amount: 35)),
                captureInterval: 0.1,
                maximumFrames: 2,
                maximumDuration: 10
            ),
            capturer: capturer,
            scrollDriver: driver
        )

        let result = try await session.start()
        let calls = await driver.calls
        let output = try ScrollPixelBuffer(cgImage: result.image)
        let expected = try makePixelBuffer(startingAtRow: 0, height: 148)

        XCTAssertEqual(result.stopReason, .maximumFrames)
        XCTAssertEqual(result.capturedFrameCount, 5)
        XCTAssertEqual(result.acceptedFrameCount, 2)
        XCTAssertEqual(result.overlaps.map(\.newContentPixels), [48])
        XCTAssertEqual(output.rgbaData, expected.rgbaData)
        XCTAssertEqual(calls.map(\.amount), [35])
    }

    func testAutomaticScrollSessionEndsWithFirstFrameAfterUnreliableCandidates() async throws {
        let first = try makePixelBuffer(startingAtRow: 0, height: 100)
        let unreliableImages = try stride(from: 245, through: 85, by: -20).map {
            try makeSolidPixelBuffer(width: 64, height: 100, value: UInt8($0)).makeCGImage()
        }
        let capturer = SequenceScrollFrameCapturer(
            images: try [first.makeCGImage()] + unreliableImages
        )
        let driver = RecordingAutomaticScrollDriver()
        let session = ScrollCaptureSession(
            configuration: ScrollCaptureConfiguration(
                captureRect: CGRect(x: 0, y: 0, width: 64, height: 100),
                mode: .automatic(AutomaticScrollConfiguration(amount: 35)),
                captureInterval: 0.1,
                maximumFrames: 2,
                maximumDuration: 10
            ),
            capturer: capturer,
            scrollDriver: driver
        )

        let result = try await session.start()
        let output = try ScrollPixelBuffer(cgImage: result.image)
        let captureCount = await capturer.captureCount
        let calls = await driver.calls

        XCTAssertEqual(result.stopReason, .alignmentStopped)
        XCTAssertEqual(result.capturedFrameCount, 6)
        XCTAssertEqual(result.acceptedFrameCount, 1)
        XCTAssertTrue(result.overlaps.isEmpty)
        XCTAssertEqual(
            output.rgbaData,
            first.rgbaData,
            "None of the unreliable candidates may enter the output"
        )
        XCTAssertEqual(captureCount, 6)
        XCTAssertEqual(
            calls.map(\.amount),
            [35],
            "An unresolved wheel transaction must never receive additive recovery scrolls"
        )
    }

    func testAutomaticScrollSessionReturnsValidatedPrefixAfterLaterUnreliableOverlap() async throws {
        let first = try makePixelBuffer(startingAtRow: 0, height: 100)
        let second = try makePixelBuffer(startingAtRow: 60, height: 100)
        let unreliableImages = try stride(from: 245, through: 85, by: -20).map {
            try makeSolidPixelBuffer(width: 64, height: 100, value: UInt8($0)).makeCGImage()
        }
        let capturer = SequenceScrollFrameCapturer(
            images: try [first.makeCGImage(), second.makeCGImage()] + unreliableImages
        )
        let driver = RecordingAutomaticScrollDriver()
        let session = ScrollCaptureSession(
            configuration: ScrollCaptureConfiguration(
                captureRect: CGRect(x: 0, y: 0, width: 64, height: 100),
                mode: .automatic(AutomaticScrollConfiguration(amount: 35)),
                captureInterval: 0.1,
                maximumFrames: 5,
                maximumDuration: 10
            ),
            capturer: capturer,
            scrollDriver: driver
        )

        let result = try await session.start()
        let output = try ScrollPixelBuffer(cgImage: result.image)
        let expected = try makePixelBuffer(startingAtRow: 0, height: 160)
        let captureCount = await capturer.captureCount
        let calls = await driver.calls

        XCTAssertEqual(result.stopReason, .alignmentStopped)
        XCTAssertEqual(result.acceptedFrameCount, 2)
        XCTAssertEqual(result.capturedFrameCount, 7)
        XCTAssertEqual(result.overlaps.map(\.overlapPixels), [40])
        XCTAssertFalse(result.warnings.contains("这是失败前已可靠采集的部分结果"))
        XCTAssertEqual(output.width, expected.width)
        XCTAssertEqual(output.height, expected.height)
        XCTAssertEqual(
            output.rgbaData,
            expected.rgbaData,
            "The unverified third logical frame must not enter the normal successful result"
        )
        XCTAssertEqual(captureCount, 7)
        XCTAssertEqual(calls.map(\.amount), [35, 35])
    }

    func testAutomaticScrollSessionDoesNotHideBackendFailureDuringRecovery() async throws {
        let first = try makePixelBuffer(startingAtRow: 0, height: 100)
        let second = try makePixelBuffer(startingAtRow: 60, height: 100)
        let capturer = SequenceScrollFrameCapturer(images: try [
            first.makeCGImage(),
            second.makeCGImage(),
            makeSolidPixelBuffer(width: 64, height: 100, value: 245).makeCGImage(),
            // The same-position recovery capture is intentionally absent, so
            // SequenceScrollFrameCapturer reports captureFailed.
        ])
        let driver = RecordingAutomaticScrollDriver()
        let session = ScrollCaptureSession(
            configuration: ScrollCaptureConfiguration(
                captureRect: CGRect(x: 0, y: 0, width: 64, height: 100),
                mode: .automatic(AutomaticScrollConfiguration(amount: 35)),
                captureInterval: 0.1,
                maximumFrames: 5,
                maximumDuration: 10
            ),
            capturer: capturer,
            scrollDriver: driver
        )

        do {
            _ = try await session.start()
            XCTFail("A backend capture failure must not be converted into endDetected")
        } catch let failure as ScrollCapturePartialFailure {
            XCTAssertEqual(failure.underlying, .captureFailed)
            XCTAssertEqual(failure.partialResult.stopReason, .failureRecovered)
            XCTAssertEqual(failure.partialResult.acceptedFrameCount, 2)
            XCTAssertEqual(failure.partialResult.overlaps.map(\.newContentPixels), [60])

            let output = try ScrollPixelBuffer(cgImage: failure.partialResult.image)
            let expected = try makePixelBuffer(startingAtRow: 0, height: 160)
            XCTAssertEqual(output.rgbaData, expected.rgbaData)
        } catch let error as ScrollCaptureError {
            XCTAssertEqual(
                error,
                .captureFailed,
                "A direct backend failure is acceptable when no partial prefix can be produced"
            )
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testAutomaticScrollSessionRecoversStableOnePixelMovingRegionDrift() async throws {
        let width = 96
        let height = 120
        let fixedTop = 16
        let fixedLeft = 14
        let displacement = 42
        let first = try makeSyntheticScrollFrame(
            startingAtRow: 0,
            width: width,
            height: height,
            fixedTop: fixedTop,
            fixedLeft: fixedLeft
        )
        let second = try makeSyntheticScrollFrame(
            startingAtRow: displacement,
            width: width,
            height: height,
            fixedTop: fixedTop,
            fixedLeft: fixedLeft
        )
        let unsafeCandidate = try makeSyntheticScrollFrame(
            startingAtRow: displacement * 2,
            width: width,
            height: height,
            fixedTop: fixedTop - 1,
            fixedLeft: fixedLeft
        )
        let unsafeImage = try unsafeCandidate.makeCGImage()
        let capturer = SequenceScrollFrameCapturer(images: try [
            first.makeCGImage(),
            second.makeCGImage(),
        ] + Array(repeating: unsafeImage, count: 9))
        let driver = RecordingAutomaticScrollDriver()
        let session = ScrollCaptureSession(
            configuration: ScrollCaptureConfiguration(
                captureRect: CGRect(x: 0, y: 0, width: width, height: height),
                mode: .automatic(AutomaticScrollConfiguration(amount: Int32(displacement))),
                captureInterval: 0.1,
                maximumFrames: 5,
                maximumDuration: 30
            ),
            capturer: capturer,
            scrollDriver: driver
        )

        let result = try await session.start()
        let output = try ScrollPixelBuffer(cgImage: result.image)
        let expected = try makePixelBuffer(
            startingAtRow: 0,
            width: width - fixedLeft,
            height: height - fixedTop + displacement
        )
        let calls = await driver.calls

        XCTAssertEqual(result.stopReason, .endDetected)
        XCTAssertEqual(result.acceptedFrameCount, 3)
        XCTAssertEqual(result.capturedFrameCount, 7)
        XCTAssertEqual(
            result.overlaps.map(\.newContentPixels),
            [displacement, displacement],
            "A one-pixel boundary wobble must not eat a row from the stitched output"
        )
        XCTAssertEqual(output.width, expected.width)
        XCTAssertEqual(output.height, expected.height + displacement)
        let establishedCrop = ScrollPixelRect(
            x: fixedLeft,
            y: fixedTop,
            width: width - fixedLeft,
            height: height - fixedTop
        )
        let recoveredViewport = try unsafeCandidate.cropped(to: establishedCrop)
        let recoveredTail = try recoveredViewport.cropped(to: ScrollPixelRect(
            x: 0,
            y: recoveredViewport.height - displacement,
            width: recoveredViewport.width,
            height: displacement
        ))
        var expectedBytes = expected.rgbaData
        expectedBytes.append(recoveredTail.rgbaData)
        XCTAssertEqual(
            output.rgbaData,
            expectedBytes,
            "Stable geometric scrolling must continue through a one-pixel sticky boundary change"
        )
        XCTAssertEqual(
            calls.map(\.amount),
            [42, 42, 42, 21, 10],
            "After the recovered tail is accepted, visual end confirmation must contract to half and quarter steps"
        )
    }

    func testAutomaticScrollSessionReturnsFirstFrameWhenInitialOverlapIsUnreliable() async throws {
        let firstPixels = try makeBrightnessShiftedPixelBuffer(
            startingAtRow: 0,
            brightnessOffset: 0,
            height: 100
        )
        let secondPixels = try makeBrightnessShiftedPixelBuffer(
            startingAtRow: 60,
            brightnessOffset: 20,
            height: 100
        )
        var overlapSearch = ScrollOverlapSearchConfiguration()
        overlapSearch.maximumNormalizedDifference = 0.075
        let lowConfidenceAnalysis = try ScrollOverlapEstimator(
            configuration: overlapSearch
        ).analyze(
            previous: firstPixels,
            next: secondPixels
        )
        let lowConfidenceEstimate = try XCTUnwrap(lowConfidenceAnalysis.estimate)
        XCTAssertLessThan(lowConfidenceEstimate.confidence, 0.55)

        let secondImage = try secondPixels.makeCGImage()
        let capturer = SequenceScrollFrameCapturer(images: try [
            firstPixels.makeCGImage(),
        ] + Array(repeating: secondImage, count: 9))
        var configuration = ScrollCaptureConfiguration(
            captureRect: CGRect(x: 0, y: 0, width: 64, height: 100),
            mode: .automatic(AutomaticScrollConfiguration()),
            captureInterval: 0.1,
            maximumFrames: 2,
            maximumDuration: 10
        )
        configuration.overlapSearch = overlapSearch
        let session = ScrollCaptureSession(
            configuration: configuration,
            capturer: capturer,
            scrollDriver: NoOpAutomaticScrollDriver()
        )

        let result = try await session.start()
        let output = try ScrollPixelBuffer(cgImage: result.image)

        XCTAssertEqual(result.stopReason, .alignmentStopped)
        XCTAssertEqual(result.capturedFrameCount, 6)
        XCTAssertEqual(result.acceptedFrameCount, 1)
        XCTAssertTrue(result.overlaps.isEmpty)
        XCTAssertEqual(output.rgbaData, firstPixels.rgbaData)
    }

    func testManualScrollSessionFailsWithoutProducingImageWhenOverlapIsUnreliable() async throws {
        let firstPixels = try makeBrightnessShiftedPixelBuffer(
            startingAtRow: 0,
            brightnessOffset: 0,
            height: 100
        )
        let secondPixels = try makeBrightnessShiftedPixelBuffer(
            startingAtRow: 60,
            brightnessOffset: 20,
            height: 100
        )
        var overlapSearch = ScrollOverlapSearchConfiguration()
        overlapSearch.maximumNormalizedDifference = 0.075
        let lowConfidenceAnalysis = try ScrollOverlapEstimator(
            configuration: overlapSearch
        ).analyze(previous: firstPixels, next: secondPixels)
        let lowConfidenceEstimate = try XCTUnwrap(lowConfidenceAnalysis.estimate)
        let capturer = SequenceScrollFrameCapturer(images: try [
            firstPixels.makeCGImage(),
            secondPixels.makeCGImage(),
        ])
        var configuration = ScrollCaptureConfiguration(
            captureRect: CGRect(x: 0, y: 0, width: 64, height: 100),
            mode: .manual,
            captureInterval: 0.1,
            maximumFrames: 2,
            maximumDuration: 10
        )
        configuration.overlapSearch = overlapSearch
        let session = ScrollCaptureSession(
            configuration: configuration,
            capturer: capturer,
            scrollDriver: NoOpAutomaticScrollDriver()
        )

        do {
            _ = try await session.start()
            XCTFail("Unreliable manual overlap must not produce an image")
        } catch let error as ScrollCaptureError {
            guard case .unreliableOverlap(let frame, let diagnostics) = error else {
                return XCTFail("Unexpected manual error: \(error)")
            }
            XCTAssertEqual(frame, 2)
            XCTAssertNil(diagnostics.failureReason)
            XCTAssertEqual(
                diagnostics.candidateOverlapPixels,
                lowConfidenceEstimate.overlapPixels
            )
            XCTAssertEqual(
                try XCTUnwrap(diagnostics.confidence),
                lowConfidenceEstimate.confidence,
                accuracy: 0.000_001
            )
        } catch {
            XCTFail("Unexpected manual error: \(error)")
        }
    }

    func testScrollCaptureRemovesFixedTopBarBeforeStitching() async throws {
        try await assertFixedBandsAreRemoved(top: 18, left: 0)
    }

    func testScrollCaptureRemovesFixedTopBarDuringShortTailMovement() async throws {
        try await assertFixedBandsAreRemoved(top: 18, left: 0, scrollDistance: 3)
    }

    func testScrollCaptureRemovesFixedLeftSidebarBeforeStitching() async throws {
        try await assertFixedBandsAreRemoved(top: 0, left: 20)
    }

    func testScrollCaptureRemovesFixedBottomBarBeforeStitching() async throws {
        try await assertFixedBandsAreRemoved(bottom: 16)
    }

    func testScrollCaptureRemovesFixedBottomBarDuringShortTailMovement() async throws {
        try await assertFixedBandsAreRemoved(bottom: 16, scrollDistance: 3)
    }

    func testScrollCaptureRemovesFixedRightSidebarBeforeStitching() async throws {
        try await assertFixedBandsAreRemoved(right: 18)
    }

    func testScrollCaptureRemovesFixedTopAndLeftBandsBeforeStitching() async throws {
        try await assertFixedBandsAreRemoved(top: 18, left: 20)
    }

    func testScrollCaptureRemovesAllFixedEdgeBandsBeforeStitching() async throws {
        try await assertFixedBandsAreRemoved(
            top: 12,
            bottom: 14,
            left: 16,
            right: 18
        )
    }

    func testScrollCaptureDoesNotCropPureScrollingContent() async throws {
        try await assertFixedBandsAreRemoved(top: 0, left: 0)
    }

    func testScrollCaptureContinuesWhenInternalFixedOverlayStaysInDiscardedOverlap() async throws {
        let width = 96
        let height = 120
        let scrollDistance = 48
        let overlay = CGRect(x: 28, y: 24, width: 40, height: 26)
        let first = try makeSyntheticScrollFrame(
            startingAtRow: 0,
            width: width,
            height: height,
            internalFixedOverlay: overlay
        )
        let second = try makeSyntheticScrollFrame(
            startingAtRow: scrollDistance,
            width: width,
            height: height,
            internalFixedOverlay: overlay
        )

        let detection = try ScrollMovingRegionDetector().detect(
            previous: first,
            next: second,
            overlapPixels: height - scrollDistance
        )
        guard case .safe(let region) = detection else {
            return XCTFail("A compact overlay inside discarded overlap must remain safe")
        }
        XCTAssertEqual(region.cropRect, .full(width: width, height: height))
        XCTAssertFalse(region.fixedOverlayRects.isEmpty)

        let capturer = SequenceScrollFrameCapturer(images: try [first, second].map {
            try $0.makeCGImage()
        })
        let driver = RecordingAutomaticScrollDriver()
        let session = ScrollCaptureSession(
            configuration: ScrollCaptureConfiguration(
                captureRect: CGRect(x: 0, y: 0, width: width, height: height),
                mode: .automatic(AutomaticScrollConfiguration(
                    amount: Int32(scrollDistance)
                )),
                captureInterval: 0.1,
                maximumFrames: 2,
                maximumDuration: 10
            ),
            capturer: capturer,
            scrollDriver: driver
        )

        let result = try await session.start()
        let scrollCalls = await driver.calls
        XCTAssertEqual(result.stopReason, .maximumFrames)
        XCTAssertEqual(result.acceptedFrameCount, 2)
        XCTAssertEqual(result.overlaps.map(\.newContentPixels), [scrollDistance])
        XCTAssertEqual(result.image.height, height + scrollDistance)
        XCTAssertEqual(scrollCalls.map(\.amount), [Int32(scrollDistance)])
    }

    func testAutomaticScrollRepairsRepeatedBottomFloatingControl() async throws {
        let width = 120
        let height = 160
        let scrollDistance = 48
        let overlay = CGRect(x: 38, y: 122, width: 44, height: 26)
        let frames = try [0, scrollDistance, scrollDistance * 2].map { startRow in
            try makeSyntheticScrollFrame(
                startingAtRow: startRow,
                width: width,
                height: height,
                internalFixedOverlay: overlay
            )
        }
        let capturer = SequenceScrollFrameCapturer(images: try frames.map {
            try $0.makeCGImage()
        })
        guard case .safe(let detectedRegion) = try ScrollMovingRegionDetector().detect(
            previous: frames[0],
            next: frames[1],
            overlapPixels: height - scrollDistance
        ) else {
            return XCTFail("A compact bottom floating control must remain recoverable")
        }
        XCTAssertFalse(detectedRegion.fixedOverlayRects.isEmpty)
        let driver = RecordingAutomaticScrollDriver()
        let session = ScrollCaptureSession(
            configuration: ScrollCaptureConfiguration(
                captureRect: CGRect(x: 0, y: 0, width: width, height: height),
                mode: .automatic(AutomaticScrollConfiguration(
                    amount: Int32(scrollDistance)
                )),
                captureInterval: 0.1,
                maximumFrames: frames.count,
                maximumDuration: 10
            ),
            capturer: capturer,
            scrollDriver: driver
        )

        let result = try await session.start()
        let output = try ScrollPixelBuffer(cgImage: result.image)
        let clean = try makePixelBuffer(
            startingAtRow: 0,
            width: width,
            height: height + scrollDistance * 2
        )
        let finalOverlayStart = scrollDistance * 2 + Int(overlay.minY)
        let repairedPrefixRect = ScrollPixelRect(
            x: 0,
            y: 0,
            width: width,
            height: finalOverlayStart
        )
        let scrollCalls = await driver.calls

        XCTAssertEqual(result.stopReason, .maximumFrames)
        XCTAssertEqual(result.acceptedFrameCount, frames.count)
        XCTAssertEqual(scrollCalls.map(\.amount), [
            Int32(scrollDistance),
            Int32(scrollDistance)
        ])
        let actualPrefix = try output.cropped(to: repairedPrefixRect).rgbaData
        let expectedPrefix = try clean.cropped(to: repairedPrefixRect).rgbaData
        if actualPrefix != expectedPrefix {
            let mismatch = zip(actualPrefix, expectedPrefix).enumerated().first {
                $0.element.0 != $0.element.1
            }
            let byteOffset = try XCTUnwrap(mismatch?.offset)
            let pixelOffset = byteOffset / 4
            XCTFail(
                "Earlier floating controls must be repaired; first mismatch at "
                    + "x=\(pixelOffset % width), y=\(pixelOffset / width), channel=\(byteOffset % 4)"
            )
        }
    }

    func testAutomaticScrollRepairsMultipleSeparatedFloatingControls() async throws {
        let width = 160
        let height = 160
        let scrollDistance = 48
        let leftOverlay = CGRect(x: 18, y: 122, width: 36, height: 26)
        let rightOverlay = CGRect(x: 106, y: 122, width: 36, height: 26)
        let frames = try [0, scrollDistance, scrollDistance * 2].map { startRow in
            try makeSyntheticScrollFrame(
                startingAtRow: startRow,
                width: width,
                height: height,
                internalFixedOverlay: leftOverlay,
                additionalFixedOverlays: [rightOverlay]
            )
        }
        guard case .safe(let detectedRegion) = try ScrollMovingRegionDetector().detect(
            previous: frames[0],
            next: frames[1],
            overlapPixels: height - scrollDistance
        ) else {
            return XCTFail("Separated compact floating controls must be recovered independently")
        }
        XCTAssertEqual(detectedRegion.fixedOverlayRects.count, 2)

        let capturer = SequenceScrollFrameCapturer(images: try frames.map {
            try $0.makeCGImage()
        })
        let driver = RecordingAutomaticScrollDriver()
        let session = ScrollCaptureSession(
            configuration: ScrollCaptureConfiguration(
                captureRect: CGRect(x: 0, y: 0, width: width, height: height),
                mode: .automatic(AutomaticScrollConfiguration(
                    amount: Int32(scrollDistance)
                )),
                captureInterval: 0.1,
                maximumFrames: frames.count,
                maximumDuration: 10
            ),
            capturer: capturer,
            scrollDriver: driver
        )

        let result = try await session.start()
        let output = try ScrollPixelBuffer(cgImage: result.image)
        let clean = try makePixelBuffer(
            startingAtRow: 0,
            width: width,
            height: height + scrollDistance * 2
        )
        let finalOverlayStart = scrollDistance * 2 + Int(leftOverlay.minY)
        let prefix = ScrollPixelRect(
            x: 0,
            y: 0,
            width: width,
            height: finalOverlayStart
        )
        let scrollCalls = await driver.calls

        XCTAssertEqual(result.acceptedFrameCount, frames.count)
        XCTAssertEqual(scrollCalls.map(\.amount), [
            Int32(scrollDistance),
            Int32(scrollDistance)
        ])
        XCTAssertEqual(
            try output.cropped(to: prefix).rgbaData,
            try clean.cropped(to: prefix).rgbaData
        )
    }

    func testScrollCaptureFailsClosedForInternalOverlayOutsideOverlapRows() async throws {
        let width = 96
        let height = 140
        let scrollDistance = 98
        let overlay = CGRect(x: 22, y: 55, width: 52, height: 30)
        let frames = try [
            makeSyntheticScrollFrame(
                startingAtRow: 0,
                width: width,
                height: height,
                internalFixedOverlay: overlay
            ),
            makeSyntheticScrollFrame(
                startingAtRow: scrollDistance,
                width: width,
                height: height,
                internalFixedOverlay: overlay
            )
        ]

        await assertScrollCaptureFailsClosed(frames: frames, expectedFrame: 2)
    }

    func testScrollCaptureFailsClosedForLargeFixedPanel() async throws {
        let width = 160
        let height = 160
        let scrollDistance = 48
        let largePanel = CGRect(x: 30, y: 96, width: 100, height: 56)
        let frames = try [0, scrollDistance].map { startRow in
            try makeSyntheticScrollFrame(
                startingAtRow: startRow,
                width: width,
                height: height,
                internalFixedOverlay: largePanel
            )
        }

        await assertScrollCaptureFailsClosed(frames: frames, expectedFrame: 2)
    }

    func testLargeMovingRegionDetectorCompletesFullPath() throws {
        let width = 2_000
        let height = 1_600
        let displacement = 900
        let first = try makeSyntheticScrollFrame(
            startingAtRow: 0,
            width: width,
            height: height
        )
        let second = try makeSyntheticScrollFrame(
            startingAtRow: displacement,
            width: width,
            height: height
        )
        let detection = try ScrollMovingRegionDetector().detect(
            previous: first,
            next: second,
            overlapPixels: height - displacement
        )

        XCTAssertEqual(
            detection,
            .safe(ScrollMovingRegion(
                cropRect: .full(width: width, height: height),
                removedTopPixels: 0,
                removedBottomPixels: 0,
                removedLeftPixels: 0,
                removedRightPixels: 0
            ))
        )
    }

    func testScrollCaptureFailsClosedWhenMovingRegionDriftsBetweenFrames() async throws {
        let width = 96
        let height = 120
        let scrollDistance = 42
        let frames = try [
            makeSyntheticScrollFrame(
                startingAtRow: 0,
                width: width,
                height: height,
                fixedTop: 16,
                fixedLeft: 14
            ),
            makeSyntheticScrollFrame(
                startingAtRow: scrollDistance,
                width: width,
                height: height,
                fixedTop: 16,
                fixedLeft: 14
            ),
            makeSyntheticScrollFrame(
                startingAtRow: scrollDistance * 2,
                width: width,
                height: height,
                fixedTop: 15,
                fixedLeft: 14
            )
        ]

        await assertScrollCaptureFailsClosed(frames: frames, expectedFrame: 3)
    }

    func testScrollCaptureFailsClosedWhenStickyHeaderAppearsAfterSecondFrame() async throws {
        let width = 160
        let height = 180
        let scrollDistance = 60
        var documentRows: [[(UInt8, UInt8, UInt8)]] = []
        for globalY in 0 ..< (height + scrollDistance * 3) {
            var row: [(UInt8, UInt8, UInt8)] = []
            for x in 0 ..< width {
                let red = UInt8((globalY * 17 + x * 13) % 251)
                let green = UInt8((globalY * 29 + x * 7 + x * globalY) % 253)
                let blue = UInt8((globalY * 5 + x * 31) % 247)
                row.append((red, green, blue))
            }
            documentRows.append(row)
        }
        let first = try makeFrame(documentRows: documentRows, startingAtRow: 0, height: height)
        let second = try makeFrame(
            documentRows: documentRows,
            startingAtRow: scrollDistance,
            height: height
        )
        let lateSticky = try makeFrame(
            documentRows: documentRows,
            startingAtRow: scrollDistance * 2,
            height: height,
            fixedTopRowsFrom: 0 ..< 22,
            fixedTopSourceStartRow: scrollDistance
        )

        // The session retries a rejected logical frame twice at the same scroll
        // position. Supply the same stable sticky candidate for both retries so
        // the final error remains the frame-3 moving-region diagnosis.
        await assertScrollCaptureFailsClosed(
            frames: [first, second, lateSticky, lateSticky, lateSticky],
            expectedFrame: 3
        )
    }

    private func makeFrame(
        documentRows: [[(UInt8, UInt8, UInt8)]],
        startingAtRow: Int,
        height: Int,
        fixedTopRowsFrom: Range<Int>? = nil,
        fixedTopSourceStartRow: Int = 0
    ) throws -> ScrollPixelBuffer {
        let width = documentRows[0].count
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        for y in 0 ..< height {
            let sourceRow: Int
            if let fixedTopRowsFrom, fixedTopRowsFrom.contains(y) {
                sourceRow = fixedTopSourceStartRow + y
            } else {
                sourceRow = startingAtRow + y
            }
            for x in 0 ..< width {
                let pixel = documentRows[sourceRow][x]
                let offset = (y * width + x) * 4
                bytes[offset] = pixel.0
                bytes[offset + 1] = pixel.1
                bytes[offset + 2] = pixel.2
                bytes[offset + 3] = 255
            }
        }
        return try ScrollPixelBuffer(width: width, height: height, rgbaData: Data(bytes))
    }

    func testScrollCaptureSupportsSparseDocumentOverFixedSmoothGradient() async throws {
        let width = 320
        let height = 240
        let displacement = 84
        let expectedOverlap = height - displacement
        let frames = try [0, displacement, displacement * 2].map {
            try makeFixedGradientSparseDocumentFrame(
                startingAtRow: $0,
                width: width,
                height: height
            )
        }

        let analysis = try ScrollOverlapEstimator().analyze(
            previous: frames[0],
            next: frames[1]
        )
        let estimate = try XCTUnwrap(analysis.estimate)
        XCTAssertEqual(estimate.overlapPixels, expectedOverlap)
        XCTAssertGreaterThanOrEqual(estimate.confidence, 0.55)

        XCTAssertEqual(
            try ScrollMovingRegionDetector().detect(
                previous: frames[0],
                next: frames[1],
                overlapPixels: expectedOverlap
            ),
            .safe(ScrollMovingRegion(
                cropRect: .full(width: width, height: height),
                removedTopPixels: 0,
                removedBottomPixels: 0,
                removedLeftPixels: 0,
                removedRightPixels: 0
            ))
        )

        let capturer = SequenceScrollFrameCapturer(
            images: try frames.map { try $0.makeCGImage() }
        )
        let driver = RecordingAutomaticScrollDriver()
        let session = ScrollCaptureSession(
            configuration: ScrollCaptureConfiguration(
                captureRect: CGRect(x: 0, y: 0, width: width, height: height),
                mode: .manual,
                captureInterval: 0.1,
                maximumFrames: frames.count,
                maximumDuration: 10
            ),
            capturer: capturer,
            scrollDriver: driver
        )

        let result = try await session.start()
        let scrollCalls = await driver.calls

        XCTAssertEqual(result.stopReason, .maximumFrames)
        XCTAssertEqual(result.acceptedFrameCount, 3)
        XCTAssertEqual(result.overlaps.map(\.overlapPixels), [
            expectedOverlap,
            expectedOverlap
        ])
        XCTAssertTrue(scrollCalls.isEmpty, "Manual capture must never invoke the scroll driver")
    }

    func testFixedSmoothGradientDoesNotHideHighTextureInternalOverlay() async throws {
        let width = 320
        let height = 240
        let displacement = 84
        let overlay = CGRect(x: 96, y: 72, width: 128, height: 54)
        let frames = try [0, displacement].map {
            try makeFixedGradientSparseDocumentFrame(
                startingAtRow: $0,
                width: width,
                height: height,
                internalFixedOverlay: overlay
            )
        }

        do {
            _ = try await captureSyntheticScrollFrames(frames)
            XCTFail("A high-texture fixed overlay must never produce a stitched result")
        } catch let error as ScrollCaptureError {
            switch error {
            case .unreliableScrollRegion(frame: 2),
                 .unreliableOverlap(frame: 2, diagnostics: _):
                break
            default:
                XCTFail("Unexpected fail-closed error: \(error)")
            }
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testOverlapEstimatorFindsExactSharedRows() throws {
        let first = try makePixelBuffer(startingAtRow: 0, height: 100)
        let second = try makePixelBuffer(startingAtRow: 60, height: 100)

        let estimate = try XCTUnwrap(
            ScrollOverlapEstimator().estimate(previous: first, next: second)
        )

        XCTAssertEqual(estimate.overlapPixels, 40)
        XCTAssertEqual(estimate.newContentPixels, 60)
        XCTAssertFalse(estimate.usedFallback)
        XCTAssertEqual(
            try XCTUnwrap(estimate.normalizedDifference),
            0,
            accuracy: 0.000_001
        )
    }

    func testOverlapEstimatorFindsExactThreePercentHighTextureMovement() throws {
        let width = 96
        let height = 200
        let displacement = 6
        let first = try makePixelBuffer(startingAtRow: 0, width: width, height: height)
        let second = try makePixelBuffer(
            startingAtRow: displacement,
            width: width,
            height: height
        )

        let analysis = try ScrollOverlapEstimator().analyze(
            previous: first,
            next: second
        )
        let estimate = try XCTUnwrap(analysis.estimate)

        XCTAssertNil(analysis.diagnostics.failureReason)
        XCTAssertEqual(estimate.overlapPixels, height - displacement)
        XCTAssertEqual(estimate.newContentPixels, displacement)
        XCTAssertEqual(try XCTUnwrap(estimate.normalizedDifference), 0, accuracy: 0.000_001)
        XCTAssertGreaterThanOrEqual(estimate.confidence, 0.55)
    }

    func testOverlapEstimatorRefinesExactHighResolutionOverlapOutsideOldCoarseGrid() throws {
        let width = 2_000
        let height = 1_600
        let expectedOverlap = 703
        let displacement = height - expectedOverlap
        let first = try makePixelBuffer(startingAtRow: 0, width: width, height: height)
        let second = try makePixelBuffer(
            startingAtRow: displacement,
            width: width,
            height: height
        )
        let configuration = ScrollOverlapSearchConfiguration()
        let minimumOverlap = Int(
            (Double(height) * configuration.minimumOverlapRatio).rounded()
        )
        let maximumOverlap = Int(
            (Double(height) * configuration.maximumOverlapRatio).rounded()
        )
        let oldCoarseStep = max(
            1,
            (maximumOverlap - minimumOverlap + configuration.maximumCoarseCandidates - 1)
                / configuration.maximumCoarseCandidates
        )
        XCTAssertNotEqual(
            (expectedOverlap - minimumOverlap) % oldCoarseStep,
            0,
            "The fixture must exercise a true overlap skipped by the old coarse grid"
        )

        let analysis = try ScrollOverlapEstimator(configuration: configuration).analyze(
            previous: first,
            next: second
        )
        let estimate = try XCTUnwrap(analysis.estimate)

        XCTAssertNil(analysis.diagnostics.failureReason)
        XCTAssertEqual(estimate.overlapPixels, expectedOverlap)
        XCTAssertEqual(estimate.newContentPixels, displacement)
        XCTAssertEqual(try XCTUnwrap(estimate.normalizedDifference), 0, accuracy: 0.000_001)
    }

    func testOverlapEstimatorFindsSparseTexturedMatchWithoutPromotingFlatCandidates() throws {
        let width = 320
        let height = 240
        let displacement = 84
        let expectedOverlap = height - displacement
        let first = try makeSparseTextPixelBuffer(
            startingAtRow: 0,
            width: width,
            height: height
        )
        let second = try makeSparseTextPixelBuffer(
            startingAtRow: displacement,
            width: width,
            height: height
        )
        var configuration = ScrollOverlapSearchConfiguration()
        configuration.maximumCoarseCandidates = 24
        configuration.refinementCandidateCount = 8
        let minimumOverlap = Int(
            (Double(height) * configuration.minimumOverlapRatio).rounded()
        )
        let maximumOverlap = Int(
            (Double(height) * configuration.maximumOverlapRatio).rounded()
        )
        let coarseStep = max(
            1,
            (maximumOverlap - minimumOverlap + configuration.maximumCoarseCandidates - 1)
                / configuration.maximumCoarseCandidates
        )
        XCTAssertNotEqual((expectedOverlap - minimumOverlap) % coarseStep, 0)

        let analysis = try ScrollOverlapEstimator(configuration: configuration).analyze(
            previous: first,
            next: second
        )
        let estimate = try XCTUnwrap(analysis.estimate)

        XCTAssertNil(analysis.diagnostics.failureReason)
        XCTAssertEqual(estimate.overlapPixels, expectedOverlap)
        XCTAssertGreaterThan(try XCTUnwrap(analysis.diagnostics.texture), 0)
    }

    func testOverlapEstimatorReportsInsufficientTextureForPureColorFrames() throws {
        let first = try makeSolidPixelBuffer(width: 128, height: 200, value: 240)
        let second = try makeSolidPixelBuffer(width: 128, height: 200, value: 240)

        let analysis = try ScrollOverlapEstimator().analyze(previous: first, next: second)

        XCTAssertNil(analysis.estimate)
        XCTAssertEqual(analysis.diagnostics.failureReason, .insufficientTexture)
        XCTAssertEqual(analysis.diagnostics.texture, 0)
        XCTAssertNotNil(analysis.diagnostics.candidateOverlapPixels)
        XCTAssertGreaterThan(analysis.diagnostics.evaluatedCandidateCount, 0)
        XCTAssertTrue(analysis.diagnostics.localizedDescription.contains("选区纹理不足"))
    }

    func testOverlapEstimatorReportsAmbiguousForRepeatingTexture() throws {
        let first = try makeRepeatingTexturePixelBuffer(
            startingAtRow: 0,
            width: 128,
            height: 200,
            period: 16
        )
        let second = try makeRepeatingTexturePixelBuffer(
            startingAtRow: 64,
            width: 128,
            height: 200,
            period: 16
        )

        let analysis = try ScrollOverlapEstimator().analyze(previous: first, next: second)

        XCTAssertNil(analysis.estimate)
        XCTAssertEqual(analysis.diagnostics.failureReason, .ambiguous)
        XCTAssertNotNil(analysis.diagnostics.candidateOverlapPixels)
        XCTAssertEqual(analysis.diagnostics.normalizedDifference, 0)
        XCTAssertGreaterThan(try XCTUnwrap(analysis.diagnostics.texture), 0)
        XCTAssertTrue(analysis.diagnostics.localizedDescription.contains("多个相似"))
    }

    func testVerticalStitchProducesExactContinuousPixels() throws {
        let first = try makePixelBuffer(startingAtRow: 0, height: 100)
        let second = try makePixelBuffer(startingAtRow: 60, height: 100)
        let expected = try makePixelBuffer(startingAtRow: 0, height: 160)

        let result = try VerticalImageStitcher().stitch(
            pixelBuffers: [first, second],
            overlaps: [40]
        )

        XCTAssertEqual(result.width, expected.width)
        XCTAssertEqual(result.height, expected.height)
        XCTAssertEqual(result.rgbaData, expected.rgbaData)
    }

    @MainActor
    func testPinnedImageRotationPreservesRetinaPixelCount() throws {
        let bitmap = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: 200,
            pixelsHigh: 100,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ))
        bitmap.size = NSSize(width: 100, height: 50)
        let image = NSImage(size: bitmap.size)
        image.addRepresentation(bitmap)

        let rotated = PEEKPinImageRenderer.rotated(image, quarterTurns: 1)
        let representation = try XCTUnwrap(rotated.representations.max {
            $0.pixelsWide * $0.pixelsHigh < $1.pixelsWide * $1.pixelsHigh
        })

        XCTAssertEqual(rotated.size, NSSize(width: 50, height: 100))
        XCTAssertEqual(representation.pixelsWide, 100)
        XCTAssertEqual(representation.pixelsHigh, 200)
    }

    private func makePixelBuffer(
        startingAtRow startRow: Int,
        width: Int = 64,
        height: Int
    ) throws -> ScrollPixelBuffer {
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        for localY in 0 ..< height {
            let globalY = startRow + localY
            for x in 0 ..< width {
                let offset = (localY * width + x) * 4
                bytes[offset] = UInt8((globalY * 17 + x * 13) % 251)
                bytes[offset + 1] = UInt8((globalY * 29 + x * 7 + x * globalY) % 253)
                bytes[offset + 2] = UInt8((globalY * 5 + x * 31) % 247)
                bytes[offset + 3] = 255
            }
        }
        return try ScrollPixelBuffer(
            width: width,
            height: height,
            rgbaData: Data(bytes)
        )
    }

    private func makeBrightnessShiftedPixelBuffer(
        startingAtRow startRow: Int,
        brightnessOffset: Int,
        width: Int = 64,
        height: Int
    ) throws -> ScrollPixelBuffer {
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        for localY in 0 ..< height {
            let globalY = startRow + localY
            for x in 0 ..< width {
                let offset = (localY * width + x) * 4
                bytes[offset] = UInt8(40 + (globalY * 17 + x * 13) % 120 + brightnessOffset)
                bytes[offset + 1] = UInt8(
                    40 + (globalY * 29 + x * 7 + x * globalY) % 120 + brightnessOffset
                )
                bytes[offset + 2] = UInt8(40 + (globalY * 5 + x * 31) % 120 + brightnessOffset)
                bytes[offset + 3] = 255
            }
        }
        return try ScrollPixelBuffer(
            width: width,
            height: height,
            rgbaData: Data(bytes)
        )
    }

    private func makeSolidPixelBuffer(
        width: Int,
        height: Int,
        value: UInt8
    ) throws -> ScrollPixelBuffer {
        var bytes = [UInt8](repeating: value, count: width * height * 4)
        for pixel in 0 ..< width * height {
            bytes[pixel * 4 + 3] = 255
        }
        return try ScrollPixelBuffer(
            width: width,
            height: height,
            rgbaData: Data(bytes)
        )
    }

    /// Mostly blank page content with sparse, non-repeating text-like rows.
    /// It mirrors pages whose background occupies most sampled pixels while
    /// still providing enough real glyph edges for an exact overlap match.
    private func makeSparseTextPixelBuffer(
        startingAtRow startRow: Int,
        width: Int,
        height: Int
    ) throws -> ScrollPixelBuffer {
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        for localY in 0 ..< height {
            let globalY = startRow + localY
            let paragraph = globalY / 47
            let rowInParagraph = globalY % 47
            let isTextRow = (7 ..< 17).contains(rowInParagraph)
            let variableWidth = max(1, width - 100)
            let lineEnd = min(width - 20, 70 + (paragraph * 43) % variableWidth)

            for x in 0 ..< width {
                let offset = (localY * width + x) * 4
                let isGlyph = isTextRow
                    && x >= 20
                    && x < lineEnd
                    && (x + paragraph * 11 + rowInParagraph * 3) % 19 < 9
                if isGlyph {
                    let shade = UInt8(
                        28 + (paragraph * 17 + rowInParagraph * 5 + x / 19 * 3) % 72
                    )
                    bytes[offset] = shade
                    bytes[offset + 1] = min(255, shade + 4)
                    bytes[offset + 2] = min(255, shade + 9)
                } else {
                    bytes[offset] = 244
                    bytes[offset + 1] = 246
                    bytes[offset + 2] = 249
                }
                bytes[offset + 3] = 255
            }
        }
        return try ScrollPixelBuffer(
            width: width,
            height: height,
            rgbaData: Data(bytes)
        )
    }

    /// Models the end of a mostly blank document: a normal full-page scroll is
    /// followed by only three pixels of movement that reveal the final sparse
    /// text row. The remaining low-contrast texture is deliberately sufficient
    /// for exact overlap, while the whole-frame difference stays below the
    /// duplicate threshold used by the session.
    private func makeSparseTailDocumentPixelBuffer(
        startingAtRow startRow: Int,
        width: Int,
        height: Int
    ) throws -> ScrollPixelBuffer {
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        for localY in 0 ..< height {
            let globalY = startRow + localY
            for x in 0 ..< width {
                let offset = (localY * width + x) * 4
                if globalY < 240 {
                    let shade = UInt8(188 + (globalY * 7 + x * 11) % 25)
                    bytes[offset] = shade
                    bytes[offset + 1] = min(255, shade + 3)
                    bytes[offset + 2] = min(255, shade + 7)
                } else if (457 ..< 463).contains(globalY),
                          x >= 88,
                          x < width - 108,
                          (x + globalY * 3) % 17 < 6 {
                    bytes[offset] = 72
                    bytes[offset + 1] = 77
                    bytes[offset + 2] = 85
                } else {
                    bytes[offset] = 246
                    bytes[offset + 1] = 247
                    bytes[offset + 2] = 249
                }
                bytes[offset + 3] = 255
            }
        }
        return try ScrollPixelBuffer(
            width: width,
            height: height,
            rgbaData: Data(bytes)
        )
    }

    private func makeRepeatingTexturePixelBuffer(
        startingAtRow startRow: Int,
        width: Int,
        height: Int,
        period: Int
    ) throws -> ScrollPixelBuffer {
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        for localY in 0 ..< height {
            let phase = (startRow + localY) % period
            for x in 0 ..< width {
                let offset = (localY * width + x) * 4
                let isDark = ((x / 4 + phase) % 4) < 2
                let value = UInt8(isDark ? 35 + phase : 220 - phase)
                bytes[offset] = value
                bytes[offset + 1] = UInt8(isDark ? 45 + phase : 225 - phase)
                bytes[offset + 2] = UInt8(isDark ? 55 + phase : 230 - phase)
                bytes[offset + 3] = 255
            }
        }
        return try ScrollPixelBuffer(
            width: width,
            height: height,
            rgbaData: Data(bytes)
        )
    }

    /// Changes only a viewport-local rectangle, modelling a spinner, video, or
    /// animated banner while the underlying document remains stationary.
    private func makeLocalizedAnimationVariant(
        of source: ScrollPixelBuffer,
        rect: ScrollPixelRect,
        phase: Int
    ) throws -> ScrollPixelBuffer {
        var bytes = [UInt8](source.rgbaData)
        let minX = max(0, rect.x)
        let maxX = min(source.width, rect.maxX)
        let minY = max(0, rect.y)
        let maxY = min(source.height, rect.maxY)

        for y in minY ..< maxY {
            for x in minX ..< maxX {
                let offset = y * source.bytesPerRow + x * 4
                bytes[offset] = UInt8((x * 31 + y * 17 + phase * 67) % 251)
                bytes[offset + 1] = UInt8((x * 11 + y * 29 + phase * 43) % 253)
                bytes[offset + 2] = UInt8((x * 23 + y * 7 + phase * 89) % 247)
                bytes[offset + 3] = 255
            }
        }

        return try ScrollPixelBuffer(
            width: source.width,
            height: source.height,
            rgbaData: Data(bytes)
        )
    }

    private func assertFixedBandsAreRemoved(
        top: Int = 0,
        bottom: Int = 0,
        left: Int = 0,
        right: Int = 0,
        scrollDistance: Int = 48,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        let width = 96
        let height = 120
        let contentWidth = width - left - right
        let contentHeight = height - top - bottom
        let frames = try [
            makeSyntheticScrollFrame(
                startingAtRow: 0,
                width: width,
                height: height,
                fixedTop: top,
                fixedBottom: bottom,
                fixedLeft: left,
                fixedRight: right
            ),
            makeSyntheticScrollFrame(
                startingAtRow: scrollDistance,
                width: width,
                height: height,
                fixedTop: top,
                fixedBottom: bottom,
                fixedLeft: left,
                fixedRight: right
            ),
            makeSyntheticScrollFrame(
                startingAtRow: scrollDistance * 2,
                width: width,
                height: height,
                fixedTop: top,
                fixedBottom: bottom,
                fixedLeft: left,
                fixedRight: right
            )
        ]
        let result = try await captureSyntheticScrollFrames(frames)
        let actual = try ScrollPixelBuffer(cgImage: result.image)
        let expected = try makePixelBuffer(
            startingAtRow: 0,
            width: contentWidth,
            height: contentHeight + scrollDistance * 2
        )

        XCTAssertEqual(actual.width, expected.width, file: file, line: line)
        XCTAssertEqual(actual.height, expected.height, file: file, line: line)
        XCTAssertEqual(actual.rgbaData, expected.rgbaData, file: file, line: line)
        XCTAssertEqual(result.acceptedFrameCount, 3, file: file, line: line)
        XCTAssertEqual(result.overlaps.count, 2, file: file, line: line)
        XCTAssertTrue(
            result.overlaps.allSatisfy { $0.overlapPixels == contentHeight - scrollDistance },
            file: file,
            line: line
        )
    }

    private func assertScrollCaptureFailsClosed(
        frames: [ScrollPixelBuffer],
        expectedFrame: Int,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        do {
            _ = try await captureSyntheticScrollFrames(frames)
            XCTFail("Unsafe moving region must not produce a stitched image", file: file, line: line)
        } catch let failure as ScrollCapturePartialFailure {
            XCTAssertEqual(
                failure.underlying,
                .unreliableScrollRegion(frame: expectedFrame),
                file: file,
                line: line
            )
            XCTAssertEqual(
                failure.partialResult.acceptedFrameCount,
                expectedFrame - 1,
                file: file,
                line: line
            )
        } catch let error as ScrollCaptureError {
            XCTAssertEqual(
                error,
                .unreliableScrollRegion(frame: expectedFrame),
                file: file,
                line: line
            )
        } catch {
            XCTFail("Unexpected error: \(error)", file: file, line: line)
        }
    }

    private func captureSyntheticScrollFrames(
        _ frames: [ScrollPixelBuffer]
    ) async throws -> ScrollCaptureResult {
        let images = try frames.map { try $0.makeCGImage() }
        let capturer = SequenceScrollFrameCapturer(images: images)
        let session = ScrollCaptureSession(
            configuration: ScrollCaptureConfiguration(
                captureRect: CGRect(
                    x: 0,
                    y: 0,
                    width: frames[0].width,
                    height: frames[0].height
                ),
                mode: .manual,
                captureInterval: 0.1,
                maximumFrames: frames.count,
                maximumDuration: 10
            ),
            capturer: capturer,
            scrollDriver: NoOpAutomaticScrollDriver()
        )
        return try await session.start()
    }

    private func makeSyntheticScrollFrame(
        startingAtRow startRow: Int,
        width: Int,
        height: Int,
        fixedTop: Int = 0,
        fixedBottom: Int = 0,
        fixedLeft: Int = 0,
        fixedRight: Int = 0,
        internalFixedOverlay: CGRect? = nil,
        additionalFixedOverlays: [CGRect] = [],
        overlayPatternStartRow: Int? = nil
    ) throws -> ScrollPixelBuffer {
        let contentWidth = width - fixedLeft - fixedRight
        let contentHeight = height - fixedTop - fixedBottom
        let content = try makePixelBuffer(
            startingAtRow: startRow,
            width: contentWidth,
            height: contentHeight
        )
        var bytes = [UInt8](repeating: 0, count: width * height * 4)

        for y in 0 ..< height {
            for x in 0 ..< width {
                let destinationOffset = (y * width + x) * 4
                if y >= fixedTop,
                   y < height - fixedBottom,
                   x >= fixedLeft,
                   x < width - fixedRight {
                    let sourceOffset = ((y - fixedTop) * contentWidth + (x - fixedLeft)) * 4
                    bytes[destinationOffset] = content.rgbaData[sourceOffset]
                    bytes[destinationOffset + 1] = content.rgbaData[sourceOffset + 1]
                    bytes[destinationOffset + 2] = content.rgbaData[sourceOffset + 2]
                    bytes[destinationOffset + 3] = content.rgbaData[sourceOffset + 3]
                } else {
                    bytes[destinationOffset] = UInt8((x * 11 + y * 3 + 37) % 251)
                    bytes[destinationOffset + 1] = UInt8((x * 5 + y * 17 + 71) % 253)
                    bytes[destinationOffset + 2] = UInt8((x * 23 + y * 7 + 19) % 247)
                    bytes[destinationOffset + 3] = 255
                }
            }
        }

        let fixedOverlays = [internalFixedOverlay].compactMap { $0 }
            + additionalFixedOverlays
        for overlayValue in fixedOverlays {
            let overlay = overlayValue.integral
            let minX = max(0, Int(overlay.minX))
            let maxX = min(width, Int(overlay.maxX))
            let minY = max(0, Int(overlay.minY))
            let maxY = min(height, Int(overlay.maxY))
            for y in minY ..< maxY {
                for x in minX ..< maxX {
                    let offset = (y * width + x) * 4
                    if let overlayPatternStartRow {
                        let globalY = overlayPatternStartRow + y
                        bytes[offset] = UInt8((globalY * 17 + x * 13) % 251)
                        bytes[offset + 1] = UInt8(
                            (globalY * 29 + x * 7 + x * globalY) % 253
                        )
                        bytes[offset + 2] = UInt8((globalY * 5 + x * 31) % 247)
                        bytes[offset + 3] = 255
                    } else {
                        bytes[offset] = UInt8((x * 19 + y * 7 + 101) % 251)
                        bytes[offset + 1] = UInt8((x * 3 + y * 29 + 53) % 253)
                        bytes[offset + 2] = UInt8((x * 31 + y * 5 + 13) % 247)
                        bytes[offset + 3] = 255
                    }
                }
            }
        }

        return try ScrollPixelBuffer(
            width: width,
            height: height,
            rgbaData: Data(bytes)
        )
    }

    /// A browser-like composition where the background is fixed in viewport
    /// coordinates while sparse text belongs to document coordinates. This is
    /// deliberately hostile to whole-frame matching: most pixels prefer the
    /// same screen position, but glyph edges identify the true scroll offset.
    private func makeFixedGradientSparseDocumentFrame(
        startingAtRow startRow: Int,
        width: Int,
        height: Int,
        internalFixedOverlay: CGRect? = nil
    ) throws -> ScrollPixelBuffer {
        var bytes = [UInt8](repeating: 0, count: width * height * 4)

        for localY in 0 ..< height {
            let globalY = startRow + localY
            let paragraph = globalY / 53
            let rowInParagraph = globalY % 53
            let isTextRow = (9 ..< 19).contains(rowInParagraph)
            let availableLineWidth = max(1, width - 112)
            let lineEnd = min(width - 24, 88 + (paragraph * 47) % availableLineWidth)

            for x in 0 ..< width {
                let offset = (localY * width + x) * 4
                let vertical = height > 1 ? localY * 50 / (height - 1) : 0
                let horizontal = width > 1 ? x * 8 / (width - 1) : 0
                let isGlyph = isTextRow
                    && x >= 28
                    && x < lineEnd
                    && (x + paragraph * 13 + rowInParagraph * 5) % 23 < 10

                if isGlyph {
                    let shade = UInt8(25 + (paragraph * 19 + x / 23 * 7) % 70)
                    bytes[offset] = shade
                    bytes[offset + 1] = min(255, shade + 7)
                    bytes[offset + 2] = min(255, shade + 13)
                } else {
                    // Total variation is large enough to look different after a
                    // scroll, while adjacent pixels remain intentionally smooth.
                    bytes[offset] = UInt8(178 + vertical + horizontal)
                    bytes[offset + 1] = UInt8(190 + vertical * 4 / 5 + horizontal)
                    bytes[offset + 2] = UInt8(211 + vertical * 2 / 5 + horizontal)
                }
                bytes[offset + 3] = 255
            }
        }

        if let overlay = internalFixedOverlay?.integral {
            let minX = max(0, Int(overlay.minX))
            let maxX = min(width, Int(overlay.maxX))
            let minY = max(0, Int(overlay.minY))
            let maxY = min(height, Int(overlay.maxY))
            for y in minY ..< maxY {
                for x in minX ..< maxX {
                    let offset = (y * width + x) * 4
                    bytes[offset] = UInt8((x * 29 + y * 11 + 31) % 251)
                    bytes[offset + 1] = UInt8((x * 7 + y * 23 + 73) % 253)
                    bytes[offset + 2] = UInt8((x * 17 + y * 31 + 19) % 247)
                    bytes[offset + 3] = 255
                }
            }
        }

        return try ScrollPixelBuffer(
            width: width,
            height: height,
            rgbaData: Data(bytes)
        )
    }

    private func assertWindowAnchorValidationFails(
        anchor: ScrollCaptureWindowAnchor,
        selectionQuartzRect: CGRect = CGRect(x: 150, y: 150, width: 700, height: 500),
        scrollPoint: CGPoint = CGPoint(x: 500, y: 400),
        currentPID: pid_t = 7,
        frontmostPID: pid_t? = 42,
        windowSnapshots: [ScrollCaptureWindowSnapshot],
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertThrowsError(try ScrollCaptureWindowAnchorValidator.validate(
            anchor: anchor,
            selectionQuartzRect: selectionQuartzRect,
            scrollPoint: scrollPoint,
            currentPID: currentPID,
            frontmostPID: frontmostPID,
            windowSnapshots: windowSnapshots
        ), file: file, line: line) { error in
            XCTAssertEqual(
                error as? ScrollCaptureError,
                .scrollTargetChanged,
                file: file,
                line: line
            )
        }
    }

    private func makeIsolatedUserDefaults() throws -> (UserDefaults, String) {
        let suiteName = "com.shawnshoper.peekTests.hotkeys.\(UUID().uuidString)"
        let userDefaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        userDefaults.removePersistentDomain(forName: suiteName)
        return (userDefaults, suiteName)
    }

    @MainActor
    private func makeStripedPreviewDisplay(
        scale: Int,
        screenFrame: CGRect
    ) throws -> ScreenshotFrozenDisplay {
        let pixelsWide = Int(screenFrame.width) * scale
        let pixelsHigh = Int(screenFrame.height) * scale
        var bytes = [UInt8](repeating: 0, count: pixelsWide * pixelsHigh * 4)
        for y in 0 ..< pixelsHigh {
            for x in 0 ..< pixelsWide {
                let logicalColumn = x / scale
                let offset = (y * pixelsWide + x) * 4
                bytes[offset] = logicalColumn < 2 ? 255 : 0
                bytes[offset + 1] = 0
                bytes[offset + 2] = logicalColumn < 2 ? 0 : 255
                bytes[offset + 3] = 255
            }
        }
        let data = Data(bytes)
        let provider = try XCTUnwrap(CGDataProvider(data: data as CFData))
        let image = try XCTUnwrap(CGImage(
            width: pixelsWide,
            height: pixelsHigh,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: pixelsWide * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(
                rawValue: CGImageAlphaInfo.premultipliedLast.rawValue
            ),
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        ))
        return ScreenshotFrozenDisplay(
            displayID: 99,
            screenFrame: screenFrame,
            image: image
        )
    }

    @MainActor
    private func makeSolidScreenshotImage(
        _ color: NSColor,
        size: CGSize
    ) throws -> NSImage {
        let resolvedColor = color.usingColorSpace(.deviceRGB)
            ?? NSColor(deviceRed: 0, green: 0, blue: 0, alpha: 1)
        let pixelsWide = max(1, Int(size.width))
        let pixelsHigh = max(1, Int(size.height))
        let bitmap = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: pixelsWide,
            pixelsHigh: pixelsHigh,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ))
        bitmap.size = size
        for y in 0 ..< pixelsHigh {
            for x in 0 ..< pixelsWide {
                bitmap.setColor(resolvedColor, atX: x, y: y)
            }
        }
        let image = NSImage(size: size)
        image.addRepresentation(bitmap)
        return image
    }

    @MainActor
    private func renderedViewCenterColor(
        _ view: NSView,
        outputScale: Int
    ) throws -> NSColor {
        let pixelsWide = max(1, Int(view.bounds.width) * outputScale)
        let pixelsHigh = max(1, Int(view.bounds.height) * outputScale)
        let bitmap = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: pixelsWide,
            pixelsHigh: pixelsHigh,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ))
        bitmap.size = view.bounds.size
        let context = try XCTUnwrap(NSGraphicsContext(bitmapImageRep: bitmap))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        view.draw(view.bounds)
        context.flushGraphics()
        NSGraphicsContext.restoreGraphicsState()
        return try XCTUnwrap(
            bitmap.colorAt(x: pixelsWide / 2, y: pixelsHigh / 2)?
                .usingColorSpace(.deviceRGB)
        )
    }

    @MainActor
    private func makeTestPNGData() throws -> Data {
        let bitmap = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: 2,
            pixelsHigh: 2,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ))
        for y in 0..<2 {
            for x in 0..<2 {
                bitmap.setColor(
                    NSColor(deviceRed: 0.1, green: 0.7, blue: 0.35, alpha: 1),
                    atX: x,
                    y: y
                )
            }
        }
        return try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
    }
}

@MainActor
private final class RecordingCaptureIndexActivityController:
    FileSearchIndexActivityControlling {
    private(set) var beginCaptureCount = 0
    private(set) var endCaptureCount = 0

    func setSearchPanelActive(_ isActive: Bool) {}

    func beginCaptureActivity() {
        beginCaptureCount += 1
    }

    func endCaptureActivity() {
        endCaptureCount += 1
    }

    func setOCRActive(_ isActive: Bool) {}

    func setFileOperationActive(_ isActive: Bool) {}
}

private actor ScreenCaptureMetadataLoadCounter {
    private(set) var value = 0

    func increment() -> Int {
        value += 1
        return value
    }
}

private final class SynchronousInvocationCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var storedValue = 0

    var value: Int {
        lock.lock()
        defer { lock.unlock() }
        return storedValue
    }

    func increment() {
        lock.lock()
        storedValue += 1
        lock.unlock()
    }
}

private actor CountingScrollFrameCapturer: ScrollFrameCapturing {
    private(set) var captureCount = 0

    func capture(rect: CGRect) async throws -> CGImage {
        captureCount += 1
        throw ScrollCaptureError.captureFailed
    }
}

private struct PausedScrollFrameCapturer: ScrollFrameCapturing {
    let started: XCTestExpectation
    let gate: AsyncStream<Void>

    func capture(rect: CGRect) async throws -> CGImage {
        started.fulfill()
        for await _ in gate {}
        throw CancellationError()
    }
}

private actor SequenceScrollFrameCapturer: ScrollFrameCapturing {
    private let images: [CGImage]
    private(set) var captureCount = 0

    init(images: [CGImage]) {
        self.images = images
    }

    func capture(rect: CGRect) async throws -> CGImage {
        guard captureCount < images.count else {
            throw ScrollCaptureError.captureFailed
        }
        let image = images[captureCount]
        captureCount += 1
        return image
    }
}

/// Scripted viewport for render-settling tests. Each driver call advances one
/// physical position; the requested amount is recorded but intentionally does
/// not control that script. Amount-sensitive behavior uses the fixture below.
private actor CoupledScrollViewport {
    private let captureVariantsByScrollStep: [[CGImage]]
    private var currentScrollStep = 0
    private(set) var scrollCalls: [AutomaticScrollCall] = []
    private(set) var captureCountsByScrollStep: [Int]

    init(captureVariantsByScrollStep: [[CGImage]]) {
        precondition(!captureVariantsByScrollStep.isEmpty)
        precondition(captureVariantsByScrollStep.allSatisfy { !$0.isEmpty })
        self.captureVariantsByScrollStep = captureVariantsByScrollStep
        captureCountsByScrollStep = Array(
            repeating: 0,
            count: captureVariantsByScrollStep.count
        )
    }

    func capture() throws -> CGImage {
        let variants = captureVariantsByScrollStep[currentScrollStep]
        let captureIndex = captureCountsByScrollStep[currentScrollStep]
        captureCountsByScrollStep[currentScrollStep] += 1
        return variants[min(captureIndex, variants.count - 1)]
    }

    func scroll(at point: CGPoint, amount: Int32) {
        scrollCalls.append(AutomaticScrollCall(point: point, amount: amount))
        if currentScrollStep + 1 < captureVariantsByScrollStep.count {
            currentScrollStep += 1
        }
    }
}

/// Viewport whose next image is selected from the amount actually requested by
/// the driver. `maximumConsumedPerCall` models native apps that clamp a large
/// wheel request to a smaller movement.
private actor AmountCoupledScrollViewport {
    private let imagesByOffset: [Int: CGImage]
    private let maximumOffset: Int
    private let maximumConsumedPerCall: Int?
    private var offset = 0
    private(set) var scrollCalls: [AutomaticScrollCall] = []

    init(
        imagesByOffset: [Int: CGImage],
        maximumOffset: Int,
        maximumConsumedPerCall: Int? = nil
    ) {
        precondition(imagesByOffset[0] != nil)
        self.imagesByOffset = imagesByOffset
        self.maximumOffset = max(0, maximumOffset)
        self.maximumConsumedPerCall = maximumConsumedPerCall
    }

    func capture() throws -> CGImage {
        guard let image = imagesByOffset[offset] else {
            throw ScrollCaptureError.captureFailed
        }
        return image
    }

    func scroll(at point: CGPoint, amount: Int32) {
        scrollCalls.append(AutomaticScrollCall(point: point, amount: amount))
        let requested = max(0, Int(amount))
        let consumed = min(requested, maximumConsumedPerCall ?? requested)
        offset = min(maximumOffset, offset + consumed)
    }
}

private struct AmountCoupledScrollFrameCapturer: ScrollFrameCapturing {
    let viewport: AmountCoupledScrollViewport

    func capture(rect: CGRect) async throws -> CGImage {
        try await viewport.capture()
    }
}

private struct AmountCoupledAutomaticScrollDriver: AutomaticScrollDriving {
    let viewport: AmountCoupledScrollViewport
    let hasAccessibilityPermission = true

    func scroll(at globalPoint: CGPoint, amount: Int32) async throws {
        await viewport.scroll(at: globalPoint, amount: amount)
    }
}

private struct CoupledScrollFrameCapturer: ScrollFrameCapturing {
    let viewport: CoupledScrollViewport

    func capture(rect: CGRect) async throws -> CGImage {
        try await viewport.capture()
    }
}

private struct CoupledAutomaticScrollDriver: AutomaticScrollDriving {
    let viewport: CoupledScrollViewport
    let hasAccessibilityPermission = true

    func scroll(at globalPoint: CGPoint, amount: Int32) async throws {
        await viewport.scroll(at: globalPoint, amount: amount)
    }
}

/// Supplies semantic scrollbar snapshots independently from the scripted
/// viewport so the session can prove that the accepted frame reached bottom.
private actor PositionAwareAutomaticScrollDriver: AutomaticScrollDriving {
    nonisolated let hasAccessibilityPermission = true
    private let viewport: CoupledScrollViewport
    private let positions: [ScrollPositionSnapshot]
    private var positionIndex = 0

    init(
        viewport: CoupledScrollViewport,
        positions: [ScrollPositionSnapshot]
    ) {
        precondition(!positions.isEmpty)
        self.viewport = viewport
        self.positions = positions
    }

    func currentPosition(at globalPoint: CGPoint) -> ScrollPositionSnapshot? {
        let snapshot = positions[min(positionIndex, positions.count - 1)]
        positionIndex += 1
        return snapshot
    }

    func scroll(at globalPoint: CGPoint, amount: Int32) async throws {
        await viewport.scroll(at: globalPoint, amount: amount)
    }
}

private actor RecordingScreenImageCapturer: ScreenImageCapturing {
    private let image: CGImage
    private var rects: [CGRect] = []
    private var exclusionFlags: [Bool] = []

    init(image: CGImage) {
        self.image = image
    }

    func captureDisplay(
        displayID: CGDirectDisplayID,
        logicalFrame: CGRect
    ) async throws -> CGImage {
        image
    }

    func capture(rect: CGRect) async throws -> CGImage {
        rects.append(rect)
        return image
    }

    func capture(
        rect: CGRect,
        excludingCurrentApplication: Bool
    ) async throws -> CGImage {
        rects.append(rect)
        exclusionFlags.append(excludingCurrentApplication)
        return image
    }

    func capturedRects() -> [CGRect] { rects }
    func currentApplicationExclusionFlags() -> [Bool] { exclusionFlags }
}

private struct NoOpAutomaticScrollDriver: AutomaticScrollDriving {
    let hasAccessibilityPermission = true

    func scroll(at globalPoint: CGPoint, amount: Int32) async throws {}
}

private struct ThrowingAutomaticScrollDriver: AutomaticScrollDriving {
    let error: ScrollCaptureError
    let hasAccessibilityPermission = true

    func scroll(at globalPoint: CGPoint, amount: Int32) async throws {
        throw error
    }
}

private struct AutomaticScrollCall: Equatable, Sendable {
    let point: CGPoint
    let amount: Int32
}

private actor RecordingAutomaticScrollDriver: AutomaticScrollDriving {
    nonisolated let hasAccessibilityPermission = true
    private(set) var calls: [AutomaticScrollCall] = []

    func scroll(at globalPoint: CGPoint, amount: Int32) async throws {
        calls.append(AutomaticScrollCall(point: globalPoint, amount: amount))
    }
}

private actor SignallingAutomaticScrollDriver: AutomaticScrollDriving {
    nonisolated let hasAccessibilityPermission = true
    private(set) var callCount = 0
    private var callCountWaiters: [(count: Int, continuation: CheckedContinuation<Void, Never>)] = []

    func scroll(at globalPoint: CGPoint, amount: Int32) async throws {
        callCount += 1
        resumeSatisfiedWaiters()
    }

    func waitUntilScrollCallCount(_ expectedCount: Int) async {
        guard callCount < expectedCount else { return }
        await withCheckedContinuation { continuation in
            callCountWaiters.append((expectedCount, continuation))
        }
    }

    private func resumeSatisfiedWaiters() {
        let satisfied = callCountWaiters.filter { $0.count <= callCount }
        callCountWaiters.removeAll { $0.count <= callCount }
        satisfied.forEach { $0.continuation.resume() }
    }
}
