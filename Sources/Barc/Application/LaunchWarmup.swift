import AppKit
import CoreText
import Metal

/// Starts the slow, one-off parts of launch while the main thread restores the
/// session and builds the window, so they are ready, or nearly, when wanted.
///
/// Everything here happens anyway during the first second. Only where it runs
/// changes: WebKit's processes boot on their own, and the two system loads
/// below move off the main thread. Losing any of it costs time, never function.
enum LaunchWarmup {
    @MainActor
    static func start() {
        // A content process and the GPU process, booting from the first moment.
        JavaScriptMemoryTuning.warm()
        // The Metal driver, which AppKit loads for the window's first layer.
        DispatchQueue.global(qos: .userInitiated).async { _ = MTLCreateSystemDefaultDevice() }
        // The emoji font, whose first glyph is most of the cost of drawing the
        // sidebar's row of spaces.
        DispatchQueue.global(qos: .userInitiated).async { drawEmoji() }
    }

    /// Core Text and Core Graphics only: both are safe away from the main thread.
    @discardableResult
    static func drawEmoji() -> Bool {
        guard let context = CGContext(data: nil, width: 36, height: 36, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
        let font = CTFontCreateUIFontForLanguage(.system, 12, nil) as Any
        let text = NSAttributedString(string: "\u{1F600}", attributes: [NSAttributedString.Key(kCTFontAttributeName as String): font])
        context.scaleBy(x: 2, y: 2)
        CTLineDraw(CTLineCreateWithAttributedString(text), context)
        return true
    }
}
