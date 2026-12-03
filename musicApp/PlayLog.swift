import Foundation

// Listening history — the pure core. Twin of desktop/src/playLog.ts; both
// replay musicAppTests/Fixtures/playlog-scripts.json and must produce the
// journal ops in playlog-expected.json (spec §2). No I/O: clock, ids, zone
// and the journal writer are injected.

enum EndReason: String, Codable { case done, next, prev, stop, handoff, pause, crash }
enum PlayCtx: String, Codable { case pl, queue, single }

/// Effect setting in stored units: speed ×1000, pitch cents, bass dB ×10, reverb %.
struct FxSetting: Codable, Equatable {
    var s: Int, p: Int, b: Int, r: Int
}

struct FxBucket: Codable, Equatable {
    var s: Int, p: Int, b: Int, r: Int
    var ms: Double
    var setting: FxSetting { FxSetting(s: s, p: p, b: b, r: r) }
}

struct PlaySegment: Codable, Equatable {
    var v = 1
    var lid: String
    var dev: String
    var did: String
    var seq: Int
    var k: String
    var t: Int
    var tq: Int
    var tz: String
    var z: Int
    var wall: Int
    var media: Int
    var dur: Int
    var end: EndReason?
    var ctx: PlayCtx
    var fx: [RoundedBucket]

    struct RoundedBucket: Codable, Equatable { var s: Int, p: Int, b: Int, r: Int, ms: Int }

    var id: String { "\(lid)_\(did)_\(seq)" }
}

enum JournalOp: Equatable {
    case cp(PlaySegment), close(PlaySegment), sent(String)

    var json: [String: Any] {
        switch self {
        case .cp(let s): return ["op": "cp", "seg": PlayLog.dict(s)]
        case .close(let s): return ["op": "close", "seg": PlayLog.dict(s)]
        case .sent(let id): return ["op": "sent", "id": id]
        }
    }

    var line: String {
        let data = (try? JSONSerialization.data(withJSONObject: json, options: [.sortedKeys])) ?? Data()
        return String(decoding: data, as: UTF8.self)
    }
}

enum PlayLog {
    static let minWall = 1000.0
    static let checkpointMs = 10_000.0
    static let longPauseMs = 30.0 * 60_000
    static let maxFx = 8
    static let playsPerDoc = 2800
    /// Spec §2.5: a month doc rolls over at 700 KB. Docs carry `b`, a running
    /// byte estimate (server increments, so every device sees the total);
    /// a segment is ~330 B, up to ~800 B with 8 effect buckets.
    static let bytesPerDoc = 700_000
    static let reprobeEvery = 50

    /// JavaScript's Math.round (half toward +∞), so the twins agree exactly.
    static func jsRound(_ x: Double) -> Int { Int((x + 0.5).rounded(.down)) }

    /// App effect state → the setting in force (nil = default sound).
    static func fx(speed: Double, pitch: Double, bass: Double, reverb: Double, bypass: Bool) -> FxSetting? {
        if bypass { return nil }
        let f = FxSetting(s: jsRound(speed * 1000), p: jsRound(pitch * 100), b: jsRound(bass * 10), r: jsRound(reverb))
        return f == FxSetting(s: 1000, p: 0, b: 0, r: 0) ? nil : f
    }

    static func near(_ a: FxSetting, _ b: FxSetting) -> Bool {
        abs(a.s - b.s) <= 10 && abs(a.p - b.p) <= 10 && abs(a.b - b.b) <= 5 && abs(a.r - b.r) <= 2
    }

    /// First bucket within jitter, else a new one; past maxFx the two
    /// smallest merge into the larger of the two.
    static func addFx(_ list: inout [FxBucket], _ f: FxSetting, _ ms: Double) {
        guard ms > 0 else { return }
        if let i = list.firstIndex(where: { near($0.setting, f) }) { list[i].ms += ms; return }
        list.append(FxBucket(s: f.s, p: f.p, b: f.b, r: f.r, ms: ms))
        guard list.count > maxFx else { return }
        var a = 0, b = 1
        if list[b].ms < list[a].ms { swap(&a, &b) }
        for i in 2..<list.count {
            if list[i].ms < list[a].ms { b = a; a = i }
            else if list[i].ms < list[b].ms { b = i }
        }
        list[b].ms += list[a].ms
        list.remove(at: a)
    }

    static func dict(_ s: PlaySegment) -> [String: Any] {
        guard let data = try? JSONEncoder().encode(s),
              let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
        return o
    }

