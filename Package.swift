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
            revision: "c9d084739bf5eca369034834a36995b162aafbdb"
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
