import AppKit
import CoreBluetooth
import ServiceManagement

// WalkingPad A1/R1/C2/P1 protocol (service FE00, notify FE01, write FE02), as reverse-engineered by ph4-walkingpad.
func cmd(_ k: UInt8, _ v: UInt8) -> [UInt8] { [0xF7, 0xA2, k, v, UInt8((0xA2 + Int(k) + Int(v)) & 0xFF), 0xFD] }
func int3(_ b: [UInt8], _ i: Int) -> Int { Int(b[i]) << 16 | Int(b[i + 1]) << 8 | Int(b[i + 2]) }

struct Stats { var belt = 0, speed = 0.0, time = 0, distKm = 0.0, steps = 0 }

// Newer C2 (KS-AP-C2) firmware drops FE00 for the standard FTMS service 1826: control point 2AD9, treadmill data 2ACD.
func ftms(_ op: UInt8, _ args: UInt8...) -> [UInt8] { [op] + args }
func ftmsSpeed(_ kmh: Double) -> [UInt8] {
    let v = UInt16((min(6, max(1, kmh)) * 100).rounded())  // 2AD4: 1.0 to 6.0 km/h, 0.01 km/h units
    return ftms(0x02, UInt8(v & 0xFF), UInt8(v >> 8))
}

// FTMS Treadmill Data: fields present by flag bit, little endian. Bit 13 (RFU in the spec) is KingSmith's step count, 3 bytes.
func parseFTMS(_ m: [UInt8]) -> Stats? {
    guard m.count >= 2 else { return nil }
    let flags = Int(m[0]) | Int(m[1]) << 8
    let sizes = [2, 2, 3, 4, 4, 1, 1, 5, 1, 1, 2, 2, 4, 3]
    var at = 2, field: [Int: Int] = [:]
    for (bit, size) in sizes.enumerated() where bit == 0 ? flags & 1 == 0 : flags & 1 << bit != 0 {
        guard at + size <= m.count else { return nil }
        field[bit] = (0..<min(size, 3)).reduce(0) { $0 | Int(m[at + $1]) << (8 * $1) }
        at += size
    }
    let speed = Double(field[0] ?? 0) / 100
    return Stats(belt: speed > 0 ? 1 : 0, speed: speed, time: field[10] ?? 0,
                 distKm: Double(field[2] ?? 0) / 1000, steps: field[13] ?? 0)
}

func parse(_ m: [UInt8]) -> Stats? {
    guard m.count >= 14, m[0] == 0xF8, m[1] == 0xA2 else { return nil }
    return Stats(belt: Int(m[2]), speed: Double(m[3]) / 10, time: int3(m, 5), distKm: Double(int3(m, 8)) / 100, steps: int3(m, 11))
}

enum Session {
    // iCloud Drive/Shortcuts/Deskwalk: the folder the Shortcuts app reads without extra permission.
    static let dir = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Mobile Documents/iCloud~is~workflow~my~workflows/Documents/Deskwalk")

    static func save(_ s: Stats) {
        guard s.time >= 60 else { return }
        let end = Date(), start = end.addingTimeInterval(-Double(s.time))
        let f = ISO8601DateFormatter()
        f.timeZone = .current
        let json: [String: Any] = [
            "start": f.string(from: start), "end": f.string(from: end),
            "durationMin": s.time / 60, "distanceKm": s.distKm, "steps": s.steps,
        ]
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try JSONSerialization.data(withJSONObject: json)
                .write(to: dir.appendingPathComponent("\(Int(end.timeIntervalSince1970)).json"))
        } catch {
            NSLog("Deskwalk: session not saved: \(error) \(json)")
        }
    }
}

final class Pad: NSObject, CBCentralManagerDelegate, CBPeripheralDelegate {
    private var central: CBCentralManager!
    private var peripheral: CBPeripheral?
    private var writer: CBCharacteristic?
    private var isFTMS = false
    private var queue: [[UInt8]] = []
    private var lastRun: Stats?
    var stats = Stats()
    var connected: Bool { writer != nil }
    var onChange: () -> Void = {}

    override init() {
        super.init()
        central = CBCentralManager(delegate: self, queue: nil)
        // ponytail: one 0.7 s tick paces commands (the pad drops faster ones) and polls stats when idle.
        Timer.scheduledTimer(withTimeInterval: 0.7, repeats: true) { [weak self] _ in self?.tick() }
    }

