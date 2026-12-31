// swift-tools-version:5.9
import PackageDescription

// Atik's, ZWO's and Moravian's SDK libraries and libusb sit in Vendor/lib with @rpath install names. Aravis and its libraries
// come from pkg-config. build.sh points pkg-config at Vendor/deps, which tools/build-deps.sh builds for macOS 14, and
// copies both sets of libraries into the app bundle's Contents/Frameworks. Without that, `swift run` uses Homebrew's
// aravis (brew install aravis). ZWO's library is not linked: Sources/CASI opens it with dlopen on first use, so an
// app on macOS 14 starts even though ZWO builds that library for macOS 15. `swift run` finds the Atik library
// through the second rpath. Moravian's library (libgxccd) is opened with dlopen too (Sources/CMoravian), so a missing
// library only removes Moravian cameras.
let vendor = Context.packageDirectory + "/Vendor/lib"

let package = Package(
    name: "Astrocam",
    platforms: [.macOS(.v14)],
    targets: [
        .target(name: "CAtik", path: "Sources/CAtik",
                linkerSettings: [.unsafeFlags(["-L", vendor, "-latikcameras"])]),
        .target(name: "CASI", path: "Sources/CASI"),
        .target(name: "CMoravian", path: "Sources/CMoravian"),
        .systemLibrary(name: "CAravis", path: "Sources/CAravis", pkgConfig: "aravis-0.8",
                       providers: [.brew(["aravis"])]),
        .target(name: "AstroCore", dependencies: ["CAtik", "CAravis", "CASI", "CMoravian"], path: "Sources/AstroCore"),
        .executableTarget(name: "Astrocam", dependencies: ["AstroCore"], path: "Sources/Astrocam",
                          linkerSettings: [.unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks",
                                                         "-Xlinker", "-rpath", "-Xlinker", vendor])]),
        .executableTarget(name: "astrocheck", dependencies: ["AstroCore"], path: "Sources/astrocheck",
                          linkerSettings: [.unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", vendor])]),
    ]
)
