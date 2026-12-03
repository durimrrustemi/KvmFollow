// KvmFollow for macOS - the Mac twin of KvmFollow.cs (Windows).
//
// Makes a Logitech mouse and a DDC/CI monitor follow the keyboard's Easy-Switch.
// The Easy-Switch keys never reach the Mac, so the trigger is the keyboard's Bluetooth
// link dropping here. When that happens the app:
//   1. tells the mouse to jump to another Easy-Switch channel (HID++ 2.0 feature 0x1814), and
//   2. tells the monitor to change input (DDC/CI VCP code 0x60).
//
// Apple Silicon only (DDC goes through IOAVService). Build with ./build.sh.

import Cocoa
import IOKit
import IOKit.hid
import Carbon.HIToolbox

// ---------------------------------------------------------------- Config + log

enum Config {
    static var dir: String = {
        let exe = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
        return exe.deletingLastPathComponent().path
    }()

    static var keyboardPid = 0xB367
    static var mousePid = 0xB023
    static var targetHost = 2          // Easy-Switch channel (1-3) the mouse is sent to
    static var monitorInput = 0x11     // VCP 0x60 value the monitor is switched to
    static var switchMouse = true
    static var switchMonitor = true
    static var pollMs = 250
    static var pbpCheck = true
    static var pbpCode = 0xE9
    static var toggleHotkey = "Ctrl+Alt+Shift+P"
    static var pbpOnValue = 0x24
    static var ownInput = 0x19

    static var filePath: String { (dir as NSString).appendingPathComponent("config.ini") }

    static func load() {
        guard let text = try? String(contentsOfFile: filePath, encoding: .utf8) else { return }
        for raw in text.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") || line.hasPrefix(";") { continue }
            guard let eq = line.firstIndex(of: "="), eq != line.startIndex else { continue }
            let k = line[..<eq].trimmingCharacters(in: .whitespaces).lowercased()
            let v = line[line.index(after: eq)...].trimmingCharacters(in: .whitespaces)
            var ok = true
            switch k {
            case "keyboardpid": if let n = Int(v, radix: 16) { keyboardPid = n } else { ok = false }
            case "mousepid": if let n = Int(v, radix: 16) { mousePid = n } else { ok = false }
            case "targethost": if let n = parseInt(v) { targetHost = n } else { ok = false }
            case "monitorinput": if let n = parseInt(v) { monitorInput = n } else { ok = false }
            case "switchmouse": switchMouse = parseBool(v)
            case "switchmonitor": switchMonitor = parseBool(v)
            case "pollms": if let n = parseInt(v) { pollMs = max(50, n) } else { ok = false }
            case "pbpcheck": pbpCheck = parseBool(v)
            case "pbpcode": if let n = parseInt(v) { pbpCode = n } else { ok = false }
            case "togglehotkey": toggleHotkey = v
            case "pbponvalue": if let n = parseInt(v) { pbpOnValue = n } else { ok = false }
            case "owninput": if let n = parseInt(v) { ownInput = n } else { ok = false }
            default: break
            }
            if !ok { Log.write("config: bad value for \(k): \(v)") }
        }
    }

    static func parseInt(_ v: String) -> Int? {
        if v.lowercased().hasPrefix("0x") { return Int(v.dropFirst(2), radix: 16) }
        return Int(v)
    }

    static func parseBool(_ v: String) -> Bool {
        ["true", "1", "yes", "on"].contains(v.lowercased())
    }
}

func hex2(_ n: Int) -> String { String(format: "%02X", n) }

enum Log {
    static var echo = false
    static let lock = NSLock()
    static var filePath: String { (Config.dir as NSString).appendingPathComponent("KvmFollow.log") }

    static func write(_ msg: String) {
        if echo { print(msg) }
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        let line = f.string(from: Date()) + "  " + msg + "\n"
        lock.lock(); defer { lock.unlock() }
        let fm = FileManager.default
        if let size = (try? fm.attributesOfItem(atPath: filePath))?[.size] as? Int, size > 1024 * 1024 {
            try? fm.removeItem(atPath: filePath)
        }
        if let h = FileHandle(forWritingAtPath: filePath) {
            h.seekToEndOfFile(); h.write(line.data(using: .utf8)!); h.closeFile()
        } else {
            try? line.write(toFile: filePath, atomically: false, encoding: .utf8)
        }
    }
}

