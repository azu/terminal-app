// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "terminal-app",
    platforms: [.macOS(.v15)],
    targets: [
        .target(name: "CGVirtualDisplayPrivate", path: "Sources/CGVirtualDisplayPrivate"),
        .executableTarget(
            name: "terminal-app",
            dependencies: ["CGVirtualDisplayPrivate"],
            path: "Sources/terminal-app"
        ),
    ],
    swiftLanguageModes: [.v5]
)
