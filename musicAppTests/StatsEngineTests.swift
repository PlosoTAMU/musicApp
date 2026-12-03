import XCTest
@testable import Pulsor

/// Twin of desktop/tests/statsEngine.test.ts: the same sample must give the
/// same PeriodStats JSON as the TS engine (stats-expected.json).
final class StatsEngineTests: XCTestCase {
    private static let fixtures = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().appendingPathComponent("Fixtures")

    private func json(_ name: String) throws -> [String: Any] {
        try JSONSerialization.jsonObject(with: Data(contentsOf: Self.fixtures.appendingPathComponent(name))) as! [String: Any]
    }

    static func songs(_ sample: [String: Any]) -> [String: SongInfo] {
        var out: [String: SongInfo] = [:]
        for (k, v) in sample["songs"] as! [String: [String: Any]] {
            out[k] = SongInfo(title: v["title"] as? String ?? "", artists: v["artists"] as? [String] ?? [],
                              version: v["version"] as? String)
        }
        return out
    }

    func testSampleMatchesDesktop() throws {
        let sample = try json("plays-sample.json")
        let expected = try json("stats-expected.json")
        let zone = sample["zone"] as! String
        let listens = StatsEngine.mergeListens(StatsEngine.segments(fromDocs: sample["docs"] as! [[String: Any]]))
        XCTAssertEqual(listens.count, expected["listens"] as? Int)
        let songs = Self.songs(sample)
        let want = expected["periods"] as! [String: Any]
        for p in sample["periods"] as! [[String: Int]] {
            let per = p["m"].map { StatsEngine.monthPeriod(p["y"]!, $0, zone) } ?? StatsEngine.yearPeriod(p["y"]!, zone)
            let st = StatsEngine.compute(listens: listens, period: per, songs: songs,
                                         merges: sample["merges"] as? [String: String] ?? [:])
            let got = st.json as NSDictionary
            let exp = want[per.label] as! NSDictionary
            for key in exp.allKeys as! [String] where !(got[key].map { ($0 as AnyObject).isEqual(exp[key]) } ?? false) {
                XCTFail("\(per.label).\(key): swift \(String(describing: got[key])) ts \(String(describing: exp[key]))")
            }
            XCTAssertEqual(got, exp, per.label)
        }
    }

    func testCalendar() {
        XCTAssertEqual(StatsEngine.zoneMidnight(2026, 11, 1, "America/Chicago"), 1793509200000)  // 05:00Z
        XCTAssertEqual(StatsEngine.zoneMidnight(2026, 12, 1, "America/Chicago"), 1796104800000)  // 06:00Z
        XCTAssertEqual(StatsEngine.zoneMidnight(2026, 13, 1, "UTC"), 1798761600000)
        let p = StatsEngine.localParts(1793507400000, "America/Chicago")  // 2026-11-01 04:30Z
        XCTAssertEqual(p, LocalParts(y: 2026, m: 10, d: 31, h: 23, wd: 6))
        XCTAssertEqual(StatsEngine.previousPeriod(StatsEngine.monthPeriod(2027, 1, "UTC")).label, "2026-12")
        XCTAssertEqual(StatsEngine.monthsToLoad(StatsEngine.monthPeriod(2026, 11, "America/Chicago")),
                       ["2026-10", "2026-11", "2026-12"])
    }

    func testFallbackMerge() {
        func seg(_ lid: String, _ did: String, _ dev: String, _ t: Int, _ wall: Int, _ end: EndReason) -> PlaySegment {
            PlaySegment(lid: lid, dev: dev, did: did, seq: 0, k: "a", t: t, tq: 1, tz: "UTC", z: 0,
                        wall: wall, media: wall, dur: 200000, end: end, ctx: .single, fx: [])
        }
        let ls = StatsEngine.mergeListens([seg("A", "d1", "ios", 0, 20000, .handoff),
                                           seg("B", "d2", "desktop", 24000, 15000, .next)])
        XCTAssertEqual(ls.count, 1)
        XCTAssertEqual(ls[0].wall, 35000)
        XCTAssertEqual(ls[0].end, .next)
        XCTAssertTrue(ls[0].isPlay)
        XCTAssertEqual(StatsEngine.mergeListens([seg("A", "d1", "ios", 0, 1000, .done),
                                                 seg("B", "d2", "ios", 2000, 1000, .done)]).count, 2)
    }
}
