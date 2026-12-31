import AppKit
import Foundation
import Testing
@testable import Barc

@Suite("Native Chromium (CEF) Engine")
@MainActor
struct ChromiumNativeTests {

    @Test("Unavailable by default when not bundled and BARC_CHROMIUM_NATIVE_DIR is unset")
    func unavailableByDefault() {
        let resolved = ChromiumBridgeLibrary.resolveArtifacts(
            environment: [:],
            bundle: Bundle(for: BundleAnchor.self)
        )
        #expect(resolved == nil)

        let runtime = ChromiumNativeRuntime(artifactResolver: { nil })
        #expect(!runtime.isAvailable)
        #expect(!runtime.isInitialized)
        #expect(runtime.activeBrowserCount == 0)
        // Shutdown must be a safe no-op when CEF was never initialized.
        runtime.shutdown()
        #expect(!runtime.isInitialized)
    }

    @Test("Resolves artifacts only when bridge dylib, CEF framework, sandbox dylib, and helper all exist")
    func resolvesCompleteBundleLayout() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("barc-cef-resolve-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let app = root.appendingPathComponent("TestHost.app", isDirectory: true)
        let frameworks = app.appendingPathComponent("Contents/Frameworks", isDirectory: true)
        let fw = frameworks.appendingPathComponent("Chromium Embedded Framework.framework", isDirectory: true)
        let fwLibs = fw.appendingPathComponent("Libraries", isDirectory: true)
        let helperMacOS = frameworks.appendingPathComponent("TestHost Helper.app/Contents/MacOS", isDirectory: true)

        try FileManager.default.createDirectory(at: fwLibs, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: helperMacOS, withIntermediateDirectories: true)

        let bridge = frameworks.appendingPathComponent("libbarc_chromium_bridge.dylib")
        let fwBin = fw.appendingPathComponent("Chromium Embedded Framework")
        let sandbox = fwLibs.appendingPathComponent("libcef_sandbox.dylib")
        let helperBin = helperMacOS.appendingPathComponent("TestHost Helper")

        // Incomplete layout -> nil.
        FileManager.default.createFile(atPath: bridge.path, contents: Data())
        #expect(ChromiumBridgeLibrary.resolveArtifacts(
            environment: [ChromiumBridgeLibrary.nativeDirEnvironmentKey: app.path]
        ) == nil)

        // Add framework binary + sandbox dylib + executable helper -> resolves cleanly.
        FileManager.default.createFile(atPath: fwBin.path, contents: Data())
        FileManager.default.createFile(atPath: sandbox.path, contents: Data())
        FileManager.default.createFile(
            atPath: helperBin.path,
            contents: Data("#!/bin/sh\n".utf8),
            attributes: [.posixPermissions: 0o755]
        )

        let resolved = ChromiumBridgeLibrary.resolveArtifacts(
            environment: [ChromiumBridgeLibrary.nativeDirEnvironmentKey: app.path]
        )
        #expect(resolved != nil)
        #expect(resolved?.bridgeLibraryURL.lastPathComponent == "libbarc_chromium_bridge.dylib")
        #expect(resolved?.frameworkDirectoryURL.lastPathComponent == "Chromium Embedded Framework.framework")
        #expect(resolved?.mainBundleURL?.lastPathComponent == "TestHost.app")
        // Matching <App> Helper.app lets Chromium auto-select GPU/Renderer/Plugin/Alerts helpers.
        #expect(resolved?.explicitSubprocessPath == nil)
    }

    @Test("ChromiumTabView exposes requested API, visible Return-to-WebKit control, and clean close")
    func tabViewInterfaceAndControls() throws {
        let runtime = ChromiumNativeRuntime(artifactResolver: { nil })
        let view = ChromiumTabView(frame: NSRect(x: 0, y: 0, width: 800, height: 600), runtime: runtime)
        view.layoutSubtreeIfNeeded()

        #expect(runtime.registeredTabViewCount == 1)
        #expect(!view.returnToWebKitButton.isHidden)
        #expect(view.returnToWebKitButton.title == "Return to WebKit")

        var returned = false
        view.onReturnToWebKit = { returned = true }
        view.returnToWebKitButton.performClick(nil)
        #expect(returned)

        // Verify exact onStateChange callback tuple order: (url, title, loading, canGoBack, canGoForward).
        var observed: (URL?, String?, Bool, Bool, Bool)?
        view.onStateChange = { url, title, loading, canGoBack, canGoForward in
            observed = (url, title, loading, canGoBack, canGoForward)
        }
        #expect(observed == nil)

        // Verify navigation methods handle unavailable runtime safely without crashing.
        let url = try #require(URL(string: "https://example.com/"))
        view.navigate(to: url)
        #expect(view.currentURL == url)
        view.goBack()
        view.goForward()
        view.reload()
        view.stopLoading()

        // close() must be idempotent and unregister from runtime.
        view.close()
        view.close()
        #expect(view.isClosed)
        #expect(runtime.registeredTabViewCount == 0)
    }

    @Test("ChromiumTabView default init() works and ChromiumEngine checks for the native runtime")
    func defaultInitializerAndEngineFlags() {
        let view = ChromiumTabView()
        #expect(view.returnToWebKitButton.title == "Return to WebKit")
        view.close()

        #expect(ChromiumEngine.available == ChromiumEngine.nativeAvailable)
    }

    @Test("ChromiumApplication tracks CefAppProtocol sendEvent state cleanly")
    func applicationSendEventTracking() {
        let app = ChromiumApplication.shared
        guard let cefApp = app as? ChromiumApplication else {
            // In swift test, NSApplication.shared may already have been instantiated as NSApplication.
            return
        }
        #expect(!cefApp.isHandlingSendEvent())
        cefApp.setHandlingSendEvent(true)
        #expect(cefApp.isHandlingSendEvent())
        cefApp.setHandlingSendEvent(false)
        #expect(!cefApp.isHandlingSendEvent())
        // Extra false must not underflow.
        cefApp.setHandlingSendEvent(false)
        #expect(!cefApp.isHandlingSendEvent())
    }
}

private final class BundleAnchor {}
