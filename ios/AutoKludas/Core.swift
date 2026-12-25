import Foundation

// MARK: Kļūdu kodi

func describe(_ code: String) -> String {
    if let t = dtcText[code] { return t }
    let c = Array(code)
    guard c.count == 5 else { return "Nezināms kods" }
    if code.hasPrefix("P03"), let n = Int(String(c[3...])), (1...12).contains(n) {
        return "Aizdedzes izlaidumi \(n). cilindrā"
    }
    let own = c[1] == "1" || (c[0] == "P" && c[1] == "3" && c[2] < "4") || (c[0] != "P" && c[1] != "0")
    if own { return "Ražotāja specifisks kods. Nozīme jāmeklē konkrētajam modelim" }
    let none = ". Precīza apraksta šajā lietotnē nav"
    switch c[0] {
    case "P":
        let area: [Character: String] = [
            "0": "degvielas, gaisa vai izplūdes kontrole", "1": "degvielas un gaisa mērīšana",
            "2": "degvielas iesmidzināšana", "3": "aizdedze vai izlaidumi", "4": "izplūdes kontrole",
            "5": "ātrums, brīvgaita vai palīgsistēmas", "6": "vadības bloks", "7": "pārnesumkārba",
            "8": "pārnesumkārba", "9": "pārnesumkārba", "A": "hibrīda piedziņa"]
        return "Joma: " + ((c[1] == "0" ? area[c[2]] : nil) ?? "dzinējs vai pārnesumkārba") + none
    case "C": return "Šasija (bremzes, stūre, balstiekārta)" + none
    case "B": return "Virsbūve" + none
    default: return "Sakari starp vadības blokiem" + none
    }
}

// MARK: ELM327 atbilžu parsēšana

struct Msg { let ecu: String; let d: [Int]; let can: Bool }

func hexBytes(_ s: String) -> [Int] {
    let c = Array(s)
    return stride(from: 0, to: c.count - 1, by: 2).compactMap { Int(String(c[$0...($0 + 1)]), radix: 16) }
}

/// Saprot CAN 11 un 29 bitu kadrus (arī vairāku kadru atbildes) un vecākos protokolus. Galvenēm jābūt ieslēgtām.
func parse(_ raw: String) -> (msgs: [Msg], broken: Bool) {
    struct Part { var n: Int; var d: [Int]; var s: Int }
    var out: [Msg] = [], part: [String: Part] = [:], broken = false
    let hex = Set("0123456789ABCDEF")
    for line in raw.components(separatedBy: CharacterSet(charactersIn: "\r\n")) {
        let l = line.filter { !$0.isWhitespace }.uppercased()
        guard l.count >= 6, l.allSatisfy(hex.contains) else { continue }
        let ecu: String, d: [Int]
        if l.count % 2 == 1 {
            ecu = String(l.prefix(3)); d = hexBytes(String(l.dropFirst(3)))
        } else if l.hasPrefix("18DA") {
            ecu = String(l.prefix(8)); d = hexBytes(String(l.dropFirst(8)))
        } else {
            let b = hexBytes(l)
            if b.count > 4 { out.append(Msg(ecu: String(Array(l)[4...5]), d: Array(b[3..<(b.count - 1)]), can: false)) }
            continue
        }
        guard let first = d.first else { continue }
        switch first >> 4 {
        case 0:
            let n = first & 15
            if d.count < n + 1 { broken = true } else if n > 0 { out.append(Msg(ecu: ecu, d: Array(d[1...n]), can: true)) }
        case 1:
            if part[ecu] != nil || d.count < 3 { broken = true }
            if d.count >= 3 { part[ecu] = Part(n: (first & 15) << 8 | d[1], d: Array(d[2...]), s: 1) }
        case 2:
            guard var p = part[ecu], first & 15 == p.s else { broken = true; continue }
            p.d += d.dropFirst(); p.s = (p.s + 1) & 15
            if p.d.count >= p.n { out.append(Msg(ecu: ecu, d: Array(p.d.prefix(p.n)), can: true)); part[ecu] = nil }
            else { part[ecu] = p }
        default: break
        }
    }
    return (out, broken || !part.isEmpty)
}

func dtcs(_ msgs: [Msg], sid: Int) -> [String] {
    var r: [String] = []
    for m in msgs where m.d.first == sid {
        let b = Array(m.d.dropFirst(m.can ? 2 : 1))
        for i in stride(from: 0, to: b.count - 1, by: 2) where b[i] != 0 || b[i + 1] != 0 {
            let a = b[i]
            let s = ["P", "C", "B", "U"][a >> 6] + String(a >> 4 & 3) + String(format: "%X%02X", a & 15, b[i + 1])
            if !r.contains(s) { r.append(s) }
        }
    }
    return r
}

// MARK: Rādījumi

struct Scale { var map = 1.0; var maf = 0.01 }

struct Gauge: Identifiable {
    let id: Int, name: String, unit: String, max: Double, need: Int
    let calc: ([Int], Scale) -> Double?
    var pid: Int { id & 255 }
    var digits: Int { id == 0x42 || id == 0x10 ? 1 : 0 }
}

