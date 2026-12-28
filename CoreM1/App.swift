import ServiceManagement
import SwiftUI
import UserNotifications

@main enum Launcher {
    static func main() {
        let args = CommandLine.arguments
        if args.contains("--selftest") { selfTest(); print("selftest ok"); return }
        if args.contains("--dump") { dump(); return }
        if args.contains("--rate") { measureRate(); return }
        CoreM1App.main()
    }
}

private let hidQueue = DispatchQueue(label: "corem1.hid") // serialises all HID traffic

private func hid<T>(_ work: @escaping () throws -> T) async throws -> T {
    try await withCheckedThrowingContinuation { c in hidQueue.async { c.resume(with: Result { try work() }) } }
}

@MainActor @Observable final class Model {
    var battery: Int?
    var settings: Settings?   // last read from the mouse
    var draft: Settings?      // what the panel shows/edits
    var busy = false
    var message: String?
    var link: Link?           // how the mouse was connected last time we talked to it
    var firmware: (link: Link, version: String)? // differs per link; re-read when the link changes
    var launchAtLogin = SMAppService.mainApp.status == .enabled
    private var announced = 100 // lowest low-battery level already notified, 100 = none

    var wired: Bool { link == .wired } // no battery read over the cable
    var batteryText: String { wired ? "USB" : battery.map { "\($0)%" } ?? "–" }
    var firmwareText: String? { firmware?.link == link ? firmware?.version : nil }

    init() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
        Task {
            while true {
                await refreshBattery()
                try? await Task.sleep(for: .seconds(60))
            }
        }
    }

    var dpiDirty: Bool { draft?.dpi != settings?.dpi || draft?.active != settings?.active }

    func refreshBattery() async {
        // Keep the last known value while the mouse sleeps or nothing is connected.
        guard let r = try? await hid({ () throws -> (Link, Int?) in
            let r = try Receiver()
            return (r.link, try r.battery())
        }) else { return }
        link = r.0
        if let b = r.1 {
            battery = b
            warnIfLow(b)
        }
    }

    /// One notification at 20% and one at 10%; re-armed once the battery is back above 30%.
    private func warnIfLow(_ b: Int) {
        if b >= 30 { announced = 100 }
        guard let level = lowBatteryAlert(battery: b, announced: announced) else { return }
        announced = level
        let c = UNMutableNotificationContent()
        c.title = "Mouse battery low"
        c.body = "URX Core M1 is at \(b)%."
        c.sound = .default
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "battery", content: c, trigger: nil))
    }

    func setLaunchAtLogin(_ on: Bool) {
        do { try on ? SMAppService.mainApp.register() : SMAppService.mainApp.unregister() }
        catch { message = error.localizedDescription }
        if SMAppService.mainApp.status == .requiresApproval {
            message = "Allow CoreM1 in System Settings › General › Login Items."
        }
        launchAtLogin = SMAppService.mainApp.status == .enabled
    }

    /// Optionally write one command, then re-read so the panel shows what the mouse actually has.
    private func perform(_ write: [UInt8]? = nil) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        do {
            let known = firmware?.link
            let (l, s, fw) = try await hid { () throws -> (Link, Settings, String?) in
                let r = try Receiver()
                if let write { try r.send(write) }
                return (r.link, try r.readSettings(), r.link == known ? nil : (try? r.firmware()))
            }
            link = l
            if let fw { firmware = (l, fw) }
            settings = s
            draft = s
            message = nil
        } catch {
            message = error.localizedDescription
            draft = settings
        }
    }

    func load() async { await perform() }
    func apply(_ cmd: [UInt8]) { Task { await perform(cmd) } }

    func applyDPI() {
        guard var d = draft else { return }
        d.dpi = d.dpi.map { $0 == 0 ? 0 : min(max(($0 + 25) / 50 * 50, 50), 24000) }
        guard d.dpi[d.active] != 0 else { message = "The active slot must be enabled"; return }
        apply(d.dpiPacket)
    }
}

struct CoreM1App: App {
    @State private var model = Model()

    var body: some Scene {
        MenuBarExtra {
            Panel(model: model)
        } label: {
            HStack {
                Image(systemName: "computermouse")
                Text(model.batteryText)
            }
        }
        .menuBarExtraStyle(.window)
    }
}

