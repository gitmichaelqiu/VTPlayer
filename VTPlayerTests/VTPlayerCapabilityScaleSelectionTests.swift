import XCTest
@testable import VTPlayer

final class VTPlayerCapabilityScaleSelectionTests: XCTestCase {
    func testIndependentProbesSkipScalesAlreadyCheckedByPipelineReadiness() {
        XCTAssertEqual(
            VTPlayerCapabilityScaleSelection.scalesRequiringIndependentProbe(
                from: [0, 1.5, 2.0, 3.0, 4.0]
            ),
            [1.5, 3.0]
        )
    }
}
