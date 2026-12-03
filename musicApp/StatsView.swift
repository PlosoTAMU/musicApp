import SwiftUI

// Stats tab (spec §4.1): month header, Rewind banner or "Not enough yet",
// minutes, top songs, top artists, listening clock, sound, effects; Song
// Stats, Sound and Effects detail, Listening history settings, Check artists.

struct StatsTabView: View {
    @ObservedObject var store: StatsStore
    var playlistManager: PlaylistManager? = nil
    @State private var rewind: RewindPick?
    @State private var songSheet: SongKey?
    @State private var showHistory = false
    /// Check artists sheet; the label rides along with the presentation
    /// (a separate @State read in a sheet(isPresented:) closure can be stale
    /// on first presentation: the gate sheet showed plain "Done").
    @State private var check: CheckPresentation?
    /// Set when Check artists opens as a gate (spec §1.6): runs on dismiss.
    @State private var afterCheck: (() -> Void)?
    @State private var showAllSongs = false
    @State private var path: [Detail] = []

    enum Detail: Hashable { case sound, effects }

    struct SongKey: Identifiable { let k: String; var id: String { k } }
    struct RewindPick: Identifiable {
        let yearly: Bool; let year: Int; let month: Int
        var start: RewindCard? = nil
        var paused = false
        var id: String { "\(yearly)-\(year)-\(month)" }
    }

    var body: some View {
        NavigationStack(path: $path) {
            ZStack {
                AppBackground()
                StatusBarScrim()
                    .zIndex(1)
                ScrollViewReader { proxy in
                    ScrollView {
                        VStack(alignment: .leading, spacing: 14) {
                            header
                            if let st = store.stats {
                                content(st)
                            } else {
                                ProgressView().tint(Theme.bone).frame(maxWidth: .infinity).padding(.top, 60)
                            }
                        }
                        .padding(.horizontal, 16)
                        .padding(.bottom, 140)
                    }
                    .onChange(of: store.debugAction) { a in
                        guard let a, a.hasPrefix("scroll:") else { return }
                        proxy.scrollTo(String(a.dropFirst(7)), anchor: .top)
                    }
                }
            }
            .toolbar(.hidden, for: .navigationBar)
            .navigationDestination(for: Detail.self) { d in
                if let st = store.stats {
                    switch d {
                    case .sound: SoundDetailView(st: st)
                    case .effects: EffectsDetailView(lines: EffectClaims.lines(st, store: store))
                    }
                }
            }
        }
        .task { await store.load() }
        .onChange(of: store.debugAction) { a in
            switch a {
            case "song": songSheet = store.stats?.topSongs.first.map { SongKey(k: $0.k) }
            case "history": showHistory = true
            case "check": check = CheckPresentation(label: nil)
            case "check-gate": afterCheck = {}; check = CheckPresentation(label: "Continue to Rewind")
            case "sound": path = [.sound]
            case "effects": path = [.effects]
            case let a? where a.hasPrefix("rewind:"):
                // rewind:<card>[:year]
                let parts = a.split(separator: ":").map(String.init)
                let yearly = parts.count > 2 && parts[2] == "year"
                rewind = RewindPick(yearly: yearly, year: store.year, month: store.month,
                                    start: RewindCard(rawValue: parts[1]), paused: true)
            default: break
            }
        }
        .refreshable { await store.load(force: true) }
        .fullScreenCover(item: $rewind) { r in
            RewindView(model: RewindModel(store: store, yearly: r.yearly, year: r.year, month: r.month),
                       playlistManager: playlistManager, startCard: r.start, startPaused: r.paused)
        }
        .sheet(item: $songSheet) { s in SongStatsSheet(store: store, k: s.k) }
        .sheet(isPresented: $showHistory) { HistorySettingsSheet(store: store) }
        .sheet(item: $check, onDismiss: {
            let next = afterCheck
            afterCheck = nil
            next?()
        }) { c in
            CheckArtistsSheet(store: store, continueLabel: c.label)
        }
        // Before the month view (spec §1.6), once per month per day.
        .onChange(of: store.loading) { busy in
            guard !busy, store.stats != nil, check == nil, rewind == nil else { return }
            gate(StatsTabView.periodID(store.year, store.month), label: "Continue") {}
        }
        .sheet(isPresented: $showAllSongs) { AllSongsSheet(store: store) { songSheet = SongKey(k: $0) } }
    }

    static func periodID(_ y: Int, _ m: Int) -> String { String(format: "%04d-%02d", y, m) }

