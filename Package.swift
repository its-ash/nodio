// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "VoxType",
    platforms: [.macOS("13.3")],
    targets: [
        .binaryTarget(
            name: "whisper",
            url: "https://github.com/ggml-org/whisper.cpp/releases/download/v1.9.2/whisper-v1.9.2-xcframework.zip",
            checksum: "af74fed13ea7f2d5ca2a39d9f58ec177713fafd7cab63aef4e27b79f3ceca80b"
        ),
        .executableTarget(
            name: "VoxType",
            dependencies: ["whisper"],
            path: "VoxType",
            exclude: ["Info.plist", "README.md", "Nodio.entitlements", "Resources/AppIcon.png", "Resources/AppIcon.svg"],
            resources: [.copy("Resources/mic.svg"), .copy("AppIcon.icns")],
            linkerSettings: [
                .linkedFramework("Cocoa"),
                .linkedFramework("SwiftUI"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("Accelerate"),
                .linkedFramework("ApplicationServices"),
                .linkedFramework("Carbon"),
                .linkedFramework("CoreAudio"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("IOKit"),
                .unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks"]),
            ]
        ),
        .testTarget(
            name: "VoxTypeTests",
            dependencies: ["VoxType"]
        ),
    ]
)