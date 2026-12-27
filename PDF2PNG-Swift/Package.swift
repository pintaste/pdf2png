// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "PDF2PNG",
    defaultLocalization: "en",
    platforms: [.macOS(.v13)],
    products: [.executable(name: "PDF2PNG", targets: ["PDF2PNG"])],
    targets: [
        .executableTarget(
            name: "PDF2PNG",
            path: "Sources",
            resources: [.process("Resources")],
            linkerSettings: [.linkedLibrary("z")]
        ),
        .testTarget(
            name: "PDF2PNGTests",
            dependencies: ["PDF2PNG"],
            path: "Tests"
        )
    ]
)
