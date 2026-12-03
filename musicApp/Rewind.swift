import SwiftUI
import Photos
import FirebaseFirestore

// Rewind (spec §5): a story player over a month's or a year's PeriodStats,
// cards chosen by the minimums in §3, a snapshot in users/{uid}/recaps, and
// a 1080×1920 share card.

enum RewindCard: String, CaseIterable {
    case intro, minutes, topSong, topArtists, clock, sound, effects, year, share
}

enum RewindDeck {
    /// Cards to show, in order. A card below its minimum is skipped, never
    /// shown empty. `claims` = number of effect lines available.
    static func cards(_ st: PeriodStats, yearly: Bool, claims: Int) -> [RewindCard] {
        let e = st.eligibility
        var out: [RewindCard] = [.intro, .minutes]
        if e.topSong && !st.topSongs.isEmpty { out.append(.topSong) }
        if e.topArtists && st.topArtists.count >= 3 { out.append(.topArtists) }
        if e.clock { out.append(.clock) }
        if e.sound && st.sound != nil { out.append(.sound) }
        if e.effects && claims > 0 { out.append(.effects) }
        if yearly, let m = st.months, m.contains(where: { $0 > 0 }) { out.append(.year) }
        out.append(.share)
        return out
    }

    /// Darkens a colour (sRGB 0...1) until bone text on it reaches 7:1.
    static func darkenForBone(_ c: (r: Double, g: Double, b: Double)) -> (r: Double, g: Double, b: Double) {
        func lin(_ v: Double) -> Double { v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4) }
        func lum(_ c: (r: Double, g: Double, b: Double)) -> Double { 0.2126 * lin(c.r) + 0.7152 * lin(c.g) + 0.0722 * lin(c.b) }
        let bone = lum((0.957, 0.929, 0.918))
        let maxBg = (bone + 0.05) / 7 - 0.05
        var c = c
        var i = 0
        while lum(c) > maxBg && i < 200 {
            c = (c.r * 0.96, c.g * 0.96, c.b * 0.96)
            i += 1
        }
        return c
    }

    static func contrast(_ a: (r: Double, g: Double, b: Double), _ b: (r: Double, g: Double, b: Double)) -> Double {
        func lin(_ v: Double) -> Double { v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4) }
        func lum(_ c: (r: Double, g: Double, b: Double)) -> Double { 0.2126 * lin(c.r) + 0.7152 * lin(c.g) + 0.0722 * lin(c.b) }
        let (x, y) = (lum(a), lum(b))
        return (max(x, y) + 0.05) / (min(x, y) + 0.05)
    }

    static func monthName(_ m: Int) -> String { DateFormatter().monthSymbols[m - 1] }
}

// MARK: - Model

@MainActor
final class RewindModel: ObservableObject {
    struct ShownSong: Codable { var title: String; var artist: String }

    let store: StatsStore
    let yearly: Bool
    let year: Int
    let month: Int
    @Published private(set) var stats: PeriodStats?
    @Published private(set) var shown: [String: ShownSong] = [:]
    @Published private(set) var cards: [RewindCard] = []
    @Published private(set) var tint: Color = Theme.smoke
    @Published private(set) var fromSnapshot = false

    init(store: StatsStore, yearly: Bool, year: Int, month: Int) {
        self.store = store; self.yearly = yearly; self.year = year; self.month = month
    }

    var periodId: String { yearly ? String(year) : String(format: "%04d-%02d", year, month) }
    var title: String { yearly ? "Your \(year) Rewind" : "Your \(RewindDeck.monthName(month)) Rewind" }
    var periodName: String { yearly ? String(year) : RewindDeck.monthName(month) }
    var playlistName: String { yearly ? "\(year) Rewind" : "\(RewindDeck.monthName(month)) \(year) Rewind" }
    private var period: StatsPeriod {
        yearly ? StatsEngine.yearPeriod(year, store.zone) : StatsEngine.monthPeriod(year, month, store.zone)
    }

