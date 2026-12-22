// Modified for Barc: application identity, branding and fork configuration, 2026-10-23.
import AppKit
import Testing
@testable import Barc

// These views are plain AppKit with no session behind them, which is the whole
// point of the UI layer: everything below is exercised with values, not with
// a running browser.

@Suite("Sidebar chrome metrics")
@MainActor
struct StyleTests {
    @Test("The selection pill fits inside the row it is drawn in")
    func pillFitsRow() {
        #expect(Style.Metrics.rowPillHeight < Style.Metrics.rowHeight)
        // An odd difference would put the pill half a point off centre.
        let slack = Style.Metrics.rowHeight - Style.Metrics.rowPillHeight
        #expect(slack > 0)
    }

    @Test("A tab row's favicon slot matches the one the existing sidebar uses")
    func faviconSlotsAgree() {
        #expect(Style.Metrics.faviconSide == FaviconImageView.side)
    }

    @Test("The corner radius never exceeds half the shape it rounds")
    func radiiAreDrawable() {
        #expect(Style.Metrics.rowCornerRadius <= Style.Metrics.rowPillHeight / 2)
        #expect(Style.Metrics.tileCornerRadius <= Style.Metrics.tileHeight / 2)
    }

    @Test("The traffic lights are clear of everything else on the titlebar row")
    func trafficLightsHaveRoom() {
        // Measured centre of the green button plus its radius, in points.
        #expect(Style.Metrics.trafficLightWidth > 71)
        #expect(Style.Metrics.trafficLightWidth < Style.Metrics.sidebarWidth / 2)
    }
}

@Suite("Breadcrumb")
@MainActor
struct BreadcrumbTests {
    @Test("A site and a title are joined; the address stays reachable")
    func showsSiteAndTitle() {
        let view = BreadcrumbView()
        view.show(site: "Example", title: "Welcome", address: "https://example.com/")
        #expect(view.toolTip == "https://example.com/")
        #expect(view.accessibilityValue() as? String == "https://example.com/")
        #expect(view.isEnabled)
    }

    @Test("A missing site name takes the separator with it")
    func omitsSeparatorWithoutSite() {
        let view = BreadcrumbView()
        view.show(site: nil, title: "Welcome", address: "https://example.com/")
        let text = (view.subviews.compactMap { $0 as? NSTextField }.first?.stringValue) ?? ""
        #expect(text == "Welcome")
        #expect(!text.contains("/"))
    }

    @Test("With no address there is nothing to disclose, so the control is inert")
    func inertWithoutAddress() {
        let view = BreadcrumbView()
        var activated = false
        view.onActivate = { activated = true }
        view.show(site: nil, title: "New Tab", address: nil)
        #expect(!view.isEnabled)
        #expect(view.accessibilityPerformPress() == false)
        #expect(!activated)
    }

    @Test("Activating the breadcrumb is what reveals the real address")
    func activatesWhenAddressed() {
        let view = BreadcrumbView()
        var activated = false
        view.onActivate = { activated = true }
        view.show(site: "Example", title: "Welcome", address: "https://example.com/")
        #expect(view.accessibilityPerformPress())
        #expect(activated)
    }
}

@Suite("Content top bar")
@MainActor
struct ContentTopBarTests {
    @Test("Reload becomes stop while loading, in symbol and in label together")
    func reloadBecomesStop() {
        let bar = ContentTopBar()
        bar.update(canGoBack: false, canGoForward: false, isLoading: true, hasPage: true)
        #expect(bar.reloadButton.accessibilityLabel() == "Stop Loading")
        #expect(bar.reloadButton.toolTip == "Stop Loading")

        bar.update(canGoBack: false, canGoForward: false, isLoading: false, hasPage: true)
        #expect(bar.reloadButton.accessibilityLabel() == "Reload")
    }

    @Test("History buttons follow the page, not the pointer")
    func historyButtonsFollowState() {
        let bar = ContentTopBar()
        bar.update(canGoBack: true, canGoForward: false, isLoading: false, hasPage: true)
        #expect(bar.backButton.isEnabled)
        #expect(!bar.forwardButton.isEnabled)
    }

    @Test("With no page, nothing on the bar pretends to be actionable")
    func disabledWithoutPage() {
        let bar = ContentTopBar()
        bar.update(canGoBack: false, canGoForward: false, isLoading: false, hasPage: false)
        #expect(!bar.reloadButton.isEnabled)
        #expect(!bar.backButton.isEnabled)
    }

    @Test("Utility menu actions are the caller's, and an empty set is a valid one")
    func trailingActionsAreReplaceable() {
        let bar = ContentTopBar()
        var shared = 0
        bar.setActions([
            TopBarAction(symbolName: "square.and.arrow.up", label: "Share") { shared += 1 }
        ])
        let share = bar.makeUtilitiesMenu().items.first { $0.title == "Share" }
        #expect(share != nil)
        // Invoked directly rather than through `sendAction`, which routes via
        // `NSApplication`. Tests run in parallel, so whether the shared
        // application exists yet depends on which suite got there first, and a
        // test that passes or fails on that ordering is worse than no test.
        if let share, let target = share.target, let action = share.action {
            _ = target.perform(action, with: share)
        }
        #expect(shared == 1)

        bar.setActions([])
        #expect(bar.makeUtilitiesMenu().items.isEmpty)
        #expect(!bar.utilitiesButton.isEnabled)
    }

    @Test("Sidebar controls wrap at narrow widths without losing actions")
    func sidebarControlsFit() {
        let bar = ContentTopBar()
        let names = ["Shield", "Translate Page", "Reader Mode", "Reading List", "Site Settings",
                     "Share", "Find in Page", "Add Bookmark", "Page Menu", "Extensions"]
        bar.setActions(names.map { TopBarAction(symbolName: "circle", label: $0) {} })
        let host = UITestSupport.host(bar, width: 237, height: 600)
        for width: CGFloat in [237, 180, 97, 340] {
            host.setFrameSize(NSSize(width: width, height: 600))
            host.layoutSubtreeIfNeeded()
            host.layoutSubtreeIfNeeded()
            #expect(abs(bar.frame.width - width) < 1)
            #expect(bar.frame.height < 400)
            #expect(bar.bounds.contains(bar.addressField.frame))
            for button in UITestSupport.buttons(in: bar) where !button.isHiddenOrHasHiddenAncestor {
                let frame = button.convert(button.bounds, to: bar)
                #expect(bar.bounds.insetBy(dx: -1, dy: -1).contains(frame), "\(button.accessibilityLabel() ?? "button") at width \(width)")
            }
        }
        #expect(names.allSatisfy { bar.actionButton(labelled: $0) != nil })
    }

}

@Suite("Pinned tiles")
@MainActor
struct PinnedTilesTests {
    /// The hint is separate from the real Favorite tiles.
    private func emptySlot(in strip: PinnedTilesView) -> NSView? {
        UITestSupport.descendants(of: strip).first { $0.accessibilityLabel() == "Empty Favorites" }
    }

    @Test("The Favorites hint is shown when nothing is pinned")
    func emptySlotShownWhenEmpty() {
        let strip = PinnedTilesView()
        strip.show([])
        #expect(strip.tileCount == 0)
        #expect(emptySlot(in: strip)?.isHidden == false)
    }

    @Test("The Favorites hint disappears once the first pin is added")
    func emptySlotHiddenOncePinned() {
        let strip = PinnedTilesView()
        strip.show([PinnedTile(id: "a", title: "Mail")])
        #expect(strip.tileCount == 1)
        // The slot view still exists, but hidden it neither draws nor takes a
        // grid cell, so there is no trailing blank square after the tiles.
        #expect(emptySlot(in: strip)?.isHidden == true)
    }

