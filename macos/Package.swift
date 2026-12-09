// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "RAGStudio",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(name: "RAGStudioCore", targets: ["RAGStudioCore"]),
        .executable(name: "RAGStudio", targets: ["RAGStudio"])
    ],
    targets: [
        .target(
            name: "RAGStudioCore",
            path: "Sources/RAGStudioCore"
        ),
        .executableTarget(
            name: "RAGStudio",
            dependencies: ["RAGStudioCore"],
            path: "Sources/RAGStudio"
        ),
        .testTarget(
            name: "RAGStudioTests",
            dependencies: ["RAGStudioCore"],
            path: "Tests/RAGStudioTests"
        )
    ]
)