// ---------------------------------------------------------------- Bluetooth link state

enum Bt {
    // IOHIDDevice registry entries of a Logitech device (Bluetooth LE devices vanish when the link drops).
    static func services(pid: Int) -> [io_service_t] {
        guard let match = IOServiceMatching(kIOHIDDeviceKey) as NSMutableDictionary? else { return [] }
        match[kIOPropertyMatchKey] = [kIOHIDVendorIDKey: 0x046D, kIOHIDProductIDKey: pid]
        var it: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, match, &it) == KERN_SUCCESS else { return [] }
        defer { IOObjectRelease(it) }
        var result: [io_service_t] = []
        while case let s = IOIteratorNext(it), s != 0 { result.append(s) }
        return result
    }

    static func isConnected(pid: Int) -> Bool {
        let s = services(pid: pid)
        s.forEach { IOObjectRelease($0) }
        return !s.isEmpty
    }
}

// ---------------------------------------------------------------- Logitech HID++ 2.0

final class HidPP {
    static let swId: UInt8 = 0x0B          // tags our requests so replies to other software are ignored
    static let deviceIndex: UInt8 = 0xFF   // device connected directly (Bluetooth)
    static let featureChangeHost = 0x1814

    struct Failure: Error, CustomStringConvertible { let description: String }

    let device: IOHIDDevice
    private var inBuf = [UInt8](repeating: 0, count: 64)
    private var replies: [[UInt8]] = []

    // The device whose usage list contains the HID++ vendor collection (usage page 0xFF43).
    static func find(pid: Int) -> HidPP? {
        for s in Bt.services(pid: pid) {
            defer { IOObjectRelease(s) }
            guard let pairs = IORegistryEntryCreateCFProperty(s, kIOHIDDeviceUsagePairsKey as CFString, kCFAllocatorDefault, 0)?
                .takeRetainedValue() as? [[String: Any]] else { continue }
            guard pairs.contains(where: { ($0[kIOHIDDeviceUsagePageKey] as? Int) == 0xFF43 }) else { continue }
            if let dev = IOHIDDeviceCreate(kCFAllocatorDefault, s) { return HidPP(dev) }
        }
        return nil
    }

    private init(_ d: IOHIDDevice) { device = d }

    private func open() throws {
        let r = IOHIDDeviceOpen(device, IOOptionBits(kIOHIDOptionsTypeNone))
        if r == kIOReturnNotPermitted {
            throw Failure(description: "not allowed to open the mouse - give KvmFollow Input Monitoring access (System Settings > Privacy & Security)")
        }
        if r != kIOReturnSuccess { throw Failure(description: "cannot open HID++ interface (error 0x\(String(UInt32(bitPattern: r), radix: 16)))") }
    }

