// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "tallowlamp",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "Tallowlamp", targets: ["Tallowlamp"]),
        .executable(name: "tallowlamp", targets: ["TallowlampCLI"]),
        .executable(name: "lampfuzz", targets: ["LampFuzz"]),
    ],
    targets: [
        .target(name: "Tallowlamp", swiftSettings: [.unsafeFlags(["-enforce-exclusivity=unchecked"])]),
        .executableTarget(name: "TallowlampCLI", dependencies: ["Tallowlamp"]),
        .executableTarget(name: "LampFuzz"),
        .testTarget(name: "TallowlampTests", dependencies: ["Tallowlamp"]),
    ],
    swiftLanguageModes: [.v6]
)