let allGauges: [Gauge] = [
    Gauge(id: 0x0C, name: "Apgriezieni", unit: "apgr./min", max: 6000, need: 2) { d, _ in Double(d[0] * 256 + d[1]) / 4 },
    Gauge(id: 0x0D, name: "Ātrums", unit: "km/h", max: 200, need: 1) { d, _ in Double(d[0]) },
    Gauge(id: 0x05, name: "Dzesēšanas šķidrums", unit: "°C", max: 130, need: 1) { d, _ in Double(d[0] - 40) },
    Gauge(id: 0x04, name: "Motora slodze", unit: "%", max: 100, need: 1) { d, _ in Double(d[0]) / 2.55 },
    Gauge(id: 0x0B, name: "Spiediens ieplūdē", unit: "kPa", max: 255, need: 1) { d, s in Double(d[0]) * s.map },
    Gauge(id: 0x10, name: "Gaisa plūsma", unit: "g/s", max: 200, need: 2) { d, s in Double(d[0] * 256 + d[1]) * s.maf },
    Gauge(id: 0x0F, name: "Ieplūdes gaiss", unit: "°C", max: 80, need: 1) { d, _ in Double(d[0] - 40) },
    Gauge(id: 0x11, name: "Drosele", unit: "%", max: 100, need: 1) { d, _ in Double(d[0]) / 2.55 },
    Gauge(id: 0x2C, name: "EGR pieprasītais", unit: "%", max: 100, need: 1) { d, _ in Double(d[0]) / 2.55 },
    Gauge(id: 0x2D, name: "EGR novirze", unit: "%", max: 100, need: 1) { d, _ in Double(d[0] - 128) / 1.28 },
    Gauge(id: 0x169, name: "EGR A pieprasītais", unit: "%", max: 100, need: 2) { d, _ in d[0] & 1 != 0 ? Double(d[1]) / 2.55 : nil },
    Gauge(id: 0x269, name: "EGR A faktiskais", unit: "%", max: 100, need: 3) { d, _ in d[0] & 2 != 0 ? Double(d[2]) / 2.55 : nil },
    Gauge(id: 0x369, name: "EGR A novirze", unit: "%", max: 100, need: 4) { d, _ in d[0] & 4 != 0 ? Double(d[3] - 128) / 1.28 : nil },
    Gauge(id: 0x2F, name: "Degvielas līmenis", unit: "%", max: 100, need: 1) { d, _ in Double(d[0]) / 2.55 },
    Gauge(id: 0x42, name: "Spriegums", unit: "V", max: 16, need: 2) { d, _ in Double(d[0] * 256 + d[1]) / 1000 },
]
func gauge(_ id: Int) -> Gauge? { allGauges.first { $0.id == id } }

func num(_ x: Double, _ digits: Int = 1) -> String {
    String(format: "%.\(digits)f", x).replacingOccurrences(of: ".", with: ",")
}
func mmss(_ s: Double) -> String { String(format: "%d:%02d", Int(s) / 60, Int(s) % 60) }

// MARK: Brauciens

struct Trip: Codable, Identifiable {
    struct Row: Codable { let t: Double; let v: [Double?] }
    struct Stat: Identifiable { let id: Int; let gauge: Gauge; let min, avg, max: Double }
    var id = UUID()
    var start = Date()
    var demo = false
    var ids: [Int]
    var rows: [Row] = []
    var length: Double { rows.last?.t ?? 0 }

    var stats: [Stat] {
        ids.enumerated().compactMap { i, id in
            let v = rows.compactMap { $0.v[i] }
            guard let g = gauge(id), let lo = v.min(), let hi = v.max() else { return nil }
            return Stat(id: id, gauge: g, min: lo, avg: v.reduce(0, +) / Double(v.count), max: hi)
        }
    }
    /// Atskaite ar tabulu. `limit` ierobežo rindu skaitu, lai tekstu var iekopēt sarunā.
    func text(limit: Int = .max) -> String {
        let k = Swift.max(1, Int((Double(rows.count) / Double(limit)).rounded(.up)))
        var o = [(demo ? "DEMO " : "") + "OBD2 brauciens \(dateText(start)), \(mmss(length)), mērījumi: \(rows.count)" + (k > 1 ? " (tabulā katrs \(k).)" : "")]
        o += stats.map { "\($0.gauge.name): min \(num($0.min)), vid. \(num($0.avg)), max \(num($0.max)) \($0.gauge.unit)" }
        o += ["", (["sek"] + ids.map { id in gauge(id).map { "\($0.name) \($0.unit)" } ?? "\(id)" }).joined(separator: ";")]
        for (i, r) in rows.enumerated() where i % k == 0 {
            o.append(([String(format: "%.1f", r.t)] + r.v.map { $0.map { String(format: "%.1f", $0) } ?? "" }).joined(separator: ";"))
        }
        return o.joined(separator: "\n")
    }
}

func dateText(_ d: Date) -> String {
    let f = DateFormatter(); f.locale = Locale(identifier: "lv_LV"); f.dateFormat = "dd.MM.yyyy. HH:mm"
    return f.string(from: d)
}