    private var recapDoc: DocumentReference? {
        let uid = PlayHistory.shared.account
        guard store.sampleDocs == nil, !uid.isEmpty else { return nil }
        return Firestore.firestore().collection("users").document(uid).collection("recaps").document(periodId)
    }

    func title(_ k: String) -> String { shown[k]?.title ?? store.display(k).title }
    func artist(_ k: String) -> String { shown[k]?.artist ?? store.display(k).artist }

    /// Snapshot rule: a period that ended 3+ days ago is read from its
    /// snapshot, or computed and written once.
    var settled: Bool { store.nowMs >= period.end + 3 * 86_400_000 }

    func load() async {
        if settled, let doc = recapDoc, let snap = try? await doc.getDocument(), let d = snap.data(),
           // Not one computed from plays the last "Delete history" removed.
           ((d["cut"] ?? d["at"]) as? NSNumber)?.intValue ?? 0 >= PlayHistory.shared.settings.clearedAt,
           let sj = d["stats"] as? [String: Any], let st = PeriodStats(json: sj) {
            let songs = d["songs"] as? [String: [String: String]] ?? [:]
            shown = songs.mapValues { ShownSong(title: $0["t"] ?? "", artist: $0["a"] ?? "") }
            fromSnapshot = true
            apply(st)
            return
        }
        await recompute(write: settled)
    }

    /// "Update with corrections": recompute from plays, overwrite the snapshot.
    func recompute(write: Bool) async {
        let at = store.nowMs
        let used = PlayHistory.shared.settings.clearedAt   // the cut these plays are filtered by
        let target = write ? recapDoc : nil                 // the home it is computed for
        if target != nil { store.dropCache() }   // saved totals come from fresh reads
        let reads = store.unconfirmedReads
        let st = await store.compute(period)
        var songs: [String: ShownSong] = [:]
        for s in st.topSongs.prefix(25) { let d = store.display(s.k); songs[s.k] = ShownSong(title: d.title, artist: d.artist) }
        shown = songs
        fromSnapshot = false
        apply(st)
        // Only from server-confirmed reads: partial or cached totals may be
        // shown but never become the snapshot later opens trust.
        if let doc = target, let home = doc.parent.parent, home.documentID == PlayHistory.shared.account,
           store.unconfirmedReads == reads {
            let settingsRef = home.collection("meta").document("settings")
            let data: [String: Any] = ["stats": st.json, "at": at, "cut": used,
                                       "songs": songs.mapValues { ["t": $0.title, "a": $0.artist] }]
            // In a transaction that reads the "Delete history" cut: a snapshot
            // computed without it (from plays it removed) is never written,
            // and never queues offline to land later.
            _ = try? await Firestore.firestore().txn { tx -> Bool in
                let cut = (try tx.getDocument(settingsRef).data()?["historyClearedAt"] as? NSNumber)?.intValue ?? 0
                if cut > used { return false }
                tx.setData(data, forDocument: doc)
                return true
            }
        }
    }

    private func apply(_ st: PeriodStats) {
        stats = st
        cards = RewindDeck.cards(st, yearly: yearly, claims: EffectClaims.lines(st, store: store).count)
        if let k = st.topSongs.first?.k, let path = store.display(k).art, let img = UIImage(contentsOfFile: path),
           let avg = img.averageRGB {
            let d = RewindDeck.darkenForBone(avg)
            tint = Color(red: d.r, green: d.g, blue: d.b)
        } else {
            tint = Color(red: 0.24, green: 0.05, blue: 0.05)
        }
    }

    func artImage(_ k: String) -> UIImage? { store.display(k).art.flatMap { UIImage(contentsOfFile: $0) } }
}

