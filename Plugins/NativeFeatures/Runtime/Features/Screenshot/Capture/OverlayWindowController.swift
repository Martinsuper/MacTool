#if MACTOOL_FEATURE_SCREENSHOT || MACTOOL_UI_TEST_HOST
// Classic screenshot module restored from v1.0.6: its pre-existing size/complexity
// predates the M0 lint baseline. Structural refactor tracked as follow-up.
// swiftlint:disable file_length
//  OverlayWindowController.swift
//  MacTool
//
//  Core selection-overlay flow adapted from capcap
//  (https://github.com/realskyrin/capcap), Copyright (c) 2026 realskyrin —
//  MIT License. Rewritten for MacTool's scope: select a region or click a
//  window, then hand the frozen capture to the annotation editor. The capcap
//  history-navigation/suspend-draft/magnifier/chip/recording branches are
//  intentionally omitted.

import AppKit
import QuartzCore

struct CaptureResult {
    let rect: CGRect // In CG coordinates (top-left origin) for capture
    let screen: NSScreen // The screen where selection was made
    let screenRect: NSRect // In AppKit coordinates
}

/// Presents the full-screen selection overlay, captures frozen desktop
/// snapshots, runs window hover detection, and hosts the annotation editor
/// over the completed selection. One instance drives one capture session;
/// create a new instance for the next capture.
@MainActor
class OverlayWindowController {
    typealias WindowSnapshotLoader = @Sendable (CGFloat) -> Result<[DetectedWindow], WindowDetectionError>

    private var windows: [NSWindow] = []
    private var preparedOverlayPanels: [CGDirectDisplayID: OverlayPanel] = [:]
    private var screenFramesByDisplayID: [CGDirectDisplayID: NSRect] = [:]
    private var escLocalMonitor: Any?
    private var escGlobalMonitor: Any?
    private var leftMouseLocalMonitor: Any?
    private var rightMouseLocalMonitor: Any?
    private var rightMouseGlobalMonitor: Any?
    private var activeSelectionView: SelectionView?
    private var activeScreen: NSScreen?
    private var editController: EditWindowController?
    private var activeEditorContext: ActiveEditorContext?
    private let windowDetector = WindowDetector()
    private let windowSnapshotLoader: WindowSnapshotLoader
    private let windowImageLoader: WindowImageLoader
    private let snapshotProvider: ScreenSnapshotProviding
    private let snapshotTimeout: TimeInterval
    private let windowCaptureTimeout: TimeInterval
    private let onComplete: (NSImage?) -> Void
    /// Image-edit mode: when set, `activate()` skips the user's drag-to-select
    /// step and immediately opens the editor on the supplied image, sized to
    /// fit the screen with margins. Used by the pin window's edit button.
    private let presetImage: NSImage?

    private var screenSnapshots: [CGDirectDisplayID: CGImage] = [:]
    private var selectionViewsByDisplayID: [CGDirectDisplayID: SelectionView] = [:]
    private var expectedSnapshotDisplayIDs = Set<CGDirectDisplayID>()
    private var failedSnapshotDisplayIDs = Set<CGDirectDisplayID>()
    private var snapshotCancellation: ScreenSnapshotCancellation?
    private var snapshotDeadline: DispatchWorkItem?
    private var snapshotCaptureFinished = false
    private var pendingFocusSensitiveForegroundClaim = false
    private var pendingFocusSensitiveSnapshotDisplayIDs = Set<CGDirectDisplayID>()
    private var pendingSelection: PendingSelection?
    private var pendingWindowCapture: PendingWindowCapture?
    private var windowCaptureTask: Task<Void, Never>?
    private var windowPrefetchTask: Task<NSImage?, Never>?
    private var prefetchedWindow: DetectedWindow?
    private var cursorPopped = false
    private var cursorWasPushed = false
    private var presentationScheduled = false
    /// Bumped whenever a presentation starts or ends so stale asynchronous
    /// snapshot/window-list callbacks cannot mutate a newer overlay session.
    private var presentationGeneration = 0
    private var sessionEnded = false
    private var firstFrameTargetDisplayID: CGDirectDisplayID?

    private struct ActiveEditorContext {
        let captureRect: CGRect
        let screen: NSScreen
        let selectionRect: NSRect
        let selectionViewRect: NSRect
        weak var hostSelectionView: SelectionView?
        let selectionViewState: SelectionViewState
        let preSnapshot: CGImage?
        let windowBaseImage: NSImage?
        let isWindowCapture: Bool
    }

    private struct SelectionViewState {
        let selectionLocked: Bool
        let selectionInteractionEnabled: Bool

        init(selectionView: SelectionView) {
            selectionLocked = selectionView.selectionLocked
            selectionInteractionEnabled = selectionView.selectionInteractionEnabled
        }

        init(
            selectionLocked: Bool,
            selectionInteractionEnabled: Bool
        ) {
            self.selectionLocked = selectionLocked
            self.selectionInteractionEnabled = selectionInteractionEnabled
        }
    }

    private struct PendingSelection {
        let rect: NSRect
        let screenRect: NSRect
        let captureRect: CGRect
        let screen: NSScreen
        let selectionView: SelectionView
        let displayID: CGDirectDisplayID
        let isWindowSelection: Bool
        let windowID: CGWindowID?
    }

    private struct PendingWindowCapture {
        let id: UUID
        let generation: Int
        let request: PendingSelection
        let preSnapshot: CGImage?
    }

