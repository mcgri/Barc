// Modified for Barc: retained page anchors and custom sidebar symbols, 2026-10-24.
// Modified for Barc: application identity, branding and fork configuration, 2026-10-23.
import AppKit
import Combine
import PDFKit
import WebKit

@MainActor
protocol TabDelegate: AnyObject {
    /// A page asked for a new window (`window.open`, `target="_blank"`).
    /// The returned web view is handed back to WebKit, so it must be created
    /// from the configuration WebKit supplied.
    func tab(_ tab: Tab, requestsNewTabWith configuration: WKWebViewConfiguration) -> Tab

    /// The page closed itself via `window.close()` (for example, an OAuth
    /// callback popup finishing sign-in).
    func tabDidRequestClose(_ tab: Tab)

    /// A page finished loading and should be written to history.
    func tab(_ tab: Tab, didVisit url: URL, title: String)

    /// The page recorded by `didVisit` has since reported its real title.
    /// Titles routinely arrive after `didFinish`, and a visit written at that
    /// moment carries the host as its title until this corrects it.
    func tab(_ tab: Tab, didRetitle url: URL, to title: String)

    /// A link was modifier-clicked (Option-Shift or Option-Command) to open in split view.
    func tab(_ tab: Tab, requestsOpenInSplit url: URL)

    /// A page finished loading and its plain-text content was extracted for local full-text search indexing.
    func tab(_ tab: Tab, didExtractContent content: String, for url: URL, title: String)
}

extension TabDelegate {
    func tabDidRequestClose(_ tab: Tab) {}
    func tab(_ tab: Tab, requestsOpenInSplit url: URL) {}
    func tab(_ tab: Tab, didExtractContent content: String, for url: URL, title: String) {}
}

/// One browsable page.
///
/// A tab owns its web view lazily: nothing is allocated until the tab is first
/// shown. `unload()` reverses that, capturing `interactionState` so the tab can
/// be restored later at the same scroll position with its back-forward list
/// intact. Phase 2 uses this for lazy creation and teardown; Phase 5 adds the
/// policy that decides when a background tab should be unloaded.
@MainActor
final class Tab: Identifiable {
    enum EngineMode: Equatable, Sendable {
        case webKit
        case blood
        case chromium
    }

    let id = UUID()

    weak var delegate: TabDelegate?

    /// Emitted whenever a displayed property changes, so views can refresh.
    let didChange = PassthroughSubject<Void, Never>()
    let transientDidChange = PassthroughSubject<Void, Never>()

    private(set) var url: URL
    private(set) var pageTitle: String?
    private(set) var importedSourceID: String?
    var sidebarPosition: Int?
    var restoredFavicon: PageFavicon?
    /// The tab that opened this one via `window.open`, kept in memory so
    /// closing a popup returns selection to its opener rather than an unrelated
    /// neighbour at the top of Today.
    var openerTabID: Tab.ID?

    /// The identity this tab's pages load under: its space's. Fixed, because
    /// WebKit binds a web view to its data store at creation and there is no
    /// way to swap it afterwards.
    let identity: Space.Identity
    /// Nothing this tab does is written to disk.
    var isPrivate: Bool { identity.isPrivate }

    /// A video from this tab is playing in a picture-in-picture window.
    /// Reported by the page; closing the tab would take it away.
    private(set) var isInPictureInPicture = false

    /// Whether any audio or video media is currently playing in this tab.
    private(set) var isPlayingMedia = false
    /// Whether audio is actively playing in this tab.
    private(set) var isPlayingAudio = false
    /// Whether a video element is actively playing in this tab.
    private(set) var hasPlayingVideo = false
    /// Whether audio output from this tab has been muted by the user.
    private(set) var isMuted = false
    /// Media title reported by page or MediaSession.
    private(set) var mediaTitle: String = ""
    /// Media artist/creator reported by page or MediaSession.
    private(set) var mediaArtist: String = ""
    /// Tracks if Picture-in-Picture was automatically activated on tab/space switch,
    /// so switching back automatically restores it to the page.
    var wasAutoPictureInPicture = false

    func setMediaState(isPlaying: Bool, hasAudio: Bool, hasVideo: Bool, isMuted: Bool, title: String, artist: String) {
        let changed = (isPlayingMedia != isPlaying) || (isPlayingAudio != hasAudio) || (hasPlayingVideo != hasVideo) || (self.isMuted != isMuted) || (mediaTitle != title) || (mediaArtist != artist)
        isPlayingMedia = isPlaying
        isPlayingAudio = hasAudio
        hasPlayingVideo = hasVideo
        self.isMuted = isMuted
        mediaTitle = title
        mediaArtist = artist
        if changed {
            NotificationCenter.default.post(name: .tabMediaStateDidChange, object: self)
        }
    }

    func setPictureInPicture(_ active: Bool) {
        let changed = isInPictureInPicture != active
        isInPictureInPicture = active
        applyMediaSuspension()
        if changed {
            NotificationCenter.default.post(name: .tabMediaStateDidChange, object: self)
        }
    }

    func requestPictureInPicture(autoTriggered: Bool = false) {
        if autoTriggered {
            wasAutoPictureInPicture = true
        }
        guard let webView = currentWebView else { return }
        let script = """
        (function() {
          if (window.__barcMedia && window.__barcMedia.requestPiP) {
            return window.__barcMedia.requestPiP();
          }
          var v = document.querySelector('video');
          if (v) {
            if (v.requestPictureInPicture) { v.requestPictureInPicture().catch(function(){}); return true; }
            if (v.webkitSetPresentationMode) { v.webkitSetPresentationMode('picture-in-picture'); return true; }
          }
          return false;
        })();
        """
        webView.evaluateJavaScript(script) { _, _ in }
    }

    func exitPictureInPicture() {
        wasAutoPictureInPicture = false
        guard let webView = currentWebView else { return }
        let script = """
        (function() {
          if (document.pictureInPictureElement && document.exitPictureInPicture) {
            document.exitPictureInPicture().catch(function(){});
          }
          var v = document.querySelector('video');
          if (v && v.webkitSetPresentationMode) {
            v.webkitSetPresentationMode('inline');
          }
        })();
        """
        webView.evaluateJavaScript(script) { _, _ in }
    }

    func toggleMute() {
        setMuted(!isMuted)
    }

    func setMuted(_ muted: Bool) {
        isMuted = muted
        NotificationCenter.default.post(name: .tabMediaStateDidChange, object: self)
        guard let webView = currentWebView else { return }
        let script = """
        (function() {
          if (window.__barcMedia && window.__barcMedia.setMuted) {
            window.__barcMedia.setMuted(\(muted ? "true" : "false"));
          } else {
            document.querySelectorAll('audio, video').forEach(function(el) { el.muted = \(muted ? "true" : "false"); });
          }
        })();
        """
        webView.evaluateJavaScript(script) { _, _ in }
    }

    func togglePlayPause() {
        guard let webView = currentWebView else { return }
        let script = """
        (function() {
          if (window.__barcMedia && window.__barcMedia.togglePlayPause) {
            window.__barcMedia.togglePlayPause();
          } else {
            var anyPlaying = false;
            document.querySelectorAll('audio, video').forEach(function(el) {
              if (!el.paused && !el.ended) { anyPlaying = true; el.pause(); }
            });
            if (!anyPlaying) {
              var first = document.querySelector('audio, video');
              if (first) { first.play().catch(function(){}); }
            }
          }
        })();
        """
        webView.evaluateJavaScript(script) { _, _ in }
    }

