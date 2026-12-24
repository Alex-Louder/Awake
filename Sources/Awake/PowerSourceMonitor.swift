import Foundation
import IOKit.ps

struct PowerSourceSnapshot: Equatable, Sendable {
    let isOnBattery: Bool
    let batteryLevel: Int?
    let isCharging: Bool
}

private let powerSourceChangedCallback: IOPowerSourceCallbackType = { context in
    guard let context else { return }
    let monitor = Unmanaged<PowerSourceMonitor>.fromOpaque(context).takeUnretainedValue()
    if Thread.isMainThread {
        MainActor.assumeIsolated {
            monitor.refresh()
        }
    } else {
        Task { @MainActor in
            monitor.refresh()
        }
    }
}

/// Event-driven power source monitor using IOKit.ps.
/// Reports AC vs Battery, charge percentage, and charging state with zero timer polling.
@MainActor
final class PowerSourceMonitor: ObservableObject {
    @Published private(set) var snapshot: PowerSourceSnapshot = PowerSourceSnapshot(
        isOnBattery: false,
        batteryLevel: nil,
        isCharging: false
    )
    
    var onSnapshotChanged: ((PowerSourceSnapshot) -> Void)?
    
    private var runLoopSource: CFRunLoopSource?
    
    init() {
        self.snapshot = Self.readCurrentSnapshot()
        startMonitoring()
    }
    
    isolated deinit {
        stopMonitoring()
    }
    
    func startMonitoring() {
        stopMonitoring()
        let context = Unmanaged.passUnretained(self).toOpaque()
        guard let unmanaged = IOPSNotificationCreateRunLoopSource(powerSourceChangedCallback, context) else {
            return
        }
        let source = unmanaged.takeRetainedValue()
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        self.runLoopSource = source
    }
    
    private func stopMonitoring() {
        if let source = runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
            runLoopSource = nil
        }
    }
    
    func refresh() {
        let latest = Self.readCurrentSnapshot()
        if latest != snapshot {
            snapshot = latest
            onSnapshotChanged?(latest)
        }
    }
    
    static func readCurrentSnapshot() -> PowerSourceSnapshot {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let list = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef] else {
            return PowerSourceSnapshot(isOnBattery: false, batteryLevel: nil, isCharging: false)
        }
        
        var isOnBattery = false
        var batteryLevel: Int? = nil
        var isCharging = false
        
        for source in list {
            guard let desc = IOPSGetPowerSourceDescription(info, source)?.takeUnretainedValue() as? [String: Any] else {
                continue
            }
            if let type = desc[kIOPSTypeKey] as? String, type == kIOPSInternalBatteryType {
                if let state = desc[kIOPSPowerSourceStateKey] as? String {
                    isOnBattery = (state == kIOPSBatteryPowerValue)
                }
                if let current = desc[kIOPSCurrentCapacityKey] as? Int,
                   let maxCap = desc[kIOPSMaxCapacityKey] as? Int,
                   maxCap > 0 {
                    batteryLevel = Swift.min(100, Swift.max(0, Int((Double(current) / Double(maxCap) * 100.0).rounded())))
                }
                if let charging = desc[kIOPSIsChargingKey] as? Bool {
                    isCharging = charging
                }
                break
            }
        }
        
        return PowerSourceSnapshot(isOnBattery: isOnBattery, batteryLevel: batteryLevel, isCharging: isCharging)
    }
}