    init(
        snapshotProvider: ScreenSnapshotProviding,
        windowSnapshotLoader: @escaping WindowSnapshotLoader = {
            WindowDetector.snapshot(primaryScreenArea: $0)
        },
        windowImageLoader: WindowImageLoader? = nil,
        snapshotTimeout: TimeInterval = 8,
        windowCaptureTimeout: TimeInterval = 2,
        onComplete: @escaping (NSImage?) -> Void
    ) {
        self.presetImage = nil
        self.snapshotProvider = snapshotProvider
        self.windowSnapshotLoader = windowSnapshotLoader
        self.windowImageLoader = windowImageLoader ?? WindowCaptureSource.makeLoader()
        self.snapshotTimeout = snapshotTimeout
        self.windowCaptureTimeout = windowCaptureTimeout
        self.onComplete = onComplete
    }

    /// Image-edit mode: opens the editor on a supplied image without any
    /// screen capture (used by the pin window's edit button).
    init(
        presetImage: NSImage,
        onComplete: @escaping (NSImage?) -> Void
    ) {
        self.presetImage = presetImage
        self.snapshotProvider = ScreenSnapshotProvider()
        self.windowSnapshotLoader = { WindowDetector.snapshot(primaryScreenArea: $0) }
        // Editing an existing image must not enumerate or capture the screen.
        self.windowImageLoader = { _, _ in nil }
        self.snapshotTimeout = 8
        self.windowCaptureTimeout = 2
        self.onComplete = onComplete
    }

    static func prewarmPresentationSurfaces() {
        OverlayPanelPool.shared.prewarm(screens: NSScreen.screens)
    }

    func screenParametersDidChange() {
        guard presentationScheduled,
              !sessionEnded,
              editController == nil else { return }
        cancel()
    }

    func activate() {
        guard !presentationScheduled else { return }
        presentationScheduled = true
        beginOverlaySession()
    }

    var isOverlayPresented: Bool {
        !windows.isEmpty && windows.allSatisfy { $0.isVisible }
    }

    var isWaitingForSnapshot: Bool { pendingSelection != nil }
    var isWaitingForWindowCapture: Bool { pendingWindowCapture != nil }
    var hasActiveEditor: Bool { editController != nil }
    var isCaptureSessionEnded: Bool { sessionEnded }

    /// Route the default confirm shortcut into the editor while it is up.
    func confirmFromKeyboard() {
        editController?.confirmFromKeyboard()
    }

    @discardableResult
    func pinFromKeyboard() -> Bool {
        editController?.pinFromKeyboard() ?? false
    }

    func cancel() {
        if editController?.cancelWindowCaptureOutput() == true { return }
        guard !sessionEnded else { return }
        editController?.tearDown()
        editController = nil
        tearDown()
        onComplete(nil)
    }

    // MARK: - Session lifecycle

    private func beginOverlaySession() {
        presentationGeneration += 1
        let generation = presentationGeneration
        sessionEnded = false
        screenSnapshots.removeAll()
        selectionViewsByDisplayID.removeAll()
        failedSnapshotDisplayIDs.removeAll()
        snapshotCaptureFinished = false
        pendingSelection = nil
        firstFrameTargetDisplayID = nil

        let targets = Self.snapshotTargets()
        pendingFocusSensitiveSnapshotDisplayIDs = shouldCaptureSnapshots
            ? WindowDetector.displaysWithFocusSensitiveWindows(in: targets)
            : []
        pendingFocusSensitiveForegroundClaim = !pendingFocusSensitiveSnapshotDisplayIDs.isEmpty
        expectedSnapshotDisplayIDs = Set(targets.map(\.displayID))
        firstFrameTargetDisplayID = Self.displayIDUnderPointer()
            ?? targets.first?.displayID

        for screen in NSScreen.screens {
            guard let displayID = screen.deviceDescription[
                NSDeviceDescriptionKey("NSScreenNumber")
            ] as? CGDirectDisplayID else { continue }
            preparedOverlayPanels[displayID] = OverlayPanelPool.shared.lease(for: screen)
        }
        if shouldCaptureSnapshots {
            startWindowEnumeration(generation: generation)
            startSnapshotCapture(targets: targets, generation: generation)
        }
        scheduleOverlayPresentation(generation: generation)
    }

    private var shouldCaptureSnapshots: Bool {
        presetImage == nil
    }

    private func startSnapshotCapture(
        targets: [ScreenSnapshotTarget],
        generation: Int
    ) {
        guard generation == presentationGeneration,
              !sessionEnded else { return }
        let deadline = DispatchWorkItem { [weak self] in
            guard let self, self.presentationGeneration == generation,
                  !self.sessionEnded, !self.snapshotCaptureFinished else { return }
            self.snapshotCancellation?()
            self.snapshotCancellation = nil
            self.handleSnapshotEvent(.finished, generation: generation)
        }
        snapshotDeadline = deadline
        DispatchQueue.main.asyncAfter(deadline: .now() + snapshotTimeout, execute: deadline)
        let excludedWindowIDs = Set((windows + Array(preparedOverlayPanels.values)).compactMap { window in
            window.windowNumber > 0 ? CGWindowID(window.windowNumber) : nil
        })
        snapshotCancellation = snapshotProvider.capture(targets: targets, excludingWindowIDs: excludedWindowIDs) { [weak self] event in
            MainRunLoopScheduler.perform {
                self?.handleSnapshotEvent(event, generation: generation)
            }
        }
    }

