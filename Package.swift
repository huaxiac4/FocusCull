// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "FocusCull",
    defaultLocalization: "zh-Hans",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(
            name: "FocusCullCore",
            targets: ["FocusCullCore"]
        ),
        .executable(
            name: "FocusCull",
            targets: ["FocusCull"]
        ),
        .executable(
            name: "focuscull-tool",
            targets: ["FocusCullTool"]
        ),
        .executable(
            name: "focuscull-bench",
            targets: ["FocusCullBench"]
        )
    ],
    targets: [
        .target(
            name: "FocusCullCore",
            path: "Sources/FocusCullCore",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        ),
        .executableTarget(
            name: "FocusCull",
            dependencies: ["FocusCullCore"],
            path: "Sources/FocusCull",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        ),
        .executableTarget(
            name: "FocusCullTool",
            dependencies: ["FocusCullCore"],
            path: "Sources/FocusCullTool",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        ),
        .executableTarget(
            name: "FocusCullBench",
            dependencies: ["FocusCullCore"],
            path: "Sources/FocusCullBench",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        ),
        .testTarget(
            name: "FocusCullCoreTests",
            dependencies: ["FocusCullCore"],
            path: "Tests/FocusCullCoreTests",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        )
    ],
    swiftLanguageModes: [.v5]
)
