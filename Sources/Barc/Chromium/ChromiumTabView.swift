import AppKit
import Foundation

/// Native embedded Chromium (CEF) tab surface.
///
/// Hosts a real GPU-composited Chromium `NSView` (`CefBrowserHost::CreateBrowser`
/// with `SetAsChild` in Alloy style) inside an isolated ephemeral `CefRequestContext`
/// with Chromium's macOS sandbox enabled — no screenshot streaming.
///
/// Includes a permanent compact top bar with a visible "Return to WebKit" control.
@MainActor
final class ChromiumTabView: NSView {
    // MARK: - Required Public / Parent Integration Interface

    /// Invoked when the user clicks the visible "Return to WebKit" control.
    var allowsNavigation: (URL) -> Bool = { _ in true }
    var onReturnToWebKit: (() -> Void)?

    /// Invoked on the main thread when navigation or loading state changes.
    /// Ordered: `(url, title, loading, canGoBack, canGoForward)`.
    var onStateChange: ((URL?, String?, Bool, Bool, Bool) -> Void)?

    /// Optional hook for `target="_blank"` / `window.open` links.
    /// When nil, those links navigate inside this Chromium tab so no unmanaged popup window escapes.
    var onOpenNewTab: ((URL) -> Void)?

    /// Optional hook for page console messages (useful for diagnostics and integration tests).
    var onConsoleMessage: ((Int32, String) -> Void)?

    // MARK: - Observable State

    private(set) var currentURL: URL?
    private(set) var currentTitle: String?
    private(set) var isLoading = false
    private(set) var canGoBack = false
    private(set) var canGoForward = false
    private(set) var isClosed = false
    private(set) var lastLoadError: String?

    /// The underlying native Chromium child `NSView` attached inside `hostContainerView`,
    /// once created by CEF.
    var nativeBrowserView: NSView? {
        guard let lease = handleLease, let browserHandle = lease.browserHandle,
              let raw = lease.bridge.browserGetNSView(browserHandle) else {
            return nil
        }
        return Unmanaged<NSView>.fromOpaque(raw).takeUnretainedValue()
    }

    // MARK: - Internal UI & Runtime State

    private let runtime: ChromiumNativeRuntime
    private var handleLease: BrowserHandleLease?
    private var pendingURL: URL?
    private var hasCreatedBrowser = false

    private let banner = NSView()
    private let bannerIcon = NSImageView()
    private let bannerLabel = NSTextField(labelWithString: "")
    private let loadingIndicator = NSProgressIndicator()
    let returnToWebKitButton = NSButton(title: "Return to WebKit", target: nil, action: nil)

    let hostContainerView = NSView()

    private let statusOverlay = NSView()
    private let statusTitle = NSTextField(labelWithString: "")
    private let statusMessage = NSTextField(wrappingLabelWithString: "")
    private let statusURL = NSTextField(labelWithString: "")
    private let retryButton = NSButton(title: "Try Again", target: nil, action: nil)
    private let fallbackButton = NSButton(title: "Return to WebKit", target: nil, action: nil)

    private final class CallbackBox {
        weak var owner: ChromiumTabView?
        init(owner: ChromiumTabView) { self.owner = owner }
    }

    /// Owns the C bridge handle and retained callback box so teardown is safe
    /// even if `ChromiumTabView` is deallocated without an explicit `close()`.
    private final class BrowserHandleLease: @unchecked Sendable {
        let bridge: ChromiumBridgeLibrary
        var browserHandle: UnsafeMutableRawPointer?
        var callbackContext: UnsafeMutableRawPointer?

        init(bridge: ChromiumBridgeLibrary,
             browserHandle: UnsafeMutableRawPointer,
             callbackContext: UnsafeMutableRawPointer) {
            self.bridge = bridge
            self.browserHandle = browserHandle
            self.callbackContext = callbackContext
        }

        func invalidateOnMainThread() {
            if let handle = browserHandle {
                browserHandle = nil
                bridge.browserClose(handle)
                bridge.browserDestroyHandle(handle)
            }
            if let ctx = callbackContext {
                callbackContext = nil
                let box = Unmanaged<CallbackBox>.fromOpaque(ctx).takeRetainedValue()
                box.owner = nil
            }
        }

