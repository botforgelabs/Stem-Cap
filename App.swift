import SwiftUI
import CoreBluetooth
import CoreLocation
import CoreMotion

@main
struct StemCapApp: App {
    @StateObject private var model = Model()
    var body: some Scene {
        WindowGroup { ContentView(model: model).preferredColorScheme(.dark) }
    }
}

let pink = Color(red: 1, green: 0.25, blue: 0.65)
let sunset = LinearGradient(colors: [Color(red: 0.08, green: 0.04, blue: 0.3), Color(red: 0.45, green: 0.1, blue: 0.55), Color(red: 0.95, green: 0.3, blue: 0.6)], startPoint: .top, endPoint: .bottom)

struct ContentView: View {
    @ObservedObject var model: Model
    @State private var settings = false

    var body: some View {
        VStack(spacing: 14) {
            HStack {
                Text("Stem Cap").font(.title.bold())
                Spacer()
                Button { settings = true } label: { Image(systemName: "gearshape.fill").font(.title) }
            }
            Text("\(model.speed)").font(.system(size: 110, weight: .heavy, design: .rounded))
            Text("km/h").foregroundStyle(.cyan)
            Text(model.status).bold()
            Text(model.delay)
            ScrollView {
                Text(model.logs.joined(separator: "\n"))
                    .font(.caption.monospaced()).frame(maxWidth: .infinity, alignment: .leading)
            }.padding().background(.black.opacity(0.4), in: RoundedRectangle(cornerRadius: 16))
        }
        .padding().foregroundStyle(.white).tint(.white)
        .background(sunset.ignoresSafeArea())
        .sheet(isPresented: $settings) {
            Form {
                Section("Bluetooth") {
                    Text(model.status)
                    Button("Connect") { model.connect() }
                    Button("Disconnect") { model.disconnect() }
                }
                Section("Map zoom") {
                    Slider(value: $model.zoom, in: 1...6, step: 0.5)
                    Text("Left: bigger streets. Right: more area.")
                }
                Section {
                    Text("Map data © OpenStreetMap contributors")
                    Button("Done") { settings = false }
                }
            }.tint(pink)
        }
    }
}

struct Reply: Decodable { let elements: [Way] }
struct Way: Decodable { let geometry: [Point]; let tags: [String: String]? }
struct Point: Decodable { let lat: Double; let lon: Double }

final class Model: NSObject, ObservableObject, CBCentralManagerDelegate, CBPeripheralDelegate, CLLocationManagerDelegate {
    @Published var speed = 0
    @Published var status = "Looking for the screen..." { didSet { log(status) } }
    @Published var logs: [String] = []
    @Published var zoom = UserDefaults.standard.object(forKey: "zoom") as? Double ?? 2.0 { didSet { UserDefaults.standard.set(zoom, forKey: "zoom") } }
    @Published var delay = "Screen delay: -"
    private var wanted = true
    private let motion = CMMotionManager()
    private var lastNames: [UInt8] = []

    private var central: CBCentralManager!
    private let gps = CLLocationManager()
    private var device: CBPeripheral?
    private var pipe: CBCharacteristic?
    private var here: CLLocation?
    private var fetchedAt: CLLocation?
    private var fetching = false
    private var ways: [Way] = []
    private var heading = 0.0
    private var waiting = false
    private var sentAt = Date.distantPast
    private var statusAt = Date.distantPast
    private var lastStatus: [UInt8] = []
    private var lastMap: [UInt8] = []
    private var outgoing: [Data] = []
    private var chunk = 20
    private let cacheURL = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("roads.json")

