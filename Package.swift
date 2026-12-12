// swift-tools-version: 6.4
// The swift-tools-version declares the minimum version of Swift required to build this package.

import PackageDescription

let package = Package(
    name: "tart",
    platforms: [
        .macOS(.v26)
    ],
    products: [
        .executable(name: "tart-router", targets: ["TartRouter"]),
        .executable(name: "tart-executor", targets: ["TartExecutor"])
    ],
    dependencies: [
        .package(path: "Packages/EnvironmentSettings"),
        .package(path: "Packages/RouterApp"),
        .package(path: "Packages/ExecutorApp"),
        .package(url: "https://github.com/SimplyDanny/SwiftLintPlugins", exact: "0.65.1")
    ],
    targets: [
        .executableTarget(
            name: "TartRouter",
            dependencies: [
                .product(name: "EnvironmentSettings", package: "EnvironmentSettings"),
                .product(name: "RouterApp", package: "RouterApp")
            ],
            path: "tart-router",
            plugins: [.plugin(name: "SwiftLintBuildToolPlugin", package: "SwiftLintPlugins")]
        ),

        .executableTarget(
            name: "TartExecutor",
            dependencies: [
                .product(name: "EnvironmentSettings", package: "EnvironmentSettings"),
                .product(name: "ExecutorApp", package: "ExecutorApp")
            ],
            path: "tart-executor",
            plugins: [.plugin(name: "SwiftLintBuildToolPlugin", package: "SwiftLintPlugins")]
        )
    ]
)
