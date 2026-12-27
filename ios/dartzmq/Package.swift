// swift-tools-version: 5.9

import Foundation
import PackageDescription

let packageRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().path

let package = Package(
    name: "dartzmq",
    platforms: [
        .iOS("13.0"),
    ],
    products: [
        // Must be dynamic: Dart only looks up the libzmq symbols at runtime, so
        // when linked statically into the app they are removed by dead code
        // stripping (release) or symbol stripping (archive).
        .library(name: "dartzmq", type: .dynamic, targets: ["dartzmq"]),
    ],
    dependencies: [
        .package(name: "FlutterFramework", path: "../FlutterFramework"),
    ],
    targets: [
        // Devices and simulators both use arm64, so their archives can only be
        // bundled together as an XCFramework. Flutter symlinks this package,
        // so it has to stay inside the package directory.
        .binaryTarget(name: "libzmq", path: "Frameworks/libzmq.xcframework"),
        .target(
            name: "dartzmq",
            dependencies: [
                "libzmq",
                .product(name: "FlutterFramework", package: "FlutterFramework"),
            ],
            path: "Sources/dartzmq",
            linkerSettings: [
                // Dart looks up libzmq symbols in the process at runtime, so
                // retain every symbol from the bundled archive. libzmq is the
                // only archive linked into this library.
                .unsafeFlags(["-Xlinker", "-all_load"]),
                .linkedLibrary("c++"),
            ]
        ),
    ]
)
