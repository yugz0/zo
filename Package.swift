// swift-tools-version:5.10
import PackageDescription

let package = Package(
    name: "HeyZo",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(
            name: "HeyZo",
            path: "Sources/HeyZo",
            linkerSettings: [
                .linkedFramework("Carbon"),
                .linkedFramework("ScreenCaptureKit"),
                .linkedFramework("Speech"),
                .linkedFramework("AVFoundation"),
            ]
        )
    ]
)
