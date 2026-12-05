import XCTest
@testable import VTPlayer

final class VTPlayerDiagnosticRunModeTests: XCTestCase {
    func testDiagnosticArgumentSelectsTwoTimesEnhancements() {
        let override = VTPlayerDiagnosticRunMode.enhancementOverride(
            arguments: ["VTPlayer", VTPlayerDiagnosticRunMode.enhancementArgument]
        )

        XCTAssertEqual(override?.superResolutionLevel, 2)
        XCTAssertEqual(override?.frameInterpolationLevel, 2)
    }

    func testNormalLaunchKeepsPersistedEnhancementSelection() {
        XCTAssertNil(VTPlayerDiagnosticRunMode.enhancementOverride(arguments: ["VTPlayer"]))
        XCTAssertTrue(VTPlayerDiagnosticRunMode.shouldPersistUserData(arguments: ["VTPlayer"]))
    }

    func testDiagnosticLaunchDoesNotPersistUserData() {
        XCTAssertFalse(
            VTPlayerDiagnosticRunMode.shouldPersistUserData(
                arguments: ["VTPlayer", VTPlayerDiagnosticRunMode.enhancementArgument]
            )
        )
    }

    @MainActor
    func testDiagnosticOverrideAppliesAfterSavedVideoSettingsWithoutRewritingThem() {
        let viewModel = VTPlayerViewModel()
        let url = URL(fileURLWithPath: "/tmp/VTPlayerDiagnostic-\(UUID().uuidString).mov")
        let key = VTPlayerViewModel.videoSettingsKey(for: url)
        defer { UserDefaults.standard.removeObject(forKey: key) }

        UserDefaults.standard.set([
            "superResolutionLevel": 1.5,
            "frameInterpolationLevel": 0,
            "qualitySuperResolutionScaleFactor": 4
        ], forKey: key)

        viewModel.loadVideoSettings(
            for: url,
            launchArguments: ["VTPlayer", VTPlayerDiagnosticRunMode.enhancementArgument]
        )

        XCTAssertEqual(viewModel.superResolutionLevel, 2)
        XCTAssertEqual(viewModel.frameInterpolationLevel, 2)
        XCTAssertEqual(viewModel.qualitySuperResolutionScaleFactor, 0)
        let savedSettings = UserDefaults.standard.dictionary(forKey: key)
        XCTAssertEqual((savedSettings?["superResolutionLevel"] as? NSNumber)?.floatValue, 1.5)
        XCTAssertEqual(savedSettings?["frameInterpolationLevel"] as? Int, 0)
        XCTAssertEqual(savedSettings?["qualitySuperResolutionScaleFactor"] as? Int, 4)
    }
}
