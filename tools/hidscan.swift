// hidscan.swift — dump HID devices, report descriptors and live digitizer values on macOS.
//
// Build:  swiftc -O -swift-version 5 hidscan.swift -o hidscan
// Usage:
//   ./hidscan                         list all HID devices, decode every digitizer (0x0D) device
//   ./hidscan --all                   same, but fully decode every device
//   ./hidscan --tree                  include the complete item tree of the descriptor
//   ./hidscan --hex                   print the raw report descriptor bytes
//   ./hidscan --monitor               live-print digitizer element values (uses IOHIDManager)
//   ./hidscan --monitor --report 6    ... only element values belonging to report ID 6
//   ./hidscan --monitor --vid 0x056A --pid 0x5214
//
// Requires no root. Read-only (does not seize the device).

import Foundation
import IOKit.hid

// ---------------------------------------------------------------------------
// Usage tables (only what matters for digitizers)
// ---------------------------------------------------------------------------

let digitizerNames: [UInt32: String] = [
    0x01: "Digitizer", 0x02: "Pen", 0x03: "Light Pen", 0x04: "Touch Screen", 0x05: "Touch Pad",
    0x06: "White Board", 0x07: "Coordinate Measuring Machine", 0x08: "3D Digitizer",
    0x09: "Stereo Plotter", 0x0A: "Articulated Arm", 0x0B: "Armature", 0x0C: "Multiple Point Digitizer",
    0x0D: "Free Space Wand", 0x0E: "Configuration", 0x0F: "Capacitive Heat Map",
    0x20: "Stylus", 0x21: "Puck", 0x22: "Finger", 0x23: "Device Settings", 0x24: "Gesture Character",
    0x30: "Tip Pressure", 0x31: "Barrel Pressure", 0x32: "In Range", 0x33: "Touch", 0x34: "Untouch",
    0x35: "Tap", 0x36: "Quality", 0x37: "Data Valid", 0x38: "Transducer Index",
    0x39: "Tablet Function Keys", 0x3A: "Program Change Keys", 0x3B: "Battery Strength", 0x3C: "Invert",
    0x3D: "X Tilt", 0x3E: "Y Tilt", 0x3F: "Azimuth", 0x40: "Altitude", 0x41: "Twist",
    0x42: "Tip Switch", 0x43: "Secondary Tip Switch", 0x44: "Barrel Switch", 0x45: "Eraser",
    0x46: "Tablet Pick", 0x47: "Touch Valid", 0x48: "Width", 0x49: "Height",
    0x51: "Contact Identifier", 0x52: "Device Mode", 0x53: "Device Identifier", 0x54: "Contact Count",
    0x55: "Contact Count Maximum", 0x56: "Relative Scan Time", 0x57: "Surface Switch",
    0x58: "Button Switch", 0x5A: "Secondary Barrel Switch", 0x5B: "Transducer Serial Number",
    0x60: "Gesture Character Enable",
]

let desktopNames: [UInt32: String] = [
    0x01: "Pointer", 0x02: "Mouse", 0x05: "Game Pad", 0x06: "Keyboard", 0x07: "Keypad",
    0x30: "X", 0x31: "Y", 0x32: "Z", 0x33: "Rx", 0x34: "Ry", 0x35: "Rz", 0x38: "Wheel",
]

func usageName(page: UInt32, usage: UInt32) -> String {
    var name = "0x\(String(usage, radix: 16, uppercase: true))"
    if page == 0x0D, let n = digitizerNames[usage] { name = n }
    else if page == 0x01, let n = desktopNames[usage] { name = n }
    let pageName: String
    switch page {
    case 0x01: pageName = "Desktop"
    case 0x07: pageName = "Keyboard"
    case 0x09: pageName = "Button"
    case 0x0D: pageName = "Digitizer"
    case 0xFF00: pageName = "Vendor 0xFF00"
    default: pageName = "Page 0x" + String(page, radix: 16, uppercase: true)
    }
    return "\(pageName):\(name) (0x\(String(page, radix: 16, uppercase: true))/0x\(String(usage, radix: 16, uppercase: true)))"
}

