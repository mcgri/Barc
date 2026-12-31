import AppKit
import Darwin
import Foundation
import Testing
import WebKit
@testable import Barc

@Suite("Experimental Blood Engine")
struct BloodEngineTests {

    // MARK: - URL Policy

    @Test("Allows public HTTPS URLs", arguments: [
        "https://example.com/",
        "https://www.iana.org/help/example-domains",
        "https://developer.apple.com/documentation/webkit",
        "https://1.1.1.1/",
        "https://8.8.8.8/dns-query",
        "https://[2606:4700:4700::1111]/"
    ])
    func allowsPublicHTTPS(raw: String) throws {
        let url = try #require(URL(string: raw))
        #expect(BloodURLPolicy.validate(url).isAllowed)
    }

    @Test("Blocks local files, non-HTTPS schemes, credentials, and private/local networks", arguments: [
        "file:///etc/hosts",
        "file:///Users/test/secret.txt",
        "http://example.com/",
        "data:text/html,<h1>hi</h1>",
        "javascript:alert(1)",
        "ftp://example.com/file",
        "barc://newtab",
        "https://user:pass@example.com/",
        "https://localhost/",
        "https://localhost:8443/",
        "https://app.localhost/",
        "https://printer.local/",
        "https://service.internal/",
        "https://gateway.home.arpa/",
        "https://router/",
        "https://0.0.0.0/",
        "https://10.0.0.1/",
        "https://100.64.0.1/",
        "https://127.0.0.1/",
        "https://127.0.0.2:8443/",
        "https://169.254.169.254/latest/meta-data/",
        "https://172.16.0.1/",
        "https://172.31.255.254/",
        "https://192.168.1.1/",
        "https://198.18.0.1/",
        "https://224.0.0.1/",
        "https://240.0.0.1/",
        "https://2130706433/",
        "https://0x7f000001/",
        "https://[::1]/",
        "https://[::]/",
        "https://[fc00::1]/",
        "https://[fd12:3456::1]/",
        "https://[fe80::1]/",
        "https://[ff02::1]/",
        "https://[::ffff:127.0.0.1]/",
        "https://[::ffff:192.168.1.1]/",
        "https://[::ffff:169.254.169.254]/"
    ])
    func blocksUnsafeURLs(raw: String) throws {
        let url = try #require(URL(string: raw))
        let decision = BloodURLPolicy.validate(url)
        #expect(!decision.isAllowed)
        #expect(decision.blockReason?.isEmpty == false)
    }

    // MARK: - Sandbox Profile

