import AppKit
import WebKit

/// Shows exactly one tab's page at a time, or an error, or nothing.
///
/// Only the visible tab's web view is in the hierarchy. Background tabs keep
/// their web view but are detached, so AppKit does no layout or drawing for
/// them.
final class WebContainerView: NSView {
    /// Long enough to read as a transition, short enough never to be in the way
    /// of someone switching tabs quickly.
    private static let crossfadeDuration: TimeInterval = 0.12

    var onNewTab: (() -> Void)?

    private weak var current: WKWebView?
    private weak var currentDocument: NSView?
    /// Both are built the first time they are shown. A titled button is the
    /// costliest view here to make, and most windows never show either.
    private var errorPage: ErrorPageView?
    private var emptyState: NSStackView?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
    }

    required init?(coder: NSCoder) {
        fatalError("WebContainerView is created in code only")
    }

    private func makeEmptyState() -> NSStackView {
        let emptyState = NSStackView()
        let label = NSTextField(labelWithString: "No tab open")
        label.font = .systemFont(ofSize: 15, weight: .medium)
        label.textColor = .secondaryLabelColor

        let button = NSButton(title: "New Tab", target: self, action: #selector(newTab))
        button.keyEquivalent = "\r"

        emptyState.setViews([label, button], in: .center)
        emptyState.orientation = .vertical
        emptyState.alignment = .centerX
        emptyState.spacing = 12
        emptyState.translatesAutoresizingMaskIntoConstraints = false
        addSubview(emptyState, positioned: .below, relativeTo: nil)

        NSLayoutConstraint.activate([
            emptyState.centerXAnchor.constraint(equalTo: centerXAnchor),
            emptyState.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])
        return emptyState
    }

    /// Over the page and its document, under the find bar and anything else
    /// installed on top of this view.
    private func makeErrorPage() -> ErrorPageView {
        let errorPage = ErrorPageView()
        errorPage.translatesAutoresizingMaskIntoConstraints = false
        errorPage.isHidden = true
        if let below = currentDocument ?? current ?? emptyState {
            addSubview(errorPage, positioned: .above, relativeTo: below)
        } else {
            addSubview(errorPage, positioned: .below, relativeTo: nil)
        }
        pin(errorPage)
        return errorPage
    }

    private func pin(_ view: NSView) {
        NSLayoutConstraint.activate([
            view.topAnchor.constraint(equalTo: topAnchor),
            view.leadingAnchor.constraint(equalTo: leadingAnchor),
            view.trailingAnchor.constraint(equalTo: trailingAnchor),
            view.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])
    }

    /// - Parameters:
    ///   - webView: the page to show, or nil when there is no tab.
    ///   - failure: shown instead of the page when the load failed.
    ///   - url: the address the failure refers to.
    ///   - document: a viewer shown over the page, for a tab that is showing
    ///     a document rather than a web page.
    func show(_ webView: WKWebView?, document: NSView? = nil, failure: NavigationFailure?, url: URL?, onRetry: (() -> Void)?) {
        swapWebView(webView)
        swapDocument(document)

        let isEmpty = webView == nil && document == nil
        if isEmpty, emptyState == nil { emptyState = makeEmptyState() }
        emptyState?.isHidden = !isEmpty

        if let failure {
            let errorPage = errorPage ?? makeErrorPage()
            self.errorPage = errorPage
            errorPage.configure(with: failure, url: url)
            errorPage.onRetry = onRetry
            reveal(errorPage)
        } else {
            errorPage?.isHidden = true
        }
    }

    private func swapDocument(_ document: NSView?) {
        guard document !== currentDocument else { return }
        currentDocument?.removeFromSuperview()
        currentDocument = document
        guard let document else { return }
        document.translatesAutoresizingMaskIntoConstraints = false
        if let errorPage {
            addSubview(document, positioned: .below, relativeTo: errorPage)
        } else if let current {
            addSubview(document, positioned: .above, relativeTo: current)
        } else {
            addSubview(document, positioned: .below, relativeTo: nil)
        }
        pin(document)
        reveal(document)
        window?.makeFirstResponder(document)
    }

    /// The view on top for the tab: its document if it has one, else its page.
    var visibleContent: NSView? { currentDocument ?? current }

    private var hasDockedInspector: Bool {
        subviews.contains { $0 !== current && $0 is WKWebView }
    }

    private func syncWebViewFrameIfNeeded() {
        guard let current, current.superview === self, !hasDockedInspector else { return }
        if current.frame != bounds {
            current.frame = bounds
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

    private func swapWebView(_ webView: WKWebView?) {
        guard webView !== current || webView?.superview !== self else {
            syncWebViewFrameIfNeeded()
            return
        }

        current?.removeFromSuperview()
        current = webView

        guard let webView else { return }
        // Web Inspector docks a sibling below/beside this view and resizes
        // both with frames. Edge constraints would repeatedly stretch the
        // page back over the console, fighting WebKit's resize notifications.
        webView.translatesAutoresizingMaskIntoConstraints = true
        webView.autoresizingMask = [.width, .height]
        webView.frame = bounds
        if let errorPage {
            addSubview(webView, positioned: .below, relativeTo: errorPage)
        } else {
            // Under everything: the document, the find bar and the toggles.
            addSubview(webView, positioned: .below, relativeTo: nil)
        }
        reveal(webView)
        window?.makeFirstResponder(webView)
    }

    /// Fades a view in rather than snapping it, which is the whole of the
    /// animation budget here: anything longer gets in the way of switching tabs.
    /// Skipped when Reduce Animations is on to avoid offscreen group-opacity
    /// compositing passes over full-window WebViews.
    private func reveal(_ view: NSView) {
        view.isHidden = false
        guard !Style.Motion.isReduced else {
            view.layer?.opacity = 1
            return
        }
        view.wantsLayer = true
        view.layer?.opacity = 0
        NSAnimationContext.runAnimationGroup { context in
            context.duration = Self.crossfadeDuration
            context.allowsImplicitAnimation = true
            view.animator().layer?.opacity = 1
        }
    }

    @objc private func newTab() {
        onNewTab?()
    }
}