func collectionTypeName(_ v: UInt32) -> String {
    switch v {
    case 0: return "Physical"
    case 1: return "Application"
    case 2: return "Logical"
    case 3: return "Report"
    case 4: return "Named Array"
    case 5: return "Usage Switch"
    case 6: return "Usage Modifier"
    default: return "Type \(v)"
    }
}

// ---------------------------------------------------------------------------
// Report descriptor parser
// ---------------------------------------------------------------------------

struct Globals {
    var usagePage: UInt32 = 0
    var logicalMin: Int = 0
    var logicalMax: Int = 0
    var physicalMin: Int = 0
    var physicalMax: Int = 0
    var unitExponent: Int = 0
    var unit: UInt32 = 0
    var reportSize: Int = 0
    var reportID: UInt32 = 0
    var reportCount: Int = 0
}

struct HIDField {
    var indent: Int
    var reportID: UInt32
    var kind: String          // Input | Output | Feature | Collection | End Collection
    var usagePage: UInt32
    var usage: UInt32
    var bitSize: Int
    var count: Int
    var logicalMin: Int
    var logicalMax: Int
    var isConstant: Bool
    var isVariable: Bool
    var isRelative: Bool
    var collectionType: String
}

func parseDescriptor(_ bytes: [UInt8]) -> [HIDField] {
    var out: [HIDField] = []
    var g = Globals()
    var stack: [Globals] = []
    var usages: [(page: UInt32, usage: UInt32)] = []
    var usageMin: (page: UInt32, usage: UInt32)? = nil
    var usageMax: (page: UInt32, usage: UInt32)? = nil
    var indent = 0
    var i = 0

    func clearLocal() { usages.removeAll(); usageMin = nil; usageMax = nil }

    while i < bytes.count {
        let b = bytes[i]
        if b == 0xFE { // long item
            guard i + 2 < bytes.count else { break }
            let sz = Int(bytes[i + 1])
            i += 3 + sz
            continue
        }
        let sizeCode = Int(b & 0x03)
        let size = sizeCode == 3 ? 4 : sizeCode
        let type = (b >> 2) & 0x03
        let tag = (b >> 4) & 0x0F
        guard i + 1 + size <= bytes.count else { break }

        var uval: UInt32 = 0
        for k in 0..<size { uval |= UInt32(bytes[i + 1 + k]) << (8 * UInt32(k)) }
        var sval = 0
        switch size {
        case 1: sval = Int(Int8(bitPattern: UInt8(truncatingIfNeeded: uval)))
        case 2: sval = Int(Int16(bitPattern: UInt16(truncatingIfNeeded: uval)))
        case 4: sval = Int(Int32(bitPattern: uval))
        default: sval = 0
        }
        i += 1 + size

        switch type {
        case 0: // Main
            switch tag {
            case 0x8, 0x9, 0xB:
                let kind = tag == 0x8 ? "Input" : (tag == 0x9 ? "Output" : "Feature")
                let flags = uval
                let constant = (flags & 0x01) != 0
                let variable = (flags & 0x02) != 0
                let relative = (flags & 0x04) != 0

                var resolved = usages
                if resolved.isEmpty, let mn = usageMin, let mx = usageMax, mx.usage >= mn.usage,
                   mx.usage - mn.usage < 256 {
                    for u in mn.usage...mx.usage { resolved.append((mn.page, u)) }
                }
                if resolved.isEmpty {
                    resolved = [(g.usagePage, 0)]
                }
                // When one main item declares several usages (bit fields), each usage
                // owns one item of the report. Otherwise a single usage owns `count` items.
                let perUsageCount = resolved.count > 1 ? 1 : g.reportCount
                for u in resolved {
                    out.append(HIDField(indent: indent, reportID: g.reportID, kind: kind,
                                        usagePage: u.page, usage: u.usage,
                                        bitSize: g.reportSize, count: perUsageCount,
                                        logicalMin: g.logicalMin, logicalMax: g.logicalMax,
                                        isConstant: constant, isVariable: variable,
                                        isRelative: relative, collectionType: ""))
                }
                clearLocal()
            case 0xA: // Collection
                let u = usages.first ?? (g.usagePage, 0)
                out.append(HIDField(indent: indent, reportID: g.reportID, kind: "Collection",
                                    usagePage: u.page, usage: u.usage, bitSize: 0, count: 0,
                                    logicalMin: 0, logicalMax: 0, isConstant: false,
                                    isVariable: false, isRelative: false,
                                    collectionType: collectionTypeName(uval)))
                indent += 1
                clearLocal()
            case 0xC: // End Collection
                indent = max(0, indent - 1)
                out.append(HIDField(indent: indent, reportID: g.reportID, kind: "End Collection",
                                    usagePage: 0, usage: 0, bitSize: 0, count: 0,
                                    logicalMin: 0, logicalMax: 0, isConstant: false,
                                    isVariable: false, isRelative: false, collectionType: ""))
                clearLocal()
            default:
                clearLocal()
            }
        case 1: // Global
            switch tag {
            case 0x0: g.usagePage = uval
            case 0x1: g.logicalMin = sval
            case 0x2: g.logicalMax = uval & 0x8000_0000 != 0 && size == 4 ? sval : Int(uval)
            case 0x3: g.physicalMin = sval
            case 0x4: g.physicalMax = uval & 0x8000_0000 != 0 && size == 4 ? sval : Int(uval)
            case 0x5: g.unitExponent = sval
            case 0x6: g.unit = uval
            case 0x7: g.reportSize = Int(uval)
            case 0x8: g.reportID = uval
            case 0x9: g.reportCount = Int(uval)
            case 0xA: stack.append(g)
            case 0xB: if let s = stack.popLast() { g = s }
            default: break
            }
        case 2: // Local
            switch tag {
            case 0x0:
                if size == 4 { usages.append((uval >> 16, uval & 0xFFFF)) }
                else { usages.append((g.usagePage, uval)) }
            case 0x1: usageMin = (g.usagePage, uval)
            case 0x2: usageMax = (g.usagePage, uval)
            default: break
            }
        default:
            break
        }
    }
    return out
}

