// Govee Bluetooth: carries Govee's 20-byte light commands to Bluetooth-only lights (like the H617A strip).
// It knows nothing about colors or brightness: govee/govee_ble.py builds the packets and reads the replies.
// It's an app, not a bare program, so macOS asks once whether "Govee Bluetooth" may use Bluetooth, whoever runs it.
//
//   scan <seconds>                  one JSON line per Govee light heard: {"id", "name", "rssi"}
//   send <id> <hex>... [--read]     connect, write each packet; with --read, also print each light reply as hex
//   serve <socket path>             stay running and connected, taking the commands above over a Unix socket
//
// Python runs it through `open -W -n <app> --args --out <file> ...`, since `open` can't hand back output or an exit
// code. So every line goes to that file, ending with "exit <code>" and, on failure, "error <reason>". Codes: 0 done,
// 2 bad arguments, 3 Bluetooth off or not allowed, 4 light not found, 5 couldn't connect or write. Without --out it
// prints to the terminal instead.
import CommonCrypto
import CoreBluetooth
import Foundation

let service = CBUUID(string: "00010203-0405-0607-0809-0A0B0C0D1910")
let writeChar = CBUUID(string: "00010203-0405-0607-0809-0A0B0C0D2B11")
let notifyChar = CBUUID(string: "00010203-0405-0607-0809-0A0B0C0D2B10")
let markerChar = CBUUID(string: "00010203-0405-0607-0809-0A0B0C0D2B12")

// MARK: - Encryption

// Newer lights (the H6076 floor lamp, the H6022 table lamp) take only encrypted packets and drop plain ones without a
// word. Govee's "v1" scheme: a two-step handshake under a key that every Govee app shares gives a session key. Then
// each 20-byte packet, both ways, is AES-ECB for its first 16 bytes and RC4 for the last 4. A light asks for it in
// byte 1 of its marker characteristic (2B12), or in bit 0x40 of its advertised maker data. "v2" (AES-GCM) isn't done.
// From github.com/teh-hippo/ha-govee-led-ble (MIT). Tested on an H6076, 2026-12-01.
let sharedKey = Data("MakingLifeSmarte".utf8)

func crypt(_ operation: Int, _ algorithm: Int, _ options: Int, _ key: Data, _ input: Data) -> Data {
    let data = Data(input)
    var out = Data(count: data.count + 16)
    var moved = 0
    let capacity = out.count
    let status = out.withUnsafeMutableBytes { o in
        key.withUnsafeBytes { k in
            data.withUnsafeBytes { d in
                CCCrypt(CCOperation(operation), CCAlgorithm(algorithm), CCOptions(options), k.baseAddress, key.count,
                        nil, d.baseAddress, data.count, o.baseAddress, capacity, &moved)
            }
        }
    }
    return status == kCCSuccess ? Data(out.prefix(moved)) : Data()
}

func v1(_ data: Data, _ key: Data, encrypt: Bool) -> Data {
    let blocks = data.count / 16 * 16
    let aes = crypt(encrypt ? kCCEncrypt : kCCDecrypt, kCCAlgorithmAES, kCCOptionECBMode, key, data.prefix(blocks))
    return blocks < data.count ? aes + crypt(kCCEncrypt, kCCAlgorithmRC4, 0, key, data.dropFirst(blocks)) : aes
}

// From the advertisement: true if the light wants encryption, nil if this one carried no maker data.
func advertisesEncryption(_ advertisement: [String: Any]) -> Bool? {
    guard let data = advertisement[CBAdvertisementDataManufacturerDataKey] as? Data else { return nil }
    let b = [UInt8](data)
    return b.count >= 3 && b[1] == 0x88 && b[2] == 0xEC && b[0] & 0x40 != 0
}

// 0 plain, 1 v1, 2 v2. The marker is <format 1 or 2> <version> ...
func encryptionVersion(marker: Data?, advertised: Bool?) -> Int {
    let m = [UInt8](marker ?? Data())
    let fromMarker = m.count >= 2 && (m[0] == 1 || m[0] == 2) ? Int(m[1]) : 0
    return max(fromMarker, advertised == true ? 1 : 0)
}

func writeType(_ writer: CBCharacteristic) -> CBCharacteristicWriteType {
    writer.properties.contains(.writeWithoutResponse) ? .withoutResponse : .withResponse
}

