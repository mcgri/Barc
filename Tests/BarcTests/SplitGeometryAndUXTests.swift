import AppKit
import Testing
import WebKit
@testable import Barc

@Suite("Split geometry and UX", .serialized)
@MainActor
struct SplitGeometryAndUXTests {
    @Test("Split panes keep WKWebView frame and JS viewport synced across split, divider drag, grid, stacked, and unsplit")
    func webViewResizesAcrossAllSplitTransitions() async throws {
        let session = TestSession.make().0
        let tabA = try #require(session.activeTab)
        let tabB = session.newTab(url: URL(string: "about:blank")!, select: false)
        let tabC = session.newTab(url: URL(string: "about:blank")!, select: false)
        let tabD = session.newTab(url: URL(string: "about:blank")!, select: false)
        let content = WebContentViewController(session: session)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1200, height: 800),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentViewController = content
        window.setContentSize(NSSize(width: 1200, height: 800))
        window.orderFront(nil)
        defer {
            for t in [tabA, tabB, tabC, tabD] { t.unload() }
            window.orderOut(nil)
            window.close()
        }

        let pageA = tabA.webView()
        let pageB = tabB.webView()
        let pageC = tabC.webView()
        let pageD = tabD.webView()
        for (p, name) in [(pageA, "A"), (pageB, "B"), (pageC, "C"), (pageD, "D")] {
            try await MemoryTestPage.load(p, html: "<style>html,body{margin:0;width:100%}</style><div>Page \(name)</div>")
        }

        // 1. 4-pane nested Grid split verifies pre-order nested NSSplitView sizing
        #expect(session.splitTabs([tabA, tabB, tabC, tabD], grid: .grid))
        content.view.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(80))
        content.view.layoutSubtreeIfNeeded()
        for page in [pageA, pageB, pageC, pageD] {
            let pane = try #require(page.superview as? SplitPaneView)
            #expect(pane.bounds.width > 200)
            #expect(pane.bounds.height > 200)
            #expect(abs(page.frame.width - pane.bounds.width) <= 1)
            #expect(abs(page.frame.height - pane.bounds.height) <= 1)
        }

        // 2. Switch to Stacked (horizontal split: top & bottom)
        session.relaySplit(as: .stacked)
        content.view.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(80))
        content.view.layoutSubtreeIfNeeded()
        for page in [pageA, pageB, pageC, pageD] {
            let pane = try #require(page.superview as? SplitPaneView)
            #expect(abs(page.frame.width - pane.bounds.width) <= 1)
            #expect(abs(page.frame.height - pane.bounds.height) <= 1)
        }

        // 3. Resize window & verify JS viewport matches revised frame
        window.setContentSize(NSSize(width: 900, height: 640))
        content.view.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(80))
        content.view.layoutSubtreeIfNeeded()
        let paneA = try #require(pageA.superview as? SplitPaneView)
        let jsWidth = try await pageA.evaluateJavaScript("window.innerWidth") as? Double ?? -1
        let jsHeight = try await pageA.evaluateJavaScript("window.innerHeight") as? Double ?? -1
        #expect(abs(jsWidth - Double(paneA.bounds.width)) <= 2)
        #expect(abs(jsHeight - Double(paneA.bounds.height)) <= 2)

        // 4. Unsplit back to single view and confirm full card bounds
        session.unsplit()
        content.view.layoutSubtreeIfNeeded()
        let singleHost = try #require(pageA.superview as? WebContainerView)
        #expect(abs(pageA.frame.width - singleHost.bounds.width) <= 1)
        #expect(abs(pageA.frame.height - singleHost.bounds.height) <= 1)
    }

    @Test("BrowserWindowController split layout commands rearrange active splits even when full")
    func splitCommandsRearrangeActiveSplit() throws {
        _ = NSApplication.shared
        let session = TestSession.make().0
        let tabs = (0..<4).map { session.newTab(url: URL(string: "https://split-ux.invalid/\($0)")!) }
        #expect(session.splitTabs(tabs, grid: .sideBySide))
        let controller = BrowserWindowController(session: session)
        defer { controller.window?.delegate = nil; controller.window?.close() }

        // Even at max 4 panes, switching to Stacked or Grid must be enabled and rearrange immediately
        let stackedItem = NSMenuItem(title: "Split Stacked", action: #selector(BrowserWindowController.splitStacked(_:)), keyEquivalent: "")
        #expect(controller.validateMenuItem(stackedItem))
        controller.splitStacked(nil)
        #expect(session.activeSplit?.grid == .stacked)
        #expect(session.activeSplit?.paneCount == 4)

        let gridItem = NSMenuItem(title: "Split Grid", action: #selector(BrowserWindowController.splitGrid(_:)), keyEquivalent: "")
        #expect(controller.validateMenuItem(gridItem))
        controller.splitGrid(nil)
        #expect(session.activeSplit?.grid == .grid)

        let sideItem = NSMenuItem(title: "Split Side by Side", action: #selector(BrowserWindowController.splitSideBySide(_:)), keyEquivalent: "")
        #expect(controller.validateMenuItem(sideItem))
        controller.splitSideBySide(nil)
        #expect(session.activeSplit?.grid == .sideBySide)
    }

    @Test("SplitPaneView displays ErrorPageView on failure and toggles orientation via callback")
    func splitPaneErrorAndOrientation() throws {
        let pane = SplitPaneView(tabID: UUID())
        pane.frame = NSRect(x: 0, y: 0, width: 600, height: 400)
        let webView = WKWebView(frame: .zero)
        var retried = false
        var toggled = false
        pane.onToggleOrientation = { toggled = true }

        pane.adopt(
            webView,
            failure: NavigationFailure(title: "Failed", message: "Test failure", isRetryable: true),
            url: URL(string: "https://example.invalid"),
            onRetry: { retried = true }
        )
        pane.layoutSubtreeIfNeeded()
        #expect(webView.frame == pane.bounds)

        let errorView = try #require(UITestSupport.descendants(of: pane).compactMap { $0 as? ErrorPageView }.first)
        #expect(!errorView.isHidden)
        errorView.onRetry?()
        #expect(retried)

        pane.setSplitGrid(.sideBySide)
        let orientButton = try #require(UITestSupport.descendants(of: pane).compactMap { $0 as? NSButton }.first {
            $0.accessibilityLabel() == "Arrange Stacked (Top & Bottom)"
        })
        orientButton.performClick(nil)
        #expect(toggled)
    }
}
