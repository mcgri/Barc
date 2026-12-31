import CryptoKit
import Darwin
import Foundation

/// Pure framing helper for Blood Browser's `--remote-debugging-pipe` protocol
/// (UTF-8 JSON messages separated by ASCII NUL `0x00` bytes).
struct BloodCDPFramer: Sendable {
    private var buffer = Data()

    mutating func append(_ chunk: Data) -> [Data] {
        guard !chunk.isEmpty else { return [] }
        buffer.append(chunk)
        var messages: [Data] = []
        while let delimiter = buffer.firstIndex(of: 0) {
            let message = Data(buffer[..<delimiter])
            buffer.removeSubrange(...delimiter)
            if !message.isEmpty {
                messages.append(message)
            }
        }
        return messages
    }

    static func encode(_ object: [String: Any]) throws -> Data {
        var data = try JSONSerialization.data(withJSONObject: object, options: [])
        data.append(0)
        return data
    }
}

/// Errors produced by the Blood Browser CDP pipe transport.
enum BloodCDPError: Error, LocalizedError, Sendable {
    case binaryUnavailable
    case nativeSurfaceUnsupported(String)
    case sandboxUnavailable
    case spawnFailed(Int32)
    case transportClosed(String?)
    case protocolError(method: String, code: Int?, message: String)
    case timeout(method: String)
    case invalidResponse(method: String)

    var errorDescription: String? {
        switch self {
        case .binaryUnavailable:
            return "Experimental Browser engine helper is not bundled."
        case .nativeSurfaceUnsupported(let detail):
            return "Blood native window rendering is unavailable: \(detail)"
        case .sandboxUnavailable:
            return "macOS sandbox-exec is unavailable; refusing to launch Browser unsandboxed."
        case .spawnFailed(let err):
            return "Failed to launch Browser helper (errno \(err): \(String(cString: strerror(err))))."
        case .transportClosed(let detail):
            if let detail, !detail.isEmpty {
                return "Browser engine stopped (\(detail))."
            }
            return "Browser engine connection closed."
        case .protocolError(let method, _, let message):
            return "Browser \(method) failed: \(message)"
        case .timeout(let method):
            return "Browser timed out waiting for \(method)."
        case .invalidResponse(let method):
            return "Browser returned an unexpected response for \(method)."
        }
    }
}

/// Thread-safe wrapper for a JSON dictionary crossed into/out of `BloodCDPClient`.
struct BloodCDPObject: @unchecked Sendable {
    let dictionary: [String: Any]
    init(_ dictionary: [String: Any] = [:]) { self.dictionary = dictionary }
    subscript(key: String) -> Any? { dictionary[key] }
}

/// Incoming CDP event envelope routed from Blood Browser.
struct BloodCDPEvent: @unchecked Sendable {
    let method: String
    let sessionId: String?
    let params: [String: Any]
}

/// Direct Swift client for `blood-browser serve --cdp --remote-debugging-pipe`.
///
/// Communicates exclusively over private anonymous pipes on child descriptors
/// fd 3 (host -> engine) and fd 4 (engine -> host), with no TCP port, no
/// Node.js dependency, no `--user-data-dir`, a random per-launch
/// `BLOOD_BROWSER_TOKEN` (activating Blood's private-network and local-file
/// blocks), and a strict macOS Seatbelt sandbox via `/usr/bin/sandbox-exec`.
final class BloodCDPClient: @unchecked Sendable {
    struct Configuration: Sendable {
        var binaryURL: URL
        var cacheDirectory: URL
        var initialWidth: Int = 1024
        var initialHeight: Int = 720
        var enableNativeSurface: Bool = true
        var pageMemoryMB: Int = 768
        var persistentProfileDirectory: URL? = nil
        var useSeatbeltSandbox: Bool = !BloodEngineAvailability.isAppSandboxed
    }

    /// Callback invoked when the child engine exits unexpectedly.
    var onUnexpectedExit: (@Sendable (String?) -> Void)?

    private let lock = NSLock()
    private let writeQueue = DispatchQueue(label: "barc.blood.cdp.write", qos: .userInitiated)
    private let readQueue = DispatchQueue(label: "barc.blood.cdp.read", qos: .userInitiated)
    private let stderrQueue = DispatchQueue(label: "barc.blood.cdp.stderr", qos: .utility)

