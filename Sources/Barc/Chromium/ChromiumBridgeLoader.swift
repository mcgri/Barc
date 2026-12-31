import Darwin
import Foundation

// MARK: - C ABI Mirrors (Tools/chromium-native/include/BarcChromiumBridge.h)

struct BarcCefInitConfigC {
    var structSize: UInt32
    var frameworkDirPath: UnsafePointer<CChar>?
    var mainBundlePath: UnsafePointer<CChar>?
    var browserSubprocessPath: UnsafePointer<CChar>?
    var rootCachePath: UnsafePointer<CChar>?
    var locale: UnsafePointer<CChar>?
    var userAgent: UnsafePointer<CChar>?
}

struct BarcCefBrowserCallbacksC {
    var structSize: UInt32
    var onStateChange: (@convention(c) (
        UnsafeMutableRawPointer?,
        UnsafePointer<CChar>?,
        UnsafePointer<CChar>?,
        Int32,
        Int32,
        Int32
    ) -> Void)?
    var onLoadError: (@convention(c) (
        UnsafeMutableRawPointer?,
        Int32,
        UnsafePointer<CChar>?,
        UnsafePointer<CChar>?
    ) -> Void)?
    var onCreated: (@convention(c) (
        UnsafeMutableRawPointer?,
        UnsafeMutableRawPointer?
    ) -> Void)?
    var onClosed: (@convention(c) (
        UnsafeMutableRawPointer?
    ) -> Void)?
    var onOpenURL: (@convention(c) (
        UnsafeMutableRawPointer?,
        UnsafePointer<CChar>?
    ) -> Void)?
    var onConsoleMessage: (@convention(c) (
        UnsafeMutableRawPointer?,
        Int32,
        UnsafePointer<CChar>?
    ) -> Void)?
    var allowNavigation: (@convention(c) (UnsafeMutableRawPointer?, UnsafePointer<CChar>?) -> Int32)?
}

// MARK: - Resolved Bundle / Staging Artifacts

struct ChromiumNativeArtifacts: Equatable, Sendable {
    let bridgeLibraryURL: URL
    let frameworkDirectoryURL: URL
    let mainBundleURL: URL?
    let helperExecutableURL: URL
    /// Non-nil only when helper lives outside standard `Contents/Frameworks/<App> Helper*.app`.
    let explicitSubprocessPath: URL?
}

enum ChromiumBridgeError: Error, LocalizedError {
    case unsupportedArchitecture
    case artifactsUnavailable
    case dlopenFailed(String)
    case missingSymbol(String)
    case incompatibleAPIVersion(expected: UInt32, actual: UInt32)
    case initializeFailed(String)

    var errorDescription: String? {
        switch self {
        case .unsupportedArchitecture:
            return "Native Chromium (CEF) currently requires Apple Silicon (arm64)."
        case .artifactsUnavailable:
            return "Native Chromium (CEF) framework, bridge dylib, or helper bundle is not installed."
        case .dlopenFailed(let detail):
            return "Failed to load libbarc_chromium_bridge.dylib: \(detail)"
        case .missingSymbol(let name):
            return "Missing required symbol in libbarc_chromium_bridge.dylib: \(name)"
        case .incompatibleAPIVersion(let expected, let actual):
            return "Incompatible Chromium bridge ABI version (expected \(expected), got \(actual))."
        case .initializeFailed(let detail):
            return "CEF initialization failed: \(detail)"
        }
    }
}

// MARK: - Dynamically Loaded C Bridge Function Table

final class ChromiumBridgeLibrary: @unchecked Sendable {
    static let expectedAPIVersion: UInt32 = 2
    static let bridgeLibraryName = "libbarc_chromium_bridge.dylib"
    static let frameworkDirectoryName = "Chromium Embedded Framework.framework"
    static let frameworkBinaryName = "Chromium Embedded Framework"
    static let nativeDirEnvironmentKey = "BARC_CHROMIUM_NATIVE_DIR"

