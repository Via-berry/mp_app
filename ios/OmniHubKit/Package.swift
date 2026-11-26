// swift-tools-version: 6.0
import PackageDescription

let package = Package(
  name: "OmniHubKit",
  platforms: [.iOS(.v16), .macOS(.v14)],
  products: [
    .library(name: "OmniHubKit", targets: ["OmniHubKit"])
  ],
  targets: [
    .target(
      name: "OmniHubKit",
      dependencies: []
    ),
    .testTarget(
      name: "OmniHubKitTests",
      dependencies: ["OmniHubKit"]
    ),
  ],
  swiftLanguageModes: [.v6]
)
