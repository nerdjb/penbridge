// penbridge.swift — user-space bridge from the Wacom I2C HID digitizer (056A:5215 / 056A:5214)
// to macOS tablet-pointer NSEvents, without SIP or DriverKit entitlements.
//
// It reads the HID "Pen" report (Report ID 6, 18 bytes) through IOHIDManager and posts
// CGEvent mouse events whose subtype is "tabletPoint", carrying real pressure and tilt.
// Qt/Krita, AppKit drawing apps and OneNote/GoodNotes read those as pen input.
//
// Build:  swiftc -O -swift-version 5 penbridge.swift -o penbridge
//
// Usage:
//   ./penbridge --probe                       print decoded pen reports (no events posted)
//   ./penbridge                               bridge mode (needs Accessibility permission)
//   ./penbridge --seize                       bridge mode, open the device exclusively (avoid double input; test!)
//   ./penbridge --invert-y --invert-x         fix orientation if needed
//   ./penbridge --vid 0x056A --pid 0x5215 --report 6 --maxx 30931 --maxy 17399 --maxpressure 4095
//
// Options:
//   --probe            decode and print reports only
//   --probe-all        with --probe, also hex-dump every other report ID (touch etc.)
//   --seize            open the HID device with kIOHIDOptionsTypeSeizeDevice
//   --no-proximity     do not post tabletProximity events
//   --swap-xy          swap X and Y (tablet rotated)
//   --invert-x / --invert-y
//   --verbose          log each posted event
//   --vid N --pid N --report N --maxx N --maxy N --maxpressure N
//   --cg-device-id N   tabletEventDeviceID / proximity device ID (default 0x52140001)

import Foundation
import IOKit.hid
import CoreGraphics
import ApplicationServices

// ---------------------------------------------------------------------------
// Configuration (top-level globals so the C callbacks can read them)
// ---------------------------------------------------------------------------

func parseInt(_ s: String) -> Int? {
    if s.hasPrefix("0x") || s.hasPrefix("0X") { return Int(s.dropFirst(2), radix: 16) }
    return Int(s)
}

struct Config {
    var vid = 0x056A
    var pid = 0x5215
    var reportID = 6
    var maxX = 30931
    var maxY = 17399
    var maxPressure = 4095
    var cgDeviceID = 0x5214_0001
    var probe = false
    var probeAll = false
    var seize = false
    var proximity = true
    var swapXY = false
    var invertX = false
    var invertY = false
    var verbose = false
    var selftest = false
}

let cfg: Config = {
    var c = Config()
    var a = CommandLine.arguments.dropFirst().makeIterator()
    while let arg = a.next() {
        switch arg {
        case "--vid": if let v = a.next().flatMap(parseInt) { c.vid = v }
        case "--pid": if let v = a.next().flatMap(parseInt) { c.pid = v }
        case "--report": if let v = a.next().flatMap(parseInt) { c.reportID = v }
        case "--maxx": if let v = a.next().flatMap(parseInt) { c.maxX = v }
        case "--maxy": if let v = a.next().flatMap(parseInt) { c.maxY = v }
        case "--maxpressure": if let v = a.next().flatMap(parseInt) { c.maxPressure = v }
        case "--cg-device-id": if let v = a.next().flatMap(parseInt) { c.cgDeviceID = v }
        case "--probe": c.probe = true
        case "--probe-all": c.probe = true; c.probeAll = true
        case "--seize": c.seize = true
        case "--no-proximity": c.proximity = false
        case "--swap-xy": c.swapXY = true
        case "--invert-x": c.invertX = true
        case "--invert-y": c.invertY = true
        case "--verbose": c.verbose = true
        case "--selftest": c.selftest = true
        case "--help", "-h":
            print("""
            penbridge — Wacom 056A:5215/056A:5214 I2C pen -> macOS tablet events

              --probe                 decode and print reports, post nothing
              --probe-all             also hex-dump every other report ID
              --seize                 open the device exclusively (kIOHIDOptionsTypeSeizeDevice)
              --no-proximity          do not post tabletProximity events
              --swap-xy --invert-x --invert-y   orientation corrections
              --verbose               log posted events
              --selftest              post a synthetic pen stroke (no HID access needed)
              --vid N --pid N --report N --maxx N --maxy N --maxpressure N --cg-device-id N
            """)
            exit(0)
        default:
            fputs("penbridge: unknown argument \(arg) (try --help)\n", stderr); exit(2)
        }
    }
    return c
}()

