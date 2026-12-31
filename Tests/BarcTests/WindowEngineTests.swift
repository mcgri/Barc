import AppKit
import Testing
@testable import Barc

@MainActor
@Suite("Window engine routing")
struct WindowEngineTests {
    private final class Page: NSView, WindowEngineView {
        var onReturnToWebKit: (() -> Void)?
        var onStateChange: ((URL?, String?, Bool, Bool, Bool) -> Void)?
        var actions = [String]()
        func navigate(to url: URL) { actions.append(url.absoluteString) }
        func goBack() { actions.append("back") }
        func goForward() { actions.append("forward") }
        func reload() { actions.append("reload") }
        func stopLoading() { actions.append("stop") }
        func close() { actions.append("close") }
    }

    @Test func navigationAndFallback() throws {
        let home = try #require(URL(string: "https://barc.cc/"))
        let next = home.appendingPathComponent("releases")
        let tab = Tab(url: home, identity: .standard)
        let page = Page()
        tab.installChromiumView(page)
        #expect(tab.contentOverlay === page)
        #expect(tab.isLoaded && !tab.isAsleep && tab.currentWebView == nil)
        tab.load(next)
        page.onStateChange?(next, "Releases", false, true, false)
        #expect(tab.canGoBack && !tab.canGoForward)
        #expect(tab.displayURL == next && tab.pageTitle == "Releases")
        tab.goBack()
        tab.goForward()
        tab.reload()
        tab.stopLoading()
        let lateEvent = page.onStateChange
        page.onReturnToWebKit?()
        lateEvent?(home, "Stale", true, true, true)
        #expect(page.actions == [home.absoluteString, next.absoluteString, "back", "forward", "reload", "stop", "close"])
        #expect(tab.displayURL == next && !tab.isLoading && tab.engineMode == .webKit)
        #expect(page.onStateChange == nil && page.onReturnToWebKit == nil)
    }

    @Test func unloadingAndSwitching() {
        let tab = Tab(url: StartPage.url, identity: .standard)
        let page = Page()
        tab.installChromiumView(page)
        #expect(page.actions.isEmpty)
        tab.switchToBloodEngine()
        #expect(page.actions == ["close"])
        #expect(tab.usesBloodEngine && tab.activeBloodSession != nil)
        let second = Page()
        tab.installChromiumView(second)
        #expect(tab.activeBloodSession == nil && tab.usesChromiumEngine)
        tab.unload()
        #expect(second.actions == ["close"])
        #expect(!tab.isLoaded && !tab.usesAlternateEngine)
    }
}

extension WindowEngineTests {
    @Test func privateTabsNeverRetainBlood() throws {
        let tab = Tab(url: StartPage.url, identity: .makeEphemeral())
        defer { tab.unload() }
        tab.switchToBloodEngine(retainSession: true)
        let session = try #require(tab.activeBloodSession)
        #expect(session.continuityScope == nil)
        #expect(session.continuityPolicy == .disabled)
    }

    @Test func tabReturnsToItsOwnContextAndHonorsReset() async throws {
        guard let binary = BloodEngineAvailability.resolveBinaryURL() else { return }
        let cache = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: cache) }
        let service = BloodEngineService(binaryResolver: { binary }, cacheDirectoryResolver: { cache })
        defer { service.shutdownImmediately() }
        let profile = Space.Identity.makeIsolated()
        let tab = Tab(url: StartPage.url, identity: profile)
        defer {
            tab.unload()
            WebEnvironment.shared.releaseDataStore(for: profile)
        }
        tab.switchToBloodEngine(service: service, retainSession: true)
        let first = try #require(tab.activeBloodSession)
        _ = try await first.evaluateJavaScript("1")
        let original = try #require(first.browserContextId)
        tab.switchToWebKitEngine()
        #expect(service.hasRetainedContext(forTabID: tab.id))
        _ = tab.webView()
        Tab.resetBloodContinuity(for: [.makeIsolated()])
        #expect(service.retainedContextCount == 1)
        tab.switchToBloodEngine(service: service, retainSession: true)
        let resumed = try #require(tab.activeBloodSession)
        _ = try await resumed.evaluateJavaScript("1")
        #expect(resumed.browserContextId == original)
        tab.switchToWebKitEngine()
        await WebsiteData.clearSpaceData(for: profile)
        #expect(service.retainedContextCount == 0)
        tab.switchToBloodEngine(service: service, retainSession: true)
        let fresh = try #require(tab.activeBloodSession)
        _ = try await fresh.evaluateJavaScript("1")
        #expect(fresh.browserContextId != original)
        Tab.resetBloodContinuity(for: [profile])
        #expect(tab.showsStartPage && !tab.usesAlternateEngine)
        #expect(service.activeSessionCount == 0)
        tab.switchToBloodEngine(service: service, retainSession: true)
        _ = try await tab.activeBloodSession?.evaluateJavaScript("1")
        tab.switchToWebKitEngine()
        tab.unload()
        #expect(service.retainedContextCount == 0)
    }
}
