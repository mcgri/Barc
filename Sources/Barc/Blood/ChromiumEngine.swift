import Foundation

enum ChromiumEngine {
    static var available: Bool { nativeAvailable }

    /// True when native embedded Chromium (CEF) artifacts are bundled or configured
    /// via `BARC_CHROMIUM_NATIVE_DIR`. Does not load or initialize CEF.
    static var nativeAvailable: Bool {
        ChromiumBridgeLibrary.resolveArtifacts() != nil
    }

    /// Shuts down the native CEF runtime cleanly on application termination.
    /// Safe no-op if native Chromium was never initialized.
    @MainActor
    static func shutdownNative() {
        ChromiumNativeRuntime.shared.shutdown()
    }
}

extension Tab {
    func toggleChromiumEngine() {
        if usesChromiumEngine {
            switchToWebKitEngine()
        } else if ChromiumEngine.available {
            let view = ChromiumTabView()
            view.allowsNavigation = { BloodURLPolicy.validate($0).isAllowed }
            installChromiumView(view)
        }
    }
}
