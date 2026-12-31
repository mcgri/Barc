#!/usr/bin/env bash
# Builds and runs an isolated live macOS .app test harness under
# ~/AgentWork/scratch/barc-native-chromium/harness using the exact Swift files
# from Sources/Barc/Chromium/ and the staged CEF bridge/framework/helpers.
#
# Verifies real native NSView rendering (no screenshot streaming), macOS sandbox
# enabled, isolated ephemeral per-tab contexts, lifecycle, resize, scrolling,
# animation, keyboard input, links/popups, back/forward/reload/stop, visible
# Return-to-WebKit control, per-tab close without closing the host NSWindow,
# and clean CEF shutdown.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
WORK_DIR="${BARC_CHROMIUM_WORK_DIR:-$HOME/AgentWork/scratch/barc-native-chromium}"
STAGE_DIR="${WORK_DIR}/staging"
HARNESS_DIR="${WORK_DIR}/harness"
APP_NAME="BarcChromiumHarness"
APP_BUNDLE="${HARNESS_DIR}/${APP_NAME}.app"

if [ ! -f "${STAGE_DIR}/libbarc_chromium_bridge.dylib" ]; then
  echo "Staging artifacts missing; running build-chromium-native.sh first..."
  "${SCRIPT_DIR}/build-chromium-native.sh" --work-dir "$WORK_DIR"
fi

mkdir -p "${HARNESS_DIR}/src"

cat > "${HARNESS_DIR}/src/HarnessMain.swift" <<'SWIFT_EOF'
import AppKit
import CoreGraphics
import Foundation

@MainActor
final class HarnessRunner: NSObject, NSApplicationDelegate {
    private let baseURL: URL
    private var window: NSWindow!
    private var tab1: ChromiumTabView!
    private var tab2: ChromiumTabView!
    private var tab1Logs: [String] = []
    private var tab2Logs: [String] = []
    private var tab1States: [(URL?, String?, Bool, Bool, Bool)] = []
    private var tab2States: [(URL?, String?, Bool, Bool, Bool)] = []
    private var tab1OpenURLs: [URL] = []

    init(baseURL: URL) {
        self.baseURL = baseURL
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        Task { @MainActor in
            let code = await runAllChecks()
            ChromiumNativeRuntime.shared.shutdown()
            fflush(stdout)
            fflush(stderr)
            exit(code)
        }
    }

    private func log(_ msg: String) {
        print("[HARNESS] \(msg)")
        fflush(stdout)
    }

    private func fail(_ msg: String) -> Int32 {
        fputs("[HARNESS FAIL] \(msg)\n", stderr)
        fflush(stderr)
        return 1
    }