extension UIImage {
    /// Mean colour of the image (sRGB 0...1), from a 16×16 downsample.
    var averageRGB: (r: Double, g: Double, b: Double)? {
        guard let cg = cgImage else { return nil }
        let n = 16
        var px = [UInt8](repeating: 0, count: n * n * 4)
        guard let ctx = CGContext(data: &px, width: n, height: n, bitsPerComponent: 8, bytesPerRow: n * 4,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: n, height: n))
        var r = 0.0, g = 0.0, b = 0.0
        for i in stride(from: 0, to: px.count, by: 4) { r += Double(px[i]); g += Double(px[i + 1]); b += Double(px[i + 2]) }
        let c = Double(n * n) * 255
        return (r / c, g / c, b / c)
    }
}

// MARK: - Player

struct RewindView: View {
    @StateObject var model: RewindModel
    var playlistManager: PlaylistManager?
    var startCard: RewindCard? = nil
    var startPaused = false
    @Environment(\.dismiss) private var dismiss
    @State private var index = 0
    @State private var progress = 0.0
    @State private var paused = false
    @State private var pressStart: Date?
    @State private var dragY: CGFloat = 0
    private let tick = Timer.publish(every: 0.05, on: .main, in: .common).autoconnect()
    static let cardSeconds = 6.0

    var body: some View {
        ZStack {
            LinearGradient(colors: [model.tint, model.tint.opacity(0.55), Theme.ink], startPoint: .top, endPoint: .bottom)
                .ignoresSafeArea()
            if model.stats == nil {
                ProgressView().tint(Theme.bone)
            } else if !model.cards.isEmpty {
                let card = model.cards[min(index, model.cards.count - 1)]
                VStack(spacing: 0) {
                    progressBar
                    HStack {
                        Text(model.title).font(Theme.caption(13, weight: .semibold)).foregroundColor(Theme.bone.opacity(0.8))
                        Spacer()
                        Button { dismiss() } label: { Image(systemName: "xmark").font(.system(size: 16, weight: .bold)) }
                            .foregroundColor(Theme.bone).frame(width: 44, height: 44)
                            .accessibilityLabel("Close")
                    }
                    .padding(.horizontal, 16)
                    RewindCardView(card: card, model: model, playlistManager: playlistManager, onReplay: { go(0) })
                        .allowsHitTesting(card == .share)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .accessibilityElement(children: card == .share ? .contain : .ignore)
                        .accessibilityLabel(card == .share ? "" : RewindCardView.sentence(card, model))
                        .accessibilityAction(named: "Next card") { go(index + 1) }
                        .accessibilityAction(named: "Previous card") { go(index - 1) }
                }
                .contentShape(Rectangle())
                .gesture(card == .share ? nil : press)
                .offset(y: max(0, dragY))
            }
        }
        .task {
            await model.load()
            if let s = startCard, let i = model.cards.firstIndex(of: s) { index = i }
            paused = startPaused
            if startPaused { progress = 0.45 }
        }
        .onReceive(tick) { _ in
            guard !paused, model.stats != nil, index < model.cards.count, model.cards[index] != .share else { return }
            progress += 0.05 / Self.cardSeconds
            if progress >= 1 { go(index + 1) }
        }
        .statusBarHidden()
    }

    private var progressBar: some View {
        HStack(spacing: 4) {
            ForEach(Array(model.cards.enumerated()), id: \.offset) { i, _ in
                GeometryReader { g in
                    ZStack(alignment: .leading) {
                        Capsule().fill(Theme.bone.opacity(0.3))
                        Capsule().fill(Theme.bone)
                            .frame(width: g.size.width * (i < index ? 1 : i == index ? progress : 0))
                    }
                }
                .frame(height: 3)
            }
        }
        .padding(.horizontal, 12)
        .padding(.top, 8)
        .accessibilityHidden(true)
    }

