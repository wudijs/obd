import SwiftUI

@MainActor final class Model: ObservableObject {
    enum Phase { case idle, scanning, working, ready }
    struct Past: Codable, Identifiable { var id = UUID(); let at: Date; let codes: [String] }

    @Published var phase = Phase.idle
    @Published var status = "Nav savienots"
    @Published var error: String?
    @Published var found: [Bluetooth.Found] = []
    @Published var reading: Reading?
    @Published var busy = false
    @Published var live: [Int: Double] = [:]
    @Published var trip: Trip?
    @Published var limit: Double?
    @Published var trips: [Trip] = []
    @Published var past: [Past] = []
    @Published private(set) var logs: [String] = []
    @Published private(set) var car: Car?

    var watching = false { didSet { runLive() } }
    private let bt = Bluetooth()
    private var began = Date(), saved = Date(), liveTask: Task<Void, Never>?

    init() {
        bt.log = { [weak self] s in MainActor.assumeIsolated { self?.log(s) } }
        bt.onState = { [weak self] s in MainActor.assumeIsolated { self?.error = s } }
        bt.onFound = { [weak self] f in MainActor.assumeIsolated { self?.see(f) } }
        bt.onLost = { [weak self] in MainActor.assumeIsolated { self?.disconnect("Adapteris atvienojās. Savienojies vēlreiz.") } }
        load()
    }
    func log(_ s: String) {
        let f = DateFormatter(); f.dateFormat = "HH:mm:ss"
        logs.append(f.string(from: Date()) + " " + s)
        if logs.count > 400 { logs.removeFirst(logs.count - 400) }
    }

    // MARK: Savienojums

    func scan() { error = nil; found = []; logs = []; phase = .scanning; status = "Meklēju adapteri…"; bt.scan() }
    func stopScan() { bt.stopScan(); phase = .idle; status = "Nav savienots" }
    private func see(_ f: Bluetooth.Found) {
        guard phase == .scanning else { return }
        if let i = found.firstIndex(where: { $0.id == f.id }) { if f.likely && !found[i].likely { found[i] = f } } else { found.append(f) }
        if UserDefaults.standard.string(forKey: "adapter") == f.id.uuidString { connect(f) }
    }
    func connect(_ f: Bluetooth.Found) {
        guard phase == .scanning else { return }
        phase = .working; status = "Savienojos…"
        Task {
            do {
                try await bt.connect(f.peripheral)
                try await begin(bt, demo: false)
                UserDefaults.standard.set(f.id.uuidString, forKey: "adapter")
            } catch { fail(error) }
        }
    }
    func demo() {
        guard phase == .idle else { return }
        error = nil; logs = []; phase = .working; status = "Savienojos…"
        Task { do { try await begin(DemoLink(), demo: true) } catch { fail(error) } }
    }
    private func begin(_ link: AdapterLink, demo: Bool) async throws {
        let c = Car(elm: Elm(link: link) { [weak self] s in self?.log(s) }, demo: demo)
        car = c
        try await c.start { status = $0 }
        phase = .ready; status = demo ? "Demo: izdomāti dati" : "Savienots ar adapteri"
        await readCodes()
        runLive()
    }
    private func fail(_ e: Error) {
        UserDefaults.standard.removeObject(forKey: "adapter")
        // Ja savienojums jau pārtrūka, paziņojums ir parādīts.
        if phase != .idle { disconnect(e.localizedDescription) }
    }
    func disconnect(_ why: String? = nil) {
        stopTrip()
        if let why { log(why) }
        phase = .idle; status = "Nav savienots"; reading = nil; busy = false; live = [:]
        car?.elm.close(); bt.close(); car = nil
        error = why
    }

    // MARK: Kļūdas

