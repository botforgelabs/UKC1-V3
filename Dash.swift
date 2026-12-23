import SwiftUI
import CoreBluetooth
import CoreLocation

final class Bike: NSObject, ObservableObject, CBCentralManagerDelegate, CBPeripheralDelegate, CLLocationManagerDelegate {
    @Published var useGPS = true
    private let loc = CLLocationManager()
    private let geo = CLGeocoder()
    @Published var mapInfo = "Map: waiting for GPS"
    private var roads: [String] = []
    private var ways: [(String, [(Double, Double)])] = []
    private var fetched: CLLocation?
    private var drawn: CLLocation?
    private var drawnAt = Date.distantPast
    private var here: CLLocation?
    private var lastLookup = Date.distantPast
    @Published var found: [CBPeripheral] = []
    @Published var status = "Not connected"
    private var central: CBCentralManager!
    private var device: CBPeripheral?
    private var pipe: CBCharacteristic?
    private var queue: [String: String] = [:]   // newest value wins

    override init() {
        super.init()
        central = CBCentralManager(delegate: self, queue: .main)
        loc.delegate = self
        loc.desiredAccuracy = kCLLocationAccuracyBest
        loc.requestWhenInUseAuthorization()
        loc.startUpdatingLocation()
        Timer.scheduledTimer(withTimeInterval: 0.04, repeats: true) { [weak self] _ in self?.flush() }
        Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.heartbeat() }
    }

    func send(_ key: String, _ value: String) { queue[key] = value }

    private func flush() {
        guard let d = device, let c = pipe else { return }
        let text: String
        if let item = queue.first { queue[item.key] = nil; text = item.key + item.value }
        else if !roads.isEmpty { text = roads.removeFirst() }
        else { return }
        let data = Data((text + "\n").utf8)
        let type: CBCharacteristicWriteType = c.properties.contains(.writeWithoutResponse) ? .withoutResponse : .withResponse
        var i = 0
        while i < data.count {
            d.writeValue(data.subdata(in: i..<min(i + 20, data.count)), for: c, type: type)
            i += 20
        }
    }

    private func ascii(_ s: String, _ max: Int) -> String {
        String(s.filter { $0.isASCII }.prefix(max))
    }

    func locationManager(_ m: CLLocationManager, didUpdateLocations all: [CLLocation]) {
        guard let last = all.last else { return }
        here = last
        guard pipe != nil, let here = all.last else { return }
        if here.course >= 0 { send("D", String(Int(here.course))) }
        if useGPS { send("S", String(Int(max(here.speed, 0) * 3.6))) }
        if Date().timeIntervalSince(lastLookup) > 5 {
            lastLookup = Date()
            geo.reverseGeocodeLocation(here) { [weak self] places, _ in
                guard let self, let p = places?.first else { return }
                self.send("A", self.ascii(p.thoroughfare ?? p.name ?? "Unknown road", 20))
                self.send("P", self.ascii("\(p.locality ?? "") \(p.administrativeArea ?? "")", 24))
            }
        }
    }

    private func heartbeat() {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        send("O", f.string(from: Date()))
        guard let h = here else { send("G", "0"); return }
        let a = h.horizontalAccuracy
        send("G", a < 0 ? "0" : a < 10 ? "4" : a < 25 ? "3" : a < 60 ? "2" : "1")
        if pipe == nil { return }
        if fetched == nil || h.distance(from: fetched!) > 150 { fetch(h) }
        if roads.isEmpty && (drawn == nil || h.distance(from: drawn!) > 25 || Date().timeIntervalSince(drawnAt) > 20) { redraw() }
    }

    // real roads from OpenStreetMap
    private func fetch(_ h: CLLocation) {
        fetched = h
        let q = "[out:json];way(around:400,\(h.coordinate.latitude),\(h.coordinate.longitude))[highway];out geom;"
        var url = URLComponents(string: "https://overpass-api.de/api/interpreter")!
        url.queryItems = [URLQueryItem(name: "data", value: q)]
        var req = URLRequest(url: url.url!)
        req.setValue("BikeDash/1.0", forHTTPHeaderField: "User-Agent")
        URLSession.shared.dataTask(with: req) { [weak self] data, response, _ in
            guard let data, let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let list = json["elements"] as? [[String: Any]] else {
                let code = (response as? HTTPURLResponse)?.statusCode ?? 0
                DispatchQueue.main.async { self?.mapInfo = "Map download failed (\(code)), retrying" }
                DispatchQueue.main.asyncAfter(deadline: .now() + 30) { self?.fetched = nil }
                return
            }
            let parsed = list.map { w -> (Bool, [(Double, Double)]) in
                let kind = (w["tags"] as? [String: String])?["highway"] ?? ""
                let pts = (w["geometry"] as? [[String: Double]] ?? []).map { ($0["lat"] ?? 0, $0["lon"] ?? 0) }
                let tier = ["motorway", "trunk"].contains(kind) ? "V" : ["primary", "secondary", "tertiary"].contains(kind) ? "Q" : "R"
                return (tier, pts)
            }
            DispatchQueue.main.async { self?.ways = parsed; self?.drawn = nil }
        }.resume()
    }

    private func redraw() {
        guard let h = here, !ways.isEmpty else { return }
        drawn = h
        drawnAt = Date()
        let c = h.coordinate
        var segs: [(Double, String)] = []
        for (major, pts) in ways {
            let xy = pts.map { p -> (Int, Int) in
                (160 + Int((p.1 - c.longitude) * 111_000 * cos(c.latitude * .pi / 180) * 0.6),
                 118 - Int((p.0 - c.latitude) * 111_000 * 0.6))
            }
            for (a, b) in zip(xy, xy.dropFirst()) {
                // cut long streets to the map area instead of dropping them
                let x = Double(a.0), y = Double(a.1), dx = Double(b.0 - a.0), dy = Double(b.1 - a.1)
                var t0 = 0.0, t1 = 1.0, seen = true
                for (p, q) in [(-dx, x), (dx, 318 - x), (-dy, y - 22), (dy, 190 - y)] {
                    if p == 0 { if q < 0 { seen = false } }
                    else if p < 0 { t0 = max(t0, q / p) }
                    else { t1 = min(t1, q / p) }
                }
                if seen && t0 < t1 {
                    let d = hypot(x + dx / 2 - 160, y + dy / 2 - 118)
                    segs.append((d, "\(major)\(Int(x + t0 * dx)),\(Int(y + t0 * dy)),\(Int(x + t1 * dx)),\(Int(y + t1 * dy))"))
                }
            }
        }
        roads = ["Z"] + segs.sorted { $0.0 < $1.0 }.prefix(120).map { $0.1 }
        mapInfo = "Map: sending \(roads.count - 1) street pieces"
    }

    func resendMap() { drawn = nil; roads = [] }

    func scan() {
        guard central.state == .poweredOn else { status = "Turn Bluetooth on"; return }
        found = []
        status = "Searching..."
        central.scanForPeripherals(withServices: nil)
    }

    func connect(_ p: CBPeripheral) {
        central.stopScan()
        device = p
        p.delegate = self
        status = "Connecting..."
        central.connect(p)
    }

    func centralManagerDidUpdateState(_ c: CBCentralManager) {
        if c.state == .poweredOn { scan() }
    }
    func centralManager(_ c: CBCentralManager, didDiscover p: CBPeripheral, advertisementData: [String: Any], rssi: NSNumber) {
        if p.name != nil && !found.contains(p) { found.append(p) }
    }
    func centralManager(_ c: CBCentralManager, didConnect p: CBPeripheral) {
        p.discoverServices([CBUUID(string: "FFE0")])
    }
    func centralManager(_ c: CBCentralManager, didFailToConnect p: CBPeripheral, error: Error?) {
        status = "Could not connect"
    }
    func centralManager(_ c: CBCentralManager, didDisconnectPeripheral p: CBPeripheral, error: Error?) {
        pipe = nil
        status = "Disconnected"
    }
    func peripheral(_ p: CBPeripheral, didDiscoverServices error: Error?) {
        guard let s = p.services?.first else { status = "Wrong device, pick another"; return }
        p.discoverCharacteristics([CBUUID(string: "FFE1")], for: s)
    }
    func peripheral(_ p: CBPeripheral, didDiscoverCharacteristicsFor s: CBService, error: Error?) {
        pipe = s.characteristics?.first
        if pipe != nil { status = "Connected to \(p.name ?? "module")" }
    }
}