    /// One gesture for tap left/right, press-and-hold pause, swipe down close.
    private var press: some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { v in
                if pressStart == nil { pressStart = Date() }
                if Date().timeIntervalSince(pressStart!) > 0.2 { paused = true }
                dragY = v.translation.height > 0 && abs(v.translation.height) > abs(v.translation.width) ? v.translation.height : 0
            }
            .onEnded { v in
                let held = Date().timeIntervalSince(pressStart ?? Date())
                pressStart = nil
                if v.translation.height > 120 { dismiss(); return }
                withAnimation(.spring(response: 0.3)) { dragY = 0 }
                paused = false
                guard held < 0.25, abs(v.translation.width) < 20, abs(v.translation.height) < 20 else { return }
                if v.startLocation.x < UIScreen.main.bounds.width / 3 { go(index - 1) } else { go(index + 1) }
            }
    }

    private func go(_ i: Int) {
        guard !model.cards.isEmpty else { return }
        index = max(0, min(i, model.cards.count - 1))
        progress = 0
    }
}

// MARK: - Cards

struct RewindCardView: View {
    let card: RewindCard
    @ObservedObject var model: RewindModel
    var playlistManager: PlaylistManager?
    var onReplay: () -> Void

    static func sentence(_ c: RewindCard, _ m: RewindModel) -> String {
        guard let st = m.stats else { return "" }
        switch c {
        case .intro: return "\(m.title). \(st.plays) plays, \(st.uniqueSongs) songs, \(st.uniqueArtists) artists, on \(st.daysListened) days."
        case .minutes: return "You listened for \(st.minutes) minutes. Longest streak \(st.longestStreak) days."
        case .topSong:
            let s = st.topSongs[0]
            return "Your top song was \(m.title(s.k)) by \(m.artist(s.k)), with \(s.plays) plays."
        case .topArtists: return "Your top artists: " + st.topArtists.prefix(5).map(\.name).joined(separator: ", ") + "."
        case .clock: return "You listened most around \(ClockChart.hourName(st.hours.firstIndex(of: st.hours.max() ?? 0) ?? 0))."
        case .sound: return "Your sound: \(st.sound?.persona ?? ""). \(SoundSummaryView.text[st.sound?.persona ?? ""] ?? "")"
        case .effects: return EffectClaims.lines(st, store: m.store).prefix(3).joined(separator: " ")
        case .year: return "Your year, month by month."
        case .share: return "Share your Rewind."
        }
    }