// One connection's encryption: a new one for each connection.
final class Session {
    static let noAnswer = "the light didn't answer the encryption handshake"
    var key: Data?
    var step: UInt8 = 0  // the handshake step waiting for its answer; 0 when none
    var stepKey: Data?
    var then: ((String?) -> Void)?

    // Calls back with nil once packets can go, or with the reason they can't.
    func begin(_ version: Int, _ peripheral: CBPeripheral, _ writer: CBCharacteristic,
               _ then: @escaping (String?) -> Void) {
        switch version {
        case 0: then(nil)
        case 1:
            self.then = then
            handshake(1, peripheral, writer)
        default: then("this light uses Govee's newer encryption (v\(version)), which this app can't do yet")
        }
    }

    func handshake(_ step: UInt8, _ peripheral: CBPeripheral, _ writer: CBCharacteristic) {
        self.step = step
        var body = Data([0xE7, step] + (0..<17).map { _ in UInt8.random(in: 0...255) })
        body.append(body.reduce(0, ^))
        peripheral.writeValue(v1(body, sharedKey, encrypt: true), for: writer, type: writeType(writer))
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
            if let self = self, self.step == step { self.end(Session.noAnswer) }
        }
    }

    func end(_ problem: String?) {
        step = 0
        let then = self.then
        self.then = nil
        then?(problem)
    }

    // A packet from the light, readable; nil if it was a handshake answer.
    func receive(_ value: Data, _ peripheral: CBPeripheral, _ writer: CBCharacteristic?) -> Data? {
        if step != 0 {
            let plain = [UInt8](v1(value, sharedKey, encrypt: false))
            guard plain.count == 20, plain[0] == 0xE7, plain[1] == step, plain.reduce(0, ^) == 0 else { return nil }
            if step == 1, let writer = writer {
                stepKey = Data(plain[2..<18])
                handshake(2, peripheral, writer)
            } else {
                key = stepKey
                end(nil)
            }
            return nil
        }
        return key.map { v1(value, $0, encrypt: false) } ?? value
    }

    func encode(_ packet: Data) -> Data {
        key.map { v1(packet, $0, encrypt: true) } ?? packet
    }
}

let output: FileHandle = {
    let args = CommandLine.arguments
    if let flag = args.firstIndex(of: "--out"), flag + 1 < args.count {
        FileManager.default.createFile(atPath: args[flag + 1], contents: nil)
        if let file = FileHandle(forWritingAtPath: args[flag + 1]) { return file }
    }
    return FileHandle.standardOutput
}()

func say(_ line: String) {
    output.write(Data((line + "\n").utf8))
}

func finish(_ code: Int32, _ problem: String = "") -> Never {
    if !problem.isEmpty {
        say("error " + problem)
    }
    say("exit \(code)")
    exit(code)
}

func isGovee(_ name: String) -> Bool {
    name.hasPrefix("Govee_") || name.hasPrefix("GVH") || name.hasPrefix("ihoment_") || name.hasPrefix("Minger_")
}

func bytes(_ hex: String) -> Data? {
    guard hex.count % 2 == 0 else { return nil }
    var data = Data()
    var index = hex.startIndex
    while index < hex.endIndex {
        let next = hex.index(index, offsetBy: 2)
        guard let byte = UInt8(hex[index..<next], radix: 16) else { return nil }
        data.append(byte)
        index = next
    }
    return data
}

final class Link: NSObject, CBCentralManagerDelegate, CBPeripheralDelegate {
    let command: String
    let target: UUID?
    let packets: [Data]
    let read: Bool
    let seconds: Double
    var central: CBCentralManager!
    var light: CBPeripheral?
    var writer: CBCharacteristic?
    var marker: CBCharacteristic?
    var advertised: Bool?
    let session = Session()
    var seen = Set<UUID>()
    var replies = 0