        deinit {
            guard browserHandle != nil || callbackContext != nil else { return }
            let bridge = self.bridge
            let rawHandle = UInt(bitPattern: self.browserHandle)
            let rawContext = UInt(bitPattern: self.callbackContext)
            self.browserHandle = nil
            self.callbackContext = nil
            let cleanup: @Sendable () -> Void = {
                if let handle = UnsafeMutableRawPointer(bitPattern: rawHandle) {
                    bridge.browserClose(handle)
                    bridge.browserDestroyHandle(handle)
                }
                if let ctx = UnsafeMutableRawPointer(bitPattern: rawContext) {
                    let box = Unmanaged<CallbackBox>.fromOpaque(ctx).takeRetainedValue()
                    box.owner = nil
                }
            }
            if Thread.isMainThread {
                cleanup()
            } else {
                DispatchQueue.main.async(execute: cleanup)
            }
        }
    }

    // MARK: - Initialization

    convenience init() {
        self.init(frame: .zero, runtime: .shared)
    }

    override convenience init(frame frameRect: NSRect) {
        self.init(frame: frameRect, runtime: .shared)
    }

    init(frame frameRect: NSRect = .zero, runtime: ChromiumNativeRuntime) {
        self.runtime = runtime
        super.init(frame: frameRect)
        wantsLayer = true
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel("Chromium native tab surface")
        buildLayout()
        showReadyState()
        runtime.register(self)
    }

    required init?(coder: NSCoder) {
        fatalError("ChromiumTabView is created in code only")
    }

    // MARK: - Navigation & Lifecycle API

    func navigate(to url: URL) {
        guard !isClosed else { return }
        guard allowsNavigation(url) else {
            showErrorOverlay(title: "Address blocked", message: "Only public HTTPS websites are allowed in experimental tabs.", url: url, retryable: false)
            return
        }
        lastLoadError = nil
        currentURL = url
        pendingURL = url

        if let lease = handleLease, let browserHandle = lease.browserHandle {
            statusOverlay.isHidden = true
            url.absoluteString.withCString { cstr in
                lease.bridge.browserNavigate(browserHandle, cstr)
            }
            return
        }

        // If already in a window, attach the native CEF browser immediately;
        // otherwise `viewDidMoveToWindow()` will materialize it on attach.
        if window != nil {
            createBrowserIfNeeded()
        } else {
            showLoadingOverlay(for: url)
        }
    }

    func goBack() {
        guard !isClosed, let lease = handleLease, let browserHandle = lease.browserHandle else { return }
        lease.bridge.browserGoBack(browserHandle)
    }

    func goForward() {
        guard !isClosed, let lease = handleLease, let browserHandle = lease.browserHandle else { return }
        lease.bridge.browserGoForward(browserHandle)
    }

    func reload() {
        guard !isClosed else { return }
        if let lease = handleLease, let browserHandle = lease.browserHandle {
            lastLoadError = nil
            statusOverlay.isHidden = true
            lease.bridge.browserReload(browserHandle)
        } else if let url = pendingURL ?? currentURL {
            navigate(to: url)
        }
    }

    func stopLoading() {
        guard !isClosed, let lease = handleLease, let browserHandle = lease.browserHandle else { return }
        lease.bridge.browserStopLoading(browserHandle)
    }

    func close() {
        guard !isClosed else { return }
        isClosed = true
        pendingURL = nil
        onReturnToWebKit = nil
        onStateChange = nil
        onOpenNewTab = nil
        onConsoleMessage = nil
        loadingIndicator.stopAnimation(nil)

        let lease = handleLease
        handleLease = nil
        lease?.invalidateOnMainThread()

        runtime.unregister(self)
    }

    /// Executes JavaScript in the main frame of the embedded Chromium browser.
    func evaluateJavaScript(_ script: String) {
        guard !isClosed, let lease = handleLease, let browserHandle = lease.browserHandle else { return }
        script.withCString { cstr in
            lease.bridge.browserEvalJS(browserHandle, cstr)
        }
    }

    // MARK: - NSView Lifecycle, Focus, Resize, Visibility

    override var acceptsFirstResponder: Bool { true }

    override func becomeFirstResponder() -> Bool {
        if let lease = handleLease, let browserHandle = lease.browserHandle {
            lease.bridge.browserSetFocus(browserHandle, 1)
        }
        return true
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard !isClosed else { return }

        if window != nil {
            if !hasCreatedBrowser, pendingURL != nil {
                createBrowserIfNeeded()
            } else if let lease = handleLease, let browserHandle = lease.browserHandle {
                lease.bridge.browserSetVisible(browserHandle, isHiddenOrHasHiddenAncestor ? 0 : 1)
                syncBrowserSize()
            }
        } else if let lease = handleLease, let browserHandle = lease.browserHandle {
            lease.bridge.browserSetVisible(browserHandle, 0)
        }
    }