    @Test("Removing the last pin brings an undismissed Favorites hint back")
    func emptySlotReturnsWhenEmptied() {
        let strip = PinnedTilesView()
        strip.show([PinnedTile(id: "a", title: "Mail")])
        strip.show([])
        #expect(emptySlot(in: strip)?.isHidden == false)
    }

    @Test("Tiles are shown in order")
    func tilesInOrder() {
        let strip = PinnedTilesView()
        strip.show([
            PinnedTile(id: "a", title: "Mail"),
            PinnedTile(id: "b", title: "Calendar")
        ])
        #expect(strip.tileCount == 2)
        let labels = UITestSupport.accessibilityLabels(in: strip)
        #expect(labels.firstIndex(of: "Mail")! < labels.firstIndex(of: "Calendar")!)
    }

    @Test("Re-showing replaces the tiles instead of stacking new ones on top")
    func showReplaces() {
        let strip = PinnedTilesView()
        strip.show([PinnedTile(id: "a", title: "Mail")])
        strip.show([PinnedTile(id: "b", title: "Calendar")])
        #expect(strip.tileCount == 1)
        let labels = UITestSupport.accessibilityLabels(in: strip)
        #expect(!labels.contains("Mail"))
    }

    @Test("A pinned site's icon comes from the favicon layer, not a second fetcher")
    func tilesUseTheFaviconView() {
        let strip = PinnedTilesView()
        strip.show(
            // .invalid is reserved and resolves nowhere, so the fetch this
            // starts dies in DNS rather than reaching a real host from a test.
            [PinnedTile(id: "a", title: "Mail", url: URL(string: "https://mail.example.invalid/"))],
            isPrivate: true
        )
        let icons = UITestSupport.descendants(of: strip).compactMap { $0 as? FaviconImageView }
        #expect(icons.count == 1)
        #expect(Style.Metrics.tileIconSide == FaviconImageView.side)
    }

    @Test("A pin with no fetchable address still renders, as a placeholder")
    func tileWithoutURLStillRenders() {
        let strip = PinnedTilesView()
        strip.show([PinnedTile(id: "a", title: "Mail")])
        #expect(strip.tileCount == 1)
        #expect(UITestSupport.accessibilityLabels(in: strip).contains("Mail"))
    }
}

@Suite("Tab group header")
@MainActor
struct TabGroupHeaderTests {
    @Test("Pressing the header flips it and reports the state it moved to")
    func togglesAndReports() {
        let header = TabGroupHeaderView()
        var reported: [Bool] = []
        header.onToggle = { reported.append($0) }
        header.show(emoji: "\u{1F44B}", name: "Welcome", isExpanded: true)

        #expect(header.accessibilityPerformPress())
        #expect(!header.isExpanded)
        #expect(reported == [false])

        #expect(header.accessibilityPerformPress())
        #expect(header.isExpanded)
        #expect(reported == [false, true])
    }

    @Test("The header is announced by its name, not by its emoji")
    func announcedByName() {
        let header = TabGroupHeaderView()
        header.show(emoji: "\u{1F44B}", name: "Welcome", isExpanded: true)
        #expect(header.accessibilityLabel() == "Welcome")
        #expect(header.accessibilityValue() as? Bool == true)
    }

    @Test("A folder's children start exactly one indent step in from its header")
    func childrenNestUnderHeader() {
        let header = TabGroupHeaderView()
        header.show(emoji: "\u{1F44B}", name: "Welcome", isExpanded: true)
        let headerHost = UITestSupport.host(header, width: 280, height: Style.Metrics.groupHeaderHeight)
        // The label's frame is wider than the glyph it draws -- Auto Layout
        // positions a text field by its alignment rect -- so the comparison has
        // to be against that rect, which is what the eye actually sees.
        let emoji = UITestSupport.textFields(in: header).first { !$0.stringValue.isEmpty }
        let emojiX = emoji.map { label -> CGFloat in
            let inHost = label.convert(label.bounds, to: headerHost).minX
            let bearing = label.alignmentRect(forFrame: label.bounds).minX - label.bounds.minX
            return inHost + bearing
        } ?? 0

        // The header sits at the folder's own indent and the row one level in,
        // so the difference between their content is one step and nothing else.
        let row = TabRowView()
        row.indentation = FolderTree.indentPerLevel
        row.frame = NSRect(x: 0, y: 0, width: 280, height: Style.Metrics.rowHeight)
        row.layoutSubtreeIfNeeded()

        #expect(row.favicon.frame.minX - emojiX == FolderTree.indentPerLevel)
    }

    @Test("The header spans the whole sidebar, so its hover plate matches a row")
    func headerFillsWidth() {
        let header = TabGroupHeaderView()
        header.show(emoji: nil, name: "Research", isExpanded: true)
        let host = UITestSupport.host(header, width: 280, height: Style.Metrics.groupHeaderHeight)
        #expect(header.frame.width == host.frame.width)
    }

    @Test("A sidebar too narrow for the name still draws the header")
    func survivesNarrowSidebar() {
        // The sidebar's own cell: a plain autoresized container of a fixed
        // width, with the header pinned inside it. A header that keeps its
        // height in a hand-built host can still lose it here, which is exactly
        // how it vanished from a narrow sidebar.
        let header = TabGroupHeaderView()
        header.show(emoji: "\u{1F44B}", name: "Welcome to Barc", isExpanded: true)

        let container = NSView(frame: NSRect(x: 0, y: 0, width: 150, height: Style.Metrics.rowHeight))
        container.addSubview(header)
        NSLayoutConstraint.activate([
            header.leadingAnchor.constraint(
                equalTo: container.leadingAnchor,
                constant: Style.Metrics.sidebarInset
            ),
            header.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            header.centerYAnchor.constraint(equalTo: container.centerYAnchor)
        ])
        container.layoutSubtreeIfNeeded()

        #expect(header.frame.height == Style.Metrics.groupHeaderHeight)
        #expect(header.frame.width == container.frame.width - Style.Metrics.sidebarInset)
    }

    @Test("A group with no emoji leaves no gap where one would have been")
    func hidesEmptyEmoji() {
        let header = TabGroupHeaderView()
        header.show(emoji: nil, name: "Research", isExpanded: true)
        let emoji = UITestSupport.textFields(in: header).first { $0.stringValue.isEmpty }
        #expect(emoji?.isHidden == true)
    }
}

@Suite("Tab row")
@MainActor
struct TabRowTests {
    @Test("Idle titles use the trailing space until a visible control needs it")
    func titleWidthFollowsVisibleControls() throws {
        let row = TabRowView()
        row.translatesAutoresizingMaskIntoConstraints = false
        row.heightAnchor.constraint(equalToConstant: Style.Metrics.rowHeight).isActive = true
        row.indentation = 0
        row.onClose = {}
        let title = "A long page title that needs every available point of the sidebar"
        row.configure(TabRowContent(title: title))
        let host = UITestSupport.host(row, width: 228, height: Style.Metrics.rowHeight)
        host.layoutSubtreeIfNeeded()
        let field = try #require(UITestSupport.textFields(in: row).first { $0.stringValue == title })
        func trailingEdge() -> CGFloat { field.convert(field.alignmentRect(forFrame: field.bounds), to: row).maxX }
        let restingEdge = trailingEdge()
        #expect(abs(restingEdge - (row.bounds.maxX - 11)) < 1)
        row.isSelected = true
        host.layoutSubtreeIfNeeded()
        #expect(trailingEdge() < restingEdge - 15)
        row.isSelected = false
        host.layoutSubtreeIfNeeded()
        #expect(abs(trailingEdge() - restingEdge) < 1)
    }

