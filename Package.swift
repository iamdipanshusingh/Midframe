// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Midframe",
    platforms: [.macOS("26.0")],
    products: [
        .executable(name: "Midframe", targets: ["Midframe"]),
    ],
    targets: [
        // Pure timing and decision logic, free of Apple media frameworks so it can be unit tested.
        .target(name: "MidframeCore"),
        // The app: capture, frame generation, rendering and UI.
        .executableTarget(
            name: "Midframe",
            dependencies: ["MidframeCore"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .testTarget(name: "MidframeCoreTests", dependencies: ["MidframeCore"]),
    ]
)
