import Foundation

struct Fail: LocalizedError { let text: String; init(_ t: String) { text = t }; var errorDescription: String? { text } }

/// Kanāls līdz adapterim: īsts Bluetooth, demo vai tests.
protocol AdapterLink: AnyObject {
    var onData: ((String) -> Void)? { get set }
    func write(_ s: String)
    func close()
    /// Pārslēdz rakstīšanas veidu; false, ja cita nav.
    func otherWay() -> Bool
}

func pause(_ seconds: Double) async { try? await Task.sleep(nanoseconds: UInt64(seconds * 1e9)) }

/// Sūta ELM327 komandas pa vienai un gaida ">" zīmi.
@MainActor final class Elm {
    let link: AdapterLink
    var log: (String) -> Void
    private(set) var alive = true
    private var buf = "", token = 0, busy = false
    private var pend: CheckedContinuation<String, Error>?
    private var queue: [CheckedContinuation<Void, Never>] = []

    init(link: AdapterLink, log: @escaping (String) -> Void) {
        self.link = link; self.log = log
        link.onData = { [weak self] s in MainActor.assumeIsolated { self?.receive(s) } }
    }
    private func receive(_ s: String) {
        buf += s.replacingOccurrences(of: "\0", with: "")
        if let p = pend, let i = buf.firstIndex(of: ">") {
            let r = String(buf[..<i]); buf = ""; pend = nil; p.resume(returning: r)
        }
    }
    func close() {
        guard alive else { return }
        alive = false; link.close()
        if let p = pend { pend = nil; p.resume(throwing: Fail("Savienojums ir pārtrūcis.")) }
    }
    func send(_ cmd: String, timeout: Double = 5) async throws -> String {
        if busy { await withCheckedContinuation { queue.append($0) } } else { busy = true }
        defer { if queue.isEmpty { busy = false } else { queue.removeFirst().resume() } }
        guard alive else { throw Fail("Savienojums ir pārtrūcis.") }
        buf = ""; token += 1
        let t = token
        do {
            let raw: String = try await withCheckedThrowingContinuation { c in
                pend = c
                Task { [weak self] in
                    await pause(timeout)
                    guard let self, self.token == t, let p = self.pend else { return }
                    self.pend = nil; p.resume(throwing: Fail("Adapteris neatbildēja uz komandu \(cmd)."))
                }
                link.write(cmd + "\r")
            }
            let r = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            log(cmd + " → " + r.split(whereSeparator: \.isNewline).joined(separator: " | "))
            return r
        } catch {
            log(cmd + " ✗ " + error.localizedDescription)
            // Atstarpe pārtrauc iesāktu komandu; "\r" to atkārtotu.
            if alive { link.write(" "); await pause(0.4); buf = "" }
            throw error
        }
    }
}

struct Answer { let raw: String; let good: [Msg]; let refused: Bool; let bad: Bool }

struct CodeList { var ok: Bool; var codes: [String]; var why = "" }

struct Reading {
    var stored: CodeList, pending: CodeList, permanent: CodeList
    var lamp: Bool?
    var count = 0
    var at = Date()
    var all: [String] {
        var r: [String] = []
        for c in stored.codes + pending.codes + permanent.codes where !r.contains(c) { r.append(c) }
        return r
    }
}

@MainActor final class Car {
    let elm: Elm, demo: Bool
    private(set) var supported = Set<Int>(), scale = Scale(), vin = "", proto = "", volt = ""
    init(elm: Elm, demo: Bool) { self.elm = elm; self.demo = demo }

    var gauges: [Gauge] { allGauges.filter { supported.contains($0.pid) } }

