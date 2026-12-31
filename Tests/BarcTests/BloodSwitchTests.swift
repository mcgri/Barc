import WebKit
import AppKit
import Testing
@testable import Barc

@MainActor
@Suite("Blood droplet return")
struct BloodSwitchTests {
    @Test func loginLinksStayInTheirOriginalEngine() throws {
        for link in ["https://example.com/callback", "https://example.com/finish?code=example",
                     "https://example.com/#access_token=example", "https://example.com/#/return?id_token=example",
                     "https://example.com/?SAMLResponse=example", "https://127.0.0.1", "file:///example"] {
            let url = try #require(URL(string: link))
            let tab = Tab(url: url, identity: .standard)
            #expect(!tab.switchToBloodEngine(service: BloodEngineService(binaryResolver: { nil })))
            #expect(!tab.usesAlternateEngine && tab.displayURL == url)
        }
        #expect(BloodSwitchPolicy.canOpenInOtherEngine(try #require(URL(string: "https://x.com/home"))))
        #expect(BloodSwitchPolicy.isSignInPage(try #require(URL(string: "https://x.com/i/flow/login"))))
    }

    @Test func dropletReturnsToOriginalAfterNavigation() throws {
        let url = try #require(URL(string: "https://x.com/home"))
        let tab = Tab(url: url, identity: .standard)
        let service = BloodEngineService(binaryResolver: { nil })
        defer { tab.unload(); service.shutdownImmediately() }
        try #require(tab.switchToBloodEngine(service: service))
        let other = try #require(URL(string: "https://x.com/explore"))
        tab.load(other)
        #expect(tab.displayURL == other)
        let button = BloodTabButton(enabled: { true })
        button.bind(tab)
        button.performClick(nil)
        #expect(tab.engineMode == .webKit && tab.displayURL == url)
        #expect(tab.activeBloodSession == nil)
    }

    @Test func signInRedirectReturnsToOriginalFromBanner() throws {
        let url = try #require(URL(string: "https://x.com/home"))
        let tab = Tab(url: url, identity: .standard)
        let service = BloodEngineService(binaryResolver: { nil })
        defer { tab.unload(); service.shutdownImmediately() }
        try #require(tab.switchToBloodEngine(service: service))
        tab.load(try #require(URL(string: "https://x.com/i/flow/login")))
        let view = try #require(tab.contentOverlay as? BloodTabView)
        view.onReturnToWebKit?()
        #expect(tab.engineMode == .webKit && tab.displayURL == url)
    }
}

extension BloodSwitchTests {
    @Test("WebKit restores its back list after testing the same page in native Blood",
          .enabled(if: BloodEngineAvailability.isAvailable))
    func realWebKitHistory() async throws {
        let start = try #require(URL(string: "https://barc.cc/"))
        let next = start.appendingPathComponent("releases")
        let identity = Space.Identity.makeEphemeral()
        let tab = Tab(url: start, identity: identity)
        let cache = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let service = BloodEngineService(cacheDirectoryResolver: { cache })
        defer {
            tab.unload()
            service.shutdownImmediately()
            WebEnvironment.shared.releaseDataStore(for: identity)
            try? FileManager.default.removeItem(at: cache)
        }
        func waitForPage(_ ready: () -> Bool) async throws {
            for _ in 0..<300 {
                if ready() { return }
                try await Task.sleep(for: .milliseconds(50))
            }
            try #require(ready())
        }
        _ = tab.webView()
        try await waitForPage { tab.currentWebView?.title?.contains("Barc") == true && !tab.isLoading }
        tab.load(next)
        try await waitForPage { tab.currentWebView?.url?.path.hasPrefix("/releases") == true && tab.canGoBack && !tab.isLoading }
        let original = tab.displayURL
        try #require(tab.switchToBloodEngine(service: service))
        let blood = try #require(tab.activeBloodSession)
        blood.setVisible(true)
        try await waitForPage { blood.hasRenderedFrame && !tab.isLoading }
        #expect(tab.currentWebView == nil)
        tab.switchToWebKitEngine(preferOriginal: true)
        _ = tab.webView()
        try await waitForPage { tab.currentWebView?.url == original && !tab.isLoading }
        #expect(tab.canGoBack)
        tab.goBack()
        try await waitForPage { tab.currentWebView?.url == start && !tab.isLoading }
    }
}

extension BloodSwitchTests {
    @Test func landingLayoutIsRestrictedToXAndReversible() throws {
        for host in ["x.com", "twitter.com"] {
            #expect(BloodSwitchPolicy.isXLandingPage(try #require(URL(string: "https://\(host)/"))))
        }
        for path in ["x.com/home", "x.com.evil.example/", "x.com/user/status/123"] {
            #expect(!BloodSwitchPolicy.isXLandingPage(try #require(URL(string: "https://\(path)"))))
        }
        let service = BloodEngineService(binaryResolver: { nil })
        let session = BloodTabSession(service: service)
        defer { session.close(); service.shutdownImmediately() }
        let view = BloodTabView(session: session)
        let host = NSView(frame: NSRect(x: 0, y: 0, width: 1100, height: 680))
        host.addSubview(view)
        view.translatesAutoresizingMaskIntoConstraints = false
        let width = view.widthAnchor.constraint(equalToConstant: 1100)
        NSLayoutConstraint.activate([width, view.heightAnchor.constraint(equalToConstant: 680),
                                     view.leadingAnchor.constraint(equalTo: host.leadingAnchor),
                                     view.topAnchor.constraint(equalTo: host.topAnchor)])
        view.updateLandingWidth(isLanding: true)
        host.layoutSubtreeIfNeeded()
        #expect(view.surface.frame.width == 740)
        #expect(view.surface.frame.midX == 550)
        width.constant = 600
        host.layoutSubtreeIfNeeded()
        #expect(view.surface.frame.width == 600)
        width.constant = 1100
        view.updateLandingWidth(isLanding: false)
        host.layoutSubtreeIfNeeded()
        #expect(view.surface.frame.width == 1100)
    }
}

extension BloodSwitchTests {
    @Test func preferencesKeepExistingOptInAndSupportExplicitProfileMode() throws {
        let key = "barc-tests-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: key))
        defer { defaults.removePersistentDomain(forName: key) }
        defaults.set(true, forKey: "retainBloodSession")
        let settings = Settings(defaults: defaults)
        #expect(settings.bloodSignInMode == .sameTab)
        settings.bloodSignInMode = .profile
        #expect(settings.bloodSignInMode == .profile && settings.retainBloodSession)
        settings.bloodSignInMode = .isolated
        #expect(!settings.retainBloodSession)
    }

