// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "MagicMount",
    defaultLocalization: "en",
    platforms: [.macOS(.v14)],
    dependencies: [
        // Updates, signed with EdDSA. The only package besides Apple's own frameworks.
        .package(url: "https://github.com/sparkle-project/Sparkle", exact: "2.10.1"),
    ],
    targets: [
        .executableTarget(
            name: "MagicMount",
            dependencies: [.product(name: "Sparkle", package: "Sparkle")],
            path: "Sources/MagicMount",
            // Sparkle.framework sits in Contents/Frameworks of the app.
            linkerSettings: [.unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks"])]),
        .testTarget(name: "MagicMountTests", dependencies: ["MagicMount"], path: "Tests/MagicMountTests"),
    ]
)