    /// Opens the Web Inspector developer tools for this tab.
    func showWebInspector() {
        guard !EnterprisePolicyManager.shared.isDeveloperToolsDisabled else {
            NSSound.beep()
            return
        }
        let wv = webView()
        if #available(macOS 13.3, *) {
            wv.isInspectable = true
        }
        if wv.responds(to: Selector(("_showInspector:"))) {
            wv.perform(Selector(("_showInspector:")), with: nil)
        } else if let inspector = (wv as AnyObject).value(forKey: "_inspector") as? AnyObject {
            if inspector.responds(to: Selector(("show"))) {
                _ = inspector.perform(Selector(("show")))
            }
        } else {
            NSApp.sendAction(Selector(("showWebInspector:")), to: wv, from: nil)
        }
    }

    /// Opens the JavaScript developer console for this tab.
    func showJavaScriptConsole() {
        guard !EnterprisePolicyManager.shared.isDeveloperToolsDisabled else {
            NSSound.beep()
            return
        }
        let wv = webView()
        if #available(macOS 13.3, *) {
            wv.isInspectable = true
        }
        if let inspector = (wv as AnyObject).value(forKey: "_inspector") as? AnyObject {
            if inspector.responds(to: Selector(("showConsole"))) {
                _ = inspector.perform(Selector(("showConsole")))
                return
            }
        }
        showWebInspector()
    }

    /// Renders an enterprise-blocked interstitial when a URL is restricted by corporate policy.
    func showBlockedByPolicy(url: URL) {
        let wv = webView()
        let org = EnterprisePolicyManager.shared.organizationName
        let escapedURL = url.absoluteString
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
        let html = """
        <!DOCTYPE html>
        <html>
        <head>
        <meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1">
        <title>Blocked by Organization Policy</title>
        <style>
        body {
            font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, Helvetica, Arial, sans-serif;
            background-color: #1c1c1e;
            color: #f2f2f7;
            display: flex;
            align-items: center;
            justify-content: center;
            height: 100vh;
            margin: 0;
            padding: 20px;
            box-sizing: border-box;
        }
        @media (prefers-color-scheme: light) {
            body { background-color: #f2f2f7; color: #1c1c1e; }
            .card { background-color: #ffffff !important; border-color: #d1d1d6 !important; box-shadow: 0 4px 20px rgba(0,0,0,0.08) !important; }
            .url-box { background-color: #e5e5ea !important; color: #d70015 !important; }
        }
        .card {
            background-color: #2c2c2e;
            border: 1px solid #3a3a3c;
            border-radius: 16px;
            padding: 40px;
            max-width: 500px;
            text-align: center;
            box-shadow: 0 8px 32px rgba(0,0,0,0.4);
        }
        .icon { font-size: 48px; margin-bottom: 16px; }
        h1 { font-size: 20px; margin: 0 0 12px; font-weight: 600; }
        p { font-size: 14px; color: #8e8e93; line-height: 1.5; margin: 0 0 20px; }
        .url-box {
            font-family: ui-monospace, SFMono-Regular, Menlo, Monaco, Consolas, monospace;
            font-size: 12px;
            background-color: #1c1c1e;
            padding: 8px 14px;
            border-radius: 8px;
            color: #ff453a;
            word-break: break-all;
            margin-bottom: 24px;
            display: inline-block;
        }
        .footer { font-size: 12px; color: #636366; margin: 0; }
        </style>
        </head>
        <body>
        <div class="card">
        <div class="icon">🛡️</div>
        <h1>Website Blocked by Policy</h1>
        <p>Your organization (\(org)) has restricted access to this website in accordance with corporate security and acceptable use policies.</p>
        <div class="url-box">\(escapedURL)</div>
        <p class="footer">If you need access to this resource for business purposes, please contact your IT administrator.</p>
        </div>
        </body>
        </html>
        """
        wv.loadHTMLString(html, baseURL: url)
        self.url = url
        self.pageTitle = "Blocked by Policy"
    }

    /// Captures a screenshot of this tab.
    func captureScreenshot(scope: ScreenshotScope) async throws -> NSImage {
        if usesAlternateEngine {
            if let image = bloodSession?.latestImage { return image }
            throw CocoaError(.fileReadUnknown)
        }
        let wv = webView()
        return try await ScreenshotService.capture(webView: wv, scope: scope)
    }
    private(set) var isLoading = false
    private(set) var estimatedProgress: Double = 0

    /// Which group in its space this tab belongs to, if any.
    private(set) var groupID: TabGroup.ID?

    /// The pinned shortcut this tab is showing, if it was opened from one.
    ///
    /// Matching on the URL instead does not survive the first navigation: open
    /// a pin for `slack.com` and the site sends you to `slack.com/intl/en-in/`,
    /// after which the pin no longer recognises its own tab and opens another.
    private(set) var pinnedSiteID: UUID?
    private(set) var pinnedMemberID: UUID?

    /// When this tab was last on screen. Drives suspension and archiving.
    private(set) var lastActiveAt: Date = .now

    /// Never suspend this tab, however long it sits. The user's own override of
    /// the idle policy, for the tab holding a half-written message or a page
    /// that loses its state on reload.
    ///
    /// Because archiving only ever takes already-suspended tabs, a tab kept
    /// awake is also never archived: one switch, both promises.
    private var explicitlyKeepsAwake = false
    var keepsAwake: Bool {
        explicitlyKeepsAwake || !SiteSettings.shared.allowsSuspension(for: url)
    }

    /// Never archive this tab. It may still suspend -- giving its memory back
    /// costs the user nothing -- but it does not leave the sidebar.
    private var explicitlyKeepsInSidebar = false
    var keepsInSidebar: Bool {
        explicitlyKeepsInSidebar || isLocked || !SiteSettings.shared.allowsSuspension(for: url)
    }

    /// Refuses to close. The user's answer to the mistyped Cmd-W, the stray
    /// click on the cross, and "Close Other Tabs" reaching one tab too far.
    ///
    /// Deliberately stronger than the other two switches, which only overrule
    /// policy the browser applies on its own. This one stands against the
    /// user's own hand, so every path that closes a tab has to go through
    /// `BrowserSession.closeTab` and be told no.
    ///
    /// It implies `keepsInSidebar`: a tab that may not be closed is not
    /// quietly filed into the archive either. Not the reverse -- keeping a tab
    /// out of the archive says nothing about whether you meant to close it.
    private(set) var isLocked = false

    /// Set when the current navigation failed, cleared when a new one starts.
    private(set) var failure: NavigationFailure?

    /// The colour the user tagged this tab with, if any.
    private(set) var colorTag: TabColorTag?

    /// The last page whose text went to the full-text index, and when.
    private var lastIndexedURL: URL?
    private var lastIndexedAt: Date = .distantPast

    /// A note the user attached to this tab, shown in its tooltip.
    private(set) var note: String?

    /// An emoji standing in for the favicon, when the user set one.
    private(set) var emoji: String?
    private(set) var sidebarSymbolName: String?
    private(set) var pinnedPageURL: URL?

    var sidebarIcon: SpaceIcon {
        if let emoji { return .emoji(emoji) }
        if let sidebarSymbolName { return .symbol(sidebarSymbolName) }
        return .automatic
    }
    var isSidebarRetained: Bool { keepsInSidebar || groupID != nil || pinnedSiteID != nil }

    func setSidebarIcon(_ icon: SpaceIcon) {
        let nextEmoji: String?, nextSymbol: String?
        switch icon {
        case .automatic: nextEmoji = nil; nextSymbol = nil
        case .emoji(let value): nextEmoji = Self.firstEmoji(in: value); nextSymbol = nil
        case .symbol(let name): nextEmoji = nil; nextSymbol = name
        case .custom: return
        }
        guard nextEmoji != emoji || nextSymbol != sidebarSymbolName else { return }
        emoji = nextEmoji; sidebarSymbolName = nextSymbol
        didChange.send()
    }

    func setPinnedPageURL(_ url: URL) {
        guard isSidebarRetained, pinnedPageURL != url else { return }
        pinnedPageURL = url
        didChange.send()
    }

    func setEmoji(_ text: String?) {
        setSidebarIcon(Self.firstEmoji(in: text).map(SpaceIcon.emoji) ?? .automatic)
    }

    /// The first character of what was typed, if it is an emoji.
    static func firstEmoji(in text: String?) -> String? {
        guard let first = text?.trimmingCharacters(in: .whitespacesAndNewlines).first else { return nil }
        let scalars = first.unicodeScalars
        guard scalars.contains(where: { $0.properties.isEmojiPresentation || $0.properties.isEmojiModifierBase })
              || (scalars.first?.properties.isEmoji == true && scalars.contains { $0.value == 0xFE0F || $0.value > 0x2000 }) else { return nil }
        return String(first)
    }

    func setNote(_ text: String?) {
        let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines)
        let value = (trimmed?.isEmpty ?? true) ? nil : trimmed
        guard value != note else { return }
        note = value
        didChange.send()
    }

    /// Seconds between automatic reloads, or nil when the page reloads only
    /// when asked. Kept across a relaunch, since a dashboard left refreshing
    /// is meant to stay that way.
    private(set) var autoReloadInterval: TimeInterval?
    private var autoReloadTimer: Timer?

    static let autoReloadChoices: [TimeInterval] = [10, 30, 60, 300, 900]

    func setAutoReload(every interval: TimeInterval?) {
        guard interval != autoReloadInterval else { return }
        autoReloadInterval = interval
        scheduleAutoReload()
        didChange.send()
    }

    private func scheduleAutoReload() {
        autoReloadTimer?.invalidate()
        autoReloadTimer = nil
        guard loadedWebView != nil, let interval = autoReloadInterval, interval > 0 else { return }
        let timer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.loadedWebView != nil, !self.isLoading else { return }
                self.reload()
            }
        }
        timer.tolerance = interval / 10
        autoReloadTimer = timer
    }

    /// What a space sets for every page in it, looked up by identity.
    struct SpaceOverrides {
        var userAgent: String?
        var defaultZoom: String?
    }

    /// Set by the session, which knows which space an identity belongs to.
    static var spaceOverrides: ((Space.Identity) -> SpaceOverrides?)?

    var overrides: SpaceOverrides? { Self.spaceOverrides?(identity) }

    /// When the page last changed its title, so a tab that changed while it
    /// was out of sight can say so. Compared with `lastActiveAt`: a change
    /// after the tab was last looked at is unread.
    private(set) var titleChangedAt: Date?

    var hasUnreadChange: Bool {
        guard let titleChangedAt else { return false }
        return titleChangedAt > lastActiveAt
    }

    func setColorTag(_ tag: TabColorTag?) {
        guard tag != colorTag else { return }
        colorTag = tag
        didChange.send()
    }

    /// Records a title change the page made. Public so the sidebar's unread
    /// dot can be exercised without a web view.
    func noteTitleChanged(_ title: String?) {
        guard let title, !title.isEmpty, title != pageTitle else { return }
        titleChangedAt = .now
    }

    /// A PDF the tab is showing in its own viewer instead of a web page.
    ///
    /// The document is fetched as a WebKit download of the navigation's
    /// response, so it carries the tab's cookies, and shown in `documentView`
    /// over the web view. While it is set, the tab's address and title are
    /// the document's, whatever the web view underneath reports.
    private(set) var document: TabDocument?
    private(set) var documentView: PDFDocumentView?
    private var inlineDownload: InlinePDFDownload?

    /// The tab is on Barc's own new-tab page, which is drawn in the
    /// window rather than loaded; the web view underneath stays blank.
    private(set) var showsStartPage = false
    private(set) var startPageView: StartPageView?
    /// The web view's blank first document stands in for the start page, so
    /// going back to it brings the start page back rather than a white page.
    private var blankIsStartPage = false

    /// Whatever is drawn over the web view for this tab: a document it is
    /// showing, the experimental Blood Browser surface, or the start page.
    /// Nil for an ordinary WebKit web page.
    private(set) var engineMode: EngineMode = .webKit
    var usesBloodEngine: Bool { engineMode == .blood }
    var usesChromiumEngine: Bool { engineMode == .chromium }
    var usesAlternateEngine: Bool { engineMode != .webKit }
    private var nativeView: (any WindowEngineView)?
    private var nativeCanGoBack = false
    private var nativeCanGoForward = false
    private var pendingBloodRestore = false

    /// Restore only on first presentation. Background tabs must not start workers.
    func restoreBloodIfNeeded() {
        guard pendingBloodRestore else { return }
        pendingBloodRestore = false
        guard !isPrivate, !usesAlternateEngine, loadedWebView == nil,
              Settings.shared.bloodSignInMode == .persistent,
              BloodEngineAvailability.isEnabled, BloodSwitchPolicy.canOpenInOtherEngine(url) else { return }
        switchToBloodEngine()
    }

    private var bloodSession: BloodTabSession?
    private weak var continuityService: BloodEngineService?
    private static let continuityTabs = NSHashTable<Tab>.weakObjects()

    /// A Blood context can contain multiple sites. Discard it as a unit.
    static func resetBloodContinuity(for identities: Set<Space.Identity>? = nil) {
        if let identities {
            for identity in identities {
                BloodEngineService.shared.discardRetainedContexts(for: identity)
                BloodEngineService.persistent.discardRetainedContexts(for: identity)
            }
        } else {
            BloodEngineService.shared.discardAllRetainedContexts()
            BloodEngineService.persistent.discardAllRetainedContexts()
        }
        for tab in returnTabs.allObjects where identities?.contains(tab.identity) ?? true {
            tab.webKitReturnPage = nil
        }
        for tab in continuityTabs.allObjects {
            guard identities?.contains(tab.identity) ?? true else { continue }
            if let service = tab.continuityService, service !== BloodEngineService.shared, service !== BloodEngineService.persistent {
                service.discardRetainedContexts(for: tab.identity)
            }
            tab.discardBloodContinuity()
            if tab.usesBloodEngine {
                tab.tearDownWindowEngine()
                tab.engineMode = .webKit
                tab.load(StartPage.url)
            }
        }
    }

    private func discardBloodContinuity() {
        continuityService?.discardRetainedContexts(forTabID: id)
        continuityService = nil
        Self.continuityTabs.remove(self)
    }

    // In-memory only. This WebKit state is never sent to Blood or written
    // into a session snapshot while the alternate page is showing.
    private struct WebKitReturnPage {
        let url: URL
        let title: String?
        let history: Data?
    }
    private var webKitReturnPage: WebKitReturnPage?
    private static let returnTabs = NSHashTable<Tab>.weakObjects()
    private var bloodView: BloodTabView?

    /// Exposes the active Blood session for inspection and testing.
    var activeBloodSession: BloodTabSession? { bloodSession }

    var contentOverlay: NSView? {
        if let nativeView { return nativeView }
        if let bloodView, usesAlternateEngine { return bloodView }
        if let documentView { return documentView }
        if showsStartPage {
            if let startPageView { return startPageView }
            let view = StartPageView()
            startPageView = view
            return view
        }
        return nil
    }

    /// The address the user asked for, held until that navigation commits.
    ///
    /// Only ever set from `load(_:)`, which is reached from the omnibox, a
    /// restored session or a new tab. A page can never set it, which is what
    /// makes it safe to display before commit.
    private var pendingUserURL: URL?

    /// The address that failed, so retrying goes to the right place. `url`
    /// reverts to the previous page before the failure is delivered.
    private var failedURL: URL?

    private var loadedWebView: WKWebView?
    /// Whether this tab's page is currently barred from playing media. A tab
    /// that is not on screen is suspended so a video or audio in it pauses the
    /// instant it leaves the front and does not play on behind whatever
    /// replaced it -- and so two YouTube tabs cannot play at once. Held here so
    /// the state survives the web view being unloaded and is reapplied when a
    /// new one attaches.
    private var mediaSuspensionRequested = false
    private var mediaSuspended = false
    /// The colour the page declares for the chrome around it, if any.
    private(set) var themeColor: NSColor?

    /// Pauses or resumes all audio and video in the page. Suspending pauses
    /// what is playing and holds it paused -- the page cannot restart it -- until
    /// this is called again with `false`, at which point playback resumes where
    /// it left off. A tab with no live web view records the wish and applies it
    /// when one attaches.
    func setMediaSuspended(_ suspended: Bool) {
        mediaSuspensionRequested = suspended
        applyMediaSuspension()
    }

    private func applyMediaSuspension() {
        let liveCall = loadedWebView.map {
            $0.cameraCaptureState != .none || $0.microphoneCaptureState != .none
                || PageHibernationGuard.shared.hasRealtimeActivity(in:$0)
        } ?? false
        let effective = mediaSuspensionRequested && !isInPictureInPicture && !liveCall
        guard mediaSuspended != effective else { return }
        mediaSuspended = effective
        loadedWebView?.setAllMediaPlaybackSuspended(effective)
    }

    /// Whether media in this tab is currently barred from playing. Read-only;
    /// the state is driven by `BrowserSession.updateMediaSuspension`.
    var isMediaSuspended: Bool { mediaSuspended }

    /// Records the page's colour and announces it like a title change, so
    /// the chrome can follow it when the space allows.
    func recordThemeColor(_ colour: NSColor?) {
        guard colour != themeColor else { return }
        themeColor = colour
        didChange.send()
    }

    /// Restyles the live page with a space's default fonts. Pages that are
    /// not loaded pick them up from their configuration when they are.
    func applyFonts(_ fonts: WebFonts) {
        guard let loadedWebView else { return }
        WebFontStyling.apply(fonts, to: loadedWebView)
    }
    private var savedHibernationViewport: PageViewport?
    /// Transient rehydration snapshot loaded from disk only while waking a tab
    /// or recovering from a killed WebContent process; cleared on `didFinish`.
    private var pendingRehydrationSnapshot: TabRehydrationSnapshot?
    private var lastRehydrationCapture: TimeInterval = 0
    /// Timestamps of recent `WebContent` process terminations for crash-loop protection.
    private var recentTerminationTimes: [TimeInterval] = []

    func retainHibernationViewport(_ viewport: PageViewport?) { savedHibernationViewport = viewport }

    private var lastRehydrationRevision: Int?
    private var lastRehydrationURL: URL?

    /// Captures live `sessionStorage`, nested scrolls, and non-sensitive form
    /// drafts and offloads them LZ4-compressed to disk (`TabStates/<id>.pagestate`).
    func captureRehydrationState(force: Bool = true) async {
        guard !isPrivate, document == nil, !showsStartPage, let webView = loadedWebView, !isLoading else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let currentRevision = PageHibernationGuard.shared.activityRevision(of: webView)
        if !force {
            if now - lastRehydrationCapture < 45 { return }
            // Skip periodic 3,000-node DOM scrapes when the page has neither
            // navigated nor reported any editing/activity change since last capture.
            if lastRehydrationURL == webView.url, lastRehydrationRevision == currentRevision { return }
        }
        lastRehydrationCapture = now
        lastRehydrationURL = webView.url
        lastRehydrationRevision = currentRevision
        if let snapshot = await TabRehydrationStore.capture(from: webView) {
            TabRehydrationStore.shared.store(snapshot, forKey: id.uuidString)
        }
    }

    private func armRehydration(in webView: WKWebView) {
        guard !isPrivate, document == nil, !showsStartPage else { return }
        guard let snapshot = TabRehydrationStore.shared.load(forKey: id.uuidString) else { return }
        pendingRehydrationSnapshot = snapshot
        if let script = TabRehydrationStore.documentStartScript(for: snapshot) {
            let controller = webView.configuration.userContentController
            let others = controller.userScripts.filter { !$0.source.hasPrefix(TabRehydrationStore.scriptPrefix) }
            controller.removeAllUserScripts()
            controller.addUserScript(script)
            for existing in others { controller.addUserScript(existing) }
        }
    }

    private func clearRehydrationScript(in webView: WKWebView) {
        let controller = webView.configuration.userContentController
        guard controller.userScripts.contains(where: { $0.source.hasPrefix(TabRehydrationStore.scriptPrefix) }) else { return }
        let others = controller.userScripts.filter { !$0.source.hasPrefix(TabRehydrationStore.scriptPrefix) }
        controller.removeAllUserScripts()
        for existing in others { controller.addUserScript(existing) }
    }

    fileprivate func restoreHibernationViewport(in view: WKWebView) {
        if let snapshot = pendingRehydrationSnapshot {
            pendingRehydrationSnapshot = nil
            clearRehydrationScript(in: view)
            TabRehydrationStore.restoreDOMState(snapshot, in: view)
            // Consume and clean up disk `.pagestate` once rehydrated so awake
            // tabs do not leave stale state snapshots on disk.
            TabRehydrationStore.shared.remove(forKey: id.uuidString)
            savedHibernationViewport = nil
            return
        }
        guard let viewport = savedHibernationViewport else { return }
        savedHibernationViewport = nil
        viewport.restore(in: view)
    }

    /// Called when macOS/WebKit unexpectedly terminates this tab's `WebContent`
    /// process: re-arms disk rehydration and recovers cleanly, with a crash-loop
    /// breaker (max 2 automatic recoveries per 30 s) so a crashing page never
    /// traps the user in an infinite reload loop.
    fileprivate func contentProcessDidTerminate(in webView: WKWebView) {
        guard loadedWebView === webView else { return }
        let now = ProcessInfo.processInfo.systemUptime
        recentTerminationTimes = recentTerminationTimes.filter { now - $0 < 30 }
        recentTerminationTimes.append(now)

        if recentTerminationTimes.count > 2 {
            // Break the crash loop: show a retryable error page instead of reloading forever.
            pendingRehydrationSnapshot = nil
            clearRehydrationScript(in: webView)
            failure = NavigationFailure(
                title: "This page crashed repeatedly",
                message: "Barc stopped automatically reloading to prevent a reload loop. Click Try Again to reload.",
                isRetryable: true
            )
            isLoading = false
            estimatedProgress = 0
            didChange.send()
            return
        }

        if recentTerminationTimes.count == 1 {
            armRehydration(in: webView)
            if let state = restoreInteractionState() {
                isRestoringDocument = true
                webView.interactionState = state
                return
            }
        } else {
            // Second crash in 30 s: reload cleanly without replaying potentially bad state.
            pendingRehydrationSnapshot = nil
            clearRehydrationScript(in: webView)
        }
        webView.reload()
    }
    private var savedInteractionState: Any?
    /// Key for an out-of-line LZ4-compressed `interactionState` stored on disk
    /// by `InteractionStateStore` so sleeping tabs hold 0 bytes in Swift RAM.
    private var savedInteractionStateKey: String?
    private var lastInteractionStateCapture: TimeInterval = 0
    /// The web view is replaying `savedInteractionState`. That load is not a
    /// visit: the user went there before, and it was written then. Cleared
    /// by the first commit, which hands over to `suppressesNextVisit`.
    private var isRestoringDocument = false
    /// The restore has committed; its `didFinish` is not to be recorded.
    private var suppressesNextVisit = false
    /// The address of the last visit written, so a late title can update it.
    private var reportedVisitURL: URL?
    private var cancellables: Set<AnyCancellable> = []
    private var navigationHandler: TabNavigationHandler?

    /// Cheap native checks before the asynchronous all-frame inspection.
    /// Cached script activity is deliberately rechecked by that inspection:
    /// it must not permanently exclude a page after a call or capture ends.
    var allowsAutomaticHibernation: Bool {
        guard !usesAlternateEngine else { return false }
        guard let view = loadedWebView else { return false }
        return !keepsAwake && !isLocked && !isLoading && document == nil
            && autoReloadInterval == nil && !isInPictureInPicture && !isPlayingAudio
            && PageHibernationGuard.nativeActivityAllowsSleep(view)
    }

    var isLoaded: Bool { loadedWebView != nil || bloodSession != nil || nativeView != nil }

    var automaticSleepExplanation: String {
        if usesAlternateEngine { return "Experimental browser engine tab" }
        guard let view = loadedWebView else { return "Asleep" }
        if keepsAwake { return "Keep Awake is enabled" }
        if isLocked { return "Tab is locked" }
        if isLoading || view.isLoading { return "Page is loading" }
        if document != nil { return "Document is open" }
        if autoReloadInterval != nil { return "Automatic reload is enabled" }
        if isInPictureInPicture { return "Picture in Picture is active" }
        if isPlayingAudio { return "Media is playing" }
        if view.cameraCaptureState != .none || view.microphoneCaptureState != .none { return "Camera or microphone is in use" }
        if DownloadManager.shared.protectsFromHibernation(view) { return "Transfer is in progress" }
        return PageHibernationGuard.shared.sleepExplanation(for: view)
    }

    /// The live web view, if there already is one, for read-only queries such
    /// as favicon discovery. Deliberately does not create one: a tab that has
    /// never been shown must not cost a content process just to draw its icon.
    var currentWebView: WKWebView? { loadedWebView }

    /// Was loaded, has been released, and can be brought back exactly.
    ///
    /// Narrower than `isAsleep`: this is specifically the tab that has a saved
    /// scroll position and back-forward list waiting for it.
    var isSuspended: Bool { loadedWebView == nil && (savedInteractionState != nil || savedInteractionStateKey != nil) }

    /// No web view, so no memory, so nothing on screen to lose.
    ///
    /// Two tabs reach this from opposite directions -- one was loaded and gave
    /// its page back, the other was restored or opened in the background and
    /// has never had a page at all -- and the difference between them is not
    /// one the sidebar should ask anyone to care about. Both are costing
    /// nothing and neither is open. This is what "sleeping" means to a user,
    /// and so it is what the moon, the dimming and the idle badge key off.
    var isAsleep: Bool { !isLoaded }

    /// Set by `BrowserSession` when a pinned shortcut opens this tab.
    func setPinnedSiteID(_ id: UUID?) {
        guard id != pinnedSiteID else { return }
        pinnedSiteID = id
        if id == nil { pinnedMemberID = nil }
        didChange.send()
    }

    func setPinnedMemberID(_ id:UUID?) {
        guard id != pinnedMemberID else { return }
        pinnedMemberID = id
        didChange.send()
    }

    /// Set by `BrowserSession`, which is the only thing allowed to file a tab.
    func setGroupID(_ id: TabGroup.ID?) {
        guard id != groupID else { return }
        groupID = id
        if id != nil { pinnedPageURL = pinnedPageURL ?? url }
        else if !keepsInSidebar { pinnedPageURL = nil }
        didChange.send()
    }

    /// Called when the tab becomes the visible one.
    func markActive() {
        lastActiveAt = .now
    }

    /// How long this tab has been out of sight. Zero while it is the visible
    /// one, because `markActive` keeps stamping it.
    func idleDuration(now: Date = .now) -> TimeInterval {
        max(0, now.timeIntervalSince(lastActiveAt))
    }

    /// Winds the idle clock back, for tests.
    ///
    /// Archiving is measured in days. The alternative to this one line is
    /// either a test that takes three days or an archiving policy that is only
    /// ever exercised with the thresholds turned down to something no user
    /// would set, and neither tells us the shipped behaviour is right.
    func backdateLastActive(by seconds: TimeInterval) {
        lastActiveAt = lastActiveAt.addingTimeInterval(-seconds)
    }

    /// Set from the sidebar's menu. Waking a tab that is already asleep is left
    /// to the caller: the flag says what happens from now on, and reloading a
    /// page the user cannot see is not what they asked for.
    func setKeepsAwake(_ keeps: Bool) {
        guard keeps != explicitlyKeepsAwake else { return }
        explicitlyKeepsAwake = keeps
        didChange.send()
    }

    /// Set from the sidebar's menu.
    func setKeepsInSidebar(_ keeps: Bool) {
        guard keeps != explicitlyKeepsInSidebar else { return }
        explicitlyKeepsInSidebar = keeps
        if keeps { pinnedPageURL = pinnedPageURL ?? url }
        else if groupID == nil { pinnedPageURL = nil }
        didChange.send()
    }

    /// Set from the sidebar's menu, the row's context menu and the close
    /// refusal's own Unlock button.
    func setLocked(_ locked: Bool) {
        guard locked != isLocked else { return }
        isLocked = locked
        didChange.send()
    }

    var canGoBack: Bool {
        if nativeView != nil { return nativeCanGoBack }
        if usesAlternateEngine { return bloodSession?.canGoBack ?? false }
        return loadedWebView?.canGoBack ?? false
    }
    var canGoForward: Bool {
        if nativeView != nil { return nativeCanGoForward }
        if usesAlternateEngine { return bloodSession?.canGoForward ?? false }
        return loadedWebView?.canGoForward ?? false
    }

    /// The address to show in the omnibox.
    ///
    /// Not `WKWebView.url`, which moves to the target of a navigation the moment
    /// it is started and before the old document is replaced. Measured on
    /// macOS 26: during a stalled load, `url` named the new host for as long as
    /// the load hung while `document.title` still belonged to the old page.
    /// Showing that is the classic URL-spoofing window.
    ///
    /// `backForwardList.currentItem` is the right source because it moves only
    /// on commit, yet still follows `history.pushState` and fragment changes,
    /// which produce no navigation callbacks at all. Both behaviours were
    /// verified rather than assumed.
    var displayURL: URL {
        if usesAlternateEngine {
            if let bloodURL = bloodSession?.currentURL { return bloodURL }
            if showsStartPage { return StartPage.url }
            return pendingUserURL ?? url
        }
        if let document { return document.url }
        if showsStartPage { return StartPage.url }
        return pendingUserURL ?? loadedWebView?.backForwardList.currentItem?.url ?? url
    }

    /// What the sidebar shows: the name the user gave this tab, then the page
    /// title, then the host. The ladder itself is in `TabNaming` so it can be
    /// tested without a tab.
    var displayTitle: String {
        // A failed load shows an error page for the address that failed, so
        // the previous page's title would name something no longer on screen.
        if failure != nil, let failedURL {
            return TabNaming.displayTitle(customName: customName, pageTitle: nil, url: failedURL)
        }
        if let document {
            return TabNaming.displayTitle(customName: customName, pageTitle: document.title, url: document.url)
        }
        if showsStartPage {
            return TabNaming.displayTitle(customName: customName, pageTitle: StartPage.title, url: StartPage.url)
        }
        return TabNaming.displayTitle(customName: customName, pageTitle: pageTitle, url: url)
    }

    /// The user-given name, if there is one. Held in `TabNameStore` rather than
    /// here: what the user chose and what the page reports are different kinds
    /// of fact, and a page must never be able to overwrite the first.
    var customName: String? { TabNameStore.shared.name(for: id) }

    /// An empty Space keeps a native start-page tab as its content owner. It
    /// does not need a second New Tab row alongside the sidebar's action.
    var isSidebarPlaceholder: Bool {
        !usesAlternateEngine && StartPage.isStartPage(url) && importedSourceID == nil && groupID == nil && pinnedSiteID == nil
            && !keepsInSidebar && !keepsAwake && !isLocked && customName == nil
            && note == nil && emoji == nil && sidebarSymbolName == nil && colorTag == nil && !canGoBack && !canGoForward
    }

    init(url: URL, identity: Space.Identity) {
        showsStartPage = StartPage.isStartPage(url)
        blankIsStartPage = showsStartPage
        self.url = url
        self.identity = identity
    }

    /// Rebuilds a tab from a saved session. The web view is still not created
    /// until the tab is shown, so restoring twenty tabs costs twenty small
    /// objects rather than twenty content processes.
    init(restoring snapshot: SessionSnapshot.Tab, identity: Space.Identity) {
        showsStartPage = StartPage.isStartPage(snapshot.url)
        blankIsStartPage = showsStartPage
        self.url = snapshot.url
        self.pageTitle = snapshot.title
        pendingBloodRestore = !identity.isPrivate
            && snapshot.bloodProfileOnRestore == BloodContinuityScope.profileKey(for: identity)
            && Settings.shared.bloodSignInMode == .persistent
            && BloodEngineAvailability.isEnabled
        self.importedSourceID = snapshot.importedSourceID
        self.sidebarPosition = snapshot.sidebarPosition
        self.restoredFavicon = snapshot.favicon
        self.identity = identity
        self.groupID = snapshot.groupID
        self.pinnedSiteID = snapshot.pinnedSiteID
        self.pinnedMemberID = snapshot.pinnedSiteID == nil ? nil:snapshot.pinnedMemberID
        if let stateKey = snapshot.interactionStateKey {
            self.savedInteractionStateKey = stateKey
            self.savedInteractionState = nil
        } else if let inlineState = snapshot.interactionState {
            // Migrate legacy inline state out-of-line on restore if persistent
            // storage is available; otherwise keep in memory (e.g. unit tests).
            let key = id.uuidString
            if let storedKey = InteractionStateStore.shared.store(inlineState, forKey: key) {
                self.savedInteractionStateKey = storedKey
                self.savedInteractionState = nil
            } else if inlineState.count <= InteractionStateStore.maxUncompressedBytes {
                self.savedInteractionState = inlineState
            }
        }
        self.savedHibernationViewport = snapshot.hibernationViewport
        // A session written before the clock was persisted restores as "just
        // now", which is the safe direction to be wrong in: a tab is never
        // archived for idleness it accrued while nobody was measuring.
        self.lastActiveAt = snapshot.lastActiveAt ?? .now
        self.explicitlyKeepsAwake = snapshot.keepsAwake ?? false
        self.explicitlyKeepsInSidebar = snapshot.keepsInSidebar ?? false
        self.isLocked = snapshot.isLocked ?? false
        self.colorTag = snapshot.colorTag.flatMap(TabColorTag.init(rawValue:))
        self.note = snapshot.note
        self.emoji = snapshot.emoji
        self.sidebarSymbolName = snapshot.sidebarSymbolName
        self.pinnedPageURL = snapshot.pinnedPageURL
            ?? ((snapshot.keepsInSidebar == true || snapshot.groupID != nil) ? snapshot.url : nil)
        self.autoReloadInterval = snapshot.autoReloadSeconds.map { TimeInterval($0) }
        TabNameStore.shared.restore(snapshot.customName, for: id)
        scheduleAutoReload()
    }

    /// The state needed to bring this tab back after a relaunch.
    func snapshot() -> SessionSnapshot.Tab {
        var inlineState: Data? = nil
        var stateKey: String? = nil
        if document == nil {
            let now = ProcessInfo.processInfo.systemUptime
            let shouldCaptureLive = loadedWebView != nil && (savedInteractionStateKey == nil || now - lastInteractionStateCapture >= 30)
            if shouldCaptureLive, let liveData = loadedWebView?.interactionState as? Data {
                lastInteractionStateCapture = now
                let key = savedInteractionStateKey ?? id.uuidString
                if let stored = InteractionStateStore.shared.store(liveData, forKey: key) {
                    savedInteractionStateKey = stored
                    stateKey = stored
                } else if liveData.count <= InteractionStateStore.maxUncompressedBytes {
                    inlineState = liveData
                }
            } else if let existingKey = savedInteractionStateKey {
                stateKey = existingKey
            } else if let memData = savedInteractionState as? Data {
                let key = id.uuidString
                if let stored = InteractionStateStore.shared.store(memData, forKey: key) {
                    savedInteractionStateKey = stored
                    savedInteractionState = nil
                    stateKey = stored
                } else if memData.count <= InteractionStateStore.maxUncompressedBytes {
                    inlineState = memData
                }
            }
        }
        return SessionSnapshot.Tab(
            url: document?.url ?? url,
            title: document?.title ?? pageTitle,
            groupID: groupID,
            customName: TabNameStore.shared.name(for: id),
            pinnedSiteID: pinnedSiteID,
            interactionState: inlineState,
            interactionStateKey: stateKey,
            lastActiveAt: lastActiveAt,
            // Written only when set, so a session file does not grow a pair of
            // `false`s on every tab the user never touched.
            keepsAwake: explicitlyKeepsAwake ? true : nil,
            keepsInSidebar: explicitlyKeepsInSidebar ? true : nil,
            isLocked: isLocked ? true : nil,
            colorTag: colorTag?.rawValue,
            note: note,
            autoReloadSeconds: autoReloadInterval.map { Int($0) },
            emoji: emoji,
            importedSourceID: importedSourceID,
            sidebarPosition: sidebarPosition,
            favicon: restoredFavicon.flatMap { $0.matches(url) ? $0 : nil },
            sidebarSymbolName: sidebarSymbolName,
            pinnedPageURL: pinnedPageURL,
            pinnedMemberID: pinnedMemberID,
            hibernationViewport: savedHibernationViewport,
            bloodProfileOnRestore: !isPrivate && (pendingBloodRestore || bloodSession?.usesPersistentStorage == true)
                && BloodSwitchPolicy.canOpenInOtherEngine(url) ? BloodContinuityScope.profileKey(for: identity) : nil
        )
    }

    /// Adopts a web view WebKit asked us to create for `window.open`.
    init(adopting webView: WKWebView, identity: Space.Identity) {
        self.url = webView.url ?? URL(string: "about:blank")!
        self.identity = identity
        attach(webView)
    }

    // MARK: - Web view lifecycle

    /// The live web view, created on first use.
    func webView() -> WKWebView {
        if let loadedWebView { return loadedWebView }

        let webView = WebEnvironment.shared.makeWebView(identity: identity)
        attach(webView)

        if showsStartPage {
            // The start page is drawn over the web view; WebKit gets a blank
            // document so there is a page to navigate away from.
            webView.load(URLRequest(url: URL(string: "about:blank")!))
        } else {
            armRehydration(in: webView)
            if let state = restoreInteractionState() {
                isRestoringDocument = true
                webView.interactionState = state
            } else {
                webView.load(URLRequest(url: url))
            }
        }
        return webView
    }

    /// Loads `interactionState` on demand from out-of-line compressed disk
    /// storage (or in-memory fallback in unit tests).
    private func restoreInteractionState() -> Any? {
        if let savedInteractionState { return savedInteractionState }
        if let key = savedInteractionStateKey,
           let data = InteractionStateStore.shared.load(forKey: key) {
            return data
        }
        return nil
    }

    /// Removes any out-of-line compressed state files owned by this tab.
    func clearStoredInteractionState() {
        savedInteractionState = nil
        pendingRehydrationSnapshot = nil
        if let key = savedInteractionStateKey {
            savedInteractionStateKey = nil
            InteractionStateStore.shared.remove(forKey: key)
        }
        TabRehydrationStore.shared.remove(forKey: id.uuidString)
    }

    /// Releases the web view and the WebKit content process backing it, keeping
    /// enough state to restore the page exactly where the user left it.
    func unload() {
        discardBloodContinuity()
        unloadPage()
    }

    private func unloadPage() {
        if usesAlternateEngine {
            tearDownWindowEngine()
            engineMode = .webKit
            isLoading = false
            estimatedProgress = 0
            didChange.send()
            return
        }
        guard let webView = loadedWebView else { return }
        failure = nil
        if let rawData = webView.interactionState as? Data {
            if isPrivate {
                savedInteractionState = rawData.count <= InteractionStateStore.maxUncompressedBytes ? rawData : nil
            } else {
                let key = savedInteractionStateKey ?? id.uuidString
                if let storedKey = InteractionStateStore.shared.store(rawData, forKey: key) {
                    savedInteractionStateKey = storedKey
                    savedInteractionState = nil
                } else if rawData.count <= InteractionStateStore.maxUncompressedBytes {
                    savedInteractionState = rawData
                } else {
                    savedInteractionState = nil
                }
            }
        } else {
            savedInteractionState = webView.interactionState
        }
        pendingUserURL = nil
        failedURL = nil
        cancellables.removeAll()
        navigationHandler = nil
        webView.uiDelegate = nil
        webView.navigationDelegate = nil
        webView.stopLoading()
        webView.removeFromSuperview()
        WebViewRetirement.releaseContentController(of: webView)
        loadedWebView = nil
        WebViewRetirement.shared.retire(webView)
        autoReloadTimer?.invalidate()
        autoReloadTimer = nil
        isLoading = false
        estimatedProgress = 0
        didChange.send()
    }

    private func attach(_ webView: WKWebView) {
        WebViewRetirement.shared.claim(webView)
        WebEnvironment.shared.setPurpose(.page, for: webView)
        loadedWebView = webView
        let handler = TabNavigationHandler(tab: self)
        navigationHandler = handler
        webView.uiDelegate = handler
        webView.navigationDelegate = handler
        // A tab restored while still in the background must stay muted; only
        // becoming visible clears the suspension.
        if mediaSuspended { webView.setAllMediaPlaybackSuspended(true) }
        observe(webView)
        applyMediaSuspension()
        scheduleAutoReload()
    }

    private func observe(_ webView: WKWebView) {
        webView.publisher(for: \.microphoneCaptureState, options:[.new])
            .merge(with:webView.publisher(for: \.cameraCaptureState, options:[.new]))
            .sink { [weak self] _ in self?.applyMediaSuspension() }
            .store(in:&cancellables)
        NotificationCenter.default.publisher(for:.pageRealtimeActivityDidChange, object:webView)
            .sink { [weak self] _ in self?.applyMediaSuspension() }
            .store(in:&cancellables)
        webView.publisher(for: \.url, options: [.initial, .new])
            .sink { [weak self] url in
                guard let self, let url, self.document == nil, !self.showsStartPage else { return }
                if self.blankIsStartPage, url.absoluteString == "about:blank" {
                    self.showsStartPage = true
                    self.url = StartPage.url
                    self.pageTitle = nil
                    self.didChange.send()
                    return
                }
                self.url = url
                self.didChange.send()
            }
            .store(in: &cancellables)

        webView.publisher(for: \.title, options: [.initial, .new])
            .sink { [weak self] title in
                guard let self, self.document == nil, !self.showsStartPage else { return }
                self.noteTitleChanged(title)
                self.pageTitle = title
                self.didChange.send()
                if let title, !title.isEmpty, self.reportedVisitURL == self.url {
                    self.delegate?.tab(self, didRetitle: self.url, to: title)
                }
            }
            .store(in: &cancellables)

        // A page's `<meta name="theme-color">`, which a space may let take
        // over the chrome's wash. Announced like a title so the chrome follows.
        webView.publisher(for: \.themeColor, options: [.initial, .new])
            .sink { [weak self] colour in self?.recordThemeColor(colour) }
            .store(in: &cancellables)

        webView.publisher(for: \.isLoading, options: [.initial, .new])
            .sink { [weak self] isLoading in
                guard let self, self.document == nil else { return }
                self.isLoading = isLoading
                self.transientDidChange.send()
            }
            .store(in: &cancellables)

        webView.publisher(for: \.estimatedProgress, options: [.initial, .new])
            .sink { [weak self] progress in
                self?.estimatedProgress = progress
                self?.transientDidChange.send()
            }
            .store(in: &cancellables)

        // The chrome enables its buttons from these, so a change must repaint.
        webView.publisher(for: \.canGoBack, options: [.new])
            .merge(with: webView.publisher(for: \.canGoForward, options: [.new]))
            .sink { [weak self] _ in self?.transientDidChange.send() }
            .store(in: &cancellables)
    }

    // MARK: - Windowed browser engines

    /// Install only after the native runtime has been confirmed available.
    func installChromiumView(_ view: any WindowEngineView) {
        discardBloodContinuity()
        let target = prepareEngineSwitch()
        engineMode = .chromium
        nativeView = view
        view.onReturnToWebKit = { [weak self, weak view] in
            guard let self, let view, self.nativeView === view else { return }
            self.switchToWebKitEngine()
        }
        view.onStateChange = { [weak self, weak view] address, title, loading, back, forward in
            guard let self, let view, self.nativeView === view else { return }
            if let address, BloodURLPolicy.validate(address).isAllowed {
                if self.url != address { self.pageTitle = nil }
                self.url = address
                self.pendingUserURL = nil
                self.showsStartPage = false
                self.startPageView = nil
            }
            if let title, !title.isEmpty {
                self.noteTitleChanged(title)
                self.pageTitle = title
            }
            self.nativeCanGoBack = back
            self.nativeCanGoForward = forward
            self.isLoading = loading
            self.didChange.send()
            self.transientDidChange.send()
        }
        if let target { view.navigate(to: target) }
        didChange.send()
    }

    private func prepareEngineSwitch() -> URL? {
        pendingBloodRestore = false
        let targetURL = showsStartPage ? nil : displayURL
        if usesAlternateEngine { tearDownWindowEngine() }
        clearDocument()
        if loadedWebView != nil { unloadPage() }
        clearStoredInteractionState()
        failure = nil
        failedURL = nil
        isLoading = false
        estimatedProgress = 0
        return targetURL
    }

    /// Switches this tab into an isolated experimental Blood Browser session.
    /// Retires the web view while keeping a bounded, WebKit-only return history.
    @discardableResult
    func switchToBloodEngine(service overrideService: BloodEngineService? = nil,
                             retainSession: Bool = Settings.shared.retainBloodSession,
                             shareProfile: Bool = [.profile, .persistent].contains(Settings.shared.bloodSignInMode)) -> Bool {
        let durable = shareProfile && !isPrivate && Settings.shared.bloodSignInMode == .persistent
        let service = overrideService ?? (durable ? BloodEngineService.persistent : .shared)
        let mode: EngineMode = .blood
        guard engineMode != mode else { return true }
        var original: WebKitReturnPage?
        if !showsStartPage {
            let address = displayURL
            guard BloodSwitchPolicy.canOpenInOtherEngine(address) else {
                (delegate as? BrowserSession)?.showToast?(Toast(
                    symbolName: "lock", message: "Stay in this engine for sign-in links and private addresses.",
                    identity: "blood-switch-blocked"))
                return false
            }
            if !usesAlternateEngine {
                let data = loadedWebView?.url == address && !isLoading ? loadedWebView?.interactionState as? Data : nil
                original = WebKitReturnPage(url: address, title: pageTitle,
                    history: data.flatMap { $0.count <= 1024 * 1024 ? $0 : nil })
            }
        }
        let targetURL = prepareEngineSwitch()
        webKitReturnPage = original
        if original != nil { Self.returnTabs.add(self) }

        let shared = shareProfile && !isPrivate
        let retain = (retainSession || shared) && !isPrivate
        if !retain || continuityService !== service { discardBloodContinuity() }
        if retain {
            continuityService = service
            Self.continuityTabs.add(self)
        }
        let session = BloodTabSession(
            service: service,
            continuityScope: retain ? BloodContinuityScope(tabID: id, identity: identity) : nil,
            continuityPolicy: shared ? .sharedProfile : (retain ? .enabled(maxRetentionDuration: .seconds(900)) : .disabled)
        )
        let view = BloodTabView(session: session)
        view.originalWebKitURL = original?.url
        view.onReturnToWebKit = { [weak self] in
            self?.switchToWebKitEngine()
        }
        view.onRetry = { [weak self] in
            self?.reload()
        }
        session.onStateChange = { [weak self, weak view, weak session] state in
            guard let self, let session, self.bloodSession === session else { return }
            if let resolvedURL = state.url {
                self.url = resolvedURL
                self.pendingUserURL = nil
                self.showsStartPage = false
                self.startPageView = nil
            }
            if let title = state.title, !title.isEmpty {
                self.noteTitleChanged(title)
                self.pageTitle = title
            }
            self.isLoading = state.isLoading
            self.failure = state.failure
            self.failedURL = state.failure != nil ? state.url : nil
            view?.update(state: state, hasImage: session.hasRenderedFrame)
            self.didChange.send()
            self.transientDidChange.send()
        }

        engineMode = mode
        bloodSession = session
        bloodView = view

        if let targetURL, !StartPage.isStartPage(targetURL) {
            showsStartPage = false
            startPageView = nil
            pendingUserURL = targetURL
            url = targetURL
            session.navigate(to: targetURL)
        }
        didChange.send()
        return true
    }

    /// Returns this tab from experimental Blood mode back to Barc's default WebKit engine.
    func switchToWebKitEngine(preferOriginal: Bool = false) {
        guard usesAlternateEngine else { return }
        let current = displayURL
        let original = webKitReturnPage
        let targetURL: URL
        if usesBloodEngine && !StartPage.isStartPage(current) &&
            (!BloodSwitchPolicy.canOpenInOtherEngine(current) || failure != nil ||
             BloodSwitchPolicy.isSignInPage(current) || preferOriginal) {
            targetURL = original?.url ?? (BloodSwitchPolicy.canOpenInOtherEngine(current) ? current : StartPage.url)
        } else {
            targetURL = current
        }
        if continuityService != nil { bloodSession?.suspendRetainingContext() }
        tearDownWindowEngine()
        if let original, original.url == targetURL {
            savedInteractionState = original.history
            pageTitle = original.title
        } else if targetURL != current {
            pageTitle = nil
        }
        engineMode = .webKit
        failure = nil
        failedURL = nil
        isLoading = false
        estimatedProgress = 0

        if StartPage.isStartPage(targetURL) {
            showsStartPage = true
            blankIsStartPage = true
            url = StartPage.url
            pageTitle = nil
            didChange.send()
        } else {
            showsStartPage = false
            startPageView = nil
            url = targetURL
            pendingUserURL = targetURL
            didChange.send()
        }
    }

    private func tearDownWindowEngine() {
        webKitReturnPage = nil
        Self.returnTabs.remove(self)
        nativeView?.onStateChange = nil
        nativeView?.onReturnToWebKit = nil
        nativeView?.close()
        nativeView?.removeFromSuperview()
        nativeView = nil
        nativeCanGoBack = false
        nativeCanGoForward = false
        bloodSession?.onStateChange = nil
        bloodSession?.close()
        bloodSession = nil
        bloodView?.removeFromSuperview()
        bloodView = nil
    }

    // MARK: - Navigation

    func load(_ url: URL) {
        pendingBloodRestore = false
        if usesAlternateEngine {
            clearDocument()
            if StartPage.isStartPage(url) {
                showsStartPage = true
                self.url = url
                pendingUserURL = nil
                failure = nil
                failedURL = nil
                isLoading = false
                didChange.send()
                return
            }
            showsStartPage = false
            startPageView = nil
            self.url = url
            pendingUserURL = url
            failedURL = nil
            failure = nil
            nativeView?.navigate(to: url)
            bloodSession?.navigate(to: url)
            didChange.send()
            return
        }
        clearDocument()
        if StartPage.isStartPage(url) {
            showsStartPage = true
            blankIsStartPage = true
            self.url = url
            pendingUserURL = nil
            failure = nil
            failedURL = nil
            isLoading = false
            didChange.send()
            return
        }
        if showsStartPage {
            showsStartPage = false
            startPageView = nil
        }
        self.url = url
        pendingUserURL = url
        failedURL = nil
        savedHibernationViewport = nil
        pendingRehydrationSnapshot = nil
        // A load the user asked for is a visit even while a restore is still
        // in flight.
        isRestoringDocument = false
        suppressesNextVisit = false
        if let loadedWebView {
            clearRehydrationScript(in: loadedWebView)
            TabRehydrationStore.shared.remove(forKey: id.uuidString)
            loadedWebView.load(URLRequest(url: url))
        } else {
            // Not shown yet: drop any stale restore state so the new URL wins.
            clearStoredInteractionState()
        }
        didChange.send()
    }

    /// Sets the page zoom, live on the current web view and remembered for the
    /// site (as one of `SiteSettings`' zoom steps), so a reload or a return to
    /// the page keeps it. `optionID` is a zoom step such as "1" or "1.25".
    func setPageZoom(_ optionID: String) {
        loadedWebView?.pageZoom = CGFloat(Double(optionID) ?? 1)
        guard let host = url.host, !host.isEmpty else { return }
        SiteSettings.shared.update { $0.set(optionID, for: host, in: .pageZoom) }
    }

    func reload() {
        if usesAlternateEngine {
            if showsStartPage { return }
            nativeView?.reload()
            bloodSession?.reload()
            return
        }
        if showsStartPage { return }
        // A document is fetched again from its address; the web view
        // underneath has nothing to do with it.
        if let document {
            let target = document.url
            clearDocument()
            load(target)
            return
        }
        // A failed load leaves nothing to reload, so retry the address itself.
        if failure != nil, let loadedWebView {
            let target = failedURL ?? url
            failure = nil
            pendingUserURL = target
            didChange.send()
            loadedWebView.load(URLRequest(url: target))
            return
        }
        loadedWebView?.reload()
    }
    /// Back from a document returns to the page under it, which is what
    /// WebKit still shows: the document was never in its history.
    func goBack() {
        if usesAlternateEngine {
            nativeView?.goBack()
            bloodSession?.goBack()
            return
        }
        if showsStartPage { return }
        if document != nil {
            clearDocument()
            if let webURL = loadedWebView?.url { url = webURL }
            pageTitle = loadedWebView?.title
            didChange.send()
            return
        }
        loadedWebView?.goBack()
    }
    func goForward() {
        if usesAlternateEngine {
            nativeView?.goForward()
            bloodSession?.goForward()
            return
        }
        loadedWebView?.goForward()
    }
    func stopLoading() {
        if usesAlternateEngine {
            nativeView?.stopLoading()
            bloodSession?.stopLoading()
            return
        }
        loadedWebView?.stopLoading()
    }

    fileprivate func makeChildTab(with configuration: WKWebViewConfiguration) -> Tab? {
        delegate?.tab(self, requestsNewTabWith: configuration)
    }

    fileprivate func pageDidClose(in webView: WKWebView) {
        guard webView === loadedWebView else { return }
        delegate?.tabDidRequestClose(self)
    }

    fileprivate func navigationStarted() {
        // A navigation that begins after the restore committed is the user's
        // own, whatever started it; only the restore itself is silent.
        if !isRestoringDocument { suppressesNextVisit = false }
        // A new page replaces whatever document was showing.
        let hadDocument = document != nil
        clearDocument()
        guard failure != nil || hadDocument else { return }
        failure = nil
        didChange.send()
    }

    // MARK: - Documents

    /// Starts showing the PDF at `url`, whose bytes arrive through
    /// `adoptInlineDownload`.
    func beginDocument(at url: URL) {
        inlineDownload = nil
        document = TabDocument(url: url, title: TabDocument.title(for: url), state: .loading)
        self.url = url
        pendingUserURL = nil
        failure = nil
        failedURL = nil
        isLoading = true
        let view = documentView ?? PDFDocumentView()
        documentView = view
        view.showLoading(url: url)
        didChange.send()
    }

    /// Takes a download with a delegate the caller made.
    func adoptInlineDownload(_ download: WKDownload, using fetch: InlinePDFDownload) {
        inlineDownload = fetch
        download.delegate = fetch
    }

    /// Takes the WebKit download that carries the document's bytes.
    func adoptInlineDownload(_ download: WKDownload, for url: URL) {
        let fetch = InlinePDFDownload(
            url: url,
            onFinish: { [weak self] file in self?.documentArrived(at: file, from: url) },
            onFail: { [weak self] error in self?.documentFailed(error, from: url) }
        )
        inlineDownload = fetch
        download.delegate = fetch
    }

    /// The document's bytes are on disk; show them, or say why not.
    func documentArrived(at file: URL, from url: URL) {
        guard document?.url == url else { return }
        guard let pdf = PDFDocument(url: file) else {
            documentFailed(TabDocument.Failure.unreadable, from: url)
            return
        }
        document?.state = .ready(fileURL: file, pageCount: pdf.pageCount)
        isLoading = false
        documentView?.show(pdf, fileURL: file)
        didChange.send()
        // A document is a visit like any page.
        reportedVisitURL = url
        delegate?.tab(self, didVisit: url, title: displayTitle)
    }

    func documentFailed(_ error: any Error, from url: URL) {
        guard document?.url == url else { return }
        document?.state = .failed(error.localizedDescription)
        isLoading = false
        documentView?.showFailure("Could not open the PDF: \(error.localizedDescription)")
        didChange.send()
    }

    /// Drops the document and its temporary file; the web view underneath
    /// becomes the tab's content again.
    func clearDocument() {
        guard let document else { return }
        if case .ready(let file, _) = document.state {
            try? FileManager.default.removeItem(at: file.deletingLastPathComponent())
        }
        self.document = nil
        inlineDownload = nil
        documentView?.removeFromSuperview()
        documentView = nil
        isLoading = loadedWebView?.isLoading ?? false
    }

    fileprivate func navigationCommitted() {
        if isRestoringDocument {
            isRestoringDocument = false
            suppressesNextVisit = true
        }
        pendingUserURL = nil
        didChange.send()
    }

    fileprivate func navigationFailed(_ error: any Error) {
        // `url` has already reverted to the previous page by the time a
        // provisional failure arrives, so the address that actually failed has
        // to come from the error itself.
        let attempted = (error as NSError).userInfo[NSURLErrorFailingURLErrorKey] as? URL
            ?? pendingUserURL
            ?? url
        guard let failure = NavigationFailure(error, url: attempted) else { return }

        self.failure = failure
        self.failedURL = attempted
        pendingUserURL = attempted
        isLoading = false
        isRestoringDocument = false
        suppressesNextVisit = false
        didChange.send()
    }

    fileprivate func reportVisit() {
        if suppressesNextVisit {
            suppressesNextVisit = false
            return
        }
        // Only real web pages belong in history; `about:` and `data:` do not.
        guard let scheme = url.scheme, scheme == "http" || scheme == "https" else { return }
        reportedVisitURL = url
        let title = displayTitle
        delegate?.tab(self, didVisit: url, title: title)

        // The page's text goes to the full-text index once per page, not
        // once per reload: a page reloaded every thirty seconds would
        // otherwise pull its whole body over and re-index it each time.
        if !isPrivate, url != lastIndexedURL || Date.now.timeIntervalSince(lastIndexedAt) > 300 {
            lastIndexedURL = url
            lastIndexedAt = .now
            let script = "(function() { var b = document.body; if (!b) return ''; var t = b.innerText || b.textContent || ''; return t.length > 65536 ? t.slice(0, 65536) : t; })()"
            currentWebView?.evaluateJavaScript(script) { [weak self, weak delegate] result, _ in
                guard let self, let text = result as? String, !text.isEmpty else { return }
                delegate?.tab(self, didExtractContent: text, for: url, title: title)
            }
        }
    }
}

