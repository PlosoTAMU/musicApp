import Foundation

// Listening stats — the pure engine (spec §2.6, §3). Twin of
// desktop/src/statsEngine.ts; both are pinned by
// musicAppTests/Fixtures/plays-sample.json → stats-expected.json. All outputs
// are integers or strings so the twins compare exactly.

struct Listen: Equatable {
    var lid: String
    var k: String
    var t: Int
    var wall: Int
    var media: Int
    var dur: Int
    var end: EndReason
    var dev: String
    var tz: String
    var fx: [FxBucket]
    var ids: [String]

    var isPlay: Bool { wall >= 30_000 || (dur > 0 && dur < 60_000 && Double(media) >= Double(dur) / 2) }
    var isSkip: Bool { end == .next && wall < 30_000 }
}

struct SongInfo: Equatable {
    var title: String
    var artists: [String]
    var version: String?
}

struct StatsPeriod: Equatable {
    var start: Int, end: Int
    var zone: String
    var year: Bool
    var label: String
}

struct LocalParts: Equatable { var y, m, d, h, wd: Int }

struct RankedSong: Equatable { var k: String; var plays: Int; var ms: Int; var rank: Int }
struct RankedArtist: Equatable { var key: String; var name: String; var plays: Int; var ms: Int; var rank: Int }
struct SoundSummary: Equatable {
    var speedX1000: Int, pitchCents: Int, bassX10: Int, reverbPct: Int
    var persona: String
    var effectsPct: Int
}
struct Eligibility: Equatable {
    var rewind, topSong, topArtists, clock, sound, effects: Bool
    var months: Int
    var progressMinutes: Int, progressPlays: Int, progressDays: Int
}
struct PeriodStats: Equatable {
    var period: String
    var minutes, plays, skips, uniqueSongs, uniqueArtists, daysListened, longestStreak: Int
    var minutesDelta: Int?
    var topSongs: [RankedSong]
    var topArtists: [RankedArtist]
    var hours: [Int]
    var weekdays: [Int]
    var firstListen: (k: String, t: Int)?
    var sound: SoundSummary?
    var neverNormal: [String]
    var neverChanged: [String]
    var favourite: FxBucket?
    var slowedDownloads: Int
    var months: [Int]?
    var eligibility: Eligibility

    static func == (a: PeriodStats, b: PeriodStats) -> Bool {
        NSDictionary(dictionary: a.json).isEqual(to: b.json)
    }

    /// Same shape and keys as the TS `PeriodStats` JSON.
    var json: [String: Any] {
        let null = NSNull()
        func bucket(_ b: FxBucket) -> [String: Any] {
            ["s": b.s, "p": b.p, "b": b.b, "r": b.r, "ms": PlayLog.jsRound(b.ms)]
        }
        return [
            "period": period, "minutes": minutes, "plays": plays, "skips": skips,
            "uniqueSongs": uniqueSongs, "uniqueArtists": uniqueArtists, "daysListened": daysListened,
            "longestStreak": longestStreak, "minutesDelta": minutesDelta.map { $0 as Any } ?? null,
            "topSongs": topSongs.map { ["k": $0.k, "plays": $0.plays, "ms": $0.ms, "rank": $0.rank] },
            "topArtists": topArtists.map { ["key": $0.key, "name": $0.name, "plays": $0.plays, "ms": $0.ms, "rank": $0.rank] },
            "hours": hours, "weekdays": weekdays,
            "firstListen": firstListen.map { ["k": $0.k, "t": $0.t] as Any } ?? null,
            "sound": sound.map { ["speedX1000": $0.speedX1000, "pitchCents": $0.pitchCents, "bassX10": $0.bassX10,
                                  "reverbPct": $0.reverbPct, "persona": $0.persona, "effectsPct": $0.effectsPct] as Any } ?? null,
            "fx": ["neverNormal": neverNormal, "neverChanged": neverChanged,
                   "favourite": favourite.map { bucket($0) as Any } ?? null],
            "slowedDownloads": slowedDownloads,
            "months": months.map { $0 as Any } ?? null,
            "eligibility": ["rewind": eligibility.rewind, "topSong": eligibility.topSong,
                            "topArtists": eligibility.topArtists, "clock": eligibility.clock,
                            "sound": eligibility.sound, "effects": eligibility.effects,
                            "months": eligibility.months,
                            "progress": ["minutes": eligibility.progressMinutes, "plays": eligibility.progressPlays,
                                         "days": eligibility.progressDays]],
        ]
    }
}

