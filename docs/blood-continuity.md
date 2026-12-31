# Same-Tab Blood Browser Continuity & Sign-In Research (Blood v0.1.13)

This document records the research findings on Blood Browser v0.1.13's native browsing-context lifetime and legitimate sign-in options, together with Barc's opt-in same-tab Blood continuity API, security invariants, and known limitations.

## Scope

This document describes the same-tab mode. The additional **Blood tabs in this profile until quit** option uses a native shared context for non-private tabs in one profile. Its lifetime and reset rules are described in [Blood sign-ins](blood-browser.md#returning-to-blood). The **Remember across restarts** mode uses a separate window helper process with encrypted profile storage. All modes keep Blood website data independent of WebKit.

## Executive Summary

- **Cross-engine login continuity (WebKit ↔ Blood) is NOT supported natively.** WebKit (`WKWebsiteDataStore`) and Blood (`Front.contexts`) are separate browser engines with separate cookie jars, storage formats, TLS stacks, and OS sandboxes. Barc never extracts, copies, replays, or injects cookies, tokens, credentials, or site storage across engines or from real user profiles.
- **Same-tab Blood continuity across temporary WebKit switches IS natively feasible and supported in Blood v0.1.13 without keeping any loaded page or worker process alive.**
  - Blood's front process (`pkg/app/cdp_front.blood`, `pkg/app/cdp_target.blood`) owns each isolated `BrowserContext`'s in-memory cookie jar, `localStorage`, IndexedDB images, and permission grants independently of page worker processes.
  - Closing every page/popup/worker target in a `BrowserContext` (`Target.closeTarget`) while leaving the `BrowserContext` undisposed tears down all pages, DOM/JS heaps, web workers, shared-memory pixel surfaces, and (within 200 ms) parked page worker OS processes.
  - Reattaching on return in the **exact same tab and Barc profile** (`Target.createTarget` with the retained `browserContextId`) lets Blood itself hydrate the fresh page worker from its own in-memory `Context` with zero credential/cookie/storage handling by Barc.
- **Default behavior is unchanged.** Continuity is strictly opt-in via `BloodTabSession(service:continuityScope:continuityPolicy:)` and `suspendRetainingContext()`. Unmodified callers continue to dispose every `BrowserContext` immediately on `close()`.

---

## Blood v0.1.13 Research Findings

All findings below were verified directly against the pinned Blood Browser v0.1.13 source tree (`workspace.blood`, `pkg/app/*.blood`, `pkg/engine/web/*.blood`, `docs/ARCHITECTURE.md`, `docs/CDP.md`).

### 1. Native Isolated `BrowserContext` Lifetime

| Component | Source Evidence in Blood v0.1.13 | Behavior |
|---|---|---|
| Front-owned `Context` | `pkg/app/cdp_front.blood` (`struct Context`) | Each `Target.createBrowserContext` creates an isolated in-memory `Context` owned by the front process, holding `cookies` (JSON jar including `HttpOnly`, `Secure`, `SameSite`, `Partitioned`, and session cookies), `storage` (`localStorage` per origin), `databases` (IndexedDB images per origin), and `grants` (permissions). |
| Replication to front | `pkg/app/cdp_nav.blood` (`share_page_storage`), `pkg/app/cdp_storage.blood` (`publish_storage`, `publish_databases`), `pkg/app/cdp_page.blood` (`settle_until`) | Every page CDP command runs `settle_until` before replying, flushing `cookies_dirty`, `localStorage` mutations, and dirty IndexedDB images over the ordered control stream to `Front.contexts[ctx]`. Calling `Page.stopLoading` before `Target.closeTarget` ensures pending mutations reach the front process before the page exits. |
| Target close vs context disposal | `pkg/app/cdp_target.blood` (`close_target`, `dispose_context`) | `Target.closeTarget` unloads and destroys the page target, closes web workers, drops CDP sessions, and stops/parks the page worker process — without deleting `Front.contexts[ctx]`. `Target.disposeBrowserContext` closes all remaining targets in the context and removes it from `Front.contexts`. |
| Zero live workers while parked | `pkg/app/cdp_cli.blood` (`c.private_clients = serve`), `pkg/app/cdp_pool.blood` (`expire_spares`, `CLEANUP_NS = 200_000_000`) | Because Barc launches `serve --cdp --remote-debugging-pipe`, `private_clients` is `true`. When zero live targets remain, Blood shortens any parked spare worker's lifetime to 200 ms and `SIGKILL`s it. Only the lightweight front process remains alive. |
| Reattach hydration | `pkg/app/cdp_target.blood` (`start_target`, `send_databases`) | `Target.createTarget(url: "about:blank", browserContextId: existingId)` starts a new page worker and sends `Front.contexts[c].cookies`, `storage`, `grants`, and `databases` directly inside Blood's own internal protocol. |
| `sessionStorage` boundary | `pkg/engine/web/storage_notify.blood:62` | `sessionStorage` is explicitly tab-document-local and is **not** stored on `Front.contexts`. It is discarded when the target closes. |

### 2. Legitimate Sign-In Options & Non-Options in Blood v0.1.13

1. **Standard in-tab web sign-in (Supported inside Blood's isolated context):**
   - Form logins and same-tab redirect OAuth/OIDC/SAML flows work natively inside Blood's isolated `BrowserContext`, storing session/persistent/`HttpOnly` cookies, `localStorage`, and IndexedDB inside `Front.contexts[ctx]`.
   - With same-tab Blood continuity opted in, returning to Blood in the same tab and profile resumes that Blood sign-in state without keeping a page or worker alive during the WebKit interval.
   - *Limitation:* Popup-based OAuth (`window.open` / `opener` / `postMessage`) spawns a second target inside Blood, but Barc's single-view `BloodTabView` does not currently host child popup windows; redirect-based sign-in flows are the supported path today.
2. **WebAuthn / Passkeys (`navigator.credentials`) (Not supported for real sites):**
   - `PublicKeyCredential` is absent on normal pages (`pkg/engine/web/nav_tests.blood:43`).
   - `CredentialsContainer.get` / `.create` return `NotAllowedError` (`pkg/engine/web/nav_devices.blood:35-49`).
   - `expose_test_credentials` (`pkg/engine/web/inspect.blood:1003-1017`) is strictly gated to loopback test hosts with WebDriver virtual authenticators.
   - Native macOS `ASAuthorizationController` passkeys and Barc WebKit password autofill are unavailable in Blood tabs.
3. **On-disk Blood profiles (`--user-data-dir`) (Incompatible with Barc's security posture — Not used):**
   - `pkg/app/control_profile.blood:14` explicitly disables `blood-storage.json` persistence whenever `cfg.private_clients || !cfg.page.files || cfg.token != ""`.
   - Barc intentionally launches Blood with `serve --cdp` (`private_clients = true`), a random per-launch `BLOOD_BROWSER_TOKEN` (activating Blood's SSRF and local-file blocking), and a strict Seatbelt profile denying `/Users` and `/Volumes`.
   - Furthermore, `blood-storage.json` persists only non-session cookies and `localStorage` as plaintext JSON for context 0 (not per-tab isolated contexts, not session cookies, not IndexedDB). Using `--user-data-dir` would weaken isolation and drop session cookies anyway.
4. **HTTP Basic/Digest Auth (`Fetch.authRequired`) (Protocol-level only):**
   - Blood supports CDP `Fetch.authRequired` (`pkg/app/cdp_fetch.blood:78`), but Barc's windowed Blood UI does not expose an interactive HTTP auth prompt.
5. **`Blood.checkpoint` / `Blood.restore` (Not suitable for continuity):**
   - Designed for in-page DOM/JS state branching on a single live settled document (`docs/CDP.md`); explicitly excludes cookies, network, and persistent storage and requires keeping the page alive.
6. **Cross-engine credential/cookie sharing (Explicitly prohibited & unsupported):**
   - Barc never reads, extracts, copies, replays, or injects WebKit cookies, tokens, Keychain items, or storage into Blood (or vice versa). Users who need passkeys, autofill, or WebKit extensions should stay in WebKit (or use dedicated site sign-in inside Blood when testing Blood).

---

## Window integration

All types live in [`Sources/Barc/Blood/BloodContextContinuity.swift`](../Sources/Barc/Blood/BloodContextContinuity.swift), [`Sources/Barc/Blood/BloodEngineService.swift`](../Sources/Barc/Blood/BloodEngineService.swift), and [`Sources/Barc/Blood/BloodTabSession.swift`](../Sources/Barc/Blood/BloodTabSession.swift).

### Default Behavior (Unchanged)

- `BloodTabSession(service:)` defaults to `continuityScope: nil`, `continuityPolicy: .disabled`.
- `session.close()` disposes the `BrowserContext` immediately and unregisters the session; when no active sessions or retained contexts remain, `BloodEngineService` shuts down the Blood helper after `idleShutdownDelay`.

### Opt-In Lifecycle Hooks

1. **Create session with tab + profile scope (when switching a tab to Blood):**
   ```swift
   let scope = BloodContinuityScope(tabID: tab.id, identity: tab.identity)
   let session = BloodTabSession(
       service: service,
       continuityScope: scope,
       continuityPolicy: .enabled() // or .enabled(maxRetentionDuration: .seconds(1800))
   )
   ```
   - On first attach, `session.continuityStatus` is `.freshContext`.
   - On return to Blood in the **exact same `(tabID, identity)`**, `ensureAttachedSession()` claims the retained `browserContextId`, waits for any in-flight target-close task to complete, reattaches via `Target.createTarget(browserContextId:)`, and sets `session.continuityStatus = .reattachedRetainedContext(browserContextId:)`.
   - If the retained context was invalidated, expired, or lost to a Blood helper crash/restart, `BloodTabSession` falls back cleanly to a fresh isolated `BrowserContext` and reports `.fellBackToFreshContext(reason:)`.

2. **Suspend on temporary switch to WebKit (keeping zero pages/workers alive):**
   ```swift
   // Synchronous hook for @MainActor Tab.switchToWebKitEngine():
   session.suspendRetainingContext()

   // Or async variant awaiting Blood flush + target close:
   await session.suspendRetainingContextAndWait()
   ```
   - Immediately closes and unmaps `BloodNativeSurface` (zero shared-memory / Metal memory retained).
   - Registers the opaque `browserContextId` in `BloodEngineService` before unregistering the session so idle shutdown does not kill the Blood front process prematurely.
   - Flushes pending Blood state (`Page.stopLoading`), detaches the surface (`Blood.detachSurface`), and closes **every** target (main page, popups, workers) in that `browserContextId` via `Target.closeTarget` without calling `Target.disposeBrowserContext`.
   - Calling `session.close()` later on an already-suspended session is a safe no-op and will not discard the parked context.

3. **Explicit teardown (required on tab close, unload, profile move/clear, or logout reset):**
   ```swift
   // On permanent tab close / unload / move to another profile:
   BloodEngineService.shared.discardRetainedContexts(forTabID: tab.id)

   // On profile data clear, private space close, or explicit logout reset:
   BloodEngineService.shared.discardRetainedContexts(for: tab.identity)

   // Specific scope or global reset:
   BloodEngineService.shared.discardRetainedContext(for: scope)
   BloodEngineService.shared.discardAllRetainedContexts()
   ```
   Async `*AndWait` variants are also provided for deterministic cleanup and testing. Calling `BloodEngineService.shared.shutdownImmediately()` (already wired in `AppDelegate`) clears all retained contexts and terminates the helper process immediately.

### Inspectable Read-Only Metadata

- `service.retainedContextCount`
- `service.hasRetainedContext(for: scope)` / `service.hasRetainedContext(forTabID: tabID)`
- `service.retainedContextInfo(for: scope)` -> `BloodRetainedContextInfo(scope, browserContextId, retainedAt)` (opaque lifecycle metadata only; never exposes cookies, tokens, or storage)
- `session.continuityStatus` and `BloodTabSession.StateChange.continuityStatus`

---

## Security Constraints, Failure Handling & Logout Limitations

- **No extraction, copying, replay, or injection:** Barc never reads or writes Blood cookies, tokens, credentials, or storage. Only the opaque Blood `browserContextId` string is tracked in memory inside `BloodEngineService`.
- **Strict `(tabID, profileID)` scoping:** Neither another tab in the same profile nor the same tab in another profile (including switching between `.standard`, `.isolated(UUID)`, and `.ephemeral(UUID)`) can claim or observe a retained context. At most one retained context exists per `tabID`.
- **In-memory only:** Retained contexts live solely in Blood's front process memory and disappear completely on tab close, explicit clear, optional `maxRetentionDuration` expiry, helper crash, or app exit. Nothing is written to disk.
- **What does NOT persist across temporary WebKit switches:** `sessionStorage`, in-memory JS variables/tokens, DOM state, unsaved form drafts, scroll position, navigation back/forward history, WebSockets, active timers, and Service Workers are intentionally destroyed when the Blood target closes.
- **Logout & split-session limitation:** Because WebKit and Blood remain strictly isolated engines, **signing out in WebKit does NOT automatically sign out or clear Blood's retained context** (and signing out in Blood does not sign out WebKit), unless the remote server revokes the session token server-side. Barc connects explicit clear/reset actions (`discardRetainedContexts(for:)` on site-data clear / private space teardown / logout reset, and `discardRetainedContexts(forTabID:)` on tab close) and displays the isolation notice (as `BloodTabView` does when `continuityStatus` is `.reattachedRetainedContext`).
- **Failure modes handled gracefully:**
  - Blood helper crash/exit while parked -> `BloodEngineService` invalidates all parked records immediately; returning to Blood restarts the helper with a fresh `BrowserContext` and reports `.fellBackToFreshContext(reason:)`.
  - Stale/missing `browserContextId` on `Target.createTarget` -> `BloodTabSession` catches the CDP protocol error and falls back to `Target.createBrowserContext` with `.fellBackToFreshContext(reason:)`.
  - Policy-blocked URL on return -> `BloodURLPolicy` blocks before bootstrapping, without consuming or dropping an unclaimed retained context until permanent tab close.
  - Optional `maxRetentionDuration` expiry -> automatically disposes the retained context via `Target.disposeBrowserContext` and lets the helper shut down if idle.

---

## Verification

Tests live in [`Tests/BarcTests/BloodContinuityTests.swift`](../Tests/BarcTests/BloodContinuityTests.swift) and use only synthetic local HTTPS fixtures (`https://continuity-fixture.example/*` fulfilled locally via CDP `Fetch.fulfillRequest`) with full Seatbelt sandboxing, `BLOOD_BROWSER_TOKEN`, and `BloodURLPolicy` intact:

```sh
TESTING_PLUGINS="$(xcode-select -p)/usr/lib/swift/host/plugins/testing"
BARC_BLOOD_NATIVE_ENGINE_PATH="$PWD/_local/blood-native/barc-blood-native-engine" \
  swift test --scratch-path ~/AgentWork/scratch/barc-blood-continuity/swift-build \
  -Xswiftc -plugin-path -Xswiftc "$TESTING_PLUGINS" \
  --filter "BloodContinuityTests|BloodEngineTests|BloodNativeSurfaceTests|BloodTabButtonTests"
```
