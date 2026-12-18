// swift-tools-version: 6.4
// The swift-tools-version declares the minimum version of Swift required to build this package.

import PackageDescription

let package = Package(
    name: "SSH",
    platforms: [.macOS(.v26)],
    products: [
        .library(name: "SSHData", targets: [
            "SSHData"
        ]),
        .library(name: "SSHDomain", targets: [
            "SSHDomain"
        ])
    ],
    dependencies: [
        .package(path: "../Logging"),
        .package(url: "https://github.com/apple/swift-nio.git", from: "2.106.1"),
        // Require the CVE-2026-43798 fix on Citadel's 0.3.x dependency line.
        .package(url: "https://github.com/Wellz26/swift-nio-ssh.git", .upToNextMinor(from: "0.3.8")),
        .package(url: "https://github.com/orlandos-nl/Citadel", exact: "0.12.1")
    ],
    targets: [
        .target(name: "SSHData", dependencies: [
            "SSHDomain",
            "Citadel",
            .product(name: "NIOCore", package: "swift-nio"),
            .product(name: "NIOPosix", package: "swift-nio"),
            .product(name: "NIOSSH", package: "swift-nio-ssh"),
            .product(name: "LoggingDomain", package: "Logging")
        ]),
        .target(name: "SSHDomain"),
        .testTarget(name: "SSHDataTests", dependencies: [
            "SSHData",
            "SSHDomain",
            .product(name: "LoggingDomain", package: "Logging"),
            .product(name: "NIOCore", package: "swift-nio"),
            .product(name: "NIOPosix", package: "swift-nio"),
            .product(name: "NIOSSH", package: "swift-nio-ssh")
        ])
    ]
)
