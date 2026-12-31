import AppKit
import Darwin
import Foundation
import Testing
@testable import Barc

@Suite("Blood Shared Profile Continuity", .serialized)
struct BloodProfileTests {

    // MARK: - Policy, Scope & Private Isolation Unit Tests

    @Test("sharedProfile policy is opt-in, browser-lifetime, and distinct from same-tab enabled/disabled")
    func sharedProfilePolicyProperties() {
        let shared = BloodContinuityPolicy.sharedProfile
        let sameTab = BloodContinuityPolicy.enabled()
        let sameTabTTL = BloodContinuityPolicy.enabled(maxRetentionDuration: .seconds(900))
        let disabled = BloodContinuityPolicy.disabled

        #expect(shared.isEnabled)
        #expect(shared.sharesAcrossProfile)
        #expect(shared.maxRetentionDuration == nil)

        #expect(sameTab.isEnabled)
        #expect(!sameTab.sharesAcrossProfile)
        #expect(sameTab != shared)
        #expect(sameTabTTL != shared)
        #expect(!disabled.isEnabled)
        #expect(!disabled.sharesAcrossProfile)
        #expect(disabled != shared)

        let stdScope = BloodContinuityScope(tabID: UUID(), identity: .standard)
        let isoScope = BloodContinuityScope(tabID: UUID(), identity: .makeIsolated())
        let privScope = BloodContinuityScope(tabID: UUID(), identity: .makeEphemeral())
        #expect(!stdScope.isPrivateProfile)
        #expect(!isoScope.isPrivateProfile)
        #expect(privScope.isPrivateProfile)
    }

    @MainActor
    @Test("Private/ephemeral, nil-scope, and empty-profile sessions never opt into sharedProfile")
    func privateAndInvalidScopesDowngradeToDisabled() {
        let service = BloodEngineService(binaryResolver: { nil })
        defer { service.shutdownImmediately() }

        let privateIdentity = Space.Identity.makeEphemeral()
        let privateScope = BloodContinuityScope(tabID: UUID(), identity: privateIdentity)
        let privateSession = BloodTabSession(
            service: service,
            continuityScope: privateScope,
            continuityPolicy: .sharedProfile
        )
        #expect(privateSession.continuityPolicy == .disabled)
        #expect(!privateSession.continuityPolicy.sharesAcrossProfile)
        privateSession.close()

        let nilScopeSession = BloodTabSession(
            service: service,
            continuityScope: nil,
            continuityPolicy: .sharedProfile
        )
        #expect(nilScopeSession.continuityPolicy == .disabled)
        nilScopeSession.close()

        let emptyProfileSession = BloodTabSession(
            service: service,
            continuityScope: BloodContinuityScope(tabID: UUID(), profileID: ""),
            continuityPolicy: .sharedProfile
        )
        #expect(emptyProfileSession.continuityPolicy == .disabled)
        emptyProfileSession.close()

        #expect(service.activeSessionCount == 0)
        #expect(service.retainedContextCount == 0)
        #expect(service.sharedProfileContextCount == 0)
    }