    /// Check artists as a gate (spec §1.6): when a top song's title and artist
    /// are only a guess, show the sheet first, at most once per period per
    /// day; `then` runs when it closes, whether checked or skipped. Sample
    /// data (CI screens) never gates.
    private func gate(_ period: String, label: String, then: @escaping () -> Void) {
        guard store.fixedNowMs == nil, !store.flagged().isEmpty else { then(); return }
        let key = "pulsor.checkArtists.shown"
        let today = StatsTabView.dayFormatter.string(from: Date())
        var shown = UserDefaults.standard.dictionary(forKey: key) as? [String: String] ?? [:]
        guard shown[period] != today else { then(); return }
        shown[period] = today
        UserDefaults.standard.set(shown, forKey: key)
        afterCheck = then
        check = CheckPresentation(label: label)
    }

    private static let dayFormatter: DateFormatter = {
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd"; f.locale = Locale(identifier: "en_US_POSIX"); return f
    }()

    private var header: some View {
        HStack(spacing: 10) {
            Button { store.step(-1) } label: { Image(systemName: "chevron.left") }
                .buttonStyle(CircleNavStyle())
                .accessibilityLabel("Previous month")
            VStack(alignment: .leading, spacing: 0) {
                Text(store.monthName).font(Theme.title(28, weight: .heavy)).foregroundColor(Theme.bone)
                Text(String(store.year)).font(Theme.caption(13)).foregroundColor(Theme.boneDim)
            }
            Button { store.step(1) } label: { Image(systemName: "chevron.right") }
                .buttonStyle(CircleNavStyle())
                .disabled(store.isCurrentMonth)
                .opacity(store.isCurrentMonth ? 0.35 : 1)
                .accessibilityLabel("Next month")
            Spacer()
            Menu {
                Button("Listening history") { showHistory = true }
                Button("Check artists") { check = CheckPresentation(label: nil) }
            } label: {
                Image(systemName: "ellipsis").font(.system(size: 18, weight: .semibold))
                    .foregroundColor(Theme.bone).frame(width: 40, height: 40)
            }
            .accessibilityLabel("More")
        }
        .padding(.top, 8)
    }

    @ViewBuilder
    private func content(_ st: PeriodStats) -> some View {
        if st.plays == 0 && st.skips == 0 {
            Text(store.isCurrentMonth ? "No listening in \(store.monthName) yet." : "No listening in \(store.monthName).")
                .font(Theme.body(15)).foregroundColor(Theme.boneDim).padding(.top, 40)
        } else {
            let ended = store.nowMs >= store.period.end + 86_400_000
            if let ys = store.yearStats, ys.eligibility.rewind, let y = store.rewindYear {
                RewindBanner(title: "Your \(String(y)) Rewind", subtitle: "Your year in songs, artists and sound") {
                    gate(String(y), label: "Continue to Rewind") { rewind = RewindPick(yearly: true, year: y, month: 12) }
                }
            }
            if st.eligibility.rewind && ended {
                RewindBanner(title: "Your \(store.monthName) Rewind", subtitle: "Your month in songs, artists and sound") {
                    let (y, m) = (store.year, store.month)
                    gate(StatsTabView.periodID(y, m), label: "Continue to Rewind") {
                        rewind = RewindPick(yearly: false, year: y, month: m)
                    }
                }
            } else if !st.eligibility.rewind {
                NotEnoughCard(p: st.eligibility)
            }
            MinutesCard(st: st, previousMonth: store.previousMonthName).id("minutes")
            Card(title: "Top songs") {
                ForEach(st.topSongs.prefix(5), id: \.k) { s in
                    let d = store.display(s.k)
                    Button { songSheet = SongKey(k: s.k) } label: {
                        RankRow(rank: s.rank, art: d.art, circle: false, title: d.title, subtitle: d.artist,
                                value: "\(s.plays) \(s.plays == 1 ? "play" : "plays")")
                    }.buttonStyle(.plain)
                }
                if st.topSongs.count > 5 {
                    Button("See all") { showAllSongs = true }
                        .font(Theme.body(14, weight: .semibold)).foregroundColor(Theme.emberLight)
                }
            }
            if !st.topArtists.isEmpty {
                Card(title: "Top artists") {
                    ForEach(st.topArtists.prefix(5), id: \.key) { a in
                        RankRow(rank: a.rank, art: artistArt(a, st), circle: true, title: a.name, subtitle: nil,
                                value: "\(a.ms / 60_000) min")
                    }
                }
            }
            Card(title: "Listening clock") { ClockChart(hours: st.hours) }.id("clock")
            Card(title: "Your sound") {
                if let s = st.sound {
                    NavigationLink(value: Detail.sound) { SoundSummaryView(sound: s) }
                        .buttonStyle(.plain)
                } else {
                    Text(PlayHistory.shared.settings.fxLog ? "Shows after 60 minutes of listening." : "Effects logging is off.")
                        .font(Theme.body(14)).foregroundColor(Theme.boneDim)
                }
            }
            let claims = EffectClaims.lines(st, store: store)
            Card(title: "Effects") {
                if claims.isEmpty {
                    Text("Nothing to say yet.").font(Theme.body(14)).foregroundColor(Theme.boneDim)
                } else {
                    ForEach(Array(claims.prefix(3).enumerated()), id: \.offset) { _, c in
                        Text(c).font(Theme.body(15)).foregroundColor(Theme.bone).fixedSize(horizontal: false, vertical: true)
                    }
                    if claims.count > 3 {
                        NavigationLink("See more", value: Detail.effects)
                            .font(Theme.body(14, weight: .semibold)).foregroundColor(Theme.emberLight)
                    }
                }
            }
            Text("Counted on this phone and your desktop. A play is 30 seconds or more.")
                .font(Theme.caption(12)).foregroundColor(Theme.boneFaint)
        }
    }

