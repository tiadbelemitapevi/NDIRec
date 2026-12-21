// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "NDIRec",
    platforms: [.macOS(.v13)],
    targets: [
        .target(
            name: "CNDI",
            path: "Sources/CNDI"
        ),
        .executableTarget(
            name: "NDIRec",
            dependencies: ["CNDI"],
            path: "Sources/NDIRec",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("CoreMedia"),
                .linkedFramework("CoreVideo"),
                .linkedFramework("CoreImage"),
                .linkedFramework("VideoToolbox"),
                .linkedFramework("Accelerate"),
                .linkedFramework("Network"),
            ]
        ),
    ]
)
