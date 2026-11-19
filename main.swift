// BetterDisplayOSS — menu bar app with two features:
//  1. Brightness keys control the display under the mouse pointer
//     (built-in/Apple displays via DisplayServices, external via DDC/CI).
//  2. Disable / re-enable displays from the menu (private CGSConfigureDisplayEnabled).
import AppKit
import ApplicationServices
import IOKit
import ServiceManagement

// MARK: - Private API, resolved at runtime (not in the public SDK)

_ = dlopen("/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices", RTLD_NOW)
_ = dlopen("/System/Library/PrivateFrameworks/OSD.framework/OSD", RTLD_NOW)

func sym<T>(_ name: String) -> T {
    guard let p = dlsym(UnsafeMutableRawPointer(bitPattern: -2), name) else { fatalError("missing symbol \(name)") } // -2 = RTLD_DEFAULT
    return unsafeBitCast(p, to: T.self)
}

let CGSGetDisplayList: @convention(c) (UInt32, UnsafeMutablePointer<CGDirectDisplayID>?, UnsafeMutablePointer<UInt32>?) -> CGError = sym("CGSGetDisplayList")
let CGSConfigureDisplayEnabled: @convention(c) (CGDisplayConfigRef?, CGDirectDisplayID, Bool) -> CGError = sym("CGSConfigureDisplayEnabled")
let DSCanChangeBrightness: @convention(c) (CGDirectDisplayID) -> Bool = sym("DisplayServicesCanChangeBrightness")
let DSGetBrightness: @convention(c) (CGDirectDisplayID, UnsafeMutablePointer<Float>) -> Int32 = sym("DisplayServicesGetBrightness")
let DSSetBrightness: @convention(c) (CGDirectDisplayID, Float) -> Int32 = sym("DisplayServicesSetBrightness")
let AVCreate: @convention(c) (CFAllocator?, io_service_t) -> Unmanaged<CFTypeRef>? = sym("IOAVServiceCreateWithService")
let AVCopyEDID: @convention(c) (CFTypeRef, UnsafeMutablePointer<Unmanaged<CFData>?>) -> IOReturn = sym("IOAVServiceCopyEDID")
let AVReadI2C: @convention(c) (CFTypeRef, UInt32, UInt32, UnsafeMutableRawPointer, UInt32) -> IOReturn = sym("IOAVServiceReadI2C")
let AVWriteI2C: @convention(c) (CFTypeRef, UInt32, UInt32, UnsafeMutableRawPointer, UInt32) -> IOReturn = sym("IOAVServiceWriteI2C")

// MARK: - Pure helpers (covered by --selftest)

func ddcChecksum(_ bytes: [UInt8]) -> UInt8 { bytes.reduce(0x6E ^ 0x51, ^) }

func ddcSetPacket(vcp: UInt8, value: UInt16) -> [UInt8] {
    let b: [UInt8] = [0x84, 0x03, vcp, UInt8(value >> 8), UInt8(value & 0xFF)]
    return b + [ddcChecksum(b)]
}

func ddcGetPacket(vcp: UInt8) -> [UInt8] {
    let b: [UInt8] = [0x82, 0x01, vcp]
    return b + [ddcChecksum(b)]
}

/// Reply layout: [src, len, 0x02 (VCP reply), result, vcp, type, maxHi, maxLo, curHi, curLo, chk...]
func parseVCPReply(_ r: [UInt8], vcp: UInt8) -> (cur: Int, max: Int)? {
    guard r.count >= 10, r[2] == 0x02, r[3] == 0x00, r[4] == vcp else { return nil }
    let max = Int(r[6]) << 8 | Int(r[7]), cur = Int(r[8]) << 8 | Int(r[9])
    return max > 0 && cur <= max ? (cur, max) : nil
}

/// EDID bytes 8–9: manufacturer (big-endian), 10–11: product code (little-endian).
/// These equal CGDisplayVendorNumber / CGDisplayModelNumber.
func edidVendorModel(_ e: [UInt8]) -> (vendor: UInt32, model: UInt32)? {
    guard e.count >= 12 else { return nil }
    return (UInt32(e[8]) << 8 | UInt32(e[9]), UInt32(e[10]) | UInt32(e[11]) << 8)
}

