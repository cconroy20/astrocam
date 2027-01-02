import Foundation
import CAravis
#if canImport(Darwin)
import Darwin
#endif

// GigE Vision cameras through Aravis. USB scans never touch the network: the GigEVision interface stays disabled
// in Aravis's global device list, so `arv_update_device_list` sends no broadcast and macOS never asks for
// Local Network access. Network cameras are found with the GigE interface's own list, which only `Network.devices`
// updates, and opened through that interface. The scan, and every open and close of a network camera, run under
// `Network.lock`, apart from `DriverLock.aravis`, so a discovery that waits for replies never holds up a USB scan.

public enum Network {
    /// Held for a network scan and for opening or closing a network camera. Take `DriverLock.aravis` first when
    /// both are needed.
    public static let lock = NSRecursiveLock()

    private static let defaults = UserDefaults.standard
    private static let discoveryKey = "network.discovery", addressKey = "network.addresses"
    private static let delayKey = "network.packetDelay", sizeKey = "network.packetSize"

    /// Whether the app looks for GigE Vision cameras by broadcast. Off by default: the first broadcast makes macOS
    /// ask the user for Local Network access, and a user with USB cameras only should never see that prompt.
    public static var discoveryEnabled: Bool {
        get { discoveryOverride ?? defaults.bool(forKey: discoveryKey) }
        set { defaults.set(newValue, forKey: discoveryKey) }
    }

    /// For tools that should not write the setting: wins over the stored value when set.
    nonisolated(unsafe) public static var discoveryOverride: Bool?

    /// Addresses the user typed in, newest first. Opening one is an explicit act and works with discovery off.
    public static var addresses: [String] {
        get { defaults.stringArray(forKey: addressKey) ?? [] }
        set { defaults.set(Array(newValue.prefix(8)), forKey: addressKey) }
    }
    public static func remember(address: String) {
        addresses = [address] + addresses.filter { $0 != address }
    }

    /// The inter-packet delay in nanoseconds a stream starts with; 0 leaves the camera's own value.
    public static var packetDelayNs: Int {
        get { defaults.integer(forKey: delayKey) }
        set { defaults.set(max(0, newValue), forKey: delayKey) }
    }
    /// The packet size in bytes to ask for; 0 negotiates the largest the path carries.
    public static var packetSize: Int {
        get { defaults.integer(forKey: sizeKey) }
        set { defaults.set(max(0, newValue), forKey: sizeKey) }
    }

    /// A DeviceInfo for a camera typed in by address. Its serial is the address until the camera is open.
    public static func device(address: String) -> DeviceInfo {
        DeviceInfo(index: 0, name: "GigE camera \(address)", serial: address, driver: .aravis, deviceID: address,
                   network: true, address: address)
    }

    /// Whether `text` is a dotted IPv4 address.
    public static func parse(address text: String) -> String? {
        let t = text.trimmingCharacters(in: .whitespaces)
        let parts = t.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4, parts.allSatisfy({ !$0.isEmpty && $0.count <= 3 && Int($0) != nil && Int($0)! <= 255 }) else { return nil }
        return parts.map { String(Int($0)!) }.joined(separator: ".")
    }

    /// GigE Vision cameras that answer a broadcast on every network adapter. Empty with discovery off, and the
    /// network is not touched then.
    public static func devices() -> [DeviceInfo] {
        guard discoveryEnabled else { return [] }
        lock.lock(); defer { lock.unlock() }
        let iface = arv_gv_interface_get_instance()
        arv_interface_update_device_list(iface)
        var out: [DeviceInfo] = []
        for i in 0..<arv_interface_get_n_devices(iface) {
            guard let id = arv_interface_get_device_id(iface, i) else { continue }
            let address = arv_interface_get_device_address(iface, i).map { String(cString: $0) } ?? ""
            let model = arv_interface_get_device_model(iface, i).map { String(cString: $0) } ?? "GigE camera"
            let serial = arv_interface_get_device_serial_nbr(iface, i).map { String(cString: $0) } ?? ""
            out.append(DeviceInfo(index: Int(i), name: model, serial: serial.isEmpty ? address : serial, driver: .aravis,
                                  deviceID: String(cString: id), network: true, address: address))
        }
        return out
    }

    /// The IPv4 addresses and netmasks of this Mac's adapters that are up.
    static func localSubnets() -> [(address: UInt32, mask: UInt32, name: String)] {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return [] }
        defer { freeifaddrs(list) }
        var out: [(UInt32, UInt32, String)] = []
        var p: UnsafeMutablePointer<ifaddrs>? = first
        while let a = p?.pointee {
            defer { p = a.ifa_next }
            guard a.ifa_flags & UInt32(IFF_UP) != 0, let sa = a.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET),
                  let nm = a.ifa_netmask else { continue }
            let ip = sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt32(bigEndian: $0.pointee.sin_addr.s_addr) }
            let mask = nm.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt32(bigEndian: $0.pointee.sin_addr.s_addr) }
            out.append((ip, mask, String(cString: a.ifa_name)))
        }
        return out
    }

    static func number(_ address: String) -> UInt32? {
        var a = in_addr()
        return inet_pton(AF_INET, address, &a) == 1 ? UInt32(bigEndian: a.s_addr) : nil
    }

    /// Whether the address lies on a subnet of one of this Mac's adapters.
    public static func reachable(_ address: String) -> Bool {
        guard let n = number(address) else { return true }          // a host name: leave it to the connection
        return localSubnets().contains { n & $0.mask == $0.address & $0.mask }
    }

    /// Text for a camera the Mac cannot reach: a persistent IP on another subnet, or no adapter up.
    public static func unreachableMessage(_ address: String) -> String {
        let mine = localSubnets().filter { !$0.name.hasPrefix("lo") }
            .map { s in "\(dotted(s.address)) on \(s.name)" }.joined(separator: ", ")
        return "The camera at \(address) is on a different subnet from this Mac (\(mine.isEmpty ? "no network adapter is up" : mine)). "
            + "Give the camera an address on the same subnet (set its persistent IP, or use link-local 169.254.x.x on both), or give the Mac's adapter an address on the camera's subnet in System Settings, Network."
    }

    static func dotted(_ n: UInt32) -> String { "\(n >> 24).\(n >> 16 & 255).\(n >> 8 & 255).\(n & 255)" }

    /// Opens a network camera through the GigE interface, whatever the global list holds.
    static func open(_ d: DeviceInfo) throws -> UnsafeMutablePointer<ArvCamera> {
        let address = d.address.isEmpty ? d.deviceID : d.address
        guard reachable(address) else { throw CameraError(unreachableMessage(address)) }
        lock.lock(); defer { lock.unlock() }
        let iface = arv_gv_interface_get_instance()
        do {
            guard let dev = try gcall("open \(address)", { arv_interface_open_device(iface, address, $0) }) else {
                throw CameraError("could not open the camera at \(address)")
            }
            // The camera holds its own reference. Without one, this lets go of the device, and with it control.
            defer { g_object_unref(UnsafeMutableRawPointer(dev)) }
            guard let cam = try gcall("open \(address)", { arv_camera_new_with_device(dev, $0) }) else {
                throw CameraError("could not open the camera at \(address)")
            }
            return cam
        } catch let e as CameraError {
            throw CameraError(e.message + ". Check that the camera is powered and on the same subnet, that the macOS firewall allows Astrocam "
                              + "(System Settings, Network, Firewall), and that Astrocam may use the local network "
                              + "(System Settings, Privacy & Security, Local Network). Only one program can control a camera at a time.")
        }
    }
}
