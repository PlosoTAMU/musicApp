import XCTest
@testable import Pulsor

/// Proves the hosted test bundle loads the app module. Real suites live
/// beside this file, one per feature.
final class SmokeTests: XCTestCase {
    func testAppModuleLoads() {
        XCTAssertEqual(SyncNames.self == SyncNames.self, true)
    }
}
