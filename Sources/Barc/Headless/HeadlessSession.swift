import AppKit
import Foundation
import WebKit

@MainActor
final class HeadlessSession: NSObject, WKNavigationDelegate, WKUIDelegate {
    // MARK: - Fast non-AppKit path

    /// Handles commands that require neither AppKit nor WebKit (`--help`,
    /// `--schema`, `spaces`, `list`) before `NSApplication.shared` initializes.
    static func runImmediateIfApplicable(_ args: [String]) -> Int32? {
        if args == ["--help"] || args == ["-h"] || args == ["help"] {
            print(helpText)
            return 0
        }
        if args == ["--schema"] || args == ["schema"] {
            writeJSON(makeSchemaDocument())
            return 0
        }
        if args.isEmpty || args == ["spaces"] || args == ["list"] {
            do {
                try checkLockNonisolated()
                let catalog = try HeadlessCatalog.load()
                if args == ["list"] {
                    writeJSON(catalog.listing)
                } else {
                    print(catalog.spaceSummary)
                }
                return 0
            } catch {
                let err = error as? HeadlessError
                writeJSON(["error": err?.message ?? "Headless startup failed.", "errorCode": err?.code ?? "STARTUP_FAILED"])
                return 1
            }
        }
        return nil
    }

    // MARK: - Main entry point

    static func run(_ args: [String]) async -> Int32 {
        do {
            if let immediate = runImmediateIfApplicable(args) { return immediate }
            try checkLock()

            // One-shot agent CLI: `barc headless fetch URL [...]` (or `get` / `open`)
            if let first = args.first, ["fetch", "get", "open"].contains(first) {
                return try await runOneShot(Array(args.dropFirst()))
            }

            // Parse interactive NDJSON session flags
            let parsed = try parseSessionFlags(args)
            let session: HeadlessSession
            var ready: [String: Any] = ["ready": true, "protocol": 2]

            if parsed.ephemeral {
                session = await HeadlessSession(
                    identity: .makeEphemeral(),
                    preferences: nil,
                    ephemeral: true,
                    viewport: parsed.viewport,
                    blockMedia: parsed.blockMedia
                )
                ready["ephemeral"] = true
            } else {
                let catalog = try HeadlessCatalog.load()
                let (profile, space) = try catalog.select(parsed.selectorArgs)
                session = await HeadlessSession(
                    identity: profile.identity,
                    preferences: catalog.preferences[profile.identity],
                    ephemeral: false,
                    viewport: parsed.viewport,
                    blockMedia: parsed.blockMedia
                )
                ready["profile"] = profile.json
                if let space { ready["space"] = space.json }
            }

            ready["viewport"] = ["width": Int(parsed.viewport.width), "height": Int(parsed.viewport.height)]
            if parsed.blockMedia { ready["blockMedia"] = true }
            send(ready)

            while let line = await Task.detached(operation: { readLine() }).value {
                let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.isEmpty { continue }
                try checkLock()
                let started = ContinuousClock.now
                var requestID: String?
                do {
                    let request = try JSONDecoder().decode(Request.self, from: Data(trimmed.utf8))
                    requestID = request.id
                    if request.op == "quit" {
                        send(["closed": true], id: requestID, started: started)
                        break
                    }
                    let response = try await session.perform(request)
                    send(response, id: requestID, started: started)
                } catch let error as HeadlessError {
                    send(["error": error.message, "errorCode": error.code], id: requestID, started: started)
                } catch {
                    send(["error": "Invalid request or page action failed.", "errorCode": "INVALID_REQUEST"], id: requestID, started: started)
                }
            }
            session.tearDown()
            return 0
        } catch let error as HeadlessError {
            send(["error": error.message, "errorCode": error.code])
            return 1
        } catch {
            send(["error": "Headless startup failed.", "errorCode": "STARTUP_FAILED"])
            return 1
        }
    }

    // MARK: - One-shot CLI (`barc headless fetch URL [...]`)

    private struct SessionFlags {
        var selectorArgs: [String] = []
        var ephemeral = false
        var blockMedia = false
        var viewport = CGSize(width: 1280, height: 900)
    }

    private static func parseSessionFlags(_ args: [String]) throws -> SessionFlags {
        var out = SessionFlags()
        var rest = args[...]
        while let flag = rest.popFirst() {
            switch flag {
            case "--ephemeral", "--incognito":
                out.ephemeral = true
            case "--block-media", "--no-images":
                out.blockMedia = true
            case "--width":
                guard let raw = rest.popFirst(), let w = Double(raw), w >= 200, w <= 4096 else {
                    throw HeadlessError("Invalid --width (200..4096).", code: "INVALID_ARG")
                }
                out.viewport.width = w
            case "--height":
                guard let raw = rest.popFirst(), let h = Double(raw), h >= 200, h <= 4096 else {
                    throw HeadlessError("Invalid --height (200..4096).", code: "INVALID_ARG")
                }
                out.viewport.height = h
            case "--space", "--profile":
                guard let val = rest.popFirst(), !val.isEmpty else {
                    throw HeadlessError("Missing value for \(flag).", code: "INVALID_SELECTOR")
                }
                out.selectorArgs.append(contentsOf: [flag, val])
            default:
                throw HeadlessError("Unknown flag \(flag). Run `barc headless --help`.", code: "INVALID_ARG")
            }
        }
        return out
    }

