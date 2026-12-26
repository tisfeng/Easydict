// swift-tools-version:5.1
import PackageDescription

let package = Package(
    name: "BuildTools",
    platforms: [.macOS(.v10_11)],
    dependencies: [
        .package(url: "https://github.com/nicklockwood/SwiftFormat", from: "0.64.7"),
    ],
    targets: [.target(name: "BuildTools", path: "", exclude: ["setup-team.sh"])]
)