func stepped(_ v: Float, up: Bool) -> Float { // 16 steps, snapped to grid like macOS
    min(1, max(0, ((v * 16).rounded() + (up ? 1 : -1)) / 16))
}

// MARK: - Displays

extension NSScreen {
    var displayID: CGDirectDisplayID {
        (deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? 0
    }
}

func displayUnderMouse() -> CGDirectDisplayID? {
    let p = NSEvent.mouseLocation
    return NSScreen.screens.first { NSMouseInRect(p, $0.frame, false) }?.displayID
}

/// All displays, including ones disabled via CGSConfigureDisplayEnabled.
/// CGSGetDisplayList also returns stale/virtual IDs with no vendor — skip those.
func allDisplayIDs() -> [CGDirectDisplayID] {
    var ids = [CGDirectDisplayID](repeating: 0, count: 32), n: UInt32 = 0
    guard CGSGetDisplayList(32, &ids, &n) == .success else { return [] }
    let active = activeDisplayIDs()
    return ids.prefix(Int(n)).filter { active.contains($0) || CGDisplayVendorNumber($0) != 0 }
}

func activeDisplayIDs() -> Set<CGDirectDisplayID> {
    var ids = [CGDirectDisplayID](repeating: 0, count: 32), n: UInt32 = 0
    guard CGGetActiveDisplayList(32, &ids, &n) == .success else { return [] }
    return Set(ids.prefix(Int(n)))
}

@discardableResult
func setDisplay(_ id: CGDirectDisplayID, enabled: Bool) -> Bool {
    var cfg: CGDisplayConfigRef?
    guard CGBeginDisplayConfiguration(&cfg) == .success else { return false }
    guard CGSConfigureDisplayEnabled(cfg, id, enabled) == .success else {
        CGCancelDisplayConfiguration(cfg)
        return false
    }
    return CGCompleteDisplayConfiguration(cfg, .permanently) == .success
}

// MARK: - DDC (Apple Silicon IOAVService)

func externalAVServices() -> [(service: CFTypeRef, edid: [UInt8])] {
    var iter = io_iterator_t()
    guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("DCPAVServiceProxy"), &iter) == KERN_SUCCESS else { return [] }
    defer { IOObjectRelease(iter) }
    var out: [(CFTypeRef, [UInt8])] = []
    while case let s = IOIteratorNext(iter), s != 0 {
        defer { IOObjectRelease(s) }
        let loc = IORegistryEntryCreateCFProperty(s, "Location" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? String
        guard loc == "External", let av = AVCreate(kCFAllocatorDefault, s)?.takeRetainedValue() else { continue }
        var e: Unmanaged<CFData>?
        let edid = AVCopyEDID(av, &e) == KERN_SUCCESS ? [UInt8]((e?.takeRetainedValue() as Data?) ?? Data()) : []
        out.append((av, edid))
    }
    return out
}

func i2cWrite(_ svc: CFTypeRef, _ bytes: [UInt8]) -> Bool {
    var b = bytes
    return b.withUnsafeMutableBytes { AVWriteI2C(svc, 0x37, 0x51, $0.baseAddress!, UInt32($0.count)) } == KERN_SUCCESS
}

func ddcRead(_ svc: CFTypeRef, vcp: UInt8) -> (cur: Int, max: Int)? {
    for _ in 0..<3 {
        usleep(10_000)
        guard i2cWrite(svc, ddcGetPacket(vcp: vcp)) else { continue }
        usleep(50_000)
        var r = [UInt8](repeating: 0, count: 12)
        guard r.withUnsafeMutableBytes({ AVReadI2C(svc, 0x37, 0x51, $0.baseAddress!, 12) }) == KERN_SUCCESS else { continue }
        if let v = parseVCPReply(r, vcp: vcp) { return v }
    }
    return nil
}

/// Returns false if the bus rejected the write (e.g. DDC blocked by a dock's MST hub).
func ddcWrite(_ svc: CFTypeRef, vcp: UInt8, value: Int) -> Bool {
    let p = ddcSetPacket(vcp: vcp, value: UInt16(clamping: value))
    var ok = false
    for _ in 0..<2 { usleep(10_000); ok = i2cWrite(svc, p) || ok } // some monitors drop the first write
    return ok
}

// MARK: - On-screen indicator (native macOS brightness HUD via private OSDManager)

enum OSD {
    private typealias ShowFn = @convention(c) (AnyObject, Selector, Int64, UInt32, UInt32, UInt32, UInt32, UInt32, Bool) -> Void
    private static let sel = NSSelectorFromString("showImage:onDisplayID:priority:msecUntilFade:filledChiclets:totalChiclets:locked:")
    private static let manager: NSObject? = {
        guard let cls = NSClassFromString("OSDManager") as? NSObject.Type,
              let m = cls.perform(NSSelectorFromString("sharedManager"))?.takeUnretainedValue() as? NSObject,
              m.responds(to: sel) else { return nil }
        return m
    }()