struct ContentView: View {
    @StateObject var bike = Bike()
    @State var speed = 0.0
    @State var watts = 0.0
    @State var battery = 80.0
    @State var limit = 25.0
    @State var mode = 1
    @State var units = 0
    @State var start = 1
    @State var light = false
    @State var cruise = false
    @State var from = "Sam"
    @State var message = "Where are you?"

    func slider(_ title: String, _ value: Binding<Double>, _ range: ClosedRange<Double>, _ step: Double, _ key: String) -> some View {
        VStack(alignment: .leading) {
            Text("\(title): \(Int(value.wrappedValue))")
            Slider(value: Binding(get: { value.wrappedValue },
                                  set: { value.wrappedValue = $0; bike.send(key, String(Int($0))) }),
                   in: range, step: step)
        }
    }

    func picker(_ title: String, _ value: Binding<Int>, _ options: [(Int, String)], _ key: String) -> some View {
        Picker(title, selection: Binding(get: { value.wrappedValue },
                                         set: { value.wrappedValue = $0; bike.send(key, String($0)) })) {
            ForEach(options, id: \.0) { Text($0.1).tag($0.0) }
        }
    }

    func toggle(_ title: String, _ value: Binding<Bool>, _ key: String) -> some View {
        Toggle(title, isOn: Binding(get: { value.wrappedValue },
                                    set: { value.wrappedValue = $0; bike.send(key, $0 ? "1" : "0") }))
    }