enum StatsEngine {
    static let monthlyMin = (minutes: 60, plays: 20, days: 5)
    static let topN = 50
    private static let fallbackGapMs = 120_000
    private static let clockSlackMs = 5_000

    // MARK: Segments → listens

    private static func byT(_ a: PlaySegment, _ b: PlaySegment) -> Bool {
        if a.t != b.t { return a.t < b.t }
        if a.seq != b.seq { return a.seq < b.seq }
        return a.did < b.did
    }

    static func mergeListens(_ segs: [PlaySegment]) -> [Listen] {
        var seen = Set<String>()
        var groups: [String: [PlaySegment]] = [:]
        var order: [String] = []
        for s in segs {
            guard seen.insert(s.id).inserted else { continue }
            if groups[s.lid] == nil { order.append(s.lid) }
            groups[s.lid, default: []].append(s)
        }
        var list = order.map { groups[$0]!.sorted(by: byT) }
        list.sort { a, b in
            if byT(a[0], b[0]) { return true }
            if byT(b[0], a[0]) { return false }
            return a[0].lid < b[0].lid
        }

        var out: [[PlaySegment]] = []
        for g in list {
            let first = g[0]
            let host = out.firstIndex { e in
                let last = e[e.count - 1]
                guard last.k == first.k, let end = last.end, [.handoff, .stop, .pause].contains(end) else { return false }
                if e.contains(where: { $0.did == first.did }) { return false }
                let gap = first.t - (last.t + last.wall)
                return gap >= -clockSlackMs && gap <= fallbackGapMs
            }
            if let h = host { out[h].append(contentsOf: g); out[h].sort(by: byT) } else { out.append(g) }
        }

        return out.map { g in
            var wallBy: [String: Int] = [:]
            var devOrder: [String] = []
            var fx: [FxBucket] = []
            var wall = 0, media = 0, dur = 0
            for s in g {
                wall += s.wall; media += s.media; dur = max(dur, s.dur)
                if wallBy[s.dev] == nil { devOrder.append(s.dev) }
                wallBy[s.dev, default: 0] += s.wall
                for b in s.fx { PlayLog.addFx(&fx, FxSetting(s: b.s, p: b.p, b: b.b, r: b.r), Double(b.ms)) }
            }
            var dev = g[0].dev
            for d in devOrder where wallBy[d]! > wallBy[dev]! { dev = d }
            return Listen(lid: g[0].lid, k: g[0].k, t: g[0].t, wall: wall, media: media, dur: dur,
                          end: g[g.count - 1].end ?? .crash, dev: dev, tz: g[0].tz, fx: fx, ids: g.map(\.id))
        }
    }

    // MARK: Calendar in an IANA zone

