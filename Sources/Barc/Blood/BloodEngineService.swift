import Foundation

/// Owns the lazily-started sandboxed Blood Browser process shared by
/// opt-in experimental Blood tabs.
///
/// Nothing is launched until the user explicitly switches a tab to Blood mode.
/// When the last Blood tab closes and no opt-in retained contexts remain (or
/// when Barc quits), the helper process and its entire worker process group are
/// terminated cleanly.
///
/// For opt-in same-tab continuity across temporary WebKit switches, the service
/// can retain only the opaque Blood `browserContextId` inside Blood's own front
/// process while all page targets, popups, workers, and shared-memory surfaces
/// are torn down. Barc never reads, copies, replays, or injects cookies,
/// tokens, credentials, or storage.
@MainActor
final class BloodEngineService {
    static let shared = BloodEngineService()
    // A separate process keeps disk access out of private and temporary sessions.
    static let persistent = BloodEngineService(
        cacheDirectoryResolver: { BloodSandboxProfile.defaultCacheDirectory().appendingPathComponent("durable") },
        persistentProfileDirectory: AppPaths.supportDirectory.appendingPathComponent("BloodProfiles", isDirectory: true)
    )
    private let persistentStore: BloodPersistentStore?
    var usesPersistentStorage: Bool { persistentStore != nil }

    private let binaryResolver: () -> URL?
    private let cacheDirectoryResolver: () -> URL
    private let idleShutdownDelay: Duration

    private var client: BloodCDPClient?
    private var activeSessions: [UUID: WeakSessionBox] = [:]
    private var retainedContexts: [BloodContinuityScope: RetainedContextRecord] = [:]
    private var invalidatedScopes: [BloodContinuityScope: String] = [:]
    private var sharedProfileContexts: [String: SharedProfileRecord] = [:]
    private var invalidatedProfileIDs: [String: String] = [:]
    private var nextSharedProfileGeneration: UInt64 = 0
    private var idleShutdownTask: Task<Void, Never>?

    private final class WeakSessionBox {
        weak var session: BloodTabSession?
        init(_ session: BloodTabSession) { self.session = session }
    }

    private struct RetainedContextRecord {
        let scope: BloodContinuityScope
        let browserContextId: String
        let clientObjectID: ObjectIdentifier
        let retainedAt: Date
        var pendingTargetCloseTask: Task<Bool, Never>?
        var expiryTask: Task<Void, Never>?
    }

    private enum SharedProfileDiscardKind {
        case explicitReset
        case helperCrash(String)
        case sweepFailed(String)
    }

    private final class SharedProfileRecord {
        let profileID: String
        let generation: UInt64
        let client: BloodCDPClient
        let clientObjectID: ObjectIdentifier
        var browserContextId: String?
        var creationTask: Task<String, Error>?
        var activeSessionIDs: Set<UUID> = []
        var pendingSingleTargetCloseTasks: [UUID: Task<Void, Never>] = [:]
        var lastTabSweepTask: Task<Bool, Never>?
        var sweepGeneration: UInt64 = 0
        var lastRetainedAt: Date = Date()
        var isDiscarded: Bool = false
        var discardKind: SharedProfileDiscardKind?

        init(profileID: String, generation: UInt64, client: BloodCDPClient) {
            self.profileID = profileID
            self.generation = generation
            self.client = client
            self.clientObjectID = ObjectIdentifier(client)
        }
    }

    init(
        binaryResolver: @escaping () -> URL? = { BloodEngineAvailability.resolveBinaryURL() },
        cacheDirectoryResolver: @escaping () -> URL = { BloodSandboxProfile.defaultCacheDirectory() },
        idleShutdownDelay: Duration = .seconds(2),
        persistentProfileDirectory: URL? = nil
    ) {
        persistentStore = persistentProfileDirectory.map(BloodPersistentStore.init(directory:))
        self.binaryResolver = binaryResolver
        self.cacheDirectoryResolver = cacheDirectoryResolver
        self.idleShutdownDelay = idleShutdownDelay
    }

    var isRunning: Bool {
        client?.isAlive == true
    }

    var processID: pid_t? {
        guard let client, client.isAlive else { return nil }
        return client.processID
    }

    var activeSessionCount: Int {
        pruneDeadSessions()
        return activeSessions.count
    }

    var retainedContextCount: Int {
        retainedContexts.count + sharedProfileContextCount
    }

    var sharedProfileContextCount: Int {
        guard let client, client.isAlive else { return 0 }
        let liveID = ObjectIdentifier(client)
        return sharedProfileContexts.values.reduce(into: 0) { count, record in
            if !record.isDiscarded && record.clientObjectID == liveID {
                count += 1
            }
        }
    }

    func hasRetainedContext(for scope: BloodContinuityScope) -> Bool {
        guard let record = retainedContexts[scope],
              let client, client.isAlive,
              ObjectIdentifier(client) == record.clientObjectID else {
            return false
        }
        return true
    }

    func hasRetainedContext(forTabID tabID: UUID) -> Bool {
        guard let client, client.isAlive else { return false }
        let liveID = ObjectIdentifier(client)
        return retainedContexts.values.contains {
            $0.scope.tabID == tabID && $0.clientObjectID == liveID
        }
    }

    func hasSharedProfileContext(forProfileID profileID: String) -> Bool {
        guard !profileID.isEmpty,
              !BloodContinuityScope.isPrivateProfileKey(profileID),
              let record = sharedProfileContexts[profileID],
              !record.isDiscarded,
              let client, client.isAlive,
              ObjectIdentifier(client) == record.clientObjectID else {
            return false
        }
        return true
    }