    /// Main thread only. level 0...1, drawn as 16 chiclets on the given display.
    static func brightness(_ id: CGDirectDisplayID, _ level: Float) {
        guard let m = manager else { return }
        let show = unsafeBitCast(m.method(for: sel), to: ShowFn.self)
        show(m, sel, 1 /* brightness icon */, id, 0x1F4, 1000, UInt32((level * 16).rounded()), 16, false)
    }
}

// MARK: - Brightness

final class Brightness {
    private(set) var ddc: [CGDirectDisplayID: CFTypeRef] = [:] // main thread only
    private var cache: [CGDirectDisplayID: (cur: Int, max: Int, at: Date)] = [:] // ddcQueue only
    private let ddcQueue = DispatchQueue(label: "ddc")

    func refresh() {
        let services = externalAVServices()
        let externals = activeDisplayIDs().filter { CGDisplayIsBuiltin($0) == 0 }
        var map: [CGDirectDisplayID: CFTypeRef] = [:]
        for id in externals {
            // ponytail: first EDID vendor+model match wins; two identical monitors need serial/port matching
            if let s = services.first(where: { edidVendorModel($0.edid).map { $0.vendor == CGDisplayVendorNumber(id) && $0.model == CGDisplayModelNumber(id) } ?? false }) {
                map[id] = s.service
            }
        }
        if map.isEmpty, externals.count == 1, services.count == 1 { map[externals.first!] = services[0].service }
        ddc = map.filter { !ddcDead.contains($0.key) }
        ddcQueue.async { self.cache.removeAll() }
        for (id, v) in soft { applySoft(id, v) } // reconfiguration resets gamma
    }

    private var ddcDead: Set<CGDirectDisplayID> = []          // main thread only
    private(set) var soft: [CGDirectDisplayID: Float] = [:]   // main thread only

    func step(_ id: CGDirectDisplayID, up: Bool) {
        if DSCanChangeBrightness(id) {
            var b: Float = 0
            _ = DSGetBrightness(id, &b)
            let v = stepped(b, up: up)
            _ = DSSetBrightness(id, v)
            OSD.brightness(id, v)
            return
        }
        guard let svc = ddc[id] else { return stepSoft(id, up: up) }
        ddcQueue.async {
            // Re-read if stale so changes made with the monitor's own buttons are picked up.
            // DDC read isn't universally supported, so assume mid-scale if it fails.
            let fresh = self.cache[id].flatMap { Date().timeIntervalSince($0.at) < 10 ? (cur: $0.cur, max: $0.max) : nil }
            let v = fresh ?? ddcRead(svc, vcp: 0x10) ?? (cur: 50, max: 100)
            let cur = Int((stepped(Float(v.cur) / Float(v.max), up: up) * Float(v.max)).rounded())
            if ddcWrite(svc, vcp: 0x10, value: cur) {
                self.cache[id] = (cur, v.max, Date())
                DispatchQueue.main.async { OSD.brightness(id, Float(cur) / Float(v.max)) }
            } else {
                DispatchQueue.main.async { // DDC unusable on this link: switch to software dimming for good
                    self.ddcDead.insert(id)
                    self.ddc[id] = nil
                    self.stepSoft(id, up: up)
                }
            }
        }
    }