    override func viewDidHide() {
        super.viewDidHide()
        if let lease = handleLease, let browserHandle = lease.browserHandle {
            lease.bridge.browserSetVisible(browserHandle, 0)
        }
    }

    override func viewDidUnhide() {
        super.viewDidUnhide()
        if let lease = handleLease, let browserHandle = lease.browserHandle, window != nil {
            lease.bridge.browserSetVisible(browserHandle, 1)
            syncBrowserSize()
        }
    }

    override func layout() {
        super.layout()
        syncBrowserSize()
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        syncBrowserSize()
    }

    // MARK: - Native CEF Browser Creation

    private func createBrowserIfNeeded() {
        guard !isClosed, !hasCreatedBrowser else { return }
        let initialURL = pendingURL ?? currentURL
        guard let initialURL else { return }

        layoutSubtreeIfNeeded()

        let loadedBridge: ChromiumBridgeLibrary
        do {
            loadedBridge = try runtime.ensureInitialized()
        } catch {
            showErrorOverlay(
                title: "Native Chromium Engine Unavailable",
                message: error.localizedDescription,
                url: initialURL,
                retryable: false
            )
            return
        }

        hasCreatedBrowser = true

        let box = CallbackBox(owner: self)
        let rawContext = Unmanaged.passRetained(box).toOpaque()

        var callbacks = BarcCefBrowserCallbacksC(
            structSize: UInt32(MemoryLayout<BarcCefBrowserCallbacksC>.stride),
            onStateChange: { userData, urlPtr, titlePtr, loadingInt, backInt, forwardInt in
                guard let userData else { return }
                let urlString = urlPtr.map { String(cString: $0) }
                let titleString = titlePtr.map { String(cString: $0) }
                let loading = loadingInt != 0
                let back = backInt != 0
                let forward = forwardInt != 0
                let box = Unmanaged<CallbackBox>.fromOpaque(userData).takeUnretainedValue()
                MainActor.assumeIsolated {
                    box.owner?.handleStateChange(
                        urlString: urlString,
                        title: titleString,
                        isLoading: loading,
                        canGoBack: back,
                        canGoForward: forward
                    )
                }
            },
            onLoadError: { userData, errorCode, errorTextPtr, failedURLPtr in
                guard let userData else { return }
                let errText = errorTextPtr.map { String(cString: $0) } ?? "Navigation failed"
                let failedURL = failedURLPtr.map { String(cString: $0) }
                let box = Unmanaged<CallbackBox>.fromOpaque(userData).takeUnretainedValue()
                MainActor.assumeIsolated {
                    box.owner?.handleLoadError(code: errorCode, text: errText, failedURLString: failedURL)
                }
            },
            onCreated: { userData, _ in
                guard let userData else { return }
                let box = Unmanaged<CallbackBox>.fromOpaque(userData).takeUnretainedValue()
                MainActor.assumeIsolated {
                    box.owner?.handleBrowserCreated()
                }
            },
            onClosed: { userData in
                guard let userData else { return }
                let box = Unmanaged<CallbackBox>.fromOpaque(userData).takeUnretainedValue()
                MainActor.assumeIsolated {
                    box.owner?.handleBrowserClosed()
                }
            },
            onOpenURL: { userData, urlPtr in
                guard let userData, let urlPtr else { return }
                let raw = String(cString: urlPtr)
                let box = Unmanaged<CallbackBox>.fromOpaque(userData).takeUnretainedValue()
                MainActor.assumeIsolated {
                    box.owner?.handleOpenURL(raw)
                }
            },
            onConsoleMessage: { userData, level, messagePtr in
                guard let userData, let messagePtr else { return }
                let msg = String(cString: messagePtr)
                let box = Unmanaged<CallbackBox>.fromOpaque(userData).takeUnretainedValue()
                MainActor.assumeIsolated {
                    box.owner?.onConsoleMessage?(level, msg)
                }
            },
            allowNavigation: { userData, urlPtr in
                guard let userData, let urlPtr, let url = URL(string: String(cString: urlPtr)) else { return 0 }
                let box = Unmanaged<CallbackBox>.fromOpaque(userData).takeUnretainedValue()
                return MainActor.assumeIsolated { box.owner?.allowsNavigation(url) == true ? 1 : 0 }
            }
        )

        let width = max(1.0, Double(hostContainerView.bounds.width))
        let height = max(1.0, Double(hostContainerView.bounds.height))
        let parentPtr = Unmanaged.passUnretained(hostContainerView).toOpaque()

        let createdHandle: UnsafeMutableRawPointer? = initialURL.absoluteString.withCString { urlCStr in
            withUnsafePointer(to: &callbacks) { cbPtr in
                loadedBridge.browserCreate(parentPtr, width, height, urlCStr, UnsafeRawPointer(cbPtr), rawContext)
            }
        }

        guard let createdHandle else {
            hasCreatedBrowser = false
            let released = Unmanaged<CallbackBox>.fromOpaque(rawContext).takeRetainedValue()
            released.owner = nil
            showErrorOverlay(
                title: "Could Not Create Chromium View",
                message: "CEF declined to create a native browser view for this tab.",
                url: initialURL,
                retryable: true
            )
            return
        }

        handleLease = BrowserHandleLease(
            bridge: loadedBridge,
            browserHandle: createdHandle,
            callbackContext: rawContext
        )
        statusOverlay.isHidden = true
    }

