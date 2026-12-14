// swift-tools-version: 6.4
import PackageDescription

let package = Package(
    name: "LetterboxCore",
    platforms: [.macOS(.v27), .iOS(.v27)],
    products: [
        .library(name: "LetterboxCore", targets: ["LetterboxCore"]),
    ],
    dependencies: [
        .package(url: "https://github.com/dduan/TOMLDecoder", from: "0.4.0"),
    ],
    targets: [
        .target(
            name: "LetterboxCore",
            dependencies: [.product(name: "TOMLDecoder", package: "TOMLDecoder")],
            resources: [.copy("Resources/Themes"), .copy("Resources/config.toml")]
        ),
        .testTarget(name: "LetterboxCoreTests", dependencies: ["LetterboxCore"]),
    ]
)
