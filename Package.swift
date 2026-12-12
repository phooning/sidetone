// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "SidetoneCore",
    platforms: [.macOS("27.2")],
    targets: [
        .target(name: "SidetoneRealtime", path: "sidetone/Audio/Realtime", publicHeadersPath: ".",
                linkerSettings: [.linkedFramework("CoreAudio")]),
        .target(name: "SidetoneCore", dependencies: ["SidetoneRealtime"], path: "sidetone/Audio/Core"),
        .testTarget(name: "SidetoneTests", dependencies: ["SidetoneCore", "SidetoneRealtime"])
    ]
)
