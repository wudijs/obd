import SwiftUI
import Charts

@main struct AutoKludasApp: App {
    @StateObject private var model = Model()
    var body: some Scene { WindowGroup { Root().environmentObject(model) } }
}

struct Root: View {
    @EnvironmentObject var m: Model
    @Environment(\.scenePhase) private var scene
    @State private var tab = "codes"
    var body: some View {
        TabView(selection: $tab) {
            CodesView().tabItem { Label("Kļūdas", systemImage: "engine.combustion") }.tag("codes")
            LiveView().tabItem { Label("Dati", systemImage: "gauge.with.dots.needle.bottom.50percent") }.tag("live")
            TripsView().tabItem { Label("Braucieni", systemImage: "chart.xyaxis.line") }.tag("trips")
            MoreView().tabItem { Label("Vairāk", systemImage: "ellipsis.circle") }.tag("more")
        }
        .onChange(of: tab) { _ in watch() }
        .onChange(of: scene) { _ in watch() }
        .task {
            #if DEBUG
            // Ekrānattēliem būvēšanas laikā: -demo codes|live|trips
            let a = ProcessInfo.processInfo.arguments
            if let i = a.firstIndex(of: "-demo"), i + 1 < a.count {
                m.demo(); await pause(4)
                if a[i + 1] == "trips" { m.startTrip(limit: 10); await pause(14) }
                tab = a[i + 1]
            }
            #endif
        }
    }
    private func watch() { m.watching = tab == "live" && scene == .active }
}

// MARK: Kļūdas

struct CodesView: View {
    @EnvironmentObject var m: Model
    @State private var ask = false
    var body: some View {
        ScrollView {
            VStack(spacing: 0) {
                Hero()
                VStack(alignment: .leading, spacing: 18) {
                    ErrorNote()
                    switch m.phase {
                    case .idle: start
                    case .scanning: Devices()
                    case .working: ProgressView(m.status).frame(maxWidth: .infinity).padding(.vertical, 30)
                    case .ready: codes
                    }
                }.padding(18).frame(maxWidth: 700)
            }
        }
        .ignoresSafeArea(edges: .top)
        .confirmationDialog("Dzēst kļūdas?", isPresented: $ask, titleVisibility: .visible) {
            Button("Dzēst", role: .destructive) { Task { await m.clearCodes() } }
            Button("Atcelt", role: .cancel) {}
        } message: {
            Text("Motoram jābūt izslēgtam, aizdedzei ieslēgtai. Tiks dzēsti arī kļūdas brīža dati un izplūdes pašpārbaužu rezultāti. To nevar atsaukt. Tieši pirms tehniskās apskates to nedari. Ja cēlonis paliek, kļūda atgriezīsies.")
        }
    }
    private var start: some View {
        VStack(spacing: 12) {
            Button { m.scan() } label: { Text("Savienot ar adapteri").frame(maxWidth: .infinity) }.buttonStyle(.borderedProminent)
            Button { m.demo() } label: { Text("Demo bez mašīnas").frame(maxWidth: .infinity) }.buttonStyle(.bordered)
        }.controlSize(.large)
    }
    @ViewBuilder private var codes: some View {
        HStack(spacing: 12) {
            Button { Task { await m.readCodes() } } label: { Text("Nolasīt").frame(maxWidth: .infinity) }.buttonStyle(.borderedProminent)
            Button(role: .destructive) { ask = true } label: { Text("Dzēst").frame(maxWidth: .infinity) }.buttonStyle(.bordered)
                .disabled(m.reading?.all.isEmpty ?? true)
        }.controlSize(.large).disabled(m.busy)
        if let r = m.reading {
            if r.all.contains("P0524") { Note("Zems eļļas spiediens. Izslēdz motoru un pārbaudi eļļas līmeni, pirms brauc.") }
            if r.all.contains(where: { $0.range(of: "^P03(0[0-9]|1[0-2])$", options: .regularExpression) != nil }) {
                Note("Aizdedzes izlaidumi. Ja motora lampiņa mirgo, nebrauc tālāk: var sabojāt katalizatoru.")
            }
            section("Apstiprinātās", "Kļūdas, ko mašīna ir apstiprinājusi.", r.stored)
            section("Gaidošās", "Pamanītas, bet vēl nav apstiprinātas.", r.pending)
            section("Pastāvīgās", "Pazūd tikai tad, kad mašīna pati pārliecinās, ka problēmas nav. Daudzas mašīnas šo sarakstu neatbalsta.", r.permanent)
            ShareLink(item: m.report) { Label("Nosūtīt atskaiti", systemImage: "square.and.arrow.up").frame(maxWidth: .infinity) }
                .buttonStyle(.bordered).controlSize(.large)
        } else if m.busy { ProgressView("Lasu kļūdas…").frame(maxWidth: .infinity).padding(.vertical, 30) }
    }
    private func section(_ t: String, _ s: String, _ l: CodeList) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) { Text(t).font(.title3.bold()); Text(s).font(.footnote).foregroundStyle(.secondary) }
            ForEach(l.codes, id: \.self) { c in
                Divider()
                VStack(alignment: .leading, spacing: 4) {
                    Text(c).font(.title2.bold())
                    Text(describe(c))
                    if let u = URL(string: "https://www.google.com/search?q=\(c)+OBD2") { Link("Meklēt vairāk par \(c)", destination: u).font(.footnote) }
                }
            }
            if l.ok { if l.codes.isEmpty { Text("Nav kodu.") } }
            else { Text(l.why + (l.codes.isEmpty ? "" : " Saraksts var būt nepilnīgs.")).foregroundStyle(.secondary) }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct Hero: View {
    @EnvironmentObject var m: Model
    var body: some View {
        let h = look
        VStack(alignment: .leading, spacing: 8) {
            HStack { Text(m.status); Spacer(); Text(m.phase == .ready ? m.car?.volt ?? "" : "") }.font(.footnote)
            Image(systemName: "engine.combustion").font(.system(size: 58, weight: .medium)).padding(.vertical, 6).accessibilityHidden(true)
            Text(h.1).font(.largeTitle.bold()).fixedSize(horizontal: false, vertical: true)
            Text(h.2).fixedSize(horizontal: false, vertical: true)
        }
        .foregroundStyle(.white).frame(maxWidth: 664, alignment: .leading).padding(18).padding(.top, 52)
        .frame(maxWidth: .infinity).background(h.0)
    }
    private var look: (Color, String, String) {
        let idle = Color(red: 0.17, green: 0.2, blue: 0.22), bad = Color(red: 0.7, green: 0.13, blue: 0.17), good = Color(red: 0.04, green: 0.42, blue: 0.34)
        guard m.phase == .ready, let r = m.reading else {
            return (idle, m.phase == .ready ? "Savienots" : "Nolasi savas mašīnas kļūdas", m.phase == .ready ? "Lasu datus no mašīnas." : "Iespraud adapteri, ieslēdz aizdedzi un savienojies.")
        }
        let lamp = r.lamp.map { $0 ? " Motora lampiņa ir ieslēgta." : " Motora lampiņa ir izslēgta." } ?? ""
        if !r.all.isEmpty { return (bad, r.all.count == 1 ? "Atrasts 1 kods" : "Atrasti kodi: \(r.all.count)", "Kods norāda, kur meklēt, nevis kuru detaļu mainīt." + lamp) }
        if !r.stored.ok { return (idle, "Nevarēju nolasīt kļūdas", r.stored.why + " Tas nenozīmē, ka kļūdu nav." + lamp) }
        if r.lamp == true || r.count > 0 { return (bad, "Mašīna ziņo par kļūdu", "Bet kodu nolasīt neizdevās. Mēģini vēlreiz." + lamp) }
        return (good, "Saglabātu kļūdu nav", "Pārbaudīta motora un izplūdes sistēma, nevis ABS vai drošības spilveni." + lamp)
    }
}

