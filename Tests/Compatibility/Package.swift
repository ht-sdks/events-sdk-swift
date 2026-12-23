// swift-tools-version:5.9
import PackageDescription

// Compile from the repository root with: swift build --package-path Tests/Compatibility
let package = Package(
    name: "LegacyConsumer",
    platforms: [
        .macOS(.v10_15), .iOS(.v13), .macCatalyst(.v13), .tvOS(.v12), .watchOS("7.1")
    ],
    dependencies: [.package(name: "Hightouch", path: "../..")],
    targets: [
        .target(
            name: "LegacyConsumer",
            dependencies: [
                .product(name: "Hightouch", package: "Hightouch"),
                .product(name: "HightouchPush", package: "Hightouch")
            ],
            path: "Sources"
        )
    ]
)
