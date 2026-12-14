// swift-tools-version: 6.0

import PackageDescription

let package = Package(
    name: "TaskTick",
    defaultLocalization: "en",
    platforms: [
        .macOS(.v14)
    ],
    targets: [
        .target(
            name: "TaskTickCore",
            path: "Sources/TaskTickCore",
            resources: [
                .process("Localization")
            ]
        ),
        .executableTarget(
            name: "TaskTickApp",
            dependencies: [
                "TaskTickCore"
            ],
            path: "Sources",
            // scripts/build.py packages the app icon before signing.
            exclude: ["TaskTickCore", "Resources/AppIcon.icon", "Resources/AppIcon.icns"],
            resources: [.copy("Resources/MenuBar")]
        ),
        .testTarget(
            name: "TaskTickTests",
            dependencies: ["TaskTickApp", "TaskTickCore"],
            path: "Tests/AppTests"
        )
    ]
)
