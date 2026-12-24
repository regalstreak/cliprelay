// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "clipboard-sync-mac",
    platforms: [.macOS(.v13)],
    products: [
        .executable(name: "ClipRelay", targets: ["ClipRelay"]),
        // Renamed to "cliprelay" when bundled (a product named "cliprelay" would collide
        // with "ClipRelay" on case-insensitive file systems).
        .executable(name: "cliprelay-cli", targets: ["ClipRelayCLI"])
    ],
    dependencies: [
        .package(url: "https://github.com/sparkle-project/Sparkle", from: "2.6.0")
    ],
    targets: [
        .executableTarget(
            name: "ClipRelay",
            dependencies: [
                .product(name: "Sparkle", package: "Sparkle"),
                "ClipRelayIPC"
            ],
            path: "Sources"
        ),
        .target(
            name: "ClipRelayIPC",
            path: "IPC"
        ),
        .executableTarget(
            name: "ClipRelayCLI",
            dependencies: ["ClipRelayIPC"],
            path: "CLI"
        ),
        .testTarget(
            name: "ClipRelayTests",
            dependencies: ["ClipRelay", "ClipRelayIPC"],
            path: "Tests/ClipRelayTests"
        )
    ]
)