    @MainActor
    @Test("Blocked URL with sharedProfile never starts Blood or creates a profile context")
    func blockedURLDoesNotStartSharedProfileEngine() throws {
        let service = BloodEngineService(binaryResolver: { nil })
        defer { service.shutdownImmediately() }

        let scope = BloodContinuityScope(tabID: UUID(), identity: .standard)
        let session = BloodTabSession(
            service: service,
            continuityScope: scope,
            continuityPolicy: .sharedProfile
        )
        #expect(session.continuityPolicy == .sharedProfile)

        session.navigate(to: try #require(URL(string: "https://127.0.0.1:8443/local")))
        #expect(session.isBlockedByPolicy)
        #expect(!service.isRunning)
        #expect(!session.suspendRetainingContext())
        #expect(service.retainedContextCount == 0)
        #expect(service.sharedProfileContextCount == 0)
    }

    // MARK: - Live Shared-Profile Continuity Integration Tests

    @MainActor
    @Test("Two live tabs in the same non-private profile share cosmetic preferences natively while keeping sessionStorage tab-local")
    func crossTabCosmeticPreferencesAndLiveSiblingSafety() async throws {
        guard let binaryURL = resolveNativeHelperForTests() else { return }

        let cacheDir = makeScratchCacheDir(prefix: "cross-tab")
        defer { try? FileManager.default.removeItem(at: cacheDir) }

        let service = BloodEngineService(
            binaryResolver: { binaryURL },
            cacheDirectoryResolver: { cacheDir },
            idleShutdownDelay: .milliseconds(200)
        )
        defer { service.shutdownImmediately() }

        let profileA = Space.Identity.makeIsolated()
        let tab1ID = UUID()
        let tab2ID = UUID()
        let tab3ID = UUID()

        // Track StateChange notifications for banner consumers (using existing BloodContinuityStatus).
        var tab1Statuses: [BloodContinuityStatus] = []
        var tab2Statuses: [BloodContinuityStatus] = []
        var tab2Policies: [BloodContinuityPolicy] = []

        // 1. Open Tab 1 in Profile A and set synthetic cosmetic preferences.
        let tab1 = BloodTabSession(
            service: service,
            continuityScope: BloodContinuityScope(tabID: tab1ID, identity: profileA),
            continuityPolicy: .sharedProfile
        )
        tab1.onStateChange = { state in
            tab1Statuses.append(state.continuityStatus)
        }
        tab1.updateViewport(size: NSSize(width: 640, height: 480), backingScale: 1.0)
        tab1.setVisible(true)
        _ = try await tab1.evaluateJavaScript("1")

        let client = try service.ensureClient()
        let ctxA = try #require(tab1.browserContextId)
        let target1 = try #require(tab1.targetId)
        #expect(tab1.continuityStatus == .freshContext)
        #expect(tab1Statuses.last == .freshContext)
        #expect(service.sharedProfileContextCount == 1)
        #expect(service.hasSharedProfileContext(for: profileA))
        #expect(service.sharedProfileContextId(for: profileA) == ctxA)

        let writePrefsHTML = """
        <!doctype html><html><head><title>Prefs Writer</title></head>
        <body style="margin:0;background:#1e293b;color:#f8fafc"><h1>Cosmetic Prefs</h1>
        <script>
        localStorage.setItem('pref_layout', 'grid');
        localStorage.setItem('pref_accent', 'cobalt');
        sessionStorage.setItem('tab_local_scroll_note', 'tab1-only');
        window.__idbReady = new Promise((resolve, reject) => {
            const req = indexedDB.open('syn_cosmetic_prefs_db', 1);
            req.onupgradeneeded = () => { req.result.createObjectStore('prefs'); };
            req.onsuccess = () => {
                const db = req.result;
                const tx = db.transaction('prefs', 'readwrite');
                tx.objectStore('prefs').put('115', 'font_scale');
                tx.oncomplete = () => { db.close(); resolve('written'); };
                tx.onerror = () => reject(tx.error);
            };
            req.onerror = () => reject(req.error);
        });
        </script></body></html>
        """

        let responder1 = try await SyntheticPrefsResponder.attach(
            to: target1,
            on: client,
            routes: [
                "/prefs-write": .init(
                    headers: [
                        ("Content-Type", "text/html; charset=utf-8"),
                        ("Set-Cookie", "pref_density=compact; Path=/; Secure; HttpOnly; SameSite=Lax"),
                        ("Set-Cookie", "pref_theme=amber; Path=/; Max-Age=3600; Secure")
                    ],
                    body: writePrefsHTML
                )
            ]
        )

        tab1.navigate(to: try #require(URL(string: "https://prefs-fixture.example/prefs-write")))
        try #require(await waitUntil(timeoutSeconds: 10.0) {
            !tab1.isLoading && tab1.pageTitle == "Prefs Writer" && tab1.hasRenderedFrame
        })

        let idbCommitted = await waitUntil(timeoutSeconds: 5.0) {
            let v = try? await tab1.evaluateJavaScript(
                "(() => { if (!window.__idbDone) { window.__idbReady.then(x => window.__idbDone = x); } return window.__idbDone || ''; })()"
            ) as? String
            return v == "written"
        }
        #expect(idbCommitted, "Synthetic IndexedDB cosmetic preference should commit")
        responder1.detach()

        // 2. Open Tab 2 in the SAME Profile A while Tab 1 is still live.
        let tab2 = BloodTabSession(
            service: service,
            continuityScope: BloodContinuityScope(tabID: tab2ID, identity: profileA),
            continuityPolicy: .sharedProfile
        )
        tab2.onStateChange = { state in
            tab2Statuses.append(state.continuityStatus)
            tab2Policies.append(state.continuityPolicy)
        }
        tab2.updateViewport(size: NSSize(width: 640, height: 480), backingScale: 1.0)
        tab2.setVisible(true)
        _ = try await tab2.evaluateJavaScript("1")

        let target2 = try #require(tab2.targetId)
        #expect(tab2.browserContextId == ctxA, "Sibling tab in same profile must share native BrowserContext")
        #expect(target2 != target1, "Sibling tab must own its own target")
        #expect(tab2.continuityStatus == .reattachedRetainedContext(browserContextId: ctxA))
        #expect(tab2Statuses.last == .reattachedRetainedContext(browserContextId: ctxA))
        #expect(tab2Policies.last == .sharedProfile)
        #expect(service.sharedProfileContextCount == 1)
        #expect(service.activeSessionCount == 2)

        let readPrefsHTML = """
        <!doctype html><html><head><title>Prefs Reader</title></head>
        <body style="margin:0;background:#0f172a;color:#e2e8f0"><h1>Reader</h1>
        <script>
        window.__idbFontScale = '';
        const req = indexedDB.open('syn_cosmetic_prefs_db', 1);
        req.onsuccess = () => {
            const db = req.result;
            const tx = db.transaction('prefs', 'readonly');
            const g = tx.objectStore('prefs').get('font_scale');
            g.onsuccess = () => { window.__idbFontScale = String(g.result || ''); db.close(); };
        };
        </script></body></html>
        """

        let responder2 = try await SyntheticPrefsResponder.attach(
            to: target2,
            on: client,
            routes: [
                "/prefs-read": .init(
                    headers: [("Content-Type", "text/html; charset=utf-8")],
                    body: readPrefsHTML
                )
            ]
        )

        tab2.navigate(to: try #require(URL(string: "https://prefs-fixture.example/prefs-read")))
        try #require(await waitUntil(timeoutSeconds: 10.0) {
            !tab2.isLoading && tab2.pageTitle == "Prefs Reader" && tab2.hasRenderedFrame
        })

        // Verify Blood natively sent both preference cookies and hydrated localStorage + IndexedDB.
        let cookieHeader = responder2.capturedCookieHeader(forPath: "/prefs-read") ?? ""
        #expect(cookieHeader.contains("pref_density=compact"))
        #expect(cookieHeader.contains("pref_theme=amber"))

