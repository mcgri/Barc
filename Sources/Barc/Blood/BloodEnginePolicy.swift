import CryptoKit
import Darwin
import Foundation

/// Locates and validates the optional bundled Blood Browser helper binary.
///
/// Normal Barc releases do not bundle `barc-blood-native-engine`, so `isAvailable`
/// returns `false` and the experimental engine stays completely absent from
/// standard builds.
enum BloodEngineAvailability {
    /// Auxiliary executable name inside `Barc.app/Contents/MacOS/` for the
    /// window-only native surface Blood engine variant.
    static let nativeBundledExecutableName = "barc-blood-native-engine"

    /// Verified Apple Silicon Blood Browser v0.1.13 binary SHA-256 (headless baseline).
    static let pinnedVersion = "v0.1.13"
    static let pinnedBinarySHA256 = "abc9d36c7c8b5c6660876173fe86840939603671f94dc669e919f367f98d4dc2"
    static let pinnedArchiveSHA256 = "6674566a99cc9cb6281ff1d41730f16f9cdbfd57c659cea3025d3b0fd34c5c8e"

    /// Environment variable overrides for local testing without bundling.
    static let nativeBinaryPathEnvironmentKey = "BARC_BLOOD_NATIVE_ENGINE_PATH"
    static let binaryPathEnvironmentKey = "BARC_BLOOD_ENGINE_PATH"
    static let cacheDirEnvironmentKey = "BARC_BLOOD_CACHE_DIR"

    static var isSupportedArchitecture: Bool {
        #if arch(arm64)
        return true
        #else
        return false
        #endif
    }

    /// True when the current Barc process is already inside macOS App Sandbox.
    static var isAppSandboxed: Bool {
        ProcessInfo.processInfo.environment["APP_SANDBOX_CONTAINER_ID"] != nil
    }