    /// An artist's circle art: the artwork of their top song this month.
    private func artistArt(_ a: RankedArtist, _ st: PeriodStats) -> String? {
        for s in st.topSongs {
            let info = store.songs()[s.k]
            if info?.artists.contains(where: { SongGuesser.key($0) == a.key }) == true { return store.display(s.k).art }
        }
        return nil
    }
}

// MARK: - Pieces

struct RewindBanner: View {
    let title: String
    let subtitle: String
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text(title).font(Theme.title(18, weight: .heavy))
                    Text(subtitle).font(Theme.caption(13)).foregroundColor(Theme.bone.opacity(0.8))
                }
                Spacer()
                Image(systemName: "play.fill")
            }
            .foregroundColor(Theme.bone)
            .padding(16)
            .background(Theme.redGradient)
            .clipShape(RoundedRectangle(cornerRadius: 16))
        }
        .buttonStyle(.plain)
        .accessibilityHint("Plays your Rewind")
    }
}

struct CircleNavStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 14, weight: .bold))
            .foregroundColor(Theme.bone)
            .frame(width: 34, height: 34)
            .background(Circle().fill(Theme.smokeRaised))
            .overlay(Circle().stroke(Theme.seam))
            .opacity(configuration.isPressed ? 0.6 : 1)
    }
}

struct Card<Content: View>: View {
    let title: String
    @ViewBuilder var content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            SectionEyebrow(title)
            content
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 16).fill(Theme.smoke))
        .overlay(RoundedRectangle(cornerRadius: 16).stroke(Theme.seam))
    }
}

struct RankRow: View {
    let rank: Int
    let art: String?
    let circle: Bool
    let title: String
    let subtitle: String?
    let value: String
    var body: some View {
        HStack(spacing: 12) {
            Text("\(rank)").font(Theme.body(15, weight: .bold)).foregroundColor(Theme.boneDim)
                .frame(width: 22, alignment: .trailing)
            AsyncThumbnailView(thumbnailPath: art, size: 44, cornerRadius: circle ? 22 : 8)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(Theme.body(15, weight: .semibold)).foregroundColor(Theme.bone).lineLimit(1)
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle).font(Theme.body(13)).foregroundColor(Theme.boneDim).lineLimit(1)
                }
            }
            Spacer(minLength: 8)
            Text(value).font(Theme.caption(13)).foregroundColor(Theme.boneDim)
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

struct MinutesCard: View {
    let st: PeriodStats
    let previousMonth: String
    var body: some View {
        Card(title: "Minutes") {
            Text(st.minutes.formatted()).font(.system(size: 52, weight: .heavy, design: .rounded))
                .foregroundColor(Theme.bone)
            Text("minutes listened").font(Theme.body(14)).foregroundColor(Theme.boneDim)
            if let d = st.minutesDelta {
                Text("\(d >= 0 ? "+" : "")\(d)% from \(previousMonth)")
                    .font(Theme.body(14, weight: .semibold)).foregroundColor(d >= 0 ? Theme.bone : Theme.boneDim)
            }
            Text("\(st.plays) plays on \(st.daysListened) \(st.daysListened == 1 ? "day" : "days"). Longest streak \(st.longestStreak) \(st.longestStreak == 1 ? "day" : "days").")
                .font(Theme.caption(13)).foregroundColor(Theme.boneDim)
        }
    }
}

