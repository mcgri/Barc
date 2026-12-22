import AppKit
import Dispatch
import Combine
import WebKit

/// Drives `TabSuspension`: a periodic idle check and the system's own
/// memory-pressure signal.
///
/// `DispatchSource.makeMemoryPressureSource` is the same kernel signal macOS
/// uses to manage memory itself, so the browser reacts to real pressure rather
/// than to a threshold we invented.
@MainActor
final class TabSuspender {
    /// How often idle tabs are checked. Well below the shortest idle threshold
    /// the user can choose, and cheap: it walks a list and compares dates.
    private static let checkInterval: TimeInterval = 10

    private let session: BrowserSession
    private let settings: Settings
    private var timer: Timer?
    private var pressureSource: DispatchSourceMemoryPressure?
    private var activationObservers: [NSObjectProtocol] = []

    private let uptime: () -> TimeInterval
    private let inspectPage: (WKWebView) async -> Bool
    private let validatePage: (WKWebView) -> Bool
    private let protectsTransfer: (WKWebView) -> Bool
    private let pageRevision: (WKWebView) -> Int?
    private let additionalVisibleProfiles: () -> Set<Space.Identity>
    /// Tabs whose page refused the last idle sweep; see `SleepRefusal`.
    private var refusals: [Tab.ID: TabSuspension.SleepRefusal] = [:]
    /// When the person was last told a page is stuck awake, so each one is
    /// mentioned a few times a day at most.
    private var keptAwakeNotices: [Tab.ID: TimeInterval] = [:]
    private let isFrontmost: () -> Bool
    private var clock = ProfileHibernationClock()
    private var subscription: AnyCancellable?
    private var sweepTask: Task<Void, Never>?
    private var sweepGeneration = UUID()
    private var pendingTrigger: TabSuspension.Trigger?
    private var visibilityRevision = 0
    private var sweepResources: [Tab.ID: TabResourceUsage] = [:]
    private var budgetPriority: [Tab.ID] = []
    private var lastMemoryCachePurge: TimeInterval?
    private var appResignedAt: TimeInterval?
    private(set) var lastSweepUnloadedCount = 0

    init(session: BrowserSession, settings: Settings = .shared,
         uptime: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
         inspectPage: @escaping (WKWebView) async -> Bool = { await PageHibernationGuard.shared.permitsHibernation(of: $0) },
         validatePage: @escaping (WKWebView) -> Bool = { PageHibernationGuard.shared.hasCurrentApproval(for: $0) },
         protectsTransfer: @escaping (WKWebView) -> Bool = { DownloadManager.shared.protectsFromHibernation($0) },
         pageRevision: @escaping (WKWebView) -> Int? = { PageHibernationGuard.shared.activityRevision(of: $0) },
         additionalVisibleProfiles: @escaping () -> Set<Space.Identity> = { WebEnvironment.shared.visibleIdentities },
         isFrontmost: @escaping () -> Bool = { NSApplication.shared.isActive }) {
        self.session = session
        self.settings = settings
        self.uptime = uptime
        self.inspectPage = inspectPage
        self.validatePage = validatePage
        self.protectsTransfer = protectsTransfer
        self.pageRevision = pageRevision
        self.additionalVisibleProfiles = additionalVisibleProfiles
        self.isFrontmost = isFrontmost
        subscription = session.changes.sink { [weak self] change in
            switch change {
            case .activeTab, .spaces, .tabs, .structure:
                self?.visibilityRevision += 1
                self?.sweepTask?.cancel()
                self?.updateClocks()
            case .tab, .bookmarks: break
            }
        }
        updateClocks()
    }

    private func updateClocks() {
        let tabs = session.allTabs
        // A detached session selection still protects its profile, and visible
        // auxiliary surfaces protect theirs even when another Space is selected.
        for tab in tabs where clock.visibleTabs.contains(tab.id) && !session.visibleTabIDs.contains(tab.id) { tab.markActive() }
        let extra = additionalVisibleProfiles().union([session.activeSpace.identity])
        clock.update(tabs: Dictionary(uniqueKeysWithValues: tabs.map { ($0.id, $0.identity) }),
                     visible: session.visibleTabIDs, additionalProfiles: extra, now: uptime())
    }

