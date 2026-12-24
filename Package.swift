// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "Tool4Everything",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .executable(name: "Tool4Everything", targets: ["Tool4Everything"])
    ],
    targets: [
        .executableTarget(
            name: "Tool4Everything",
            path: "Sources/Tool4Everything"
        )
    ]
)