    private func syncBrowserSize() {
        guard !isClosed, let lease = handleLease, let browserHandle = lease.browserHandle else { return }
        let size = hostContainerView.bounds.size
        guard size.width >= 1, size.height >= 1 else { return }
        lease.bridge.browserResize(browserHandle, Double(size.width), Double(size.height))
    }

    // MARK: - Bridge Callbacks

    private func handleBrowserCreated() {
        guard !isClosed else { return }
        syncBrowserSize()
        if let lease = handleLease, let browserHandle = lease.browserHandle {
            let visible = window != nil && !isHiddenOrHasHiddenAncestor
            lease.bridge.browserSetVisible(browserHandle, visible ? 1 : 0)
            if visible, window?.firstResponder === self {
                lease.bridge.browserSetFocus(browserHandle, 1)
            }
        }
        statusOverlay.isHidden = true
    }

    private func handleBrowserClosed() {
        handleLease?.browserHandle = nil
    }

    private func handleStateChange(
        urlString: String?,
        title: String?,
        isLoading: Bool,
        canGoBack: Bool,
        canGoForward: Bool
    ) {
        guard !isClosed else { return }
        let resolvedURL = urlString.flatMap(URL.init(string:)) ?? currentURL
        let cleanTitle = (title?.isEmpty == false) ? title : currentTitle

        self.currentURL = resolvedURL
        self.currentTitle = cleanTitle
        self.isLoading = isLoading
        self.canGoBack = canGoBack
        self.canGoForward = canGoForward

        if isLoading {
            loadingIndicator.startAnimation(nil)
        } else {
            loadingIndicator.stopAnimation(nil)
        }

        if lastLoadError == nil {
            statusOverlay.isHidden = true
        }

        onStateChange?(resolvedURL, cleanTitle, isLoading, canGoBack, canGoForward)
    }

    private func handleLoadError(code: Int32, text: String, failedURLString: String?) {
        guard !isClosed else { return }
        let failedURL = failedURLString.flatMap(URL.init(string:)) ?? currentURL
        lastLoadError = "\(text) (\(code))"
        isLoading = false
        loadingIndicator.stopAnimation(nil)
        showErrorOverlay(
            title: "Page Failed to Load in Chromium",
            message: "\(text) (error \(code))",
            url: failedURL,
            retryable: true
        )
        onStateChange?(failedURL, currentTitle, false, canGoBack, canGoForward)
    }

    private func handleOpenURL(_ raw: String) {
        guard !isClosed, let url = URL(string: raw) else { return }
        if let onOpenNewTab {
            onOpenNewTab(url)
        } else {
            navigate(to: url)
        }
    }

    // MARK: - Layout & Chrome

    private func buildLayout() {
        // Compact native banner with visible Return-to-WebKit control.
        banner.wantsLayer = true
        banner.layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.10).cgColor
        banner.translatesAutoresizingMaskIntoConstraints = false

        let bannerBorder = NSView()
        bannerBorder.wantsLayer = true
        bannerBorder.layer?.backgroundColor = NSColor.separatorColor.cgColor
        bannerBorder.translatesAutoresizingMaskIntoConstraints = false
        banner.addSubview(bannerBorder)

        bannerIcon.image = NSImage(
            systemSymbolName: "globe",
            accessibilityDescription: "Native Chromium Engine"
        )
        bannerIcon.contentTintColor = .controlAccentColor
        bannerIcon.translatesAutoresizingMaskIntoConstraints = false