    private func requestEvaluation(_ trigger: TabSuspension.Trigger) {
        if sweepTask != nil {
            if pendingTrigger == nil || trigger == .memoryCritical || (trigger == .memoryWarning && pendingTrigger == .idle) { pendingTrigger = trigger }
            return
        }
        let generation = UUID()
        sweepGeneration = generation
        sweepTask = Task { [weak self] in
            guard let self else { return }
            await self.evaluate(trigger)
            guard self.sweepGeneration == generation else { return }
            self.sweepTask = nil
            if !Task.isCancelled, let pending = self.pendingTrigger {
                self.pendingTrigger = nil
                self.requestEvaluation(pending)
            }
        }
    }

    func start() {
        guard timer == nil else { return }

        let timer = Timer.scheduledTimer(withTimeInterval: Self.checkInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.requestEvaluation(.idle) }
        }
        // Measured: App Nap defers a tolerant timer in a background app almost
        // indefinitely, so a sweep can be an hour late. A small tolerance keeps
        // the timer useful while the app is in front; the notifications below
        // cover the case where it was not.
        timer.tolerance = 5
        self.timer = timer

        // Sweeping when the app is activated catches up on everything App Nap
        // deferred, which is exactly when reclaimed memory matters to the user.
        // Sweeping on deactivation releases background tabs on the way out.
        let center = NotificationCenter.default
        let becomeObserver = center.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.appResignedAt = nil
                self.requestEvaluation(.idle)
            }
        }
        let resignObserver = center.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.appResignedAt = self.uptime()
                self.requestEvaluation(.idle)
            }
        }
        activationObservers.append(contentsOf: [becomeObserver, resignObserver])

        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
        source.setEventHandler { [weak self] in
            guard let self, let event = self.pressureSource?.data else { return }
            MainActor.assumeIsolated {
                self.requestEvaluation(event.contains(.critical) ? .memoryCritical : .memoryWarning)
            }
        }
        source.resume()
        pressureSource = source
    }

    /// Callers own the lifetime: `AppDelegate` starts this at launch and the
    /// app process ends with it. A `deinit` cannot touch the timer, which is
    /// not `Sendable`.
    func stop() {
        sweepGeneration = UUID()
        sweepTask?.cancel()
        sweepTask = nil
        pendingTrigger = nil
        timer?.invalidate()
        timer = nil
        pressureSource?.cancel()
        pressureSource = nil
        activationObservers.forEach(NotificationCenter.default.removeObserver)
        activationObservers.removeAll()
    }

    /// One canonical pass across profiles, including shared Favorites only once.
    /// Internal so deterministic clock tests can exercise the real unload path.
    func evaluate(_ trigger: TabSuspension.Trigger) async {
        lastSweepUnloadedCount = 0
        updateClocks()
        if trigger != .idle {
            TabSnapshotStore.shared.clear()
            let now = uptime()
            if TabSuspension.shouldPurgeMemoryCache(now: now, lastPurge: lastMemoryCachePurge) {
                lastMemoryCachePurge = now
                let stores = RAMCacheManager.shared.storesProvider?().map(\.1) ?? [WKWebsiteDataStore.default()]
                Task { @MainActor in
                    var seen: Set<ObjectIdentifier> = []
                    for store in stores where seen.insert(ObjectIdentifier(store)).inserted {
                        await store.removeData(ofTypes: [WKWebsiteDataTypeMemoryCache], modifiedSince: .distantPast)
                    }
                }
            }
        }
        let allTabs = session.allTabs
        let hasLoadedTabs = allTabs.contains(where: \.isLoaded)
        if hasLoadedTabs {
            let sampled = TabResourceMonitor.shared.sampleAllTabs(in: session)
            sweepResources = Dictionary(sampled.map { ($0.tabId, $0) }, uniquingKeysWith: { first, _ in first })
            if trigger == .idle {
                TabResourceMonitor.shared.checkRunawayTabs(in: session, usages: sampled)
            }
        } else {
            sweepResources.removeAll(keepingCapacity: true)
        }
        archiveIfDue(trigger)
        let candidates = candidateIDs(trigger)
        // A tab that was shown, or slept, starts afresh next time.
        refusals = refusals.filter { candidates.contains($0.key) }
        let priority = Dictionary(uniqueKeysWithValues: budgetPriority.enumerated().map { ($0.element, $0.offset) })
        let tabs = session.allTabs.filter { candidates.contains($0.id) }.sorted {
            (priority[$0.id] ?? Int.max) < (priority[$1.id] ?? Int.max)
        }
        var visited: Set<Tab.ID> = []
        var remaining = candidates
        for tab in tabs {
            guard !Task.isCancelled else { return }
            guard visited.insert(tab.id).inserted else { continue }
            var group: Set<Tab.ID> = [tab.id]
            for cohort in session.splitCohorts where cohort.contains(tab.id) { group.formUnion(cohort) }
            let members = session.allTabs.filter { group.contains($0.id) && $0.isLoaded }
            visited.formUnion(group)
            guard members.allSatisfy({ candidates.contains($0.id) }) else { continue }
            guard members.allSatisfy({ remaining.contains($0.id) }) else { continue }
            if trigger == .idle, members.contains(where: { member in
                guard let refusal = refusals[member.id] else { return false }
                return refusal.defers(revision: member.currentWebView.flatMap(pageRevision), now: uptime())
            }) { continue }
            let revision = visibilityRevision
            var safe = true
            var checkedViews: [Tab.ID: WKWebView] = [:]
            for member in members {
                guard member.allowsAutomaticHibernation, let view = member.currentWebView,
                      !protectsTransfer(view), await inspectPage(view),
                      member.currentWebView === view else {
                    safe = false
                    if trigger == .idle {
                        refusals[member.id] = .next(after: refusals[member.id],
                            revision: member.currentWebView.flatMap(pageRevision), at: uptime())
                    }
                    noticeKeptAwake(member)
                    // Why a due tab stayed awake; invisible otherwise outside the Task Manager.
                    if Metrics.isLoggingEnabled {
                        let detail = member.currentWebView.map { PageHibernationGuard.shared.sleepDetail(for: $0) } ?? ""
                        Metrics.log("sweep kept host=\(member.url.host ?? "-") reason=\(member.automaticSleepExplanation)\(detail.isEmpty ? "" : " detail=\(detail)")")
                    }
                    break
                }
                checkedViews[member.id] = view
            }
            // Revalidate after all asynchronous checks. Switching back or
            // changing a split cancels a stale decision before any view is removed.
            updateClocks()
            let current = candidateIDs(trigger)
            guard safe, !Task.isCancelled, revision == visibilityRevision,
                  members.allSatisfy({ member in
                      guard current.contains(member.id), member.allowsAutomaticHibernation,
                            let view = checkedViews[member.id], member.currentWebView === view else { return false }
                      return !protectsTransfer(view) && validatePage(view)
                  }) else { continue }
            for member in members {
                if let view = member.currentWebView { member.retainHibernationViewport(PageHibernationGuard.shared.capturedViewport(of:view)) }
                await member.captureRehydrationState(force: true)
            }
            let allowVisible = maySleepActiveTabInBackground(now: uptime())
            let unloaded = session.suspend(members, allowVisible: allowVisible)
            for member in members { refusals[member.id] = nil }
            lastSweepUnloadedCount += unloaded
            if unloaded > 0 { remaining = candidateIDs(trigger) }
            await Task.yield()
        }
        // Periodically checkpoint active visible tab state to disk (~45 s cadence)
        // so even an unexpected WebContent crash or OS OOM kill rehydrates cleanly.
        if !Task.isCancelled, let active = session.activeTab, active.isLoaded {
            await active.captureRehydrationState(force: false)
        }
        if !Task.isCancelled, let delay = settings.profileHibernationDelay {
            await WebPanelViewController.hibernateHiddenPanels(after: delay)
        }
        Metrics.log("sweep trigger=\(trigger) unloaded=\(lastSweepUnloadedCount) loaded=\(session.allTabs.count { $0.isLoaded })")
        // Sleeping pages frees their state in this process too (session
        // data, back-forward items, layers). Hand the pages back to macOS
        // now rather than at the next pressure warning or app switch, and
        // purge WebKit's in-memory caches periodically when tabs sleep.
        if lastSweepUnloadedCount > 0 {
            let now = uptime()
            if lastMemoryCachePurge == nil || now - (lastMemoryCachePurge ?? 0) >= 300 {
                lastMemoryCachePurge = now
                let stores = RAMCacheManager.shared.storesProvider?().map(\.1) ?? [WKWebsiteDataStore.default()]
                Task { @MainActor in
                    var seen: Set<ObjectIdentifier> = []
                    for store in stores where seen.insert(ObjectIdentifier(store)).inserted {
                        await store.removeData(ofTypes: [WKWebsiteDataTypeMemoryCache], modifiedSince: .distantPast)
                    }
                }
            }
            MemoryRelief.shared.requestRelief()
        }
    }

    /// Tells the person about a heavy page that has been out of sight for a
    /// while and still will not sleep. Barc never discards work it cannot see
    /// is saved, so without this a page can sit on a gigabyte for days with
    /// nothing on screen to say so.
    private func noticeKeptAwake(_ tab: Tab) {
        let now = uptime()
        guard let showToast = session.showToast, isFrontmost(),
              let usage = sweepResources[tab.id], usage.hasMeasuredMemory,
              TabSuspension.shouldNoticeKeptAwake(memory: usage.memoryBytes, idle: clock.tabIdle(tab.id, now: now),
                                                  lastNotice: keptAwakeNotices[tab.id], now: now) else { return }
        let reason = tab.automaticSleepExplanation
        guard !PageHibernationGuard.activityReasons.contains(reason) else { return }
        keptAwakeNotices = keptAwakeNotices.filter { id, _ in session.allTabs.contains { $0.id == id } }
        keptAwakeNotices[tab.id] = now
        let site = tab.url.host() ?? tab.displayTitle
        let memory = usage.formattedMemory
        showToast(Toast(symbolName: "moon.zzz", message: "\(site) is awake, using \(memory)",
                        action: .init(title: "Sleep…") { [weak self, weak tab] in
                            guard let self, let tab else { return }
                            self.confirmSleep(tab, site: site, memory: memory, reason: reason)
                        },
                        duration: 8, identity: "kept-awake-\(tab.id.uuidString)"))
    }

    private func confirmSleep(_ tab: Tab, site: String, memory: String, reason: String) {
        let alert = NSAlert()
        alert.messageText = "Put \(site) to sleep?"
        alert.informativeText = "It has stayed awake because: \(reason.prefix(1).lowercased() + reason.dropFirst()).\n\nSleeping frees \(memory). Barc brings back your place and most typed text, but anything the page has not saved itself could be lost."
        alert.addButton(withTitle: "Sleep")
        alert.addButton(withTitle: "Keep Awake")
        let finish: (NSApplication.ModalResponse) -> Void = { [session] response in
            guard response == .alertFirstButtonReturn else { return }
            Task { await session.sleepNow(tab) }
        }
        if let window = NSApp.keyWindow ?? NSApp.mainWindow { alert.beginSheetModal(for: window, completionHandler: finish) }
        else { finish(alert.runModal()) }
    }

    /// True when Barc itself has been unfocused in the background long enough
    /// in minimal-RAM mode that even the front tab may safely sleep.
    private func maySleepActiveTabInBackground(now: TimeInterval) -> Bool {
        guard settings.minimalRAMMode,
              let delay = settings.backgroundActiveTabSleepDelay,
              let resigned = appResignedAt,
              !NSApp.isActive else { return false }
        return now - resigned >= delay
    }

    private func candidateIDs(_ trigger: TabSuspension.Trigger) -> Set<Tab.ID> {
        let now = uptime()
        let tabs = session.allTabs
        let allowBackgroundActiveSleep = maySleepActiveTabInBackground(now: now)
        var protected = allowBackgroundActiveSleep ? Set<Tab.ID>() : session.visibleTabIDs
        for tab in tabs where tab.isLoaded {
            guard let view = tab.currentWebView else { continue }
            let windowVisibleProtection = !allowBackgroundActiveSleep
                && (view.window?.isVisible == true && !view.isHiddenOrHasHiddenAncestor)
            if !tab.allowsAutomaticHibernation || protectsTransfer(view) || windowVisibleProtection {
                protected.insert(tab.id)
            }
        }
        let stamp = Date(timeIntervalSinceReferenceDate: now)
        let allStates = tabs.map { tab -> TabSuspension.TabState in
            let idleAge = allowBackgroundActiveSleep && session.visibleTabIDs.contains(tab.id)
                ? (appResignedAt.map { max(0, now - $0) } ?? 0)
                : clock.tabIdle(tab.id, now: now)
            var state = TabSuspension.TabState(id: tab.id, isLoaded: tab.isLoaded,
                lastActiveAt: stamp.addingTimeInterval(-idleAge), keepsAwake: tab.keepsAwake)
            if let usage = sweepResources[tab.id] {
                state.footprint = usage.hasMeasuredMemory ? usage.memoryBytes : nil
                state.processID = usage.pid
                state.sharedProcess = usage.processPageCount > 1
            }
            return state
        }
        let effectiveBudget: UInt64? = settings.backgroundMemoryBudget.map {
            settings.minimalRAMMode ? min($0, 768 * 1024 * 1024) : $0
        }
        budgetPriority = TabSuspension.budgetOrder(among: allStates, protecting: protected,
            budget: effectiveBudget, cohorts: session.splitCohorts, now: stamp)
        var chosen = Set(budgetPriority)
        let heavyBytes: UInt64 = settings.minimalRAMMode ? 300 * 1024 * 1024 : TabSuspension.heavyThreshold
        let heavyWait: TimeInterval = settings.minimalRAMMode ? 90 : TabSuspension.heavyDelay
        let veryHeavyBytes: UInt64 = settings.minimalRAMMode ? 600 * 1024 * 1024 : TabSuspension.veryHeavyThreshold
        let veryHeavyWait: TimeInterval = settings.minimalRAMMode ? 30 : TabSuspension.veryHeavyDelay
        for profile in session.profiles {
            let members = tabs.filter { $0.identity == profile.identity }
            let tabDelay = profile.preferences.sleepMinutes.map { $0 > 0 ? Double($0) * 60 : nil } ?? settings.tabSuspensionDelay
            var threshold = tabDelay
            if let profileDelay = settings.profileHibernationDelay,
               !clock.visibleProfiles.contains(profile.identity),
               clock.profileIdle(profile.identity, now: now) >= profileDelay {
                threshold = min(tabDelay ?? profileDelay, profileDelay)
            }
            let stamp = Date(timeIntervalSinceReferenceDate: now)
            let memberIDs = Set(members.map(\.id))
            let states = allStates.filter { memberIDs.contains($0.id) }
            chosen.formUnion(TabSuspension.candidateIDs(among: states, protecting: protected,
                idleThreshold: threshold, trigger: trigger, cohorts: session.splitCohorts,
                heavyThreshold: heavyBytes, heavyDelay: heavyWait,
                veryHeavyThreshold: veryHeavyBytes, veryHeavyDelay: veryHeavyWait, now: stamp))
        }
        return chosen
    }

    /// The second stage, run off the same sweep.
    ///
    /// Only on `.idle`. Memory pressure is a reason to release a page, never a
    /// reason to take a row out of the sidebar: the user would lose tabs
    /// because something else on their Mac asked for memory, which is not a
    /// sentence that should ever be true.
    ///
    /// Run before unloading this sweep's candidates. Only pages already asleep
    /// at the beginning of the sweep can be archived; newly unloaded pages are
    /// considered on a later sweep.
    private func archiveIfDue(_ trigger: TabSuspension.Trigger) {
        guard trigger == .idle else { return }
        for space in session.spaces {
            guard !space.isPrivate else { continue }
            let hours = space.archiveHours ?? settings.tabArchiveHours
            guard hours > 0 else { continue }
            let threshold = TimeInterval(hours) * 3_600
            let stale = TabArchiving.candidates(
                among: space.tabs,
                protecting: session.visibleTabIDs,
                threshold: threshold,
                isPinned: { [session] in session.isPinned($0) },
                isProviderManaged: { [session] in session.isInLiveFolder($0) },
                cohorts: session.splitCohorts
            )
            guard !stale.isEmpty else { continue }
            session.archive(stale)
        }
    }
}
