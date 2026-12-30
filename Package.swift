// swift-tools-version:5.9
import PackageDescription

// Atik's SDK library and libusb sit in Vendor/lib with @rpath install names. The app bundle carries both in
// Contents/Frameworks; `swift run` finds them through the second rpath.
let vendor = Context.packageDirectory + "/Vendor/lib"

let package = Package(
    name: "AtikCamera",
    platforms: [.macOS(.v14)],
    targets: [
        .target(name: "CAtik", path: "Sources/CAtik",
                linkerSettings: [.unsafeFlags(["-L", vendor, "-latikcameras"])]),
        .target(name: "AtikCore", dependencies: ["CAtik"], path: "Sources/AtikCore"),
        .executableTarget(name: "AtikCamera", dependencies: ["AtikCore"], path: "Sources/AtikCamera",
                          linkerSettings: [.unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks",
                                                         "-Xlinker", "-rpath", "-Xlinker", vendor])]),
        .executableTarget(name: "atikcheck", dependencies: ["AtikCore"], path: "Sources/atikcheck",
                          linkerSettings: [.unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", vendor])]),
    ]
)
