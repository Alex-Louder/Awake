import Foundation
import Combine
import SwiftUI

@MainActor
final class AppViewModel: ObservableObject {
    @Published var isKeepAwakeEnabled: Bool = false
    @Published var isMuteOnLidCloseEnabled: Bool = true
    @Published var isRemoteDisplayEnabled: Bool = false
    
    @Published var isLidClosed: Bool = false
    @Published var isSystemSleepDisabled: Bool = false
    @Published var isOnBattery: Bool = false
    @Published var batteryLevel: Int? = nil
    @Published var isCharging: Bool = false
    @Published var isBusy: Bool = false
    @Published var errorMessage: String? = nil
    
    private let lidDetector = LidDetector()
    private let powerSourceMonitor = PowerSourceMonitor()
    private let powerManager = PowerManager.shared
    private let audioManager = AudioManager.shared
    private let brightnessController = BrightnessController.shared
    
    private let kKeepAwakePrefKey = "awake.keepawake.enabled"
    private let kMutePrefKey = "awake.mute.enabled"
    private let kRemoteDisplayPrefKey = "awake.remoteDisplay.enabled"
    
    static let lowBatteryThreshold: Int = 20
    
    /// Pure helper for low-battery auto-disable safety guard (directly unit-testable).
    static func shouldAutoDisableForBattery(
        isKeepAwakeEnabled: Bool,
        snapshot: PowerSourceSnapshot,
        threshold: Int = lowBatteryThreshold
    ) -> Bool {
        guard isKeepAwakeEnabled, snapshot.isOnBattery, !snapshot.isCharging, let level = snapshot.batteryLevel else {
            return false
        }
        return level <= threshold
    }
    
    init() {
        // Load preferences
        let savedKeepAwake = UserDefaults.standard.bool(forKey: kKeepAwakePrefKey)
        let savedMute = UserDefaults.standard.object(forKey: kMutePrefKey) == nil ? true : UserDefaults.standard.bool(forKey: kMutePrefKey)
        let savedRemoteDisplay = UserDefaults.standard.bool(forKey: kRemoteDisplayPrefKey)
        
        self.isMuteOnLidCloseEnabled = savedMute
        self.isRemoteDisplayEnabled = savedRemoteDisplay
        powerManager.setRemoteDisplayEnabled(savedRemoteDisplay)
        
        // Initial battery snapshot
        let initialPower = powerSourceMonitor.snapshot
        applyPowerSnapshot(initialPower)
        
        // Sync system state
        let currentSystemState = powerManager.readSleepDisabledStatus()
        self.isSystemSleepDisabled = currentSystemState
        
        // Respect user's explicit preference as source of truth
        if savedKeepAwake {
            self.isKeepAwakeEnabled = true
            powerManager.acquirePowerAssertions()
            if !currentSystemState {
                Task {
                    try? await powerManager.setSystemSleepDisabled(true)
                }
            }
        } else {
            self.isKeepAwakeEnabled = false
            powerManager.releasePowerAssertions()
            // Clean up any orphaned pmset state left by crashes or reboots
            if currentSystemState {
                Task {
                    try? await powerManager.setSystemSleepDisabled(false)
                }
            }
        }
        
        self.isLidClosed = lidDetector.isLidClosed
        
        // If Awake! launches while the lid is already closed, dim the internal panel
        // and preserve audio assertion when Shh! is disabled.
        if self.isKeepAwakeEnabled && self.isLidClosed {
            brightnessController.dimForLidClose()
            if !self.isMuteOnLidCloseEnabled {
                audioManager.handleLidClosedWithoutMute()
            }
        }
        
        // Listen to physical lid changes (event-driven IOKit)
        lidDetector.onLidStateChanged = { [weak self] closed in
            Task { @MainActor [weak self] in
                self?.handleLidChange(isClosed: closed)
            }
        }
        
        // Listen to AC/battery changes (event-driven IOKit.ps)
        powerSourceMonitor.onSnapshotChanged = { [weak self] snapshot in
            Task { @MainActor [weak self] in
                self?.handlePowerSourceChange(snapshot)
            }
        }
        
        // Enforce low-battery guard immediately on startup if needed
        handlePowerSourceChange(initialPower)
    }
    
    // MARK: - User Actions
    
    func toggleKeepAwake() {
        guard !isBusy else { return }
        let targetState = !isKeepAwakeEnabled
        isBusy = true
        errorMessage = nil
        
        Task {
            do {
                try await powerManager.setSystemSleepDisabled(targetState)
                await MainActor.run {
                    self.isKeepAwakeEnabled = targetState
                    self.isSystemSleepDisabled = targetState
                    self.isBusy = false
                    UserDefaults.standard.set(targetState, forKey: self.kKeepAwakePrefKey)
                    
                    if targetState {
                        if self.isLidClosed {
                            self.brightnessController.dimForLidClose()
                            if !self.isMuteOnLidCloseEnabled {
                                self.audioManager.handleLidClosedWithoutMute()
                            }
                        }
                    } else {
                        self.audioManager.releaseAudioAssertion()
                        if !self.isLidClosed {
                            self.brightnessController.restoreForLidOpen()
                        }
                    }
                }
            } catch {
                await MainActor.run {
                    self.isBusy = false
                    let actualState = self.powerManager.readSleepDisabledStatus()
                    self.isKeepAwakeEnabled = actualState
                    self.isSystemSleepDisabled = actualState
                    if actualState {
                        self.powerManager.acquirePowerAssertions()
                    } else {
                        self.powerManager.releasePowerAssertions()
                    }
                    if case PowerError.authorizationCancelled = error {
                        // User cancelled prompt; no error banner needed
                    } else {
                        self.errorMessage = error.localizedDescription
                    }
                }
            }
        }
    }
    