    func clean(_ s: String, _ max: Int) -> String {
        String(s.filter { $0.isASCII && !$0.isNewline && $0 != "|" }.prefix(max))
    }

    var body: some View {
        NavigationStack {
            Form {
                Section(bike.status) {
                    Button("Search for module") { bike.scan() }
                    if !bike.status.hasPrefix("Connected") {
                        ForEach(bike.found, id: \.identifier) { p in
                            Button(p.name ?? "") { bike.connect(p) }
                        }
                    }
                }
                Section("Ride") {
                    Toggle("Use phone GPS speed", isOn: $bike.useGPS)
                    HStack {
                        Text("Speed km/h")
                        TextField("0", value: $speed, format: .number)
                            .keyboardType(.numberPad)
                            .multilineTextAlignment(.trailing)
                        Stepper("", value: $speed, in: 0...999, step: 5).labelsHidden()
                    }
                    .onChange(of: speed) { v in bike.send("S", String(Int(min(max(v, 0), 999)))) }
                    slider("Watts", $watts, 0...3000, 50, "W")
                    slider("Battery %", $battery, 0...100, 1, "B")
                    picker("Mode", $mode, [(1, "1"), (2, "2"), (3, "3"), (4, "4"), (5, "5")], "M")
                    toggle("Light", $light, "H")
                    toggle("Cruise", $cruise, "C")
                }
                Section("Settings") {
                    picker("Units", $units, [(0, "km/h"), (1, "mph")], "U")
                    Text(bike.mapInfo)
                    Button("Resend map") { bike.resendMap() }
                    picker("Start", $start, [(1, "Kick"), (0, "Zero")], "K")
                }
                Section("Notification") {
                    TextField("From", text: $from)
                    TextField("Message", text: $message)
                    Button("Send notification") {
                        bike.send("N", clean(from, 14) + "|" + clean(message, 23))
                    }
                }
            }
            .navigationTitle("Bike Dash")
            .onAppear { UIApplication.shared.isIdleTimerDisabled = true }
        }
        .preferredColorScheme(.dark)
    }
}

@main
struct DashApp: App {
    var body: some Scene { WindowGroup { ContentView() } }
}
