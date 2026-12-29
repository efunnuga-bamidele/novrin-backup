// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "novrin-backup",
    platforms: [.macOS(.v14)],
    dependencies: [.package(path: "../../novrin-kit")],
    targets: [
        // Fast also in a debug build: the tests move a lot of data
        .target(name: "BackupCore", swiftSettings: [.unsafeFlags(["-O"], .when(configuration: .debug))]),
        // Only for the tests: a program of its own that can be killed in the middle of its work. It is not in the app
        .executableTarget(name: "BackupProbe", dependencies: ["BackupCore"]),
        .executableTarget(name: "NovrinBackup", dependencies: [
            "BackupCore", .product(name: "NovrinKit", package: "novrin-kit"), .product(name: "NovrinUI", package: "novrin-kit"),
        ]),
        .testTarget(name: "BackupCoreTests", dependencies: ["BackupCore", "BackupProbe"]),
        .testTarget(name: "NovrinBackupTests", dependencies: ["NovrinBackup", "BackupCore"]),
    ],
    swiftLanguageModes: [.v6]
)