    typealias ApiVersionFn = @convention(c) () -> UInt32
    typealias InitializeFn = @convention(c) (UnsafeRawPointer?, UnsafeMutablePointer<CChar>?, Int) -> Int32
    typealias IsInitializedFn = @convention(c) () -> Int32
    typealias DoWorkFn = @convention(c) () -> Void
    typealias ActiveBrowserCountFn = @convention(c) () -> Int32
    typealias ShutdownFn = @convention(c) () -> Void
    typealias BrowserCreateFn = @convention(c) (
        UnsafeMutableRawPointer?,
        Double,
        Double,
        UnsafePointer<CChar>?,
        UnsafeRawPointer?,
        UnsafeMutableRawPointer?
    ) -> UnsafeMutableRawPointer?
    typealias BrowserURLFn = @convention(c) (UnsafeMutableRawPointer?, UnsafePointer<CChar>?) -> Void
    typealias BrowserVoidFn = @convention(c) (UnsafeMutableRawPointer?) -> Void
    typealias BrowserResizeFn = @convention(c) (UnsafeMutableRawPointer?, Double, Double) -> Void
    typealias BrowserBoolFn = @convention(c) (UnsafeMutableRawPointer?, Int32) -> Void
    typealias BrowserGetViewFn = @convention(c) (UnsafeMutableRawPointer?) -> UnsafeMutableRawPointer?

    private let handle: UnsafeMutableRawPointer

    let apiVersion: ApiVersionFn
    let initialize: InitializeFn
    let isInitialized: IsInitializedFn
    let doMessageLoopWork: DoWorkFn
    let activeBrowserCount: ActiveBrowserCountFn
    let shutdown: ShutdownFn
    let browserCreate: BrowserCreateFn
    let browserNavigate: BrowserURLFn
    let browserGoBack: BrowserVoidFn
    let browserGoForward: BrowserVoidFn
    let browserReload: BrowserVoidFn
    let browserStopLoading: BrowserVoidFn
    let browserResize: BrowserResizeFn
    let browserSetVisible: BrowserBoolFn
    let browserSetFocus: BrowserBoolFn
    let browserGetNSView: BrowserGetViewFn
    let browserEvalJS: BrowserURLFn
    let browserClose: BrowserVoidFn
    let browserDestroyHandle: BrowserVoidFn

    static var isSupportedArchitecture: Bool {
        #if arch(arm64)
        return true
        #else
        return false
        #endif
    }

    /// Resolves the dynamically loaded bridge dylib, CEF framework, and helper bundle
    /// from either `BARC_CHROMIUM_NATIVE_DIR` or `bundle.privateFrameworksURL`.
    static func resolveArtifacts(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        bundle: Bundle = .main
    ) -> ChromiumNativeArtifacts? {
        guard isSupportedArchitecture else { return nil }
        let fm = FileManager.default

        func validFramework(in frameworksDir: URL) -> URL? {
            let fw = frameworksDir.appendingPathComponent(frameworkDirectoryName, isDirectory: true)
            let bin = fw.appendingPathComponent(frameworkBinaryName)
            let sandbox = fw.appendingPathComponent("Libraries/libcef_sandbox.dylib")
            guard fm.fileExists(atPath: bin.path), fm.fileExists(atPath: sandbox.path) else {
                return nil
            }
            return fw
        }

        func validBridge(in dir: URL) -> URL? {
            let dylib = dir.appendingPathComponent(bridgeLibraryName)
            return fm.fileExists(atPath: dylib.path) ? dylib : nil
        }

        func resolveHelper(in frameworksDir: URL, appName: String) -> (URL, Bool)? {
            let standardHelperName = "\(appName) Helper"
            let standardHelper = frameworksDir
                .appendingPathComponent("\(standardHelperName).app/Contents/MacOS/\(standardHelperName)")
            if fm.isExecutableFile(atPath: standardHelper.path) {
                return (standardHelper, true)
            }
            // Also check Barc Helper.app if executable name differs in a harness.
            let barcHelper = frameworksDir
                .appendingPathComponent("Barc Helper.app/Contents/MacOS/Barc Helper")
            if fm.isExecutableFile(atPath: barcHelper.path) {
                return (barcHelper, false)
            }
            return nil
        }

        // 1. Explicit environment override (accepts either a Frameworks directory or an .app bundle).
        if let rawOverride = environment[nativeDirEnvironmentKey], !rawOverride.isEmpty {
            let expanded = (rawOverride as NSString).expandingTildeInPath
            let overrideURL = URL(fileURLWithPath: expanded, isDirectory: true).resolvingSymlinksInPath()
            let candidateFrameworks: URL
            let mainBundle: URL?
            let appName: String

            if overrideURL.pathExtension == "app" {
                candidateFrameworks = overrideURL.appendingPathComponent("Contents/Frameworks", isDirectory: true)
                mainBundle = overrideURL
                appName = overrideURL.deletingPathExtension().lastPathComponent
            } else {
                candidateFrameworks = overrideURL
                mainBundle = nil
                appName = bundle.executableURL?.lastPathComponent ?? "Barc"
            }

            if let bridge = validBridge(in: candidateFrameworks),
               let framework = validFramework(in: candidateFrameworks),
               let (helper, matchesApp) = resolveHelper(in: candidateFrameworks, appName: appName) {
                return ChromiumNativeArtifacts(
                    bridgeLibraryURL: bridge,
                    frameworkDirectoryURL: framework,
                    mainBundleURL: mainBundle,
                    helperExecutableURL: helper,
                    explicitSubprocessPath: (mainBundle != nil && matchesApp) ? nil : helper
                )
            }
            return nil
        }

        // 2. Standard macOS bundle layout: <App>.app/Contents/Frameworks/
        guard let frameworksURL = bundle.privateFrameworksURL else { return nil }
        let appName = bundle.executableURL?.lastPathComponent
            ?? (bundle.infoDictionary?["CFBundleExecutable"] as? String)
            ?? "Barc"

        guard let bridge = validBridge(in: frameworksURL),
              let framework = validFramework(in: frameworksURL),
              let (helper, matchesApp) = resolveHelper(in: frameworksURL, appName: appName) else {
            return nil
        }

        return ChromiumNativeArtifacts(
            bridgeLibraryURL: bridge,
            frameworkDirectoryURL: framework,
            mainBundleURL: bundle.bundleURL,
            helperExecutableURL: helper,
            explicitSubprocessPath: matchesApp ? nil : helper
        )
    }