    func readCodes() async {
        guard !busy, let c = car else { return }
        busy = true; error = nil; reading = nil
        do {
            let r = try await c.readCodes()
            guard c === car else { return }
            reading = r
            if !c.demo && r.stored.ok { past.insert(Past(at: r.at, codes: r.all), at: 0); past = Array(past.prefix(50)); store(past, "past") }
        } catch { if c === car { self.error = error.localizedDescription } }
        if c === car { busy = false }
    }
    func clearCodes() async {
        guard !busy, let c = car else { return }
        busy = true; error = nil
        do { try await c.clearCodes() } catch {
            if c === car { self.error = error.localizedDescription; busy = false }
            return
        }
        guard c === car else { return }
        busy = false
        await readCodes()
    }
    var report: String {
        guard let r = reading, let c = car else { return "" }
        func part(_ t: String, _ l: CodeList) -> String {
            t + ": " + (l.codes.isEmpty ? (l.ok ? "nav" : "netika nolasītas") : l.codes.map { "\n  \($0) \(describe($0))" }.joined())
        }
        return [(c.demo ? "DEMO " : "") + "OBD2 atskaite " + dateText(r.at), c.vin.isEmpty ? nil : "VIN: " + c.vin,
                r.lamp.map { "Motora lampiņa: " + ($0 ? "ieslēgta" : "izslēgta") },
                part("Apstiprinātās", r.stored), part("Gaidošās", r.pending), part("Pastāvīgās", r.permanent)].compactMap { $0 }.joined(separator: "\n")
    }

    // MARK: Dati un braucieni

    private func runLive() {
        guard liveTask == nil, phase == .ready, watching || trip != nil else { return }
        liveTask = Task { await loop(); liveTask = nil }
    }
    private func loop() async {
        var misses = 0
        while let c = car, watching || trip != nil {
            if busy { await pause(0.2); continue }
            var row: [Int: Double] = [:], pids: [Int] = []
            for g in c.gauges where !pids.contains(g.pid) { pids.append(g.pid) }
            if pids.isEmpty { return }
            for pid in pids {
                guard c === car, watching || trip != nil, !busy else { break }
                do {
                    if let v = try await c.values(pid: pid) { misses = 0; row.merge(v) { $1 }; live.merge(v) { $1 } }
                    else { for g in c.gauges where g.pid == pid { live[g.id] = nil } }
                } catch {
                    guard c === car else { return }
                    for g in c.gauges where g.pid == pid { live[g.id] = nil }
                    misses += 1
                    if misses > 4 {
                        stopTrip(); watching = false
                        self.error = "Mašīna vairs neatbild. Pārbaudi aizdedzi un atver sadaļu Dati vēlreiz."
                        return
                    }
                }
            }
            if !row.isEmpty { add(row) }
            await pause(0.05)
        }
    }
    func startTrip(limit: Double?) {
        guard let c = car, trip == nil else { return }
        error = nil; began = Date(); saved = began; self.limit = limit
        trip = Trip(start: began, demo: c.demo, ids: c.gauges.map(\.id))
        UIApplication.shared.isIdleTimerDisabled = true
        runLive()
    }
    private func add(_ row: [Int: Double]) {
        guard var t = trip else { return }
        let s = (Date().timeIntervalSince(began) * 10).rounded() / 10
        t.rows.append(.init(t: s, v: t.ids.map { row[$0].map { ($0 * 10).rounded() / 10 } }))
        trip = t
        if Date().timeIntervalSince(saved) > 15 { saved = Date(); save(t) }
        if let l = limit, s >= l { stopTrip() } else if t.rows.count >= 20000 { stopTrip() }
    }
    func stopTrip() {
        guard let t = trip else { return }
        trip = nil; limit = nil
        UIApplication.shared.isIdleTimerDisabled = false
        guard !t.rows.isEmpty else { return }
        trips.insert(t, at: 0); save(t)
    }
    func delete(_ t: Trip) { trips.removeAll { $0.id == t.id }; try? FileManager.default.removeItem(at: file("trip-\(t.id)")) }

    // MARK: Glabāšana (tikai šajā ierīcē)

    private func file(_ n: String) -> URL { FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent(n + ".json") }
    private func store<T: Encodable>(_ v: T, _ n: String) {
        do { try JSONEncoder().encode(v).write(to: file(n), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication]) }
        catch { self.error = "Neizdevās saglabāt datus telefonā: " + error.localizedDescription }
    }
    private func save(_ t: Trip) { if !t.demo { store(t, "trip-\(t.id)") } }
    private func load() {
        let d = JSONDecoder()
        if let x = try? Data(contentsOf: file("past")) { past = (try? d.decode([Past].self, from: x)) ?? [] }
        let dir = file("x").deletingLastPathComponent()
        trips = ((try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.lastPathComponent.hasPrefix("trip-") }
            .compactMap { try? d.decode(Trip.self, from: Data(contentsOf: $0)) }.sorted { $0.start > $1.start }
    }
}
