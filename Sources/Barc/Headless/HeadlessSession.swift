import WebKit

@MainActor
final class HeadlessSession: NSObject, WKNavigationDelegate {
    static func run(_ args: [String]) async -> Int32 {
        do {
            if args == ["--help"] {
                print("""
                barc headless spaces          Show available Spaces and their profiles (default)
                barc headless list            List profiles and Spaces as JSON
                barc headless [--space NAME_OR_UUID] [--profile NAME_OR_UUID]
                Select at least one. Read the ready response, then send one JSON object per line.
                {"op":"open","url":"https://example.org"}
                {"op":"snapshot"}
                {"op":"fill","selector":"input","value":"example"}
                {"op":"autofill","origin":"https://example.org"}
                {"op":"click","selector":"button"}
                {"op":"wait","selector":"main"}
                {"op":"quit"}
                """)
                return 0
            }
            try checkLock()
            guard let snapshot = SessionStore().load() else { throw HeadlessError("No readable Barc session.") }
            let catalog = try HeadlessCatalog(snapshot)
            if args.isEmpty || args == ["spaces"] {
                print(catalog.spaceSummary)
                return 0
            }
            if args == ["list"] {
                send(catalog.listing)
                return 0
            }
            let (profile, space) = try catalog.select(args)
            let session = HeadlessSession(identity: profile.identity, preferences: catalog.preferences[profile.identity])
            var ready: [String: Any] = ["ready": true, "profile": profile.json]
            if let space { ready["space"] = space.json }
            send(ready)
            while let line = await Task.detached(operation: { readLine() }).value {
                try checkLock()
                do {
                    let request = try JSONDecoder().decode(Request.self, from: Data(line.utf8))
                    if request.op == "quit" { send(["closed": true]); break }
                    send(try await session.perform(request))
                } catch {
                    send(["error": (error as? HeadlessError)?.message ?? "Invalid request or page action failed."])
                }
            }
            session.view.stopLoading()
            return 0
        } catch {
            send(["error": (error as? HeadlessError)?.message ?? "Headless startup failed."])
            return 1
        }
    }

    private static func checkLock() throws {
        guard !Settings.shared.browserLockEnabled else {
            throw HeadlessError("Headless access unavailable while Browser Lock is enabled.")
        }
    }

    private static func send(_ response: [String: Any]) {
        var result = response
        result["ok"] = response["error"] == nil
        guard var data = try? JSONSerialization.data(withJSONObject: result, options: [.withoutEscapingSlashes]) else { return }
        data.append(10)
        FileHandle.standardOutput.write(data)
    }

    struct Request: Decodable {
        let op: String
        let url, selector, value, origin, username: String?
    }

    private let view: WKWebView
    private let identity: Space.Identity
    private var failed = false
    private let world = WKContentWorld.world(name: "BarcHeadless")

    init(identity: Space.Identity, preferences: ProfilePreferences?) {
        self.identity = identity
        NetworkConfigManager.shared.spaceProxyResolver = { _ in preferences?.customProxy }
        // Do not install interactive handlers, extensions or save-password prompts.
        let config = WKWebViewConfiguration()
        config.websiteDataStore = WebEnvironment.shared.dataStore(for: identity)
        config.applicationNameForUserAgent = BrowserUserAgent.applicationName
        config.upgradeKnownHostsToHTTPS = Settings.shared.upgradesToHTTPS
        config.preferences.javaScriptCanOpenWindowsAutomatically = false
        view = WKWebView(frame: CGRect(x: 0, y: 0, width: 1280, height: 900), configuration: config)
        view.customUserAgent = preferences?.userAgent
        super.init()
        view.navigationDelegate = self
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        guard let scheme = action.request.url?.scheme?.lowercased(), ["https", "http"].contains(scheme),
              !action.shouldPerformDownload else { return .cancel }
        return .allow
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        failed = true
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        failed = true
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { failed = true }

    private func script(_ body: String, _ arguments: [String: Any] = [:]) async throws -> Any? {
        try await view.callAsyncJavaScript(body, arguments: arguments, in: nil, contentWorld: world)
    }

    func perform(_ request: Request) async throws -> [String: Any] {
        let deadline = ContinuousClock.now + .seconds(30)
        if request.op == "open" {
            guard let raw = request.url, let url = URL(string: raw),
                  ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
                  url.host != nil, url.user == nil, url.password == nil else {
                throw HeadlessError("Expected an HTTP(S) URL without credentials.")
            }
            failed = false
            guard view.load(URLRequest(url: url)) != nil else { throw HeadlessError("Could not start navigation.") }
        }
        while view.isLoading {
            guard ContinuousClock.now < deadline else {
                view.stopLoading()
                throw HeadlessError("Navigation timed out.")
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        guard !failed, let url = view.url else { throw HeadlessError("Open a page successfully first.") }
        switch request.op {
        case "open":
            return ["url": url.absoluteString, "title": view.title ?? ""]
        case "snapshot":
            guard let page = try await script(Self.snapshot) as? [String: Any] else { throw HeadlessError("Snapshot failed.") }
            return page
        case "wait", "click", "fill":
            guard let selector = request.selector, !selector.isEmpty,
                  request.op != "fill" || request.value != nil else { throw HeadlessError("Missing selector or fill value.") }
            repeat {
                let status = try await script(Self.action, ["selector": selector, "op": request.op,
                                                            "value": request.value ?? ""]) as? String
                if status == "done" { return [:] }
                guard request.op == "wait", ContinuousClock.now < deadline else {
                    throw HeadlessError(status ?? "Action failed.")
                }
                try await Task.sleep(for: .milliseconds(100))
            } while true
        case "autofill":
            try await autofill(request, url: url)
            return ["filled": true]
        default: throw HeadlessError("Unknown operation.")
        }
    }

    private func autofill(_ request: Request, url: URL) async throws {
        guard url.scheme == "https", let host = url.host(),
              let origin = request.origin, let expected = URL(string: origin),
              expected.scheme == "https", expected.host() == host,
              KeychainPasswordStore.port(for: expected) == KeychainPasswordStore.port(for: url),
              try await script("return location.origin === origin", ["origin": origin]) as? Bool == true else {
            throw HeadlessError("Specify the current HTTPS origin.")
        }
        let username = request.username
        let autofill = PasswordAutofill(chooseCredential: { accounts, _, _ in
            let matches = accounts.filter { username == nil || $0.username == username }
            return matches.count == 1 ? matches[0] : nil
        })
        guard let login = try await autofill.selectedCredential(for: host, identity: identity, scheme: "https",
            port: KeychainPasswordStore.port(for: url), in: view, field: .zero,
            validatesContext: { self.view.url == url && !self.view.isLoading }),
            await autofill.authorize(), view.url == url, !view.isLoading,
            Settings.shared.passwordProvider == .keychain, Settings.shared.passwordOfferAutofill else {
            throw HeadlessError("No unique approved login. Check autofill settings or specify username.")
        }
        try Self.checkLock()
        guard try await script(Self.loginForm, ["origin": origin, "username": login.username,
                                                "password": login.password]) as? Bool == true else {
            throw HeadlessError("No single same-origin login form.")
        }
    }
}