    var body: some View {
        if let st = model.stats {
            VStack(alignment: .leading, spacing: 16) {
                switch card {
                case .intro: intro(st)
                case .minutes: minutes(st)
                case .topSong: topSong(st)
                case .topArtists: topArtists(st)
                case .clock: clock(st)
                case .sound: sound(st)
                case .effects: effects(st)
                case .year: yearCard(st)
                case .share: RewindShareScreen(model: model, playlistManager: playlistManager, onReplay: onReplay)
                }
            }
            .foregroundColor(Theme.bone)
            .padding(.horizontal, card == .share ? 0 : 28)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: card == .share ? .top : .leading)
        }
    }

    private func eyebrow(_ s: String) -> some View {
        Text(s.uppercased()).font(.system(size: 13, weight: .bold, design: .rounded)).kerning(1.4)
            .foregroundColor(Theme.bone.opacity(0.75))
    }
    private func big(_ s: String, _ size: CGFloat = 64) -> some View {
        Text(s).font(.system(size: size, weight: .heavy, design: .rounded)).minimumScaleFactor(0.5).lineLimit(2)
    }

    @ViewBuilder private func intro(_ st: PeriodStats) -> some View {
        eyebrow(model.periodName)
        big(model.yearly ? "Your year in music" : "Your month in music", 44)
        VStack(alignment: .leading, spacing: 10) {
            line("\(st.plays)", "plays")
            line("\(st.uniqueSongs)", "songs")
            line("\(st.uniqueArtists)", "artists")
            line("\(st.daysListened)", st.daysListened == 1 ? "day" : "days")
        }
        .padding(.top, 8)
    }
    private func line(_ n: String, _ l: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(n).font(.system(size: 34, weight: .heavy, design: .rounded))
            Text(l).font(Theme.body(20, weight: .semibold)).foregroundColor(Theme.bone.opacity(0.8))
        }
    }

    @ViewBuilder private func minutes(_ st: PeriodStats) -> some View {
        eyebrow("Minutes")
        big(st.minutes.formatted(), 88)
        Text("minutes listened").font(Theme.title(24, weight: .bold))
        if let d = st.minutesDelta {
            Text("\(d >= 0 ? "+" : "")\(d)% from \(model.yearly ? String(model.year - 1) : RewindDeck.monthName((model.month + 10) % 12 + 1))")
                .font(Theme.body(18, weight: .semibold)).foregroundColor(Theme.bone.opacity(0.8))
        }
        Text("Longest streak: \(st.longestStreak) \(st.longestStreak == 1 ? "day" : "days") in a row.")
            .font(Theme.body(18)).foregroundColor(Theme.bone.opacity(0.8))
    }

    @ViewBuilder private func topSong(_ st: PeriodStats) -> some View {
        let s = st.topSongs[0]
        eyebrow("Your top song")
        Group {
            if let img = model.artImage(s.k) {
                Image(uiImage: img).resizable().scaledToFill()
            } else {
                Theme.smokeRaised.overlay(Image(systemName: "music.note").font(.system(size: 60)).foregroundColor(Theme.boneFaint))
            }
        }
        .frame(width: 260, height: 260).clipShape(RoundedRectangle(cornerRadius: 18))
        .shadow(color: .black.opacity(0.4), radius: 20, y: 10)
        .frame(maxWidth: .infinity)
        big(model.title(s.k), 40)
        Text(model.artist(s.k)).font(Theme.title(22, weight: .semibold)).foregroundColor(Theme.bone.opacity(0.8))
        Text("\(s.plays) plays, \(s.ms / 60_000) minutes").font(Theme.body(18))
    }

    @ViewBuilder private func topArtists(_ st: PeriodStats) -> some View {
        eyebrow("Your top artists")
        ForEach(st.topArtists.prefix(5), id: \.key) { a in
            HStack(spacing: 16) {
                Text("\(a.rank)").font(.system(size: 30, weight: .heavy, design: .rounded)).frame(width: 34, alignment: .leading)
                VStack(alignment: .leading, spacing: 2) {
                    Text(a.name).font(Theme.title(24, weight: .heavy)).lineLimit(1).minimumScaleFactor(0.7)
                    Text("\(a.ms / 60_000) minutes").font(Theme.body(15)).foregroundColor(Theme.bone.opacity(0.75))
                }
            }
        }
    }

    @ViewBuilder private func clock(_ st: PeriodStats) -> some View {
        let peak = st.hours.firstIndex(of: st.hours.max() ?? 0) ?? 0
        eyebrow("Listening clock")
        big("Most around \(ClockChart.hourName(peak))", 40)
        RewindBars(values: st.hours, highlight: peak, labels: ["12 AM", "6 AM", "12 PM", "6 PM"], height: 200)
        Text(Self.dayPart(peak)).font(Theme.body(18)).foregroundColor(Theme.bone.opacity(0.85))
    }
    static func dayPart(_ h: Int) -> String {
        switch h {
        case 5..<12: return "A morning listener."
        case 12..<17: return "An afternoon listener."
        case 17..<22: return "An evening listener."
        default: return "A late-night listener."
        }
    }

    @ViewBuilder private func sound(_ st: PeriodStats) -> some View {
        if let s = st.sound {
            eyebrow("Your sound")
            big(s.persona, 52)
            Text(SoundSummaryView.text[s.persona] ?? "").font(Theme.body(19)).foregroundColor(Theme.bone.opacity(0.85))
            VStack(spacing: 14) {
                RewindMeter(label: "Speed", value: String(format: "%.2f×", Double(s.speedX1000) / 1000),
                            frac: Double(s.speedX1000 - 500) / 1500)
                RewindMeter(label: "Reverb", value: "\(s.reverbPct)%", frac: Double(s.reverbPct) / 100)
                RewindMeter(label: "Bass", value: String(format: "%@%.1f dB", s.bassX10 > 0 ? "+" : "", Double(s.bassX10) / 10),
                            frac: Double(s.bassX10 + 100) / 300)
            }
            .padding(.top, 10)
        }
    }

    @ViewBuilder private func effects(_ st: PeriodStats) -> some View {
        eyebrow("Effects")
        ForEach(Array(EffectClaims.lines(st, store: model.store).prefix(3).enumerated()), id: \.offset) { _, l in
            Text(l).font(Theme.title(24, weight: .bold)).fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder private func yearCard(_ st: PeriodStats) -> some View {
        let m = st.months ?? []
        let peak = m.firstIndex(of: m.max() ?? 0) ?? 0
        eyebrow("Your year")
        big("\(RewindDeck.monthName(peak + 1)) was your biggest month", 36)
        RewindBars(values: m, highlight: peak, labels: ["Jan", "Apr", "Jul", "Oct"], height: 200)
        Text("\(m.max() ?? 0) minutes in \(RewindDeck.monthName(peak + 1)).").font(Theme.body(18)).foregroundColor(Theme.bone.opacity(0.85))
    }
}

struct RewindBars: View {
    let values: [Int]
    let highlight: Int
    let labels: [String]
    let height: CGFloat
    var body: some View {
        let mx = max(1, values.max() ?? 1)
        VStack(spacing: 8) {
            HStack(alignment: .bottom, spacing: values.count > 12 ? 4 : 8) {
                ForEach(Array(values.enumerated()), id: \.offset) { i, v in
                    TopRoundedRect(radius: 4)
                        .fill(i == highlight ? Theme.bone : Theme.bone.opacity(0.45))
                        .frame(height: max(v > 0 ? 4 : 0, height * CGFloat(v) / CGFloat(mx)))
                        .frame(maxWidth: .infinity)
                }
            }
            .frame(height: height, alignment: .bottom)
            HStack { ForEach(labels, id: \.self) { Text($0).frame(maxWidth: .infinity, alignment: .leading) } }
                .font(Theme.caption(13)).foregroundColor(Theme.bone.opacity(0.7))
        }
    }
}

struct RewindMeter: View {
    let label: String
    let value: String
    let frac: Double
    var body: some View {
        HStack(spacing: 12) {
            Text(label).font(Theme.body(17, weight: .semibold)).frame(width: 70, alignment: .leading)
            GeometryReader { g in
                ZStack(alignment: .leading) {
                    Capsule().fill(Theme.bone.opacity(0.25))
                    Capsule().fill(Theme.bone).frame(width: g.size.width * CGFloat(max(0, min(1, frac))))
                }
            }
            .frame(height: 8)
            Text(value).font(Theme.body(17, weight: .bold)).frame(width: 84, alignment: .trailing)
        }
    }
}

// MARK: - Share

/// The 1080×1920 image: top 5 songs, top 5 artists, minutes, persona.
struct RewindShareCard: View {
    @ObservedObject var model: RewindModel
    let hidden: Set<String>
    var body: some View {
        let st = model.stats!
        let songs = st.topSongs.filter { !hidden.contains($0.k) }.prefix(5)
        ZStack {
            LinearGradient(colors: [model.tint, Theme.ink], startPoint: .top, endPoint: .bottom)
            VStack(alignment: .leading, spacing: 56) {
                VStack(alignment: .leading, spacing: 8) {
                    Text("PULSOR REWIND").font(.system(size: 34, weight: .heavy, design: .rounded)).kerning(4)
                        .foregroundColor(Theme.bone.opacity(0.75))
                    Text(model.yearly ? String(model.year) : "\(RewindDeck.monthName(model.month)) \(model.year)")
                        .font(.system(size: 104, weight: .heavy, design: .rounded))
                        .lineLimit(1).minimumScaleFactor(0.6)
                }
                if let k = songs.first?.k, let img = model.artImage(k) {
                    Image(uiImage: img).resizable().scaledToFill().frame(width: 560, height: 560)
                        .clipShape(RoundedRectangle(cornerRadius: 40))
                        .shadow(color: .black.opacity(0.45), radius: 30, y: 16)
                }
                HStack(alignment: .top, spacing: 60) {
                    VStack(alignment: .leading, spacing: 20) {
                        Text("Top songs").font(.system(size: 36, weight: .bold, design: .rounded)).foregroundColor(Theme.bone.opacity(0.75))
                        ForEach(Array(songs.enumerated()), id: \.offset) { i, s in
                            Text("\(i + 1)  \(model.title(s.k))").font(.system(size: 42, weight: .bold, design: .rounded)).lineLimit(1)
                        }
                    }
                    .frame(width: 520, alignment: .leading)
                    VStack(alignment: .leading, spacing: 20) {
                        Text("Top artists").font(.system(size: 36, weight: .bold, design: .rounded)).foregroundColor(Theme.bone.opacity(0.75))
                        ForEach(Array(st.topArtists.prefix(5).enumerated()), id: \.offset) { i, a in
                            Text("\(i + 1)  \(a.name)").font(.system(size: 42, weight: .bold, design: .rounded)).lineLimit(1)
                        }
                    }
                }
                Spacer(minLength: 0)
                HStack(alignment: .bottom, spacing: 60) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Minutes listened").font(.system(size: 36, weight: .bold, design: .rounded)).foregroundColor(Theme.bone.opacity(0.75))
                        Text(st.minutes.formatted()).font(.system(size: 110, weight: .heavy, design: .rounded))
                    }
                    .frame(width: 520, alignment: .leading)
                    if let s = st.sound {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("Sound").font(.system(size: 36, weight: .bold, design: .rounded)).foregroundColor(Theme.bone.opacity(0.75))
                            Text(s.persona).font(.system(size: 60, weight: .heavy, design: .rounded)).lineLimit(2).minimumScaleFactor(0.6)
                        }
                    }
                }
            }
            .foregroundColor(Theme.bone)
            .padding(90)
        }
        .frame(width: 1080, height: 1920)
    }

    @MainActor static func render(_ model: RewindModel, hidden: Set<String>) -> UIImage? {
        let r = ImageRenderer(content: RewindShareCard(model: model, hidden: hidden))
        r.scale = 1
        return r.uiImage
    }
}

