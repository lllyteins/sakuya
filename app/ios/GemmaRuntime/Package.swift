// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "GemmaRuntime",
    platforms: [
        .iOS("18.0"),
        .macOS(.v14),
    ],
    products: [
        .library(name: "GemmaRuntime", targets: ["GemmaRuntime"]),
        .executable(name: "GemmaBench", targets: ["GemmaBench"]),
    ],
    dependencies: [
        .package(url: "https://github.com/google-ai-edge/LiteRT-LM.git", exact: "0.21.0"),
    ],
    targets: [
        .target(
            name: "GemmaRuntime",
            dependencies: [
                .product(name: "LiteRTLM", package: "LiteRT-LM"),
            ]
        ),
        .executableTarget(
            name: "GemmaBench",
            dependencies: ["GemmaRuntime"]
        ),
        .testTarget(
            name: "GemmaRuntimeTests",
            dependencies: ["GemmaRuntime"]
        ),
    ]
)
