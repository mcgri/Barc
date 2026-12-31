import AppKit
import Foundation
import Metal

/// Drives a single Barc tab inside its own isolated Blood Browser context.
///
/// Each `BloodTabSession` owns an isolated CDP `BrowserContext` (no shared
/// cookies, storage, passwords, or Barc profile state), validates every URL
/// against `BloodURLPolicy`, tracks navigation history, forwards pointer/scroll/
/// keyboard input, pauses engine rendering while hidden, and disposes its
/// target, shared-memory surface, and context cleanly on close or fallback.
///
/// Windowed Blood tabs use direct engine-driven raw pixel surfaces over shared
/// memory presented via Metal (`BloodNativeSurface` + `BloodMetalRenderer`) —
/// never PNG/base64 screenshots or screencast fallbacks.
@MainActor
final class BloodTabSession {
    struct HistoryEntry: Equatable, Sendable {
        let id: Int
        let url: String
        let title: String
    }

    struct StateChange {
        var url: URL?
        var title: String?
        var isLoading: Bool
        var canGoBack: Bool
        var canGoForward: Bool
        var failure: NavigationFailure?
        var isBlockedByPolicy: Bool
        var continuityStatus: BloodContinuityStatus = .freshContext
        var continuityPolicy: BloodContinuityPolicy = .disabled
    }

    let id = UUID()
    let continuityScope: BloodContinuityScope?
    let continuityPolicy: BloodContinuityPolicy

    var engineName: String { "Blood" }
    var usesPersistentStorage: Bool { service.usesPersistentStorage && continuityPolicy.sharesAcrossProfile }
    private let service: BloodEngineService
    private weak var client: BloodCDPClient?
    private var sharedProfileLeaseGeneration: UInt64?

    private(set) var browserContextId: String?
    private(set) var targetId: String?
    private(set) var sessionId: String?
    private(set) var continuityStatus: BloodContinuityStatus = .freshContext

    private(set) var currentURL: URL?
    private(set) var pageTitle: String?
    private(set) var isLoading = false
    private(set) var canGoBack = false
    private(set) var canGoForward = false
    private(set) var failure: NavigationFailure?
    private(set) var isBlockedByPolicy = false
    private(set) var isVisible = false
    private(set) var isClosed = false

    // MARK: - Native Shared-Memory Surface State (Blood)

    private(set) var nativeSurface: BloodNativeSurface?
    private(set) var latestSurfaceFrame: BloodNativeSurfaceFrame?
    private(set) var renderedSurfaceFrameCount: UInt64 = 0
    private var surfaceGeneration: UInt64 = 0
    private var cachedSnapshotKey: (generation: UInt64, sequence: UInt64)?
    private var cachedSnapshotImage: NSImage?
    private var surfaceResizeInFlight = false

    /// True once at least one live frame has been produced for this tab.
    var hasRenderedFrame: Bool {
        return latestSurfaceFrame != nil && nativeSurface?.isClosed == false
    }

    /// On-demand image representation of the latest frame (used for tab
    /// previews and compatibility tests). For Blood tabs this reads directly
    /// from the already-mapped shared-memory pixel buffer — zero IPC, zero PNG.
    var latestImage: NSImage? {
        guard let surface = nativeSurface, let frame = latestSurfaceFrame, !surface.isClosed else {
            return nil
        }
        if let key = cachedSnapshotKey,
           key.generation == frame.generation,
           key.sequence == frame.sequence,
           let cached = cachedSnapshotImage {
            return cached
        }
        let image = surface.makeSnapshotImage(slot: frame.slot)
        cachedSnapshotKey = (frame.generation, frame.sequence)
        cachedSnapshotImage = image
        return image
    }

    private var historyEntries: [HistoryEntry] = []
    private var historyIndex: Int = -1
    private var viewportWidth: Int = 1024
    private var viewportHeight: Int = 720
    private var viewportScale: Double = 2.0
    private var appliedViewport: (width: Int, height: Int, scale: Double)?

    private var bootstrapTask: Task<String, Error>?
    private var resizeTask: Task<Void, Never>?
    private var pendingWheelX: Double = 0
    private var pendingWheelY: Double = 0
    private var pendingWheelPoint: NSPoint = .zero
    private var wheelTask: Task<Void, Never>?
    private var pendingMovePoint: NSPoint?
    private var pendingMoveModifiers: Int = 0
    private var moveTask: Task<Void, Never>?
    private var inputTailTask: Task<Void, Never>?

    var onStateChange: ((StateChange) -> Void)?
    var onNativeFrame: ((BloodNativeSurface, BloodNativeSurfaceFrame) -> Void)?

    init(
        service: BloodEngineService = .shared,
        continuityScope: BloodContinuityScope? = nil,
        continuityPolicy: BloodContinuityPolicy = .disabled
    ) {
        self.service = service
        self.continuityScope = continuityScope
        if let scope = continuityScope {
            if continuityPolicy.sharesAcrossProfile && (scope.isPrivateProfile || scope.profileID.isEmpty) {
                self.continuityPolicy = .disabled
            } else {
                self.continuityPolicy = continuityPolicy
            }
        } else {
            self.continuityPolicy = .disabled
        }
        service.register(self)
    }

    // MARK: - Navigation

    func navigate(to url: URL) {
        guard !isClosed else { return }

        switch BloodURLPolicy.validate(url) {
        case .block(let reason):
            currentURL = url
            isLoading = false
            isBlockedByPolicy = true
            failure = NavigationFailure(
                title: "Blocked by \(engineName) Engine isolation",
                message: "\(reason) Use Return to WebKit if you want to open this address in Barc's default engine.",
                isRetryable: false
            )
            emitState()
            return

        case .allow(let safeURL):
            currentURL = safeURL
            isBlockedByPolicy = false
            failure = nil
            isLoading = true
            emitState()

            Task { [weak self] in
                await self?.performNavigate(to: safeURL)
            }
        }
    }

    func reload() {
        guard !isClosed else { return }
        if let currentURL, isBlockedByPolicy {
            navigate(to: currentURL)
            return
        }
        guard sessionId != nil || currentURL != nil else { return }

        failure = nil
        isBlockedByPolicy = false
        isLoading = true
        emitState()

        Task { [weak self] in
            guard let self else { return }
            do {
                if self.sessionId == nil, let url = self.currentURL {
                    await self.performNavigate(to: url)
                    return
                }
                let sid = try await self.ensureAttachedSession()
                _ = try await self.send(method: "Page.reload", params: [:], sessionId: sid)
            } catch {
                self.recordTransportFailure(error, for: self.currentURL)
            }
        }
    }