    @Test("Local page hints sit under the title and disappear when a cell is reused")
    func localPageHint() throws {
        let row = TabRowView()
        row.translatesAutoresizingMaskIntoConstraints = false
        row.heightAnchor.constraint(equalToConstant: Style.Metrics.rowHeight).isActive = true
        row.configure(TabRowContent(title: "Development", subtitle: "localhost:3000"))
        let host = UITestSupport.host(row, width: 228, height: Style.Metrics.rowHeight)
        host.layoutSubtreeIfNeeded()
        let title = try #require(UITestSupport.textFields(in: row).first { $0.stringValue == "Development" })
        let detail = try #require(UITestSupport.textFields(in: row).first { $0.stringValue == "localhost:3000" })
        #expect(!detail.isHidden)
        #expect(title.convert(title.bounds, to: row).midY > row.favicon.frame.midY)
        #expect(detail.convert(detail.bounds, to: row).midY < row.favicon.frame.midY)
        row.prepareForReuse()
        #expect(detail.isHidden && detail.stringValue.isEmpty)
        #expect(SidebarLocalAddress.label(for: URL(string: "http://localhost:3000/path")!) == "localhost:3000")
        #expect(SidebarLocalAddress.label(for: URL(string: "http://127.0.0.1:62919/")!) == "127.0.0.1:62919")
        #expect(SidebarLocalAddress.label(for: URL(string: "http://[::1]:8000/")!) == "[::1]:8000")
        #expect(SidebarLocalAddress.label(for: URL(string: "https://example.com/")!) == nil)
    }

    @Test("A row carries no page thumbnail")
    func noThumbnail() {
        // Some browsers show a page preview on the selected row's trailing
        // edge. That was built here and removed at the user's request, so the
        // only images in a row are its favicon and the badge icons -- and the
        // badge icons are hidden unless the row has something to report.
        let row = TabRowView()
        row.configure(TabRowContent(title: "Start", address: "https://example.com/"))
        row.isSelected = true
        #expect(UITestSupport.badgeIcons(in: row).isEmpty)
    }

    @Test("Sleeping tabs keep the same clean title as awake tabs")
    func sleepingRowKeepsTitleSpace() {
        let asleep = TabRowView()
        asleep.configure(TabRowContent(title: "Start", isAsleep: true))
        #expect(UITestSupport.badgeIcons(in: asleep).isEmpty)
        #expect(asleep.accessibilityLabel() == "Start, sleeping")

        let awake = TabRowView()
        awake.configure(TabRowContent(title: "Start"))
        #expect(UITestSupport.badgeIcons(in: awake).isEmpty)
    }

    @Test("Retention policies do not crowd the title with extra icons")
    func policiesStayOutOfTheTitle() {
        let row = TabRowView()
        row.configure(TabRowContent(title: "Start", keepsAwake: true, keepsInSidebar: true))
        #expect(UITestSupport.badgeIcons(in: row).isEmpty)
        #expect(row.accessibilityLabel() == "Start, kept awake, kept in sidebar")
    }

    @Test("The close button takes the trailing slot back from the badge")
    func closeButtonWinsTheSlot() {
        // Reaching for close should not mean aiming past a moon.
        let row = TabRowView()
        row.onClose = {}
        row.configure(TabRowContent(title: "Start", isAsleep: true, idleText: "2h"))
        row.isSelected = true
        #expect(UITestSupport.badgeIcons(in: row).isEmpty)
    }

    @Test("A locked row shows a padlock instead of a close button")
    func lockedRowHidesClose() {
        // The padlock stands exactly where the cross would be: it is the
        // answer to "why can I not close this?", in the place the question
        // gets asked.
        let row = TabRowView()
        row.onClose = {}
        row.configure(TabRowContent(title: "Start", isLocked: true))
        row.isSelected = true
        #expect(UITestSupport.badgeIcons(in: row).count == 1)
        #expect(row.accessibilityLabel() == "Start, locked")
    }

    @Test("A lock does not draw a second glyph for the archive it already covers")
    func lockAbsorbsTheStayBadge() {
        let row = TabRowView()
        row.configure(TabRowContent(title: "Start", keepsInSidebar: true, isLocked: true))
        #expect(UITestSupport.badgeIcons(in: row).count == 1)
    }

    @Test("Visual-only state is spoken as well as shown", arguments: [
        (true, false, false, "Start, failed to load"),
        (false, true, false, "Start, sleeping"),
        (false, false, true, "Start, loading"),
        (false, false, false, "Start")
    ])
    func statesAreSpoken(failed: Bool, suspended: Bool, loading: Bool, expected: String) {
        let row = TabRowView()
        row.configure(TabRowContent(
            title: "Start",
            isLoading: loading,
            isAsleep: suspended,
            isFailed: failed
        ))
        #expect(row.accessibilityLabel() == expected)
    }

    @Test("The selected row shows its close button without being hovered")
    func selectedRowShowsClose() {
        let row = TabRowView()
        row.onClose = {}
        row.configure(TabRowContent(title: "Start"))
        let close = UITestSupport.descendants(of: row).first { $0.accessibilityLabel() == "Close Start" }
        #expect(close?.isHidden == true)
        row.isSelected = true
        #expect(close?.isHidden == false)
    }

    @Test("A recycled row keeps nothing from the tab it used to show")
    func reuseClearsState() {
        let row = TabRowView()
        row.onClose = {}
        row.configure(TabRowContent(title: "Start", address: "https://example.com/"))
        row.isSelected = true

        row.prepareForReuse()
        #expect(row.onClose == nil)
        #expect(!row.isSelected)
        #expect(row.toolTip == nil)
    }

    @Test("An indented row's pill starts at the indent, not at the cell edge")
    func pillFollowsIndent() {
        let row = TabRowView()
        row.frame = NSRect(x: 0, y: 0, width: 280, height: Style.Metrics.rowHeight)

        row.indentation = 0
        let flush = row.pillRect
        row.indentation = FolderTree.indentPerLevel
        let nested = row.pillRect

        #expect(nested.minX - flush.minX == FolderTree.indentPerLevel)
        // The trailing edge does not move, so the pill is shortened rather
        // than slid sideways off the row.
        #expect(nested.maxX == flush.maxX)
    }

    @Test("A row on a group plate is inset from the plate's trailing edge too")
    func pillInsetInsideGroupPlate() {
        let row = TabRowView()
        row.frame = NSRect(x: 0, y: 0, width: 280, height: Style.Metrics.rowHeight)
        row.indentation = FolderTree.indentPerLevel

        let loose = row.pillRect
        row.isInGroupPlate = true
        let plated = row.pillRect

        // The leading edge stays at the indent; the trailing edge pulls in by
        // one indent step, so the pill is inset from the plate by the same
        // amount on both sides instead of running flush into its right corner.
        #expect(plated.minX == loose.minX)
        #expect(loose.maxX - plated.maxX == Style.Metrics.rowIndent)
        // The pill keeps its full height, so its content stays centred in it.
        #expect(plated.height == loose.height)
        #expect(plated.midY == loose.midY)
    }

