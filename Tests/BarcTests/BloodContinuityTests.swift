import AppKit
import Darwin
import Foundation
import Testing
@testable import Barc

@Suite("Blood Same-Tab Context Continuity", .serialized)
struct BloodContinuityTests {

    // MARK: - Scope & Default Policy Unit Tests

    @Test("Continuity scope requires both tab ID and profile identity to match")
    func scopeRequiresExactTabAndProfileMatch() {
        let tabA = UUID()
        let tabB = UUID()
        let profile1 = Space.Identity.makeIsolated()
        let profile2 = Space.Identity.makeIsolated()
        let private1 = Space.Identity.makeEphemeral()

        let aStandard = BloodContinuityScope(tabID: tabA, identity: .standard)
        let aStandardCopy = BloodContinuityScope(tabID: tabA, identity: .standard)
        let bStandard = BloodContinuityScope(tabID: tabB, identity: .standard)
        let aProfile1 = BloodContinuityScope(tabID: tabA, identity: profile1)
        let aProfile2 = BloodContinuityScope(tabID: tabA, identity: profile2)
        let aPrivate1 = BloodContinuityScope(tabID: tabA, identity: private1)

        #expect(aStandard == aStandardCopy)
        #expect(aStandard != bStandard)
        #expect(aStandard != aProfile1)
        #expect(aProfile1 != aProfile2)
        #expect(aProfile1 != aPrivate1)
        #expect(aStandard != aPrivate1)
    }

    @MainActor
    @Test("Default BloodTabSession disables continuity and preserves teardown-on-close")
    func defaultPolicyUnchanged() {
        let service = BloodEngineService(binaryResolver: { nil })
        defer { service.shutdownImmediately() }

        let session = BloodTabSession(service: service)
        #expect(session.continuityScope == nil)
        #expect(session.continuityPolicy == .disabled)
        #expect(session.continuityStatus == .freshContext)
        #expect(service.activeSessionCount == 1)
        #expect(service.retainedContextCount == 0)

        let retained = session.suspendRetainingContext()
        #expect(!retained)
        #expect(session.isClosed)
        #expect(service.activeSessionCount == 0)
        #expect(service.retainedContextCount == 0)
    }