    func query(_ cmd: String, timeout: Double = 5) async throws -> Answer {
        let raw = try await elm.send(cmd, timeout: timeout), p = parse(raw)
        let sid = (Int(cmd.prefix(2), radix: 16) ?? 0) + 64
        let err = raw.range(of: "UNABLE TO CONNECT|BUS BUSY|ERROR|STOPPED|BUFFER FULL|LV RESET|\\?", options: .regularExpression) != nil
        return Answer(raw: raw, good: p.msgs.filter { $0.d.first == sid },
                      refused: raw.contains("NO DATA") || p.msgs.contains { $0.d.first == 0x7F && $0.d.count > 2 && $0.d[2] != 0x78 },
                      bad: p.broken || err)
    }
    /// Papildu dati: ja mašīna tos nedod, turpinām, bet pārtrūcis savienojums ir kļūda.
    private func extra(_ cmd: String, timeout: Double = 5) async throws -> Answer? {
        do { return try await query(cmd, timeout: timeout) } catch { if elm.alive { return nil }; throw error }
    }
    private func text(_ cmd: String) async throws -> String {
        do { return try await elm.send(cmd) } catch { if elm.alive { return "" }; throw error }
    }

    func start(_ status: (String) -> Void) async throws {
        while true {
            var a = try await text("ATZ")
            if a.isEmpty { a = try await text("ATI") }
            if !a.isEmpty { break }
            guard elm.link.otherWay() else {
                throw Fail("Bluetooth savienojums ir, bet adapteris uz komandām neatbild. Izrauj to uz 10 sekundēm, iespraud atpakaļ un mēģini vēlreiz.")
            }
        }
        if !demo { await pause(0.5) }
        for c in ["ATE0", "ATL0", "ATS0", "ATH1", "ATSP0"] { _ = try await elm.send(c) }
        status("Meklēju mašīnas protokolu…")
        let q = try await query("0100", timeout: 20)
        guard !q.good.isEmpty else {
            throw Fail("Adapteris strādā, bet mašīna neatbild. Pārbaudi, vai aizdedze ir ieslēgta un adapteris iesprausts līdz galam.")
        }
        mask(q, 0)
        for base in [0x20, 0x40, 0x60] {
            guard supported.contains(base) else { break }
            if let a = try await extra(String(format: "01%02X", base)) { mask(a, base) }
        }
        // Dažas mašīnas (arī Mazda dīzeļi) norāda citu spiediena un gaisa plūsmas mērogu.
        if supported.contains(0x4F), let d = try await extra("014F")?.good.first?.d, d.count >= 6, d[5] > 0 { scale.map = Double(d[5]) * 10 / 255 }
        if supported.contains(0x50), let d = try await extra("0150")?.good.first?.d, d.count >= 3, d[2] > 0 { scale.maf = Double(d[2]) * 10 / 65535 }
        proto = try await text("ATDPN")
        volt = try await text("ATRV")
        if let v = try await extra("0902", timeout: 8) {
            let s = v.good.flatMap { $0.d.dropFirst(3) }.filter { $0 > 32 && $0 < 127 }.compactMap { UnicodeScalar($0).map(Character.init) }
            vin = String(s.suffix(17))
        }
    }
    private func mask(_ a: Answer, _ base: Int) {
        for m in a.good where m.d.count >= 6 {
            for i in 0..<32 where m.d[2 + i / 8] >> (7 - i % 8) & 1 == 1 { supported.insert(base + i + 1) }
        }
    }

    func readCodes() async throws -> Reading {
        func list(_ cmd: String, _ sid: Int) async throws -> CodeList {
            do {
                let q = try await query(cmd, timeout: 10), c = dtcs(q.good, sid: sid)
                if !q.good.isEmpty && !q.bad { return CodeList(ok: true, codes: c) }
                return CodeList(ok: false, codes: c, why: q.refused ? "Mašīna uz šo pieprasījumu nesniedz datus." : "Nolasīšana neizdevās.")
            } catch { if elm.alive { return CodeList(ok: false, codes: [], why: error.localizedDescription) }; throw error }
        }
        var r = Reading(stored: try await list("03", 0x43), pending: try await list("07", 0x47), permanent: try await list("0A", 0x4A))
        if let q = try await extra("0101"), !q.bad {
            let b = q.good.filter { $0.d.count > 2 }.map { $0.d[2] }
            if !b.isEmpty { r.lamp = b.contains { $0 & 128 != 0 }; r.count = b.reduce(0) { $0 + ($1 & 127) } }
        }
        return r
    }

