// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "ErrandCore",
    platforms: [
        .iOS(.v18),
        .macOS(.v15),
    ],
    products: [
        .library(
            name: "ErrandCore",
            targets: ["ErrandCore"]
        ),
    ],
    targets: [
        .target(
            name: "ErrandCore"
        ),
        .testTarget(
            name: "ErrandCoreTests",
            dependencies: ["ErrandCore"]
        ),
    ]
)
