// Modified for Barc: application identity, branding and fork configuration, 2026-10-23.
import AppKit
import WebKit

/// Creates web views, and owns one `WKWebsiteDataStore` per space identity.
///
/// `WKProcessPool` plays no part in identity: Apple deprecated it in macOS 12
/// and it no longer affects process sharing. The one Barc makes exists only so
/// `JavaScriptMemoryTuning` can carry its options safely.
/// Data-store identity controls website-data sharing and isolation. WebKit
/// decides how many content processes to use; there is no fixed PID per profile.
/// Stores stay cached across hibernation, including session-only cookies and
/// private sessions, so unloading pages never replaces a profile's identity.
@MainActor
final class WebEnvironment {
    static let shared = WebEnvironment()

    enum Purpose: String {
        case page = "Page", preview = "Preview", panel = "Side panel"
        case floating = "Floating window", littleWindow = "Small window", application = "Web app"
    }

    private final class IdentityBox: NSObject {
        let identity: Space.Identity?
        var purpose: Purpose
        var retired = false
        var lastHost: String?
        init(_ identity: Space.Identity?, purpose: Purpose) { self.identity = identity; self.purpose = purpose }
    }
    private let views = NSMapTable<WKWebView, IdentityBox>.weakToStrongObjects()

    /// Includes panels, popups and installed web apps, without retaining them.
    var liveWebViews: [WKWebView] { views.keyEnumerator().allObjects.compactMap { $0 as? WKWebView } }

    func setPurpose(_ purpose: Purpose, for view: WKWebView) { views.object(forKey: view)?.purpose = purpose }

    func markRetired(_ retired: Bool, view: WKWebView) {
        guard let entry = views.object(forKey: view) else { return }
        entry.retired = retired
        if let host = view.url?.host { entry.lastHost = host }
    }

    /// Resource attribution contains a domain and surface, never page titles,
    /// address paths, queries, form values or references that retain the view.
    func resourceDescription(for view: WKWebView) -> String {
        let entry = views.object(forKey: view)
        let website = view.url?.host ?? entry?.lastHost ?? "Local page"
        let state = entry?.retired == true ? "closed"
            : (view.window?.isVisible == true && !view.isHiddenOrHasHiddenAncestor ? "visible" : "hidden")
        return "\(entry?.purpose.rawValue ?? "Page") · \(website) · \(state)"
    }
    var visibleIdentities: Set<Space.Identity> {
        Set(liveWebViews.compactMap { view in
            guard view.window?.isVisible == true, view.window?.isMiniaturized != true,
                  !view.isHiddenOrHasHiddenAncestor else { return nil }
            return views.object(forKey: view)?.identity
        })
    }

    private var stores: [Space.Identity: WKWebsiteDataStore] = [:]

    private init() {
        NetworkConfigManager.shared.allStoresProvider = { [weak self] in
            Array(self?.stores.map { ($0.key, $0.value) } ?? [])
        }
        RAMCacheManager.shared.storesProvider = { [weak self] in
            Array(self?.stores.map { ($0.key, $0.value) } ?? [])
        }
    }

    /// Capability-checked diagnostic SPI; absence remains an unknown reading.
    var networkProcessIdentifiers: Set<pid_t> {
        let selector = Selector(("_networkProcessIdentifier"))
        return Set(stores.values.compactMap { store in
            guard store.responds(to: selector), let pid = store.value(forKey: "_networkProcessIdentifier") as? pid_t, pid > 0 else { return nil }
            return pid
        })
    }

    func dataStore(for identity: Space.Identity) -> WKWebsiteDataStore {
        if let existing = stores[identity] { return existing }

        let store: WKWebsiteDataStore = switch identity {
        case .standard: .default()
        case .isolated(let identifier): WKWebsiteDataStore(forIdentifier: identifier)
        case .ephemeral: .nonPersistent()
        }
        stores[identity] = store
        NetworkConfigManager.shared.apply(to: store, spaceIdentity: identity)
        if RAMCacheManager.shared.isRAMOnly {
            store.removeData(ofTypes: [WKWebsiteDataTypeDiskCache], modifiedSince: .distantPast) { }
        }
        return store
    }

    /// Boots WebKit's network process with the store the first page will use.
    /// Asking for its identifier is what starts it.
    func warmNetworkProcess(for identity: Space.Identity) {
        let store = dataStore(for: identity)
        guard store.responds(to: Selector(("_networkProcessIdentifier"))) else { return }
        _ = store.value(forKey: "_networkProcessIdentifier")
    }