    func hasSharedProfileContext(for identity: Space.Identity) -> Bool {
        hasSharedProfileContext(forProfileID: BloodContinuityScope.profileKey(for: identity))
    }

    func hasRetainedContext(for identity: Space.Identity) -> Bool {
        let profileID = BloodContinuityScope.profileKey(for: identity)
        if hasSharedProfileContext(forProfileID: profileID) {
            return true
        }
        guard let client, client.isAlive else { return false }
        let liveID = ObjectIdentifier(client)
        return retainedContexts.values.contains {
            $0.scope.profileID == profileID && $0.clientObjectID == liveID
        }
    }

    func sharedProfileContextId(forProfileID profileID: String) -> String? {
        guard hasSharedProfileContext(forProfileID: profileID) else { return nil }
        return sharedProfileContexts[profileID]?.browserContextId
    }

    func sharedProfileContextId(for identity: Space.Identity) -> String? {
        sharedProfileContextId(forProfileID: BloodContinuityScope.profileKey(for: identity))
    }

    func retainedContextInfo(for scope: BloodContinuityScope) -> BloodRetainedContextInfo? {
        guard let record = retainedContexts[scope],
              let client, client.isAlive,
              ObjectIdentifier(client) == record.clientObjectID else {
            return nil
        }
        return BloodRetainedContextInfo(
            scope: record.scope,
            browserContextId: record.browserContextId,
            retainedAt: record.retainedAt
        )
    }

    /// Returns the running CDP client, launching Blood Browser lazily on first use.
    func ensureClient(initialWidth: Int = 1024, initialHeight: Int = 720) throws -> BloodCDPClient {
        idleShutdownTask?.cancel()
        idleShutdownTask = nil

        if let client, client.isAlive {
            return client
        }

        guard let binaryURL = binaryResolver() else {
            throw BloodCDPError.binaryUnavailable
        }

        let config = BloodCDPClient.Configuration(
            binaryURL: binaryURL,
            cacheDirectory: cacheDirectoryResolver(),
            initialWidth: initialWidth,
            initialHeight: initialHeight,
            persistentProfileDirectory: try persistentStore?.prepare()
        )
        let created = try BloodCDPClient(configuration: config)
        created.onUnexpectedExit = { [weak self, weak created] detail in
            Task { @MainActor [weak self, weak created] in
                guard let self, let created, self.client === created else { return }
                self.handleClientUnexpectedExit(detail: detail)
            }
        }
        self.client = created
        return created
    }

    func register(_ session: BloodTabSession) {
        idleShutdownTask?.cancel()
        idleShutdownTask = nil
        activeSessions[session.id] = WeakSessionBox(session)
    }

    func unregister(sessionID: UUID) {
        activeSessions[sessionID] = nil
        pruneDeadSessions()
        if !hasWorkKeepingEngineAlive, client != nil {
            scheduleIdleShutdown()
        }
    }

    // MARK: - Opt-in Same-Tab Context Retention

    /// Retains an existing in-memory Blood `BrowserContext` owned by the live
    /// front process while the tab is temporarily switched to WebKit.
    ///
    /// Replaces and disposes any previous retained context associated with the
    /// same `tabID`. Returns `false` if the client is no longer live.
    @discardableResult
    func retainContext(
        _ browserContextId: String,
        for scope: BloodContinuityScope,
        client expectedClient: BloodCDPClient,
        maxRetentionDuration: Duration? = nil,
        pendingTargetCloseTask: Task<Bool, Never>? = nil
    ) -> Bool {
        guard !browserContextId.isEmpty,
              let liveClient = self.client,
              liveClient === expectedClient,
              liveClient.isAlive else {
            return false
        }

        idleShutdownTask?.cancel()
        idleShutdownTask = nil
        invalidatedScopes[scope] = nil

        // Enforce at most one retained context per tab across profiles.
        let priorKeys = retainedContexts.keys.filter { $0.tabID == scope.tabID }
        for oldScope in priorKeys {
            if let old = retainedContexts.removeValue(forKey: oldScope) {
                old.expiryTask?.cancel()
                if old.browserContextId != browserContextId {
                    let oldCtx = old.browserContextId
                    let oldPending = old.pendingTargetCloseTask
                    Task.detached(priority: .utility) {
                        _ = await oldPending?.value
                        await Self.disposeBrowserContext(oldCtx, on: liveClient)
                    }
                }
            }
        }

        if retainedContexts.count >= 8,
           let oldest = retainedContexts.values.min(by: { $0.retainedAt < $1.retainedAt }) {
            discardRetainedContext(for: oldest.scope)
        }
        var record = RetainedContextRecord(
            scope: scope,
            browserContextId: browserContextId,
            clientObjectID: ObjectIdentifier(liveClient),
            retainedAt: Date(),
            pendingTargetCloseTask: pendingTargetCloseTask,
            expiryTask: nil
        )

        if let maxRetentionDuration {
            record.expiryTask = Task { [weak self] in
                try? await Task.sleep(for: maxRetentionDuration)
                guard !Task.isCancelled, let self else { return }
                self.expireRetainedContext(for: scope, expectedContextId: browserContextId)
            }
        }

        retainedContexts[scope] = record
        return true
    }

