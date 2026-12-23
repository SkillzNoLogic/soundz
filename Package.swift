// swift-tools-version:6.2
import PackageDescription

let package = Package(
    name: "Soundz",
    platforms: [.macOS(.v26)],
    targets: [
        .executableTarget(name: "Soundz"),
        .testTarget(name: "SoundzTests", dependencies: ["Soundz"]),
    ],
    swiftLanguageModes: [.v5]
)
