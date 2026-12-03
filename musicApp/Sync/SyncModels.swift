import Foundation
import FirebaseFirestore

// MARK: - Errors

enum SyncError: Error {
    case fenced        // our epoch is stale — another device took over
    case noSession
    case corrupt       // remote doc failed to parse
    case badCode       // pairing code invalid/expired
    case codeCollision
    case queueStale    // offline queue replay lost to a newer edit
    case timeout(String)   // a connect-stage call hung — twin of desktop's withTimeout
    /// "Play Here" refused: the session's track isn't in this device's library,
    /// so taking over would depose the owner and play silence.
    case trackNotHere(String)
    /// Auth failed with a cause worth showing the user verbatim — twin of the
    /// messages desktop firebase.ts's authError produces.
    case auth(String)
    /// A fenced owner write failed because the seat was CLEARED at our own
    /// epoch (a peer ran the expired-lease clear while we were unreachable),
    /// not TAKEN (epoch bumped). Nobody else owns the audio, so an owner that
    /// is still playing may reclaim instead of yielding (sync-audit-5 S3).
    case seatCleared
    /// takeOver(onlyIfIdle:) refused: another device holds the seat.
    case seatTaken
}

extension SyncError: LocalizedError {
    var errorDescription: String? {
        switch self {
        case .auth(let message): return message
        case .trackNotHere(let name): return "“\(name)” is not in this device's library"
        case .timeout(let label): return "\(label) timed out — check firewall/VPN, then retry"
        case .fenced: return "Another device took over playback"
        case .noSession: return "Not connected to a home"
        case .corrupt: return "Could not connect"
        case .badCode: return "That code is invalid or expired"
        case .codeCollision: return "Code collision — try again"
        case .queueStale: return "Queue changed elsewhere while offline"
        case .seatCleared: return "Session was reset while this device was offline"
        case .seatTaken: return "Another device took over playback"
        }
    }
}

// MARK: - Device identity (stable per install)

enum SyncDevice {
    static let id: String = {
        let key = "sync.device.id"
        if let existing = UserDefaults.standard.string(forKey: key) { return existing }
        let fresh = UUID().uuidString
        UserDefaults.standard.set(fresh, forKey: key)
        return fresh
    }()
}

// MARK: - Cross-device track identity
// Files are local — UUIDs only match if both devices imported the same library.
// Resolution chain: UUID → YouTube videoId → (name, folder) → name.

struct TrackRef: Equatable {
    let id: UUID
    let name: String
    let folder: String
    let ytID: String?

    /// Injectable lookup for the strongest identity key. Wire this to
    /// DownloadManager at startup — `Download.videoID` is persisted per file:
    ///   TrackRef.ytIDProvider = { t in downloadManager.downloads.first { $0.id == t.id }?.videoID }
    /// Falls back to the filename heuristic when unset.
    static var ytIDProvider: ((Track) -> String?)?

    init(id: UUID, name: String, folder: String, ytID: String?) {
        self.id = id; self.name = name; self.folder = folder; self.ytID = ytID
    }

    init(track: Track) {
        self.init(id: track.id, name: track.name, folder: track.folderName,
                  ytID: TrackRef.ytIDProvider?(track) ?? TrackRef.extractYTID(from: track.url))
    }

    /// Best-effort: yt-dlp default template embeds "[<11-char id>]" in the filename.
    /// This app's pipeline renames to the title, so this usually returns nil today —
    /// kept as the strongest key when available.
    static func extractYTID(from url: URL) -> String? {
        let base = url.deletingPathExtension().lastPathComponent
        guard let open = base.lastIndex(of: "["),
              let close = base.lastIndex(of: "]"), open < close else { return nil }
        let candidate = String(base[base.index(after: open)..<close])
        return candidate.count == 11 ? candidate : nil
    }

    var dict: [String: Any] {
        var d: [String: Any] = ["id": id.uuidString, "name": name, "folder": folder]
        if let ytID { d["yt"] = ytID }
        return d
    }

    init?(dict: [String: Any]) {
        guard let idStr = dict["id"] as? String, let uuid = UUID(uuidString: idStr),
              let name = dict["name"] as? String,
              let folder = dict["folder"] as? String else { return nil }
        self.init(id: uuid, name: name, folder: folder, ytID: dict["yt"] as? String)
    }
}