    /// Claims and removes the retained context for `scope` so a returning
    /// `BloodTabSession` on the exact same tab and profile can reattach to it.
    func claimRetainedContext(for scope: BloodContinuityScope) -> BloodRetainedContextClaim {
        if let record = retainedContexts.removeValue(forKey: scope) {
            record.expiryTask?.cancel()
            if let liveClient = client, liveClient.isAlive,
               ObjectIdentifier(liveClient) == record.clientObjectID {
                return .retained(
                    browserContextId: record.browserContextId,
                    client: liveClient,
                    pendingTargetCloseTask: record.pendingTargetCloseTask
                )
            }
            return .invalidated(reason: "Blood helper was no longer running when returning to this tab.")
        }

        if let reason = invalidatedScopes.removeValue(forKey: scope) {
            return .invalidated(reason: reason)
        }
        return .none
    }

    // MARK: - Opt-in Shared Non-Private Profile Continuity

    /// Acquires (or coalesces creation of) the shared native Blood
    /// `BrowserContext` for a non-private Barc `profileID`.
    ///
    /// Concurrent first-attach tabs in the same profile share one
    /// `Target.createBrowserContext` call, and attaching after the last tab
    /// closed waits for the in-flight target sweep before creating a new target.
    func acquireSharedProfileLease(
        forProfileID profileID: String,
        sessionID: UUID,
        initialWidth: Int,
        initialHeight: Int,
        inheritedFallbackReason: String? = nil,
        retryDepth: Int = 0
    ) async throws -> BloodSharedProfileLease {
        guard !profileID.isEmpty, !BloodContinuityScope.isPrivateProfileKey(profileID) else {
            throw BloodCDPError.protocolError(
                method: "Target.createBrowserContext",
                code: -32602,
                message: "Shared Blood profile continuity is disallowed for private profiles."
            )
        }

        let liveClient = try ensureClient(
            initialWidth: initialWidth,
            initialHeight: initialHeight
        )
        let liveID = ObjectIdentifier(liveClient)

        if let existing = sharedProfileContexts[profileID],
           !existing.isDiscarded,
           existing.clientObjectID == liveID {
            existing.activeSessionIDs.insert(sessionID)

            let pendingSingles = Array(existing.pendingSingleTargetCloseTasks.values)
            let pendingSweep = existing.lastTabSweepTask
            let awaitedSweepGen = existing.sweepGeneration

            for task in pendingSingles {
                await task.value
            }
            let sweepClosed = await pendingSweep?.value ?? true

            if !sweepClosed {
                existing.activeSessionIDs.remove(sessionID)
                let sweepReason = "Could not confirm the previous Blood page closed."
                if sharedProfileContexts[profileID] === existing {
                    existing.isDiscarded = true
                    existing.discardKind = .sweepFailed(sweepReason)
                    sharedProfileContexts.removeValue(forKey: profileID)
                }
                guard retryDepth < 2, !Task.isCancelled else {
                    throw BloodCDPError.transportClosed(sweepReason)
                }
                return try await acquireSharedProfileLease(
                    forProfileID: profileID,
                    sessionID: sessionID,
                    initialWidth: initialWidth,
                    initialHeight: initialHeight,
                    inheritedFallbackReason: inheritedFallbackReason ?? sweepReason,
                    retryDepth: retryDepth + 1
                )
            }

            if existing.sweepGeneration == awaitedSweepGen {
                existing.lastTabSweepTask = nil
            }

            if existing.isDiscarded {
                existing.activeSessionIDs.remove(sessionID)
                return try await handleDiscardedDuringAcquire(
                    record: existing,
                    profileID: profileID,
                    sessionID: sessionID,
                    initialWidth: initialWidth,
                    initialHeight: initialHeight,
                    inheritedFallbackReason: inheritedFallbackReason,
                    retryDepth: retryDepth
                )
            }

            let ctxId: String
            if let existingId = existing.browserContextId, !existingId.isEmpty {
                ctxId = existingId
            } else if let creationTask = existing.creationTask {
                do {
                    ctxId = try await creationTask.value
                } catch {
                    existing.activeSessionIDs.remove(sessionID)
                    if sharedProfileContexts[profileID] === existing {
                        existing.isDiscarded = true
                        sharedProfileContexts.removeValue(forKey: profileID)
                    }
                    throw error
                }
            } else {
                existing.activeSessionIDs.remove(sessionID)
                throw BloodCDPError.invalidResponse(method: "Target.createBrowserContext")
            }

            if existing.isDiscarded || !existing.client.isAlive || self.client !== existing.client {
                existing.activeSessionIDs.remove(sessionID)
                return try await handleDiscardedDuringAcquire(
                    record: existing,
                    profileID: profileID,
                    sessionID: sessionID,
                    initialWidth: initialWidth,
                    initialHeight: initialHeight,
                    inheritedFallbackReason: inheritedFallbackReason,
                    retryDepth: retryDepth
                )
            }

            existing.browserContextId = ctxId
            existing.creationTask = nil

            return BloodSharedProfileLease(
                profileID: profileID,
                generation: existing.generation,
                client: existing.client,
                browserContextId: ctxId,
                wasExistingContext: true,
                fallbackReason: inheritedFallbackReason
            )
        }

        // No live shared record exists for `profileID`: create one and let any
        // concurrent tabs in the same profile coalesce onto its `creationTask`.
        let priorInvalidation = inheritedFallbackReason ?? invalidatedProfileIDs.removeValue(forKey: profileID)
        nextSharedProfileGeneration += 1
        let generation = nextSharedProfileGeneration
        let record = SharedProfileRecord(profileID: profileID, generation: generation, client: liveClient)
        record.activeSessionIDs.insert(sessionID)

        let profileKey = try persistentStore?.key(for: profileID)
        let creationTask = Task<String, Error> {
            // Older native helpers silently ignore unknown context parameters.
            // Verify the persistence protocol before claiming a durable session.
            if profileKey != nil {
                let support = try await liveClient.send(method: "Blood.flushProfiles", params: [:], timeoutSeconds: 8)
                guard support["ok"] as? Bool == true else {
                    throw BloodCDPError.invalidResponse(method: "Blood.flushProfiles")
                }
            }
            let params = profileKey.map { ["barcProfileKey": $0] } ?? [:]
            let ctxRes = try await liveClient.send(method: "Target.createBrowserContext", params: params)
            guard let contextID = ctxRes["browserContextId"] as? String, !contextID.isEmpty else {
                throw BloodCDPError.invalidResponse(method: "Target.createBrowserContext")
            }
            return contextID
        }
        record.creationTask = creationTask
        sharedProfileContexts[profileID] = record

        let ctxId: String
        do {
            ctxId = try await creationTask.value
        } catch {
            record.activeSessionIDs.remove(sessionID)
            if sharedProfileContexts[profileID] === record {
                record.isDiscarded = true
                sharedProfileContexts.removeValue(forKey: profileID)
            }
            if !hasWorkKeepingEngineAlive, client != nil {
                scheduleIdleShutdown()
            }
            throw error
        }

        record.browserContextId = ctxId
        record.creationTask = nil

        if record.isDiscarded || !record.client.isAlive || self.client !== record.client {
            record.activeSessionIDs.remove(sessionID)
            return try await handleDiscardedDuringAcquire(
                record: record,
                profileID: profileID,
                sessionID: sessionID,
                initialWidth: initialWidth,
                initialHeight: initialHeight,
                inheritedFallbackReason: priorInvalidation,
                retryDepth: retryDepth
            )
        }

        return BloodSharedProfileLease(
            profileID: profileID,
            generation: generation,
            client: liveClient,
            browserContextId: ctxId,
            wasExistingContext: false,
            fallbackReason: priorInvalidation
        )
    }

