// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "OrangeBeam",
    platforms: [
        .macOS(.v13),
    ],
    products: [
        .library(name: "OrangeBeamCore", targets: ["OrangeBeamCore"]),
        .executable(name: "orange-beam", targets: ["OrangeBeamApp"]),
    ],
    targets: [
        .target(
            name: "OrangeBeamCore",
            path: "Sources/OrangeBeamCore"
        ),
        .target(
            name: "OrangeBeamAppKit",
            dependencies: ["OrangeBeamCore"],
            path: "Sources/OrangeBeamApp",
            resources: [.process("Resources")],
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("ApplicationServices"),
                .linkedFramework("AudioToolbox"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("Carbon"),
                .linkedFramework("CoreAudio"),
                .linkedFramework("CoreBluetooth"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("CoreImage"),
                .linkedFramework("CoreMedia"),
                .linkedFramework("IOKit"),
                .linkedFramework("QuartzCore"),
                .linkedFramework("ScreenCaptureKit"),
            ]
        ),
        .executableTarget(
            name: "OrangeBeamApp",
            dependencies: ["OrangeBeamAppKit"],
            path: "Sources/OrangeBeamAppMain"
        ),
        .executableTarget(
            name: "OrangeBeamCoreTests",
            dependencies: ["OrangeBeamCore"],
            path: "Tests/OrangeBeamCoreTests"
        ),
        .executableTarget(
            name: "OrangeBeamAppTests",
            dependencies: ["OrangeBeamAppKit", "OrangeBeamCore"],
            path: "Tests/OrangeBeamAppTests"
        ),
    ]
)
