// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "BiliSaveCore",
    platforms: [
        .iOS(.v17),
        .macOS(.v13)
    ],
    products: [
        .library(name: "BiliSaveCore", targets: ["BiliSaveCore"])
    ],
    targets: [
        .target(
            name: "BiliSaveCore",
            path: "Sources/BiliSaveCore"
        ),
        .testTarget(
            name: "BiliSaveCoreTests",
            dependencies: ["BiliSaveCore"],
            path: "Tests/BiliSaveCoreTests"
        )
    ]
)