    /// Replaces a shared profile context whose `browserContextId` was rejected
    /// by Blood (for example, externally disposed) while the transport is live.
    /// Concurrent callers failing on the same `failedGeneration` coalesce onto
    /// the single replacement context.
    func replaceInvalidatedSharedProfileLease(
        forProfileID profileID: String,
        failedGeneration: UInt64,
        sessionID: UUID,
        reason: String,
        initialWidth: Int,
        initialHeight: Int
    ) async throws -> BloodSharedProfileLease {
        if let current = sharedProfileContexts[profileID], current.generation == failedGeneration {
            current.activeSessionIDs.remove(sessionID)
            current.isDiscarded = true
            current.discardKind = .sweepFailed(reason)
            sharedProfileContexts.removeValue(forKey: profileID)
        }
        return try await acquireSharedProfileLease(
            forProfileID: profileID,
            sessionID: sessionID,
            initialWidth: initialWidth,
            initialHeight: initialHeight,
            inheritedFallbackReason: reason
        )
    }

    func isSharedProfileLeaseValid(forProfileID profileID: String, generation: UInt64) -> Bool {
        guard let record = sharedProfileContexts[profileID],
              !record.isDiscarded,
              record.generation == generation,
              let client, client.isAlive,
              record.client === client else {
            return false
        }
        return true
    }

