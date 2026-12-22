import AppKit
import Foundation
import Testing
import WebKit
@testable import Barc

@MainActor
struct Wave4OptimizationTests {
    @Test func unloadReleasesUserContentControllerScriptsAndHandlers() {
        let tab = Tab(url: URL(string: "https://example.com/")!, identity: .standard)
        let webView = tab.webView()
        let controller = webView.configuration.userContentController
        #expect(!controller.userScripts.isEmpty, "New web views install Barc's user scripts")

        tab.unload()
        #expect(controller.userScripts.isEmpty, "Unloading a tab strips user scripts and breaks WKUserContentController retain cycles")
    }

    @Test func makeConfigurationReusesStaticUserScriptsAcrossWebViews() {
        let first = WebEnvironment.shared.makeConfiguration(for: .standard)
        let second = WebEnvironment.shared.makeConfiguration(for: .standard)
        let firstIDs = Set(first.userContentController.userScripts.map(ObjectIdentifier.init))
        let secondIDs = Set(second.userContentController.userScripts.map(ObjectIdentifier.init))
        // Static behaviour/guard/autofill/glance scripts must be shared instances rather
        // than freshly allocated per tab.
        #expect(firstIDs.intersection(secondIDs).count >= 6)
        first.userContentController.removeAllScriptMessageHandlers()
        second.userContentController.removeAllScriptMessageHandlers()
    }

    @Test func archiveStoreOffloadsArchivedTabsOutOfSessionJSON() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "barc-wave4-archive-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let sessionFile = dir.appending(path: "session.json")
        let store = SessionStore(fileURL: sessionFile)
        let defaults = UserDefaults(suiteName: "barc.wave4.tests.\(UUID().uuidString)")!
        let settings = Settings(defaults: defaults)

        let session = BrowserSession(database: nil, sessionStore: store, settings: settings, searchSuggestions: nil)
        let tab = session.newTab(url: URL(string: "https://example.com/archived")!)
        _ = session.newTab(url: URL(string: "https://example.com/live")!)
        session.archive([tab])
        session.saveNow()

        // `session.json` itself must NOT inline archivedTabs anymore.
        let diskSession = try #require(store.load())
        #expect(diskSession.spaces.allSatisfy { ($0.archivedTabs ?? []).isEmpty })

        // Reopening restores archivedTabs seamlessly from the LZ4 sidecar.
        let reopened = BrowserSession(database: nil, sessionStore: store, settings: settings, searchSuggestions: nil)
        #expect(reopened.archivedTabs.count == 1)
        #expect(reopened.archivedTabs[0].snapshot.url == URL(string: "https://example.com/archived")!)
    }

    @Test func symbolImageCacheReturnsSharedInstances() {
        let a = SymbolImageCache.image(named: "xmark", pointSize: 12, weight: .semibold)
        let b = SymbolImageCache.image(named: "xmark", pointSize: 12, weight: .semibold)
        #expect(a != nil)
        #expect(a === b)
    }
}
