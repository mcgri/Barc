import AppKit

/// The desktop tab's native page view owns input, rendering and browser lifetime.
/// This contract deliberately has no frame or screenshot callback.
@MainActor
protocol WindowEngineView: NSView {
    var onReturnToWebKit: (() -> Void)? { get set }
    var onStateChange: ((URL?, String?, Bool, Bool, Bool) -> Void)? { get set }
    func navigate(to url: URL)
    func goBack()
    func goForward()
    func reload()
    func stopLoading()
    func close()
}

extension ChromiumTabView: WindowEngineView {}