    private static func snapshotTargets() -> [ScreenSnapshotTarget] {
        NSScreen.screens.compactMap { screen in
            guard let displayID = screen.deviceDescription[
                NSDeviceDescriptionKey("NSScreenNumber")
            ] as? CGDirectDisplayID else { return nil }
            return ScreenSnapshotTarget(
                displayID: displayID,
                bounds: CGDisplayBounds(displayID),
                scale: screen.backingScaleFactor
            )
        }
    }

    private func startWindowEnumeration(generation: Int) {
        guard let primaryFrame = NSScreen.screens.first?.frame else { return }
        let primaryScreenArea = primaryFrame.width * primaryFrame.height

        let snapshotLoader = windowSnapshotLoader
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = snapshotLoader(primaryScreenArea)
            MainRunLoopScheduler.perform {
                guard let self,
                      generation == self.presentationGeneration,
                      !self.sessionEnded else { return }
                switch result {
                case .success(let windows):
                    self.windowDetector.apply(windows)
                    for selectionView in self.selectionViewsByDisplayID.values {
                        selectionView.refreshHoverAtCurrentMouseLocation()
                    }
                case .failure:
                    break
                }
            }
        }
    }

    private func handleSnapshotEvent(_ event: ScreenSnapshotEvent, generation: Int) {
        guard generation == presentationGeneration, !sessionEnded,
              !snapshotCaptureFinished else { return }

        switch event {
        case .image(let displayID, let image):
            screenSnapshots[displayID] = image
            if let selectionView = selectionViewsByDisplayID[displayID] {
                selectionView.setBackgroundSnapshot(
                    cgImage: image,
                    pointSize: selectionView.bounds.size
                )
            }
            focusSensitiveSnapshotResolved(displayID: displayID)
            resumePendingSelectionIfReady(displayID: displayID)
        case .failure(let displayID, _):
            failedSnapshotDisplayIDs.insert(displayID)
            if pendingSelection?.displayID == displayID {
                finishSelectionCaptureFailure()
            }
            focusSensitiveSnapshotResolved(displayID: displayID)
        case .finished:
            snapshotDeadline?.cancel()
            snapshotDeadline = nil
            snapshotCaptureFinished = true
            pendingFocusSensitiveSnapshotDisplayIDs.removeAll()
            if let pendingSelection {
                resumePendingSelectionIfReady(displayID: pendingSelection.displayID)
            }
            if let pendingSelection,
               screenSnapshots[pendingSelection.displayID] == nil {
                finishSelectionCaptureFailure()
            }
            claimForegroundAfterFocusSensitiveSnapshotIfNeeded()
        }
    }

    // MARK: - Overlay presentation

    private func scheduleOverlayPresentation(generation: Int) {
        MainRunLoopScheduler.performInDefaultMode { [weak self] in
            guard let self,
                  generation == self.presentationGeneration,
                  !self.sessionEnded else { return }
            self.presentOverlay(generation: generation)
        }
    }

    private func presentOverlay(generation: Int) {
        guard windows.isEmpty else { return }

        // Cache each screen's AppKit frame for coordinate mapping.
        screenFramesByDisplayID.removeAll(keepingCapacity: true)
        for screen in NSScreen.screens {
            if let displayID = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID {
                screenFramesByDisplayID[displayID] = screen.frame
            }
        }

        // The transparent selection shell is deliberately created without
        // waiting for frozen pixels. Until a snapshot arrives, AppKit simply
        // reveals the live desktop through the clear panel.
        for screen in NSScreen.screens {
            let displayID = screen.deviceDescription[
                NSDeviceDescriptionKey("NSScreenNumber")
            ] as? CGDirectDisplayID
            let window = displayID.flatMap { preparedOverlayPanels.removeValue(forKey: $0) }
                ?? OverlayPanelPool.shared.lease(for: screen)
            let surfacePresentationToken = window.surfacePresentationToken
            window.identifier = NSUserInterfaceItemIdentifier("screenshot-editor-window")
            window.level = .screenSaver
            window.isOpaque = false
            window.backgroundColor = .clear
            window.ignoresMouseEvents = false
            window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            window.sharingType = OverlayPanelPool.overlaySharingType
            window.acceptsMouseMovedEvents = true
            window.animationBehavior = .none

            let selectionView = SelectionView(frame: screen.frame)
            selectionView.mayActivateAppForCursor = !pendingFocusSensitiveForegroundClaim
            selectionView.delegate = self
            selectionView.windowDetector = windowDetector
            selectionView.onFirstFramePresented = {
                _ = OverlayPanelPool.shared.markSurfacePresented(
                    window,
                    for: screen,
                    presentationToken: surfacePresentationToken
                )
            }
            if let displayID = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID,
               let snapshot = screenSnapshots[displayID] {
                selectionView.setBackgroundSnapshot(cgImage: snapshot, pointSize: screen.frame.size)
            }
            window.contentView = selectionView
            window.initialFirstResponder = selectionView

            if let displayID = screen.deviceDescription[
                NSDeviceDescriptionKey("NSScreenNumber")
            ] as? CGDirectDisplayID {
                selectionViewsByDisplayID[displayID] = selectionView
            }

            windows.append(window)
        }

        // Show all overlay windows in one batch with animations disabled.
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for window in windows {
            window.orderFrontRegardless()
        }
        CATransaction.commit()

        installEventMonitors()

        if let presetImage {
            // Image-edit mode skips the cursor claim and hands the image to
            // the editor right away.
            cursorPopped = true
            enterPresetSelection(presetImage)
            return
        }

        NSCursor.crosshair.push()
        cursorWasPushed = true
        if !pendingFocusSensitiveForegroundClaim || pendingFocusSensitiveSnapshotDisplayIDs.isEmpty {
            claimSelectionForeground()
        }
    }

    /// Image-edit mode: pick the screen under the cursor, place a centered
    /// selection sized to the supplied image, lock interaction, and hand off
    /// to the editor.
    private func enterPresetSelection(_ presetImage: NSImage) {
        let cursorPoint = NSEvent.mouseLocation
        let targetScreen = NSScreen.screens.first(where: { $0.frame.contains(cursorPoint) })
            ?? NSScreen.screens.first
        guard let screen = targetScreen else { return }
        guard let window = windows.first(where: { $0.screen == screen }),
              let selectionView = window.contentView as? SelectionView else { return }

        let displayMetrics = Self.displayMetrics(for: presetImage.size, on: screen)
        let imageSize = displayMetrics.viewportSize
        let visibleRect = Self.visibleRectInSelectionView(for: screen)
        let centeredOrigin = NSPoint(
            x: visibleRect.midX - imageSize.width / 2,
            y: visibleRect.midY - imageSize.height / 2
        )
        let viewRect = NSRect(origin: centeredOrigin, size: imageSize)

        selectionView.updateSelectionRect(viewRect)
        // Keep clicks outside the image from starting a new selection. For a
        // fixed image the existing frame remains adjustable, and its original
        // bounds cap how far crop handles can reveal content.
        selectionView.selectionLocked = true
        selectionView.selectionInteractionEnabled = true
        selectionView.selectionAdjustmentBounds = viewRect

        // Drive the same path as a real selection completion. The captureRect
        // is irrelevant because the editor uses the preset image as its base.
        selectionDidComplete(rect: viewRect, inView: selectionView, isWindowSelection: false, windowID: nil)
    }

    private static func displayMetrics(for imageSize: NSSize, on screen: NSScreen) -> (viewportSize: NSSize, canvasSize: NSSize) {
        let frame = screen.visibleFrame
        let maxWidthFraction: CGFloat = 0.70
        let verticalMargin: CGFloat = 120 // leave room for toolbar above/below

        guard imageSize.width > 0, imageSize.height > 0 else {
            return (imageSize, imageSize)
        }
        let maxWidth = max(1, floor(frame.width * maxWidthFraction))
        let maxViewportHeight = max(1, floor(frame.height - verticalMargin))
        let ratio = min(1.0, maxWidth / imageSize.width)
        let canvasSize = NSSize(
            width: max(1, floor(imageSize.width * ratio)),
            height: max(1, floor(imageSize.height * ratio))
        )
        let viewportSize = NSSize(
            width: canvasSize.width,
            height: min(canvasSize.height, maxViewportHeight)
        )
        return (viewportSize, canvasSize)
    }

    private static func visibleRectInSelectionView(for screen: NSScreen) -> NSRect {
        let screenFrame = screen.frame
        let visible = screen.visibleFrame
        return NSRect(
            x: visible.minX - screenFrame.minX,
            y: visible.minY - screenFrame.minY,
            width: visible.width,
            height: visible.height
        )
    }

    /// File/save sheets own their keyboard and mouse events. Overlay-wide
    /// monitors must not turn a typed filename into editor shortcuts, or treat
    /// Escape/Return as cancellation/confirmation of the entire screenshot.
    private var hasAttachedSheet: Bool { windows.contains { $0.attachedSheet != nil } }

