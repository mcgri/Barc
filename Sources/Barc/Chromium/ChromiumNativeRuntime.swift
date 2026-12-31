import AppKit
import Foundation

/// Owns the lazily initialized native CEF runtime for interactive Chromium tabs.
///
/// Nothing is loaded or initialized during standard WebKit browsing or `--headless`
/// CLI invocations. On first `ChromiumTabView` navigation, the Objective-C++ bridge
/// (`libbarc_chromium_bridge.dylib`) is dynamically loaded via `dlopen`, CEF is
/// initialized with macOS sandbox enabled and an ephemeral per-process root cache
/// directory, and each tab receives its own isolated in-memory `CefRequestContext`.
@MainActor
final class ChromiumNativeRuntime {
    static let shared = ChromiumNativeRuntime()

    private let artifactResolver: () -> ChromiumNativeArtifacts?
    private var bridge: ChromiumBridgeLibrary?
    private var ephemeralRootCacheURL: URL?
    private var activeViews: [ObjectIdentifier: WeakTabViewBox] = [:]
    private(set) var lastInitializationError: String?

    private final class WeakTabViewBox {
        weak var view: ChromiumTabView?
        init(_ view: ChromiumTabView) { self.view = view }
    }

    init(artifactResolver: @escaping () -> ChromiumNativeArtifacts? = { ChromiumBridgeLibrary.resolveArtifacts() }) {
        self.artifactResolver = artifactResolver
    }

    /// True when the native CEF bridge dylib, framework, and helper bundles are staged/bundled.
    /// Does not load or initialize CEF.
    var isAvailable: Bool {
        artifactResolver() != nil
    }

    var isInitialized: Bool {
        bridge?.isInitialized() == 1
    }

    var activeBrowserCount: Int {
        Int(bridge?.activeBrowserCount() ?? 0)
    }

    var registeredTabViewCount: Int {
        pruneTabViews()
        return activeViews.count
    }

    func register(_ view: ChromiumTabView) {
        activeViews[ObjectIdentifier(view)] = WeakTabViewBox(view)
    }

    func unregister(_ view: ChromiumTabView) {
        activeViews[ObjectIdentifier(view)] = nil
    }

    /// Lazily loads `libbarc_chromium_bridge.dylib` and initializes CEF once per process.
    func ensureInitialized() throws -> ChromiumBridgeLibrary {
        if let bridge, bridge.isInitialized() == 1 {
            return bridge
        }

        guard let artifacts = artifactResolver() else {
            lastInitializationError = ChromiumBridgeError.artifactsUnavailable.localizedDescription
            throw ChromiumBridgeError.artifactsUnavailable
        }

        let loadedBridge: ChromiumBridgeLibrary
        if let existing = bridge {
            loadedBridge = existing
        } else {
            do {
                loadedBridge = try ChromiumBridgeLibrary(libraryURL: artifacts.bridgeLibraryURL)
                bridge = loadedBridge
            } catch {
                lastInitializationError = error.localizedDescription
                throw error
            }
        }

        let cacheURL = try makeEphemeralRootCacheDirectory()
        ephemeralRootCacheURL = cacheURL

        var errorBuffer = [CChar](repeating: 0, count: 1024)
        let ok: Int32 = withOptionalCString(artifacts.frameworkDirectoryURL.path) { fwPtr in
            withOptionalCString(artifacts.mainBundleURL?.path) { bundlePtr in
                withOptionalCString(artifacts.explicitSubprocessPath?.path) { subprocPtr in
                    withOptionalCString(cacheURL.path) { cachePtr in
                        var config = BarcCefInitConfigC(
                            structSize: UInt32(MemoryLayout<BarcCefInitConfigC>.stride),
                            frameworkDirPath: fwPtr,
                            mainBundlePath: bundlePtr,
                            browserSubprocessPath: subprocPtr,
                            rootCachePath: cachePtr,
                            locale: nil,
                            userAgent: nil
                        )
                        return withUnsafePointer(to: &config) { cfgPtr in
                            loadedBridge.initialize(UnsafeRawPointer(cfgPtr), &errorBuffer, errorBuffer.count)
                        }
                    }
                }
            }
        }

        guard ok != 0 else {
            let nulIdx = errorBuffer.firstIndex(of: 0) ?? errorBuffer.endIndex
            let reason = String(
                decoding: errorBuffer[..<nulIdx].map { UInt8(bitPattern: $0) },
                as: UTF8.self
            )
            try? FileManager.default.removeItem(at: cacheURL)
            ephemeralRootCacheURL = nil
            lastInitializationError = reason.isEmpty ? "Unknown CEF initialization error" : reason
            throw ChromiumBridgeError.initializeFailed(lastInitializationError ?? "Unknown error")
        }

        lastInitializationError = nil
        return loadedBridge
    }

    /// Pumps one iteration of CEF's external message loop. Useful for deterministic
    /// test assertions and shutdown draining.
    func pumpMessageLoopOnce() {
        bridge?.doMessageLoopWork()
    }

    /// Cleanly closes any open `ChromiumTabView` instances, shuts down CEF,
    /// and removes the isolated ephemeral temp directory.
    ///
    /// Parent integration hook: call from `AppDelegate.applicationWillTerminate(_:)`.
    /// Safe no-op if CEF was never initialized.
    func shutdown() {
        pruneTabViews()
        let views = activeViews.values.compactMap(\.view)
        activeViews.removeAll()
        for view in views {
            view.close()
        }

        if let bridge, bridge.isInitialized() == 1 {
            bridge.shutdown()
        }

        if let cacheURL = ephemeralRootCacheURL {
            ephemeralRootCacheURL = nil
            try? FileManager.default.removeItem(at: cacheURL)
        }
    }

    private func pruneTabViews() {
        activeViews = activeViews.filter { $0.value.view != nil }
    }

    private func makeEphemeralRootCacheDirectory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("Barc-CEF-\(ProcessInfo.processInfo.processIdentifier)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: dir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        return dir
    }

    private func withOptionalCString<R>(_ string: String?, _ body: (UnsafePointer<CChar>?) -> R) -> R {
        guard let string, !string.isEmpty else {
            return body(nil)
        }
        return string.withCString { body($0) }
    }
}