    // Sends one request. Returns the reply (starting at the 0x11 report id), or nil if none arrived (or none was wanted).
    private func request(_ featureIndex: UInt8, _ function: UInt8, _ pars: [UInt8], timeoutMs: Int) throws -> [UInt8]? {
        try open()
        defer { IOHIDDeviceClose(device, IOOptionBits(kIOHIDOptionsTypeNone)) }

        replies.removeAll()
        let ctx = Unmanaged.passUnretained(self).toOpaque()
        if timeoutMs > 0 {
            IOHIDDeviceScheduleWithRunLoop(device, CFRunLoopGetCurrent(), CFRunLoopMode.defaultMode.rawValue)
            inBuf.withUnsafeMutableBufferPointer { buf in
                IOHIDDeviceRegisterInputReportCallback(device, buf.baseAddress!, buf.count, { ctx, _, _, _, reportId, report, len in
                    let me = Unmanaged<HidPP>.fromOpaque(ctx!).takeUnretainedValue()
                    var bytes = Array(UnsafeBufferPointer(start: report, count: len))
                    if bytes.first != UInt8(truncatingIfNeeded: reportId) { bytes.insert(UInt8(truncatingIfNeeded: reportId), at: 0) }
                    me.replies.append(bytes)
                }, ctx)
            }
        }
        defer {
            if timeoutMs > 0 {
                IOHIDDeviceRegisterInputReportCallback(device, &inBuf, inBuf.count, nil, nil)
                IOHIDDeviceUnscheduleFromRunLoop(device, CFRunLoopGetCurrent(), CFRunLoopMode.defaultMode.rawValue)
            }
        }

        let fn = (function << 4) | HidPP.swId
        var out = [UInt8](repeating: 0, count: 20)
        out[0] = 0x11; out[1] = HidPP.deviceIndex; out[2] = featureIndex; out[3] = fn
        for (i, p) in pars.enumerated() { out[4 + i] = p }
        let w = IOHIDDeviceSetReport(device, kIOHIDReportTypeOutput, 0x11, out, out.count)
        if w != kIOReturnSuccess { throw Failure(description: "write failed (error 0x\(String(UInt32(bitPattern: w), radix: 16)))") }
        if timeoutMs <= 0 { return nil }

        let deadline = Date().addingTimeInterval(Double(timeoutMs) / 1000)
        while Date() < deadline {
            CFRunLoopRunInMode(.defaultMode, 0.02, true)
            while !replies.isEmpty {
                let i = replies.removeFirst()
                if i.count < 7 || i[0] != 0x11 { continue }
                if i[2] == featureIndex && i[3] == fn { return i }
                if i[2] == 0xFF && i[3] == featureIndex && i[4] == fn {
                    throw Failure(description: "device answered HID++ error 0x" + hex2(Int(i[5])))
                }
            }
        }
        return nil
    }

    private func changeHostIndex() throws -> UInt8 {
        guard let r = try request(0x00, 0, [UInt8(HidPP.featureChangeHost >> 8), UInt8(HidPP.featureChangeHost & 0xFF)], timeoutMs: 1500)
        else { throw Failure(description: "no answer from device") }
        if r[4] == 0 { throw Failure(description: "device has no Change Host feature") }
        return r[4]
    }

    // (number of channels, current channel 1-based)
    func hostInfo() throws -> (Int, Int) {
        let idx = try changeHostIndex()
        guard let r = try request(idx, 0, [], timeoutMs: 1500) else { throw Failure(description: "no answer from device") }
        return (Int(r[4]), Int(r[5]) + 1)
    }

    func setHost(_ channel: Int) throws {
        let idx = try changeHostIndex()
        _ = try request(idx, 1, [UInt8(channel - 1)], timeoutMs: 0)   // device leaves at once, no reply
    }
}

// ---------------------------------------------------------------- Monitor input over DDC/CI (Apple Silicon)

@_silgen_name("IOAVServiceCreateWithService")
func IOAVServiceCreateWithService(_ allocator: CFAllocator?, _ service: io_service_t) -> Unmanaged<CFTypeRef>?
@_silgen_name("IOAVServiceReadI2C")
func IOAVServiceReadI2C(_ service: CFTypeRef, _ chip: UInt32, _ offset: UInt32, _ buf: UnsafeMutableRawPointer, _ len: UInt32) -> IOReturn
@_silgen_name("IOAVServiceWriteI2C")
func IOAVServiceWriteI2C(_ service: CFTypeRef, _ chip: UInt32, _ addr: UInt32, _ buf: UnsafeMutableRawPointer, _ len: UInt32) -> IOReturn

enum Ddc {
    static let inputSelect = 0x60
    static let lock = NSLock()   // one DDC transaction at a time

    struct Monitor { let service: CFTypeRef; let name: String }

    // External displays (the built-in panel has no DDC).
    static func monitors() -> [Monitor] {
        var result: [Monitor] = []
        var it: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("DCPAVServiceProxy"), &it) == KERN_SUCCESS else { return [] }
        defer { IOObjectRelease(it) }
        while case let s = IOIteratorNext(it), s != 0 {
            defer { IOObjectRelease(s) }
            let loc = IORegistryEntryCreateCFProperty(s, "Location" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? String
            guard loc == "External", let av = IOAVServiceCreateWithService(kCFAllocatorDefault, s)?.takeRetainedValue() else { continue }
            result.append(Monitor(service: av, name: "external display \(result.count + 1)"))
        }
        return result
    }