    func stopLoading() {
        guard !isClosed, let sid = sessionId else { return }
        isLoading = false
        emitState()
        Task { [weak self] in
            guard let self else { return }
            _ = try? await self.send(method: "Page.stopLoading", params: [:], sessionId: sid)
            self.requestSurfaceFrame()
        }
    }

    func goBack() {
        guard !isClosed, canGoBack, let sid = sessionId else { return }
        let targetIndex = historyIndex - 1
        guard historyEntries.indices.contains(targetIndex) else { return }
        let entry = historyEntries[targetIndex]
        navigateHistory(entryID: entry.id, sessionId: sid)
    }

    func goForward() {
        guard !isClosed, canGoForward, let sid = sessionId else { return }
        let targetIndex = historyIndex + 1
        guard historyEntries.indices.contains(targetIndex) else { return }
        let entry = historyEntries[targetIndex]
        navigateHistory(entryID: entry.id, sessionId: sid)
    }

    private func navigateHistory(entryID: Int, sessionId sid: String) {
        isLoading = true
        failure = nil
        isBlockedByPolicy = false
        emitState()
        Task { [weak self] in
            guard let self else { return }
            do {
                _ = try await self.send(
                    method: "Page.navigateToHistoryEntry",
                    params: ["entryId": entryID],
                    sessionId: sid
                )
                await self.syncPageMetadata(sessionId: sid)
                self.isLoading = false
                self.emitState()
                self.requestSurfaceFrame()
            } catch {
                self.recordTransportFailure(error, for: self.currentURL)
            }
        }
    }

    // MARK: - Visibility & Resize

    func setVisible(_ visible: Bool) {
        guard isVisible != visible else { return }
        isVisible = visible
        if !visible {
            resizeTask?.cancel()
            resizeTask = nil
        }
        guard !isClosed, sessionId != nil else { return }

        Task { [weak self] in
            guard let self, !self.isClosed, let sid = self.sessionId else { return }
            if visible {
                await self.applyViewportAndSurfaceIfNeeded(sessionId: sid)
            }
            _ = try? await self.send(
                method: "Blood.setSurfaceVisibility",
                params: ["visible": visible],
                sessionId: sid,
                timeoutSeconds: 5.0
            )
        }
    }