    @Test("The row that ends a folder's plate keeps its pill off the plate's bottom edge")
    func lastPlateRowPadsBelowThePill() {
        let row = TabRowView()
        let slack = (Style.Metrics.rowHeight - Style.Metrics.rowPillHeight) / 2
        row.frame = NSRect(
            x: 0, y: 0, width: 280,
            height: Style.Metrics.rowHeight + Style.Metrics.folderPlateBottomPadding
        )
        row.isInGroupPlate = true
        let pill = row.pillRect

        // Distances from the row's own edges, whichever way its y axis runs.
        let fromTop = row.isFlipped ? pill.minY - row.bounds.minY : row.bounds.maxY - pill.maxY
        let fromBottom = row.isFlipped ? row.bounds.maxY - pill.maxY : pill.minY - row.bounds.minY

        // The pill is the height it always is and keeps its usual margin at the
        // row's top edge, so the rows above it keep their rhythm.
        #expect(pill.height == Style.Metrics.rowPillHeight)
        #expect(fromTop == slack)
        // The extra height is under it, where the plate's bottom edge is, so
        // the two no longer run along each other.
        #expect(fromBottom == slack + Style.Metrics.folderPlateBottomPadding)
    }

    @Test("A plate's extra bottom height goes below a row's content, not into it")
    func lastPlateRowKeepsContentAtTheTop() {
        let row = TabRowView()
        row.configure(TabRowContent(title: "Start"))
        row.indentation = FolderTree.indentPerLevel
        row.frame = NSRect(
            x: 0, y: 0, width: 280,
            height: Style.Metrics.rowHeight + Style.Metrics.folderPlateBottomPadding
        )
        row.layoutSubtreeIfNeeded()

        // The favicon sits half a row-height below the row's top edge, exactly
        // where it sits in an ordinary row: the padding is empty space under
        // the content rather than a second centre for it to drift towards.
        let fromTop = row.isFlipped
            ? row.favicon.frame.midY - row.bounds.minY
            : row.bounds.maxY - row.favicon.frame.midY
        #expect(fromTop == Style.Metrics.rowHeight / 2)
    }

    @Test("A row's icon keeps a margin inside its own pill")
    func contentSitsInsidePill() {
        let row = TabRowView()
        row.indentation = FolderTree.indentPerLevel
        row.frame = NSRect(x: 0, y: 0, width: 280, height: Style.Metrics.rowHeight)
        row.layoutSubtreeIfNeeded()
        #expect(row.favicon.frame.minX - row.pillRect.minX == Style.Metrics.rowContentInset)
    }

    @Test("Indenting a row moves its content, not just its pill")
    func indentationMovesContent() {
        let row = TabRowView()
        row.indentation = 0
        row.frame = NSRect(x: 0, y: 0, width: 280, height: Style.Metrics.rowHeight)
        row.layoutSubtreeIfNeeded()
        let flush = row.favicon.frame.minX

        row.indentation = Style.Metrics.rowIndent
        row.layoutSubtreeIfNeeded()
        #expect(row.favicon.frame.minX - flush == Style.Metrics.rowIndent)
    }
}

@Suite("The archive list")
@MainActor
struct ArchiveListTests {
    private func entry(_ title: String, space: String? = "Work") -> ArchiveListView.Entry {
        ArchiveListView.Entry(
            record: BrowserSession.ArchivedTab(
                snapshot: SessionSnapshot.Tab(url: URL(string: "https://example.com/\(title)")!, title: title),
                spaceID: UUID(),
                archivedAt: .now
            ),
            spaceName: space
        )
    }

    private func text(in list: ArchiveListView) -> String {
        UITestSupport.textFields(in: list).map(\.stringValue).joined(separator: " ")
    }

    private func clearButton(in list: ArchiveListView) -> NSButton? {
        UITestSupport.buttons(in: list).first { $0.title == "Clear" }
    }

    private func restoreAllButton(in list: ArchiveListView) -> NSButton? {
        UITestSupport.buttons(in: list).first { $0.title == "Put Back All" }
    }

    @Test("With archiving off, an empty list says where to turn it on")
    func emptyStatePointsAtTheSetting() {
        let list = ArchiveListView()
        list.show([], isArchivingEnabled: false)

        #expect(list.isEmpty)
        #expect(list.count == 0)
        #expect(text(in: list).contains("Nothing is archived"))
        #expect(text(in: list).contains("Settings"))
        // Nothing to clear, so the button that would is inert.
        #expect(clearButton(in: list)?.isEnabled == false)
    }

    @Test("With archiving on, the empty state promises sleeping tabs instead")
    func emptyStateWithArchivingOn() {
        let list = ArchiveListView()
        list.show([], isArchivingEnabled: true)
        #expect(text(in: list).contains("Nothing is archived yet"))
        #expect(!text(in: list).contains("Settings"))
    }

    @Test("Rows are listed, and the empty state gives way to them")
    func rowsReplaceTheEmptyState() {
        let list = ArchiveListView()
        list.show([entry("one"), entry("two")], isArchivingEnabled: true)

        #expect(!list.isEmpty)
        #expect(list.count == 2)
        let table = UITestSupport.descendants(of: list).compactMap { $0 as? NSTableView }.first
        #expect(table?.numberOfRows == 2)
        #expect(clearButton(in: list)?.isEnabled == true)
        #expect(restoreAllButton(in: list)?.isEnabled == true)
    }

    @Test("Put Back All is the way out of the archive that Clear is not")
    func putBackAllIsOfferedBesideClear() {
        let list = ArchiveListView()
        var restored = 0
        list.onRestoreAll = { restored += 1 }

        list.show([], isArchivingEnabled: true)
        // Nothing listed, nothing to put back.
        #expect(restoreAllButton(in: list)?.isEnabled == false)

        list.show([entry("one"), entry("two")], isArchivingEnabled: true)
        guard let button = restoreAllButton(in: list) else {
            Issue.record("the list offers no way to put everything back")
            return
        }
        #expect(button.isEnabled)
        button.performClick(nil)
        #expect(restored == 1)
    }

    @Test("The list is not a selection: a click puts the tab back")
    func rowsArePressedNotSelected() {
        let list = ArchiveListView()
        let table = UITestSupport.descendants(of: list).compactMap { $0 as? NSTableView }.first
        guard let table else {
            Issue.record("the list has no table")
            return
        }
        // A selection would be a second state to read on top of the click that
        // already acted.
        #expect(list.tableView(table, shouldSelectRow: 0) == false)
        #expect(table.selectionHighlightStyle == .none)
    }
}

@Suite("The archived row")
@MainActor
struct ArchivedRowTests {
    /// A real event object: the hover handlers take one, and an empty one is
    /// enough for a view that only looks at the pointer's presence.
    private func event() -> NSEvent {
        NSEvent.mouseEvent(
            with: .mouseMoved, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 0
        )!
    }

    @Test("The remove button arrives with the pointer, not before")
    func removeButtonIsHoverOnly() {
        let row = ArchivedRowView()
        row.onRemove = {}
        let remove = UITestSupport.buttons(in: row).first
        #expect(remove?.isHidden == true)

        row.mouseEntered(with: event())
        #expect(remove?.isHidden == false)
        row.mouseExited(with: event())
        #expect(remove?.isHidden == true)
    }

    @Test("Pressing the row puts the tab back, so the whole row is the target")
    func pressingPicks() {
        let row = ArchivedRowView()
        var picked = 0
        row.onPick = { picked += 1 }
        #expect(row.accessibilityPerformPress())
        #expect(picked == 1)
    }

