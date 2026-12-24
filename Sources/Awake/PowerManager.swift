import Foundation
import IOKit.pwr_mgt

enum PowerError: LocalizedError {
    case authorizationCancelled
    case commandFailed(String)
    
    var errorDescription: String? {
        switch self {
        case .authorizationCancelled:
            return "Se canceló la autorización de administrador."
        case .commandFailed(let msg):
            return msg
        }
    }
}

/// Manages system sleep prevention, pmset disablesleep state,
/// and minimal IOKit power assertions with an optional remote-display profile.
final class PowerManager: @unchecked Sendable {
    static let shared = PowerManager()
    
    private let stateLock = NSLock()
    private let commandQueue = DispatchQueue(label: "com.playlouder.Awake.power", qos: .userInitiated)
    
    private var systemSleepAssertionID: IOPMAssertionID = 0
    private var userIdleAssertionID: IOPMAssertionID = 0
    private var displayIdleAssertionID: IOPMAssertionID = 0
    private var networkClientAssertionID: IOPMAssertionID = 0
    private var isKeepAwakeActive: Bool = false
    private var remoteDisplayEnabled: Bool = false
    
    private init() {}
    
    // MARK: - Diagnostics (for UI & Unit Tests)
    
    var activeAssertionCount: Int {
        stateLock.lock()
        defer { stateLock.unlock() }
        var count = 0
        if systemSleepAssertionID != 0 { count += 1 }
        if userIdleAssertionID != 0 { count += 1 }
        if displayIdleAssertionID != 0 { count += 1 }
        if networkClientAssertionID != 0 { count += 1 }
        return count
    }
    
