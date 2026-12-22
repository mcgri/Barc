#!/bin/bash
# Run against an installed, running build with a loaded page. Never dump page content.
set -euo pipefail
app="${1:-/Applications/Barc.app}"
codesign --verify --strict --deep "$app"
# Check normal app discovery independently of the CLI's older-build fallback.
swift - "$app" <<'SWIFT'
import Cocoa
let apps = NSRunningApplication.runningApplications(withBundleIdentifier: "io.github.mcgri.Barc")
guard apps.count == 1, let app = apps.first, app.processIdentifier > 0,
      app.bundleURL?.resolvingSymlinksInPath().path == URL(fileURLWithPath: CommandLine.arguments[1]).resolvingSymlinksInPath().path
else { print("Expected one running Barc at this path with a valid process ID."); exit(1) }
guard AXIsProcessTrusted() else { print("Calling app needs Accessibility access."); exit(1) }
let root = AXUIElementCreateApplication(app.processIdentifier)
var windows: CFTypeRef?
guard AXUIElementCopyAttributeValue(root, kAXWindowsAttribute as CFString, &windows) == .success,
      let list = windows as? [AXUIElement], !list.isEmpty
else { print("No accessible windows."); exit(1) }
print("Barc PID \(app.processIdentifier), \(list.count) accessible window(s)")
SWIFT
"$app/Contents/Resources/barc-cli" snapshot | awk '
    $2 == "AXButton" {buttons++}
    $2 == "AXWebArea" {pages++}
    END {printf "%d buttons, %d web areas\n", buttons, pages; exit !(buttons && pages)}'
