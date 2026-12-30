// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "SimpleRecord",
    platforms: [.macOS(.v15)],
    products: [
        .executable(name: "SimpleRecord", targets: ["SimpleRecord"]),
        .library(name: "SimpleRecordKit", targets: ["SimpleRecordKit"]),
    ],
    targets: [
        // Pure Swift (Foundation only): layouts, springs, smart zoom, settings.
        .target(name: "SimpleRecordKit"),
        // Capture, Metal compositor, writer, recorder, exporter.
        .target(
            name: "SimpleRecordEngine",
            dependencies: ["SimpleRecordKit"],
            linkerSettings: [
                .linkedFramework("ScreenCaptureKit"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("CoreMedia"),
                .linkedFramework("CoreVideo"),
                .linkedFramework("Metal"),
                .linkedFramework("QuartzCore"),
            ]
        ),
        .executableTarget(
            name: "SimpleRecord",
            dependencies: ["SimpleRecordKit", "SimpleRecordEngine"]
        ),
        .testTarget(name: "SimpleRecordKitTests", dependencies: ["SimpleRecordKit"]),
        .testTarget(name: "SimpleRecordEngineTests", dependencies: ["SimpleRecordEngine", "SimpleRecordKit"]),
    ],
    swiftLanguageModes: [.v5]
)
