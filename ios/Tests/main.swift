import Foundation

/// Simulēta mašīna; atbildes sadala pa 20 baitiem kā īsts Bluetooth.
final class MockLink: AdapterLink {
    var onData: ((String) -> Void)?
    let answer: (String) -> String?
    var sent: [String] = []
    init(_ a: @escaping (String) -> String?) { answer = a }
    func otherWay() -> Bool { false }
    func close() {}
    func write(_ s: String) {
        let c = s.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !c.isEmpty else { return }
        sent.append(c)
        guard let r = answer(c) else { return }
        let o = Array(r + "\r\r>")
        for (n, i) in stride(from: 0, to: o.count, by: 20).enumerated() {
            let part = String(o[i..<min(i + 20, o.count)])
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.003 * Double(n + 1)) { self.onData?(part) }
        }
    }
}
var failed = 0
func check(_ ok: Bool, _ name: String) { print(ok ? "ok   " : "FAIL ", name); if !ok { failed += 1; print("::error::Tests: \(name)") } }

@MainActor func car(_ f: @escaping (String) -> String?) -> (Car, MockLink) {
    let l = MockLink(f); return (Car(elm: Elm(link: l) { _ in }, demo: false), l)
}
func mazda(rpm: Int = 0, refuse: Bool = false) -> (String) -> String? {
    { c in
        switch c {
        case "0100": return "SEARCHING...\r7E8064100183B8011AA\r7E9064100000000010AA".replacingOccurrences(of: "7E9064100000000010AA", with: "7E90641000000000100")
        case "0120": return "7E8064120000000010"  + "0"
        case "0140": return "7E8064140400300010" + "0"
        case "0160": return "7E8064160008000000" + "0"
        case "014F": return "7E806414F000000FF00"
        case "0150": return "7E8064150000000000" + "0"
        case "0101": return "7E8064101820765000" + "0"
        case "03": return "7E80643020401068300"
        case "07": return "7E8024700000000000" + "0"
        case "0A": return "NO DATA"
        case "010B": return "7E803410B0C000000" + "00"
        case "010C": return "7E804410C" + String(format: "%04X", rpm * 4) + "000000"
        case "0169": return "7E81009416907804094\r7E8210000000000" + "0000"
        case "04": return refuse ? "7E8037F042200000000" : "7E8037F047800000000\r7E80144000000000000"
        default: return c.hasPrefix("0") ? "NO DATA" : "OK"
        }
    }
}

@MainActor func run() async {
    check(dtcs(parse("7E8100A430403010420\r7E90443010700000000\r7E821017102990000AA").msgs, sid: 0x43) == ["P0700", "P0301", "P0420", "P0171", "P0299"], "vairāku kadru un bloku atbilde")
    check(parse("7E8100A4304030104\r7E82201710000000000").broken, "pazudis kadrs tiek pamanīts")
    check(dtcs(parse("486B1043030101710000AA").msgs, sid: 0x43) == ["P0301", "P0171"], "vecais protokols")
    check(dtcs(parse("18DAF1100443010401AAAA").msgs, sid: 0x43) == ["P0401"], "29 bitu CAN")
    check(parse("zzz\r7E8\r\r7E8F").msgs.isEmpty, "bojāti dati neavarē")
    check(describe("P0304") == "Aizdedzes izlaidumi 4. cilindrā" && describe("P0683").contains("kvēlsveču") && describe("P1234").contains("Ražotāja"), "apraksti")
    do {
        let (c, _) = car(mazda()); try await c.start { _ in }
        let r = try await c.readCodes()
        check(r.stored.codes == ["P0401", "P0683"] && r.stored.ok && r.lamp == true, "Mazda kodi")
        check(!r.permanent.ok && r.pending.ok && r.pending.codes.isEmpty, "neatbalstīts saraksts nav 'nav kļūdu'")
        let p = try await c.values(pid: 0x0B); check(p?[0x0B] == 120, "spiediena mērogs")
        let e = try await c.values(pid: 0x69); check(abs((e?[0x269] ?? 0) - 25.1) < 0.1 && e?.count == 3, "dīzeļa EGR")
        try await c.clearCodes(); check(true, "dzēšana")
    } catch { check(false, "Mazda: \(error.localizedDescription)") }
    do {
        let (c, l) = car(mazda(rpm: 800)); try await c.start { _ in }
        do { try await c.clearCodes(); check(false, "dzēš ar strādājošu motoru") } catch { check(!l.sent.contains("04"), "ar strādājošu motoru nedzēš") }
        let (d, _) = car(mazda(refuse: true)); try await d.start { _ in }
        do { try await d.clearCodes(); check(false, "atteikta dzēšana") } catch { check(true, "atteikta dzēšana tiek paziņota") }
    } catch { check(false, error.localizedDescription) }
    do {
        let (c, _) = car { $0.hasPrefix("0") ? "UNABLE TO CONNECT" : "OK" }
        try await c.start { _ in }; check(false, "aizdedze izslēgta")
    } catch { check(error.localizedDescription.contains("aizdedze"), "aizdedze izslēgta") }
    do {
        let e = Elm(link: MockLink { $0 == "A" ? nil : "OK" }) { _ in }
        async let a = try? e.send("A", timeout: 0.3); async let b = try? e.send("B")
        let (x, y) = await (a, b); check(x == nil && y == "OK", "noildze un komandu rinda")
    }
    do {
        let c = Car(elm: Elm(link: DemoLink()) { _ in }, demo: true); try await c.start { _ in }
        let r = try await c.readCodes(); check(r.all == ["P0401", "P0683"] && c.vin.count == 17 && c.gauges.count >= 10, "demo (\(c.gauges.count) rādītāji)")
        try await c.clearCodes(); let z = try await c.readCodes(); check(z.all.isEmpty && z.stored.ok, "demo dzēšana")
    } catch { check(false, "demo: \(error.localizedDescription)") }
    var t = Trip(ids: [0x0C, 0x0D]); t.rows = (0..<900).map { .init(t: Double($0), v: [Double($0), nil]) }
    let copy = try? JSONDecoder().decode(Trip.self, from: JSONEncoder().encode(t))
    check(copy?.rows.count == 900 && t.text(limit: 300).split(separator: "\n").count == 303 && t.stats.count == 1, "brauciens")
    print(failed == 0 ? "VISI TESTI OK" : "KĻŪDAS: \(failed)"); exit(failed == 0 ? 0 : 1)
}
Task { await run() }
RunLoop.main.run()