struct ProgressLine: View {
    let label: String
    let value: Int
    let max: Int
    var text: String? = nil
    var body: some View {
        HStack(spacing: 10) {
            Text(label).font(Theme.caption(13)).foregroundColor(Theme.boneDim).frame(width: 64, alignment: .leading)
            GeometryReader { g in
                ZStack(alignment: .leading) {
                    Capsule().fill(Theme.seam)
                    Capsule().fill(Theme.ember)
                        .frame(width: g.size.width * CGFloat(min(1, Double(value) / Double(Swift.max(1, max)))))
                }
            }
            .frame(height: 6)
            Text(text ?? "\(min(value, max)) of \(max)").font(Theme.caption(13)).foregroundColor(Theme.bone)
                .frame(width: 78, alignment: .trailing)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(label): \(text ?? "\(min(value, max)) of \(max)")")
    }
}

struct NotEnoughCard: View {
    let p: Eligibility
    var body: some View {
        Card(title: "Not enough yet") {
            Text("Your Rewind unlocks at 60 minutes, 20 plays and 5 days.")
                .font(Theme.body(14)).foregroundColor(Theme.boneDim)
            ProgressLine(label: "Minutes", value: p.progressMinutes, max: 60)
            ProgressLine(label: "Plays", value: p.progressPlays, max: 20)
            ProgressLine(label: "Days", value: p.progressDays, max: 5)
        }
    }
}

/// 24 thin bars, one series, labels at 12 AM / 6 AM / 12 PM / 6 PM.
struct ClockChart: View {
    let hours: [Int]
    static func hourName(_ h: Int) -> String { h == 0 ? "midnight" : h == 12 ? "noon" : h < 12 ? "\(h) AM" : "\(h - 12) PM" }
    var body: some View {
        let mx = max(1, hours.max() ?? 1)
        let peak = hours.firstIndex(of: hours.max() ?? 0) ?? 0
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .bottom, spacing: 3) {
                ForEach(0..<24, id: \.self) { h in
                    TopRoundedRect(radius: 3)
                        .fill(h == peak ? Theme.emberLight : Theme.ember)
                        .frame(height: max(hours[h] > 0 ? 3 : 0, 100 * CGFloat(hours[h]) / CGFloat(mx)))
                        .frame(maxWidth: .infinity)
                }
            }
            .frame(height: 100, alignment: .bottom)
            HStack {
                ForEach(["12 AM", "6 AM", "12 PM", "6 PM"], id: \.self) { Text($0).frame(maxWidth: .infinity, alignment: .leading) }
            }
            .font(Theme.caption(11)).foregroundColor(Theme.boneFaint)
            Text("You listened most around \(Self.hourName(peak)).").font(Theme.body(14)).foregroundColor(Theme.boneDim)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Listening clock. Most plays around \(Self.hourName(peak)).")
    }
}

struct SoundSummaryView: View {
    let sound: SoundSummary
    static let text: [String: String] = [
        "Slowed + Reverb": "Most of your listening was slowed down with reverb.",
        "Slowed": "Most of your listening was slowed down.",
        "Sped Up": "Most of your listening was sped up.",
        "Bass Heavy": "Most of your listening had the bass turned up.",
        "Pitched": "Most of your listening was pitched.",
        "Mostly Untouched": "You mostly listened with effects off.",
        "Mixed": "You mixed it up.",
    ]
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(sound.persona).font(Theme.title(22, weight: .heavy)).foregroundColor(Theme.bone)
                Spacer()
                Image(systemName: "chevron.right").foregroundColor(Theme.boneFaint)
            }
            Text(Self.text[sound.persona] ?? "").font(Theme.body(14)).foregroundColor(Theme.boneDim)
            ProgressLine(label: "Speed", value: sound.speedX1000 - 500, max: 1500,
                         text: String(format: "%.2f×", Double(sound.speedX1000) / 1000))
            ProgressLine(label: "Reverb", value: sound.reverbPct, max: 100, text: "\(sound.reverbPct)%")
            ProgressLine(label: "Bass", value: sound.bassX10 + 100, max: 300,
                         text: String(format: "%@%.1f dB", sound.bassX10 > 0 ? "+" : "", Double(sound.bassX10) / 10))
        }
        .contentShape(Rectangle())
    }
}