// MARK: - Cloud library metadata (LINK-SYNC doc shape)
// Wire-format twin of desktop/src/protocol.ts's TrackMeta. Written by
// LibraryReplicator's upload side; read by both the upload-dedupe check and
// the down-sync listener.
struct TrackMeta {
    let name: String
    let folder: String
    let yt: String?
    let ext: String
    let by: String
    // Mutable metadata — absent on legacy docs. LWW via last write; metaBy
    // breaks echo loops. Folder authority is desktop; iOS displays only.
    let cropStartMs: Int?
    let cropEndMs: Int?
    let deleted: Bool
    let metaBy: String?
    /// Device that wrote the tombstone (metaBy can be a later metadata write).
    let deletedBy: String?
    /// `metaAt` as epoch ms (0 when absent or still a pending server
    /// timestamp). Only used to pick the canonical doc when two live docs
    /// carry the same yt — see LibraryReplicator.canonicalDocId(forYT:).
    let metaAtMs: Int
    /// Guessed or user-edited title/artists (`song` field); nil on old docs.
    let song: SongMeta?

    init?(dict: [String: Any]) {
        guard let name = dict["name"] as? String,
              let folder = dict["folder"] as? String,
              let ext = dict["ext"] as? String,
              let by = dict["by"] as? String else { return nil }
        self.name = name; self.folder = folder; self.ext = ext; self.by = by
        self.yt = dict["yt"] as? String
        self.cropStartMs = wireInt(dict["cropStartMs"])
        self.cropEndMs = wireInt(dict["cropEndMs"])
        self.deleted = dict["deleted"] as? Bool ?? false
        self.metaBy = dict["metaBy"] as? String
        self.deletedBy = dict["deletedBy"] as? String
        self.metaAtMs = (dict["metaAt"] as? Timestamp).map { Int($0.dateValue().timeIntervalSince1970 * 1000) } ?? 0
        self.song = SongMeta(wire: dict["song"])
    }
}

// MARK: - Cross-device name key

/// The ONE way both apps compare track names when no YouTube id can settle
/// it. Letters and digits only, lowercased — every other character dropped.
/// Anything narrower broke in practice: desktop writes Windows-illegal chars
/// as "_", iOS's neutralizeName turns "_" into a space and deletes * ~ ` #,
/// and yt-dlp titles carry all of those; two lenses that agreed on "?" still
/// disagreed on "*" and "_", and a mismatch here is a re-download (the
/// down-sync's last rung is this comparison). Verbatim twin of protocol.ts
/// `nameKey` — pinned by desktop/tests/audit6-sync.test.ts.
enum SyncNames {
    static func key(_ s: String) -> String {
        var out = ""
        out.reserveCapacity(s.count)
        for scalar in s.lowercased().unicodeScalars
        where CharacterSet.alphanumerics.contains(scalar) {
            out.unicodeScalars.append(scalar)
        }
        return out
    }
}

protocol TrackResolving: AnyObject {
    func resolve(_ ref: TrackRef) -> Track?
    /// Discard any cached index so the next resolve rebuilds from the live source.
    /// Callers must invoke this whenever the underlying library changes.
    func invalidate()
}

/// Keyed-index resolver. `library` is a closure so the source stays live, but
/// the built indexes are cached until `invalidate()` — every `resolve` used to
/// call `library()` and linear-scan it, so a 100-track queue against a 500-track
/// library did ~50k Track constructions + 50k scans on MainActor per remote
/// snapshot (sync-audit-3.md F8). Cached lookups are O(1) each; the closure
/// runs at most once per library change.
final class LibraryTrackResolver: TrackResolving {
    private let source: () -> [Track]
    private var byId: [UUID: Track] = [:]
    private var byYt: [String: Track] = [:]
    private var byNameFolder: [String: Track] = [:]
    private var byName: [String: Track] = [:]
    private var byNormName: [String: Track] = [:]
    private var built = false

    init(library: @escaping () -> [Track]) {
        self.source = library
    }

    func invalidate() { built = false }

    /// Last rung of the chain: the shared cross-device name key (letters and
    /// digits only), so a title that reached the other device through
    /// Windows-illegal-char sanitizing or iOS's neutralizeName still resolves
    /// instead of showing up as a ghost (sync-audit-4 M7, widened in
    /// sync-audit-6). Twin of desktop/src/player.ts's `norm`.
    static func normalizeName(_ s: String) -> String { SyncNames.key(s) }

