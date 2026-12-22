import AppKit

/// Caches configured SF Symbol `NSImage` instances so repeated sidebar rows,
/// buttons, and split controls share one `NSSymbolImageRep` / CoreSVG tree per
/// symbol style instead of allocating hundreds of duplicate vector reps.
@MainActor
enum SymbolImageCache {
    private struct Key: Hashable {
        let name: String
        let pointSize: Int // tenths of a point, or -1 for default
        let weightRaw: CGFloat
    }

    private static var cache: [Key: NSImage] = [:]

    static func image(
        named name: String,
        accessibilityDescription: String? = nil,
        pointSize: CGFloat? = nil,
        weight: NSFont.Weight = .regular
    ) -> NSImage? {
        let key = Key(
            name: name,
            pointSize: pointSize.map { Int(($0 * 10).rounded()) } ?? -1,
            weightRaw: weight.rawValue
        )
        if let existing = cache[key] { return existing }
        guard let base = NSImage(systemSymbolName: name, accessibilityDescription: accessibilityDescription) else {
            return nil
        }
        let resolved: NSImage
        if let pointSize {
            resolved = base.withSymbolConfiguration(.init(pointSize: pointSize, weight: weight)) ?? base
        } else {
            resolved = base
        }
        cache[key] = resolved
        return resolved
    }
}
