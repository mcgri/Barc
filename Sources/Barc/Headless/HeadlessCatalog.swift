import Foundation

struct HeadlessError: Error {
    let message: String
    let code: String
    init(_ message: String, code: String = "ERROR") {
        self.message = message
        self.code = code
    }
}

/// Read only the saved profile/space mapping. Restoring a BrowserSession would
/// also restore tabs, start background work and eventually overwrite the
/// desktop session.
struct HeadlessCatalog {
    struct Item {
        let id: UUID?
        let name: String
        let identity: Space.Identity
        var json: [String: Any] {
            var result: [String: Any] = ["name": name]
            if let id { result["id"] = id.uuidString }
            return result
        }
    }

    /// Lightweight projection of `session.json` decoding only profile and Space
    /// metadata (skipping tabs, folders, splits, history, and archives).
    struct Manifest: Decodable {
        struct SpaceRecord: Decodable {
            var id: UUID?
            var name: String
            var identity: Space.Identity?
            var profileID: UUID?
            var profileName: String?
            var customProxy: ProxySettings?
            var userAgent: String?
        }
        var spaces: [SpaceRecord]
        var profiles: [SessionSnapshot.Profile]?
    }

    var profiles: [Item] = []
    var spaces: [Item] = []
    var preferences: [Space.Identity: ProfilePreferences] = [:]

    @MainActor static func load(from fileURL: URL = AppPaths.sessionFile) throws -> HeadlessCatalog {
        guard let data = try? Data(contentsOf: fileURL) else {
            throw HeadlessError("No readable Barc session.", code: "NO_SESSION")
        }
        do {
            let manifest = try JSONDecoder().decode(Manifest.self, from: data)
            return try HeadlessCatalog(manifest: manifest)
        } catch let error as HeadlessError {
            throw error
        } catch {
            throw HeadlessError("No readable Barc session.", code: "NO_SESSION")
        }
    }

    @MainActor init(_ snapshot: SessionSnapshot) throws {
        let manifest = Manifest(
            spaces: snapshot.spaces.map {
                Manifest.SpaceRecord(
                    id: $0.id,
                    name: $0.name,
                    identity: $0.identity,
                    profileID: $0.profileID,
                    profileName: $0.profileName,
                    customProxy: $0.customProxy,
                    userAgent: $0.userAgent
                )
            },
            profiles: snapshot.profiles
        )
        try self.init(manifest: manifest)
    }

    @MainActor init(manifest: Manifest) throws {
        for profile in manifest.profiles ?? [] {
            let identity: Space.Identity
            switch profile.kind {
            case .standard: identity = .standard
            case .isolated(let id): identity = .isolated(id)
            case .ephemeral: continue
            }
            profiles.append(Item(id: profile.id, name: profile.name, identity: identity))
            preferences[identity] = profile.preferences
        }
        for space in manifest.spaces {
            let identity: Space.Identity
            if let stored = space.identity {
                guard !stored.isPrivate else { continue }
                identity = stored
            } else if let id = space.profileID {
                guard let profile = profiles.first(where: { $0.id == id }) else { continue }
                identity = profile.identity
            } else {
                identity = .standard
            }
            if !profiles.contains(where: { $0.identity == identity }) {
                profiles.append(Item(id: BrowserProfile.identifier(for: identity),
                                     name: space.profileName ?? (identity == .standard ? "Default" : space.name),
                                     identity: identity))
            }
            if preferences[identity] == nil {
                preferences[identity] = ProfilePreferences(customProxy: space.customProxy, userAgent: space.userAgent)
            }
            spaces.append(Item(id: space.id, name: space.name, identity: identity))
        }
        guard Set(profiles.map(\.id)).count == profiles.count,
              Set(profiles.map(\.identity)).count == profiles.count else {
            throw HeadlessError("Conflicting profile records. Check profiles in Barc.", code: "CONFLICTING_PROFILES")
        }
    }

    var spaceSummary: String {
        guard !spaces.isEmpty else { return "No saved Spaces available. Use headless list to see profiles." }
        let names = Dictionary(uniqueKeysWithValues: profiles.map { ($0.identity, $0.name) })
        let rows = spaces.map { space in
            let profile = names[space.identity] ?? ""
            let id = space.id.map { "  [\($0.uuidString)]" } ?? ""
            return "  \(space.name.debugDescription)  →  \(profile.debugDescription)\(id)"
        }
        return (["Space  →  Profile  [Space ID]"] + rows).joined(separator: "\n")
    }

    var listing: [String: Any] {
        ["profiles": profiles.map { profile in
            var row = profile.json
            row["spaces"] = spaces.filter { $0.identity == profile.identity }.map(\.json)
            return row
        }]
    }

    func select(_ args: [String]) throws -> (profile: Item, space: Item?) {
        func match(_ value: String, in items: [Item], kind: String) throws -> Item {
            let matches = items.filter {
                if let id = UUID(uuidString: value) { return $0.id == id }
                return $0.name.caseInsensitiveCompare(value) == .orderedSame
            }
            guard matches.count == 1 else {
                throw HeadlessError("Unknown or ambiguous \(kind). Use an ID from headless list.", code: "INVALID_SELECTOR")
            }
            return matches[0]
        }
        var filters: [String: String] = [:]
        var rest = args[...]
        while let flag = rest.popFirst() {
            guard ["--space", "--profile"].contains(flag), filters[flag] == nil,
                  let value = rest.popFirst(), !value.isEmpty else {
                throw HeadlessError("Invalid selector.", code: "INVALID_SELECTOR")
            }
            filters[flag] = value
        }
        let profile = try filters["--profile"].map { try match($0, in: profiles, kind: "profile") }
        let space = try filters["--space"].map { value in
            try match(value, in: spaces.filter { profile == nil || $0.identity == profile?.identity }, kind: "Space")
        }
        guard let selected = profile ?? profiles.first(where: { $0.identity == space?.identity }) else {
            throw HeadlessError("Specify --space or --profile (or --ephemeral). Use headless list for choices.", code: "INVALID_SELECTOR")
        }
        return (selected, space)
    }
}