// swiftlint:disable:next cyclomatic_complexity
    private func installEventMonitors() {
        escLocalMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, !self.hasAttachedSheet else { return event }
            if self.editController?.handleWindowCaptureWaitKeyDown(event) == true { return nil }
            if self.editController?.dismissMore() == true, event.keyCode == 53 { return nil }
            if self.editController?.isTextEditing == true {
                return event
            }
            if self.editController?.confirmCropFromKeyboard(for: event) == true {
                return nil
            }
            if self.editController?.undoFromKeyboard(for: event) == true {
                return nil
            }
            if self.editController?.redoFromKeyboard(for: event) == true {
                return nil
            }
            if self.editController?.handleAnnotationClipboardShortcutFromKeyboard(for: event) == true {
                return nil
            }
            if self.editController?.nudgeSelectedAnnotationFromKeyboard(for: event) == true {
                return nil
            }
            if self.editController?.deleteSelectedAnnotationFromKeyboard(for: event) == true {
                return nil
            }
            if event.keyCode == 53 { // Escape
                self.cancel()
                return nil
            }
            if HotkeyManager.eventMatchesClipboardHotkey(event) {
                self.editController?.confirmFromKeyboard()
                return nil
            }
            if HotkeyManager.eventMatchesFileSaveHotkey(event) {
                self.editController?.saveFromKeyboard()
                return nil
            }
            if self.editController?.handleEditorShortcutFromKeyboard(for: event) == true {
                return nil
            }
            return event
        }
        leftMouseLocalMonitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak self] event in
            guard let self, !self.hasAttachedSheet else { return event }
            if self.editController?.isWaitingForWindowCaptureOutput == true { return event }
            self.editController?.dismissMoreIfOutside(event)
            guard self.editController?.handleCanvasConfirmDoubleClick(event) == true else {
                return event
            }
            self.editController?.confirmFromKeyboard()
            return nil
        }
        escGlobalMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, !self.hasAttachedSheet else { return }
            if self.editController?.isTextEditing == true {
                return
            }
            if event.keyCode == 53, self.editController?.dismissMore() != true {
                self.cancel()
            }
        }
        rightMouseLocalMonitor = NSEvent.addLocalMonitorForEvents(matching: .rightMouseDown) { [weak self] event in
            if self?.hasAttachedSheet == true || self?.editController?.isTextEditing == true {
                return event
            }
            self?.cancel()
            return nil
        }
        rightMouseGlobalMonitor = NSEvent.addGlobalMonitorForEvents(matching: .rightMouseDown) { [weak self] _ in
            if self?.hasAttachedSheet == true || self?.editController?.isTextEditing == true {
                return
            }
            self?.cancel()
        }
    }

    private func claimForegroundAfterFocusSensitiveSnapshotIfNeeded() {
        guard pendingFocusSensitiveForegroundClaim, pendingFocusSensitiveSnapshotDisplayIDs.isEmpty,
              !windows.isEmpty else { return }
        pendingFocusSensitiveForegroundClaim = false
        guard !sessionEnded, editController == nil, pendingSelection == nil,
              cursorWasPushed, !cursorPopped else { return }
        claimSelectionForeground()
    }

    private func focusSensitiveSnapshotResolved(displayID: CGDirectDisplayID) {
        guard pendingFocusSensitiveSnapshotDisplayIDs.remove(displayID) != nil,
              pendingFocusSensitiveSnapshotDisplayIDs.isEmpty else { return }
        if let pendingSelection {
            resumePendingSelectionIfReady(displayID: pendingSelection.displayID)
        }
        claimForegroundAfterFocusSensitiveSnapshotIfNeeded()
    }

    private func claimSelectionForeground() {
        pendingFocusSensitiveForegroundClaim = false
        pendingFocusSensitiveSnapshotDisplayIDs.removeAll()
        activeSelectionViews.forEach { $0.mayActivateAppForCursor = true }
        claimSelectionKeyboardFocus()
        refreshSelectionCursor()
        NSCursor.crosshair.set()
        NSApp.activate(ignoringOtherApps: true)
    }

    /// Make the nonactivating selection panel own key events before the app is
    /// activated for cursor ownership. This prevents a previously focused text
    /// field from receiving keystrokes while the overlay is up.
    private func claimSelectionKeyboardFocus() {
        let targetView = firstFrameTargetDisplayID
            .flatMap { selectionViewsByDisplayID[$0] }
            ?? activeSelectionViews.first
        guard let targetView, let targetWindow = targetView.window else { return }
        targetWindow.makeKeyAndOrderFront(nil)
        targetWindow.makeFirstResponder(targetView)
    }

    /// Refresh the selection cursor after the app claims activation.
    private func refreshSelectionCursor() {
        activeSelectionViews.forEach { $0.refreshCursorRects() }
    }

    private var activeSelectionViews: [SelectionView] {
        windows.compactMap { $0.contentView as? SelectionView }
    }

    private static func displayIDUnderPointer() -> CGDirectDisplayID? {
        let pointer = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { $0.frame.contains(pointer) }
            ?? NSScreen.main
            ?? NSScreen.screens.first
        return screen?.deviceDescription[
            NSDeviceDescriptionKey("NSScreenNumber")
        ] as? CGDirectDisplayID
    }

    // MARK: - Teardown

    private func tearDown() {
        guard !sessionEnded else { return }
        sessionEnded = true
        presentationGeneration += 1
        snapshotCancellation?()
        snapshotCancellation = nil
        snapshotDeadline?.cancel()
        snapshotDeadline = nil
        windowCaptureTask?.cancel()
        windowCaptureTask = nil
        windowPrefetchTask?.cancel()
        windowPrefetchTask = nil
        prefetchedWindow = nil
        pendingWindowCapture = nil
        pendingSelection = nil

        if cursorWasPushed, !cursorPopped {
            NSCursor.pop()
            cursorPopped = true
        }
        cursorWasPushed = false

        if let m = escLocalMonitor { NSEvent.removeMonitor(m); escLocalMonitor = nil }
        if let m = escGlobalMonitor { NSEvent.removeMonitor(m); escGlobalMonitor = nil }
        if let m = leftMouseLocalMonitor { NSEvent.removeMonitor(m); leftMouseLocalMonitor = nil }
        if let m = rightMouseLocalMonitor { NSEvent.removeMonitor(m); rightMouseLocalMonitor = nil }
        if let m = rightMouseGlobalMonitor { NSEvent.removeMonitor(m); rightMouseGlobalMonitor = nil }

        for window in windows {
            (window.contentView as? SelectionView)?.cancelFirstFramePresentationTracking()
            OverlayPanelPool.shared.recycle(window)
        }
        windows.removeAll()
        preparedOverlayPanels.values.forEach { OverlayPanelPool.shared.recycle($0) }
        preparedOverlayPanels.removeAll()
        screenSnapshots.removeAll()
        selectionViewsByDisplayID.removeAll()
        expectedSnapshotDisplayIDs.removeAll()
        failedSnapshotDisplayIDs.removeAll()
        snapshotCaptureFinished = false
        pendingFocusSensitiveForegroundClaim = false
        pendingFocusSensitiveSnapshotDisplayIDs.removeAll()
        firstFrameTargetDisplayID = nil
        activeSelectionView = nil
        activeScreen = nil
        activeEditorContext = nil
    }

    // MARK: - Coordinate Conversion

    private func convertToScreenRect(_ viewRect: NSRect, view: NSView) -> NSRect {
        guard let window = view.window else { return viewRect }
        return window.convertToScreen(view.convert(viewRect, to: nil))
    }

    private func convertToCGRect(_ screenRect: NSRect) -> CGRect {
        let primaryHeight = NSScreen.screens[0].frame.height
        return CGRect(
            x: screenRect.origin.x,
            y: primaryHeight - screenRect.origin.y - screenRect.height,
            width: screenRect.width,
            height: screenRect.height
        )
    }
}