/// Holds the WebKit delegate conformances off `Tab` itself, so `Tab` stays a
/// plain Swift class rather than an `NSObject` subclass.
private final class TabNavigationHandler: NSObject, WKUIDelegate, WKNavigationDelegate {
    private weak var tab: Tab?

    /// URLs of `<a download>` clicks that have been allowed to load so the
    /// response can be turned into a download.
    ///
    /// Returning `.download` from the *action* policy is the documented way to
    /// download a `download`-attribute link, but on macOS 26 WebKit accepts
    /// that policy and then quietly does nothing: no request, no `didBecome`.
    /// Allowing the load and converting the *response* instead works, and is
    /// also what happens for a plain link to a non-displayable file. Recording
    /// the URL here lets the response honour the attribute even when the file
    /// is one the browser could have shown inline.
    private var pendingDownloadURLs: Set<URL> = []

    /// PDF responses turned into downloads so the tab can show them itself.
    private var pendingDocumentURLs: Set<URL> = []

    init(tab: Tab) {
        self.tab = tab
    }

    @MainActor
    func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        // A site set to block pop-ups gets nothing back, which WebKit reports
        // to the page as the window failing to open.
        guard SiteSettings.shared.allowsPopups(for: webView.url) else { return nil }
        // WebKit performs the navigation itself once we hand back a web view
        // built from its configuration, so nothing is loaded here.
        guard let child = tab?.makeChildTab(with: configuration) else { return nil }
        return child.webView()
    }

    /// `window.close()` from a script-opened page (such as an OAuth callback
    /// popup handing control back to its opener).
    @MainActor
    func webViewDidClose(_ webView: WKWebView) {
        tab?.pageDidClose(in: webView)
    }

    /// `<input type="file">`, attach buttons and upload areas.
    @MainActor
    func webView(
        _ webView: WKWebView,
        runOpenPanelWith parameters: WKOpenPanelParameters,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping @MainActor ([URL]?) -> Void
    ) {
        FileUploadPanel.run(parameters, for: webView, completion: completionHandler)
    }

    @MainActor
    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor () -> Void) {
        PageDialogs.alert(message, frame: frame, in: webView, completion: completionHandler)
    }

    @MainActor
    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor (Bool) -> Void) {
        PageDialogs.confirm(message, frame: frame, in: webView, completion: completionHandler)
    }

    @MainActor
    func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String, defaultText: String?,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor (String?) -> Void) {
        PageDialogs.prompt(prompt, defaultText: defaultText, frame: frame, in: webView, completion: completionHandler)
    }

    /// `window.print()`, and with it a site's own Print button.
    @MainActor
    @objc(_webView:printFrame:pdfFirstPageSize:completionHandler:)
    func webView(_ webView: WKWebView, printFrame frame: AnyObject, pdfFirstPageSize: CGSize, completionHandler: @escaping @MainActor () -> Void) {
        PagePrinting.printFromPage(webView, frame: frame, completion: completionHandler)
    }

    @MainActor
    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        tab?.navigationStarted()
    }

    @MainActor
    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        // Zoom is a property of the web view, not the navigation, so it is
        // set once the new page is the one on screen.
        webView.pageZoom = SiteSettings.shared.pageZoom(for: webView.url, spaceDefault: tab?.overrides?.defaultZoom)
        tab?.navigationCommitted()
    }

    @MainActor
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        BoostCoordinator.shared.apply(to: webView)
        tab?.restoreHibernationViewport(in:webView)
        tab?.reportVisit()
    }

    @MainActor
    func webView(
        _ webView: WKWebView,
        didFailProvisionalNavigation navigation: WKNavigation!,
        withError error: any Error
    ) {
        tab?.navigationFailed(error)
    }

    @MainActor
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) {
        tab?.navigationFailed(error)
    }

    @MainActor
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        tab?.contentProcessDidTerminate(in: webView)
    }

    private static func isSplitLinkChord(_ flags: NSEvent.ModifierFlags) -> Bool {
        let considered: NSEvent.ModifierFlags = [.command, .option, .control, .shift]
        let masked = flags.intersection(considered)
        return masked == [.option, .shift] || masked == [.option, .command] || masked == [.control, .option]
    }

    /// `<a download>` and anything else WebKit marks as a download before the
    /// navigation starts.
    @MainActor
    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        preferences: WKWebpagePreferences,
        decisionHandler: @escaping @MainActor (WKNavigationActionPolicy, WKWebpagePreferences) -> Void
    ) {
        // Modifier-click (Option-Shift or Option-Command) opens the link in the other split pane,
        // or splits the tab side-by-side if not already in a split.
        if navigationAction.navigationType == .linkActivated,
           let url = navigationAction.request.url,
           Self.isSplitLinkChord(navigationAction.modifierFlags),
           GlanceInvocation.isPermittedTarget(url) {
            decisionHandler(.cancel, preferences)
            if let tab {
                tab.delegate?.tab(tab, requestsOpenInSplit: url)
            }
            return
        }

        // Option-click on a link opens a glance instead of navigating. Decided
        // here because this is the only place that sees the modifier flags and
        // the destination before anything is loaded.
        if GlanceLinkMonitor.shared.intercept(navigationAction) {
            decisionHandler(.cancel, preferences)
            return
        }
        let url = navigationAction.request.url
        let sites = SiteSettings.shared
        // A link into another app: mailto, a meeting client, a music app.
        // The page's site decides whether it may hand off.
        if let url, let scheme = url.scheme?.lowercased(), !Self.webSchemes.contains(scheme) {
            handOff(url, from: webView.url)
            decisionHandler(.cancel, preferences)
            return
        }
        // Enterprise corporate policy URL filtering
        if let url,
           navigationAction.targetFrame?.isMainFrame ?? true,
           EnterprisePolicyManager.shared.isURLBlocked(url) {
            decisionHandler(.cancel, preferences)
            tab?.showBlockedByPolicy(url: url)
            return
        }
        // An extension's redirect or header rule. WebKit's content matcher can
        // do neither, so they are settled here, where a navigation can still
        // be cancelled and re-issued. A subresource never reaches this point,
        // which is why those rules are reported as page-and-frame only.
        if let identity = tab?.identity, DeclarativeNetRequestService.shared.hasNavigationRules {
            switch DeclarativeNetRequestService.shared.navigationDecision(
                request: navigationAction.request,
                isMainFrame: navigationAction.targetFrame?.isMainFrame ?? true,
                pageURL: webView.url,
                identity: identity
            ) {
            case .block:
                decisionHandler(.cancel, preferences)
                return
            case .replace(let replacement):
                decisionHandler(.cancel, preferences)
                webView.load(replacement)
                return
            case .proceed:
                break
            }
        }
        if navigationAction.targetFrame?.isMainFrame ?? true,
           let url, Settings.shared.trackerRemoval.applies(isPrivate: tab?.isPrivate ?? false),
           let cleaned = TrackingParameters.cleaned(url) {
            // The same page without the parameters that only say where the
            // visit came from. Cancelled and reloaded clean; the clean
            // address has nothing left to strip, so this cannot loop.
            decisionHandler(.cancel, preferences)
            webView.load(URLRequest(url: cleaned))
            return
        }
        if navigationAction.targetFrame?.isMainFrame ?? true {
            // The per-site choices that ride on the navigation itself.
            preferences.allowsContentJavaScript = sites.allowsJavaScript(for: url)
            preferences.preferredContentMode = sites.prefersMobile(for: url) ? .mobile : .desktop
            NativeFingerprintingProtection.set(
                Settings.shared.antiFingerprintingEnabled && sites.usesAntiFingerprinting(for: url), in: preferences
            )
            // A per-site choice first, then the space's, then WebKit's own.
            webView.customUserAgent = sites.userAgent(for: url) ?? tab?.overrides?.userAgent
            ContentBlocker.shared.applySiteChoice(for: url, to: webView.configuration.userContentController)
            SitePolicy.shared.apply(for: url, to: webView.configuration.userContentController, spaceIdentity: tab?.identity)
            BoostCoordinator.shared.apply(for: url, to: webView.configuration.userContentController)
        }
        if navigationAction.shouldPerformDownload {
            guard sites.allowsDownloads(for: url) else {
                decisionHandler(.cancel, preferences)
                return
            }
            // Allowed to load, then converted in the response (see
            // `pendingDownloadURLs`). Anchored on the main frame only; a
            // sub-frame download attribute is honoured by the response's own
            // disposition, not tracked here.
            // WebKit will not load a data: URL as a page, so allowing it never
            // reaches a response to convert and the click did nothing. Here
            // the action's own download policy works, with the page's name.
            if url?.scheme?.lowercased() == "data" {
                decisionHandler(.download, preferences)
                return
            }
            if let url, navigationAction.targetFrame?.isMainFrame ?? true {
                pendingDownloadURLs.insert(url)
            }
            decisionHandler(.allow, preferences)
            return
        }
        decisionHandler(DownloadManager.shared.policy(for: navigationAction), preferences)
    }

    private static let webSchemes: Set<String> = ["http", "https", "about", "blob", "data", "file", "javascript", "ws", "wss"]

    /// Opens a link in whatever app claims its scheme, as the page's site
    /// allows: outright, after asking, or not at all.
    @MainActor
    private func handOff(_ url: URL, from page: URL?) {
        switch SiteSettings.shared.permission(.externalApps, for: page) {
        case .deny:
            return
        case .allow:
            NSWorkspace.shared.open(url)
        case .ask:
            let app = NSWorkspace.shared.urlForApplication(toOpen: url)
                .map { FileManager.default.displayName(atPath: $0.path(percentEncoded: false)) }
            let alert = NSAlert()
            alert.messageText = app.map { "Open \u{201c}\($0)\u{201d}?" } ?? "Open this link in another app?"
            alert.informativeText = "\(page?.host() ?? "This page") wants to open \(url.absoluteString)."
            alert.addButton(withTitle: "Open")
            alert.addButton(withTitle: "Cancel")
            if alert.runModal() == .alertFirstButtonReturn { NSWorkspace.shared.open(url) }
        }
    }

    /// Camera and microphone, as the page's site allows. Ask leaves the
    /// prompt to WebKit, which is what the system dialog is for.
    @MainActor
    func webView(
        _ webView: WKWebView,
        requestMediaCapturePermissionFor origin: WKSecurityOrigin,
        initiatedByFrame frame: WKFrameInfo,
        type: WKMediaCaptureType,
        decisionHandler: @escaping @MainActor (WKPermissionDecision) -> Void
    ) {
        let page = webView.url
        let sites = SiteSettings.shared
        var permissions: [SiteSettings.Permission] = []
        switch type {
        case .camera: permissions = [sites.permission(.camera, for: page)]
        case .microphone: permissions = [sites.permission(.microphone, for: page)]
        case .cameraAndMicrophone: permissions = [sites.permission(.camera, for: page), sites.permission(.microphone, for: page)]
        @unknown default: permissions = [.ask]
        }
        if permissions.contains(.deny) {
            decisionHandler(.deny)
        } else if permissions.allSatisfy({ $0 == .allow }) {
            decisionHandler(.grant)
        } else {
            decisionHandler(.prompt)
        }
    }

    /// A certificate WebKit would refuse is accepted on a site whose
    /// certificate check is off. Nowhere else.
    @MainActor
    func webView(
        _ webView: WKWebView,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping @MainActor (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = challenge.protectionSpace.serverTrust,
              !SiteSettings.shared.checksCertificates(for: webView.url ?? URL(string: "https://\(challenge.protectionSpace.host)"))
        else {
            completionHandler(.performDefaultHandling, nil)
            return
        }
        completionHandler(.useCredential, URLCredential(trust: trust))
    }

    /// A response WebKit cannot render, or one the server marked
    /// `Content-Disposition: attachment`, becomes a download instead of a page.
    @MainActor
    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationResponse: WKNavigationResponse,
        decisionHandler: @escaping @MainActor (WKNavigationResponsePolicy) -> Void
    ) {
        // A `<a download>` click that was allowed through to here becomes a
        // download whatever its type, because the page asked for one.
        let responseURL = navigationResponse.response.url
        if let responseURL, pendingDownloadURLs.remove(responseURL) != nil {
            decisionHandler(.download)
            return
        }
        // A PDF for the tab itself: shown in Barc's viewer unless the
        // site's setting says otherwise. The bytes come as a download of this
        // same response, which is the one fetch that carries the tab's cookies.
        if let tab, let responseURL, PDFViewing.isPDF(navigationResponse) {
            switch SiteSettings.shared.pdfHandling(for: responseURL) {
            case .viewer, .preview:
                pendingDocumentURLs.insert(responseURL)
                tab.beginDocument(at: responseURL)
                decisionHandler(.download)
                return
            case .download:
                guard SiteSettings.shared.allowsDownloads(for: responseURL) else {
                    decisionHandler(.cancel)
                    return
                }
                decisionHandler(.download)
                return
            case .webkit:
                break
            }
        }
        let policy = DownloadManager.shared.policy(for: navigationResponse)
        if policy == .download, !SiteSettings.shared.allowsDownloads(for: responseURL) {
            decisionHandler(.cancel)
            return
        }
        decisionHandler(policy)
    }

    @MainActor
    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
        DownloadManager.shared.adopt(download)
    }

    /// "Download Image" and "Download Linked File" on WebKit's own context
    /// menu. WebKit hands those downloads to this private navigation-delegate
    /// method; with nothing answering, each had no delegate and was dropped.
    @MainActor
    @objc(_webView:contextMenuDidCreateDownload:)
    func webView(_ webView: WKWebView, contextMenuDidCreate download: WKDownload) {
        DownloadManager.shared.adopt(download)
    }

    @MainActor
    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
        if let tab, let url = navigationResponse.response.url, pendingDocumentURLs.remove(url) != nil {
            if SiteSettings.shared.pdfHandling(for: url) == .preview {
                // Fetched the same way, then handed to whatever opens PDFs;
                // the tab goes back to the page it was on.
                let fetch = InlinePDFDownload(
                    url: url,
                    onFinish: { [weak tab] file in
                        tab?.clearDocument()
                        tab?.goBack()
                        NSWorkspace.shared.open(file)
                    },
                    onFail: { [weak tab] error in tab?.documentFailed(error, from: url) }
                )
                tab.adoptInlineDownload(download, using: fetch)
            } else {
                tab.adoptInlineDownload(download, for: url)
            }
            return
        }
        DownloadManager.shared.adopt(download)
    }
}

extension Notification.Name {
    static let tabMediaStateDidChange = Notification.Name("tabMediaStateDidChange")
}

