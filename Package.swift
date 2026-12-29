// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "SnipGo",
    platforms: [.macOS(.v15)],
    targets: [
        // 逐像素的计算在调试版里慢几十倍。测试也按优化后的代码跑，和发布版一致
        .target(name: "SnipCore", path: "Sources/SnipCore", swiftSettings: [.unsafeFlags(["-O"], .when(configuration: .debug))]),
        .executableTarget(name: "SnipGo", dependencies: ["SnipCore"], path: "Sources/SnipGo"),
        .testTarget(name: "SnipGoTests", dependencies: ["SnipGo"]),
        .testTarget(name: "SnipCoreTests", dependencies: ["SnipCore"], path: "Tests/SnipCoreTests"),
    ],
    swiftLanguageModes: [.v5]
)
