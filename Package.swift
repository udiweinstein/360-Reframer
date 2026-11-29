// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "Reframer360",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(
            name: "Reframer360",
            path: "Sources/Reframer360"
        )
    ]
)
