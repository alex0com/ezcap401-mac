// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "EzcapKit",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "EzcapKit", targets: ["EzcapKit"])
    ],
    targets: [
        .target(name: "EzcapKit"),
        .testTarget(
            name: "EzcapKitTests",
            dependencies: ["EzcapKit"],
            resources: [.copy("Fixtures")]
        ),
    ]
)