    /// Only a native surface helper can host a window. Never launch the bundled headless binary here.
    static func resolveBinaryURL(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        bundle: Bundle = .main
    ) -> URL? {
        guard isSupportedArchitecture else { return nil }
        let fm = FileManager.default

        for key in [nativeBinaryPathEnvironmentKey, binaryPathEnvironmentKey] {
            if let envPath = environment[key], !envPath.isEmpty {
                let expanded = (envPath as NSString).expandingTildeInPath
                let url = URL(fileURLWithPath: expanded).resolvingSymlinksInPath()
                var isDir: ObjCBool = false
                if fm.fileExists(atPath: url.path, isDirectory: &isDir), !isDir.boolValue,
                   fm.isExecutableFile(atPath: url.path) {
                    return url
                }
                return nil
            }
        }

        guard let bundled = bundle.url(forAuxiliaryExecutable: nativeBundledExecutableName) else { return nil }
        let resolved = bundled.resolvingSymlinksInPath()
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: resolved.path, isDirectory: &isDir), !isDir.boolValue,
              fm.isExecutableFile(atPath: resolved.path) else { return nil }
        return resolved
    }

    static var isAvailable: Bool {
        resolveBinaryURL() != nil
    }

    @MainActor
    static var isEnabled: Bool {
        isAvailable && Settings.shared.experimentalBloodEngineEnabled
    }

    /// Computes SHA-256 hex digest for a local file.
    static func sha256Hex(of fileURL: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            let chunk = try handle.read(upToCount: 1024 * 1024) ?? Data()
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

/// Enforces that experimental Blood Browser tabs only navigate to public HTTPS sites.
///
/// Local files, plain HTTP, embedded credentials, loopback, link-local,
/// RFC 1918 private networks, CGNAT, multicast, and single-label intranet
/// hostnames are rejected before navigation reaches the engine (and again if
/// reported on navigation commit). Blood's own token-guarded SSRF protection
/// enforces private-network and local-file blocking at DNS/socket time as well.
enum BloodURLPolicy {
    enum Decision: Equatable, Sendable {
        case allow(URL)
        case block(reason: String)

        var isAllowed: Bool {
            if case .allow = self { return true }
            return false
        }

        var blockReason: String? {
            if case .block(let reason) = self { return reason }
            return nil
        }
    }

    private static let blockedSuffixes = [
        ".localhost",
        ".local",
        ".internal",
        ".home.arpa",
        ".localdomain",
        ".lan",
        ".intranet"
    ]

    static func validate(_ url: URL) -> Decision {
        guard let scheme = url.scheme?.lowercased() else {
            return .block(reason: "Blood Engine only loads public https:// addresses.")
        }

        if scheme == "file" {
            return .block(reason: "Local files are blocked in experimental engine mode.")
        }

        if scheme != "https" {
            return .block(reason: "Only public https:// websites are allowed in experimental engine mode (blocked \(scheme)://).")
        }

        if url.user != nil || url.password != nil {
            return .block(reason: "URLs with embedded credentials are blocked in experimental engine mode.")
        }

        guard let rawHost = url.host(percentEncoded: false), !rawHost.isEmpty else {
            return .block(reason: "A valid public hostname is required.")
        }

        let host = normaliseHost(rawHost)
        guard !host.isEmpty else {
            return .block(reason: "A valid public hostname is required.")
        }

        if host == "localhost" || blockedSuffixes.contains(where: { host.hasSuffix($0) }) {
            return .block(reason: "Private and local network hosts (\(host)) are blocked in experimental engine mode.")
        }

        // Check IPv6 literal (URL.host strips brackets, e.g. "::1" or "fe80::1").
        if host.contains(":") {
            if let ipv6 = parseIPv6(host) {
                if isPrivateOrSpecialIPv6(ipv6) {
                    return .block(reason: "Private, loopback, and reserved IPv6 addresses are blocked in experimental engine mode.")
                }
                return .allow(url)
            }
            return .block(reason: "Malformed IPv6 host is blocked.")
        }

        // Check IPv4 literal — including decimal, octal, or hex shorthand handled by inet_aton.
        if let ipv4 = parseIPv4(host) {
            if isPrivateOrSpecialIPv4(ipv4) {
                return .block(reason: "Private, loopback, and reserved IPv4 addresses are blocked in experimental engine mode.")
            }
            return .allow(url)
        }

        // Single-label hostnames (e.g. "https://router/") are intranet-only.
        if !host.contains(".") {
            return .block(reason: "Single-label local hostnames (\(host)) are blocked in experimental engine mode.")
        }

        // Reject malformed empty labels like "example..com" or leading dot.
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        if labels.contains(where: { $0.isEmpty }) {
            return .block(reason: "Malformed hostname is blocked.")
        }

        return .allow(url)
    }

    private static func normaliseHost(_ raw: String) -> String {
        var host = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if host.hasPrefix("[") && host.hasSuffix("]") {
            host = String(host.dropFirst().dropLast())
        }
        while host.hasSuffix(".") {
            host.removeLast()
        }
        return host
    }

    /// Parses dotted-quad and legacy numeric IPv4 representations into host-order UInt32.
    static func parseIPv4(_ host: String) -> UInt32? {
        // Fast check: an IPv4 representation (dotted, hex 0x..., octal, integer)
        // only contains hex digits, 'x', and '.'.
        let allowed = CharacterSet(charactersIn: "0123456789abcdefx.")
        guard host.unicodeScalars.allSatisfy({ allowed.contains($0) }) else {
            return nil
        }

        var addr = in_addr()
        if inet_pton(AF_INET, host, &addr) == 1 {
            return UInt32(bigEndian: addr.s_addr)
        }
        if inet_aton(host, &addr) == 1 {
            return UInt32(bigEndian: addr.s_addr)
        }
        return nil
    }

    static func isPrivateOrSpecialIPv4(_ ip: UInt32) -> Bool {
        let a = (ip >> 24) & 0xFF
        let b = (ip >> 16) & 0xFF
        let c = (ip >> 8) & 0xFF

        if a == 0 { return true }                          // 0.0.0.0/8 (this network)
        if a == 10 { return true }                         // 10.0.0.0/8 (RFC 1918)
        if a == 100 && (b >= 64 && b <= 127) { return true } // 100.64.0.0/10 (CGNAT)
        if a == 127 { return true }                        // 127.0.0.0/8 (loopback)
        if a == 169 && b == 254 { return true }            // 169.254.0.0/16 (link-local / metadata)
        if a == 172 && (b >= 16 && b <= 31) { return true } // 172.16.0.0/12 (RFC 1918)
        if a == 192 && b == 0 && c == 0 { return true }    // 192.0.0.0/24 (IETF protocol)
        if a == 192 && b == 0 && c == 2 { return true }    // 192.0.2.0/24 (TEST-NET-1)
        if a == 192 && b == 168 { return true }            // 192.168.0.0/16 (RFC 1918)
        if a == 198 && (b == 18 || b == 19) { return true } // 198.18.0.0/15 (benchmarking)
        if a == 198 && b == 51 && c == 100 { return true } // 198.51.100.0/24 (TEST-NET-2)
        if a == 203 && b == 0 && c == 113 { return true }  // 203.0.113.0/24 (TEST-NET-3)
        if a >= 224 { return true }                        // 224.0.0.0/4 multicast + 240.0.0.0/4 reserved
        return false
    }

    static func parseIPv6(_ host: String) -> [UInt8]? {
        // Strip zone identifier if present (e.g. fe80::1%en0)
        let stripped = host.split(separator: "%", maxSplits: 1).first.map(String.init) ?? host
        var addr = in6_addr()
        guard inet_pton(AF_INET6, stripped, &addr) == 1 else { return nil }
        return withUnsafeBytes(of: &addr) { Array($0) }
    }

    static func isPrivateOrSpecialIPv6(_ bytes: [UInt8]) -> Bool {
        guard bytes.count == 16 else { return true }
        // :: (unspecified) and ::1 (loopback)
        if bytes[0..<15].allSatisfy({ $0 == 0 }) && (bytes[15] == 0 || bytes[15] == 1) {
            return true
        }
        // IPv4-mapped IPv6 ::ffff:a.b.c.d
        if bytes[0..<10].allSatisfy({ $0 == 0 }) && bytes[10] == 0xFF && bytes[11] == 0xFF {
            let ipv4 = (UInt32(bytes[12]) << 24)
                | (UInt32(bytes[13]) << 16)
                | (UInt32(bytes[14]) << 8)
                | UInt32(bytes[15])
            return isPrivateOrSpecialIPv4(ipv4)
        }
        // fc00::/7 (unique local)
        if (bytes[0] & 0xFE) == 0xFC { return true }
        // fe80::/10 (link-local) and fec0::/10 (deprecated site-local)
        if bytes[0] == 0xFE && (bytes[1] & 0xC0) == 0x80 { return true }
        if bytes[0] == 0xFE && (bytes[1] & 0xC0) == 0xC0 { return true }
        // ff00::/8 (multicast)
        if bytes[0] == 0xFF { return true }
        // 2001:db8::/32 (documentation)
        if bytes[0] == 0x20 && bytes[1] == 0x01 && bytes[2] == 0x0D && bytes[3] == 0xB8 { return true }
        // 64:ff9b::/96 (NAT64 well-known prefix embedding IPv4)
        if bytes[0] == 0x00 && bytes[1] == 0x64 && bytes[2] == 0xFF && bytes[3] == 0x9B
            && bytes[4..<12].allSatisfy({ $0 == 0 }) {
            let ipv4 = (UInt32(bytes[12]) << 24)
                | (UInt32(bytes[13]) << 16)
                | (UInt32(bytes[14]) << 8)
                | UInt32(bytes[15])
            return isPrivateOrSpecialIPv4(ipv4)
        }
        return false
    }
}

/// Generates a strict Seatbelt (`sandbox-exec`) profile and validated isolated
/// cache directory for Blood Browser's font index (`fonts.idx`).
///
/// Mirrors the corrected launcher in `experiments/blood-browser`: Blood receives
/// an isolated `HOME` / `XDG_CACHE_HOME` solely for `fonts.idx` (avoiding the
/// uncached per-tab font scan overhead), while all personal user data under
/// `/Users` and `/Volumes` is denied at the kernel sandbox layer.
enum BloodSandboxProfile {
    enum ValidationError: Error, LocalizedError, Equatable {
        case invalidBinaryPath(String)
        case unsafeCacheDirectory(String)

        var errorDescription: String? {
            switch self {
            case .invalidBinaryPath(let path):
                return "Invalid Blood Browser binary path: \(path)"
            case .unsafeCacheDirectory(let path):
                return "Refusing unsafe Blood cache directory in sandbox: \(path)"
            }
        }
    }

    static func defaultCacheDirectory(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> URL {
        if let override = environment[BloodEngineAvailability.cacheDirEnvironmentKey], !override.isEmpty {
            let expanded = (override as NSString).expandingTildeInPath
            return URL(fileURLWithPath: expanded, isDirectory: true)
        }
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base
            .appending(path: AppPaths.bundleIdentifier, directoryHint: .isDirectory)
            .appending(path: "blood-engine-cache", directoryHint: .isDirectory)
    }

    /// Ensures the cache directory exists, resolves symlinks, and rejects broad
    /// root/home directories that must never be exposed in an SBPL allow rule.
    static func prepareCacheDirectory(_ directory: URL) throws -> URL {
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let resolved = directory.resolvingSymlinksInPath().standardizedFileURL
        try validateCachePath(resolved.path)
        return resolved
    }

    static func validateCachePath(_ path: String) throws {
        guard path.hasPrefix("/"), !path.contains("\0"), !path.contains("\n") else {
            throw ValidationError.unsafeCacheDirectory(path)
        }
        let components = URL(fileURLWithPath: path).standardizedFileURL.pathComponents.filter { $0 != "/" }
        guard !components.isEmpty else {
            throw ValidationError.unsafeCacheDirectory(path)
        }

        let top = components[0]
        // Never allow /Users, /Users/<user>, /Volumes, /Volumes/<vol>, or system roots.
        if top == "Users" || top == "Volumes" {
            guard components.count >= 3 else {
                throw ValidationError.unsafeCacheDirectory(path)
            }
        } else if ["System", "Library", "Applications", "etc", "bin", "sbin", "usr"].contains(top) {
            throw ValidationError.unsafeCacheDirectory(path)
        } else if top == "private" && (components.count < 3 || components[1] == "etc") {
            throw ValidationError.unsafeCacheDirectory(path)
        }
    }

    static func escapeSBPL(_ value: String) -> String {
        value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
    }

    /// Builds a macOS Seatbelt profile that:
    /// - denies all reads and writes under `/Users` and `/Volumes` (protecting
    ///   Barc profiles, cookies, passwords, Keychain files, and user documents),
    /// - allows reading ONLY the exact `barc-blood-engine` executable literal,
    /// - allows the isolated cache and, for durable sessions, the dedicated profile directory,
    /// - denies outbound connections to `localhost` and denies all inbound sockets.
    static func makeProfile(binaryPath: String, cacheDirectoryPath: String, profileDirectoryPath: String? = nil) throws -> String {
        guard binaryPath.hasPrefix("/"), !binaryPath.contains("\0"), !binaryPath.contains("\n") else {
            throw ValidationError.invalidBinaryPath(binaryPath)
        }
        try validateCachePath(cacheDirectoryPath)

        let escBinary = escapeSBPL(binaryPath)
        let escCache = escapeSBPL(cacheDirectoryPath)
        var profileAccess = ""
        if let path = profileDirectoryPath {
            try validateCachePath(path)
            profileAccess = "(allow file-read* file-write* (subpath \"\(escapeSBPL(path))\"))"
        }

        return [
            "(version 1)",
            "(allow default)",
            "(deny file-write* (subpath \"/Users\"))",
            "(deny file-read* (subpath \"/Users\"))",
            "(deny file-write* (subpath \"/Volumes\"))",
            "(deny file-read* (subpath \"/Volumes\"))",
            "(allow file-read* (literal \"\(escBinary)\"))",
            "(allow file-read* file-write* (subpath \"\(escCache)\"))",
            profileAccess,
            "(deny network-outbound (remote ip \"localhost:*\"))",
            "(deny network-inbound)"
        ].joined(separator: "")
    }
}
