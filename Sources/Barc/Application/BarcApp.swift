// Modified for Barc: application identity, branding and fork configuration, 2026-10-23.
import AppKit

/// Process entry point.
///
/// The app is built with SwiftPM rather than an Xcode project, so there is no
/// MainMenu.nib and no `NSPrincipalClass` bootstrap. Everything the nib would
/// normally do -- creating the shared application, installing the main menu and
/// opening the first window -- is done explicitly here and in `AppDelegate`.
@main
enum BarcApp {
    static func main() {
        if CommandLine.arguments.dropFirst().first == "--headless" {
            let headlessArgs = Array(CommandLine.arguments.dropFirst(2))
            // Fast path: metadata commands (`--help`, `--schema`, `spaces`, `list`)
            // need neither AppKit nor WindowServer, cutting startup from ~120ms to ~15ms.
            if let code = HeadlessSession.runImmediateIfApplicable(headlessArgs) {
                exit(code)
            }
            let app = NSApplication.shared
            app.setActivationPolicy(.prohibited)
            Task { @MainActor in
                exit(await HeadlessSession.run(headlessArgs))
            }
            app.run()
            return
        }
        let app = ChromiumEngine.nativeAvailable ? ChromiumApplication.shared : NSApplication.shared
        LaunchWarmup.start()
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.regular)
        app.run()
    }
}
