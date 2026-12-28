import Foundation
import IOKit.hid

// URX Core M1 over the 2.4G receiver, USB cable or Bluetooth, Rongyuan protocol. Byte layouts: see PROTOCOL.md.

enum MouseError: LocalizedError {
    case notFound, asleep, notReady, noReply, noPermission, io(IOReturn)

    var errorDescription: String? {
        switch self {
        case .notFound: "Mouse not connected"
        case .asleep: "Mouse is asleep. Move it and refresh."
        case .notReady: "Receiver busy, try again"
        case .noReply: "No reply from mouse"
        case .noPermission: "Allow CoreM1 in System Settings › Privacy & Security › Input Monitoring, then refresh."
        case .io(let r): String(format: "HID error 0x%08x", r)
        }
    }
}

/// [cmd, args…, checksum] + payload from byte 8; checksum = ~sum(bytes 0..6).
func packet(_ head: [UInt8], payload: [UInt8] = []) -> [UInt8] {
    var p = [UInt8](repeating: 0, count: 64)
    p.replaceSubrange(0..<head.count, with: head)
    p[7] = ~p[0..<7].reduce(0, &+)
    p.replaceSubrange(8..<8 + payload.count, with: payload)
    return p
}

/// Bluetooth output report: [report ID 6, msg…] padded to 66. Commands go as [0x55, cmd]; 0x77 (info) goes raw.
func btReport(_ msg: [UInt8]) -> [UInt8] {
    let p = [6] + msg.prefix(65)
    return p + [UInt8](repeating: 0, count: 66 - p.count)
}

/// Input report 6 without the report-ID byte macOS may leave in front (no reply starts with 6).
func btReply(_ raw: [UInt8]) -> [UInt8] { raw.first == 6 ? Array(raw.dropFirst()) : raw }

let pollingRates: [(hz: Int, code: UInt8)] = [(125, 8), (250, 4), (500, 2), (1000, 1)]

/// Sleep timer choices in seconds (mouse takes 0…18 h, 0 = never).
let standbyChoices = [30, 60, 120, 300, 600, 1800, 3600, 0]

/// Low-battery notification levels: the level to announce now, given the lowest already announced (100 = none).
func lowBatteryAlert(battery b: Int, announced: Int) -> Int? {
    [10, 20].first { b <= $0 && $0 < announced }
}

/// 0x06 = 2.4G timer, 0x07 = Bluetooth timer; seconds as u16 LE.
func standbyPacket(bluetooth: Bool, seconds s: Int) -> [UInt8] {
    packet([bluetooth ? 0x07 : 0x06, UInt8(s & 0xFF), UInt8(s >> 8)])
}

struct Settings: Equatable {
    var pollCode: UInt8
    var angleSnap: Bool
    var ripple: Bool
    var lowLatency: Bool
    var standby24g: Int   // seconds idle before sleep, 0 = never
    var standbyBt: Int
    var debounce: Int     // click debounce level 1–10
    var scrollRelease: Int // emulated scroll release delay, ms 1–255
    var dpi: [Int]        // 8 slots, 0 = disabled
    var active: Int
    var colors: [UInt8]   // 24 bytes of slot colours, sent back untouched

    init(params p: [UInt8], dpi d: [UInt8]) {
        debounce = Int(p[9])
        scrollRelease = Int(p[10])
        standby24g = Int(p[11]) | Int(p[12]) << 8
        standbyBt = Int(p[13]) | Int(p[14]) << 8
        pollCode = p[15]
        angleSnap = p[17] != 0
        ripple = p[18] != 0
        lowLatency = p[40] != 0
        dpi = (0..<8).map { Int(d[8 + 2 * $0]) | Int(d[9 + 2 * $0]) << 8 }
        active = Int(d[2])
        colors = Array(d[40..<64])
    }

    var dpiPacket: [UInt8] {
        var pl = [UInt8](repeating: 0, count: 56)
        for (i, v) in dpi.enumerated() { // X at payload 0, Y at 16 (no split DPI, Y = X)
            pl[2 * i] = UInt8(v & 0xFF); pl[2 * i + 1] = UInt8(v >> 8)
            pl[16 + 2 * i] = UInt8(v & 0xFF); pl[17 + 2 * i] = UInt8(v >> 8)
        }
        pl.replaceSubrange(32..<56, with: colors)
        return packet([0x10, 0, UInt8(active), 8], payload: pl)
    }
}

/// How the mouse is connected, in the order we look for it. If the mouse is on Bluetooth
/// the dongle just reports it disconnected, so Bluetooth goes before the dongle.
enum Link: CaseIterable {
    case wired, bluetooth, dongle

