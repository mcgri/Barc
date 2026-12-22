import AppKit
import Foundation
import Testing
import WebKit
@testable import Barc

/// What launch leaves for later, and that it arrives when it is wanted.
@Suite("Launch performance", .serialized)
@MainActor
struct LaunchPerformanceTests {
    private func window(holdingFirstPage: Bool = false) throws -> (BrowserWindowController, BrowserSession, NSView) {
        _ = NSApplication.shared
        let (session, _) = TestSession.make()
        _ = session.newTab(url: URL(string: "https://launch.invalid/")!)
        let controller = BrowserWindowController(session: session, holdsFirstPage: holdingFirstPage)
        controller.window?.isReleasedWhenClosed = false
        let root = try #require(controller.window?.contentView)
        root.layoutSubtreeIfNeeded()
        return (controller, session, root)
    }

    private func close(_ controller: BrowserWindowController) {
        controller.window?.delegate = nil
        controller.window?.close()
    }

    private func first<T: NSView>(_ type: T.Type, in view: NSView) -> T? {
        UITestSupport.descendants(of: view).lazy.compactMap { $0 as? T }.first
    }

    @Test("A launching window waits to load its page until it is on screen")
    func holdsFirstPage() throws {
        let (controller, session, root) = try window(holdingFirstPage: true)
        defer { close(controller) }
        let tab = try #require(session.activeTab)
        #expect(!tab.isLoaded)
        #expect(first(WKWebView.self, in: root) == nil)

        controller.releaseFirstPage()
        #expect(tab.isLoaded)
        #expect(first(WKWebView.self, in: root) === tab.webView())
    }

    @Test("Switching tabs while the first page is held loads only the tab that ends up active")
    func releaseLoadsTheActiveTab() throws {
        let (controller, session, _) = try window(holdingFirstPage: true)
        defer { close(controller) }
        let earlier = try #require(session.activeTab)
        let later = session.newTab(url: URL(string: "https://later.invalid/")!)
        session.selectTab(later)
        controller.releaseFirstPage()
        controller.releaseFirstPage()
        #expect(later.isLoaded)
        #expect(!earlier.isLoaded)
    }

    @Test("Any other window loads its page straight away")
    func ordinaryWindowDoesNotHold() throws {
        let (controller, session, _) = try window()
        defer { close(controller) }
        #expect(session.activeTab?.isLoaded == true)
    }

    @Test("The find bar is built on the first Cmd-F and reused after that")
    func findBarOnDemand() throws {
        let (controller, session, root) = try window()
        defer { close(controller) }
        #expect(first(FindBarView.self, in: root) == nil)

        let host = NSView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        let find = FindController(session: session)
        find.install(in: host)
        #expect(!find.isVisible)
        find.dismiss()
        #expect(first(FindBarView.self, in: host) == nil)

        find.show()
        #expect(find.isVisible)
        let bar = try #require(first(FindBarView.self, in: host))
        find.dismiss()
        #expect(!find.isVisible && bar.isHidden)
        find.show()
        #expect(first(FindBarView.self, in: host) === bar)
        find.dismiss()
    }

    @Test("Error page and empty state appear when needed, in the right order")
    func containerBuildsOnDemand() throws {
        _ = NSApplication.shared
        let container = WebContainerView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        // The find bar and the gauge sit on the container, over whatever it shows.
        let overlay = NSView()
        container.addSubview(overlay)
        let page = WKWebView(frame: .zero)
        container.show(page, failure: nil, url: nil, onRetry: nil)
        #expect(container.subviews == [page, overlay])

        let url = URL(string: "https://fails.invalid/")!
        container.show(page, failure: NavigationFailure(title: "Fails", message: "No such host"), url: url, onRetry: nil)
        let error = try #require(first(ErrorPageView.self, in: container))
        #expect(!error.isHidden)
        #expect(container.subviews == [page, error, overlay])

        // A document and a second page both stay under the error page.
        let other = WKWebView(frame: .zero)
        container.show(other, failure: nil, url: nil, onRetry: nil)
        #expect(error.isHidden)
        #expect(container.subviews == [other, error, overlay])

        container.show(nil, failure: nil, url: nil, onRetry: nil)
        #expect(UITestSupport.textFields(in: container).contains { $0.stringValue == "No tab open" && !$0.isHiddenOrHasHiddenAncestor })
        #expect(container.subviews.last === overlay)
        container.show(page, failure: nil, url: nil, onRetry: nil)
        #expect(!UITestSupport.textFields(in: container).contains { $0.stringValue == "No tab open" && !$0.isHiddenOrHasHiddenAncestor })
    }

    @Test("With no extension installed, the window and its tabs start no extension engine")
    func noExtensionEngine() throws {
        guard #available(macOS 15.4, *) else { return }
        let directory = FileManager.default.temporaryDirectory.appending(path: "barc-ext-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let manager = ExtensionManager(index: ExtensionIndex(root: directory), controllerConfiguration: .nonPersistent())
        #expect(!manager.hasController)
        let controller = manager.controller
        #expect(manager.hasController)
        #expect(controller.delegate === manager)
    }

    @Test("The emoji warm-up draws off the main thread")
    func emojiWarmUp() async {
        #expect(await Task.detached { LaunchWarmup.drawEmoji() }.value)
    }
}