func fieldLine(_ f: HIDField) -> String {
    let pad = String(repeating: "  ", count: f.indent)
    switch f.kind {
    case "Collection":
        return "\(pad)Collection (\(f.collectionType))  \(usageName(page: f.usagePage, usage: f.usage))"
    case "End Collection":
        return "\(pad)End Collection"
    default:
        let kind = f.kind.padding(toLength: 7, withPad: " ", startingAt: 0)
        let rid = "id=\(f.reportID)"
        let constFlag = f.isConstant ? " CONST" : ""
        let relFlag = f.isRelative ? " REL" : ""
        let bits = "\(f.bitSize)b x\(f.count)"
        return "\(pad)\(kind) \(rid)  \(usageName(page: f.usagePage, usage: f.usage))  \(bits)  logical \(f.logicalMin)..\(f.logicalMax)\(constFlag)\(relFlag)"
    }
}

// ---------------------------------------------------------------------------
// Descriptor analysis
// ---------------------------------------------------------------------------

struct Analysis {
    var digitizerPages: [UInt32] = []
    var topCollections: [(page: UInt32, usage: UInt32, type: String)] = []
    var tipPressure: [HIDField] = []
    var tiltX: [HIDField] = []
    var tiltY: [HIDField] = []
    var inRange: [HIDField] = []
    var tipSwitch: [HIDField] = []
    var barrel: [HIDField] = []
    var eraser: [HIDField] = []
    var stylusCollections: [HIDField] = []
    var penCollections: [HIDField] = []
    var reportIDs: [UInt32] = []
    var hasMouseTopLevel = false
}

