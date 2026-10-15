// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "Stoplight",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(name: "Stoplight", path: "Sources/Stoplight")
    ],
    swiftLanguageModes: [.v5]
)