    private static func calendar(_ zone: String) -> Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: zone) ?? TimeZone(identifier: "UTC")!
        return c
    }

    static func localParts(_ t: Int, _ zone: String) -> LocalParts {
        let c = calendar(zone).dateComponents([.year, .month, .day, .hour, .weekday],
                                              from: Date(timeIntervalSince1970: Double(t) / 1000))
        return LocalParts(y: c.year!, m: c.month!, d: c.day!, h: c.hour! % 24, wd: c.weekday! - 1)
    }

    /// UTC ms of local midnight y-m-d in `zone` (m may overflow).
    static func zoneMidnight(_ y: Int, _ m: Int, _ d: Int, _ zone: String) -> Int {
        let yy = y + (m - 1) / 12, mm = (m - 1) % 12 + 1
        let date = calendar(zone).date(from: DateComponents(year: yy, month: mm, day: d))!
        return Int((date.timeIntervalSince1970 * 1000).rounded())
    }

    static func monthPeriod(_ y: Int, _ m: Int, _ zone: String) -> StatsPeriod {
        StatsPeriod(start: zoneMidnight(y, m, 1, zone), end: zoneMidnight(y, m + 1, 1, zone), zone: zone,
                    year: false, label: String(format: "%d-%02d", y, m))
    }

    static func yearPeriod(_ y: Int, _ zone: String) -> StatsPeriod {
        StatsPeriod(start: zoneMidnight(y, 1, 1, zone), end: zoneMidnight(y + 1, 1, 1, zone), zone: zone,
                    year: true, label: "\(y)")
    }

    static func previousPeriod(_ p: StatsPeriod) -> StatsPeriod {
        let lp = localParts(p.start, p.zone)
        if p.year { return yearPeriod(lp.y - 1, p.zone) }
        return lp.m == 1 ? monthPeriod(lp.y - 1, 12, p.zone) : monthPeriod(lp.y, lp.m - 1, p.zone)
    }

    private static func dayNo(_ p: LocalParts) -> Int {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "UTC")!
        let d = c.date(from: DateComponents(year: p.y, month: p.m, day: p.d))!
        return Int((d.timeIntervalSince1970 / 86_400).rounded())
    }

    // MARK: Stats

    static func compute(listens: [Listen], period: StatsPeriod, songs: [String: SongInfo],
                        merges: [String: String] = [:], fxLog: Bool = true) -> PeriodStats {
        func inP(_ l: Listen, _ p: StatsPeriod) -> Bool { l.t >= p.start && l.t < p.end }
        let all = listens.filter { inP($0, period) }.sorted { a, b in a.t != b.t ? a.t < b.t : a.lid < b.lid }
        let plays = all.filter(\.isPlay)
        let prevP = previousPeriod(period)
        let prevMs = listens.filter { inP($0, prevP) && $0.isPlay }.reduce(0) { $0 + $1.wall }
        let totalMs = plays.reduce(0) { $0 + $1.wall }
        let minutes = totalMs / 60_000
        let prevMin = prevMs / 60_000

        var days = Set<Int>()
        var hours = [Int](repeating: 0, count: 24), weekdays = [Int](repeating: 0, count: 7)
        var monthMs = [Int](repeating: 0, count: 12)
        for l in plays {
            let rp = localParts(l.t, period.zone)
            days.insert(dayNo(rp))
            monthMs[rp.m - 1] += l.wall
            let own = localParts(l.t, l.tz.isEmpty ? period.zone : l.tz)
            hours[own.h] += 1; weekdays[own.wd] += 1
        }
        let sortedDays = days.sorted()
        var streak = 0, run = 0
        for i in sortedDays.indices {
            run = i > 0 && sortedDays[i] == sortedDays[i - 1] + 1 ? run + 1 : 1
            streak = max(streak, run)
        }

        // Songs.
        var song: [String: (plays: Int, ms: Int, first: Int)] = [:]
        var songOrder: [String] = []
        for l in plays {
            if song[l.k] == nil { songOrder.append(l.k); song[l.k] = (0, 0, l.t) }
            song[l.k]!.plays += 1; song[l.k]!.ms += l.wall; song[l.k]!.first = min(song[l.k]!.first, l.t)
        }
        let topSongs = songOrder.sorted { ka, kb in
            let a = song[ka]!, b = song[kb]!
            if a.plays != b.plays { return a.plays > b.plays }
            if a.ms != b.ms { return a.ms > b.ms }
            if a.first != b.first { return a.first < b.first }
            return ka < kb
        }.prefix(topN).enumerated().map { i, k in RankedSong(k: k, plays: song[k]!.plays, ms: song[k]!.ms, rank: i + 1) }

        // Artists.
        func merge(_ key: String) -> String {
            var k = key
            for _ in 0..<8 { guard let n = merges[k], n != k else { break }; k = n }
            return k
        }
        struct Art { var plays = 0; var ms = 0; var names: [String: (songs: Set<String>, plays: Int)] = [:] }
        var art: [String: Art] = [:]
        for l in plays {
            guard let info = songs[l.k] else { continue }
            var credited = Set<String>()
            for name in info.artists {
                let key = merge(SongGuesser.key(name))
                guard !key.isEmpty, credited.insert(key).inserted else { continue }
                var a = art[key] ?? Art()
                a.plays += 1; a.ms += l.wall
                var nm = a.names[name] ?? (Set<String>(), 0)
                nm.songs.insert(l.k); nm.plays += 1
                a.names[name] = nm
                art[key] = a
            }
        }
        func nameOf(_ names: [String: (songs: Set<String>, plays: Int)]) -> String {
            names.sorted { x, y in
                if x.value.songs.count != y.value.songs.count { return x.value.songs.count > y.value.songs.count }
                if x.value.plays != y.value.plays { return x.value.plays > y.value.plays }
                return x.key < y.key
            }[0].key
        }
        let topArtists = art.map { (key: $0.key, name: nameOf($0.value.names), plays: $0.value.plays, ms: $0.value.ms) }
            .sorted { a, b in
                if a.ms != b.ms { return a.ms > b.ms }
                if a.plays != b.plays { return a.plays > b.plays }
                if a.name != b.name { return a.name < b.name }
                return a.key < b.key
            }
            .prefix(topN).enumerated()
            .map { i, a in RankedArtist(key: a.key, name: a.name, plays: a.plays, ms: a.ms, rank: i + 1) }

        // Sound.
        var sound: SoundSummary?
        if fxLog, minutes >= 60, totalMs > 0 {
            var sp = 0.0, pi = 0.0, ba = 0.0, re = 0.0, fxMs = 0.0
            var slowRev = 0.0, slow = 0.0, fast = 0.0, bass = 0.0, pitched = 0.0
            for l in plays {
                var inFx = 0.0
                for b in l.fx {
                    let ms = min(b.ms, Double(l.wall) - inFx)
                    if ms <= 0 { continue }
                    inFx += ms
                    sp += Double(b.s) * ms; pi += Double(b.p) * ms; ba += Double(b.b) * ms; re += Double(b.r) * ms
                    if b.s < 950 && b.r > 15 { slowRev += ms }
                    if b.s < 950 { slow += ms }
                    if b.s > 1050 { fast += ms }
                    if b.b > 30 { bass += ms }
                    if b.p != 0 { pitched += ms }
                }
                sp += 1000 * (Double(l.wall) - inFx)
                fxMs += inFx
            }
            let tot = Double(totalMs), half = tot / 2
            let persona = slowRev > half ? "Slowed + Reverb" : slow > half ? "Slowed" : fast > half ? "Sped Up"
                : bass > half ? "Bass Heavy" : pitched > half ? "Pitched" : fxMs < tot * 0.2 ? "Mostly Untouched" : "Mixed"
            sound = SoundSummary(speedX1000: PlayLog.jsRound(sp / tot), pitchCents: PlayLog.jsRound(pi / tot),
                                 bassX10: PlayLog.jsRound(ba / tot), reverbPct: PlayLog.jsRound(re / tot),
                                 persona: persona, effectsPct: PlayLog.jsRound(fxMs * 100 / tot))
        }

        // Effect claims.
        var neverNormal: [String] = [], neverChanged: [String] = []
        var fav: [FxBucket] = []
        if fxLog {
            for r in topSongs where r.plays >= 5 {
                let ls = plays.filter { $0.k == r.k }
                if ls.allSatisfy({ l in l.fx.filter { $0.s != 1000 }.reduce(0.0) { $0 + $1.ms } >= 0.95 * Double(l.wall) }) {
                    neverNormal.append(r.k)
                }
                if ls.allSatisfy({ $0.fx.isEmpty }) { neverChanged.append(r.k) }
            }
            for l in plays { for b in l.fx { PlayLog.addFx(&fav, b.setting, b.ms) } }
        }
        var favourite: FxBucket?
        for b in fav where favourite == nil || b.ms > favourite!.ms { favourite = b }

        let slowedDownloads = songOrder.filter {
            (songs[$0]?.version ?? "").range(of: "slowed", options: .caseInsensitive) != nil
        }.count

        // Eligibility.
        func meets(_ mins: Int, _ n: Int, _ d: Int) -> Bool {
            mins >= monthlyMin.minutes && n >= monthlyMin.plays && d >= monthlyMin.days
        }
        var monthsOk = 0
        if period.year {
            let y = localParts(period.start, period.zone).y
            for m in 1...12 {
                let mp = monthPeriod(y, m, period.zone)
                let mPlays = plays.filter { inP($0, mp) }
                let mDays = Set(mPlays.map { dayNo(localParts($0.t, period.zone)) }).count
                if meets(mPlays.reduce(0) { $0 + $1.wall } / 60_000, mPlays.count, mDays) { monthsOk += 1 }
            }
        }
        let elig = Eligibility(
            rewind: period.year ? monthsOk >= 3 : meets(minutes, plays.count, days.count),
            topSong: (topSongs.first?.plays ?? 0) >= 3,
            topArtists: topArtists.filter { $0.plays >= 3 }.count >= 3,
            clock: plays.count >= 30,
            sound: sound != nil,
            effects: !neverNormal.isEmpty || !neverChanged.isEmpty || favourite != nil,
            months: monthsOk,
            progressMinutes: minutes, progressPlays: plays.count, progressDays: days.count)

        return PeriodStats(
            period: period.label, minutes: minutes, plays: plays.count, skips: all.filter(\.isSkip).count,
            uniqueSongs: song.count, uniqueArtists: art.count, daysListened: days.count, longestStreak: streak,
            minutesDelta: prevMin > 0 ? PlayLog.jsRound(Double((minutes - prevMin) * 100) / Double(prevMin)) : nil,
            topSongs: Array(topSongs), topArtists: Array(topArtists), hours: hours, weekdays: weekdays,
            firstListen: plays.first.map { ($0.k, $0.t) }, sound: sound,
            neverNormal: neverNormal, neverChanged: neverChanged, favourite: favourite,
            slowedDownloads: slowedDownloads, months: period.year ? monthMs.map { $0 / 60_000 } : nil,
            eligibility: elig)
    }

    /// Firestore plays docs → segments, minus tombstoned ids (`x`).
    static func segments(fromDocs docs: [[String: Any]]) -> [PlaySegment] {
        var dead = Set<String>()
        for d in docs { for id in (d["x"] as? [String: Any] ?? [:]).keys { dead.insert(id) } }
        var out: [PlaySegment] = []
        for d in docs {
            let e = d["e"] as? [String: Any] ?? [:]
            for id in e.keys.sorted() where !dead.contains(id) {
                if let s = PlayLog.segment(e[id]) { out.append(s) }
            }
        }
        return out
    }

    /// UTC month docs to load for a period (M−1 .. M+1 around it).
    static func monthsToLoad(_ p: StatsPeriod) -> [String] {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "UTC")!
        let s = c.dateComponents([.year, .month], from: Date(timeIntervalSince1970: Double(p.start - 2 * 86_400_000) / 1000))
        let e = c.dateComponents([.year, .month], from: Date(timeIntervalSince1970: Double(p.end + 2 * 86_400_000) / 1000))
        var y = s.year!, m = s.month!
        var out: [String] = []
        while y < e.year! || (y == e.year! && m <= e.month!) {
            out.append(String(format: "%d-%02d", y, m))
            m += 1; if m == 13 { m = 1; y += 1 }
        }
        return out
    }
}

