import Foundation

/// Scopes a retained in-memory Blood `BrowserContext` strictly to one Barc tab
/// and one Barc profile/space identity.
///
/// Continuity is never shared across tabs or across profiles: both `tabID` and
/// `profileID` must match for a returning Blood session to reattach.
struct BloodContinuityScope: Hashable, Sendable {
    let tabID: UUID
    let profileID: String

    init(tabID: UUID, profileID: String) {
        self.tabID = tabID
        self.profileID = profileID
    }

    init(tabID: UUID, identity: Space.Identity) {
        self.tabID = tabID
        self.profileID = Self.profileKey(for: identity)
    }

    static func profileKey(for identity: Space.Identity) -> String {
        switch identity {
        case .standard:
            return "standard"
        case .isolated(let uuid):
            return "isolated:\(uuid.uuidString.lowercased())"
        case .ephemeral(let uuid):
            return "ephemeral:\(uuid.uuidString.lowercased())"
        }
    }

    static func isPrivateProfileKey(_ profileID: String) -> Bool {
        profileID.hasPrefix("ephemeral:")
    }

    var isPrivateProfile: Bool {
        Self.isPrivateProfileKey(profileID)
    }
}

/// Opt-in policy controlling whether a windowed `BloodTabSession` retains
/// an in-memory Blood `BrowserContext` across switches or across tabs.
///
/// Defaults to `.disabled`, preserving Barc's existing tear-down-everything
/// behavior unless a caller explicitly opts in.
struct BloodContinuityPolicy: Equatable, Sendable {
    var isEnabled: Bool
    /// Optional upper bound on how long a same-tab retained context may stay
    /// parked in Blood's front process while the tab is in WebKit. `nil`
    /// retains until explicit teardown, tab close, profile clear, or app
    /// shutdown. Unused by `.sharedProfile`, which stays alive for the browser
    /// lifetime until explicit profile reset, global clear, crash, or shutdown.
    var maxRetentionDuration: Duration?
    /// When `true`, all non-private Blood tabs within the same Barc profile
    /// share a single native in-memory Blood `BrowserContext`. Private
    /// (`.ephemeral`) scopes never participate in shared profile continuity.
    var sharesAcrossProfile: Bool

    init(
        isEnabled: Bool,
        maxRetentionDuration: Duration? = nil,
        sharesAcrossProfile: Bool = false
    ) {
        self.isEnabled = isEnabled
        self.maxRetentionDuration = maxRetentionDuration
        self.sharesAcrossProfile = sharesAcrossProfile
    }

    static let disabled = BloodContinuityPolicy(
        isEnabled: false,
        maxRetentionDuration: nil,
        sharesAcrossProfile: false
    )

    static func enabled(maxRetentionDuration: Duration? = nil) -> BloodContinuityPolicy {
        BloodContinuityPolicy(
            isEnabled: true,
            maxRetentionDuration: maxRetentionDuration,
            sharesAcrossProfile: false
        )
    }

    /// Opt-in in-memory Blood profile continuity shared across all Blood tabs
    /// in the same non-private Barc profile for the browser lifetime (until
    /// explicit profile reset, global clear, helper crash, or app shutdown).
    static let sharedProfile = BloodContinuityPolicy(
        isEnabled: true,
        maxRetentionDuration: nil,
        sharesAcrossProfile: true
    )
}

/// Read-only metadata describing a retained in-memory Blood `BrowserContext`.
///
/// Contains only opaque lifecycle metadata — never cookies, tokens,
/// credentials, or site storage values.
struct BloodRetainedContextInfo: Equatable, Sendable {
    let scope: BloodContinuityScope
    let browserContextId: String
    let retainedAt: Date
}

/// Outcome of attaching a `BloodTabSession` with respect to Blood continuity
/// (either same-tab or shared non-private profile continuity).
enum BloodContinuityStatus: Equatable, Sendable {
    /// Started with a fresh isolated Blood `BrowserContext`.
    case freshContext
    /// Reattached to an existing in-memory Blood `BrowserContext` (either this
    /// tab's retained context or the non-private profile's shared context).
    case reattachedRetainedContext(browserContextId: String)
    /// A retained or shared context previously existed, but could not be reused
    /// (for example, the Blood helper restarted or the context was invalidated)
    /// and the session cleanly fell back to a fresh isolated `BrowserContext`.
    case fellBackToFreshContext(reason: String)
}

/// Internal handoff result returned by `BloodEngineService.claimRetainedContext(for:)`.
enum BloodRetainedContextClaim {
    case none
    case retained(
        browserContextId: String,
        client: BloodCDPClient,
        pendingTargetCloseTask: Task<Bool, Never>?
    )
    case invalidated(reason: String)
}

/// Internal lease returned by `BloodEngineService` when attaching a
/// `BloodTabSession` to a shared non-private profile `BrowserContext`.
struct BloodSharedProfileLease {
    let profileID: String
    let generation: UInt64
    let client: BloodCDPClient
    let browserContextId: String
    let wasExistingContext: Bool
    let fallbackReason: String?
}
