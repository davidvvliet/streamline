// swift-tools-version:5.10
import PackageDescription

let package = Package(
    name: "Streamline",
    platforms: [.macOS(.v14)],
    dependencies: [
        .package(url: "https://github.com/FluidInference/FluidAudio.git", from: "0.18.7")
    ],
    targets: [
        .executableTarget(
            name: "Streamline",
            dependencies: [.product(name: "FluidAudio", package: "FluidAudio")],
            path: "Sources/Streamline",
            linkerSettings: [.linkedLibrary("sqlite3")]
        )
    ]
)
