import Darwin
import Foundation
import Testing
@testable import Barc

@Suite("Blood persistent website data", .serialized)
@MainActor
struct BloodRestartTests {
    private nonisolated static let helperURL = ProcessInfo.processInfo.environment["BARC_BLOOD_NATIVE_ENGINE_PATH"].map { URL(fileURLWithPath: $0) } ?? URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .appending(path: "_local/blood-native/barc-blood-persistent-engine")

    @Test("Cosmetic preferences persist only in their own regular profile across helper restarts",
          .enabled(if: FileManager.default.isExecutableFile(atPath: helperURL.path),
                   "Requires the staged Blood native helper"))
    func persistentPreferencesAcrossRestarts() async throws {
        let scratch = FileManager.default.homeDirectoryForCurrentUser
            .appending(path: "AgentWork/scratch/barc-sol-restart/run-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }

        let primary = Space.Identity.standard
        let secondary = Space.Identity.makeIsolated()
        let privateIdentity = Space.Identity.makeEphemeral()

        let first = makeService(in: scratch)
        defer { first.shutdownImmediately() }

        #expect(try await visit(.seed("amber"), with: first, as: primary) == "amber | compact | amber | lavender | slate")
        #expect(try await visit(.deleteAccent, with: first, as: primary) == "amber | compact | amber | default | slate")
        #expect(try await visit(.read, with: first, as: secondary) == Self.defaults)
        #expect(try await visit(.seed("teal"), with: first, as: secondary) == "teal | compact | teal | lavender | slate")
        #expect(try await visit(.read, with: first, as: privateIdentity) == Self.defaults)
        #expect(try await visit(.seed("rose"), with: first, as: privateIdentity) == "rose | compact | rose | lavender | slate")
        let firstPID = try await stop(first)

        try await Task.sleep(for: .seconds(8))

        let second = makeService(in: scratch)
        defer { second.shutdownImmediately() }

        #expect(try await visit(.read, with: second, as: primary) == "amber | default | amber | default | default")
        let restartedPID = try #require(second.processID)
        #expect(restartedPID != firstPID)
        #expect(try await visit(.read, with: second, as: secondary) == "teal | default | teal | lavender | default")
        #expect(try await visit(.read, with: second, as: privateIdentity) == Self.defaults)

        await second.discardRetainedContextsAndWait(for: primary)
        #expect(try await visit(.read, with: second, as: primary) == Self.defaults)
        #expect(try await visit(.read, with: second, as: secondary) == "teal | default | teal | lavender | default")
        // A site can retract an already persisted preference. The next
        // checkpoint must replace the previous value even when now empty.
        #expect(try await visit(.forget, with: second, as: secondary) == Self.defaults)
        let secondPID = try await stop(second)

        let third = makeService(in: scratch)
        defer { third.shutdownImmediately() }
        #expect(try await visit(.read, with: third, as: primary) == Self.defaults)
        let finalPID = try #require(third.processID)
        #expect(finalPID != secondPID)
        #expect(try await visit(.read, with: third, as: secondary) == Self.defaults)
        _ = try await stop(third)
    }

    @Test("Quit with a visible page flushes before the page is closed",
          .enabled(if: FileManager.default.isExecutableFile(atPath: helperURL.path),
                   "Requires the persistent Blood native helper"))
    func quitWithActiveTab() async throws {
        let scratch = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let service = makeService(in: scratch)
        defer { service.shutdownImmediately() }
        let tab = BloodTabSession(
            service: service,
            continuityScope: BloodContinuityScope(tabID: UUID(), identity: .standard),
            continuityPolicy: .sharedProfile
        )
        let saved = try await load(.seed("rose"), in: tab, using: service)
        #expect(saved == "rose | compact | rose | lavender | slate")
        _ = try await stop(service)
        let directory = scratch.appending(path: "profiles")
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        let profiles = files.filter { $0.pathExtension == "barcprofile" }
        try #require(profiles.count == 1)
        let bytes = try Data(contentsOf: profiles[0])
        #expect(!bytes.isEmpty)
        for text in ["prefs-fixture.example", "lavender", "palette"] {
            #expect(bytes.range(of: Data(text.utf8)) == nil)
        }
        let reopened = makeService(in: scratch)
        defer { reopened.shutdownImmediately() }
        let restored = try await visit(.read, with: reopened, as: .standard)
        #expect(restored.hasPrefix("rose | default | rose | lavender | "))
        _ = try await stop(reopened)
    }

    private func makeService(in scratch: URL) -> BloodEngineService {
        let cache = scratch.appending(path: UUID().uuidString)
        return BloodEngineService(
            binaryResolver: { Self.helperURL },
            cacheDirectoryResolver: { cache },
            idleShutdownDelay: .seconds(30),
            persistentProfileDirectory: scratch.appending(path: "profiles")
        )
    }

    private func stop(_ service: BloodEngineService) async throws -> pid_t {
        let pid = try #require(service.processID)
        let flushed = await service.flushPersistentProfiles()
        #expect(flushed, "The native helper must acknowledge the profile flush")
        service.shutdownImmediately()
        let result = kill(pid, 0)
        let error = errno
        try #require(result == -1 && error == ESRCH, "The previous native helper must have exited")
        return pid
    }

    private static let defaults = "default | default | default | default | default"

    private enum Fixture {
        case seed(String)
        case deleteAccent
        case forget
        case read

        var cookies: [String] {
            switch self {
            case .seed(let theme):
                [
                    "theme=\(theme); Path=/; Secure; Max-Age=8600",
                    "density=compact; Path=/; Secure",
                    "accent=lavender; Path=/; Secure; Max-Age=8600",
                    "highlight=slate; Path=/; Secure; Max-Age=8"
                ]
            case .deleteAccent:
                ["accent=; Path=/; Secure; Max-Age=0"]
            case .forget:
                ["theme=; Path=/; Secure; Max-Age=0", "accent=; Path=/; Secure; Max-Age=0"]
            case .read:
                []
            }
        }

        var page: String {
            let writePreference: String
            if case .seed(let theme) = self {
                writePreference = "localStorage.setItem('palette', '\(theme)');"
            } else if case .forget = self {
                writePreference = "localStorage.removeItem('palette');"
            } else {
                writePreference = ""
            }
            return """
            <!doctype html>
            <title>Theme fixture</title>
            <output id="appearance"></output>
            <script>
            \(writePreference)
            const preference = (name, value) =>
                document.cookie.split(/;\\s*/).includes(name + '=' + value);
            const themes = ['amber', 'teal', 'rose'];
            const theme = themes.find(value => preference('theme', value));
            const palette = themes.find(value => localStorage.getItem('palette') === value);
            document.querySelector('#appearance').textContent = [
                theme || 'default',
                preference('density', 'compact') ? 'compact' : 'default',
                palette || 'default',
                preference('accent', 'lavender') ? 'lavender' : 'default',
                preference('highlight', 'slate') ? 'slate' : 'default'
            ].join(' | ');
            document.title = 'Appearance ready';
            </script>
            """
        }
    }

    private func visit(_ fixture: Fixture, with service: BloodEngineService, as identity: Space.Identity) async throws -> String {
        let tab = BloodTabSession(
            service: service,
            continuityScope: BloodContinuityScope(tabID: UUID(), identity: identity),
            continuityPolicy: .sharedProfile
        )
        do {
            let result = try await load(fixture, in: tab, using: service)
            await tab.closeAndWait()
            return result
        } catch {
            await tab.closeAndWait()
            throw error
        }
    }

    private func load(_ fixture: Fixture, in tab: BloodTabSession, using service: BloodEngineService) async throws -> String {
        _ = try await tab.evaluateJavaScript("1")
        let client = try service.ensureClient()
        let attachment = try await client.send(
            method: "Target.attachToTarget",
            params: ["targetId": try #require(tab.targetId), "flatten": true]
        )
        let sessionID = try #require(attachment["sessionId"] as? String)
        let url = try #require(URL(string: "https://prefs-fixture.example/appearance"))
        let headers = [
            ["name": "Content-Type", "value": "text/html; charset=utf-8"],
            ["name": "Cache-Control", "value": "no-store"]
        ] + fixture.cookies.map { ["name": "Set-Cookie", "value": $0] }
        let body = Data(fixture.page.utf8).base64EncodedString()
        client.setEventHandler(forSession: sessionID) { event in
            guard event.method == "Fetch.requestPaused",
                  let requestID = event.params["requestId"] as? String else { return }
            Task {
                _ = try? await client.send(
                    method: "Fetch.fulfillRequest",
                    params: ["requestId": requestID, "responseCode": 200, "responseHeaders": headers, "body": body],
                    sessionId: sessionID,
                    timeoutSeconds: 5
                )
            }
        }
        defer { client.setEventHandler(forSession: sessionID, handler: nil) }
        _ = try await client.send(
            method: "Fetch.enable",
            params: ["patterns": [["urlPattern": url.absoluteString]]],
            sessionId: sessionID
        )

        tab.navigate(to: url)
        let deadline = ContinuousClock.now + .seconds(10)
        while ContinuousClock.now < deadline {
            if !tab.isLoading && tab.pageTitle == "Appearance ready" {
                let appearance = try await tab.evaluateJavaScript("document.querySelector('#appearance').textContent")
                return try #require(appearance as? String)
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        throw FixtureError.navigationTimedOut
    }

    private enum FixtureError: Error {
        case navigationTimedOut
    }
}
