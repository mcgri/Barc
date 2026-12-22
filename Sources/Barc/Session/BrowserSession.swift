// Modified for Barc: Arc import, session restoration and profile isolation, 2026-10-23.
// Modified for Barc: nested folder duplication and promotion with profile preservation, 2026-10-24.
// Modified for Barc: complete split archives and restoration, 2026-10-25.
// Modified for Barc: new tabs open at the top of Today, 2026-10-25.
import AppKit
import Combine
import WebKit

/// The browser's model root: every Space, every Tab, and which of each is
/// showing. It is the only place the model is mutated, so it is also the only
/// place changes are announced, and the seam where persistence plugs in.
///
/// Views subscribe to `changes` and refresh the smallest thing they can. A
/// coarse `objectWillChange`-style signal would reload the whole sidebar on
/// every keystroke of a page title.
@MainActor
final class BrowserSession {
    /// Private query choices live only for this session, never in preferences.
    private var privateFolderCommands: [UUID:FolderCommandHistory] = [:]
    enum Change {
        /// The set of spaces, or which space is active, changed.
        case spaces
        /// The active space's tab list changed (added, removed, reordered).
        case tabs
        /// A different tab became active.
        case activeTab
        /// One tab's displayed state changed.
        case tab(Tab)
        /// The bookmark list changed.
        case bookmarks
        /// A tab group or a pinned site changed. The sidebar's structure, not
        /// just its contents, has to be rebuilt.
        case structure
    }

    let changes = SessionChangeStream()

    /// How the session tells the user something happened somewhere they are not
    /// looking. Set by the window; nil in tests and before a window exists, so
    /// a toast stays a side effect the model can do without.
    var showToast: ((Toast) -> Void)?

    /// A page finished loading in a tab. Fired before history decides whether
    /// to record it, so rules see private tabs too.
    var onVisit: ((Tab, URL) -> Void)?

    /// Rules that decide which space a URL opens in. Loaded once; inert until
    /// the user writes a rule.
    let routing: SpaceRoutingService

    /// Keeps live folders' contents up to date. Owned here because the sidebar
    /// draws its state and the application services its requests, and both need
    /// the same instance.
    let liveFolders:LiveFolderManager

    private(set) var spaces: [Space] = []
    private(set) var profiles: [BrowserProfile] = []
    private(set) var activeSpaceID: Space.ID
    private(set) var bookmarks: [Bookmark] = []

    private let mainDatabase: BrowserDatabase?
    private var identityDatabases: [Space.Identity: BrowserDatabase] = [:]
    private var database: BrowserDatabase? { database(for: activeSpace.identity) }