    func toggleMuteOnLidClose() {
        guard !isBusy else { return }
        isMuteOnLidCloseEnabled.toggle()
        UserDefaults.standard.set(isMuteOnLidCloseEnabled, forKey: kMutePrefKey)
        if isMuteOnLidCloseEnabled {
            audioManager.releaseAudioAssertion()
        } else {
            audioManager.ensureUnmuted()
            if isKeepAwakeEnabled && isLidClosed {
                audioManager.handleLidClosedWithoutMute()
            }
        }
    }
    
    func toggleRemoteDisplay() {
        guard !isBusy else { return }
        isRemoteDisplayEnabled.toggle()
        UserDefaults.standard.set(isRemoteDisplayEnabled, forKey: kRemoteDisplayPrefKey)
        powerManager.setRemoteDisplayEnabled(isRemoteDisplayEnabled)
    }
    
    func refreshSystemState() {
        guard !isBusy else { return }
        
        lidDetector.checkState()
        self.isLidClosed = lidDetector.isLidClosed
        
        powerSourceMonitor.refresh()
        
        Task {
            let currentSystemState = await powerManager.readSleepDisabledStatusAsync()
            await MainActor.run {
                guard !self.isBusy else { return }
                self.isSystemSleepDisabled = currentSystemState
                
                // Re-synchronize isKeepAwakeEnabled AND power assertions with system state if changed externally
                if self.isKeepAwakeEnabled != currentSystemState {
                    self.isKeepAwakeEnabled = currentSystemState
                    UserDefaults.standard.set(currentSystemState, forKey: self.kKeepAwakePrefKey)
                    if currentSystemState {
                        self.powerManager.acquirePowerAssertions()
                        if self.isLidClosed {
                            self.brightnessController.dimForLidClose()
                        }
                    } else {
                        self.powerManager.releasePowerAssertions()
                        self.audioManager.releaseAudioAssertion()
                        if !self.isLidClosed {
                            self.brightnessController.restoreForLidOpen()
                        }
                    }
                }
            }
        }
    }
    
    // MARK: - State Handling
    
    private func applyPowerSnapshot(_ snapshot: PowerSourceSnapshot) {
        self.isOnBattery = snapshot.isOnBattery
        self.batteryLevel = snapshot.batteryLevel
        self.isCharging = snapshot.isCharging
    }
    
    private func handlePowerSourceChange(_ snapshot: PowerSourceSnapshot) {
        applyPowerSnapshot(snapshot)
        
        if Self.shouldAutoDisableForBattery(isKeepAwakeEnabled: isKeepAwakeEnabled, snapshot: snapshot) {
            disableForLowBattery()
        }
    }
    
    private func disableForLowBattery() {
        guard !isBusy, isKeepAwakeEnabled else { return }
        isBusy = true
        
        Task {
            try? await powerManager.setSystemSleepDisabled(false)
            await MainActor.run {
                self.isKeepAwakeEnabled = false
                self.isSystemSleepDisabled = self.powerManager.readSleepDisabledStatus()
                self.isBusy = false
                self.powerManager.releasePowerAssertions()
                self.audioManager.releaseAudioAssertion()
                UserDefaults.standard.set(false, forKey: self.kKeepAwakePrefKey)
                self.errorMessage = LocalizationManager.shared.lowBatteryAutoOffMessage
            }
        }
    }
    
    private func handleLidChange(isClosed: Bool) {
        self.isLidClosed = isClosed
        
        if isClosed {
            // Lid closed
            guard isKeepAwakeEnabled else {
                // If Awake! is disabled, NEVER prevent sleep, dim screen, or hold assertions!
                audioManager.releaseAudioAssertion()
                return
            }
            
            // Dim physical screen backlight without killing WindowServer framebuffer
            brightnessController.dimForLidClose()
            
            if isMuteOnLidCloseEnabled {
                // Pause media and redirect external DACs to muted speaker
                audioManager.handleLidClosed()
            } else {
                // User explicitly unchecked Shh!: Keep AirPods/audio active without muting
                audioManager.handleLidClosedWithoutMute()
            }
        } else {
            // Lid opened: Always restore display brightness and release any audio assertions
            brightnessController.restoreForLidOpen()
            audioManager.handleLidOpened()
        }
    }
}