// ---------------------------------------------------------------------------
// Event synthesis
// ---------------------------------------------------------------------------

let eventSource = CGEventSource(stateID: .hidSystemState)
let mainBounds = CGDisplayBounds(CGMainDisplayID())

func clamp01(_ v: Double) -> Double { return min(1.0, max(0.0, v)) }

func screenPoint(xRaw: Int, yRaw: Int) -> CGPoint {
    var nx = Double(xRaw) / Double(max(1, cfg.maxX))
    var ny = Double(yRaw) / Double(max(1, cfg.maxY))
    if cfg.swapXY { let t = nx; nx = ny; ny = t }
    if cfg.invertX { nx = 1.0 - nx }
    if cfg.invertY { ny = 1.0 - ny }
    nx = clamp01(nx); ny = clamp01(ny)
    return CGPoint(x: mainBounds.minX + nx * mainBounds.width,
                   y: mainBounds.minY + ny * mainBounds.height)
}

func postProximity(entering: Bool, eraser: Bool, at p: CGPoint) {
    guard let ev = CGEvent(source: eventSource) else { return }
    ev.type = .tabletProximity
    ev.location = p
    ev.setIntegerValueField(.tabletProximityEventVendorID, value: Int64(cfg.vid))
    ev.setIntegerValueField(.tabletProximityEventTabletID, value: Int64(cfg.pid))
    ev.setIntegerValueField(.tabletProximityEventPointerID, value: 0x0002)       // pen tip
    ev.setIntegerValueField(.tabletProximityEventDeviceID, value: Int64(cfg.cgDeviceID))
    ev.setIntegerValueField(.tabletProximityEventSystemTabletID, value: 0)
    ev.setIntegerValueField(.tabletProximityEventVendorPointerType, value: 0x0802) // grip-pen style
    ev.setIntegerValueField(.tabletProximityEventCapabilityMask, value: 0x05C7)
    ev.setIntegerValueField(.tabletProximityEventPointerType, value: eraser ? 3 : 1) // 1 pen, 3 eraser
    ev.setIntegerValueField(.tabletProximityEventEnterProximity, value: entering ? 1 : 0)
    ev.flags = .maskNonCoalesced
    ev.post(tap: .cghidEventTap)
    if cfg.verbose { print("proximity \(entering ? "enter" : "leave") eraser=\(eraser)") }
}

/// A mouse event carrying tablet info: subtype = tabletPoint + pressure + tilt.
func postTabletMouse(type: CGEventType, button: CGMouseButton, at p: CGPoint,
                     pressure: Double, tiltX: Double, tiltY: Double,
                     rawX: Int, rawY: Int, buttonsMask: Int) {
    guard let ev = CGEvent(mouseEventSource: eventSource, mouseType: type,
                           mouseCursorPosition: p, mouseButton: button) else { return }
    ev.setIntegerValueField(.mouseEventDeltaX, value: 0)
    ev.setIntegerValueField(.mouseEventDeltaY, value: 0)
    ev.setIntegerValueField(.mouseEventSubtype, value: Int64(CGEventMouseSubtype.tabletPoint.rawValue))
    ev.setIntegerValueField(.tabletEventDeviceID, value: Int64(cfg.cgDeviceID))
    ev.setIntegerValueField(.tabletEventPointButtons, value: Int64(buttonsMask))
    ev.setIntegerValueField(.tabletEventPointX, value: Int64(rawX))
    ev.setIntegerValueField(.tabletEventPointY, value: Int64(rawY))
    ev.setIntegerValueField(.tabletEventPointZ, value: 0)
    ev.setDoubleValueField(.mouseEventPressure, value: pressure)
    ev.setDoubleValueField(.tabletEventPointPressure, value: pressure) // 0.0 ... 1.0
    ev.setDoubleValueField(.tabletEventTiltX, value: tiltX)             // -1.0 ... 1.0
    ev.setDoubleValueField(.tabletEventTiltY, value: tiltY)
    ev.setDoubleValueField(.tabletEventRotation, value: 0)
    ev.setDoubleValueField(.tabletEventTangentialPressure, value: 0)
    if type == .leftMouseDown || type == .leftMouseUp || type == .rightMouseDown || type == .rightMouseUp {
        ev.setIntegerValueField(.mouseEventClickState, value: 1)
    }
    ev.flags = .maskNonCoalesced
    ev.post(tap: .cghidEventTap)
    if cfg.verbose {
        print(String(format: "  post %@ btn=%d (%.1f,%.1f) pressure=%.4f tilt=(%.2f,%.2f) raw=(%d,%d) buttons=0x%x",
                     typeName(type), button.rawValue, p.x, p.y, pressure, tiltX, tiltY, rawX, rawY, buttonsMask))
    }
}

