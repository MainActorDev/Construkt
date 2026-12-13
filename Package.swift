// swift-tools-version: 5.9

import PackageDescription

let package = Package(
    name: "Construkt",
    platforms: [.iOS(.v14)],
    products: [
        .library(name: "ConstruktKit", targets: ["ConstruktKit"]),
        .library(name: "ConstruktSwiftUI", targets: ["ConstruktSwiftUI"]),
        .library(name: "ConstruktTesting", targets: ["ConstruktTesting"]),
    ],
    targets: [
        .target(name: "ConstruktKit", path: "Sources/Construkt"),
        .target(
            name: "ConstruktSwiftUI",
            dependencies: ["ConstruktKit"],
            path: "Sources/ConstruktSwiftUI",
            swiftSettings: [.enableExperimentalFeature("StrictConcurrency")]
        ),
        .target(
            name: "ConstruktTesting",
            dependencies: ["ConstruktKit"],
            path: "Sources/ConstruktTesting",
            swiftSettings: [.enableExperimentalFeature("StrictConcurrency")]
        ),
        .testTarget(
            name: "ConstruktTests",
            dependencies: ["ConstruktKit", "ConstruktSwiftUI", "ConstruktTesting"]
        ),
    ],
    swiftLanguageVersions: [.v5]
)