    override init() {
        super.init()
        central = CBCentralManager(delegate: self, queue: nil)
        gps.delegate = self
        gps.desiredAccuracy = kCLLocationAccuracyBestForNavigation
        gps.allowsBackgroundLocationUpdates = true
        gps.pausesLocationUpdatesAutomatically = false
        gps.activityType = .otherNavigation
        gps.headingFilter = 2
        gps.showsBackgroundLocationIndicator = true
        gps.requestWhenInUseAuthorization()
        gps.startUpdatingLocation()
        gps.startUpdatingHeading()
        motion.startDeviceMotionUpdates()
        // roads from last time, so the map is there straight away
        if let data = try? Data(contentsOf: cacheURL), let r = try? JSONDecoder().decode(Reply.self, from: data),
           let at = UserDefaults.standard.array(forKey: "roadsAt") as? [Double], at.count == 2 {
            ways = r.elements
            fetchedAt = CLLocation(latitude: at[0], longitude: at[1])
        }
        Timer.scheduledTimer(withTimeInterval: 0.01, repeats: true) { [weak self] _ in self?.tick() }
    }

    func log(_ text: String) {
        logs = Array(([Date().formatted(date: .omitted, time: .standard) + "  " + text] + logs).prefix(40))
    }

    // MARK: Bluetooth
    func connect() {
        wanted = true
        if pipe != nil || central.state != .poweredOn { return }
        if let d = device { central.cancelPeripheralConnection(d); device = nil }
        status = "Looking for the screen..."
        central.scanForPeripherals(withServices: nil)
    }
    func disconnect() {
        wanted = false
        central.stopScan()
        if let d = device { central.cancelPeripheralConnection(d) }
        device = nil
        pipe = nil
        status = "Disconnected"
    }
    func centralManagerDidUpdateState(_ c: CBCentralManager) {
        if c.state == .poweredOn && wanted { connect() }
    }
    func centralManager(_ c: CBCentralManager, didDiscover p: CBPeripheral, advertisementData: [String: Any], rssi: NSNumber) {
        let name = p.name ?? ""
        guard name.hasPrefix("HM") || name.hasPrefix("Stem") else { return }
        device = p
        c.stopScan()
        c.connect(p)
    }
    func centralManager(_ c: CBCentralManager, didConnect p: CBPeripheral) {
        p.delegate = self
        p.discoverServices([CBUUID(string: "FFE0")])
    }
    func centralManager(_ c: CBCentralManager, didDisconnectPeripheral p: CBPeripheral, error: Error?) {
        guard wanted, p == device else { return }
        pipe = nil
        status = "Reconnecting..."
        c.connect(p)   // waits until the screen is back
    }
    func centralManager(_ c: CBCentralManager, didFailToConnect p: CBPeripheral, error: Error?) {
        if wanted { c.connect(p) }
    }
    func peripheral(_ p: CBPeripheral, didDiscoverServices error: Error?) {
        for s in p.services ?? [] { p.discoverCharacteristics([CBUUID(string: "FFE1")], for: s) }
    }
    func peripheral(_ p: CBPeripheral, didDiscoverCharacteristicsFor s: CBService, error: Error?) {
        guard let ch = s.characteristics?.first else { return }
        pipe = ch
        p.setNotifyValue(true, for: ch)
        lastStatus = []
        lastMap = []
        lastNames = []
        waiting = false
        status = "Connected"
    }
    func peripheral(_ p: CBPeripheral, didUpdateValueFor ch: CBCharacteristic, error: Error?) {
        if waiting { delay = "Screen delay: \(Int(Date().timeIntervalSince(sentAt) * 1000)) ms" }
        waiting = false
    }

    private func send(_ type: Character, _ data: [UInt8]) {
        guard let p = device, pipe != nil else { return }
        var msg: [UInt8] = [0xAA, type.asciiValue!, UInt8(data.count)] + data
        msg.append(data.reduce(0) { $0 &+ $1 })
        waiting = true
        sentAt = Date()
        // use the biggest pieces the link allows; old HM-10 modules only take 20 bytes
        chunk = max(20, min(p.maximumWriteValueLength(for: .withoutResponse), 180))
        outgoing = stride(from: 0, to: msg.count, by: chunk).map { Data(msg[$0..<min($0 + chunk, msg.count)]) }
        pump()
    }