    private func rebuildIfNeeded() {
        guard !built else { return }
        let lib = source()
        byId = [:]; byYt = [:]; byNameFolder = [:]; byName = [:]; byNormName = [:]
        byId.reserveCapacity(lib.count)
        byNameFolder.reserveCapacity(lib.count)
        byName.reserveCapacity(lib.count)
        byNormName.reserveCapacity(lib.count)
        for t in lib {
            byId[t.id] = t
            // Prefer the injected ytIDProvider — the pipeline renames files to
            // titles, so the "[<id>]" fallback usually returns nil.
            if let yt = TrackRef.ytIDProvider?(t) ?? TrackRef.extractYTID(from: t.url) {
                byYt[yt] = t
            }
            byNameFolder["\(t.name)|\(t.folderName)"] = t
            byName[t.name] = t
            // First writer wins, so an exact-name hit is never shadowed by a
            // normalized collision later in the library. An empty key (a name
            // with no letters or digits) would match every such track — skip.
            let norm = Self.normalizeName(t.name)
            if !norm.isEmpty, byNormName[norm] == nil { byNormName[norm] = t }
        }
        built = true
    }

    /// id → yt → (name, folder) → name → normalized name. Twin of
    /// desktop/src/player.ts's `resolve`, rung for rung.
    ///
    /// The (name, folder) rung rarely fires cross-platform on purpose: iOS
    /// reports "YouTube Downloads" while desktop reports the parent directory,
    /// so it only matches same-platform refs. yt is the real cross-device key.
    func resolve(_ ref: TrackRef) -> Track? {
        rebuildIfNeeded()
        if let t = byId[ref.id] { return t }
        if let yt = ref.ytID, let t = byYt[yt] { return t }
        if let t = byNameFolder["\(ref.name)|\(ref.folder)"] { return t }
        if let t = byName[ref.name] { return t }
        let norm = Self.normalizeName(ref.name)
        return norm.isEmpty ? nil : byNormName[norm]
    }
}

// MARK: - Playback state (the reconciled truth)

struct PlaybackState: Equatable {
    var track: TrackRef?
    var isPlaying: Bool
    var positionMs: Int      // media position at the anchor instant
    var anchorMs: Int        // ServerClock ms when positionMs was true
    var rateX1000: Int       // effective playback rate ×1000 (affects extrapolation)
    var durationMs: Int      // cropped track length — follower progress denominator
    var rev: Int             // monotonic per-epoch; (epoch, rev) totally orders writes
    // Repeat-current-track, owned by whoever holds the audio. Published so a
    // remote's loop button shows the owner's real state instead of its own dead
    // local flag. Docs written before this field simply read false.
    var loop: Bool
    /// Listening-history listen id of the playing track (spec §2.4); a
    /// device taking over the same track continues this listen. Optional.
    var lid: String? = nil

    static let empty = PlaybackState(track: nil, isPlaying: false, positionMs: 0,
                                     anchorMs: 0, rateX1000: 1000, durationMs: 0, rev: 0)

    /// Follower-side extrapolation — the reason progress_ms never needs streaming.
    /// Clamped to the track length: a dead owner stops publishing, and
    /// unbounded extrapolation would show 7:41 of a 3:05 song.
    func positionMs(atServerMs now: Int) -> Int {
        guard isPlaying else { return positionMs }
        let elapsed = max(0, now - anchorMs)
        let raw = positionMs + Int(Double(elapsed) * Double(rateX1000) / 1000.0)
        return durationMs > 0 ? min(raw, durationMs) : raw
    }

    /// The record a peer writes when it clears a dead owner's seat, or an
    /// owner writes when it releases the seat voluntarily: PAUSED, frozen
    /// where the audio was last known to be — the owner's last heartbeat.
    /// Leaving `isPlaying: true` behind with a dead anchor made every follower
    /// extrapolate to the END of the track, and the next "Play Here" started
    /// on the last second and skipped the song (sync-audit-5 S2). Freezing at
    /// the heartbeat errs early by at most one renewal period, which replays a
    /// few seconds instead of skipping them. Verbatim twin of protocol.ts
    /// `frozenPlayback`, pinned by desktop/tests/syncAudit5-seat.test.ts.
    func frozen(atLeaseMs leaseMs: Int, nowMs: Int) -> PlaybackState {
        var f = self
        f.positionMs = positionMs(atServerMs: leaseMs)
        f.anchorMs = nowMs
        f.isPlaying = false
        return f
    }