extension PeriodStats {
    /// Reads `json` back (Rewind snapshots in `users/{uid}/recaps`). Numbers
    /// may arrive as any NSNumber; nulls as NSNull or missing.
    init?(json j: [String: Any]) {
        func int(_ v: Any?) -> Int? { (v as? NSNumber)?.intValue }
        func ints(_ v: Any?) -> [Int]? { (v as? [Any])?.compactMap(int) }
        func strs(_ v: Any?) -> [String] { v as? [String] ?? [] }
        func dict(_ v: Any?) -> [String: Any]? { v as? [String: Any] }
        func bucket(_ v: Any?) -> FxBucket? {
            guard let b = dict(v), let s = int(b["s"]), let p = int(b["p"]), let bb = int(b["b"]), let r = int(b["r"]),
                  let ms = (b["ms"] as? NSNumber)?.doubleValue else { return nil }
            return FxBucket(s: s, p: p, b: bb, r: r, ms: ms)
        }
        guard let period = j["period"] as? String, let minutes = int(j["minutes"]), let plays = int(j["plays"]),
              let e = dict(j["eligibility"]), let hours = ints(j["hours"]), hours.count == 24 else { return nil }
        let pr = dict(e["progress"]) ?? [:]
        self.period = period
        self.minutes = minutes
        self.plays = plays
        skips = int(j["skips"]) ?? 0
        uniqueSongs = int(j["uniqueSongs"]) ?? 0
        uniqueArtists = int(j["uniqueArtists"]) ?? 0
        daysListened = int(j["daysListened"]) ?? 0
        longestStreak = int(j["longestStreak"]) ?? 0
        minutesDelta = int(j["minutesDelta"])
        topSongs = (j["topSongs"] as? [[String: Any]] ?? []).compactMap { s in
            guard let k = s["k"] as? String, let p = int(s["plays"]), let ms = int(s["ms"]), let r = int(s["rank"]) else { return nil }
            return RankedSong(k: k, plays: p, ms: ms, rank: r)
        }
        topArtists = (j["topArtists"] as? [[String: Any]] ?? []).compactMap { a in
            guard let k = a["key"] as? String, let n = a["name"] as? String, let p = int(a["plays"]), let ms = int(a["ms"]),
                  let r = int(a["rank"]) else { return nil }
            return RankedArtist(key: k, name: n, plays: p, ms: ms, rank: r)
        }
        self.hours = hours
        weekdays = ints(j["weekdays"]) ?? Array(repeating: 0, count: 7)
        if let f = dict(j["firstListen"]), let k = f["k"] as? String, let t = int(f["t"]) { firstListen = (k, t) } else { firstListen = nil }
        if let s = dict(j["sound"]), let sp = int(s["speedX1000"]), let pc = int(s["pitchCents"]), let b = int(s["bassX10"]),
           let r = int(s["reverbPct"]), let persona = s["persona"] as? String, let ef = int(s["effectsPct"]) {
            sound = SoundSummary(speedX1000: sp, pitchCents: pc, bassX10: b, reverbPct: r, persona: persona, effectsPct: ef)
        } else { sound = nil }
        let fx = dict(j["fx"]) ?? [:]
        neverNormal = strs(fx["neverNormal"])
        neverChanged = strs(fx["neverChanged"])
        favourite = bucket(fx["favourite"])
        slowedDownloads = int(j["slowedDownloads"]) ?? 0
        months = ints(j["months"])
        eligibility = Eligibility(rewind: e["rewind"] as? Bool ?? false, topSong: e["topSong"] as? Bool ?? false,
                                  topArtists: e["topArtists"] as? Bool ?? false, clock: e["clock"] as? Bool ?? false,
                                  sound: e["sound"] as? Bool ?? false, effects: e["effects"] as? Bool ?? false,
                                  months: int(e["months"]) ?? 0, progressMinutes: int(pr["minutes"]) ?? 0,
                                  progressPlays: int(pr["plays"]) ?? 0, progressDays: int(pr["days"]) ?? 0)
    }
}