    /// Releases one tab's lease on a shared profile context when that tab
    /// closes or suspends.
    ///
    /// - If sibling tabs remain active in the profile, flushes and closes ONLY
    ///   this tab's `targetId`, leaving sibling targets and the shared
    ///   `BrowserContext` completely untouched.
    /// - If this was the LAST active tab in the profile, sweeps all targets
    ///   (including popups/workers) in the shared `BrowserContext` so zero
    ///   workers remain alive while keeping the `BrowserContext` parked in
    ///   Blood's front process for the browser lifetime.
    @discardableResult
    func releaseSharedProfileLease(
        forProfileID profileID: String,
        generation: UInt64,
        sessionID: UUID,
        targetId: String?,
        sessionId: String?,
        client expectedClient: BloodCDPClient?
    ) -> (retained: Bool, teardownTask: Task<Void, Never>?) {
        guard let record = sharedProfileContexts[profileID],
              record.generation == generation,
              !record.isDiscarded,
              let liveClient = self.client,
              liveClient.isAlive,
              record.client === liveClient else {
            // Shared record was already discarded or client died; only clean up
            // this tab's own target if its client is somehow still alive.
            if let expectedClient, expectedClient.isAlive, targetId != nil || sessionId != nil {
                let task = Task.detached(priority: .utility) {
                    await Self.closeSingleTarget(
                        targetId: targetId,
                        sessionId: sessionId,
                        on: expectedClient
                    )
                }
                return (false, task)
            }
            return (false, nil)
        }

        let wasActive = record.activeSessionIDs.remove(sessionID) != nil
        // Prune any sessions that were deallocated without explicit close so
        // they never block last-tab worker sweeping.
        record.activeSessionIDs = record.activeSessionIDs.filter { activeSessions[$0]?.session != nil }

        // Sibling tabs are still active: close ONLY this tab's target!
        if !record.activeSessionIDs.isEmpty {
            guard targetId != nil || sessionId != nil else {
                return (true, nil)
            }
            let closeTask = Task<Void, Never> { @MainActor [weak record] in
                await Task.detached(priority: .utility) {
                    await Self.closeSingleTarget(
                        targetId: targetId,
                        sessionId: sessionId,
                        on: liveClient
                    )
                }.value
                record?.pendingSingleTargetCloseTasks.removeValue(forKey: sessionID)
            }
            record.pendingSingleTargetCloseTasks[sessionID] = closeTask
            return (true, closeTask)
        }

        // Last active tab closed (or an orphaned target arrived after close):
        // sweep all remaining targets/popups/workers in the shared context
        // WITHOUT disposing the BrowserContext.
        let pendingSingles = Array(record.pendingSingleTargetCloseTasks.values)
        record.pendingSingleTargetCloseTasks.removeAll()

        guard wasActive || targetId != nil || sessionId != nil || !pendingSingles.isEmpty else {
            return (true, nil)
        }

        // If this tab never created a target and no sibling closes were in flight,
        // avoid an unnecessary CDP roundtrip unless a prior sweep is already running.
        if targetId == nil && sessionId == nil && pendingSingles.isEmpty {
            if let existingSweep = record.lastTabSweepTask {
                return (true, Task { _ = await existingSweep.value })
            }
            record.lastRetainedAt = Date()
            return (true, nil)
        }

        record.lastRetainedAt = Date()
        record.sweepGeneration += 1
        let sweepGen = record.sweepGeneration
        let knownCtxId = record.browserContextId
        let creationTask = record.creationTask
        let previousSweep = record.lastTabSweepTask

        let sweepTask = Task<Bool, Never> { @MainActor [weak self, weak record] in
            let closed = await Task.detached(priority: .utility) {
                _ = await previousSweep?.value
                for pending in pendingSingles {
                    await pending.value
                }
                let resolvedCtxId: String?
                if let knownCtxId, !knownCtxId.isEmpty {
                    resolvedCtxId = knownCtxId
                } else if let creationTask {
                    resolvedCtxId = try? await creationTask.value
                } else {
                    resolvedCtxId = nil
                }
                guard let ctxId = resolvedCtxId, !ctxId.isEmpty else {
                    return true
                }
                return await Self.closeAllTargets(
                    in: ctxId,
                    primaryTargetId: targetId,
                    primarySessionId: sessionId,
                    on: liveClient
                )
            }.value

            if !closed, let self, let record,
               self.sharedProfileContexts[profileID] === record,
               record.sweepGeneration == sweepGen,
               !record.isDiscarded {
                let reason = "Could not confirm the previous Blood page closed."
                record.isDiscarded = true
                record.discardKind = .sweepFailed(reason)
                self.sharedProfileContexts.removeValue(forKey: profileID)
                self.invalidatedProfileIDs[profileID] = reason
                if !self.hasWorkKeepingEngineAlive, self.client != nil {
                    self.scheduleIdleShutdown()
                }
            }
            return closed
        }

        record.lastTabSweepTask = sweepTask
        return (true, Task { _ = await sweepTask.value })
    }

    /// Waits for any in-flight target close or last-tab sweep on a shared
    /// profile context to finish.
    func waitForPendingSharedProfileTeardown(forProfileID profileID: String) async {
        guard let record = sharedProfileContexts[profileID] else { return }
        let pendingSingles = Array(record.pendingSingleTargetCloseTasks.values)
        let pendingSweep = record.lastTabSweepTask
        for task in pendingSingles {
            await task.value
        }
        _ = await pendingSweep?.value
    }

    func waitForPendingSharedProfileTeardown(for identity: Space.Identity) async {
        await waitForPendingSharedProfileTeardown(forProfileID: BloodContinuityScope.profileKey(for: identity))
    }

    private func handleDiscardedDuringAcquire(
        record: SharedProfileRecord,
        profileID: String,
        sessionID: UUID,
        initialWidth: Int,
        initialHeight: Int,
        inheritedFallbackReason: String?,
        retryDepth: Int
    ) async throws -> BloodSharedProfileLease {
        switch record.discardKind {
        case .explicitReset:
            throw BloodCDPError.transportClosed("Shared Blood profile was reset while attaching.")
        case .helperCrash(let reason), .sweepFailed(let reason):
            guard retryDepth < 2, !Task.isCancelled else {
                throw BloodCDPError.transportClosed(reason)
            }
            return try await acquireSharedProfileLease(
                forProfileID: profileID,
                sessionID: sessionID,
                initialWidth: initialWidth,
                initialHeight: initialHeight,
                inheritedFallbackReason: inheritedFallbackReason ?? reason,
                retryDepth: retryDepth + 1
            )
        case nil:
            let reason = "Blood helper restarted while attaching to shared profile."
            guard retryDepth < 2, !Task.isCancelled else {
                throw BloodCDPError.transportClosed(reason)
            }
            return try await acquireSharedProfileLease(
                forProfileID: profileID,
                sessionID: sessionID,
                initialWidth: initialWidth,
                initialHeight: initialHeight,
                inheritedFallbackReason: inheritedFallbackReason ?? reason,
                retryDepth: retryDepth + 1
            )
        }
    }

    /// Waits for any in-flight target-close task on a retained context to finish.
    /// Useful for deterministic verification that zero pages/workers remain live.
    func waitForPendingRetainedTeardown(for scope: BloodContinuityScope) async {
        let pending = retainedContexts[scope]?.pendingTargetCloseTask
        _ = await pending?.value
    }