    private static func runOneShot(_ args: [String]) async throws -> Int32 {
        var urlString: String?
        var selectorArgs: [String] = []
        var ephemeral = false
        var blockMedia = false
        var mode = "snapshot" // snapshot | compact | text | markdown | html | links
        var waitSelector: String?
        var waitText: String?
        var jsCode: String?
        var screenshotPath: String?
        var fullPageScreenshot = false
        var pdfPath: String?
        var scopeSelector: String?
        var timeoutSeconds: Double = 30
        var rawOutput = false
        var viewport = CGSize(width: 1280, height: 900)

        var rest = args[...]
        while let token = rest.popFirst() {
            switch token {
            case "--ephemeral", "--incognito": ephemeral = true
            case "--block-media", "--no-images": blockMedia = true
            case "--snapshot": mode = "snapshot"
            case "--compact": mode = "compact"
            case "--text": mode = "text"
            case "--markdown", "--md": mode = "markdown"
            case "--html": mode = "html"
            case "--links": mode = "links"
            case "--raw": rawOutput = true
            case "--full-page": fullPageScreenshot = true
            case "--space", "--profile":
                guard let val = rest.popFirst(), !val.isEmpty else {
                    throw HeadlessError("Missing value for \(token).", code: "INVALID_SELECTOR")
                }
                selectorArgs.append(contentsOf: [token, val])
            case "--wait":
                waitSelector = rest.popFirst()
            case "--wait-text":
                waitText = rest.popFirst()
            case "--scope":
                scopeSelector = rest.popFirst()
            case "--js", "--eval":
                jsCode = rest.popFirst()
            case "--screenshot":
                screenshotPath = rest.popFirst()
            case "--pdf":
                pdfPath = rest.popFirst()
            case "--timeout":
                guard let raw = rest.popFirst(), let sec = Double(raw), sec > 0 else {
                    throw HeadlessError("Invalid --timeout.", code: "INVALID_ARG")
                }
                timeoutSeconds = sec
            case "--width":
                guard let raw = rest.popFirst(), let w = Double(raw), w >= 200, w <= 4096 else {
                    throw HeadlessError("Invalid --width.", code: "INVALID_ARG")
                }
                viewport.width = w
            case "--height":
                guard let raw = rest.popFirst(), let h = Double(raw), h >= 200, h <= 4096 else {
                    throw HeadlessError("Invalid --height.", code: "INVALID_ARG")
                }
                viewport.height = h
            default:
                if token.hasPrefix("-") {
                    throw HeadlessError("Unknown fetch flag \(token).", code: "INVALID_ARG")
                }
                if urlString == nil { urlString = token }
                else { throw HeadlessError("Unexpected extra argument \(token).", code: "INVALID_ARG") }
            }
        }
        guard let urlString else {
            throw HeadlessError("Usage: barc headless fetch URL [--ephemeral|--profile P|--space S] [options]", code: "INVALID_ARG")
        }

        // Default one-shot `fetch` to ephemeral when neither --profile nor --space is given,
        // so agents can fetch public pages without remembering profile flags.
        let useEphemeral = ephemeral || selectorArgs.isEmpty
        let session: HeadlessSession
        if useEphemeral {
            session = await HeadlessSession(
                identity: .makeEphemeral(),
                preferences: nil,
                ephemeral: true,
                viewport: viewport,
                blockMedia: blockMedia
            )
        } else {
            let catalog = try HeadlessCatalog.load()
            let (profile, _) = try catalog.select(selectorArgs)
            session = await HeadlessSession(
                identity: profile.identity,
                preferences: catalog.preferences[profile.identity],
                ephemeral: false,
                viewport: viewport,
                blockMedia: blockMedia
            )
        }
        defer { session.tearDown() }

        let started = ContinuousClock.now
        _ = try await session.perform(Request(op: "open", url: urlString, timeout: timeoutSeconds))
        if waitSelector != nil || waitText != nil {
            _ = try await session.perform(Request(op: "wait", selector: waitSelector, text: waitText, timeout: timeoutSeconds))
        }

        var result: [String: Any]
        if let jsCode {
            result = try await session.perform(Request(op: "eval", js: jsCode))
        } else if mode == "compact" {
            result = try await session.perform(Request(op: "snapshot", selector: scopeSelector, compact: true))
        } else if mode == "snapshot" {
            result = try await session.perform(Request(op: "snapshot", selector: scopeSelector))
        } else {
            result = try await session.perform(Request(op: mode, selector: scopeSelector))
        }

        if let screenshotPath {
            let shot = try await session.perform(Request(op: "screenshot", path: screenshotPath, fullPage: fullPageScreenshot))
            result["screenshot"] = shot
        }
        if let pdfPath {
            let pdf = try await session.perform(Request(op: "pdf", path: pdfPath))
            result["pdf"] = pdf
        }

        if rawOutput {
            if let text = result["markdown"] as? String ?? result["text"] as? String ?? result["html"] as? String ?? result["summary"] as? String {
                print(text)
            } else if let val = result["result"] {
                print(val)
            } else {
                send(result, started: started)
            }
        } else {
            send(result, started: started)
        }
        return 0
    }

