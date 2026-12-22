// Local Accessibility client. No server, browser injection, or saved page data.
import Cocoa
import CryptoKit

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data(("barc: " + message + "\n").utf8))
    exit(1)
}

let args = Array(CommandLine.arguments.dropFirst())
let command = args.first ?? ""
let interactive = args == ["snapshot", "-i"]
guard interactive || args == ["snapshot"] ||
    (["click", "focus", "raise"].contains(command) && args.count == 2) ||
    (command == "fill" && args.count == 3) else {
    fail("usage: barc snapshot [-i] | click @ref | focus @ref | raise @ref | fill @ref value")
}
guard AXIsProcessTrusted() else { fail("Allow Accessibility for the calling app in System Settings.") }

let apps = NSRunningApplication.runningApplications(withBundleIdentifier: "io.github.mcgri.Barc")
guard apps.count == 1, let app = apps.first else { fail("Expected one running Barc instance.") }
func processID() -> pid_t {
    if app.processIdentifier > 0 { return app.processIdentifier }
    // Older custom builds exec Barc-bin, invalidating the Launch Services PID.
    guard let path = app.executableURL?.path else { fail("Missing Barc executable.") }
    var ids = [pid_t](repeating: 0, count: Int(proc_listallpids(nil, 0)) + 128)
    let size = Int32(ids.count * MemoryLayout<pid_t>.stride)
    let count = proc_listallpids(&ids, size)
    let matches = ids.prefix(max(0, Int(count))).filter { pid in
        var buffer = [UInt8](repeating: 0, count: 4096)
        return pid > 0 && proc_pidpath(pid, &buffer, 4096) > 0 && String(decoding: buffer.prefix { $0 != 0 }, as: UTF8.self) == path
    }
    guard matches.count == 1 else { fail("Cannot identify Barc. Restart it and retry.") }
    return matches[0]
}

let pid = processID()
let root = AXUIElementCreateApplication(pid)
AXUIElementSetMessagingTimeout(root, 2)
func get(_ node: AXUIElement, _ key: String) -> CFTypeRef? {
    var value: CFTypeRef?
    AXUIElementCopyAttributeValue(node, key as CFString, &value)
    return value
}
func string(_ node: AXUIElement, _ key: String) -> String {
    get(node, key) as? String ?? ""
}

func perform(_ node: AXUIElement, secure: Bool) -> Never {
    let result: AXError
    switch command {
    case "fill":
        guard !secure else { fail("Secure fields are excluded.") }
        guard ["AXTextField", "AXTextArea", "AXComboBox"].contains(string(node, "AXRole")) else {
            fail("Choose a text field.")
        }
        _ = AXUIElementSetAttributeValue(node, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        result = AXUIElementSetAttributeValue(node, kAXValueAttribute as CFString, args[2] as CFString)
        if result == .success {
            for _ in 0..<20 {
                Thread.sleep(forTimeInterval: 0.05)
                if get(node, "AXValue") as? String == args[2] { exit(0) }
            }
            fail("Field value could not be verified. Check a fresh snapshot.")
        }
    case "focus":
        result = AXUIElementSetAttributeValue(node, kAXFocusedAttribute as CFString, kCFBooleanTrue)
    default:
        let action = command == "raise" ? kAXRaiseAction : kAXPressAction
        result = AXUIElementPerformAction(node, action as CFString)
    }
    guard result == .success else { fail("\(command) returned AX error \(result.rawValue). Check a fresh snapshot.") }
    exit(0)
}

var remaining = 5000
var sawWebArea = false
var lines = [String]()
@MainActor func walk(_ node: AXUIElement, path: String, depth: Int) {
    guard depth < 80, remaining > 0 else { return }
    remaining -= 1
    let role = string(node, "AXRole")
    if role == "AXWebArea" { sawWebArea = true }
    let secure = string(node, "AXSubrole") == "AXSecureTextField"
    let title = string(node, "AXTitle")
    let label = title.isEmpty ? string(node, "AXDescription") : title
    let value = secure ? "" : string(node, "AXValue")
    let url = (get(node, "AXURL") as? URL)?.absoluteString ?? ""
    // Bind refs to the process, ancestry, position and accessible content.
    let identity = [path, role, label, value, url, string(node, "AXIdentifier")]
    let digest = SHA256.hash(data: try! JSONEncoder().encode(identity))
    let ref = "@" + digest.prefix(8).map { String(format: "%02x", $0) }.joined()
    if command != "snapshot", ref == args[1] { perform(node, secure: secure) }
    let controls = ["AXWindow", "AXButton", "AXLink", "AXTextField", "AXTextArea", "AXCheckBox",
                    "AXRadioButton", "AXComboBox", "AXPopUpButton", "AXSlider", "AXMenuItem", "AXRow"]
    if command == "snapshot", controls.contains(role) || (!interactive && (!label.isEmpty || !value.isEmpty || role == "AXWebArea")) {
        let text = [label, value == label ? "" : value].filter { !$0.isEmpty }.joined(separator: " ")
        let disabled = get(node, "AXEnabled") as? Bool == false ? " disabled" : ""
        lines.append("\(ref) \(role)\(disabled) \(String(text.prefix(300)).debugDescription)")
    }
    let children = get(node, "AXChildren") as? [AXUIElement] ?? []
    for (index, child) in children.enumerated() {
        if remaining == 0 { break }
        walk(child, path: "\(ref)/\(index)", depth: depth + 1)
    }
}

// First contact can enable WebKit accessibility asynchronously. Retry reads
// only, never replay a press whose outcome might be unknown.
for attempt in 0..<4 {
    remaining = 5000
    lines.removeAll()
    let windows = get(root, "AXWindows") as? [AXUIElement] ?? []
    for (index, window) in windows.enumerated() {
        walk(window, path: "\(pid)/\(index)", depth: 0)
    }
    if sawWebArea || attempt == 3 { break }
    Thread.sleep(forTimeInterval: 0.2)
}
guard command == "snapshot" else { fail("Reference unavailable. Run barc snapshot again.") }
guard !lines.isEmpty else { fail("No accessible Barc windows.") }
print(lines.joined(separator: "\n"))
if remaining == 0 { FileHandle.standardError.write(Data("Snapshot truncated at 5000 elements.\n".utf8)) }
