// swift-tools-version: 6.0
import PackageDescription
import Foundation

// Call audio needs static libsrtp and AMR-WB codecs built by scripts/build-calling-libs.py.
// Without them everything else still builds and calls stay disabled.
let nativeCalling = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
    .appendingPathComponent(".build/calling-native").path
let hasNativeCalling = ["libvo-amrwbenc.a", "libopencore-amrwb.a", "libsrtp2.a"].allSatisfy {
    FileManager.default.fileExists(atPath: nativeCalling + "/lib/" + $0)
}

// GalaxyCore holds the Samsung continuity protocol and builds on macOS and Linux,
// so protocol tests run anywhere. The SwiftUI app target exists only on macOS.

var targets: [Target] = [
    .systemLibrary(name: "CZlib", path: "Sources/CZlib"),
    .target(
        name: "GalaxyCore",
        dependencies: [
            "CZlib",
            .product(name: "Crypto", package: "swift-crypto"),
            .product(name: "_CryptoExtras", package: "swift-crypto"),
        ] + (hasNativeCalling ? [Target.Dependency.target(name: "CallingMediaC")] : [])
    ),
    .testTarget(
        name: "GalaxyCoreTests",
        dependencies: [
            "GalaxyCore",
            .product(name: "Crypto", package: "swift-crypto"),
            .product(name: "_CryptoExtras", package: "swift-crypto"),
        ]
    ),
]

if hasNativeCalling {
    targets.append(
        .target(
            name: "CallingMediaC",
            cSettings: [.unsafeFlags(["-I" + nativeCalling + "/include"])],
            linkerSettings: [
                .unsafeFlags([
                    nativeCalling + "/lib/libsrtp2.a",
                    nativeCalling + "/lib/libopencore-amrwb.a",
                    nativeCalling + "/lib/libvo-amrwbenc.a",
                ]),
                .linkedLibrary("c++"),
            ]
        )
    )
}

var products: [Product] = [
    .library(name: "GalaxyCore", targets: ["GalaxyCore"]),
]

#if os(macOS)
targets.append(.target(name: "CVirtualDisplay", linkerSettings: [.linkedFramework("CoreGraphics")]))
targets.append(
    .executableTarget(
        name: "GalaxyConnect",
        dependencies: ["GalaxyCore", "CVirtualDisplay"],
        exclude: ["Research/README.md"],
        // Italian is the source language; scripts/update-strings.py keeps the catalog in sync.
        resources: [.process("Resources/Localizable.xcstrings"), .process("Resources/InfoPlist.xcstrings")],
        swiftSettings: [.swiftLanguageMode(.v5)]
    )
)
products.append(.executable(name: "GalaxyConnect", targets: ["GalaxyConnect"]))
// Camera extension (CoreMediaIO system extension) for Camera share.
targets.append(.executableTarget(name: "GalaxyCamera", swiftSettings: [.swiftLanguageMode(.v5)]))
products.append(.executable(name: "GalaxyCamera", targets: ["GalaxyCamera"]))
#endif

// Linux: a command-line client (Bluetooth via BlueZ, clipboard via wl-clipboard).
#if os(Linux)
targets.append(.systemLibrary(name: "CLinuxBT", path: "Sources/CLinuxBT", pkgConfig: "dbus-1"))
targets.append(.systemLibrary(name: "CGtk", path: "Sources/CGtk", pkgConfig: "gtk4"))
targets.append(
    .executableTarget(name: "GalaxyConnectLinux", dependencies: ["GalaxyCore", "CLinuxBT", "CGtk"],
                      swiftSettings: [.swiftLanguageMode(.v5)])
)
products.append(.executable(name: "galaxy-connect", targets: ["GalaxyConnectLinux"]))
#endif

let package = Package(
    name: "GalaxyConnect",
    defaultLocalization: "it",
    platforms: [.macOS(.v15)],
    products: products,
    dependencies: [
        .package(url: "https://github.com/apple/swift-crypto.git", exact: "5.2.0"),
    ],
    targets: targets
)
