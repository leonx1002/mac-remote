// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "MacRemoteHost",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .executable(name: "MacRemoteHost", targets: ["MacRemoteHost"])
    ],
    dependencies: [
        .package(url: "https://github.com/stasel/WebRTC.git", exact: "159.0.0")
    ],
    targets: [
        .target(
            name: "CArgon2",
            path: "Sources/CArgon2",
            publicHeadersPath: "include",
            cSettings: [
                .headerSearchPath("."),
                .headerSearchPath("blake2")
            ]
        ),
        .executableTarget(
            name: "MacRemoteHost",
            dependencies: [
                "CArgon2",
                .product(name: "WebRTC", package: "WebRTC")
            ],
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("ScreenCaptureKit"),
                .linkedFramework("VideoToolbox"),
                .linkedFramework("CoreMedia"),
                .linkedFramework("CoreVideo"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("ApplicationServices"),
                .linkedFramework("Network"),
                .linkedFramework("Security"),
                .linkedFramework("SystemConfiguration"),
                .linkedFramework("IOKit")
            ]
        )
    ]
)
