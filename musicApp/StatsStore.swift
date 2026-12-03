import Foundation
import FirebaseFirestore

/// Data for the Stats tab: loads plays docs (plus this phone's unsent
/// segments), runs StatsEngine for the selected month, and resolves song keys
/// to library records. Spec §4.1. In DEBUG screenshots it can read the plays
/// sample file instead of Firestore (DebugScreens).
@MainActor
final class StatsStore: ObservableObject {
    @Published var year: Int
    @Published var month: Int
    @Published private(set) var stats: PeriodStats?
    @Published private(set) var listens: [Listen] = []
    @Published private(set) var loading = false
    /// DEBUG screenshots: a screen action StatsTabView performs (DebugScreens).
    @Published var debugAction: String?

    let downloads: DownloadManager
    /// DEBUG sample: plays docs, song info and a fixed "now".
    var sampleDocs: [[String: Any]]?
    var sampleSongs: [String: SongInfo]?
    var sampleZone: String?
    var fixedNowMs: Int?

    private var docCache: [String: [(id: String, data: [String: Any])]] = [:]
    private var cacheUid = ""
    /// Bumped when a month read failed or came from the offline cache:
    /// such totals may be shown but not saved as a settled Rewind.
    private(set) var unconfirmedReads = 0
    private var docOfSegment: [String: String] = [:]

    init(downloads: DownloadManager) {
        self.downloads = downloads
        let now = StatsEngine.localParts(ServerClock.shared.nowMs, TimeZone.current.identifier)
        year = now.y
        month = now.m
    }

    var nowMs: Int { fixedNowMs ?? ServerClock.shared.nowMs }
    var zone: String { sampleZone ?? PlayHistory.shared.settings.recapTz ?? TimeZone.current.identifier }
    var period: StatsPeriod { StatsEngine.monthPeriod(year, month, zone) }
    var isCurrentMonth: Bool { nowMs < period.end }
    var monthName: String { DateFormatter().monthSymbols[month - 1] }
    var previousMonthName: String { DateFormatter().monthSymbols[(month + 10) % 12] }

    func step(_ d: Int) {
        var m = month + d, y = year
        if m < 1 { m = 12; y -= 1 }
        if m > 12 { m = 1; y += 1 }
        year = y; month = m
        Task { await load() }
    }

    // MARK: Songs

    func songs() -> [String: SongInfo] {
        if let sampleSongs { return sampleSongs }
        var out: [String: SongInfo] = [:]
        for d in downloads.downloads where !d.pendingDeletion {
            let k = PlayHistory.songKey(videoID: d.videoID, id: d.id)
            let m = d.songMeta
            let artists = (m?.isShown ?? false) ? m!.artists : []
            out[k] = SongInfo(title: d.displayTitle, artists: artists, version: m?.version)
        }
        return out
    }

    func download(for k: String) -> Download? {
        downloads.downloads.first { PlayHistory.songKey(videoID: $0.videoID, id: $0.id) == k }
    }

    struct ShownSong { var title: String; var artist: String; var art: String?; var score: Int }

    /// The guess itself, even below the display threshold (Check artists asks
    /// the user about exactly this value).
    func guess(_ k: String) -> (title: String, artist: String) {
        if sampleSongs == nil, let m = download(for: k)?.songMeta {
            return (m.title, m.artists.joined(separator: ", "))
        }
        let d = display(k)
        return (d.title, d.artist)
    }

    func display(_ k: String) -> ShownSong {
        let d = download(for: k)
        if let info = sampleSongs?[k] {
            return ShownSong(title: info.title, artist: info.artists.joined(separator: ", "),
                               art: d?.artworkPath, score: d?.songMeta?.score ?? 90)
        }
        guard let d else { return ShownSong(title: "Removed song", artist: "", art: nil, score: 100) }
        return ShownSong(title: d.displayTitle, artist: d.displayArtist ?? "", art: d.artworkPath,
                           score: d.songMeta?.score ?? 0)
    }

    // MARK: Loading

