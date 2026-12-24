// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "Lockgate",
    platforms: [.macOS(.v13), .iOS(.v16)],
    products: [
        .executable(name: "Lockgate", targets: ["LockgateApp"]),
        .executable(name: "lockgate-diagnostics", targets: ["LockgateDiagnostics"]),
        // iOS 应用（iOS/ 目录）只依赖这个库；其中仅 macOS 可用的部分用 #if os(macOS) 隔开。
        .library(name: "LockgateCore", targets: ["LockgateCore"])
    ],
    dependencies: [
        // 只有 macOS 应用用它检查和安装更新；iOS 应用与命令行工具不链接。
        .package(url: "https://github.com/sparkle-project/Sparkle", exact: "2.11.1")
    ],
    targets: [
        .target(name: "LockgateCore"),
        .executableTarget(name: "LockgateApp", dependencies: [
            "LockgateCore",
            .product(name: "Sparkle", package: "Sparkle", condition: .when(platforms: [.macOS]))
        ]),
        .executableTarget(name: "LockgateDiagnostics", dependencies: ["LockgateCore"]),
        .executableTarget(name: "LockgateFilter", dependencies: ["LockgateCore"]),
        .testTarget(name: "LockgateCoreTests", dependencies: ["LockgateCore"])
    ]
)