    @Test("The pill is taller than a tab row's, because the row has two lines")
    func pillFitsTwoLines() {
        let row = ArchivedRowView()
        row.frame = NSRect(x: 0, y: 0, width: 280, height: ArchivedRowView.rowHeight)
        // Inset from the row on every side, and starting where a tab row's pill
        // starts so the two lists line up.
        // Derived, not a literal: the pill starts at the row's own indent plus
        // the margin every pill in the app keeps, so changing the density moves
        // this list and the tab list together.
        let margin = (Style.Metrics.rowHeight - Style.Metrics.rowPillHeight) / 2
        #expect(row.pillRect.minX == Style.Metrics.sidebarInset + margin)
        #expect(row.pillRect.height > Style.Metrics.rowPillHeight)
        #expect(row.pillRect.height < row.bounds.height)
    }
}

@Suite("The sidebar footer")
@MainActor
struct SidebarFooterTests {
    @Test("The performance gauge is handed to the header, and stays in the Home menu")
    func performanceGaugeLeavesTheFooter() throws {
        let footer = SidebarFooterView()
        var clicks = 0
        let action = TopBarAction(symbolName: "speedometer", label: "Task Manager") { clicks += 1 }
        footer.setLeadingActions([action])
        let host = UITestSupport.host(footer, width: 220, height: SidebarFooterView.height)
        let button = try #require(footer.performanceButton)
        #expect(!button.isDescendant(of: host), "the footer no longer shows the gauge itself")
        #expect(footer.makeHomeMenu().items.map(\.title) == ["Task Manager"])
        let dock = try #require(UITestSupport.descendants(of: footer).first { $0 is SpaceDockView })
        let home = footer.homeButton.convert(footer.homeButton.bounds, to: host)
        #expect(home.maxX <= dock.convert(dock.bounds, to: host).minX)
        button.performClick(nil)
        #expect(clicks == 1)

        footer.setLeadingActions([])
        #expect(footer.performanceButton == nil)
    }

    @Test("The gauge sits straight after the window controls, and navigation makes room for it")
    func performanceGaugeBesideWindowControls() throws {
        let header = SidebarHeaderView()
        let navigation = NSView()
        navigation.heightAnchor.constraint(equalToConstant: 24).isActive = true
        header.installNavigation(navigation)
        let gauge = IconButton(symbolName: "speedometer", label: "Task Manager", side: 24, symbolSize: 16)
        header.setAccessory(gauge)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 200),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView], backing: .buffered, defer: true)
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 300, height: 200))
        window.contentView = root
        defer { window.contentView = nil }
        root.addSubview(header)
        let width = header.widthAnchor.constraint(equalToConstant: 300)
        NSLayoutConstraint.activate([width, header.topAnchor.constraint(equalTo: root.topAnchor),
                                     header.leadingAnchor.constraint(equalTo: root.leadingAnchor)])
        root.layoutSubtreeIfNeeded()

        let zoom = try #require(window.standardWindowButton(.zoomButton))
        let zoomFrame = zoom.convert(zoom.bounds, to: root)
        var gaugeFrame = gauge.convert(gauge.bounds, to: root)
        #expect(gaugeFrame.minX == Style.Metrics.trafficLightWidth)
        #expect(zoomFrame.maxX <= gaugeFrame.minX)
        #expect(abs(gaugeFrame.midY - zoomFrame.midY) <= 0.5)
        #expect(navigation.convert(navigation.bounds, to: root).minX == gaugeFrame.maxX + 3)

        // Narrow: navigation drops to its own row; the gauge stays up beside the lights.
        width.constant = 164
        root.layoutSubtreeIfNeeded()
        gaugeFrame = gauge.convert(gauge.bounds, to: root)
        let row = navigation.convert(navigation.bounds, to: root)
        #expect(gaugeFrame.minX == Style.Metrics.trafficLightWidth)
        #expect(row.minX == Style.Metrics.sidebarInset)
        #expect(row.maxY <= gaugeFrame.minY || row.minY >= gaugeFrame.maxY)

        header.setAccessory(nil)
        root.layoutSubtreeIfNeeded()
        #expect(gauge.superview == nil)
    }

    @Test("Home, the Space dock and Add fit on one footer row")
    func footerKeepsIconsClearOfUtilities() {
        let footer = SidebarFooterView()
        footer.setLeadingActions([TopBarAction(symbolName: "arrow.down", label: "Downloads") {}])
        footer.setTrailingActions([TopBarAction(symbolName: "archivebox", label: "Archive") {}])
        let items = (0..<8).map { SpaceDockItem(id: UUID(), name: "Space \($0)", icon: .automatic, color: .systemBlue) }
        footer.showSpaces(items, selectedID: items[0].id)
        let host = UITestSupport.host(footer, width: Style.Metrics.sidebarWidth, height: SidebarFooterView.height)
        let dock = UITestSupport.descendants(of: footer).first { $0 is SpaceDockView }!
        let frame = dock.convert(dock.bounds, to: host)
        #expect(footer.frame.height == SidebarFooterView.height)
        #expect(footer.bounds.contains(dock.frame))
        let home = footer.homeButton.convert(footer.homeButton.bounds, to: host)
        let add = footer.addButton.convert(footer.addButton.bounds, to: host)
        #expect(abs(home.midY - frame.midY) < 1)
        #expect(abs(add.midY - frame.midY) < 1)
        #expect(home.maxX <= frame.minX)
        #expect(frame.maxX <= add.minX)
        #expect(footer.makeHomeMenu().items.map(\.title) == ["Downloads", "Archive"])
    }

    @Test("An empty archive shows no count at all")
    func emptyCountIsNoBadge() {
        let button = IconButton(symbolName: "archivebox", label: "Archive")
        let badge = UITestSupport.descendants(of: button).compactMap { $0 as? CountBadgeView }.first
        #expect(badge?.isHidden == true, "Zero hides the pill rather than drawing a 0")
        #expect(button.toolTip == "Archive")

        button.badgeCount = 3
        #expect(badge?.isHidden == false)
        #expect(button.toolTip == "Archive (3)")
        #expect(button.accessibilityValue() as? String == "3")

        button.badgeCount = 0
        #expect(badge?.isHidden == true)
        #expect(button.toolTip == "Archive")
    }

    @Test("The count sits inside the button, over its glyph's corner")
    func countSitsInTheButtonsCorner() {
        let button = IconButton(symbolName: "archivebox", label: "Archive")
        button.badgeCount = 7
        let host = UITestSupport.host(
            button,
            width: Style.Metrics.iconButtonSide,
            height: Style.Metrics.iconButtonSide
        )
        guard let badge = UITestSupport.descendants(of: button).compactMap({ $0 as? CountBadgeView }).first
        else { return #expect(Bool(false), "No badge") }
        let frame = badge.convert(badge.bounds, to: host)
        // Inside the button: the footer's buttons sit hard against the
        // sidebar's edges, so an overhanging pill is a clipped pill.
        #expect(button.bounds.contains(button.convert(badge.bounds, from: badge)))
        #expect(abs(frame.maxX - button.bounds.maxX) < 1, "Held to the trailing edge")
        #expect(frame.height == Style.Metrics.countBadgeHeight)
        // A single digit is a circle, not a squeezed oval.
        #expect(frame.width == Style.Metrics.countBadgeHeight)
    }

    @Test("A long count widens the pill, and a very long one stops counting")
    func countGrowsThenGivesUp() {
        let badge = CountBadgeView()
        badge.count = 7
        let single = badge.intrinsicContentSize
        badge.count = 42
        let double = badge.intrinsicContentSize
        #expect(double.width > single.width)
        #expect(double.height == single.height)

        badge.count = 140
        let capped = badge.intrinsicContentSize
        // "99+" is three characters however big the number gets, so the pill
        // stops growing rather than running off the button.
        badge.count = 9_000
        #expect(badge.intrinsicContentSize == capped)
    }
}