// Human readable CGEventType for logging
func typeName(_ t: CGEventType) -> String {
    switch t {
    case .leftMouseDown: return "leftMouseDown"
    case .leftMouseUp: return "leftMouseUp"
    case .leftMouseDragged: return "leftMouseDragged"
    case .rightMouseDown: return "rightMouseDown"
    case .rightMouseUp: return "rightMouseUp"
    case .rightMouseDragged: return "rightMouseDragged"
    case .mouseMoved: return "mouseMoved"
    case .tabletPointer: return "tabletPointer"
    case .tabletProximity: return "tabletProximity"
    case .null: return "null"
    default: return "type(\(t.rawValue))"
    }
}

// ---------------------------------------------------------------------------
// Pen state machine
// ---------------------------------------------------------------------------

final class PenState {
    var prevInRange = false
    var tipDown = false
    var sideDown = false        // barrel switch or eraser (right button)
    var eraserActive = false
    var lastPoint = CGPoint.zero

    func handle(report: [UInt8], base: Int) {
        // Payload layout of the Wacom 056A:5214 / 056A:5229 pen report (after the report ID):
        //   +0  buttons: bit0 Tip Switch, bit1 Barrel Switch, bit2 Eraser, bit3 Invert,
        //                bit4 Secondary Barrel Switch, bit5 In Range, bits6-7 padding
        //   +1  X uint16 LE           +3  Y uint16 LE
        //   +5  Tip Pressure uint16 LE
        //   +7  vendor (uint16)       +9  Transducer Serial Number (uint32)
        //   +13 vendor (uint8)        +14 Battery Strength (uint8)
        //   +15 X Tilt int8 (deg)     +16 Y Tilt int8 (deg)
        guard base + 17 <= report.count else { return }
        let buttons = report[base]
        let tipBit = (buttons & 0x01) != 0
        let barrelBit = (buttons & 0x02) != 0
        let eraserBit = (buttons & 0x04) != 0
        let invertBit = (buttons & 0x08) != 0
        let secondBarrelBit = (buttons & 0x10) != 0
        let inRangeBit = (buttons & 0x20) != 0

        let xRaw = Int(report[base + 1]) | (Int(report[base + 2]) << 8)
        let yRaw = Int(report[base + 3]) | (Int(report[base + 4]) << 8)
        let pRaw = Int(report[base + 5]) | (Int(report[base + 6]) << 8)
        let tiltX = Double(Int8(bitPattern: report[base + 15])) / 90.0
        let tiltY = Double(Int8(bitPattern: report[base + 16])) / 90.0

        let eraser = eraserBit || invertBit
        let side = barrelBit || eraserBit || secondBarrelBit
        let pressure = clamp01(Double(pRaw) / Double(max(1, cfg.maxPressure)))
        let p = screenPoint(xRaw: xRaw, yRaw: yRaw)
        self.lastPoint = p

        if !inRangeBit {
            // Leaving proximity: release anything held, then leave proximity.
            if tipDown {
                postTabletMouse(type: .leftMouseUp, button: .left, at: p, pressure: 0, tiltX: tiltX, tiltY: tiltY,
                                rawX: xRaw, rawY: yRaw, buttonsMask: 0)
                tipDown = false
            }
            if sideDown {
                postTabletMouse(type: .rightMouseUp, button: .right, at: p, pressure: 0, tiltX: tiltX, tiltY: tiltY,
                                rawX: xRaw, rawY: yRaw, buttonsMask: 0)
                sideDown = false
            }
            if prevInRange && cfg.proximity {
                postProximity(entering: false, eraser: eraserActive, at: p)
            }
            prevInRange = false
            return
        }

        if !prevInRange {
            prevInRange = true
            if cfg.proximity { postProximity(entering: true, eraser: eraser, at: p) }
        }

        var buttonsMask = 0
        if tipBit { buttonsMask |= 0x01 }       // NSEventButtonMaskPenTip
        if secondBarrelBit { buttonsMask |= 0x02 } // NSEventButtonMaskPenLowerSide
        if barrelBit { buttonsMask |= 0x02 }
        let livePressure = tipBit ? pressure : 0
        let liveTiltX = tiltX
        let liveTiltY = tiltY

        // Tip (left button)
        if tipBit && !tipDown {
            tipDown = true
            postTabletMouse(type: .leftMouseDown, button: .left, at: p, pressure: livePressure,
                            tiltX: liveTiltX, tiltY: liveTiltY, rawX: xRaw, rawY: yRaw, buttonsMask: buttonsMask)
        } else if tipBit && tipDown {
            postTabletMouse(type: .leftMouseDragged, button: .left, at: p, pressure: livePressure,
                            tiltX: liveTiltX, tiltY: liveTiltY, rawX: xRaw, rawY: yRaw, buttonsMask: buttonsMask)
        } else if !tipBit && tipDown {
            tipDown = false
            postTabletMouse(type: .leftMouseUp, button: .left, at: p, pressure: 0,
                            tiltX: liveTiltX, tiltY: liveTiltY, rawX: xRaw, rawY: yRaw, buttonsMask: buttonsMask)
        } else {
            // hover (in range, tip up)
            postTabletMouse(type: .mouseMoved, button: .left, at: p, pressure: 0,
                            tiltX: liveTiltX, tiltY: liveTiltY, rawX: xRaw, rawY: yRaw, buttonsMask: buttonsMask)
        }

        // Side button / eraser (right button)
        if side && !sideDown {
            sideDown = true
            eraserActive = eraser
            postTabletMouse(type: .rightMouseDown, button: .right, at: p, pressure: livePressure,
                            tiltX: liveTiltX, tiltY: liveTiltY, rawX: xRaw, rawY: yRaw, buttonsMask: buttonsMask)
        } else if side && sideDown {
            postTabletMouse(type: .rightMouseDragged, button: .right, at: p, pressure: livePressure,
                            tiltX: liveTiltX, tiltY: liveTiltY, rawX: xRaw, rawY: yRaw, buttonsMask: buttonsMask)
        } else if !side && sideDown {
            sideDown = false
            postTabletMouse(type: .rightMouseUp, button: .right, at: p, pressure: 0,
                            tiltX: liveTiltX, tiltY: liveTiltY, rawX: xRaw, rawY: yRaw, buttonsMask: buttonsMask)
            eraserActive = false
        }
    }

