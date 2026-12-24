// swift-tools-version:5.10
import PackageDescription

let package = Package(
    name: "OrthoWalkKit",
    platforms: [.iOS(.v17), .macOS(.v14)], // macOS only so the tests run without a phone.
    products: [.library(name: "OrthoWalkKit", targets: ["OrthoWalkKit"])],
    targets: [
        .target(
            name: "OrthoWalkKit",
            // Meshing every camera frame is far too slow without optimisation, even while debugging.
            swiftSettings: [.unsafeFlags(["-O"], .when(configuration: .debug))],
            linkerSettings: [.linkedLibrary("z")]
        ),
        .testTarget(name: "OrthoWalkKitTests", dependencies: ["OrthoWalkKit"]),
    ]
)