    var dict: [String: Any] {
        var d: [String: Any] = ["playing": isPlaying, "pos": positionMs,
                                "anchor": anchorMs, "rate": rateX1000,
                                "dur": durationMs, "rev": rev, "loop": loop]
        if let track { d["track"] = track.dict }
        if let lid { d["lid"] = lid }
        return d
    }

    init(track: TrackRef?, isPlaying: Bool, positionMs: Int, anchorMs: Int,
         rateX1000: Int, durationMs: Int, rev: Int, loop: Bool = false, lid: String? = nil) {
        self.track = track; self.isPlaying = isPlaying; self.positionMs = positionMs
        self.anchorMs = anchorMs; self.rateX1000 = rateX1000
        self.durationMs = durationMs; self.rev = rev; self.loop = loop; self.lid = lid
    }

    init?(dict: [String: Any]?) {
        guard let d = dict,
              let playing = d["playing"] as? Bool,
              let pos = wireInt(d["pos"]),
              let anchor = wireInt(d["anchor"]),
              let rate = wireInt(d["rate"]),
              let rev = wireInt(d["rev"]) else { return nil }
        self.init(track: (d["track"] as? [String: Any]).flatMap(TrackRef.init(dict:)),
                  isPlaying: playing, positionMs: pos, anchorMs: anchor,
                  rateX1000: rate, durationMs: wireInt(d["dur"]) ?? 0, rev: rev,
                  loop: d["loop"] as? Bool ?? false, lid: d["lid"] as? String)
    }
}

/// Integer field off the wire, tolerant of a Firestore DOUBLE.
///
/// The desktop stamped `leaseMs` / `anchor` / `atMs` with an unrounded
/// ServerClock value; the JS SDK stores a non-integer as a double, and
/// `NSNumber as? Int` bridging returns nil for any double with a fractional
/// part. That one nil made `SessionState(snap:)` fail wholesale: the phone
/// silently dropped every snapshot of a desktop-written session, and its own
/// `takeOver` threw `.corrupt` — audio played here, nothing was published,
/// the desktop never updated. The desktop now rounds at the source
/// (serverClock.ts `nowMs`); this keeps docs already written that way, and
/// any future stray double, readable. Bools and strings are untouched.
func wireInt(_ v: Any?) -> Int? {
    guard let n = v as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() else { return nil }
    let d = n.doubleValue
    guard d.isFinite else { return nil }
    return Int(d.rounded())
}

// MARK: - Session document

// Shared-secret model: the secret derives one Firebase account, so every
// device shares ONE uid. The session is a singleton doc at
// users/{uid}/sync/session. Device-level ownership stays epoch-fenced.
struct SessionState {

    /// Bluetooth-handoff beacon: the owner's headphones just disconnected. Any
    /// device that gains an audio output within the window auto-takes-over —
    /// "switch the Bluetooth connection to switch playback".
    struct Handoff {
        let by: String    // device that lost its route
        let atMs: Int     // ServerClock ms when it happened
        /// Explicit "play on the other device" request from the owner (the
        /// Now Playing / desktop banner button), as opposed to the Bluetooth
        /// beacon: a follower that can play the track claims the seat on its
        /// next snapshot, no route change needed. Optional on the wire —
        /// absent ⇒ Bluetooth semantics (sync-audit-6).
        let transfer: Bool
    }

    var epoch: Int
    var ownerDeviceID: String   // "" = idle, nobody owns playback yet
    var leaseMs: Int            // last lease renewal (ServerClock ms)
    var playback: PlaybackState
    var queue: [TrackRef]
    var queueVersion: Int
    var updatedBy: String       // device id of last writer — anti-echo
    var handoff: Handoff?

    static let leaseTTLMs = 45_000
    static let handoffWindowMs = 60_000

    var isIdle: Bool { ownerDeviceID.isEmpty }
    var leaseExpired: Bool { ServerClock.shared.nowMs > leaseMs + Self.leaseTTLMs }

    /// True when ANOTHER device's headphones dropped recently enough that an
    /// audio-output gain HERE should auto-continue playback.
    func handoffActive(nowMs: Int) -> Bool {
        guard let h = handoff, h.by != SyncDevice.id else { return false }
        return nowMs - h.atMs < Self.handoffWindowMs
    }

    /// Another device asked for playback to move off it. A follower that can
    /// resolve the track takes over immediately (PlaybackSyncEngine.
    /// maybeAcceptTransfer). Twin of protocol.ts `transferPending`.
    func transferPending(nowMs: Int) -> Bool {
        handoffActive(nowMs: nowMs) && (handoff?.transfer ?? false)
    }

