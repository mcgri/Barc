import Testing
import WebKit
@testable import Barc

@MainActor
@Suite("WebKit profile continuity across Blood switches", .serialized)
struct WebKitContinuityTests {
    // A cosmetic preference from an in-memory page. The page reports only
    // whether it uses the dark theme. No account or authentication data.
    private let chooseTheme = """
        <script>localStorage.setItem('fixture-theme', 'dark')</script>
        """
    private let showTheme = """
        <script>
        document.title = localStorage.getItem('fixture-theme') === 'dark' ? 'Dark' : 'Light'
        </script>
        """

    // The native title property can lag behind document.readyState.
    private func theme(in view: WKWebView) async throws -> String? {
        try await view.evaluateJavaScript("document.title") as? String
    }

    @Test("WebKit reuses the profile store, honors clearing while away and isolates other profiles",
          arguments: [Space.Identity.makeIsolated(), .makeEphemeral()])
    func roundTrip(identity: Space.Identity) async throws {
        do {
            try await checkRoundTrip(identity)
        } catch {
            await WebEnvironment.removeStoredData(for: identity)
            throw error
        }
        await WebEnvironment.removeStoredData(for: identity)
    }

    // Keep views and stores scoped here so the isolated profile can be
    // removed after the last reference has been released.
    private func checkRoundTrip(_ identity: Space.Identity) async throws {
        let other = Space.Identity.makeEphemeral()
        defer {
            WebEnvironment.shared.releaseDataStore(for: identity)
            WebEnvironment.shared.releaseDataStore(for: other)
        }
        let service = BloodEngineService(binaryResolver: { nil })
        let tab = Tab(url: StartPage.url, identity: identity)
        defer {
            tab.unload()
            tab.clearStoredInteractionState()
            service.shutdownImmediately()
        }

        let store = WebEnvironment.shared.dataStore(for: identity)
        #expect(store.isPersistent == !identity.isPrivate)
        try await MemoryTestPage.load(tab.webView(), html: chooseTheme + showTheme)
        try #require(try await theme(in: tab.webView()) == "Dark")
        let independent = try await MemoryTestPage.make(identity: other, html: showTheme)
        #expect(try await theme(in: independent) == "Light")

        for clearWhileAway in [false, true] {
            // Switch at the start page so the loopback fixture is never
            // navigated to in either engine. Only WebKit loads inline HTML.
            tab.load(StartPage.url)
            try #require(tab.switchToBloodEngine(service: service))
            try #require(tab.usesBloodEngine && tab.currentWebView == nil)
            #expect(!service.isRunning)
            if clearWhileAway {
                await WebsiteData.clearSpaceData(for: identity)
            }
            tab.switchToWebKitEngine()
            try #require(tab.engineMode == .webKit)
            let returned = tab.webView()
            #expect(returned.configuration.websiteDataStore === store)
            try await MemoryTestPage.load(returned, html: showTheme)
            #expect(try await theme(in: returned) == (clearWhileAway ? "Light" : "Dark"))
        }
    }

    @Test("WebKit sees a site reset from another tab and drops state after a private profile ends")
    func privateLifetime() async throws {
        let identity = Space.Identity.makeEphemeral()
        defer { WebEnvironment.shared.releaseDataStore(for: identity) }
        let service = BloodEngineService(binaryResolver: { nil })
        let tab = Tab(url: StartPage.url, identity: identity)
        defer {
            tab.unload()
            service.shutdownImmediately()
        }
        try await MemoryTestPage.load(tab.webView(), html: chooseTheme + showTheme)
        try #require(try await theme(in: tab.webView()) == "Dark")
        tab.load(StartPage.url)
        try #require(tab.switchToBloodEngine(service: service))
        let sibling = try await MemoryTestPage.make(identity: identity, html: showTheme)
        try #require(try await theme(in: sibling) == "Dark")
        try await MemoryTestPage.load(sibling, html: """
            <script>localStorage.removeItem('fixture-theme')</script>
            """ + showTheme)
        try #require(try await theme(in: sibling) == "Light")
        tab.switchToWebKitEngine()
        try await MemoryTestPage.load(tab.webView(), html: showTheme)
        #expect(try await theme(in: tab.webView()) == "Light")

        try await MemoryTestPage.load(tab.webView(), html: chooseTheme + showTheme)
        try #require(try await theme(in: tab.webView()) == "Dark")
        tab.unload()
        WebEnvironment.shared.releaseDataStore(for: identity)
        let replacement = try await MemoryTestPage.make(identity: identity, html: showTheme)
        #expect(try await theme(in: replacement) == "Light")
    }
}
