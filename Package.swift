// swift-tools-version:5.9
import PackageDescription

// Atik's and ZWO's SDK libraries and libusb sit in Vendor/lib with @rpath install names. Aravis comes from Homebrew
// (brew install aravis); pkg-config supplies its header and library flags. build.sh copies both sets of
// libraries into the app bundle's Contents/Frameworks; `swift run` finds the Atik ones through the second rpath.
let vendor = Context.packageDirectory + "/Vendor/lib"

let package = Package(
    name: "Astrocam",
    platforms: [.macOS(.v14)],
    targets: [
        .target(name: "CAtik", path: "Sources/CAtik",
                linkerSettings: [.unsafeFlags(["-L", vendor, "-latikcameras"])]),
        .target(name: "CASI", path: "Sources/CASI",
                linkerSettings: [.unsafeFlags(["-L", vendor, "-lASICamera2"])]),
        .systemLibrary(name: "CAravis", path: "Sources/CAravis", pkgConfig: "aravis-0.8",
                       providers: [.brew(["aravis"])]),
        .target(name: "AstroCore", dependencies: ["CAtik", "CAravis", "CASI"], path: "Sources/AstroCore"),
        .executableTarget(name: "Astrocam", dependencies: ["AstroCore"], path: "Sources/Astrocam",
                          linkerSettings: [.unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks",
                                                         "-Xlinker", "-rpath", "-Xlinker", vendor])]),
        .executableTarget(name: "astrocheck", dependencies: ["AstroCore"], path: "Sources/astrocheck",
                          linkerSettings: [.unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", vendor])]),
    ]
)