    var name: String {
        switch self {
        case .wired: "USB"
        case .bluetooth: "Bluetooth"
        case .dongle: "2.4 GHz"
        }
    }

    var matching: [String: Int] {
        let (pid, page, usage) = switch self {
        case .wired: (0x5043, 0xFFFF, 2)      // vendor interface
        case .bluetooth: (0x503C, 1, 6)       // one device for everything; vendor collection is report 6
        case .dongle: (0x5045, 0xFFFF, 2)     // vendor interface
        }
        return [kIOHIDVendorIDKey: 0x3151, kIOHIDProductIDKey: pid,
                kIOHIDPrimaryUsagePageKey: page, kIOHIDPrimaryUsageKey: usage]
    }
}

/// One open handle on the mouse, however it's connected. Blocking; keep it off the main thread,
/// and create, use and drop it on one thread (Bluetooth replies arrive on that thread's run loop).
final class Receiver {
    let link: Link
    private let dev: IOHIDDevice
    private var inBuf: UnsafeMutablePointer<UInt8>? // Bluetooth input-report buffer
    private var inbox: [[UInt8]] = []               // Bluetooth input reports not yet looked at

    init() throws {
        let mgr = IOHIDManagerCreate(kCFAllocatorDefault, 0)
        var hit: (IOHIDDevice, Link)?
        for l in Link.allCases where hit == nil {
            IOHIDManagerSetDeviceMatching(mgr, l.matching as CFDictionary)
            hit = (IOHIDManagerCopyDevices(mgr) as? Set<IOHIDDevice>)?.first.map { ($0, l) }
        }
        guard let hit else { throw MouseError.notFound }
        let r = IOHIDDeviceOpen(hit.0, 0)
        if r == IOReturn(bitPattern: 0xE000_02E2) { // kIOReturnNotPermitted: Bluetooth device has a keyboard collection
            IOHIDRequestAccess(kIOHIDRequestTypeListenEvent)
            throw MouseError.noPermission
        }
        guard r == kIOReturnSuccess else { throw MouseError.io(r) }
        dev = hit.0
        link = hit.1

        if link == .bluetooth {
            let buf = UnsafeMutablePointer<UInt8>.allocate(capacity: 128)
            inBuf = buf
            IOHIDDeviceRegisterInputReportCallback(dev, buf, 128, { ctx, _, _, _, id, report, len in
                guard id == 6, let ctx else { return }
                let me = Unmanaged<Receiver>.fromOpaque(ctx).takeUnretainedValue()
                me.inbox.append(Array(UnsafeBufferPointer(start: report, count: len)))
            }, Unmanaged.passUnretained(self).toOpaque())
            IOHIDDeviceScheduleWithRunLoop(dev, CFRunLoopGetCurrent(), CFRunLoopMode.defaultMode.rawValue)
        }
    }

    deinit {
        if inBuf != nil { IOHIDDeviceUnscheduleFromRunLoop(dev, CFRunLoopGetCurrent(), CFRunLoopMode.defaultMode.rawValue) }
        IOHIDDeviceClose(dev, 0)
        inBuf?.deallocate()
    }

    private func pause(_ ms: UInt32) { usleep(ms * 1000) }

    // Wired and dongle: 64-byte feature report, ID 0.
    private func set(_ head: [UInt8]) throws {
        let p = head + [UInt8](repeating: 0, count: 64 - head.count)
        let r = IOHIDDeviceSetReport(dev, kIOHIDReportTypeFeature, 0, p, p.count)
        guard r == kIOReturnSuccess else { throw MouseError.io(r) }
    }

    private func get() throws -> [UInt8] {
        var b = [UInt8](repeating: 0, count: 64)
        var len = b.count // macOS reports 65 back, data still starts at byte 0
        let r = IOHIDDeviceGetReport(dev, kIOHIDReportTypeFeature, 0, &b, &len)
        guard r == kIOReturnSuccess else { throw MouseError.io(r) }
        return b
    }

    /// Bluetooth: send output report 6, then wait up to 2 s for the input report `wants` picks.
    /// No `wants` = a write, which gets no reply.
    private func bt(_ msg: [UInt8], wants: (([UInt8]) -> Bool)?) throws -> [UInt8] {
        CFRunLoopRunInMode(.defaultMode, 0.1, false) // drain stale reports; the hub waits 100 ms here too
        inbox.removeAll()
        let p = btReport(msg)
        let r = IOHIDDeviceSetReport(dev, kIOHIDReportTypeOutput, 6, p, p.count)
        guard r == kIOReturnSuccess else { throw MouseError.io(r) }
        guard let wants else { pause(30); return [] }
        let deadline = Date() + 2
        while Date() < deadline {
            CFRunLoopRunInMode(.defaultMode, 0.05, true)
            for raw in inbox {
                let b = btReply(raw)
                if b.first == 0x88 { throw MouseError.asleep } // low-power mode
                if wants(b) { return b }
            }
            inbox.removeAll()
        }
        throw MouseError.noReply
    }

