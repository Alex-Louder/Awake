import XCTest
@testable import Awake

final class AwakeTests: XCTestCase {
    func testLanguageSwitching() async throws {
        let loc = await LocalizationManager.shared
        await MainActor.run {
            loc.currentLanguage = .spanish
            XCTAssertEqual(loc.awakeSubtitle, "Mantén despierta tu mac")
            XCTAssertEqual(loc.shhSubtitle, "Silenciar al cerrar")
            XCTAssertEqual(loc.remoteTitle, "Remoto")
            XCTAssertEqual(loc.statusActive, "ACTIVO")
            XCTAssertEqual(loc.statusInactive, "INACTIVO")
            XCTAssertTrue(loc.lowBatteryAutoOffMessage.contains("20%"))

            loc.currentLanguage = .english
            XCTAssertEqual(loc.awakeSubtitle, "Keep your Mac awake")
            XCTAssertEqual(loc.shhSubtitle, "Mute on lid close")
            XCTAssertEqual(loc.remoteTitle, "Remote")
            XCTAssertEqual(loc.statusActive, "ACTIVE")
            XCTAssertEqual(loc.statusInactive, "INACTIVE")
            XCTAssertTrue(loc.lowBatteryAutoOffMessage.contains("20%"))
        }
    }

    func testLanguageMetadata() {
        XCTAssertEqual(AppLanguage.spanish.label, "ES")
        XCTAssertEqual(AppLanguage.english.label, "EN")
        XCTAssertEqual(AppLanguage.spanish.fullName, "Español")
        XCTAssertEqual(AppLanguage.english.fullName, "English")
    }

    func testTipTierConfiguration() {
        XCTAssertEqual(TipTier.allCases.count, 3)
        XCTAssertEqual(TipTier.small.amountUSD, 1)
        XCTAssertEqual(TipTier.medium.amountUSD, 3)
        XCTAssertEqual(TipTier.large.amountUSD, 5)
        XCTAssertEqual(TipTier.small.rawValue, "com.playlouder.Awake.tip.1")
        XCTAssertEqual(TipTier.medium.rawValue, "com.playlouder.Awake.tip.3")
        XCTAssertEqual(TipTier.large.rawValue, "com.playlouder.Awake.tip.5")
    }

    func testPowerAssertionsLifecycle() {
        let pm = PowerManager.shared
        pm.releasePowerAssertions()
        pm.setRemoteDisplayEnabled(false)
        XCTAssertEqual(pm.activeAssertionCount, 0)
        XCTAssertFalse(pm.hasRemoteDisplayAssertions)

        // Base eco mode: exactly 2 assertions (PreventSystemSleep + PreventUserIdleSystemSleep)
        pm.acquirePowerAssertions()
        XCTAssertEqual(pm.activeAssertionCount, 2)
        XCTAssertFalse(pm.hasRemoteDisplayAssertions)

        // Enable Remote Display while active: adds PreventUserIdleDisplaySleep + NetworkClientActive
        pm.setRemoteDisplayEnabled(true)
        XCTAssertEqual(pm.activeAssertionCount, 4)
        XCTAssertTrue(pm.hasRemoteDisplayAssertions)

        // Disable Remote Display while active: drops back to 2 eco assertions
        pm.setRemoteDisplayEnabled(false)
        XCTAssertEqual(pm.activeAssertionCount, 2)
        XCTAssertFalse(pm.hasRemoteDisplayAssertions)

        // Release everything cleanly
        pm.releasePowerAssertions()
        XCTAssertEqual(pm.activeAssertionCount, 0)
        XCTAssertFalse(pm.hasRemoteDisplayAssertions)
    }

    func testRemoteDisplayIgnoredWhenInactive() {
        let pm = PowerManager.shared
        pm.releasePowerAssertions()
        pm.setRemoteDisplayEnabled(true)
        XCTAssertEqual(pm.activeAssertionCount, 0)
        XCTAssertFalse(pm.hasRemoteDisplayAssertions)

        // Clean up preference
        pm.setRemoteDisplayEnabled(false)
    }

    func testSleepDisabledParser() {
        let enabledOutput = """
        System-wide power settings:
         SleepDisabled\t\t1
        Currently in use:
         sleep                1
        """
        let disabledOutput = """
        System-wide power settings:
         SleepDisabled\t\t0
        Currently in use:
         sleep                1
        """
        let missingOutput = """
        System-wide power settings:
         DestroyFVKeyOnStandby 1
        """
        let trickyLine = " SleepDisabled   0  # note 1"

        XCTAssertTrue(PowerManager.parseSleepDisabled(from: enabledOutput))
        XCTAssertFalse(PowerManager.parseSleepDisabled(from: disabledOutput))
        XCTAssertFalse(PowerManager.parseSleepDisabled(from: missingOutput))
        XCTAssertFalse(PowerManager.parseSleepDisabled(from: trickyLine))
    }

    func testLowBatteryGuardCondition() async {
        await MainActor.run {
            let ac = PowerSourceSnapshot(isOnBattery: false, batteryLevel: 10, isCharging: false)
            let charging = PowerSourceSnapshot(isOnBattery: true, batteryLevel: 10, isCharging: true)
            let healthyBatt = PowerSourceSnapshot(isOnBattery: true, batteryLevel: 55, isCharging: false)
            let exactThreshold = PowerSourceSnapshot(isOnBattery: true, batteryLevel: 20, isCharging: false)
            let lowBatt = PowerSourceSnapshot(isOnBattery: true, batteryLevel: 12, isCharging: false)
            let unknownBatt = PowerSourceSnapshot(isOnBattery: true, batteryLevel: nil, isCharging: false)

            XCTAssertFalse(AppViewModel.shouldAutoDisableForBattery(isKeepAwakeEnabled: true, snapshot: ac))
            XCTAssertFalse(AppViewModel.shouldAutoDisableForBattery(isKeepAwakeEnabled: true, snapshot: charging))
            XCTAssertFalse(AppViewModel.shouldAutoDisableForBattery(isKeepAwakeEnabled: true, snapshot: healthyBatt))
            XCTAssertTrue(AppViewModel.shouldAutoDisableForBattery(isKeepAwakeEnabled: true, snapshot: exactThreshold))
            XCTAssertTrue(AppViewModel.shouldAutoDisableForBattery(isKeepAwakeEnabled: true, snapshot: lowBatt))
            XCTAssertFalse(AppViewModel.shouldAutoDisableForBattery(isKeepAwakeEnabled: true, snapshot: unknownBatt))
            XCTAssertFalse(AppViewModel.shouldAutoDisableForBattery(isKeepAwakeEnabled: false, snapshot: lowBatt))
        }
    }

    func testSensorsReadSafely() async {
        await MainActor.run {
            _ = LidDetector.readCurrentLidState()
            let snapshot = PowerSourceMonitor.readCurrentSnapshot()
            if let level = snapshot.batteryLevel {
                XCTAssertGreaterThanOrEqual(level, 0)
                XCTAssertLessThanOrEqual(level, 100)
            }
        }
    }

    func testBrightnessController() {
        let bc = BrightnessController.shared
        let id = bc.getBuiltInDisplayID()
        XCTAssertNotNil(id)
    }

    func testAudioManagerSafeRouting() {
        let am = AudioManager.shared
        let defDevice = am.getDefaultOutputDevice()
        XCTAssertNotEqual(defDevice, 0)
        am.ensureUnmuted()
    }
}
