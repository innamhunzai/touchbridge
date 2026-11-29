// touchbridge command-line tool. The touch handling lives in Engine.swift.
//
// Build:  swiftc -O -swift-version 5 Sources/Engine/Engine.swift Sources/CLI/main.swift -o touchbridge

import AppKit
import Foundation
import IOKit.hid

let usageText = """
touchbridge \(touchbridgeVersion) — touchscreen-to-pointer bridge for macOS

Usage: touchbridge [options]

  --list              list connected HID touchscreens and exit
  --vendor HEX        vendor ID of the touch controller  (default 1fd2)
  --product HEX       product ID of the touch controller (default 6103)
  --display N         map touch to screen N (default: the screen named like the
                      monitor, e.g. "P2418HT", else the first "DELL" screen)
  --invert-scroll     flip two-finger scroll direction
  --no-seize          do not take exclusive control of the touch device
  --debug             print every touch frame
  --raw               dump HID elements, values and the first 60 raw reports
  --version           print the version and exit
  -h, --help          show this help
"""

setvbuf(stdout, nil, _IOLBF, 0)   // line-buffered, so service logs stay current

let args = CommandLine.arguments
if args.contains("-h") || args.contains("--help") { print(usageText); exit(0) }
if args.contains("--version") { print(touchbridgeVersion); exit(0) }

func argValue(_ name: String) -> String? {
    guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
    return args[i + 1]
}
func hexArg(_ name: String, default d: Int) -> Int {
    guard let s = argValue(name) else { return d }
    let t = s.lowercased().hasPrefix("0x") ? String(s.dropFirst(2)) : s
    guard let v = Int(t, radix: 16) else { print("Invalid \(name) value: \(s)"); exit(2) }
    return v
}

if args.contains("--list") {
    let found = listTouchscreens()
    if found.isEmpty { print("No HID touchscreens found. Is the monitor's USB upstream cable connected?") }
    for t in found { print(String(format: "%04x:%04x  %@", t.vendorID, t.productID, t.name)) }
    exit(0)
}

options.vendorID = hexArg("--vendor", default: 0x1fd2)
options.productID = hexArg("--product", default: 0x6103)
options.display = argValue("--display").flatMap { Int($0) }
options.invertScroll = args.contains("--invert-scroll")
options.seize = !args.contains("--no-seize")
options.debug = args.contains("--debug")
options.raw = args.contains("--raw")

// Release a held mouse button on Ctrl+C or when the service is stopped.
var signalSources: [DispatchSourceSignal] = []
for sig in [SIGINT, SIGTERM, SIGHUP] {
    signal(sig, SIG_IGN)
    let src = DispatchSource.makeSignalSource(signal: sig, queue: .main)
    src.setEventHandler {
        stopEngine()
        print("Stopped.")
        exit(0)
    }
    src.resume()
    signalSources.append(src)
}

print("touchbridge \(touchbridgeVersion), device \(String(format: "%04x:%04x", options.vendorID, options.productID))")
print("Screens:")
for (i, s) in NSScreen.screens.enumerated() {
    print("  \(i): \(s.localizedName)  \(Int(s.frame.width))x\(Int(s.frame.height))")
}
let b = targetBounds()
print("Touch maps to the screen at (\(Int(b.origin.x)), \(Int(b.origin.y))) size \(Int(b.width))x\(Int(b.height)). Use --display N to change.")

if !accessibilityGranted(prompt: true) {
    print("WARNING: Accessibility permission is missing, so clicks will not register.")
    print("         System Settings > Privacy & Security > Accessibility: enable touchbridge")
    print("         (or your terminal app when running it by hand), then restart it.")
}
if !inputMonitoringGranted() { requestInputMonitoring() }

let result = startEngine()
if result != kIOReturnSuccess {
    print(String(format: "Could not open the touch device (error 0x%08x).", UInt32(bitPattern: result)))
    print("Enable touchbridge (or your terminal app) under System Settings > Privacy & Security >")
    print("Input Monitoring, then restart it. If it still fails, try --no-seize.")
    exit(1)
}

print("Running. Touch the screen. Press Ctrl+C to stop.")
CFRunLoopRun()