    // manual mode, start belt, wait out the ~3 s countdown (stat polls), then the default speed
    // FTMS: each command asks for control first (00); an empty entry just waits a tick.
    func go(_ kmh: Double) {
        queue += isFTMS ? [ftms(0x00), ftms(0x07)] + Array(repeating: [], count: 6)
                        : [cmd(2, 1), cmd(4, 1)] + Array(repeating: cmd(0, 0), count: 6)
        setSpeed(kmh)
    }
    // The FTMS pad refuses stop (08 01) while running (result 05): pause (08 02) first.
    func stop() { queue += isFTMS ? [ftms(0x00), ftms(0x08, 0x02), ftms(0x00), ftms(0x08, 0x01)] : [cmd(1, 0)] }
    func setSpeed(_ kmh: Double) {
        queue += isFTMS ? [ftms(0x00), ftmsSpeed(kmh)] : [cmd(1, UInt8(min(60, max(0, kmh * 10)).rounded()))]
    }

    private func tick() {
        guard let p = peripheral, let w = writer else { return }
        // Legacy pads only report when polled (0, 0); FTMS pushes its data every second.
        let bytes = queue.isEmpty ? (isFTMS ? [] : cmd(0, 0)) : queue.removeFirst()
        guard !bytes.isEmpty else { return }
        p.writeValue(Data(bytes), for: w, type: w.properties.contains(.writeWithoutResponse) ? .withoutResponse : .withResponse)
    }

    private func rescan() {
        writer = nil
        peripheral = nil
        isFTMS = false
        queue = []
        onChange()
        if central.state == .poweredOn { central.scanForPeripherals(withServices: nil) }
    }

    func centralManagerDidUpdateState(_ c: CBCentralManager) {
        if c.state == .poweredOn { c.scanForPeripherals(withServices: nil) }
    }

    func centralManager(_ c: CBCentralManager, didDiscover p: CBPeripheral, advertisementData ad: [String: Any], rssi: NSNumber) {
        let name = (p.name ?? ad[CBAdvertisementDataLocalNameKey] as? String ?? "").lowercased()
        guard name.contains("walkingpad") || name.hasPrefix("ks-") else { return }
        c.stopScan()
        peripheral = p
        p.delegate = self
        c.connect(p)
    }

    func centralManager(_ c: CBCentralManager, didConnect p: CBPeripheral) { p.discoverServices([CBUUID(string: "FE00"), CBUUID(string: "1826")]) }
    func centralManager(_ c: CBCentralManager, didDisconnectPeripheral p: CBPeripheral, error: Error?) { rescan() }
    func centralManager(_ c: CBCentralManager, didFailToConnect p: CBPeripheral, error: Error?) { rescan() }

    func peripheral(_ p: CBPeripheral, didDiscoverServices error: Error?) {
        p.services?.forEach { p.discoverCharacteristics(["FE01", "FE02", "2ACD", "2AD9"].map { CBUUID(string: $0) }, for: $0) }
    }

    func peripheral(_ p: CBPeripheral, didDiscoverCharacteristicsFor s: CBService, error: Error?) {
        for ch in s.characteristics ?? [] {
            if ch.uuid == CBUUID(string: "FE01") { p.setNotifyValue(true, for: ch) }
            if ch.uuid == CBUUID(string: "FE02") { writer = ch }
            if ch.uuid == CBUUID(string: "2ACD") { p.setNotifyValue(true, for: ch) }
            // The control point only answers writes once its indications are on.
            if ch.uuid == CBUUID(string: "2AD9") { p.setNotifyValue(true, for: ch); writer = ch; isFTMS = true }
        }
        onChange()
    }

    func peripheral(_ p: CBPeripheral, didUpdateValueFor ch: CBCharacteristic, error: Error?) {
        guard let d = ch.value, let s = ch.uuid == CBUUID(string: "2ACD") ? parseFTMS([UInt8](d)) : parse([UInt8](d)) else { return }
        if s.belt == 1 {
            lastRun = s
        } else if let run = lastRun {
            lastRun = nil
            Session.save(run)
        }
        stats = s
        onChange()
    }
}