// MARK: - SelectionViewDelegate

extension OverlayWindowController: SelectionViewDelegate {
    func selectionDidStart(reason: SelectionStartReason) {}

    func selectionDidChange(rect: NSRect, inView view: NSView) {
        guard view.window != nil else { return }
        let screenRect = convertToScreenRect(rect, view: view)
        let cgRect = convertToCGRect(screenRect)
        if let context = activeEditorContext {
            activeEditorContext = ActiveEditorContext(
                captureRect: cgRect,
                screen: context.screen,
                selectionRect: screenRect,
                selectionViewRect: rect,
                hostSelectionView: context.hostSelectionView,
                selectionViewState: SelectionViewState(
                    selectionLocked: false,
                    selectionInteractionEnabled: true
                ),
                preSnapshot: context.preSnapshot,
                windowBaseImage: nil,
                isWindowCapture: false
            )
        }
        editController?.updateLayout(
            selectionRect: screenRect,
            selectionViewRect: rect,
            captureRect: cgRect
        )
    }

    func selectionDidHoverWindow(_ window: DetectedWindow?) {
        guard editController == nil, pendingWindowCapture == nil, !sessionEnded else { return }
        if prefetchedWindow?.windowID == window?.windowID,
           prefetchedWindow?.frame == window?.frame { return }
        windowPrefetchTask?.cancel()
        windowPrefetchTask = nil
        prefetchedWindow = nil
        guard let window, !window.usesCompositedScreenBackdrop else { return }
        // The common display-filling case never uses independent alpha.
        if NSScreen.screens.contains(where: { screen in
            guard let displayID = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID else { return false }
            let bounds = CGDisplayBounds(displayID)
            return bounds.contains(window.frame)
                && !WindowEffects.shouldBorrowDirectWindowAlpha(captureRect: window.frame, displayBounds: bounds)
        }) { return }
        prefetchedWindow = window
        windowPrefetchTask = WindowCaptureTask.capture(
            windowID: window.windowID,
            pointSize: window.frame.size,
            timeout: windowCaptureTimeout,
            loader: windowImageLoader,
            debounce: true
        )
    }