    private static func send(_ m: Monitor, _ payload: [UInt8]) -> Bool {
        var data = payload
        data.append(payload.reduce(UInt8(0x6E ^ 0x51), ^))   // checksum incl. destination + source address
        for _ in 0..<2 {
            usleep(10_000)
            if IOAVServiceWriteI2C(m.service, 0x37, 0x51, &data, UInt32(data.count)) == kIOReturnSuccess { return true }
        }
        return false
    }

    // Current value of a VCP code, or nil if the monitor does not answer.
    static func get(_ m: Monitor, _ code: Int) -> Int? {
        lock.lock(); defer { lock.unlock() }
        for _ in 0..<4 {
            guard send(m, [0x82, 0x01, UInt8(code)]) else { continue }
            usleep(50_000)
            var r = [UInt8](repeating: 0, count: 12)
            if IOAVServiceReadI2C(m.service, 0x37, 0x51, &r, UInt32(r.count)) != kIOReturnSuccess { continue }
            // 6E 88 02 <result> <code> <type> <max hi> <max lo> <cur hi> <cur lo> <chk>
            let chk = r[0..<10].reduce(UInt8(0x50), ^)
            if r[2] != 0x02 || r[4] != UInt8(code) || chk != r[10] { continue }
            if r[3] != 0 { return nil }   // unsupported code
            return Int(r[8]) << 8 | Int(r[9])
        }
        return nil
    }

    static func set(_ m: Monitor, _ code: Int, _ value: Int) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return send(m, [0x84, 0x03, UInt8(code), UInt8((value >> 8) & 0xFF), UInt8(value & 0xFF)])
    }

    // Switches every external monitor. Returns how many accepted.
    @discardableResult
    static func setInput(_ value: Int) -> Int {
        var done = 0
        for m in monitors() {
            let cur = get(m, inputSelect)
            let ok = set(m, inputSelect, value)
            Log.write("monitor '\(m.name)': input " + (cur.map { "0x" + hex2($0 & 0xFF) } ?? "?") + " -> 0x" + hex2(value) + (ok ? " ok" : " FAILED"))
            if ok { done += 1 }
        }
        return done
    }

    // Sets a VCP code on the first external monitor. Returns true if it accepted.
    @discardableResult
    static func setVcp(_ code: Int, _ value: Int) -> Bool {
        guard let m = monitors().first else { Log.write("monitor: no external display for VCP " + hex2(code)); return false }
        let cur = get(m, code)
        let ok = set(m, code, value)
        Log.write("monitor '\(m.name)': VCP " + hex2(code) + " " + (cur.map { "0x" + String($0, radix: 16, uppercase: true) } ?? "?")
            + " -> 0x" + String(value, radix: 16, uppercase: true) + (ok ? " ok" : " FAILED"))
        return ok
    }

    // Value of a VCP code on the first external monitor that answers, or nil.
    static func getVcp(_ code: Int) -> Int? {
        for m in monitors() { if let v = get(m, code) { return v } }
        return nil
    }

    static func describe() -> String {
        let ms = monitors()
        if ms.isEmpty { return "No external monitors found.\n" }
        var s = ""
        for m in ms {
            if let cur = get(m, inputSelect) {
                s += "Monitor '\(m.name)': current input = 0x" + hex2(cur & 0xFF) + " (raw 0x" + String(cur, radix: 16, uppercase: true) + ")\n"
            } else {
                s += "Monitor '\(m.name)': no DDC/CI answer\n"
            }
        }
        return s
    }
}

// ---------------------------------------------------------------- Switching