final class App: NSObject, NSApplicationDelegate {
    let pad = Pad()
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    let info = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    let speeds = NSMenu()
    lazy var login: NSMenuItem = {
        let i = NSMenuItem(title: "Lancer au démarrage", action: #selector(toggleLogin), keyEquivalent: "")
        i.target = self
        return i
    }()
    var defaultSpeed: Double {
        get { UserDefaults.standard.object(forKey: "defaultSpeed") as? Double ?? 3.0 }
        set { UserDefaults.standard.set(newValue, forKey: "defaultSpeed") }
    }

    func applicationDidFinishLaunching(_ n: Notification) {
        let menu = NSMenu()
        menu.addItem(info)
        menu.addItem(.separator())
        menu.addItem(withTitle: "Go", action: #selector(go), keyEquivalent: "g").target = self
        menu.addItem(withTitle: "Stop", action: #selector(stop), keyEquivalent: "s").target = self
        for kmh in stride(from: 1.0, through: 6.0, by: 0.5) {
            let i = speeds.addItem(withTitle: "\(kmh) km/h", action: #selector(speed(_:)), keyEquivalent: "")
            i.target = self
            i.representedObject = kmh
        }
        menu.addItem(withTitle: "Vitesse", action: nil, keyEquivalent: "").submenu = speeds
        menu.addItem(.separator())
        menu.addItem(login)
        menu.addItem(withTitle: "Quitter", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        item.menu = menu
        item.button?.image = NSImage(systemSymbolName: "figure.walk", accessibilityDescription: "Deskwalk")
        item.button?.imagePosition = .imageLeading
        pad.onChange = { [weak self] in self?.refresh() }
        refresh()
    }

    func refresh() {
        let s = pad.stats
        item.button?.appearsDisabled = !pad.connected
        item.button?.title = s.belt == 1 && pad.connected ? String(format: " %d pas · %d:%02d", s.steps, s.time / 60, s.time % 60) : ""
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        speeds.items.forEach { $0.state = $0.representedObject as? Double == defaultSpeed ? .on : .off }
        info.title = pad.connected ? String(format: "%d min · %.2f km · %d pas", s.time / 60, s.distKm, s.steps) : "Recherche du tapis…"
    }

    @objc func toggleLogin() {
        do {
            if SMAppService.mainApp.status == .enabled { try SMAppService.mainApp.unregister() } else { try SMAppService.mainApp.register() }
        } catch {
            NSLog("Deskwalk: login item: \(error)")
        }
        refresh()
    }

    @objc func go() { pad.go(defaultSpeed) }
    @objc func stop() { pad.stop() }
    // Picking a speed applies it now and keeps it as the speed Go starts at.
    @objc func speed(_ i: NSMenuItem) {
        defaultSpeed = i.representedObject as! Double
        pad.setSpeed(defaultSpeed)
        refresh()
    }

    // deskwalk://go, deskwalk://stop, deskwalk://speed/3.5
    func application(_ app: NSApplication, open urls: [URL]) {
        for u in urls {
            switch u.host {
            case "go": pad.go(defaultSpeed)
            case "stop": pad.stop()
            case "speed": if let v = Double(u.lastPathComponent) { pad.setSpeed(v) }
            default: NSLog("Deskwalk: unknown URL \(u)")
            }
        }
    }
}

if CommandLine.arguments.contains("--selftest") {
    precondition(cmd(0, 0) == [0xF7, 0xA2, 0, 0, 0xA2, 0xFD])
    precondition(cmd(4, 1) == [0xF7, 0xA2, 4, 1, 0xA7, 0xFD])
    let s = parse([0xF8, 0xA2, 1, 35, 1, 0, 1, 44, 0, 0, 123, 0, 4, 210, 0])!
    precondition(s.belt == 1 && s.speed == 3.5 && s.time == 300 && s.distKm == 1.23 && s.steps == 1234)
    // Captured from a KS-AP-C2 at 1.0 km/h, 13 s in.
    let f = parseFTMS([0x84, 0x24, 0x64, 0, 0x10, 0, 0, 0, 0, 0, 0, 0, 0x0d, 0, 0xd2, 0x04, 0])!
    precondition(f.belt == 1 && f.speed == 1.0 && f.time == 13 && f.distKm == 0.016 && f.steps == 1234)
    precondition(parseFTMS([0x84, 0x24, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0])!.belt == 0)
    precondition(ftmsSpeed(3.5) == [0x02, 0x5E, 0x01] && ftmsSpeed(9) == [0x02, 0x58, 0x02])
    print("selftest ok")
    exit(0)
}

let app = NSApplication.shared
let delegate = App()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
