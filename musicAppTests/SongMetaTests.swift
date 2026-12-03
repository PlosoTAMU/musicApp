import XCTest
@testable import Pulsor

/// Title/artist guesser gate — twin of desktop/tests/songMeta.test.ts over the
/// same fixture: 166 real library titles, 145 with a hand-checked answer.
final class SongMetaTests: XCTestCase {

    struct Want: Decodable { let artists: [String]; let title: String; let feat: [String]; let version: String? }
    struct Case: Decodable {
        let raw: String; let id: String; let channel: String?
        let ytArtists: [String]?; let ytTrack: String?; let want: Want?; let lrclib: LrclibCheck?
    }

    static let fixture: [Case] = {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures/song-titles.json")
        let data = try! Data(contentsOf: url)
        return try! JSONDecoder().decode([Case].self, from: data)
    }()

    private func set(_ xs: [String]) -> [String] { xs.map(SongGuesser.key).sorted() }

    private func mismatch(_ g: SongMeta, _ w: Want) -> String? {
        if set(g.artists) != set(w.artists) { return "artists \(g.artists)" }
        if SongGuesser.key(g.title) != SongGuesser.key(w.title) { return "title \(g.title)" }
        if set(g.feat) != set(w.feat) { return "feat \(g.feat)" }
        if SongGuesser.key(g.version ?? "") != SongGuesser.key(w.version ?? "") { return "version \(String(describing: g.version))" }
        return nil
    }

    private func run(lrclib: Bool) -> (right: Int, known: Int, shown: Int, wrong: [String]) {
        let fx = Self.fixture
        func info(_ c: Case) -> RawSongInfo {
            RawSongInfo(ytTitle: c.raw, ytArtists: c.ytArtists, ytTrack: c.ytTrack, channel: c.channel)
        }
        let pass1 = fx.map { SongGuesser.resolve(info($0)) }
        let all = SongGuesser.artistCounts(pass1)
        var right = 0, known = 0, shown = 0
        var wrong: [String] = []
        for (i, c) in fx.enumerated() {
            let mine = SongGuesser.artistCounts([pass1[i]])
            let others = all.mapValues { $0 }.reduce(into: [String: Int]()) { $0[$1.key] = $1.value - (mine[$1.key] ?? 0) }
            let g = SongGuesser.resolve(info(c), knownArtists: others, lrclib: lrclib ? c.lrclib : nil)
            if g.isShown { shown += 1 }
            guard let w = c.want else { continue }
            known += 1
            if let why = mismatch(g, w) {
                if g.isShown { wrong.append("\(c.raw) → \(why) (score \(g.score))") }
            } else { right += 1 }
        }
        return (right, known, shown, wrong)
    }

    func testFixtureLoads() {
        XCTAssertEqual(Self.fixture.count, 166)
        XCTAssertEqual(Self.fixture.filter { $0.want != nil }.count, 145)
    }

    func testOfflineAccuracy() {
        let r = run(lrclib: false)
        print("songMeta offline: \(r.right)/\(r.known) right, \(r.shown)/166 shown, confidently wrong \(r.wrong.count)")
        r.wrong.forEach { print("   offline wrong: \($0)") }
        XCTAssertGreaterThanOrEqual(Double(r.right) / Double(r.known), 0.88)
        XCTAssertLessThanOrEqual(r.wrong.count, 3, r.wrong.joined(separator: "; "))
        // Same numbers as the desktop twin — the two must not drift.
        XCTAssertEqual(r.right, 142); XCTAssertEqual(r.shown, 143)
    }

    func testWithLrclibNeverConfidentlyWrong() {
        let r = run(lrclib: true)
        print("songMeta +LRCLIB: \(r.right)/\(r.known) right, \(r.shown)/166 shown, confidently wrong \(r.wrong.count)")
        XCTAssertEqual(r.right, 145)
        XCTAssertEqual(r.shown, 147)
        XCTAssertEqual(r.wrong, [])
    }

