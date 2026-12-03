// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "NexPdfCloud",
    platforms: [.macOS(.v12), .iOS(.v15)],
    products: [
        .library(name: "NexPdfCloud", targets: ["NexPdfCloud"]),
    ],
    targets: [
        .target(name: "NexPdfCloud"),
        .testTarget(name: "NexPdfCloudTests", dependencies: ["NexPdfCloud"]),
    ]
)
