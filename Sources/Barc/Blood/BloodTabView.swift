import AppKit
import QuartzCore

/// Interactive canvas that presents frames from Blood Browser and forwards
/// pointer, hover, wheel, keyboard, clipboard, resize, backing-scale, and
/// visibility/occlusion events.
///
/// This view is backed
/// directly by a `CAMetalLayer` and renders raw shared-memory pixel surfaces
/// on the GPU with zero PNG/base64 decoding.
@MainActor
final class BloodSurfaceView: NSView {
    private weak var session: BloodTabSession?
    private var metalRenderer: BloodMetalRenderer?
    private var isDragging = false
    private var hoverTrackingArea: NSTrackingArea?
    nonisolated(unsafe) private var windowObservers: [NSObjectProtocol] = []

    var onNativeFramePresented: (() -> Void)?

    init(session: BloodTabSession) {
        self.session = session
        self.metalRenderer = BloodMetalRenderer()
        super.init(frame: .zero)
        wantsLayer = true
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel("Experimental \(session.engineName) page surface")

        session.onNativeFrame = { [weak self] surface, frame in
            self?.presentNativeFrame(surface: surface, frame: frame)
        }
    }

    required init?(coder: NSCoder) {
        fatalError("BloodSurfaceView is created in code only")
    }

    deinit {
        for token in windowObservers {
            NotificationCenter.default.removeObserver(token)
        }
    }

    override func makeBackingLayer() -> CALayer {
        let layer = CAMetalLayer()
        metalRenderer?.attach(to: layer)
        return layer
    }

    /// Top-left coordinate origin so pointer positions map directly to CSS pixels.
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    var hasPresentedNativeFrame: Bool {
        (metalRenderer?.presentedFrameCount ?? 0) > 0 || (session?.hasRenderedFrame == true)
    }

    var presentedNativeFrameCount: UInt64 {
        metalRenderer?.presentedFrameCount ?? 0
    }