    // MARK: - Output helpers

    private static func checkLock() throws {
        try checkLockNonisolated()
    }

    nonisolated private static func checkLockNonisolated() throws {
        let locked = UserDefaults.standard.bool(forKey: "browserLockEnabled")
        guard !locked else {
            throw HeadlessError("Headless access unavailable while Browser Lock is enabled.", code: "LOCKED")
        }
    }

    nonisolated private static func writeJSON(_ response: [String: Any]) {
        var result = response
        result["ok"] = response["error"] == nil
        guard var data = try? JSONSerialization.data(withJSONObject: result, options: [.withoutEscapingSlashes]) else { return }
        data.append(10)
        FileHandle.standardOutput.write(data)
    }

    private static func send(_ response: [String: Any], id: String? = nil, started: ContinuousClock.Instant? = nil) {
        var result = response
        if let id { result["id"] = id }
        if let started {
            let elapsed = started.duration(to: ContinuousClock.now)
            let ms = Double(elapsed.components.seconds) * 1000.0 + Double(elapsed.components.attoseconds) / 1e15
            result["ms"] = Int(ms.rounded())
        }
        writeJSON(result)
    }

    // MARK: - Request model

    struct Request: Decodable {
        let op: String
        var id: String? = nil
        var url: String? = nil
        var selector: String? = nil
        var ref: String? = nil
        var value: String? = nil
        var origin: String? = nil
        var username: String? = nil
        var js: String? = nil
        var key: String? = nil
        var text: String? = nil
        var urlContains: String? = nil
        var direction: String? = nil
        var path: String? = nil
        var world: String? = nil
        var timeout: Double? = nil
        var ms: Int? = nil
        var x: Double? = nil
        var y: Double? = nil
        var amount: Double? = nil
        var width: Double? = nil
        var height: Double? = nil
        var maxControls: Int? = nil
        var maxText: Int? = nil
        var maxLength: Int? = nil
        var tab: Int? = nil
        var compact: Bool? = nil
        var includeText: Bool? = nil
        var submit: Bool? = nil
        var hidden: Bool? = nil
        var fullPage: Bool? = nil
        var clear: Bool? = nil
        var waitForNavigation: Bool? = nil
        var stopOnError: Bool? = nil
        var steps: [Request]? = nil
    }

    // MARK: - Instance state (multi-tab + event-driven navigation)

    private struct TabSlot {
        let id: Int
        let view: WKWebView
        var failed = false
        var lastError: String?
    }

    private let identity: Space.Identity
    private let preferences: ProfilePreferences?
    private let ephemeral: Bool
    private var viewport: CGSize
    private var blockMediaRuleList: WKContentRuleList?
    private let world = WKContentWorld.world(name: "BarcHeadless")
    private var tabs: [TabSlot] = []
    private var activeTabIndex = 0
    private var nextTabID = 1
    private var navWaiters: [ObjectIdentifier: [CheckedContinuation<Bool, Never>]] = [:]

    private var activeTab: TabSlot { tabs[activeTabIndex] }
    private var view: WKWebView { tabs[activeTabIndex].view }

    init(
        identity: Space.Identity,
        preferences: ProfilePreferences?,
        ephemeral: Bool = false,
        viewport: CGSize = CGSize(width: 1280, height: 900),
        blockMedia: Bool = false
    ) async {
        self.identity = identity
        self.preferences = preferences
        self.ephemeral = ephemeral
        self.viewport = viewport
        super.init()

        if blockMedia {
            self.blockMediaRuleList = await Self.compileBlockMediaRuleList()
        }
        _ = createTab(select: true)
    }

    private static func compileBlockMediaRuleList() async -> WKContentRuleList? {
        let json = """
        [{"trigger":{"url-filter":".*","resource-type":["image","media","font"]},"action":{"type":"block"}}]
        """
        return await withCheckedContinuation { cont in
            WKContentRuleListStore.default().compileContentRuleList(
                forIdentifier: "barc.headless.block-media.v1",
                encodedContentRuleList: json
            ) { list, _ in
                cont.resume(returning: list)
            }
        }
    }

    private func makeConfiguration() -> WKWebViewConfiguration {
        NetworkConfigManager.shared.spaceProxyResolver = { [preferences] _ in preferences?.customProxy }
        let config = WKWebViewConfiguration()
        config.websiteDataStore = ephemeral ? .nonPersistent() : WebEnvironment.shared.dataStore(for: identity)
        JavaScriptMemoryTuning.apply(to: config)
        config.applicationNameForUserAgent = BrowserUserAgent.applicationName
        config.upgradeKnownHostsToHTTPS = Settings.shared.upgradesToHTTPS
        config.preferences.javaScriptCanOpenWindowsAutomatically = false
        config.mediaTypesRequiringUserActionForPlayback = .all
        // Capture console logs & errors in page world with zero IPC overhead
        let consoleScript = WKUserScript(
            source: Self.consoleCapture,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: true,
            in: .page
        )
        config.userContentController.addUserScript(consoleScript)
        if let blockMediaRuleList {
            config.userContentController.add(blockMediaRuleList)
        }
        return config
    }