    /// Software dimming via the gamma table (what BetterDisplay falls back to without DDC).
    func stepSoft(_ id: CGDirectDisplayID, up: Bool) {
        let v = max(0.1, stepped(soft[id] ?? 1, up: up)) // ponytail: 10% floor so the screen never goes black
        soft[id] = v
        applySoft(id, v)
        OSD.brightness(id, v)
    }

    private func applySoft(_ id: CGDirectDisplayID, _ v: Float) {
        CGSetDisplayTransferByFormula(id, 0, v, 1, 0, v, 1, 0, v, 1)
    }
}

let brightness = Brightness()
var eventTap: CFMachPort?

let tapCallback: CGEventTapCallBack = { _, type, event, _ in
    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
        if let t = eventTap { CGEvent.tapEnable(tap: t, enable: true) }
        return Unmanaged.passUnretained(event)
    }
    guard type.rawValue == 14, // NX_SYSDEFINED
          let ns = NSEvent(cgEvent: event), ns.subtype.rawValue == 8 // NX_SUBTYPE_AUX_CONTROL_BUTTONS
    else { return Unmanaged.passUnretained(event) }
    let key = (ns.data1 >> 16) & 0xFFFF // NX_KEYTYPE_BRIGHTNESS_UP = 2, DOWN = 3
    guard key == 2 || key == 3, let id = displayUnderMouse()
    else { return Unmanaged.passUnretained(event) } // let macOS handle it
    if (ns.data1 >> 8) & 0xFF == 0x0A { brightness.step(id, up: key == 2) } // key down (incl. repeat)
    return nil // swallow so macOS doesn't also change the built-in display
}

func startEventTap() -> Bool {
    guard eventTap == nil else { return true }
    guard let t = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
                                    eventsOfInterest: CGEventMask(1 << 14), callback: tapCallback, userInfo: nil)
    else { return false }
    eventTap = t
    CFRunLoopAddSource(CFRunLoopGetMain(), CFMachPortCreateRunLoopSource(nil, t, 0), .commonModes)
    CGEvent.tapEnable(tap: t, enable: true)
    return true
}

// MARK: - Menu bar

final class App: NSObject, NSApplicationDelegate, NSMenuDelegate {
    let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    var names: [CGDirectDisplayID: String] = [:]
    var disabledByUs: Set<CGDirectDisplayID> = []

    func applicationDidFinishLaunching(_ n: Notification) {
        statusItem.button?.image = NSImage(systemSymbolName: "display", accessibilityDescription: "Displays")
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu
        brightness.refresh()
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { _ in
            brightness.refresh()
        }
        NSLog("BetterDisplayOSS: accessibility=\(AXIsProcessTrusted()) inputMonitoring=\(CGPreflightListenEventAccess())")
        if !startEventTap() {
            // Active keyboard taps need Accessibility; recent macOS also gates them on Input Monitoring.
            AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
            if !CGPreflightListenEventAccess() { CGRequestListenEventAccess() }
            Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { t in if startEventTap() { t.invalidate() } }
        }
    }