    func presentNativeFrame(surface: BloodNativeSurface, frame: BloodNativeSurfaceFrame) {
        if let renderer = metalRenderer {
            let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? frame.backingScale
            if bounds.width > 1, bounds.height > 1 {
                renderer.updateDrawableSize(boundsSize: bounds.size, backingScale: scale)
            }
            _ = renderer.present(surface: surface, frame: frame)
        }
        onNativeFramePresented?()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = hoverTrackingArea {
            removeTrackingArea(existing)
            hoverTrackingArea = nil
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        hoverTrackingArea = area
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        removeWindowObservers()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        installWindowObservers()
        updateVisibilityAndViewport()
    }

    override func viewDidHide() {
        super.viewDidHide()
        session?.setVisible(false)
    }

    override func viewDidUnhide() {
        super.viewDidUnhide()
        updateVisibilityAndViewport()
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        if newSize.width > 1, newSize.height > 1 {
            let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
            metalRenderer?.updateDrawableSize(boundsSize: newSize, backingScale: scale)
        }
        if isEffectiveWindowVisible, newSize.width > 10, newSize.height > 10 {
            let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
            session?.updateViewport(size: newSize, backingScale: scale)
        }
    }

    func updateVisibilityAndViewport() {
        let visible = isEffectiveWindowVisible
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        if bounds.width > 1, bounds.height > 1 {
            metalRenderer?.updateDrawableSize(boundsSize: bounds.size, backingScale: scale)
        }
        if visible, bounds.width > 10, bounds.height > 10 {
            session?.updateViewport(size: bounds.size, backingScale: scale)
        }
        session?.setVisible(visible)
        if visible {
            metalRenderer?.redrawLastFrame()
        }
    }

    private var isEffectiveWindowVisible: Bool {
        guard let window, !isHiddenOrHasHiddenAncestor else { return false }
        if window.isMiniaturized { return false }
        if !window.occlusionState.contains(.visible) && window.isVisible {
            return false
        }
        return true
    }

    private func installWindowObservers() {
        removeWindowObservers()
        guard let window else { return }
        let center = NotificationCenter.default
        let names: [Notification.Name] = [
            NSWindow.didChangeOcclusionStateNotification,
            NSWindow.didMiniaturizeNotification,
            NSWindow.didDeminiaturizeNotification,
            NSWindow.didChangeBackingPropertiesNotification
        ]
        for name in names {
            let token = center.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.updateVisibilityAndViewport()
                }
            }
            windowObservers.append(token)
        }
    }

    private func removeWindowObservers() {
        for token in windowObservers {
            NotificationCenter.default.removeObserver(token)
        }
        windowObservers.removeAll()
    }

    // MARK: - Mouse & Scroll

    override func mouseMoved(with event: NSEvent) {
        guard !isDragging else { return }
        let pt = convert(event.locationInWindow, from: nil)
        session?.dispatchHoverMove(to: pt, modifiers: Self.cdpModifiers(from: event.modifierFlags))
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        isDragging = true
        let pt = convert(event.locationInWindow, from: nil)
        session?.dispatchMouse(
            type: "mousePressed",
            x: Double(pt.x),
            y: Double(pt.y),
            button: "left",
            clickCount: max(1, event.clickCount),
            modifiers: Self.cdpModifiers(from: event.modifierFlags)
        )
    }

    override func mouseDragged(with event: NSEvent) {
        guard isDragging else { return }
        let pt = convert(event.locationInWindow, from: nil)
        session?.dispatchMouse(
            type: "mouseMoved",
            x: Double(pt.x),
            y: Double(pt.y),
            button: "left",
            clickCount: 0,
            modifiers: Self.cdpModifiers(from: event.modifierFlags)
        )
    }

    override func mouseUp(with event: NSEvent) {
        isDragging = false
        let pt = convert(event.locationInWindow, from: nil)
        session?.dispatchMouse(
            type: "mouseReleased",
            x: Double(pt.x),
            y: Double(pt.y),
            button: "left",
            clickCount: max(1, event.clickCount),
            modifiers: Self.cdpModifiers(from: event.modifierFlags)
        )
    }

    override func rightMouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        let pt = convert(event.locationInWindow, from: nil)
        session?.dispatchMouse(
            type: "mousePressed",
            x: Double(pt.x),
            y: Double(pt.y),
            button: "right",
            clickCount: 1,
            modifiers: Self.cdpModifiers(from: event.modifierFlags)
        )
    }

    override func rightMouseUp(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        session?.dispatchMouse(
            type: "mouseReleased",
            x: Double(pt.x),
            y: Double(pt.y),
            button: "right",
            clickCount: 1,
            modifiers: Self.cdpModifiers(from: event.modifierFlags)
        )
    }

    override func scrollWheel(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        let scale: Double = event.hasPreciseScrollingDeltas ? 1.0 : 28.0
        let dx = Double(-event.scrollingDeltaX) * scale
        let dy = Double(-event.scrollingDeltaY) * scale
        if abs(dx) > 0.01 || abs(dy) > 0.01 {
            session?.dispatchWheel(at: pt, deltaX: dx, deltaY: dy)
        }
    }

    // MARK: - Keyboard & Clipboard

    override func keyDown(with event: NSEvent) {
        let flags = event.modifierFlags.intersection([.command, .control, .option, .shift])
        // Let Command-key shortcuts flow through Barc's menu / responder chain.
        if flags.contains(.command) {
            super.keyDown(with: event)
            return
        }

        let mods = Self.cdpModifiers(from: event.modifierFlags)
        if let special = Self.specialKey(for: event.keyCode) {
            session?.dispatchKey(
                key: special.key,
                code: special.code,
                windowsVirtualKeyCode: special.vk,
                text: special.text,
                modifiers: mods
            )
            return
        }

        if let chars = event.characters, !chars.isEmpty, !flags.contains(.control) {
            session?.insertText(chars)
            return
        }

        super.keyDown(with: event)
    }

    @objc func copy(_ sender: Any?) {
        Task { [weak self] in
            guard let text = await self?.session?.copySelection(), !text.isEmpty else { return }
            let pb = NSPasteboard.general
            pb.clearContents()
            pb.setString(text, forType: .string)
        }
    }

    @objc func paste(_ sender: Any?) {
        guard let text = NSPasteboard.general.string(forType: .string), !text.isEmpty else { return }
        session?.insertText(text)
    }

    @objc override func selectAll(_ sender: Any?) {
        session?.selectAll()
    }

    private static func cdpModifiers(from flags: NSEvent.ModifierFlags) -> Int {
        var mask = 0
        if flags.contains(.option) { mask |= 1 }
        if flags.contains(.control) { mask |= 2 }
        if flags.contains(.command) { mask |= 4 }
        if flags.contains(.shift) { mask |= 8 }
        return mask
    }

    private static func specialKey(for keyCode: UInt16) -> (key: String, code: String, vk: Int, text: String?)? {
        switch keyCode {
        case 36, 76: return ("Enter", "Enter", 13, "\r")
        case 48: return ("Tab", "Tab", 9, nil)
        case 51: return ("Backspace", "Backspace", 8, nil)
        case 53: return ("Escape", "Escape", 27, nil)
        case 115: return ("Home", "Home", 36, nil)
        case 116: return ("PageUp", "PageUp", 33, nil)
        case 117: return ("Delete", "Delete", 46, nil)
        case 119: return ("End", "End", 35, nil)
        case 121: return ("PageDown", "PageDown", 34, nil)
        case 123: return ("ArrowLeft", "ArrowLeft", 37, nil)
        case 124: return ("ArrowRight", "ArrowRight", 39, nil)
        case 125: return ("ArrowDown", "ArrowDown", 40, nil)
        case 126: return ("ArrowUp", "ArrowUp", 38, nil)
        default: return nil
        }
    }
}