    static func segment(_ any: Any?) -> PlaySegment? {
        guard let o = any, JSONSerialization.isValidJSONObject(o),
              let data = try? JSONSerialization.data(withJSONObject: o) else { return nil }
        return try? JSONDecoder().decode(PlaySegment.self, from: data)
    }

    /// Launch: read the journal back. A checkpoint with no close becomes a
    /// `crash` segment; returns every closed, unsent segment and the
    /// compacted journal (one close line each).
    static func replay(_ lines: [String]) -> (pending: [PlaySegment], lines: [String]) {
        var cp: [String: PlaySegment] = [:], closed: [String: PlaySegment] = [:]
        var cpOrder: [String] = [], closedOrder: [String] = []
        var sent = Set<String>()
        for line in lines where !line.trimmingCharacters(in: .whitespaces).isEmpty {
            guard let o = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any],
                  let op = o["op"] as? String else { continue }   // torn last line after a crash
            switch op {
            case "sent": if let id = o["id"] as? String { sent.insert(id) }
            case "cp": if let s = segment(o["seg"]) { if cp[s.id] == nil { cpOrder.append(s.id) }; cp[s.id] = s }
            case "close": if let s = segment(o["seg"]) { if closed[s.id] == nil { closedOrder.append(s.id) }; closed[s.id] = s }
            default: break
            }
        }
        var pending: [PlaySegment] = []
        // Closed first in first-close order, then crashes in first-checkpoint
        // order — the TS twin's Map insertion order.
        for id in closedOrder where !sent.contains(id) { pending.append(closed[id]!) }
        for id in cpOrder where closed[id] == nil {
            guard var s = cp[id], Double(s.wall) >= minWall, !sent.contains(id) else { continue }
            s.end = .crash
            pending.append(s)
        }
        return (pending, pending.map { JournalOp.close($0).line })
    }

    static func monthKey(_ t: Int) -> String {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC")!
        let c = cal.dateComponents([.year, .month], from: Date(timeIntervalSince1970: Double(t) / 1000))
        return String(format: "%04d-%02d", c.year ?? 1970, c.month ?? 1)
    }

    static func docId(month: String, part: Int) -> String { part == 0 ? month : "\(month)-\(part + 1)" }
}

/// One segment being recorded. `now` is a monotonic clock in ms.
final class PlaySession {
    struct Head {
        var lid: String, dev: String, did: String, seq: Int, k: String
        var t: Int, tq: Int, tz: String, z: Int, dur: Int, ctx: PlayCtx
    }
    var head: Head
    private(set) var wall = 0.0
    private(set) var media = 0.0
    private(set) var fx: [FxBucket] = []
    private(set) var playing = false
    private(set) var pausedAt: Double?
    private var last: Double
    private var cur: FxSetting?
    private var logFx: Bool

    init(head: Head, now: Double, fx: FxSetting?, logFx: Bool) {
        self.head = head; self.last = now; self.cur = fx; self.logFx = logFx; self.pausedAt = now
    }

    private func advance(_ now: Double) {
        let dt = max(0, now - last)
        last = now
        guard playing, dt > 0 else { return }
        wall += dt
        media += dt * (Double(cur?.s ?? 1000) / 1000)
        if let c = cur, logFx { PlayLog.addFx(&fx, c, dt) }
    }

    func setPlaying(_ p: Bool, _ now: Double) {
        advance(now)
        guard p != playing else { return }
        playing = p
        pausedAt = p ? nil : now
    }

    func setFx(_ f: FxSetting?, _ now: Double) { advance(now); cur = f }

    /// "Log effects" switched mid-listen: applies from now on.
    func setLogFx(_ on: Bool, _ now: Double) { advance(now); logFx = on }

    func snapshot(_ now: Double) -> PlaySegment {
        advance(now)
        return PlaySegment(lid: head.lid, dev: head.dev, did: head.did, seq: head.seq, k: head.k,
                           t: head.t, tq: head.tq, tz: head.tz, z: head.z,
                           wall: PlayLog.jsRound(wall), media: PlayLog.jsRound(media), dur: head.dur,
                           end: nil, ctx: head.ctx,
                           fx: fx.map { .init(s: $0.s, p: $0.p, b: $0.b, r: $0.r, ms: PlayLog.jsRound($0.ms)) })
    }

    func close(_ end: EndReason, _ now: Double) -> PlaySegment {
        var s = snapshot(now); s.end = end; return s
    }
}

