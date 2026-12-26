// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "orda-swift",
    platforms: [.macOS(.v12), .iOS(.v15), .tvOS(.v15), .watchOS(.v8)],
    products: [.library(name: "Orda", targets: ["Orda"])],
    dependencies: [
        // Only used where Apple's CryptoKit does not exist.
        .package(url: "https://github.com/apple/swift-crypto.git", from: "3.0.0")
    ],
    targets: [
        .target(
            name: "Orda",
            dependencies: [.product(name: "Crypto", package: "swift-crypto", condition: .when(platforms: [.linux, .windows, .android]))],
            swiftSettings: [.enableExperimentalFeature("StrictConcurrency")]),
        .testTarget(name: "OrdaTests", dependencies: ["Orda"], resources: [.copy("spec")]),
    ]
)
