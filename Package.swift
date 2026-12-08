// swift-tools-version: 6.0
import PackageDescription

let package = Package(
  name: "FulmoAnalytics",
  platforms: [.iOS(.v17), .macOS(.v14)],
  products: [
    .library(name: "FulmoAnalytics", targets: ["FulmoAnalytics"])
  ],
  targets: [
    .target(
      name: "FulmoAnalytics",
      resources: [.copy("PrivacyInfo.xcprivacy")]
    ),
    .testTarget(
      name: "FulmoAnalyticsTests",
      dependencies: ["FulmoAnalytics"],
      exclude: ["Fixtures"]
    ),
  ],
  swiftLanguageModes: [.v6]
)