enum Switcher {
    static func status() -> String {
        var s = ""
        s += "Keyboard (PID " + String(format: "%04X", Config.keyboardPid) + "): " + (Bt.isConnected(pid: Config.keyboardPid) ? "connected" : "not connected") + "\n"
        s += "Mouse    (PID " + String(format: "%04X", Config.mousePid) + "): " + (Bt.isConnected(pid: Config.mousePid) ? "connected" : "not connected") + "\n"
        do {
            if let d = HidPP.find(pid: Config.mousePid) {
                let (n, cur) = try d.hostInfo()
                s += "  mouse is on Easy-Switch channel \(cur) of \(n)\n"
            } else { s += "  mouse HID++ interface: not found\n" }
        } catch { s += "  mouse HID++: \(error)\n" }
        s += Ddc.describe()
        if Config.pbpCheck {
            let pbp = Ddc.getVcp(Config.pbpCode)
            s += "PBP/PiP mode (VCP " + hex2(Config.pbpCode) + "): "
                + (pbp == nil ? "unknown" : (pbp == 0 ? "off" : "ON (0x" + String(pbp!, radix: 16, uppercase: true) + ") - monitor will not be switched")) + "\n"
        }
        s += "On keyboard disconnect: mouse -> channel \(Config.targetHost)" + (Config.switchMouse ? "" : " (off)")
            + ", monitor -> input 0x" + hex2(Config.monitorInput) + (Config.switchMonitor ? "" : " (off)") + "\n"
        return s
    }

    static func switchMouse(_ channel: Int) {
        do {
            guard let d = HidPP.find(pid: Config.mousePid) else { Log.write("mouse: not connected here, nothing to move"); return }
            try d.setHost(channel)
            Log.write("mouse: sent to channel \(channel)")
        } catch { Log.write("mouse: FAILED - \(error)") }
    }

    static func switchMonitor(_ input: Int) {
        if Ddc.setInput(input) == 0 { Log.write("monitor: no DDC/CI monitor accepted the input change") }
    }

    static func switchAll() {
        if Config.switchMouse { switchMouse(Config.targetHost) }
        if Config.switchMonitor && !pbpActive() { switchMonitor(Config.monitorInput) }
    }

    static var toggling = false

    // PBP off -> on.  PBP on -> off, then full screen on this Mac's own input.
    static func togglePbp() {
        if toggling { return }   // ignore repeat presses while busy
        toggling = true; defer { toggling = false }
        guard let pbp = Ddc.getVcp(Config.pbpCode) else { Log.write("toggle: monitor does not answer from this Mac"); return }
        if pbp == 0 {
            Log.write("toggle: PBP on")
            Ddc.setVcp(Config.pbpCode, Config.pbpOnValue)
            return
        }
        Log.write("toggle: PBP off, full screen on input 0x" + hex2(Config.ownInput))
        Ddc.setVcp(Config.pbpCode, 0)
        // The monitor re-syncs after a mode change; wait until it answers again.
        var input: Int? = nil
        for _ in 0..<20 where input == nil { usleep(250_000); input = Ddc.getVcp(Ddc.inputSelect) }
        if Config.ownInput > 0 && (input == nil || (input! & 0xFF) != Config.ownInput) { Ddc.setInput(Config.ownInput) }
    }

    static func pbpActive() -> Bool {
        guard Config.pbpCheck, let pbp = Ddc.getVcp(Config.pbpCode) else { return false }   // off or unreadable: switch as usual
        if pbp > 0 { Log.write("monitor: PBP/PiP is on (0x" + String(pbp, radix: 16, uppercase: true) + "), input left as it is"); return true }
        return false
    }
}

// ---------------------------------------------------------------- Global shortcut (Carbon hot key, needs no permission)

final class Hotkey {
    private var ref: EventHotKeyRef?
    private static var action: (() -> Void)?
    let registered: Bool

    static let keyCodes: [String: Int] = [
        "a": kVK_ANSI_A, "b": kVK_ANSI_B, "c": kVK_ANSI_C, "d": kVK_ANSI_D, "e": kVK_ANSI_E, "f": kVK_ANSI_F,
        "g": kVK_ANSI_G, "h": kVK_ANSI_H, "i": kVK_ANSI_I, "j": kVK_ANSI_J, "k": kVK_ANSI_K, "l": kVK_ANSI_L,
        "m": kVK_ANSI_M, "n": kVK_ANSI_N, "o": kVK_ANSI_O, "p": kVK_ANSI_P, "q": kVK_ANSI_Q, "r": kVK_ANSI_R,
        "s": kVK_ANSI_S, "t": kVK_ANSI_T, "u": kVK_ANSI_U, "v": kVK_ANSI_V, "w": kVK_ANSI_W, "x": kVK_ANSI_X,
        "y": kVK_ANSI_Y, "z": kVK_ANSI_Z,
        "0": kVK_ANSI_0, "1": kVK_ANSI_1, "2": kVK_ANSI_2, "3": kVK_ANSI_3, "4": kVK_ANSI_4,
        "5": kVK_ANSI_5, "6": kVK_ANSI_6, "7": kVK_ANSI_7, "8": kVK_ANSI_8, "9": kVK_ANSI_9,
        "f1": kVK_F1, "f2": kVK_F2, "f3": kVK_F3, "f4": kVK_F4, "f5": kVK_F5, "f6": kVK_F6, "f7": kVK_F7,
        "f8": kVK_F8, "f9": kVK_F9, "f10": kVK_F10, "f11": kVK_F11, "f12": kVK_F12, "f13": kVK_F13,
        "f14": kVK_F14, "f15": kVK_F15, "f16": kVK_F16, "f17": kVK_F17, "f18": kVK_F18, "f19": kVK_F19,
        "space": kVK_Space, "home": kVK_Home, "end": kVK_End,
    ]

