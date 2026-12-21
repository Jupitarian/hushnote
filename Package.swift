// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "Subvox",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .executable(name: "Subvox", targets: ["Subvox"])
    ],
    targets: [
        .executableTarget(
            name: "Subvox",
            path: "Subvox",
            exclude: ["Info.plist"],
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("SwiftUI"),
                .linkedFramework("CoreAudio"),
                .linkedFramework("CoreMedia"),
                .linkedFramework("CoreVideo"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("Vision"),
                .linkedFramework("QuartzCore")
            ]
        )
    ]
)