    @MainActor
    @Test("Blocked URL with opt-in continuity never starts Blood or retains an empty context")
    func blockedURLDoesNotStartEngine() throws {
        let service = BloodEngineService(binaryResolver: { nil })
        defer { service.shutdownImmediately() }

        let scope = BloodContinuityScope(tabID: UUID(), identity: .standard)
        let session = BloodTabSession(
            service: service,
            continuityScope: scope,
            continuityPolicy: .enabled()
        )
        session.navigate(to: try #require(URL(string: "https://127.0.0.1:8443/private")))
        #expect(session.isBlockedByPolicy)
        #expect(!service.isRunning)

        #expect(!session.suspendRetainingContext())
        #expect(service.retainedContextCount == 0)
    }

    // MARK: - Live Sandboxed Same-Tab Continuity Integration

    @MainActor
    @Test("Same-tab Blood continuity retains HttpOnly cookies, localStorage, and IndexedDB with zero live pages/workers while in WebKit")
    func sameTabRoundTripRetainsContextWithoutLiveWorker() async throws {
        guard let binaryURL = resolveNativeHelperForTests() else { return }

        let cacheDir = makeScratchCacheDir(prefix: "roundtrip")
        defer { try? FileManager.default.removeItem(at: cacheDir) }

        let service = BloodEngineService(
            binaryResolver: { binaryURL },
            cacheDirectoryResolver: { cacheDir },
            idleShutdownDelay: .milliseconds(200)
        )
        defer { service.shutdownImmediately() }

        let tabID = UUID()
        let profile = Space.Identity.makeIsolated()
        let scope = BloodContinuityScope(tabID: tabID, identity: profile)

        // 1. Open Blood tab and establish synthetic local state on a synthetic
        //    public HTTPS origin fulfilled entirely locally via CDP Fetch.
        let session1 = BloodTabSession(
            service: service,
            continuityScope: scope,
            continuityPolicy: .enabled()
        )
        session1.updateViewport(size: NSSize(width: 640, height: 480), backingScale: 1.0)
        session1.setVisible(true)
        _ = try await session1.evaluateJavaScript("1")

        let client = try service.ensureClient()
        let frontPID = try #require(service.processID)
        let originalContextId = try #require(session1.browserContextId)
        let target1 = try #require(session1.targetId)
        #expect(session1.continuityStatus == .freshContext)

        let loginHTML = """
        <!doctype html><html><head><title>Synthetic Login</title></head>
        <body style="margin:0;background:#103050;color:#fff"><h1>Signed In</h1>
        <script>
        localStorage.setItem('syn_theme', 'obsidian');
        sessionStorage.setItem('syn_ephemeral', 'tab-local-only');
        window.__idbReady = new Promise((resolve, reject) => {
            const req = indexedDB.open('syn_continuity_db', 1);
            req.onupgradeneeded = () => { req.result.createObjectStore('kv'); };
            req.onsuccess = () => {
                const db = req.result;
                const tx = db.transaction('kv', 'readwrite');
                tx.objectStore('kv').put('idb-persisted-val', 'k1');
                tx.oncomplete = () => { db.close(); resolve('written'); };
                tx.onerror = () => reject(tx.error);
            };
            req.onerror = () => reject(req.error);
        });
        </script></body></html>
        """

        let responder1 = try await SyntheticHTTPSResponder.attach(
            to: target1,
            on: client,
            routes: [
                "/login": .init(
                    headers: [
                        ("Content-Type", "text/html; charset=utf-8"),
                        ("Set-Cookie", "syn_httponly=sess-alpha-1; Path=/; Secure; HttpOnly; SameSite=Lax"),
                        ("Set-Cookie", "syn_visible=pref-dark; Path=/; Max-Age=3600; Secure")
                    ],
                    body: loginHTML
                )
            ]
        )

        session1.navigate(to: try #require(URL(string: "https://continuity-fixture.example/login")))
        let loaded1 = await waitUntil(timeoutSeconds: 10.0) {
            !session1.isLoading && session1.pageTitle == "Synthetic Login" && session1.hasRenderedFrame
        }
        try #require(loaded1, "Expected synthetic login page to load and render in Blood")

        let idbWritten = await waitUntil(timeoutSeconds: 5.0) {
            let state = try? await session1.evaluateJavaScript(
                "(() => { if (!window.__idbDone) { window.__idbReady.then(v => window.__idbDone = v); } return window.__idbDone || ''; })()"
            ) as? String
            return state == "written"
        }
        #expect(idbWritten, "Expected synthetic IndexedDB write to commit before suspend")

        let initialDocCookie = try await session1.evaluateJavaScript("document.cookie") as? String ?? ""
        #expect(initialDocCookie.contains("syn_visible=pref-dark"))
        #expect(!initialDocCookie.contains("syn_httponly"), "HttpOnly cookie must remain invisible to JS")
        #expect(try await session1.evaluateJavaScript("localStorage.getItem('syn_theme')") as? String == "obsidian")
        #expect(try await session1.evaluateJavaScript("sessionStorage.getItem('syn_ephemeral')") as? String == "tab-local-only")

        let surface1 = try #require(session1.nativeSurface)
        responder1.detach()

        // 2. Temporarily switch to WebKit while retaining Blood's in-memory context.
        let retained = await session1.suspendRetainingContextAndWait()
        #expect(retained)
        #expect(session1.isClosed)
        #expect(session1.nativeSurface == nil)
        #expect(surface1.isClosed, "Shared-memory surface must close immediately on suspend")
        #expect(service.activeSessionCount == 0)
        #expect(service.retainedContextCount == 1)
        #expect(service.hasRetainedContext(for: scope))
        #expect(service.retainedContextInfo(for: scope)?.browserContextId == originalContextId)
        #expect(service.isRunning, "Front process must stay alive while a retained context is parked")

        // Verify zero page/worker targets remain in Blood for this context.
        let liveTargets = try await queryTargets(on: client)
        let contextTargets = liveTargets.filter { ($0["browserContextId"] as? String) == originalContextId }
        #expect(contextTargets.isEmpty, "Expected zero targets while tab is in WebKit, got \(contextTargets)")

        // Verify the Blood front process still holds the opaque context handle.
        let contextsWhileParked = try await queryBrowserContexts(on: client)
        #expect(contextsWhileParked.contains(originalContextId))

        // Verify zero child page-worker OS processes remain alive (after Blood's 200ms spare expiry).
        let zeroWorkers = await waitUntil(timeoutSeconds: 3.0) {
            self.childProcessIDs(of: frontPID).isEmpty
        }
        #expect(zeroWorkers, "Blood page worker processes should exit while context is parked in WebKit (remaining: \(childProcessIDs(of: frontPID)))")

        // Verify zero `.shm` files exist on disk.
        let surfacesDir = cacheDir.appending(path: "surfaces", directoryHint: .isDirectory)
        let shmFiles = (try? FileManager.default.contentsOfDirectory(atPath: surfacesDir.path)) ?? []
        #expect(shmFiles.isEmpty)

        // Verify idle shutdown does NOT kill the front process past idleShutdownDelay.
        try await Task.sleep(for: .milliseconds(350))
        #expect(service.isRunning)
        #expect(service.hasRetainedContext(for: scope))

        // 3. Return to Blood on the EXACT same tab + profile.
        let session2 = BloodTabSession(
            service: service,
            continuityScope: scope,
            continuityPolicy: .enabled()
        )
        session2.updateViewport(size: NSSize(width: 640, height: 480), backingScale: 1.0)
        session2.setVisible(true)
        _ = try await session2.evaluateJavaScript("1")

        #expect(session2.browserContextId == originalContextId)
        #expect(session2.continuityStatus == .reattachedRetainedContext(browserContextId: originalContextId))
        #expect(service.retainedContextCount == 0)

        let dashboardHTML = """
        <!doctype html><html><head><title>Synthetic Dashboard</title></head>
        <body style="margin:0;background:#105020;color:#fff"><h1>Returned</h1>
        <script>
        window.__idbRead = '';
        const req = indexedDB.open('syn_continuity_db', 1);
        req.onsuccess = () => {
            const db = req.result;
            const tx = db.transaction('kv', 'readonly');
            const g = tx.objectStore('kv').get('k1');
            g.onsuccess = () => { window.__idbRead = String(g.result || ''); db.close(); };
        };
        </script></body></html>
        """

        let target2 = try #require(session2.targetId)
        let responder2 = try await SyntheticHTTPSResponder.attach(
            to: target2,
            on: client,
            routes: [
                "/dashboard": .init(
                    headers: [("Content-Type", "text/html; charset=utf-8")],
                    body: dashboardHTML
                )
            ]
        )

        session2.navigate(to: try #require(URL(string: "https://continuity-fixture.example/dashboard")))
        let loaded2 = await waitUntil(timeoutSeconds: 10.0) {
            !session2.isLoading && session2.pageTitle == "Synthetic Dashboard" && session2.hasRenderedFrame
        }
        try #require(loaded2, "Expected synthetic dashboard to load and render after reattach")

        // Verify Blood sent BOTH HttpOnly session cookie and persistent cookie natively!
        let sentCookieHeader = responder2.capturedCookieHeader(forPath: "/dashboard") ?? ""
        #expect(sentCookieHeader.contains("syn_httponly=sess-alpha-1"), "HttpOnly session cookie must survive same-tab return (got '\(sentCookieHeader)')")
        #expect(sentCookieHeader.contains("syn_visible=pref-dark"), "Persistent cookie must survive same-tab return (got '\(sentCookieHeader)')")

        // Verify JS visibility rules, localStorage, IndexedDB, and sessionStorage boundary.
        let returnedDocCookie = try await session2.evaluateJavaScript("document.cookie") as? String ?? ""
        #expect(returnedDocCookie.contains("syn_visible=pref-dark"))
        #expect(!returnedDocCookie.contains("syn_httponly"))
        #expect(try await session2.evaluateJavaScript("localStorage.getItem('syn_theme')") as? String == "obsidian")
        #expect(try await session2.evaluateJavaScript("sessionStorage.getItem('syn_ephemeral') || ''") as? String == "",
                "sessionStorage must NOT persist across target close because no page remained alive")

        let idbRestored = await waitUntil(timeoutSeconds: 5.0) {
            (try? await session2.evaluateJavaScript("window.__idbRead") as? String) == "idb-persisted-val"
        }
        #expect(idbRestored, "IndexedDB state must survive same-tab reattach in Blood's BrowserContext")
        responder2.detach()

        // 4. Permanent close disposes context and allows Blood helper to shut down cleanly.
        await session2.closeAndWait()
        #expect(service.activeSessionCount == 0)
        #expect(service.retainedContextCount == 0)

        let stopped = await waitUntil(timeoutSeconds: 5.0) {
            !service.isRunning && kill(frontPID, 0) != 0
        }
        #expect(stopped, "Blood helper should terminate cleanly once tab closes permanently")
    }

    @MainActor
    @Test("Retained context is strictly isolated from other tabs and other profiles")
    func isolatedAcrossTabsAndProfiles() async throws {
        guard let binaryURL = resolveNativeHelperForTests() else { return }

        let cacheDir = makeScratchCacheDir(prefix: "isolation")
        defer { try? FileManager.default.removeItem(at: cacheDir) }

        let service = BloodEngineService(
            binaryResolver: { binaryURL },
            cacheDirectoryResolver: { cacheDir },
            idleShutdownDelay: .milliseconds(200)
        )
        defer { service.shutdownImmediately() }

        let tabA = UUID()
        let tabB = UUID()
        let profile1 = Space.Identity.makeIsolated()
        let profile2 = Space.Identity.makeIsolated()

        let scopeA1 = BloodContinuityScope(tabID: tabA, identity: profile1)
        let scopeB1 = BloodContinuityScope(tabID: tabB, identity: profile1)
        let scopeA2 = BloodContinuityScope(tabID: tabA, identity: profile2)

        // Seed Tab A / Profile 1 and suspend retaining context.
        let sessionA1 = BloodTabSession(service: service, continuityScope: scopeA1, continuityPolicy: .enabled())
        _ = try await sessionA1.evaluateJavaScript("1")
        let client = try service.ensureClient()
        let ctxA1 = try #require(sessionA1.browserContextId)
        let responderA1 = try await SyntheticHTTPSResponder.attach(
            to: try #require(sessionA1.targetId),
            on: client,
            routes: [
                "/seed": .init(
                    headers: [
                        ("Content-Type", "text/html"),
                        ("Set-Cookie", "syn_owner=tabA-profile1; Path=/; Secure; HttpOnly")
                    ],
                    body: "<!doctype html><title>Seed</title><script>localStorage.setItem('owner','tabA-p1');</script>"
                )
            ]
        )
        sessionA1.navigate(to: try #require(URL(string: "https://continuity-fixture.example/seed")))
        try #require(await waitUntil(timeoutSeconds: 8.0) { !sessionA1.isLoading && sessionA1.pageTitle == "Seed" })
        responderA1.detach()
        #expect(await sessionA1.suspendRetainingContextAndWait())

        // Different tab in the SAME profile must NOT inherit Tab A's retained context.
        let sessionB1 = BloodTabSession(service: service, continuityScope: scopeB1, continuityPolicy: .enabled())
        _ = try await sessionB1.evaluateJavaScript("1")
        #expect(sessionB1.browserContextId != ctxA1)
        #expect(sessionB1.continuityStatus == .freshContext)
        #expect(service.hasRetainedContext(for: scopeA1), "Other tab must not consume Tab A's retained context")

        let responderB1 = try await SyntheticHTTPSResponder.attach(
            to: try #require(sessionB1.targetId),
            on: client,
            routes: ["/probe": .init(headers: [("Content-Type", "text/html")], body: "<!doctype html><title>ProbeB1</title>")]
        )
        sessionB1.navigate(to: try #require(URL(string: "https://continuity-fixture.example/probe")))
        try #require(await waitUntil(timeoutSeconds: 8.0) { !sessionB1.isLoading && sessionB1.pageTitle == "ProbeB1" })
        #expect((responderB1.capturedCookieHeader(forPath: "/probe") ?? "").isEmpty)
        #expect(try await sessionB1.evaluateJavaScript("localStorage.getItem('owner') || ''") as? String == "")
        responderB1.detach()
        await sessionB1.closeAndWait()

        // Same tab ID under a DIFFERENT profile must NOT inherit Profile 1's retained context.
        let sessionA2 = BloodTabSession(service: service, continuityScope: scopeA2, continuityPolicy: .enabled())
        _ = try await sessionA2.evaluateJavaScript("1")
        #expect(sessionA2.browserContextId != ctxA1)
        #expect(sessionA2.continuityStatus == .freshContext)
        #expect(service.hasRetainedContext(for: scopeA1), "Different profile must not consume Profile 1's retained context")

        let responderA2 = try await SyntheticHTTPSResponder.attach(
            to: try #require(sessionA2.targetId),
            on: client,
            routes: ["/probe": .init(headers: [("Content-Type", "text/html")], body: "<!doctype html><title>ProbeA2</title>")]
        )
        sessionA2.navigate(to: try #require(URL(string: "https://continuity-fixture.example/probe")))
        try #require(await waitUntil(timeoutSeconds: 8.0) { !sessionA2.isLoading && sessionA2.pageTitle == "ProbeA2" })
        #expect((responderA2.capturedCookieHeader(forPath: "/probe") ?? "").isEmpty)
        #expect(try await sessionA2.evaluateJavaScript("localStorage.getItem('owner') || ''") as? String == "")
        responderA2.detach()
        await sessionA2.closeAndWait()

        // Original Tab A + Profile 1 still reattaches cleanly to ctxA1!
        let sessionA1Return = BloodTabSession(service: service, continuityScope: scopeA1, continuityPolicy: .enabled())
        _ = try await sessionA1Return.evaluateJavaScript("1")
        #expect(sessionA1Return.browserContextId == ctxA1)
        #expect(sessionA1Return.continuityStatus == .reattachedRetainedContext(browserContextId: ctxA1))
        await sessionA1Return.closeAndWait()
    }

    @MainActor
    @Test("Explicit teardown by tab close, profile clear, and clear-all disposes retained Blood contexts")
    func explicitTeardownAndLogoutReset() async throws {
        guard let binaryURL = resolveNativeHelperForTests() else { return }

        let cacheDir = makeScratchCacheDir(prefix: "teardown")
        defer { try? FileManager.default.removeItem(at: cacheDir) }

        let service = BloodEngineService(
            binaryResolver: { binaryURL },
            cacheDirectoryResolver: { cacheDir },
            idleShutdownDelay: .milliseconds(200)
        )
        defer { service.shutdownImmediately() }

        let tabA = UUID()
        let tabB = UUID()
        let tabC = UUID()
        let profile1 = Space.Identity.makeIsolated()
        let profile2 = Space.Identity.makeEphemeral()

        let scopeA = BloodContinuityScope(tabID: tabA, identity: profile1)
        let scopeB = BloodContinuityScope(tabID: tabB, identity: profile1)
        let scopeC = BloodContinuityScope(tabID: tabC, identity: profile2)

        func openAndSuspend(_ scope: BloodContinuityScope) async throws -> String {
            let s = BloodTabSession(service: service, continuityScope: scope, continuityPolicy: .enabled())
            _ = try await s.evaluateJavaScript("1")
            let ctx = try #require(s.browserContextId)
            #expect(await s.suspendRetainingContextAndWait())
            return ctx
        }

        let ctxA = try await openAndSuspend(scopeA)
        let ctxB = try await openAndSuspend(scopeB)
        let ctxC = try await openAndSuspend(scopeC)
        let client = try service.ensureClient()
        let frontPID = try #require(service.processID)

        #expect(service.retainedContextCount == 3)
        let allBefore = try await queryBrowserContexts(on: client)
        #expect(allBefore.contains(ctxA) && allBefore.contains(ctxB) && allBefore.contains(ctxC))

        // 1. Tab A closes while in WebKit -> only ctxA is disposed.
        await service.discardRetainedContextsAndWait(forTabID: tabA)
        #expect(!service.hasRetainedContext(for: scopeA))
        #expect(service.hasRetainedContext(for: scopeB))
        #expect(service.hasRetainedContext(for: scopeC))
        let afterTabA = try await queryBrowserContexts(on: client)
        #expect(!afterTabA.contains(ctxA))
        #expect(afterTabA.contains(ctxB) && afterTabA.contains(ctxC))

        // 2. Profile 1 clears site data / resets logout state -> ctxB is disposed, Profile 2's ctxC stays.
        await service.discardRetainedContextsAndWait(for: profile1)
        #expect(!service.hasRetainedContext(for: scopeB))
        #expect(service.hasRetainedContext(for: scopeC))
        let afterProfile1 = try await queryBrowserContexts(on: client)
        #expect(!afterProfile1.contains(ctxB))
        #expect(afterProfile1.contains(ctxC))

        // 3. Global clear disposes remaining ctxC and allows idle shutdown.
        await service.discardAllRetainedContextsAndWait()
        #expect(service.retainedContextCount == 0)

        let stopped = await waitUntil(timeoutSeconds: 5.0) {
            !service.isRunning && kill(frontPID, 0) != 0
        }
        #expect(stopped, "Helper should shut down once all retained contexts are explicitly discarded")
    }

    @MainActor
    @Test("Popup targets opened in the same Blood context are closed on suspend")
    func popupTargetsClosedOnSuspend() async throws {
        guard let binaryURL = resolveNativeHelperForTests() else { return }

        let cacheDir = makeScratchCacheDir(prefix: "popup")
        defer { try? FileManager.default.removeItem(at: cacheDir) }

        let service = BloodEngineService(
            binaryResolver: { binaryURL },
            cacheDirectoryResolver: { cacheDir },
            idleShutdownDelay: .milliseconds(200)
        )
        defer { service.shutdownImmediately() }

        let scope = BloodContinuityScope(tabID: UUID(), identity: .standard)
        let session = BloodTabSession(service: service, continuityScope: scope, continuityPolicy: .enabled())
        _ = try await session.evaluateJavaScript("1")
        let client = try service.ensureClient()
        let frontPID = try #require(service.processID)
        let ctxId = try #require(session.browserContextId)

        // Open a secondary popup target in the same Blood BrowserContext.
        _ = try await client.send(
            method: "Target.createTarget",
            params: ["url": "about:blank", "browserContextId": ctxId]
        )
        let beforeTargets = try await queryTargets(on: client).filter {
            ($0["browserContextId"] as? String) == ctxId && ($0["type"] as? String) == "page"
        }
        #expect(beforeTargets.count == 2)

        // Suspending must close BOTH the primary target and the secondary popup target.
        #expect(await session.suspendRetainingContextAndWait())
        let afterTargets = try await queryTargets(on: client).filter {
            ($0["browserContextId"] as? String) == ctxId
        }
        #expect(afterTargets.isEmpty, "All targets in retained context must be closed on suspend: \(afterTargets)")

        let zeroWorkers = await waitUntil(timeoutSeconds: 3.0) {
            self.childProcessIDs(of: frontPID).isEmpty
        }
        #expect(zeroWorkers)
        await service.discardAllRetainedContextsAndWait()
    }

    @MainActor
    @Test("Handles stale context invalidation, helper crash while parked, and retention TTL expiry gracefully")
    func handlesFailuresAndExpiryGracefully() async throws {
        guard let binaryURL = resolveNativeHelperForTests() else { return }

        let cacheDir = makeScratchCacheDir(prefix: "failures")
        defer { try? FileManager.default.removeItem(at: cacheDir) }

        let service = BloodEngineService(
            binaryResolver: { binaryURL },
            cacheDirectoryResolver: { cacheDir },
            idleShutdownDelay: .milliseconds(200)
        )
        defer { service.shutdownImmediately() }

        let scope = BloodContinuityScope(tabID: UUID(), identity: .standard)

        // Case A: Retained context invalidated on engine side before return -> clean fallback.
        let s1 = BloodTabSession(service: service, continuityScope: scope, continuityPolicy: .enabled())
        _ = try await s1.evaluateJavaScript("1")
        let client1 = try service.ensureClient()
        let staleCtx = try #require(s1.browserContextId)
        #expect(await s1.suspendRetainingContextAndWait())

        // Simulate external context disposal behind BloodEngineService's back.
        _ = try await client1.send(
            method: "Target.disposeBrowserContext",
            params: ["browserContextId": staleCtx]
        )

        let s2 = BloodTabSession(service: service, continuityScope: scope, continuityPolicy: .enabled())
        _ = try await s2.evaluateJavaScript("1")
        #expect(s2.browserContextId != nil && s2.browserContextId != staleCtx)
        if case .fellBackToFreshContext(let reason) = s2.continuityStatus {
            #expect(!reason.isEmpty)
        } else {
            Issue.record("Expected fallback status after stale context invalidation, got \(s2.continuityStatus)")
        }

        // Case B: Blood helper crashes while tab is parked in WebKit -> clean restart + fallback status.
        let frontPID = try #require(service.processID)
        #expect(await s2.suspendRetainingContextAndWait())
        #expect(service.hasRetainedContext(for: scope))
        _ = kill(frontPID, SIGKILL)

        let detectedCrash = await waitUntil(timeoutSeconds: 4.0) {
            !service.isRunning && !service.hasRetainedContext(for: scope)
        }
        #expect(detectedCrash, "Service must detect unexpected helper exit and drop parked contexts")

        let s3 = BloodTabSession(service: service, continuityScope: scope, continuityPolicy: .enabled())
        _ = try await s3.evaluateJavaScript("1")
        #expect(s3.browserContextId != nil)
        if case .fellBackToFreshContext(let reason) = s3.continuityStatus {
            #expect(!reason.isEmpty)
        } else {
            Issue.record("Expected fallback status after helper crash, got \(s3.continuityStatus)")
        }

        // Case C: Optional maxRetentionDuration expires -> context disposed and helper stops cleanly.
        let ttlScope = BloodContinuityScope(tabID: UUID(), identity: .standard)
        await s3.closeAndWait()

        let s4 = BloodTabSession(
            service: service,
            continuityScope: ttlScope,
            continuityPolicy: .enabled(maxRetentionDuration: .milliseconds(250))
        )
        _ = try await s4.evaluateJavaScript("1")
        let expiringCtx = try #require(s4.browserContextId)
        #expect(await s4.suspendRetainingContextAndWait())
        #expect(service.hasRetainedContext(for: ttlScope))

        let expired = await waitUntil(timeoutSeconds: 3.0) {
            !service.hasRetainedContext(for: ttlScope) && !service.isRunning
        }
        #expect(expired, "Retained context \(expiringCtx) should expire after maxRetentionDuration and let helper shut down")

        let s5 = BloodTabSession(service: service, continuityScope: ttlScope, continuityPolicy: .enabled())
        _ = try await s5.evaluateJavaScript("1")
        if case .fellBackToFreshContext(let reason) = s5.continuityStatus {
            #expect(reason.contains("expired"))
        } else {
            Issue.record("Expected fallback status after TTL expiry, got \(s5.continuityStatus)")
        }
        await s5.closeAndWait()
    }

    @MainActor
    @Test("Synchronous suspendRetainingContext serializes cleanly across multiple immediate round-trips and explicit logout reset clears state")
    func immediateRoundTripsAndExplicitLogoutClear() async throws {
        guard let binaryURL = resolveNativeHelperForTests() else { return }

        let cacheDir = makeScratchCacheDir(prefix: "multi-rt")
        defer { try? FileManager.default.removeItem(at: cacheDir) }

        let service = BloodEngineService(
            binaryResolver: { binaryURL },
            cacheDirectoryResolver: { cacheDir },
            idleShutdownDelay: .milliseconds(200)
        )
        defer { service.shutdownImmediately() }

        let profile = Space.Identity.makeIsolated()
        let scope = BloodContinuityScope(tabID: UUID(), identity: profile)

        // Round-trip 1: establish synthetic cookie + localStorage, then suspend SYNCHRONOUSLY.
        let s1 = BloodTabSession(service: service, continuityScope: scope, continuityPolicy: .enabled())
        _ = try await s1.evaluateJavaScript("1")
        let client = try service.ensureClient()
        let ctx1 = try #require(s1.browserContextId)
        let r1 = try await SyntheticHTTPSResponder.attach(
            to: try #require(s1.targetId),
            on: client,
            routes: [
                "/step1": .init(
                    headers: [
                        ("Content-Type", "text/html"),
                        ("Set-Cookie", "syn_rt=v1; Path=/; Secure; HttpOnly")
                    ],
                    body: "<!doctype html><title>Step1</title><script>localStorage.setItem('step','1');</script>"
                )
            ]
        )
        s1.navigate(to: try #require(URL(string: "https://continuity-fixture.example/step1")))
        try #require(await waitUntil(timeoutSeconds: 8.0) { !s1.isLoading && s1.pageTitle == "Step1" })
        r1.detach()

        // Synchronous suspend (matching synchronous Tab.switchToWebKitEngine call site)
        // immediately followed by a duplicate close() on the already-suspended session
        // (must be a no-op and must not drop the retained context).
        #expect(s1.suspendRetainingContext())
        s1.close()
        #expect(service.hasRetainedContext(for: scope))

        // Immediately return to Blood WITHOUT waiting for suspend teardown first;
        // ensureAttachedSession awaits pendingTargetCloseTask internally.
        let s2 = BloodTabSession(service: service, continuityScope: scope, continuityPolicy: .enabled())
        _ = try await s2.evaluateJavaScript("1")
        #expect(s2.browserContextId == ctx1)
        #expect(s2.continuityStatus == .reattachedRetainedContext(browserContextId: ctx1))

        let r2 = try await SyntheticHTTPSResponder.attach(
            to: try #require(s2.targetId),
            on: client,
            routes: [
                "/step2": .init(
                    headers: [
                        ("Content-Type", "text/html"),
                        ("Set-Cookie", "syn_rt=v2; Path=/; Secure; HttpOnly")
                    ],
                    body: "<!doctype html><title>Step2</title><script>localStorage.setItem('step','2');</script>"
                )
            ]
        )
        s2.navigate(to: try #require(URL(string: "https://continuity-fixture.example/step2")))
        try #require(await waitUntil(timeoutSeconds: 8.0) { !s2.isLoading && s2.pageTitle == "Step2" })
        #expect((r2.capturedCookieHeader(forPath: "/step2") ?? "").contains("syn_rt=v1"))
        r2.detach()

        // Round-trip 2: synchronous suspend again and immediately return.
        #expect(s2.suspendRetainingContext())
        let s3 = BloodTabSession(service: service, continuityScope: scope, continuityPolicy: .enabled())
        _ = try await s3.evaluateJavaScript("1")
        #expect(s3.browserContextId == ctx1)
        #expect(s3.continuityStatus == .reattachedRetainedContext(browserContextId: ctx1))

        let r3 = try await SyntheticHTTPSResponder.attach(
            to: try #require(s3.targetId),
            on: client,
            routes: ["/step3": .init(headers: [("Content-Type", "text/html")], body: "<!doctype html><title>Step3</title>")]
        )
        s3.navigate(to: try #require(URL(string: "https://continuity-fixture.example/step3")))
        try #require(await waitUntil(timeoutSeconds: 8.0) { !s3.isLoading && s3.pageTitle == "Step3" })
        #expect((r3.capturedCookieHeader(forPath: "/step3") ?? "").contains("syn_rt=v2"))
        #expect(try await s3.evaluateJavaScript("localStorage.getItem('step')") as? String == "2")
        r3.detach()

        // Now suspend and explicitly clear retained contexts for this profile (modeling
        // an explicit logout / clear-site-data action while the tab is in WebKit).
        #expect(await s3.suspendRetainingContextAndWait())
        await service.discardRetainedContextsAndWait(for: profile)

        let s4 = BloodTabSession(service: service, continuityScope: scope, continuityPolicy: .enabled())
        _ = try await s4.evaluateJavaScript("1")
        #expect(s4.browserContextId != ctx1)
        #expect(s4.continuityStatus == .freshContext)

        let clientAfterClear = try service.ensureClient()
        let r4 = try await SyntheticHTTPSResponder.attach(
            to: try #require(s4.targetId),
            on: clientAfterClear,
            routes: ["/after-clear": .init(headers: [("Content-Type", "text/html")], body: "<!doctype html><title>AfterClear</title>")]
        )
        s4.navigate(to: try #require(URL(string: "https://continuity-fixture.example/after-clear")))
        try #require(await waitUntil(timeoutSeconds: 8.0) { !s4.isLoading && s4.pageTitle == "AfterClear" })
        #expect((r4.capturedCookieHeader(forPath: "/after-clear") ?? "").isEmpty)
        #expect(try await s4.evaluateJavaScript("localStorage.getItem('step') || ''") as? String == "")
        r4.detach()
        await s4.closeAndWait()
    }

    // MARK: - Helpers

    private func resolveNativeHelperForTests() -> URL? {
        if let resolved = BloodEngineAvailability.resolveBinaryURL() {
            return resolved
        }
        let localStaged = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("_local/blood-native/barc-blood-native-engine")
        if FileManager.default.isExecutableFile(atPath: localStaged.path) {
            return localStaged
        }
        return nil
    }

    private func makeScratchCacheDir(prefix: String) -> URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appending(path: "AgentWork/scratch/barc-blood-continuity/cache-\(prefix)-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory)
    }

    private func queryTargets(on client: BloodCDPClient) async throws -> [[String: Any]] {
        let res = try await client.send(method: "Target.getTargets", params: [:])
        return res["targetInfos"] as? [[String: Any]] ?? []
    }

    private func queryBrowserContexts(on client: BloodCDPClient) async throws -> [String] {
        let res = try await client.send(method: "Target.getBrowserContexts", params: [:])
        return res["browserContextIds"] as? [String] ?? []
    }

    private func childProcessIDs(of parentPID: pid_t) -> [pid_t] {
        var children = [pid_t](repeating: 0, count: 64)
        let bytes = children.withUnsafeMutableBytes {
            proc_listchildpids(parentPID, $0.baseAddress, Int32($0.count))
        }
        guard bytes > 0 else { return [] }
        return children.filter { $0 > 0 }
    }

    @MainActor
    private func waitUntil(timeoutSeconds: Double, condition: @escaping () async -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(timeoutSeconds)
        while ContinuousClock.now < deadline {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return await condition()
    }
}

/// Test-only local CDP Fetch responder serving synthetic HTTPS responses for
/// `https://continuity-fixture.example/*` without touching the network or
/// relaxing `BloodURLPolicy` / Seatbelt sandbox / `BLOOD_BROWSER_TOKEN`.
private final class SyntheticHTTPSResponder: @unchecked Sendable {
    struct Route: Sendable {
        var status: Int = 200
        var headers: [(String, String)]
        var body: String
    }

    private let client: BloodCDPClient
    private let sessionId: String
    private let routes: [String: Route]
    private let lock = NSLock()
    private var capturedCookiesByPath: [String: String] = [:]

    private init(client: BloodCDPClient, sessionId: String, routes: [String: Route]) {
        self.client = client
        self.sessionId = sessionId
        self.routes = routes
    }

    static func attach(
        to targetId: String,
        on client: BloodCDPClient,
        routes: [String: Route]
    ) async throws -> SyntheticHTTPSResponder {
        let attachRes = try await client.send(
            method: "Target.attachToTarget",
            params: ["targetId": targetId, "flatten": true]
        )
        guard let sid = attachRes["sessionId"] as? String, !sid.isEmpty else {
            throw BloodCDPError.invalidResponse(method: "Target.attachToTarget")
        }

        let responder = SyntheticHTTPSResponder(client: client, sessionId: sid, routes: routes)
        client.setEventHandler(forSession: sid) { [weak responder] event in
            responder?.handle(event)
        }

        _ = try await client.send(
            method: "Fetch.enable",
            params: [
                "patterns": [
                    ["urlPattern": "https://continuity-fixture.example/*"]
                ]
            ],
            sessionId: sid
        )
        return responder
    }

    func capturedCookieHeader(forPath path: String) -> String? {
        lock.withLock { capturedCookiesByPath[path] }
    }

    func detach() {
        client.setEventHandler(forSession: sessionId, handler: nil)
    }

    private func handle(_ event: BloodCDPEvent) {
        guard event.method == "Fetch.requestPaused",
              let requestId = event.params["requestId"] as? String,
              let request = event.params["request"] as? [String: Any],
              let urlString = request["url"] as? String,
              let url = URL(string: urlString) else {
            return
        }

        let path = url.path.isEmpty ? "/" : url.path
        if let headers = request["headers"] as? [String: Any] {
            for (k, v) in headers where k.caseInsensitiveCompare("cookie") == .orderedSame {
                if let cookieVal = v as? String {
                    lock.withLock { capturedCookiesByPath[path] = cookieVal }
                }
            }
        }

        let route = routes[path] ?? Route(
            status: 404,
            headers: [("Content-Type", "text/plain")],
            body: "not found"
        )
        let responseHeaders = route.headers.map { ["name": $0.0, "value": $0.1] }
        let encodedBody = Data(route.body.utf8).base64EncodedString()
        let sid = sessionId
        let c = client

        Task.detached {
            _ = try? await c.send(
                method: "Fetch.fulfillRequest",
                params: [
                    "requestId": requestId,
                    "responseCode": route.status,
                    "responseHeaders": responseHeaders,
                    "body": encodedBody
                ],
                sessionId: sid,
                timeoutSeconds: 5.0
            )
        }
    }
}