    func identity(for store: WKWebsiteDataStore) -> Space.Identity? {
        stores.first(where: { $0.value === store })?.key
    }

    /// Drops the cached store so WebKit can release it. Required before the
    /// on-disk data can be removed: `remove(forIdentifier:)` fails while a store
    /// is still in use.
    func releaseDataStore(for identity: Space.Identity) {
        stores[identity] = nil
    }

    /// Erases a space's website data.
    ///
    /// An isolated store is removed from disk. The standard store is WebKit's
    /// default one and cannot be removed, so it is emptied instead. An
    /// ephemeral store held nothing on disk to begin with.
    ///
    /// WebKit refuses with "Data store is in use (by network process)" while any
    /// reference to the store is still alive, and measurement shows retrying
    /// does not help until the last one is released — but that the very next
    /// attempt succeeds once it is. So this retries a few times to cover the
    /// gap between releasing our reference and the deallocation landing.
    static func removeStoredData(for identity: Space.Identity) async {
        Tab.resetBloodContinuity(for: [identity])
        switch identity {
        case .ephemeral:
            return
        case .standard:
            let everything = WKWebsiteDataStore.allWebsiteDataTypes()
            await WKWebsiteDataStore.default().removeData(ofTypes: everything, modifiedSince: .distantPast)
        case .isolated(let identifier):
            await removeIsolatedStore(identifier)
        }
    }

    private static func removeIsolatedStore(_ identifier: UUID) async {
        for attempt in 1...5 {
            do {
                try await WKWebsiteDataStore.remove(forIdentifier: identifier)
                return
            } catch {
                if attempt == 5 {
                    NSLog("Barc: could not delete space data for \(identifier): \(error.localizedDescription)")
                    return
                }
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
    }

    /// Each space's default fonts, by identity, so a configuration made for
    /// a space starts with them. Set by the session as spaces are made,
    /// restored and edited.
    private var fonts: [Space.Identity: WebFonts] = [:]

    func setFonts(_ fonts: WebFonts, for identity: Space.Identity) {
        self.fonts[identity] = fonts
    }

    func fonts(for identity: Space.Identity) -> WebFonts {
        fonts[identity] ?? .webKitDefaults
    }

    func makeConfiguration(for identity: Space.Identity) -> WKWebViewConfiguration {
        let configuration = WKWebViewConfiguration()
        JavaScriptMemoryTuning.installProcessPool(in: configuration)
        configuration.websiteDataStore = dataStore(for: identity)
        configuration.suppressesIncrementalRendering = false
        configuration.applicationNameForUserAgent = BrowserUserAgent.applicationName

        // The Browsing pane's per-web-view preferences.
        let settings = Settings.shared
        configuration.upgradeKnownHostsToHTTPS = settings.upgradesToHTTPS
        configuration.preferences.minimumFontSize = settings.effectiveMinimumFontSize
        configuration.preferences.tabFocusesLinks = settings.tabFocusesLinks

        // Match the affordances users expect from a real browser.
        configuration.preferences.isElementFullscreenEnabled = true
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        configuration.defaultWebpagePreferences.allowsContentJavaScript = true
        // WebKit's own fingerprinting protection, where this WebKit has it.
        // Every page made here starts with the global choice; a tab's pages
        // get their site's choice on each navigation (`Tab`).
        NativeFingerprintingProtection.set(settings.antiFingerprintingEnabled, in: configuration.defaultWebpagePreferences)
        if !settings.minimalRAMMode || settings.showDevelopMenu {
            configuration.preferences.setValue(true, forKey: "developerExtrasEnabled")
        }
        Self.disableUnstableWebKitFeatures(in: configuration.preferences)
        JavaScriptMemoryTuning.apply(to: configuration)

        // Attach SitePolicy first while `userContentController.userScripts` is
        // empty so the policy script lands at index 0 with zero
        // `removeAllUserScripts()` thrashing across the remaining coordinators.
        SitePolicy.shared.attach(configuration.userContentController)

        PageHibernationGuard.shared.attach(configuration.userContentController)

        // Glance records the link under the pointer on mousedown, in a content
        // world the page cannot reach.
        GlanceLinkMonitor.shared.install(in: configuration)
        ContextMenuManager.shared.install(in: configuration)

        // The chosen filter lists, applied inside WebKit.
        ContentBlocker.shared.attach(configuration.userContentController, identity: identity)
        // Automatic cookie banner rejection for common CMPs.
        CookieConsentAutoReject.shared.attach(configuration.userContentController)
        // Interactive element picker and zapper message handler.
        ElementPickerCoordinator.shared.attach(configuration.userContentController)
        // JSON documents, made readable.
        JSONFormatting.shared.attach(configuration.userContentController)
        // Save and fill logins from the macOS Keychain.
        PasswordAutofill.shared.attach(configuration.userContentController)
        FormAutofill.shared.attach(configuration.userContentController)
        // Site Boosts (custom CSS, JS, and Universal Dark Mode).
        BoostCoordinator.shared.attach(configuration.userContentController)
        // Link hints and Vim-style keyboard navigation.
        LinkHintsCoordinator.shared.attach(configuration.userContentController)
        VimNavigationCoordinator.shared.attach(configuration.userContentController)
        // Reader Mode, Speech, and Reading List.
        ReaderModeController.shared.attach(configuration.userContentController)
        // The space's default fonts.
        WebFontStyling.install(fonts(for: identity), in: configuration.userContentController)

        // Extensions' content scripts reach every page made here. Skip touching
        // WebKit's extension controller when no extensions are installed.
        if #available(macOS 15.4, *), !ExtensionManager.shared.records.isEmpty {
            configuration.webExtensionController = ExtensionManager.shared.controller
            if ExtensionManager.isLogging {
                NSLog("barc.extension: configuration made with controller, %d contexts loaded",
                      ExtensionManager.shared.controller.extensionContexts.count)
            }
        }

        return configuration
    }

    func makeWebView(frame: NSRect = .zero, identity: Space.Identity, purpose: Purpose = .page) -> WKWebView {
        makeWebView(frame: frame, configuration: makeConfiguration(for: identity), purpose: purpose)
    }

    /// Wraps a configuration WebKit handed us (the `window.open` path), so those
    /// web views get the same affordances as ones we create ourselves.
    func makeWebView(frame: NSRect = .zero, configuration: WKWebViewConfiguration, purpose: Purpose = .page) -> WKWebView {
        // Subclassed only to add "Open Link in Glance" to the page's context
        // menu: WebKit exposes no delegate hook for it on macOS.
        if configuration.applicationNameForUserAgent == nil {
            configuration.applicationNameForUserAgent = BrowserUserAgent.applicationName
        }
        PageHibernationGuard.shared.attach(configuration.userContentController)
        Self.disableUnstableWebKitFeatures(in: configuration.preferences)
        JavaScriptMemoryTuning.apply(to: configuration)
        let webView = GlanceWebView(frame: frame, configuration: configuration)
        views.setObject(IdentityBox(identity(for: configuration.websiteDataStore), purpose: purpose), forKey:webView)
        webView.allowsBackForwardNavigationGestures = true
        webView.allowsMagnification = true
        if #available(macOS 13.3, *) {
            webView.isInspectable = !Settings.shared.minimalRAMMode || Settings.shared.showDevelopMenu
        }
        return webView
    }