    var hasRemoteDisplayAssertions: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return displayIdleAssertionID != 0 || networkClientAssertionID != 0
    }
    
    // MARK: - pmset disablesleep control
    
    /// Pure parser for `pmset -g` output, directly unit-testable.
    static func parseSleepDisabled(from output: String) -> Bool {
        for line in output.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.starts(with: "SleepDisabled") {
                let parts = trimmed.split(whereSeparator: { $0.isWhitespace }).map { String($0) }
                if parts.count >= 2 {
                    return parts[1] == "1"
                }
            }
        }
        return false
    }
    
    /// Reads the current system-wide SleepDisabled status from `pmset -g`.
    func readSleepDisabledStatus() -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
        process.arguments = ["-g"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        
        do {
            try process.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            let output = String(decoding: data, as: UTF8.self)
            return Self.parseSleepDisabled(from: output)
        } catch {
            return false
        }
    }
    
    /// Non-blocking wrapper executed on the dedicated serial power queue.
    func readSleepDisabledStatusAsync() async -> Bool {
        await withCheckedContinuation { continuation in
            commandQueue.async {
                continuation.resume(returning: self.readSleepDisabledStatus())
            }
        }
    }
    
    /// Sets the system-wide disablesleep setting on a dedicated serial queue
    /// (never blocking Swift's cooperative thread pool).
    /// Uses passwordless sudoers first, falling back to osascript only if needed.
    func setSystemSleepDisabled(_ disabled: Bool) async throws {
        return try await withCheckedThrowingContinuation { continuation in
            commandQueue.async {
                // 1. Try passwordless sudo first (runs in ~2ms, zero prompts)
                let sudoProcess = Process()
                sudoProcess.executableURL = URL(fileURLWithPath: "/usr/bin/sudo")
                sudoProcess.arguments = ["-n", "/usr/bin/pmset", "-a", "disablesleep", disabled ? "1" : "0"]
                sudoProcess.standardOutput = FileHandle.nullDevice
                sudoProcess.standardError = FileHandle.nullDevice
                
                var sudoSucceeded = false
                do {
                    try sudoProcess.run()
                    sudoProcess.waitUntilExit()
                    sudoSucceeded = (sudoProcess.terminationStatus == 0)
                } catch {
                    sudoSucceeded = false
                }
                
                if sudoSucceeded {
                    if disabled {
                        self.acquirePowerAssertions()
                    } else {
                        self.releasePowerAssertions()
                    }
                    continuation.resume()
                    return
                }
                
                // 2. Fallback to osascript only if sudoers entry is not available.
                // Assertions are only modified after the user approves the prompt.
                let command = "/usr/bin/pmset -a disablesleep \(disabled ? 1 : 0)"
                let script = "do shell script \"\(command)\" with administrator privileges"
                
                var errorDict: NSDictionary?
                guard let appleScript = NSAppleScript(source: script) else {
                    continuation.resume(throwing: PowerError.commandFailed("No se pudo inicializar AppleScript."))
                    return
                }
                
                appleScript.executeAndReturnError(&errorDict)
                
                if let error = errorDict {
                    let errorNumber = error[NSAppleScript.errorNumber] as? Int ?? 0
                    let errorBrief = error[NSAppleScript.errorBriefMessage] as? String ?? "Error desconocido"
                    
                    if errorNumber == -128 {
                        continuation.resume(throwing: PowerError.authorizationCancelled)
                    } else {
                        continuation.resume(throwing: PowerError.commandFailed(errorBrief))
                    }
                    return
                }
                
                if disabled {
                    self.acquirePowerAssertions()
                } else {
                    self.releasePowerAssertions()
                }
                
                continuation.resume()
            }
        }
    }
    
    // MARK: - Remote Display Profile
    
    /// Enables or disables optional remote-desktop assertions
    /// (`PreventUserIdleDisplaySleep` + `NetworkClientActive`).
    /// Only acquired when Awake! itself is active.
    func setRemoteDisplayEnabled(_ enabled: Bool) {
        stateLock.lock()
        remoteDisplayEnabled = enabled
        if isKeepAwakeActive {
            if enabled {
                acquireRemoteDisplayAssertionsLocked()
            } else {
                releaseRemoteDisplayAssertionsLocked()
            }
        }
        stateLock.unlock()
    }
    
    // MARK: - IOKit Power Assertions
    
    /// Acquires minimal kernel power assertions required to prevent sleep.
    /// Deliberately avoids `.latencyCritical`, 30s fake user-activity heartbeats,
    /// and `PreventDiskIdle` so CPU, SSDs, and Wi-Fi can save power naturally.
    /// Adds display + Wi-Fi keep-alive assertions ONLY when the user opts into Remote Display mode.
    func acquirePowerAssertions() {
        stateLock.lock()
        releasePowerAssertionsLocked()
        isKeepAwakeActive = true
        
        let reason = "Awake! Mode (Prevent Sleep)" as CFString
        
        // 1. Prevent System Sleep (clamshell / forced idle)
        _ = IOPMAssertionCreateWithName(
            kIOPMAssertionTypePreventSystemSleep as CFString,
            IOPMAssertionLevel(kIOPMAssertionLevelOn),
            reason,
            &systemSleepAssertionID
        )
        
        // 2. Prevent User Idle Sleep (allows display, GPU, Wi-Fi, and SSDs to save power naturally)
        _ = IOPMAssertionCreateWithName(
            kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
            IOPMAssertionLevel(kIOPMAssertionLevelOn),
            reason,
            &userIdleAssertionID
        )
        
        // 3. Optional Remote Display profile (VNC / Screens / Sills)
        if remoteDisplayEnabled {
            acquireRemoteDisplayAssertionsLocked()
        }
        stateLock.unlock()
    }
    
    private func acquireRemoteDisplayAssertionsLocked() {
        if displayIdleAssertionID == 0 {
            let displayReason = "Awake! Remote Display Framebuffer Keep-Alive" as CFString
            _ = IOPMAssertionCreateWithName(
                kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString,
                IOPMAssertionLevel(kIOPMAssertionLevelOn),
                displayReason,
                &displayIdleAssertionID
            )
        }
        if networkClientAssertionID == 0 {
            let netReason = "Awake! Remote Desktop Network Keep-Alive" as CFString
            _ = IOPMAssertionCreateWithName(
                "NetworkClientActive" as CFString,
                IOPMAssertionLevel(kIOPMAssertionLevelOn),
                netReason,
                &networkClientAssertionID
            )
        }
    }
    
    private func releaseRemoteDisplayAssertionsLocked() {
        if displayIdleAssertionID != 0 {
            IOPMAssertionRelease(displayIdleAssertionID)
            displayIdleAssertionID = 0
        }
        if networkClientAssertionID != 0 {
            IOPMAssertionRelease(networkClientAssertionID)
            networkClientAssertionID = 0
        }
    }
    
    func releasePowerAssertions() {
        stateLock.lock()
        releasePowerAssertionsLocked()
        stateLock.unlock()
        AudioManager.shared.releaseAudioAssertion()
    }
    
    private func releasePowerAssertionsLocked() {
        isKeepAwakeActive = false
        
        if systemSleepAssertionID != 0 {
            IOPMAssertionRelease(systemSleepAssertionID)
            systemSleepAssertionID = 0
        }
        if userIdleAssertionID != 0 {
            IOPMAssertionRelease(userIdleAssertionID)
            userIdleAssertionID = 0
        }
        releaseRemoteDisplayAssertionsLocked()
    }
    
    // MARK: - Passwordless sudo status & setup
    
    /// Checks whether passwordless pmset sudo is configured and functional
    func isPasswordlessSudoConfigured() -> Bool {
        let currentStatus = readSleepDisabledStatus() ? "1" : "0"
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/sudo")
        process.arguments = ["-n", "/usr/bin/pmset", "-a", "disablesleep", currentStatus]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            process.waitUntilExit()
            return process.terminationStatus == 0
        } catch {
            return false
        }
    }
    
    /// Configures least-privilege passwordless sudo restricted strictly to `disablesleep 0` and `1`.
    func setupPasswordlessSudo() async throws {
        let userName = NSUserName()
        let rule = "\(userName) ALL=(ALL) NOPASSWD: /usr/bin/pmset -a disablesleep 0, /usr/bin/pmset -a disablesleep 1"
        let script = "do shell script \"echo '\(rule)' > /etc/sudoers.d/awake && chmod 0440 /etc/sudoers.d/awake\" with administrator privileges"
        
        return try await withCheckedThrowingContinuation { continuation in
            commandQueue.async {
                var errorDict: NSDictionary?
                guard let appleScript = NSAppleScript(source: script) else {
                    continuation.resume(throwing: PowerError.commandFailed("No se pudo inicializar AppleScript."))
                    return
                }
                appleScript.executeAndReturnError(&errorDict)
                if let error = errorDict {
                    let errorNumber = error[NSAppleScript.errorNumber] as? Int ?? 0
                    if errorNumber == -128 {
                        continuation.resume(throwing: PowerError.authorizationCancelled)
                    } else {
                        let brief = error[NSAppleScript.errorBriefMessage] as? String ?? "Error desconocido"
                        continuation.resume(throwing: PowerError.commandFailed(brief))
                    }
                } else {
                    continuation.resume()
                }
            }
        }
    }
    
    // MARK: - Clean exit restoration
    
    /// Restores system power settings to default when quitting.
    /// Always forces disablesleep to 0 if sleep is currently disabled.
    func restoreOnQuit() {
        stateLock.lock()
        let wasActive = isKeepAwakeActive
        releasePowerAssertionsLocked()
        stateLock.unlock()
        AudioManager.shared.releaseAudioAssertion()
        
        if readSleepDisabledStatus() || wasActive {
            let sudoProcess = Process()
            sudoProcess.executableURL = URL(fileURLWithPath: "/usr/bin/sudo")
            sudoProcess.arguments = ["-n", "/usr/bin/pmset", "-a", "disablesleep", "0"]
            sudoProcess.standardOutput = FileHandle.nullDevice
            sudoProcess.standardError = FileHandle.nullDevice
            try? sudoProcess.run()
            sudoProcess.waitUntilExit()
        }
    }
}