    private func waitUntil(timeoutSeconds: Double, condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while Date() < deadline {
            ChromiumNativeRuntime.shared.pumpMessageLoopOnce()
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(25))
        }
        ChromiumNativeRuntime.shared.pumpMessageLoopOnce()
        return condition()
    }

    private func runAllChecks() async -> Int32 {
        log("Starting live native CEF verification against \(baseURL.absoluteString)")

        // 1. Verify availability & CefAppProtocol conformance.
        guard ChromiumNativeRuntime.shared.isAvailable else {
            return fail("ChromiumNativeRuntime.shared.isAvailable is false inside bundled harness app")
        }
        guard let cefApp = NSApp as? ChromiumApplication else {
            return fail("NSApp is not ChromiumApplication")
        }
        _ = cefApp.isHandlingSendEvent()
        log("PASS 1: Native artifacts resolved and ChromiumApplication conforms to CefAppProtocol")

        // 2. Create a single shared NSWindow hosting two side-by-side ChromiumTabViews.
        let win = NSWindow(
            contentRect: NSRect(x: 120, y: 120, width: 900, height: 680),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        win.title = "Barc Native Chromium Scratch Harness"
        win.isReleasedWhenClosed = false
        window = win

        let contentView = NSView(frame: NSRect(x: 0, y: 0, width: 900, height: 680))
        win.contentView = contentView

        tab1 = ChromiumTabView()
        tab1.frame = contentView.bounds
        tab1.autoresizingMask = [.width, .height]
        tab1.onStateChange = { [weak self] url, title, loading, canBack, canFwd in
            self?.tab1States.append((url, title, loading, canBack, canFwd))
        }
        tab1.onConsoleMessage = { [weak self] _, msg in
            self?.tab1Logs.append(msg)
        }
        tab1.onOpenNewTab = { [weak self] url in
            self?.tab1OpenURLs.append(url)
            self?.tab1.navigate(to: url)
        }

        // Verify visible Return-to-WebKit control.
        var returnedToWebKit = false
        tab1.onReturnToWebKit = { returnedToWebKit = true }
        guard !tab1.returnToWebKitButton.isHidden,
              tab1.returnToWebKitButton.title == "Return to WebKit" else {
            return fail("Return-to-WebKit button is missing or hidden")
        }
        tab1.returnToWebKitButton.performClick(nil)
        guard returnedToWebKit else {
            return fail("Clicking Return-to-WebKit button did not invoke onReturnToWebKit")
        }
        log("PASS 2: Visible Return-to-WebKit control wired and clickable")

        contentView.addSubview(tab1)
        win.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)

        // 3. Navigate Tab 1 to /page1 and verify real native NSView attachment + state callbacks.
        let page1URL = baseURL.appendingPathComponent("page1")
        tab1.navigate(to: page1URL)

        let loaded1 = await waitUntil(timeoutSeconds: 15.0) {
            !self.tab1.isLoading
                && self.tab1.currentTitle == "Barc Native CEF Page 1"
                && self.tab1.nativeBrowserView != nil
        }
        guard loaded1 else {
            return fail("Tab 1 failed to load page1 (url=\(String(describing: tab1.currentURL)), title=\(String(describing: tab1.currentTitle)), loading=\(tab1.isLoading), err=\(String(describing: tab1.lastLoadError)))")
        }
        let nativeViewClassName: String = {
            guard let v = tab1.nativeBrowserView, v.isDescendant(of: tab1.hostContainerView) else {
                return ""
            }
            return String(describing: type(of: v))
        }()
        guard !nativeViewClassName.isEmpty else {
            return fail("CEF nativeBrowserView is not attached as a real child NSView of hostContainerView")
        }
        guard !tab1.canGoBack && !tab1.canGoForward else {
            return fail("Expected canGoBack=false, canGoForward=false on initial page")
        }
        log("PASS 3: Native NSView (\(nativeViewClassName)) embedded directly in hostContainerView; loaded '\(tab1.currentTitle ?? "")'")

        // 4. Verify sandboxed helper subprocesses are running WITHOUT --no-sandbox.
        let psOut = runProcess("/bin/ps", args: ["-axo", "pid,ppid,command"])
        let myPID = "\(ProcessInfo.processInfo.processIdentifier)"
        let helperLines = psOut.split(separator: "\n").filter { line in
            line.contains("BarcChromiumHarness Helper") && !line.contains("/bin/ps")
        }
        guard !helperLines.isEmpty else {
            return fail("No Chromium Helper subprocesses detected (parent pid=\(myPID))")
        }
        if helperLines.contains(where: { $0.contains("--no-sandbox") }) {
            return fail("Detected --no-sandbox flag on a Chromium helper process!")
        }
        log("PASS 4: \(helperLines.count) sandboxed Chromium helper process(es) active with sandbox enabled (no --no-sandbox)")

        // 5. Verify requestAnimationFrame animation runs natively.
        let animOK = await waitUntil(timeoutSeconds: 8.0) {
            self.tab1Logs.contains(where: { $0.hasPrefix("ANIM_OK:") })
        }
        guard animOK else {
            return fail("Native requestAnimationFrame animation did not advance (logs=\(tab1Logs))")
        }
        log("PASS 5: Native requestAnimationFrame animation verified (\(tab1Logs.first(where: { $0.hasPrefix("ANIM_OK:") }) ?? ""))")

        // 6. Verify native resize updates window.innerWidth / window.innerHeight.
        win.setContentSize(NSSize(width: 1080, height: 760))
        contentView.layoutSubtreeIfNeeded()
        tab1.layoutSubtreeIfNeeded()
        let resizedOK = await waitUntil(timeoutSeconds: 6.0) {
            self.tab1.evaluateJavaScript("console.log('SIZE:' + window.innerWidth + 'x' + window.innerHeight);")
            return self.tab1Logs.contains(where: { log in
                guard log.hasPrefix("SIZE:") else { return false }
                let parts = log.dropFirst(5).split(separator: "x")
                guard parts.count == 2, let w = Int(parts[0]), let h = Int(parts[1]) else { return false }
                return abs(w - 1080) <= 4 && abs(h - (760 - 34)) <= 6
            })
        }
        guard resizedOK else {
            return fail("Native resize did not propagate to viewport (logs=\(tab1Logs.suffix(5)))")
        }
        log("PASS 6: Native NSView resize propagated to Chromium viewport (1080x726)")

        // 7. Verify native wheel scrolling advances window.scrollY.
        let scrollPoint = NSPoint(x: 400, y: 300)
        for _ in 0..<8 {
            if let cgWheel = CGEvent(
                scrollWheelEvent2Source: nil,
                units: .pixel,
                wheelCount: 1,
                wheel1: -80,
                wheel2: 0,
                wheel3: 0
            ), let nsWheel = NSEvent(cgEvent: cgWheel) {
                // Deliver directly to the native CEF child NSView (or its first subview).
                if let nativeView = tab1.nativeBrowserView {
                    let target = nativeView.hitTest(scrollPoint) ?? nativeView
                    target.scrollWheel(with: nsWheel)
                }
            }
            try? await Task.sleep(for: .milliseconds(30))
        }
        let scrollOK = await waitUntil(timeoutSeconds: 5.0) {
            self.tab1.evaluateJavaScript("console.log('SCROLL:' + Math.round(window.scrollY));")
            return self.tab1Logs.contains(where: { log in
                guard log.hasPrefix("SCROLL:"), let sy = Int(log.dropFirst(7)) else { return false }
                return sy > 0
            })
        }
        guard scrollOK else {
            return fail("Native scrollWheel did not advance window.scrollY (logs=\(tab1Logs.suffix(5)))")
        }
        log("PASS 7: Native scrollWheel scrolling verified (\(tab1Logs.last(where: { $0.hasPrefix("SCROLL:") }) ?? ""))")

        // 8. Verify native keyboard input into focused <input>.
        tab1.evaluateJavaScript("var el = document.getElementById('kb'); el.focus(); el.value = '';")
        _ = await waitUntil(timeoutSeconds: 1.0) { false }
        win.makeKeyAndOrderFront(nil)
        _ = tab1.becomeFirstResponder()
        if let keyTarget = win.firstResponder ?? tab1.nativeBrowserView {
            for (ch, code) in [("b", UInt16(11)), ("a", UInt16(0)), ("r", UInt16(15)), ("c", UInt16(8))] {
                if let down = NSEvent.keyEvent(
                    with: .keyDown,
                    location: .zero,
                    modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: win.windowNumber,
                    context: nil,
                    characters: ch,
                    charactersIgnoringModifiers: ch,
                    isARepeat: false,
                    keyCode: code
                ), let up = NSEvent.keyEvent(
                    with: .keyUp,
                    location: .zero,
                    modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: win.windowNumber,
                    context: nil,
                    characters: ch,
                    charactersIgnoringModifiers: ch,
                    isARepeat: false,
                    keyCode: code
                ) {
                    keyTarget.keyDown(with: down)
                    keyTarget.keyUp(with: up)
                }
                ChromiumNativeRuntime.shared.pumpMessageLoopOnce()
                try? await Task.sleep(for: .milliseconds(30))
            }
        }
        let kbOK = await waitUntil(timeoutSeconds: 4.0) {
            self.tab1.evaluateJavaScript("console.log('KB:' + document.getElementById('kb').value);")
            return self.tab1Logs.contains("KB:barc")
        }
        guard kbOK else {
            return fail("Native keyboard input did not populate <input> with 'barc' (logs=\(tab1Logs.suffix(6)))")
        }
        log("PASS 8: Native keyboard input verified (KB:barc)")

        // 9. Verify link navigation (/page1 -> /page2) + target="_blank" popup interception (-> /page3).
        tab1.evaluateJavaScript("document.getElementById('next-link').click();")
        let page2OK = await waitUntil(timeoutSeconds: 10.0) {
            !self.tab1.isLoading
                && self.tab1.currentURL?.path == "/page2"
                && self.tab1.currentTitle == "Barc Native CEF Page 2"
                && self.tab1.canGoBack
        }
        guard page2OK else {
            return fail("Link navigation to /page2 failed (url=\(String(describing: tab1.currentURL)), canGoBack=\(tab1.canGoBack))")
        }
        log("PASS 9a: Same-tab link click navigated to /page2 with canGoBack=true")

        // Trigger a real native mouse click on #blank-link (so user_gesture == true in Chromium)
        // to test real hit-testing AND target=_blank popup interception.
        tab1.evaluateJavaScript("""
        (() => {
          const r = document.getElementById('blank-link').getBoundingClientRect();
          console.log('LINK_POS:' + Math.round(r.left + r.width/2) + ',' + Math.round(r.top + r.height/2));
        })();
        """)
        let gotLinkPos = await waitUntil(timeoutSeconds: 4.0) {
            self.tab1Logs.contains(where: { $0.hasPrefix("LINK_POS:") })
        }
        guard gotLinkPos,
              let posLog = tab1Logs.last(where: { $0.hasPrefix("LINK_POS:") }) else {
            return fail("Could not read #blank-link coordinates")
        }
        let coords = posLog.dropFirst(9).split(separator: ",")
        let cssX = Double(coords[0]) ?? 60
        let cssY = Double(coords[1]) ?? 60
        // Convert CSS top-left coords inside hostContainerView to NSWindow bottom-left coords.
        let hostOriginInWin = tab1.hostContainerView.convert(NSPoint.zero, to: nil)
        let hostHeight = tab1.hostContainerView.bounds.height
        let clickInWin = NSPoint(x: hostOriginInWin.x + cssX, y: hostOriginInWin.y + hostHeight - cssY)
        if let down = NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: clickInWin,
            modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: win.windowNumber,
            context: nil,
            eventNumber: 1,
            clickCount: 1,
            pressure: 1.0
        ), let up = NSEvent.mouseEvent(
            with: .leftMouseUp,
            location: clickInWin,
            modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: win.windowNumber,
            context: nil,
            eventNumber: 2,
            clickCount: 1,
            pressure: 0.0
        ) {
            win.sendEvent(down)
            win.sendEvent(up)
        }
        let page3OK = await waitUntil(timeoutSeconds: 10.0) {
            !self.tab1.isLoading
                && self.tab1.currentURL?.path == "/page3"
                && self.tab1.currentTitle == "Barc Native CEF Page 3"
        }
        let visibleAppWindows = NSApp.windows.filter { $0.isVisible && $0.canBecomeMain }
        guard page3OK, visibleAppWindows.count == 1 else {
            return fail("target=_blank link failed or spawned an unmanaged popup window (visibleWindows=\(visibleAppWindows.count), url=\(String(describing: tab1.currentURL)), openURLs=\(tab1OpenURLs))")
        }
        log("PASS 9b: Real mouse click on target=_blank link intercepted without rogue popup window (visibleWindows=\(visibleAppWindows.count))")

        // 10. Verify Back, Forward, Reload, and Stop.
        tab1.goBack()
        let backOK = await waitUntil(timeoutSeconds: 8.0) {
            !self.tab1.isLoading && self.tab1.currentURL?.path == "/page2" && self.tab1.canGoForward
        }
        guard backOK else {
            return fail("goBack() did not return to /page2 with canGoForward=true")
        }

        tab1.goForward()
        let fwdOK = await waitUntil(timeoutSeconds: 8.0) {
            !self.tab1.isLoading && self.tab1.currentURL?.path == "/page3"
        }
        guard fwdOK else {
            return fail("goForward() did not advance to /page3")
        }

        let stateCountBeforeReload = tab1States.count
        tab1.reload()
        let reloadOK = await waitUntil(timeoutSeconds: 8.0) {
            self.tab1States.count > stateCountBeforeReload && !self.tab1.isLoading
        }
        guard reloadOK else {
            return fail("reload() did not complete")
        }

        // Stop loading on a slow endpoint.
        let slowURL = baseURL.appendingPathComponent("slow")
        tab1.navigate(to: slowURL)
        _ = await waitUntil(timeoutSeconds: 3.0) { self.tab1.isLoading }
        tab1.stopLoading()
        let stopOK = await waitUntil(timeoutSeconds: 4.0) { !self.tab1.isLoading }
        guard stopOK else {
            return fail("stopLoading() did not stop /slow load")
        }
        log("PASS 10: Back, Forward, Reload, and Stop verified")

        // 11. Verify per-tab ephemeral context isolation (localStorage + cookies).
        tab1.navigate(to: page1URL)
        let backToPage1 = await waitUntil(timeoutSeconds: 8.0) {
            !self.tab1.isLoading && self.tab1.currentURL?.path == "/page1"
        }
        guard backToPage1 else { return fail("Failed returning Tab 1 to /page1 for isolation test") }
        tab1.evaluateJavaScript("localStorage.setItem('barc_iso_key', 'tab1_secret'); document.cookie = 'barc_iso_c=tab1_cookie; path=/'; console.log('TAB1_SET:' + localStorage.getItem('barc_iso_key') + '|' + document.cookie);")
        let tab1SetOK = await waitUntil(timeoutSeconds: 5.0) {
            self.tab1Logs.contains(where: { $0.contains("TAB1_SET:tab1_secret") && $0.contains("barc_iso_c=tab1_cookie") })
        }
        guard tab1SetOK else {
            return fail("Tab 1 failed to write localStorage/cookie (logs=\(tab1Logs.suffix(5)))")
        }

        // Mount Tab 2 inside the SAME NSWindow and load the SAME origin (/page1).
        tab2 = ChromiumTabView()
        tab2.frame = NSRect(x: 540, y: 0, width: 540, height: 760)
        tab2.onStateChange = { [weak self] url, title, loading, canBack, canFwd in
            self?.tab2States.append((url, title, loading, canBack, canFwd))
        }
        tab2.onConsoleMessage = { [weak self] _, msg in
            self?.tab2Logs.append(msg)
        }
        contentView.addSubview(tab2)
        tab2.navigate(to: page1URL)

        let tab2Loaded = await waitUntil(timeoutSeconds: 15.0) {
            !self.tab2.isLoading && self.tab2.currentTitle == "Barc Native CEF Page 1" && self.tab2.nativeBrowserView != nil
        }
        guard tab2Loaded else {
            return fail("Tab 2 failed to load /page1")
        }
        tab2.evaluateJavaScript("console.log('TAB2_ISO:' + String(localStorage.getItem('barc_iso_key')) + '|' + document.cookie);")
        let tab2IsoOK = await waitUntil(timeoutSeconds: 5.0) {
            self.tab2Logs.contains("TAB2_ISO:null|")
        }
        guard tab2IsoOK else {
            return fail("Per-tab context isolation violated! Tab 2 logs: \(tab2Logs)")
        }
        guard ChromiumNativeRuntime.shared.activeBrowserCount == 2 else {
            return fail("Expected activeBrowserCount == 2, got \(ChromiumNativeRuntime.shared.activeBrowserCount)")
        }
        log("PASS 11: Per-tab ephemeral CefRequestContext isolation verified (TAB2_ISO:null|, activeBrowsers=2)")

        // 12. Verify closing Tab 1 tears down Tab 1 cleanly WITHOUT closing host NSWindow or Tab 2.
        tab1.close()
        tab1.removeFromSuperview()
        let tab1ClosedOK = await waitUntil(timeoutSeconds: 6.0) {
            ChromiumNativeRuntime.shared.activeBrowserCount == 1
        }
        guard tab1ClosedOK else {
            return fail("Closing Tab 1 did not reduce activeBrowserCount to 1 (actual=\(ChromiumNativeRuntime.shared.activeBrowserCount))")
        }
        guard win.isVisible else {
            return fail("Closing Tab 1 closed the shared host NSWindow (DoClose regression)!")
        }
        tab2.evaluateJavaScript("console.log('TAB2_ALIVE:yes');")
        let tab2StillAlive = await waitUntil(timeoutSeconds: 4.0) {
            self.tab2Logs.contains("TAB2_ALIVE:yes")
        }
        guard tab2StillAlive else {
            return fail("Tab 2 stopped responding after Tab 1 closed")
        }
        log("PASS 12: Closing Tab 1 left shared NSWindow visible and Tab 2 alive (activeBrowsers=1)")

        // 13. Close Tab 2 and verify clean zero-browser teardown.
        tab2.close()
        tab2.removeFromSuperview()
        let allClosedOK = await waitUntil(timeoutSeconds: 6.0) {
            ChromiumNativeRuntime.shared.activeBrowserCount == 0
        }
        guard allClosedOK else {
            return fail("Closing Tab 2 did not reduce activeBrowserCount to 0 (actual=\(ChromiumNativeRuntime.shared.activeBrowserCount))")
        }
        log("PASS 13: All browsers closed cleanly (activeBrowsers=0); shutting down CEF")
        return 0
    }

    private func runProcess(_ path: String, args: [String]) -> String {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: path)
        proc.arguments = args
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = Pipe()
        try? proc.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }
}