func analyze(_ fields: [HIDField]) -> Analysis {
    var a = Analysis()
    var pages = Set<UInt32>()
    var rids = Set<UInt32>()
    for f in fields {
        if f.kind == "Collection" {
            if f.indent == 0 { a.topCollections.append((f.usagePage, f.usage, f.collectionType)) }
            if f.usagePage == 0x0D && f.usage == 0x20 { a.stylusCollections.append(f) }
            if f.usagePage == 0x0D && f.usage == 0x02 { a.penCollections.append(f) }
            if f.indent == 0 && f.usagePage == 0x01 && f.usage == 0x02 { a.hasMouseTopLevel = true }
        }
        if f.kind == "Input" || f.kind == "Feature" || f.kind == "Output" {
            if f.usagePage == 0x0D { pages.insert(f.usagePage) }
            if f.reportID != 0 { rids.insert(f.reportID) }
            guard f.kind == "Input", !f.isConstant else { continue }
            if f.usagePage == 0x0D {
                switch f.usage {
                case 0x30: a.tipPressure.append(f)
                case 0x3D: a.tiltX.append(f)
                case 0x3E: a.tiltY.append(f)
                case 0x32: a.inRange.append(f)
                case 0x42: a.tipSwitch.append(f)
                case 0x44, 0x5A: a.barrel.append(f)
                case 0x45: a.eraser.append(f)
                default: break
                }
            }
        }
    }
    a.digitizerPages = Array(pages).sorted()
    a.reportIDs = Array(rids).sorted()
    return a
}

// ---------------------------------------------------------------------------
// Device helpers
// ---------------------------------------------------------------------------

func strProp(_ d: IOHIDDevice, _ key: String) -> String? {
    if let s = IOHIDDeviceGetProperty(d, key as CFString) as? String { return s }
    return nil
}
func numProp(_ d: IOHIDDevice, _ key: String) -> Int? {
    if let n = IOHIDDeviceGetProperty(d, key as CFString) as? NSNumber { return n.intValue }
    return nil
}
func dataProp(_ d: IOHIDDevice, _ key: String) -> Data? {
    if let v = IOHIDDeviceGetProperty(d, key as CFString) { return v as? Data }
    return nil
}
func hex(_ v: Int, _ width: Int = 4) -> String {
    return "0x" + String(v, radix: 16, uppercase: true).leftPadded(to: width, with: "0")
}
extension String {
    func leftPadded(to n: Int, with c: Character) -> String {
        count >= n ? self : String(repeating: c, count: n - count) + self
    }
}

func usagePairs(_ d: IOHIDDevice) -> [(page: Int, usage: Int)] {
    var out: [(Int, Int)] = []
    if let arr = IOHIDDeviceGetProperty(d, kIOHIDDeviceUsagePairsKey as CFString) as? [[String: Any]] {
        for pair in arr {
            let p = (pair[kIOHIDDeviceUsagePageKey] as? NSNumber)?.intValue ?? 0
            let u = (pair[kIOHIDDeviceUsageKey] as? NSNumber)?.intValue ?? 0
            out.append((p, u))
        }
    }
    return out
}

func deviceHeader(_ d: IOHIDDevice) -> String {
    let vid = numProp(d, kIOHIDVendorIDKey) ?? 0
    let pid = numProp(d, kIOHIDProductIDKey) ?? 0
    let pup = numProp(d, kIOHIDPrimaryUsagePageKey) ?? 0
    let pu = numProp(d, kIOHIDPrimaryUsageKey) ?? 0
    let transport = strProp(d, kIOHIDTransportKey) ?? "?"
    let product = strProp(d, kIOHIDProductKey) ?? "(no product string)"
    let manufacturer = strProp(d, kIOHIDManufacturerKey) ?? "?"
    let loc = numProp(d, kIOHIDLocationIDKey) ?? 0
    return "VID=\(hex(vid)) PID=\(hex(pid))  \(manufacturer) / \(product)\n"
        + "  transport=\(transport)  primary usage=\(usageName(page: UInt32(pup), usage: UInt32(pu)))\n"
        + "  locationID=\(hex(loc, 8))"
}

