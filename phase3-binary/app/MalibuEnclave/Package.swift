// swift-tools-version: 6.0
import PackageDescription

// Private chat for iOS and macOS: verifies Malibu's enclave on the device and
// encrypts only to the key that enclave holds. No third-party dependencies.
let package = Package(
    name: "MalibuEnclave",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [
        .library(name: "MalibuEnclave", targets: ["MalibuEnclave"])
    ],
    targets: [
        // Symlinks to phase3-binary/Sources/MacProviderCore/EHBP, so iOS and the
        // Mac provider compile the same encryption code. It does not verify the
        // enclave, so it is not a product: apps use MalibuEnclave.
        .target(
            name: "MalibuEHBP",
            swiftSettings: [
                .swiftLanguageMode(.v5),
                .enableExperimentalFeature("StrictConcurrency"),
            ]
        ),
        .target(name: "MalibuEnclave", dependencies: ["MalibuEHBP"]),
        .testTarget(
            name: "MalibuEnclaveTests",
            dependencies: ["MalibuEnclave", "MalibuEHBP"],
            resources: [.copy("Vectors")]
        ),
    ]
)