    // spec like "Ctrl+Alt+Shift+P"; "Win"/"Cmd" both mean the Command key.
    init(_ spec: String, _ action: @escaping () -> Void) throws {
        var mods = 0
        var key: Int? = nil
        for part in spec.split(separator: "+") {
            let p = part.trimmingCharacters(in: .whitespaces).lowercased()
            switch p {
            case "ctrl", "control": mods |= controlKey
            case "alt", "option", "opt": mods |= optionKey
            case "shift": mods |= shiftKey
            case "cmd", "command", "win": mods |= cmdKey
            default:
                guard let k = Hotkey.keyCodes[p] else { throw HidPP.Failure(description: "unknown key '\(p)'") }
                key = k
            }
        }
        guard let k = key else { throw HidPP.Failure(description: "no key in shortcut") }
        Hotkey.action = action

        var type = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, _, _ in Hotkey.action?(); return noErr }, 1, &type, nil, nil)
        let id = EventHotKeyID(signature: OSType(0x4B564D46), id: 1)   // 'KVMF'
        registered = RegisterEventHotKey(UInt32(k), UInt32(mods), id, GetApplicationEventTarget(), 0, &ref) == noErr
    }
}

// ---------------------------------------------------------------- Menu bar app

final class App: NSObject, NSApplicationDelegate {
    static let agentLabel = "local.kvmfollow"
    static var agentPath: String { NSHomeDirectory() + "/Library/LaunchAgents/\(agentLabel).plist" }

    let work = DispatchQueue(label: "kvmfollow.work")   // DDC + HID++ run here, off the main thread
    var item: NSStatusItem!
    var autostartItem: NSMenuItem!
    var hotkey: Hotkey?
    var timer: Timer?
    var armed = false   // true once the keyboard has been seen connected; a drop then triggers the switch