    func applicationWillTerminate(_ n: Notification) {
        for id in disabledByUs { setDisplay(id, enabled: true) }
        CGDisplayRestoreColorSyncSettings() // undo software dimming
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        for s in NSScreen.screens { names[s.displayID] = s.localizedName }
        let active = activeDisplayIDs()
        for id in allDisplayIDs() {
            let on = active.contains(id)
            let title = names[id] ?? (CGDisplayIsBuiltin(id) != 0 ? "Built-in Display" : "Display \(id)")
            let item = NSMenuItem(title: title, action: #selector(toggle(_:)), keyEquivalent: "")
            item.target = self
            item.tag = Int(id)
            item.state = on ? .on : .off
            if on && active.count == 1 { item.action = nil } // never disable the last screen
            menu.addItem(item)
        }
        menu.addItem(.separator())
        if eventTap == nil {
            let ax = NSMenuItem(title: "Grant Accessibility for Brightness Keys…", action: #selector(openAccessibility), keyEquivalent: "")
            ax.target = self
            menu.addItem(ax)
        }
        let login = NSMenuItem(title: "Launch at Login", action: #selector(toggleLaunchAtLogin), keyEquivalent: "")
        login.target = self
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        menu.addItem(login)
        let quit = NSMenuItem(title: "Quit (re-enables displays)", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        menu.addItem(quit)
    }

    @objc func toggle(_ item: NSMenuItem) {
        let id = CGDirectDisplayID(item.tag), enable = item.state == .off
        if !enable && CGDisplayIsBuiltin(id) != 0 {
            let a = NSAlert()
            a.messageText = "Disable the built-in display?"
            a.informativeText = "On some Macs (e.g. M3) the built-in display may not come back until restart."
            a.addButton(withTitle: "Disable")
            a.addButton(withTitle: "Cancel")
            NSApp.activate(ignoringOtherApps: true)
            guard a.runModal() == .alertFirstButtonReturn else { return }
        }
        guard setDisplay(id, enabled: enable) else { NSSound.beep(); return }
        if enable { disabledByUs.remove(id) } else { disabledByUs.insert(id) }
    }

    @objc func toggleLaunchAtLogin() {
        do {
            if SMAppService.mainApp.status == .enabled { try SMAppService.mainApp.unregister() }
            else { try SMAppService.mainApp.register() }
        } catch {
            NSLog("BetterDisplayOSS: launch at login failed: \(error)")
            NSSound.beep()
        }
    }

    @objc func openAccessibility() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
    }
}

// MARK: - Entry

switch CommandLine.arguments.dropFirst().first {
case "--selftest":
    precondition(ddcSetPacket(vcp: 0x10, value: 50) == [0x84, 0x03, 0x10, 0x00, 0x32, 0x9A])
    precondition(ddcGetPacket(vcp: 0x10) == [0x82, 0x01, 0x10, 0x6E ^ 0x51 ^ 0x82 ^ 0x01 ^ 0x10])
    let reply: [UInt8] = [0x6E, 0x88, 0x02, 0x00, 0x10, 0x00, 0x00, 0x64, 0x00, 0x4B, 0x00, 0x00]
    precondition(parseVCPReply(reply, vcp: 0x10)! == (75, 100))
    precondition(parseVCPReply(reply, vcp: 0x12) == nil)
    var bad = reply; bad[3] = 0x01
    precondition(parseVCPReply(bad, vcp: 0x10) == nil)
    let edid: [UInt8] = [0, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0, 0x10, 0xAC, 0x68, 0xA2] // DELL P2425
    precondition(edidVendorModel(edid)! == (0x10AC, 0xA268))
    precondition(stepped(0.5, up: true) == 0.5625 && stepped(0.02, up: false) == 0 && stepped(1, up: true) == 1)
    print("selftest ok")
case "--probe":
    let active = activeDisplayIDs()
    for id in allDisplayIDs() {
        print("display \(id) active=\(active.contains(id)) builtin=\(CGDisplayIsBuiltin(id) != 0) vendor=0x\(String(CGDisplayVendorNumber(id), radix: 16)) model=0x\(String(CGDisplayModelNumber(id), radix: 16)) displayServices=\(DSCanChangeBrightness(id))")
    }
    for s in externalAVServices() { print("external AV service edid vendor/model:", edidVendorModel(s.edid).map { "0x\(String($0.vendor, radix: 16))/0x\(String($0.model, radix: 16))" } ?? "none") }
    brightness.refresh()
    for (id, svc) in brightness.ddc { print("ddc display \(id) brightness:", ddcRead(svc, vcp: 0x10).map { "\($0.cur)/\($0.max)" } ?? "read failed") }
default:
    let app = NSApplication.shared
    let delegate = App()
    app.delegate = delegate
    app.setActivationPolicy(.accessory)
    app.run()
}