    private func monthDocs(_ month: String) async -> [(id: String, data: [String: Any])] {
        if let sampleDocs {
            return sampleDocs.compactMap { d -> (id: String, data: [String: Any])? in
                guard let id = d["id"] as? String, id.hasPrefix(month) else { return nil }
                return (id, d)
            }
        }
        let uid = PlayHistory.shared.account
        // Cached docs belong to the home they were read from.
        if uid != cacheUid { docCache = [:]; cacheUid = uid }
        if let hit = docCache[month] { return hit }
        guard !uid.isEmpty else { return [] }
        let col = Firestore.firestore().collection("users").document(uid).collection("plays")
        var out: [(id: String, data: [String: Any])] = []
        var confirmed = true
        for part in 0..<20 {
            let id = PlayLog.docId(month: month, part: part)
            guard let snap = try? await col.document(id).getDocument() else { confirmed = false; break }
            // From the offline cache: maybe incomplete or out of date.
            if snap.metadata.isFromCache { confirmed = false }
            guard snap.exists, let data = snap.data() else { break }
            out.append((id, data))
        }
        // Switched homes while reading: this belongs to the old one.
        guard PlayHistory.shared.account == uid else { return [] }
        if !confirmed { unconfirmedReads += 1 }
        // The current month keeps changing (uploads leave the pending queue
        // and land here): never cache it. Nor a read the server didn't confirm.
        if confirmed, month != PlayLog.monthKey(nowMs) { docCache[month] = out }
        return out
    }

    /// Listens covering `p` and the period before it.
    func listens(for p: StatsPeriod) async -> [Listen] {
        let months = Array(Set(StatsEngine.monthsToLoad(StatsEngine.previousPeriod(p)) + StatsEngine.monthsToLoad(p))).sorted()
        let home = PlayHistory.shared.account
        let before = PlayHistory.shared.pendingSegments()
        var docs: [(id: String, data: [String: Any])] = []
        for m in months { docs += await monthDocs(m) }
        guard PlayHistory.shared.account == home else { return [] }
        for d in docs { for id in (d.data["e"] as? [String: Any] ?? [:]).keys { docOfSegment[id] = d.id } }
        let data = docs.map { $0.data }
        let segs = Self.live(StatsEngine.segments(fromDocs: data) + Self.pending(before, data))
        var ls = StatsEngine.mergeListens(segs)
        if sampleDocs != nil, let now = fixedNowMs { ls = ls.filter { $0.t < now } }
        return ls
    }

    func compute(_ p: StatsPeriod) async -> PeriodStats {
        StatsEngine.compute(listens: await listens(for: p), period: p, songs: songs(),
                            fxLog: PlayHistory.shared.settings.fxLog)
    }

    /// The year Rewind shows from Dec 1 to Jan 7 (spec §4.1 item 2).
    @Published private(set) var yearStats: PeriodStats?
    var rewindYear: Int? {
        let p = StatsEngine.localParts(nowMs, zone)
        if p.m == 12 { return p.y }
        if p.m == 1 && p.d <= 7 { return p.y - 1 }
        return nil
    }

    private var loadGen = 0

    func load(force: Bool = false) async {
        if force { docCache = [:] }
        // A newer load (month stepped again) supersedes this one.
        loadGen += 1
        let g = loadGen
        loading = true
        defer { if g == loadGen { loading = false } }
        let p = period
        let ls = await listens(for: p)
        guard g == loadGen else { return }
        listens = ls
        stats = StatsEngine.compute(listens: ls, period: p, songs: songs(),
                                    fxLog: PlayHistory.shared.settings.fxLog)
        if let y = rewindYear, y == year {
            let ys = await compute(StatsEngine.yearPeriod(y, zone))
            guard g == loadGen else { return }
            yearStats = ys
        } else {
            yearStats = nil
        }
    }