    func clearCodes() async throws {
        let q = try await query("010C")
        guard let d = q.good.first?.d, d.count >= 4, !q.bad else {
            throw Fail("Nevarēju pārliecināties, ka motors ir izslēgts. Kļūdas netika dzēstas.")
        }
        guard demo || d[2] * 256 + d[3] == 0 else { throw Fail("Motors darbojas. Izslēdz to, atstāj ieslēgtu aizdedzi un mēģini vēlreiz.") }
        let a = try await query("04", timeout: 10)
        guard !a.good.isEmpty else { throw Fail("Mašīna dzēšanu neapstiprināja. Nolasi kļūdas vēlreiz, lai redzētu, kas palicis.") }
        if !demo { await pause(1.5) }
    }

    /// Nolasa vienu PID; atgriež visu no tā iegūstamo rādītāju vērtības.
    func values(pid: Int) async throws -> [Int: Double]? {
        let q = try await query(String(format: "01%02X", pid), timeout: 2)
        guard !q.bad, let m = q.good.first(where: { $0.d.count > 2 && $0.d[1] == pid }) else { return nil }
        let d = Array(m.d.dropFirst(2))
        var r: [Int: Double] = [:]
        for g in allGauges where g.pid == pid && d.count >= g.need { r[g.id] = g.calc(d, scale) }
        return r
    }
}

/// Izdomāta mašīna, lai lietotni var izmēģināt bez adaptera.
final class DemoLink: AdapterLink {
    var onData: ((String) -> Void)?
    private var cleared = false, t = 0.0
    func otherWay() -> Bool { false }
    func close() { onData = nil }
    func write(_ s: String) {
        let c = s.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !c.isEmpty else { return }
        let a = answer(c)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) { [weak self] in self?.onData?(a + "\r\r>") }
    }
    private func one(_ s: String) -> String {
        "7E8" + String(format: "%02X", s.count / 2) + s.padding(toLength: 14, withPad: "0", startingAt: 0)
    }
    private func answer(_ c: String) -> String {
        t += 1
        func b(_ x: Double) -> String { String(format: "%02X", max(0, min(255, Int(x)))) }
        func w(_ x: Double) -> String { String(format: "%04X", max(0, min(65535, Int(x)))) }
        let wave = sin(t / 60)
        switch c {
        case "ATZ": return "ELM327 v1.5"
        case "ATRV": return "14.1V"
        case "ATDPN": return "A6"
        case "0100": return one("4100181B8001")
        case "0120": return one("412000120001")
        case "0140": return one("414040000000")
        case "0101": return one(cleared ? "410100076500" : "410182076500")
        case "03": return one(cleared ? "4300" : "430204010683")
        case "07": return one("4700")
        case "0A": return "NO DATA"
        case "04": cleared = true; return one("44")
        case "0902": return "7E810144902014A4D5A\r7E82130303030303030\r7E82230303030303030"
        case "0104": return one("4104" + b(60 + 40 * wave))
        case "0105": return one("4105" + b(40 + min(88, 55 + t / 30)))
        case "010B": return one("410B" + b(115 + 25 * wave))
        case "010C": return one("410C" + w((1500 + 400 * wave) * 4))
        case "010D": return one("410D" + b(55 + 20 * wave))
        case "010F": return one("410F" + b(46))
        case "0110": return one("4110" + w(2500 + 900 * wave))
        case "0111": return one("4111" + b(45 + 20 * wave))
        case "012C": return one("412C" + b(80 - 30 * wave))
        case "012F": return one("412F" + b(150))
        case "0142": return one("4142" + w(14100))
        default: return c.hasPrefix("0") ? "NO DATA" : "OK"
        }
    }
}
