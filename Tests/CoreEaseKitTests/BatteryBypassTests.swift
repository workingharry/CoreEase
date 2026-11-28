import XCTest
@testable import CoreEaseKit

final class BatteryBypassTests: XCTestCase {
    
    private final class TestSMCController: SMCChargingControllerProtocol, @unchecked Sendable {
        var inhibited: Bool = false

        func isChargingInhibited() -> Bool {
            return inhibited
        }

        func setChargingInhibited(_ inhibited: Bool) -> Result<Void, SMCError> {
            self.inhibited = inhibited
            return .success(())
        }
    }

    func testBypassDoesNotTriggerWhenDisabled() {
        let mock = TestSMCController()
        let config = PowerBypassConfig(enabled: false, targetLimitPercent: 80, autoResumeChargeBelow: 75)
        let engine = BatteryBypassEngine(config: config, controller: mock)

        let diag = BatteryDiagnostics(
            cycleCount: 400,
            maxCapacityPercent: 90,
            currentCapacityPercent: 85,
            isExternalConnected: true,
            isCharging: true
        )

        let result = engine.evaluate(diagnostics: diag)
        XCTAssertNil(result)
        XCTAssertFalse(mock.isChargingInhibited())
    }

    func testBypassTriggersWhenTargetLimitReachedOnAC() {
        let mock = TestSMCController()
        let config = PowerBypassConfig(enabled: true, targetLimitPercent: 80, autoResumeChargeBelow: 75)
        let engine = BatteryBypassEngine(config: config, controller: mock)

        let diag = BatteryDiagnostics(
            cycleCount: 402,
            maxCapacityPercent: 85,
            currentCapacityPercent: 80,
            isExternalConnected: true,
            isCharging: true
        )

        let result = engine.evaluate(diagnostics: diag)
        XCTAssertEqual(result, true)
        XCTAssertTrue(mock.isChargingInhibited())
    }

    func testBypassHysteresisResumesChargingWhenDroppedBelowFloor() {
        let mock = TestSMCController()
        mock.inhibited = true
        let config = PowerBypassConfig(enabled: true, targetLimitPercent: 80, autoResumeChargeBelow: 75)
        let engine = BatteryBypassEngine(config: config, controller: mock)

        let diag = BatteryDiagnostics(
            cycleCount: 402,
            maxCapacityPercent: 85,
            currentCapacityPercent: 74,
            isExternalConnected: true,
            isCharging: false
        )

        let result = engine.evaluate(diagnostics: diag)
        XCTAssertEqual(result, false)
        XCTAssertFalse(mock.isChargingInhibited())
    }

    func testBypassRestoresNormalChargingWhenACDisconnected() {
        let mock = TestSMCController()
        mock.inhibited = true
        let config = PowerBypassConfig(enabled: true, targetLimitPercent: 80, autoResumeChargeBelow: 75)
        let engine = BatteryBypassEngine(config: config, controller: mock)

        let diag = BatteryDiagnostics(
            cycleCount: 402,
            maxCapacityPercent: 85,
            currentCapacityPercent: 80,
            isExternalConnected: false,
            isCharging: false
        )

        let result = engine.evaluate(diagnostics: diag)
        XCTAssertEqual(result, false)
        XCTAssertFalse(mock.isChargingInhibited())
    }

    func testLiveDiagnosticsReadCompletesSafely() {
        let diag = BatteryBypassEngine.readLiveDiagnostics()
        XCTAssertGreaterThanOrEqual(diag.cycleCount, 0)
        XCTAssertGreaterThanOrEqual(diag.maxCapacityPercent, 0)
        XCTAssertGreaterThanOrEqual(diag.currentCapacityPercent, 0)
    }

    func testSMCFallbackStrategiesAreDefined() {
        let strategies = AppleSiliconSMCController.fallbackStrategies
        XCTAssertFalse(strategies.isEmpty)
        XCTAssertTrue(strategies.contains(where: { strategy in
            strategy.contains(where: { $0.key == "CHTE" })
        }))
        XCTAssertTrue(strategies.contains(where: { strategy in
            strategy.contains(where: { $0.key == "CH0B" })
        }))
    }

    func testGenerateHelperInstallScript() {
        let script = AppleSiliconSMCController.shared.generateHelperInstallScript()
        XCTAssertTrue(script.contains("/usr/local/bin/coreease-helper"))
        XCTAssertTrue(script.contains("sudoers.d"))
        XCTAssertTrue(script.contains("CHTE"))
        XCTAssertTrue(script.contains("export PATH="))
        XCTAssertTrue(script.contains("visudo -c"))

        // Security regressions to guard against:
        // 1. The outer (root-elevated) installer must never search a
        //    user-writable package-manager directory before system paths.
        XCTAssertFalse(script.contains("export PATH=\"/opt/homebrew/bin"))
        // 2. The NOPASSWD sudoers grant must be scoped to the exact two
        //    sub-commands CoreEase issues, not the whole binary with any args.
        XCTAssertTrue(script.contains("coreease-helper on, /usr/local/bin/coreease-helper off"))
        // 3. No predictable /tmp filename should ever be written to directly.
        XCTAssertFalse(script.contains("> /tmp/coreease-helper.sh"))
    }

    func testIsHelperInstalledDoesNotCrash() {
        _ = AppleSiliconSMCController.shared.isHelperInstalled()
    }
}