    private func takeWindowCaptureTask(windowID: CGWindowID, request: PendingSelection) -> Task<NSImage?, Never> {
        if prefetchedWindow?.windowID == windowID,
           prefetchedWindow?.frame == request.captureRect,
           let task = windowPrefetchTask {
            windowPrefetchTask = nil
            prefetchedWindow = nil
            return task
        }
        windowPrefetchTask?.cancel()
        windowPrefetchTask = nil
        prefetchedWindow = nil
        return WindowCaptureTask.capture(
            windowID: windowID,
            pointSize: request.rect.size,
            timeout: windowCaptureTimeout,
            loader: windowImageLoader
        )
    }

    func selectionDidComplete(rect: NSRect, inView view: NSView, isWindowSelection: Bool, windowID: CGWindowID?) {
        guard let window = view.window, let screen = window.screen else {
            cancel()
            return
        }

        guard let selectionView = view as? SelectionView else {
            cancel()
            return
        }
        activeSelectionView = selectionView
        activeScreen = screen

        let screenRect = convertToScreenRect(rect, view: view)
        let cgRect = convertToCGRect(screenRect)

        if editController != nil {
            // Selection was adjusted — it no longer matches the clicked
            // window's bounds, so window-only effects no longer apply.
            editController?.isWindowCapture = false
            editController?.updateLayout(
                selectionRect: screenRect,
                selectionViewRect: rect,
                captureRect: cgRect
            )
            return
        }

        guard !sessionEnded else { return }
        lockSelectionForCompletion(activeWindow: window)

        guard let displayID = screen.deviceDescription[
            NSDeviceDescriptionKey("NSScreenNumber")
        ] as? CGDirectDisplayID else {
            finishSelectionCaptureFailure()
            return
        }

        let request = PendingSelection(
            rect: rect,
            screenRect: screenRect,
            captureRect: cgRect,
            screen: screen,
            selectionView: selectionView,
            displayID: displayID,
            isWindowSelection: isWindowSelection,
            windowID: windowID
        )

        if presetImage != nil {
            completeInitialSelection(request, preSnapshot: nil)
            return
        }
        if let snapshot = screenSnapshots[displayID],
           pendingFocusSensitiveSnapshotDisplayIDs.isEmpty {
            completeInitialSelection(request, preSnapshot: snapshot)
            return
        }
        guard expectedSnapshotDisplayIDs.contains(displayID),
              !failedSnapshotDisplayIDs.contains(displayID),
              !snapshotCaptureFinished else {
            finishSelectionCaptureFailure()
            return
        }

        selectionView.selectionInteractionEnabled = false
        pendingSelection = request
    }

