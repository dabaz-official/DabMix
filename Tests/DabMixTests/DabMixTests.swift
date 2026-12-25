import XCTest
@testable import DabMix

final class DabMixTests: XCTestCase {
    func testPackageScaffold() {
        XCTAssertEqual(DabMix.version, "0.2.0")
    }
}