@main
enum HarnessEntry {
    static func main() {
        let rawURL = CommandLine.arguments.dropFirst().first ?? "http://127.0.0.1:18080"
        guard let baseURL = URL(string: rawURL) else {
            fputs("Invalid base URL: \(rawURL)\n", stderr)
            exit(2)
        }
        let app = ChromiumApplication.shared
        let delegate = HarnessRunner(baseURL: baseURL)
        app.delegate = delegate
        app.setActivationPolicy(.regular)
        app.run()
    }
}
SWIFT_EOF

echo "Compiling ${APP_NAME} using Sources/Barc/Chromium/*.swift..."
DEV_DIR="$(xcode-select -p 2>/dev/null || true)"
XCODE_SDK="${DEV_DIR}/Platforms/MacOSX.platform/Developer/SDKs/MacOSX.sdk"
SDK_ARGS=()
if [ -d "$XCODE_SDK" ]; then
  SDK_ARGS=(-sdk "$XCODE_SDK")
fi

rm -rf "$APP_BUNDLE"
mkdir -p "${APP_BUNDLE}/Contents/MacOS" "${APP_BUNDLE}/Contents/Frameworks" "${APP_BUNDLE}/Contents/Resources"

xcrun swiftc \
  "${SDK_ARGS[@]}" \
  -target arm64-apple-macosx14.0 \
  -parse-as-library \
  -swift-version 6 \
  -O \
  -framework AppKit \
  -framework Foundation \
  -framework CoreGraphics \
  "${REPO_ROOT}/Sources/Barc/Chromium/ChromiumApplication.swift" \
  "${REPO_ROOT}/Sources/Barc/Chromium/ChromiumBridgeLoader.swift" \
  "${REPO_ROOT}/Sources/Barc/Chromium/ChromiumNativeRuntime.swift" \
  "${REPO_ROOT}/Sources/Barc/Chromium/ChromiumTabView.swift" \
  "${HARNESS_DIR}/src/HarnessMain.swift" \
  -o "${APP_BUNDLE}/Contents/MacOS/${APP_NAME}"

