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
    private var parts: [String: (part: Int, n: Int)] = [:]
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
        if case .close(let seg) = op { queue.append(seg); pump() }
    }

    /// Lines currently in the journal (tests, export).
    func journalLines() -> [String] {
        ((try? String(contentsOf: file, encoding: .utf8)) ?? "").components(separatedBy: "\n").filter { !$0.isEmpty }
    }

    // MARK: - Cloud

    func attach(uid: String) {
        listener?.remove()
        self.uid = uid
        parts = [:]
        // Hold uploads until this account's settings arrive: a "Delete
        // history" made on another device while this one was offline must
        // drop the plays queued here before any of them upload.
        settingsReady = false
        listener = Firestore.firestore().collection("users").document(uid)
            .collection("meta").document("settings")
            .addSnapshotListener { [weak self] snap, _ in
                guard let self else { return }
                let d = snap?.data() ?? [:]
                self.settings = Settings(history: d["history"] as? Bool ?? true,
                                         fxLog: d["fxLog"] as? Bool ?? true,
                                         recapTz: d["recapTz"] as? String,
                                         clearedAt: wireInt(d["historyClearedAt"]) ?? 0)
                if let data = try? JSONEncoder().encode(self.settings) {
                    UserDefaults.standard.set(data, forKey: Self.settingsKey)
                }
                if !self.settings.history { self.logger.stop() }
                if snap != nil { self.settingsReady = true }
                self.pump()
            }
    }

    private var settingsReady = false

    func detach() { listener?.remove(); listener = nil; uid = "" }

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
            self.pump()
        }
        // Written before "Delete history" on another device: drop it.
        if seg.t < settings.clearedAt { finish(true); return }
        upload(seg, done: finish)
    }

    private func upload(_ seg: PlaySegment, done: @escaping (Bool) -> Void) {
        let month = PlayLog.monthKey(seg.t)
        let col = Firestore.firestore().collection("users").document(uid).collection("plays")
        guard let at = parts[month] else {
            probe(col, month, part: 0) { [weak self] found in
                guard let self, let found else { return done(false) }
                self.parts[month] = found
                self.upload(seg, done: done)
            }
            return
        }
        let ref = col.document(PlayLog.docId(month: month, part: at.part))
        let value = PlayLog.dict(seg)
        ref.updateData(["e.\(seg.id)": value, "n": FieldValue.increment(Int64(1))]) { [weak self] err in
            // Code 5 = NOT_FOUND (Firestore codes are the gRPC codes): the
            // month's doc does not exist yet.
            if let err = err as NSError?, err.domain == FirestoreErrorDomain, err.code == 5 {
                ref.setData(["e": [seg.id: value], "n": FieldValue.increment(Int64(1))], merge: true) { err in
                    if err == nil { self?.bump(month) }
                    done(err == nil)
                }
                return
            }
            if err == nil { self?.bump(month) }
            done(err == nil)
        }
    }

    private func bump(_ month: String) {
        guard var at = parts[month] else { return }
        at.n += 1
        if at.n >= PlayLog.playsPerDoc { at = (at.part + 1, 0) }
        // The other device writes to the same doc and this count only sees
        // our own writes: re-read the doc's `n` every 100 writes, so two
        // writers can overshoot the limit by 100 each, not by thousands.
        parts[month] = at.n % 100 == 0 ? nil : at
    }

    /// First doc of the month with room (its `n` counts segments).
    private func probe(_ col: CollectionReference, _ month: String, part: Int,
                       done: @escaping ((part: Int, n: Int)?) -> Void) {
        col.document(PlayLog.docId(month: month, part: part)).getDocument { [weak self] snap, err in
            if err != nil { return done(nil) }
            let n = wireInt(snap?.data()?["n"]) ?? 0
            if n < PlayLog.playsPerDoc { done((part, n)) }
            else { self?.probe(col, month, part: part + 1, done: done) }
        }
    }

    // MARK: - Stats access

    /// Signed-in uid ("" when not connected).
    var account: String { uid }

    /// Closed segments not uploaded yet (Stats shows them right away).
    func pendingSegments() -> [PlaySegment] { queue }

    /// Song Stats "Remove a play" for segments not uploaded yet: drop them
    /// from the queue and mark them sent so a replay never queues them again.
    func removePending(ids: Set<String>) {
        let gone = queue.filter { ids.contains($0.id) && $0.id != (uploading ? queue.first?.id : nil) }
        guard !gone.isEmpty else { return }
        queue.removeAll { s in gone.contains { $0.id == s.id } }
        for s in gone { append(JournalOp.sent(s.id).line) }
    }

    /// "Delete history": forget the local journal and anything unsent.
    func clearLocal() {
        logger.stop()
        queue = []
        try? "".write(to: file, atomically: true, encoding: .utf8)
        bytes = 0
    }

    /// Writes history settings (merged into users/{uid}/meta/settings).
    func saveSettings(_ fields: [String: Any]) {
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