struct Devices: View {
    @EnvironmentObject var m: Model
    @State private var all = false
    var body: some View {
        let list = m.found.filter { all || $0.likely }
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) { ProgressView(); Text(list.isEmpty ? "Meklēju adapteri…" : "Izvēlies adapteri") }
            ForEach(list) { f in
                Button { m.connect(f) } label: { HStack { Text(f.name); Spacer(); Image(systemName: "chevron.right") }.frame(maxWidth: .infinity) }
                    .buttonStyle(.bordered).controlSize(.large)
            }
            Toggle("Rādīt visas Bluetooth ierīces", isOn: $all)
            Text("Ja adapteri neatrod, aizver citas OBD lietotnes (Bluefy, LightBlue) un pārbaudi, vai aizdedze ir ieslēgta.").font(.footnote).foregroundStyle(.secondary)
            Button("Atcelt") { m.stopScan() }
        }
    }
}

struct Note: View {
    let text: String; init(_ t: String) { text = t }
    var body: some View { Text(text).frame(maxWidth: .infinity, alignment: .leading).padding(14).background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 10)) }
}
struct ErrorNote: View {
    @EnvironmentObject var m: Model
    var body: some View { if let e = m.error { Note(e) } }
}

// MARK: Dati

struct LiveView: View {
    @EnvironmentObject var m: Model
    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    ErrorNote()
                    if let c = m.car, m.phase == .ready {
                        recorder
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 20, alignment: .top)], alignment: .leading, spacing: 18) {
                            ForEach(c.gauges) { g in cell(g, m.live[g.id]) }
                        }
                    } else { Text("Vispirms savienojies ar adapteri sadaļā Kļūdas.").foregroundStyle(.secondary) }
                }.padding(18).frame(maxWidth: 900).frame(maxWidth: .infinity)
            }.navigationTitle("Dati")
        }
    }
    @ViewBuilder private var recorder: some View {
        if let t = m.trip {
            Text("Ieraksta: \(mmss(t.length))" + (m.limit.map { " no \(mmss($0))" } ?? "") + ", mērījumi: \(t.rows.count)").monospacedDigit()
            Button(role: .destructive) { m.stopTrip() } label: { Text("Beigt ierakstu").frame(maxWidth: .infinity) }.buttonStyle(.borderedProminent).controlSize(.large)
        } else {
            HStack(spacing: 12) {
                Button { m.startTrip(limit: 600) } label: { Text("Ierakstīt 10 min").frame(maxWidth: .infinity) }.buttonStyle(.borderedProminent)
                Button { m.startTrip(limit: nil) } label: { Text("Bez limita").frame(maxWidth: .infinity) }.buttonStyle(.bordered)
            }.controlSize(.large)
            Text("Sāc ierakstu pirms brauciena un beidz pēc apstāšanās. Braucot telefonu neaiztiec.").font(.footnote).foregroundStyle(.secondary)
        }
    }
    private func cell(_ g: Gauge, _ v: Double?) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(g.name).font(.footnote).foregroundStyle(.secondary)
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(v.map { num($0, g.digits) } ?? "–").font(.title.bold()).monospacedDigit()
                Text(g.unit).font(.footnote).foregroundStyle(.secondary)
            }
            ProgressView(value: min(max((v ?? 0) / g.max, 0), 1))
        }.accessibilityElement(children: .combine)
    }
}

