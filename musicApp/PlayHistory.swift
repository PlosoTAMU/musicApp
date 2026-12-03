import Foundation
import FirebaseFirestore

/// Listening history — iOS glue around the pure PlayLogger (PlayLog.swift):
/// the journal (Application Support/plays.jsonl), Firestore upload to
/// users/{uid}/plays/{YYYY-MM}, and the history settings in
/// users/{uid}/meta/settings. Twin of desktop/src/playHistory.ts. Spec §2.5.
///
/// Main-thread object: AudioPlayerManager and the sync engine call it from
/// the main queue; the Firestore calls complete on main too.
final class PlayHistory {
    static let shared = PlayHistory()

    struct Settings: Codable, Equatable {
        var history = true
        var fxLog = true
        var recapTz: String?
        var clearedAt = 0
    }

    private static let settingsKey = "pulsor.history.settings.v1"
    private static let compactBytes = 1_000_000

    private(set) var settings: Settings
    private(set) lazy var logger: PlayLogger = makeLogger()
    private let file: URL
    private var bytes = 0
    private var queue: [PlaySegment] = []
    private var uploading = false
    private var uid = ""
    private var parts: [String: (part: Int, n: Int, b: Int)] = [:]
    private var listener: ListenerRegistration?
    private var timer: Timer?
    private var adopt: String?
    var ctx: PlayCtx = .single

