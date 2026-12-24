import Foundation
import IOKit

private let lidInterestCallback: IOServiceInterestCallback = { refCon, _, _, _ in
    guard let refCon else { return }
    let detector = Unmanaged<LidDetector>.fromOpaque(refCon).takeUnretainedValue()
    MainActor.assumeIsolated {
        detector.checkState()
    }
}

/// Detects the physical state of the MacBook lid (open vs closed)
/// using event-driven IOKit interest notifications on IOPMrootDomain.
/// Zero timer polling during normal operation (0% CPU, allows deep CPU C-states).
@MainActor
final class LidDetector: ObservableObject {
    @Published private(set) var isLidClosed: Bool = false
    
    var onLidStateChanged: ((Bool) -> Void)?
    
    private var rootDomain: io_service_t = IO_OBJECT_NULL
    private var notificationPort: IONotificationPortRef?
    private var interestNotification: io_object_t = IO_OBJECT_NULL
    private var fallbackTimer: Timer?
    
    init() {
        self.rootDomain = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        self.isLidClosed = Self.readLidState(from: rootDomain) ?? false
        startMonitoring()
    }
    
    isolated deinit {
        stopMonitoring()
    }
    
    /// Kept for compatibility; lid monitoring is now event-driven and needs no polling adjustment.
    func setHighFrequencyMonitoring(_ enabled: Bool) {}
    
    func startMonitoring() {
        stopMonitoring()
        
        if rootDomain == IO_OBJECT_NULL {
            rootDomain = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        }
        
        if rootDomain != IO_OBJECT_NULL, let port = IONotificationPortCreate(kIOMainPortDefault) {
            let refCon = Unmanaged.passUnretained(self).toOpaque()
            var notification: io_object_t = IO_OBJECT_NULL
            let status = IOServiceAddInterestNotification(
                port,
                rootDomain,
                kIOGeneralInterest,
                lidInterestCallback,
                refCon,
                &notification
            )
            
            if status == KERN_SUCCESS {
                if let unmanagedSource = IONotificationPortGetRunLoopSource(port) {
                    CFRunLoopAddSource(CFRunLoopGetMain(), unmanagedSource.takeUnretainedValue(), .commonModes)
                    self.notificationPort = port
                    self.interestNotification = notification
                    return
                }
                if notification != IO_OBJECT_NULL {
                    IOObjectRelease(notification)
                }
            }
            IONotificationPortDestroy(port)
        }
        
        // Low-power fallback polling only if IOKit interest notification could not be registered
        let t = Timer(timeInterval: 5.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.checkState()
            }
        }
        t.tolerance = 2.0
        RunLoop.main.add(t, forMode: .common)
        self.fallbackTimer = t
    }
    
    private func stopMonitoring() {
        fallbackTimer?.invalidate()
        fallbackTimer = nil
        
        if interestNotification != IO_OBJECT_NULL {
            IOObjectRelease(interestNotification)
            interestNotification = IO_OBJECT_NULL
        }
        if let port = notificationPort {
            if let unmanagedSource = IONotificationPortGetRunLoopSource(port) {
                CFRunLoopRemoveSource(CFRunLoopGetMain(), unmanagedSource.takeUnretainedValue(), .commonModes)
            }
            IONotificationPortDestroy(port)
            notificationPort = nil
        }
        if rootDomain != IO_OBJECT_NULL {
            IOObjectRelease(rootDomain)
            rootDomain = IO_OBJECT_NULL
        }
    }
    
    func checkState() {
        let current: Bool?
        if rootDomain != IO_OBJECT_NULL {
            current = Self.readLidState(from: rootDomain)
        } else {
            current = Self.readCurrentLidState()
        }
        guard let current else { return }
        if current != isLidClosed {
            isLidClosed = current
            onLidStateChanged?(current)
        }
    }
    
    private static func readLidState(from service: io_service_t) -> Bool? {
        guard service != IO_OBJECT_NULL else { return nil }
        let key = "AppleClamshellState" as CFString
        guard let property = IORegistryEntryCreateCFProperty(service, key, kCFAllocatorDefault, 0) else {
            return nil
        }
        return property.takeRetainedValue() as? Bool
    }
    
    /// Reads the AppleClamshellState boolean directly from IOPMrootDomain.
    static func readCurrentLidState() -> Bool? {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard service != IO_OBJECT_NULL else { return nil }
        defer { IOObjectRelease(service) }
        return readLidState(from: service)
    }
}