    private func lockSelectionForCompletion(activeWindow: NSWindow) {
        for case let selectionView as SelectionView in windows.compactMap { $0.contentView } {
            selectionView.selectionLocked = true
        }
        for existingWindow in windows where existingWindow != activeWindow {
            existingWindow.orderOut(nil)
        }
        if cursorWasPushed, !cursorPopped {
            NSCursor.pop()
            cursorPopped = true
        }
    }

    private func resumePendingSelectionIfReady(displayID: CGDirectDisplayID) {
        guard pendingFocusSensitiveSnapshotDisplayIDs.isEmpty else { return }
        guard let request = pendingSelection,
              request.displayID == displayID,
              let snapshot = screenSnapshots[displayID] else { return }
        pendingSelection = nil
        request.selectionView.selectionInteractionEnabled = true
        completeInitialSelection(request, preSnapshot: snapshot)
    }

    private func completeInitialSelection(
        _ request: PendingSelection,
        preSnapshot: CGImage?
    ) {
        guard !sessionEnded else { return }
        if let windowID = directWindowCaptureID(for: request, preSnapshot: preSnapshot) {
            startWindowCapture(
                windowID: windowID,
                request: request,
                preSnapshot: preSnapshot
            )
            return
        }
        finishInitialSelection(request, preSnapshot: preSnapshot, directWindowImage: nil)
    }

    private func directWindowCaptureID(
        for request: PendingSelection,
        preSnapshot: CGImage?
    ) -> CGWindowID? {
        guard request.isWindowSelection, let windowID = request.windowID else { return nil }
        if preSnapshot != nil,
           windowDetector.usesCompositedScreenBackdrop(forWindowID: windowID) {
            return nil
        }
        // Display-filling windows deliberately use the frozen screen pixels
        // and synthesized corners. Their independent image cannot contribute
        // an alpha mask, so do not wait for a capture that would be discarded.
        if preSnapshot != nil,
           CGDisplayBounds(request.displayID).contains(request.captureRect),
           !WindowEffects.shouldBorrowDirectWindowAlpha(
               captureRect: request.captureRect,
               displayBounds: CGDisplayBounds(request.displayID)
           ) {
            return nil
        }
        return windowID
    }

    private func startWindowCapture(
        windowID: CGWindowID,
        request: PendingSelection,
        preSnapshot: CGImage?
    ) {
        let captureTask = takeWindowCaptureTask(windowID: windowID, request: request)
        if let snapshotImage = preSnapshotImage(
            captureRect: request.captureRect, screen: request.screen, preSnapshot: preSnapshot
        ) {
            let preparation = WindowCapturePreparation(
                snapshotImage: snapshotImage,
                captureRect: request.captureRect,
                displayBounds: CGDisplayBounds(request.displayID),
                captureTask: captureTask
            )
            request.selectionView.selectionInteractionEnabled = true
            showEditor(
                captureRect: request.captureRect,
                screen: request.screen,
                selectionRect: request.screenRect,
                selectionViewRect: request.rect,
                hostSelectionView: request.selectionView,
                preSnapshot: preSnapshot,
                windowBaseImage: snapshotImage,
                isWindowCapture: true
            )
            editController?.attachWindowCapturePreparation(preparation)
            return
        }

        // The snapshot cannot supply off-screen pixels. Show an honest busy
        // state until the complete source exists.
        request.selectionView.selectionInteractionEnabled = false
        let screenBox = ScreenBox(screen: request.screen)
        MainActor.assumeIsolated {
            ScreenshotToast.show(
                message: L10n.windowCapturePreparing,
                on: screenBox.screen,
                duration: 60
            )
        }
        let generation = presentationGeneration
        let captureID = UUID()
        pendingWindowCapture = PendingWindowCapture(
            id: captureID, generation: generation, request: request, preSnapshot: preSnapshot
        )
        let snapshotImage = preSnapshotImage(
            captureRect: request.captureRect, screen: request.screen, preSnapshot: preSnapshot
        )
        let captureRect = request.captureRect
        let displayBounds = CGDisplayBounds(request.displayID)
        struct TaskBox: @unchecked Sendable { let task: Task<NSImage?, Never> }
        struct ImageBox: @unchecked Sendable { let image: NSImage? }
        let taskBox = TaskBox(task: captureTask)
        let snapshotBox = ImageBox(image: snapshotImage)
        windowCaptureTask = Task.detached(priority: .userInitiated) { [weak self] in
            let snapshotImage = snapshotBox.image
            let directImage = await withTaskCancellationHandler {
                await taskBox.task.value
            } onCancel: {
                taskBox.task.cancel()
            }
            guard !Task.isCancelled else { return }
            let usableImage = directImage.flatMap {
                ScreenCapturer.isEffectivelyTransparent($0) ? nil : $0
            }
            let image = snapshotImage.map {
                WindowEffects.compositedWindowImage(
                    snapshotImage: $0, directWindowImage: usableImage,
                    captureRect: captureRect, displayBounds: displayBounds
                )
            } ?? usableImage
            guard !Task.isCancelled else { return }
            MainRunLoopScheduler.perform {
                // perform 已在主运行循环执行，assumeIsolated 将调用置于主区域。
                MainActor.assumeIsolated {
                    self?.finishWindowCapture(image, captureID: captureID, generation: generation)
                }
            }
        }
    }