    /// Profiles have separate history and bookmarks as well as website stores.
    /// A failed profile database must never fall back to another identity's data.
    func database(for identity: Space.Identity) -> BrowserDatabase? {
        guard let mainDatabase, !identity.isPrivate else { return nil }
        if identity == .standard { return mainDatabase }
        if let cached = identityDatabases[identity] { return cached }
        guard case .isolated(let id) = identity else { return nil }
        let directory = mainDatabase.fileURL.deletingLastPathComponent().appending(path: "Profiles/" + id.uuidString.lowercased())
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let created = try BrowserDatabase(path: directory.appending(path: "browser.sqlite"))
            identityDatabases[identity] = created
            return created
        } catch {
            return nil
        }
    }
    private let sessionStore: SessionStore
    private let archiveStore: ArchiveStore
    private var archiveDirty = false
    private let settings: Settings
    let searchSuggestions:SearchSuggestions?
    private var tabSubscriptions: [Tab.ID: AnyCancellable] = [:]
    private struct SplitUndoState: Sendable {
        let spaceID: Space.ID
        let splits: SplitCollection
        let activeTabID: Tab.ID?
    }
    private var lastSplitUndoState: SplitUndoState?
    private var saveTask: Task<Void, Never>?

    /// Writing on every keystroke of a page title would be wasteful; a short
    /// delay collapses a burst of changes into one write.
    private static let saveDelay = Duration.seconds(1)

    init(database: BrowserDatabase?, sessionStore: SessionStore = SessionStore(), settings: Settings = .shared,
         routing: SpaceRoutingService = SpaceRoutingService(),searchSuggestions:SearchSuggestions? = .shared) {
        self.mainDatabase = database
        self.searchSuggestions = searchSuggestions
        self.sessionStore = sessionStore
        self.archiveStore = ArchiveStore(fileURL: ArchiveStore.siblingURL(forSessionFile: sessionStore.fileURL))
        self.settings = settings
        self.routing = routing
        let liveStore:LiveFolderStore = sessionStore.fileURL.standardizedFileURL == AppPaths.sessionFile.standardizedFileURL
            ? .shared : LiveFolderStore(fileURL:sessionStore.fileURL.deletingPathExtension().appendingPathExtension("live-folders.json"))
        self.liveFolders = LiveFolderManager(store:liveStore)

        // Drain temporary decoder objects before constructing the tab models.
        let restored = settings.restoresSession ? autoreleasepool { sessionStore.load() } : nil

        if let restored, let spaces = Self.spaces(from: restored), !spaces.isEmpty {
            self.spaces = spaces
            let index = min(max(restored.activeSpaceIndex, 0), spaces.count - 1)
            self.activeSpaceID = spaces[index].id
            // Restore out-of-line LZ4 archive plus any legacy inline `archivedTabs`
            // from `session.json`, seamlessly migrating old sessions on the next save.
            struct ArchiveDedupKey: Hashable {
                let spaceID: UUID
                let url: String
                let archivedAt: TimeInterval
                let importedSourceID: String?
            }
            var loadedArchive: [ArchivedTab] = []
            var seenArchiveKeys: Set<ArchiveDedupKey> = []
            if let sidecar = autoreleasepool(invoking: { archiveStore.load() }) {
                let validSpaceIDs = Set(spaces.map(\.id))
                for space in spaces where validSpaceIDs.contains(space.id) && !space.isPrivate {
                    for stored in sidecar[space.id] ?? [] {
                        let key = ArchiveDedupKey(
                            spaceID: space.id,
                            url: stored.tab.url.absoluteString,
                            archivedAt: stored.archivedAt.timeIntervalSinceReferenceDate,
                            importedSourceID: stored.tab.importedSourceID
                        )
                        if seenArchiveKeys.insert(key).inserted {
                            loadedArchive.append(ArchivedTab(stored: stored, spaceID: space.id))
                        }
                    }
                }
            }
            var hadInlineLegacy = false
            for (space, stored) in zip(spaces, restored.spaces) {
                for item in stored.archivedTabs ?? [] {
                    hadInlineLegacy = true
                    let key = ArchiveDedupKey(
                        spaceID: space.id,
                        url: item.tab.url.absoluteString,
                        archivedAt: item.archivedAt.timeIntervalSinceReferenceDate,
                        importedSourceID: item.tab.importedSourceID
                    )
                    if seenArchiveKeys.insert(key).inserted {
                        loadedArchive.append(ArchivedTab(stored: item, spaceID: space.id))
                    }
                }
            }
            self.archivedTabs = loadedArchive
            self.archiveDirty = hadInlineLegacy
            for space in spaces {
                for tab in space.tabs { adopt(tab) }
                // A private space is saved without its tabs, so it comes back
                // with one fresh one rather than as an empty list.
                if space.tabs.isEmpty {
                    insert(Tab(url: settings.newTabURL(isPrivate: space.isPrivate), identity: space.identity), into: space, at: 0, select: true)
                }
            }
        } else {
            // The first space keeps WebKit's default store, so anything browsed
            // before spaces had their own identity is still signed in.
            let personal = Space(name: "Personal", identity: .standard, theme: .blue)
            self.spaces = [personal]
            self.activeSpaceID = personal.id
            newTab()
        }

        profiles = Self.profileList(from: restored, spaces: self.spaces)
        for profile in profiles { for tab in profile.favoriteTabs { adopt(tab) } }
        liveFolders.delegate = self
        liveFolders.profileGitHubFetch = { [weak self] folderID,configuration in
            guard let self,let owner = spaces.first(where:{ $0.group(withID:folderID)?.isLive == true }),!owner.isPrivate else { return .blocked(.authenticationRequired) }
            let profile = owner.profile
            let outcome = await GitHubProfileFetcher.fetch(configuration,identity:profile.identity)
            guard spaces.contains(where:{ $0 === owner }),owner.profile === profile,owner.group(withID:folderID)?.isLive == true else { return .blocked(.authenticationRequired) }
            return outcome
        }
        loadBookmarks()

        NetworkConfigManager.shared.spaceProxyResolver = { [weak self] identity in
            self?.profiles.first(where: { $0.identity == identity })?.preferences.customProxy
        }
        // A tab knows its identity, not its space; this is how it asks for
        // the space's user agent and starting zoom.
        Tab.spaceOverrides = { [weak self] identity in
            guard let profile = self?.profiles.first(where: { $0.identity == identity }) else { return nil }
            return Tab.SpaceOverrides(userAgent: profile.preferences.userAgent, defaultZoom: profile.preferences.defaultZoom)
        }
    }

    // MARK: - Spaces

    var activeSpace: Space {
        spaces.first { $0.id == activeSpaceID } ?? spaces[0]
    }

    var activeTab: Tab? { activeSpace.activeTab }

    @discardableResult
    func addProfile(named name: String) -> BrowserProfile? {
        let name = String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(64))
        guard !name.isEmpty else { return nil }
        let profile = BrowserProfile(name: name, identity: .makeIsolated())
        profile.hasCustomName = true
        profiles.append(profile)
        changes.send(.spaces)
        scheduleSave()
        return profile
    }

    func renameProfile(_ profile: BrowserProfile, to rawName: String) {
        let name = String(rawName.trimmingCharacters(in: .whitespacesAndNewlines).prefix(64))
        guard profiles.contains(where: { $0 === profile }), !name.isEmpty, name != profile.name else { return }
        profile.name = name
        profile.hasCustomName = true
        changes.send(.spaces)
        scheduleSave()
    }

    /// Rebinds the layout's pages to an existing identity. WebKit state never
    /// crosses the profile seam: the old profile keeps its data and Favorites.
    @discardableResult
    func assignProfile(_ profile: BrowserProfile, to space: Space) -> Bool {
        guard spaces.contains(where: { $0 === space }), profiles.contains(where: { $0 === profile }),
              !space.isPrivate, !profile.identity.isPrivate, space.profile !== profile else { return false }
        let oldProfile = space.profile
        // Recently closed and archived pages also belong to their old login
        // context. Retain their URLs and metadata, never its opaque WebKit state.
        closedTabs = closedTabs.map { record in
            guard record.spaceID == space.id else { return record }
            var stored = record.snapshot; stored.interactionState = nil; stored.hibernationViewport = nil
            return ClosedTab(id: record.id, snapshot: stored, spaceID: record.spaceID, closedAt: record.closedAt)
        }
        closedWindows = closedWindows.map { record in
            guard record.spaceID == space.id else { return record }
            let tabs = record.tabs.map { stored in var copy = stored; copy.interactionState = nil; copy.hibernationViewport = nil; return copy }
            return ClosedWindow(id: record.id, title: record.title, spaceID: record.spaceID, tabs: tabs,
                closedAt: record.closedAt, splits:record.splits,focusedTabIndex:record.focusedTabIndex)
        }
        for index in archivedTabs.indices where archivedTabs[index].spaceID == space.id {
            archivedTabs[index].snapshot.interactionState = nil; archivedTabs[index].snapshot.hibernationViewport = nil
        }
        let selected = space.workspaceTabs.firstIndex { $0.id == space.activeTabID }
        let snapshots = space.workspaceTabs.map { tab -> SessionSnapshot.Tab in
            var stored = tab.snapshot()
            stored.interactionState = nil; stored.hibernationViewport = nil
            return stored
        }
        for tab in space.workspaceTabs { _ = space.remove(tab); forget(tab) }
        space.useProfile(profile)
        for stored in snapshots {
            let tab = Tab(restoring: stored, identity: profile.identity); adopt(tab)
            space.insert(tab, at: space.workspaceTabs.count)
        }
        if space.workspaceTabs.isEmpty {
            let tab = Tab(url: settings.newTabURL(isPrivate: false), identity: profile.identity); adopt(tab)
            space.insert(tab, at: 0); space.setActiveTabID(tab.id)
        } else { space.setActiveTabID(space.workspaceTabs[min(selected ?? 0, space.workspaceTabs.count - 1)].id) }
        space.splits = SplitCollection()
        if !spaces.contains(where: { $0.profile === oldProfile }) {
            for tab in oldProfile.favoriteTabs { tab.unload() }
        }
        if activeSpace === space { bookmarks = []; changes.send(.bookmarks); loadBookmarks() }
        changes.send(.spaces); changes.send(.structure); changes.send(.tabs); changes.send(.activeTab)
        scheduleSave()
        return true
    }

    private func space(containing tab: Tab) -> Space? {
        if activeSpace.index(of: tab) != nil { return activeSpace }
        return spaces.first { $0.index(of: tab) != nil }
    }

    private func repairSelections(for profile: BrowserProfile) {
        for space in spaces where space.profile === profile {
            if space.tabs.isEmpty {
                insert(Tab(url: settings.newTabURL(isPrivate: space.isPrivate), identity: profile.identity), into: space, at: 0, select: true)
            } else if space.activeTab == nil { space.setActiveTabID(space.tabs.first?.id) }
        }
    }

    private static func profileList(from snapshot: SessionSnapshot?, spaces: [Space]) -> [BrowserProfile] {
        var result: [BrowserProfile] = []
        for space in spaces where !result.contains(where: { $0.identity == space.identity }) { result.append(space.profile) }
        for stored in snapshot?.profiles ?? [] {
            let profile = BrowserProfile.restore(stored)
            if !result.contains(where: { $0.identity == profile.identity }) { result.append(profile) }
        }
        return result
    }

    private func reconcileProfiles() {
        for space in spaces {
            if let existing = profiles.first(where: { $0.identity == space.identity }) {
                guard existing !== space.profile else { continue }
                let activeFavorite = space.activeTab?.pinnedSiteID == nil ? nil : space.activeTab
                let incomingFavorites = space.profile.favoriteTabs
                let originalSplits = space.splits
                var bindings = Dictionary(uniqueKeysWithValues:space.workspaceTabs.map { ($0.id,$0.id) })
                existing.mergeFavorites(from: space.profile)
                space.useProfile(existing)
                // Coalesce identical old copies. If a copy was on another
                // page or had different notes, keep it as an ordinary tab.
                for tab in incomingFavorites {
                    space.insert(tab, at: space.workspaceTabs.count)
                    let canonical = tab.pinnedSiteID.flatMap { id in
                        existing.favoriteTabs.first { $0.pinnedSiteID == id && $0.pinnedMemberID == tab.pinnedMemberID }
                    }
                    bindings[tab.id] = canonical?.id ?? tab.id
                }
                var rebound = SplitCollection()
                rebound.copyCompleteGroups(from:originalSplits,mapping:bindings)
                space.splits = rebound
                if let active = activeFavorite,let id = bindings[active.id] { space.setActiveTabID(id) }
            } else { profiles.append(space.profile) }
        }
        let liveIDs = Set(allTabs.map(\.id))
        for id in Array(tabSubscriptions.keys) where !liveIDs.contains(id) { tabSubscriptions[id] = nil }
        for space in spaces where space.look.favoritesHintDismissed && space.profile.preferences.favoritesHintDismissed == nil {
            space.profile.preferences.favoritesHintDismissed = true
        }
    }

    func dismissFavoritesHint(in space: Space) {
        guard spaces.contains(where: { $0 === space }), space.profile.preferences.favoritesHintDismissed != true else { return }
        space.profile.preferences.favoritesHintDismissed = true
        changes.send(.structure)
        scheduleSave()
    }

    @discardableResult
    func enrichArcFavoritesHint(_ dismissed: Bool, for identity: Space.Identity) -> Bool {
        guard !identity.isPrivate, let profile = profiles.first(where: { $0.identity == identity }),
              profile.preferences.favoritesHintDismissed == nil else { return false }
        profile.preferences.favoritesHintDismissed = dismissed
        changes.send(.structure)
        scheduleSave()
        return true
    }

    /// Adds a space with an identity of its own: fresh cookies, no logins.
    ///
    /// - Parameters:
    ///   - isPrivate: nothing the space browses is written to disk, and its
    ///     tabs are not saved.
    ///   - theme: the colour, or nil for the next one no space is using, so
    ///     two spaces made in a row are told apart without a visit to Settings.
    @discardableResult
    func addSpace(
        named name: String,
        isPrivate: Bool = false,
        theme: SpaceTheme? = nil,
        icon: SpaceIcon = .automatic,
        profile: BrowserProfile? = nil
    ) -> Space {
        // Held to the limit here rather than at each caller: a name reaches
        // this from a sheet, from Settings, from the menu bar and from the
        // companion iPhone, and only one of those is a text field we control.
        let existing = !isPrivate ? profile.flatMap { candidate in profiles.first { $0 === candidate && !$0.identity.isPrivate } } : nil
        let space = Space(
            name: Space.clampName(name),
            identity: existing?.identity ?? (isPrivate ? .makeEphemeral() : .makeIsolated()),
            profile: existing,
            theme: theme ?? nextUnusedTheme()
        )
        space.icon = icon
        spaces.append(space)
        if !profiles.contains(where: { $0 === space.profile }) { profiles.append(space.profile) }
        activeSpaceID = space.id
        changes.send(.spaces)
        newTab()
        return space
    }

    /// The first colour in the palette that no space has, or the default when
    /// every one is taken. `neutral` is an opt-out rather than a colour, so it
    /// is never handed out.
    func nextUnusedTheme() -> SpaceTheme {
        let taken = Set(spaces.map(\.theme))
        return SpaceTheme.palette.first { $0 != .neutral && !taken.contains($0) } ?? .default
    }

    /// Puts an emoji, a symbol or a picture on a space -- or takes it off.
    ///
    /// The picture the space was carrying is deleted as it is replaced. These
    /// files are owned by the icon that names them and referred to by nothing
    /// else, so one no space points at is a file nothing will ever draw.
    func setIcon(_ icon: SpaceIcon, for space: Space) {
        let alreadyCustomized = space.look.spaceIconWasCustomized
        space.look.spaceIconWasCustomized = true
        guard space.icon != icon else {
            if !alreadyCustomized { scheduleSave() }
            return
        }
        if let old = space.icon.customFileName, old != icon.customFileName {
            SpaceIconStore.shared.remove(named: old)
        }
        space.icon = icon
        changes.send(.spaces)
        scheduleSave()
    }

    /// Recolours a space. Every window showing it repaints, which is the whole
    /// point of the setting, so this reports through `.spaces` exactly as a
    /// rename does.
    func setTheme(_ theme: SpaceTheme, for space: Space) {
        // Picking a solid swatch clears a gradient: they are the same setting,
        // and the swatch is the later word.
        let clearsGradient = space.look.gradient != nil
        guard theme != space.theme || clearsGradient || space.look.importedChrome != nil || space.look.sidebarTheme != nil else { return }
        space.theme = theme
        if clearsGradient || space.look.importedChrome != nil || space.look.sidebarTheme != nil {
            var look = space.look
            look.sidebarTheme = nil
            look.gradient = nil
            look.importedChrome = nil
            look.importedChromeWasCustomized = true
            space.look = look
        }
        changes.send(.spaces)
        scheduleSave()
    }

    /// Changes the rim a space draws around the window. Reported the same
    /// way as a recolour, for the same reason.
    func setBorder(_ border: WindowBorder, for space: Space) {
        guard border != space.border else { return }
        space.border = border
        changes.send(.spaces)
        scheduleSave()
    }

    /// Changes how a space looks and behaves. A change of fonts reaches the
    /// space's open pages at once, and every page made for it from now on.
    func setLook(_ look: SpaceLook, for space: Space) {
        guard look != space.look else { return }
        var look = look
        if look.importedChrome == space.look.importedChrome,
           look.customColorHex != space.look.customColorHex || look.gradient != space.look.gradient {
            look.importedChrome = nil
            look.importedChromeWasCustomized = true
        }
        if look.sidebarTheme == space.look.sidebarTheme,
           look.customColorHex != space.look.customColorHex || look.gradient != space.look.gradient { look.sidebarTheme = nil }
        let fontsChanged = look.fonts != space.look.fonts
        space.look = look
        if fontsChanged {
            WebEnvironment.shared.setFonts(look.fonts, for: space.identity)
            for tab in space.tabs { tab.applyFonts(look.fonts) }
        }
        changes.send(.spaces)
        scheduleSave()
    }

    /// Washes a space with a gradient, or clears it back to the solid theme.
    /// The gradient supersedes the theme colour wherever the chrome is washed.
    func setSpaceGradient(_ gradient: SpaceGradient?, for space: Space) {
        guard space.look.gradient != gradient || space.look.sidebarTheme != nil else { return }
        var look = space.look
        look.sidebarTheme = nil
        look.gradient = gradient
        look.importedChrome = nil
        look.importedChromeWasCustomized = true
        space.look = look
        changes.send(.spaces)
        scheduleSave()
    }

    /// A custom colour is a theme of its own; picking one selects it. A solid
    /// colour also clears any gradient, since the two are the same setting seen
    /// two ways and the last one picked is the one meant.
    func setCustomColor(_ color: NSColor, for space: Space) {
        var look = space.look
        look.sidebarTheme = nil
        look.customColor = color
        look.gradient = nil
        look.importedChrome = nil
        look.importedChromeWasCustomized = true
        space.look = look
        space.theme = .custom
        changes.send(.spaces)
        scheduleSave()
    }

    var browserAppearance: AppearancePreference { settings.appearance }

    /// Arc's theme appearance buttons choose the whole browser's appearance.
    func setBrowserAppearance(_ appearance: AppearancePreference) {
        settings.appearance = appearance
        let dark = appearance == .dark || (appearance == .system && UserDefaults.standard.string(forKey: "AppleInterfaceStyle") == "Dark")
        for space in spaces {
            space.look.appearance = appearance
            if let chrome = space.look.importedChrome {
                space.look.importedChrome = ImportedChrome(color: chrome.color, intensity: chrome.intensity, noise: chrome.noise,
                    usesDarkText: !dark, usesLightMaterial: !dark, lightFocus: chrome.lightFocus, darkFocus: chrome.darkFocus,
                    lightSubtitle: chrome.lightSubtitle, darkSubtitle: chrome.darkSubtitle)
            }
        }
        changes.send(.spaces)
        scheduleSave()
    }

    func setSidebarTheme(_ style: SidebarThemeStyle, for space: Space) {
        guard spaces.contains(where: { $0 === space }) else { return }
        let style = SidebarThemeStyle(colors: style.colors, intensity: style.intensity, grain: style.grain, hasGrain: style.hasGrain)
        guard space.look.sidebarTheme != style else { return }
        space.theme = style.colors.isEmpty ? .neutral : .custom
        space.look.sidebarTheme = style
        space.look.customColorHex = style.colors.first?.nsColor.hexString
        space.look.gradient = nil
        space.look.importedChrome = nil
        space.look.importedChromeWasCustomized = true
        space.look.washOpacity = 1
        changes.send(.spaces)
        scheduleSave()
    }

    func rename(_ space: Space, to name: String) {
        let trimmed = Space.clampName(name)
        guard !trimmed.isEmpty, trimmed != space.name else { return }
        space.name = trimmed
        changes.send(.spaces)
        scheduleSave()
    }

    func setDownloadsDirectoryPath(_ path: String?, for space: Space) {
        guard path != space.downloadsDirectoryPath else { return }
        space.downloadsDirectoryPath = path
        changes.send(.spaces)
        scheduleSave()
    }

    func setBookmarkFolder(_ folder: String?, for space: Space) {
        guard folder != space.bookmarkFolder else { return }
        space.bookmarkFolder = folder
        changes.send(.spaces)
        scheduleSave()
    }

    func setEnabledExtensionIDs(_ ids: Set<UUID>?, for space: Space) {
        guard ids != space.enabledExtensionIDs else { return }
        space.enabledExtensionIDs = ids
        changes.send(.spaces)
        scheduleSave()
    }

    func setPasswordVaultAccount(_ account: String?, for space: Space) {
        guard account != space.passwordVaultAccount else { return }
        space.passwordVaultAccount = account
        changes.send(.spaces)
        scheduleSave()
    }

    /// The engine this space searches with: its own, or the one in Settings.
    func searchEngine(for space: Space) -> SearchEngine {
        if let id = space.searchEngineID, let engine = settings.searchEngines.first(where: { $0.id == id }) {
            return engine
        }
        return settings.searchEngine(isPrivate: space.isPrivate)
    }

    func setSearchEngineID(_ id: String?, for space: Space) {
        guard id != space.searchEngineID else { return }
        space.searchEngineID = id
        changes.send(.spaces)
        scheduleSave()
    }

    func setUserAgent(_ userAgent: String?, for space: Space) {
        let trimmed = userAgent?.trimmingCharacters(in: .whitespacesAndNewlines)
        let value = (trimmed?.isEmpty ?? true) ? nil : trimmed
        guard value != space.userAgent else { return }
        space.userAgent = value
        changes.send(.spaces)
        scheduleSave()
    }

    func setSleepMinutes(_ minutes: Int?, for space: Space) {
        guard minutes != space.sleepMinutes else { return }
        space.sleepMinutes = minutes
        changes.send(.spaces)
        scheduleSave()
    }

    func setDefaultZoom(_ zoom: String?, for space: Space) {
        guard zoom != space.defaultZoom else { return }
        space.defaultZoom = zoom
        changes.send(.spaces)
        scheduleSave()
    }

    func setCustomProxy(_ proxy: ProxySettings?, for space: Space) {
        guard proxy != space.customProxy else { return }
        space.customProxy = proxy
        changes.send(.spaces)
        scheduleSave()
        NetworkConfigManager.shared.applyToAllStores()
    }

    /// Closing a Space removes its layout and ordinary tabs. Its profile and
    /// shared Favorites remain available to other Spaces and future layouts.
    func removeSpace(_ space: Space) {
        guard spaces.count > 1, let index = spaces.firstIndex(where: { $0.id == space.id }) else { return }
        let previousIdentity = activeSpace.identity
        for tab in space.workspaceTabs { forget(tab) }
        // ...and so does the picture it was wearing, for the same reason: the
        // file is the icon's, and the icon is going.
        if let fileName = space.icon.customFileName {
            SpaceIconStore.shared.remove(named: fileName)
        }
        // Its archive goes with it. The records are filed by space id, so ones
        // left behind by a deleted space are unreachable -- no list will ever
        // show them and nothing can restore them -- while still counting
        // against that space's cap if its id ever came back.
        archivedTabs.removeAll { $0.spaceID == space.id }
        space.splits = SplitCollection()
        spaces.remove(at: index)
        routing.removeRoutes(toSpacesNotIn: Set(spaces.map(\.id)))
        if activeSpaceID == space.id {
            activeSpaceID = spaces[min(index, spaces.count - 1)].id
        }
        if activeSpace.identity != previousIdentity {
            bookmarks = []
            changes.send(.bookmarks)
            loadBookmarks()
        }

        if !spaces.contains(where: { $0.identity == space.identity }) {
            // A profile outlives its last Space. Free page processes, retain
            // the profile's cookies, history, passwords and saved Favorites.
            for tab in space.profile.favoriteTabs { tab.unload() }
            if space.isPrivate {
                profiles.removeAll { $0 === space.profile }
                WebEnvironment.shared.releaseDataStore(for: space.identity)
            }
        }

        changes.send(.spaces)
        changes.send(.tabs)
        changes.send(.activeTab)
        scheduleSave()
    }

    func selectSpace(_ space: Space) {
        guard space.id != activeSpaceID, spaces.contains(where: { $0.id == space.id }) else { return }
        if settings.autoPictureInPicture {
            if let prevTab = activeSpace.activeTab, prevTab.hasPlayingVideo, !prevTab.isInPictureInPicture {
                prevTab.requestPictureInPicture(autoTriggered: true)
            }
            if let nextTab = space.activeTab, nextTab.wasAutoPictureInPicture, nextTab.isInPictureInPicture {
                nextTab.exitPictureInPicture()
            }
        }
        let previousIdentity = activeSpace.identity
        activeSpaceID = space.id
        if previousIdentity != space.identity { bookmarks = []; changes.send(.bookmarks) }
        loadBookmarks()
        changes.send(.spaces)
        changes.send(.tabs)
        changes.send(.activeTab)
        scheduleSave()
    }

    func selectSpace(offsetBy offset: Int) {
        let visible = sidebarSpaces
        guard visible.count > 1,
              let index = visible.firstIndex(where: { $0.id == activeSpaceID }) else { return }
        let wrapped = (index + offset % visible.count + visible.count) % visible.count
        selectSpace(visible[wrapped])
    }

    /// Hidden Spaces keep their data and remain available in the Library. A
    /// Space opened from there stays in the dock until the user leaves it.
    var sidebarSpaces: [Space] { spaces.filter { $0.look.showsInDock || $0.id == activeSpaceID } }

    @discardableResult
    func setDockVisible(_ visible: Bool, for space: Space) -> Bool {
        guard spaces.contains(where: { $0 === space }) else { return false }
        let next = spaces.first { $0 !== space && $0.look.showsInDock }
        guard visible || next != nil else { return false }
        var look = space.look
        look.showsInDock = visible
        look.dockVisibilityWasCustomized = true
        setLook(look,for:space)
        if !visible, space.id == activeSpaceID, let next { selectSpace(next) }
        return true
    }

    // MARK: - Tabs

    /// Creates a tab in the active space. The web view is not built until the
    /// tab is shown, so an unselected new tab costs a few hundred bytes.
    @discardableResult
    func newTab(url: URL? = nil, select: Bool = true, origin: SpaceRouter.Origin = .inBrowser) -> Tab {
        let target = url ?? settings.newTabURL(isPrivate: activeSpace.isPrivate)
        let space = routedSpace(for: target, origin: origin) ?? activeSpace
        let tab = Tab(url: target, identity: space.identity)
        insertNewTab(tab, into: space, select: select)

        guard space.id != activeSpaceID else { return tab }
        // A routed tab the user asked to see takes them to it; one opened in
        // the background says where it went instead.
        if select {
            selectSpace(space)
        } else {
            announceRouted(tab, to: space)
        }
        return tab
    }

    /// Resetting a Space pin keeps its identity and saved address. Command-click
    /// also keeps the departing page in Today, in that same Space and profile.
    @discardableResult
    func resetSidebarPin(_ tab: Tab, keepingCurrentPage: Bool = false) -> Bool {
        guard canResetSidebarPin(tab), let owner = sidebarOwner(of: tab),
              let savedURL = tab.pinnedPageURL else { return false }
        if keepingCurrentPage {
            let previous = Tab(url: tab.url, identity: owner.identity)
            // Domain routing is for newly requested destinations. This page
            // already belongs to the pin's profile and must remain there.
            insertNewTab(previous, into: owner, select: false)
        }
        selectSpace(owner)
        selectTab(tab)
        tab.load(savedURL)
        return true
    }

    private func routedSpace(for url: URL, origin: SpaceRouter.Origin) -> Space? {
        guard case .route(let id) = routing.decision(
            for: url,
            context: .newTab(origin),
            currentSpaceID: activeSpaceID,
            knownSpaceIDs: Set(spaces.map(\.id))
        ) else { return nil }
        return spaces.first { $0.id == id }
    }

    private func announceRouted(_ tab: Tab, to space: Space) {
        guard ToastPreferences.shared.showsRoutedTabToast else { return }
        showToast?(Toast.routed(to: space.name) { [weak self, weak tab] in
            guard let self, let tab else { return }
            self.selectSpace(space)
            self.selectTab(tab)
        })
    }

    /// Commits a rename from the sidebar's inline editor. An empty value clears
    /// the name and the tab falls back to its page title.
    /// Tags a tab with a colour, or clears it.
    func setColorTag(_ tag: TabColorTag?, for tab: Tab) {
        tab.setColorTag(tag)
    }

    func rename(_ tab: Tab, to name: String) {
        let outcome = TabNameStore.shared.rename(tab.id, to: name)
        guard outcome != .unchanged else { return }
        // The tab's own change signal drives both the sidebar row and the save.
        tab.didChange.send()
        if let toast = Toast.rename(outcome, restoredTitle: tab.displayTitle) {
            showToast?(toast)
        }
    }

    /// Adopts a web view WebKit created for `window.open` at the top of Today.
    func adoptChildTab(of parent: Tab, configuration: WKWebViewConfiguration) -> Tab {
        let space = space(containing: parent) ?? activeSpace
        let webView = WebEnvironment.shared.makeWebView(configuration: configuration)
        let tab = Tab(adopting: webView, identity: space.identity)
        tab.openerTabID = parent.id
        insertNewTab(tab, into: space, select: false)
        return tab
    }

    /// Adopts a web view a glance has already loaded, as a tab of its own.
    ///
    /// The page is live: nothing reloads, nothing is restored from
    /// `interactionState`, and the scroll position the user reached inside the
    /// glance is where the tab opens.
    @discardableResult
    func adoptGlancedTab(_ webView: WKWebView, after parent: Tab?) -> Tab {
        let space = parent.flatMap { self.space(containing: $0) } ?? activeSpace
        let tab = Tab(adopting: webView, identity: space.identity)
        insertNewTab(tab, into: space, select: space.id == activeSpaceID)
        return tab
    }

    /// Adopts the page a Little Arc window was showing, as a tab of the space
    /// the user kept it in.
    ///
    /// The live web view is adopted only when the destination is the space it
    /// was loaded in. Anywhere else the page opens fresh, because a web view is
    /// bound to a data store when it is created: carrying one across spaces
    /// would put one space's cookies on another space's tab, which is exactly
    /// what spaces exist to prevent. So a page kept in a different space loads
    /// again there, signed in as that space -- which is what "move this to
    /// Personal" has to mean.
    @discardableResult
    func adoptLittleArcPage(
        _ webView: WKWebView,
        loadedAs identity: Space.Identity,
        url: URL,
        into space: Space
    ) -> Tab {
        let tab = space.identity == identity
            ? Tab(adopting: webView, identity: identity)
            : Tab(url: url, identity: space.identity)
        insertNewTab(tab, into: space, select: true)
        // Kept means the page is in the sidebar now, so the user is shown it:
        // the little window is gone and this is where the page went.
        if space.id != activeSpaceID { selectSpace(space) }
        return tab
    }

    /// Whether an address is one of the active space's pinned sites. Glance's
    /// off-site rule asks this; it ships switched off.
    func isPinnedSite(_ url: URL) -> Bool {
        activeSpace.pinnedSites.contains { $0.contains(url) }
    }

    /// Closes a tab, unless it is locked.
    ///
    /// The one door every close goes through -- the cross on the row, Cmd-W,
    /// the context menu, "Close Other Tabs", an extension -- which is what
    /// makes one `guard` enough to keep the promise the lock made. Returns
    /// false when the lock refused, so a close the user aimed at a single tab
    /// can say so while a sweep over many simply steps around it.
    @discardableResult
    func closeTab(_ tab: Tab) -> Bool {
        guard !tab.isLocked else { return false }
        guard let space = space(containing: tab) else { return false }
        let wasFavorite = tab.pinnedSiteID != nil
        remember(closing: tab, in: space)
        // A live folder must not offer the item again on its next poll.
        if let groupID = tab.groupID {
            liveFolders.tabWasRemoved(tab.id, fromFolder: groupID)
        }
        let tabURL = tab.url
        // The page that would have answered a click on one of its notifications
        // is about to stop existing, so its notifications leave the screen with
        // it. A service worker's are left alone: outliving the page is the
        // whole reason a site posts them that way.
        WebNotificationCentre.shared.forget(tabID: tab.id)
        detach(tab, from: space)
        if wasFavorite { repairSelections(for: space.profile) }
        forgetDataIfNeeded(for: tabURL, in: space)
        return true
    }

    /// Tells the user a lock stopped a close they asked for, and offers to lift
    /// it. Silence would read as a broken close button; an alert would be a
    /// heavier interruption than the mis-hit Cmd-W that usually causes this.
    func reportCloseRefused(_ tab: Tab) {
        showToast?(.closeRefused(tab: tab.displayTitle, unlock: { [weak tab] in
            guard let tab else { return }
            tab.setLocked(false)
            self.closeTab(tab)
        }))
    }

    private func forgetDataIfNeeded(for url: URL, in space: Space) {
        guard let identity = identityToForgetAfterClosing(url, in: space), let host = url.host() else { return }
        Task { await WebsiteData.removeData(forHost: SiteSettingsState.normalise(host), in: [identity]) }
    }

    /// Closing a site affects only its profile, after its last page is gone
    /// from every Space sharing that profile.
    func identityToForgetAfterClosing(_ url: URL, in space: Space) -> Space.Identity? {
        guard let host = url.host(), !host.isEmpty else { return nil }
        guard SiteSettings.shared.forgetsWhenClosed(for: url) else { return nil }
        let normHost = SiteSettingsState.normalise(host)
        guard !normHost.isEmpty else { return nil }
        let hasOtherTab = allTabs.contains { other in
            guard other.identity == space.identity, let otherHost = other.url.host() else { return false }
            return SiteSettingsState.normalise(otherHost) == normHost
        }
        return hasOtherTab ? nil : space.identity
    }

    /// Every tab in the space but this one.
    func closeOtherTabs(than tab: Tab) {
        changes.batch {
            for other in activeSpace.tabs where other !== tab { closeTab(other) }
        }
    }

    /// Every tab after this one in the space's order.
    func closeTabs(below tab: Tab) {
        changes.batch {
            let space = activeSpace
            guard let index = space.index(of: tab) else { return }
            for other in space.tabs[(index + 1)...] { closeTab(other) }
        }
    }

    /// Closes a collection of tabs in batch.
    func closeTabs(_ tabsToClose: [Tab]) {
        changes.batch {
            var seen: Set<Tab.ID> = []
            var owners: [(space:Space, tabs:[Tab])] = []
            // Resolve owners before closing changes any shared Favorite list.
            // A mixed request must never file private pages under a public owner.
            for tab in tabsToClose where !tab.isLocked && seen.insert(tab.id).inserted {
                guard let owner = space(containing:tab), !owner.isPrivate else { continue }
                if let index = owners.firstIndex(where:{ $0.space === owner }) {
                    owners[index].tabs.append(tab)
                } else { owners.append((owner,[tab])) }
            }
            for owner in owners where owner.tabs.count > 1 {
                recordClosedWindow(title:"Window",tabs:owner.tabs,in:owner.space)
            }
            for tab in tabsToClose {
                closeTab(tab)
            }
        }
    }

    /// Closes every tab whose address another tab in the space already
    /// shows, keeping the first of each (and the active one when it is
    /// among them). Locked and pinned tabs stay. Returns how many closed.
    @discardableResult
    func closeDuplicateTabs(in space: Space? = nil) -> Int {
        let space = space ?? activeSpace
        var seen: Set<String> = []
        var duplicates: [Tab] = []
        // The active tab is looked at first so it is the one kept.
        let ordered = space.tabs.sorted { a, _ in a.id == space.activeTabID }
        for tab in ordered {
            let key = tab.displayURL.absoluteString
            if seen.contains(key) {
                if !tab.isLocked, !isPinned(tab) { duplicates.append(tab) }
            } else {
                seen.insert(key)
            }
        }
        guard !duplicates.isEmpty else { return 0 }
        closeTabs(duplicates)
        return duplicates.count
    }

    /// The tabs in the space whose address another tab there also shows:
    /// every copy but the first, and the first too, so both are marked.
    func duplicateTabIDs(in space: Space? = nil) -> Set<Tab.ID> {
        let space = space ?? activeSpace
        var byAddress: [String: [Tab.ID]] = [:]
        for tab in space.tabs {
            byAddress[tab.displayURL.absoluteString, default: []].append(tab.id)
        }
        return Set(byAddress.values.filter { $0.count > 1 }.flatMap { $0 })
    }

    /// How a space's tabs can be put in order.
    enum TabSortOrder: String, CaseIterable {
        case title, domain, lastUsed

        var title: String {
            switch self {
            case .title: return "Title"
            case .domain: return "Domain"
            case .lastUsed: return "Last Used"
            }
        }
    }

    /// Reorders the space's tabs. Stable, so tabs that compare equal keep
    /// their order.
    func sortTabs(by order: TabSortOrder, in space: Space? = nil) {
        let space = space ?? activeSpace
        let indexed = space.tabs.enumerated()
        let sorted = indexed.sorted { a, b in
            let lhs = a.element, rhs = b.element
            switch order {
            case .title:
                let result = lhs.displayTitle.localizedCaseInsensitiveCompare(rhs.displayTitle)
                return result == .orderedSame ? a.offset < b.offset : result == .orderedAscending
            case .domain:
                let left = lhs.displayURL.host()?.replacingOccurrences(of: "www.", with: "") ?? ""
                let right = rhs.displayURL.host()?.replacingOccurrences(of: "www.", with: "") ?? ""
                let result = left.localizedCaseInsensitiveCompare(right)
                return result == .orderedSame ? a.offset < b.offset : result == .orderedAscending
            case .lastUsed:
                return lhs.lastActiveAt == rhs.lastActiveAt ? a.offset < b.offset : lhs.lastActiveAt > rhs.lastActiveAt
            }
        }.map(\.element)
        guard space.replaceTabs(with: sorted) else { return }
        changes.send(.tabs)
        scheduleSave()
    }

    /// Closes all unpinned tabs in the given space.
    func closeAllTabs(in space: Space) {
        changes.batch {
            let unlockeds = space.tabs.filter { !$0.isLocked }
            if unlockeds.count > 1 && !space.isPrivate {
                recordClosedWindow(title: "\(space.name) Window", tabs: unlockeds, in: space)
            }
            for tab in space.tabs {
                closeTab(tab)
            }
        }
    }

    /// Complete split rows travel as units. Explicitly selecting only some
    /// pages keeps the old split's survivors and moves those pages separately.
    func moveTabs(_ tabsToMove: [Tab], toSpace target: Space) {
        changes.batch {
            guard spaces.contains(where: { $0 === target }) else { return }
            var seen: Set<UUID> = []
            var sources: [(space: Space, tabs: [Tab])] = []
            let requestedIDs = Set(tabsToMove.map(\.id))
            // Resolve ownership before any move changes a shared Favorite's list.
            for tab in tabsToMove where seen.insert(tab.id).inserted {
                let splitOwners = tab.pinnedSiteID == nil ? [] : spaces.filter { owner in
                    owner !== target && owner.tabs.contains(where: { $0 === tab })
                        && owner.splits.layout(containing:tab.id).map { Set($0.tabIDs).isSubset(of:requestedIDs) } == true
                }
                guard let owner = splitOwners.first(where: { $0 === activeSpace }) ?? splitOwners.first ?? space(containing:tab),
                      owner !== target else { continue }
                if let index = sources.firstIndex(where: { $0.space === owner }) {
                    sources[index].tabs.append(tab)
                } else { sources.append((owner,[tab])) }
            }
            for source in sources {
                transferTabs(source.tabs,from:source.space,to:target,clearingGroups:true)
            }
        }
    }

    /// Reloads a collection of tabs in batch.
    func reloadTabs(_ tabsToReload: [Tab]) {
        for tab in tabsToReload {
            tab.reload()
        }
    }

    /// A selected split duplicates as a new unit; an individually chosen pane
    /// still produces an ordinary tab. Page bindings keep duplicate URLs distinct.
    @discardableResult
    func duplicateTabs(_ tabsToDuplicate: [Tab]) -> [Tab] {
        return changes.batch {
            let space = activeSpace
            let originalSplits = space.splits
            var bindings: [UUID: UUID] = [:]
            var copies: [Tab] = []
            var seen: Set<UUID> = []
            for tab in tabsToDuplicate where seen.insert(tab.id).inserted {
                if let copy = duplicate(tab) { copies.append(copy); bindings[tab.id] = copy.id }
            }
            let copied = space.splits.copyCompleteGroups(from:originalSplits,mapping:bindings)
            if !copied.isEmpty {
                let focusedID = copies.last.flatMap { space.splits.preferredTab(containing:$0.id) }
                let focused = space.tabs.first { $0.id == focusedID }
                changes.send(.structure)
                if let focused { selectTab(focused) }
                changes.send(.activeTab)
                scheduleSave()
            }
            return copies
        }
    }

    /// Pins a collection of tabs in batch.
    func pinTabs(_ tabsToPin: [Tab]) {
        for tab in tabsToPin {
            if !isPinned(tab) {
                pin(tab)
            }
        }
    }

    /// Unpins a collection of tabs in batch.
    func unpinTabs(_ tabsToUnpin: [Tab]) {
        for tab in tabsToUnpin {
            if isPinned(tab) {
                unpin(tab)
            }
        }
    }

    /// Takes a tab out of its space and out of the window, tearing its page
    /// down. The half of closing that a move to another space shares.
    private func detach(_ tab: Tab, from space: Space, keepingPage: Bool = false, announcing: Bool = true) {
        guard let index = space.index(of: tab) else { return }

        // Closing a pane is first a removal from the split, so the 2 -> 1
        // dissolve and the sibling rescale happen exactly once.
        removeFromSplit(tab,announcing:announcing)

        let wasActive = space.activeTabID == tab.id
        if !keepingPage { forget(tab) }
        space.remove(tab)

        if wasActive {
            // If a script-opened popup closes while active, return to its opener
            // tab when still present in the space; otherwise pick a neighbour.
            // The hidden start-page owner is only a fallback when no real
            // pages remain, including when newer tabs were inserted above it.
            let opener = tab.openerTabID.flatMap { openerID in
                space.tabs.first { $0.id == openerID && !$0.isSidebarPlaceholder }
            }
            let neighbour = opener
                ?? space.tabs.dropFirst(index).first { !$0.isSidebarPlaceholder }
                ?? space.tabs.prefix(index).last { !$0.isSidebarPlaceholder }
                ?? space.tabs.first
            if let neighbour, neighbour.wasAutoPictureInPicture, neighbour.isInPictureInPicture {
                neighbour.exitPictureInPicture()
            }
            space.setActiveTabID(neighbour?.id)
        }

        if announcing, space.id == activeSpaceID {
            changes.send(.tabs)
            if wasActive { changes.send(.activeTab) }
        }
        if announcing { scheduleSave() }
    }

    /// A second tab on the same page, right after the first, in the same
    /// folder, and selected. Made directly rather than through `newTab`, which
    /// may route an address to another space; a duplicate belongs beside its
    /// original by definition.
    @discardableResult
    func duplicate(_ tab: Tab) -> Tab? {
        let space = activeSpace
        guard let index = space.index(of: tab) else { return nil }
        // Keep the user's title, icon and retained URL. A duplicate is a
        // separate tab, so it must not own its original's Favorite or import key.
        var snapshot = tab.snapshot()
        snapshot.pinnedSiteID = nil
        snapshot.importedSourceID = nil
        let copy = Tab(restoring: snapshot, identity: space.identity)
        insert(copy, into: space, at: index + 1, select: true)
        return copy
    }

    /// Same-profile moves keep the page. Crossing profiles rebuilds from the
    /// URL and metadata, without transferring opaque WebKit browsing state.
    func move(_ tab: Tab, toSpace target: Space) {
        guard let source = space(containing: tab),
              source !== target,
              spaces.contains(where: { $0 === target })
        else { return }
        transferTabs([tab],from:source,to:target,clearingGroups:true)
    }

    @discardableResult
    private func transferTabs(_ tabs: [Tab], from source: Space, to target: Space, clearingGroups: Bool) -> [Tab] {
        changes.batch {
            let originalSplits = source.splits
            let requestedIDs = Set(tabs.map(\.id))
            // A shared Favorite may already belong to a different split in the
            // destination. Refuse that complete unit instead of breaking either
            // group or moving just its non-Favorite half.
            let blocked = Set(originalSplits.layouts.filter { layout in
                source.profile === target.profile && Set(layout.tabIDs).isSubset(of:requestedIDs)
                    && layout.tabIDs.contains { target.splits.layout(containing:$0) != nil }
            }.flatMap(\.tabIDs))
            var bindings: [UUID: UUID] = [:]
            for tab in tabs where !blocked.contains(tab.id) && source.tabs.contains(where: { $0 === tab }) {
                if source.profile === target.profile {
                    if tab.pinnedSiteID == nil {
                        detach(tab,from:source,keepingPage:true)
                        if clearingGroups { tab.setGroupID(nil) }
                        insert(tab,into:target,at:target.workspaceTabs.count,select:false)
                    }
                    // A Favorite is already shared by the two layouts.
                    bindings[tab.id] = tab.id
                } else {
                    var snapshot = tab.snapshot()
                    if clearingGroups { snapshot.groupID = nil }
                    snapshot.pinnedSiteID = nil
                    snapshot.interactionState = nil; snapshot.hibernationViewport = nil
                    let wasFavorite = tab.pinnedSiteID != nil
                    detach(tab,from:source)
                    if wasFavorite { repairSelections(for:source.profile) }
                    let moved = Tab(restoring:snapshot,identity:target.identity)
                    insert(moved,into:target,at:target.workspaceTabs.count,select:false)
                    bindings[tab.id] = moved.id
                }
            }
            let transferred = target.splits.copyCompleteGroups(from:originalSplits,mapping:bindings)
            // Detach normally repairs the source. An all-Favorite group needs
            // this explicit removal because none of its shared pages detached.
            for layout in originalSplits.layouts {
                if let first = layout.tabIDs.first,
                   let id = originalSplits.identifier(containing:first), transferred.contains(id) {
                    source.splits.dissolve(containing:first)
                }
            }
            guard !bindings.isEmpty else { return [] }
            changes.send(.structure)
            changes.send(.activeTab)
            scheduleSave()
            return tabs.compactMap { original in bindings[original.id].flatMap { id in target.tabs.first { $0.id == id } } }
        }
    }

    func canReceiveFavorite(_ id:UUID,from source:Space,into target:Space,copy:Bool) -> Bool {
        guard spaces.contains(where:{ $0 === source }),spaces.contains(where:{ $0 === target }),
              let site = source.pinnedSites.first(where:{ $0.id == id }),site.split?.isValid != false else { return false }
        let members = source.profile.favoriteTabs.filter { $0.pinnedSiteID == id }
        return copy || (site.split?.members.allSatisfy { $0.page.isLocked != true } != false
            && members.allSatisfy { !$0.isLocked && !isInLiveFolder($0) })
    }

    /// A Favorite drag names the profile-owned destination, including an unopened
    /// tile. A move removes that destination and retains its live pages in the
    /// chosen workspace; a copy leaves the source destination intact.
    @discardableResult
    func receiveFavorite(_ id:UUID,from source:Space,into target:Space,copy:Bool) -> [Tab] {
        guard canReceiveFavorite(id,from:source,into:target,copy:copy),
              let site = source.pinnedSites.first(where:{ $0.id == id }) else { return [] }
        return changes.batch {
            let members:[Tab]
            var arrangement = SplitCollection()
            if let split = site.split {
                members = split.members.map { member in
                    if let page = source.profile.favoriteTabs.first(where:{ $0.pinnedSiteID == id && $0.pinnedMemberID == member.id }) { return page }
                    var saved = member.page;saved.pinnedSiteID = id;saved.pinnedMemberID = member.id;saved.groupID = nil
                    let page = Tab(restoring:saved,identity:source.identity)
                    insert(page,into:source,at:source.workspaceTabs.count,select:false);return page
                }
                if let first = members.first,let layout = source.splits.layout(containing:first.id),Set(layout.tabIDs) == Set(members.map(\.id)) {
                    arrangement = source.splits
                } else {
                    var record = split.record;record.icon = site.icon.isCustomized ? site.icon:nil
                    arrangement = SplitCollection.restoring([record],tabIDs:members.map(\.id))
                }
            } else {
                let page:Tab
                if let existing = source.tab(forPin:id) { page = existing }
                else {
                    page = Tab(url:site.url,identity:source.identity)
                    _ = TabNameStore.shared.rename(page.id,to:site.title);page.setSidebarIcon(site.icon);page.setPinnedSiteID(id)
                    insert(page,into:source,at:source.workspaceTabs.count,select:false)
                }
                members = [page]
            }
            var bindings:[UUID:UUID] = [:],placed:[Tab] = []
            if !copy {
                source.removePinnedSite(site)
                for owner in spaces where owner.profile === source.profile {
                    for page in members { owner.splits.dissolve(containing:page.id) }
                }
            }
            for page in members {
                let destination:Tab
                if !copy,source.profile === target.profile {
                    source.profile.removeFavorite(page)
                    page.setPinnedSiteID(nil);page.setPinnedMemberID(nil);page.setGroupID(nil)
                    if site.split == nil { page.setSidebarIcon(site.icon) }
                    destination = page
                } else {
                    var saved = page.snapshot()
                    saved.pinnedSiteID = nil;saved.pinnedMemberID = nil;saved.groupID = nil;saved.importedSourceID = nil
                    if source.profile !== target.profile { saved.interactionState = nil; saved.hibernationViewport = nil }
                    destination = Tab(restoring:saved,identity:target.identity)
                    if site.split == nil { destination.setSidebarIcon(site.icon) }
                    if !copy { source.profile.removeFavorite(page);forget(page) }
                }
                if site.split == nil { _ = TabNameStore.shared.rename(destination.id,to:site.title) }
                insert(destination,into:target,at:target.workspaceTabs.count,select:false)
                bindings[page.id] = destination.id;placed.append(destination)
            }
            target.splits.copyCompleteGroups(from:arrangement,mapping:bindings)
            if !copy { repairSelections(for:source.profile) }
            changes.send(.structure);changes.send(.activeTab);scheduleSave()
            return placed
        }
    }

    func canFavoriteSidebarTabs(_ requested:[Tab],from source:Space,into target:Space) -> Bool {
        guard target === activeSpace,spaces.contains(where:{ $0 === source }),!requested.isEmpty,
              requested.allSatisfy({ page in source.workspaceTabs.contains { $0 === page } }) else { return false }
        var units:Set<UUID> = [],seen:Set<UUID> = []
        var plannedSingles = target.pinnedSites.filter { $0.split == nil }
        for page in requested {
            let ids = source.splits.layout(containing:page.id)?.tabIDs ?? [page.id]
            if units.insert(source.splits.identifier(containing:page.id) ?? page.id).inserted {
                guard let first = ids.first.flatMap({ id in source.workspaceTabs.first { $0.id == id } }) else { return false }
                if ids.count == 1 {
                    guard !plannedSingles.contains(where:{ $0.matches(first.url) }) else { return false }
                    plannedSingles.append(.init(url:first.url,title:""))
                }
            }
            for id in ids where seen.insert(id).inserted {
                guard let member = source.workspaceTabs.first(where:{ $0.id == id }),!member.isLocked,
                      !member.isSidebarPlaceholder,!isInLiveFolder(member) else { return false }
            }
        }
        return target.pinnedSites.count+units.count<=12
    }

    @discardableResult
    func favoriteSidebarTabs(_ requested:[Tab],from source:Space,into target:Space,copy:Bool,at index:Int) -> Bool {
        guard canFavoriteSidebarTabs(requested,from:source,into:target) else { return false }
        return changes.batch {
            var seen:Set<UUID> = []
            let members = requested.flatMap { source.splits.layout(containing:$0.id)?.tabIDs ?? [$0.id] }
                .filter { seen.insert($0).inserted }.compactMap { id in source.tabs.first { $0.id == id } }
            let incoming = source === target ? (copy ? duplicateTabs(members):members)
                :receiveSidebarTabs(members,from:source,into:target,copy:copy)
            guard incoming.count == members.count else { return false }
            let before = Set(target.pinnedSites.map(\.id))
            var units:Set<UUID> = []
            for page in incoming where units.insert(target.splits.identifier(containing:page.id) ?? page.id).inserted { pin(page) }
            let added = target.pinnedSites.filter { !before.contains($0.id) }.map(\.id)
            for (offset,id) in added.enumerated() {
                if let old = target.pinnedSites.firstIndex(where:{ $0.id == id }) { movePinnedSite(from:old,to:min(index+offset,target.pinnedSites.count-1)) }
            }
            return incoming.allSatisfy { $0.pinnedSiteID != nil }
        }
    }

    @discardableResult
    func receiveSidebarTabs(_ requested:[Tab],from source:Space,into target:Space,copy:Bool) -> [Tab] {
        guard source !== target,spaces.contains(where:{ $0 === source }),spaces.contains(where:{ $0 === target }),
              requested.allSatisfy({ page in source.tabs.contains { $0 === page } }) else { return [] }
        var seen:Set<UUID> = []
        let members = requested.flatMap { source.splits.layout(containing:$0.id)?.tabIDs ?? [$0.id] }
            .filter { seen.insert($0).inserted }.compactMap { id in source.tabs.first { $0.id == id } }
        guard !members.isEmpty,copy || members.allSatisfy({ $0.pinnedSiteID == nil }) else { return [] }
        if !copy,source.profile === target.profile {
            for page in members where page.pinnedSiteID != nil {
                guard target.splits.layout(containing:page.id) == nil else { return [] }
            }
        }
        return changes.batch {
            if !copy { return transferTabs(members,from:source,to:target,clearingGroups:true) }
            let splits = source.splits
            var bindings:[UUID:UUID] = [:],copies:[Tab] = []
            for page in members {
                var saved = page.snapshot();saved.groupID = nil;saved.pinnedSiteID = nil;saved.pinnedMemberID = nil;saved.importedSourceID = nil
                if source.profile !== target.profile { saved.interactionState = nil; saved.hibernationViewport = nil }
                let copied = Tab(restoring:saved,identity:target.identity)
                insert(copied,into:target,at:target.workspaceTabs.count,select:false)
                bindings[page.id] = copied.id;copies.append(copied)
            }
            target.splits.copyCompleteGroups(from:splits,mapping:bindings)
            changes.send(.structure);scheduleSave();return copies
        }
    }

    /// Moves a whole group -- its nested subgroups and every tab filed under any
    /// of them -- to another space, keeping the structure intact. The group's
    /// own "Move to Space" menu, the counterpart of a tab's.
    func move(_ group: TabGroup, toSpace target: Space) {
        changes.batch {
            guard let source = spaces.first(where: { $0.group(withID: group.id) != nil }),
                  source.id != target.id,
                  spaces.contains(where: { $0.id == target.id })
            else { return }

            // The group and everything nested under it travel together.
            let moving = [group] + FolderTree.descendants(of: group, in: source.groups)
            let movingIDs = Set(moving.map(\.id))
            // Captured before any detach empties the source's tab list.
            let movingTabs = source.tabs.filter { $0.groupID.map(movingIDs.contains) ?? false }

            // If the moved root's parent stays behind, it becomes a root in the
            // target rather than pointing at a folder that is not there.
            if let parent = group.parentID, !movingIDs.contains(parent) {
                group.parentID = nil
            }

            // Carry the groups over first -- with the non-orphaning removal, so the
            // tabs still filed under them survive the trip -- then the tabs, each
            // rebuilt for the target's identity but keeping the group it belongs to.
            for moved in moving {
                source.detachGroup(moved)
                target.addGroup(moved)
            }
            transferTabs(movingTabs,from:source,to:target,clearingGroups:false)

            changes.send(.structure)
            scheduleSave()
        }
    }

    /// Copies the complete subtree beside its original without changing the
    /// selected page or importing the copy again on the next Arc migration.
    @discardableResult
    func duplicateFolder(_ group: TabGroup, iconStore: SpaceIconStore = .shared) throws -> TabGroup? {
        return try changes.batch {
            guard !group.isLive, let source = spaces.first(where: { $0.group(withID: group.id) === group }) else { return nil }
            let originalSplits = source.splits
            let ids = Set(([group] + FolderTree.descendants(of: group, in: source.groups)).map(\.id))
            let originals = FolderTree.ordered(source.groups).map(\.folder).filter { ids.contains($0.id) }
            let newIDs = Dictionary(uniqueKeysWithValues: originals.map { ($0.id, UUID()) })
            var pictures: [UUID: String] = [:]
            do {
                for folder in originals {
                    if let name = folder.iconFileName { pictures[folder.id] = try iconStore.duplicateIcon(named: name) }
                }
            } catch {
                for name in pictures.values { iconStore.remove(named: name) }
                throw error
            }
            let copies = originals.map { folder in
                TabGroup(id: newIDs[folder.id]!, name: folder.name, emoji: folder.emoji,
                    tint: folder.tint, appearance: folder.appearance, isCollapsed: folder.isCollapsed,
                    parentID: folder === group ? group.parentID.flatMap { ids.contains($0) ? nil : $0 } : folder.parentID.flatMap { newIDs[$0] },
                    symbolName: folder.symbolName, iconFileName: pictures[folder.id],
                    isLocked: folder.isLocked, sidebarPosition: folder.sidebarPosition,
                    badgeIcon: folder.badgeIcon, hasUserChosenIcon: folder.hasUserChosenIcon)
            }
            guard let root = copies.first(where: { $0.id == newIDs[group.id] }) else { return nil }
            let siblings = SidebarOrder.items(groups: source.groups, tabs: source.listedTabs, parentID: group.parentID)
            let following = siblings.firstIndex { $0.id == group.id }.flatMap { index in
                siblings.indices.contains(index + 1) ? siblings[index + 1] : nil
            }
            for copy in copies { source.addGroup(copy) }
            var bindings: [UUID: UUID] = [:]
            // Live children become regular copies of their current contents, not
            // unregistered live providers polling the same source in the background.
            for tab in FolderContents.tabs(in: group, space: source) {
                var snapshot = tab.snapshot()
                snapshot.groupID = snapshot.groupID.flatMap { newIDs[$0] }
                snapshot.importedSourceID = nil
                snapshot.pinnedSiteID = nil
                snapshot.interactionState = nil; snapshot.hibernationViewport = nil
                let copy = Tab(restoring:snapshot,identity:source.identity)
                insert(copy,into:source,at:source.workspaceTabs.count,select:false)
                bindings[tab.id] = copy.id
            }
            source.splits.copyCompleteGroups(from:originalSplits,mapping:bindings)
            SidebarOrder.place(.folder(root), before: following, in: siblings, separatesOrdinaryTabs: group.parentID == nil)
            changes.send(.structure)
            scheduleSave()
            return root
        }
    }

    /// Promotes a folder's contents into a Space with the same profile. Existing
    /// tabs keep their live page and nested folders keep their mixed ordering.
    /// Publish after the new Space's roots and selected page are ready.
    @discardableResult
    func turnFolderIntoSpace(_ group: TabGroup) -> Space? {
        return changes.batch {
            guard !group.isLive, !group.isLocked,
                  let source = spaces.first(where: { $0.group(withID: group.id) === group }) else { return nil }
            let contents = SidebarOrder.items(groups: source.groups, tabs: source.listedTabs, parentID: group.id)
            let tabs = FolderContents.tabs(in: group, space: source)
            let selected = tabs.first { $0.id == source.activeTabID } ?? tabs.first
            let target = Space(name: Space.clampName(group.name), identity: source.identity, profile: source.profile,
                               theme: source.theme, border: source.border, look: source.look)
            target.icon = group.icon.spaceIcon
            spaces.append(target)
            move(group, toSpace: target)
            for (index, item) in contents.enumerated() {
                switch item {
                case .folder(let child): child.parentID = nil
                case .tab(let tab): tab.setGroupID(nil); tab.setKeepsInSidebar(true)
                }
                item.position = index
            }
            // Detaching rather than deleting transfers ownership of a custom icon
            // to the Space instead of removing its file.
            target.detachGroup(group)
            if let selected { target.setActiveTabID(selected.id) }
            changes.send(.structure)
            selectSpace(target)
            if target.workspaceTabs.isEmpty { newTab() }
            scheduleSave()
            return target
        }
    }

    /// A local copy of a Space's sidebar in a folder. The source stays intact;
    /// Favorites remain profile-owned and are not copied into the folder.
    /// Destination tabs start unloaded in the destination's browsing identity.
    /// Complete split groups retain their layout through explicit page bindings.
    @discardableResult
    func exportSpace(_ source: Space, intoFolderIn target: Space, iconStore: SpaceIconStore = .shared) throws -> TabGroup? {
        guard source !== target, spaces.contains(where: { $0 === source }),
              spaces.contains(where: { $0 === target }) else { return nil }
        let ordered = FolderTree.ordered(source.groups)
        let ids = Dictionary(uniqueKeysWithValues: ordered.map { ($0.folder.id, UUID()) })
        let root = TabGroup(name: source.name, tint: source.color)
        var pictures: [UUID: String] = [:]
        // Prepare independent image files before changing the target. An icon
        // failure must not leave a partial folder tree or share file ownership.
        do {
            if let name = source.icon.customFileName { pictures[root.id] = try iconStore.duplicateIcon(named: name) }
            for entry in ordered {
                if let name = entry.folder.iconFileName { pictures[entry.folder.id] = try iconStore.duplicateIcon(named: name) }
            }
        } catch {
            for name in pictures.values { iconStore.remove(named: name) }
            throw error
        }
        switch source.icon {
        case .automatic: break
        case .emoji(let value): root.setIcon(.emoji(value))
        case .symbol(let value): root.setIcon(.symbol(value))
        case .custom: if let file = pictures[root.id] { root.setIcon(.custom(file)) }
        }
        return changes.batch {
            let roots = SidebarOrder.items(groups: source.groups, tabs: source.listedTabs)
            let rootPositions = Dictionary(uniqueKeysWithValues: roots.enumerated().map { ($0.element.id, $0.offset) })
            let rootIDs = Set(ordered.filter { $0.depth == 0 }.map { $0.folder.id })
            let siblings = SidebarOrder.items(groups: target.groups, tabs: target.listedTabs)
            let originalSplits = source.splits
            var bindings: [UUID: UUID] = [:]
            target.addGroup(root)
            for entry in ordered {
                let folder = entry.folder
                // Existing deep trees remain intact. The nesting cap controls new
                // folder creation and drops, not visibility of imported contents.
                let parent = rootIDs.contains(folder.id) ? root.id : (folder.parentID.flatMap { ids[$0] } ?? root.id)
                target.addGroup(TabGroup(id: ids[folder.id]!, name: folder.name, emoji: folder.emoji,
                    tint: folder.tint, appearance: folder.appearance, isCollapsed: folder.isCollapsed,
                    parentID: parent, symbolName: folder.symbolName, iconFileName: pictures[folder.id],
                    isLocked: folder.isLocked, sidebarPosition: rootPositions[folder.id] ?? folder.sidebarPosition,
                    badgeIcon: folder.badgeIcon, hasUserChosenIcon: folder.hasUserChosenIcon))
            }
            for tab in source.listedTabs where !tab.isSidebarPlaceholder {
                var snapshot = tab.snapshot()
                snapshot.groupID = tab.groupID.flatMap { ids[$0] } ?? root.id
                if snapshot.groupID == root.id { snapshot.sidebarPosition = rootPositions[tab.id] }
                snapshot.importedSourceID = nil
                snapshot.pinnedSiteID = nil
                snapshot.interactionState = nil; snapshot.hibernationViewport = nil
                let copy = Tab(restoring: snapshot, identity: target.identity)
                bindings[tab.id] = copy.id
                insert(copy, into: target, at: target.workspaceTabs.count, select: false)
            }
            target.splits.copyCompleteGroups(from:originalSplits,mapping:bindings)
            SidebarOrder.place(.folder(root), before: nil, in: siblings)
            changes.send(.structure)
            scheduleSave()
            return root
        }
    }

    // MARK: - Closed tabs and windows

    /// A closed tab, kept so it can come back: what it held and where it was.
    struct ClosedTab: Identifiable, Sendable {
        let id: UUID
        let snapshot: SessionSnapshot.Tab
        let spaceID: Space.ID
        let closedAt: Date

        init(id: UUID = UUID(), snapshot: SessionSnapshot.Tab, spaceID: Space.ID, closedAt: Date = Date()) {
            self.id = id
            self.snapshot = snapshot
            self.spaceID = spaceID
            self.closedAt = closedAt
        }

        var title: String {
            if let custom = snapshot.customName, !custom.isEmpty { return custom }
            if let title = snapshot.title, !title.isEmpty { return title }
            if let host = snapshot.url.host(), !host.isEmpty { return host }
            return snapshot.url.absoluteString
        }

        var url: URL { snapshot.url }
    }

    /// A closed window snapshot, kept so an entire closed window or batch of tabs can be restored.
    struct ClosedWindow: Identifiable, Sendable {
        let id: UUID
        let title: String
        let spaceID: Space.ID
        let tabs: [SessionSnapshot.Tab]
        let closedAt: Date
        /// Complete units only, bound to positions in `tabs`, never URLs.
        let splits: [SessionSnapshot.Split]?
        let focusedTabIndex: Int?

        init(
            id: UUID = UUID(),
            title: String = "Window",
            spaceID: Space.ID,
            tabs: [SessionSnapshot.Tab],
            closedAt: Date = Date(),
            splits: [SessionSnapshot.Split]? = nil,
            focusedTabIndex: Int? = nil
        ) {
            self.id = id
            self.title = title
            self.spaceID = spaceID
            self.tabs = tabs
            self.closedAt = closedAt
            self.splits = splits
            self.focusedTabIndex = focusedTabIndex
        }

        var tabCount: Int { tabs.count }

        var summaryTitle: String {
            let countStr = "\(tabs.count) tab\(tabs.count == 1 ? "" : "s")"
            let names = tabs.prefix(3).compactMap { tab -> String? in
                if let custom = tab.customName, !custom.isEmpty { return custom }
                if let title = tab.title, !title.isEmpty { return title }
                return tab.url.host() ?? tab.url.absoluteString
            }
            if names.isEmpty {
                return "\(title) (\(countStr))"
            }
            return "\(title) (\(countStr)) \u{2014} " + names.joined(separator: ", ")
        }
    }

    /// Most recent last. In memory only: the list is gone at quit, which is
    /// what makes it safe to keep at all.
    private(set) var closedTabs: [ClosedTab] = []
    private(set) var closedWindows: [ClosedWindow] = []
    static let closedTabLimit = 25
    static let closedWindowLimit = 15

    var canReopenClosedTab: Bool { !closedTabs.isEmpty || !closedWindows.isEmpty }

    /// Returns recently closed tabs in most-recent-first order for display in menus.
    var recentClosedTabs: [ClosedTab] {
        Array(closedTabs.reversed())
    }

    /// Returns recently closed windows in most-recent-first order for display in menus.
    var recentClosedWindows: [ClosedWindow] {
        Array(closedWindows.reversed())
    }

    /// Photographs a tab before it goes. A private space keeps nothing, not
    /// even this: reopening would bring back a page whose logins are gone,
    /// and remembering it contradicts what "private" promised.
    private func remember(closing tab: Tab, in space: Space) {
        guard !space.isPrivate else { return }
        closedTabs.append(ClosedTab(snapshot: tab.snapshot(), spaceID: space.id))
        if closedTabs.count > Self.closedTabLimit {
            closedTabs.removeFirst(closedTabs.count - Self.closedTabLimit)
        }
    }

    /// Records a batch of tabs or an entire window being closed.
    func recordClosedWindow(title: String = "Window", tabs: [Tab], in space: Space) {
        guard !space.isPrivate, !tabs.isEmpty else { return }
        let snapshots = tabs.map { $0.snapshot() }
        let splits = space.splits.snapshot(tabIDs:tabs.map(\.id))
        let selected = tabs.firstIndex { $0.id == space.activeTabID }
        let splitFocus = selected.flatMap { index in
            splits?.contains(where:{ $0.tabIndices.contains(index) }) == true ? index:nil
        }
        closedWindows.append(ClosedWindow(title:title,spaceID:space.id,tabs:snapshots,
            splits:splits,focusedTabIndex:splitFocus))
        if closedWindows.count > Self.closedWindowLimit {
            closedWindows.removeFirst(closedWindows.count - Self.closedWindowLimit)
        }
    }

    /// Records a closed tab from a Little Arc window.
    func recordClosedLittleArcTab(url: URL, title: String?, spaceID: Space.ID) {
        guard let space = spaces.first(where: { $0.id == spaceID }), !space.isPrivate else { return }
        var snapshot = SessionSnapshot.Tab(url: url)
        snapshot.title = title
        closedTabs.append(ClosedTab(snapshot: snapshot, spaceID: spaceID))
        if closedTabs.count > Self.closedTabLimit {
            closedTabs.removeFirst(closedTabs.count - Self.closedTabLimit)
        }
    }

    /// Brings the most recently closed tab back into the space it was closed
    /// from, or the active space if that one has gone, and selects it.
    @discardableResult
    func reopenClosedTab() -> Tab? {
        guard !closedTabs.isEmpty else {
            if !closedWindows.isEmpty {
                return reopenClosedWindow().last
            }
            return nil
        }
        return restore(closedTab: closedTabs.removeLast())
    }

    /// Reopens a specific closed tab by ID.
    @discardableResult
    func reopenClosedTab(id: UUID) -> Tab? {
        guard let index = closedTabs.firstIndex(where: { $0.id == id }) else { return nil }
        return restore(closedTab: closedTabs.remove(at: index))
    }

    /// Reopens a specific closed tab by index in the closedTabs array.
    @discardableResult
    func reopenClosedTab(at index: Int) -> Tab? {
        guard index >= 0 && index < closedTabs.count else { return nil }
        return restore(closedTab: closedTabs.remove(at: index))
    }

    private func restore(closedTab closed: ClosedTab) -> Tab {
        let space = spaces.first { $0.id == closed.spaceID } ?? activeSpace
        var snapshot = closed.snapshot
        // Its folder may have been deleted in the meantime; a tab pointing at
        // a group that no longer exists would be invisible in the sidebar.
        if let groupID = snapshot.groupID, space.group(withID: groupID) == nil {
            snapshot.groupID = nil
        }
        snapshot.pinnedSiteID = nil
        let tab = Tab(restoring: snapshot, identity: space.identity)
        if space.id != activeSpaceID { selectSpace(space) }
        insert(tab, into: space, at: space.tabs.count, select: true)
        return tab
    }

    /// Reopens the most recently closed window, restoring all its tabs.
    @discardableResult
    func reopenClosedWindow() -> [Tab] {
        guard let closed = closedWindows.popLast() else { return [] }
        return restore(closedWindow: closed)
    }

    /// Reopens a specific closed window by ID.
    @discardableResult
    func reopenClosedWindow(id: UUID) -> [Tab] {
        guard let index = closedWindows.firstIndex(where: { $0.id == id }) else { return [] }
        return restore(closedWindow: closedWindows.remove(at: index))
    }

    /// Reopens a specific closed window by index in closedWindows array.
    @discardableResult
    func reopenClosedWindow(at index: Int) -> [Tab] {
        guard index >= 0 && index < closedWindows.count else { return [] }
        return restore(closedWindow: closedWindows.remove(at: index))
    }

    private func restore(closedWindow closed: ClosedWindow) -> [Tab] {
        changes.batch {
            let space = spaces.first { $0.id == closed.spaceID } ?? activeSpace
            if space.id != activeSpaceID { selectSpace(space) }
            var restoredTabs: [Tab] = []
            for var snapshot in closed.tabs {
                if let groupID = snapshot.groupID, space.group(withID: groupID) == nil {
                    snapshot.groupID = nil
                }
                snapshot.pinnedSiteID = nil
                let tab = Tab(restoring: snapshot, identity: space.identity)
                insert(tab, into: space, at: space.tabs.count, select: false)
                restoredTabs.append(tab)
            }
            let groups = SplitCollection.restoring(closed.splits,tabIDs:restoredTabs.map(\.id))
            space.splits.copyCompleteGroups(from:groups,
                mapping:Dictionary(uniqueKeysWithValues:restoredTabs.map { ($0.id,$0.id) }))
            let selected = closed.focusedTabIndex.flatMap { restoredTabs.indices.contains($0) ? restoredTabs[$0]:nil }
                ?? restoredTabs.last
            if let selected {
                // Restoring a row must not replace a pane in an unrelated sticky split.
                let focused = space.splits.preferredTab(containing:selected.id) ?? selected.id
                space.setActiveTabID(focused)
                space.splits.focus(focused)
                changes.send(.structure)
                changes.send(.activeTab)
            }
            return restoredTabs
        }
    }

    /// Reopens all recently closed tabs and windows.
    @discardableResult
    func reopenAllClosedTabs() -> [Tab] {
        var restored: [Tab] = []
        while !closedWindows.isEmpty {
            restored.append(contentsOf: reopenClosedWindow())
        }
        while !closedTabs.isEmpty {
            if let tab = reopenClosedTab() {
                restored.append(tab)
            }
        }
        return restored
    }

    /// Clears both closed tabs and closed windows history.
    func clearRecentlyClosed() {
        closedTabs.removeAll()
        closedWindows.removeAll()
    }

    // MARK: - Archived tabs

    /// A tab that left the sidebar on its own, and the space it left from.
    ///
    /// Saved, unlike `closedTabs`. Closing is something the user did and can
    /// remember doing; archiving happens while they are not looking, so a list
    /// that emptied at quit would mean tabs disappearing with nothing to point
    /// at afterwards. The identifier is the record's own: the `Tab` is gone,
    /// and what is left is a photograph of it.
    struct ArchivedTab: Identifiable {
        let id: UUID
        var snapshot: SessionSnapshot.Tab
        var spaceID: Space.ID
        var archivedAt: Date
        var additionalSnapshots: [SessionSnapshot.Tab]
        var split: SessionSnapshot.Split?

        init(id: UUID = UUID(), snapshot: SessionSnapshot.Tab, spaceID: Space.ID, archivedAt: Date,
             additionalSnapshots: [SessionSnapshot.Tab] = [], split: SessionSnapshot.Split? = nil) {
            self.id = id
            self.snapshot = snapshot
            self.spaceID = spaceID
            self.archivedAt = archivedAt
            self.additionalSnapshots = additionalSnapshots
            self.split = split
        }

        init(stored: SessionSnapshot.Archived, spaceID: Space.ID) {
            let recordID = UUID()
            let offload: (SessionSnapshot.Tab, Int) -> SessionSnapshot.Tab = { tab, index in
                var copy = tab
                if copy.interactionStateKey == nil, let inline = copy.interactionState {
                    let key = "arch-\(recordID.uuidString)-\(index)"
                    if let storedKey = InteractionStateStore.shared.store(inline, forKey: key) {
                        copy.interactionStateKey = storedKey
                        copy.interactionState = nil
                    }
                }
                return copy
            }
            let primary = offload(stored.tab, 0)
            let extras = (stored.additionalTabs ?? []).enumerated().map { offload($0.element, $0.offset + 1) }
            self.init(id: recordID, snapshot: primary, spaceID: spaceID, archivedAt: stored.archivedAt,
                      additionalSnapshots: extras, split: stored.split)
        }

        var snapshots: [SessionSnapshot.Tab] { [snapshot] + additionalSnapshots }

        var stored: SessionSnapshot.Archived {
            SessionSnapshot.Archived(tab:snapshot, archivedAt:archivedAt,
                additionalTabs:additionalSnapshots.isEmpty ? nil : additionalSnapshots, split:split)
        }

        /// What to call it in the archive list, preferring the name the user
        /// gave it over the one the page did.
        var title: String {
            snapshots.map { page in
                if let custom = page.customName, !custom.isEmpty { return custom }
                if let title = page.title, !title.isEmpty { return title }
                return page.url.host() ?? page.url.absoluteString
            }.joined(separator:" · ")
        }
    }

    /// Oldest first, every space's together. Each record names the space it
    /// left, and that is what the archive is filed by: a space's archive is the
    /// records that carry its id, and nothing in one space's archive is ever
    /// shown in, restored into, or cleared by another's. Reach it through
    /// `archivedTabs(in:)` rather than reading this array -- it is one store
    /// because it is one file, not because it is one list.
    private(set) var archivedTabs: [ArchivedTab] = [] {
        didSet { archiveDirty = true }
    }

    /// Bounded, because an archive that grows without limit is a session file
    /// that grows without limit; the cap is generous enough that reaching it
    /// means the setting is doing its job.
    ///
    /// Counted per space rather than across all of them. A shared ceiling
    /// would mean one busy space's sweep silently evicting the oldest records
    /// out of a quiet space's archive -- the space's own drawer emptying
    /// because of something that happened in a space the user was not even in.
    private static let archiveLimit = 500

    /// One space's archive, most recently archived first -- the order someone
    /// looking for "the thing that just vanished" reads in.
    func archivedTabs(in space: Space) -> [ArchivedTab] {
        archivedTabs
            .filter { $0.spaceID == space.id }
            .sorted { $0.archivedAt > $1.archivedAt }
    }

    /// Takes tabs out of the sidebar and into the archive, whole: the saved
    /// interaction state goes with them, so restoring one brings back its
    /// scroll position and its back-forward list rather than just an address.
    func archive(_ tabs: [Tab], announce: ((Int, @escaping () -> Void) -> Toast)? = nil) {
        // Capture complete arrangements before detaching any pane. A partial
        // explicit pane request still removes only that pane.
        let requested = Set(tabs.map(\.id))
        var seen: Set<Tab.ID> = []
        var plans: [(space:Space, pages:[Tab], split:SessionSnapshot.Split?)] = []
        for tab in tabs where !seen.contains(tab.id) {
            guard let space = space(containing:tab), !space.isPrivate else { continue }
            var pages = [tab]
            if let layout = space.splits.layout(containing:tab.id),
               layout.tabIDs.allSatisfy({ requested.contains($0) && !seen.contains($0) }) {
                pages = layout.tabIDs.compactMap { id in space.tabs.first { $0.id == id } }
            }
            seen.formUnion(pages.map(\.id))
            let split = space.splits.snapshot(tabIDs:pages.map(\.id))?.first
            plans.append((space,pages,split))
        }
        var archivedIDs: [UUID] = []
        var touched: Set<Space.ID> = []
        for (space,pages,split) in plans {
            let snapshots = pages.map { $0.snapshot() }
            guard let first = snapshots.first else { continue }
            let record = ArchivedTab(snapshot:first,spaceID:space.id,archivedAt:.now,
                additionalSnapshots:Array(snapshots.dropFirst()),split:split)
            archivedTabs.append(record)
            archivedIDs.append(record.id)
            for tab in pages {
                if let groupID = tab.groupID {
                    liveFolders.tabWasRemoved(tab.id, fromFolder:groupID)
                }
                // Unloading an archived page must not refresh a half-removed
                // split. Publish the finished batch once, below.
                tabSubscriptions[tab.id]?.cancel()
                detach(tab,from:space,announcing:false)
            }
            touched.insert(space.id)
        }
        guard !archivedIDs.isEmpty else { return }
        trimArchives(of: touched)
        Metrics.log("archive count=\(tabs.count) total=\(archivedTabs.count)")
        // Structure refreshes the list once. A second `.tabs` would reload
        // the same rows and interrupt their collapse animation.
        changes.send(.structure)
        changes.send(.activeTab)
        scheduleSave()
        let undo: () -> Void = { [weak self] in self?.undoArchive(archivedIDs) }
        showToast?(announce?(archivedIDs.count, undo) ?? .archived(count:archivedIDs.count,undo:undo))
    }

    /// The sidebar's clean-up button: archives the tabs in the active space
    /// that have not been on screen for `days` days.
    ///
    /// The same rule as automatic archiving with a fixed threshold, so the
    /// same tabs stay: pinned tabs and Essentials, Keep in Sidebar and Keep
    /// Awake, live folders, the tabs on screen, and a split unless every pane
    /// is old. Only sleeping tabs qualify, so a tab still holding a page
    /// because of an unsent draft, a call or an upload stays too. Archived
    /// tabs keep their history and can be restored, and the toast offers Undo.
    @discardableResult
    func cleanUpUnusedTabs(days: Int = 7, now: Date = .now) -> Int {
        let space = activeSpace
        let stale = space.isPrivate ? [] : TabArchiving.candidates(
            among: space.tabs,
            protecting: visibleTabIDs,
            threshold: TimeInterval(days) * 86_400,
            isPinned: { [unowned self] in isPinned($0) },
            isProviderManaged: { [unowned self] in isInLiveFolder($0) },
            cohorts: splitCohorts,
            now: now
        )
        guard !stale.isEmpty else {
            showToast?(.nothingToCleanUp(days: days))
            return 0
        }
        archive(stale) { count, undo in .cleanedUp(count: count, days: days, undo: undo) }
        return stale.count
    }

    /// Puts back everything the last sweep took, for the toast's Undo.
    ///
    /// Archiving is the only thing in the browser that removes a row without
    /// the user touching anything, so it is the one thing that has to offer the
    /// undo up front rather than leave it to be found later in a window.
    private func undoArchive(_ ids: [UUID]) {
        let selected = Set(ids)
        let restorable = archivedTabs.filter { selected.contains($0.id) }
        _ = restoreArchiveRecords(restorable)
    }

    /// Brings one back, into the space it left from or the active space if that
    /// space has gone. It returns awake and selected: restoring a tab is an act
    /// of wanting to read it.
    @discardableResult
    func restoreArchived(_ archived: ArchivedTab) -> Tab? {
        guard let record = archivedTabs.first(where: { $0.id == archived.id }) else { return nil }
        return restoreArchiveRecords([record]).selected
    }

    /// Puts a space's whole archive back where it came from, in the order it
    /// left: the sidebar ends up reading the way it did before the sweep, not
    /// reversed.
    ///
    /// The counterpart to Clear. Clear is the answer to "I am never going to
    /// want any of these"; this is the answer to the opposite, and without it
    /// the only way back from an archive of thirty tabs is thirty clicks.
    ///
    /// The rows go in without announcing themselves one at a time -- a `.tabs`
    /// per tab would rebuild and re-animate the sidebar's list once for every
    /// tab restored, which on a full archive is the difference between a list
    /// appearing and a list flickering into place.
    @discardableResult
    func restoreAllArchived(in space: Space) -> [Tab] {
        let records = archivedTabs
            .filter { $0.spaceID == space.id }
            .sorted { $0.archivedAt < $1.archivedAt }
        return restoreArchiveRecords(records).tabs
    }

    /// Single restore, Put Back All and Undo publish only the finished batch.
    /// A group never appears as loose pages and earlier arrivals keep animating.
    private func restoreArchiveRecords(_ records: [ArchivedTab]) -> (tabs:[Tab], selected:Tab?) {
        guard !records.isEmpty else { return ([],nil) }
        let ids = Set(records.map(\.id))
        archivedTabs.removeAll { ids.contains($0.id) }
        var tabs: [Tab] = []
        var last: (space:Space, focus:Tab)?
        for record in records {
            let space = spaces.first { $0.id == record.spaceID } ?? activeSpace
            let restored = revive(record,into:space)
            tabs.append(contentsOf:restored.tabs)
            space.setActiveTabID(restored.focus.id)
            space.splits.focus(restored.focus.id)
            last = (space,restored.focus)
        }
        // The one archived most recently ends up selected: it is the one a
        // user who has just emptied the archive went looking for.
        if let last {
            if last.space.id != activeSpaceID {
                // The first Space-change observer already sees the final pane.
                selectSpace(last.space)
            } else {
                changes.send(.structure)
                changes.send(.activeTab)
            }
        }
        scheduleSave()
        return (tabs,last?.focus)
    }

    /// Restore each page once and bind saved pane slots to the new identities.
    /// Invalid layout metadata leaves every page available as an ordinary tab.
    private func revive(_ record: ArchivedTab, into space: Space) -> (tabs:[Tab], focus:Tab) {
        let tabs = record.snapshots.map { snapshot in
            let tab = revive(snapshot,into:space)
            adopt(tab)
            space.insert(tab,at:space.tabs.count)
            return tab
        }
        if let split = record.split, Set(split.tabIndices) == Set(tabs.indices),
           split.tabIndices.count == tabs.count {
            let collection = SplitCollection.restoring([split],tabIDs:tabs.map(\.id))
            space.splits.copyCompleteGroups(from:collection,mapping:Dictionary(uniqueKeysWithValues:tabs.map { ($0.id,$0.id) }))
        }
        let focusID = space.splits.preferredTab(containing:tabs[0].id)
        return (tabs,tabs.first { $0.id == focusID } ?? tabs[0])
    }

    private func revive(_ saved: SessionSnapshot.Tab, into space: Space) -> Tab {
        var snapshot = saved
        // Its folder may have been deleted while it sat in the archive; a tab
        // pointing at a group that no longer exists would be invisible.
        if let groupID = snapshot.groupID, space.group(withID: groupID) == nil {
            snapshot.groupID = nil
        }
        snapshot.pinnedSiteID = nil
        // A fresh clock. Restoring a tab and having the sweep archive it again
        // on the next pass -- because its saved `lastActiveAt` is still days old
        // -- would be the single most infuriating bug this feature could have.
        snapshot.lastActiveAt = .now
        return Tab(restoring: snapshot, identity: space.identity)
    }

    /// Drops one from the archive without bringing it back.
    func forgetArchived(_ archived: ArchivedTab) {
        guard let index = archivedTabs.firstIndex(where: { $0.id == archived.id }) else { return }
        archivedTabs.remove(at: index)
        changes.send(.structure)
        scheduleSave()
    }

    /// Holds each named space's archive to `archiveLimit`, oldest out first.
    ///
    /// Only the spaces that just archived something are considered: a space
    /// nobody touched cannot have grown, and walking every space's records on
    /// every sweep to prove that is work for nothing.
    private func trimArchives(of spaceIDs: Set<Space.ID>) {
        for spaceID in spaceIDs {
            let theirs = archivedTabs.filter { $0.spaceID == spaceID && $0.snapshots.allSatisfy { $0.importedSourceID == nil } }
            guard theirs.count > Self.archiveLimit else { continue }
            let dropped = Set(theirs.prefix(theirs.count - Self.archiveLimit).map(\.id))
            archivedTabs.removeAll { dropped.contains($0.id) }
        }
    }

    /// Empties one space's archive and leaves every other space's alone.
    ///
    /// The archive is filed by space and shown by space, so the Clear button
    /// under a space's list clears the list that is in front of the user. One
    /// change rather than one per row: the sidebar has no reason to rebuild its
    /// list once per archived tab.
    func clearArchive(in space: Space) {
        let kept = archivedTabs.filter { $0.spaceID != space.id }
        guard kept.count != archivedTabs.count else { return }
        archivedTabs = kept
        changes.send(.structure)
        scheduleSave()
    }

    /// Empties every space's archive at once. Nothing in the UI reaches this --
    /// Clear is per space -- but a wipe of the whole store is what resetting
    /// the browser means, and having it in one place keeps that honest.
    func clearArchive() {
        guard !archivedTabs.isEmpty else { return }
        archivedTabs.removeAll()
        changes.send(.structure)
        scheduleSave()
    }

    func selectTab(_ tab: Tab) {
        let space = activeSpace
        guard space.index(of: tab) != nil, space.activeTabID != tab.id else { return }

        // If the space has an active split with a sticky pane, replace the unsticky pane
        // so the user can browse tabs while keeping the stuck pane pinned on screen.
        if let current = space.activeTab,!space.isInCollapsedPinnedSection(current),
           let layout = space.splits.layout(containing: current.id),
           let stickyID = layout.tabIDs.first(where: space.splits.stickyTabIDs.contains),
           space.splits.layout(containing: tab.id) == nil,
           tab.id != stickyID,
           !layout.contains(tab.id) {
            let toReplace = layout.tabIDs.first(where: { $0 == space.activeTabID && $0 != stickyID })
                ?? layout.tabIDs.first(where: { $0 != stickyID })
            if let toReplace {
                recordSplitUndoState()
                space.splits.replace(toReplace, with: tab.id)
            }
        }

        if settings.autoPictureInPicture {
            if let prevTab = space.activeTab, prevTab.hasPlayingVideo, !prevTab.isInPictureInPicture {
                prevTab.requestPictureInPicture(autoTriggered: true)
            }
            if tab.wasAutoPictureInPicture && tab.isInPictureInPicture {
                tab.exitPictureInPicture()
            }
        }
        space.setActiveTabID(tab.id)
        space.splits.focus(tab.id)
        changes.send(.activeTab)
        scheduleSave()
    }

    /// Brings a tab to the front wherever it lives, changing Space if it is
    /// not in the current one. A web notification's click arrives with nothing
    /// but a tab identifier, and the tab it names may be anywhere -- or gone,
    /// which is why this answers rather than assuming.
    @discardableResult
    func revealTab(id: UUID) -> Tab? {
        if let tab = activeSpace.tabs.first(where: { $0.id == id }) {
            selectTab(tab)
            return tab
        }
        guard let space = spaces.first(where: { $0.tabs.contains { $0.id == id } }),
              let tab = space.tabs.first(where: { $0.id == id }) else { return nil }
        if space.id != activeSpace.id { selectSpace(space) }
        selectTab(tab)
        return tab
    }

    /// Numbered menus and selection share the same visible sidebar order.
    var numberedSidebarItems:[SidebarNavigationItem] {
        (settings.includesFavoritesInNumberedTabs ? activeSpace.pinnedSites.map(SidebarNavigationItem.favorite):[])
            + activeSpace.sidebarNavigationTabs.map(SidebarNavigationItem.tab)
    }

    func selectTab(number:Int) {
        let items = numberedSidebarItems
        guard !items.isEmpty,number>0 else { return }
        let index = items.indices.contains(number-1) ? number-1:number>=9 ? items.count-1:-1
        guard items.indices.contains(index) else { return }
        selectSidebarItem(items[index])
    }

    func moveTab(from source: Int, to destination: Int) {
        activeSpace.move(from: source, to: destination)
        changes.send(.tabs)
        scheduleSave()
    }

    /// Dragging a compact split row files and positions all of its pages as
    /// one unit. The layout and remembered pane stay attached to that unit.
    @discardableResult
    func moveSidebarTab(_ tab: Tab, to index: Int, group: TabGroup?, before target: SidebarItem?, retained: Bool) -> Bool {
        moveSidebarTabs([tab],to:index,group:group,before:target,retained:retained)
    }

    @discardableResult
    func moveSidebarTabs(_ tabs: [Tab], to index: Int, group: TabGroup?, before target: SidebarItem?, retained: Bool) -> Bool {
        let space = activeSpace
        guard let members = sidebarUnitMembers(for:tabs), members.allSatisfy({ $0.pinnedSiteID == nil }),
              sidebarDestinationIsValid(in:space,group:group,before:target) else { return false }
        if let target, members.contains(where: { $0.id == target.id }) { return true }
        guard placeSidebarTabs(members,in:space,at:index,group:group,before:target,
                               retained:group == nil ? retained : nil) else { return false }
        changes.send(.structure)
        scheduleSave()
        return true
    }

    /// Copies selected rows, including every pane of a split, into the requested
    /// location. Capture the old insertion boundary before duplication changes indices.
    @discardableResult
    func duplicateSidebarTabs(_ tabs: [Tab], to index: Int, group: TabGroup?, before target: SidebarItem?, retained: Bool) -> Bool {
        let space = activeSpace
        guard let members = sidebarUnitMembers(for:tabs),
              sidebarDestinationIsValid(in:space,group:group,before:target) else { return false }
        let boundary = min(max(0,index),space.tabs.count)
        let following = space.tabs.indices.contains(boundary) ? space.tabs[boundary] : nil
        let copies = duplicateTabs(members)
        guard copies.count == members.count else { return false }
        let insertion = following.flatMap { space.index(of:$0) } ?? space.tabs.count
        return moveSidebarTabs(copies,to:insertion,group:group,before:target,retained:retained)
    }

    private func sidebarUnitMembers(for tabs: [Tab]) -> [Tab]? {
        let space = activeSpace
        guard !tabs.isEmpty, tabs.allSatisfy({ tab in space.tabs.contains { $0 === tab } }) else { return nil }
        var seen: Set<UUID> = []
        var members: [Tab] = []
        for tab in tabs {
            for id in space.splits.layout(containing:tab.id)?.tabIDs ?? [tab.id] where seen.insert(id).inserted {
                guard let member = space.tabs.first(where: { $0.id == id }) else { return nil }
                members.append(member)
            }
        }
        return members
    }

    private func sidebarDestinationIsValid(in space: Space, group: TabGroup?, before target: SidebarItem?) -> Bool {
        guard group == nil || space.groups.contains(where: { $0 === group }) else { return false }
        guard let target else { return true }
        switch target {
        case .folder(let folder):
            return space.groups.contains(where: { $0 === folder }) && folder.parentID == group?.id
        case .tab(let other):
            return space.workspaceTabs.contains(where: { $0 === other }) && other.groupID == group?.id
        }
    }

    /// A drop is an explicit placement in this Space and profile. Domain rules
    /// apply to ordinary new destinations, not a location the user has chosen.
    @discardableResult
    func openSidebarLink(_ url: URL, to index: Int, group: TabGroup?, before target: SidebarItem?, retained: Bool) -> Bool {
        let space = activeSpace
        guard sidebarDestinationIsValid(in:space,group:group,before:target) else { return false }
        let tab = Tab(url:url,identity:space.identity)
        insert(tab,into:space,at:space.tabs.count,select:false)
        return moveSidebarTab(tab,to:index,group:group,before:target,retained:retained)
    }

    @discardableResult
    func openSidebarLink(_ url: URL, splitting target: Tab, on side: SplitLayout.InsertionSide = .right) -> Bool {
        let space = activeSpace
        guard space.tabs.contains(where: { $0 === target }),
              space.splits.layout(containing:target.id)?.isFull != true else { return false }
        let tab = Tab(url:url,identity:space.identity)
        insert(tab,into:space,at:space.tabs.count,select:false)
        guard splitSidebarTabs([tab],beside:target,on:side) else { closeTab(tab); return false }
        return true
    }

    /// Places a unit in both the page array and the mixed folder/tab order.
    /// A nil retention choice preserves each page's explicit pin setting.
    private func placeSidebarTabs(_ members: [Tab], in space: Space, at index: Int,
                                  group: TabGroup?, before target: SidebarItem?, retained: Bool?) -> Bool {
        let moving = Set(members.map(\.id))
        guard !members.isEmpty, moving.count == members.count,
              members.allSatisfy({ member in space.workspaceTabs.contains { $0 === member } }),
              sidebarDestinationIsValid(in:space,group:group,before:target),
              target.map({ !moving.contains($0.id) }) ?? true else { return false }
        let boundary = min(max(0,index),space.tabs.count)
        let insertion = space.tabs.prefix(boundary).filter { !moving.contains($0.id) }.count
        var ordered = space.tabs.filter { !moving.contains($0.id) }
        ordered.insert(contentsOf:members,at:insertion)
        guard space.replaceTabs(with:ordered) else { return false }
        for member in members {
            member.setGroupID(group?.id)
            if let retained { member.setKeepsInSidebar(retained) }
        }
        for member in members {
            SidebarOrder.place(.tab(member),before:target,
                in:SidebarOrder.items(groups:space.groups,tabs:space.listedTabs,parentID:group?.id),
                separatesOrdinaryTabs:group == nil)
        }
        return true
    }

    private func normalizeSplitSidebar(_ layout: SplitLayout, primary: Tab, previous: SplitLayout?) {
        let space = activeSpace
        // Favorites belong to the profile. Only the Space's own pages acquire
        // the split's sidebar position and folder/retention attributes.
        let members = layout.tabIDs.compactMap { id in space.workspaceTabs.first { $0.id == id } }
        let primaryIDs = previous?.tabIDs ?? [primary.id]
        guard let anchor = primaryIDs.compactMap({ id in members.first { $0.id == id } }).first ?? members.first,
              let index = space.index(of:anchor) else { return }
        let group = anchor.groupID.flatMap { space.group(withID:$0) }
        let siblings = SidebarOrder.items(groups:space.groups,tabs:space.listedTabs,parentID:group?.id)
        let moving = Set(members.map(\.id))
        let following = siblings.firstIndex(where: { $0.id == anchor.id }).flatMap { position in
            siblings.dropFirst(position+1).first { !moving.contains($0.id) }
        }
        _ = placeSidebarTabs(members,in:space,at:index,group:group,before:following,retained:anchor.keepsInSidebar)
    }

    /// Reorders a top-level group, so dragging a group's header in the sidebar
    /// moves it. `before` is the group it should sit ahead of, or nil to send
    /// it past the last one.
    func moveGroup(_ group: TabGroup, before other: TabGroup?) {
        guard activeSpace.groups.contains(where: { $0 === group }), other?.id != group.id else { return }
        guard other == nil || other?.parentID == group.parentID else { return }
        activeSpace.moveGroup(group, before: other)
        SidebarOrder.place(.folder(group), before: other.map(SidebarItem.folder),
                           in: SidebarOrder.items(groups: activeSpace.groups, tabs: activeSpace.listedTabs, parentID: group.parentID),
                           separatesOrdinaryTabs: group.parentID == nil)
        changes.send(.structure)
        scheduleSave()
    }

    func positionSidebarItem(_ item: SidebarItem, before target: SidebarItem?, retained: Bool? = nil) {
        guard target?.id != item.id else { return }
        let parentID: UUID?
        switch item {
        case .folder(let folder):
            guard activeSpace.groups.contains(where: { $0 === folder }) else { return }
            parentID = folder.parentID
        case .tab(let tab):
            guard activeSpace.tabs.contains(where: { $0 === tab }), tab.pinnedSiteID == nil else { return }
            parentID = tab.groupID
            if parentID == nil, let retained { tab.setKeepsInSidebar(retained) }
        }
        if let target {
            let targetParent: UUID?
            switch target { case .folder(let folder): targetParent = folder.parentID; case .tab(let tab): targetParent = tab.groupID }
            guard parentID == targetParent else { return }
        }
        SidebarOrder.place(item, before: target,
                           in: SidebarOrder.items(groups: activeSpace.groups, tabs: activeSpace.listedTabs, parentID: parentID),
                           separatesOrdinaryTabs: parentID == nil)
        changes.send(.structure)
        scheduleSave()
    }

    // MARK: - Tab groups

    /// A folder whose contents a provider maintains: a feed, an account's
    /// pull requests. Named and iconed by the provider, so the user is not
    /// asked to name something they have not seen yet.
    @discardableResult
    func createLiveGroup(source: LiveFolderSource) -> TabGroup {
        let space = activeSpace
        let metadata = LiveFolderManager.metadata(for: source)
        let group = TabGroup(
            name: metadata.name,
            tint: space.color,
            symbolName: metadata.symbolName,
            isLive: true
        )
        space.addGroup(group)
        liveFolders.add(folderID: group.id, source: source)
        changes.send(.structure)
        scheduleSave()
        return group
    }

    @discardableResult
    func enableGitHubLiveFolder(_ group:TabGroup,in owner:Space) -> Bool {
        guard spaces.contains(where:{ $0 === owner }),!owner.isPrivate,owner.group(withID:group.id) === group,
              liveFolders.record(for:group.id) == nil else { return false }
        group.isLive = true
        let scope:GitHubLiveFolderProvider.Scope = group.name.lowercased().contains("issue") ? .issues:.pullRequests
        let configuration = GitHubLiveFolderProvider.Configuration(login:"",useProfileSession:true,scope:scope,
            authorMe:true,assignedMe:true,reviewRequested:scope == .pullRequests)
        liveFolders.add(folderID:group.id,source:.github(configuration))
        changes.send(.structure);scheduleSave();return true
    }

    @discardableResult
    func createGroup(named name: String, emoji: String? = nil, containing tabs: [Tab] = [], parent: TabGroup? = nil) -> TabGroup {
        let space = activeSpace
        let group = TabGroup(name: name, emoji: emoji, tint: space.color)
        if let parent, space.group(withID: parent.id) === parent, !parent.isLive {
            group.parentID = parent.id
            parent.isCollapsed = false
        }
        space.addGroup(group)
        for tab in tabs where space.index(of: tab) != nil {
            tab.setGroupID(group.id)
        }
        changes.send(.structure)
        scheduleSave()
        return group
    }

    func rename(_ group: TabGroup, to name: String, emoji: String? = nil) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        group.name = trimmed
        if let emoji { group.emoji = emoji.isEmpty ? nil : emoji }
        changes.send(.structure)
        scheduleSave()
    }

    func toggleCollapsed(_ group: TabGroup) {
        group.isCollapsed.toggle()
        changes.send(.structure)
        scheduleSave()
    }

    /// Opening a folder changes the sidebar, keeping its Space's selected page.
    /// Validate ownership before selecting anything: a stale command may name a
    /// folder that has since been deleted or moved to another Space.
    @discardableResult
    func openFolder(_ group: TabGroup, in space: Space) -> Bool {
        guard spaces.contains(where: { $0 === space }), space.group(withID:group.id) === group else { return false }
        selectSpace(space)
        FolderTree.revealAncestors(of:group,in:space.groups)
        group.isCollapsed = false
        if space.look.pinnedSectionCollapsed {
            var look = space.look
            look.pinnedSectionCollapsed = false
            setLook(look,for:space)
        }
        changes.send(.structure)
        scheduleSave()
        return true
    }

    func preferredFolderCommand(for query: String, profile: BrowserProfile) -> UUID? {
        let history = profile.identity.isPrivate ? privateFolderCommands[profile.id] : profile.preferences.folderCommandHistory
        return history?.preferredFolder(for:query)
    }

    func rememberFolderCommand(_ group: TabGroup, in space: Space, query: String, profile: BrowserProfile) {
        guard profiles.contains(where: { $0 === profile }), spaces.contains(where: { $0 === space }),
              space.group(withID:group.id) === group,
              profile.identity.isPrivate == space.isPrivate,
              !profile.identity.isPrivate || space.profile === profile else { return }
        var history = (profile.identity.isPrivate ? privateFolderCommands[profile.id] : profile.preferences.folderCommandHistory)
            ?? FolderCommandHistory()
        history.record(group.id,for:query)
        guard history.count > 0 else { return }
        if profile.identity.isPrivate { privateFolderCommands[profile.id] = history }
        else { profile.preferences.folderCommandHistory = history; scheduleSave() }
    }

    @discardableResult
    func enrichArcFolderCommands(_ choices: [FolderCommandHistory.ImportedChoice], for identity: Space.Identity, sourceID: String) -> Int {
        guard !identity.isPrivate, !sourceID.isEmpty, sourceID.count <= 512,
              let profile = profiles.first(where: { $0.identity == identity }),
              !(profile.preferences.arcFolderCommandSources ?? []).contains(sourceID) else { return 0 }
        var added = 0
        // An explicit empty history records a previous Clear History action.
        if profile.preferences.folderCommandHistory?.count != 0 {
            let folders = Set(spaces.filter { !$0.isPrivate }.flatMap { $0.groups.map(\.id) })
            var history = profile.preferences.folderCommandHistory ?? FolderCommandHistory()
            added = history.importChoices(choices.filter { folders.contains($0.folderID) })
            if added > 0 { profile.preferences.folderCommandHistory = history }
        }
        var sources = profile.preferences.arcFolderCommandSources ?? []
        sources.insert(sourceID)
        profile.preferences.arcFolderCommandSources = sources
        scheduleSave()
        return added
    }

    /// Puts an emoji, a symbol or a picture on a folder -- or takes it off.
    ///
    /// The same three choices a space has, from the same menu and out of the
    /// same store, because they are the same feature: the only difference is
    /// what a folder falls back to when it wears nothing, which is its plate.
    func setIcon(_ icon: FolderIcon, for group: TabGroup) {
        guard group.icon != icon else { return }
        // The picture it was wearing goes as it is replaced. These files are
        // owned by the icon that names them and referred to by nothing else.
        if let old = group.icon.customFileName, old != icon.customFileName {
            SpaceIconStore.shared.remove(named: old)
        }
        group.setIcon(icon)
        changes.send(.structure)
        scheduleSave()
    }

    /// Repaints the plate behind a group: its fill, gradient and raised rim.
    func setAppearance(_ appearance: TabGroupAppearance, for group: TabGroup) {
        guard group.appearance != appearance else { return }
        group.appearance = appearance
        changes.send(.structure)
        scheduleSave()
    }

    /// Deleting a group frees its tabs rather than closing them.
    /// Removes a group. Its tabs move to the main list by default (they are
    /// only ungrouped); with `closingTabs` they are closed along with the group.
    @discardableResult
    func removeGroup(_ group: TabGroup, closingTabs: Bool = false) -> Bool {
        guard !group.isLocked else { return false }
        if closingTabs {
            for tab in activeSpace.tabs.filter({ $0.groupID == group.id }) {
                closeTab(tab)
            }
        }
        // Its picture goes with it, for the same reason a deleted space's
        // does: the file is the icon's, and the icon is going.
        if let fileName = group.icon.customFileName {
            SpaceIconStore.shared.remove(named: fileName)
        }
        activeSpace.removeGroup(group)
        changes.send(.structure)
        scheduleSave()
        return true
    }

    func setLocked(_ locked: Bool, for group: TabGroup) {
        guard locked != group.isLocked else { return }
        group.isLocked = locked
        changes.send(.structure)
        scheduleSave()
    }

    func move(_ tab: Tab, to group: TabGroup?) {
        let space = activeSpace
        guard space.index(of: tab) != nil else { return }
        guard group == nil || space.group(withID: group!.id) != nil else { return }
        tab.setGroupID(group?.id)
        changes.send(.structure)
        scheduleSave()
    }

    // MARK: - Pinned sites

    func pinActiveTab() {
        guard let tab = activeTab else { return }
        pin(tab)
    }

    /// Whether this tab, or its page, is already a tile.
    /// Whether a provider maintains this tab's folder. Such a tab is never
    /// archived: the folder would offer it again on its next poll.
    func isInLiveFolder(_ tab: Tab) -> Bool {
        guard let groupID = tab.groupID else { return false }
        return spaces.contains { $0.group(withID: groupID)?.isLive == true }
    }

    func isPinned(_ tab: Tab) -> Bool {
        if tab.pinnedSiteID != nil { return true }
        if activeSpace.splits.layout(containing:tab.id) != nil { return false }
        return activeSpace.pinnedSites.contains { $0.matches(tab.url) }
    }

    /// Turns a tab into a tile. The tab becomes the tile's own, so it leaves
    /// the list rather than showing the same site twice.
    func pin(_ tab: Tab) {
        let space = activeSpace
        guard let members = favoriteUnit(for:tab) else { return }
        if members.count > 1,let layout = space.splits.layout(containing:tab.id) {
            changes.batch {
                let destination = FavoriteSplit(id:space.splits.identifier(containing:tab.id) ?? UUID(),
                    members:members.map { page in
                        var saved = page.snapshot()
                        saved.pinnedSiteID = nil;saved.pinnedMemberID = nil;saved.groupID = nil
                        saved.interactionState = nil; saved.hibernationViewport = nil
                        return .init(id:page.id,page:saved)
                    },layout:layout,focusedMemberID:space.splits.preferredTab(containing:tab.id),
                    stickyMemberID:layout.tabIDs.first(where:space.splits.stickyTabIDs.contains),
                    customName:space.splits.name(containing:tab.id))
                let site = PinnedSite(url:members[0].url,title:destination.customName ?? members.map(\.displayTitle).joined(separator:" / "),split:destination,
                    icon:space.splits.icon(containing:tab.id))
                space.addPinnedSite(site)
                for page in members {
                    page.setPinnedSiteID(site.id);page.setPinnedMemberID(page.id)
                    space.promoteFavorite(page)
                }
                changes.send(.structure)
                scheduleSave()
            }
            return
        }
        let site = PinnedSite(url: tab.url, title: tab.displayTitle,icon:tab.sidebarIcon)
        space.addPinnedSite(site)
        tab.setPinnedSiteID(site.id)
        space.promoteFavorite(tab)
        changes.send(.structure)
        scheduleSave()
    }

    func canFavorite(_ tab:Tab) -> Bool { favoriteUnit(for:tab) != nil }

    @discardableResult
    func setFavoriteIcon(_ icon:SpaceIcon,for id:UUID,in profile:BrowserProfile) -> Bool {
        guard profiles.contains(where:{ $0 === profile }) else { return false }
        return changes.batch {
            guard profile.setFavoriteIcon(icon,for:id) else { return false }
            let members = profile.favoriteTabs.filter { $0.pinnedSiteID == id }
            let ids = Set(members.map(\.id))
            if let first = members.first {
                for space in spaces where space.profile === profile {
                    if let layout = space.splits.layout(containing:first.id),Set(layout.tabIDs) == ids {
                        space.splits.setIcon(icon,containing:first.id)
                    }
                }
            }
            changes.send(.structure);scheduleSave()
            return true
        }
    }

    @discardableResult
    func setFavoriteName(_ name:String?,for id:UUID,in profile:BrowserProfile) -> Bool {
        guard profiles.contains(where:{ $0 === profile }) else { return false }
        return changes.batch {
            guard profile.pinnedSites.contains(where:{ $0.id == id }) else { return false }
            var changed = profile.setFavoriteName(name,for:id)
            let members = profile.favoriteTabs.filter { $0.pinnedSiteID == id }
            if let first = members.first {
                if profile.pinnedSites.first(where:{ $0.id == id })?.split == nil {
                    let outcome = TabNameStore.shared.rename(first.id,to:name ?? "")
                    if outcome != .unchanged { changed = true;first.didChange.send() }
                } else {
                    for space in spaces where space.profile === profile {
                        if let layout = space.splits.layout(containing:first.id),Set(layout.tabIDs) == Set(members.map(\.id)) {
                            if space.splits.setName(name,containing:first.id) { changed = true }
                        }
                    }
                }
            }
            guard changed else { return false }
            changes.send(.structure);scheduleSave();return true
        }
    }

    @discardableResult
    func renameSplit(containing id:UUID,in owner:Space,to name:String?) -> Bool {
        guard spaces.contains(where:{ $0 === owner }),let layout = owner.splits.layout(containing:id) else { return false }
        if let pin = owner.tabs.first(where:{ $0.id == id })?.pinnedSiteID {
            return setFavoriteName(name,for:pin,in:owner.profile)
        }
        guard owner.splits.setName(name,containing:id) else { return false }
        _ = layout
        changes.send(.structure);scheduleSave();return true
    }

    @discardableResult
    func setSplitIcon(_ icon:SpaceIcon,containing id:UUID,in owner:Space) -> Bool {
        guard spaces.contains(where:{ $0 === owner }),owner.splits.layout(containing:id) != nil else { return false }
        if let pin = owner.tabs.first(where:{ $0.id == id })?.pinnedSiteID { return setFavoriteIcon(icon,for:pin,in:owner.profile) }
        guard owner.splits.setIcon(icon,containing:id) else { return false }
        changes.send(.structure);scheduleSave();return true
    }

    private func favoriteUnit(for tab:Tab) -> [Tab]? {
        let space = activeSpace
        guard space.index(of:tab) != nil,!isPinned(tab),space.pinnedSites.count < 12 else { return nil }
        guard let layout = space.splits.layout(containing:tab.id) else { return [tab] }
        let members = layout.tabIDs.compactMap { id in space.workspaceTabs.first { $0.id == id } }
        guard members.count == layout.paneCount,
              members.allSatisfy({ $0.pinnedSiteID == nil && !$0.isLocked && !isInLiveFolder($0) && !$0.isSidebarPlaceholder }) else { return nil }
        return members
    }

    /// Unpins a tab if it was pinned as a tile shortcut.
    func unpin(_ tab: Tab) {
        if let site = activeSpace.pinnedSites.first(where: { $0.id == tab.pinnedSiteID || $0.matches(tab.url) }) {
            removePinnedSite(site)
        }
    }

    func removePinnedSite(_ requested: PinnedSite) {
        guard let site = activeSpace.pinnedSites.first(where:{ $0.id == requested.id }) else { return }
        if site.split != nil {
            let current = site
            changes.batch {
                let space = activeSpace
                restoreFavoriteSplit(current,select:false)
                let members = space.profile.favoriteTabs.filter { $0.pinnedSiteID == site.id }
                space.removePinnedSite(current)
                for other in spaces where other !== space && other.profile === space.profile {
                    for member in members { other.splits.dissolve(containing:member.id) }
                }
                for member in members {
                    space.profile.removeFavorite(member);member.setPinnedSiteID(nil);member.setGroupID(nil)
                    insert(member,into:space,at:space.workspaceTabs.count,select:false)
                }
                repairSelections(for:space.profile)
                changes.send(.structure);scheduleSave()
            }
            return
        }
        // The tab outlives the shortcut and rejoins the list, rather than
        // disappearing with a tile the user only meant to unpin.
        if let tab = activeSpace.tab(forPin: site.id) {
            activeSpace.profile.removeFavorite(tab)
            tab.setSidebarIcon(site.icon)
            tab.setPinnedSiteID(nil)
            tab.setGroupID(nil)
            activeSpace.insert(tab, at: activeSpace.workspaceTabs.count)
        }
        activeSpace.removePinnedSite(site)
        repairSelections(for: activeSpace.profile)
        changes.send(.structure)
        scheduleSave()
    }

    func movePinnedSite(from source: Int, to destination: Int) {
        activeSpace.movePinnedSite(from: source, to: destination)
        changes.send(.structure)
        scheduleSave()
    }

    /// Opening a pin reuses a tab already on that site rather than piling up
    /// near-duplicates, which is the whole reason a pin is not a tab.
    func openPinnedSite(_ site: PinnedSite) {
        let space = activeSpace
        guard let current = space.pinnedSites.first(where: { $0.id == site.id }) else { return }
        if current.split != nil {
            changes.batch { restoreFavoriteSplit(current,select:true) }
            return
        }
        if let existing = space.tab(forPin: site.id) {
            // Switching to a Favorite always keeps its page, so nothing left
            // open there is lost. Clicking the one already on screen is what
            // brings back a page that has left the site.
            if existing === space.activeTab, current.hasLeftSite(existing.url) {
                resetFavorite(existing)
            } else {
                selectTab(existing)
            }
            return
        }
        // An existing tab already on that site is adopted rather than
        // duplicated -- restoring a session, or pinning the page you are on.
        if let onSite = space.tabs.first(where: { $0.pinnedSiteID == nil && site.matches($0.url) }) {
            onSite.setPinnedSiteID(site.id)
            space.promoteFavorite(onSite)
            selectTab(onSite)
            changes.send(.structure)
            scheduleSave()
            return
        }
        let tab = Tab(url: site.url, identity: space.identity)
        insert(tab, into: space, at: space.workspaceTabs.count, select: true)
        tab.setPinnedSiteID(site.id)
        space.promoteFavorite(tab)
        changes.send(.structure)
        scheduleSave()
    }

    /// Rebind destination members to the profile's live pages. URL equality
    /// never identifies a pane, and an existing pane is never reloaded.
    private func restoreFavoriteSplit(_ site:PinnedSite,select:Bool) {
        let space = activeSpace
        guard let saved = site.split,saved.isValid else { return }
        var members:[Tab] = []
        for member in saved.members {
            if let existing = space.profile.favoriteTabs.first(where:{ $0.pinnedSiteID == site.id && $0.pinnedMemberID == member.id }) {
                members.append(existing)
            } else {
                var snapshot = member.page
                snapshot.pinnedSiteID = site.id;snapshot.pinnedMemberID = member.id
                snapshot.groupID = nil;snapshot.interactionState = nil; snapshot.hibernationViewport = nil
                let page = Tab(restoring:snapshot,identity:space.identity)
                insert(page,into:space,at:space.workspaceTabs.count,select:false)
                members.append(page)
            }
        }
        var record = saved.record
        record.icon = site.icon.isCustomized ? site.icon:nil
        let collection = SplitCollection.restoring([record],tabIDs:members.map(\.id))
        // Replace stale arrangements in this Space, leaving other Space-only
        // pages available. The canonical Favorite destination remains intact.
        for member in members { space.splits.dissolve(containing:member.id) }
        space.splits.copyCompleteGroups(from:collection,
            mapping:Dictionary(uniqueKeysWithValues:members.map { ($0.id,$0.id) }))
        if select {
            let focus = space.splits.preferredTab(containing:members[0].id) ?? members[0].id
            space.setActiveTabID(focus);space.splits.focus(focus)
            changes.send(.activeTab)
        }
        changes.send(.structure);scheduleSave()
    }

    // MARK: - Suspension

    var allTabs: [Tab] {
        var capacity = 0
        for space in spaces { capacity += space.workspaceTabs.count }
        for profile in profiles { capacity += profile.favoriteTabs.count }
        var result: [Tab] = []
        result.reserveCapacity(capacity)
        var seen: Set<UUID> = []
        seen.reserveCapacity(capacity)
        for space in spaces {
            for tab in space.workspaceTabs where seen.insert(tab.id).inserted {
                result.append(tab)
            }
        }
        for profile in profiles {
            for tab in profile.favoriteTabs where seen.insert(tab.id).inserted {
                result.append(tab)
            }
        }
        return result
    }

    /// The tabs actually rendered. With a split on screen that is every one of
    /// its panes, not just the focused one: they are equally visible and
    /// suspending them would blank a page the user is looking at.
    var visibleTabIDs: Set<Tab.ID> {
        if let split = activeSplit { return Set(split.tabIDs) }
        return Set([activeTab?.id].compactMap { $0 })
    }

    /// Lets only the tabs on screen play media and pauses every other one, so a
    /// video or song stops when its tab is switched away from and never plays
    /// on in the background. Called on every change to what is visible -- a tab,
    /// space or split switch -- from the content pane, which is the one place
    /// that knows the switch has actually landed.
    func updateMediaSuspension() {
        let visible = visibleTabIDs
        for tab in allTabs {
            tab.setMediaSuspended(!visible.contains(tab.id))
        }
    }

    /// Tabs that must be loaded and unloaded together: the members of each
    /// split, in every space.
    var splitCohorts: [Set<Tab.ID>] {
        spaces.flatMap { $0.splits.layouts.map { Set($0.tabIDs) } }
    }

    // MARK: - Split view

    /// Each selected member brings its own independent split back on screen.
    var activeSplit: SplitLayout? { split(activeSpace) }

    func split(_ space: Space) -> SplitLayout? {
        space.splits.layout(containing: space.activeTabID)
    }

    func splitGroups(in space: Space) -> [SplitLayout] { space.splits.layouts }

    private func recordSplitUndoState(in space: Space? = nil) {
        let space = space ?? activeSpace
        lastSplitUndoState = SplitUndoState(spaceID: space.id, splits: space.splits, activeTabID: space.activeTabID)
    }

    var canUndoSplit: Bool { lastSplitUndoState?.spaceID == activeSpaceID }

    /// Undo retains all independent groups and never resurrects a closed tab.
    func undoSplit() {
        guard let undo = lastSplitUndoState, undo.spaceID == activeSpaceID else {
            unsplit()
            return
        }
        let space = activeSpace
        let current = SplitUndoState(spaceID: space.id, splits: space.splits, activeTabID: space.activeTabID)
        space.splits = undo.splits.retaining(Set(space.tabs.map(\.id)))
        if let tabID = undo.activeTabID, let tab = space.tabs.first(where: { $0.id == tabID }) {
            selectTab(tab)
        }
        lastSplitUndoState = current
        changes.send(.structure)
        changes.send(.activeTab)
        scheduleSave()
    }

    func isSticky(_ tabID: Tab.ID) -> Bool { activeSpace.splits.stickyTabIDs.contains(tabID) }

    func toggleStickPane(_ tabID: Tab.ID) {
        guard activeSpace.splits.layout(containing: tabID) != nil else { return }
        activeSpace.splits.toggleSticky(tabID)
        changes.send(.structure)
        changes.send(.activeTab)
        scheduleSave()
    }

    func stickActivePane() {
        guard let activeTab, activeSplit != nil else { return }
        toggleStickPane(activeTab.id)
    }

    func equalizeSplit() {
        guard let layout = activeSplit else { return }
        recordSplitUndoState()
        activeSpace.splits.update(layout.relaid(as: layout.grid))
        changes.send(.structure)
        changes.send(.activeTab)
        scheduleSave()
    }

    /// New split pages stay in their source profile, without domain routing.
    @discardableResult
    func openNewPageInSplit(_ url: URL, from source: Tab, grid: SplitLayout.Grid) -> Tab? {
        guard activeTab === source, activeSpace.tabs.contains(where: { $0 === source }),
              activeSplit?.isFull != true else { return nil }
        let tab = Tab(url: url, identity: activeSpace.identity)
        insert(tab, into: activeSpace, at: activeSpace.tabs.count, select: false)
        guard splitTabs([source, tab], grid: grid) else { closeTab(tab); return nil }
        selectTab(tab)
        return tab
    }

    func openLinkInSplit(_ url: URL, from sourceTab: Tab) {
        guard activeSpace.tabs.contains(where: { $0 === sourceTab }) else { return }
        if let split = activeSpace.splits.layout(containing: sourceTab.id),
           let otherID = split.tabIDs.first(where: { $0 != sourceTab.id }),
           let otherTab = activeSpace.tabs.first(where: { $0.id == otherID }) {
            otherTab.load(url)
            selectTab(otherTab)
            return
        }
        selectTab(sourceTab)
        openNewPageInSplit(url, from: sourceTab, grid: .sideBySide)
    }

    /// A new group preserves every unrelated group in this Space. Combining
    /// existing groups is atomic and always respects the four-pane limit.
    @discardableResult
    func splitTabs(_ tabs: [Tab], grid: SplitLayout.Grid = .grid) -> Bool {
        let space = activeSpace
        guard let first = tabs.first,
              tabs.allSatisfy({ candidate in space.tabs.contains { $0 === candidate } }) else { return false }
        var updated = space.splits
        guard updated.join(tabs.map(\.id), grid: grid) else { return false }
        return applySplit(updated,primary:first)
    }

    @discardableResult
    func splitSidebarTabs(_ tabs: [Tab], beside target: Tab, on side: SplitLayout.InsertionSide) -> Bool {
        let space = activeSpace
        guard space.tabs.contains(where: { $0 === target }),
              tabs.allSatisfy({ candidate in space.tabs.contains { $0 === candidate } }) else { return false }
        var updated = space.splits
        guard updated.insert(tabs.map(\.id),beside:target.id,on:side) else { return false }
        return applySplit(updated,primary:target)
    }

    private func applySplit(_ updated: SplitCollection, primary first: Tab) -> Bool {
        let space = activeSpace
        let previous = space.splits.layout(containing:first.id)
        guard let formed = updated.layout(containing:first.id) else { return false }
        guard updated != space.splits else { return true }
        recordSplitUndoState()
        space.splits = updated
        normalizeSplitSidebar(formed,primary:first,previous:previous)
        if let activeTab, formed.contains(activeTab.id) { space.splits.focus(activeTab.id) }
        else { selectTab(first) }
        changes.send(.structure)
        changes.send(.activeTab)
        scheduleSave()
        return true
    }

    func relaySplit(as grid: SplitLayout.Grid) {
        guard let layout = activeSplit else { return }
        recordSplitUndoState()
        activeSpace.splits.update(layout.relaid(as: grid))
        changes.send(.structure)
        changes.send(.activeTab)
        scheduleSave()
    }

    func updateSplitLayout(_ layout: SplitLayout) {
        guard activeSplit?.tabIDs == layout.tabIDs, activeSpace.splits.update(layout) else { return }
        scheduleSave()
    }

    /// Shared Favorites may participate in splits in multiple Spaces. Removing
    /// one repairs every affected group, including groups in the background.
    func removeFromSplit(_ tab: Tab) {
        removeFromSplit(tab,announcing:true)
    }

    private func removeFromSplit(_ tab: Tab, announcing: Bool) {
        let owners = spaces.filter { $0.splits.layout(containing: tab.id) != nil }
        guard let undoOwner = owners.first(where: { $0.id == activeSpaceID }) ?? owners.first else { return }
        recordSplitUndoState(in: undoOwner)
        for space in owners {
            guard let removal = space.splits.remove(tab.id) else { continue }
            let survivors: [Tab.ID]
            switch removal {
            case .dissolved(let remaining): survivors = remaining
            case .resized(let layout): survivors = layout.tabIDs
            }
            if space === activeSpace, activeTab?.id == tab.id,
               let survivor = space.tabs.first(where: { $0.id == survivors.first }) {
                if announcing { selectTab(survivor) }
                else {
                    space.setActiveTabID(survivor.id)
                    space.splits.focus(survivor.id)
                }
            }
        }
        if announcing {
            changes.send(.structure)
            changes.send(.activeTab)
            scheduleSave()
        }
    }

    @discardableResult
    func detachSplitPane(_ page:Tab,in owner:Space) -> Bool {
        guard spaces.contains(where:{ $0 === owner }),owner.tabs.contains(where:{ $0 === page }),
              let layout = owner.splits.layout(containing:page.id),
              layout.tabIDs.allSatisfy({ id in owner.tabs.first(where:{ $0.id == id })?.pinnedSiteID == nil }) else { return false }
        return changes.batch {
            selectSpace(owner);recordSplitUndoState()
            normalizeSplitSidebar(layout,primary:page,previous:layout)
            owner.splits.remove(page.id)
            changes.send(.structure);changes.send(.activeTab);scheduleSave();return true
        }
    }

    func unsplit() {
        guard let active = activeTab, let layout = activeSplit else { return }
        recordSplitUndoState()
        // Older snapshots may still have separated pane rows. Keep the unit's
        // location when those pages become independent, just as for new splits.
        normalizeSplitSidebar(layout,primary:active,previous:layout)
        activeSpace.splits.dissolve(containing: active.id)
        changes.send(.structure)
        changes.send(.activeTab)
        scheduleSave()
    }

    /// Releases the web views of tabs that are not on screen (or visible tabs
    /// when `allowVisible` is set for background-unfocused active-tab sleep).
    /// The tabs stay in the sidebar and come back where they were when next shown.
    @discardableResult
    func suspend(_ tabs: [Tab], allowVisible: Bool = false) -> Int {
        let protected = allowVisible ? Set<Tab.ID>() : visibleTabIDs
        var suspended = 0
        for tab in tabs where !protected.contains(tab.id) {
            tab.unload()
            suspended += 1
        }
        Metrics.log("suspend asked=\(tabs.count) suspended=\(suspended) stillLoaded=\(allTabs.count { $0.isLoaded })")
        return suspended
    }

    /// Sleeps one hidden tab because the person asked, saving what automatic
    /// sleep saves first: scroll positions, session storage and typed text.
    /// A page too busy to answer is not waited for.
    @discardableResult
    func sleepNow(_ tab: Tab, patience: Duration = .seconds(2)) async -> Bool {
        guard tab.isLoaded, !visibleTabIDs.contains(tab.id) else { return false }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            var waiting: CheckedContinuation<Void, Never>? = continuation
            let finish: @MainActor () -> Void = { waiting?.resume(); waiting = nil }
            Task { @MainActor in await tab.captureRehydrationState(force: true); finish() }
            Task { @MainActor in try? await Task.sleep(for: patience); finish() }
        }
        return suspend([tab]) == 1
    }

    // MARK: - History

    func historySuggestions(matching prefix: String, limit: Int = 8) async -> [HistoryEntry] {
        let identity = activeSpace.identity
        guard let database else { return [] }
        let result = (try? await database.suggestions(matching: prefix, limit: limit)) ?? []
        return activeSpace.identity == identity ? result : []
    }

    func topSites(limit: Int = 8) async -> [HistoryEntry] {
        let identity = activeSpace.identity
        guard let database else { return [] }
        let result = (try? await database.topSites(limit: limit)) ?? []
        return activeSpace.identity == identity ? result : []
    }

    @discardableResult
    func enrichArcTopSites(_ sites: [BrowserTopSite], for identity: Space.Identity) -> Int {
        guard !identity.isPrivate, let profile = profiles.first(where: { $0.identity == identity }) else { return 0 }
        let valid = sites.filter(\.isValid)
        if var existing = profile.preferences.arcTopSites {
            var changed = false
            for index in existing.indices where existing[index].favicon == nil {
                guard let candidate = valid.first(where: { $0.url == existing[index].url }),
                      let icon = candidate.favicon, icon.matches(existing[index].url) else { continue }
                existing[index].favicon = icon
                changed = true
            }
            if changed { profile.preferences.arcTopSites = existing; saveNow() }
            return 0
        }
        profile.preferences.arcTopSites = valid
        saveNow()
        return valid.count
    }

    func recentHistory(limit: Int = 100) async -> [HistoryEntry] {
        let identity = activeSpace.identity
        guard let database else { return [] }
        let result = (try? await database.recentHistory(limit: limit)) ?? []
        return activeSpace.identity == identity ? result : []
    }

    /// Forgets every visit. Asked for from the menu, so a failure is said out
    /// loud rather than left as a silent no-op the user would read as success.
    func clearHistory() {
        let profile = activeSpace.profile
        profile.preferences.arcTopSites = []
        if profile.preferences.folderCommandHistory != nil {
            profile.preferences.folderCommandHistory = profile.identity.isPrivate ? nil : FolderCommandHistory()
        }
        privateFolderCommands[profile.id] = nil
        saveNow()
        guard let database else { return }
        Task {
            do {
                try await database.clearHistory()
            } catch {
                reportHistoryFailure()
            }
        }
    }

    // MARK: - Bookmarks

    var activeTabIsBookmarked: Bool {
        guard let url = activeTab?.url else { return false }
        return bookmarks.contains { $0.url == url }
    }

    func toggleBookmarkForActiveTab() {
        guard let database, let tab = activeTab else { return }
        let url = tab.url
        let title = tab.displayTitle
        let isBookmarked = activeTabIsBookmarked
        Task {
            do {
                if isBookmarked {
                    try await database.removeBookmark(url: url)
                } else {
                    try await database.addBookmark(url: url, title: title)
                }
            } catch {
                // `loadBookmarks` below re-reads the store, so on a failure the
                // star simply does not move. Without this it looks like the
                // page refused to be saved for no reason.
                showToast?(Toast(
                    symbolName: "exclamationmark.triangle",
                    message: isBookmarked ? "Could not remove the bookmark" : "Could not save the bookmark",
                    identity: "toggle-bookmark"
                ))
            }
            loadBookmarks()
        }
    }

    /// Pushes the Browsing pane's web preferences to every page already open.
    func applyWebPreferences() {
        for tab in allTabs {
            guard let preferences = tab.currentWebView?.configuration.preferences else { continue }
            preferences.minimumFontSize = settings.effectiveMinimumFontSize
            preferences.tabFocusesLinks = settings.tabFocusesLinks
        }
    }

    /// Removes history older than the retention setting, if there is one.
    ///
    /// Scheduled, not asked for: it runs at launch and when the setting
    /// changes. A failure is not something to interrupt someone with mid-task,
    /// and the next launch tries again, so this one stays best-effort.
    func pruneHistory() {
        guard let database, let cutoff = settings.historyRetention.cutoff() else { return }
        let profile = activeSpace.profile
        Task {
            do {
                try await database.deleteHistory(before: cutoff)
                if let sites = profile.preferences.arcTopSites, !sites.isEmpty {
                    var retained: [BrowserTopSite] = []
                    for site in sites {
                        if !(try await database.suggestions(matching: AddressFormatter.display(site.url), limit: 1)).isEmpty {
                            retained.append(site)
                        }
                    }
                    guard profile.preferences.arcTopSites == sites else { return }
                    profile.preferences.arcTopSites = retained
                    saveNow()
                }
            } catch { /* Retention remains best effort. */ }
        }
    }

    /// Says that history could not be cleared, once, wherever it was tried
    /// from. One identity, so Clear History and a reset do not stack two
    /// identical messages.
    private func reportHistoryFailure() {
        showToast?(Toast(
            symbolName: "exclamationmark.triangle",
            message: "Could not clear your history",
            identity: "clear-history"
        ))
    }

    /// Every space's identity that keeps data on disk.
    var storedIdentities: [Space.Identity] { profiles.map(\.identity) + [.standard] }

    /// Cookies gone from every space, on the schedule the user set.
    func deleteCookiesIfDue() {
        guard settings.cookieDeletion.isDue(lastDeletion: settings.lastCookieDeletion) else { return }
        let identities = storedIdentities
        Task {
            await WebsiteData.removeAll(types: WebsiteData.cookieTypes, for: identities)
            settings.lastCookieDeletion = .now
        }
    }

    /// Everything browsed: history, every space's website data, the closed
    /// tab list. Spaces, bookmarks and settings stay; they are the user's
    /// work, not the web's residue.
    func resetBrowsingData() async {
        closedTabs.removeAll()
        for profile in profiles {
            profile.preferences.arcTopSites = []
            if profile.preferences.folderCommandHistory != nil {
                profile.preferences.folderCommandHistory = profile.identity.isPrivate ? nil : FolderCommandHistory()
            }
        }
        privateFolderCommands.removeAll()
        saveNow()
        for identity in Set(storedIdentities) {
            guard let database = database(for: identity) else { continue }
            do {
                try await database.clearHistory()
            } catch {
                reportHistoryFailure()
            }
        }
        await WebsiteData.removeAll(for: storedIdentities)
        saveNow()
        settings.lastCookieDeletion = .now
        for tab in allTabs where tab.isLoaded { tab.reload() }
    }

    /// Clears the assigned profile's website data and refreshes its loaded
    /// pages in every Space, including shared Favorites.
    func clearSpaceData(for space: Space) async {
        let identity = space.identity
        await WebsiteData.clearSpaceData(for: identity)
        for tab in allTabs where tab.identity == identity && tab.isLoaded {
            tab.reload()
        }
        changes.send(.tabs)
    }

    /// Clears data for the currently active space.
    func clearActiveSpaceData() async {
        await clearSpaceData(for: activeSpace)
    }

    /// Adds bookmarks read from another browser's file, keeping the folders
    /// they came in. Duplicates by address update the title and folder rather
    /// than doubling up.
    func importBookmarks(_ entries: [BookmarkImporter.Entry]) async -> Int {
        guard let database, !entries.isEmpty else { return 0 }
        // `bookmarks()` orders by `created_at` descending, so the first entry
        // is stamped latest and stays first; a millisecond step keeps a whole
        // export in source order without spreading it across real time.
        let base = Date()
        let items = entries.enumerated().map { index, entry in
            (url: entry.url,
             title: entry.title,
             folder: entry.folderPath.joined(separator: "/"),
             date: base.addingTimeInterval(-Double(index) * 0.001))
        }
        let added: Int
        do {
            added = try await database.importBookmarks(items)
        } catch {
            // The pane that asked shows the count it gets back, and a bare "0"
            // with no explanation reads as "your file had nothing in it".
            added = 0
            showToast?(Toast(
                symbolName: "exclamationmark.triangle",
                message: "Could not import your bookmarks",
                identity: "import-bookmarks"
            ))
        }
        loadBookmarks()
        return added
    }

    /// Adds history read from another browser's file. The key each page is
    /// matched on is generated the same way a live visit's is, so imported
    /// pages surface in the omnibox exactly as browsed ones do. Returns how
    /// many pages were added.
    func importHistory(_ visits: [HistoryImporter.Visit]) async -> Int {
        guard let database, !visits.isEmpty else { return 0 }
        let items = visits.map { visit in
            (url: visit.url,
             title: visit.title,
             key: AddressFormatter.display(visit.url),
             date: visit.lastVisited)
        }
        return (try? await database.importVisits(items)) ?? 0
    }

    /// Opens the tabs another browser had, gathered into one new group in the
    /// active space. They are inserted straight into that space rather than
    /// through `newTab`, so routing rules do not scatter an import across
    /// spaces, and none is selected -- an import should not yank the user to a
    /// page. Restored (not fresh) tabs carry their title before they load, the
    /// way a relaunch does. Returns how many tabs were opened.
    @discardableResult
    func importTabs(_ imported: [TabSessionImporter.Tab], groupName: String) -> Int {
        guard !imported.isEmpty else { return 0 }
        let space = activeSpace
        var opened: [Tab] = []
        for item in imported {
            let snapshot = SessionSnapshot.Tab(
                url: item.url,
                title: item.title.isEmpty ? nil : item.title,
                groupID: nil,
                customName: nil,
                pinnedSiteID: nil,
                interactionState: nil
            )
            let tab = Tab(restoring: snapshot, identity: space.identity)
            insert(tab, into: space, at: space.tabs.count, select: false)
            opened.append(tab)
        }
        createGroup(named: groupName, containing: opened)
        return opened.count
    }

    /// Injects cookies read from another browser into the active space's own
    /// store, so the sites the user was signed into there are signed in here.
    /// The space's loaded pages reload so they pick the session up. Returns how
    /// many cookies were set. Cookies are per space, so an import lands in the
    /// space in front, not across all of them.
    func importCookies(_ cookies: [CookieImporter.Cookie]) async -> Int {
        let store = WebEnvironment.shared.dataStore(for: activeSpace.identity).httpCookieStore
        var count = 0
        for cookie in cookies {
            guard let httpCookie = Self.httpCookie(from: cookie) else { continue }
            await withCheckedContinuation { continuation in
                store.setCookie(httpCookie) { continuation.resume() }
            }
            count += 1
        }
        for tab in activeSpace.tabs where tab.isLoaded { tab.reload() }
        return count
    }

    private static func httpCookie(from cookie: CookieImporter.Cookie) -> HTTPCookie? {
        var properties: [HTTPCookiePropertyKey: Any] = [
            .name: cookie.name,
            .value: cookie.value,
            .domain: cookie.domain,
            .path: cookie.path
        ]
        if let expires = cookie.expires { properties[.expires] = expires }
        if cookie.isSecure { properties[.secure] = "TRUE" }
        return HTTPCookie(properties: properties)
    }

    /// The space links from other apps land in when the General pane says
    /// "Default space": the chosen one, else the first.
    var defaultSpace: Space {
        spaces.first { $0.id == settings.defaultSpaceID } ?? spaces[0]
    }

    /// Bookmarks every tab in the active space that is not bookmarked already.
    func bookmarkAllTabs() {
        guard let database else { return }
        let known = Set(bookmarks.map(\.url))
        let pages = activeSpace.tabs
            .filter { !known.contains($0.url) }
            .map { ($0.url, $0.displayTitle) }
        guard !pages.isEmpty else { return }
        Task {
            for (url, title) in pages {
                try? await database.addBookmark(url: url, title: title)
            }
            loadBookmarks()
        }
    }

    func removeBookmark(_ bookmark: Bookmark) {
        guard let database else { return }
        Task {
            try? await database.removeBookmark(url: bookmark.url)
            loadBookmarks()
        }
    }

    private func loadBookmarks() {
        let identity = activeSpace.identity
        guard let database else { bookmarks = []; changes.send(.bookmarks); return }
        Task {
            let loaded = (try? await database.bookmarks()) ?? []
            guard activeSpace.identity == identity else { return }
            guard loaded != bookmarks else { return }
            bookmarks = loaded
            changes.send(.bookmarks)
        }
    }

    func searchBookmarks(query: String, tag: String? = nil) async -> [Bookmark] {
        guard let database else { return [] }
        return (try? await database.searchBookmarks(query: query, tag: tag)) ?? []
    }

    func allBookmarkTags() async -> [String] {
        guard let database else { return [] }
        return (try? await database.allBookmarkTags()) ?? []
    }

    func setBookmarkTags(_ tags: [String], for url: URL) async {
        guard let database else { return }
        try? await database.setBookmarkTags(tags, for: url)
        loadBookmarks()
    }

    func addBookmarkTag(_ tag: String, to url: URL) async {
        guard let database else { return }
        try? await database.addBookmarkTag(tag, to: url)
        loadBookmarks()
    }

    func removeBookmarkTag(_ tag: String, from url: URL) async {
        guard let database else { return }
        try? await database.removeBookmarkTag(tag, from: url)
        loadBookmarks()
    }

    func findDuplicateBookmarks() async -> [[Bookmark]] {
        guard let database else { return [] }
        return (try? await database.findDuplicateBookmarks()) ?? []
    }

    @discardableResult
    func cleanupDuplicateBookmarks() async -> Int {
        guard let database else { return 0 }
        let count = (try? await database.cleanupDuplicateBookmarks()) ?? 0
        if count > 0 {
            loadBookmarks()
        }
        return count
    }

    func searchHistoryFullText(query: String, limit: Int = 50) async -> [FullTextHistoryResult] {
        guard let database else { return [] }
        return (try? await database.searchHistoryFullText(query: query, limit: limit)) ?? []
    }

    // MARK: - Persistence

    private func archivedTabsBySpace() -> [UUID: [SessionSnapshot.Archived]] {
        let nonPrivateIDs = Set(spaces.filter { !$0.isPrivate }.map(\.id))
        var grouped: [UUID: [SessionSnapshot.Archived]] = [:]
        for record in archivedTabs where nonPrivateIDs.contains(record.spaceID) {
            grouped[record.spaceID, default: []].append(record.stored)
        }
        return grouped
    }

    /// Writes the session after a short delay, collapsing bursts of changes.
    private func scheduleSave() {
        saveTask?.cancel()
        saveTask = Task { [weak self] in
            try? await Task.sleep(for: Self.saveDelay)
            guard !Task.isCancelled else { return }
            guard let self else { return }
            self.saveTask = nil
            self.sessionStore.enqueue(self.snapshot(includeArchivedTabs: false))
            if self.archiveDirty {
                self.archiveDirty = false
                self.archiveStore.enqueue(self.archivedTabsBySpace())
            }
        }
    }

    /// Writes immediately. Called on quit, where a delayed write would be lost.
    func saveNow() {
        saveTask?.cancel()
        saveTask = nil
        let snap = snapshot(includeArchivedTabs: false)
        try? sessionStore.save(snap)
        if archiveDirty {
            archiveDirty = false
            try? archiveStore.save(archivedTabsBySpace())
        }
        // Reclaim orphaned out-of-line `.barcstate` files no longer referenced
        // by any live tab, favorite, archived tab, or undo-close entry.
        var keep = Set<String>()
        for space in snap.spaces {
            for tab in space.tabs { if let k = tab.interactionStateKey { keep.insert(k) } }
        }
        for archived in archivedTabs {
            for t in archived.snapshots { if let k = t.interactionStateKey { keep.insert(k) } }
        }
        for profile in snap.profiles ?? [] {
            for tab in profile.favoriteTabs ?? [] { if let k = tab.interactionStateKey { keep.insert(k) } }
        }
        for closed in closedTabs {
            if let k = closed.snapshot.interactionStateKey { keep.insert(k) }
        }
        InteractionStateStore.shared.prune(keeping: keep)
        var keepPageKeys = Set(allTabs.map { $0.id.uuidString })
        keepPageKeys.formUnion(keep)
        TabRehydrationStore.shared.prune(keeping: keepPageKeys)
    }

    /// Import completion includes the final profile preferences. Propagate a
    /// write failure to the importer instead of reporting an unsaved success.
    func commitArcImport() throws {
        saveTask?.cancel()
        saveTask = nil
        try sessionStore.save(snapshot(includeArchivedTabs: false))
        if archiveDirty {
            archiveDirty = false
            try archiveStore.save(archivedTabsBySpace())
        }
    }

    func snapshot(includeArchivedTabs: Bool = true) -> SessionSnapshot {
        SessionSnapshot(
            spaces: spaces.map { space in
                SessionSnapshot.Space(
                    id: space.id,
                    name: space.name,
                    // A private space keeps its name and its colour, and
                    // nothing it browsed: "not written to disk" includes the
                    // list of what was open.
                    tabs: space.isPrivate ? [] : space.tabs.map { $0.snapshot() },
                    activeTabIndex: space.isPrivate ? nil : space.activeTab.flatMap { space.index(of: $0) },
                    profileID: space.profile.id,
                    profileName: space.profile.name,
                    activeFavoriteID: space.activeTab?.pinnedSiteID,
                    identity: space.identity,
                    theme: space.theme.rawValue,
                    border: space.border,
                    look: space.look,
                    groups: space.groups.map {
                        SessionSnapshot.Group(
                            id: $0.id,
                            name: $0.name,
                            emoji: $0.emoji,
                            tint: $0.tint.hexString,
                            appearance: $0.appearance.isStandard ? nil : $0.appearance,
                            isCollapsed: $0.isCollapsed,
                            parentID: $0.parentID,
                            symbolName: $0.symbolName,
                            iconFileName: $0.iconFileName,
                            isLive: $0.isLive ? true : nil,
                            isLocked: $0.isLocked ? true : nil,
                            sidebarPosition: $0.sidebarPosition,
                            badgeIcon: $0.badgeIcon,
                            iconWasCustomized: $0.hasUserChosenIcon ? true : nil
                        )
                    },
                    pinnedSites: space.isPrivate ? nil : space.pinnedSites.map {
                        SessionSnapshot.Pinned(id: $0.id, url: $0.url, title: $0.title,split:$0.split,icon:$0.icon.isCustomized ? $0.icon:nil)
                    },
                    archiveHours: space.archiveHours,
                    // Written in the order archived, so the list restores the
                    // way it was built; the reading order is applied on the way
                    // out, in `archivedTabs(in:)`. Omitted from `session.json`
                    // when persisted out-of-line in `ArchiveStore`.
                    archivedTabs: (!includeArchivedTabs || space.isPrivate) ? nil : archivedTabs
                        .filter { $0.spaceID == space.id }
                        .map(\.stored),
                    downloadsDirectoryPath: space.downloadsDirectoryPath,
                    bookmarkFolder: space.bookmarkFolder,
                    enabledExtensionIDs: space.enabledExtensionIDs.map(Array.init),
                    passwordVaultAccount: space.passwordVaultAccount,
                    customProxy: space.customProxy,
                    searchEngineID: space.searchEngineID,
                    userAgent: space.userAgent,
                    sleepMinutes: space.sleepMinutes,
                    defaultZoom: space.defaultZoom,
                    icon: space.icon,
                    splits: space.isPrivate ? nil : space.splits.snapshot(tabIDs: space.tabs.map(\.id)),
                    importedSplitIDs:space.isPrivate || space.importedSplitIDs.isEmpty ? nil:
                        space.importedSplitIDs.sorted { $0.uuidString < $1.uuidString }
                )
            },
            activeSpaceIndex: spaces.firstIndex { $0.id == activeSpaceID } ?? 0,
            profiles: profiles.map { $0.snapshot() }
        )
    }

    /// Restores shared profile identities without moving or copying website data.
    static func spaces(from snapshot: SessionSnapshot) -> [Space]? {
        let legacyProfiles = snapshot.profiles ?? []
        var profilesByIdentity: [Space.Identity: BrowserProfile] = [:]
        var hasPreferences: Set<Space.Identity> = []
        for stored in legacyProfiles {
            let profile = BrowserProfile.restore(stored)
            if let existing = profilesByIdentity[profile.identity] { existing.mergeFavorites(from: profile) }
            else { profilesByIdentity[profile.identity] = profile }
            if stored.preferences != nil { hasPreferences.insert(profile.identity) }
        }

        func migratedIdentity(for stored: SessionSnapshot.Space) -> Space.Identity {
            guard let profile = legacyProfiles.first(where: { $0.id == stored.profileID }) else { return .standard }
            switch profile.kind {
            case .standard: return .standard
            case .isolated(let identifier): return .isolated(identifier)
            case .ephemeral: return .ephemeral(profile.id)
            }
        }

        func profile(for stored: SessionSnapshot.Space, identity: Space.Identity) -> BrowserProfile {
            let profile = profilesByIdentity[identity] ?? BrowserProfile(name: stored.profileName ?? (identity == .standard ? "Default" : stored.name), identity: identity)
            profilesByIdentity[identity] = profile
            if hasPreferences.insert(identity).inserted {
                profile.preferences = ProfilePreferences(archiveHours: stored.archiveHours, downloadsDirectoryPath: stored.downloadsDirectoryPath,
                    bookmarkFolder: stored.bookmarkFolder, enabledExtensionIDs: stored.enabledExtensionIDs.map(Set.init),
                    passwordVaultAccount: stored.passwordVaultAccount, customProxy: stored.customProxy,
                    searchEngineID: stored.searchEngineID, userAgent: stored.userAgent, sleepMinutes: stored.sleepMinutes, defaultZoom: stored.defaultZoom)
            }
            return profile
        }

        let spaces = snapshot.spaces.map { stored -> Space in
            let identity = stored.identity ?? migratedIdentity(for: stored)
            let profile = profile(for: stored, identity: identity)
            let legacyTheme = legacyProfiles.first { $0.id == stored.profileID }?.theme
            let space = Space(
                id: stored.id ?? UUID(),
                name: stored.name,
                identity: identity,
                profile: profile,
                theme: SpaceTheme(storedValue: stored.theme ?? legacyTheme),
                border: stored.border ?? .none,
                look: stored.look ?? SpaceLook(),
                archiveHours: stored.archiveHours,
                downloadsDirectoryPath: stored.downloadsDirectoryPath,
                bookmarkFolder: stored.bookmarkFolder,
                enabledExtensionIDs: stored.enabledExtensionIDs.map(Set.init),
                passwordVaultAccount: stored.passwordVaultAccount,
                customProxy: stored.customProxy,
                searchEngineID: stored.searchEngineID,
                userAgent: stored.userAgent,
                sleepMinutes: stored.sleepMinutes,
                defaultZoom: stored.defaultZoom
            )
            space.icon = stored.icon ?? .automatic
            if space.look.favoritesHintDismissed && profile.preferences.favoritesHintDismissed == nil {
                profile.preferences.favoritesHintDismissed = true
            }
            WebEnvironment.shared.setFonts(space.look.fonts, for: space.identity)
            let groups = (stored.groups ?? []).map {
                TabGroup(
                    id: $0.id,
                    name: $0.name,
                    emoji: $0.emoji,
                    tint: NSColor(hexString: $0.tint) ?? .controlAccentColor,
                    appearance: $0.appearance ?? .standard,
                    isCollapsed: $0.isCollapsed,
                    parentID: $0.parentID,
                    symbolName: $0.symbolName,
                    iconFileName: $0.iconFileName,
                    isLive: $0.isLive ?? false,
                    isLocked: $0.isLocked ?? false,
                    sidebarPosition: $0.sidebarPosition,
                    badgeIcon: $0.badgeIcon,
                    hasUserChosenIcon: $0.iconWasCustomized ?? false
                )
            }
            space.restore(
                groups: groups,
                pinnedSites: (stored.pinnedSites ?? []).map {
                    PinnedSite(id: $0.id, url: $0.url, title: $0.title,split:$0.split,icon:$0.icon ?? .automatic)
                }
            )

            // A parent that did not survive the restore leaves a root folder
            // rather than an invisible one.
            let knownGroupIDs = Set(groups.map(\.id))
            for group in groups where group.parentID.map({ !knownGroupIDs.contains($0) }) ?? false {
                group.parentID = nil
            }
            var restoredSelection: [Tab] = []
            for tab in stored.tabs {
                var tab = tab
                // A tab whose group is gone becomes ungrouped rather than
                // invisible in the sidebar.
                if let id = tab.groupID, !knownGroupIDs.contains(id) { tab.groupID = nil }
                let restored = Tab(restoring: tab, identity: identity)
                space.insert(restored, at: space.workspaceTabs.count)
                let canonical = restored.pinnedSiteID.flatMap { pin in
                    space.profile.favoriteTabs.first { $0.pinnedSiteID == pin && $0.pinnedMemberID == restored.pinnedMemberID }
                }
                restoredSelection.append(canonical ?? restored)
            }
            if let favoriteID = stored.activeFavoriteID, let tab = space.tab(forPin: favoriteID) {
                let selected = stored.activeTabIndex.flatMap { restoredSelection.indices.contains($0) ? restoredSelection[$0]:nil }
                space.setActiveTabID(selected?.pinnedSiteID == favoriteID ? selected?.id:tab.id)
            } else if let index = stored.activeTabIndex, restoredSelection.indices.contains(index) {
                space.setActiveTabID(restoredSelection[index].id)
            } else { space.setActiveTabID(space.tabs.first?.id) }
            if !space.isPrivate {
                space.splits = SplitCollection.restoring(stored.splits, tabIDs: restoredSelection.map(\.id))
                space.importedSplitIDs = Set(stored.importedSplitIDs ?? [])
            }
            return space
        }
        return spaces.isEmpty ? nil : spaces
    }

    /// Merges spaces, folders, pinned sites, and tabs from a snapshot into the current session.
    func mergeSnapshot(_ snapshot: SessionSnapshot, mergeTabs: Bool = true) {
        guard let incomingSpaces = Self.spaces(from: snapshot), !incomingSpaces.isEmpty else { return }

        for incomingSpace in incomingSpaces {
            if let existing = spaces.first(where: {
                $0.name.localizedCaseInsensitiveCompare(incomingSpace.name) == .orderedSame
            }) {
                // Merge groups
                let existingGroupIDs = Set(existing.groups.map(\.id))
                for group in incomingSpace.groups where !existingGroupIDs.contains(group.id) {
                    existing.addGroup(group)
                }

                // Merge pinned sites
                for pin in incomingSpace.pinnedSites { existing.addPinnedSite(pin) }

                // Merge tabs if enabled
                if mergeTabs {
                    let existingURLs = Set(existing.tabs.map(\.url.absoluteString))
                    var bindings:[UUID:UUID] = [:]
                    for tab in incomingSpace.tabs {
                        if let pinID = tab.pinnedSiteID,
                           incomingSpace.pinnedSites.contains(where:{ $0.id == pinID && $0.split != nil }) {
                            var saved = tab.snapshot()
                            if tab.identity != existing.identity { saved.interactionState = nil; saved.hibernationViewport = nil }
                            let page = Tab(restoring:saved,identity:existing.identity)
                            adopt(page);existing.insert(page,at:existing.tabs.count)
                            let canonical = page.pinnedSiteID.flatMap { id in
                                existing.profile.favoriteTabs.first { $0.pinnedSiteID == id && $0.pinnedMemberID == page.pinnedMemberID }
                            }
                            bindings[tab.id] = canonical?.id ?? page.id
                        } else if !existingURLs.contains(tab.url.absoluteString) {
                            adopt(tab);existing.insert(tab,at:existing.tabs.count)
                            bindings[tab.id] = tab.id
                        }
                    }
                    existing.splits.copyCompleteGroups(from:incomingSpace.splits,mapping:bindings)
                }
            } else {
                for tab in incomingSpace.tabs { adopt(tab) }
                if incomingSpace.tabs.isEmpty {
                    let tab = Tab(url: settings.newTabURL(isPrivate: incomingSpace.isPrivate), identity: incomingSpace.identity)
                    adopt(tab)
                    incomingSpace.insert(tab, at: 0)
                }
                spaces.append(incomingSpace)
            }
        }

        reconcileProfiles()
        changes.send(.spaces)
        changes.send(.tabs)
        changes.send(.structure)
        scheduleSave()
    }

    /// Replaces the session completely with the snapshot.
    /// Arc imports merge by stable source IDs, never by display name or URL.
    /// Repeated URLs are legitimate separate tabs and must survive the import.
    @discardableResult
    func applyArcSpaces(_ incoming: [SessionSnapshot.Space]) throws -> (tabs: Int, archived: Int, spaces: Int, folders: Int, favorites: Int) {
        try changes.batch { try applyArcSpaceRecords(incoming) }
    }

    private func applyArcSpaceRecords(_ incoming:[SessionSnapshot.Space]) throws -> (tabs:Int,archived:Int,spaces:Int,folders:Int,favorites:Int) {
        var addedTabs = 0
        var addedArchived = 0
        var addedSpaces = 0
        var addedFolders = 0
        var addedFavorites = 0
        for stored in incoming {
            guard let id = stored.id, let identity = stored.identity else { continue }
            if let existing = spaces.first(where: { $0.id == id }), existing.identity != identity {
                throw ArcImportFailure.invalidSidebar
            }
            guard let built = Self.spaces(from: SessionSnapshot(spaces: [stored], activeSpaceIndex: 0))?.first else { continue }
            let space: Space
            if let existing = spaces.first(where: { $0.id == id }) {
                space = existing
                if !space.profile.hasCustomName, let name = stored.profileName, !name.isEmpty { space.profile.name = name }
                if space.icon == .automatic, !space.look.spaceIconWasCustomized, built.icon != .automatic {
                    space.icon = built.icon
                }
                if space.look.sidebarWidth == nil, let width = built.look.sidebarWidth {
                    space.look.sidebarWidth = width
                }
                if !space.look.dockVisibilityWasCustomized, !built.look.showsInDock {
                    space.look.showsInDock = false
                }
                // Enrich an older import only while its original accent is
                // unchanged. User colour/gradient edits always win.
                if space.theme == .custom, space.look.gradient == nil,
                   !space.look.importedChromeWasCustomized,
                   space.look.customColorHex?.lowercased() == built.look.customColorHex?.lowercased(),
                   let chrome = built.look.importedChrome {
                    space.look.importedChrome = space.look.importedChrome?.enrichingPalette(from: chrome) ?? chrome
                }
                if let engine = stored.searchEngineID { space.searchEngineID = engine }
                for group in built.groups where !space.groups.contains(where: { $0.id == group.id }) { space.addGroup(group); addedFolders += 1 }
                for group in built.groups {
                    guard let current = space.group(withID: group.id), !current.hasUserChosenIcon,
                          current.emoji == nil, current.iconFileName == nil,
                          current.symbolName == nil || current.symbolName == "folder" || current.symbolName == "arc.github.folder",
                          let badge = group.badgeIcon else { continue }
                    current.badgeIcon = badge
                }
                let upgraded = prepareArcFavoriteSplits(stored,into:space)
                addedTabs += upgraded.tabs;addedFavorites += upgraded.favorites
                for pin in built.pinnedSites where pin.split == nil {
                    let before = space.pinnedSites.count
                    space.addPinnedSite(pin)
                    addedFavorites += space.pinnedSites.count - before
                }
            } else {
                space = built
                for tab in space.tabs { adopt(tab) }
                addedTabs += space.tabs.count
                addedFolders += space.groups.count
                addedFavorites += space.pinnedSites.count
                spaces.append(space)
                addedSpaces += 1
            }
            let known = Set(space.tabs.compactMap(\.importedSourceID)).union(space.profile.importedFavoriteIDs)
                .union(archivedTabs.filter { $0.spaceID == id }.flatMap(\.snapshots).compactMap(\.importedSourceID))
            let incomingIcons = Dictionary(stored.tabs.compactMap { tab -> (String, PageFavicon)? in
                guard let key = tab.importedSourceID, let icon = tab.favicon else { return nil }
                return (key, icon)
            }, uniquingKeysWith: { first, _ in first })
            for tab in space.tabs where tab.restoredFavicon == nil {
                if let key = tab.importedSourceID, let icon = incomingIcons[key], icon.matches(tab.url) {
                    tab.restoredFavicon = icon
                }
            }
            for tab in stored.tabs where tab.importedSourceID.map({ !known.contains($0) }) ?? false {
                let restored = Tab(restoring: tab, identity: identity)
                adopt(restored)
                space.insert(restored, at: space.tabs.count)
                addedTabs += 1
            }
            if space.activeTabID == nil { space.setActiveTabID(space.tabs.first?.id) }
            if space.tabs.isEmpty {
                let start = Tab(url: settings.newTabURL(isPrivate: false), identity: identity)
                adopt(start); space.insert(start, at: 0); space.setActiveTabID(start.id)
            }
            var knownArchive = Set(archivedTabs.filter { $0.spaceID == id }.flatMap(\.snapshots).compactMap(\.importedSourceID))
                .union(space.tabs.compactMap(\.importedSourceID))
            for record in stored.archivedTabs ?? [] where record.tab.importedSourceID.map({ !knownArchive.contains($0) }) ?? false {
                archivedTabs.append(ArchivedTab(stored:record,spaceID:id))
                knownArchive.formUnion(record.tabs.compactMap(\.importedSourceID))
                addedArchived += 1
            }
            mergeArcSplits(stored,into:space)
        }
        reconcileProfiles()
        for stored in incoming {
            guard let owner = spaces.first(where:{ $0.id == stored.id }) else { continue }
            for original in stored.groups ?? [] where original.isLive == true && original.symbolName == "arc.github.folder" {
                if let group = owner.group(withID:original.id) { _ = enableGitHubLiveFolder(group,in:owner) }
            }
        }
        changes.send(.spaces)
        changes.send(.tabs)
        changes.send(.structure)
        changes.send(.bookmarks)
        // A reported success must represent a durable session, not a debounced save.
        try sessionStore.save(snapshot())
        return (addedTabs, addedArchived, addedSpaces, addedFolders, addedFavorites)
    }

    /// Restore the selected Arc Spaces' relative order while leaving unrelated
    /// Spaces in their existing slots. The active Space keeps its identity.
    func applyArcSpaceOrder(_ orderedIDs: [UUID]) throws {
        let selected = Set(orderedIDs)
        let positions = spaces.indices.filter { selected.contains(spaces[$0].id) }
        let incoming = spaces.filter { selected.contains($0.id) }.sorted {
            (orderedIDs.firstIndex(of: $0.id) ?? .max) < (orderedIDs.firstIndex(of: $1.id) ?? .max)
        }
        guard positions.map({ spaces[$0].id }) != incoming.map(\.id) else { return }
        for (position, space) in zip(positions, incoming) { spaces[position] = space }
        changes.send(.spaces)
        changes.send(.structure)
        try sessionStore.save(snapshot())
    }

    func replaceWithSnapshot(_ snapshot: SessionSnapshot) {
        guard let newSpaces = Self.spaces(from: snapshot), !newSpaces.isEmpty else { return }

        for tab in allTabs { forget(tab) }
        tabSubscriptions.removeAll()
        self.spaces = newSpaces
        self.archivedTabs = zip(newSpaces,snapshot.spaces).flatMap { space,stored in
            (stored.archivedTabs ?? []).map { ArchivedTab(stored:$0,spaceID:space.id) }
        }
        lastSplitUndoState = nil
        self.profiles = Self.profileList(from: snapshot, spaces: newSpaces)
        let index = min(max(snapshot.activeSpaceIndex, 0), newSpaces.count - 1)
        self.activeSpaceID = newSpaces[index].id

        for profile in profiles { for tab in profile.favoriteTabs { adopt(tab) } }
        for space in newSpaces {
            for tab in space.tabs { adopt(tab) }
            if space.tabs.isEmpty {
                let tab = Tab(url: settings.newTabURL(isPrivate: space.isPrivate), identity: space.identity)
                adopt(tab)
                space.insert(tab, at: 0)
            }
        }

        changes.send(.spaces)
        changes.send(.tabs)
        changes.send(.activeTab)
        changes.send(.structure)
        scheduleSave()
    }

    /// Fetches all bookmarks asynchronously.
    func allBookmarks() async -> [Bookmark] {
        guard let database else { return bookmarks }
        return (try? await database.bookmarks()) ?? bookmarks
    }

    /// Imports sync bookmarks into the database and reloads bookmarks.
    /// The newest visits, for the sync archive. Nothing when history is
    /// off, so a device that keeps no history contributes none.
    func recentVisits(limit: Int = SyncArchive.historyLimit) async -> [SyncVisit] {
        guard let database, !settings.historyDisabled else { return [] }
        return (try? await database.recentVisits(limit: limit)) ?? []
    }

    /// Visits from other devices; the ones already here are skipped.
    @discardableResult
    func importSyncVisits(_ visits: [SyncVisit]) async -> Int {
        guard let database, !visits.isEmpty else { return 0 }
        return (try? await database.mergeVisits(visits)) ?? 0
    }

    /// Merges bookmarks that arrived from another Mac.
    ///
    /// Background, and not something anyone asked for at this moment: the next
    /// sync carries the same records again, so a failure stays best-effort
    /// rather than raising a toast about a device nobody is looking at.
    func importSyncBookmarks(_ items: [SyncBookmark]) async {
        guard let database, !items.isEmpty else { return }
        let tuples = items.map { ($0.url, $0.title, $0.folder, $0.created) }
        try? await database.importBookmarks(tuples)
        loadBookmarks()
    }


    // MARK: - Bookkeeping

    /// Fresh pages lead Today even when older tabs have saved sidebar ranks.
    /// Explicit drops, duplicates and restored sessions keep their own placement.
    private func insertNewTab(_ tab: Tab, into space: Space, select: Bool) {
        changes.batch {
            let siblings = SidebarOrder.items(groups: space.groups, tabs: space.listedTabs)
            let firstToday = siblings.first { !$0.isRetained }
            insert(tab, into: space, at: 0, select: select)
            SidebarOrder.place(.tab(tab), before: firstToday, in: siblings)
        }
    }

    private func insert(_ tab: Tab, into space: Space, at index: Int, select: Bool) {
        adopt(tab)
        space.insert(tab, at: index)
        if select || space.activeTabID == nil {
            space.setActiveTabID(tab.id)
        }

        if space.id == activeSpaceID {
            changes.send(.tabs)
            if space.activeTabID == tab.id { changes.send(.activeTab) }
        }
        scheduleSave()
    }

    /// Imports use the same delegate/subscription ownership as ordinary inserts.
    func restoreImportedTab(_ snapshot:SessionSnapshot.Tab,into space:Space) -> Tab {
        let tab = Tab(restoring:snapshot,identity:space.identity)
        adopt(tab);space.insert(tab,at:space.workspaceTabs.count)
        return tab
    }

    private func adopt(_ tab: Tab) {
        tab.delegate = self
        tabSubscriptions[tab.id] = tab.didChange.map { true }
            .merge(with: tab.transientDidChange.map { false })
            .sink { [weak self, weak tab] durable in
            guard let self, let tab else { return }
            self.changes.send(.tab(tab))
            if durable { self.scheduleSave() }
        }
    }

    /// Releases everything a tab holds: its WebKit content process first, then
    /// our subscription to it.
    private func forget(_ tab: Tab) {
        if tab.isInPictureInPicture {
            tab.exitPictureInPicture()
        }
        tab.unload()
        // Only delete the out-of-line state file immediately for private tabs;
        // ordinary closed/archived tabs may be restored via Cmd+Shift+T or Archive
        // and unreferenced files are reclaimed by `InteractionStateStore.prune`.
        if tab.isPrivate {
            tab.clearStoredInteractionState()
        }
        TabSnapshotStore.shared.removeSnapshot(for: tab.id)
        PageTranslator.shared.forget(tab.id)
        tab.delegate = nil
        tabSubscriptions[tab.id] = nil
        TabNameStore.shared.forget(tab.id)
    }
}