    func applicationDidFinishLaunching(_ n: Notification) {
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.image = NSImage(systemSymbolName: "keyboard.badge.ellipsis", accessibilityDescription: "KvmFollow")
            ?? NSImage(systemSymbolName: "keyboard", accessibilityDescription: "KvmFollow")
        item.button?.toolTip = "KvmFollow"

        let menu = NSMenu()
        menu.addItem(withTitle: "Status…", action: #selector(showStatus), keyEquivalent: "").target = self
        menu.addItem(withTitle: "Switch now", action: #selector(switchNow), keyEquivalent: "").target = self
        menu.addItem(withTitle: "Toggle PBP / my screen", action: #selector(toggle), keyEquivalent: "").target = self
        menu.addItem(.separator())
        autostartItem = menu.addItem(withTitle: "Start at login", action: #selector(toggleAutostart), keyEquivalent: "")
        autostartItem.target = self
        autostartItem.state = FileManager.default.fileExists(atPath: App.agentPath) ? .on : .off
        menu.addItem(withTitle: "Open config", action: #selector(openConfig), keyEquivalent: "").target = self
        menu.addItem(withTitle: "Open log", action: #selector(openLog), keyEquivalent: "").target = self
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit", action: #selector(quit), keyEquivalent: "").target = self
        item.menu = menu

        // After sleep the keyboard reconnects late; that gap must not count as a switch.
        let ws = NSWorkspace.shared.notificationCenter
        ws.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in self?.armed = false }
        ws.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in self?.armed = false }

        // Ask for Input Monitoring now (needed to talk HID++ to the mouse), not at the first switch.
        if !IOHIDRequestAccess(kIOHIDRequestTypeListenEvent) {
            Log.write("Input Monitoring not granted yet - the mouse cannot be switched until it is")
        }

        work.async { Log.write("started - " + Switcher.status().replacingOccurrences(of: "\n", with: " | ")) }
        if !Config.toggleHotkey.isEmpty {
            do {
                hotkey = try Hotkey(Config.toggleHotkey) { [weak self] in self?.work.async { Switcher.togglePbp() } }
                Log.write("toggle shortcut \(Config.toggleHotkey)" + (hotkey!.registered ? " registered" : " NOT registered (taken by another app?)"))
            } catch { Log.write("toggle shortcut: bad value '\(Config.toggleHotkey)' - \(error)") }
        }
        timer = Timer.scheduledTimer(withTimeInterval: Double(Config.pollMs) / 1000, repeats: true) { [weak self] _ in self?.poll() }
    }

    func poll() {
        if Bt.isConnected(pid: Config.keyboardPid) { armed = true; return }
        if !armed { return }
        armed = false
        Log.write("keyboard left this Mac")
        work.async { Switcher.switchAll() }
    }

    @objc func showStatus() {
        work.async {
            let text = Switcher.status()
            DispatchQueue.main.async {
                let a = NSAlert()
                a.messageText = "KvmFollow"
                a.informativeText = text
                NSApp.activate(ignoringOtherApps: true)
                a.runModal()
            }
        }
    }

    @objc func switchNow() { work.async { Log.write("manual switch"); Switcher.switchAll() } }
    @objc func toggle() { work.async { Switcher.togglePbp() } }
    @objc func openConfig() { NSWorkspace.shared.open(URL(fileURLWithPath: Config.filePath)) }
    @objc func openLog() {
        if FileManager.default.fileExists(atPath: Log.filePath) { NSWorkspace.shared.open(URL(fileURLWithPath: Log.filePath)) }
    }
    @objc func quit() { NSApp.terminate(nil) }

    @objc func toggleAutostart() {
        let fm = FileManager.default
        if fm.fileExists(atPath: App.agentPath) {
            try? fm.removeItem(atPath: App.agentPath)
        } else {
            let exe = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath().path
            let plist: [String: Any] = [
                "Label": App.agentLabel,
                "ProgramArguments": [exe],
                "RunAtLoad": true,
                "ProcessType": "Interactive",
            ]
            try? fm.createDirectory(atPath: (App.agentPath as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            (plist as NSDictionary).write(toFile: App.agentPath, atomically: true)
        }
        autostartItem.state = fm.fileExists(atPath: App.agentPath) ? .on : .off
    }

    func applicationWillTerminate(_ n: Notification) { Log.write("stopped (clean exit)") }
}

// ---------------------------------------------------------------- Entry point

Config.load()
let args = Array(CommandLine.arguments.dropFirst())

if let cmd = args.first?.lowercased() {
    // Test commands, e.g.  ./KvmFollow --status
    Log.echo = true
    switch cmd {
    case "--status": print(Switcher.status(), terminator: "")
    case "--switch": Switcher.switchAll()
    case "--mouse" where args.count > 1: Switcher.switchMouse(Config.parseInt(args[1]) ?? Config.targetHost)
    case "--input" where args.count > 1: Switcher.switchMonitor(Config.parseInt(args[1]) ?? Config.monitorInput)
    case "--toggle": Switcher.togglePbp()
    default:
        print("usage: KvmFollow [--status | --switch | --mouse <channel 1-3> | --input <value, e.g. 0x11> | --toggle]")
        exit(1)
    }
    exit(0)
}

// Single instance: quit if another copy is already running.
let lockFd = open((NSTemporaryDirectory() as NSString).appendingPathComponent("KvmFollow.lock"), O_CREAT | O_RDWR, 0o600)
if lockFd < 0 || flock(lockFd, LOCK_EX | LOCK_NB) != 0 { exit(0) }

let app = NSApplication.shared
let delegate = App()
app.delegate = delegate
app.setActivationPolicy(.accessory)   // menu bar only, no Dock icon
app.run()
