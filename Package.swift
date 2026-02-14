// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "ai-memory-bank-native",
    platforms: [
        .macOS(.v13)
    ],
    products: [
        .executable(name: "ai-memory-bank-native", targets: ["App"])
    ],
    targets: [
        .executableTarget(
            name: "App",
            path: "Sources/App"
        )
    ]
)