    private var pid: pid_t = -1
    private var writeFD: Int32 = -1
    private var readFD: Int32 = -1
    private var stderrFD: Int32 = -1

    private var nextID: Int = 0
    private var pending: [Int: (method: String, continuation: CheckedContinuation<BloodCDPObject, Error>)] = [:]
    private var sessionEventHandlers: [String: @Sendable (BloodCDPEvent) -> Void] = [:]
    private var stderrLines: [String] = []
    private var isShuttingDown = false
    private var isClosed = false

    let processID: pid_t
    let cacheDirectory: URL

    init(configuration: Configuration) throws {
        let binaryPath = configuration.binaryURL.resolvingSymlinksInPath().path
        let cacheDir = try BloodSandboxProfile.prepareCacheDirectory(configuration.cacheDirectory)
        self.cacheDirectory = cacheDir
        BloodNativeSurface.cleanupSurfaceFiles(in: cacheDir)

        let executablePath: String
        let args: [String]
        var bloodArgs = [
            binaryPath,
            "serve", "--cdp",
            "--remote-debugging-pipe",
            "--no-first-page",
            "--page-memory-mb=\(max(768, min(1536, configuration.pageMemoryMB)))",
            "--window-size=\(max(320, configuration.initialWidth)),\(max(240, configuration.initialHeight))"
        ]
        if configuration.enableNativeSurface {
            bloodArgs.append("--barc-native-surface")
        }

        if configuration.useSeatbeltSandbox {
            let sandboxExec = "/usr/bin/sandbox-exec"
            guard FileManager.default.isExecutableFile(atPath: sandboxExec) else {
                throw BloodCDPError.sandboxUnavailable
            }
            let profile = try BloodSandboxProfile.makeProfile(
                binaryPath: binaryPath,
                cacheDirectoryPath: cacheDir.path,
                profileDirectoryPath: configuration.persistentProfileDirectory?.path
            )
            executablePath = sandboxExec
            args = [sandboxExec, "-p", profile] + bloodArgs
        } else {
            // Only permitted when Barc itself is already confined by macOS App Sandbox.
            guard BloodEngineAvailability.isAppSandboxed else {
                throw BloodCDPError.sandboxUnavailable
            }
            executablePath = binaryPath
            args = bloodArgs
        }

        // Random per-launch token activates Blood Browser's built-in SSRF &
        // local-file blocking (without --allow-private-networks or --allow-local-files).
        let token = Self.generateToken()
        var envStrings = [
            "HOME=\(cacheDir.path)",
            "XDG_CACHE_HOME=\(cacheDir.path)",
            "PATH=/usr/bin:/bin"
        ]
        var profileFD: Int32 = -1
        defer { if profileFD >= 0 { close(profileFD) } }
        if let directory = configuration.persistentProfileDirectory, configuration.enableNativeSurface {
            profileFD = try BloodProfileEncryption.makeReadDescriptor(binary: configuration.binaryURL)
            envStrings.append("BARC_BLOOD_PROFILE_KEY_FD=5")
            envStrings.append("BARC_BLOOD_PROFILE_DIR=\(directory.path)")
        }
        envStrings.append("BLOOD_BROWSER_TOKEN=\(token)")

        // Create anonymous pipes: host->engine (child fd 3), engine->host (child fd 4), stderr (child fd 2).
        var hostToEngine: [Int32] = [-1, -1]
        var engineToHost: [Int32] = [-1, -1]
        var stderrPipe: [Int32] = [-1, -1]

        guard pipe(&hostToEngine) == 0 else { throw BloodCDPError.spawnFailed(errno) }
        guard pipe(&engineToHost) == 0 else {
            close(hostToEngine[0]); close(hostToEngine[1])
            throw BloodCDPError.spawnFailed(errno)
        }
        guard pipe(&stderrPipe) == 0 else {
            close(hostToEngine[0]); close(hostToEngine[1])
            close(engineToHost[0]); close(engineToHost[1])
            throw BloodCDPError.spawnFailed(errno)
        }

        // Relocate child-side pipe ends above fd 9 so dup2(->3) and dup2(->4)
        // can never clobber each other inside posix_spawn file actions.
        func relocateAboveNine(_ fd: Int32) throws -> Int32 {
            if fd >= 10 { return fd }
            let moved = fcntl(fd, F_DUPFD, 10)
            if moved < 0 { throw BloodCDPError.spawnFailed(errno) }
            close(fd)
            return moved
        }

        var childInFD: Int32 = -1
        var childOutFD: Int32 = -1
        var childErrFD: Int32 = -1
        let parentWriteFD = hostToEngine[1]
        let parentReadFD = engineToHost[0]
        let parentStderrFD = stderrPipe[0]

        do {
            childInFD = try relocateAboveNine(hostToEngine[0])
            childOutFD = try relocateAboveNine(engineToHost[1])
            childErrFD = try relocateAboveNine(stderrPipe[1])
        } catch {
            close(parentWriteFD); close(parentReadFD); close(parentStderrFD)
            if childInFD >= 0 { close(childInFD) } else { close(hostToEngine[0]) }
            if childOutFD >= 0 { close(childOutFD) } else { close(engineToHost[1]) }
            close(stderrPipe[1])
            throw error
        }

        // Prevent parent-side descriptors from leaking and disable SIGPIPE on write.
        _ = fcntl(parentWriteFD, F_SETFD, FD_CLOEXEC)
        _ = fcntl(parentReadFD, F_SETFD, FD_CLOEXEC)
        _ = fcntl(parentStderrFD, F_SETFD, FD_CLOEXEC)
        _ = fcntl(parentWriteFD, F_SETNOSIGPIPE, 1)

        var fileActions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&fileActions)
        defer { posix_spawn_file_actions_destroy(&fileActions) }