    @Test("Profile mode keeps siblings alive, excludes private tabs and honors profile reset",
          .enabled(if: BloodEngineAvailability.isAvailable))
    func profileModeRoundTrip() async throws {
        let cache = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let service = BloodEngineService(cacheDirectoryResolver: { cache })
        let identity = Space.Identity.makeIsolated()
        let one = Tab(url: StartPage.url, identity: identity)
        let two = Tab(url: StartPage.url, identity: identity)
        let other = Tab(url: StartPage.url, identity: .makeIsolated())
        let ephemeral = Tab(url: StartPage.url, identity: .makeEphemeral())
        defer {
            for tab in [one, two, other, ephemeral] { tab.unload() }
            service.shutdownImmediately()
            try? FileManager.default.removeItem(at: cache)
        }
        for tab in [one, two, other, ephemeral] {
            tab.switchToBloodEngine(service: service, shareProfile: true)
            _ = try await tab.activeBloodSession?.evaluateJavaScript("1")
        }
        let context = try #require(one.activeBloodSession?.browserContextId)
        #expect(two.activeBloodSession?.browserContextId == context)
        #expect(other.activeBloodSession?.browserContextId != context)
        #expect(ephemeral.activeBloodSession?.continuityPolicy == .disabled)
        one.switchToWebKitEngine(preferOriginal: true)
        #expect(try await two.activeBloodSession?.evaluateJavaScript("2+2") as? Int == 4)
        two.unload()
        #expect(service.hasSharedProfileContext(for: identity))
        one.switchToBloodEngine(service: service, shareProfile: true)
        _ = try await one.activeBloodSession?.evaluateJavaScript("1")
        #expect(one.activeBloodSession?.browserContextId == context)
        Tab.resetBloodContinuity(for: [identity])
        #expect(!one.usesBloodEngine && !service.hasSharedProfileContext(for: identity))
        #expect(other.usesBloodEngine && service.hasSharedProfileContext(for: other.identity))
    }
}