// MARK: Braucieni

struct TripsView: View {
    @EnvironmentObject var m: Model
    var body: some View {
        NavigationStack {
            List {
                if m.trips.isEmpty { Text("Vēl nav ierakstu. Tos sāk sadaļā Dati.").foregroundStyle(.secondary) }
                ForEach(m.trips) { t in
                    NavigationLink { TripView(trip: t) } label: {
                        VStack(alignment: .leading) { Text(dateText(t.start) + (t.demo ? " (demo)" : "")); Text("Ilgums \(mmss(t.length))").font(.footnote).foregroundStyle(.secondary) }
                    }
                }.onDelete { i in i.map { m.trips[$0] }.forEach(m.delete) }
            }.navigationTitle("Braucieni")
        }
    }
}

struct TripView: View {
    let trip: Trip
    @State private var copied = false
    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 26) {
                HStack(spacing: 12) {
                    Button { UIPasteboard.general.string = trip.text(limit: 300); copied = true } label: { Text(copied ? "Nokopēts" : "Kopēt").frame(maxWidth: .infinity) }.buttonStyle(.borderedProminent)
                    ShareLink(item: trip.text()) { Text("Nosūtīt").frame(maxWidth: .infinity) }.buttonStyle(.bordered)
                }.controlSize(.large)
                ForEach(trip.stats) { s in chart(s) }
            }.padding(18).frame(maxWidth: 900).frame(maxWidth: .infinity)
        }.navigationTitle(dateText(trip.start)).navigationBarTitleDisplayMode(.inline)
    }
    private func chart(_ s: Trip.Stat) -> some View {
        let i = trip.ids.firstIndex(of: s.id) ?? 0, k = max(1, trip.rows.count / 300)
        let pts = stride(from: 0, to: trip.rows.count, by: k).compactMap { n in trip.rows[n].v[i].map { (trip.rows[n].t / 60, $0) } }
        return VStack(alignment: .leading, spacing: 6) {
            Text(s.gauge.name).font(.headline)
            Text("\(num(s.min)) līdz \(num(s.max)) \(s.gauge.unit), vidēji \(num(s.avg))").font(.footnote).foregroundStyle(.secondary)
            Chart(Array(pts.enumerated()), id: \.offset) { p in
                LineMark(x: .value("Minūtes", p.element.0), y: .value(s.gauge.name, p.element.1))
            }
            .chartYScale(domain: .automatic(includesZero: false)).chartXAxisLabel("minūtes").frame(height: 150)
        }
    }
}

// MARK: Vairāk

struct MoreView: View {
    @EnvironmentObject var m: Model
    var body: some View {
        NavigationStack {
            List {
                if let c = m.car, m.phase == .ready {
                    Section("Mašīna") {
                        Text("VIN: " + (c.vin.isEmpty ? "mašīna to nenorādīja" : c.vin)).textSelection(.enabled)
                        Text("Protokols: " + (c.proto.isEmpty ? "nav zināms" : c.proto))
                        Button("Atvienot", role: .destructive) { m.disconnect() }
                    }
                }
                Section("Iepriekšējie nolasījumi") {
                    if m.past.isEmpty { Text("Vēl nav nolasījumu.").foregroundStyle(.secondary) }
                    ForEach(m.past.prefix(15)) { p in VStack(alignment: .leading) { Text(p.codes.isEmpty ? "Nav kodu" : p.codes.joined(separator: ", ")); Text(dateText(p.at)).font(.footnote).foregroundStyle(.secondary) } }
                }
                Section {
                    ShareLink("Nosūtīt žurnālu", item: m.logs.joined(separator: "\n")).disabled(m.logs.isEmpty)
                    ForEach(Array(m.logs.suffix(60).enumerated()), id: \.offset) { l in Text(l.element).font(.caption.monospaced()) }
                } header: { Text("Savienojuma žurnāls") } footer: { Text("Žurnālā var būt mašīnas VIN numurs. Visi dati glabājas tikai šajā ierīcē.") }
            }.navigationTitle("Vairāk")
        }
    }
}
