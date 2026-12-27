// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "DiskShelf",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(name: "DiskShelfCore", targets: ["DiskShelfCore"]),
        .executable(name: "DiskShelf", targets: ["DiskShelf"])
    ],
    targets: [
        .target(
            name: "CCurl",
            path: "Sources/CCurl",
            publicHeadersPath: "include",
            linkerSettings: [.linkedLibrary("curl")]
        ),
        .target(
            name: "CNetFS",
            path: "Sources/CNetFS",
            publicHeadersPath: "include",
            linkerSettings: [.linkedFramework("NetFS"), .linkedFramework("CoreFoundation")]
        ),
        .target(
            name: "DiskShelfCore",
            dependencies: ["CCurl", "CNetFS"],
            linkerSettings: [
                .linkedLibrary("sqlite3"),
                .linkedLibrary("curl"),
                .linkedFramework("Security")
            ]
        ),
        .executableTarget(
            name: "DiskShelf",
            dependencies: ["DiskShelfCore"]
        ),
        .testTarget(
            name: "DiskShelfCoreTests",
            dependencies: ["DiskShelfCore", "CCurl", "DiskShelf"]
        )
    ]
)
