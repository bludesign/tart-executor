// swift-tools-version: 6.4
// The swift-tools-version declares the minimum version of Swift required to build this package.

import PackageDescription

let package = Package(
    name: "Logging",
    platforms: [.macOS(.v26)],
    products: [
        .library(name: "LoggingDomain", targets: [
            "LoggingDomain"
        ]),
        .library(name: "LoggingData", targets: [
            "LoggingData"
        ])
    ],
    dependencies: [
        .package(path: "../FileSystem")
    ],
    targets: [
        .target(name: "LoggingData", dependencies: [
            "LoggingDomain",
            .product(name: "FileSystemDomain", package: "FileSystem")
        ]),
        .target(name: "LoggingDomain")
    ]
)