        posix_spawn_file_actions_addopen(&fileActions, STDIN_FILENO, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_addopen(&fileActions, STDOUT_FILENO, "/dev/null", O_WRONLY, 0)
        posix_spawn_file_actions_adddup2(&fileActions, childErrFD, STDERR_FILENO)
        posix_spawn_file_actions_adddup2(&fileActions, childInFD, 3)
        posix_spawn_file_actions_adddup2(&fileActions, childOutFD, 4)

        if profileFD >= 0 {
            posix_spawn_file_actions_adddup2(&fileActions, profileFD, 5)
        }

        var attrs: posix_spawnattr_t?
        posix_spawnattr_init(&attrs)
        defer { posix_spawnattr_destroy(&attrs) }

        // Close all inherited Barc descriptors by default (0 through 4, plus 5 for persistent profiles),
        // and place Blood in its own process group so shutdown cleanly reaps workers.
        let flags = Int16(POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETPGROUP)
        posix_spawnattr_setflags(&attrs, flags)
        posix_spawnattr_setpgroup(&attrs, 0)

        let cArgs = args.map { strdup($0) } + [nil]
        let cEnv = envStrings.map { strdup($0) } + [nil]
        defer {
            for ptr in cArgs { if let ptr { free(ptr) } }
            for ptr in cEnv { if let ptr { free(ptr) } }
        }

        var spawnedPID: pid_t = -1
        let rc = posix_spawn(&spawnedPID, executablePath, &fileActions, &attrs, cArgs, cEnv)

        // Parent closes child-side ends immediately.
        close(childInFD)
        close(childOutFD)
        close(childErrFD)

        guard rc == 0 else {
            close(parentWriteFD)
            close(parentReadFD)
            close(parentStderrFD)
            throw BloodCDPError.spawnFailed(rc)
        }

        self.pid = spawnedPID
        self.processID = spawnedPID
        self.writeFD = parentWriteFD
        self.readFD = parentReadFD
        self.stderrFD = parentStderrFD

        startStderrReader(fd: parentStderrFD)
        startPipeReader(fd: parentReadFD)
    }

    deinit {
        shutdown()
    }

    var isAlive: Bool {
        lock.lock()
        defer { lock.unlock() }
        return !isClosed && !isShuttingDown && pid > 0
    }

    func setEventHandler(forSession sessionId: String, handler: (@Sendable (BloodCDPEvent) -> Void)?) {
        lock.lock()
        sessionEventHandlers[sessionId] = handler
        lock.unlock()
    }