/// Complete tab view for an experimental Blood Browser tab:
/// - Permanent warning banner clearly identifying the isolated experimental engine
///   with a one-click "Return to WebKit" escape button.
/// - Interactive `BloodSurfaceView` Metal canvas below the banner.
/// - Ready/empty state and policy/network failure overlay (also offering one-click
///   "Open in WebKit" fallback).
@MainActor
final class BloodTabView: NSView {
    private let engineName: String
    private weak var session: BloodTabSession?
    let surface: BloodSurfaceView

    var originalWebKitURL: URL?
    var onReturnToWebKit: (() -> Void)?
    var onRetry: (() -> Void)?

    private let banner = NSView()
    private let bannerIcon = NSImageView()
    private let bannerLabel = NSTextField(labelWithString: "")
    private let widthButton = NSButton(title: "Full width", target: nil, action: nil)
    private var narrowLimit: NSLayoutConstraint!
    private var widthOverride = false
    private let loadingIndicator = NSProgressIndicator()
    private let returnButton = NSButton(title: "Return to WebKit", target: nil, action: nil)

    private let statusOverlay = NSView()
    private let statusTitle = NSTextField(labelWithString: "")
    private let statusMessage = NSTextField(wrappingLabelWithString: "")
    private let statusURL = NSTextField(labelWithString: "")
    private let retryButton = NSButton(title: "Try Again", target: nil, action: nil)
    private let fallbackButton = NSButton(title: "Open in WebKit", target: nil, action: nil)

    init(session: BloodTabSession) {
        self.engineName = session.engineName
        self.session = session
        self.surface = BloodSurfaceView(session: session)
        super.init(frame: .zero)
        wantsLayer = true
        buildLayout()
        showReadyState()

        surface.onNativeFramePresented = { [weak self] in
            guard let self, self.session?.failure == nil else { return }
            self.statusOverlay.isHidden = true
        }
    }

    required init?(coder: NSCoder) {
        fatalError("BloodTabView is created in code only")
    }