extension BrowserSession: TabDelegate {
    func tab(_ tab: Tab, requestsNewTabWith configuration: WKWebViewConfiguration) -> Tab {
        adoptChildTab(of: tab, configuration: configuration)
    }

    func tabDidRequestClose(_ tab: Tab) {
        closeTab(tab)
    }

    func tab(_ tab: Tab, didVisit url: URL, title: String) {
        onVisit?(tab, url)
        guard let database = database(for: tab.identity), !settings.historyDisabled, !tab.isPrivate else { return }
        let key = AddressFormatter.display(url)
        Task { try? await database.recordVisit(url: url, title: title, key: key) }
    }

    func tab(_ tab: Tab, didRetitle url: URL, to title: String) {
        guard let database = database(for: tab.identity), !settings.historyDisabled, !tab.isPrivate else { return }
        Task { try? await database.updateLatestVisitTitle(url: url, title: title) }
    }

    func tab(_ tab: Tab, requestsOpenInSplit url: URL) {
        openLinkInSplit(url, from: tab)
    }

    func tab(_ tab: Tab, didExtractContent content: String, for url: URL, title: String) {
        guard let database = database(for: tab.identity), !settings.historyDisabled, !tab.isPrivate else { return }
        // Indexing is never in the way of the page: background priority.
        Task(priority: .utility) { try? await database.indexVisitContent(url: url, title: title, content: content) }
    }
}