    @Test("Rejects broad or system directories for isolated Blood cache", arguments: [
        "/",
        "/Users",
        "/Users/someone",
        "/Volumes",
        "/Volumes/DiskC",
        "/System/Library",
        "/Library/Caches",
        "/private/etc/hosts"
    ])
    func rejectsUnsafeCacheDirectories(path: String) {
        #expect(throws: BloodSandboxProfile.ValidationError.self) {
            try BloodSandboxProfile.validateCachePath(path)
        }
    }

    @Test("Builds Seatbelt profile denying /Users and /Volumes while allowing exact binary and cache")
    func buildsStrictSeatbeltProfile() throws {
        let profile = try BloodSandboxProfile.makeProfile(
            binaryPath: "/Applications/Barc.app/Contents/MacOS/barc-blood-engine",
            cacheDirectoryPath: "/Users/alice/Library/Caches/io.github.mcgri.Barc/blood-engine-cache"
        )
        #expect(profile.contains("(deny file-read* (subpath \"/Users\"))"))
        #expect(profile.contains("(deny file-write* (subpath \"/Users\"))"))
        #expect(profile.contains("(deny file-read* (subpath \"/Volumes\"))"))
        #expect(profile.contains("(deny file-write* (subpath \"/Volumes\"))"))
        #expect(profile.contains("(allow file-read* (literal \"/Applications/Barc.app/Contents/MacOS/barc-blood-engine\"))"))
        #expect(profile.contains("(allow file-read* file-write* (subpath \"/Users/alice/Library/Caches/io.github.mcgri.Barc/blood-engine-cache\"))"))
        #expect(profile.contains("(deny network-outbound (remote ip \"localhost:*\"))"))
        #expect(profile.contains("(deny network-inbound)"))
    }

    // MARK: - CDP Framer

    @Test("CDP framer splits NUL-delimited messages across arbitrary chunk boundaries")
    func cdpFramerHandlesFragmentation() throws {
        var framer = BloodCDPFramer()
        let first = try BloodCDPFramer.encode(["id": 1, "result": ["ok": true]])
        let second = try BloodCDPFramer.encode(["method": "Page.loadEventFired", "params": [:]])
        var combined = Data()
        combined.append(first)
        combined.append(second)

        let splitAt = first.count / 2
        let part1 = Data(combined[..<splitAt])
        let part2 = Data(combined[splitAt...])

        #expect(framer.append(part1).isEmpty)
        let messages = framer.append(part2)
        #expect(messages.count == 2)

        let obj1 = try #require(try JSONSerialization.jsonObject(with: messages[0]) as? [String: Any])
        let obj2 = try #require(try JSONSerialization.jsonObject(with: messages[1]) as? [String: Any])
        #expect(obj1["id"] as? Int == 1)
        #expect(obj2["method"] as? String == "Page.loadEventFired")
    }

    // MARK: - Availability & Release Isolation

    @Test("Availability stays false when helper is neither bundled nor configured via env")
    func unavailableWithoutHelper() {
        let resolved = BloodEngineAvailability.resolveBinaryURL(environment: [:], bundle: Bundle(for: MenuDelegateStub.self))
        #expect(resolved == nil)
    }

    @MainActor
    @Test("TabOptionsMenu hides Blood switch in normal builds and shows it when enabled")
    func tabOptionsMenuVisibility() {
        let hiddenMenu = TabOptionsMenu.make(
            retained: false, muted: false, canMute: false, canRemove: true,
            canSplit: false, addingSplit: false, canReplacePinnedURL: false,
            canCustomize: false, owner: nil, destinations: [],
            canArchiveOther: false, canArchiveAbove: false, canArchiveBelow: false,
            usesBloodEngine: false, canToggleBloodEngine: false
        ) { _ in }
        #expect(!hiddenMenu.items.contains(where: { $0.title.contains("Blood") || $0.title.contains("WebKit") }))

        let optInMenu = TabOptionsMenu.make(
            retained: false, muted: false, canMute: false, canRemove: true,
            canSplit: false, addingSplit: false, canReplacePinnedURL: false,
            canCustomize: false, owner: nil, destinations: [],
            canArchiveOther: false, canArchiveAbove: false, canArchiveBelow: false,
            usesBloodEngine: false, canToggleBloodEngine: true
        ) { _ in }
        #expect(optInMenu.items.contains(where: { $0.title == "Switch to Blood Engine (Experimental)" }))

        let bloodMenu = TabOptionsMenu.make(
            retained: false, muted: false, canMute: false, canRemove: true,
            canSplit: false, addingSplit: false, canReplacePinnedURL: false,
            canCustomize: false, owner: nil, destinations: [],
            canArchiveOther: false, canArchiveAbove: false, canArchiveBelow: false,
            usesBloodEngine: true, canToggleBloodEngine: false
        ) { _ in }
        #expect(bloodMenu.items.contains(where: { $0.title == "Return to WebKit" }))
    }

    // MARK: - Tab Model & Fallback

    @MainActor
    @Test("Tab defaults to WebKit, blocks disallowed URLs in Blood mode, and cleanly returns to WebKit")
    func tabBloodLifecycleAndFallback() throws {
        let service = BloodEngineService(binaryResolver: { nil })
        let tab = Tab(url: StartPage.url, identity: .standard)

        #expect(tab.engineMode == .webKit)
        #expect(!tab.usesBloodEngine)

        #expect(tab.switchToBloodEngine(service: service))
        #expect(tab.usesBloodEngine)
        #expect(tab.currentWebView == nil)
        #expect(tab.contentOverlay is BloodTabView)
        #expect(!tab.allowsAutomaticHibernation)
        #expect(!tab.isSidebarPlaceholder)
        #expect(service.activeSessionCount == 1)

        // Attempt local file & private network in Blood mode -> blocked without launching engine
        tab.load(try #require(URL(string: "file:///etc/hosts")))
        #expect(tab.failure != nil)
        #expect(!service.isRunning)

        tab.load(try #require(URL(string: "https://127.0.0.1:8443/secret")))
        #expect(tab.failure != nil)
        #expect(!service.isRunning)

        // Snapshot never persists Blood mode so relaunched tabs default to WebKit
        let snap = tab.snapshot()
        let restored = Tab(restoring: snap, identity: .standard)
        #expect(restored.engineMode == .webKit)

        // Return to WebKit cleans up the Blood session
        tab.switchToWebKitEngine()
        #expect(tab.engineMode == .webKit)
        #expect(!tab.usesBloodEngine)
        #expect(tab.activeBloodSession == nil)
        #expect(service.activeSessionCount == 0)
        service.shutdownImmediately()
    }

    // MARK: - Live Sandboxed Blood Browser Integration

    @MainActor
    @Test("Live sandboxed Blood tab loads public HTTPS, clicks links, navigates history, scrolls, resizes, isolates contexts, and cleans up")
    func liveBloodEngineIntegration() async throws {
        guard let binaryURL = BloodEngineAvailability.resolveBinaryURL() else {
            // Skipped in normal test runs where BARC_BLOOD_ENGINE_PATH is unset.
            return
        }

        let scratchRoot = FileManager.default.homeDirectoryForCurrentUser
            .appending(path: "AgentWork/scratch/barc-blood-integration", directoryHint: .isDirectory)
        let cacheDir = scratchRoot.appending(path: "swift-test-cache-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: cacheDir) }

        let service = BloodEngineService(
            binaryResolver: { binaryURL },
            cacheDirectoryResolver: { cacheDir },
            idleShutdownDelay: .milliseconds(200)
        )
        defer { service.shutdownImmediately() }

        final class RecordingDelegate: TabDelegate {
            var visitedURLs: [URL] = []
            func tab(_ tab: Tab, requestsNewTabWith configuration: WKWebViewConfiguration) -> Tab { tab }
            func tab(_ tab: Tab, didVisit url: URL, title: String) { visitedURLs.append(url) }
            func tab(_ tab: Tab, didRetitle url: URL, to title: String) {}
        }

        let delegate = RecordingDelegate()
        let tab1 = Tab(url: try #require(URL(string: "https://barc.cc/")), identity: .standard)
        tab1.delegate = delegate
        #expect(tab1.switchToBloodEngine(service: service))

        let session1 = try #require(tab1.activeBloodSession)
        session1.updateViewport(size: NSSize(width: 960, height: 800), backingScale: 1.0)
        session1.setVisible(true)

        // Wait for https://barc.cc/ to finish loading and capture a frame.
        let loaded = await waitUntil(timeoutSeconds: 15.0) {
            !tab1.isLoading && tab1.pageTitle?.contains("Barc") == true && session1.latestImage != nil
        }
        #expect(loaded, "Expected Barc to load and render a frame in Blood tab")
        #expect(tab1.displayURL.host() == "barc.cc")
        #expect(tab1.currentWebView == nil)
        // Sensitive browsing isolation: Blood tab visits must not enter Barc history.
        #expect(delegate.visitedURLs.isEmpty)

        // Verify isolated font index was created inside our dedicated cache dir.
        let fontIndex = cacheDir.appending(path: "blood-browser/fonts.idx")
        #expect(FileManager.default.fileExists(atPath: fontIndex.path))

        // Verify subresource private-network fetch is blocked inside Blood.
        let fetchResult = try await session1.evaluateJavaScript(
            "(() => { try { var x = new XMLHttpRequest(); x.open('GET', 'http://127.0.0.1:80/', false); x.send(); return 'allowed'; } catch (e) { return 'blocked'; } })()"
        ) as? String
        #expect(fetchResult == "blocked")

        // Verify resize updates innerWidth / innerHeight.
        session1.updateViewport(size: NSSize(width: 900, height: 760), backingScale: 1.0)
        let resized = await waitUntil(timeoutSeconds: 5.0) {
            let val = try? await session1.evaluateJavaScript("window.innerWidth")
            let w = (val as? Double) ?? Double(val as? Int ?? 0)
            return Int(w.rounded()) == 900
        }
        #expect(resized)

        // Verify clicking a real link navigates and updates history.
        let linkJSON = try await session1.evaluateJavaScript(
            "(() => { const a = document.createElement('a'); a.href='/releases/'; a.textContent='Release notes'; a.style.cssText='position:fixed;left:40px;top:150px;background:white;color:black;z-index:2147483647;padding:10px'; document.body.appendChild(a); const r = a.getBoundingClientRect(); return JSON.stringify({x: r.left + r.width/2, y: r.top + r.height/2}); })()"
        ) as? String
        let linkData = try #require(linkJSON?.data(using: .utf8))
        let coords = try #require(try JSONSerialization.jsonObject(with: linkData) as? [String: Double])
        let lx = try #require(coords["x"])
        let ly = try #require(coords["y"])

        session1.dispatchMouse(type: "mousePressed", x: lx, y: ly, button: "left", clickCount: 1)
        session1.dispatchMouse(type: "mouseReleased", x: lx, y: ly, button: "left", clickCount: 1)

        let navigated = await waitUntil(timeoutSeconds: 15.0) {
            tab1.displayURL.path.hasPrefix("/releases") && !tab1.isLoading && tab1.canGoBack
        }
        #expect(navigated, "Expected release page. URL \(tab1.displayURL), loading \(tab1.isLoading), canGoBack \(tab1.canGoBack), failure \(String(describing: tab1.failure))")

        // Verify wheel scrolling works on the releases page.
        session1.dispatchWheel(at: NSPoint(x: 400, y: 300), deltaX: 0, deltaY: 220)
        let scrolled = await waitUntil(timeoutSeconds: 5.0) {
            let val = try? await session1.evaluateJavaScript("window.scrollY")
            let sy = (val as? Double) ?? Double(val as? Int ?? 0)
            return sy > 0
        }
        #expect(scrolled, "Wheel scroll should advance window.scrollY")

        // Verify Back & Forward history navigation.
        tab1.goBack()
        let wentBack = await waitUntil(timeoutSeconds: 10.0) {
            tab1.displayURL.path == "/" && !tab1.isLoading && tab1.canGoForward
        }
        #expect(wentBack, "goBack() should return to barc.cc and enable Forward")

        // Verify per-tab BrowserContext isolation (localStorage in tab1 not visible in tab2).
        _ = try await session1.evaluateJavaScript("localStorage.setItem('barc_iso_probe', 'secret-1')")

        let tab2 = Tab(url: try #require(URL(string: "https://barc.cc/")), identity: .standard)
        #expect(tab2.switchToBloodEngine(service: service))
        let session2 = try #require(tab2.activeBloodSession)
        session2.setVisible(true)
        let loaded2 = await waitUntil(timeoutSeconds: 15.0) {
            !tab2.isLoading && tab2.pageTitle?.contains("Barc") == true
        }
        #expect(loaded2)
        let leaked = try await session2.evaluateJavaScript("localStorage.getItem('barc_iso_probe') || ''") as? String
        #expect(leaked == "", "Second Blood tab must not share localStorage with first Blood tab")

        // Verify cleanup & process termination on fallback + close.
        let pid = try #require(service.processID)
        tab1.switchToWebKitEngine()
        tab2.unload()
        #expect(service.activeSessionCount == 0)

        let autoStopped = await waitUntil(timeoutSeconds: 5.0) {
            !service.isRunning && kill(pid, 0) != 0
        }
        #expect(autoStopped, "Blood engine process should terminate cleanly once all Blood tabs close")
    }

    @MainActor
    private func waitUntil(timeoutSeconds: Double, condition: @escaping () async -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(timeoutSeconds)
        while ContinuousClock.now < deadline {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return await condition()
    }
}

@Suite("Blood tab controls")
@MainActor
struct BloodTabButtonTests {
    @Test("Drop switches only the bound tab and resets on cell reuse")
    func toggleAndReuse() {
        let first = Tab(url: StartPage.url, identity: .standard)
        let second = Tab(url: StartPage.url, identity: .standard)
        let button = BloodTabButton(enabled: { true })
        button.bind(first)
        #expect(!button.isHidden && button.image != nil)
        button.performClick(nil)
        #expect(first.usesBloodEngine && !second.usesBloodEngine)
        #expect(button.contentTintColor == .systemRed)
        #expect(button.accessibilityLabel()?.contains("WebKit") == true)
        button.bind(second)
        #expect(button.contentTintColor == .secondaryLabelColor)
        button.performClick(nil)
        #expect(second.usesBloodEngine)
        button.performClick(nil)
        #expect(!second.usesBloodEngine && first.usesBloodEngine)
        first.switchToWebKitEngine()
        let disabled = BloodTabButton(enabled: { false })
        disabled.bind(first)
        #expect(disabled.isHidden)
    }

    @Test("Sidebar and horizontal tabs have a clickable engine control")
    func hitTargets() {
        let tab = Tab(url: StartPage.url, identity: .standard)
        tab.switchToBloodEngine()
        defer { tab.switchToWebKitEngine() }
        let row = TabRowView()
        row.configure(.init(title: "Test tab"))
        row.bloodButton.bind(tab)
        let strip = TabStripCell(tab: tab, isPrivate: true)
        for button in [row.bloodButton, strip.bloodButton] {
            guard let host = button.superview else { Issue.record("Missing host"); return }
            host.frame = NSRect(x: 0, y: 0, width: 220, height: 36)
            host.layoutSubtreeIfNeeded()
            #expect(button.frame.width >= 20 && !button.isHidden)
            #expect(host.hitTest(NSPoint(x: button.frame.midX, y: button.frame.midY)) === button)
        }
        strip.bloodButton.performClick(nil)
        #expect(!tab.usesBloodEngine)
    }
}

extension BloodEngineTests {
    /// Optional offline load test. Pass a trusted local HTML fixture via BARC_BLOOD_TEST_HTML.
    @MainActor
    @Test("Isolated tabs retain independent state and release their workers",
          .enabled(if: ProcessInfo.processInfo.environment["BARC_BLOOD_TEST_HTML"] != nil))
    func bloodTabStress() async throws {
        let path = try #require(ProcessInfo.processInfo.environment["BARC_BLOOD_TEST_HTML"])
        let html = try String(contentsOfFile: path, encoding: .utf8)
        let cache = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: cache) }
        let service = BloodEngineService(
            binaryResolver: { BloodEngineAvailability.resolveBinaryURL() },
            cacheDirectoryResolver: { cache },
            idleShutdownDelay: .milliseconds(200)
        )
        var tabs = [Tab]()
        defer { service.shutdownImmediately() }
        for index in 1...50 {
            tabs.last?.activeBloodSession?.setVisible(false)
            let tab = Tab(url: StartPage.url, identity: .standard)
            tabs.append(tab)
            tab.switchToBloodEngine(service: service)
            let session = try #require(tab.activeBloodSession)
            session.updateViewport(size: NSSize(width: 960, height: 640), backingScale: 1)
            session.setVisible(true)
            let source = html.replacingOccurrences(of: "INDEX", with: String(index))
            let literal = String(decoding: try JSONEncoder().encode(source), as: UTF8.self)
            _ = try await session.evaluateJavaScript("document.open();document.write(\(literal));document.close();window.tabNumber=\(index);document.body.offsetHeight")
            session.requestSurfaceFrame()
            let rendered = await waitUntil(timeoutSeconds: 5) { session.hasRenderedFrame }
            try #require(rendered)
            if [1,10,25,50].contains(index) {
                try await Task.sleep(for: .seconds(1.5))
                let root = try #require(service.processID)
                var children = [pid_t](repeating: 0, count: 128)
                let count = children.withUnsafeMutableBytes { proc_listchildpids(root, $0.baseAddress, Int32($0.count)) }
                let pids = [root] + children.filter { $0 > 0 }
                try #require(count > 0)
                var bytes: UInt64 = 0
                for pid in pids {
                    var info = rusage_info_v4()
                    let rc = withUnsafeMutablePointer(to: &info) {
                        $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V4, $0) }
                    }
                    try #require(rc == 0)
                    bytes += info.ri_phys_footprint
                }
                print("\(session.engineName) helper and workers: \(index) tabs, \(pids.count) processes, \(bytes / 1048576) MiB")
            }
        }
        for (offset, tab) in tabs.enumerated() {
            let value = try await tab.activeBloodSession?.evaluateJavaScript("window.tabNumber") as? Int
            #expect(value == offset + 1)
            tab.switchToWebKitEngine()
        }
        #expect(service.activeSessionCount == 0)
        let stopped = await waitUntil(timeoutSeconds: 5) { !service.isRunning }
        #expect(stopped)
    }
}

extension BloodEngineTests {
    @MainActor
    @Test("Chromium switches to a native tab view and back without a Blood worker",
          .enabled(if: ChromiumEngine.available))
    func chromiumRoundTrip() throws {
        let tab = Tab(url: try #require(URL(string: "https://barc.cc/")), identity: .standard)
        defer { tab.unload() }
        tab.toggleChromiumEngine()
        #expect(tab.contentOverlay is ChromiumTabView)
        #expect(tab.usesChromiumEngine && tab.currentWebView == nil)
        #expect(tab.activeBloodSession == nil)
        tab.toggleChromiumEngine()
        #expect(tab.engineMode == .webKit)
    }
}
