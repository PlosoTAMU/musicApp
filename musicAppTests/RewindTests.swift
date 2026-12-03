import XCTest
@testable import Pulsor

/// Rewind card selection (spec §3 minimums), the 7:1 tint, and the snapshot
/// round trip (PeriodStats → JSON → Firestore-like values → PeriodStats).
final class RewindTests: XCTestCase {
    private func stats(_ y: Int, _ m: Int?) throws -> PeriodStats {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures/plays-sample.json")
        let sample = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as! [String: Any]
        let zone = sample["zone"] as! String
        let listens = StatsEngine.mergeListens(StatsEngine.segments(fromDocs: sample["docs"] as! [[String: Any]]))
        let p = m.map { StatsEngine.monthPeriod(y, $0, zone) } ?? StatsEngine.yearPeriod(y, zone)
        return StatsEngine.compute(listens: listens, period: p, songs: StatsEngineTests.songs(sample))
    }

    func testCardsForSample() throws {
        let nov = try stats(2026, 11)
        XCTAssertEqual(RewindDeck.cards(nov, yearly: false, claims: 4),
                       [.intro, .minutes, .topSong, .topArtists, .clock, .sound, .effects, .share])
        let year = try stats(2026, nil)
        XCTAssertEqual(RewindDeck.cards(year, yearly: true, claims: 4),
                       [.intro, .minutes, .topSong, .topArtists, .clock, .sound, .effects, .year, .share])
    }

    func testCardsSkippedBelowMinimum() throws {
        var st = try stats(2026, 11)
        st.eligibility.topSong = false
        st.eligibility.clock = false
        st.sound = nil
        XCTAssertEqual(RewindDeck.cards(st, yearly: false, claims: 0), [.intro, .minutes, .topArtists, .share])
        st.eligibility.topArtists = false
        st.eligibility.sound = true          // flag without a summary: still skipped
        XCTAssertEqual(RewindDeck.cards(st, yearly: false, claims: 2), [.intro, .minutes, .effects, .share])
        st.months = Array(repeating: 0, count: 12)
        XCTAssertFalse(RewindDeck.cards(st, yearly: true, claims: 0).contains(.year), "year card needs a month with data")
    }

    func testTintReachesSevenToOne() {
        let bone = (r: 0.957, g: 0.929, b: 0.918)
        for c in [(1.0, 1.0, 1.0), (0.9, 0.2, 0.2), (0.2, 0.8, 0.9), (0.95, 0.85, 0.1), (0.05, 0.05, 0.05)] {
            let d = RewindDeck.darkenForBone((c.0, c.1, c.2))
            XCTAssertGreaterThanOrEqual(RewindDeck.contrast(d, bone), 7, "\(c)")
        }
        // An already-dark colour is left as it is.
        let dark = RewindDeck.darkenForBone((0.1, 0.02, 0.02))
        XCTAssertEqual(dark.r, 0.1, accuracy: 1e-9)
    }

    func testSnapshotRoundTrip() throws {
        for (y, m) in [(2026, 11 as Int?), (2026, 12), (2026, nil)] {
            let st = try stats(y, m)
            // Through JSON bytes, as Firestore hands numbers back as NSNumber.
            let data = try JSONSerialization.data(withJSONObject: st.json)
            let back = try JSONSerialization.jsonObject(with: data) as! [String: Any]
            let st2 = try XCTUnwrap(PeriodStats(json: back))
            XCTAssertEqual(st2, st, st.period)
            XCTAssertEqual(st2.topSongs.first?.k, st.topSongs.first?.k)
        }
        XCTAssertNil(PeriodStats(json: ["period": "x"]))
    }
}