        bannerLabel.stringValue = "Chromium Engine · Native sandboxed view · Isolated ephemeral session"
        bannerLabel.font = .systemFont(ofSize: 11.5, weight: .medium)
        bannerLabel.textColor = .labelColor
        bannerLabel.lineBreakMode = .byTruncatingTail
        bannerLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        bannerLabel.translatesAutoresizingMaskIntoConstraints = false

        loadingIndicator.style = .spinning
        loadingIndicator.controlSize = .small
        loadingIndicator.isDisplayedWhenStopped = false
        loadingIndicator.translatesAutoresizingMaskIntoConstraints = false

        returnToWebKitButton.bezelStyle = .rounded
        returnToWebKitButton.controlSize = .small
        returnToWebKitButton.target = self
        returnToWebKitButton.action = #selector(returnToWebKitClicked)
        returnToWebKitButton.setAccessibilityIdentifier("chromium-return-to-webkit")
        returnToWebKitButton.setContentHuggingPriority(.required, for: .horizontal)
        returnToWebKitButton.setContentCompressionResistancePriority(.required, for: .horizontal)
        returnToWebKitButton.translatesAutoresizingMaskIntoConstraints = false

        banner.addSubview(bannerIcon)
        banner.addSubview(bannerLabel)
        banner.addSubview(loadingIndicator)
        banner.addSubview(returnToWebKitButton)

        // Native CEF NSView host container (real GPU-composited child view attaches here).
        hostContainerView.wantsLayer = true
        hostContainerView.layer?.backgroundColor = NSColor.white.cgColor
        hostContainerView.translatesAutoresizingMaskIntoConstraints = false

        // Status / Error fallback overlay.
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
        addSubview(hostContainerView)
        addSubview(statusOverlay)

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

            loadingIndicator.trailingAnchor.constraint(equalTo: returnToWebKitButton.leadingAnchor, constant: -8),
            loadingIndicator.centerYAnchor.constraint(equalTo: banner.centerYAnchor),

            returnToWebKitButton.trailingAnchor.constraint(equalTo: banner.trailingAnchor, constant: -10),
            returnToWebKitButton.centerYAnchor.constraint(equalTo: banner.centerYAnchor),

            hostContainerView.topAnchor.constraint(equalTo: banner.bottomAnchor),
            hostContainerView.leadingAnchor.constraint(equalTo: leadingAnchor),
            hostContainerView.trailingAnchor.constraint(equalTo: trailingAnchor),
            hostContainerView.bottomAnchor.constraint(equalTo: bottomAnchor),

            statusOverlay.topAnchor.constraint(equalTo: banner.bottomAnchor),
            statusOverlay.leadingAnchor.constraint(equalTo: leadingAnchor),
            statusOverlay.trailingAnchor.constraint(equalTo: trailingAnchor),
            statusOverlay.bottomAnchor.constraint(equalTo: bottomAnchor),

            statusStack.centerXAnchor.constraint(equalTo: statusOverlay.centerXAnchor),
            statusStack.centerYAnchor.constraint(equalTo: statusOverlay.centerYAnchor),
            statusStack.widthAnchor.constraint(lessThanOrEqualTo: statusOverlay.widthAnchor, constant: -48)
        ])
    }

    private func showReadyState() {
        statusTitle.stringValue = "Native Chromium Engine"
        statusMessage.stringValue = "Enter a URL to browse in a sandboxed native Chromium tab with an isolated ephemeral session."
        statusURL.stringValue = ""
        statusURL.isHidden = true
        retryButton.isHidden = true
        fallbackButton.title = "Return to WebKit"
        statusOverlay.isHidden = false
    }

    private func showLoadingOverlay(for url: URL) {
        statusTitle.stringValue = "Starting Native Chromium Tab\u{2026}"
        statusMessage.stringValue = "Attaching isolated ephemeral Chromium context."
        statusURL.stringValue = url.absoluteString
        statusURL.isHidden = false
        retryButton.isHidden = true
        fallbackButton.title = "Return to WebKit"
        statusOverlay.isHidden = false
    }

    private func showErrorOverlay(title: String, message: String, url: URL?, retryable: Bool) {
        statusTitle.stringValue = title
        statusMessage.stringValue = message
        statusURL.stringValue = url?.absoluteString ?? ""
        statusURL.isHidden = statusURL.stringValue.isEmpty
        retryButton.isHidden = !retryable
        fallbackButton.title = "Return to WebKit"
        statusOverlay.isHidden = false
    }

    @objc private func returnToWebKitClicked() {
        onReturnToWebKit?()
    }

    @objc private func retryClicked() {
        reload()
    }
}
