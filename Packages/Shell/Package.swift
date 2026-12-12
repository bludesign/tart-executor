// swift-tools-version: 6.4
// The swift-tools-version declares the minimum version of Swift required to build this package.

import PackageDescription

let package = Package(
    name: "Shell",
    platforms: [.macOS(.v26)],
    products: [
        .library(name: "ShellData", targets: [
            "ShellData"
        ]),
        .library(name: "ShellDomain", targets: [
            "ShellDomain"
        ])
    ],
    targets: [
        .target(name: "ShellDomain"),
        .target(name: "ShellData", dependencies: [
            "ShellDomain"
        ]),
        .testTarget(name: "ShellDataTests", dependencies: ["ShellData"])
    ]
)
