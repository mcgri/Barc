import AppKit

/// A stable target beside the favicon, independent of the hover-only close button.
@MainActor
final class BloodTabButton: NSButton {
    static let available = BloodEngineAvailability.isAvailable
    private weak var tab: Tab?
    private let canSwitch: () -> Bool
    private lazy var slot = widthAnchor.constraint(equalToConstant: 0)

    init(enabled: @escaping () -> Bool = { Settings.shared.experimentalBloodEngineEnabled && BloodTabButton.available }) {
        self.canSwitch = enabled
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        isBordered = false
        imagePosition = .imageOnly
        title = ""
        bezelStyle = .accessoryBarAction
        symbolConfiguration = .init(pointSize: 12, weight: .medium)
        target = self
        action = #selector(toggleEngine)
        isHidden = true
        NSLayoutConstraint.activate([slot, heightAnchor.constraint(equalToConstant: 20)])
        NotificationCenter.default.addObserver(self, selector: #selector(refresh),
            name: .bloodEngineSettingDidChange, object: nil)
    }

    required init?(coder: NSCoder) { fatalError("Programmatic only") }

    func bind(_ tab: Tab) {
        self.tab = tab
        refresh()
    }

    @objc private func refresh() {
        let active = tab?.usesBloodEngine == true
        isHidden = tab == nil || (!active && !canSwitch())
        slot.constant = isHidden ? 0 : 21
        guard !isHidden else { return }
        let label = active ? "Blood is on. Return to WebKit" : "Switch to Blood (experimental)"
        image = NSImage(systemSymbolName: active ? "drop.fill" : "drop", accessibilityDescription: label)
        contentTintColor = active ? .systemRed : .secondaryLabelColor
        toolTip = active ? "Return to the original WebKit page" : "Try this page in Blood. WebKit sign-ins stay in WebKit."
        setAccessibilityLabel(label)
    }

    @objc private func toggleEngine() {
        guard let tab else { return }
        if tab.usesBloodEngine {
            tab.switchToWebKitEngine(preferOriginal: true)
        } else if canSwitch() {
            tab.switchToBloodEngine()
        }
        refresh()
    }
}
