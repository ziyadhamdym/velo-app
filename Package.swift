// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Velo",
    defaultLocalization: "en",
    platforms: [
        .macOS("26.0")
    ],
    products: [
        .library(name: "VeloDomain", targets: ["VeloDomain"]),
        .library(name: "VeloPersistence", targets: ["VeloPersistence"]),
        .library(name: "VeloPlatform", targets: ["VeloPlatform"]),
        .library(name: "VeloAppUI", targets: ["VeloAppUI"]),
        .executable(name: "VeloApp", targets: ["VeloApp"]),
        .executable(name: "VeloLiveVerify", targets: ["VeloLiveVerify"])
    ],
    targets: [
        .target(
            name: "VeloDomain",
            path: "Sources/VeloDomain"
        ),
        .target(
            name: "VeloPersistence",
            dependencies: ["VeloDomain"],
            path: "Sources/VeloPersistence",
            linkerSettings: [
                .linkedLibrary("sqlite3")
            ]
        ),
        .target(
            name: "VeloPlatform",
            dependencies: ["VeloDomain", "VeloPersistence"],
            path: "Sources/VeloPlatform",
            linkerSettings: [
                .linkedFramework("ScreenCaptureKit"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("CoreMedia"),
                .linkedFramework("CoreVideo"),
                .linkedFramework("VideoToolbox"),
                .linkedFramework("CoreImage"),
                .linkedFramework("Metal"),
                .linkedFramework("Security"),
                .linkedFramework("Speech"),
                .linkedFramework("FoundationModels"),
                .linkedFramework("AppKit"),
                .linkedFramework("UserNotifications"),
                .linkedFramework("Carbon"),
                .linkedFramework("Network")
            ]
        ),
        .target(
            name: "VeloAppUI",
            dependencies: ["VeloDomain", "VeloPersistence", "VeloPlatform"],
            path: "Sources/VeloAppUI"
        ),
        .executableTarget(
            name: "VeloApp",
            dependencies: ["VeloDomain", "VeloPersistence", "VeloPlatform", "VeloAppUI"],
            path: "App/Sources"
        ),
        .executableTarget(
            name: "VeloLiveVerify",
            dependencies: ["VeloDomain", "VeloPlatform"],
            path: "Scripts/LiveDriveVerify"
        ),
        .testTarget(
            name: "VeloDomainTests",
            dependencies: ["VeloDomain"],
            path: "Tests/VeloDomainTests"
        ),
        .testTarget(
            name: "VeloIntegrationTests",
            dependencies: ["VeloDomain", "VeloPersistence", "VeloPlatform"],
            path: "Tests/VeloIntegrationTests"
        )
    ]
)