    init(arguments: [String]) {
        command = arguments.first ?? ""
        read = arguments.contains("--read")
        let rest = Array(arguments.dropFirst()).filter { $0 != "--read" }
        if command == "scan" {
            target = nil
            packets = []
            seconds = Double(rest.first ?? "") ?? 4
        } else if command == "send", let id = rest.first.flatMap(UUID.init(uuidString:)) {
            target = id
            let decoded = rest.dropFirst().map(bytes)
            if decoded.isEmpty || decoded.contains(where: { $0 == nil }) {
                finish(2, "send needs a light id and one or more hex packets")
            }
            packets = decoded.compactMap { $0 }
            seconds = 10
        } else {
            finish(2, "usage: scan <seconds> | send <id> <hex>... [--read]")
        }
        super.init()
        central = CBCentralManager(delegate: self, queue: nil)
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { [self] in
            if command == "scan" { finish(0) }
            finish(light == nil ? 4 : 5, light == nil ? "the light wasn't found" : "the light didn't answer in time")
        }
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        switch central.state {
        case .poweredOn:
            // A send listens for the light first: its advertisement says whether it wants encryption.
            central.scanForPeripherals(withServices: nil, options: [CBCentralManagerScanOptionAllowDuplicatesKey: target != nil])
            if let target = target {
                DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [self] in
                    guard light == nil, let known = central.retrievePeripherals(withIdentifiers: [target]).first else { return }
                    central.stopScan()
                    connect(known)
                }
            }
        case .unauthorized:
            finish(3, "Bluetooth isn't allowed for Govee Bluetooth: System Settings > Privacy & Security > Bluetooth")
        case .poweredOff:
            finish(3, "Bluetooth is off")
        case .unsupported:
            finish(3, "this Mac has no Bluetooth")
        default:
            break
        }
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi: NSNumber) {
        let name = (advertisementData[CBAdvertisementDataLocalNameKey] as? String) ?? peripheral.name ?? ""
        if command == "scan" {
            guard isGovee(name), !seen.contains(peripheral.identifier) else { return }
            seen.insert(peripheral.identifier)
            let entry: [String: Any] = ["id": peripheral.identifier.uuidString, "name": name, "rssi": rssi.intValue]
            if let json = try? JSONSerialization.data(withJSONObject: entry) {
                say(String(decoding: json, as: UTF8.self))
            }
        } else if peripheral.identifier == target, light == nil, let flag = advertisesEncryption(advertisementData) {
            advertised = flag
            central.stopScan()
            connect(peripheral)
        }
    }

    func connect(_ peripheral: CBPeripheral) {
        light = peripheral
        peripheral.delegate = self
        central.connect(peripheral)
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        peripheral.discoverServices([service])
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        finish(5, "couldn't connect: \(error?.localizedDescription ?? "no reason given"). Is the Govee app connected to it?")
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard let found = peripheral.services?.first(where: { $0.uuid == service }) else {
            finish(5, "this light doesn't offer Govee's Bluetooth service")
        }
        peripheral.discoverCharacteristics([writeChar, notifyChar, markerChar], for: found)
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        let chars = service.characteristics ?? []
        guard let writer = chars.first(where: { $0.uuid == writeChar }) else {
            finish(5, "this light has no Govee command channel")
        }
        self.writer = writer
        marker = chars.first { $0.uuid == markerChar }
        if let notify = chars.first(where: { $0.uuid == notifyChar }) {
            peripheral.setNotifyValue(true, for: notify)  // replies carry the handshake, so on even without --read
        } else {
            secure(peripheral, nil)
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic,
                    error: Error?) {
        if let marker = marker { peripheral.readValue(for: marker) } else { secure(peripheral, nil) }
    }

    func secure(_ peripheral: CBPeripheral, _ markerValue: Data?) {
        guard let writer = writer else { return }
        session.begin(encryptionVersion(marker: markerValue, advertised: advertised), peripheral, writer) { problem in
            if let problem = problem { finish(5, problem) }
            self.writeAll(peripheral)
        }
    }

    func writeAll(_ peripheral: CBPeripheral) {
        guard let writer = writer else { return }
        for (index, packet) in packets.enumerated() {
            // A small gap between packets: Govee lights drop some that arrive back to back.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.06 * Double(index)) {
                peripheral.writeValue(self.session.encode(packet), for: writer, type: writeType(writer))
            }
        }
        // Without --read, finish once the last packet has had time to go out. With it, wait for the replies.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.06 * Double(packets.count) + (read ? 1.5 : 0.3)) {
            self.central.cancelPeripheralConnection(peripheral)
            finish(0)
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        if characteristic.uuid == markerChar {
            secure(peripheral, error == nil ? characteristic.value : nil)
        } else if let value = characteristic.value, let reply = session.receive(value, peripheral, writer), read {
            say(reply.map { String(format: "%02x", $0) }.joined())
        }
    }
}