func describeDescriptorBytes(_ bytes: [UInt8], showTree: Bool, showHex: Bool) {
    print("  report descriptor: \(bytes.count) bytes")
    if showHex {
        var line = ""
        for (i, b) in bytes.enumerated() {
            line += String(format: "%02X ", b)
            if (i + 1) % 16 == 0 { print("    " + line); line = "" }
        }
        if !line.isEmpty { print("    " + line) }
    }

    let fields = parseDescriptor(bytes)
    let a = analyze(fields)

    print("  ---- descriptor analysis ----")
    print("  Digitizer usage page 0x0D present: " + (a.digitizerPages.isEmpty ? "NO" : "YES"))
    print("  Top-level collections:")
    for c in a.topCollections {
        print("    - \(c.type)  \(usageName(page: c.page, usage: c.usage))")
    }
    if a.hasMouseTopLevel {
        print("    ! a top-level Mouse (Desktop:Mouse) collection exists: the OS will expose a mouse pointer for it")
    }
    print("  Pen (0x0D:0x02) application collection: " + (a.penCollections.isEmpty ? "NOT FOUND" : "FOUND"))
    let stylusInPen = a.stylusCollections.contains { sc in a.penCollections.contains { sc.indent > $0.indent } }
    print("  Stylus (0x0D:0x20) collection inside Pen collection: " + (stylusInPen ? "FOUND" : (a.stylusCollections.isEmpty ? "NOT FOUND (VoodooI2CHID will not create a stylus transducer!)" : "present elsewhere")))
    print("  Input report IDs: " + (a.reportIDs.isEmpty ? "(none)" : a.reportIDs.map { "\($0)" }.joined(separator: ", ")))

    func report(_ label: String, _ items: [HIDField], _ hint: String) {
        if items.isEmpty {
            print("  \(label): NOT FOUND  (\(hint))")
        } else {
            for f in items {
                print("  \(label): FOUND  report ID \(f.reportID), \(f.bitSize) bits x\(f.count), logical \(f.logicalMin)..\(f.logicalMax)")
            }
        }
    }
    report("Tip Pressure   (0x30)", a.tipPressure, "no pressure possible from this descriptor")
    report("X Tilt         (0x3D)", a.tiltX, "pen does not report tilt")
    report("Y Tilt         (0x3E)", a.tiltY, "pen does not report tilt")
    report("In Range       (0x32)", a.inRange, "hover/proximity not reported")
    report("Tip Switch     (0x42)", a.tipSwitch, "no tip contact bit")
    report("Barrel Switch  (0x44/0x5A)", a.barrel, "no pen side buttons")
    report("Eraser         (0x45)", a.eraser, "no eraser bit")

    print("  ---- descriptor tree (Digitizer-page collections) ----")
    if showTree {
        for f in fields { print("    " + fieldLine(f)) }
    } else {
        var printing = false
        var printIndent = -1
        for f in fields {
            if f.kind == "Collection" && f.indent == 0 {
                printing = (f.usagePage == 0x0D)
                printIndent = f.indent
            }
            if printing {
                print("    " + fieldLine(f))
                if f.kind == "End Collection" && f.indent == printIndent { printing = false }
            }
        }
        print("    (other/vendor collections omitted; use --tree to see everything)")
    }
}

func describeDevice(_ d: IOHIDDevice, showTree: Bool, showHex: Bool) {
    print(deviceHeader(d))
    let pairs = usagePairs(d)
    if !pairs.isEmpty {
        print("  usage pairs: " + pairs.map { "\(hex($0.page, 2))/\(hex($0.usage, 2))" }.joined(separator: ", "))
    }
    guard let descData = dataProp(d, kIOHIDReportDescriptorKey) else {
        print("  (no ReportDescriptor property exposed by this device)")
        return
    }
    describeDescriptorBytes([UInt8](descData), showTree: showTree, showHex: showHex)
}

// ---------------------------------------------------------------------------
// Modes
// ---------------------------------------------------------------------------

