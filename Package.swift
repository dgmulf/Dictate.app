// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "Dictate",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(name: "Dictate"),
        .testTarget(name: "DictateTests", dependencies: ["Dictate"])
    ]
)
