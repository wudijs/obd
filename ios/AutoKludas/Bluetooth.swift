import CoreBluetooth

/// Bluetooth LE adapteris. Visi atzvani nāk galvenajā rindā.
final class Bluetooth: NSObject, AdapterLink, CBCentralManagerDelegate, CBPeripheralDelegate {
    struct Found: Identifiable { let peripheral: CBPeripheral; let name: String; let likely: Bool; var id: UUID { peripheral.identifier } }

    var onData: ((String) -> Void)?
    var onFound: ((Found) -> Void)?
    var onState: ((String?) -> Void)?
    var onLost: (() -> Void)?
    var log: (String) -> Void = { _ in }

    private var central: CBCentralManager?
    private var peripheral: CBPeripheral?
    private var notify: CBCharacteristic?, target: CBCharacteristic?
    private var type = CBCharacteristicWriteType.withResponse
    private var ready: CheckedContinuation<Void, Error>?
    private var left = 0, attempt = 0, scanning = false, linked = false

    private static let known: [(String, String, String)] = [
        ("FFF0", "FFF1", "FFF2"), ("FFE0", "FFE1", "FFE1"), ("18F0", "2AF0", "2AF1"),
        ("E7810A71-73AE-499D-8C15-FAA9AEF0C3F2", "BEF8D6C9-9C21-4C9E-B632-BD58C1009F9F", "BEF8D6C9-9C21-4C9E-B632-BD58C1009F9F")]

    func scan() {
        scanning = true
        if let c = central { centralManagerDidUpdateState(c) } else { central = CBCentralManager(delegate: self, queue: .main) }
    }
    func stopScan() { scanning = false; if central?.state == .poweredOn { central?.stopScan() } }

    func centralManagerDidUpdateState(_ c: CBCentralManager) {
        switch c.state {
        case .poweredOn:
            onState?(nil)
            if scanning { c.scanForPeripherals(withServices: nil) }
        case .poweredOff: onState?("Bluetooth ir izslēgts. Ieslēdz to iPhone iestatījumos."); lost()
        case .unauthorized: onState?("Lietotnei nav atļauts Bluetooth. Atļauj to iPhone iestatījumos pie šīs lietotnes.")
        case .unsupported: onState?("Šī ierīce neatbalsta Bluetooth LE.")
        default: break
        }
    }
    func centralManager(_ c: CBCentralManager, didDiscover p: CBPeripheral, advertisementData ad: [String: Any], rssi: NSNumber) {
        let name = ad[CBAdvertisementDataLocalNameKey] as? String ?? p.name ?? ""
        let ids = ad[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID] ?? []
        let u = name.uppercased()
        let likely = ids.contains(CBUUID(string: "FFF0")) || ["OBD", "ELM", "LINK", "IOS-V", "VGATE", "ICAR"].contains { u.contains($0) }
        guard likely || !name.isEmpty else { return }
        onFound?(Found(peripheral: p, name: name.isEmpty ? "Bez nosaukuma" : name, likely: likely))
    }

    @MainActor func connect(_ p: CBPeripheral) async throws {
        stopScan()
        peripheral = p; p.delegate = self; attempt = 1
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            ready = c
            begin()
            DispatchQueue.main.asyncAfter(deadline: .now() + 30) { [weak self] in
                self?.finish(Fail("Adapteris 30 sekundēs neatbildēja uz savienojumu. Aizver citas OBD lietotnes un mēģini vēlreiz."))
            }
        }
    }
    private func begin() {
        guard let p = peripheral else { return }
        log("Savienojos ar \(p.name ?? "adapteri"), mēģinājums \(attempt)")
        central?.connect(p)
    }
    private func finish(_ e: Error?) {
        guard let c = ready else { return }
        ready = nil
        if let e { close(); c.resume(throwing: e) } else { linked = true; c.resume() }
    }
    private func retry(_ e: Error?) {
        log("✗ " + (e?.localizedDescription ?? "savienojums neizdevās"))
        guard ready != nil else { return }
        if attempt >= 3 { finish(e ?? Fail("Neizdevās savienoties ar adapteri.")); return }
        attempt += 1
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in if self?.ready != nil { self?.begin() } }
    }
    private func lost() {
        guard linked else { return }
        linked = false; onLost?()
    }
    func close() {
        linked = false
        if let p = peripheral, central?.state == .poweredOn { central?.cancelPeripheralConnection(p) }
        peripheral = nil; notify = nil; target = nil
    }

    func centralManager(_ c: CBCentralManager, didConnect p: CBPeripheral) { log("Bluetooth savienots"); p.discoverServices(nil) }
    func centralManager(_ c: CBCentralManager, didFailToConnect p: CBPeripheral, error: Error?) { retry(error) }
    func centralManager(_ c: CBCentralManager, didDisconnectPeripheral p: CBPeripheral, error: Error?) {
        guard p == peripheral else { return }
        if ready != nil { retry(error) } else { lost() }
    }
    func peripheral(_ p: CBPeripheral, didDiscoverServices error: Error?) {
        let s = p.services ?? []
        log("Servisi: " + s.map(\.uuid.uuidString).joined(separator: ", "))
        guard error == nil, !s.isEmpty else { finish(error ?? Fail("Adapterī neatradu Bluetooth servisus.")); return }
        left = s.count
        s.forEach { p.discoverCharacteristics(nil, for: $0) }
    }
    func peripheral(_ p: CBPeripheral, didDiscoverCharacteristicsFor s: CBService, error: Error?) {
        left -= 1
        guard left == 0 else { return }
        func hears(_ c: CBCharacteristic) -> Bool { !c.properties.isDisjoint(with: [.notify, .indicate]) }
        func takes(_ c: CBCharacteristic) -> Bool { !c.properties.isDisjoint(with: [.write, .writeWithoutResponse]) }
        for (sv, n, w) in Self.known {
            guard let cs = p.services?.first(where: { $0.uuid == CBUUID(string: sv) })?.characteristics,
                  let a = cs.first(where: { $0.uuid == CBUUID(string: n) && hears($0) }) ?? cs.first(where: hears),
                  let b = cs.first(where: { $0.uuid == CBUUID(string: w) && takes($0) }) ?? cs.first(where: takes) else { continue }
            notify = a; target = b
            type = b.properties.contains(.write) ? .withResponse : .withoutResponse
            log("Klausos \(a.uuid.uuidString), rakstu \(b.uuid.uuidString)")
            p.setNotifyValue(true, for: a)
            return
        }
        finish(Fail("Šī ierīce neizskatās pēc OBD adaptera."))
    }
    func peripheral(_ p: CBPeripheral, didUpdateNotificationStateFor c: CBCharacteristic, error: Error?) {
        guard c == notify else { return }
        finish(error)
    }
    func peripheral(_ p: CBPeripheral, didUpdateValueFor c: CBCharacteristic, error: Error?) {
        if let d = c.value, c == notify { onData?(String(decoding: d, as: UTF8.self)) }
    }
    func peripheral(_ p: CBPeripheral, didWriteValueFor c: CBCharacteristic, error: Error?) {
        if let error { log("Rakstīšana: " + error.localizedDescription) }
    }
    func write(_ s: String) {
        guard let p = peripheral, let t = target else { return }
        p.writeValue(Data(s.utf8), for: t, type: type) // visas komandas ir īsākas par 20 baitiem
    }
    func otherWay() -> Bool {
        guard type == .withResponse, target?.properties.contains(.writeWithoutResponse) == true else { return false }
        type = .withoutResponse; log("Mēģinu citu rakstīšanas veidu"); return true
    }
}