    /// Dongle only. [0] reply ready, [2] mouse battery, [4] mouse disconnected, [5] ready for a command.
    func status() throws -> [UInt8] {
        pause(10); try set([0xF7]); pause(10)
        return try get()
    }

    /// nil = not known right now (mouse asleep, or on the cable, where no battery read is known).
    func battery() throws -> Int? {
        switch link {
        case .dongle:
            let s = try status()
            return s[4] == 0 ? min(Int(s[2]), 100) : nil
        case .bluetooth:
            return min(Int(try bt([0x77], wants: { $0.count > 1 && $0[0] == 0x77 })[1]), 100)
        case .wired:
            return nil // no known wired battery read: 0x8A over the cable replies with zeros (2026-12-28)
        }
    }

    private func waitFor(_ flag: Int) throws -> Bool {
        for _ in 0..<5 {
            pause(100)
            let s = try status()
            if s[4] == 1 { throw MouseError.asleep }
            if s[flag] == 1 { return true }
        }
        return false
    }

    /// Writes (cmd < 0x80) get no reply; reads return the 64-byte reply.
    @discardableResult
    func send(_ cmd: [UInt8]) throws -> [UInt8] {
        let read = cmd[0] >= 0x80
        let reply: [UInt8]
        switch link {
        case .dongle:
            guard try waitFor(5) else { throw MouseError.notReady }
            pause(10); try set([0xF6, 0x05]); pause(10); try set(cmd)
            if !read { pause(30); return [] }
            guard try waitFor(0) else { throw MouseError.noReply }
            pause(10); try set([0xFC]); pause(10)
            reply = try get()
        case .wired:
            pause(10); try set(cmd)
            if !read { pause(30); return [] }
            pause(10)
            reply = try get()
        case .bluetooth:
            guard read else { return try bt([0x55] + cmd, wants: nil) }
            let b = try bt([0x55] + cmd, wants: { $0.starts(with: [0x55, cmd[0]]) })
            reply = Array((b + [UInt8](repeating: 0, count: 65))[1..<65]) // unwrap to the 64-byte reply
        }
        guard reply[0] == cmd[0] else { throw MouseError.noReply } // a stale reply must never be read as settings
        return reply
    }

    /// Firmware as the hub shows it. Bluetooth: info 0x77, byte 3 then byte 2 ("100"); its 0x8F reply has
    /// zeros there. Otherwise device info 0x8F, byte 8 then byte 7 ("005").
    func firmware() throws -> String {
        if link == .bluetooth {
            let b = try bt([0x77], wants: { $0.count > 3 && $0[0] == 0x77 })
            return b[3] == 0 ? "\(b[2])" : "\(b[3])" + String(format: "%02d", b[2])
        }
        let b = try send(packet([0x8F]))
        return "\(b[8])" + String(format: "%02d", b[7])
    }

    // ponytail: profile 0 only (the one in use); read 0x82 and pass it here if profiles matter.
    func readSettings() throws -> Settings {
        Settings(params: try send(packet([0x9F, 0])), dpi: try send(packet([0x90, 0])))
    }
}

/// Listens to the mouse's own movement reports for 5 s (sends nothing) and prints the rate per connection.
/// Browsers batch moves to the display refresh, so this is the only way to see the real rate.
func measureRate() {
    final class Log { var stamps: [Int: [UInt64]] = [:] } // product ID → report times (mach ticks)
    let log = Log()
    let mgr = IOHIDManagerCreate(kCFAllocatorDefault, 0)
    IOHIDManagerSetDeviceMatching(mgr, [kIOHIDVendorIDKey: 0x3151] as CFDictionary)
    IOHIDManagerRegisterInputReportWithTimeStampCallback(mgr, { ctx, _, sender, _, id, _, _, ts in
        guard let ctx, let sender else { return }
        let dev = Unmanaged<IOHIDDevice>.fromOpaque(sender).takeUnretainedValue()
        let pid = IOHIDDeviceGetProperty(dev, kIOHIDProductIDKey as CFString) as? Int ?? 0
        if pid == 0x503C && id == 6 { return } // Bluetooth vendor replies, not movement
        Unmanaged<Log>.fromOpaque(ctx).takeUnretainedValue().stamps[pid, default: []].append(ts)
    }, Unmanaged.passUnretained(log).toOpaque())
    IOHIDManagerScheduleWithRunLoop(mgr, CFRunLoopGetCurrent(), CFRunLoopMode.defaultMode.rawValue)
    IOHIDManagerOpen(mgr, 0)
    print("Move the mouse fast in circles for 5 seconds…")
    CFRunLoopRunInMode(.defaultMode, 5, false)
    IOHIDManagerClose(mgr, 0)

    var tb = mach_timebase_info()
    mach_timebase_info(&tb)
    for (pid, ts) in log.stamps {
        let name = Link.allCases.first { $0.matching[kIOHIDProductIDKey] == pid }?.name ?? String(format: "0x%04x", pid)
        let t = ts.sorted() // several interfaces can interleave
        let gaps = zip(t.dropFirst(), t).map { Double($0 - $1) * Double(tb.numer) / Double(tb.denom) / 1e6 } // ms
        let moving = gaps.filter { $0 < 50 } // drop pauses; Bluetooth bursts still average out
        let hz = moving.isEmpty ? 0 : Double(moving.count) / (moving.reduce(0, +) / 1000)
        print("\(name): \(Int(hz.rounded())) reports/s while moving (\(t.count) reports)")
    }
    if log.stamps.isEmpty { print("No reports. Was the mouse moving?") }
}

