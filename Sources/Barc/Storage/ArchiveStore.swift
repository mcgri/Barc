import CryptoKit
import Foundation

/// Persists `archivedTabs` out-of-line from `session.json` as an LZ4-compressed
/// blob (`archived-tabs.barc`, via `RustCoreBridge` with LZFSE fallback).
///
/// Keeping hundreds or thousands of archived tabs out of `session.json` shrinks
/// `session.json` ~15–25× (e.g., 760 KB → ~30 KB) and eliminates re-encoding and
/// hashing the entire archive on every tab switch, navigation, or title update.
final class ArchiveStore: @unchecked Sendable {
    private let ioQueue = DispatchQueue(label: "barc.archive.persistence", qos: .utility)
    let fileURL: URL
    private var lastWrittenDigest: SHA256Digest?

    init(fileURL: URL) {
        self.fileURL = fileURL
    }

    static func siblingURL(forSessionFile sessionFile: URL) -> URL {
        let base = sessionFile.deletingPathExtension().lastPathComponent
        return sessionFile
            .deletingLastPathComponent()
            .appending(path: "\(base).archive.barc")
    }

    func load() -> [UUID: [SessionSnapshot.Archived]]? {
        ioQueue.sync { loadOnQueue() }
    }

    private func loadOnQueue() -> [UUID: [SessionSnapshot.Archived]]? {
        let path = fileURL.path
        guard FileManager.default.fileExists(atPath: path) else { return nil }
        let rawData: Data?
        if let raw = try? Data(contentsOf: fileURL),
           raw.count >= 4,
           raw[0] == 0x42, raw[1] == 0x4C, raw[2] == 0x5A, raw[3] == 0x46 {
            rawData = try? (raw.dropFirst(4) as NSData).decompressed(using: .lzfse) as Data
        } else {
            rawData = RustCoreBridge.readCompressedState(from: path)
        }
        guard let rawData else { return nil }
        return try? JSONDecoder().decode([UUID: [SessionSnapshot.Archived]].self, from: rawData)
    }

    func enqueue(_ bySpace: [UUID: [SessionSnapshot.Archived]]) {
        ioQueue.async { [self] in try? saveOnQueue(bySpace) }
    }

    func save(_ bySpace: [UUID: [SessionSnapshot.Archived]]) throws {
        try ioQueue.sync { try saveOnQueue(bySpace) }
    }

    private func saveOnQueue(_ bySpace: [UUID: [SessionSnapshot.Archived]]) throws {
        if bySpace.isEmpty {
            if FileManager.default.fileExists(atPath: fileURL.path) {
                try? FileManager.default.removeItem(at: fileURL)
            }
            lastWrittenDigest = nil
            return
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(bySpace)
        let digest = SHA256.hash(data: data)
        guard digest != lastWrittenDigest else { return }
        let parent = fileURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        if RustCoreBridge.writeCompressedState(data, to: fileURL.path) {
            lastWrittenDigest = digest
            return
        }
        if let compressed = try? (data as NSData).compressed(using: .lzfse) as Data {
            var wrapped = Data([0x42, 0x4C, 0x5A, 0x46]) // "BLZF"
            wrapped.append(compressed)
            try wrapped.write(to: fileURL, options: [.atomic])
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
            lastWrittenDigest = digest
        }
    }
}
