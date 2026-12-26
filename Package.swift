// swift-tools-version: 6.0

import PackageDescription

let package = Package(
    name: "Bear",
    defaultLocalization: "en",
    platforms: [
        .macOS(.v14)
    ],
    dependencies: [
        .package(url: "https://github.com/sparkle-project/Sparkle", exact: "2.11.1")
    ],
    targets: [
        .target(
            name: "BearCore",
            path: "Sources/BearCore",
            resources: [
                .process("Localization")
            ]
        ),
        .executableTarget(
            name: "BearApp",
            dependencies: [
                "BearCore",
                .product(name: "Sparkle", package: "Sparkle")
            ],
            path: "Sources",
            // scripts/build.py packages the app icon before signing.
            exclude: ["BearCore", "Resources/AppIcon.icon", "Resources/AppIcon.icns"],
            resources: [.copy("Resources/MenuBar")]
        ),
        .testTarget(
            name: "BearTests",
            dependencies: ["BearApp", "BearCore"],
            path: "Tests/AppTests"
        )
    ]
)
