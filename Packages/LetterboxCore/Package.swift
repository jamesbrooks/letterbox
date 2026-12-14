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
        .package(url: "https://github.com/groue/GRDB.swift", from: "7.0.0"),
        .package(url: "https://github.com/scinfu/SwiftSoup", from: "2.7.0"),
        .package(url: "https://github.com/sersoft-gmbh/swift-smtp", from: "2.19.0"),
    ],
    targets: [
        .target(
            name: "LetterboxCore",
            dependencies: [
                .product(name: "TOMLDecoder", package: "TOMLDecoder"),
                .product(name: "GRDB", package: "GRDB.swift"),
                .product(name: "SwiftSoup", package: "SwiftSoup"),
                .product(name: "SwiftSMTP", package: "swift-smtp"),
            ],
            resources: [.copy("Resources/Themes"), .copy("Resources/config.toml")]
        ),
        .testTarget(name: "LetterboxCoreTests", dependencies: ["LetterboxCore"]),
    ]
)
