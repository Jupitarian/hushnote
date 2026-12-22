// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "Hushnote",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .executable(name: "Hushnote", targets: ["Hushnote"])
    ],
    targets: [
        .target(
            name: "HushnoteObjC",
            path: "HushnoteObjC",
            publicHeadersPath: "include"
        ),
        .executableTarget(
            name: "Hushnote",
            dependencies: ["HushnoteObjC"],
            path: "Hushnote",
            exclude: ["Info.plist"],
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("ApplicationServices"),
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
