// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "Trace",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "TraceKit", targets: ["TraceKit"]),
        .executable(name: "Trace", targets: ["Trace"]),
    ],
    targets: [
        .target(name: "TraceKit"),
        .executableTarget(name: "Trace", dependencies: ["TraceKit"]),
        .testTarget(name: "TraceKitTests", dependencies: ["TraceKit"]),
    ]
)
