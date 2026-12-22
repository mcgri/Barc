import Foundation
import Testing
import WebKit
@testable import Barc

@Suite("Headless browsing", .serialized)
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

    @Test func lightweightManifestSkipsTabPayload() throws {
        let tmp = FileManager.default.temporaryDirectory.appending(path: "headless-manifest-\(UUID()).json")
        defer { try? FileManager.default.removeItem(at: tmp) }
        let json = """
        {
          "spaces": [
            { "name": "Personal", "tabs": [{"url": "https://example.org", "unknownHeavyField": [1,2,3]}] }
          ]
        }
        """
        try Data(json.utf8).write(to: tmp)
        let catalog = try HeadlessCatalog.load(from: tmp)
        #expect(catalog.spaces.count == 1)
        #expect(catalog.spaces[0].name == "Personal")
        #expect(catalog.profiles.count == 1)
    }

    @Test func refsShadowDOMSelectCheckboxAndCompactSnapshot() async throws {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 900, height: 700), configuration: configuration)
        view.loadHTMLString("""
            <main>
              <input id="q" placeholder="Search" value="">
              <input id="pw" type="password" value="super-secret-val">
              <input id="agree" type="checkbox">
              <select id="plan"><option value="free">Free Tier</option><option value="pro">Pro Plan</option></select>
              <div id="host"></div>
            </main>
            <script>
              const sr = document.getElementById('host').attachShadow({mode:'open'});
              sr.innerHTML = '<button id="sbtn" onclick="window.__shadowClicked=true">Shadow Go</button>';
            </script>
            """, baseURL: URL(string: "https://example.org/"))
        for _ in 0..<100 where view.isLoading { try await Task.sleep(for: .milliseconds(50)) }
        let world = WKContentWorld.world(name: "BarcHeadlessTest")
        let compactSnap = try #require(try await view.callAsyncJavaScript(
            HeadlessSession.snapshot,
            arguments: ["compact": true],
            in: nil,
            contentWorld: world
        ) as? [String: Any])
        #expect(!String(describing: compactSnap).contains("super-secret-val"))
        #expect(compactSnap["controls"] == nil)
        let summary = try #require(compactSnap["summary"] as? String)
        #expect(summary.contains("@e1"))
        #expect(summary.contains("Shadow Go"))

        let snap = try #require(try await view.callAsyncJavaScript(
            HeadlessSession.snapshot,
            arguments: [:],
            in: nil,
            contentWorld: world
        ) as? [String: Any])

        // Password value must never leak
        #expect(!String(describing: snap).contains("super-secret-val"))

        let controls = try #require(snap["controls"] as? [[String: Any]])
        let shadowBtn = try #require(controls.first { ($0["label"] as? String) == "Shadow Go" })
        let shadowRef = try #require(shadowBtn["ref"] as? String)
        let selectCtrl = try #require(controls.first { ($0["type"] as? String) == "select" })
        let selectRef = try #require(selectCtrl["ref"] as? String)
        let checkCtrl = try #require(controls.first { ($0["type"] as? String) == "checkbox" })
        let checkRef = try #require(checkCtrl["ref"] as? String)

        // Click shadow button via @ref
        let clickRes = try await view.callAsyncJavaScript(
            HeadlessSession.action,
            arguments: ["op": "click", "ref": shadowRef, "selector": "", "value": ""],
            in: nil,
            contentWorld: world
        ) as? String
        #expect(clickRes == "done")
        #expect(try await view.evaluateJavaScript("window.__shadowClicked") as? Bool == true)

        // Select dropdown option by visible label via @ref
        let selRes = try await view.callAsyncJavaScript(
            HeadlessSession.action,
            arguments: ["op": "select", "ref": selectRef, "selector": "", "value": "Pro Plan"],
            in: nil,
            contentWorld: world
        ) as? String
        #expect(selRes == "done")
        #expect(try await view.evaluateJavaScript("document.getElementById('plan').value") as? String == "pro")

        // Check checkbox via fill "true"
        let chkRes = try await view.callAsyncJavaScript(
            HeadlessSession.action,
            arguments: ["op": "fill", "ref": checkRef, "selector": "", "value": "true"],
            in: nil,
            contentWorld: world
        ) as? String
        #expect(chkRes == "done")
        #expect(try await view.evaluateJavaScript("document.getElementById('agree').checked") as? Bool == true)
    }

    @Test func ephemeralSessionAgentOpsBatchWaitAndTabs() async throws {
        let server = try MemoryHTTPFixture()
        defer { server.stop() }
        let url = try await server.start()

        let session = await HeadlessSession(identity: .makeEphemeral(), preferences: nil, ephemeral: true)
        defer { session.tearDown() }

        let opened = try await session.perform(.init(op: "open", url: url.absoluteString))
        #expect((opened["url"] as? String)?.hasPrefix(url.absoluteString) == true)

        // Inject a DOM mutation + console message via eval, then test MutationObserver wait
        _ = try await session.perform(.init(op: "eval", js: """
            console.warn('agent-warning-42');
            setTimeout(() => {
              const el = document.createElement('div');
              el.id = 'late-node';
              el.textContent = 'Ready Now';
              document.body.appendChild(el);
            }, 15);
            return 123;
        """))

        let t0 = ContinuousClock.now
        let waited = try await session.perform(.init(op: "wait", selector: "#late-node", text: "Ready Now", timeout: 5))
        let elapsed = t0.duration(to: ContinuousClock.now)
        #expect(waited["url"] != nil)
        #expect(elapsed < .milliseconds(500))

        // Console capture
        let logs = try await session.perform(.init(op: "console", clear: true))
        let entries = try #require(logs["entries"] as? [[String: Any]])
        #expect(entries.contains { ($0["text"] as? String)?.contains("agent-warning-42") == true })

        // Markdown extraction
        let md = try await session.perform(.init(op: "markdown"))
        #expect((md["markdown"] as? String)?.contains("Ready Now") == true)

        // Screenshot to temp PNG
        let pngURL = FileManager.default.temporaryDirectory.appending(path: "barc-headless-shot-\(UUID()).png")
        defer { try? FileManager.default.removeItem(at: pngURL) }
        let shot = try await session.perform(.init(op: "screenshot", path: pngURL.path))
        #expect((shot["bytes"] as? Int ?? 0) > 100)
        #expect(FileManager.default.fileExists(atPath: pngURL.path))

        // Batch execution + multi-tab
        let batch = try await session.perform(.init(op: "batch", steps: [
            .init(op: "viewport", width: 800, height: 600),
            .init(op: "new_tab", url: url.absoluteString),
            .init(op: "tabs"),
            .init(op: "close_tab")
        ]))
        let batchResults = try #require(batch["results"] as? [[String: Any]])
        #expect(batchResults.count == 4)
        #expect(batchResults.allSatisfy { $0["ok"] as? Bool == true })

        // Schema document is valid JSON
        let schemaData = try JSONSerialization.data(withJSONObject: HeadlessSession.makeSchemaDocument())
        #expect(schemaData.count > 200)
    }
}