    /// THIS device posted a transfer that nobody has claimed yet (the takeover
    /// that claims it deletes `handoff`). Twin of protocol.ts `outgoingTransfer`.
    func outgoingTransfer(nowMs: Int) -> Bool {
        guard let h = handoff, h.transfer, h.by == SyncDevice.id else { return false }
        return nowMs - h.atMs < Self.handoffWindowMs
    }

    init?(snap: DocumentSnapshot) {
        guard let d = snap.data(),
              let epoch = wireInt(d["epoch"]),
              let ownerDev = d["ownerDeviceID"] as? String,
              let lease = wireInt(d["leaseMs"]),
              let playback = PlaybackState(dict: d["playback"] as? [String: Any]),
              let qv = wireInt(d["queueVersion"]) else { return nil }
        self.epoch = epoch; self.ownerDeviceID = ownerDev
        self.leaseMs = lease; self.playback = playback
        self.queue = (d["queue"] as? [[String: Any]])?.compactMap(TrackRef.init(dict:)) ?? []
        self.queueVersion = qv
        self.updatedBy = d["updatedBy"] as? String ?? ""
        if let h = d["handoff"] as? [String: Any],
           let by = h["by"] as? String, let at = wireInt(h["atMs"]) {
            self.handoff = Handoff(by: by, atMs: at, transfer: h["transfer"] as? Bool ?? false)
        }
    }

    /// The lazily-created singleton: idle, unowned. First play() takes over.
    static func idleDict() -> [String: Any] {
        [
            "epoch": 1,
            "ownerDeviceID": "",
            "leaseMs": 0,
            "playback": PlaybackState.empty.dict,
            "queue": [[String: Any]](),
            "queueVersion": 1,
            "updatedBy": SyncDevice.id,
        ]
    }
}

// MARK: - Queue intents (rebased by trackID anchors, never by index)

enum QueueOp {
    case insert(TrackRef, afterID: UUID?)   // nil = front
    case remove(UUID)
    case move(UUID, afterID: UUID?)
    case consumeHead(expected: UUID)        // CAS: owner's next() must not eat a concurrent insert
    /// consumeHead over a RUN: the track the owner just started, preceded by
    /// any leading entries it couldn't resolve. Those are filtered out of the
    /// local player queue, so without consuming them the ghost stays pinned at
    /// the head and every later advance's CAS misses (sync-audit-4 B5). Same
    /// all-or-nothing CAS discipline as consumeHead.
    case consumeHeadRun(expected: [UUID])
    case removeMany([UUID])                 // multi-select delete, rebased per id
    case append([TrackRef])                 // bulk enqueue at the tail
    case injectFront(refs: [TrackRef], removeIDs: [UUID])
    case replaceAll([TrackRef])             // LWW for bulk local edits
}

/// A local queue mutation described as INTENT rather than as a resulting array.
///
/// Every iOS queue change used to reach the cloud the same way: mutate
/// `player.queue`, wait 300 ms, publish the whole array as `replaceAll`. That
/// is Last-Writer-Wins, so a desktop insert landing inside the debounce window
/// was silently erased — while desktop had used rebasable intent ops all along
/// (sync-audit-4 M11). AudioPlayerManager reports these through
/// `onQueueIntent`; PlaybackSyncEngine turns them into QueueOps.
///
/// Anything not covered here still falls back to the debounced `replaceAll`,
/// which stays correct — it is genuinely the right op for a bulk overwrite.
enum QueueIntent {
    case append([Track])                        // addToQueue / queuePlaylist
    case injectFront([Track], removing: [UUID]) // injectAtFrontOfQueue
    case remove([UUID])                         // swipe-delete / playFromQueue
    case move(UUID, afterID: UUID?)             // drag reorder (nil = to front)
    case clear                                  // Clear All
}

// MARK: - Firestore transaction sugar (async/throwing)

extension Firestore {
    func txn<T>(_ body: @escaping (Transaction) throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { cont in
            runTransaction({ txn, errPtr -> Any? in
                do { return try body(txn) }
                catch {
                    errPtr?.pointee = error as NSError
                    return nil
                }
            }) { result, error in
                if let error { cont.resume(throwing: error) }
                else { cont.resume(returning: result as! T) }
            }
        }
    }
}