    /// Overridable for tests (a temp file, no timer).
    init(file: URL? = nil, startTimer: Bool = true) {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        self.file = file ?? dir.appendingPathComponent("plays.jsonl")
        if let data = UserDefaults.standard.data(forKey: Self.settingsKey),
           let s = try? JSONDecoder().decode(Settings.self, from: data) { settings = s } else { settings = Settings() }
        openJournal()
        if startTimer {
            timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.logger.tick() }
        }
    }

    private func makeLogger() -> PlayLogger {
        PlayLogger(.init(
            dev: "ios", did: String(SyncDevice.id.prefix(8)),
            now: { ProcessInfo.processInfo.systemUptime * 1000 },
            utc: { (ServerClock.shared.nowMs, ServerClock.shared.isSynced ? 1 : 0) },
            zone: { t in
                let tz = TimeZone.current
                let date = Date(timeIntervalSince1970: Double(t) / 1000)
                return (tz.identifier, tz.secondsFromGMT(for: date) / 60)
            },
            newId: { UUID().uuidString },
            enabled: { [weak self] in self?.settings.history ?? true },
            fxLog: { [weak self] in self?.settings.fxLog ?? true },
            write: { [weak self] op in self?.write(op) }))
    }

    // MARK: - Journal

    /// Replay (crash recovery), compact, queue unsent segments.
    private func openJournal() {
        let text = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
        let r = PlayLog.replay(text.components(separatedBy: "\n"))
        let out = r.lines.isEmpty ? "" : r.lines.joined(separator: "\n") + "\n"
        try? out.write(to: file, atomically: true, encoding: .utf8)
        bytes = out.utf8.count
        queue.append(contentsOf: r.pending)
    }

    private func append(_ line: String) {
        let data = Data((line + "\n").utf8)
        if let h = try? FileHandle(forWritingTo: file) {
            defer { try? h.close() }
            _ = try? h.seekToEnd()
            try? h.write(contentsOf: data)
        } else {
            try? data.write(to: file)
        }
        bytes += data.count
        if bytes > Self.compactBytes { compact() }
    }

    /// The open segment's checkpoint becomes a "crash" close line here; its
    /// real close, appended later, replaces it on the next replay.
    private func compact() {
        let text = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
        let r = PlayLog.replay(text.components(separatedBy: "\n"))
        let out = r.lines.isEmpty ? "" : r.lines.joined(separator: "\n") + "\n"
        try? out.write(to: file, atomically: true, encoding: .utf8)
        bytes = out.utf8.count
    }

    private func write(_ op: JournalOp) {
        append(op.line)
        // Remember which home a play belongs to from its first checkpoint (so
        // a crash-recovered one knows too): after "Forget home" and joining
        // another, it must not upload there. Plays made while signed out carry
        // no home and go to the next one.
        switch op {
        case .cp(let seg), .close(let seg):
            if !uid.isEmpty, homeOf[seg.id] == nil { homeOf[seg.id] = uid; saveHomes() }
        case .sent: break
        }
        if case .close(let seg) = op { queue.append(seg); pump() }
    }

    private static let homesKey = "pulsor.history.homeOf.v1"
    private lazy var homeOf: [String: String] =
        UserDefaults.standard.dictionary(forKey: Self.homesKey) as? [String: String] ?? [:]
    private func saveHomes() { UserDefaults.standard.set(homeOf, forKey: Self.homesKey) }

    /// Lines currently in the journal (tests, export).
    func journalLines() -> [String] {
        ((try? String(contentsOf: file, encoding: .utf8)) ?? "").components(separatedBy: "\n").filter { !$0.isEmpty }
    }

    // MARK: - Cloud

    func attach(uid: String) {
        listener?.remove()
        self.uid = uid
        parts = [:]
        uploadedTo = [:]
        // Hold uploads until this account's settings arrive: a "Delete
        // history" made on another device while this one was offline must
        // drop the plays queued here before any of them upload.
        settingsReady = false
        listener = Firestore.firestore().collection("users").document(uid)
            .collection("meta").document("settings")
            // Metadata changes too: when the cached settings already match the
            // server, the cache-to-server switch changes nothing but metadata,
            // and without this the listener never confirms (uploads stall).
            .addSnapshotListener(includeMetadataChanges: true) { [weak self] snap, _ in
                guard let self else { return }
                let d = snap?.data() ?? [:]
                // A field the home's doc doesn't have keeps this device's choice
                // (history turned off before joining must stay off).
                self.settings = Settings(history: d["history"] as? Bool ?? self.settings.history,
                                         fxLog: d["fxLog"] as? Bool ?? self.settings.fxLog,
                                         recapTz: d["recapTz"] as? String ?? self.settings.recapTz,
                                         clearedAt: wireInt(d["historyClearedAt"]) ?? 0)
                if let data = try? JSONEncoder().encode(self.settings) {
                    UserDefaults.standard.set(data, forKey: Self.settingsKey)
                }
                if !self.settings.history { self.logger.stop() }
                self.logger.fxLogChanged()
                // Only a server-confirmed snapshot: a cached one may predate a
                // "Delete history" made on another device.
                if let snap, !snap.metadata.isFromCache {
                    if !self.settingsReady { self.settleRemovals() }
                    self.settingsReady = true
                }
                self.pump()
            }
    }

    private var settingsReady = false
    private var dropAfterUpload: Set<String> = []
    /// Removed while uploading, kept across launches until the doc is
    /// tombstoned or shown never to have received it: [segment id: "uid|month"].
    private static let removalsKey = "pulsor.history.removals.v1"
    private var removals: [String: String] =
        UserDefaults.standard.dictionary(forKey: PlayHistory.removalsKey) as? [String: String] ?? [:]
    private func saveRemovals() { UserDefaults.standard.set(removals, forKey: Self.removalsKey) }
    /// Plays doc each segment uploaded to (this run, this home): Song Stats
    /// can then remove a play it still shows from the pending queue.
    private var uploadedTo: [String: String] = [:]
    func uploadedDoc(_ id: String) -> String? { uploadedTo[id] }

    /// "Forget home": the listen in progress ends here, in this home.
    func detach() { logger.stop(); listener?.remove(); listener = nil; uid = "" }

    private func mine(_ s: PlaySegment) -> Bool { homeOf[s.id].map { $0 == uid } ?? true }

    /// One upload at a time; stops on the first failure, retried at the next
    /// close or attach. Same key twice = same value, so retries are safe.
    private func pump() {
        guard !uploading, !uid.isEmpty, settingsReady, let seg = queue.first else { return }
        uploading = true
        let finish: (Bool) -> Void = { [weak self] ok in
            guard let self else { return }
            self.uploading = false
            guard ok else { return }
            if let i = self.queue.firstIndex(where: { $0.id == seg.id }) { self.queue.remove(at: i) }
            self.append(JournalOp.sent(seg.id).line)
            if self.homeOf.removeValue(forKey: seg.id) != nil { self.saveHomes() }
            self.pump()
        }
        // Made in another home (since forgotten): never upload it here.
        if let home = homeOf[seg.id], home != uid { finish(true); return }
        // Written before "Delete history" on another device: drop it.
        if seg.t < settings.clearedAt { finish(true); return }
        upload(seg, done: finish)
    }

    private func upload(_ seg: PlaySegment, done: @escaping (Bool) -> Void) {
        let month = PlayLog.monthKey(seg.t)
        let col = Firestore.firestore().collection("users").document(uid).collection("plays")
        guard let at = parts[month] else {
            let account = uid
            probe(col, month, part: 0) { [weak self] found in
                // Signed out or switched homes while probing: never write
                // this segment under another (or an empty) account.
                guard let self, let found, self.uid == account else { return done(false) }
                self.parts[month] = found
                self.upload(seg, done: done)
            }
            return
        }
        let ref = col.document(PlayLog.docId(month: month, part: at.part))
        let owner = uid
        let value = PlayLog.dict(seg)
        let size = Self.byteEstimate(seg.id, value)
        let inc: [String: Any] = ["n": FieldValue.increment(Int64(1)), "b": FieldValue.increment(Int64(size))]
        let finish: (Error?) -> Void = { [weak self] err in
            guard let self else { return done(false) }
            if err == nil, self.uid == owner {   // counts belong to the home written to
                self.bump(month, size)
                self.uploadedTo[seg.id] = ref.documentID
                // Removed (Song Stats) while it was uploading: tombstone it now.
                if self.dropAfterUpload.remove(seg.id) != nil {
                    ref.updateData(["e.\(seg.id)": FieldValue.delete(), "x.\(seg.id)": true]) { [weak self] err in
                        if err == nil { self?.removals.removeValue(forKey: seg.id); self?.saveRemovals() }
                    }
                }
            }
            done(err == nil)
        }
        let entry: [String: Any] = inc.merging(["e": [seg.id: value]]) { a, _ in a }
        let settingsRef = Firestore.firestore().collection("users").document(uid).collection("meta").document("settings")
        // In a transaction that reads the home's "Delete history" cut: a play
        // from before it can't land after the delete pruned its month (it is
        // dropped instead). Never queued offline: a failure is retried at the
        // next close, attach or settings snapshot (which a reconnect brings).
        Task { @MainActor in
            do {
                let wrote = try await Firestore.firestore().txn { tx -> Bool in
                    let cut = (try tx.getDocument(settingsRef).data()?["historyClearedAt"] as? NSNumber)?.intValue ?? 0
                    if seg.t < cut { return false }
                    tx.setData(entry, forDocument: ref, merge: true)
                    return true
                }
                if wrote { finish(nil) } else { done(true) }
            } catch { finish(error) }
        }
    }

    /// Bytes a segment adds to its doc: its JSON plus the map key and some
    /// slack for Firestore's per-field overhead.
    static func byteEstimate(_ id: String, _ value: [String: Any]) -> Int {
        let json = (try? JSONSerialization.data(withJSONObject: value)).map(\.count) ?? 800
        return json + id.utf8.count + 64
    }

    private func bump(_ month: String, _ size: Int) {
        guard var at = parts[month] else { return }
        at.n += 1
        at.b += size
        if at.n >= PlayLog.playsPerDoc || at.b >= PlayLog.bytesPerDoc { at = (at.part + 1, 0, 0) }
        // The other device writes to the same doc and these counts only see
        // our own writes: re-read the doc's server `n` and `b` every 50
        // writes, so two writers overshoot 700 KB by at most ~80 KB.
        parts[month] = at.n % PlayLog.reprobeEvery == 0 ? nil : at
    }

    /// First doc of the month with room (`n` counts segments, `b` bytes).
    /// Read from the server: a cached count could be far behind.
    private func probe(_ col: CollectionReference, _ month: String, part: Int,
                       done: @escaping ((part: Int, n: Int, b: Int)?) -> Void) {
        col.document(PlayLog.docId(month: month, part: part)).getDocument(source: .server) { [weak self] snap, err in
            if let err = err as NSError?, !(err.domain == FirestoreErrorDomain && err.code == 5) { return done(nil) }
            let d = snap?.data()
            let n = wireInt(d?["n"]) ?? 0
            // A doc with segments but no `b` predates byte counting: its size
            // is unknown and a fresh `b` would undercount it, so never add to it.
            let b = wireInt(d?["b"]) ?? (n > 0 ? PlayLog.bytesPerDoc : 0)
            if n < PlayLog.playsPerDoc && b < PlayLog.bytesPerDoc { done((part, n, b)) }
            else { self?.probe(col, month, part: part + 1, done: done) }
        }
    }

    // MARK: - Stats access

    /// Signed-in uid ("" when not connected).
    var account: String { uid }

    /// Closed segments not uploaded yet (Stats shows them right away).
    /// (Not one removed while uploading: it stays queued only for its write.)
    func pendingSegments() -> [PlaySegment] { queue.filter { mine($0) && !dropAfterUpload.contains($0.id) } }

    /// Song Stats "Remove a play" for segments not uploaded yet: drop them
    /// from the queue and mark them sent so a replay never queues them again.
    func removePending(ids: Set<String>) {
        // The one uploading right now can't be pulled back: tombstone it as
        // soon as its write lands.
        if uploading, let first = queue.first, ids.contains(first.id) {
            dropAfterUpload.insert(first.id)
            // Survives a relaunch before the write is acknowledged: the journal
            // marks it sent (never re-queued) and settleRemovals finishes it.
            removals[first.id] = "\(uid)|\(PlayLog.monthKey(first.t))"; saveRemovals()
            append(JournalOp.sent(first.id).line)
        }
        let gone = queue.filter { ids.contains($0.id) && !dropAfterUpload.contains($0.id) }
        guard !gone.isEmpty else { return }
        queue.removeAll { s in gone.contains { $0.id == s.id } }
        for s in gone { append(JournalOp.sent(s.id).line) }
    }

    /// Removals left from a run that ended mid-upload: tombstone the segment
    /// where it landed, or forget it if it never did (a transaction write
    /// either committed or is gone). Server reads; kept for later on error.
    private func settleRemovals() {
        let home = uid
        for (id, tag) in removals {
            let parts = tag.split(separator: "|", maxSplits: 1).map(String.init)
            guard parts.count == 2, parts[0] == home, !dropAfterUpload.contains(id) else { continue }
            let col = Firestore.firestore().collection("users").document(home).collection("plays")
            Task { @MainActor [weak self] in
                for part in 0..<20 {
                    guard let snap = try? await col.document(PlayLog.docId(month: parts[1], part: part)).getDocument(source: .server)
                    else { return }   // offline: next attach
                    guard snap.exists else { break }
                    if (snap.data()?["e"] as? [String: Any])?[id] != nil {
                        guard (try? await snap.reference.updateData(["e.\(id)": FieldValue.delete(), "x.\(id)": true])) != nil else { return }
                        break
                    }
                }
                self?.removals.removeValue(forKey: id); self?.saveRemovals()
            }
        }
    }

    /// Delete history's cut, already written to `home`'s settings: apply it
    /// here only while still in that home.
    func applyClearedAt(_ cut: Int, home: String) {
        guard uid == home else { return }
        settings.clearedAt = max(settings.clearedAt, cut)
        if let data = try? JSONEncoder().encode(settings) { UserDefaults.standard.set(data, forKey: Self.settingsKey) }
    }

    /// "Delete history": forget the local journal and every unsent play from
    /// before `cut` (plays made after it stay; no cut: everything).
    func clearLocal(before cut: Int = .max) {
        // A listen started before the cut ends here; one started after it
        // keeps recording (its next checkpoint re-journals it).
        if let t = logger.openStart, t < cut { logger.stop() }
        queue = queue.filter { $0.t >= cut }
        let kept = Set(queue.map(\.id))
        homeOf = homeOf.filter { kept.contains($0.key) }; saveHomes()
        let text = queue.map { JournalOp.close($0).line + "\n" }.joined()
        try? text.write(to: file, atomically: true, encoding: .utf8)
        bytes = text.utf8.count
        logger.rejournal()   // a post-cut listen still recording
    }

    /// Writes history settings (merged into users/{uid}/meta/settings).
    func saveSettings(_ fields: [String: Any]) {
        // Apply here first: signed out there is no snapshot to bring it back,
        // and Stats recomputes right after this call.
        if let v = fields["history"] as? Bool { settings.history = v }
        if let v = fields["fxLog"] as? Bool { settings.fxLog = v }
        if let v = fields["recapTz"] as? String { settings.recapTz = v }
        if let v = fields["historyClearedAt"] as? Int { settings.clearedAt = v }
        if let data = try? JSONEncoder().encode(settings) { UserDefaults.standard.set(data, forKey: Self.settingsKey) }
        if !settings.history { logger.stop() }
        logger.fxLogChanged()
        guard !uid.isEmpty else { return }
        Firestore.firestore().collection("users").document(uid).collection("meta").document("settings")
            .setData(fields, merge: true)
    }

    // MARK: - Player events (AudioPlayerManager, PlaybackSyncEngine)

    /// The next start continues this listen id (takeover of the same track).
    func adoptNext(_ lid: String?) { adopt = lid }

    func trackStarted(_ track: Track, songKey: String, durMs: Int, playing: Bool) {
        let lid = adopt
        adopt = nil
        logger.start(PlayTrackInfo(k: songKey, dur: durMs, ctx: ctx), adoptLid: lid, playing: playing)
        ctx = .single
    }

    /// Song key: YouTube id, else "u:" + library id (spec §2.2).
    static func songKey(videoID: String?, id: UUID) -> String {
        if let v = videoID, !v.isEmpty { return v }
        return "u:" + id.uuidString.lowercased()
    }
}
