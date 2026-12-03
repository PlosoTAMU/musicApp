import XCTest
@testable import Pulsor

/// Phase 6 helpers: playlist length copy and row durations.
final class UICleanupTests: XCTestCase {
    func testPlaylistLength() {
        XCTAssertEqual(PlaylistLength.text(0), "0 min")
        XCTAssertEqual(PlaylistLength.text(42), "Under a minute")
        XCTAssertEqual(PlaylistLength.text(42 * 60 + 59), "42 min")
        XCTAssertEqual(PlaylistLength.text(78 * 60), "1 hr 18 min")
        XCTAssertEqual(PlaylistLength.text(120 * 60), "2 hr 0 min")
        XCTAssertEqual(PlaylistLength.summary(songs: 1, seconds: 200), "1 song, 3 min")
        XCTAssertEqual(PlaylistLength.summary(songs: 12, seconds: 4700), "12 songs, 1 hr 18 min")
    }

    @MainActor
    func testDurationFormat() {
        XCTAssertEqual(DurationCache.format(0), "0:00")
        XCTAssertEqual(DurationCache.format(187.4), "3:07")
        XCTAssertEqual(DurationCache.format(3727), "1:02:07")
    }

    /// New UI copy has no em dashes or middle dots (spec §6 "Copy").
    func testNoDashesInNewCopy() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("musicApp")
        for f in ["StatsView.swift", "Rewind.swift", "StatsStore.swift"] {
            let src = try String(contentsOf: root.appendingPathComponent(f), encoding: .utf8)
            for (i, line) in src.split(separator: "\n", omittingEmptySubsequences: false).enumerated()
            where !line.trimmingCharacters(in: .whitespaces).hasPrefix("//") {
                // Only string literals matter: look between quotes.
                let parts = line.split(separator: "\"", omittingEmptySubsequences: false)
                for (j, p) in parts.enumerated() where j % 2 == 1 {
                    XCTAssertFalse(p.contains("—") || p.contains("·"), "\(f):\(i + 1): \(p)")
                }
            }
        }
    }
}
