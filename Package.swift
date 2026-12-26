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
            revision: "6740e5ce1a99c2c19cff12f2f57f7d2d998ce651"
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
