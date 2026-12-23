import SwiftUI
import CoreBluetooth

final class Bike: NSObject, ObservableObject, CBCentralManagerDelegate, CBPeripheralDelegate {
    @Published var found: [CBPeripheral] = []
    @Published var status = "Not connected"
    private var central: CBCentralManager!
    private var device: CBPeripheral?
    private var pipe: CBCharacteristic?
    private var queue: [String: String] = [:]   // newest value wins

    override init() {
        super.init()
        central = CBCentralManager(delegate: self, queue: .main)
        Timer.scheduledTimer(withTimeInterval: 0.09, repeats: true) { [weak self] _ in self?.flush() }
    }

    func send(_ key: String, _ value: String) { queue[key] = value }

    private func flush() {
        guard let d = device, let c = pipe, let item = queue.first else { return }
        queue[item.key] = nil
        let data = Data((item.key + item.value + "\n").utf8)
        let type: CBCharacteristicWriteType = c.properties.contains(.writeWithoutResponse) ? .withoutResponse : .withResponse
        var i = 0
        while i < data.count {
            d.writeValue(data.subdata(in: i..<min(i + 20, data.count)), for: c, type: type)
            i += 20
        }
    }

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
                    slider("Speed km/h", $speed, 0...99, 1, "S")
                    slider("Watts", $watts, 0...3000, 50, "W")
                    slider("Battery %", $battery, 0...100, 1, "B")
                    picker("Mode", $mode, [(1, "Eco"), (2, "Sport"), (3, "Turbo")], "M")
                    toggle("Light", $light, "H")
                    toggle("Cruise", $cruise, "C")
                }
                Section("Settings") {
                    picker("Units", $units, [(0, "km/h"), (1, "mph")], "U")
                    slider("Speed limit", $limit, 15...60, 5, "L")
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
        }
        .preferredColorScheme(.dark)
    }
}

@main
struct DashApp: App {
    var body: some Scene { WindowGroup { ContentView() } }
}
