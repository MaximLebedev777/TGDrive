// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "TGDriveKit",
    defaultLocalization: "en",
    platforms: [
        .iOS(.v16)
    ],
    products: [
        .library(name: "TGDriveModels", targets: ["TGDriveModels"]),
        .library(name: "StorageManager", targets: ["StorageManager"]),
        .library(name: "MetadataDatabase", targets: ["MetadataDatabase"]),
        .library(name: "EncryptionManager", targets: ["EncryptionManager"]),
        .library(name: "ArchiveManager", targets: ["ArchiveManager"]),
        .library(name: "ProxyManager", targets: ["ProxyManager"]),
        .library(name: "TelegramClient", targets: ["TelegramClient"]),
        .library(name: "Authentication", targets: ["Authentication"]),
        .library(name: "CloudDiscovery", targets: ["CloudDiscovery"]),
        .library(name: "CloudManager", targets: ["CloudManager"]),
        .library(name: "PhotoLibrary", targets: ["PhotoLibrary"]),
        .library(name: "UploadManager", targets: ["UploadManager"]),
        .library(name: "DownloadManager", targets: ["DownloadManager"]),
        .library(name: "SyncEngine", targets: ["SyncEngine"]),
        .library(name: "RecoveryManager", targets: ["RecoveryManager"]),
        .library(name: "Settings", targets: ["Settings"]),
        .library(name: "UI", targets: ["UI"])
    ],
    dependencies: [
        .package(
            url: "https://github.com/Swiftgram/TDLibKit.git",
            exact: "1.5.2-tdlib-1.8.71-96f502d3"
        ),
        .package(
            url: "https://github.com/P-H-C/phc-winner-argon2.git",
            revision: "f57e61e19229e23c4445b85494dbf7c07de721cb"
        )
    ],
    targets: [
        .target(
            name: "TGDriveModels",
            dependencies: [],
            resources: [.process("Resources")]
        ),
        .target(
            name: "StorageManager",
            dependencies: ["TGDriveModels"]
        ),
        .target(
            name: "MetadataDatabase",
            dependencies: ["TGDriveModels", "StorageManager"],
            linkerSettings: [.linkedLibrary("sqlite3")]
        ),
        .target(
            name: "EncryptionManager",
            dependencies: [
                "TGDriveModels",
                "StorageManager",
                .product(name: "argon2", package: "phc-winner-argon2")
            ]
        ),
        .target(
            name: "ArchiveManager",
            dependencies: ["TGDriveModels", "StorageManager"]
        ),
        .target(
            name: "ProxyManager",
            dependencies: ["TGDriveModels"]
        ),
        .target(
            name: "TelegramClient",
            dependencies: [
                "TGDriveModels",
                "StorageManager",
                "ProxyManager",
                .product(name: "TDLibKit", package: "TDLibKit")
            ]
        ),
        .target(
            name: "Authentication",
            dependencies: [
                "TGDriveModels",
                "StorageManager",
                "TelegramClient",
                "ProxyManager"
            ]
        ),
        .target(
            name: "CloudDiscovery",
            dependencies: [
                "TGDriveModels",
                "TelegramClient"
            ]
        ),
        .target(
            name: "CloudManager",
            dependencies: [
                "TGDriveModels",
                "StorageManager",
                "MetadataDatabase",
                "TelegramClient",
                "CloudDiscovery"
            ]
        ),
        .target(
            name: "PhotoLibrary",
            dependencies: [
                "TGDriveModels",
                "StorageManager"
            ]
        ),
        .target(
            name: "UploadManager",
            dependencies: [
                "TGDriveModels",
                "StorageManager",
                "MetadataDatabase",
                "TelegramClient",
                "ArchiveManager",
                "EncryptionManager"
            ]
        ),
        .target(
            name: "DownloadManager",
            dependencies: [
                "TGDriveModels",
                "StorageManager",
                "TelegramClient",
                "ArchiveManager",
                "EncryptionManager"
            ]
        ),
        .target(
            name: "SyncEngine",
            dependencies: [
                "TGDriveModels",
                "StorageManager",
                "MetadataDatabase",
                "TelegramClient",
                "CloudManager",
                "PhotoLibrary",
                "UploadManager",
                "EncryptionManager",
                "ProxyManager"
            ]
        ),
        .target(
            name: "RecoveryManager",
            dependencies: [
                "TGDriveModels",
                "StorageManager",
                "MetadataDatabase",
                "TelegramClient",
                "CloudManager",
                "PhotoLibrary",
                "DownloadManager",
                "EncryptionManager"
            ]
        ),
        .target(
            name: "Settings",
            dependencies: [
                "TGDriveModels",
                "StorageManager",
                "MetadataDatabase",
                "EncryptionManager",
                "ProxyManager",
                "TelegramClient"
            ]
        ),
        .target(
            name: "UI",
            dependencies: [
                "TGDriveModels",
                "StorageManager",
                "MetadataDatabase",
                "Authentication",
                "TelegramClient",
                "CloudDiscovery",
                "CloudManager",
                "PhotoLibrary",
                "SyncEngine",
                "UploadManager",
                "DownloadManager",
                "EncryptionManager",
                "ProxyManager",
                "RecoveryManager",
                "Settings"
            ]
        )
    ],
    swiftLanguageModes: [.v6]
)
