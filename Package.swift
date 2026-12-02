// swift-tools-version: 5.9

import PackageDescription

let package = Package(
    name: "RefermateAttribution",
    platforms: [
        .iOS(.v16),
        .macOS(.v13),
    ],
    products: [
        .library(
            name: "RefermateAttribution",
            targets: ["RefermateAttribution"]
        ),
    ],
    targets: [
        .target(
            name: "RefermateAttribution",
            resources: [
                .process("PrivacyInfo.xcprivacy"),
            ]
        ),
        .testTarget(
            name: "RefermateAttributionTests",
            dependencies: ["RefermateAttribution"],
            resources: [
                .copy("Resources/contract-vectors.json"),
            ]
        ),
    ]
)