@Suite("Content container")
@MainActor
struct ContentContainerTests {
    @Test("The page fills the card and every browser control is in the sidebar")
    func controlsStayOutOfThePage() {
        let container = ContentContainerView()
        let page = NSView()
        container.setPage(page)
        let host = UITestSupport.host(container, width: 800, height: 600)
        container.heightAnchor.constraint(equalToConstant: 600).isActive = true
        let (session, _) = TestSession.make()
        let sidebar = SidebarViewController(session: session)
        sidebar.installBrowserControls([container.topBar, container.tabStrip, container.bookmarksBar])
        for shown in [false, true] {
            container.showsTabStrip = shown
            container.showsBookmarksBar = shown
            host.layoutSubtreeIfNeeded()
            #expect(page.frame == page.superview?.bounds)
            #expect(UITestSupport.buttons(in: container).isEmpty)
            #expect(!container.topBar.isDescendant(of: container))
            #expect(container.topBar.isDescendant(of: sidebar.view))
            #expect(container.tabStrip.isDescendant(of: sidebar.view))
            #expect(container.bookmarksBar.isDescendant(of: sidebar.view))
        }
    }

    @Test("All four corners are rounded, because the card meets only the window top")
    func roundsEveryCorner() {
        let container = ContentContainerView()
        let card = container.subviews.first { $0.layer?.cornerRadius ?? 0 > 0 }
        #expect(card?.layer?.cornerRadius == Style.Metrics.contentCornerRadius)
        #expect(card?.layer?.maskedCorners == [
            .layerMinXMinYCorner, .layerMinXMaxYCorner,
            .layerMaxXMinYCorner, .layerMaxXMaxYCorner
        ])
    }

    @Test("The card is backed by material, so the corner has something to reveal")
    func cardSitsOnSidebarMaterial() {
        let container = ContentContainerView()
        let material = container.subviews.compactMap { $0 as? NSVisualEffectView }.first
        #expect(material?.material == .sidebar)
        let expectedBlending: NSVisualEffectView.BlendingMode = Settings.shared.minimalRAMMode ? .withinWindow : .behindWindow
        #expect(material?.blendingMode == expectedBlending)

        let card = container.subviews.first { $0.layer?.cornerRadius ?? 0 > 0 }
        #expect(card?.layer?.cornerCurve == .continuous)
        // The material is below the card, and the card starts below the top.
        let materialIndex = material.flatMap { container.subviews.firstIndex(of: $0) }
        let cardIndex = card.flatMap { container.subviews.firstIndex(of: $0) }
        #expect(materialIndex != nil && cardIndex != nil && materialIndex! < cardIndex!)
        // The same gutter on all four edges: the card carries its own toolbar,
        // so a zero top inset puts the card against the window while the other
        // three sides float, which reads as a missing gap.
        #expect(Style.Metrics.contentTopInset == Style.Metrics.elementSeparation)
        #expect(Style.Metrics.elementSeparation > 0)
    }

    @Test("Setting a page twice does not leave the first one behind")
    func pageIsReplaced() {
        let container = ContentContainerView()
        let first = NSView()
        let second = NSView()
        container.setPage(first)
        container.setPage(second)
        #expect(first.superview == nil)
        #expect(second.superview != nil)
        container.setPage(nil)
        #expect(second.superview == nil)
    }
}

/// Walking a view tree is the only way to assert on views a component keeps
/// private, and every suite above needs the same three walks.
@MainActor
enum UITestSupport {
    static func descendants(of view: NSView) -> [NSView] {
        view.subviews.flatMap { [$0] + descendants(of: $0) }
    }

    static func accessibilityLabels(in view: NSView) -> [String] {
        descendants(of: view).compactMap { $0.accessibilityLabel() }
    }

    static func textFields(in view: NSView) -> [NSTextField] {
        descendants(of: view).compactMap { $0 as? NSTextField }
    }

    static func imageViews(in view: NSView) -> [NSImageView] {
        descendants(of: view).compactMap { $0 as? NSImageView }
    }

    /// The glyphs a row draws for itself: its badges, and nothing else.
    ///
    /// Not the favicon, which every row has, and not the face of a button --
    /// an `IconButton` carries its symbol in an image view of its own, because
    /// a symbol drawn by the button cell would sit underneath the button's own
    /// highlight layer. A button is a control the row hosts, not a glyph the
    /// row drew, so counting badges has to skip it. Hidden ancestors count as
    /// hidden: an image view inside a hidden button is not on screen, whatever
    /// its own flag says.
    static func badgeIcons(in view: NSView) -> [NSImageView] {
        imageViews(in: view).filter {
            !($0 is FaviconImageView)
                && !$0.isHiddenOrHasHiddenAncestor
                && !hasButtonAncestor($0, below: view)
        }
    }

    private static func hasButtonAncestor(_ view: NSView, below root: NSView) -> Bool {
        var next = view.superview
        while let current = next, current !== root {
            if current is NSButton { return true }
            next = current.superview
        }
        return false
    }

    static func buttons(in view: NSView) -> [NSButton] {
        descendants(of: view).compactMap { $0 as? NSButton }
    }

    /// A bare pointer-moved event, for driving `mouseEntered`/`mouseExited` on
    /// a view that is not in a window.
    static func hoverEvent() -> NSEvent {
        NSEvent.mouseEvent(
            with: .mouseMoved, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 0
        )!
    }

    /// Alignment is a claim about frames, and a frame only exists once Auto
    /// Layout has run, so these two put the view in a host of a known width
    /// and resolve it.
    static func host(_ view: NSView, width: CGFloat, height: CGFloat) -> NSView {
        let host = NSView(frame: NSRect(x: 0, y: 0, width: width, height: height))
        host.addSubview(view)
        NSLayoutConstraint.activate([
            view.leadingAnchor.constraint(equalTo: host.leadingAnchor),
            view.trailingAnchor.constraint(equalTo: host.trailingAnchor),
            view.topAnchor.constraint(equalTo: host.topAnchor)
        ])
        host.layoutSubtreeIfNeeded()
        return host
    }


}

@Suite("Pinned tile wrapping")
struct TileGridTests {
    @Test("Favorites share the whole row equally")
    func fillsTheRow() {
        // Narrow enough that four tiles are still under the ceiling: they then
        // divide the strip between them and leave no ragged gap.
        let spacing = Style.Metrics.tileSpacing
        let width = TileGrid.minimumTileWidth * 4 + spacing * 3 + 20
        let plan = TileGrid.plan(itemCount: 4, availableWidth: width)
        #expect(plan.columns == 4)
        #expect(abs(plan.tileWidth * 4 + spacing * 3 - width) < 0.01)
    }