    /// Cached `_WKFeature` instances to disable for stability on custom WebKit
    /// builds (e.g., `GridFormattingContextIntegrationEnabled` hits a destructor
    /// `EXC_BREAKPOINT` in `LayoutIntegration::GridLayout::~GridLayout()` on
    /// dynamic CSS Grid SPAs like ChatGPT; disabling it falls back cleanly to
    /// WebKit's mature `RenderGrid` implementation).
    private static let unstableFeatureKeys: Set<String> = [
        "GridFormattingContextIntegrationEnabled"
    ]
    private static let unstableFeatures: [AnyObject] = {
        let featuresSel = Selector(("_features"))
        let cls: AnyObject = WKPreferences.self
        guard cls.responds(to: featuresSel),
              let raw = cls.perform(featuresSel)?.takeUnretainedValue() as? [AnyObject] else {
            return []
        }
        return raw.filter { feature in
            guard let key = (feature as? NSObject)?.value(forKey: "key") as? String else { return false }
            return unstableFeatureKeys.contains(key)
        }
    }()

    static func disableUnstableWebKitFeatures(in preferences: WKPreferences) {
        let setEnabledSel = Selector(("_setEnabled:forFeature:"))
        guard !unstableFeatures.isEmpty,
              preferences.responds(to: setEnabledSel),
              let imp = class_getMethodImplementation(type(of: preferences), setEnabledSel) else {
            return
        }
        typealias SetFeatureFn = @convention(c) (AnyObject, Selector, ObjCBool, AnyObject) -> Void
        let fn = unsafeBitCast(imp, to: SetFeatureFn.self)
        for feature in unstableFeatures {
            fn(preferences, setEnabledSel, ObjCBool(false), feature)
        }
    }
}