struct Panel: View {
    @Bindable var model: Model

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                VStack(alignment: .leading) {
                    Text("URX Core M1").font(.headline)
                    if let l = model.link {
                        Text("Connected via \(l.name)" + (model.firmwareText.map { " · firmware \($0)" } ?? ""))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                Spacer()
                if model.busy { ProgressView().controlSize(.small) }
                Label(model.batteryText, systemImage: model.wired ? "cable.connector" : "battery.100")
            }

            if let d = Binding($model.draft) {
                controls(d).disabled(model.busy)
            } else if !model.busy {
                Text("No settings loaded").foregroundStyle(.secondary)
            }

            if let m = model.message {
                Text(m).font(.caption).foregroundStyle(.orange)
            }

            Toggle("Launch at login", isOn: Binding(get: { model.launchAtLogin }, set: { model.setLaunchAtLogin($0) }))

            Divider()
            HStack {
                Button("Refresh") { Task { await model.refreshBattery(); await model.load() } }
                Spacer()
                Button("Quit") { NSApplication.shared.terminate(nil) }
            }
        }
        .padding()
        .frame(width: 320)
        .onAppear { Task { await model.load() } }
    }

    /// Binding that sends a command to the mouse whenever the user changes it.
    private func live<T>(_ b: Binding<T>, _ cmd: @escaping (T) -> [UInt8]) -> Binding<T> {
        Binding(get: { b.wrappedValue }, set: { b.wrappedValue = $0; model.apply(cmd($0)) })
    }

    private func sleepPicker(_ label: String, _ b: Binding<Int>, bluetooth: Bool) -> some View {
        let v = b.wrappedValue
        return Picker(label, selection: live(b) { standbyPacket(bluetooth: bluetooth, seconds: $0) }) {
            ForEach(standbyChoices.contains(v) ? standbyChoices : [v] + standbyChoices, id: \.self) { s in
                Text(s == 0 ? "Never" : Duration.seconds(s).formatted(.units(allowed: [.hours, .minutes, .seconds], width: .abbreviated)))
                    .tag(s)
            }
        }
    }

    @ViewBuilder private func controls(_ d: Binding<Settings>) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Polling rate (Hz)").font(.subheadline.bold())
            Picker("Polling rate", selection: live(d.pollCode) { packet([0x08, $0]) }) {
                ForEach(pollingRates, id: \.code) { Text(verbatim: "\($0.hz)").tag($0.code) } // no "1,000"
            }
            .pickerStyle(.segmented)
            .labelsHidden()
        }

        VStack(alignment: .leading, spacing: 4) {
            Text("DPI").font(.subheadline.bold())
            ForEach(0..<8, id: \.self) { i in
                HStack {
                    Button { d.wrappedValue.active = i } label: {
                        Image(systemName: d.wrappedValue.active == i ? "largecircle.fill.circle" : "circle")
                    }
                    .buttonStyle(.plain)
                    .disabled(d.wrappedValue.dpi[i] == 0)
                    .accessibilityLabel("Make slot \(i + 1) active")

                    Text("Slot \(i + 1)").frame(width: 50, alignment: .leading)
                    if d.wrappedValue.dpi[i] == 0 {
                        Text("Off").foregroundStyle(.secondary)
                    } else {
                        TextField("DPI", value: d.dpi[i], format: .number.grouping(.never))
                            .frame(width: 70)
                    }
                    Spacer()
                    Toggle("Slot \(i + 1) enabled", isOn: Binding(
                        get: { d.wrappedValue.dpi[i] != 0 },
                        set: { d.wrappedValue.dpi[i] = $0 ? 800 : 0 }))
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.mini)
                }
            }
            HStack {
                Spacer()
                Button("Revert") { model.draft = model.settings }
                Button("Apply DPI") { model.applyDPI() }.keyboardShortcut(.defaultAction)
            }
            .disabled(!model.dpiDirty)
        }

        VStack(alignment: .leading, spacing: 4) {
            Text("Sleep after").font(.subheadline.bold())
            sleepPicker("2.4G", d.standby24g, bluetooth: false)
            sleepPicker("Bluetooth", d.standbyBt, bluetooth: true)
        }

        VStack(alignment: .leading, spacing: 4) {
            Text("Debounce").font(.subheadline.bold())
            Stepper("Click: level \(d.wrappedValue.debounce)",
                    value: live(d.debounce) { packet([0x04, UInt8($0)]) }, in: 1...10)
            Stepper("Scroll release: \(d.wrappedValue.scrollRelease) ms",
                    value: live(d.scrollRelease) { packet([0x05, UInt8($0)]) }, in: 1...255)
        }

        VStack(alignment: .leading, spacing: 4) {
            Toggle("Angle snapping", isOn: live(d.angleSnap) { packet([0x12, $0 ? 1 : 0]) })
            Toggle("Ripple correction", isOn: live(d.ripple) { packet([0x13, $0 ? 1 : 0]) })
            Toggle("Low latency mode", isOn: live(d.lowLatency) { packet([0x0C, $0 ? 1 : 0]) })
        }
    }
}
