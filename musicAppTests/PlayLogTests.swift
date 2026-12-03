import XCTest
@testable import Pulsor

/// Twin of desktop/tests/playLog.test.ts: replays the shared scripts and must
/// produce exactly the journal ops in playlog-expected.json.
final class PlayLogTests: XCTestCase {
    private static let fixtures = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().appendingPathComponent("Fixtures")

    private func json(_ name: String) throws -> Any {
        try JSONSerialization.jsonObject(with: Data(contentsOf: Self.fixtures.appendingPathComponent(name)))
    }

    static func run(_ steps: [[String: Any]]) -> [JournalOp] {
        var ops: [JournalOp] = []
        var now = 0.0, ids = 0, enabled = true, fxLog = true
        let log = PlayLogger(.init(
            dev: "desktop", did: "dev12345",
            now: { now }, utc: { (1767225600000 + Int(now), 1) },
            zone: { _ in ("America/Chicago", -360) },
            newId: { ids += 1; return "L\(ids)" }, enabled: { enabled }, fxLog: { fxLog },
            write: { ops.append($0) }))
        for s in steps {
            now = (s["at"] as? Double) ?? Double(s["at"] as? Int ?? 0)
            switch s["ev"] as? String {
            case "start":
                log.start(PlayTrackInfo(k: s["k"] as! String, dur: s["dur"] as! Int,
                                        ctx: PlayCtx(rawValue: s["ctx"] as! String)!),
                          adoptLid: s["adopt"] as? String, playing: s["playing"] as? Bool ?? true)
            case "play": log.setPlaying(true)
            case "pause": log.setPlaying(false)
            case "fx":
                if let f = s["f"] as? [String: Int] {
                    log.setFx(FxSetting(s: f["s"]!, p: f["p"]!, b: f["b"]!, r: f["r"]!))
                } else { log.setFx(nil) }
            case "will": log.willChange(EndReason(rawValue: s["reason"] as! String)!)
            case "stop": log.stop(EndReason(rawValue: s["end"] as? String ?? "stop")!)
            case "loop": log.loopWrap()
            case "tick": log.tick()
            case "cp": log.checkpoint()
            case "enabled": enabled = s["v"] as! Bool
            case "fxlog": fxLog = s["v"] as! Bool
            default: XCTFail("unknown ev \(s)")
            }
        }
        return ops
    }

    func testScriptsMatchDesktop() throws {
        let scripts = (try json("playlog-scripts.json") as! [String: Any])["scripts"] as! [[String: Any]]
        let expected = try json("playlog-expected.json") as! [String: Any]
        XCTAssertEqual(scripts.count, 10)
        for sc in scripts {
            let name = sc["name"] as! String
            let got = Self.run(sc["steps"] as! [[String: Any]]).map { $0.json as NSDictionary }
            let want = (expected[name] as! [[String: Any]]).map { $0 as NSDictionary }
            XCTAssertEqual(got, want, name)
        }
    }

    func testReplay() throws {
        let scripts = (try json("playlog-scripts.json") as! [String: Any])["scripts"] as! [[String: Any]]
        func ops(_ name: String) -> [JournalOp] {
            Self.run(scripts.first { $0["name"] as? String == name }!["steps"] as! [[String: Any]])
        }
        guard case .cp(var crash) = ops("starts paused, background checkpoint")[0] else { return XCTFail() }
        crash.lid = "C1"
        let lines = ops("short pause stays one listen, checkpoints every 10 s").map(\.line)
            + ops("next after 45 s").map { op -> String in
                guard case .close(var s) = op else { return op.line }
                s.lid = "N" + s.lid; return JournalOp.close(s).line }
            + [JournalOp.cp(crash).line]
        let r0 = PlayLog.replay(lines)
        XCTAssertEqual(r0.pending.count, 4)
        XCTAssertEqual(r0.pending.last?.end, .crash)
        XCTAssertEqual(r0.pending.last?.wall, 3000)
        let r1 = PlayLog.replay(r0.lines + [JournalOp.sent(r0.pending[0].id).line, "{\"op\":\"cl"])
        XCTAssertEqual(r1.pending.count, 3)
        XCTAssertEqual(PlayLog.replay(r1.lines).lines, r1.lines)
    }

    func testHelpers() {
        XCTAssertNil(PlayLog.fx(speed: 1, pitch: 0, bass: 0, reverb: 0, bypass: false))
        XCTAssertNil(PlayLog.fx(speed: 0.8, pitch: -3, bass: 6, reverb: 40, bypass: true))
        XCTAssertEqual(PlayLog.fx(speed: 0.8, pitch: -3, bass: 6, reverb: 40, bypass: false),
                       FxSetting(s: 800, p: -300, b: 60, r: 40))
        XCTAssertEqual(PlayLog.jsRound(-2.5), -2)   // Math.round, not Swift's away-from-zero
        XCTAssertEqual(PlayLog.monthKey(1769903940000), "2026-01")  // 2026-01-31 23:59 UTC
        XCTAssertEqual(PlayLog.docId(month: "2026-03", part: 1), "2026-03-2")
    }
}
