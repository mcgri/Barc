import CryptoKit
import Darwin
import Foundation

/// Barc owns only the mapping from browser profiles to opaque filenames.
/// The helper owns the encrypted website data. Rotating the filename on reset
/// prevents a delayed write from reviving a cleared profile.
struct BloodPersistentStore: Sendable {
    let directory: URL

    private func digest(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    func prepare() throws -> URL {
        let fm = FileManager.default
        let url = directory.standardizedFileURL
        try BloodSandboxProfile.validateCachePath(url.path)
        try fm.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let attributes = try fm.attributesOfItem(atPath: url.path)
        guard attributes[.type] as? FileAttributeType == .typeDirectory,
              (attributes[.ownerAccountID] as? NSNumber)?.uint32Value == getuid(),
              (attributes[.posixPermissions] as? NSNumber)?.intValue == 0o700 else {
            throw BloodSandboxProfile.ValidationError.unsafeCacheDirectory(url.path)
        }
        let resolved = url.resolvingSymlinksInPath()
        try BloodSandboxProfile.validateCachePath(resolved.path)
        return resolved
    }

    func key(for profile: String) throws -> String {
        guard !profile.isEmpty, !BloodContinuityScope.isPrivateProfileKey(profile) else {
            throw BloodCDPError.invalidResponse(method: "Private profile cannot persist")
        }
        let index = try prepare().appendingPathComponent(digest(profile) + ".generation")
        let generation: String
        if FileManager.default.fileExists(atPath: index.path) {
            let attrs = try FileManager.default.attributesOfItem(atPath: index.path)
            guard attrs[.type] as? FileAttributeType == .typeRegular,
                  (attrs[.size] as? NSNumber)?.intValue == 36,
                  let id = UUID(uuidString: try String(contentsOf: index, encoding: .utf8)) else {
                throw BloodCDPError.invalidResponse(method: "Invalid Blood profile index")
            }
            generation = id.uuidString
        } else {
            generation = UUID().uuidString
            try Data(generation.utf8).write(to: index, options: .atomic)
        }
        return digest(profile + "/" + generation)
    }

    @discardableResult
    func clear(_ profile: String? = nil) -> Bool {
        let fm = FileManager.default
        guard fm.fileExists(atPath: directory.path) else { return true }
        do {
            let root = try prepare()
            if let profile {
                let index = root.appendingPathComponent(digest(profile) + ".generation")
                guard fm.fileExists(atPath: index.path) else { return true }
                let oldKey = try? key(for: profile)
                try fm.removeItem(at: index)
                guard let oldKey else { return false }
                let file = root.appendingPathComponent(oldKey + ".barcprofile")
                if fm.fileExists(atPath: file.path) { try fm.removeItem(at: file) }
                return true
            }
            var success = true
            let files = try fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
            for file in files where ["generation", "barcprofile"].contains(file.pathExtension) {
                let name = file.deletingPathExtension().lastPathComponent
                guard name.count == 64 && name.allSatisfy(\.isHexDigit) else { continue }
                do { try fm.removeItem(at: file) } catch { success = false }
            }
            return success
        } catch {
            return false
        }
    }
}

import Security

/// Only the browser can use Keychain. The native front process consumes one
/// anonymous pipe before it starts page workers. Never put key bytes in argv,
/// environment variables, the profile directory or the control protocol.
enum BloodProfileEncryption {
    private static func key(binary: URL) throws -> Data {
        let bundled = Bundle.main.url(forAuxiliaryExecutable: BloodEngineAvailability.nativeBundledExecutableName)
        let account: String
        if let bundled, bundled.resolvingSymlinksInPath() == binary.resolvingSymlinksInPath(),
           let id = Bundle.main.bundleIdentifier {
            account = id
        } else {
            // A development override must never receive the installed app's key.
            account = "development." + ProcessInfo.processInfo.processName
        }
        let base: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "io.github.mcgri.Barc.BloodProfileEncryption.v1",
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: false
        ]
        var query = base
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        for _ in 0..<2 {
            var value: CFTypeRef?
            let status = SecItemCopyMatching(query as CFDictionary, &value)
            if status == errSecSuccess, let bytes = value as? Data, bytes.count == 32 { return bytes }
            guard status == errSecItemNotFound else { break }
            var create = base
            let bytes = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
            create[kSecValueData as String] = bytes
            create[kSecAttrLabel as String] = "Barc Blood profile encryption"
            create[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            let added = SecItemAdd(create as CFDictionary, nil)
            if added == errSecSuccess { return bytes }
            guard added == errSecDuplicateItem else { break }
        }
        throw BloodCDPError.invalidResponse(method: "Unable to unlock Blood profile storage")
    }

    static func makeReadDescriptor(binary: URL) throws -> Int32 {
        var bytes = try key(binary: binary)
        defer { bytes.resetBytes(in: 0..<bytes.count) }
        var fds: [Int32] = [-1, -1]
        guard pipe(&fds) == 0 else { throw BloodCDPError.spawnFailed(errno) }
        defer { close(fds[0]); close(fds[1]) }
        guard fcntl(fds[0], F_SETFD, FD_CLOEXEC) == 0,
              fcntl(fds[1], F_SETFD, FD_CLOEXEC) == 0 else { throw BloodCDPError.spawnFailed(errno) }
        let written = bytes.withUnsafeBytes { Darwin.write(fds[1], $0.baseAddress, $0.count) }
        guard written == 32 else { throw BloodCDPError.spawnFailed(errno) }
        let descriptor = fcntl(fds[0], F_DUPFD_CLOEXEC, 10)
        guard descriptor >= 0 else { throw BloodCDPError.spawnFailed(errno) }
        return descriptor
    }
}
