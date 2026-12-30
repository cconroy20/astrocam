import Foundation

/// The camera libraries behind one list. Each scan asks every library; a library that finds nothing, or fails,
/// adds nothing.
public enum Devices {
    /// Cameras on USB from all drivers. With `retry`, an empty result is tried again for a couple of seconds,
    /// which suits a camera just plugged in. A driver listed in `skip` is not asked: the app skips a driver while
    /// one of its cameras is exposing, so a scan never disturbs it.
    public static func scan(retry: Bool = true, skip: Set<CameraDriver> = []) -> [DeviceInfo] {
        var out: [DeviceInfo] = []
        if !skip.contains(.atik) { out += AtikSDK.devices(retry: retry) }
        if !skip.contains(.aravis) { out += Aravis.devices(retry: retry) }
        if !skip.contains(.zwo) { out += ZWOSDK.devices() }
        return out
    }

    public static func open(_ d: DeviceInfo) throws -> CameraBackend {
        switch d.driver {
        case .atik: return try AtikSDKCamera(device: d)
        case .aravis: return try AravisCamera(device: d)
        case .zwo: return try ZWOCamera(device: d)
        case .sim: return SimulatedCamera()
        }
    }

    /// Releases the libraries' global state, once every camera is closed.
    public static func shutdown() { AtikSDK.shutdown(); Aravis.shutdown() }
}