printf 'APPL????' > "${APP_BUNDLE}/Contents/PkgInfo"
cat > "${APP_BUNDLE}/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleDevelopmentRegion</key>
	<string>en</string>
	<key>CFBundleDisplayName</key>
	<string>${APP_NAME}</string>
	<key>CFBundleExecutable</key>
	<string>${APP_NAME}</string>
	<key>CFBundleIdentifier</key>
	<string>io.github.mcgri.Barc.chromium-harness</string>
	<key>CFBundleInfoDictionaryVersion</key>
	<string>6.0</string>
	<key>CFBundleName</key>
	<string>${APP_NAME}</string>
	<key>CFBundlePackageType</key>
	<string>APPL</string>
	<key>CFBundleShortVersionString</key>
	<string>1.0</string>
	<key>CFBundleVersion</key>
	<string>1</string>
	<key>LSMinimumSystemVersion</key>
	<string>14.0</string>
	<key>NSHighResolutionCapable</key>
	<true/>
	<key>NSAppTransportSecurity</key>
	<dict>
		<key>NSAllowsLocalNetworking</key>
		<true/>
	</dict>
</dict>
</plist>
EOF

"${SCRIPT_DIR}/bundle-chromium-native.sh" \
  --stage-dir "$STAGE_DIR" \
  --app "$APP_BUNDLE" \
  --app-name "$APP_NAME" \
  --bundle-id "io.github.mcgri.Barc.chromium-harness"

