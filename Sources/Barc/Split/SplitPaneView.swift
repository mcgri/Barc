// Modified for Barc: transient split chooser surfaces and focus preservation, 2026-10-24.
import AppKit
import WebKit

/// One pane of a split: a live web view in a rounded card, with a focus outline
/// and a floating frosted action pill (layout toggle, unsplit, stick, close)
/// that appears on hover.
///
/// The pane owns none of the web view's lifetime. `Tab` does, which is
/// what lets the same web view move from the single-page container into a pane
/// and back out again without the page reloading or losing its scroll position.
@MainActor
final class SplitPaneView: NSView {
    let tabID: Tab.ID

    var onClose: (() -> Void)?
    var onToggleStick: (() -> Void)?
    var onUnsplit: (() -> Void)?
    var onToggleOrientation: (() -> Void)?

    private var webView: WKWebView?
    private var errorPage: ErrorPageView?
    private let toolbarPill = NSVisualEffectView()
    private let toolbarStack = NSStackView()
    private let layoutButton = NSButton()
    private let closeButton = NSButton()
    private let stickButton = NSButton()
    private let unsplitButton = NSButton()
    private var hoverArea: NSTrackingArea?

    private(set) var isFocused = false
    private(set) var isSticky = false
    private var isHovered = false
    private var currentGrid: SplitLayout.Grid = .sideBySide

    init(tabID: Tab.ID) {
        self.tabID = tabID
        super.init(frame: .zero)

        wantsLayer = true
        layer?.cornerRadius = SplitMetrics.paneCornerRadius
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true
        layer?.backgroundColor = Style.Colors.pageFill.cgColor
        layer?.borderWidth = SplitMetrics.focusOutlineWidth
        // Transparent rather than absent, so gaining focus changes a colour and
        // never a layout: a border that appears would shift the page by 2pt.
        layer?.borderColor = NSColor.clear.cgColor

        buildButtons()
    }

    required init?(coder: NSCoder) {
        fatalError("SplitPaneView is created in code only")
    }