    func updateViewport(size: NSSize, backingScale: CGFloat) {
        let width = max(320, min(3840, Int(size.width.rounded())))
        let height = max(240, min(2400, Int(size.height.rounded())))
        let scale = max(1.0, min(2.0, Double(backingScale > 0 ? backingScale : 1.0)))

        guard width != viewportWidth || height != viewportHeight || abs(scale - viewportScale) > 0.01 else {
            return
        }
        viewportWidth = width
        viewportHeight = height
        viewportScale = scale

        guard !isClosed, isVisible, sessionId != nil else { return }
        resizeTask?.cancel()
        let debounceMs = 24
        resizeTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(debounceMs))
            guard !Task.isCancelled, let self, let sid = self.sessionId, self.isVisible else { return }
            await self.applyViewportAndSurfaceIfNeeded(sessionId: sid)
        }
    }

    // MARK: - Interactive Input

    func dispatchMouse(
        type: String,
        x: Double,
        y: Double,
        button: String = "left",
        clickCount: Int = 1,
        modifiers: Int = 0
    ) {
        guard !isClosed, let sid = sessionId else { return }
        let clampedX = max(0, min(Double(viewportWidth), x))
        let clampedY = max(0, min(Double(viewportHeight), y))
        var params: [String: Any] = [
            "type": type,
            "x": clampedX,
            "y": clampedY,
            "modifiers": modifiers
        ]
        if type != "mouseMoved" {
            params["button"] = button
            params["clickCount"] = clickCount
        }
        let paramsBox = BloodCDPObject(params)
        enqueueInput { [weak self] in
            guard let self, !self.isClosed, self.sessionId == sid else { return }
            _ = try? await self.send(method: "Input.dispatchMouseEvent", params: paramsBox.dictionary, sessionId: sid)
        }
    }

    /// Coalesced hover pointer movement for interactive CSS `:hover` and JS pointer events.
    func dispatchHoverMove(to point: NSPoint, modifiers: Int = 0) {
        guard !isClosed, isVisible, sessionId != nil else { return }
        pendingMovePoint = point
        pendingMoveModifiers = modifiers
        guard moveTask == nil else { return }
        moveTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(16))
            guard let self else { return }
            self.moveTask = nil
            guard !self.isClosed, self.isVisible, let sid = self.sessionId,
                  let pt = self.pendingMovePoint else { return }
            self.pendingMovePoint = nil
            let clampedX = max(0, min(Double(self.viewportWidth), Double(pt.x)))
            let clampedY = max(0, min(Double(self.viewportHeight), Double(pt.y)))
            _ = try? await self.send(
                method: "Input.dispatchMouseEvent",
                params: [
                    "type": "mouseMoved",
                    "x": clampedX,
                    "y": clampedY,
                    "modifiers": self.pendingMoveModifiers
                ],
                sessionId: sid
            )
        }
    }

    func dispatchWheel(at point: NSPoint, deltaX: Double, deltaY: Double) {
        guard !isClosed, sessionId != nil else { return }
        pendingWheelX += deltaX
        pendingWheelY += deltaY
        pendingWheelPoint = point

        guard wheelTask == nil else { return }
        let cadenceMs = 16
        wheelTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(cadenceMs))
            guard let self else { return }
            self.wheelTask = nil
            guard !self.isClosed, let sid = self.sessionId else { return }

            let dx = self.pendingWheelX
            let dy = self.pendingWheelY
            let pt = self.pendingWheelPoint
            self.pendingWheelX = 0
            self.pendingWheelY = 0
            guard abs(dx) > 0.1 || abs(dy) > 0.1 else { return }

            let clampedX = max(0, min(Double(self.viewportWidth), Double(pt.x)))
            let clampedY = max(0, min(Double(self.viewportHeight), Double(pt.y)))
            _ = try? await self.send(
                method: "Input.dispatchMouseEvent",
                params: [
                    "type": "mouseWheel",
                    "x": clampedX,
                    "y": clampedY,
                    "deltaX": dx,
                    "deltaY": dy
                ],
                sessionId: sid
            )
        }
    }

    func insertText(_ text: String) {
        guard !isClosed, !text.isEmpty, let sid = sessionId else { return }
        enqueueInput { [weak self] in
            guard let self, !self.isClosed, self.sessionId == sid else { return }
            _ = try? await self.send(method: "Input.insertText", params: ["text": text], sessionId: sid)
        }
    }

    func dispatchKey(
        key: String,
        code: String,
        windowsVirtualKeyCode: Int,
        text: String? = nil,
        modifiers: Int = 0
    ) {
        guard !isClosed, let sid = sessionId else { return }
        var downParams: [String: Any] = [
            "type": "keyDown",
            "key": key,
            "code": code,
            "windowsVirtualKeyCode": windowsVirtualKeyCode,
            "nativeVirtualKeyCode": windowsVirtualKeyCode,
            "modifiers": modifiers
        ]
        if let text, !text.isEmpty {
            downParams["text"] = text
            downParams["unmodifiedText"] = text
        }
        let upParams: [String: Any] = [
            "type": "keyUp",
            "key": key,
            "code": code,
            "windowsVirtualKeyCode": windowsVirtualKeyCode,
            "nativeVirtualKeyCode": windowsVirtualKeyCode,
            "modifiers": modifiers
        ]
        let downBox = BloodCDPObject(downParams)
        let upBox = BloodCDPObject(upParams)
        enqueueInput { [weak self] in
            guard let self, !self.isClosed, self.sessionId == sid else { return }
            _ = try? await self.send(method: "Input.dispatchKeyEvent", params: downBox.dictionary, sessionId: sid)
            _ = try? await self.send(method: "Input.dispatchKeyEvent", params: upBox.dictionary, sessionId: sid)
        }
    }

    private func enqueueInput(_ operation: @escaping @MainActor () async -> Void) {
        let previous = inputTailTask
        let next = Task { @MainActor in
            await previous?.value
            await operation()
        }
        inputTailTask = next
    }

    func copySelection() async -> String? {
        guard !isClosed, let sid = sessionId else { return nil }
        guard let result = try? await send(
            method: "Runtime.evaluate",
            params: ["expression": "window.getSelection ? String(window.getSelection()) : ''"],
            sessionId: sid
        ),
              let inner = result["result"] as? [String: Any],
              let value = inner["value"] as? String,
              !value.isEmpty
        else { return nil }
        return value
    }

    func selectAll() {
        guard !isClosed, let sid = sessionId else { return }
        Task { [weak self] in
            guard let self else { return }
            _ = try? await self.send(
                method: "Runtime.evaluate",
                params: ["expression": "document.execCommand && document.execCommand('selectAll')"],
                sessionId: sid
            )
            self.requestSurfaceFrame()
        }
    }

    /// Evaluates a JavaScript expression inside this Blood tab (used for verification & inspection).
    func evaluateJavaScript(_ expression: String) async throws -> Any? {
        let sid = try await ensureAttachedSession()
        let result = try await send(
            method: "Runtime.evaluate",
            params: ["expression": expression, "returnByValue": true],
            sessionId: sid
        )
        let inner = result["result"] as? [String: Any]
        return inner?["value"]
    }

    /// Queries the engine's native surface telemetry (`Blood.getSurfaceStats`).
    func queryNativeSurfaceStats() async -> [String: Any]? {
        guard !isClosed, let sid = sessionId else { return nil }
        return (try? await send(
            method: "Blood.getSurfaceStats",
            params: [:],
            sessionId: sid,
            timeoutSeconds: 5.0
        ))?.dictionary
    }

    // MARK: - Teardown, Continuity Suspend & Crash Recovery

    /// Temporarily tears down this Blood tab's loaded page, popups, workers,
    /// and shared-memory surface while retaining its existing in-memory Blood
    /// `BrowserContext` in `BloodEngineService` for same-tab, same-profile
    /// return from WebKit.
    ///
    /// Only active when the session was created with an opt-in
    /// `continuityScope` and enabled `continuityPolicy`. Otherwise falls back
    /// to permanent `close()` and returns `false`.
    @discardableResult
    func suspendRetainingContext() -> Bool {
        guard !isClosed else { return false }
        guard continuityPolicy.isEnabled, let scope = continuityScope else {
            close()
            return false
        }

        if continuityPolicy.sharesAcrossProfile {
            return closeRetainingSharedProfile(scope: scope).retained
        }

        // If this session never attached (for example, it was blocked by URL
        // policy before bootstrapping), preserve any already-retained context
        // for this scope without starting or tearing down Blood.
        guard let ctxId = browserContextId, !ctxId.isEmpty else {
            let preservedExisting = service.hasRetainedContext(for: scope)
            closeSessionWithoutDiscardingScope()
            return preservedExisting
        }

        guard let activeClient = client, activeClient.isAlive else {
            close()
            return false
        }

        isClosed = true
        isVisible = false
        bootstrapTask?.cancel()
        bootstrapTask = nil
        resizeTask?.cancel()
        resizeTask = nil
        wheelTask?.cancel()
        wheelTask = nil
        moveTask?.cancel()
        moveTask = nil
        inputTailTask?.cancel()
        inputTailTask = nil
        onNativeFrame = nil
        onStateChange = nil

        let tid = targetId
        let sid = sessionId
        let existingSurface = nativeSurface

        client = nil
        targetId = nil
        browserContextId = nil
        sessionId = nil
        nativeSurface = nil
        latestSurfaceFrame = nil
        cachedSnapshotKey = nil
        cachedSnapshotImage = nil

        if let sid {
            activeClient.setEventHandler(forSession: sid, handler: nil)
        }

        // Immediately release Barc's Metal buffer and mmap so zero pixel memory
        // remains allocated while the tab is in WebKit.
        existingSurface?.close()

        let teardownTask = Task.detached(priority: .utility) {
            await BloodEngineService.closeAllTargets(
                in: ctxId,
                primaryTargetId: tid,
                primarySessionId: sid,
                on: activeClient
            )
        }

        // Register retention BEFORE unregistering the active session so the
        // service never sees zero work and never schedules idle shutdown.
        let retained = service.retainContext(
            ctxId,
            for: scope,
            client: activeClient,
            maxRetentionDuration: continuityPolicy.maxRetentionDuration,
            pendingTargetCloseTask: teardownTask
        )

        service.unregister(sessionID: id)

        if !retained {
            Task.detached(priority: .utility) {
                _ = await teardownTask.value
                await BloodEngineService.disposeBrowserContext(ctxId, on: activeClient)
            }
            return false
        }

        return true
    }

    /// Async variant of `suspendRetainingContext()` that awaits completion of
    /// Blood's state flush, surface detach, and target close before returning.
    @discardableResult
    func suspendRetainingContextAndWait() async -> Bool {
        guard !isClosed else { return false }
        guard continuityPolicy.isEnabled, let scope = continuityScope else {
            await closeAndWait()
            return false
        }
        if continuityPolicy.sharesAcrossProfile {
            let outcome = closeRetainingSharedProfile(scope: scope)
            await outcome.teardownTask?.value
            return outcome.retained
        }
        let retained = suspendRetainingContext()
        if retained {
            await service.waitForPendingRetainedTeardown(for: scope)
        }
        return retained
    }

    /// Permanently closes this Blood tab session.
    ///
    /// - In `.disabled` or same-tab `.enabled(...)` modes, disposes its
    ///   `BrowserContext` and clears any same-tab retained context.
    /// - In `.sharedProfile` mode, closes only this tab's target (or sweeps
    ///   remaining targets if this was the last live tab) while keeping the
    ///   non-private profile's shared `BrowserContext` alive.
    func close() {
        guard !isClosed else { return }
        if continuityPolicy.sharesAcrossProfile, let scope = continuityScope {
            _ = closeRetainingSharedProfile(scope: scope)
            return
        }
        if let scope = continuityScope {
            service.discardRetainedContext(for: scope)
        }
        performPermanentClose()
    }

    /// Async variant of `close()` that awaits target close (and context
    /// disposal in non-shared modes) before returning.
    func closeAndWait() async {
        guard !isClosed else { return }
        if continuityPolicy.sharesAcrossProfile, let scope = continuityScope {
            let outcome = closeRetainingSharedProfile(scope: scope)
            await outcome.teardownTask?.value
            return
        }
        if let scope = continuityScope {
            await service.discardRetainedContextAndWait(for: scope)
        }
        let teardown = performPermanentClose()
        await teardown?.value
    }

    private func closeRetainingSharedProfile(
        scope: BloodContinuityScope
    ) -> (retained: Bool, teardownTask: Task<Void, Never>?) {
        guard !isClosed else { return (false, nil) }

        guard let leaseGen = sharedProfileLeaseGeneration else {
            let preservedExisting = service.hasSharedProfileContext(forProfileID: scope.profileID)
            closeSessionWithoutDiscardingScope()
            return (preservedExisting, nil)
        }

        isClosed = true
        isVisible = false
        bootstrapTask?.cancel()
        bootstrapTask = nil
        resizeTask?.cancel()
        resizeTask = nil
        wheelTask?.cancel()
        wheelTask = nil
        moveTask?.cancel()
        moveTask = nil
        inputTailTask?.cancel()
        inputTailTask = nil
        onNativeFrame = nil
        onStateChange = nil

        let activeClient = client
        let tid = targetId
        let sid = sessionId
        let existingSurface = nativeSurface

        sharedProfileLeaseGeneration = nil
        client = nil
        targetId = nil
        browserContextId = nil
        sessionId = nil
        nativeSurface = nil
        latestSurfaceFrame = nil
        cachedSnapshotKey = nil
        cachedSnapshotImage = nil

        if let sid {
            activeClient?.setEventHandler(forSession: sid, handler: nil)
        }

        // Immediately release Barc's Metal buffer and mmap so zero pixel memory
        // remains allocated after this tab closes or suspends.
        existingSurface?.close()

        // Release lease BEFORE unregistering the active session so the service
        // keeps the shared profile alive and never triggers premature shutdown.
        let result = service.releaseSharedProfileLease(
            forProfileID: scope.profileID,
            generation: leaseGen,
            sessionID: id,
            targetId: tid,
            sessionId: sid,
            client: activeClient
        )

        service.unregister(sessionID: id)
        return result
    }

    private func closeSessionWithoutDiscardingScope() {
        guard !isClosed else { return }
        isClosed = true
        isVisible = false
        bootstrapTask?.cancel()
        bootstrapTask = nil
        resizeTask?.cancel()
        resizeTask = nil
        wheelTask?.cancel()
        wheelTask = nil
        moveTask?.cancel()
        moveTask = nil
        inputTailTask?.cancel()
        inputTailTask = nil
        onNativeFrame = nil
        onStateChange = nil
        nativeSurface?.close()
        nativeSurface = nil
        latestSurfaceFrame = nil
        cachedSnapshotKey = nil
        cachedSnapshotImage = nil
        client = nil
        targetId = nil
        browserContextId = nil
        sessionId = nil
        service.unregister(sessionID: id)
    }

    @discardableResult
    private func performPermanentClose() -> Task<Void, Never>? {
        isClosed = true
        isVisible = false
        bootstrapTask?.cancel()
        bootstrapTask = nil
        resizeTask?.cancel()
        resizeTask = nil
        wheelTask?.cancel()
        wheelTask = nil
        moveTask?.cancel()
        moveTask = nil
        inputTailTask?.cancel()
        inputTailTask = nil
        onNativeFrame = nil

        let activeClient = client
        let tid = targetId
        let ctxId = browserContextId
        let sid = sessionId
        let existingSurface = nativeSurface

        client = nil
        targetId = nil
        browserContextId = nil
        sessionId = nil
        nativeSurface = nil
        latestSurfaceFrame = nil
        cachedSnapshotKey = nil
        cachedSnapshotImage = nil

        if let sid {
            activeClient?.setEventHandler(forSession: sid, handler: nil)
        }

        service.unregister(sessionID: id)

        // Immediately release Barc's Metal buffer and mmap; the Blood page process
        // keeps its own independent mapping until Blood.detachSurface or exit.
        existingSurface?.close()

        guard let activeClient, activeClient.isAlive, tid != nil || ctxId != nil || sid != nil else {
            return nil
        }

        return Task.detached(priority: .utility) {
            if let sid {
                _ = try? await activeClient.send(
                    method: "Blood.detachSurface",
                    params: [:],
                    sessionId: sid,
                    timeoutSeconds: 2.0
                )
            }
            if let tid {
                _ = try? await activeClient.send(
                    method: "Target.closeTarget",
                    params: ["targetId": tid],
                    timeoutSeconds: 4.0
                )
            }
            if let ctxId {
                _ = try? await activeClient.send(
                    method: "Target.disposeBrowserContext",
                    params: ["browserContextId": ctxId],
                    timeoutSeconds: 4.0
                )
            }
        }
    }

    func handleEngineCrash(detail: String?) {
        guard !isClosed else { return }
        resetSessionHandles()
        isLoading = false
        failure = NavigationFailure(
            title: "\(engineName) engine stopped",
            message: detail ?? "The experimental \(engineName) helper exited unexpectedly. Try again or return to WebKit.",
            isRetryable: true
        )
        emitState()
    }

    func handleServiceShutdown() {
        resetSessionHandles()
    }

    func handleSharedProfileDiscarded(generation: UInt64) {
        guard !isClosed, sharedProfileLeaseGeneration == generation else { return }
        sharedProfileLeaseGeneration = nil
        resetSessionHandles()
    }

    // MARK: - Internal CDP Lifecycle

    private func resetSessionHandles() {
        if let sid = sessionId {
            client?.setEventHandler(forSession: sid, handler: nil)
        }
        bootstrapTask?.cancel()
        bootstrapTask = nil
        resizeTask?.cancel()
        resizeTask = nil
        moveTask?.cancel()
        moveTask = nil
        nativeSurface?.close()
        nativeSurface = nil
        latestSurfaceFrame = nil
        cachedSnapshotKey = nil
        cachedSnapshotImage = nil
        sharedProfileLeaseGeneration = nil
        client = nil
        browserContextId = nil
        targetId = nil
        sessionId = nil
        appliedViewport = nil
    }

    private func ensureAttachedSession() async throws -> String {
        if let sid = sessionId, let client, client.isAlive {
            return sid
        }
        if let existing = bootstrapTask {
            return try await existing.value
        }

        let task = Task<String, Error> { @MainActor [weak self] in
            guard let self, !self.isClosed else { throw BloodCDPError.transportClosed(nil) }

            if self.continuityPolicy.sharesAcrossProfile, let scope = self.continuityScope {
                return try await self.attachSharedProfileSession(scope: scope)
            }

            let claim: BloodRetainedContextClaim
            if self.continuityPolicy.isEnabled, let scope = self.continuityScope {
                claim = self.service.claimRetainedContext(for: scope)
            } else {
                claim = .none
            }

            var retainedToAttempt: (contextId: String, expectedClient: BloodCDPClient)?
            var fallbackReason: String?

            switch claim {
            case .none:
                break
            case .invalidated(let reason):
                fallbackReason = reason
            case .retained(let retainedCtxId, let retainedClient, let pendingClose):
                let closed = await pendingClose?.value ?? true
                guard !self.isClosed, !Task.isCancelled else {
                    if retainedClient.isAlive {
                        await BloodEngineService.disposeBrowserContext(retainedCtxId, on: retainedClient)
                    }
                    throw BloodCDPError.transportClosed(nil)
                }
                if !closed {
                    fallbackReason = "Could not confirm the previous Blood page closed."
                } else if retainedClient.isAlive {
                    retainedToAttempt = (retainedCtxId, retainedClient)
                } else {
                    fallbackReason = "Blood helper restarted while this tab was in WebKit."
                }
            }

            let client = try self.service.ensureClient(
                initialWidth: self.viewportWidth,
                initialHeight: self.viewportHeight
            )
            self.client = client

            var createdContextId: String?
            var createdTargetId: String?
            var reusedRetainedContext = false

            do {
                if let attempt = retainedToAttempt, attempt.expectedClient === client, client.isAlive {
                    do {
                        let targetParams: [String: Any] = ["url": "about:blank", "browserContextId": attempt.contextId]
                        let targetRes = try await client.send(method: "Target.createTarget", paramsBox: BloodCDPObject(targetParams))
                        guard let tid = targetRes["targetId"] as? String, !tid.isEmpty else {
                            throw BloodCDPError.invalidResponse(method: "Target.createTarget")
                        }
                        createdContextId = attempt.contextId
                        createdTargetId = tid
                        reusedRetainedContext = true
                    } catch let error as BloodCDPError {
                        // Only fall back to a fresh context when Blood rejected
                        // the retained context ID itself while the transport is
                        // still healthy; propagate transport/timeout errors.
                        if case .protocolError = error, client.isAlive {
                            fallbackReason = error.localizedDescription
                        } else {
                            throw error
                        }
                    }
                } else if retainedToAttempt != nil, fallbackReason == nil {
                    fallbackReason = "Blood helper restarted while this tab was in WebKit."
                }

                if createdTargetId == nil {
                    // Allocate a fresh per-tab BrowserContext so cookies/storage never
                    // cross tabs and never touch Barc's profiles.
                    let ctxRes = try await client.send(method: "Target.createBrowserContext", params: [:])
                    guard let contextID = ctxRes["browserContextId"] as? String, !contextID.isEmpty else {
                        throw BloodCDPError.invalidResponse(method: "Target.createBrowserContext")
                    }
                    createdContextId = contextID
                    let targetParams: [String: Any] = ["url": "about:blank", "browserContextId": contextID]
                    let targetRes = try await client.send(method: "Target.createTarget", paramsBox: BloodCDPObject(targetParams))
                    guard let tid = targetRes["targetId"] as? String, !tid.isEmpty else {
                        throw BloodCDPError.invalidResponse(method: "Target.createTarget")
                    }
                    createdTargetId = tid
                }

                guard !self.isClosed, !Task.isCancelled else {
                    throw BloodCDPError.transportClosed(nil)
                }

                guard let contextID = createdContextId, let tid = createdTargetId else {
                    throw BloodCDPError.invalidResponse(method: "Target.createTarget")
                }

                self.browserContextId = contextID
                self.targetId = tid

                if reusedRetainedContext {
                    self.continuityStatus = .reattachedRetainedContext(browserContextId: contextID)
                } else if let fallbackReason {
                    self.continuityStatus = .fellBackToFreshContext(reason: fallbackReason)
                } else {
                    self.continuityStatus = .freshContext
                }

                let attachRes = try await client.send(
                    method: "Target.attachToTarget",
                    paramsBox: BloodCDPObject(["targetId": tid, "flatten": true])
                )
                guard let sid = attachRes["sessionId"] as? String, !sid.isEmpty else {
                    throw BloodCDPError.invalidResponse(method: "Target.attachToTarget")
                }
                self.sessionId = sid

                client.setEventHandler(forSession: sid) { [weak self] event in
                    Task { @MainActor [weak self] in
                        self?.handleCDPEvent(event)
                    }
                }

                _ = try await client.send(method: "Page.enable", params: [:], sessionId: sid)
                await self.applyViewportIfNeeded(sessionId: sid)

                try await self.verifyAndAttachNativeSurface(sessionId: sid)
                self.emitState()
                return sid
            } catch {
                // Clean up any target/context opened during a failed or cancelled bootstrap.
                let cleanupTid = createdTargetId
                let cleanupCtx = createdContextId
                if client.isAlive, cleanupTid != nil || cleanupCtx != nil {
                    Task.detached(priority: .utility) {
                        if let cleanupTid {
                            _ = try? await client.send(
                                method: "Target.closeTarget",
                                params: ["targetId": cleanupTid],
                                timeoutSeconds: 3.0
                            )
                        }
                        if let cleanupCtx {
                            await BloodEngineService.disposeBrowserContext(cleanupCtx, on: client)
                        }
                    }
                }
                throw error
            }
        }

        bootstrapTask = task
        do {
            let sid = try await task.value
            bootstrapTask = nil
            return sid
        } catch {
            bootstrapTask = nil
            resetSessionHandles()
            throw error
        }
    }

    private func attachSharedProfileSession(scope: BloodContinuityScope) async throws -> String {
        let profileID = scope.profileID
        var lease = try await service.acquireSharedProfileLease(
            forProfileID: profileID,
            sessionID: id,
            initialWidth: viewportWidth,
            initialHeight: viewportHeight
        )

        guard !isClosed, !Task.isCancelled else {
            service.releaseSharedProfileLease(
                forProfileID: profileID,
                generation: lease.generation,
                sessionID: id,
                targetId: nil,
                sessionId: nil,
                client: lease.client
            )
            throw BloodCDPError.transportClosed(nil)
        }

        var activeClient = lease.client
        self.client = activeClient
        self.sharedProfileLeaseGeneration = lease.generation

        var createdTargetId: String?
        var effectiveContextId = lease.browserContextId
        var effectiveWasExisting = lease.wasExistingContext
        var fallbackReason = lease.fallbackReason

        do {
            do {
                let targetParams: [String: Any] = [
                    "url": "about:blank",
                    "browserContextId": effectiveContextId
                ]
                let targetRes = try await activeClient.send(
                    method: "Target.createTarget",
                    paramsBox: BloodCDPObject(targetParams)
                )
                guard let tid = targetRes["targetId"] as? String, !tid.isEmpty else {
                    throw BloodCDPError.invalidResponse(method: "Target.createTarget")
                }
                createdTargetId = tid
            } catch let error as BloodCDPError {
                if case .protocolError = error, activeClient.isAlive {
                    guard !isClosed, !Task.isCancelled else {
                        throw BloodCDPError.transportClosed(nil)
                    }
                    let reason = error.localizedDescription
                    let replacement = try await service.replaceInvalidatedSharedProfileLease(
                        forProfileID: profileID,
                        failedGeneration: lease.generation,
                        sessionID: id,
                        reason: reason,
                        initialWidth: viewportWidth,
                        initialHeight: viewportHeight
                    )
                    guard !isClosed, !Task.isCancelled else {
                        service.releaseSharedProfileLease(
                            forProfileID: profileID,
                            generation: replacement.generation,
                            sessionID: id,
                            targetId: nil,
                            sessionId: nil,
                            client: replacement.client
                        )
                        throw BloodCDPError.transportClosed(nil)
                    }
                    lease = replacement
                    activeClient = replacement.client
                    self.client = activeClient
                    self.sharedProfileLeaseGeneration = replacement.generation
                    effectiveContextId = replacement.browserContextId
                    effectiveWasExisting = false
                    fallbackReason = replacement.fallbackReason ?? reason

                    let targetParams: [String: Any] = [
                        "url": "about:blank",
                        "browserContextId": effectiveContextId
                    ]
                    let targetRes = try await activeClient.send(
                        method: "Target.createTarget",
                        paramsBox: BloodCDPObject(targetParams)
                    )
                    guard let tid = targetRes["targetId"] as? String, !tid.isEmpty else {
                        throw BloodCDPError.invalidResponse(method: "Target.createTarget")
                    }
                    createdTargetId = tid
                } else {
                    throw error
                }
            }

            guard !isClosed, !Task.isCancelled else {
                throw BloodCDPError.transportClosed(nil)
            }
            guard let tid = createdTargetId else {
                throw BloodCDPError.invalidResponse(method: "Target.createTarget")
            }
            guard service.isSharedProfileLeaseValid(forProfileID: profileID, generation: lease.generation) else {
                throw BloodCDPError.transportClosed("Shared Blood profile was reset while attaching.")
            }

            self.browserContextId = effectiveContextId
            self.targetId = tid

            if let fallbackReason {
                self.continuityStatus = .fellBackToFreshContext(reason: fallbackReason)
            } else if effectiveWasExisting {
                self.continuityStatus = .reattachedRetainedContext(browserContextId: effectiveContextId)
            } else {
                self.continuityStatus = .freshContext
            }

            let attachRes = try await activeClient.send(
                method: "Target.attachToTarget",
                paramsBox: BloodCDPObject(["targetId": tid, "flatten": true])
            )
            guard let sid = attachRes["sessionId"] as? String, !sid.isEmpty else {
                throw BloodCDPError.invalidResponse(method: "Target.attachToTarget")
            }
            self.sessionId = sid

            activeClient.setEventHandler(forSession: sid) { [weak self] event in
                Task { @MainActor [weak self] in
                    self?.handleCDPEvent(event)
                }
            }

            _ = try await activeClient.send(method: "Page.enable", params: [:], sessionId: sid)
            await self.applyViewportIfNeeded(sessionId: sid)

            try await self.verifyAndAttachNativeSurface(sessionId: sid)

            guard !isClosed, !Task.isCancelled,
                  service.isSharedProfileLeaseValid(forProfileID: profileID, generation: lease.generation) else {
                throw BloodCDPError.transportClosed(nil)
            }

            self.emitState()
            return sid
        } catch {
            // Never dispose the shared BrowserContext on a single tab's failed
            // or cancelled attach; close only this tab's target and release lease.
            let cleanupTid = createdTargetId ?? self.targetId
            let cleanupSid = self.sessionId
            let leaseGen = self.sharedProfileLeaseGeneration
            self.sharedProfileLeaseGeneration = nil
            if let cleanupSid {
                activeClient.setEventHandler(forSession: cleanupSid, handler: nil)
            }
            if let leaseGen {
                service.releaseSharedProfileLease(
                    forProfileID: profileID,
                    generation: leaseGen,
                    sessionID: id,
                    targetId: cleanupTid,
                    sessionId: cleanupSid,
                    client: activeClient
                )
            } else if activeClient.isAlive, cleanupTid != nil || cleanupSid != nil {
                // Close any target created after close() already released our lease.
                service.releaseSharedProfileLease(
                    forProfileID: profileID,
                    generation: lease.generation,
                    sessionID: id,
                    targetId: cleanupTid,
                    sessionId: cleanupSid,
                    client: activeClient
                )
            }
            throw error
        }
    }

    private func verifyAndAttachNativeSurface(sessionId sid: String) async throws {
        let caps: BloodCDPObject
        do {
            caps = try await send(
                method: "Blood.getNativeSurfaceCapabilities",
                params: [:],
                sessionId: sid,
                timeoutSeconds: 8.0
            )
        } catch {
            throw BloodCDPError.nativeSurfaceUnsupported(
                "The configured Blood helper does not expose Barc's native surface protocol. Build the window helper with Tools/blood-native/build-blood-native.sh. Screenshot fallback is disabled."
            )
        }

        let enabled = caps["enabled"] as? Bool ?? false
        let version = caps["protocolVersion"] as? Int ?? 0
        guard enabled && version == Int(BloodNativeSurface.Layout.version) else {
            throw BloodCDPError.nativeSurfaceUnsupported(
                "Native shared-memory surface protocol v\(BloodNativeSurface.Layout.version) is required (got enabled=\(enabled), version=\(version)). Screenshot fallback is disabled."
            )
        }

        let pixelW = Int((Double(viewportWidth) * viewportScale).rounded(.up))
        let pixelH = Int((Double(viewportHeight) * viewportScale).rounded(.up))
        try await attachOrResizeNativeSurface(
            sessionId: sid,
            requiredPixelWidth: pixelW,
            requiredPixelHeight: pixelH
        )
    }

    private func attachOrResizeNativeSurface(
        sessionId sid: String,
        requiredPixelWidth: Int,
        requiredPixelHeight: Int
    ) async throws {
        guard let client, client.isAlive else {
            throw BloodCDPError.transportClosed(nil)
        }

        if let current = nativeSurface, !current.isClosed,
           current.canFit(pixelWidth: requiredPixelWidth, pixelHeight: requiredPixelHeight) {
            return
        }

        let nextGen = surfaceGeneration + 1
        surfaceGeneration = nextGen

        let allocW = min(BloodNativeSurface.Layout.maxDimension, max(256, requiredPixelWidth))
        let allocH = min(BloodNativeSurface.Layout.maxDimension, max(256, requiredPixelHeight))
        let newSurface = try BloodNativeSurface(
            cacheDirectory: client.cacheDirectory,
            tabID: id,
            generation: nextGen,
            pixelWidth: allocW,
            pixelHeight: allocH
        )

        do {
            _ = try await send(
                method: "Blood.attachSurface",
                params: [
                    "path": newSurface.fileURL.path,
                    "token": newSurface.tokenString,
                    "generation": Int(nextGen),
                    "visible": isVisible,
                    "targetFps": 60
                ],
                sessionId: sid,
                timeoutSeconds: 8.0
            )
        } catch {
            newSurface.close()
            throw error
        }

        // Engine has mmap'd the shared surface; unlink the path immediately so
        // no `.shm` file can ever leak on disk even across abnormal exit.
        newSurface.unlinkBackingFile()

        let previous = nativeSurface
        nativeSurface = newSurface
        previous?.close()
    }

    private func applyViewportAndSurfaceIfNeeded(sessionId sid: String) async {
        let pixelW = Int((Double(viewportWidth) * viewportScale).rounded(.up))
        let pixelH = Int((Double(viewportHeight) * viewportScale).rounded(.up))
        if nativeSurface == nil || nativeSurface?.canFit(pixelWidth: pixelW, pixelHeight: pixelH) == false {
            try? await attachOrResizeNativeSurface(
                sessionId: sid,
                requiredPixelWidth: pixelW,
                requiredPixelHeight: pixelH
            )
        }
        await applyViewportIfNeeded(sessionId: sid)
    }

    private func performNavigate(to url: URL) async {
        do {
            let sid = try await ensureAttachedSession()
            await applyViewportAndSurfaceIfNeeded(sessionId: sid)
            let result = try await send(
                method: "Page.navigate",
                params: ["url": url.absoluteString],
                sessionId: sid
            )
            if let errorText = result["errorText"] as? String, !errorText.isEmpty {
                isLoading = false
                let blocked = errorText.localizedCaseInsensitiveContains("BLOCKED")
                isBlockedByPolicy = blocked
                failure = NavigationFailure(
                    title: blocked ? "Blocked by \(engineName) Engine isolation" : "Couldn't load page in \(engineName) Engine",
                    message: blocked
                        ? "\(engineName) Engine blocked \(url.absoluteString) (\(errorText)). Local files and private networks are disallowed."
                        : "\(engineName) Engine failed to load \(url.absoluteString) (\(errorText)).",
                    isRetryable: !blocked
                )
                emitState()
                return
            }

            await syncPageMetadata(sessionId: sid)
        } catch {
            recordTransportFailure(error, for: url)
        }
    }

    private func handleCDPEvent(_ event: BloodCDPEvent) {
        guard !isClosed else { return }
        switch event.method {
        case "Blood.surfaceFrame":
            handleNativeSurfaceFrameEvent(event.params)

        case "Blood.surfaceNeedsResize":
            handleNativeSurfaceNeedsResizeEvent(event.params)

        case "Page.frameStartedNavigating", "Page.frameStartedLoading":
            if let raw = event.params["url"] as? String, let url = URL(string: raw),
               raw != "about:blank", !BloodURLPolicy.validate(url).isAllowed {
                stopLoading()
                navigate(to: url) // Triggers policy block UI cleanly
                return
            }
            isLoading = true
            emitState()

        case "Page.frameNavigated":
            if let frame = event.params["frame"] as? [String: Any],
               frame["parentId"] == nil,
               let rawURL = frame["url"] as? String,
               rawURL != "about:blank",
               let url = URL(string: rawURL) {
                switch BloodURLPolicy.validate(url) {
                case .allow(let safeURL):
                    currentURL = safeURL
                    failure = nil
                    isBlockedByPolicy = false
                case .block(let reason):
                    // Defense-in-depth if a redirect ever landed off public HTTPS.
                    currentURL = url
                    isLoading = false
                    isBlockedByPolicy = true
                    failure = NavigationFailure(
                        title: "Blocked by \(engineName) Engine isolation",
                        message: "\(reason) Use Return to WebKit to open this address in Barc's default engine.",
                        isRetryable: false
                    )
                    if let sid = sessionId {
                        Task { [weak self] in
                            _ = try? await self?.send(method: "Page.navigate", params: ["url": "about:blank"], sessionId: sid)
                        }
                    }
                    emitState()
                    return
                }
            }
            if let sid = sessionId {
                Task { [weak self] in
                    await self?.syncPageMetadata(sessionId: sid)
                }
            }
            emitState()

        case "Page.loadEventFired", "Page.frameStoppedLoading":
            isLoading = false
            if let sid = sessionId {
                Task { [weak self] in
                    guard let self else { return }
                    await self.syncPageMetadata(sessionId: sid)
                    self.emitState()
                }
            } else {
                emitState()
            }

        default:
            break
        }
    }

    private func handleNativeSurfaceFrameEvent(_ params: [String: Any]) {
        guard let surface = nativeSurface, !surface.isClosed else { return }
        guard let gen = Self.uint64(params["generation"]),
              gen == surface.generation,
              let slot = Self.int(params["slot"]),
              slot >= 0, slot < BloodNativeSurface.Layout.slotCount,
              let seq = Self.uint64(params["seq"]),
              let width = Self.int(params["width"]), width > 0,
              let height = Self.int(params["height"]), height > 0,
              let rowBytes = Self.int(params["rowBytes"]), rowBytes >= width * 4 else {
            return
        }

        let scale = CGFloat(Self.double(params["scale"]) ?? viewportScale)
        let scrollX = CGFloat(Self.double(params["scrollX"]) ?? 0)
        let scrollY = CGFloat(Self.double(params["scrollY"]) ?? 0)
        let timestamp = Self.double(params["timestamp"]) ?? 0

        let hadFrameBefore = latestSurfaceFrame != nil
        let frame = BloodNativeSurfaceFrame(
            generation: gen,
            slot: slot,
            sequence: seq,
            pixelWidth: width,
            pixelHeight: height,
            rowBytes: rowBytes,
            backingScale: max(1.0, scale),
            scrollX: scrollX,
            scrollY: scrollY,
            timestamp: timestamp
        )
        latestSurfaceFrame = frame
        renderedSurfaceFrameCount += 1
        cachedSnapshotKey = nil
        cachedSnapshotImage = nil

        onNativeFrame?(surface, frame)
        if !hadFrameBefore {
            emitState()
        }
    }

    private func handleNativeSurfaceNeedsResizeEvent(_ params: [String: Any]) {
        guard !isClosed, sessionId != nil, !surfaceResizeInFlight else { return }
        let reqW = Self.int(params["requiredWidth"]) ?? Int((Double(viewportWidth) * viewportScale).rounded(.up))
        let reqH = Self.int(params["requiredHeight"]) ?? Int((Double(viewportHeight) * viewportScale).rounded(.up))
        surfaceResizeInFlight = true
        Task { [weak self] in
            guard let self else { return }
            defer { self.surfaceResizeInFlight = false }
            guard !self.isClosed, let sid = self.sessionId else { return }
            do {
                try await self.attachOrResizeNativeSurface(
                    sessionId: sid,
                    requiredPixelWidth: reqW,
                    requiredPixelHeight: reqH
                )
                _ = try? await self.send(
                    method: "Blood.requestSurfaceFrame",
                    params: ["force": true],
                    sessionId: sid,
                    timeoutSeconds: 5.0
                )
            } catch {
                self.recordTransportFailure(error, for: self.currentURL)
            }
        }
    }

    private func syncPageMetadata(sessionId sid: String) async {
        if let hist = try? await send(method: "Page.getNavigationHistory", params: [:], sessionId: sid) {
            let currentIdx = hist["currentIndex"] as? Int ?? -1
            let rawEntries = hist["entries"] as? [[String: Any]] ?? []
            let parsed = rawEntries.compactMap { item -> HistoryEntry? in
                guard let id = item["id"] as? Int, let url = item["url"] as? String else { return nil }
                let title = item["title"] as? String ?? ""
                return HistoryEntry(id: id, url: url, title: title)
            }
            historyEntries = parsed
            historyIndex = currentIdx
            let minIndex = (parsed.first?.url == "about:blank" && parsed.count > 1) ? 1 : 0
            canGoBack = currentIdx > minIndex
            canGoForward = currentIdx >= 0 && currentIdx + 1 < parsed.count

            if parsed.indices.contains(currentIdx) {
                let entry = parsed[currentIdx]
                if entry.url != "about:blank", let parsedURL = URL(string: entry.url),
                   BloodURLPolicy.validate(parsedURL).isAllowed {
                    currentURL = parsedURL
                }
                if !entry.title.isEmpty {
                    pageTitle = entry.title
                }
            }
        }

        if let eval = try? await send(
            method: "Runtime.evaluate",
            params: ["expression": "document.title || ''"],
            sessionId: sid
        ),
           let inner = eval["result"] as? [String: Any],
           let title = inner["value"] as? String,
           !title.isEmpty {
            pageTitle = title
        }
        emitState()
    }

    private func applyViewportIfNeeded(sessionId sid: String) async {
        let target = (width: viewportWidth, height: viewportHeight, scale: viewportScale)
        if let applied = appliedViewport,
           applied.width == target.width,
           applied.height == target.height,
           abs(applied.scale - target.scale) < 0.01 {
            return
        }
        _ = try? await send(
            method: "Emulation.setDeviceMetricsOverride",
            params: [
                "width": target.width,
                "height": target.height,
                "deviceScaleFactor": target.scale,
                "mobile": false
            ],
            sessionId: sid
        )
        appliedViewport = target
    }

    /// Prompts a frame update.
    /// - Blood tabs: asks the engine to publish a fresh raw pixel frame to
    ///   shared memory (`Blood.requestSurfaceFrame`). Never uses screenshots.
    func requestSurfaceFrame() {
        guard !isClosed, isVisible, let sid = sessionId, failure == nil else { return }

        Task { [weak self] in
            guard let self, !self.isClosed, self.isVisible, self.sessionId == sid else { return }
            _ = try? await self.send(
                method: "Blood.requestSurfaceFrame",
                params: ["force": true],
                sessionId: sid,
                timeoutSeconds: 5.0
            )
        }
    }

    private func send(
        method: String,
        params: [String: Any],
        sessionId: String?,
        timeoutSeconds: Double = 25.0
    ) async throws -> BloodCDPObject {
        guard let client, client.isAlive else {
            throw BloodCDPError.transportClosed(nil)
        }
        return try await client.send(
            method: method,
            paramsBox: BloodCDPObject(params),
            sessionId: sessionId,
            timeoutSeconds: timeoutSeconds
        )
    }

    private func recordTransportFailure(_ error: Error, for url: URL?) {
        guard !isClosed else { return }
        isLoading = false
        isBlockedByPolicy = false
        failure = NavigationFailure(
            title: "Experimental \(engineName) Engine error",
            message: error.localizedDescription,
            isRetryable: true
        )
        emitState()
    }

    private func emitState() {
        onStateChange?(StateChange(
            url: currentURL,
            title: pageTitle,
            isLoading: isLoading,
            canGoBack: canGoBack,
            canGoForward: canGoForward,
            failure: failure,
            isBlockedByPolicy: isBlockedByPolicy,
            continuityStatus: continuityStatus,
            continuityPolicy: continuityPolicy
        ))
    }

    private static func uint64(_ value: Any?) -> UInt64? {
        if let n = value as? UInt64 { return n }
        if let n = value as? Int, n >= 0 { return UInt64(n) }
        if let n = value as? NSNumber, n.int64Value >= 0 { return n.uint64Value }
        if let s = value as? String { return UInt64(s) }
        return nil
    }

    private static func int(_ value: Any?) -> Int? {
        if let n = value as? Int { return n }
        if let n = value as? NSNumber { return n.intValue }
        if let s = value as? String { return Int(s) }
        return nil
    }

    private static func double(_ value: Any?) -> Double? {
        if let n = value as? Double { return n }
        if let n = value as? NSNumber { return n.doubleValue }
        if let s = value as? String { return Double(s) }
        return nil
    }
}