# Launch an ephemeral local HTTP fixture server on a random free loopback port.
PORT_FILE="${HARNESS_DIR}/server.port"
rm -f "$PORT_FILE"

python3 - "$PORT_FILE" <<'PY_EOF' &
import http.server, socketserver, sys, time

port_file = sys.argv[1]

PAGE1 = b"""<!doctype html>
<html>
<head>
<meta charset="utf-8">
<title>Barc Native CEF Page 1</title>
<style>
  body { margin: 0; height: 3200px; font-family: system-ui; background: #fff; }
  #anim { width: 40px; height: 40px; background: #0a84ff; transition: transform 16ms linear; }
</style>
</head>
<body>
  <h1 id="heading">Native CEF Page 1</h1>
  <div id="anim"></div>
  <input id="kb" type="text" value="" />
  <p><a id="next-link" href="/page2">Go to Page 2</a></p>
  <script>
    let frames = 0;
    const box = document.getElementById('anim');
    function tick() {
      frames++;
      box.style.transform = 'translateX(' + (frames % 120) + 'px)';
      if (frames === 12) {
        console.log('ANIM_OK:' + frames);
      }
      if (frames < 600) requestAnimationFrame(tick);
    }
    requestAnimationFrame(tick);
  </script>
</body>
</html>
"""