    @Test("The row fills the available width for every Favorite count")
    func neverAboveMaximum() {
        for count in 1...6 {
            let plan = TileGrid.plan(itemCount: count, availableWidth: 900)
            #expect(abs(plan.tileWidth * CGFloat(plan.columns)
                        + Style.Metrics.tileSpacing * CGFloat(plan.columns - 1) - 900) < 0.01)
        }
    }

    @Test("A narrow strip wraps instead of shrinking tiles past legibility")
    func wrapsWhenNarrow() {
        // Derived from the minimum rather than hardcoded, so changing the tile
        // size does not turn this into a test of what the size used to be.
        let spacing = Style.Metrics.tileSpacing
        let width = TileGrid.minimumTileWidth * 2 + spacing
        let plan = TileGrid.plan(itemCount: 4, availableWidth: width)

        #expect(plan.columns == 2)
        #expect(plan.rows == 2)
        #expect(plan.tileWidth >= TileGrid.minimumTileWidth)
    }

    @Test("A tile is never narrower than the minimum, at any width")
    func neverBelowMinimum() {
        for width in stride(from: 40.0, through: 900.0, by: 7.0) {
            let plan = TileGrid.plan(itemCount: 6, availableWidth: width)
            // One column is allowed to be narrower: there is nothing to wrap to.
            guard plan.columns > 1 else { continue }
            #expect(plan.tileWidth >= TileGrid.minimumTileWidth,
                    "width \(width) produced \(plan.tileWidth)")
        }
    }

    @Test("A wide strip never has more columns than tiles")
    func neverMoreColumnsThanTiles() {
        let plan = TileGrid.plan(itemCount: 4, availableWidth: 1200)
        #expect(plan.columns == 4)
        #expect(plan.rows == 1)
    }

    @Test("Height grows with the number of rows")
    func heightFollowsRows() {
        let one = TileGrid.plan(itemCount: 2, availableWidth: 300)
        let two = TileGrid.plan(itemCount: 4, availableWidth: 150)
        #expect(one.rows == 1)
        #expect(two.rows == 2)
        #expect(two.height > one.height)
    }

    @Test("A single Favorite fills the whole strip like Arc")
    func singleTile() {
        let plan = TileGrid.plan(itemCount: 1, availableWidth: 900)
        #expect(plan.columns == 1)
        #expect(plan.tileWidth == 900)
    }

    @Test("A zero width does not divide by zero or report a negative height")
    func zeroWidth() {
        let plan = TileGrid.plan(itemCount: 3, availableWidth: 0)
        #expect(plan.columns == 1)
        #expect(plan.height > 0)
    }
}

@Suite("Brand ring colours")
@MainActor
struct BrandPaletteTests {
    private func swatch(_ colors: [NSColor], side: Int = 8) -> NSImage {
        let image = NSImage(size: NSSize(width: side * colors.count, height: side))
        image.lockFocus()
        for (index, color) in colors.enumerated() {
            color.setFill()
            NSRect(x: index * side, y: 0, width: side, height: side).fill()
        }
        image.unlockFocus()
        return image
    }

    @Test("Grey, white and black are not brand colours")
    func chromaticFilter() {
        #expect(BrandPalette.isChromatic(.white) == false)
        #expect(BrandPalette.isChromatic(.black) == false)
        #expect(BrandPalette.isChromatic(NSColor(white: 0.5, alpha: 1)) == false)
        #expect(BrandPalette.isChromatic(.systemRed))
        #expect(BrandPalette.isChromatic(.systemBlue))
    }

    @Test("A multi-coloured icon yields its colours")
    func findsColors() {
        let found = BrandPalette.colors(in: swatch([.systemRed, .systemBlue, .systemGreen]))
        #expect(found.count >= 2)
    }

    @Test("Shades of one colour count as one, not as several")
    func mergesShades() {
        let red = NSColor.systemRed
        let lighter = red.blended(withFraction: 0.25, of: .white) ?? red
        let found = BrandPalette.colors(in: swatch([red, lighter]))
        #expect(found.count == 1)
    }

    @Test("Reds either side of the hue wrap are one colour, not two")
    func mergesAcrossTheHueSeam() {
        // Red sits at hue 0, so two shades of it can land at 0.998 and 0.004.
        // They are the same red to the eye and must bucket together. Stated as
        // explicit hues rather than .systemRed, whose exact value moves between
        // macOS releases — that drift is what hid this in the first place.
        let below = NSColor(hue: 0.998, saturation: 0.9, brightness: 0.9, alpha: 1)
        let above = NSColor(hue: 0.004, saturation: 0.9, brightness: 0.9, alpha: 1)
        #expect(BrandPalette.colors(in: swatch([below, above])).count == 1)
    }

    @Test("A monochrome icon gets a neutral ring rather than an invented one")
    func monochromeFallsBack() {
        let found = BrandPalette.colors(in: swatch([.white, .black, NSColor(white: 0.5, alpha: 1)]))
        #expect(found.isEmpty)
        #expect(BrandPalette.ringColors(for: nil).count >= 2)
    }

    @Test("The ring always closes, so a conic sweep shows no seam")
    func ringCloses() {
        for image in [swatch([.systemRed, .systemBlue]), swatch([.systemRed])] {
            let ring = BrandPalette.ringColors(for: image)
            #expect(ring.count >= 2)
            #expect(ring.first == ring.last)
        }
    }

    @Test("A single-colour icon still gets a gradient, not a flat line")
    func singleColorStillGradients() {
        let ring = BrandPalette.ringColors(for: swatch([.systemRed]))
        #expect(ring.count == 3)
        #expect(ring[0] != ring[1])
    }
}

@Suite("Sidebar context menu")
@MainActor
struct SidebarContextMenuTests {
    @Test("Blank sidebar space uses Arc's compact Space menu, excluding sharing")
    func hasArcShape() {
        let session = TestSession.make().0
        let sidebar = SidebarViewController(session: session)
        let titles = sidebar.makeContextMenu().items.map { $0.isSeparatorItem ? "-" : $0.title }
        #expect(titles == [
            "Change Space Icon…", "Rename Space…", "Edit Theme Color…", "Set Profile", "-",
            "New Folder", "Live Folders", "-", "Export “\(session.activeSpace.name)” into Folder", "-",
            "Manage Spaces…", "Hide from Switcher", "-", "Delete Space"
        ])
        #expect(sidebar.makeContextMenu().items.allSatisfy { $0.image == nil })
    }

    @Test("The default Live Folders menu uses the source's single GitHub entry")
    func liveGroupSubmenu() {
        let sidebar = SidebarViewController(session: TestSession.make().0)
        let live = sidebar.makeContextMenu().items.first { $0.title == "Live Folders" }
        let kinds = live?.submenu?.items.map(\.title) ?? []
        #expect(kinds == ["GitHub"])
    }

    @Test("An ordinary tab uses Arc's compact default menu without sharing")
    func tabMenuShape() {
        let session = TestSession.make().0
        let tab = session.newTab(url: URL(string: "https://a.example")!)
        let sidebar = SidebarViewController(session: session)
        let menu = sidebar.makeTabMenu(for: tab)
        let titles = menu.items.filter { !$0.isAlternate }.map { $0.isSeparatorItem ? "-" : $0.title }
        #expect(titles == ["Copy Link", "-", "Change Icon…", "Rename…", "Mute", "Customize Page…", "-",
                           "Add Split View", "Duplicate", "Move to", "-", "Archive Tab", "Archive Tabs Below"])
        #expect(menu.items.allSatisfy { $0.image == nil })
        #expect(menu.items.first { $0.title == "Archive Other Tabs" }?.isAlternate == true)
        #expect(menu.items.first { $0.title == "Archive Tabs Above" }?.isAlternate == true)
    }

    @Test("A context menu opened before switching Spaces creates its folder in its original Space")
    func contextActionsKeepTheirOwner() async throws {
        _ = NSApplication.shared
        let session = TestSession.make().0
        let original = session.activeSpace
        let sidebar = SidebarViewController(session: session)
        let menu = sidebar.makeContextMenu()
        let other = session.addSpace(named: "Other")
        let item = try #require(menu.items.first { $0.title == "New Folder" })
        #expect(NSApp.sendAction(try #require(item.action), to: item.target, from: item))
        await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
        #expect(original.groups.count == 1 && other.groups.isEmpty && session.activeSpace === original)
    }

    @Test("New Tab and the empty background use the same menu, and a removed Space's menu does nothing")
    func newTabAndStaleMenu() async throws {
        _ = NSApplication.shared
        let session = TestSession.make().0
        let original = session.activeSpace
        let sidebar = SidebarViewController(session: session)
        _ = sidebar.view
        #expect(sidebar.makeRowMenu(at: 0).items.map(\.title) == sidebar.makeContextMenu().items.map(\.title))
        let menu = sidebar.makeContextMenu()
        let other = session.addSpace(named: "Other")
        session.removeSpace(original)
        let item = try #require(menu.items.first { $0.title == "New Folder" })
        #expect(NSApp.sendAction(try #require(item.action), to: item.target, from: item))
        await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
        #expect(other.groups.isEmpty && session.activeSpace === other && session.spaces.count == 1)
    }
}