    private func finishWindowCapture(
        _ image: NSImage?,
        captureID: UUID,
        generation: Int
    ) {
        guard generation == presentationGeneration,
              !sessionEnded,
              let pendingWindowCapture,
              pendingWindowCapture.id == captureID,
              pendingWindowCapture.generation == generation else { return }
        windowCaptureTask = nil
        self.pendingWindowCapture = nil
        ScreenshotToast.dismiss()
        let request = pendingWindowCapture.request
        request.selectionView.selectionInteractionEnabled = true
        guard let image else {
            finishSelectionCaptureFailure()
            return
        }
        presentInitialSelection(request, preSnapshot: pendingWindowCapture.preSnapshot, windowBaseImage: image)
    }

    private func finishInitialSelection(
        _ request: PendingSelection,
        preSnapshot: CGImage?,
        directWindowImage: NSImage?
    ) {
        let windowBaseImage = imageForWindowSelection(
            isWindowSelection: request.isWindowSelection,
            captureRect: request.captureRect,
            screen: request.screen,
            preSnapshot: preSnapshot,
            directWindowImage: directWindowImage
        )
        presentInitialSelection(request, preSnapshot: preSnapshot, windowBaseImage: windowBaseImage)
    }

    private func presentInitialSelection(
        _ request: PendingSelection,
        preSnapshot: CGImage?,
        windowBaseImage: NSImage?
    ) {
        let shouldApplyWindowEffects = request.isWindowSelection && windowBaseImage != nil
        showEditor(
            captureRect: request.captureRect,
            screen: request.screen,
            selectionRect: request.screenRect,
            selectionViewRect: request.rect,
            hostSelectionView: request.selectionView,
            preSnapshot: preSnapshot,
            overrideBaseImage: presetImage,
            windowBaseImage: windowBaseImage,
            isWindowCapture: shouldApplyWindowEffects
        )
    }

    private func finishSelectionCaptureFailure() {
        guard !sessionEnded else { return }
        tearDown()
        onComplete(nil)
        ScreenshotToast.show(message: "截图失败。请检查“屏幕录制”权限后重试。")
    }

    private func showEditor(
        captureRect: CGRect,
        screen: NSScreen,
        selectionRect: NSRect,
        selectionViewRect: NSRect,
        hostSelectionView: SelectionView,
        preSnapshot: CGImage?,
        overrideBaseImage: NSImage? = nil,
        windowBaseImage: NSImage?,
        isWindowCapture: Bool
    ) {
        activeEditorContext = ActiveEditorContext(
            captureRect: captureRect,
            screen: screen,
            selectionRect: selectionRect,
            selectionViewRect: selectionViewRect,
            hostSelectionView: hostSelectionView,
            selectionViewState: SelectionViewState(selectionView: hostSelectionView),
            preSnapshot: preSnapshot,
            windowBaseImage: windowBaseImage,
            isWindowCapture: isWindowCapture
        )
        editController = EditWindowController(
            captureRect: captureRect,
            screen: screen,
            selectionRect: selectionRect,
            selectionViewRect: selectionViewRect,
            hostSelectionView: hostSelectionView,
            preSnapshot: preSnapshot,
            overrideBaseImage: overrideBaseImage,
            windowBaseImage: windowBaseImage,
            isWindowCapture: isWindowCapture
        ) { [weak self] finalImage in
            self?.tearDown()
            self?.onComplete(finalImage)
        }
        editController?.show()
    }

    private func imageForWindowSelection(
        isWindowSelection: Bool,
        captureRect: CGRect,
        screen: NSScreen,
        preSnapshot: CGImage?,
        directWindowImage: NSImage?
    ) -> NSImage? {
        guard isWindowSelection else { return nil }
        let usableDirectImage = directWindowImage.flatMap { image in
            ScreenCapturer.isEffectivelyTransparent(image) ? nil : image
        }

        if let snapshotWindowImage = preSnapshotImage(
            captureRect: captureRect,
            screen: screen,
            preSnapshot: preSnapshot
        ) {
            guard let displayID = screen.deviceDescription[
                NSDeviceDescriptionKey("NSScreenNumber")
            ] as? CGDirectDisplayID else {
                return WindowEffects.roundedCorners(snapshotWindowImage)
            }
            return WindowEffects.compositedWindowImage(
                snapshotImage: snapshotWindowImage,
                directWindowImage: usableDirectImage,
                captureRect: captureRect,
                displayBounds: CGDisplayBounds(displayID)
            )
        }

        return usableDirectImage
    }

    private func preSnapshotImage(
        captureRect: CGRect,
        screen: NSScreen,
        preSnapshot: CGImage?
    ) -> NSImage? {
        guard let preSnapshot,
              let displayID = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
        else {
            return nil
        }

        // A pre-overlay screen snapshot can only supply pixels that were
        // visible on this display. For partially off-screen windows, keep the
        // direct window capture path so the full window content and size survive.
        guard CGDisplayBounds(displayID).contains(captureRect) else {
            return nil
        }

        return ScreenCapturer.crop(from: preSnapshot, captureRect: captureRect, screen: screen)
    }
}

#endif