    /// Sends a CDP command and awaits its JSON result dictionary.
    func send(
        method: String,
        params: [String: Any] = [:],
        sessionId: String? = nil,
        timeoutSeconds: Double = 25.0
    ) async throws -> BloodCDPObject {
        try await send(
            method: method,
            paramsBox: BloodCDPObject(params),
            sessionId: sessionId,
            timeoutSeconds: timeoutSeconds
        )
    }

    func send(
        method: String,
        paramsBox: BloodCDPObject,
        sessionId: String? = nil,
        timeoutSeconds: Double = 25.0
    ) async throws -> BloodCDPObject {
        var payload: [String: Any] = [
            "method": method,
            "params": paramsBox.dictionary
        ]
        if let sessionId {
            payload["sessionId"] = sessionId
        }

        let (requestID, fd): (Int, Int32) = try lock.withLock {
            if isClosed || isShuttingDown || writeFD < 0 {
                throw BloodCDPError.transportClosed(stderrSummaryLocked())
            }
            nextID += 1
            return (nextID, writeFD)
        }

        payload["id"] = requestID
        let encoded = try BloodCDPFramer.encode(payload)

        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<BloodCDPObject, Error>) in
            let closedDetail: String? = lock.withLock {
                if isClosed || isShuttingDown {
                    return stderrSummaryLocked()
                }
                pending[requestID] = (method: method, continuation: continuation)
                return nil
            }
            if let closedDetail {
                continuation.resume(throwing: BloodCDPError.transportClosed(closedDetail))
                return
            }