    /// Explicitly disposes the retained Blood context for a specific tab+profile.
    func discardRetainedContext(for scope: BloodContinuityScope) {
        invalidatedScopes[scope] = nil
        guard let record = retainedContexts.removeValue(forKey: scope) else {
            return
        }
        disposeRemovedRecords([record])
    }

    func discardRetainedContextAndWait(for scope: BloodContinuityScope) async {
        invalidatedScopes[scope] = nil
        guard let record = retainedContexts.removeValue(forKey: scope) else {
            return
        }
        await disposeRemovedRecordsAndWait([record])
    }

    /// Explicitly disposes any retained Blood context owned by `tabID` across
    /// all profiles. Call when a tab closes, unloads, or moves profiles.
    func discardRetainedContexts(forTabID tabID: UUID) {
        invalidatedScopes = invalidatedScopes.filter { $0.key.tabID != tabID }
        let removed = removeRetainedRecords { $0.tabID == tabID }
        disposeRemovedRecords(removed)
    }

    func discardRetainedContextsAndWait(forTabID tabID: UUID) async {
        invalidatedScopes = invalidatedScopes.filter { $0.key.tabID != tabID }
        let removed = removeRetainedRecords { $0.tabID == tabID }
        await disposeRemovedRecordsAndWait(removed)
    }

    /// Explicitly disposes all retained Blood contexts (both same-tab and
    /// shared-profile) scoped to a profile ID. Call on profile reset,
    /// site-data clearing, or explicit logout reset.
    func discardRetainedContexts(forProfileID profileID: String) {
        persistentStore?.clear(profileID)
        invalidatedScopes = invalidatedScopes.filter { $0.key.profileID != profileID }
        invalidatedProfileIDs[profileID] = nil
        let removed = removeRetainedRecords { $0.profileID == profileID }
        let removedShared = removeSharedProfileRecords { $0 == profileID }
        disposeRemovedRecords(removed)
        disposeRemovedSharedProfileRecords(removedShared)
    }

    func discardRetainedContextsAndWait(forProfileID profileID: String) async {
        persistentStore?.clear(profileID)
        invalidatedScopes = invalidatedScopes.filter { $0.key.profileID != profileID }
        invalidatedProfileIDs[profileID] = nil
        let removed = removeRetainedRecords { $0.profileID == profileID }
        let removedShared = removeSharedProfileRecords { $0 == profileID }
        await disposeRemovedRecordsAndWait(removed)
        await disposeRemovedSharedProfileRecordsAndWait(removedShared)
    }

    /// Convenience overload scoped to a Barc `Space.Identity`.
    func discardRetainedContexts(for identity: Space.Identity) {
        discardRetainedContexts(forProfileID: BloodContinuityScope.profileKey(for: identity))
    }

    func discardRetainedContextsAndWait(for identity: Space.Identity) async {
        await discardRetainedContextsAndWait(forProfileID: BloodContinuityScope.profileKey(for: identity))
    }

    /// Explicitly disposes every retained Blood context (both same-tab and
    /// shared-profile) across all tabs and profiles, allowing the helper
    /// process to shut down if idle.
    @discardableResult
    func discardAllRetainedContexts() -> Bool {
        let cleared = persistentStore?.clear() ?? true
        invalidatedScopes.removeAll()
        invalidatedProfileIDs.removeAll()
        let removed = removeRetainedRecords { _ in true }
        let removedShared = removeSharedProfileRecords { _ in true }
        disposeRemovedRecords(removed)
        disposeRemovedSharedProfileRecords(removedShared)
        return cleared
    }

    func discardAllRetainedContextsAndWait() async {
        persistentStore?.clear()
        invalidatedScopes.removeAll()
        invalidatedProfileIDs.removeAll()
        let removed = removeRetainedRecords { _ in true }
        let removedShared = removeSharedProfileRecords { _ in true }
        await disposeRemovedRecordsAndWait(removed)
        await disposeRemovedSharedProfileRecordsAndWait(removedShared)
    }

    /// The helper alone serializes its own durable site data. Never expose
    /// website data to the UI process or store an ephemeral tab on disk.
    @discardableResult
    func flushPersistentProfiles() async -> Bool {
        guard persistentStore != nil, let client, client.isAlive else { return true }
        let records = Array(sharedProfileContexts.values)
        for record in records {
            for task in Array(record.pendingSingleTargetCloseTasks.values) { await task.value }
            _ = await record.lastTabSweepTask?.value
        }
        let result = try? await client.send(method: "Blood.flushProfiles", params: [:], timeoutSeconds: 8)
        return result?["ok"] as? Bool == true
    }

    /// Immediately terminates the Blood Browser process and notifies active sessions.
    func shutdownImmediately() {
        idleShutdownTask?.cancel()
        idleShutdownTask = nil
        for record in retainedContexts.values {
            record.expiryTask?.cancel()
        }
        retainedContexts.removeAll()
        invalidatedScopes.removeAll()
        for record in sharedProfileContexts.values {
            record.isDiscarded = true
            record.discardKind = .explicitReset
            record.pendingSingleTargetCloseTasks.removeAll()
        }
        sharedProfileContexts.removeAll()
        invalidatedProfileIDs.removeAll()
        let existing = client
        client = nil
        let sessions = liveSessions()
        activeSessions.removeAll()
        for session in sessions {
            session.handleServiceShutdown()
        }
        existing?.shutdown()
    }

    // MARK: - Internal Teardown Helpers