    func releaseAll() {
        if tipDown {
            postTabletMouse(type: .leftMouseUp, button: .left, at: lastPoint, pressure: 0, tiltX: 0, tiltY: 0,
                            rawX: 0, rawY: 0, buttonsMask: 0)
            tipDown = false
        }
        if sideDown {
            postTabletMouse(type: .rightMouseUp, button: .right, at: lastPoint, pressure: 0, tiltX: 0, tiltY: 0,
                            rawX: 0, rawY: 0, buttonsMask: 0)
            sideDown = false
        }
        if prevInRange && cfg.proximity {
            postProximity(entering: false, eraser: eraserActive, at: lastPoint)
        }
        prevInRange = false
    }
}

let penState = PenState()

// ---------------------------------------------------------------------------
// HID plumbing
// ---------------------------------------------------------------------------

final class DeviceSession {
    let device: IOHIDDevice
    let reportBuffer: UnsafeMutablePointer<UInt8>
    let reportBufferSize: Int
    init(device: IOHIDDevice) {
        self.device = device
        let declared = (IOHIDDeviceGetProperty(device, kIOHIDMaxInputReportSizeKey as CFString) as? NSNumber)?.intValue ?? 64
        self.reportBufferSize = max(64, declared)
        self.reportBuffer = UnsafeMutablePointer<UInt8>.allocate(capacity: reportBufferSize)
        self.reportBuffer.initialize(repeating: 0, count: reportBufferSize)
    }
    deinit { reportBuffer.deallocate() }
}

var sessions: [DeviceSession] = []
var lastReportBytes: [UInt8] = []
var lastReportTime = Date.distantPast

func hexString(_ bytes: [UInt8]) -> String {
    return bytes.map { String(format: "%02X", $0) }.joined(separator: " ")
}

