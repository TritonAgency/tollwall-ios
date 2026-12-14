// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "Tollwall",
    platforms: [
        .iOS(.v15),
        // macOS only so the non-UI core and its tests also build and run on a Mac host.
        .macOS(.v12),
    ],
    products: [
        .library(name: "Tollwall", targets: ["Tollwall"]),
    ],
    targets: [
        .target(
            name: "Tollwall",
            path: "Sources/Tollwall",
            resources: [.copy("PrivacyInfo.xcprivacy")]
        ),
        .testTarget(
            name: "TollwallTests",
            dependencies: ["Tollwall"],
            path: "Tests/TollwallTests",
            resources: [.copy("Resources")]
        ),
    ]
)
