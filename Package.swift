// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "DabMix",
    platforms: [
        .iOS(.v15),
        .macOS(.v13)
    ],
    products: [
        .library(name: "DabMix", targets: ["DabMix"])
    ],
    dependencies: [
        .package(
            url: "https://github.com/dabaz-official/DabPlayer.git",
            revision: "59203ee8405980aa7e9d15374059069580d21471"
        )
    ],
    targets: [
        .target(
            name: "DabMix",
            dependencies: [
                .product(name: "DabPlayer", package: "DabPlayer")
            ],
            path: "Sources/DabMix"
        ),
        .testTarget(
            name: "DabMixTests",
            dependencies: ["DabMix"],
            path: "Tests/DabMixTests"
        )
    ]
)
