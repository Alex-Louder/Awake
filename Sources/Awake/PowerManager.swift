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
/// and minimal IOKit power assertions with zero polling or CPU pinning.
final class PowerManager: @unchecked Sendable {
    static let shared = PowerManager()
    
    private let stateLock = NSLock()
    private var systemSleepAssertionID: IOPMAssertionID = 0
    private var userIdleAssertionID: IOPMAssertionID = 0
    private var isKeepAwakeActive: Bool = false
    
    private init() {}
    
    // MARK: - pmset disablesleep control
    
    /// Reads the current system-wide SleepDisabled status from pmset -g.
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
            
            for line in output.components(separatedBy: .newlines) {
                let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.starts(with: "SleepDisabled") {
                    // Split on any whitespace (including tabs \t emitted by pmset)
                    let parts = trimmed.split(whereSeparator: { $0.isWhitespace }).map { String($0) }
                    if parts.count >= 2 {
                        return parts[1] == "1"
                    }
                }
            }
        } catch {
            return false
        }
        return false
    }
    
    /// Sets the system-wide disablesleep setting without asking for passwords
    /// using passwordless sudoers, falling back to osascript if needed.
    func setSystemSleepDisabled(_ disabled: Bool) async throws {
        if !disabled {
            // Releasing assertions BEFORE modifying pmset guarantees
            // no background assertion keeps the machine awake if pmset succeeds.
            self.releasePowerAssertions()
        }
        
        // 1. Try passwordless sudo first (runs in 1 millisecond, 0 prompts!)
        let sudoProcess = Process()
        sudoProcess.executableURL = URL(fileURLWithPath: "/usr/bin/sudo")
        sudoProcess.arguments = ["-n", "/usr/bin/pmset", "-a", "disablesleep", disabled ? "1" : "0"]
        var sudoSucceeded = false
        do {
            try sudoProcess.run()
            sudoProcess.waitUntilExit()
            if sudoProcess.terminationStatus == 0 {
                sudoSucceeded = true
            }
        } catch {
            sudoSucceeded = false
        }
        
        if sudoSucceeded {
            if disabled {
                self.acquirePowerAssertions()
            } else {
                self.releasePowerAssertions()
            }
            return
        }
        
        // 2. Fallback to osascript only if sudoers entry is not available
        let command = "/usr/bin/pmset -a disablesleep \(disabled ? 1 : 0)"
        let script = "do shell script \"\(command)\" with administrator privileges"
        
        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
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
    
    // MARK: - IOKit Power Assertions
    
    /// Acquires only the minimal kernel power assertions required to prevent sleep.
    /// Deliberately avoids:
    /// - `.latencyCritical` (pins P-cores / blocks CPU deep C-states, heating the Mac)
    /// - 30s `IOPMAssertionDeclareUserActivity` heartbeat (fakes keyboard input endlessly)
    /// - `PreventUserIdleDisplaySleep` (keeps GPU/WindowServer/display hot even when idle)
    /// - `PreventDiskIdle` (keeps internal/external NVMe SSDs from entering low-power link states)
    /// - `NetworkClientActive` (pins Wi-Fi radio in full-power D0 state)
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
        stateLock.unlock()
    }
    
    /// Deprecated no-op kept for API compatibility.
    /// Periodic `IOPMAssertionDeclareUserActivity` calls woke powerd/WindowServer/Wi-Fi every 30s
    /// and drained battery excessively; kernel sleep assertions above handle keep-awake cleanly.
    func refreshUserActivity() {}
    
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
    
    /// Configures passwordless sudo for pmset disablesleep by asking administrator privileges once.
    func setupPasswordlessSudo() async throws {
        let userName = NSUserName()
        let rule = "\(userName) ALL=(ALL) NOPASSWD: /usr/bin/pmset -a disablesleep *"
        let script = "do shell script \"echo '\(rule)' > /etc/sudoers.d/awake && chmod 0440 /etc/sudoers.d/awake\" with administrator privileges"
        
        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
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
            try? sudoProcess.run()
            sudoProcess.waitUntilExit()
        }
    }
}