    init(libraryURL: URL) throws {
        guard Self.isSupportedArchitecture else {
            throw ChromiumBridgeError.unsupportedArchitecture
        }
        guard let opened = dlopen(libraryURL.path, RTLD_NOW | RTLD_LOCAL) else {
            let err = dlerror().map { String(cString: $0) } ?? "unknown dlopen error"
            throw ChromiumBridgeError.dlopenFailed(err)
        }
        self.handle = opened

        func load<T>(_ symbol: String, as type: T.Type) throws -> T {
            guard let raw = dlsym(opened, symbol) else {
                dlclose(opened)
                throw ChromiumBridgeError.missingSymbol(symbol)
            }
            return unsafeBitCast(raw, to: type)
        }

        self.apiVersion = try load("barc_cef_api_version", as: ApiVersionFn.self)
        let actualVersion = self.apiVersion()
        guard actualVersion == Self.expectedAPIVersion else {
            dlclose(opened)
            throw ChromiumBridgeError.incompatibleAPIVersion(
                expected: Self.expectedAPIVersion,
                actual: actualVersion
            )
        }

        self.initialize = try load("barc_cef_initialize", as: InitializeFn.self)
        self.isInitialized = try load("barc_cef_is_initialized", as: IsInitializedFn.self)
        self.doMessageLoopWork = try load("barc_cef_do_message_loop_work", as: DoWorkFn.self)
        self.activeBrowserCount = try load("barc_cef_active_browser_count", as: ActiveBrowserCountFn.self)
        self.shutdown = try load("barc_cef_shutdown", as: ShutdownFn.self)
        self.browserCreate = try load("barc_cef_browser_create", as: BrowserCreateFn.self)
        self.browserNavigate = try load("barc_cef_browser_navigate", as: BrowserURLFn.self)
        self.browserGoBack = try load("barc_cef_browser_go_back", as: BrowserVoidFn.self)
        self.browserGoForward = try load("barc_cef_browser_go_forward", as: BrowserVoidFn.self)
        self.browserReload = try load("barc_cef_browser_reload", as: BrowserVoidFn.self)
        self.browserStopLoading = try load("barc_cef_browser_stop_loading", as: BrowserVoidFn.self)
        self.browserResize = try load("barc_cef_browser_resize", as: BrowserResizeFn.self)
        self.browserSetVisible = try load("barc_cef_browser_set_visible", as: BrowserBoolFn.self)
        self.browserSetFocus = try load("barc_cef_browser_set_focus", as: BrowserBoolFn.self)
        self.browserGetNSView = try load("barc_cef_browser_get_nsview", as: BrowserGetViewFn.self)
        self.browserEvalJS = try load("barc_cef_browser_eval_js", as: BrowserURLFn.self)
        self.browserClose = try load("barc_cef_browser_close", as: BrowserVoidFn.self)
        self.browserDestroyHandle = try load("barc_cef_browser_destroy_handle", as: BrowserVoidFn.self)
    }

    deinit {
        dlclose(handle)
    }
}
