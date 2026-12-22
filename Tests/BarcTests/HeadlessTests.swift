import Testing
import WebKit
@testable import Barc

@Suite("Headless browsing")
@MainActor
struct HeadlessTests {
    @Test func explicitSelection() throws {
        let id = UUID(), store = UUID(), spaceID = UUID()
        let catalog = try HeadlessCatalog(.init(spaces: [
            .init(id: spaceID, name: "Inbox", profileID: id),
            .init(name: "Inbox", identity: .standard),
            .init(name: "Private", identity: .makeEphemeral()),
            .init(name: "Missing", profileID: UUID())
        ], activeSpaceIndex: 1, profiles: [
            .init(id: id, name: "Work", kind: .isolated(store)),
            .init(id: UUID(), name: "Unused", kind: .isolated(UUID()))
        ]))
        #expect(catalog.spaces.count == 2)
        #expect(catalog.profiles.count == 3)
        #expect(try catalog.select(["--space", spaceID.uuidString]).profile.identity == .isolated(store))
        #expect(try catalog.select(["--profile", id.uuidString]).space == nil)
        #expect(try catalog.select(["--space", "Inbox", "--profile", "work"]).space?.id == spaceID)
        for args in [[], ["--space", "Inbox"], ["--profile", "No"], ["--space", "Private"],
                     ["--space", "Missing"], ["--space", spaceID.uuidString, "--profile", "Default"],
                     ["--profile", "Work", "--profile", "Default"]] {
            #expect(throws: HeadlessError.self) { try catalog.select(args) }
        }
    }

    @Test func formInteraction() async throws {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 800, height: 600), configuration: configuration)
        view.loadHTMLString("""
            <form><input type=email><input type=password></form>
            <button onclick="document.title='clicked'">Send</button>
            """, baseURL: URL(string: "https://example.org/"))
        for _ in 0..<100 where view.isLoading { try await Task.sleep(for: .milliseconds(50)) }
        func run(_ code: String, _ args: [String: Any] = [:]) async throws -> Any? {
            try await view.callAsyncJavaScript(code, arguments: args, in: nil, contentWorld: .defaultClient)
        }
        var args = ["username": "example", "password": "test-secret", "origin": "https://other.example"]
        let denied = try await run(HeadlessSession.loginForm, args)
        #expect(denied as? Bool == false)
        args["origin"] = "https://example.org"
        let filled = try await run(HeadlessSession.loginForm, args)
        #expect(filled as? Bool == true)
        let page = try await run(HeadlessSession.snapshot)
        #expect(!String(describing: page).contains("test-secret"))
        let clicked = try await run(HeadlessSession.action, ["op": "click", "selector": "button"])
        #expect(clicked as? String == "done")
        let title = try await run("return document.title")
        #expect(title as? String == "clicked")
    }
}