struct SoundDetailView: View {
    let st: PeriodStats
    var body: some View {
        ZStack {
            AppBackground()
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if let s = st.sound {
                        Card(title: "Your sound") { SoundSummaryView(sound: s) }
                        Card(title: "Averages") {
                            ProgressLine(label: "Pitch", value: s.pitchCents + 1200, max: 2400,
                                         text: String(format: "%@%.1f st", s.pitchCents > 0 ? "+" : "", Double(s.pitchCents) / 100))
                            ProgressLine(label: "Effects", value: s.effectsPct, max: 100, text: "\(s.effectsPct)% on")
                        }
                    }
                    if let f = st.favourite {
                        Card(title: "Favourite setting") {
                            Text(EffectClaims.describe(f)).font(Theme.body(15)).foregroundColor(Theme.bone)
                            Text("\(Int(f.ms) / 60_000) minutes").font(Theme.caption(13)).foregroundColor(Theme.boneDim)
                        }
                    }
                }
                .padding(16)
            }
        }
        .navigationTitle("Sound")
        .navigationBarTitleDisplayMode(.inline)
    }
}

enum EffectClaims {
    static func describe(_ f: FxBucket) -> String {
        var parts = [String(format: "%.2f× speed", Double(f.s) / 1000)]
        if f.p != 0 { parts.append(String(format: "%@%.1f semitones", f.p > 0 ? "+" : "", Double(f.p) / 100)) }
        if f.r != 0 { parts.append("\(f.r)% reverb") }
        if f.b != 0 { parts.append(String(format: "%@%.1f dB bass", f.b > 0 ? "+" : "", Double(f.b) / 10)) }
        return parts.joined(separator: ", ")
    }

    @MainActor
    static func lines(_ st: PeriodStats, store: StatsStore) -> [String] {
        var out: [String] = []
        for k in st.neverNormal { out.append("You never played \(store.display(k).title) at normal speed.") }
        for k in st.neverChanged { out.append("\(store.display(k).title) always played as recorded.") }
        if let f = st.favourite { out.append("Favourite setting: \(describe(f)), for \(Int(f.ms) / 60_000) minutes.") }
        if st.slowedDownloads > 0 {
            out.append("\(st.slowedDownloads) slowed \(st.slowedDownloads == 1 ? "download" : "downloads") played.")
        }
        return out
    }
}

struct EffectsDetailView: View {
    let lines: [String]
    var body: some View {
        ZStack {
            AppBackground()
            ScrollView {
                Card(title: "Effects") {
                    ForEach(Array(lines.enumerated()), id: \.offset) { _, l in
                        Text(l).font(Theme.body(15)).foregroundColor(Theme.bone).fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(16)
            }
        }
        .navigationTitle("Effects")
        .navigationBarTitleDisplayMode(.inline)
    }
}

// MARK: - Sheets

struct AllSongsSheet: View {
    @ObservedObject var store: StatsStore
    let onPick: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationView {
            ZStack {
                AppBackground()
                List(store.stats?.topSongs ?? [], id: \.k) { s in
                    let d = store.display(s.k)
                    Button { dismiss(); onPick(s.k) } label: {
                        RankRow(rank: s.rank, art: d.art, circle: false, title: d.title, subtitle: d.artist,
                                value: "\(s.plays) plays")
                    }
                    .listRowBackground(Theme.smoke)
                }
                .scrollContentBackground(.hidden)
            }
            .navigationTitle("Top songs")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .navigationBarTrailing) { Button("Done") { dismiss() }.buttonStyle(ChipButtonStyle()) } }
        }
    }
}

struct SongStatsSheet: View {
    @ObservedObject var store: StatsStore
    let k: String
    @Environment(\.dismiss) private var dismiss

    private var mine: [Listen] {
        let p = store.period
        return store.listens.filter { $0.k == k && $0.t >= p.start && $0.t < p.end }
    }

