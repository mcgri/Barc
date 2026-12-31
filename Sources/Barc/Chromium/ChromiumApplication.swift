import AppKit

/// `NSApplication` subclass implementing Chromium/CEF's macOS `CefAppProtocol`
/// (`CrAppProtocol` / `CrAppControlProtocol`) contract.
///
/// Overhead when CEF is never loaded is a single integer increment/decrement
/// around `super.sendEvent(_:)`.
@MainActor
final class ChromiumApplication: NSApplication {
    private var handlingSendEventDepth = 0

    @objc(isHandlingSendEvent)
    func isHandlingSendEvent() -> Bool {
        handlingSendEventDepth > 0
    }

    @objc(setHandlingSendEvent:)
    func setHandlingSendEvent(_ handlingSendEvent: Bool) {
        if handlingSendEvent {
            handlingSendEventDepth += 1
        } else {
            handlingSendEventDepth = max(0, handlingSendEventDepth - 1)
        }
    }

    override func sendEvent(_ event: NSEvent) {
        handlingSendEventDepth += 1
        defer { handlingSendEventDepth = max(0, handlingSendEventDepth - 1) }
        super.sendEvent(event)
    }
}