struct RewindShareScreen: View {
    @ObservedObject var model: RewindModel
    var playlistManager: PlaylistManager?
    var onReplay: () -> Void
    @State private var hidden: Set<String> = []
    @State private var image: UIImage?
    @State private var showHide = false
    @State private var confirmReplace = false
    @State private var note: String?

    var body: some View {
        VStack(spacing: 14) {
            if let image {
                Image(uiImage: image).resizable().scaledToFit()
                    .clipShape(RoundedRectangle(cornerRadius: 14))
                    .shadow(color: .black.opacity(0.5), radius: 18, y: 8)
                    .frame(maxHeight: 420)
                    .accessibilityLabel("Share card preview")
            }
            if let note { Text(note).font(Theme.caption(13)).foregroundColor(Theme.bone.opacity(0.85)) }
            HStack(spacing: 10) {
                if let image {
                    ShareLink(item: Image(uiImage: image), preview: SharePreview(model.title, image: Image(uiImage: image))) {
                        Label("Share", systemImage: "square.and.arrow.up")
                    }
                    .buttonStyle(RewindButtonStyle(primary: true))
                }
                Button { save() } label: { Label("Save image", systemImage: "square.and.arrow.down") }
                    .buttonStyle(RewindButtonStyle(primary: false))
            }
            HStack(spacing: 10) {
                Button { makePlaylist(replace: false) } label: { Label("Make playlist", systemImage: "music.note.list") }
                    .buttonStyle(RewindButtonStyle(primary: false))
                Button { onReplay() } label: { Label("Watch again", systemImage: "arrow.counterclockwise") }
                    .buttonStyle(RewindButtonStyle(primary: false))
            }
            HStack(spacing: 20) {
                Button("Hide songs") { showHide = true }
                Menu("More") {
                    // Only a settled period has a snapshot to update: writing one
                    // earlier would freeze a partial month or year.
                    Button("Update with corrections") { Task { await model.recompute(write: model.settled); render() } }
                }
            }
            .font(Theme.body(15, weight: .semibold))
            .foregroundColor(Theme.bone.opacity(0.85))
        }
        .padding(.horizontal, 20)
        .padding(.top, 8)
        .task { render() }
        .sheet(isPresented: $showHide, onDismiss: render) { hideSheet }
        .confirmationDialog("\"\(model.playlistName)\" already exists.", isPresented: $confirmReplace, titleVisibility: .visible) {
            Button("Replace") { makePlaylist(replace: true) }
        }
    }

