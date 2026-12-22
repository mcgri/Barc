// Modified for Barc: application identity, branding and fork configuration, 2026-10-23.
import Darwin
import Foundation

/// Self-measurement, so performance claims come from the running app rather
/// than from guesses.
///
/// Only the browser's own process can be measured from inside it: WebKit's
/// content, network and GPU processes are XPC services parented to `launchd`,
/// with no public API tying one back to the client that started it. Measuring
/// those is the job of `Tools/measure.sh`, which diffs the set of WebKit
/// processes before and after Barc runs.
enum Metrics {
    /// Physical footprint in bytes: the number Activity Monitor shows as
    /// "Memory", and the one the kernel uses for memory limits. Resident size
    /// counts shared framework pages and overstates a lightweight AppKit app
    /// substantially.
    static func physicalFootprint() -> UInt64? {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)

        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { rebound in
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), rebound, &count)
            }
        }
        return result == KERN_SUCCESS ? info.phys_footprint : nil
    }

    /// Seconds from `exec` to now, read from the kernel's record of this
    /// process. Timing from `main` would miss dynamic linking and framework
    /// loading, which is most of a small app's launch.
    static func timeSinceProcessStart() -> TimeInterval? {
        var name: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride

        guard sysctl(&name, UInt32(name.count), &info, &size, nil, 0) == 0 else { return nil }
        let started = info.kp_proc.p_starttime
        let startSeconds = Double(started.tv_sec) + Double(started.tv_usec) / 1_000_000
        return Date().timeIntervalSince1970 - startSeconds
    }

    /// Hidden preference that turns measurement logging on:
    /// `defaults write io.github.mcgri.Barc BarcMeasurementLogging -bool YES`.
    ///
    /// A preference rather than an environment variable because LaunchServices
    /// starts the app, and `open --env` does not reliably reach it.
    static var isLoggingEnabled: Bool {
        UserDefaults.standard.bool(forKey: "BarcMeasurementLogging")
    }

    /// Measurements go to a file rather than the unified log: a GUI app started
    /// by LaunchServices does not reliably surface `NSLog` output to
    /// `log show`, and a file needs no permissions to read back.
    static var logFile: URL { AppPaths.supportDirectory.appending(path: "measurements.log") }

    /// Past this the log starts again, with the previous file kept beside it
    /// as `measurements.1.log`. Left alone it grew to 15 MB in eight days.
    static let logLimit: UInt64 = 5 * 1024 * 1024

    private static let logQueue = DispatchQueue(label: "barc.metrics-log", qos: .utility)
    private nonisolated(unsafe) static let isoFormatter = ISO8601DateFormatter()

    static func log(_ message: String) {
        guard isLoggingEnabled else { return }
        let now = Date.now
        let file = logFile
        logQueue.async {
            let stamp = isoFormatter.string(from: now)
            guard let line = "\(stamp) \(message)\n".data(using: .utf8) else { return }
            AppPaths.ensureSupportDirectory()
            append(line, to: file)
        }
    }

    /// Measurement is a diagnostic. Every failure here is swallowed on
    /// purpose: losing a line must never affect the browser.
    static func append(_ line: Data, to file: URL, limit: UInt64 = logLimit) {
        if let handle = try? FileHandle(forWritingTo: file) {
            let size = (try? handle.seekToEnd()) ?? 0
            guard size + UInt64(line.count) > limit else {
                try? handle.write(contentsOf: line)
                try? handle.close()
                return
            }
            try? handle.close()
            let previous = file.deletingPathExtension().appendingPathExtension("1").appendingPathExtension(file.pathExtension)
            try? FileManager.default.removeItem(at: previous)
            try? FileManager.default.moveItem(at: file, to: previous)
        }
        try? line.write(to: file)
    }

    /// Logs launch timing and footprint, so the numbers can be collected
    /// without shipping a measurement UI.
    static func reportLaunchIfRequested(stage: String) {
        let elapsed = timeSinceProcessStart().map { String(format: "%.3f", $0) } ?? "?"
        let footprint = physicalFootprint().map { String(format: "%.1f", Double($0) / 1_048_576) } ?? "?"
        log("\(stage) elapsed=\(elapsed)s footprint=\(footprint)MB")
    }
}