    /// Flushes pending page-to-front state replication via Blood's own CDP
    /// settlement (`Page.stopLoading`), detaches the native pixel surface, and
    /// closes every live target (main page, popups, workers) belonging to
    /// `browserContextId` WITHOUT disposing `browserContextId`.
    nonisolated static func closeAllTargets(
        in browserContextId: String,
        primaryTargetId: String?,
        primarySessionId: String?,
        on client: BloodCDPClient
    ) async -> Bool {
        guard client.isAlive else { return false }

        if let sid = primarySessionId {
            // `Page.stopLoading` aborts any in-flight navigation and runs
            // Blood's `settle_until` (flushing pending cookies, localStorage,
            // and IndexedDB mutations to the front process) before replying.
            _ = try? await client.send(
                method: "Page.stopLoading",
                params: [:],
                sessionId: sid,
                timeoutSeconds: 2.0
            )
            _ = try? await client.send(
                method: "Blood.detachSurface",
                params: [:],
                sessionId: sid,
                timeoutSeconds: 2.0
            )
        }

        var targetsToClose: [String] = []
        if let primaryTargetId, !primaryTargetId.isEmpty {
            targetsToClose.append(primaryTargetId)
        }

        if let result = try? await client.send(
            method: "Target.getTargets",
            params: [:],
            timeoutSeconds: 3.0
        ),
           let infos = result["targetInfos"] as? [[String: Any]] {
            for info in infos {
                guard let ctx = info["browserContextId"] as? String,
                      ctx == browserContextId,
                      let tid = info["targetId"] as? String,
                      !tid.isEmpty else {
                    continue
                }
                let type = info["type"] as? String ?? ""
                // Blood exposes both a `tab` alias and the underlying `page`
                // target for each window; closing `page` and worker targets
                // closes the tab target cleanly as well.
                if type == "tab" { continue }
                if !targetsToClose.contains(tid) {
                    targetsToClose.append(tid)
                }
            }
        }

        for tid in targetsToClose {
            guard client.isAlive else { break }
            _ = try? await client.send(
                method: "Target.closeTarget",
                params: ["targetId": tid],
                timeoutSeconds: 4.0
            )
        }

        // A popup may have opened during teardown. Fail closed on any uncertainty.
        guard let result = try? await client.send(method: "Target.getTargets", params: [:], timeoutSeconds: 3),
              let infos = result["targetInfos"] as? [[String: Any]],
              !infos.contains(where: { $0["browserContextId"] as? String == browserContextId }) else {
            await disposeBrowserContext(browserContextId, on: client)
            return false
        }
        return true
    }

    /// Flushes pending page-to-front state replication for a single tab,
    /// detaches its native pixel surface, and closes ONLY `targetId` without
    /// touching sibling targets or disposing the shared `BrowserContext`.
    nonisolated static func closeSingleTarget(
        targetId: String?,
        sessionId: String?,
        on client: BloodCDPClient
    ) async {
        guard client.isAlive else { return }

        if let sid = sessionId, !sid.isEmpty {
            _ = try? await client.send(
                method: "Page.stopLoading",
                params: [:],
                sessionId: sid,
                timeoutSeconds: 2.0
            )
            _ = try? await client.send(
                method: "Blood.detachSurface",
                params: [:],
                sessionId: sid,
                timeoutSeconds: 2.0
            )
        }

        if let tid = targetId, !tid.isEmpty, client.isAlive {
            _ = try? await client.send(
                method: "Target.closeTarget",
                params: ["targetId": tid],
                timeoutSeconds: 4.0
            )
        }
    }

    nonisolated static func disposeBrowserContext(
        _ browserContextId: String,
        on client: BloodCDPClient
    ) async {
        guard client.isAlive, !browserContextId.isEmpty else { return }
        _ = try? await client.send(
            method: "Target.disposeBrowserContext",
            params: ["browserContextId": browserContextId],
            timeoutSeconds: 4.0
        )
    }

    private var hasWorkKeepingEngineAlive: Bool {
        pruneDeadSessions()
        return !activeSessions.isEmpty || !retainedContexts.isEmpty || !sharedProfileContexts.isEmpty
    }

    private func expireRetainedContext(for scope: BloodContinuityScope, expectedContextId: String) {
        guard let current = retainedContexts[scope],
              current.browserContextId == expectedContextId else {
            return
        }
        retainedContexts.removeValue(forKey: scope)
        invalidatedScopes[scope] = "Retained Blood session expired while tab was in WebKit."
        disposeRemovedRecords([current])
    }

    private func removeRetainedRecords(where predicate: (BloodContinuityScope) -> Bool) -> [RetainedContextRecord] {
        let matchingKeys = retainedContexts.keys.filter(predicate)
        var removed: [RetainedContextRecord] = []
        removed.reserveCapacity(matchingKeys.count)
        for key in matchingKeys {
            if let record = retainedContexts.removeValue(forKey: key) {
                record.expiryTask?.cancel()
                removed.append(record)
            }
        }
        return removed
    }

    private func disposeRemovedRecords(_ records: [RetainedContextRecord]) {
        guard !records.isEmpty else { return }
        let liveClient = client
        let liveID = liveClient.map(ObjectIdentifier.init)
        for record in records {
            record.expiryTask?.cancel()
            if let liveClient, liveClient.isAlive, liveID == record.clientObjectID {
                let ctxId = record.browserContextId
                let pending = record.pendingTargetCloseTask
                Task.detached(priority: .utility) {
                    _ = await pending?.value
                    await Self.disposeBrowserContext(ctxId, on: liveClient)
                }
            }
        }
        if !hasWorkKeepingEngineAlive, client != nil {
            scheduleIdleShutdown()
        }
    }