    private var hideSheet: some View {
        NavigationStack {
            List(model.stats?.topSongs.prefix(10).map { $0 } ?? [], id: \.k) { s in
                Toggle(isOn: Binding(get: { !hidden.contains(s.k) }, set: { on in if on { hidden.remove(s.k) } else { hidden.insert(s.k) } })) {
                    VStack(alignment: .leading) {
                        Text(model.title(s.k)).foregroundColor(Theme.bone)
                        Text(model.artist(s.k)).font(Theme.caption(12)).foregroundColor(Theme.boneDim)
                    }
                }
                .tint(Theme.ember)
                .listRowBackground(Theme.smoke)
            }
            .scrollContentBackground(.hidden)
            .background(Theme.ink)
            .navigationTitle("Songs on the card")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .navigationBarTrailing) { Button("Done") { showHide = false }.buttonStyle(ChipButtonStyle()) } }
        }
    }

    private func render() { image = RewindShareCard.render(model, hidden: hidden) }

    private func save() {
        guard let image else { return }
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
            guard status == .authorized || status == .limited else {
                DispatchQueue.main.async { note = "Allow Pulsor to add photos in Settings to save the image." }
                return
            }
            PHPhotoLibrary.shared().performChanges {
                PHAssetChangeRequest.creationRequestForAsset(from: image)
            } completionHandler: { ok, _ in
                DispatchQueue.main.async { note = ok ? "Saved to Photos." : "Couldn't save the image." }
            }
        }
    }

    private func makePlaylist(replace: Bool) {
        guard let pm = playlistManager, let st = model.stats else { return }
        let ids = st.topSongs.prefix(25).compactMap { model.store.download(for: $0.k)?.id }
        if let i = pm.playlists.firstIndex(where: { $0.name == model.playlistName }) {
            guard replace else { confirmReplace = true; return }
            pm.playlists[i].trackIDs = ids
            pm.savePlaylists()
        } else {
            let p = pm.createPlaylist(name: model.playlistName)
            for id in ids { pm.addToPlaylist(p.id, downloadID: id) }
        }
        note = "Playlist \"\(model.playlistName)\" has \(ids.count) songs."
    }
}

struct RewindButtonStyle: ButtonStyle {
    let primary: Bool
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(Theme.body(15, weight: .bold))
            .foregroundColor(primary ? Theme.ink : Theme.bone)
            .frame(maxWidth: .infinity, minHeight: 46)
            .background(Capsule().fill(primary ? Theme.bone : Theme.bone.opacity(0.16)))
            .opacity(configuration.isPressed ? 0.7 : 1)
    }
}