struct PlayTrackInfo: Equatable { var k: String; var dur: Int; var ctx: PlayCtx }

/// The per-app logger (spec §2.3 event table). Platform glue forwards player
/// events; everything else happens here.
final class PlayLogger {
    struct Deps {
        var dev: String
        var did: String
        var now: () -> Double                      // monotonic ms
        var utc: () -> (t: Int, tq: Int)           // ServerClock
        var zone: (Int) -> (tz: String, z: Int)
        var newId: () -> String
        var enabled: () -> Bool                    // settings.history
        var fxLog: () -> Bool                      // settings.fxLog
        var write: (JournalOp) -> Void
    }

    private let d: Deps
    private var s: PlaySession?
    /// Start (UTC ms) of the listen being recorded, if any.
    var openStart: Int? { s?.head.t }
    private(set) var track: PlayTrackInfo?
    private var pending: EndReason?
    private var fx: FxSetting?
    private var lastCp = 0
    private var seqs: [String: Int] = [:]

    init(_ deps: Deps) { d = deps }

    /// The listen id the owner publishes in PlaybackState (spec §2.4).
    var lid: String? { s?.head.lid }

    func willChange(_ reason: EndReason) { pending = reason }

    func start(_ track: PlayTrackInfo, adoptLid: String? = nil, playing: Bool = true) {
        closeCurrent(pending ?? .next)
        self.track = track
        open(adoptLid)
        if playing { setPlaying(true) }
    }

    func setPlaying(_ p: Bool) {
        guard let cur = s else { return }
        let now = d.now()
        if p, let pa = cur.pausedAt, cur.wall > 0, now - pa >= PlayLog.longPauseMs {
            closeCurrent(.pause)
            open(nil)
        }
        s?.setPlaying(p, now)
        if !p { checkpoint() }
    }

    /// Settings changed: "Log effects" applies to the listen in progress.
    func fxLogChanged() { s?.setLogFx(d.fxLog(), d.now()) }

    func setFx(_ f: FxSetting?) {
        fx = f
        s?.setFx(f, d.now())
    }

    /// Fills a track length that was unknown at the start.
    func setDur(_ ms: Int) {
        if let cur = s, cur.head.dur == 0, ms > 0 { cur.head.dur = ms }
    }

    /// A song that just finished (pending .done) still ends "done".
    func stop(_ end: EndReason = .stop) {
        closeCurrent(end == .stop ? (pending ?? .stop) : end)
        track = nil
    }

    func loopWrap() {
        guard track != nil else { return }
        closeCurrent(.done)
        open(nil)
        s?.setPlaying(true, d.now())
    }

    func tick() {
        guard let cur = s, cur.playing else { return }
        let seg = cur.snapshot(d.now())
        if Double(seg.wall - lastCp) >= PlayLog.checkpointMs { lastCp = seg.wall; d.write(.cp(seg)) }
    }

    /// The journal was rewritten without the open listen: write its
    /// checkpoint again now (it may stay paused, with no tick to do it).
    func rejournal() {
        guard let cur = s else { return }
        let seg = cur.snapshot(d.now())
        if Double(seg.wall) >= PlayLog.minWall { lastCp = seg.wall; d.write(.cp(seg)) }
    }

    func checkpoint() {
        guard let cur = s else { return }
        let seg = cur.snapshot(d.now())
        if Double(seg.wall) >= PlayLog.minWall, seg.wall != lastCp { lastCp = seg.wall; d.write(.cp(seg)) }
    }

    private func open(_ adopt: String?) {
        pending = nil
        lastCp = 0
        guard let track, d.enabled() else { s = nil; return }
        let lid = adopt ?? d.newId()
        let seq = seqs[lid] ?? 0
        seqs[lid] = seq + 1
        let u = d.utc()
        let zn = d.zone(u.t)
        s = PlaySession(head: .init(lid: lid, dev: d.dev, did: d.did, seq: seq, k: track.k,
                                    t: u.t, tq: u.tq, tz: zn.tz, z: zn.z, dur: track.dur, ctx: track.ctx),
                        now: d.now(), fx: fx, logFx: d.fxLog())
    }

    private func closeCurrent(_ end: EndReason) {
        let cur = s
        s = nil
        pending = nil
        guard let cur else { return }
        let seg = cur.close(end, d.now())
        if Double(seg.wall) >= PlayLog.minWall { d.write(.close(seg)) }
    }
}
