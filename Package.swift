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
            revision: "e80539dc614eda9fe7501dbd458ebef561b93f6d"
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