    private func buildButtons() {
        toolbarPill.material = .popover
        toolbarPill.blendingMode = .withinWindow
        toolbarPill.state = .active
        toolbarPill.wantsLayer = true
        toolbarPill.layer?.cornerRadius = 13
        toolbarPill.layer?.cornerCurve = .continuous
        toolbarPill.layer?.masksToBounds = true
        toolbarPill.layer?.borderWidth = Style.Metrics.hairline
        toolbarPill.layer?.borderColor = Style.Colors.hairline.cgColor
        toolbarPill.isHidden = true
        toolbarPill.translatesAutoresizingMaskIntoConstraints = false
        addSubview(toolbarPill)

        toolbarStack.orientation = .horizontal
        toolbarStack.alignment = .centerY
        toolbarStack.spacing = SplitMetrics.paneButtonSpacing
        toolbarStack.edgeInsets = NSEdgeInsets(top: 3, left: 5, bottom: 3, right: 5)
        toolbarStack.detachesHiddenViews = true
        toolbarStack.translatesAutoresizingMaskIntoConstraints = false
        toolbarPill.addSubview(toolbarStack)

        func configureButton(_ button: NSButton, symbol: String, label: String, toolTip: String, action: Selector) {
            button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)
            button.imagePosition = .imageOnly
            button.isBordered = false
            button.bezelStyle = .regularSquare
            button.contentTintColor = .labelColor
            button.target = self
            button.action = action
            button.toolTip = toolTip
            button.setAccessibilityLabel(label)
            button.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                button.widthAnchor.constraint(equalToConstant: SplitMetrics.paneCloseButtonSide),
                button.heightAnchor.constraint(equalToConstant: SplitMetrics.paneCloseButtonSide)
            ])
            toolbarStack.addArrangedSubview(button)
        }

        // 1. Toggle orientation (Side by Side <-> Stacked / Horizontal)
        configureButton(
            layoutButton,
            symbol: "rectangle.split.1x2",
            label: "Switch split orientation",
            toolTip: "Arrange Stacked (Top & Bottom)",
            action: #selector(toggleOrientation)
        )

        // 2. Unsplit Button
        configureButton(
            unsplitButton,
            symbol: "arrow.up.forward.app",
            label: "Unsplit: Open in standalone tab",
            toolTip: "Unsplit: Open in standalone tab",
            action: #selector(unsplit)
        )

        // 3. Stick Button
        configureButton(
            stickButton,
            symbol: "pin",
            label: "Stick this pane",
            toolTip: "Stick this pane (keep open while switching other tabs)",
            action: #selector(toggleStick)
        )

        // 4. Close Button
        configureButton(
            closeButton,
            symbol: "xmark",
            label: "Close this pane",
            toolTip: "Close this pane",
            action: #selector(close)
        )

        NSLayoutConstraint.activate([
            toolbarPill.topAnchor.constraint(equalTo: topAnchor, constant: 8),
            toolbarPill.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            toolbarPill.heightAnchor.constraint(equalToConstant: 26),

            toolbarStack.topAnchor.constraint(equalTo: toolbarPill.topAnchor),
            toolbarStack.bottomAnchor.constraint(equalTo: toolbarPill.bottomAnchor),
            toolbarStack.leadingAnchor.constraint(equalTo: toolbarPill.leadingAnchor),
            toolbarStack.trailingAnchor.constraint(equalTo: toolbarPill.trailingAnchor)
        ])
    }

    func setSplitGrid(_ grid: SplitLayout.Grid) {
        currentGrid = grid
        let switchToSideBySide = (grid == .stacked)
        let symbol = switchToSideBySide ? "rectangle.split.2x1" : "rectangle.split.1x2"
        let tip = switchToSideBySide ? "Arrange Side by Side" : "Arrange Stacked (Top & Bottom)"
        layoutButton.image = NSImage(systemSymbolName: symbol, accessibilityDescription: tip)
        layoutButton.toolTip = tip
        layoutButton.setAccessibilityLabel(tip)
    }

    /// True while WebKit's native Web Inspector has docked a sibling `WKWebView`
    /// directly inside this pane; in that state WebKit owns both frames.
    private var hasDockedInspector: Bool {
        subviews.contains { $0 !== webView && $0 is WKWebView }
    }

    /// Keeps the hosted webpage matched to this pane's revised bounds after
    /// split resizes, divider drags, or layout switches, without fighting a
    /// docked Web Inspector.
    func syncWebViewFrameIfNeeded() {
        guard let webView, webView.superview === self, !hasDockedInspector else { return }
        if webView.frame != bounds {
            webView.frame = bounds
        }
    }

    override func layout() {
        super.layout()
        syncWebViewFrameIfNeeded()
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        syncWebViewFrameIfNeeded()
    }

    /// Puts the tab's page in this pane, creating the web view if the tab has
    /// never been shown.
    ///
    /// Every pane of a visible split is a live page, which is the whole point of
    /// the feature: a pane showing a suspended tab's placeholder while its
    /// neighbour renders would be worse than not splitting at all.
    func adopt(
        _ webView: WKWebView?,
        document: NSView? = nil,
        failure: NavigationFailure? = nil,
        url: URL? = nil,
        onRetry: (() -> Void)? = nil
    ) {
        if let webView {
            if webView !== self.webView || webView.superview !== self {
                if self.webView !== webView {
                    self.webView?.removeFromSuperview()
                }
                self.webView = webView

                // The native inspector resizes this page and its docked sibling.
                // Keep frame ownership with WebKit instead of pinning the page
                // across space which the console is using.
                webView.translatesAutoresizingMaskIntoConstraints = true
                webView.autoresizingMask = [.width, .height]
                webView.frame = bounds
                addSubview(webView, positioned: .below, relativeTo: toolbarPill)
            } else {
                syncWebViewFrameIfNeeded()
            }
        } else {
            self.webView?.removeFromSuperview()
            self.webView = nil
        }
        if document !== documentView {
            documentView?.removeFromSuperview()
            documentView = document
            if let document {
                document.translatesAutoresizingMaskIntoConstraints = false
                addSubview(document, positioned: .below, relativeTo: toolbarPill)
                NSLayoutConstraint.activate([
                    document.topAnchor.constraint(equalTo: topAnchor),
                    document.leadingAnchor.constraint(equalTo: leadingAnchor),
                    document.trailingAnchor.constraint(equalTo: trailingAnchor),
                    document.bottomAnchor.constraint(equalTo: bottomAnchor)
                ])
            }
        }
        if let failure {
            let page = errorPage ?? makeErrorPage()
            errorPage = page
            page.configure(with: failure, url: url)
            page.onRetry = onRetry
            page.isHidden = false
        } else {
            errorPage?.isHidden = true
        }
    }

    private func makeErrorPage() -> ErrorPageView {
        let page = ErrorPageView()
        page.translatesAutoresizingMaskIntoConstraints = false
        page.isHidden = true
        addSubview(page, positioned: .below, relativeTo: toolbarPill)
        NSLayoutConstraint.activate([
            page.topAnchor.constraint(equalTo: topAnchor),
            page.leadingAnchor.constraint(equalTo: leadingAnchor),
            page.trailingAnchor.constraint(equalTo: trailingAnchor),
            page.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])
        return page
    }

    /// A tab's document viewer, shown over its page while the tab has one.
    private weak var documentView: NSView?

    /// A chooser's empty pane has no Tab or web process behind it.
    func adoptPlaceholder(_ view: NSView) {
        releaseWebView()
        documentView = view
        view.translatesAutoresizingMaskIntoConstraints = false
        addSubview(view, positioned: .below, relativeTo: toolbarPill)
        NSLayoutConstraint.activate([
            view.topAnchor.constraint(equalTo: topAnchor), view.bottomAnchor.constraint(equalTo: bottomAnchor),
            view.leadingAnchor.constraint(equalTo: leadingAnchor), view.trailingAnchor.constraint(equalTo: trailingAnchor)
        ])
    }

    /// Hands the web view back without unloading it, so a tab leaving a split
    /// keeps its page for whatever shows it next.
    func releaseWebView() {
        webView?.removeFromSuperview()
        webView = nil
        documentView?.removeFromSuperview()
        documentView = nil
        errorPage?.isHidden = true
    }

    func setFocused(_ focused: Bool) {
        guard focused != isFocused else { return }
        isFocused = focused
        layer?.borderColor = focused ? SplitMetrics.focusOutlineColor.cgColor : NSColor.clear.cgColor
        if focused, let webView { window?.makeFirstResponder(webView) }
    }

    func setSticky(_ sticky: Bool) {
        isSticky = sticky
        stickButton.image = NSImage(
            systemSymbolName: sticky ? "pin.fill" : "pin",
            accessibilityDescription: sticky ? "Unstick this pane" : "Stick this pane"
        )
        stickButton.contentTintColor = sticky ? .controlAccentColor : .labelColor
        stickButton.toolTip = sticky ? "Unstick this pane" : "Stick this pane (keep open while switching other tabs)"
        updateToolbarVisibility()
    }

    private func updateToolbarVisibility() {
        let shouldShow = isHovered || isSticky
        toolbarPill.isHidden = !shouldShow
        layoutButton.isHidden = !isHovered
        unsplitButton.isHidden = !isHovered
        closeButton.isHidden = !isHovered
        stickButton.isHidden = !shouldShow
    }

    /// A semantic colour resolved into a layer has to be resolved again when the
    /// appearance changes; `cgColor` captured at build time would keep the light
    /// accent in dark mode.
    override func updateLayer() {
        super.updateLayer()
        layer?.backgroundColor = Style.Colors.pageFill.cgColor
        layer?.borderColor = isFocused ? SplitMetrics.focusOutlineColor.cgColor : NSColor.clear.cgColor
        toolbarPill.layer?.borderColor = Style.Colors.hairline.cgColor
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    // MARK: - Hover

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverArea { removeTrackingArea(hoverArea) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self
        )
        addTrackingArea(area)
        hoverArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        updateToolbarVisibility()
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        updateToolbarVisibility()
    }

    @objc private func toggleOrientation() {
        onToggleOrientation?()
    }

    @objc private func close() {
        onClose?()
    }

    @objc private func toggleStick() {
        onToggleStick?()
    }

    @objc private func unsplit() {
        onUnsplit?()
    }
}