// MARK: - Staying connected

// `serve <socket path>` keeps running and keeps lights connected between commands, so a change takes a fraction of
// a second instead of the 2-3 a fresh connection costs. Python sends one JSON line per connection on the Unix
// socket, {"args": ["send", ...]} or {"args": ["scan", "3"]}, and gets back {"lines": [...]}: the same lines a
// one-shot run writes, ending with "exit <code>". A light is let go after a minute without commands, so the Govee
// phone app can reach it; the server quits after ten quiet minutes, and Python starts it again when needed.
final class Connection {
    let peripheral: CBPeripheral
    var writer: CBCharacteristic?
    var notify: CBCharacteristic?
    var marker: CBCharacteristic?
    var session = Session()
    var ready = false
    var waiting: [(String?) -> Void] = []  // run once ready (nil) or failed (the reason)
    var lastUsed = Date()
    var collecting: [String]?  // its replies during a send with --read
    var setupSince: Date?  // connected, with the handshake under way
    var resetting = false  // dropped on purpose: its waiting requests wait for the new link
    var failedHandshakes = 0

    init(_ peripheral: CBPeripheral) {
        self.peripheral = peripheral
    }
}

final class Server: NSObject, CBCentralManagerDelegate, CBPeripheralDelegate {
    let path: String
    var central: CBCentralManager!
    var powered = false
    var connections: [UUID: Connection] = [:]
    var heard: [UUID: CBPeripheral] = [:]  // seen while scanning, so they can be connected by id
    var encrypts: [UUID: Bool] = [:]  // what each light's advertisement said
    var versions: [UUID: Int] = [:]  // the encryption each light used: a failed marker read on a reconnect isn't plain
    var hearing: [UUID: () -> Void] = [:]  // waiting to hear a light's advertisement
    var heardWithoutFlag = Set<UUID>()  // heard while waiting, but with no maker data
    var scanning: (until: Date, found: [String], seen: Set<UUID>)?
    var queues: [String: [(args: [String], done: ([String]) -> Void, since: Date)]] = [:]  // by light (or "scan")
    var busy = Set<String>()
    var lastRequest = Date()