let args = CommandLine.arguments
func flag(_ name: String) -> Bool { args.contains(name) }
func opt(_ name: String) -> String? {
    guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
    return args[i + 1]
}
func parseInt(_ s: String) -> Int? {
    if s.hasPrefix("0x") || s.hasPrefix("0X") { return Int(s.dropFirst(2), radix: 16) }
    return Int(s)
}

let targetVID = opt("--vid").flatMap(parseInt)
let targetPID = opt("--pid").flatMap(parseInt)
let targetReport = opt("--report").flatMap(parseInt)
let monitorMode = flag("--monitor")
let showAll = flag("--all")
let showTree = flag("--tree")
let showHex = flag("--hex")

if let path = opt("--parse") {
    guard let data = FileManager.default.contents(atPath: path) else {
        fputs("hidscan: cannot read \(path)\n", stderr); exit(1)
    }
    var bytes = [UInt8](data)
    // If the file looks like hex text rather than binary, decode it.
    let looksBinary = bytes.contains { $0 < 0x09 || ($0 > 0x0D && $0 < 0x20) }
    if !looksBinary, let text = String(data: data, encoding: .utf8) {
        let hexChars = text.filter { $0.isHexDigit }
        if hexChars.count >= 4 && hexChars.count % 2 == 0 {
            var decoded: [UInt8] = []
            let chars = Array(hexChars)
            var idx = 0
            while idx + 1 < chars.count {
                if let b = UInt8(String(chars[idx...idx+1]), radix: 16) { decoded.append(b) }
                idx += 2
            }
            if !decoded.isEmpty { bytes = decoded }
        }
    }
    print("Descriptor from \(path):")
    describeDescriptorBytes(bytes, showTree: true, showHex: true)
    exit(0)
}

let manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))

var matching: [String: Any] = [:]
if let v = targetVID { matching[kIOHIDVendorIDKey as String] = v }
if let p = targetPID { matching[kIOHIDProductIDKey as String] = p }
if matching.isEmpty && !showAll {
    // Targeted matching (instead of "match everything") keeps macOS from requiring
    // Input Monitoring permission just to enumerate digitizers.
    matching[kIOHIDPrimaryUsagePageKey as String] = 0x0D
}
IOHIDManagerSetDeviceMatching(manager, matching.isEmpty ? nil : (matching as CFDictionary))

// ---------------------------------------------------------------------------
// Monitor mode
// ---------------------------------------------------------------------------

let monitorStart = Date()

