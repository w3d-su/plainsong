// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "MarkdownCore",
    platforms: [.macOS(.v14), .iOS("26.0")],
    products: [
        .library(name: "MarkdownCore", targets: ["MarkdownCore"]),
    ],
    dependencies: [
        .package(url: "https://github.com/jpsim/Yams.git", exact: "6.2.2"),
    ],
    targets: [
        .target(name: "SourceTextBuffers"),
        .target(
            name: "MarkdownCore",
            dependencies: [
                "SourceTextBuffers",
                .product(name: "Yams", package: "Yams"),
            ]
        ),
        .testTarget(
            name: "MarkdownCoreTests",
            dependencies: ["MarkdownCore"]
        ),
    ],
    swiftLanguageModes: [.v6]
)
