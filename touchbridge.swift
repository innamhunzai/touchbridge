// touchbridge — make USB HID touchscreen monitors work on macOS
//
// Reads a monitor's multi-touch HID reports in user space and turns them into
// mouse clicks, drags, scrolling and Mission Control shortcuts. Tested with the
// Dell P2418HT (LG Display "LGD AIT Touch Controller", 1fd2:6103).
// Not affiliated with or endorsed by Dell or LG Display.
//
// Build:  swiftc -O touchbridge.swift -o touchbridge
//
// Gestures:
//   one finger tap            left click (double tap = double click)
//   one finger hold / move    click and drag
//   two finger move           scroll
//   two finger tap            right click
//   three finger swipe        switch space / full-screen app, Mission Control, App Exposé

import AppKit
import CoreGraphics
import Foundation
import IOKit.hid

let version = "0.1.0"

let usageText = """
touchbridge \(version) — touchscreen-to-pointer bridge for macOS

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

setvbuf(stdout, nil, _IOLBF, 0)   // line-buffered, so `brew services` logs stay current

let args = CommandLine.arguments
if args.contains("-h") || args.contains("--help") { print(usageText); exit(0) }
if args.contains("--version") { print(version); exit(0) }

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

let vendorID = hexArg("--vendor", default: 0x1fd2)
let productID = hexArg("--product", default: 0x6103)
let debug = args.contains("--debug")
let raw = args.contains("--raw")
let verbose = debug || raw
let invertScroll = args.contains("--invert-scroll")
let seize = !args.contains("--no-seize")
var displayArg: Int? = argValue("--display").flatMap { Int($0) }

if args.contains("--list") {
    let m = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
    IOHIDManagerSetDeviceMatching(m, [kIOHIDDeviceUsagePageKey: 0x0D, kIOHIDDeviceUsageKey: 0x04] as CFDictionary)
    let devices = IOHIDManagerCopyDevices(m) as? Set<IOHIDDevice> ?? []
    if devices.isEmpty { print("No HID touchscreens found. Is the monitor's USB upstream cable connected?") }
    for d in devices {
        func prop(_ k: String) -> Any? { IOHIDDeviceGetProperty(d, k as CFString) }
        let v = (prop(kIOHIDVendorIDKey) as? Int) ?? 0, p = (prop(kIOHIDProductIDKey) as? Int) ?? 0
        print(String(format: "%04x:%04x  %@", v, p, (prop(kIOHIDProductKey) as? String) ?? "unknown"))
    }
    exit(0)
}

// ---------------------------------------------------------------- display

func targetBounds() -> CGRect {
    let screens = NSScreen.screens
    var chosen: NSScreen? = nil
    if let d = displayArg, d >= 0, d < screens.count {
        chosen = screens[d]
    } else {
        chosen = screens.first { $0.localizedName.uppercased().contains("P2418HT") }
            ?? screens.first { $0.localizedName.uppercased().contains("DELL") }
    }
    if let s = chosen,
       let num = s.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber {
        return CGDisplayBounds(CGDirectDisplayID(num.uint32Value))
    }
    return CGDisplayBounds(CGMainDisplayID())
}

// ---------------------------------------------------------------- touch state

final class Slot {
    var tip = false
    var id = 0
    var x = 0.0   // normalised 0...1
    var y = 0.0
}

var slots: [UInt32: Slot] = [:]   // keyed by the finger collection's cookie
var processScheduled = false

// ---------------------------------------------------------------- event posting

let eventSource = CGEventSource(stateID: .hidSystemState)
var clickCount: Int64 = 1
var lastDownTime = 0.0
var lastDownPoint = CGPoint.zero
var scrollAccX = 0.0
var scrollAccY = 0.0

func now() -> Double { ProcessInfo.processInfo.systemUptime }

func dist(_ a: CGPoint, _ b: CGPoint) -> Double {
    Double(hypot(a.x - b.x, a.y - b.y))
}

func postMouse(_ type: CGEventType, _ p: CGPoint, button: CGMouseButton = .left, clicks: Int64 = 1) {
    guard let e = CGEvent(mouseEventSource: eventSource, mouseType: type,
                          mouseCursorPosition: p, mouseButton: button) else { return }
    e.setIntegerValueField(.mouseEventClickState, value: clicks)
    e.post(tap: .cghidEventTap)
}

func leftDown(_ p: CGPoint) {
    let t = now()
    if t - lastDownTime < 0.45 && dist(p, lastDownPoint) < 40 { clickCount += 1 } else { clickCount = 1 }
    lastDownTime = t
    lastDownPoint = p
    postMouse(.leftMouseDown, p, clicks: clickCount)
}

func postScroll(dx: Double, dy: Double) {
    let sign = invertScroll ? -1.0 : 1.0
    scrollAccX += dx * sign
    scrollAccY += dy * sign
    let ix = Int32(scrollAccX.rounded(.towardZero))
    let iy = Int32(scrollAccY.rounded(.towardZero))
    if ix == 0 && iy == 0 { return }
    scrollAccX -= Double(ix)
    scrollAccY -= Double(iy)
    CGEvent(scrollWheelEvent2Source: eventSource, units: .pixel, wheelCount: 2,
            wheel1: iy, wheel2: ix, wheel3: 0)?.post(tap: .cghidEventTap)
}

// ---------------------------------------------------------------- gesture state machine

enum Mode { case idle, pending, dragging, scrolling, swiping, ignore }

var mode = Mode.idle
var bounds = CGRect.zero
var primaryID = 0
var startPoint = CGPoint.zero
var lastPoint = CGPoint.zero
var generation = 0            // invalidates stale hold timers
var scrollStartTime = 0.0
var scrollStartCentroid = CGPoint.zero
var scrollLastCentroid: CGPoint? = nil
var scrollLastCount = 0
var scrollTravel = 0.0

let moveThreshold = 8.0       // px before a touch becomes a drag
let holdDelay = 0.12          // s before a still touch presses the button
let tapMaxTime = 0.35         // s, two-finger tap
let tapMaxTravel = 12.0       // px, two-finger tap
let swipeThreshold = 120.0    // px of three-finger travel before a swipe fires

// Three-finger swipes cannot be injected as real trackpad gestures (no public
// API), so they send the Mission Control keyboard shortcuts instead:
//   swipe left/right -> Ctrl+Right/Left (next/previous space or full-screen app)
//   swipe up         -> Ctrl+Up   (Mission Control)
//   swipe down       -> Ctrl+Down (App Exposé)
var swipeDX = 0.0
var swipeDY = 0.0
var swipeFired = false

func postKey(_ code: CGKeyCode, flags: CGEventFlags) {
    for down in [true, false] {
        guard let e = CGEvent(keyboardEventSource: eventSource, virtualKey: code, keyDown: down) else { continue }
        e.flags = flags
        e.post(tap: .cghidEventTap)
    }
}

func beginSwipe(_ pts: [CGPoint]) {
    generation += 1
    mode = .swiping
    swipeDX = 0
    swipeDY = 0
    swipeFired = false
    scrollLastCentroid = centroid(pts)
    scrollLastCount = pts.count
}

func updateSwipe(_ pts: [CGPoint]) {
    let c = centroid(pts)
    if let last = scrollLastCentroid, pts.count == scrollLastCount {
        swipeDX += Double(c.x - last.x)
        swipeDY += Double(c.y - last.y)
    }
    scrollLastCentroid = c
    scrollLastCount = pts.count
    if swipeFired { return }
    let ax = abs(swipeDX), ay = abs(swipeDY)
    guard max(ax, ay) > swipeThreshold else { return }
    swipeFired = true
    let flags: CGEventFlags = [.maskControl, .maskSecondaryFn, .maskNumericPad]
    let key: CGKeyCode
    if ax > ay {
        key = swipeDX < 0 ? 124 : 123   // fingers left -> space to the right
    } else {
        key = swipeDY < 0 ? 126 : 125   // fingers up -> Mission Control
    }
    if debug { print("three-finger swipe dx=\(Int(swipeDX)) dy=\(Int(swipeDY)) key=\(key)") }
    postKey(key, flags: flags)
}

func toScreen(_ s: Slot) -> CGPoint {
    let x = bounds.origin.x + CGFloat(min(max(s.x, 0), 1)) * (bounds.width - 1)
    let y = bounds.origin.y + CGFloat(min(max(s.y, 0), 1)) * (bounds.height - 1)
    return CGPoint(x: x, y: y)
}

func centroid(_ pts: [CGPoint]) -> CGPoint {
    var x: CGFloat = 0, y: CGFloat = 0
    for p in pts { x += p.x; y += p.y }
    return CGPoint(x: x / CGFloat(pts.count), y: y / CGFloat(pts.count))
}

func beginScroll(_ pts: [CGPoint]) {
    generation += 1
    mode = .scrolling
    let c = centroid(pts)
    scrollStartTime = now()
    scrollStartCentroid = c
    scrollLastCentroid = c
    scrollLastCount = pts.count
    scrollTravel = 0
    scrollAccX = 0
    scrollAccY = 0
    postMouse(.mouseMoved, c)   // scroll goes to whatever is under the fingers
}

func process() {
    let active = slots.values.filter { $0.tip }.sorted { $0.id < $1.id }
    if mode == .idle && !active.isEmpty { bounds = targetBounds() }
    let pts = active.map(toScreen)
    let n = pts.count

    if debug {
        let desc = zip(active, pts).map { "#\($0.id)(\(Int($1.x)),\(Int($1.y)))" }.joined(separator: " ")
        print("touches=\(n) \(desc) mode=\(mode)")
    }

    switch mode {
    case .idle:
        if n == 1 {
            primaryID = active[0].id
            startPoint = pts[0]
            lastPoint = pts[0]
            postMouse(.mouseMoved, pts[0])
            mode = .pending
            generation += 1
            let g = generation
            DispatchQueue.main.asyncAfter(deadline: .now() + holdDelay) {
                if mode == .pending && generation == g {
                    leftDown(startPoint)
                    mode = .dragging
                }
            }
        } else if n >= 3 {
            beginSwipe(pts)
        } else if n >= 2 {
            beginScroll(pts)
        }

    case .pending:
        if n == 0 {
            generation += 1
            leftDown(lastPoint)
            postMouse(.leftMouseUp, lastPoint, clicks: clickCount)
            mode = .idle
        } else if n >= 3 {
            beginSwipe(pts)
        } else if n >= 2 {
            beginScroll(pts)
        } else {
            lastPoint = pts[0]
            if dist(lastPoint, startPoint) > moveThreshold {
                generation += 1
                leftDown(startPoint)
                postMouse(.leftMouseDragged, lastPoint, clicks: clickCount)
                mode = .dragging
            }
        }

    case .dragging:
        if let i = active.firstIndex(where: { $0.id == primaryID }) {
            lastPoint = pts[i]
            postMouse(.leftMouseDragged, lastPoint, clicks: clickCount)
        } else {
            postMouse(.leftMouseUp, lastPoint, clicks: clickCount)
            mode = n == 0 ? .idle : .ignore
        }

    case .scrolling:
        if n == 0 {
            if now() - scrollStartTime < tapMaxTime && scrollTravel < tapMaxTravel {
                postMouse(.rightMouseDown, scrollStartCentroid, button: .right)
                postMouse(.rightMouseUp, scrollStartCentroid, button: .right)
            }
            mode = .idle
        } else if n >= 3 {
            beginSwipe(pts)          // a third finger landed: it's a swipe, not a scroll
        } else if n >= 2 {
            let c = centroid(pts)
            if let last = scrollLastCentroid, n == scrollLastCount {
                let dx = Double(c.x - last.x), dy = Double(c.y - last.y)
                scrollTravel += abs(dx) + abs(dy)
                postScroll(dx: dx, dy: dy)
            }
            scrollLastCentroid = c
            scrollLastCount = n
        } else {
            scrollLastCentroid = nil   // one finger left: wait for all to lift
        }

    case .swiping:
        if n == 0 {
            mode = .idle
        } else if n >= 3 {
            updateSwipe(pts)
        } else {
            scrollLastCentroid = nil   // fingers lifting: wait for all to lift
        }

    case .ignore:
        if n == 0 { mode = .idle }
    }
}

// ---------------------------------------------------------------- HID input

let valueCallback: IOHIDValueCallback = { _, _, _, value in
    let el = IOHIDValueGetElement(value)
    guard let parent = IOHIDElementGetParent(el) else { return }
    let page = IOHIDElementGetUsagePage(el)
    let usage = IOHIDElementGetUsage(el)
    let v = IOHIDValueGetIntegerValue(value)
    if raw {
        print(String(format: "value parent=%u page=0x%02x usage=0x%02x v=%ld",
                     IOHIDElementGetCookie(parent), page, usage, v))
    }

    let isTip = page == 0x0D && usage == 0x42
    let isID = page == 0x0D && usage == 0x51
    let isX = page == 0x01 && usage == 0x30
    let isY = page == 0x01 && usage == 0x31
    guard isTip || isID || isX || isY else { return }

    let key = IOHIDElementGetCookie(parent)
    let slot: Slot
    if let s = slots[key] { slot = s } else { slot = Slot(); slots[key] = slot }

    if isTip {
        slot.tip = v != 0
    } else if isID {
        slot.id = v
    } else {
        let lo = IOHIDElementGetLogicalMin(el), hi = IOHIDElementGetLogicalMax(el)
        let norm = hi > lo ? Double(v - lo) / Double(hi - lo) : 0
        if isX { slot.x = norm } else { slot.y = norm }
    }

    if !processScheduled {
        processScheduled = true
        DispatchQueue.main.async {
            processScheduled = false
            process()
        }
    }
}

func hex(_ buf: [UInt8], _ n: Int) -> String {
    buf.prefix(n).map { String(format: "%02x", $0) }.joined(separator: " ")
}

func log(_ msg: String) { if verbose { print(msg) } }

// Read a feature report. Returns the bytes (including the report ID) or nil.
func getFeature(_ device: IOHIDDevice, id: UInt32, size: Int) -> [UInt8]? {
    var buf = [UInt8](repeating: 0, count: size)
    buf[0] = UInt8(truncatingIfNeeded: id)
    var len = CFIndex(size)
    let r = IOHIDDeviceGetReport(device, kIOHIDReportTypeFeature, CFIndex(id), &buf, &len)
    if r != kIOReturnSuccess {
        log(String(format: "  Get feature report %u failed (0x%08x)", id, UInt32(bitPattern: r)))
        return nil
    }
    return Array(buf.prefix(len))
}

func featureElement(_ device: IOHIDDevice, page: Int, usage: Int) -> IOHIDElement? {
    let match = [kIOHIDElementUsagePageKey: page, kIOHIDElementUsageKey: usage] as CFDictionary
    let els = IOHIDDeviceCopyMatchingElements(device, match, IOOptionBits(kIOHIDOptionsTypeNone)) as? [IOHIDElement] ?? []
    return els.first { IOHIDElementGetType($0) == kIOHIDElementTypeFeature }
}

// Many touch controllers send nothing until the host switches them to
// multi-input mode, as Windows does on enumeration: read Contact Count Maximum
// and the certification blob, then write Device Mode = 2. Report IDs are taken
// from the device's own descriptor (on the P2418HT: 8, 68 and 7).
func setMultiTouchMode(_ device: IOHIDDevice) {
    if let el = featureElement(device, page: 0x0D, usage: 0x55),
       let r = getFeature(device, id: IOHIDElementGetReportID(el), size: 2) {
        log("  Contact count maximum report: \(hex(r, r.count))")
    }
    if let el = featureElement(device, page: 0xFF00, usage: 0xC5),
       let r = getFeature(device, id: IOHIDElementGetReportID(el), size: 257) {
        log("  Certification blob: \(r.count) bytes, starts \(hex(r, 8))")
    }

    guard let modeEl = featureElement(device, page: 0x0D, usage: 0x52) else {
        log("  No Device Mode feature; leaving the device as it is.")
        return
    }
    let rid = IOHIDElementGetReportID(modeEl)
    // Standard layout: [report ID, Device Mode, Device Identifier]
    var report: [UInt8] = [UInt8(truncatingIfNeeded: rid), 0x02, 0x00]
    let r = IOHIDDeviceSetReport(device, kIOHIDReportTypeFeature, CFIndex(rid), &report, report.count)
    if r == kIOReturnSuccess {
        print("Switched the touch controller to multi-touch mode.")
        return
    }
    log(String(format: "  SetReport failed (0x%08x), trying SetValue", UInt32(bitPattern: r)))
    let v = IOHIDValueCreateWithIntegerValue(kCFAllocatorDefault, modeEl, mach_absolute_time(), 2)
    let r2 = IOHIDDeviceSetValue(device, modeEl, v)
    if r2 == kIOReturnSuccess {
        print("Switched the touch controller to multi-touch mode.")
    } else {
        print(String(format: "WARNING: could not switch the touch controller to multi-touch mode (0x%08x).", UInt32(bitPattern: r2)))
    }
}

let matchedCallback: IOHIDDeviceCallback = { _, _, _, device in
    print("Touch controller connected.")
    setMultiTouchMode(device)
    guard raw else { return }
    let elements = IOHIDDeviceCopyMatchingElements(device, nil, IOOptionBits(kIOHIDOptionsTypeNone)) as? [IOHIDElement] ?? []
    print("Elements: \(elements.count)")
    for el in elements {
        let parentCookie = IOHIDElementGetParent(el).map { IOHIDElementGetCookie($0) } ?? 0
        print(String(format: "  el cookie=%u parent=%u type=%u report=%u page=0x%02x usage=0x%02x min=%ld max=%ld",
                     IOHIDElementGetCookie(el), parentCookie, IOHIDElementGetType(el).rawValue,
                     IOHIDElementGetReportID(el), IOHIDElementGetUsagePage(el), IOHIDElementGetUsage(el),
                     IOHIDElementGetLogicalMin(el), IOHIDElementGetLogicalMax(el)))
    }
}

var rawReportCount = 0
let reportCallback: IOHIDReportCallback = { _, _, _, _, reportID, report, length in
    guard raw else { return }
    rawReportCount += 1
    if rawReportCount > 60 { return }   // enough to see the pattern
    let bytes = UnsafeBufferPointer(start: report, count: length).map { String(format: "%02x", $0) }.joined(separator: " ")
    print("report id=\(reportID) len=\(length): \(bytes)")
}

let removedCallback: IOHIDDeviceCallback = { _, _, _, _ in
    print("Touch controller disconnected.")
    slots.removeAll()
    if mode == .dragging { postMouse(.leftMouseUp, lastPoint, clicks: clickCount) }
    mode = .idle
}

// ---------------------------------------------------------------- shutdown

// Release a held mouse button on Ctrl+C or `brew services stop`.
var signalSources: [DispatchSourceSignal] = []
for sig in [SIGINT, SIGTERM, SIGHUP] {
    signal(sig, SIG_IGN)
    let src = DispatchSource.makeSignalSource(signal: sig, queue: .main)
    src.setEventHandler {
        if mode == .dragging { postMouse(.leftMouseUp, lastPoint, clicks: clickCount) }
        print("Stopped.")
        exit(0)
    }
    src.resume()
    signalSources.append(src)
}

// ---------------------------------------------------------------- start-up

print("touchbridge \(version), device \(String(format: "%04x:%04x", vendorID, productID))")

print("Screens:")
for (i, s) in NSScreen.screens.enumerated() {
    print("  \(i): \(s.localizedName)  \(Int(s.frame.width))x\(Int(s.frame.height))")
}
let b = targetBounds()
print("Touch maps to the screen at (\(Int(b.origin.x)), \(Int(b.origin.y))) size \(Int(b.width))x\(Int(b.height)). Use --display N to change.")

let axOptions = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
if !AXIsProcessTrustedWithOptions(axOptions) {
    print("WARNING: Accessibility permission is missing, so clicks will not register.")
    print("         System Settings > Privacy & Security > Accessibility: enable touchbridge")
    print("         (or your terminal app when running it by hand), then restart it.")
}

if IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) != kIOHIDAccessTypeGranted {
    _ = IOHIDRequestAccess(kIOHIDRequestTypeListenEvent)
}

let manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
let matching: [String: Any] = [
    kIOHIDVendorIDKey: vendorID,
    kIOHIDProductIDKey: productID,
    kIOHIDDeviceUsagePageKey: 0x0D,   // digitizer
    kIOHIDDeviceUsageKey: 0x04,       // touch screen
]
IOHIDManagerSetDeviceMatching(manager, matching as CFDictionary)
IOHIDManagerRegisterDeviceMatchingCallback(manager, matchedCallback, nil)
IOHIDManagerRegisterDeviceRemovalCallback(manager, removedCallback, nil)
IOHIDManagerRegisterInputValueCallback(manager, valueCallback, nil)
IOHIDManagerRegisterInputReportCallback(manager, reportCallback, nil)
IOHIDManagerScheduleWithRunLoop(manager, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)

let openOptions = seize ? IOOptionBits(kIOHIDOptionsTypeSeizeDevice) : IOOptionBits(kIOHIDOptionsTypeNone)
let result = IOHIDManagerOpen(manager, openOptions)
if result != kIOReturnSuccess {
    print(String(format: "Could not open the touch device (error 0x%08x).", UInt32(bitPattern: result)))
    print("Enable touchbridge (or your terminal app) under System Settings > Privacy & Security >")
    print("Input Monitoring, then restart it. If it still fails, try --no-seize.")
    exit(1)
}

print("Running. Touch the screen. Press Ctrl+C to stop.")
CFRunLoopRun()