if monitorMode {
    let valueCallback: IOHIDValueCallback = { ctx, _, sender, value in
        let element = IOHIDValueGetElement(value)
        let page = IOHIDElementGetUsagePage(element)
        let usage = IOHIDElementGetUsage(element)
        let reportID = IOHIDElementGetReportID(element)
        if let want = targetReport, Int(reportID) != want { return }
        // Print Digitizer page values plus X/Y/Z (page 1) and vendor page 0xFF00 (tool serial etc.)
        if page != 0x0D && page != 0x01 && page != 0xFF00 { return }
        let iv = IOHIDValueGetIntegerValue(value)
        let lmin = IOHIDElementGetLogicalMin(element)
        let lmax = IOHIDElementGetLogicalMax(element)
        let pmin = IOHIDElementGetPhysicalMin(element)
        let pmax = IOHIDElementGetPhysicalMax(element)
        let ms = String(format: "%8.2f", Date().timeIntervalSince(monitorStart) * 1000.0)
        let u = usageName(page: UInt32(page), usage: UInt32(usage))
        print("\(ms) ms  id=\(reportID)  \(u)  value=\(iv)  logical=\(lmin)..\(lmax)  physical=\(pmin)..\(pmax)")
        fflush(stdout)
        _ = sender
        _ = ctx
    }
    let matched: IOHIDDeviceCallback = { _, _, _, device in
        print("### matched device: " + deviceHeader(device).replacingOccurrences(of: "\n  ", with: " | "))
        fflush(stdout)
    }
    IOHIDManagerRegisterInputValueCallback(manager, valueCallback, nil)
    IOHIDManagerRegisterDeviceMatchingCallback(manager, matched, nil)
    IOHIDManagerScheduleWithRunLoop(manager, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
    let r = IOHIDManagerOpen(manager, IOOptionBits(kIOHIDOptionsTypeNone))
    if r != kIOReturnSuccess {
        fputs("hidscan: IOHIDManagerOpen failed: 0x\(String(UInt32(bitPattern: r), radix: 16)). Grant Input Monitoring to this binary/terminal in System Settings > Privacy & Security.\n", stderr); exit(1)
    }
    print("Monitoring digitizer values (Ctrl-C to stop). Move the pen and press the tip...")
    fflush(stdout)
    CFRunLoopRun()
    exit(0)
}

// ---------------------------------------------------------------------------
// List / dump mode
// ---------------------------------------------------------------------------

let collectLock = NSLock()
var devices: [IOHIDDevice] = []

let matchCb: IOHIDDeviceCallback = { _, _, _, device in
    collectLock.lock()
    devices.append(device)
    collectLock.unlock()
}
let removeCb: IOHIDDeviceCallback = { _, _, _, device in
    collectLock.lock()
    devices.removeAll { $0 === device }
    collectLock.unlock()
}
IOHIDManagerRegisterDeviceMatchingCallback(manager, matchCb, nil)
IOHIDManagerRegisterDeviceRemovalCallback(manager, removeCb, nil)
IOHIDManagerScheduleWithRunLoop(manager, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
let openResult = IOHIDManagerOpen(manager, IOOptionBits(kIOHIDOptionsTypeNone))
if openResult != kIOReturnSuccess {
    fputs("hidscan: IOHIDManagerOpen failed: 0x\(String(UInt32(bitPattern: openResult), radix: 16)) (kIOReturnNotPermitted means this binary/terminal lacks Input Monitoring permission).\n" +
           "        Grant it in System Settings > Privacy & Security > Input Monitoring (and Accessibility), then rerun.\n" +
           "        Read-only listing without that permission: see the ioreg/hidutil commands in README.md.\n", stderr)
    exit(1)
}
CFRunLoopRunInMode(CFRunLoopMode.defaultMode, 1.0, false)

collectLock.lock(); let snapshot = devices; collectLock.unlock()

print("HID devices found: \(snapshot.count)")
print("")
print("== Summary ==")
for d in snapshot {
    let vid = numProp(d, kIOHIDVendorIDKey) ?? 0
    let pid = numProp(d, kIOHIDProductIDKey) ?? 0
    let pup = numProp(d, kIOHIDPrimaryUsagePageKey) ?? 0
    let pu = numProp(d, kIOHIDPrimaryUsageKey) ?? 0
    let transport = strProp(d, kIOHIDTransportKey) ?? "?"
    let product = strProp(d, kIOHIDProductKey) ?? ""
    let pairs = usagePairs(d)
    let isDigitizer = pup == 0x0D || pairs.contains { $0.page == 0x0D }
    let mark = isDigitizer ? "*" : " "
    print("\(mark) VID=\(hex(vid)) PID=\(hex(pid)) page=\(hex(pup, 2))/\(hex(pu, 2)) transport=\(transport)  \(product)")
}
print("  (* = exposes usage page 0x0D Digitizers)")
print("")

var shown = 0
for d in snapshot {
    let pup = numProp(d, kIOHIDPrimaryUsagePageKey) ?? 0
    let pairs = usagePairs(d)
    let isDigitizer = pup == 0x0D || pairs.contains { $0.page == 0x0D }
    if !isDigitizer && !showAll { continue }
    shown += 1
    print("== Device \(shown) ==")
    describeDevice(d, showTree: showTree, showHex: showHex)
    print("")
}
if shown == 0 {
    print("No device exposing usage page 0x0D was found in IOHIDManager. If VoodooI2C is not loaded, or")
    print("the digitizer is hidden behind another driver, run with --all and check the summary table.")
}
IOHIDManagerClose(manager, IOOptionBits(kIOHIDOptionsTypeNone))