    init(path: String) {
        self.path = path
        super.init()
        central = CBCentralManager(delegate: self, queue: nil)
        listen()
        Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { [weak self] _ in self?.tidy() }
        Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in self?.keepAlive() }
    }

    // A thread accepts connections; requests are handled on the main queue, one at a time for each light, so
    // several lights can take their commands at the same moment.
    func listen() {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8.prefix(MemoryLayout.size(ofValue: address.sun_path) - 1))
        withUnsafeMutableBytes(of: &address.sun_path) { buffer in
            buffer.copyBytes(from: bytes)
        }
        // Another copy already serving? Then this one leaves: two would fight over the same lights.
        let probe = socket(AF_UNIX, SOCK_STREAM, 0)
        let alive = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(probe, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        close(probe)
        if alive == 0 { exit(0) }
        unlink(path)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard fd >= 0, bound == 0, Darwin.listen(fd, 8) == 0 else {
            FileHandle.standardError.write(Data("can't listen on \(path)\n".utf8))
            exit(1)
        }
        chmod(path, 0o600)
        Thread {
            while true {
                let client = accept(fd, nil, nil)
                if client < 0 { continue }
                Thread { self.serve(client) }.start()
            }
        }.start()
    }

    func serve(_ client: Int32) {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while !data.contains(10), data.count < 65536 {
            let count = read(client, &buffer, buffer.count)
            if count <= 0 { break }
            data.append(contentsOf: buffer[0..<count])
        }
        let request = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        let args = request?["args"] as? [String] ?? []
        let done = DispatchSemaphore(value: 0)
        var lines: [String] = []
        DispatchQueue.main.async {
            self.enqueue(args) { result in
                lines = result
                done.signal()
            }
        }
        done.wait()
        if let reply = try? JSONSerialization.data(withJSONObject: ["lines": lines]) {
            reply.withUnsafeBytes { _ = write(client, $0.baseAddress, reply.count) }
            _ = write(client, "\n", 1)
        }
        close(client)
    }

    func enqueue(_ args: [String], _ done: @escaping ([String]) -> Void) {
        let key = args.first == "send" && args.count > 1 ? args[1] : "scan"
        queues[key, default: []].append((args, done, Date()))
        next(key)
    }

    func next(_ key: String) {
        guard !busy.contains(key), let (args, done, since) = queues[key]?.first else { return }
        if !powered && central.state != .unauthorized && central.state != .unsupported
            && Date().timeIntervalSince(since) < 10 {
            // Off, resetting or not known yet, as for a moment after the Mac wakes: wait for it.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { self.next(key) }
            return
        }
        queues[key]?.removeFirst()
        busy.insert(key)
        lastRequest = Date()
        var finished = false
        let finish: ([String]) -> Void = { lines in
            if finished { return }
            finished = true
            if let problem = lines.first(where: { $0.hasPrefix("error ") }) {
                NSLog("GoveeBluetooth: %@ %@: %@", args.first ?? "", key, problem)
            }
            self.busy.remove(key)
            done(lines)
            self.next(key)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 12) { finish(["error the light didn't answer in time", "exit 5"]) }
        guard powered else {
            finish(["error Bluetooth is off or not allowed for Govee Bluetooth", "exit 3"])
            return
        }
        switch args.first {
        case "scan":
            startScan(seconds: Double(args.dropFirst().first ?? "") ?? 3, done: finish)
        case "send":
            let read = args.contains("--read")
            let rest = Array(args.dropFirst()).filter { $0 != "--read" }
            guard let id = rest.first.flatMap(UUID.init(uuidString:)) else {
                finish(["error send needs a light id", "exit 2"])
                return
            }
            let decoded = rest.dropFirst().map(bytes)
            guard !decoded.isEmpty, !decoded.contains(where: { $0 == nil }) else {
                finish(["error send needs hex packets", "exit 2"])
                return
            }
            send(id, packets: decoded.compactMap { $0 }, read: read, alive: { !finished }, done: finish)
        default:
            finish(["error unknown command", "exit 2"])
        }
    }

    func startScan(seconds: Double, done: @escaping ([String]) -> Void) {
        scanning = (Date().addingTimeInterval(seconds), [], [])
        central.scanForPeripherals(withServices: nil, options: nil)
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) {
            self.central.stopScan()
            let found = self.scanning?.found ?? []
            self.scanning = nil
            done(found + ["exit 0"])
        }
    }

    func send(_ id: UUID, packets: [Data], read: Bool, alive: @escaping () -> Bool,
              done: @escaping ([String]) -> Void) {
        ready(id) { problem in
            guard alive() else { return }  // it timed out while waiting: too late to act
            guard problem == nil, let connection = self.connections[id], let writer = connection.writer else {
                done(["error " + (problem ?? "the light has no Govee command channel"), problem == "the light wasn't found" ? "exit 4" : "exit 5"])
                return
            }
            connection.lastUsed = Date()
            if read { connection.collecting = [] }
            for (index, packet) in packets.enumerated() {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05 * Double(index)) {
                    connection.peripheral.writeValue(connection.session.encode(packet), for: writer, type: writeType(writer))
                }
            }
            let after = 0.05 * Double(packets.count)
            if !read {
                DispatchQueue.main.asyncAfter(deadline: .now() + after + 0.05) { done(["exit 0"]) }
                return
            }
            // Wait for an "aa" answer to each "aa" question, or about a second at most. No answer at all means the
            // light can't read this connection's packets: connect again, with a new handshake, for the next try.
            let asked = packets.filter { $0.first == 0xAA }.count
            func check(_ tries: Int) {
                let replies = connection.collecting ?? []
                if asked > 0 && replies.isEmpty && tries == 0 {
                    connection.collecting = nil
                    NSLog("GoveeBluetooth: %@ didn't answer: connecting again", id.uuidString)
                    if self.connections[id] === connection { self.reset(connection) }
                    done(["error the light didn't answer", "exit 5"])
                } else if replies.filter({ $0.hasPrefix("aa") }).count >= asked || tries == 0 {
                    connection.collecting = nil
                    done(replies + ["exit 0"])
                } else {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { check(tries - 1) }
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + after) { check(24) }
        }
    }

    // Connects (or finds the light first) and calls back once it can take commands.
    func ready(_ id: UUID, listened: Bool = false, _ then: @escaping (String?) -> Void) {
        if let connection = connections[id], connection.ready, connection.peripheral.state == .connected {
            then(nil)
            return
        }
        if encrypts[id] == nil && !listened {  // hear its advertisement first: it says whether the light wants encryption
            hear(id) { self.ready(id, listened: true, then) }
            return
        }
        let peripheral = connections[id]?.peripheral ?? heard[id] ?? central.retrievePeripherals(withIdentifiers: [id]).first
        guard let found = peripheral else {
            // Not known yet: listen for it briefly.
            startScan(seconds: 4) { _ in
                if self.heard[id] != nil { self.ready(id, listened: true, then) } else { then("the light wasn't found") }
            }
            return
        }
        let connection = connections[id] ?? Connection(found)
        connections[id] = connection
        connection.waiting.append(then)
        switch found.state {
        case .connecting:
            break
        case .connected where connection.setupSince.map { Date().timeIntervalSince($0) < 8 } ?? false:
            break  // its handshake is under way: a second one on the same link fails
        case .connected:
            reset(connection)  // connected but not set up: a new link gets a clean handshake
        default:
            found.delegate = self
            central.connect(found)
        }
    }

    // Drops a link on purpose. didDisconnect connects again and keeps the waiting requests for the new link.
    func reset(_ connection: Connection) {
        connection.resetting = true
        connection.peripheral.delegate = self
        central.cancelPeripheralConnection(connection.peripheral)
    }

    func hear(_ id: UUID, _ then: @escaping () -> Void) {
        hearing[id] = then
        heardWithoutFlag.remove(id)
        central.scanForPeripherals(withServices: nil, options: [CBCentralManagerScanOptionAllowDuplicatesKey: true])
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
            // Heard for 3 s with no maker data: a light that doesn't send it, so plain. Not heard: ask again next time.
            if self.hearing[id] != nil && self.heardWithoutFlag.contains(id) { self.encrypts[id] = false }
            self.stopHearing(id)
        }
    }

    func stopHearing(_ id: UUID) {
        guard let then = hearing.removeValue(forKey: id) else { return }
        if hearing.isEmpty && scanning == nil { central.stopScan() }
        then()
    }

    func settle(_ peripheral: CBPeripheral, _ problem: String?) {
        guard let connection = connections[peripheral.identifier] else { return }
        connection.ready = problem == nil
        connection.setupSince = nil
        let waiting = connection.waiting
        connection.waiting = []
        waiting.forEach { $0(problem) }
    }

    // An H6076 drops a link that has no command for about 10 s, so a quiet light gets a power question every 4 s.
    func keepAlive() {
        let askPower = Data([0xAA, 0x01] + [UInt8](repeating: 0, count: 17) + [0xAB])
        for connection in connections.values where connection.ready && connection.peripheral.state == .connected
            && Date().timeIntervalSince(connection.lastUsed) > 4
            && !busy.contains(connection.peripheral.identifier.uuidString) {
            guard let writer = connection.writer else { continue }
            connection.peripheral.writeValue(connection.session.encode(askPower), for: writer, type: writeType(writer))
            connection.lastUsed = Date()
        }
    }

    func tidy() {
        if connections.isEmpty && Date().timeIntervalSince(lastRequest) > 600 && busy.isEmpty {
            unlink(path)
            exit(0)
        }
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        powered = central.state == .poweredOn
        NSLog("GoveeBluetooth: Bluetooth state %d", central.state.rawValue)
        if powered {
            // After Bluetooth was off or reset (as across sleep), the old light objects are void: get them again
            // and reconnect each light this app held.
            heard = [:]
            for peripheral in central.retrievePeripherals(withIdentifiers: Array(connections.keys)) {
                let connection = Connection(peripheral)
                connection.waiting = connections[peripheral.identifier]?.waiting ?? []
                connections[peripheral.identifier] = connection
                peripheral.delegate = self
                central.connect(peripheral)
            }
        }
        queues.keys.forEach(next)
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi: NSNumber) {
        let name = (advertisementData[CBAdvertisementDataLocalNameKey] as? String) ?? peripheral.name ?? ""
        guard isGovee(name) else { return }
        heard[peripheral.identifier] = peripheral
        if let flag = advertisesEncryption(advertisementData) {
            encrypts[peripheral.identifier] = flag
            stopHearing(peripheral.identifier)
        } else if hearing[peripheral.identifier] != nil {
            heardWithoutFlag.insert(peripheral.identifier)
        }
        if var scan = scanning, !scan.seen.contains(peripheral.identifier) {
            scan.seen.insert(peripheral.identifier)
            let entry: [String: Any] = ["id": peripheral.identifier.uuidString, "name": name, "rssi": rssi.intValue]
            if let json = try? JSONSerialization.data(withJSONObject: entry) {
                scan.found.append(String(decoding: json, as: UTF8.self))
            }
            scanning = scan
        }
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        guard let connection = connections[peripheral.identifier], connection.setupSince == nil else { return }
        NSLog("GoveeBluetooth: %@ connected", peripheral.identifier.uuidString)
        connection.setupSince = Date()
        connection.session = Session()
        peripheral.discoverServices([service])
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        settle(peripheral, "couldn't connect: \(error?.localizedDescription ?? "no reason given"). Is the Govee app connected to it?")
    }

    // Lights stay connected (see keepAlive), so a command needs no new connection and handshake. A dropped link
    // connects again at once: the request waits, through sleep or out of range, until the light is back. While this
    // app holds a light, the Govee phone app can't reach it.
    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        NSLog("GoveeBluetooth: %@ disconnected: %@", peripheral.identifier.uuidString, error?.localizedDescription ?? "")
        guard let connection = connections[peripheral.identifier] else { return }
        connection.ready = false
        connection.setupSince = nil
        if connection.resetting {
            connection.resetting = false
        } else {
            settle(peripheral, "the light disconnected")
        }
        if powered {
            central.connect(peripheral)
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard let found = peripheral.services?.first(where: { $0.uuid == service }) else {
            settle(peripheral, "this light doesn't offer Govee's Bluetooth service")
            return
        }
        peripheral.discoverCharacteristics([writeChar, notifyChar, markerChar], for: found)
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard let connection = connections[peripheral.identifier] else { return }
        let chars = service.characteristics ?? []
        connection.writer = chars.first { $0.uuid == writeChar }
        connection.notify = chars.first { $0.uuid == notifyChar }
        connection.marker = chars.first { $0.uuid == markerChar }
        if connection.writer == nil {
            settle(peripheral, "this light has no Govee command channel")
        } else if let notify = connection.notify {
            peripheral.setNotifyValue(true, for: notify)  // replies carry the handshake
        } else {
            secure(connection, nil)
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic,
                    error: Error?) {
        guard let connection = connections[peripheral.identifier] else { return }
        if let marker = connection.marker { peripheral.readValue(for: marker) } else { secure(connection, nil) }
    }

    // Ready once the encryption the light wants (if any) is set up.
    func secure(_ connection: Connection, _ marker: Data?) {
        guard let writer = connection.writer else { return }
        let id = connection.peripheral.identifier
        let version = max(encryptionVersion(marker: marker, advertised: encrypts[id]), versions[id] ?? 0)
        versions[id] = version
        NSLog("GoveeBluetooth: %@ encryption v%d (marker %@)", id.uuidString, version,
              marker.map { $0.map { String(format: "%02x", $0) }.joined() } ?? "not read")
        connection.session.begin(version, connection.peripheral, writer) { problem in
            guard self.connections[id] === connection else { return }  // a link from before a Bluetooth reset
            if let problem { NSLog("GoveeBluetooth: %@ not ready: %@", id.uuidString, problem) }
            if problem == Session.noAnswer && connection.failedHandshakes < 2 {
                connection.failedHandshakes += 1
                self.reset(connection)  // a second handshake on the same link fails: try a new link
            } else {
                connection.failedHandshakes = 0
                self.settle(connection.peripheral, problem)
            }
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard let connection = connections[peripheral.identifier] else { return }
        if characteristic.uuid == markerChar {
            secure(connection, error == nil ? characteristic.value : nil)
        } else if let value = characteristic.value,
                  let reply = connection.session.receive(value, peripheral, connection.writer),
                  connection.collecting != nil {
            connection.collecting?.append(reply.map { String(format: "%02x", $0) }.joined())
        }
    }
}

var arguments = Array(CommandLine.arguments.dropFirst())
if let flag = arguments.firstIndex(of: "--out") {
    arguments.removeSubrange(flag..<min(flag + 2, arguments.count))
}
if arguments.first == "serve", arguments.count >= 2 {
    let server = Server(path: arguments[1])
    withExtendedLifetime(server) { RunLoop.main.run() }
} else {
    let link = Link(arguments: arguments)
    withExtendedLifetime(link) { RunLoop.main.run() }
}
