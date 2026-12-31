# Native Embedded Chromium (CEF) Engine for Barc

Barc supports optional, opt-in **native embedded Chromium rendering** for interactive window tabs via the **Chromium Embedded Framework (CEF)**, replacing CDP screenshot streaming with a real GPU-composited native `NSView` (`CefBrowserHostView`) embedded directly inside Barc's tab hierarchy.

Standard WebKit browsing and `--headless` CLI workflows remain the default and are completely unaffected when native Chromium is not bundled or not invoked.

---

## Architecture

1. **Zero compile-time CEF dependency in SwiftPM (`Package.swift` unchanged)**:
   - `Sources/Barc/Chromium/ChromiumBridgeLoader.swift` dynamically loads `libbarc_chromium_bridge.dylib` via `dlopen` / `dlsym` at runtime only when a user opens a native Chromium tab.
   - Standard `swift build` and `swift test` compile and run cleanly with zero CEF SDK installed.
2. **Real Native `NSView` Embedding (No Screenshot Streaming)**:
   - `Tools/chromium-native/src/BarcChromiumBridge.mm` creates Alloy-style windowed browsers via `CefWindowInfo::SetAsChild(parentNSView, bounds)` with `windowless_rendering_enabled = 0`.
   - Chromium composites directly into a real `CefBrowserHostView` child `NSView` inside `ChromiumTabView.hostContainerView`, providing native scrolling, `requestAnimationFrame` / CSS / WebGL animation, live resize, native mouse/keyboard/IME input, text selection, and links.
   - `CefSettings.external_message_pump = 1` integrates CEF's UI message loop into AppKit's `NSRunLoopCommonModes` via a coalesced timer (`BarcCefMessagePump`), so Barc keeps owning `NSApp.run()` and smooth scrolling / menus / resizing keep pumping cleanly.