            // Schedule a timeout so a wedged page cannot hang the UI indefinitely.
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeoutSeconds) { [weak self] in
                guard let self else { return }
                let expired = self.lock.withLock { self.pending.removeValue(forKey: requestID) }
                expired?.continuation.resume(throwing: BloodCDPError.timeout(method: method))
            }

            writeQueue.async { [weak self] in
                guard let self else { return }
                let ok = Self.writeAll(fd: fd, data: encoded)
                if !ok {
                    let (failed, detail) = self.lock.withLock {
                        (self.pending.removeValue(forKey: requestID), self.stderrSummaryLocked())
                    }
                    failed?.continuation.resume(throwing: BloodCDPError.transportClosed(detail))
                }
            }
        }
    }

    /// Cleanly terminates the Blood Browser server and its entire process group.
    func shutdown() {
        lock.lock()
        if isShuttingDown && isClosed {
            lock.unlock()
            return
        }
        isShuttingDown = true
        isClosed = true
        defer { BloodNativeSurface.cleanupSurfaceFiles(in: cacheDirectory) }
        let childPID = pid
        pid = -1
        let wfd = writeFD; writeFD = -1
        let rfd = readFD; readFD = -1
        let efd = stderrFD; stderrFD = -1
        let waiters = pending
        pending.removeAll()
        sessionEventHandlers.removeAll()
        let detail = stderrSummaryLocked()
        lock.unlock()

        for (_, entry) in waiters {
            entry.continuation.resume(throwing: BloodCDPError.transportClosed(detail))
        }

        if wfd >= 0 { close(wfd) }
        if rfd >= 0 { close(rfd) }
        if efd >= 0 { close(efd) }

        if childPID > 0 {
            // Terminate the entire process group (server + all page workers).
            _ = kill(-childPID, SIGTERM)
            _ = kill(childPID, SIGTERM)

            var status: Int32 = 0
            var reaped = false
            for _ in 0..<15 {
                let res = waitpid(childPID, &status, WNOHANG)
                if res == childPID || (res < 0 && errno == ECHILD) {
                    reaped = true
                    break
                }
                usleep(20_000) // 20ms, up to 300ms total
            }
            if !reaped {
                _ = kill(-childPID, SIGKILL)
                _ = kill(childPID, SIGKILL)
                _ = waitpid(childPID, &status, 0)
            }
        }
    }

    private func startPipeReader(fd: Int32) {
        readQueue.async { [weak self] in
            var framer = BloodCDPFramer()
            var scratch = [UInt8](repeating: 0, count: 65_536)

            while true {
                let count = Darwin.read(fd, &scratch, scratch.count)
                if count > 0 {
                    let chunk = Data(bytes: scratch, count: count)
                    let messages = framer.append(chunk)
                    for message in messages {
                        self?.handleIncomingMessage(message)
                    }
                } else if count < 0 && errno == EINTR {
                    continue
                } else {
                    break
                }
            }

            self?.handleTransportEOF()
        }
    }

    private func startStderrReader(fd: Int32) {
        stderrQueue.async { [weak self] in
            var scratch = [UInt8](repeating: 0, count: 4096)
            var remainder = ""
            while true {
                let count = Darwin.read(fd, &scratch, scratch.count)
                if count > 0 {
                    if let text = String(bytes: scratch[0..<count], encoding: .utf8) {
                        remainder += text
                        let parts = remainder.split(separator: "\n", omittingEmptySubsequences: false)
                        if parts.count > 1 {
                            let completed = parts.dropLast().map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
                            remainder = String(parts.last ?? "")
                            if !completed.isEmpty, let self {
                                self.lock.lock()
                                self.stderrLines.append(contentsOf: completed)
                                if self.stderrLines.count > 20 {
                                    self.stderrLines.removeFirst(self.stderrLines.count - 20)
                                }
                                self.lock.unlock()
                            }
                        }
                    }
                } else if count < 0 && errno == EINTR {
                    continue
                } else {
                    break
                }
            }
        }
    }

    private func handleIncomingMessage(_ data: Data) {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return
        }

        if let id = json["id"] as? Int {
            lock.lock()
            let entry = pending.removeValue(forKey: id)
            lock.unlock()
            guard let entry else { return }

            if let errorObj = json["error"] as? [String: Any] {
                let message = errorObj["message"] as? String ?? "Unknown CDP error"
                let code = errorObj["code"] as? Int
                entry.continuation.resume(throwing: BloodCDPError.protocolError(method: entry.method, code: code, message: message))
            } else if let result = json["result"] as? [String: Any] {
                entry.continuation.resume(returning: BloodCDPObject(result))
            } else {
                entry.continuation.resume(returning: BloodCDPObject())
            }
            return
        }

        if let method = json["method"] as? String {
            let sessionId = json["sessionId"] as? String
            let params = json["params"] as? [String: Any] ?? [:]
            let event = BloodCDPEvent(method: method, sessionId: sessionId, params: params)

            lock.lock()
            let handler = sessionId.flatMap { sessionEventHandlers[$0] }
            lock.unlock()
            handler?(event)
        }
    }

    private func handleTransportEOF() {
        lock.lock()
        let wasIntentional = isShuttingDown
        isClosed = true
        let childPID = pid
        pid = -1
        let waiters = pending
        pending.removeAll()
        let wfd = writeFD; writeFD = -1
        let rfd = readFD; readFD = -1
        let efd = stderrFD; stderrFD = -1
        let detail = stderrSummaryLocked()
        let exitCallback = onUnexpectedExit
        lock.unlock()

        if wfd >= 0 { close(wfd) }
        if rfd >= 0 { close(rfd) }
        if efd >= 0 { close(efd) }

        if childPID > 0 {
            var status: Int32 = 0
            _ = waitpid(childPID, &status, WNOHANG)
        }

        for (_, entry) in waiters {
            entry.continuation.resume(throwing: BloodCDPError.transportClosed(detail))
        }

        if !wasIntentional {
            exitCallback?(detail)
        }
    }

    private func stderrSummaryLocked() -> String? {
        let joined = stderrLines.suffix(3).joined(separator: " | ")
        return joined.isEmpty ? nil : joined
    }

    private static func writeAll(fd: Int32, data: Data) -> Bool {
        data.withUnsafeBytes { rawBuffer -> Bool in
            guard let base = rawBuffer.baseAddress else { return true }
            var written = 0
            let total = rawBuffer.count
            while written < total {
                let n = Darwin.write(fd, base.advanced(by: written), total - written)
                if n > 0 {
                    written += n
                } else if n < 0 && errno == EINTR {
                    continue
                } else {
                    return false
                }
            }
            return true
        }
    }

    private static func generateToken() -> String {
        var bytes = [UInt8](repeating: 0, count: 24)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        if status != errSecSuccess {
            for i in bytes.indices { bytes[i] = UInt8.random(in: 0...255) }
        }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }
}