    func testSpotChecks() {
        let p = SongGuesser.parseTitle("MONTAGEM CORAL (SUPER SLOWED + REVERB)  - DJ HOLANDA")
        XCTAssertEqual(p.hadTag, [true, false])
        XCTAssertTrue(SongGuesser.lrclibMatches(trackName: "Don't Stop Me Now", artistName: "Queen", artist: "Queen", title: "Don't Stop Me Now"))
        XCTAssertFalse(SongGuesser.lrclibMatches(trackName: "Bohemian Rhapsody", artistName: "Queen", artist: "Queen", title: "Don't Stop Me Now"))
        XCTAssertEqual(LrclibCheck(ab: 20, ba: 3).order, .ab)
        XCTAssertNil(LrclibCheck(ab: 20, ba: 7).order)
        XCTAssertNil(LrclibCheck(ab: 2, ba: 0).order)
        let y = SongGuesser.resolve(RawSongInfo(ytTitle: "MONTAGEM BAILÃO (Super Slowed)",
            ytArtists: ["Repsaj", "MXZI", "ATLXS", "Mc Jhey", "MC Jhey"],
            ytTrack: "MONTAGEM BAILÃO (Super Slowed)", channel: "repsaj"))
        XCTAssertEqual(y.artists, ["Repsaj", "MXZI", "ATLXS", "Mc Jhey"])
        XCTAssertEqual(y.title, "MONTAGEM BAILÃO")
        XCTAssertEqual(y.version, "Super Slowed")
        XCTAssertEqual(y.src, .ytm)
        XCTAssertEqual(SongGuesser.key("Beyoncé 𝐃𝐲𝐠𝐨"), "beyoncedygo")
    }

    /// Per-case parity dump: CI log lists any case where Swift disagrees with
    /// the TS output recorded in Fixtures/song-titles.ts-output.json.
    func testParityWithDesktop() throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures/song-titles.ts-output.json")
        struct Out: Decodable { let title: String; let artists: [String]; let feat: [String]; let version: String?; let score: Int }
        let ts = try JSONDecoder().decode([Out].self, from: Data(contentsOf: url))
        var diffs: [String] = []
        for (c, t) in zip(Self.fixture, ts) {
            let g = SongGuesser.resolve(RawSongInfo(ytTitle: c.raw, ytArtists: c.ytArtists, ytTrack: c.ytTrack, channel: c.channel))
            if g.title != t.title || g.artists != t.artists || g.feat != t.feat || g.version != t.version || g.score != t.score {
                diffs.append("\(c.raw): swift=\(g.title)|\(g.artists)|\(g.feat)|\(g.version ?? "-")|\(g.score) ts=\(t.title)|\(t.artists)|\(t.feat)|\(t.version ?? "-")|\(t.score)")
            }
        }
        diffs.forEach { print("PARITY \($0)") }
        XCTAssertEqual(diffs.count, 0)
    }
}

extension SongMetaTests {
    func testSpotifyHint() {
        XCTAssertEqual(SongGuesser.resolve(RawSongInfo(ytTitle: "Sonne - Rammstein (Slowed)", titleHint: "Sonne")).artists, ["Rammstein"])
        XCTAssertEqual(SongGuesser.resolve(RawSongInfo(ytTitle: "Adele - Skyfall", titleHint: "Skyfall")).score, 90)
    }