3. **Sandbox Maintained & Isolated Ephemeral Contexts**:
   - `CefSettings.no_sandbox = 0` (never disables Chromium's sandbox).
   - Every subprocess helper bundle (`<App> Helper.app`, `Helper (GPU).app`, `Helper (Renderer).app`, `Helper (Plugin).app`, `Helper (Alerts).app`) runs `Tools/chromium-native/src/BarcChromiumHelperMain.mm`, initializing `CefScopedSandboxContext` (`Libraries/libcef_sandbox.dylib`) **before** `CefScopedLibraryLoader::LoadInHelper()` and `CefExecuteProcess()`.
   - Each `ChromiumTabView` creates its own fresh in-memory `CefRequestContext` (`cache_path` empty, `persist_session_cookies = 0`) paired with a distinct `CefRequestContextHandler`, isolating cookies, `localStorage`, `sessionStorage`, IndexedDB, and renderer processes between tabs.
   - Process-wide `root_cache_path` is a `0700` per-process temporary directory (`Barc-CEF-<pid>-<uuid>`) removed on `shutdown()`. `--use-mock-keychain` and `--password-store=basic` prevent Chromium from ever accessing or prompting for the user's macOS Keychain or personal Chrome/Chromium profiles.
4. **Multi-Tab Safe Close on macOS**:
   - In `CefLifeSpanHandler::DoClose`, the bridge clears `firstResponder` if inside the tab's `CefBrowserHostView`, detaches the view inside an `@autoreleasepool` (allowing immediate `CefBrowserHostView` deallocation -> `OnBeforeClose`), and returns `true` so CEF never sends `performClose:` to Barc's shared browser `NSWindow`.
   - `OnBeforePopup` and `OnOpenURLFromTab` intercept `target="_blank"` / `window.open` links and dispatch them asynchronously back to `ChromiumTabView` (`onOpenNewTab` or in-tab navigation), preventing unmanaged native popup windows from escaping Barc.

---

## Pinned Verified CEF Build

Pinned in `Tools/chromium-native/build-chromium-native.sh`:

- **Distribution**: `cef_binary_156.0.35+gee5e2fa+chromium-156.0.8078.149_macosarm64_minimal.tar.xz` (official Spotify CEF CDN, `stable` channel)
- **Chromium**: `156.0.8078.149`
- **Architecture**: `arm64` (Apple Silicon)
- **SHA-1**: `14032aaff696366d738ad54868cb7e52f4c610cb`
- **SHA-256**: `0e5581353f2afa0dcc514a11e64a69e3b168da04d5e85d92b8c820b69847d6fd`

---

## Swift Interface

### `ChromiumTabView: NSView` (`Sources/Barc/Chromium/ChromiumTabView.swift`)

```swift
@MainActor
final class ChromiumTabView: NSView {
    convenience init()

    var onReturnToWebKit: (() -> Void)?
    /// Ordered: (url, title, loading, canGoBack, canGoForward)
    var onStateChange: ((URL?, String?, Bool, Bool, Bool) -> Void)?
    /// Optional hook for target="_blank" / window.open links (defaults to navigating in-tab).
    var onOpenNewTab: ((URL) -> Void)?

    func navigate(to url: URL)
    func goBack()
    func goForward()
    func reload()
    func stopLoading()
    func close()
}
```

- Renders a permanent 34pt top banner with an engine badge, loading spinner, and a visible **"Return to WebKit"** button (`returnToWebKitButton`) wired to `onReturnToWebKit`.
- Defers CEF initialization until the first `navigate(to:)` on an attached window; if `navigate(to:)` is called before the view is added to a window, it queues the URL and attaches automatically in `viewDidMoveToWindow()`.

### `ChromiumEngine` (`Sources/Barc/Blood/ChromiumEngine.swift`)

Barc shows the Chromium menu when the native runtime is present. The GUI selects ChromiumApplication at startup and initializes CEF on first use. Tab installs ChromiumTabView with the public HTTPS navigation policy. The bridge checks main-frame navigations, including redirects, before committing them. Closing the tab releases its context. AppDelegate shuts down CEF when Barc exits.

Run `make bundle-chromium` after staging CEF, or `make bundle-native` to include both optional engines. See [the combined build instructions](blood-browser.md).

## Building & Testing

### Build & Stage Native CEF Artifacts

```bash
./Tools/chromium-native/build-chromium-native.sh
```

All downloads, CMake build trees, and staged artifacts live under `~/AgentWork/scratch/barc-native-chromium` by default (override with `--work-dir` or `BARC_CHROMIUM_WORK_DIR`).

### Run Isolated Live Native CEF Harness

```bash
./Tools/chromium-native/run-scratch-harness.sh
```

Compiles `Sources/Barc/Chromium/*.swift` into `~/AgentWork/scratch/barc-native-chromium/harness/BarcChromiumHarness.app`, bundles and signs CEF + all 5 sandboxed helper apps, starts a local loopback HTTP fixture server, and verifies:
- Dynamic bridge loading & `CefAppProtocol` conformance
- Visible "Return to WebKit" control
- Real `CefBrowserHostView` native `NSView` attachment inside `hostContainerView`
- Active sandboxed Chromium helper subprocesses with no `--no-sandbox`
- Native `requestAnimationFrame` animation
- Native window/view resize propagation (`window.innerWidth` / `window.innerHeight`)
- Native `scrollWheel` scrolling (`window.scrollY`)
- Native keyboard input (`keyDown`/`keyUp` into `<input>`)
- Same-tab links and real mouse click on `target="_blank"` intercepted without rogue popup windows
- Back, Forward, Reload, and Stop
- Per-tab isolated ephemeral `CefRequestContext` (`localStorage` + cookies isolated across two live tabs on the same origin)
- Closing Tab 1 cleanly without closing the shared `NSWindow` or disrupting Tab 2
- Full `ChromiumNativeRuntime.shared.shutdown()` leaving zero stray helper processes

### Run Swift Unit Tests

```bash
TESTING_PLUGINS="$(xcode-select -p)/usr/lib/swift/host/plugins/testing"
swift test --scratch-path ~/AgentWork/scratch/barc-native-chromium/swift-scratch \
  -Xswiftc -plugin-path -Xswiftc "$TESTING_PLUGINS" \
  --filter ChromiumNativeTests
```

---

## Known Limitations & Operational Notes

- **Apple Silicon (`arm64`) only**: The pinned build script targets `macosarm64`. Intel (`x86_64`) support would require downloading and staging the `macosx64` CEF distribution separately.
- **Bundle size**: `Chromium Embedded Framework.framework` is ~240 MB uncompressed, so it should remain opt-in and never be bundled into default WebKit releases.
- **Hardened Runtime / Developer ID signing**: When signing with `--dev-id` (`--options runtime`), `bundle-chromium-native.sh` applies `Tools/chromium-native/entitlements/helper.entitlements` (`allow-jit`, `allow-unsigned-executable-memory`, `disable-library-validation`) to the 5 helper `.app` bundles while keeping Chromium's macOS Seatbelt sandbox enabled. Ad-hoc local builds may log a harmless `NSOSStatusErrorDomain -67030` validation category message from Chromium's `base/mac/process_requirement.cc` without affecting rendering or sandboxing.
- **Single CEF initialization per process**: CEF allows `CefInitialize` / `CefShutdown` once per process lifetime. `ChromiumNativeRuntime.shared` initializes lazily on first Chromium tab use and shuts down on app termination.
- **Screenshot capture & Find-in-page**: `ChromiumTabView` provides native interactive rendering and core navigation/lifecycle controls; future enhancements (such as `CefBrowserHost::Find`, DevTools popup wiring, or `CGWindowListCreateImage` snapshots) can be added cleanly onto the existing C bridge ABI.