    var body: some View {
        let d = store.display(k)
        let plays = mine.filter(\.isPlay)
        let rank = store.stats?.topSongs.first { $0.k == k }?.rank
        NavigationView {
            ZStack {
                AppBackground()
                List {
                    Section {
                        HStack(spacing: 14) {
                            AsyncThumbnailView(thumbnailPath: d.art, size: 72, cornerRadius: 10)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(d.title).font(Theme.title(19, weight: .heavy)).foregroundColor(Theme.bone)
                                if !d.artist.isEmpty { Text(d.artist).font(Theme.body(14)).foregroundColor(Theme.boneDim) }
                            }
                        }
                        HStack {
                            stat("\(plays.count)", "plays")
                            stat("\(plays.reduce(0) { $0 + $1.wall } / 60_000)", "minutes")
                            stat(rank.map { "\($0)" } ?? "-", "rank")
                            stat("\(mine.filter(\.isSkip).count)", "skips")
                        }
                        if let first = plays.first {
                            Text("First played \(Self.day(first.t, store.zone)).").font(Theme.caption(13)).foregroundColor(Theme.boneDim)
                        }
                        DaysChart(listens: plays, store: store)
                    }
                    .listRowBackground(Theme.smoke)
                    let fx = Self.topEffects(plays)
                    if !fx.isEmpty {
                        Section(header: SectionEyebrow("Effects used")) {
                            ForEach(Array(fx.enumerated()), id: \.offset) { _, f in
                                HStack {
                                    Text(f.s == 1000 && f.p == 0 && f.b == 0 && f.r == 0 ? "No effects" : EffectClaims.describe(f))
                                        .font(Theme.body(14)).foregroundColor(Theme.bone)
                                    Spacer()
                                    Text("\(Int(f.ms) / 60_000) min").font(Theme.caption(13)).foregroundColor(Theme.boneDim)
                                }
                            }
                        }
                        .listRowBackground(Theme.smoke)
                    }
                    Section(header: SectionEyebrow("Plays"),
                            footer: Text("Swipe a play to remove it from your stats.").font(Theme.caption(12)).foregroundColor(Theme.boneFaint)) {
                        ForEach(mine.reversed(), id: \.lid) { l in
                            HStack {
                                Text(Self.dayTime(l.t, store.zone)).font(Theme.body(14)).foregroundColor(Theme.bone)
                                Spacer()
                                Text(l.isPlay ? "\(l.wall / 60_000):\(String(format: "%02d", l.wall / 1000 % 60))" : "Skipped")
                                    .font(Theme.caption(13)).foregroundColor(Theme.boneDim)
                            }
                            .swipeActions { Button("Remove", role: .destructive) { store.remove(l) } }
                        }
                    }
                    .listRowBackground(Theme.smoke)
                }
                .scrollContentBackground(.hidden)
            }
            .navigationTitle("Song stats")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .navigationBarTrailing) { Button("Done") { dismiss() }.buttonStyle(ChipButtonStyle()) } }
        }
    }

    private func stat(_ v: String, _ label: String) -> some View {
        VStack(spacing: 2) {
            Text(v).font(Theme.title(22, weight: .heavy)).foregroundColor(Theme.bone)
            Text(label).font(Theme.caption(12)).foregroundColor(Theme.boneDim)
        }.frame(maxWidth: .infinity)
    }

    /// The song's three most-used settings this month; a listen with no
    /// buckets counts as "No effects".
    static func topEffects(_ plays: [Listen]) -> [FxBucket] {
        var by: [String: FxBucket] = [:]
        for l in plays {
            let bs = l.fx.isEmpty ? [FxBucket(s: 1000, p: 0, b: 0, r: 0, ms: Double(l.wall))] : l.fx
            for b in bs {
                let key = "\(b.s),\(b.p),\(b.b),\(b.r)"
                by[key, default: FxBucket(s: b.s, p: b.p, b: b.b, r: b.r, ms: 0)].ms += b.ms
            }
        }
        return by.values.sorted { $0.ms != $1.ms ? $0.ms > $1.ms : "\($0.s)\($0.p)" < "\($1.s)\($1.p)" }
            .filter { $0.ms >= 60_000 }.prefix(3).map { $0 }
    }

    static func day(_ t: Int, _ zone: String) -> String {
        let f = DateFormatter(); f.timeZone = TimeZone(identifier: zone); f.dateFormat = "MMMM d"
        return f.string(from: Date(timeIntervalSince1970: Double(t) / 1000))
    }
    static func dayTime(_ t: Int, _ zone: String) -> String {
        let f = DateFormatter(); f.timeZone = TimeZone(identifier: zone); f.dateFormat = "MMM d, h:mm a"
        return f.string(from: Date(timeIntervalSince1970: Double(t) / 1000))
    }
}

struct DaysChart: View {
    let listens: [Listen]
    @ObservedObject var store: StatsStore
    var body: some View {
        let p = store.period
        let n = StatsEngine.localParts(p.end - 1, p.zone).d
        var per = [Int](repeating: 0, count: n)
        for l in listens { per[StatsEngine.localParts(l.t, p.zone).d - 1] += 1 }
        let mx = max(1, per.max() ?? 1)
        return HStack(alignment: .bottom, spacing: 2) {
            ForEach(0..<n, id: \.self) { i in
                RoundedRectangle(cornerRadius: 2).fill(Theme.ember)
                    .frame(height: 60 * CGFloat(per[i]) / CGFloat(mx)).frame(maxWidth: .infinity)
            }
        }
        .frame(height: 60, alignment: .bottom)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Plays per day this month")
    }
}