    func testDownloadDisplay() {
        var d = Download(name: "Adele - Skyfall (Lyrics)", url: URL(fileURLWithPath: "/tmp/x.m4a"), videoID: "-q6gUoJgZCM")
        XCTAssertEqual(d.displayTitle, "Adele - Skyfall (Lyrics)")
        XCTAssertNil(d.displayArtist)
        d.songMeta = SongGuesser.resolve(RawSongInfo(ytTitle: "Adele - Skyfall (Lyrics)", channel: "7clouds"))
        XCTAssertEqual(d.displayTitle, "Skyfall")
        XCTAssertEqual(d.displayArtist, "Adele")
        d.songMeta = SongGuesser.resolve(RawSongInfo(ytTitle: "TIKI TIKI (Slowed)", channel: "HyperTunes"))
        XCTAssertEqual(d.displayTitle, "Adele - Skyfall (Lyrics)", "low-confidence guess keeps the YouTube name")
        // Old records decode without the field.
        let old = try! JSONEncoder().encode(Download(name: "a", url: URL(fileURLWithPath: "/tmp/a.m4a")))
        var obj = try! JSONSerialization.jsonObject(with: old) as! [String: Any]
        obj.removeValue(forKey: "songMeta")
        let back = try! JSONDecoder().decode(Download.self, from: JSONSerialization.data(withJSONObject: obj))
        XCTAssertNil(back.songMeta)
        // And round-trip with it.
        let enc = try! JSONEncoder().encode(d)
        XCTAssertEqual(try! JSONDecoder().decode(Download.self, from: enc).songMeta, d.songMeta)
    }
}

extension SongMetaTests {
    /// Twin of the "Wire format + merge rule" block in songMeta.test.ts.
    func testWireAndMerge() {
        let raw = "Clean Bandit - Rockabye (feat. Sean Paul & Anne-Marie) [Official Video]"
        let m = SongGuesser.resolve(RawSongInfo(ytTitle: raw, channel: "Clean Bandit"))
        let w = m.wire
        XCTAssertEqual(w["t"] as? String, "Rockabye")
        XCTAssertEqual(w["a"] as? [String], ["Clean Bandit"])
        XCTAssertEqual(w["f"] as? [String], ["Sean Paul", "Anne-Marie"])
        XCTAssertEqual(w["s"] as? Int, 90)
        XCTAssertEqual(w["src"] as? String, "parse")
        XCTAssertEqual(w["ch"] as? String, "Clean Bandit")
        XCTAssertNil(w["v"])
        let back = SongMeta(wire: w)
        XCTAssertTrue(back?.sameValue(as: m) == true)
        XCTAssertNil(SongMeta(wire: ["t": 1]))
        XCTAssertNil(SongMeta(wire: nil))
        let clamped = SongMeta(wire: ["t": "x", "a": [], "s": 400, "src": "weird"])
        XCTAssertEqual(clamped?.score, 100); XCTAssertEqual(clamped?.src, .parse)
        // Firestore hands numbers back as NSNumber / Int64.
        XCTAssertEqual(SongMeta(wire: ["t": "x", "a": ["y"], "s": NSNumber(value: 85.0), "src": "ytm"])?.score, 85)

        func g(_ src: SongSource, _ score: Int) -> SongMeta {
            SongMeta(title: "t", artists: [], feat: [], version: nil, src: src, score: score)
        }
        XCTAssertEqual(SongMeta.pick(local: g(.user, 100), incoming: g(.parse, 95)), .local)
        XCTAssertEqual(SongMeta.pick(local: g(.parse, 95), incoming: g(.user, 100)), .incoming)
        XCTAssertEqual(SongMeta.pick(local: g(.user, 100), incoming: g(.user, 100)), .incoming)
        XCTAssertEqual(SongMeta.pick(local: g(.parse, 90), incoming: g(.parse, 70)), .local)
        XCTAssertEqual(SongMeta.pick(local: g(.parse, 70), incoming: g(.parse, 90)), .incoming)
        XCTAssertEqual(SongMeta.pick(local: g(.parse, 70), incoming: g(.parse, 70)), .incoming)
        XCTAssertEqual(SongMeta.pick(local: nil, incoming: g(.parse, 1)), .incoming)
        XCTAssertEqual(SongMeta.pick(local: g(.parse, 1), incoming: nil), .local)
    }

    func testTrackMetaParsesSong() {
        let tm = TrackMeta(dict: ["name": "n", "folder": "", "ext": "m4a", "by": "d",
                                  "song": ["t": "Halo", "a": ["Beyoncé"], "src": "parse", "s": 90]])
        XCTAssertEqual(tm?.song?.title, "Halo")
        XCTAssertNil(TrackMeta(dict: ["name": "n", "folder": "", "ext": "m4a", "by": "d"])?.song)
    }
}