    @discardableResult
    private func createTab(configuration: WKWebViewConfiguration? = nil, select: Bool = true) -> Int {
        let config = configuration ?? makeConfiguration()
        let webView = WKWebView(frame: CGRect(origin: .zero, size: viewport), configuration: config)
        webView.customUserAgent = preferences?.userAgent
        webView.navigationDelegate = self
        webView.uiDelegate = self
        let id = nextTabID
        nextTabID += 1
        tabs.append(TabSlot(id: id, view: webView))
        if select { activeTabIndex = tabs.count - 1 }
        return id
    }

    func tearDown() {
        for waiters in navWaiters.values {
            for c in waiters { c.resume(returning: false) }
        }
        navWaiters.removeAll()
        for slot in tabs {
            slot.view.stopLoading()
            slot.view.navigationDelegate = nil
            slot.view.uiDelegate = nil
            WebViewRetirement.releaseContentController(of: slot.view)
        }
        tabs.removeAll()
    }

    // MARK: - Event-driven navigation completion

    private func slotIndex(for webView: WKWebView) -> Int? {
        tabs.firstIndex { $0.view === webView }
    }

    private func notifyNavigationSettled(for webView: WKWebView, timedOut: Bool = false) {
        let key = ObjectIdentifier(webView)
        guard let waiters = navWaiters.removeValue(forKey: key) else { return }
        for continuation in waiters {
            continuation.resume(returning: timedOut)
        }
    }