/// Read-only: prints link, battery and settings.
func dump() {
    do {
        let r = try Receiver()
        print("link:", r.link)
        print("firmware:", try r.firmware())
        print("battery:", try r.battery().map { "\($0)%" } ?? "unknown")
        print(try r.readSettings())
    } catch {
        print(error.localizedDescription)
    }
}

/// Packet builders vs bytes from the hub's rt.wasm, and parsing vs live replies from this mouse. No device I/O.
func selfTest() {
    func h(_ s: String) -> [UInt8] {
        let b = s.split(separator: " ").map { UInt8($0, radix: 16)! }
        return b + [UInt8](repeating: 0, count: 64 - b.count)
    }
    precondition(packet([0x08, 1]) == h("08 01 00 00 00 00 00 f6"))
    precondition(packet([0x08, 8]) == h("08 08 00 00 00 00 00 ef"))
    precondition(packet([0x12, 1]) == h("12 01 00 00 00 00 00 ec"))
    precondition(packet([0x9F, 0]) == h("9f 00 00 00 00 00 00 60"))

    let params = h("9f 00 00 00 00 00 00 60 00 03 03 1e 00 1e 00 02 00 00 01 01 02 01 01 01 01 01 01 01")
    let dpi = h("90 00 00 08 00 00 00 6f 40 06 00 00 00 00 00 00 00 00 00 00 00 00 00 00 40 06 00 00 00 00 00 00 "
              + "00 00 00 00 00 00 00 00 ff 00 00 00 ff 00 00 00 ff ff ff 00 00 ff ff ff 00 ff ff 80 ff ff ff ff")
    var s = Settings(params: params, dpi: dpi)
    precondition(s.pollCode == 2 && s.active == 0 && s.dpi == [1600, 0, 0, 0, 0, 0, 0, 0])
    precondition(s.standby24g == 30 && s.standbyBt == 30 && s.debounce == 3 && s.scrollRelease == 3)
    precondition(lowBatteryAlert(battery: 19, announced: 100) == 20 && lowBatteryAlert(battery: 18, announced: 20) == nil)
    precondition(lowBatteryAlert(battery: 9, announced: 20) == 10 && lowBatteryAlert(battery: 5, announced: 100) == 10)
    precondition(lowBatteryAlert(battery: 50, announced: 100) == nil)
    precondition(standbyPacket(bluetooth: false, seconds: 300) == h("06 2c 01 00 00 00 00 cc"))
    precondition(standbyPacket(bluetooth: true, seconds: 64800) == h("07 20 fd 00 00 00 00 db"))
    precondition(s.dpiPacket[8...] == dpi[8...]) // write payload round-trips the read
    precondition(s.dpiPacket[0..<8] == h("10 00 00 08 00 00 00 e7")[0..<8])

    s.dpi = [400, 800, 1600, 3200, 0, 0, 0, 0]
    s.colors = [UInt8](repeating: 0, count: 24)
    precondition(s.dpiPacket == h("10 00 00 08 00 00 00 e7 90 01 20 03 40 06 80 0c 00 00 00 00 00 00 00 00 90 01 20 03 40 06 80 0c"))

    // Bluetooth framing (hub buildBtWrap / buildBtGetInfo / unwrapBtResponse).
    precondition(btReport([0x55] + packet([0x9F, 0])) == [6, 0x55] + h("9f 00 00 00 00 00 00 60"))
    precondition(btReport([0x77]) == [6, 0x77] + [UInt8](repeating: 0, count: 64))
    precondition(btReply([6, 0x55, 0x9F]) == [0x55, 0x9F] && btReply([0x55, 0x9F]) == [0x55, 0x9F])
}