    private func pump() {
        guard let p = device, let ch = pipe else { outgoing = []; return }
        while let part = outgoing.first, p.canSendWriteWithoutResponse {
            outgoing.removeFirst()
            p.writeValue(part, for: ch, type: .withoutResponse)
            if chunk <= 20 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.02) { self.pump() }
                return
            }
        }
    }
    func peripheralIsReady(toSendWriteWithoutResponse peripheral: CBPeripheral) { pump() }

    private func tick() {
        if let l = here, Date().timeIntervalSince(l.timestamp) > 5 { speed = 0 }
        if pipe == nil || (waiting && Date().timeIntervalSince(sentAt) < 0.5) { return }
        let now: [UInt8] = [UInt8(speed), UInt8(Int(heading / 2) % 180)]
        if now != lastStatus || Date().timeIntervalSince(statusAt) > 1 {
            lastStatus = now
            statusAt = Date()
            send("T", now)
        } else if here != nil && !ways.isEmpty {
            let (map, names) = mapBytes()
            if map != lastMap { lastMap = map; send("M", map) }
            else if names != lastNames { lastNames = names; send("N", names) }
        }
    }

    // MARK: GPS and compass
    func locationManager(_ m: CLLocationManager, didUpdateLocations list: [CLLocation]) {
        guard let l = list.last else { return }
        here = l
        let kmh = max(l.speed, 0) * 3.6
        speed = kmh < 2 ? 0 : min(Int(kmh.rounded()), 255)
        // while moving, the direction of travel works however the phone is sitting
        if kmh > 5 && l.course >= 0 { heading = l.course }
        fetchRoads(l)
    }
    func locationManager(_ m: CLLocationManager, didUpdateHeading h: CLHeading) {
        // only trust the compass when stopped with the phone lying flat;
        // in a pocket, keep the last direction of travel
        let flat = abs(motion.deviceMotion?.gravity.z ?? 1) > 0.75
        if speed < 5 && flat { heading = h.trueHeading >= 0 ? h.trueHeading : h.magneticHeading }
    }

    // MARK: Map
    private func fetchRoads(_ l: CLLocation) {
        if fetching || (fetchedAt.map { l.distance(from: $0) < 150 } ?? false) { return }
        fetching = true
        let lat = l.coordinate.latitude, lon = l.coordinate.longitude
        let query = "[out:json][timeout:10];way(around:600,\(lat),\(lon))[highway~\"^(primary|secondary|tertiary|unclassified|residential|living_street|service|cycleway)\"];out geom qt;"
        let body = ("data=" + query.addingPercentEncoding(withAllowedCharacters: .alphanumerics)!).data(using: .utf8)
        let servers = ["https://overpass-api.de/api/interpreter", "https://overpass.private.coffee/api/interpreter"]
        var tasks: [URLSessionDataTask] = []
        var failures = 0
        var finished = false
        // ask both servers at once and use whichever answers first
        for server in servers {
            var request = URLRequest(url: URL(string: server)!, timeoutInterval: 10)
            request.httpMethod = "POST"
            request.setValue("StemCap/1.0", forHTTPHeaderField: "User-Agent")
            request.httpBody = body
            tasks.append(URLSession.shared.dataTask(with: request) { data, _, _ in
                let reply = data.flatMap { try? JSONDecoder().decode(Reply.self, from: $0) }
                DispatchQueue.main.async {
                    if finished { return }
                    if let r = reply, let raw = data {
                        finished = true
                        tasks.forEach { $0.cancel() }
                        self.ways = r.elements
                        self.fetchedAt = l
                        self.fetching = false
                        self.log("Loaded \(r.elements.count) roads")
                        try? raw.write(to: self.cacheURL)
                        UserDefaults.standard.set([lat, lon], forKey: "roadsAt")
                    } else {
                        failures += 1
                        if failures == servers.count {
                            finished = true
                            self.log("Map download failed")
                            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { self.fetching = false }
                        }
                    }
                }
            })
        }
        tasks.forEach { $0.resume() }
    }

    // cut a line so it fits on the 128x64 screen
    private func clip(_ a: CGPoint, _ b: CGPoint) -> [UInt8]? {
        var t0: CGFloat = 0, t1: CGFloat = 1
        let dx = b.x - a.x, dy = b.y - a.y
        for (p, q) in [(-dx, a.x), (dx, 127 - a.x), (-dy, a.y), (dy, 63 - a.y)] {
            if p == 0 { if q < 0 { return nil }; continue }
            let t = q / p
            if p < 0 { t0 = max(t0, t) } else { t1 = min(t1, t) }
            if t0 > t1 { return nil }
        }
        return [a.x + t0 * dx, a.y + t0 * dy, a.x + t1 * dx, a.y + t1 * dy]
            .map { UInt8(min(max($0.rounded(), 0), 127)) }
    }

    private func mapBytes() -> ([UInt8], [UInt8]) {
        guard let me = here?.coordinate else { return ([], []) }
        let angle = (heading / 2).rounded(.down) * 2 * .pi / 180
        let scale = zoom   // metres per pixel
        var spots: [String: (x: Int, y: Int, far: Int)] = [:]
        var lines: [[UInt8]] = []
        for way in ways {
            let points = way.geometry.map { g -> CGPoint in
                let east = (g.lon - me.longitude) * 111320 * cos(me.latitude * .pi / 180)
                let north = (g.lat - me.latitude) * 110540
                let right = east * cos(angle) - north * sin(angle)
                let ahead = east * sin(angle) + north * cos(angle)
                return CGPoint(x: 64 + right / scale, y: 32 - ahead / scale)
            }
            guard var a = points.first else { continue }
            for (i, b) in points.enumerated().dropFirst() {
                if i < points.count - 1 && hypot(b.x - a.x, b.y - a.y) < 6 { continue }
                if let line = clip(a, b) {
                    lines.append(line)
                    let x = (Int(line[0]) + Int(line[2])) / 2, y = (Int(line[1]) + Int(line[3])) / 2
                    let d = abs(x - 64) + abs(y - 32)
                    if let name = way.tags?["name"], d < (spots[name]?.far ?? 999) { spots[name] = (x, y, d) }
                }
                a = b
            }
        }
        func far(_ l: [UInt8]) -> Double {
            hypot((Double(l[0]) + Double(l[2])) / 2 - 64, (Double(l[1]) + Double(l[3])) / 2 - 32)
        }
        // label up to 3 of the closest streets without overlapping
        var names: [UInt8] = []
        var used: [(x: Int, y: Int)] = []
        for (name, s) in spots.sorted(by: { ($0.value.far, $0.key) < ($1.value.far, $1.key) }) {
            if used.count == 3 { break }
            if used.contains(where: { abs($0.x - s.x) < 40 && abs($0.y - s.y) < 8 }) { continue }
            var short = name.folding(options: .diacriticInsensitive, locale: nil)
            for (long, abbr) in [(" Street", " St"), (" Road", " Rd"), (" Avenue", " Ave"), (" Drive", " Dr"), (" Terrace", " Tce")] {
                short = short.replacingOccurrences(of: long, with: abbr)
            }
            let text = Array(short.utf8.filter { $0 >= 32 && $0 < 127 }.prefix(12))
            names += [UInt8(max(0, min(s.x + 2, 127 - text.count * 4))), UInt8(max(6, min(s.y - 1, 63)))]
            names += text + [UInt8](repeating: 0, count: 12 - text.count)
            used.append((s.x, s.y))
        }
        return (Array(lines.sorted { far($0) < far($1) }.prefix(50).joined()), names)
    }
}
