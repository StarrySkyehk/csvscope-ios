// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "CSVScopeCore",
    platforms: [
        .iOS(.v17),
        .macOS(.v14)
    ],
    products: [
        .library(
            name: "CSVScopeCore",
            targets: ["CSVScopeCore"]
        )
    ],
    targets: [
        .target(
            name: "CSVScopeCore",
            path: "Sources/CSVScopeCore"
        ),
        .testTarget(
            name: "CSVScopeCoreTests",
            dependencies: ["CSVScopeCore"],
            path: "Tests/CSVScopeCoreTests"
        )
    ]
)