    /// DEBUG: read a plays sample (ci/gen_plays_sample.py format).
    func useSample(_ url: URL, nowMs: Int, year: Int, month: Int) -> Bool {
        guard let data = try? Data(contentsOf: url),
              let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let docs = j["docs"] as? [[String: Any]], let songs = j["songs"] as? [String: [String: Any]] else { return false }
        sampleDocs = docs
        sampleSongs = songs.mapValues { SongInfo(title: $0["title"] as? String ?? "", artists: $0["artists"] as? [String] ?? [],
                                                 version: $0["version"] as? String) }
        sampleZone = j["zone"] as? String
        fixedNowMs = nowMs
        self.year = year; self.month = month
        return true
    }

    /// Drops segments from before the last "Delete history" (a device that
    /// had not seen it yet may have uploaded them after the delete).
    static func live(_ segs: [PlaySegment]) -> [PlaySegment] {
        let cut = PlayHistory.shared.settings.clearedAt
        return cut > 0 ? segs.filter { $0.t >= cut } : segs
    }

    /// Pending plays sampled before the reads plus those pending now: one that
    /// uploads mid-read is in neither the docs read nor the final queue.
    /// (mergeListens keeps the first copy of an id, the stored one.) Minus
    /// any the docs tombstone (removed while it uploaded).
    private static func pending(_ before: [PlaySegment], _ docs: [[String: Any]]) -> [PlaySegment] {
        var dead = Set<String>()
        for d in docs { for id in (d["x"] as? [String: Any] ?? [:]).keys { dead.insert(id) } }
        return (before + PlayHistory.shared.pendingSegments()).filter { !dead.contains($0.id) }
    }

    /// Every segment on record. `complete` only when the server answered:
    /// an offline read may be partial (fine to count, not to export).
    func allSegments() async -> (segs: [PlaySegment], complete: Bool) {
        var docs: [[String: Any]] = sampleDocs ?? []
        var complete = true
        let uid = PlayHistory.shared.account
        let before = PlayHistory.shared.pendingSegments()
        if sampleDocs == nil, !uid.isEmpty {
            let col = Firestore.firestore().collection("users").document(uid).collection("plays")
            var snap = try? await col.getDocuments(source: .server)
            if snap == nil { complete = false; snap = try? await col.getDocuments(source: .cache) }
            // Switched homes while reading (read or not): nothing from either.
            guard PlayHistory.shared.account == uid else { return ([], false) }
            docs = snap?.documents.map { $0.data() } ?? []
        }
        // By id, stored copy first (export writes segments, not listens).
        var seen = Set<String>()
        let all = Self.live((StatsEngine.segments(fromDocs: docs) + Self.pending(before, docs)).filter { seen.insert($0.id).inserted })
        guard sampleDocs != nil, let now = fixedNowMs else { return (all, complete) }
        return (all.filter { $0.t < now }, complete)
    }

    /// Every play on record (history count).
    func allListens() async -> [Listen] {
        StatsEngine.mergeListens(await allSegments().segs)
    }

    /// Next reads go to the server (a settled Rewind must not be saved from
    /// month data read before a late upload).
    func dropCache() { docCache = [:] }

    /// Song Stats "Remove a play": tombstone every segment of the listen.
    func remove(_ listen: Listen) {
        listens.removeAll { $0.lid == listen.lid && $0.t == listen.t }
        stats = StatsEngine.compute(listens: listens, period: period, songs: songs(),
                                    fxLog: PlayHistory.shared.settings.fxLog)
        guard sampleDocs == nil else { return }
        PlayHistory.shared.removePending(ids: Set(listen.ids))
        let uid = PlayHistory.shared.account
        guard !uid.isEmpty else { return }
        let col = Firestore.firestore().collection("users").document(uid).collection("plays")
        for id in listen.ids {
            // Read from its doc, or shown from the queue and uploaded since.
            guard let docId = docOfSegment[id] ?? PlayHistory.shared.uploadedDoc(id) else { continue }
            col.document(docId).updateData(["e.\(id)": FieldValue.delete(), "x.\(id)": true])
        }
        docCache = [:]
    }

