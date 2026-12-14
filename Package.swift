// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "MLPerfRunner",
    platforms: [.macOS(.v14)],
    products: [.executable(name: "MLPerfRunner", targets: ["MLPerfRunner"])],
    targets: [
        .target(name: "BenchmarkCore"),
        .executableTarget(
            name: "MLPerfRunner", dependencies: ["BenchmarkCore"],
            resources: [
                .copy("Resources/AppIcon.icns"), .copy("Resources/NOTICE.txt"),
                .copy("Resources/MLPerf-Client-LICENSE.txt"), .copy("Resources/runtime.json")
            ]
        ),
        .testTarget(name: "BenchmarkCoreTests", dependencies: ["BenchmarkCore"]),
        .testTarget(name: "MLPerfRunnerTests", dependencies: ["MLPerfRunner", "BenchmarkCore"])
    ]
)
