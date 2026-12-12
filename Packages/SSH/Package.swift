// swift-tools-version: 5.10
// The swift-tools-version declares the minimum version of Swift required to build this package.

import PackageDescription

let package = Package(
    name: "SSH",
    platforms: [.macOS(.v13)],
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
        .package(url: "https://github.com/apple/swift-nio.git", from: "2.106.0"),
        // Mirror Citadel's dependency to Wellz26 for the CVE-2026-43798 fix in 0.3.8.
        .package(url: "https://github.com/Joannis/swift-nio-ssh.git", .upToNextMinor(from: "0.3.8")),
        .package(url: "https://github.com/orlandos-nl/Citadel", .upToNextMinor(from: "0.7.5"))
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
