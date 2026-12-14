// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "notetaked",
    platforms: [.macOS("26.0"), .iOS("26.0"), .watchOS("26.0")],
    products: [
        .library(name: "NotetakeCore", targets: ["NotetakeCore"]),
        .library(name: "NotetakeEngine", targets: ["NotetakeEngine"]),
        .executable(name: "notetaked", targets: ["notetaked"]),
    ],
    dependencies: [
        .package(url: "https://github.com/apple/swift-argument-parser", from: "1.5.0"),
        .package(url: "https://github.com/FluidInference/FluidAudio.git", exact: "0.15.7"),
    ],
    targets: [
        .target(name: "NotetakeCore"),
        .target(
            name: "NotetakeEngine",
            dependencies: [
                "NotetakeCore",
                .product(name: "FluidAudio", package: "FluidAudio"),
            ]
        ),
        .executableTarget(
            name: "notetaked",
            dependencies: [
                "NotetakeCore",
                "NotetakeEngine",
                .product(name: "FluidAudio", package: "FluidAudio"),
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
            ],
            exclude: ["Info.plist"]
        ),
        .testTarget(name: "NotetakeCoreTests", dependencies: ["NotetakeCore"]),
        .testTarget(
            name: "NotetakeEngineTests",
            dependencies: ["NotetakeEngine"],
            resources: [.copy("Fixtures")]
        ),
        .testTarget(name: "notetakedTests", dependencies: ["notetaked"]),
    ]
)
