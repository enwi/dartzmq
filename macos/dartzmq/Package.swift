// swift-tools-version: 5.9

import Foundation
import PackageDescription

let packageRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().path

let package = Package(
    name: "dartzmq",
    platforms: [
        .macOS("11.0"),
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
        .target(
            name: "dartzmq",
            dependencies: [
                .product(name: "FlutterFramework", package: "FlutterFramework"),
            ],
            path: "Sources/dartzmq",
            linkerSettings: [
                // Flutter symlinks this package, so the archive has to stay inside
                // the package directory. Dart looks up libzmq symbols in the process
                // at runtime, so retain every symbol from the bundled archive.
                .unsafeFlags([
                    "-Xlinker", "-force_load",
                    "-Xlinker", "\(packageRoot)/Frameworks/libdartzmq.a",
                ]),
                .linkedLibrary("c++"),
            ]
        ),
    ]
)