    private func buildLayout() {
        // MARK: - Permanent Experimental Warning Banner
        banner.wantsLayer = true
        banner.layer?.backgroundColor = NSColor.systemOrange.withAlphaComponent(0.14).cgColor
        banner.translatesAutoresizingMaskIntoConstraints = false

        let bannerBorder = NSView()
        bannerBorder.wantsLayer = true
        bannerBorder.layer?.backgroundColor = NSColor.systemOrange.withAlphaComponent(0.32).cgColor
        bannerBorder.translatesAutoresizingMaskIntoConstraints = false
        banner.addSubview(bannerBorder)

        bannerIcon.image = NSImage(
            systemSymbolName: "exclamationmark.triangle.fill",
            accessibilityDescription: "Experimental \(engineName) Engine"
        )
        bannerIcon.contentTintColor = .systemOrange
        bannerIcon.translatesAutoresizingMaskIntoConstraints = false

        bannerLabel.stringValue = "Experimental \(engineName) Engine · Isolated session (no cookies, passwords, or history shared) · Public HTTPS only"
        bannerLabel.font = .systemFont(ofSize: 11.5, weight: .medium)
        bannerLabel.textColor = .labelColor
        bannerLabel.lineBreakMode = .byTruncatingTail
        bannerLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        bannerLabel.translatesAutoresizingMaskIntoConstraints = false

        loadingIndicator.style = .spinning
        loadingIndicator.controlSize = .small
        loadingIndicator.isDisplayedWhenStopped = false
        loadingIndicator.translatesAutoresizingMaskIntoConstraints = false

        returnButton.bezelStyle = .rounded
        returnButton.controlSize = .small
        returnButton.target = self
        returnButton.action = #selector(returnToWebKitClicked)
        returnButton.setContentHuggingPriority(.required, for: .horizontal)
        returnButton.setContentCompressionResistancePriority(.required, for: .horizontal)
        returnButton.translatesAutoresizingMaskIntoConstraints = false

        banner.addSubview(bannerIcon)
        banner.addSubview(bannerLabel)
        banner.addSubview(loadingIndicator)
        widthButton.bezelStyle = .rounded
        widthButton.controlSize = .small
        widthButton.target = self
        widthButton.action = #selector(toggleLandingWidth)
        widthButton.isHidden = true
        widthButton.translatesAutoresizingMaskIntoConstraints = false

        // MARK: - Surface
        surface.translatesAutoresizingMaskIntoConstraints = false

        // MARK: - Status / Error Overlay
        statusOverlay.wantsLayer = true
        statusOverlay.layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
        statusOverlay.translatesAutoresizingMaskIntoConstraints = false

        statusTitle.font = .systemFont(ofSize: 17, weight: .semibold)
        statusTitle.textColor = .labelColor
        statusTitle.alignment = .center

        statusMessage.font = .systemFont(ofSize: 13)
        statusMessage.textColor = .secondaryLabelColor
        statusMessage.alignment = .center
        statusMessage.maximumNumberOfLines = 4
        statusMessage.preferredMaxLayoutWidth = 460

        statusURL.font = .monospacedSystemFont(ofSize: 11.5, weight: .regular)
        statusURL.textColor = .tertiaryLabelColor
        statusURL.alignment = .center
        statusURL.lineBreakMode = .byTruncatingMiddle

        retryButton.bezelStyle = .rounded
        retryButton.target = self
        retryButton.action = #selector(retryClicked)

        fallbackButton.bezelStyle = .rounded
        fallbackButton.keyEquivalent = "\r"
        fallbackButton.target = self
        fallbackButton.action = #selector(returnToWebKitClicked)

        let buttonRow = NSStackView(views: [retryButton, fallbackButton])
        buttonRow.orientation = .horizontal
        buttonRow.spacing = 10

        let statusStack = NSStackView(views: [statusTitle, statusMessage, statusURL, buttonRow])
        statusStack.orientation = .vertical
        statusStack.alignment = .centerX
        statusStack.spacing = 10
        statusStack.translatesAutoresizingMaskIntoConstraints = false
        statusOverlay.addSubview(statusStack)

        addSubview(banner)
        addSubview(surface)
        addSubview(statusOverlay)
        narrowLimit = surface.widthAnchor.constraint(lessThanOrEqualToConstant: 740)
        let fill = surface.widthAnchor.constraint(equalTo: widthAnchor)
        fill.priority = .defaultHigh
        let tools = NSStackView(views: [widthButton, returnButton])
        tools.spacing = 6
        tools.translatesAutoresizingMaskIntoConstraints = false
        banner.addSubview(tools)

        NSLayoutConstraint.activate([
            banner.topAnchor.constraint(equalTo: topAnchor),
            banner.leadingAnchor.constraint(equalTo: leadingAnchor),
            banner.trailingAnchor.constraint(equalTo: trailingAnchor),
            banner.heightAnchor.constraint(equalToConstant: 34),

            bannerBorder.leadingAnchor.constraint(equalTo: banner.leadingAnchor),
            bannerBorder.trailingAnchor.constraint(equalTo: banner.trailingAnchor),
            bannerBorder.bottomAnchor.constraint(equalTo: banner.bottomAnchor),
            bannerBorder.heightAnchor.constraint(equalToConstant: 1),

            bannerIcon.leadingAnchor.constraint(equalTo: banner.leadingAnchor, constant: 12),
            bannerIcon.centerYAnchor.constraint(equalTo: banner.centerYAnchor),
            bannerIcon.widthAnchor.constraint(equalToConstant: 14),
            bannerIcon.heightAnchor.constraint(equalToConstant: 14),

            bannerLabel.leadingAnchor.constraint(equalTo: bannerIcon.trailingAnchor, constant: 7),
            bannerLabel.centerYAnchor.constraint(equalTo: banner.centerYAnchor),
            bannerLabel.trailingAnchor.constraint(lessThanOrEqualTo: loadingIndicator.leadingAnchor, constant: -8),

            loadingIndicator.trailingAnchor.constraint(equalTo: tools.leadingAnchor, constant: -8),
            loadingIndicator.centerYAnchor.constraint(equalTo: banner.centerYAnchor),

            tools.trailingAnchor.constraint(equalTo: banner.trailingAnchor, constant: -10),
            tools.centerYAnchor.constraint(equalTo: banner.centerYAnchor),

            surface.topAnchor.constraint(equalTo: banner.bottomAnchor),
            surface.centerXAnchor.constraint(equalTo: centerXAnchor),
            surface.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor),
            fill,
            surface.bottomAnchor.constraint(equalTo: bottomAnchor),

            statusOverlay.topAnchor.constraint(equalTo: banner.bottomAnchor),
            statusOverlay.leadingAnchor.constraint(equalTo: leadingAnchor),
            statusOverlay.trailingAnchor.constraint(equalTo: trailingAnchor),
            statusOverlay.bottomAnchor.constraint(equalTo: bottomAnchor),

            statusStack.centerXAnchor.constraint(equalTo: statusOverlay.centerXAnchor),
            statusStack.centerYAnchor.constraint(equalTo: statusOverlay.centerYAnchor),
            statusStack.widthAnchor.constraint(lessThanOrEqualTo: statusOverlay.widthAnchor, constant: -48)
        ])
    }

    @objc private func toggleLandingWidth() {
        widthOverride.toggle()
        updateLandingWidth(isLanding: true)
    }

    func updateLandingWidth(isLanding: Bool) {
        if !isLanding { widthOverride = false }
        widthButton.isHidden = !isLanding
        narrowLimit.isActive = isLanding && !widthOverride
        widthButton.title = widthOverride ? "Narrow view" : "Full width"
        widthButton.toolTip = "Use a narrow layout if the QR card covers X’s cookie controls."
    }

    func update(state: BloodTabSession.StateChange, hasImage: Bool) {
        updateLandingWidth(isLanding: state.url.map(BloodSwitchPolicy.isXLandingPage) ?? false)
        updateBannerText(for: state.continuityStatus)
        let redirected = state.url.map { BloodSwitchPolicy.isSignInPage($0) || !BloodSwitchPolicy.canOpenInOtherEngine($0) } ?? false
        let returnToOriginal = originalWebKitURL != nil && (redirected || state.failure != nil)
        returnButton.title = returnToOriginal ? "Back to original page" : "Return to WebKit"
        if redirected, let host = originalWebKitURL?.host() {
            bannerLabel.stringValue = "Blood has a separate sign-in. Return to \(host) in WebKit."
        }
        let hasRendered = hasImage || surface.hasPresentedNativeFrame
        if state.isLoading {
            loadingIndicator.startAnimation(nil)
        } else {
            loadingIndicator.stopAnimation(nil)
        }

        if let failure = state.failure {
            statusTitle.stringValue = failure.title
            statusMessage.stringValue = failure.message
            statusURL.stringValue = state.url?.absoluteString ?? ""
            statusURL.isHidden = statusURL.stringValue.isEmpty
            retryButton.isHidden = !failure.isRetryable
            fallbackButton.title = returnToOriginal ? "Back to original page" : "Open in WebKit"
            statusOverlay.isHidden = false
            return
        }

        if state.url == nil && !state.isLoading && !hasRendered {
            showReadyState()
            return
        }

        if !hasRendered && state.isLoading {
            statusTitle.stringValue = "Loading in Experimental \(engineName) Engine\u{2026}"
            statusMessage.stringValue = session?.usesPersistentStorage == true
                ? "Opening this profile’s saved Blood data. WebKit sign-ins stay separate."
                : "Starting a temporary Blood session. WebKit sign-ins stay separate."
            statusURL.stringValue = state.url?.absoluteString ?? ""
            statusURL.isHidden = statusURL.stringValue.isEmpty
            retryButton.isHidden = true
            fallbackButton.title = "Return to WebKit"
            statusOverlay.isHidden = false
            return
        }

        statusOverlay.isHidden = true
    }

    private func updateBannerText(for continuityStatus: BloodContinuityStatus) {
        if session?.continuityPolicy == .sharedProfile {
            bannerLabel.stringValue = session?.usesPersistentStorage == true
                ? "Blood · Saved in this profile · Separate from WebKit"
                : "Blood · Shared within this profile until quit · Separate from WebKit"
            bannerLabel.toolTip = session?.usesPersistentStorage == true
                ? "Blood remembers site data in this profile across restarts. WebKit sign-ins stay separate."
                : "Blood tabs in this profile share site data until quit. WebKit sign-ins stay separate."
            return
        }
        switch continuityStatus {
        case .freshContext:
            bannerLabel.stringValue = "Experimental \(engineName) Engine · Isolated session (no cookies, passwords, or history shared) · Public HTTPS only"
            bannerLabel.toolTip = nil
        case .reattachedRetainedContext:
            bannerLabel.stringValue = "Experimental \(engineName) Engine · Resumed same-tab Blood session (isolated from WebKit; logout does not sync) · Public HTTPS only"
            bannerLabel.toolTip = "This tab reattached to its own in-memory Blood browsing context. Signing in or out in WebKit does not sign in or out here."
        case .fellBackToFreshContext(let reason):
            bannerLabel.stringValue = "Experimental \(engineName) Engine · New isolated session (previous Blood session cleared) · Public HTTPS only"
            bannerLabel.toolTip = reason
        }
    }

    private func showReadyState() {
        statusTitle.stringValue = "Experimental \(engineName) Engine"
        statusMessage.stringValue = "Enter any public https:// address in the address bar (Cmd-L) to browse in an isolated \(engineName) session. Use WebKit for sensitive pages."
        statusURL.stringValue = ""
        statusURL.isHidden = true
        retryButton.isHidden = true
        fallbackButton.title = "Return to WebKit"
        statusOverlay.isHidden = false
    }

    @objc private func returnToWebKitClicked() {
        onReturnToWebKit?()
    }

    @objc private func retryClicked() {
        onRetry?()
    }
}