    /// "Delete history": every plays and recaps doc, the local journal, and
    /// `historyClearedAt` so other devices drop what they have not sent.
    /// Online only (false when the server can't be reached): a delete queued
    /// offline would land later and erase plays other devices made meanwhile.
    func deleteAll() async -> Bool {
        let uid = PlayHistory.shared.account
        if !uid.isEmpty {
            let user = Firestore.firestore().collection("users").document(uid)
            let settingsDoc = user.collection("meta").document("settings")
            // Reachability first (a write made offline would only wait).
            guard (try? await settingsDoc.getDocument(source: .server)) != nil else { return false }
            // The cut goes to the server before anything is read or pruned:
            // it makes every device drop older plays, and a doc created after
            // this point is found by the read below. In a transaction so it
            // only moves forward (an overlapping, older delete can't lower it).
            let cut: Int
            do {
                let now = ServerClock.shared.nowMs
                cut = try await Firestore.firestore().txn { tx -> Int in
                    let cur = (try tx.getDocument(settingsDoc).data()?["historyClearedAt"] as? NSNumber)?.intValue ?? 0
                    let c = max(cur, now)
                    tx.setData(["historyClearedAt": c], forDocument: settingsDoc, merge: true)
                    return c
                }
            } catch { return false }
            // Bound to the home it started in.
            guard PlayHistory.shared.account == uid else { return false }
            PlayHistory.shared.applyClearedAt(cut, home: uid)
            PlayHistory.shared.clearLocal(before: cut)
            guard let plays = try? await user.collection("plays").getDocuments(source: .server),
                  let recaps = try? await user.collection("recaps").getDocuments(source: .server) else { return false }
            var ok = true
            for d in recaps.documents {
                do { try await d.reference.delete() } catch { ok = false }
            }
            // Per doc, in a transaction: drop only segments from before the
            // cut. A plain delete could land late (connection lost mid-way)
            // and erase plays another device made after it; a transaction
            // never runs offline, and re-reads if an upload races it.
            let db = Firestore.firestore()
            for d in plays.documents {
                let ref = d.reference
                let done = try? await db.txn { tx -> Bool in
                    let snap = try tx.getDocument(ref)
                    guard let data = snap.data() else { return true }
                    let e = data["e"] as? [String: Any] ?? [:]
                    let keep = e.filter { (PlayLog.segment($0.value)?.t ?? 0) >= cut }
                    // An emptied doc stays (as {e: {}, n: 0, b: 0}): readers
                    // walk parts 0, 1, 2… and stop at the first missing one,
                    // so deleting part 0 would hide a surviving part 1.
                    let b = keep.reduce(0) { $0 + PlayHistory.byteEstimate($1.key, $1.value as? [String: Any] ?? [:]) }
                    var out: [String: Any] = ["e": keep, "n": keep.count, "b": b]
                    if let x = data["x"] { out["x"] = x }
                    tx.setData(out, forDocument: ref)
                    return true
                }
                if done != true { ok = false }
            }
            docCache = [:]
            await load()
            return ok
        } else {
            PlayHistory.shared.clearLocal()
        }
        docCache = [:]
        await load()
        return true
    }

    /// Check artists (spec §1.6): top-20 songs, or songs by a top-5 artist,
    /// whose guess is below 70.
    func flagged() -> [String] {
        guard let st = stats else { return [] }
        let top = Set(st.topArtists.prefix(5).map(\.name))
        var out: [String] = []
        // Only songs that have a guess to check (one still waiting for its
        // lookup has nothing to confirm or swap yet).
        let guessed = { (k: String) in self.sampleSongs != nil || self.download(for: k)?.songMeta != nil }
        for s in st.topSongs.prefix(20) where display(s.k).score < 70 && guessed(s.k) { out.append(s.k) }
        for s in st.topSongs where !out.contains(s.k) {
            let d = download(for: s.k)
            if display(s.k).score < 70, let a = d?.songMeta?.artists, a.contains(where: { top.contains($0) }) { out.append(s.k) }
        }
        return out.filter { !$0.hasPrefix("u:") }
    }
}