PAGE2 = b"""<!doctype html>
<html>
<head><meta charset="utf-8"><title>Barc Native CEF Page 2</title></head>
<body style="margin:24px;font-family:system-ui;">
  <h1>Native CEF Page 2</h1>
  <p><a id="blank-link" href="/page3" target="_blank" style="display:inline-block;padding:12px 20px;background:#0a84ff;color:#fff;">Open Page 3 in new tab</a></p>
</body>
</html>
"""

PAGE3 = b"""<!doctype html>
<html>
<head><meta charset="utf-8"><title>Barc Native CEF Page 3</title></head>
<body>
  <h1>Native CEF Page 3</h1>
</body>
</html>
"""

class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, fmt, *args):
        pass
    def do_GET(self):
        if self.path == "/page1":
            body = PAGE1
        elif self.path == "/page2":
            body = PAGE2
        elif self.path == "/page3":
            body = PAGE3
        elif self.path == "/slow":
            time.sleep(5.0)
            body = b"<html><title>Slow</title><body>Slow done</body></html>"
        else:
            body = PAGE1
        self.send_response(200)
        self.send_header("Content-Type", "text/html; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        try:
            self.wfile.write(body)
        except BrokenPipeError:
            pass

class ReusableServer(socketserver.ThreadingTCPServer):
    allow_reuse_address = True

with ReusableServer(("127.0.0.1", 0), Handler) as httpd:
    port = httpd.server_address[1]
    with open(port_file, "w") as f:
        f.write(str(port))
    httpd.serve_forever()
PY_EOF
SERVER_PID=$!
trap 'kill "$SERVER_PID" 2>/dev/null || true' EXIT

for _ in $(seq 1 50); do
  [ -s "$PORT_FILE" ] && break
  sleep 0.1
done
PORT="$(cat "$PORT_FILE")"
echo "Fixture HTTP server listening on http://127.0.0.1:${PORT}"

echo "Launching ${APP_BUNDLE}..."
"${APP_BUNDLE}/Contents/MacOS/${APP_NAME}" "http://127.0.0.1:${PORT}"
RC=$?

# Verify no stray helper processes remain after shutdown.
sleep 0.5
STRAY="$(pgrep -f "${APP_NAME} Helper" || true)"
if [ -n "$STRAY" ]; then
  echo "error: stray helper processes remained after shutdown: $STRAY" >&2
  exit 1
fi

echo "ALL LIVE NATIVE CHROMIUM CEF HARNESS CHECKS PASSED (exit=$RC, zero stray helpers)"
exit "$RC"