    private func disposeRemovedRecordsAndWait(_ records: [RetainedContextRecord]) async {
        guard !records.isEmpty else { return }
        let liveClient = client
        let liveID = liveClient.map(ObjectIdentifier.init)
        for record in records {
            record.expiryTask?.cancel()
            if let liveClient, liveClient.isAlive, liveID == record.clientObjectID {
                _ = await record.pendingTargetCloseTask?.value
                await Self.disposeBrowserContext(record.browserContextId, on: liveClient)
            }
        }
        if !hasWorkKeepingEngineAlive, client != nil {
            scheduleIdleShutdown()
        }
    }

    private func removeSharedProfileRecords(where predicate: (String) -> Bool) -> [SharedProfileRecord] {
        let matchingKeys = sharedProfileContexts.keys.filter(predicate)
        var removed: [SharedProfileRecord] = []
        removed.reserveCapacity(matchingKeys.count)
        for key in matchingKeys {
            if let record = sharedProfileContexts.removeValue(forKey: key) {
                record.isDiscarded = true
                record.discardKind = .explicitReset
                let affectedSessions = record.activeSessionIDs
                record.activeSessionIDs.removeAll()
                for sid in affectedSessions {
                    activeSessions[sid]?.session?.handleSharedProfileDiscarded(generation: record.generation)
                }
                removed.append(record)
            }
        }
        return removed
    }

    private func disposeRemovedSharedProfileRecords(_ records: [SharedProfileRecord]) {
        guard !records.isEmpty else { return }
        let liveClient = client
        let liveID = liveClient.map(ObjectIdentifier.init)
        for record in records {
            let pendingSingles = Array(record.pendingSingleTargetCloseTasks.values)
            record.pendingSingleTargetCloseTasks.removeAll()
            let pendingSweep = record.lastTabSweepTask
            let knownCtxId = record.browserContextId
            let creationTask = record.creationTask
            if let liveClient, liveClient.isAlive, liveID == record.clientObjectID {
                Task.detached(priority: .utility) {
                    for task in pendingSingles {
                        await task.value
                    }
                    _ = await pendingSweep?.value
                    let ctxId: String?
                    if let knownCtxId, !knownCtxId.isEmpty {
                        ctxId = knownCtxId
                    } else if let creationTask {
                        ctxId = try? await creationTask.value
                    } else {
                        ctxId = nil
                    }
                    if let ctxId, !ctxId.isEmpty {
                        await Self.disposeBrowserContext(ctxId, on: liveClient)
                    }
                }
            }
        }
        if !hasWorkKeepingEngineAlive, client != nil {
            scheduleIdleShutdown()
        }
    }

    private func disposeRemovedSharedProfileRecordsAndWait(_ records: [SharedProfileRecord]) async {
        guard !records.isEmpty else { return }
        let liveClient = client
        let liveID = liveClient.map(ObjectIdentifier.init)
        for record in records {
            let pendingSingles = Array(record.pendingSingleTargetCloseTasks.values)
            record.pendingSingleTargetCloseTasks.removeAll()
            let pendingSweep = record.lastTabSweepTask
            let knownCtxId = record.browserContextId
            let creationTask = record.creationTask
            if let liveClient, liveClient.isAlive, liveID == record.clientObjectID {
                for task in pendingSingles {
                    await task.value
                }
                _ = await pendingSweep?.value
                let ctxId: String?
                if let knownCtxId, !knownCtxId.isEmpty {
                    ctxId = knownCtxId
                } else if let creationTask {
                    ctxId = try? await creationTask.value
                } else {
                    ctxId = nil
                }
                if let ctxId, !ctxId.isEmpty {
                    await Self.disposeBrowserContext(ctxId, on: liveClient)
                }
            }
        }
        if !hasWorkKeepingEngineAlive, client != nil {
            scheduleIdleShutdown()
        }
    }

    private func scheduleIdleShutdown() {
        idleShutdownTask?.cancel()
        let delay = idleShutdownDelay
        idleShutdownTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self else { return }
            if !self.hasWorkKeepingEngineAlive {
                self.client?.shutdown()
                self.client = nil
            }
        }
    }

    private func handleClientUnexpectedExit(detail: String?) {
        client = nil
        let reason = detail.map { "Blood helper stopped unexpectedly (\($0))." }
            ?? "Blood helper stopped unexpectedly while this tab was in WebKit."
        for (scope, record) in retainedContexts {
            record.expiryTask?.cancel()
            invalidatedScopes[scope] = reason
        }
        retainedContexts.removeAll()
        for (profileID, record) in sharedProfileContexts {
            record.isDiscarded = true
            record.discardKind = .helperCrash(reason)
            record.activeSessionIDs.removeAll()
            record.pendingSingleTargetCloseTasks.removeAll()
            invalidatedProfileIDs[profileID] = reason
        }
        sharedProfileContexts.removeAll()
        let sessions = liveSessions()
        for session in sessions {
            session.handleEngineCrash(detail: detail)
        }
    }

    private func pruneDeadSessions() {
        activeSessions = activeSessions.filter { $0.value.session != nil }
    }

    private func liveSessions() -> [BloodTabSession] {
        pruneDeadSessions()
        return activeSessions.values.compactMap(\.session)
    }
}
