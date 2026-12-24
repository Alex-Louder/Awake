import Foundation
import Combine
import SwiftUI

@MainActor
final class AppViewModel: ObservableObject {
    @Published var isKeepAwakeEnabled: Bool = false
    @Published var isMuteOnLidCloseEnabled: Bool = true
    
    @Published var isLidClosed: Bool = false
    @Published var isSystemSleepDisabled: Bool = false
    @Published var isBusy: Bool = false
    @Published var errorMessage: String? = nil
    
    private let lidDetector = LidDetector()
    private let powerManager = PowerManager.shared
    private let audioManager = AudioManager.shared
    private let brightnessController = BrightnessController.shared
    
    private let kKeepAwakePrefKey = "awake.keepawake.enabled"
    private let kMutePrefKey = "awake.mute.enabled"
    
    init() {
        // Load preferences
        let savedKeepAwake = UserDefaults.standard.bool(forKey: kKeepAwakePrefKey)
        let savedMute = UserDefaults.standard.object(forKey: kMutePrefKey) == nil ? true : UserDefaults.standard.bool(forKey: kMutePrefKey)
        
        self.isMuteOnLidCloseEnabled = savedMute
        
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
        
        lidDetector.setHighFrequencyMonitoring(self.isKeepAwakeEnabled)
        self.isLidClosed = lidDetector.isLidClosed
        
        // If Awake! launches while the lid is already closed, dim the internal panel immediately
        if self.isKeepAwakeEnabled && self.isLidClosed {
            brightnessController.dimForLidClose()
        }
        
        // Listen to physical lid changes
        lidDetector.onLidStateChanged = { [weak self] closed in
            Task { @MainActor [weak self] in
                self?.handleLidChange(isClosed: closed)
            }
        }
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
                    self.lidDetector.setHighFrequencyMonitoring(targetState)
                    
                    if targetState {
                        if self.isLidClosed {
                            self.brightnessController.dimForLidClose()
                        }
                    } else {
                        // Ensure any audio assertion is released and display brightness restored immediately
                        self.audioManager.releaseAudioAssertion()
                        self.brightnessController.restoreForLidOpen()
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
        }
    }
    
    func refreshSystemState() {
        let currentSystemState = powerManager.readSleepDisabledStatus()
        self.isSystemSleepDisabled = currentSystemState
        
        // Re-synchronize isKeepAwakeEnabled AND power assertions with system state if changed externally
        if self.isKeepAwakeEnabled != currentSystemState {
            self.isKeepAwakeEnabled = currentSystemState
            UserDefaults.standard.set(currentSystemState, forKey: self.kKeepAwakePrefKey)
            if currentSystemState {
                powerManager.acquirePowerAssertions()
            } else {
                powerManager.releasePowerAssertions()
                audioManager.releaseAudioAssertion()
                brightnessController.restoreForLidOpen()
            }
        }
        
        lidDetector.checkState()
        self.isLidClosed = lidDetector.isLidClosed
    }
    
    // MARK: - State Handling
    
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
