// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "airdrop-mcp",
    platforms: [.macOS(.v13)],
    targets: [
        .executableTarget(name: "airdrop-mcp", path: "Sources/airdrop-mcp")
    ]
)