        let docCookie = try await tab2.evaluateJavaScript("document.cookie") as? String ?? ""
        #expect(docCookie.contains("pref_theme=amber"))
        #expect(!docCookie.contains("pref_density"), "HttpOnly preference flag remains invisible to page JS")
        #expect(try await tab2.evaluateJavaScript("localStorage.getItem('pref_layout')") as? String == "grid")
        #expect(try await tab2.evaluateJavaScript("localStorage.getItem('pref_accent')") as? String == "cobalt")
        #expect(try await tab2.evaluateJavaScript("sessionStorage.getItem('tab_local_scroll_note') || ''") as? String == "",
                "sessionStorage must remain strictly tab-local across sibling tabs")
        let idbRead = await waitUntil(timeoutSeconds: 5.0) {
            (try? await tab2.evaluateJavaScript("window.__idbFontScale") as? String) == "115"
        }
        #expect(idbRead, "IndexedDB cosmetic preference must be shared natively across tabs in same profile")
        responder2.detach()

        // 3. Open Tab 3 alongside Tab 1 & Tab 2, then close Tab 1 and suspend Tab 2.
        //    Closing or suspending sibling tabs MUST NOT tear down Tab 3's target or ctxA!
        let tab3 = BloodTabSession(
            service: service,
            continuityScope: BloodContinuityScope(tabID: tab3ID, identity: profileA),
            continuityPolicy: .sharedProfile
        )
        tab3.updateViewport(size: NSSize(width: 640, height: 480), backingScale: 1.0)
        tab3.setVisible(true)
        _ = try await tab3.evaluateJavaScript("1")
        let target3 = try #require(tab3.targetId)
        #expect(tab3.browserContextId == ctxA)

        let surface1 = try #require(tab1.nativeSurface)
        let surface2 = try #require(tab2.nativeSurface)

        await tab1.closeAndWait()
        #expect(surface1.isClosed)
        #expect(tab1.isClosed)

        let suspended2 = await tab2.suspendRetainingContextAndWait()
        #expect(suspended2)
        #expect(surface2.isClosed)
        #expect(tab2.isClosed)

        // Calling per-tab discard (as Tab.swift does on tab close) must NOT discard the shared profile!
        await service.discardRetainedContextsAndWait(forTabID: tab1ID)
        await service.discardRetainedContextsAndWait(forTabID: tab2ID)
        #expect(service.hasSharedProfileContext(for: profileA))

        // Verify Tab 1 & Tab 2's targets are closed, while Tab 3 is completely alive and healthy.
        let targetsAfterSiblingCloses = try await queryTargets(on: client)
        let ctxTargetIDs = Set(targetsAfterSiblingCloses.compactMap { info -> String? in
            guard (info["browserContextId"] as? String) == ctxA,
                  (info["type"] as? String) != "tab" else { return nil }
            return info["targetId"] as? String
        })
        #expect(!ctxTargetIDs.contains(target1))
        #expect(!ctxTargetIDs.contains(target2))
        #expect(ctxTargetIDs.contains(target3))

        // Tab 3 can still evaluate JS and navigate inside ctxA cleanly.
        let responder3 = try await SyntheticPrefsResponder.attach(
            to: target3,
            on: client,
            routes: [
                "/still-alive": .init(
                    headers: [("Content-Type", "text/html")],
                    body: "<!doctype html><title>Sibling Alive</title>"
                )
            ]
        )
        tab3.navigate(to: try #require(URL(string: "https://prefs-fixture.example/still-alive")))
        try #require(await waitUntil(timeoutSeconds: 8.0) {
            !tab3.isLoading && tab3.pageTitle == "Sibling Alive"
        })
        #expect((responder3.capturedCookieHeader(forPath: "/still-alive") ?? "").contains("pref_theme=amber"))
        #expect(try await tab3.evaluateJavaScript("localStorage.getItem('pref_layout')") as? String == "grid")
        responder3.detach()

        await tab3.closeAndWait()
        await service.discardRetainedContextsAndWait(for: profileA)
    }

    @MainActor
    @Test("Shared profile stays alive after last tab closes, sweeps popups, releases worker processes, and reattaches for a new tab")
    func survivesAfterLastTabClosesWithZeroWorkers() async throws {
        guard let binaryURL = resolveNativeHelperForTests() else { return }

        let cacheDir = makeScratchCacheDir(prefix: "parked-workers")
        defer { try? FileManager.default.removeItem(at: cacheDir) }

        let service = BloodEngineService(
            binaryResolver: { binaryURL },
            cacheDirectoryResolver: { cacheDir },
            idleShutdownDelay: .milliseconds(200)
        )
        defer { service.shutdownImmediately() }

        let profile = Space.Identity.makeIsolated()

        // 1. Open Tab 1, write cosmetic preferences, and spawn a stray popup target in the same context.
        let tab1 = BloodTabSession(
            service: service,
            continuityScope: BloodContinuityScope(tabID: UUID(), identity: profile),
            continuityPolicy: .sharedProfile
        )
        tab1.updateViewport(size: NSSize(width: 640, height: 480), backingScale: 1.0)
        tab1.setVisible(true)
        _ = try await tab1.evaluateJavaScript("1")

        let client = try service.ensureClient()
        let frontPID = try #require(service.processID)
        let ctxId = try #require(tab1.browserContextId)

        let r1 = try await SyntheticPrefsResponder.attach(
            to: try #require(tab1.targetId),
            on: client,
            routes: [
                "/seed": .init(
                    headers: [
                        ("Content-Type", "text/html"),
                        ("Set-Cookie", "pref_mode=sepia; Path=/; Secure; HttpOnly")
                    ],
                    body: "<!doctype html><title>Seed</title><script>localStorage.setItem('pref_sidebar','slim');</script>"
                )
            ]
        )
        tab1.navigate(to: try #require(URL(string: "https://prefs-fixture.example/seed")))
        try #require(await waitUntil(timeoutSeconds: 8.0) { !tab1.isLoading && tab1.pageTitle == "Seed" })
        r1.detach()

        // Open a stray secondary popup target in ctxId.
        _ = try await client.send(
            method: "Target.createTarget",
            params: ["url": "about:blank", "browserContextId": ctxId]
        )
        let pageTargetsBefore = try await queryTargets(on: client).filter {
            ($0["browserContextId"] as? String) == ctxId && ($0["type"] as? String) == "page"
        }
        #expect(pageTargetsBefore.count == 2)

        let surface1 = try #require(tab1.nativeSurface)

        // 2. Close the LAST tab via closeAndWait().
        await tab1.closeAndWait()
        #expect(tab1.isClosed)
        #expect(surface1.isClosed)
        #expect(service.activeSessionCount == 0)
        #expect(service.sharedProfileContextCount == 1)
        #expect(service.retainedContextCount == 1)
        #expect(service.hasSharedProfileContext(for: profile))
        #expect(service.isRunning)

        // Zero targets (including the popup) remain in ctxId while parked.
        let targetsWhileParked = try await queryTargets(on: client).filter {
            ($0["browserContextId"] as? String) == ctxId
        }
        #expect(targetsWhileParked.isEmpty, "Expected zero targets while shared profile is parked: \(targetsWhileParked)")

        // Blood front process still owns ctxId.
        let contextsWhileParked = try await queryBrowserContexts(on: client)
        #expect(contextsWhileParked.contains(ctxId))

        // Zero child page worker OS processes remain alive (Blood expires spares after 200ms).
        let zeroWorkers = await waitUntil(timeoutSeconds: 3.0) {
            self.childProcessIDs(of: frontPID).isEmpty
        }
        #expect(zeroWorkers, "Expected zero page worker processes while parked (remaining: \(childProcessIDs(of: frontPID)))")

        // Zero `.shm` files remain on disk.
        let surfacesDir = cacheDir.appending(path: "surfaces", directoryHint: .isDirectory)
        let shmFiles = (try? FileManager.default.contentsOfDirectory(atPath: surfacesDir.path)) ?? []
        #expect(shmFiles.isEmpty)

        // Front process stays alive well past idleShutdownDelay (browser-lifetime retention).
        try await Task.sleep(for: .milliseconds(400))
        #expect(service.isRunning)
        #expect(service.hasSharedProfileContext(for: profile))

        // 3. Open a BRAND NEW tab (different tabID) in the same profile.
        let tab2 = BloodTabSession(
            service: service,
            continuityScope: BloodContinuityScope(tabID: UUID(), identity: profile),
            continuityPolicy: .sharedProfile
        )
        _ = try await tab2.evaluateJavaScript("1")
        #expect(tab2.browserContextId == ctxId)
        #expect(tab2.continuityStatus == .reattachedRetainedContext(browserContextId: ctxId))

        let r2 = try await SyntheticPrefsResponder.attach(
            to: try #require(tab2.targetId),
            on: client,
            routes: [
                "/verify": .init(
                    headers: [("Content-Type", "text/html")],
                    body: "<!doctype html><title>Verify</title>"
                )
            ]
        )
        tab2.navigate(to: try #require(URL(string: "https://prefs-fixture.example/verify")))
        try #require(await waitUntil(timeoutSeconds: 8.0) { !tab2.isLoading && tab2.pageTitle == "Verify" })
        #expect((r2.capturedCookieHeader(forPath: "/verify") ?? "").contains("pref_mode=sepia"))
        #expect(try await tab2.evaluateJavaScript("localStorage.getItem('pref_sidebar')") as? String == "slim")
        r2.detach()

        // 4. Close tab2 and explicitly reset the profile -> Blood helper shuts down cleanly!
        await tab2.closeAndWait()
        await service.discardRetainedContextsAndWait(for: profile)
        #expect(service.retainedContextCount == 0)
        #expect(service.sharedProfileContextCount == 0)

        let stopped = await waitUntil(timeoutSeconds: 5.0) {
            !service.isRunning && kill(frontPID, 0) != 0
        }
        #expect(stopped, "Blood helper should terminate cleanly once shared profile is explicitly discarded")
    }

    @MainActor
    @Test("Different non-private profiles are strictly isolated and private/ephemeral tabs never share or retain contexts")
    func crossProfileAndPrivateIsolation() async throws {
        guard let binaryURL = resolveNativeHelperForTests() else { return }

        let cacheDir = makeScratchCacheDir(prefix: "profile-iso")
        defer { try? FileManager.default.removeItem(at: cacheDir) }

        let service = BloodEngineService(
            binaryResolver: { binaryURL },
            cacheDirectoryResolver: { cacheDir },
            idleShutdownDelay: .milliseconds(200)
        )
        defer { service.shutdownImmediately() }

        let profileWork = Space.Identity.makeIsolated()
        let profileStandard = Space.Identity.standard
        let privateSpace = Space.Identity.makeEphemeral()

        // 1. Seed cosmetic preferences in Work profile.
        let workTab = BloodTabSession(
            service: service,
            continuityScope: BloodContinuityScope(tabID: UUID(), identity: profileWork),
            continuityPolicy: .sharedProfile
        )
        _ = try await workTab.evaluateJavaScript("1")
        let client = try service.ensureClient()
        let workCtx = try #require(workTab.browserContextId)

        let rWork = try await SyntheticPrefsResponder.attach(
            to: try #require(workTab.targetId),
            on: client,
            routes: [
                "/seed": .init(
                    headers: [
                        ("Content-Type", "text/html"),
                        ("Set-Cookie", "pref_profile=work-slate; Path=/; Secure; HttpOnly")
                    ],
                    body: "<!doctype html><title>WorkSeed</title><script>localStorage.setItem('pref_space','work');</script>"
                )
            ]
        )
        workTab.navigate(to: try #require(URL(string: "https://prefs-fixture.example/seed")))
        try #require(await waitUntil(timeoutSeconds: 8.0) { !workTab.isLoading && workTab.pageTitle == "WorkSeed" })
        rWork.detach()

        // 2. Standard profile gets its own distinct shared context and sees ZERO Work preferences.
        let stdTab = BloodTabSession(
            service: service,
            continuityScope: BloodContinuityScope(tabID: UUID(), identity: profileStandard),
            continuityPolicy: .sharedProfile
        )
        _ = try await stdTab.evaluateJavaScript("1")
        let stdCtx = try #require(stdTab.browserContextId)
        #expect(stdCtx != workCtx)
        #expect(stdTab.continuityStatus == .freshContext)
        #expect(service.sharedProfileContextCount == 2)

        let rStd = try await SyntheticPrefsResponder.attach(
            to: try #require(stdTab.targetId),
            on: client,
            routes: [
                "/probe": .init(
                    headers: [("Content-Type", "text/html")],
                    body: "<!doctype html><title>StdProbe</title>"
                )
            ]
        )
        stdTab.navigate(to: try #require(URL(string: "https://prefs-fixture.example/probe")))
        try #require(await waitUntil(timeoutSeconds: 8.0) { !stdTab.isLoading && stdTab.pageTitle == "StdProbe" })
        #expect((rStd.capturedCookieHeader(forPath: "/probe") ?? "").isEmpty)
        #expect(try await stdTab.evaluateJavaScript("localStorage.getItem('pref_space') || ''") as? String == "")
        rStd.detach()

        // 3. Two tabs in the SAME private/ephemeral space requesting .sharedProfile:
        //    both downgrade to .disabled, get distinct isolated contexts, share NOTHING,
        //    and dispose immediately on close.
        let privTab1 = BloodTabSession(
            service: service,
            continuityScope: BloodContinuityScope(tabID: UUID(), identity: privateSpace),
            continuityPolicy: .sharedProfile
        )
        #expect(privTab1.continuityPolicy == .disabled)
        _ = try await privTab1.evaluateJavaScript("1")
        let privCtx1 = try #require(privTab1.browserContextId)
        #expect(privCtx1 != workCtx && privCtx1 != stdCtx)
        #expect(!service.hasSharedProfileContext(for: privateSpace))

        let rPriv1 = try await SyntheticPrefsResponder.attach(
            to: try #require(privTab1.targetId),
            on: client,
            routes: [
                "/priv-seed": .init(
                    headers: [
                        ("Content-Type", "text/html"),
                        ("Set-Cookie", "pref_priv=ephemeral-only; Path=/; Secure; HttpOnly")
                    ],
                    body: "<!doctype html><title>PrivSeed</title><script>localStorage.setItem('pref_priv','secret-theme');</script>"
                )
            ]
        )
        privTab1.navigate(to: try #require(URL(string: "https://prefs-fixture.example/priv-seed")))
        try #require(await waitUntil(timeoutSeconds: 8.0) { !privTab1.isLoading && privTab1.pageTitle == "PrivSeed" })
        rPriv1.detach()

        let privTab2 = BloodTabSession(
            service: service,
            continuityScope: BloodContinuityScope(tabID: UUID(), identity: privateSpace),
            continuityPolicy: .sharedProfile
        )
        #expect(privTab2.continuityPolicy == .disabled)
        _ = try await privTab2.evaluateJavaScript("1")
        let privCtx2 = try #require(privTab2.browserContextId)
        #expect(privCtx2 != privCtx1 && privCtx2 != workCtx && privCtx2 != stdCtx)

        let rPriv2 = try await SyntheticPrefsResponder.attach(
            to: try #require(privTab2.targetId),
            on: client,
            routes: [
                "/priv-probe": .init(
                    headers: [("Content-Type", "text/html")],
                    body: "<!doctype html><title>PrivProbe</title>"
                )
            ]
        )
        privTab2.navigate(to: try #require(URL(string: "https://prefs-fixture.example/priv-probe")))
        try #require(await waitUntil(timeoutSeconds: 8.0) { !privTab2.isLoading && privTab2.pageTitle == "PrivProbe" })
        #expect((rPriv2.capturedCookieHeader(forPath: "/priv-probe") ?? "").isEmpty)
        #expect(try await privTab2.evaluateJavaScript("localStorage.getItem('pref_priv') || ''") as? String == "")
        rPriv2.detach()

        // Closing private tabs immediately disposes their contexts while Work & Standard stay intact.
        await privTab1.closeAndWait()
        await privTab2.closeAndWait()
        let liveContexts = try await queryBrowserContexts(on: client)
        #expect(!liveContexts.contains(privCtx1))
        #expect(!liveContexts.contains(privCtx2))
        #expect(liveContexts.contains(workCtx))
        #expect(liveContexts.contains(stdCtx))
        #expect(service.sharedProfileContextCount == 2)

        await workTab.closeAndWait()
        await stdTab.closeAndWait()
        await service.discardAllRetainedContextsAndWait()
    }

    @MainActor
    @Test("Explicit profile reset, global discard, shutdown, helper crash, and stale context invalidation behave cleanly")
    func resetDiscardShutdownCrashAndStaleFallback() async throws {
        guard let binaryURL = resolveNativeHelperForTests() else { return }

        let cacheDir = makeScratchCacheDir(prefix: "cleanup-crash")
        defer { try? FileManager.default.removeItem(at: cacheDir) }

        let service = BloodEngineService(
            binaryResolver: { binaryURL },
            cacheDirectoryResolver: { cacheDir },
            idleShutdownDelay: .milliseconds(200)
        )
        defer { service.shutdownImmediately() }

        let profileA = Space.Identity.makeIsolated()
        let profileB = Space.Identity.makeIsolated()

        // Seed Profile A & Profile B.
        let tabA1 = BloodTabSession(
            service: service,
            continuityScope: BloodContinuityScope(tabID: UUID(), identity: profileA),
            continuityPolicy: .sharedProfile
        )
        _ = try await tabA1.evaluateJavaScript("1")
        let client1 = try service.ensureClient()
        let ctxA1 = try #require(tabA1.browserContextId)
        let rA1 = try await SyntheticPrefsResponder.attach(
            to: try #require(tabA1.targetId),
            on: client1,
            routes: [
                "/seed": .init(
                    headers: [("Content-Type", "text/html"), ("Set-Cookie", "pref_a=v1; Path=/; Secure; HttpOnly")],
                    body: "<!doctype html><title>A1</title><script>localStorage.setItem('a','1');</script>"
                )
            ]
        )
        tabA1.navigate(to: try #require(URL(string: "https://prefs-fixture.example/seed")))
        try #require(await waitUntil(timeoutSeconds: 8.0) { !tabA1.isLoading && tabA1.pageTitle == "A1" })
        rA1.detach()
        await tabA1.closeAndWait()

        let tabB1 = BloodTabSession(
            service: service,
            continuityScope: BloodContinuityScope(tabID: UUID(), identity: profileB),
            continuityPolicy: .sharedProfile
        )
        _ = try await tabB1.evaluateJavaScript("1")
        let ctxB1 = try #require(tabB1.browserContextId)
        await tabB1.closeAndWait()
        #expect(service.sharedProfileContextCount == 2)

        // 1. Explicit profile reset for Profile A disposes ONLY ctxA1; Profile B stays parked.
        await service.discardRetainedContextsAndWait(for: profileA)
        #expect(!service.hasSharedProfileContext(for: profileA))
        #expect(service.hasSharedProfileContext(for: profileB))
        let afterDiscardA = try await queryBrowserContexts(on: client1)
        #expect(!afterDiscardA.contains(ctxA1))
        #expect(afterDiscardA.contains(ctxB1))

        // New tab in Profile A starts cleanly with .freshContext and zero prior preferences.
        let tabA2 = BloodTabSession(
            service: service,
            continuityScope: BloodContinuityScope(tabID: UUID(), identity: profileA),
            continuityPolicy: .sharedProfile
        )
        _ = try await tabA2.evaluateJavaScript("1")
        let ctxA2 = try #require(tabA2.browserContextId)
        #expect(ctxA2 != ctxA1)
        #expect(tabA2.continuityStatus == .freshContext)
        let rA2 = try await SyntheticPrefsResponder.attach(
            to: try #require(tabA2.targetId),
            on: client1,
            routes: ["/check": .init(headers: [("Content-Type", "text/html")], body: "<!doctype html><title>A2</title>")]
        )
        tabA2.navigate(to: try #require(URL(string: "https://prefs-fixture.example/check")))
        try #require(await waitUntil(timeoutSeconds: 8.0) { !tabA2.isLoading && tabA2.pageTitle == "A2" })
        #expect((rA2.capturedCookieHeader(forPath: "/check") ?? "").isEmpty)
        #expect(try await tabA2.evaluateJavaScript("localStorage.getItem('a') || ''") as? String == "")
        rA2.detach()

        // 2. Discard Profile A while tabA2 is STILL LIVE -> clears handles safely without crash.
        await service.discardRetainedContextsAndWait(for: profileA)
        #expect(!service.hasSharedProfileContext(for: profileA))
        #expect(tabA2.browserContextId == nil)
        #expect(tabA2.nativeSurface == nil)
        await tabA2.closeAndWait()

        // 3. Stale externally-disposed shared context on Profile B -> clean fallback + sibling reuse.
        _ = try await client1.send(
            method: "Target.disposeBrowserContext",
            params: ["browserContextId": ctxB1]
        )
        let tabB2 = BloodTabSession(
            service: service,
            continuityScope: BloodContinuityScope(tabID: UUID(), identity: profileB),
            continuityPolicy: .sharedProfile
        )
        _ = try await tabB2.evaluateJavaScript("1")
        let ctxB2 = try #require(tabB2.browserContextId)
        #expect(ctxB2 != ctxB1)
        if case .fellBackToFreshContext(let reason) = tabB2.continuityStatus {
            #expect(!reason.isEmpty)
        } else {
            Issue.record("Expected fallback status after stale shared context invalidation, got \(tabB2.continuityStatus)")
        }

        let tabB3 = BloodTabSession(
            service: service,
            continuityScope: BloodContinuityScope(tabID: UUID(), identity: profileB),
            continuityPolicy: .sharedProfile
        )
        _ = try await tabB3.evaluateJavaScript("1")
        #expect(tabB3.browserContextId == ctxB2)
        #expect(tabB3.continuityStatus == .reattachedRetainedContext(browserContextId: ctxB2))
        await tabB2.closeAndWait()
        await tabB3.closeAndWait()

        // 4. Helper crash (SIGKILL) while parked -> drops shared profile, next tab restarts + reports fallback.
        let pidBeforeCrash = try #require(service.processID)
        _ = kill(pidBeforeCrash, SIGKILL)
        let crashDetected = await waitUntil(timeoutSeconds: 4.0) {
            !service.isRunning && !service.hasSharedProfileContext(for: profileB) && service.sharedProfileContextCount == 0
        }
        #expect(crashDetected)

        let tabB4 = BloodTabSession(
            service: service,
            continuityScope: BloodContinuityScope(tabID: UUID(), identity: profileB),
            continuityPolicy: .sharedProfile
        )
        _ = try await tabB4.evaluateJavaScript("1")
        let ctxB4 = try #require(tabB4.browserContextId)
        if case .fellBackToFreshContext(let reason) = tabB4.continuityStatus {
            #expect(!reason.isEmpty)
        } else {
            Issue.record("Expected fallback status after helper crash, got \(tabB4.continuityStatus)")
        }
        await tabB4.closeAndWait()

        // 5. shutdownImmediately clears shared profile and terminates helper immediately.
        let pidBeforeShutdown = try #require(service.processID)
        service.shutdownImmediately()
        #expect(!service.isRunning)
        #expect(service.sharedProfileContextCount == 0)
        #expect(service.retainedContextCount == 0)
        let exited = await waitUntil(timeoutSeconds: 3.0) { kill(pidBeforeShutdown, 0) != 0 }
        #expect(exited)

        // Next tab after explicit shutdown starts cleanly with .freshContext (not fallback).
        let tabB5 = BloodTabSession(
            service: service,
            continuityScope: BloodContinuityScope(tabID: UUID(), identity: profileB),
            continuityPolicy: .sharedProfile
        )
        _ = try await tabB5.evaluateJavaScript("1")
        #expect(tabB5.continuityStatus == .freshContext)
        #expect(tabB5.browserContextId != ctxB4 || service.processID != pidBeforeShutdown)
        await tabB5.closeAndWait()

        // 6. discardAllRetainedContextsAndWait disposes remaining profile and allows idle shutdown.
        let pidBeforeDiscardAll = try #require(service.processID)
        await service.discardAllRetainedContextsAndWait()
        #expect(service.retainedContextCount == 0)
        let idleStopped = await waitUntil(timeoutSeconds: 5.0) {
            !service.isRunning && kill(pidBeforeDiscardAll, 0) != 0
        }
        #expect(idleStopped)
    }

    @MainActor
    @Test("Old same-tab .enabled() and default .disabled modes remain unaffected alongside .sharedProfile in the same profile")
    func oldScopeModesUnaffectedAlongsideSharedProfile() async throws {
        guard let binaryURL = resolveNativeHelperForTests() else { return }

        let cacheDir = makeScratchCacheDir(prefix: "coexist-modes")
        defer { try? FileManager.default.removeItem(at: cacheDir) }

        let service = BloodEngineService(
            binaryResolver: { binaryURL },
            cacheDirectoryResolver: { cacheDir },
            idleShutdownDelay: .milliseconds(200)
        )
        defer { service.shutdownImmediately() }

        let profile = Space.Identity.makeIsolated()
        let sharedScope = BloodContinuityScope(tabID: UUID(), identity: profile)
        let sameTabScope = BloodContinuityScope(tabID: UUID(), identity: profile)
        let otherSameTabScope = BloodContinuityScope(tabID: UUID(), identity: profile)

        let sharedTab = BloodTabSession(service: service, continuityScope: sharedScope, continuityPolicy: .sharedProfile)
        let sameTab = BloodTabSession(service: service, continuityScope: sameTabScope, continuityPolicy: .enabled())
        let defaultTab = BloodTabSession(service: service)

        _ = try await sharedTab.evaluateJavaScript("1")
        _ = try await sameTab.evaluateJavaScript("1")
        _ = try await defaultTab.evaluateJavaScript("1")

        let sharedCtx = try #require(sharedTab.browserContextId)
        let sameTabCtx = try #require(sameTab.browserContextId)
        let defaultCtx = try #require(defaultTab.browserContextId)
        #expect(Set([sharedCtx, sameTabCtx, defaultCtx]).count == 3)

        // Closing default tab disposes only defaultCtx.
        await defaultTab.closeAndWait()
        // Suspending same-tab session retains only sameTabCtx under sameTabScope.
        #expect(await sameTab.suspendRetainingContextAndWait())
        // Closing shared tab retains only sharedCtx under profile.
        await sharedTab.closeAndWait()

        #expect(service.hasRetainedContext(for: sameTabScope))
        #expect(!service.hasRetainedContext(for: otherSameTabScope))
        #expect(service.hasSharedProfileContext(for: profile))
        #expect(service.retainedContextCount == 2)

        // Another same-tab session in the same profile does NOT inherit sameTabCtx or sharedCtx.
        let otherSameTab = BloodTabSession(service: service, continuityScope: otherSameTabScope, continuityPolicy: .enabled())
        _ = try await otherSameTab.evaluateJavaScript("1")
        #expect(otherSameTab.browserContextId != sameTabCtx)
        #expect(otherSameTab.browserContextId != sharedCtx)
        #expect(otherSameTab.continuityStatus == .freshContext)
        await otherSameTab.closeAndWait()

        // Returning on exact sameTabScope reattaches to sameTabCtx (not sharedCtx).
        let sameTabReturn = BloodTabSession(service: service, continuityScope: sameTabScope, continuityPolicy: .enabled())
        _ = try await sameTabReturn.evaluateJavaScript("1")
        #expect(sameTabReturn.browserContextId == sameTabCtx)
        #expect(sameTabReturn.continuityStatus == .reattachedRetainedContext(browserContextId: sameTabCtx))
        await sameTabReturn.closeAndWait()

        // Shared profile context is still completely intact!
        #expect(service.hasSharedProfileContext(for: profile))
        #expect(service.sharedProfileContextId(for: profile) == sharedCtx)

        await service.discardRetainedContextsAndWait(for: profile)
        #expect(service.retainedContextCount == 0)
    }

    // MARK: - Concurrency & Race Stress Tests

    @MainActor
    @Test("Race: concurrent cold-start tabs in the same profile coalesce onto one single BrowserContext")
    func raceConcurrentColdStartCoalescesSingleContext() async throws {
        guard let binaryURL = resolveNativeHelperForTests() else { return }

        let cacheDir = makeScratchCacheDir(prefix: "race-coldstart")
        defer { try? FileManager.default.removeItem(at: cacheDir) }

        let service = BloodEngineService(
            binaryResolver: { binaryURL },
            cacheDirectoryResolver: { cacheDir },
            idleShutdownDelay: .milliseconds(200)
        )
        defer { service.shutdownImmediately() }

        let profile = Space.Identity.makeIsolated()
        let sessions = (0..<4).map { _ in
            BloodTabSession(
                service: service,
                continuityScope: BloodContinuityScope(tabID: UUID(), identity: profile),
                continuityPolicy: .sharedProfile
            )
        }

        // Launch all 4 bootstraps simultaneously before any context exists!
        var bootstraps: [Task<Void, Error>] = []
        for session in sessions {
            bootstraps.append(Task { @MainActor in
                _ = try await session.evaluateJavaScript("1")
            })
        }
        for task in bootstraps {
            try await task.value
        }

        let contextIDs = Set(sessions.compactMap(\.browserContextId))
        let targetIDs = Set(sessions.compactMap(\.targetId))
        #expect(contextIDs.count == 1, "All concurrent tabs must coalesce onto ONE BrowserContext, got \(contextIDs)")
        #expect(targetIDs.count == 4, "Each tab must have its own distinct target, got \(targetIDs)")
        #expect(service.sharedProfileContextCount == 1)

        let freshCount = sessions.filter { $0.continuityStatus == .freshContext }.count
        let reattachedCount = sessions.filter {
            if case .reattachedRetainedContext = $0.continuityStatus { return true }
            return false
        }.count
        #expect(freshCount == 1, "Exactly one cold-start tab should report .freshContext (got \(freshCount))")
        #expect(reattachedCount == 3, "Remaining 3 coalesced tabs should report .reattachedRetainedContext (got \(reattachedCount))")

        let client = try service.ensureClient()
        let liveContexts = try await queryBrowserContexts(on: client)
        let sharedCtx = try #require(contextIDs.first)
        #expect(liveContexts == [sharedCtx], "No orphan extra BrowserContexts should be created (got \(liveContexts))")

        for session in sessions {
            await session.closeAndWait()
        }
        await service.discardRetainedContextsAndWait(for: profile)
    }

    @MainActor
    @Test("Race: synchronous close of last tab followed immediately by new tab open serializes flush and sweep cleanly")
    func raceImmediateSyncCloseAndReopen() async throws {
        guard let binaryURL = resolveNativeHelperForTests() else { return }

        let cacheDir = makeScratchCacheDir(prefix: "race-sync-reopen")
        defer { try? FileManager.default.removeItem(at: cacheDir) }

        let service = BloodEngineService(
            binaryResolver: { binaryURL },
            cacheDirectoryResolver: { cacheDir },
            idleShutdownDelay: .milliseconds(200)
        )
        defer { service.shutdownImmediately() }

        let profile = Space.Identity.makeIsolated()
        var expectedCtxId: String?

        for step in 1...3 {
            let tab = BloodTabSession(
                service: service,
                continuityScope: BloodContinuityScope(tabID: UUID(), identity: profile),
                continuityPolicy: .sharedProfile
            )
            _ = try await tab.evaluateJavaScript("1")
            let client = try service.ensureClient()
            let ctxId = try #require(tab.browserContextId)

            if let prev = expectedCtxId {
                #expect(ctxId == prev, "Step \(step) must reuse same shared profile context")
                #expect(tab.continuityStatus == .reattachedRetainedContext(browserContextId: prev))
            } else {
                expectedCtxId = ctxId
                #expect(tab.continuityStatus == .freshContext)
            }

            let responder = try await SyntheticPrefsResponder.attach(
                to: try #require(tab.targetId),
                on: client,
                routes: [
                    "/step\(step)": .init(
                        headers: [
                            ("Content-Type", "text/html"),
                            ("Set-Cookie", "pref_rev=r\(step); Path=/; Secure; HttpOnly")
                        ],
                        body: "<!doctype html><title>Step\(step)</title><script>localStorage.setItem('pref_rev','r\(step)');</script>"
                    )
                ]
            )

            tab.navigate(to: try #require(URL(string: "https://prefs-fixture.example/step\(step)")))
            try #require(await waitUntil(timeoutSeconds: 8.0) {
                !tab.isLoading && tab.pageTitle == "Step\(step)"
            })
            if step > 1 {
                let cookies = responder.capturedCookieHeader(forPath: "/step\(step)") ?? ""
                #expect(cookies.contains("pref_rev=r\(step - 1)"),
                        "Step \(step) should see pref_rev=r\(step - 1) after immediate sync close (got '\(cookies)')")
            }
            responder.detach()

            // Synchronous close (no await!) immediately followed by next iteration's open!
            tab.close()
        }

        // Verify final state survives into a 4th tab after waiting for teardown.
        await service.waitForPendingSharedProfileTeardown(for: profile)
        let finalTab = BloodTabSession(
            service: service,
            continuityScope: BloodContinuityScope(tabID: UUID(), identity: profile),
            continuityPolicy: .sharedProfile
        )
        _ = try await finalTab.evaluateJavaScript("1")
        let client = try service.ensureClient()
        #expect(finalTab.browserContextId == expectedCtxId)
        let rFinal = try await SyntheticPrefsResponder.attach(
            to: try #require(finalTab.targetId),
            on: client,
            routes: ["/final": .init(headers: [("Content-Type", "text/html")], body: "<!doctype html><title>Final</title>")]
        )
        finalTab.navigate(to: try #require(URL(string: "https://prefs-fixture.example/final")))
        try #require(await waitUntil(timeoutSeconds: 8.0) { !finalTab.isLoading && finalTab.pageTitle == "Final" })
        #expect((rFinal.capturedCookieHeader(forPath: "/final") ?? "").contains("pref_rev=r3"))
        #expect(try await finalTab.evaluateJavaScript("localStorage.getItem('pref_rev')") as? String == "r3")
        rFinal.detach()

        await finalTab.closeAndWait()
        await service.discardRetainedContextsAndWait(for: profile)
    }

    @MainActor
    @Test("Race: closing sibling tabs synchronously while new tabs open and mid-bootstrap tab cancels leaves zero leaked targets")
    func raceSiblingChurnAndMidBootstrapCancel() async throws {
        guard let binaryURL = resolveNativeHelperForTests() else { return }

        let cacheDir = makeScratchCacheDir(prefix: "race-churn")
        defer { try? FileManager.default.removeItem(at: cacheDir) }

        let service = BloodEngineService(
            binaryResolver: { binaryURL },
            cacheDirectoryResolver: { cacheDir },
            idleShutdownDelay: .milliseconds(200)
        )
        defer { service.shutdownImmediately() }

        let profile = Space.Identity.makeIsolated()

        // Start 2 tabs concurrently; cancel/close tabA mid-bootstrap while tabB completes.
        let tabA = BloodTabSession(
            service: service,
            continuityScope: BloodContinuityScope(tabID: UUID(), identity: profile),
            continuityPolicy: .sharedProfile
        )
        let tabB = BloodTabSession(
            service: service,
            continuityScope: BloodContinuityScope(tabID: UUID(), identity: profile),
            continuityPolicy: .sharedProfile
        )

        let taskA = Task { @MainActor in
            _ = try? await tabA.evaluateJavaScript("1")
        }
        let taskB = Task { @MainActor in
            _ = try await tabB.evaluateJavaScript("1")
        }
        // Close tabA immediately while its bootstrap is in flight.
        tabA.close()
        await taskA.value
        try await taskB.value

        let ctxId = try #require(tabB.browserContextId)
        #expect(tabA.isClosed)
        #expect(!tabB.isClosed)

        // Open tabC alongside tabB, then close tabB synchronously while opening tabD!
        let tabC = BloodTabSession(
            service: service,
            continuityScope: BloodContinuityScope(tabID: UUID(), identity: profile),
            continuityPolicy: .sharedProfile
        )
        _ = try await tabC.evaluateJavaScript("1")
        #expect(tabC.browserContextId == ctxId)

        let tabD = BloodTabSession(
            service: service,
            continuityScope: BloodContinuityScope(tabID: UUID(), identity: profile),
            continuityPolicy: .sharedProfile
        )
        tabB.close() // sync sibling close while tabD opens and tabC stays live!
        _ = try await tabD.evaluateJavaScript("1")

        #expect(tabD.browserContextId == ctxId)
        #expect(try await tabC.evaluateJavaScript("2 + 2") as? Int == 4)
        #expect(try await tabD.evaluateJavaScript("3 + 3") as? Int == 6)

        // Close remaining tabs and verify ZERO targets remain in ctxId.
        await tabC.closeAndWait()
        await tabD.closeAndWait()
        await service.waitForPendingSharedProfileTeardown(for: profile)

        let client = try service.ensureClient()
        let remainingTargets = try await queryTargets(on: client).filter {
            ($0["browserContextId"] as? String) == ctxId
        }
        #expect(remainingTargets.isEmpty, "No orphaned targets should remain after churn/cancel: \(remainingTargets)")

        await service.discardRetainedContextsAndWait(for: profile)
    }

    @MainActor
    @Test("Race: concurrent tabs recovering from an externally invalidated shared context coalesce onto one replacement context")
    func raceConcurrentStaleContextRecoveryAndSyncDiscard() async throws {
        guard let binaryURL = resolveNativeHelperForTests() else { return }

        let cacheDir = makeScratchCacheDir(prefix: "race-stale-recovery")
        defer { try? FileManager.default.removeItem(at: cacheDir) }

        let service = BloodEngineService(
            binaryResolver: { binaryURL },
            cacheDirectoryResolver: { cacheDir },
            idleShutdownDelay: .milliseconds(200)
        )
        defer { service.shutdownImmediately() }

        let profile = Space.Identity.makeIsolated()

        // Seed and park ctx1.
        let seedTab = BloodTabSession(
            service: service,
            continuityScope: BloodContinuityScope(tabID: UUID(), identity: profile),
            continuityPolicy: .sharedProfile
        )
        _ = try await seedTab.evaluateJavaScript("1")
        let client = try service.ensureClient()
        let ctx1 = try #require(seedTab.browserContextId)
        await seedTab.closeAndWait()

        // Externally dispose ctx1 behind the service's back.
        _ = try await client.send(
            method: "Target.disposeBrowserContext",
            params: ["browserContextId": ctx1]
        )

        // Launch 2 tabs concurrently against the stale shared context.
        let recovery1 = BloodTabSession(
            service: service,
            continuityScope: BloodContinuityScope(tabID: UUID(), identity: profile),
            continuityPolicy: .sharedProfile
        )
        let recovery2 = BloodTabSession(
            service: service,
            continuityScope: BloodContinuityScope(tabID: UUID(), identity: profile),
            continuityPolicy: .sharedProfile
        )

        let t1 = Task { @MainActor in _ = try await recovery1.evaluateJavaScript("1") }
        let t2 = Task { @MainActor in _ = try await recovery2.evaluateJavaScript("1") }
        try await t1.value
        try await t2.value

        let ctx2A = try #require(recovery1.browserContextId)
        let ctx2B = try #require(recovery2.browserContextId)
        #expect(ctx2A == ctx2B, "Concurrent stale-context recovery must coalesce onto one replacement context")
        #expect(ctx2A != ctx1)
        if case .fellBackToFreshContext = recovery1.continuityStatus {} else {
            Issue.record("Expected fallback status for recovery1, got \(recovery1.continuityStatus)")
        }
        if case .fellBackToFreshContext = recovery2.continuityStatus {} else {
            Issue.record("Expected fallback status for recovery2, got \(recovery2.continuityStatus)")
        }
        #expect(try await queryBrowserContexts(on: client) == [ctx2A])

        await recovery1.closeAndWait()
        await recovery2.closeAndWait()

        // Synchronous discard immediately followed by opening a new tab must
        // dispose ctx2A without interfering with the new fresh ctx3.
        service.discardRetainedContexts(for: profile)
        let afterSyncDiscard = BloodTabSession(
            service: service,
            continuityScope: BloodContinuityScope(tabID: UUID(), identity: profile),
            continuityPolicy: .sharedProfile
        )
        _ = try await afterSyncDiscard.evaluateJavaScript("1")
        let ctx3 = try #require(afterSyncDiscard.browserContextId)
        #expect(ctx3 != ctx2A)
        #expect(afterSyncDiscard.continuityStatus == .freshContext)

        let oldDisposed = await waitUntil(timeoutSeconds: 3.0) {
            let live = (try? await self.queryBrowserContexts(on: client)) ?? []
            return !live.contains(ctx2A) && live.contains(ctx3)
        }
        #expect(oldDisposed, "Sync discard should dispose ctx2A while preserving fresh ctx3")

        await afterSyncDiscard.closeAndWait()
        await service.discardRetainedContextsAndWait(for: profile)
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
            .appending(
                path: "AgentWork/scratch/barc-profile-neon/cache-\(prefix)-\(UUID().uuidString.prefix(8))",
                directoryHint: .isDirectory
            )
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

/// Test-only local CDP Fetch responder serving synthetic cosmetic preference
/// fixtures on `https://prefs-fixture.example/*` without network access or
/// relaxing `BloodURLPolicy`, Seatbelt sandbox, or `BLOOD_BROWSER_TOKEN`.
private final class SyntheticPrefsResponder: @unchecked Sendable {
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
    ) async throws -> SyntheticPrefsResponder {
        let attachRes = try await client.send(
            method: "Target.attachToTarget",
            params: ["targetId": targetId, "flatten": true]
        )
        guard let sid = attachRes["sessionId"] as? String, !sid.isEmpty else {
            throw BloodCDPError.invalidResponse(method: "Target.attachToTarget")
        }

        let responder = SyntheticPrefsResponder(client: client, sessionId: sid, routes: routes)
        client.setEventHandler(forSession: sid) { [weak responder] event in
            responder?.handle(event)
        }

        _ = try await client.send(
            method: "Fetch.enable",
            params: [
                "patterns": [
                    ["urlPattern": "https://prefs-fixture.example/*"]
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