let reportCallback: IOHIDReportCallback = { context, result, sender, reportType, reportID, report, reportLength in
    guard result == kIOReturnSuccess, reportType == kIOHIDReportTypeInput else { return }
    let count = Int(reportLength)
    guard count > 0 else { return }
    let bytes = Array(UnsafeBufferPointer(start: report, count: count))
    // IOHIDManager may expose the same physical digitizer through more than one service
    // (the IOHIDDevice and its IOHIDInterface children). Drop byte-identical copies that
    // arrive within a few milliseconds so we never post the same pen sample twice.
    let now = Date()
    if bytes == lastReportBytes && now.timeIntervalSince(lastReportTime) < 0.004 { return }
    lastReportBytes = bytes
    lastReportTime = now

    if cfg.probe {
        if Int(reportID) == cfg.reportID && count >= 18 && Int(bytes[0]) == cfg.reportID {
            let b = bytes[1]
            let x = Int(bytes[2]) | (Int(bytes[3]) << 8)
            let y = Int(bytes[4]) | (Int(bytes[5]) << 8)
            let p = Int(bytes[6]) | (Int(bytes[7]) << 8)
            let tx = Int8(bitPattern: bytes[16])
            let ty = Int8(bitPattern: bytes[17])
            let serial = UInt32(bytes[10]) | (UInt32(bytes[11]) << 8) | (UInt32(bytes[12]) << 16) | (UInt32(bytes[13]) << 24)
            let ts = String(format: "%.3f", Date().timeIntervalSince1970)
            print("\(ts) id=\(reportID) tip=\((b & 0x01) != 0 ? 1 : 0) barrel=\((b & 0x02) != 0 ? 1 : 0) eraser=\((b & 0x04) != 0 ? 1 : 0) invert=\((b & 0x08) != 0 ? 1 : 0) b2=\((b & 0x10) != 0 ? 1 : 0) inRange=\((b & 0x20) != 0 ? 1 : 0) x=\(x) y=\(y) pressure=\(p) tiltX=\(tx) tiltY=\(ty) serial=\(serial) | \(hexString(bytes))")
        } else if cfg.probeAll {
            let ts = String(format: "%.3f", Date().timeIntervalSince1970)
            print("\(ts) id=\(reportID) len=\(count) | \(hexString(bytes))")
        }
        fflush(stdout)
        return
    }

    guard Int(reportID) == cfg.reportID else { return }
    var base = 1
    if Int(bytes[0]) != cfg.reportID {
        // Some stacks strip the report ID from the buffer; support that too.
        base = 0
        if count < 17 { return }
    }
    guard count >= base + 17 else { return }
    penState.handle(report: bytes, base: base)
}