    private func waitForNavigation(of webView: WKWebView, timeout: Duration) async throws {
        if !webView.isLoading { return }
        let key = ObjectIdentifier(webView)
        let timerTask = Task { @MainActor [weak self, weak webView] in
            try? await Task.sleep(for: timeout)
            guard !Task.isCancelled, let self, let webView, webView.isLoading else { return }
            webView.stopLoading()
            self.notifyNavigationSettled(for: webView, timedOut: true)
        }
        let timedOut = await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
            if !webView.isLoading {
                cont.resume(returning: false)
                return
            }
            navWaiters[key, default: []].append(cont)
        }
        timerTask.cancel()
        if timedOut {
            throw HeadlessError("Navigation timed out.", code: "TIMEOUT")
        }
    }

    // MARK: - WKNavigationDelegate & WKUIDelegate

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        guard let scheme = action.request.url?.scheme?.lowercased(), ["https", "http"].contains(scheme),
              !action.shouldPerformDownload else { return .cancel }
        return .allow
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        if let idx = slotIndex(for: webView) {
            tabs[idx].failed = false
            tabs[idx].lastError = nil
        }
        notifyNavigationSettled(for: webView)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled {
            notifyNavigationSettled(for: webView)
            return
        }
        if let idx = slotIndex(for: webView) {
            tabs[idx].failed = true
            tabs[idx].lastError = error.localizedDescription
        }
        notifyNavigationSettled(for: webView)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled {
            notifyNavigationSettled(for: webView)
            return
        }
        if let idx = slotIndex(for: webView) {
            tabs[idx].failed = true
            tabs[idx].lastError = error.localizedDescription
        }
        notifyNavigationSettled(for: webView)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        if let idx = slotIndex(for: webView) {
            tabs[idx].failed = true
            tabs[idx].lastError = "WebContent process terminated."
        }
        notifyNavigationSettled(for: webView)
    }

    /// Captures `target="_blank"` links as a new headless tab instead of dropping them.
    func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        guard let scheme = navigationAction.request.url?.scheme?.lowercased(),
              ["http", "https"].contains(scheme), tabs.count < 16 else { return nil }
        _ = createTab(configuration: configuration, select: true)
        return tabs[activeTabIndex].view
    }

    // MARK: - Script execution

    private func script(_ body: String, _ arguments: [String: Any] = [:], in targetWorld: WKContentWorld? = nil) async throws -> Any? {
        try await view.callAsyncJavaScript(body, arguments: arguments, in: nil, contentWorld: targetWorld ?? world)
    }

    private func timeoutDuration(for request: Request) -> Duration {
        let seconds = min(max(request.timeout ?? 30, 0.2), 180)
        return .milliseconds(Int((seconds * 1000).rounded()))
    }

    // MARK: - Command dispatcher

    func perform(_ request: Request) async throws -> [String: Any] {
        switch request.op {
        case "help", "schema":
            return Self.makeSchemaDocument()
        case "batch":
            return try await performBatch(request)
        case "tabs":
            return ["activeTab": activeTab.id, "tabs": tabs.map {
                ["id": $0.id, "url": $0.view.url?.absoluteString ?? "", "title": $0.view.title ?? "", "loading": $0.view.isLoading]
            }]
        case "new_tab":
            let id = createTab(select: true)
            if let url = request.url, !url.isEmpty {
                var nav = try await perform(Request(op: "open", url: url, timeout: request.timeout))
                nav["tab"] = id
                return nav
            }
            return ["tab": id]
        case "switch_tab":
            guard let id = request.tab, let idx = tabs.firstIndex(where: { $0.id == id }) else {
                throw HeadlessError("Unknown tab id.", code: "NOT_FOUND")
            }
            activeTabIndex = idx
            return ["tab": id, "url": view.url?.absoluteString ?? "", "title": view.title ?? ""]
        case "close_tab":
            let targetID = request.tab ?? activeTab.id
            guard tabs.count > 1 else { throw HeadlessError("Cannot close the last tab; use quit instead.", code: "INVALID_REQUEST") }
            guard let idx = tabs.firstIndex(where: { $0.id == targetID }) else {
                throw HeadlessError("Unknown tab id.", code: "NOT_FOUND")
            }
            let removed = tabs.remove(at: idx)
            removed.view.stopLoading()
            removed.view.navigationDelegate = nil
            removed.view.uiDelegate = nil
            WebViewRetirement.releaseContentController(of: removed.view)
            activeTabIndex = min(activeTabIndex, tabs.count - 1)
            return ["closedTab": targetID, "activeTab": activeTab.id]
        case "viewport":
            guard let w = request.width, let h = request.height, w >= 200, w <= 4096, h >= 200, h <= 4096 else {
                throw HeadlessError("Specify width and height between 200 and 4096.", code: "INVALID_ARG")
            }
            viewport = CGSize(width: w, height: h)
            for slot in tabs { slot.view.frame = CGRect(origin: .zero, size: viewport) }
            return ["width": Int(w), "height": Int(h)]
        case "open":
            return try await performOpen(request)
        case "back":
            guard view.canGoBack else { throw HeadlessError("No back history entry.", code: "NAV_FAILED") }
            tabs[activeTabIndex].failed = false
            view.goBack()
            try await waitForNavigation(of: view, timeout: timeoutDuration(for: request))
            return ["url": view.url?.absoluteString ?? "", "title": view.title ?? ""]
        case "forward":
            guard view.canGoForward else { throw HeadlessError("No forward history entry.", code: "NAV_FAILED") }
            tabs[activeTabIndex].failed = false
            view.goForward()
            try await waitForNavigation(of: view, timeout: timeoutDuration(for: request))
            return ["url": view.url?.absoluteString ?? "", "title": view.title ?? ""]
        case "reload":
            tabs[activeTabIndex].failed = false
            view.reload()
            try await waitForNavigation(of: view, timeout: timeoutDuration(for: request))
            return ["url": view.url?.absoluteString ?? "", "title": view.title ?? ""]
        default:
            break
        }

        // Wait if a prior navigation is still in flight
        if view.isLoading {
            try await waitForNavigation(of: view, timeout: timeoutDuration(for: request))
        }
        guard !activeTab.failed, let url = view.url else {
            throw HeadlessError(activeTab.lastError ?? "Open a page successfully first.", code: "NAV_FAILED")
        }

        switch request.op {
        case "snapshot":
            var args: [String: Any] = [:]
            if let sel = request.selector { args["scope"] = sel }
            if let mc = request.maxControls { args["maxControls"] = mc }
            if let mt = request.maxText { args["maxText"] = mt }
            if let it = request.includeText { args["includeText"] = it }
            if let cp = request.compact { args["compact"] = cp }
            guard let page = try await script(Self.snapshot, args) as? [String: Any] else {
                throw HeadlessError("Snapshot failed.", code: "SCRIPT_ERROR")
            }
            if let err = page["error"] as? String { throw HeadlessError(err, code: "NOT_FOUND") }
            return page

        case "text", "html", "markdown", "links":
            var args: [String: Any] = ["mode": request.op]
            if let sel = request.selector { args["scope"] = sel }
            if let maxLen = request.maxLength ?? request.maxText { args["maxLength"] = maxLen }
            guard let out = try await script(Self.extractScript, args) as? [String: Any] else {
                throw HeadlessError("Extraction failed.", code: "SCRIPT_ERROR")
            }
            if let err = out["error"] as? String { throw HeadlessError(err, code: "NOT_FOUND") }
            return out

        case "click", "fill", "select", "hover", "focus":
            let target = request.ref ?? request.selector
            guard let target, !target.isEmpty else {
                throw HeadlessError("Missing ref or selector.", code: "INVALID_REQUEST")
            }
            if (request.op == "fill" || request.op == "select"), request.value == nil {
                throw HeadlessError("Missing value for \(request.op).", code: "INVALID_REQUEST")
            }
            var args: [String: Any] = [
                "op": request.op,
                "selector": request.selector ?? "",
                "ref": request.ref ?? "",
                "value": request.value ?? ""
            ]
            if let submit = request.submit { args["submit"] = submit }
            let status = try await script(Self.action, args) as? String
            guard status == "done" else {
                throw HeadlessError(status ?? "Action failed.", code: Self.classifyActionError(status))
            }
            if request.waitForNavigation == true || request.submit == true {
                // Give a synchronous JS click/submit handler a brief beat to start navigation.
                try? await Task.sleep(for: .milliseconds(25))
                if view.isLoading {
                    try await waitForNavigation(of: view, timeout: timeoutDuration(for: request))
                }
            }
            return ["url": view.url?.absoluteString ?? url.absoluteString, "title": view.title ?? ""]

        case "press":
            guard let key = request.key, !key.isEmpty else {
                throw HeadlessError("Missing key for press.", code: "INVALID_REQUEST")
            }
            let status = try await script(Self.pressScript, [
                "key": key,
                "refOrSelector": request.ref ?? request.selector ?? ""
            ]) as? String
            guard status == "done" else {
                throw HeadlessError(status ?? "Press failed.", code: "NOT_FOUND")
            }
            if request.waitForNavigation == true {
                try? await Task.sleep(for: .milliseconds(25))
                if view.isLoading {
                    try await waitForNavigation(of: view, timeout: timeoutDuration(for: request))
                }
            }
            return ["url": view.url?.absoluteString ?? url.absoluteString]

        case "scroll":
            var args: [String: Any] = [
                "refOrSelector": request.ref ?? request.selector ?? "",
                "direction": request.direction ?? ""
            ]
            if let x = request.x { args["x"] = x }
            if let y = request.y { args["y"] = y }
            if let amount = request.amount { args["amount"] = amount }
            guard let pos = try await script(Self.scrollScript, args) as? [String: Any] else {
                throw HeadlessError("Scroll failed.", code: "SCRIPT_ERROR")
            }
            if let err = pos["error"] as? String { throw HeadlessError(err, code: "NOT_FOUND") }
            return pos

        case "wait":
            if let ms = request.ms, ms > 0 {
                try await Task.sleep(for: .milliseconds(min(ms, 30_000)))
                return ["waitedMs": min(ms, 30_000)]
            }
            let target = request.ref ?? request.selector ?? ""
            let text = request.text ?? ""
            let urlContains = request.urlContains ?? ""
            guard !target.isEmpty || !text.isEmpty || !urlContains.isEmpty else {
                throw HeadlessError("Specify selector, ref, text, urlContains, or ms for wait.", code: "INVALID_REQUEST")
            }
            let timeoutMs = Int(min(max(request.timeout ?? 30, 0.2), 180) * 1000)
            let status = try await script(Self.waitScript, [
                "target": target,
                "text": text,
                "urlContains": urlContains,
                "hidden": request.hidden ?? false,
                "timeoutMs": timeoutMs
            ]) as? String
            guard status == "done" else {
                throw HeadlessError(status ?? "Wait timed out.", code: "TIMEOUT")
            }
            return ["url": view.url?.absoluteString ?? url.absoluteString]

        case "eval":
            guard let js = request.js, !js.isEmpty else {
                throw HeadlessError("Missing js for eval.", code: "INVALID_REQUEST")
            }
            let targetWorld: WKContentWorld = (request.world == "isolated") ? world : .page
            let wrapped = """
            try {
              const __res = await (async () => { \(js) })();
              return { ok: true, value: __res === undefined ? null : JSON.parse(JSON.stringify(__res)) };
            } catch (err) {
              return { ok: false, error: err && (err.stack || err.message) ? String(err.stack || err.message) : String(err) };
            }
            """
            guard let box = try await script(wrapped, [:], in: targetWorld) as? [String: Any] else {
                throw HeadlessError("JavaScript evaluation returned an unsupported value.", code: "SCRIPT_ERROR")
            }
            if box["ok"] as? Bool == false {
                throw HeadlessError(box["error"] as? String ?? "JavaScript error.", code: "SCRIPT_ERROR")
            }
            return ["result": box["value"] ?? NSNull()]

        case "console":
            let clear = request.clear ?? false
            let entries = (try? await script("return window.__barcConsoleRead ? window.__barcConsoleRead(clear) : []", ["clear": clear], in: .page)) as? [[String: Any]] ?? []
            return ["entries": entries]

        case "screenshot":
            return try await performScreenshot(request)

        case "pdf":
            guard let path = request.path, !path.isEmpty else {
                throw HeadlessError("Missing path for pdf.", code: "INVALID_REQUEST")
            }
            let pdfData = try await view.pdf()
            let dst = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
            try FileManager.default.createDirectory(at: dst.deletingLastPathComponent(), withIntermediateDirectories: true)
            try pdfData.write(to: dst, options: .atomic)
            return ["path": dst.path, "bytes": pdfData.count]

        case "autofill":
            try await autofill(request, url: url)
            return ["filled": true]

        default:
            throw HeadlessError("Unknown operation '\(request.op)'. Use op 'help' or `barc headless --schema`.", code: "UNKNOWN_OP")
        }
    }

    private func performOpen(_ request: Request) async throws -> [String: Any] {
        guard let raw = request.url, let url = URL(string: raw),
              ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              url.host != nil, url.user == nil, url.password == nil else {
            throw HeadlessError("Expected an HTTP(S) URL without credentials.", code: "INVALID_URL")
        }
        tabs[activeTabIndex].failed = false
        tabs[activeTabIndex].lastError = nil
        guard view.load(URLRequest(url: url)) != nil else {
            throw HeadlessError("Could not start navigation.", code: "NAV_FAILED")
        }
        try await waitForNavigation(of: view, timeout: timeoutDuration(for: request))
        guard !activeTab.failed, let finalURL = view.url else {
            throw HeadlessError(activeTab.lastError ?? "Navigation failed.", code: "NAV_FAILED")
        }
        return ["url": finalURL.absoluteString, "title": view.title ?? ""]
    }

    private func performBatch(_ request: Request) async throws -> [String: Any] {
        guard let steps = request.steps, !steps.isEmpty else {
            throw HeadlessError("Batch requires a non-empty steps array.", code: "INVALID_REQUEST")
        }
        let stopOnError = request.stopOnError ?? true
        var results: [[String: Any]] = []
        for (index, step) in steps.enumerated() {
            do {
                var out = try await perform(step)
                out["ok"] = true
                out["step"] = index
                results.append(out)
            } catch let error as HeadlessError {
                results.append(["ok": false, "step": index, "error": error.message, "errorCode": error.code])
                if stopOnError {
                    return ["results": results, "failedStep": index, "error": error.message, "errorCode": error.code]
                }
            }
        }
        return ["results": results]
    }

    private func performScreenshot(_ request: Request) async throws -> [String: Any] {
        let config = WKSnapshotConfiguration()
        if let target = request.ref ?? request.selector, !target.isEmpty {
            let rectScript = """
            const el = /^@e\\d+$/.test(target) ? globalThis.__barcRefs?.get(target) : document.querySelector(target);
            if (!el || !el.isConnected) return null;
            el.scrollIntoView({ block: 'center', inline: 'nearest', behavior: 'instant' });
            const r = el.getBoundingClientRect();
            return { x: Math.max(0, r.left), y: Math.max(0, r.top), w: Math.max(1, r.width), h: Math.max(1, r.height) };
            """
            guard let box = try await script(rectScript, ["target": target]) as? [String: Double],
                  let x = box["x"], let y = box["y"], let w = box["w"], let h = box["h"] else {
                throw HeadlessError("Screenshot target not found.", code: "NOT_FOUND")
            }
            config.rect = CGRect(x: x, y: y, width: w, height: h)
        } else if request.fullPage == true {
            let dims = try await script("return { w: Math.min(document.documentElement.scrollWidth, 4096), h: Math.min(document.documentElement.scrollHeight, 12000) }") as? [String: Double]
            let w = dims?["w"] ?? Double(viewport.width)
            let h = dims?["h"] ?? Double(viewport.height)
            config.rect = CGRect(x: 0, y: 0, width: max(1, w), height: max(1, h))
        }

        let image: NSImage = try await withCheckedThrowingContinuation { cont in
            view.takeSnapshot(with: config) { img, err in
                if let img { cont.resume(returning: img) }
                else { cont.resume(throwing: HeadlessError(err?.localizedDescription ?? "Screenshot failed.", code: "SCREENSHOT_FAILED")) }
            }
        }
        guard let tiff = image.tiffRepresentation,
              let rep = NSBitmapImageRep(data: tiff),
              let png = rep.representation(using: .png, properties: [:]) else {
            throw HeadlessError("Failed to encode PNG screenshot.", code: "SCREENSHOT_FAILED")
        }
        if let path = request.path, !path.isEmpty {
            let dst = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
            try FileManager.default.createDirectory(at: dst.deletingLastPathComponent(), withIntermediateDirectories: true)
            try png.write(to: dst, options: .atomic)
            return ["path": dst.path, "width": rep.pixelsWide, "height": rep.pixelsHigh, "bytes": png.count]
        }
        return ["base64": png.base64EncodedString(), "width": rep.pixelsWide, "height": rep.pixelsHigh, "bytes": png.count]
    }

    private static func classifyActionError(_ status: String?) -> String {
        guard let status else { return "ACTION_FAILED" }
        if status.contains("No matching") || status.contains("Unknown element ref") || status.contains("Stale element ref") {
            return "NOT_FOUND"
        }
        if status.contains("Ambiguous") { return "AMBIGUOUS" }
        if status.contains("Disabled") { return "DISABLED" }
        if status.contains("Not editable") { return "NOT_EDITABLE" }
        return "ACTION_FAILED"
    }

    private func autofill(_ request: Request, url: URL) async throws {
        guard url.scheme == "https", let host = url.host(),
              let origin = request.origin, let expected = URL(string: origin),
              expected.scheme == "https", expected.host() == host,
              KeychainPasswordStore.port(for: expected) == KeychainPasswordStore.port(for: url),
              try await script("return location.origin === origin", ["origin": origin]) as? Bool == true else {
            throw HeadlessError("Specify the current HTTPS origin.", code: "AUTH_FAILED")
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
            throw HeadlessError("No unique approved login. Check autofill settings or specify username.", code: "AUTH_FAILED")
        }
        try Self.checkLock()
        guard try await script(Self.loginForm, ["origin": origin, "username": login.username,
                                                "password": login.password]) as? Bool == true else {
            throw HeadlessError("No single same-origin login form.", code: "AUTH_FAILED")
        }
    }

    // MARK: - Self-describing help & JSON schema for AI agents

    nonisolated static let helpText = """
    barc headless spaces                          Show saved Spaces and their profiles (default)
    barc headless list                            List profiles and Spaces as JSON
    barc headless --schema                        Print machine-readable JSON schema of all ops
    barc headless fetch URL [flags]               One-shot fetch/snapshot/extract/screenshot
      Flags: --ephemeral (default if no profile) | --profile P | --space S
             --snapshot | --compact | --text | --markdown | --html | --links | --raw
             --wait SELECTOR | --wait-text TEXT | --scope SELECTOR | --js CODE
             --screenshot PATH [--full-page] | --pdf PATH
             --block-media | --width W | --height H | --timeout SEC

    barc headless [--ephemeral | --space NAME | --profile NAME] [--block-media] [--width W] [--height H]
      NDJSON interactive session (one JSON object per line; optional "id" echoed with "ms"):
      {"op":"open","url":"https://example.org","timeout":15}
      {"op":"snapshot","compact":true,"maxControls":150,"maxText":12000,"selector":"main"}
      {"op":"click","ref":"@e2","waitForNavigation":true}
      {"op":"fill","ref":"@e1","value":"hello","submit":true}
      {"op":"select","ref":"@e3","value":"Option A"}
      {"op":"press","key":"Enter","ref":"@e1"}
      {"op":"hover","ref":"@e4"}  |  {"op":"scroll","direction":"down"}
      {"op":"wait","selector":"#results","text":"Done","timeout":10}
      {"op":"eval","js":"return document.title"}
      {"op":"markdown"} | {"op":"text"} | {"op":"html"} | {"op":"links"}
      {"op":"screenshot","path":"/tmp/page.png","fullPage":true}  |  {"op":"pdf","path":"/tmp/page.pdf"}
      {"op":"console","clear":true}  |  {"op":"viewport","width":390,"height":844}
      {"op":"tabs"} | {"op":"new_tab","url":"..."} | {"op":"switch_tab","tab":2} | {"op":"close_tab","tab":2}
      {"op":"back"} | {"op":"forward"} | {"op":"reload"}
      {"op":"batch","steps":[{"op":"open","url":"..."},{"op":"snapshot","compact":true}]}
      {"op":"autofill","origin":"https://example.org"}
      {"op":"quit"}
    """

    nonisolated static func makeSchemaDocument() -> [String: Any] {
        [
            "protocol": 2,
            "cli": [
                "oneShot": "barc headless fetch URL [--ephemeral|--profile P|--space S] [--compact|--snapshot|--markdown|--text|--html|--links|--raw] [--wait SEL] [--wait-text STR] [--js CODE] [--screenshot PATH [--full-page]] [--pdf PATH] [--block-media] [--timeout SEC]",
                "session": "barc headless [--ephemeral|--profile P|--space S] [--block-media] [--width W] [--height H]"
            ],
            "envelope": [
                "requestOptional": ["id", "timeout"],
                "responseFields": ["ok", "id?", "ms?", "error?", "errorCode?"]
            ],
            "ops": [
                "open": ["url", "timeout?"],
                "snapshot": ["selector?", "compact?", "maxControls?", "maxText?", "includeText?"],
                "click": ["ref|selector", "waitForNavigation?"],
                "fill": ["ref|selector", "value", "submit?"],
                "select": ["ref|selector", "value"],
                "press": ["key", "ref|selector?", "waitForNavigation?"],
                "hover": ["ref|selector"],
                "focus": ["ref|selector"],
                "scroll": ["ref|selector?", "direction?(up|down|top|bottom)", "amount?", "x?", "y?"],
                "wait": ["selector?", "ref?", "text?", "urlContains?", "hidden?", "ms?", "timeout?"],
                "eval": ["js", "world?(page|isolated)"],
                "text": ["selector?", "maxLength?"],
                "markdown": ["selector?", "maxLength?"],
                "html": ["selector?", "maxLength?"],
                "links": ["selector?"],
                "screenshot": ["path?", "ref|selector?", "fullPage?"],
                "pdf": ["path"],
                "console": ["clear?"],
                "viewport": ["width", "height"],
                "tabs": [],
                "new_tab": ["url?"],
                "switch_tab": ["tab"],
                "close_tab": ["tab?"],
                "back": [],
                "forward": [],
                "reload": [],
                "batch": ["steps", "stopOnError?"],
                "autofill": ["origin", "username?"],
                "help": [],
                "quit": []
            ]
        ]
    }
}
