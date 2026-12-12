// swift-tools-version: 6.4
// The swift-tools-version declares the minimum version of Swift required to build this package.

import PackageDescription

let package = Package(
    name: "VirtualMachine",
    platforms: [.macOS(.v26)],
    products: [
        .library(name: "VirtualMachineData", targets: [
            "VirtualMachineData"
        ]),
        .library(name: "VirtualMachineDomain", targets: [
            "VirtualMachineDomain"
        ])
    ],
    dependencies: [
        .package(path: "../GitHub"),
        .package(path: "../Logging"),
        .package(path: "../Shell"),
        .package(path: "../SSH")
    ],
    targets: [
        .target(name: "VirtualMachineData", dependencies: [
            "VirtualMachineDomain",
            .product(name: "LoggingDomain", package: "Logging"),
            .product(name: "ShellDomain", package: "Shell"),
            .product(name: "SSHDomain", package: "SSH")
        ]),
        .target(name: "VirtualMachineDomain", dependencies: [
            .product(name: "GitHubDomain", package: "GitHub"),
            .product(name: "LoggingDomain", package: "Logging"),
            .product(name: "SSHDomain", package: "SSH")
        ]),
        .testTarget(name: "VirtualMachineDataTests", dependencies: [
            "VirtualMachineData",
            "VirtualMachineDomain",
            .product(name: "GitHubDomain", package: "GitHub"),
            .product(name: "LoggingDomain", package: "Logging"),
            .product(name: "ShellData", package: "Shell"),
            .product(name: "ShellDomain", package: "Shell"),
            .product(name: "SSHDomain", package: "SSH")
        ])
    ],
    swiftLanguageModes: [.v5]
)
