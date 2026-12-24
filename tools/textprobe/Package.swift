// swift-tools-version: 6.0
// Research tool: texts on other devices from the command line, outside the app.
// bash tools/textprobe/build.sh, then tools/textprobe/.build/debug/textprobe help
import PackageDescription

let package = Package(
    name: "textprobe",
    platforms: [.macOS(.v15)],
    dependencies: [.package(name: "GalaxyConnect", path: "../..")],
    targets: [
        .executableTarget(name: "textprobe", dependencies: [.product(name: "GalaxyCore", package: "GalaxyConnect")]),
    ]
)
