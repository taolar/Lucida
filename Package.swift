// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "Lucida",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "LucidaCore", targets: ["LucidaCore"]),
        .executable(name: "Lucida", targets: ["Lucida"]),
        .executable(name: "LucidaPhotosHelper", targets: ["LucidaPhotosHelper"]),
    ],
    targets: [
        .target(
            name: "LucidaCore",
            linkerSettings: [
                .linkedLibrary("sqlite3"),
                .linkedFramework("Metal"),
                .linkedFramework("ImageIO"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("Photos"),
                .linkedFramework("IOKit"),
                .linkedFramework("AppKit"),
            ]
        ),
        .executableTarget(
            name: "Lucida",
            dependencies: ["LucidaCore"]
        ),
        .executableTarget(
            name: "LucidaPhotosHelper",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("ApplicationServices"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("ImageIO"),
            ]
        ),
        .testTarget(
            name: "LucidaCoreTests",
            dependencies: ["LucidaCore"]
        ),
    ]
)