let deviceMatched: IOHIDDeviceCallback = { context, result, sender, device in
    let vid = (IOHIDDeviceGetProperty(device, kIOHIDVendorIDKey as CFString) as? NSNumber)?.intValue ?? 0
    let pid = (IOHIDDeviceGetProperty(device, kIOHIDProductIDKey as CFString) as? NSNumber)?.intValue ?? 0
    let product = (IOHIDDeviceGetProperty(device, kIOHIDProductKey as CFString) as? String) ?? "?"
    let transport = (IOHIDDeviceGetProperty(device, kIOHIDTransportKey as CFString) as? String) ?? "?"
    let pup = (IOHIDDeviceGetProperty(device, kIOHIDPrimaryUsagePageKey as CFString) as? NSNumber)?.intValue ?? 0
    let pu = (IOHIDDeviceGetProperty(device, kIOHIDPrimaryUsageKey as CFString) as? NSNumber)?.intValue ?? 0
    print(String(format: "matched HID service %04X:%04X  \"%@\"  transport=%@  primaryUsage=0x%02X/0x%02X  (matched services: %d)",
                 vid, pid, product, transport, pup, pu, sessions.count + 1))

    let session = DeviceSession(device: device)
    sessions.append(session)
    IOHIDDeviceRegisterInputReportCallback(device, session.reportBuffer, session.reportBufferSize, reportCallback, nil)
    IOHIDDeviceScheduleWithRunLoop(device, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
    fflush(stdout)
}

let deviceRemoved: IOHIDDeviceCallback = { context, result, sender, device in
    sessions.removeAll { $0.device === device }
    print("HID device removed")
    fflush(stdout)
}

// ---------------------------------------------------------------------------
// Main
// ---------------------------------------------------------------------------

if cfg.selftest {
    // Post one synthetic hover + stroke + lift so the CGEvent path can be checked
    // without pen hardware (use with ./pentest or an app).
    func syntheticReport(buttons: UInt8, x: Int, y: Int, pressure: Int, tiltX: Int8, tiltY: Int8) -> [UInt8] {
        var r = [UInt8](repeating: 0, count: 18)
        r[0] = UInt8(cfg.reportID)
        r[1] = buttons
        r[2] = UInt8(x & 0xFF); r[3] = UInt8((x >> 8) & 0xFF)
        r[4] = UInt8(y & 0xFF); r[5] = UInt8((y >> 8) & 0xFF)
        r[6] = UInt8(pressure & 0xFF); r[7] = UInt8((pressure >> 8) & 0xFF)
        r[16] = UInt8(bitPattern: tiltX)
        r[17] = UInt8(bitPattern: tiltY)
        return r
    }
    print("penbridge: selftest — posting a synthetic pen stroke")
    let cx = cfg.maxX / 2, cy = cfg.maxY / 2
    let steps: [(UInt8, Int, Int, Int, Int8, Int8)] = [
        (0x20, cx, cy, 0, 0, 0),                       // enter proximity / hover
        (0x21, cx, cy, cfg.maxPressure / 4, 10, -10),  // tip down
        (0x21, cx + cfg.maxX / 8, cy + cfg.maxY / 10, cfg.maxPressure / 2, 20, -20),
        (0x21, cx + cfg.maxX / 4, cy + cfg.maxY / 6, cfg.maxPressure * 9 / 10, 30, -30),
        (0x20, cx + cfg.maxX / 4, cy + cfg.maxY / 6, 0, 30, -30), // tip up
        (0x00, cx + cfg.maxX / 4, cy + cfg.maxY / 6, 0, 0, 0),    // leave proximity
    ]
    for (i, st) in steps.enumerated() {
        let r = syntheticReport(buttons: st.0, x: st.1, y: st.2, pressure: st.3, tiltX: st.4, tiltY: st.5)
        penState.handle(report: r, base: 1)
        if cfg.verbose || true {
            print(String(format: "  step %d: buttons=0x%02X raw=(%d,%d) pressure=%d/%d tilt=(%d,%d)",
                         i, st.0, st.1, st.2, st.3, cfg.maxPressure, st.4, st.5))
        }
        usleep(180_000)
    }
    print("selftest: done (if ./pentest was running, you should see tabletPoint events with pressure/tilt)")
    exit(0)
}


if !cfg.probe {
    // Posting CGEvents requires Accessibility (TCC). Prompt once if missing.
    let trusted = AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
    if !trusted {
        print("NOTE: Accessibility permission is not granted yet. Grant it to this binary (or to Terminal) in")
        print("      System Settings > Privacy & Security > Accessibility, then restart penbridge.")
    }
}

print(String(format: "penbridge: looking for %04X:%04X, reading report ID %d (maxX=%d maxY=%d maxPressure=%d) mode=%@%@",
             cfg.vid, cfg.pid, cfg.reportID, cfg.maxX, cfg.maxY, cfg.maxPressure,
             cfg.probe ? "probe" : "bridge", cfg.seize ? " seize" : ""))

let manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(cfg.seize ? kIOHIDOptionsTypeSeizeDevice : kIOHIDOptionsTypeNone))
let matching: [String: Any] = [
    kIOHIDVendorIDKey as String: cfg.vid,
    kIOHIDProductIDKey as String: cfg.pid,
]
IOHIDManagerSetDeviceMatching(manager, matching as CFDictionary)
IOHIDManagerRegisterDeviceMatchingCallback(manager, deviceMatched, nil)
IOHIDManagerRegisterDeviceRemovalCallback(manager, deviceRemoved, nil)
IOHIDManagerScheduleWithRunLoop(manager, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)

let openResult = IOHIDManagerOpen(manager, IOOptionBits(cfg.seize ? kIOHIDOptionsTypeSeizeDevice : kIOHIDOptionsTypeNone))
if openResult != kIOReturnSuccess {
    fputs(String(format: "penbridge: IOHIDManagerOpen failed: 0x%08X\n", UInt32(bitPattern: openResult)), stderr)
    if openResult == kIOReturnNotPermitted {
        fputs("  kIOReturnNotPermitted: grant Input Monitoring to this binary/Terminal in System Settings > Privacy & Security.\n", stderr)
    }
    if cfg.seize {
        fputs("  (with --seize: exclusive access was refused. Another driver already owns the device; drop --seize.)\n", stderr)
    }
    exit(1)
}

signal(SIGINT) { _ in
    penState.releaseAll()
    exit(0)
}
signal(SIGTERM) { _ in
    penState.releaseAll()
    exit(0)
}

print(cfg.probe ? "Probing... move the pen and press the tip. Ctrl-C to stop." : "Bridging... move the pen. Ctrl-C to stop.")
fflush(stdout)
CFRunLoopRun()