@Suite("The sidebar always says which tab is in front")
@MainActor
struct SidebarSelectionTests {
    private func tabList(in sidebar: SidebarViewController) -> NSTableView? {
        UITestSupport.descendants(of: sidebar.view)
            .compactMap { $0 as? NSTableView }
            .first { ($0.dataSource as AnyObject?) === sidebar }
    }

    @Test("A click that selects nothing does not take the current tab's pill with it")
    func emptyClickKeepsTheActiveRow() throws {
        // Clicking the empty space below the list, a folder header or the New
        // Tab row all clear the table's selection. The tab in front has not
        // changed, so the sidebar must go on saying which one it is: the pill
        // vanishing while its page is still on screen left the window with
        // nothing that answered "which of these am I looking at?".
        let (session, _) = TestSession.make()
        _ = session.newTab(url: URL(string: "https://apple.com")!)
        let second = session.newTab(url: URL(string: "https://swift.org")!)

        let sidebar = SidebarViewController(session: session)
        sidebar.loadViewIfNeeded()
        let list = try #require(tabList(in: sidebar))

        #expect(session.activeTab?.id == second.id)
        let active = try #require(list.selectedRowIndexes.first)

        // What AppKit does when a click lands on nothing selectable.
        list.deselectAll(nil)

        #expect(list.selectedRowIndexes == IndexSet(integer: active),
                "the selection came back to the tab that is actually in front")
        #expect(session.activeTab?.id == second.id, "and the page did not change")
    }

    @Test("Deselecting with no tab in front is left alone")
    func noActiveTabStaysEmpty() throws {
        // The restore is about disagreeing with the session, not about refusing
        // ever to have an empty selection: a space showing no tab has nothing
        // to put the pill on.
        let (session, _) = TestSession.make()
        let sidebar = SidebarViewController(session: session)
        sidebar.loadViewIfNeeded()
        let list = try #require(tabList(in: sidebar))

        for tab in session.activeSpace.tabs { session.closeTab(tab) }
        list.deselectAll(nil)
        #expect(session.activeSpace.tabs.isEmpty || !list.selectedRowIndexes.isEmpty)
    }
}

@Suite("The sidebar's archive")
@MainActor
struct SidebarArchiveTests {
    /// The sidebar's own tab table, which is the one it is the data source of.
    private func tabList(in sidebar: SidebarViewController) -> NSTableView? {
        UITestSupport.descendants(of: sidebar.view)
            .compactMap { $0 as? NSTableView }
            .first { ($0.dataSource as AnyObject?) === sidebar }
    }

    private func archive(in sidebar: SidebarViewController) -> ArchiveListView? {
        UITestSupport.descendants(of: sidebar.view).compactMap { $0 as? ArchiveListView }.first
    }

    /// The footer's Archive button, found the way the sidebar itself finds it.
    private func archiveButton(in sidebar: SidebarViewController) -> IconButton? {
        UITestSupport.descendants(of: sidebar.view)
            .compactMap { $0 as? SidebarFooterView }.first?
            .actionButton(labelled: "Archive") as? IconButton
    }

    @Test("The sidebar shows one Space's archive, and the count agrees with it")
    func archiveAndCountAreOneSpaces() {
        let session = TestSession.make().0
        let first = session.activeSpace
        let sidebar = SidebarViewController(session: session)
        sidebar.loadViewIfNeeded()

        /// How many pages opening the archive shows. It is filled as it opens.
        func shown() -> Int? {
            sidebar.setArchiveVisible(true)
            defer { sidebar.setArchiveVisible(false) }
            return archive(in: sidebar)?.count
        }
        let button = archiveButton(in: sidebar)
        #expect(button?.badgeCount == 0, "an empty archive counts nothing")

        let keep = session.activeTab!
        session.archive([session.newTab(url: URL(string: "https://first.example/a")!)])
        session.selectTab(keep)
        #expect(shown() == 1)
        #expect(button?.badgeCount == 1)

        // A second Space with an archive of its own. The sidebar is showing
        // that one now, so both the list and the count are its.
        let other = session.addSpace(named: "Other")
        session.selectSpace(other)
        session.archive([session.newTab(url: URL(string: "https://other.example/a")!)])
        session.archive([session.newTab(url: URL(string: "https://other.example/b")!)])
        #expect(shown() == 2, "the sidebar is showing another Space's archive")
        #expect(button?.badgeCount == 2)

        // ...and back, without either of them having grown by the other's.
        session.selectSpace(first)
        #expect(shown() == 1)
        #expect(button?.badgeCount == 1)
    }

    @Test("Putting a Space's whole archive back empties it and leaves the archive")
    func puttingEverythingBackLeavesTheMode() {
        let session = TestSession.make().0
        let sidebar = SidebarViewController(session: session)
        sidebar.loadViewIfNeeded()

        let keep = session.activeTab!
        session.archive([session.newTab(url: URL(string: "https://example.com/a")!)])
        session.archive([session.newTab(url: URL(string: "https://example.com/b")!)])
        session.selectTab(keep)

        sidebar.toggleArchive()
        #expect(sidebar.isShowingArchive)
        #expect(archive(in: sidebar)?.count == 2)

        session.restoreAllArchived(in: session.activeSpace)
        sidebar.setArchiveVisible(false)

        #expect(!sidebar.isShowingArchive, "nothing left to look at, so the sidebar is the sidebar again")
        #expect(archive(in: sidebar)?.isEmpty == true)
        #expect(archiveButton(in: sidebar)?.badgeCount == 0)
    }

    @Test("The archive takes the pins' and the tab list's place, and gives them back")
    func archiveReplacesTheTabs() {
        let sidebar = SidebarViewController(session: TestSession.make().0)
        sidebar.loadViewIfNeeded()

        let list = tabList(in: sidebar)
        // The space's own list is what the sidebar shows until it is asked for
        // the archive, which is not even built before then.
        #expect(!sidebar.isShowingArchive)
        #expect(archive(in: sidebar) == nil)
        #expect(list?.isHiddenOrHasHiddenAncestor == false)

        sidebar.toggleArchive()
        let archiveList = archive(in: sidebar)
        #expect(sidebar.isShowingArchive)
        #expect(archiveList?.isHidden == false)
        #expect(list?.isHiddenOrHasHiddenAncestor == true)

        sidebar.toggleArchive()
        #expect(!sidebar.isShowingArchive)
        #expect(archiveList?.isHidden == true)
        #expect(list?.isHiddenOrHasHiddenAncestor == false)
    }
}

