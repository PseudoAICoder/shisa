// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "shisa",
    platforms: [.macOS("27.0")],
    products: [
        .executable(name: "shisa", targets: ["shisa"]),
        .executable(name: "shisad", targets: ["shisad"]),
        .library(name: "ShisaCore", targets: ["ShisaCore"]),
        .library(name: "ShisaApple", targets: ["ShisaApple"]),
        .library(name: "ShisaXPC", targets: ["ShisaXPC"]),
        .library(name: "ShisaClient", targets: ["ShisaClient"]),
        .library(name: "ShisaAppKit", targets: ["ShisaAppKit"]),
        .library(name: "ShisaFSProtocol", targets: ["ShisaFSProtocol"]),
        .library(name: "ShisaDaemonKit", targets: ["ShisaDaemonKit"]),
        .library(name: "ShisaRelease", targets: ["ShisaRelease"]),
        .executable(name: "shisa-verify-release", targets: ["shisa-verify-release"]),
        .executable(name: "shisa-release", targets: ["shisa-release"]),
    ],
    dependencies: [
        .package(url: "https://github.com/apple/swift-argument-parser", from: "1.5.0"),
    ],
    targets: [
        .target(name: "ShisaFSProtocol"),
        .target(name: "ShisaCore", dependencies: ["ShisaFSProtocol"]),
        .target(name: "ShisaDial"),
        .target(name: "ShisaApple", dependencies: ["ShisaDial", "ShisaCore"]),
        .target(name: "ShisaXPC", dependencies: ["ShisaCore", "ShisaFSProtocol"]),
        .target(name: "ShisaClient", dependencies: ["ShisaFSProtocol", "ShisaCore", "ShisaXPC"]),
        .target(name: "ShisaAppKit", dependencies: ["ShisaDial", "ShisaClient", "ShisaCore", "ShisaRelease"]),
        .executableTarget(
            name: "shisa",
            dependencies: [
                "ShisaClient", "ShisaCore", "ShisaRelease",
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
            ]
        ),
        .target(name: "ShisaControl", dependencies: ["ShisaCore", "ShisaApple"]),
        .target(
            name: "ShisaDaemonKit",
            dependencies: ["ShisaCore", "ShisaApple", "ShisaControl", "ShisaXPC", "ShisaFSProtocol"],
            path: "Sources/shisad"
        ),
        .executableTarget(name: "shisad", dependencies: ["ShisaDaemonKit"], path: "Sources/shisad-main"),
        .executableTarget(name: "shisa-testvault", dependencies: ["ShisaCore", "ShisaApple", "ShisaXPC"]),
        .executableTarget(
            name: "shisa-conformance",
            dependencies: ["ShisaCore", "ShisaControl", "ShisaClient"],
            path: "Tests/ConformanceDriver"
        ),
        .target(name: "ShisaRelease"),
        .executableTarget(name: "shisa-verify-release", dependencies: ["ShisaRelease"]),
        .executableTarget(
            name: "shisa-release",
            dependencies: ["ShisaRelease", .product(name: "ArgumentParser", package: "swift-argument-parser")]
        ),
        .target(name: "ShisaTestSupport", dependencies: ["ShisaCore"], path: "Tests/ShisaTestSupport"),
        .testTarget(name: "ShisaReleaseTests", dependencies: ["ShisaRelease"], resources: [.copy("Vectors")]),
        .testTarget(name: "ShisaCoreTests", dependencies: ["ShisaTestSupport", "ShisaCore", "ShisaFSProtocol"]),
        .testTarget(name: "ShisaAppleTests", dependencies: ["ShisaApple"]),
        .testTarget(name: "ShisaControlTests", dependencies: ["ShisaCore", "ShisaApple", "ShisaControl", "ShisaXPC"]),
        .testTarget(name: "ShisaDaemonKitTests", dependencies: ["ShisaDaemonKit", "ShisaCore"]),
        .testTarget(name: "ShisaXPCTests", dependencies: ["ShisaCore", "ShisaFSProtocol", "ShisaXPC"]),
        .testTarget(name: "ShisaClientTests", dependencies: ["ShisaTestSupport", "ShisaClient", "ShisaCore"]),
        .testTarget(name: "ShisaAppKitTests", dependencies: ["ShisaDial", "ShisaTestSupport", "ShisaAppKit", "ShisaClient", "ShisaCore"]),
        .testTarget(name: "ShisaCLITests", dependencies: ["ShisaTestSupport", "ShisaClient", "ShisaCore", "ShisaControl", "ShisaXPC", "ShisaRelease", "shisa"]),
        .testTarget(name: "ShisadIntegrationTests", dependencies: ["ShisaCore", "ShisaXPC", "shisa-testvault"]),
    ]
)