// MARK: - Live folders

/// The manager owns no tabs (D-LF, `LiveFolderManager`); this is where its
/// requests become tabs in the folder's own space.
extension BrowserSession: LiveFolderManagerDelegate {
    func liveFolderManager(
        _ manager: LiveFolderManager,
        openTabFor item: LiveFolderItem,
        inFolder folderID: TabGroup.ID
    ) -> Tab.ID? {
        // The folder's space, not the active one: a poll lands whenever it
        // lands, and the user may be looking somewhere else entirely.
        guard let space = spaces.first(where: { $0.group(withID: folderID) != nil }) else { return nil }
        // Restored rather than made from the URL alone, so the row carries the
        // item's title before the page has loaded -- or without it ever
        // loading, since a background tab builds no web view.
        if let existing = space.tabs.first(where:{ $0.groupID == folderID && $0.url == item.url }) { return existing.id }
        let snapshot = SessionSnapshot.Tab(url: item.url, title: item.title, groupID: folderID)
        let tab = Tab(restoring: snapshot, identity: space.identity)
        insert(tab, into: space, at: space.tabs.count, select: false)
        return tab.id
    }

    func liveFolderManager(
        _ manager: LiveFolderManager,
        closeTabs tabIDs: [Tab.ID],
        inFolder folderID: TabGroup.ID
    ) {
        let gone = Set(tabIDs)
        for tab in allTabs where gone.contains(tab.id) && tab.groupID == folderID {
            closeTab(tab)
        }
    }

    func liveFolderManager(_ manager: LiveFolderManager, didChange folderID: TabGroup.ID) {
        changes.send(.structure)
    }
}
