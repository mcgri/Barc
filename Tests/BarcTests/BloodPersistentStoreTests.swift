import Foundation
import Testing
@testable import Barc

@Suite("Blood persistent profile boundaries")
struct BloodPersistentStoreTests {
    private func freshDirectory() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    }

    @Test func stableUntilResetEvenWithDelayedWrites() throws {
        let root = freshDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = BloodPersistentStore(directory: root)
        let first = try store.key(for: "standard")
        let second = try store.key(for: "isolated:example")
        #expect(first.count == 64 && first != second)
        let reopened = BloodPersistentStore(directory: root)
        #expect(try reopened.key(for: "standard") == first)
        let file = root.appendingPathComponent(first + ".barcprofile")
        try Data([1]).write(to: file)
        store.clear("standard")
        #expect(!FileManager.default.fileExists(atPath: file.path))
        try Data([2]).write(to: file)
        #expect(try reopened.key(for: "standard") != first)
        #expect(try reopened.key(for: "isolated:example") == second)
        let unrelated = root.appendingPathComponent("unrelated")
        try Data().write(to: unrelated)
        store.clear()
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path) == ["unrelated"])
    }

    @Test func privateAndInvalidPathsAreRejected() throws {
        let base = freshDirectory()
        defer { try? FileManager.default.removeItem(at: base) }
        let store = BloodPersistentStore(directory: base)
        #expect(throws: (any Error).self) { try store.key(for: "ephemeral:one") }
        #expect(!FileManager.default.fileExists(atPath: base.path))
        _ = try store.prepare()
        let link = base.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: base)
        #expect(throws: (any Error).self) { try BloodPersistentStore(directory: link).prepare() }
        #expect(!BloodPersistentStore(directory: link).clear())
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: base.path)
        #expect(throws: (any Error).self) { try store.prepare() }
        #expect(throws: (any Error).self) {
            try BloodSandboxProfile.makeProfile(binaryPath: "/bin/test", cacheDirectoryPath: "/Users/example/cache", profileDirectoryPath: "/Users/example")
        }
    }

    @MainActor @Test func persistentModeIsExplicitAndReversible() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: "shareBloodProfile")
        let settings = Settings(defaults: defaults)
        #expect(settings.bloodSignInMode == .profile)
        settings.bloodSignInMode = .persistent
        #expect(Settings(defaults: defaults).bloodSignInMode == .persistent)
        settings.bloodSignInMode = .isolated
        #expect(!settings.retainBloodSession)
    }

    @MainActor @Test func snapshotMarkerDoesNotFollowAnotherProfile() throws {
        let address = try #require(URL(string: "https://example.com/"))
        var item = SessionSnapshot.Tab(url: address)
        let legacy = try JSONEncoder().encode(item)
        #expect(try JSONDecoder().decode(SessionSnapshot.Tab.self, from: legacy).bloodProfileOnRestore == nil)
        item.bloodProfileOnRestore = BloodContinuityScope.profileKey(for: .standard)
        let roundTrip = try JSONDecoder().decode(SessionSnapshot.Tab.self, from: JSONEncoder().encode(item))
        #expect(roundTrip.bloodProfileOnRestore == "standard")
        for identity in [Space.Identity.makeIsolated(), .makeEphemeral()] {
            let tab = Tab(restoring: roundTrip, identity: identity)
            #expect(tab.snapshot().bloodProfileOnRestore == nil)
            #expect(tab.isAsleep)
        }
    }
}
