import Foundation

/// One lock per camera library. The libraries keep global state (Atik's device list, Aravis's device list, ZWO's
/// open-camera table), so a scan, an open or a close, and a periodic status poll must not run at the same time
/// for one driver. Recursive, so a backend may take it again inside a call the app made under it. Hold it only
/// for short calls, never across an exposure or a download.
public enum DriverLock {
    public static let atik = NSRecursiveLock()
    public static let aravis = NSRecursiveLock()
    public static let zwo = NSRecursiveLock()
    public static let moravian = NSRecursiveLock()
    public static func of(_ d: CameraDriver) -> NSRecursiveLock? {
        switch d { case .atik: return atik; case .aravis: return aravis; case .zwo: return zwo; case .moravian: return moravian; case .sim: return nil }
    }
    public static func withLock<T>(_ d: CameraDriver, _ body: () throws -> T) rethrows -> T {
        guard let l = of(d) else { return try body() }
        l.lock(); defer { l.unlock() }
        return try body()
    }
    /// Runs `body` only when the lock is free; nil when another thread holds it.
    public static func tryLock<T>(_ d: CameraDriver, _ body: () throws -> T) rethrows -> T? {
        guard let l = of(d) else { return try body() }
        guard l.try() else { return nil }
        defer { l.unlock() }
        return try body()
    }
}

/// The camera libraries behind one list. Each scan asks every library; a library that finds nothing, or fails,
/// adds nothing.
public enum Devices {
    /// Cameras on USB from all drivers. With `retry`, an empty result is tried again for a couple of seconds,
    /// which suits a camera just plugged in. A driver listed in `skip` is not asked: the app skips a driver while
    /// one of its cameras is exposing, so a scan never disturbs it.
    public static func scan(retry: Bool = true, skip: Set<CameraDriver> = []) -> [DeviceInfo] {
        var out: [DeviceInfo] = []
        if !skip.contains(.atik) { out += DriverLock.withLock(.atik) { AtikSDK.devices(retry: retry) } }
        if !skip.contains(.aravis) { out += DriverLock.withLock(.aravis) { Aravis.devices(retry: retry) } }
        if !skip.contains(.zwo) { out += DriverLock.withLock(.zwo) { ZWOSDK.devices() } }
        if !skip.contains(.moravian) { out += DriverLock.withLock(.moravian) { MoravianSDK.devices() } }
        return out
    }

    public static func open(_ d: DeviceInfo) throws -> CameraBackend {
        try DriverLock.withLock(d.driver) { try openLocked(d) }
    }

    /// Closes a camera under its driver's lock.
    public static func close(_ cam: CameraBackend) {
        DriverLock.withLock(cam.properties.driver) { cam.close() }
    }

    private static func openLocked(_ d: DeviceInfo) throws -> CameraBackend {
        switch d.driver {
        case .atik: return try AtikSDKCamera(device: d)
        case .aravis: return try AravisCamera(device: d)
        case .zwo: return try ZWOCamera(device: d)
        case .moravian: return try MoravianCamera(device: d)
        case .sim: return SimulatedCamera()
        }
    }

    /// Releases the libraries' global state, once every camera is closed.
    public static func shutdown() { AtikSDK.shutdown(); Aravis.shutdown() }
}
