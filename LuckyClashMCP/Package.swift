// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "LuckyClashMCP",
    platforms: [.macOS(.v15)],
    products: [
        .executable(name: "luckyclash-mcp", targets: ["LuckyClashMCP"])
    ],
    targets: [
        .executableTarget(
            name: "LuckyClashMCP",
            path: "Sources/LuckyClashMCP"
        )
    ],
    swiftLanguageModes: [.v5]
)