struct HistorySettingsSheet: View {
    @ObservedObject var store: StatsStore
    @Environment(\.dismiss) private var dismiss
    @State private var history = PlayHistory.shared.settings.history
    @State private var fxLog = PlayHistory.shared.settings.fxLog
    @State private var zone = TimeZone.current.identifier

    @State private var count: Int?
    @State private var since = ""
    @State private var confirmDelete = false
    @State private var deleteOffline = false
    @State private var exportURL: URL?
    @State private var exportPartial = false

    var body: some View {
        NavigationView {
            ZStack {
                AppBackground()
                Form {
                    Section(footer: Text(count.map { $0 == 0 ? "No plays yet." : "\($0.formatted()) plays since \(since)." } ?? "")
                        .font(Theme.caption(12)).foregroundColor(Theme.boneDim)) {
                        Toggle("Keep listening history", isOn: $history)
                        Toggle("Log effects", isOn: $fxLog)
                        Picker("Recap time zone", selection: $zone) {
                            ForEach(Self.zones(including: zone), id: \.self) { Text($0).tag($0) }
                        }
                    }
                    .listRowBackground(Theme.smoke)
                    .foregroundColor(Theme.bone)
                    .tint(Theme.ember)
                    Section {
                        if let exportURL {
                            ShareLink(item: exportURL) { Text("Export") }
                        } else {
                            Text(exportPartial ? "Export needs a connection" : "Export").foregroundColor(Theme.boneFaint)
                        }
                        Button("Delete history", role: .destructive) { confirmDelete = true }
                    }
                    .listRowBackground(Theme.smoke)
                }
                .scrollContentBackground(.hidden)
            }
            .navigationTitle("Listening history")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("Done") { save(); dismiss() }.buttonStyle(ChipButtonStyle())
                }
            }
            .confirmationDialog("Delete all listening history?", isPresented: $confirmDelete, titleVisibility: .visible) {
                Button("Delete history", role: .destructive) {
                    Task { if await store.deleteAll() { dismiss() } else { deleteOffline = true } }
                }
            } message: {
                Text("This removes every play on every device, and your recaps. It cannot be undone.")
            }
            .alert("Delete history didn't finish", isPresented: $deleteOffline) {
                Button("OK", role: .cancel) {}
            } message: {
                Text("Check your connection and try again.")
            }
            .task { zone = store.zone; await prepare() }
        }
    }

    static func zones(including z: String) -> [String] {
        var all = TimeZone.knownTimeZoneIdentifiers
        if !all.contains(z) { all.insert(z, at: 0) }
        return all
    }

    private func save() {
        PlayHistory.shared.saveSettings(["history": history, "fxLog": fxLog, "recapTz": zone])
        Task { await store.load(force: true) }
    }

    private func prepare() async {
        let (segs, complete) = await store.allSegments()
        exportPartial = !complete
        let all = StatsEngine.mergeListens(segs)
        let plays = all.filter(\.isPlay)
        count = plays.count
        if let first = plays.map(\.t).min() {
            let f = DateFormatter(); f.dateFormat = "MMMM yyyy"
            since = f.string(from: Date(timeIntervalSince1970: Double(first) / 1000))
        }
        // A backup must hold everything: no export from a partial offline read.
        guard complete else { return }
        // Spec §2.8: every segment as stored, plus the song titles and artists.
        let rows: [[String: Any]] = segs.sorted { $0.t < $1.t }.map { PlayLog.dict($0) }
        var songs: [String: [String: Any]] = [:]
        for k in Set(segs.map(\.k)) {
            let d = store.display(k)
            songs[k] = ["title": d.title, "artist": d.artist]
        }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("pulsor-listening-history.json")
        // Offered only once written (a full disk must not share an old file).
        exportURL = nil
        if let data = try? JSONSerialization.data(withJSONObject: ["segments": rows, "songs": songs, "settings":
            ["history": history, "fxLog": fxLog, "recapTz": zone]], options: [.prettyPrinted]),
           (try? data.write(to: url, options: .atomic)) != nil {
            exportURL = url
        }
    }
}

struct CheckPresentation: Identifiable {
    let id = UUID()
    let label: String?   // gate mode: the primary button's label
}

struct CheckArtistsSheet: View {
    @ObservedObject var store: StatsStore
    /// Gate mode (spec §1.6): a primary button with this label and "Skip for
    /// now", both of which close the sheet and continue.
    var continueLabel: String? = nil
    @Environment(\.dismiss) private var dismiss
    @State private var keys: [String] = []
    @State private var editing: Download?

    var body: some View {
        NavigationView {
            ZStack {
                AppBackground()
                List {
                    Section(footer: Text(keys.isEmpty ? "No guesses to review."
                                         : "These songs are in your top list, but the title and artist are a guess.")
                        .font(Theme.caption(12)).foregroundColor(Theme.boneDim)) {
                        ForEach(keys, id: \.self) { k in
                            let d = store.guess(k)
                            VStack(alignment: .leading, spacing: 8) {
                                Text(d.title).font(Theme.body(15, weight: .semibold)).foregroundColor(Theme.bone)
                                Text(d.artist.isEmpty ? "No artist" : d.artist).font(Theme.body(13)).foregroundColor(Theme.boneDim)
                                HStack(spacing: 16) {
                                    Button("Swap") { act(k) { m in (m.artists.isEmpty ? m.title : m.artists.joined(separator: ", "), m.artists.isEmpty ? [] : [m.title]) } }
                                    Button("Edit") { editing = store.download(for: k) }
                                    Button("Looks right") { act(k) { m in (m.title, m.artists) } }
                                }
                                .buttonStyle(.borderless)
                                .font(Theme.body(14, weight: .semibold))
                                .foregroundColor(Theme.emberLight)
                            }
                            .padding(.vertical, 4)
                        }
                    }
                    .listRowBackground(Theme.smoke)
                }
                .scrollContentBackground(.hidden)
                .safeAreaInset(edge: .bottom) {
                    if let label = continueLabel {
                        VStack(spacing: 6) {
                            Button { finish() } label: {
                                Text(label).font(Theme.body(16, weight: .semibold))
                                    .frame(maxWidth: .infinity).padding(.vertical, 14)
                                    .background(Capsule().fill(Theme.ember))
                                    .foregroundColor(Theme.bone)
                            }
                            Button("Skip for now") { finish() }
                                .font(Theme.body(15, weight: .semibold))
                                .foregroundColor(Theme.boneDim)
                                .padding(.vertical, 8)
                        }
                        .padding(.horizontal, 20).padding(.bottom, 8)
                    }
                }
            }
            .navigationTitle(keys.count > 1 ? "Check \(keys.count) artists" : "Check artists")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    if continueLabel == nil {
                        Button("Done") { finish() }.buttonStyle(ChipButtonStyle())
                    }
                }
            }
            .onAppear { keys = store.flagged() }
            .sheet(item: $editing) { d in
                SongEditSheet(download: d) { t, a, f, v in
                    store.downloads.setUserSongMeta(id: d.id, title: t, artists: a, feat: f, version: v)
                    keys.removeAll { $0 == PlayHistory.songKey(videoID: d.videoID, id: d.id) }
                }
            }
        }
    }

    private func finish() { Task { await store.load() }; dismiss() }

    private func act(_ k: String, _ make: (SongMeta) -> (String, [String])) {
        guard let d = store.download(for: k), let m = d.songMeta else { return }
        let (t, a) = make(m)
        store.downloads.setUserSongMeta(id: d.id, title: t, artists: a, feat: m.feat, version: m.version)
        keys.removeAll { $0 == k }
    }
}

/// A bar with rounded top corners only (UnevenRoundedRectangle is iOS 17;
/// the app targets 16.4).
struct TopRoundedRect: Shape {
    let radius: CGFloat
    func path(in r: CGRect) -> Path {
        let c = min(radius, r.width / 2, r.height)
        var p = Path()
        p.move(to: CGPoint(x: r.minX, y: r.maxY))
        p.addLine(to: CGPoint(x: r.minX, y: r.minY + c))
        p.addQuadCurve(to: CGPoint(x: r.minX + c, y: r.minY), control: CGPoint(x: r.minX, y: r.minY))
        p.addLine(to: CGPoint(x: r.maxX - c, y: r.minY))
        p.addQuadCurve(to: CGPoint(x: r.maxX, y: r.minY + c), control: CGPoint(x: r.maxX, y: r.minY))
        p.addLine(to: CGPoint(x: r.maxX, y: r.maxY))
        p.closeSubpath()
        return p
    }
}

/// Ink behind the status bar, so a scrolled list never shows through it.
struct StatusBarScrim: View {
    @MainActor static var height: CGFloat {
        let scene = UIApplication.shared.connectedScenes.first { $0 is UIWindowScene } as? UIWindowScene
        return scene?.windows.first { $0.isKeyWindow }?.safeAreaInsets.top ?? scene?.windows.first?.safeAreaInsets.top ?? 0
    }
    var body: some View {
        VStack(spacing: 0) {
            Theme.ink.frame(height: Self.height)
            Spacer(minLength: 0)
        }
        .ignoresSafeArea(edges: .top)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}
