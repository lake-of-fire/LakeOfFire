// swift-tools-version: 5.10

import PackageDescription

let package = Package(
    name: "LakeOfFire",
    platforms: [.macOS("15.0"), .iOS(.v15)],
    products: [
        .library(name: "LakeOfFireShareSupport", targets: ["LakeOfFireShareSupport"]),
        .library(name: "LakeOfFireCore", targets: ["LakeOfFireCore"]),
        .library(name: "LakeOfFireAdblock", targets: ["LakeOfFireAdblock"]),
        .library(name: "LakeOfFireContent", targets: ["LakeOfFireContent"]),
        .library(name: "LakeOfFireContentUI", targets: ["LakeOfFireContentUI"]),
        .library(name: "LakeOfFireFiles", targets: ["LakeOfFireFiles"]),
        .library(name: "LakeOfFireWeb", targets: ["LakeOfFireWeb"]),
        .library(name: "LakeOfFireLibrary", targets: ["LakeOfFireLibrary"]),
        .library(name: "LakeOfFireOPDS", targets: ["LakeOfFireOPDS"]),
        .library(name: "LakeOfFireReader", targets: ["LakeOfFireReader"]),
        .library(
            name: "LakeOfFire",
            targets: ["LakeOfFire"]
        ),
    ],
    dependencies: [
        .package(path: "../swiftui-webview"),
        .package(url: "https://github.com/apple/swift-log.git", branch: "main"),
        .package(path: "../RealmSwiftGaps"),
        .package(path: "../BigSyncKit"),
        .package(path: "../SwiftUIDownloads"),
        .package(path: "../JapaneseLanguageTools"),
        .package(path: "../SwiftUtilities"),
        .package(path: "../LakeImage"),
        .package(url: "https://github.com/aehlke/realm-swift.git", revision: "31e0a0a3064f10497a9a504bcb357873c4c66b4d"),
        .package(url: "https://github.com/lake-of-fire/AsyncView.git", branch: "main"),
        .package(url: "https://github.com/weichsel/ZIPFoundation.git", branch: "development"),
        .package(url: "https://github.com/groue/GRDB.swift.git", from: "7.5.0"),
        .package(url: "https://github.com/Tunous/DebouncedOnChange.git", branch: "main"),
        .package(url: "https://github.com/apple/swift-collections.git", branch: "main"),
        .package(url: "https://github.com/lake-of-fire/swift-opml.git", revision: "8104789c8dfaaeb8afc4178a4d9c89f4d06210ee"),
        .package(url: "https://github.com/nmdias/FeedKit.git", from: "9.1.2"),
        .package(url: "https://github.com/objecthub/swift-markdownkit.git", branch: "master"),
        .package(url: "https://github.com/satoshi-takano/OpenGraph.git", from: "1.6.0"),
        .package(url: "https://github.com/lake-of-fire/Puppy.git", branch: "main"),
        .package(path: "../FaviconFinder"),
        .package(url: "https://github.com/scinfu/SwiftSoup.git", branch: "master"),
        .package(url: "https://github.com/lake-of-fire/FilePicker.git", branch: "main"),
        .package(url: "https://github.com/shaps80/SwiftUIBackports.git", branch: "main"),
        .package(url: "https://github.com/lake-of-fire/SwiftCloudDrive.git", revision: "5f0d30e0e39fe9fd09e71b6ff1c01b444d8bdb9a"),
        .package(url: "https://github.com/dagronf/DSFStepperView.git", branch: "main"),
        .package(path: "../swift-readability"),
        .package(url: "https://github.com/facebook/zstd.git", from: "1.5.7"),
        .package(url: "https://github.com/EmergeTools/Pow.git", branch: "main"),
        .package(path: "../LakeKit"),
        .package(url: "https://github.com/nicklockwood/LRUCache.git", from: "1.1.2"),
        .package(url: "https://github.com/ivan-magda/swiftui-expandable-text.git", branch: "main"),
        .package(url: "https://github.com/pointfreeco/swift-perception", exact: "2.0.12"),
    ],
    targets: [
        .target(
            name: "LakeOfFireShareSupport",
            dependencies: [
                .product(name: "SwiftUtilities", package: "SwiftUtilities"),
            ]
        ),
        .target(
            name: "LakeOfFireCore",
            dependencies: [
                .product(name: "AsyncView", package: "AsyncView"),
                .product(name: "LakeKit", package: "LakeKit"),
                .product(name: "SwiftUtilities", package: "SwiftUtilities"),
                .product(name: "SwiftUIWebView", package: "swiftui-webview"),
            ]
        ),
        .target(
            name: "LakeOfFireAdblock",
            dependencies: [
                "LakeOfFireCore",
            ]
        ),
        .target(
            name: "LakeOfFireContent",
            dependencies: [
                "LakeOfFireShareSupport",
                "LakeOfFireCore",
                "LakeOfFireAdblock",
                .product(name: "BigSyncKit", package: "BigSyncKit"),
                .product(name: "OrderedCollections", package: "swift-collections"),
                .product(name: "FeedKit", package: "FeedKit"),
                .product(name: "LakeKit", package: "LakeKit"),
                .product(name: "MarkdownKit", package: "Swift-MarkdownKit"),
                .product(name: "OPML", package: "swift-opml"),
                .product(name: "RealmSwift", package: "realm-swift"),
                .product(name: "RealmSwiftGaps", package: "RealmSwiftGaps"),
                .product(name: "libzstd", package: "zstd"),
                .product(name: "SwiftCloudDrive", package: "SwiftCloudDrive"),
                .product(name: "SwiftReadability", package: "swift-readability"),
                .product(name: "SwiftSoup", package: "SwiftSoup"),
                .product(name: "SwiftUIDownloads", package: "SwiftUIDownloads"),
                .product(name: "SwiftUIWebView", package: "swiftui-webview"),
                .product(name: "SwiftUtilities", package: "SwiftUtilities"),
                .product(name: "ZIPFoundation", package: "ZipFoundation"),
            ],
            resources: [
                .copy("Resources/CSS/"),
                .copy("Resources/User Scripts/"),
            ]
        ),
        .target(
            name: "LakeOfFireContentUI",
            dependencies: [
                "LakeOfFireContent",
                "LakeOfFireCore",
            ]
        ),
        .target(
            name: "LakeOfFireFiles",
            dependencies: [
                "LakeOfFireContent",
                "LakeOfFireCore",
                "LakeOfFireAdblock",
                .product(name: "RealmSwift", package: "realm-swift"),
                .product(name: "SwiftUtilities", package: "SwiftUtilities"),
                .product(name: "SwiftUIWebView", package: "swiftui-webview"),
                .product(name: "ZIPFoundation", package: "ZipFoundation"),
            ]
        ),
        .target(
            name: "LakeOfFireWeb",
            dependencies: [
                "LakeOfFireCore",
                "LakeOfFireAdblock",
                "LakeOfFireContent",
                .product(name: "BigSyncKit", package: "BigSyncKit"),
                .product(name: "SwiftUtilities", package: "SwiftUtilities"),
                .product(name: "SwiftUIWebView", package: "swiftui-webview"),
            ]
        ),
        .target(
            name: "LakeOfFireLibrary",
            dependencies: [
                "LakeOfFireContent",
                "LakeOfFireCore",
                "LakeOfFireAdblock",
                "LakeOfFireReader",
                "LakeOfFireWeb",
                .product(name: "BigSyncKit", package: "BigSyncKit"),
                .product(name: "DebouncedOnChange", package: "DebouncedOnChange"),
                .product(name: "FeedKit", package: "FeedKit"),
                .product(name: "FaviconFinder", package: "FaviconFinder"),
                .product(name: "FilePicker", package: "FilePicker"),
                .product(name: "LakeKit", package: "LakeKit"),
                .product(name: "MarkdownKit", package: "Swift-MarkdownKit"),
                .product(name: "OpenGraph", package: "OpenGraph"),
                .product(name: "RealmSwift", package: "realm-swift"),
                .product(name: "RealmSwiftGaps", package: "RealmSwiftGaps"),
                .product(name: "SwiftUIBackports", package: "SwiftUIBackports"),
                .product(name: "SwiftUIDownloads", package: "SwiftUIDownloads"),
                .product(name: "SwiftUtilities", package: "SwiftUtilities"),
            ]
        ),
        .target(name: "LakeOfFireOPDS"),
        .target(
            name: "LakeOfFireReader",
            dependencies: [
                "LakeOfFireOPDS",
                "LakeOfFireContent",
                "LakeOfFireContentUI",
                "LakeOfFireFiles",
                "LakeOfFireWeb",
                "LakeOfFireCore",
                "LakeOfFireAdblock",
                .product(name: "BigSyncKit", package: "BigSyncKit"),
                .product(name: "DebouncedOnChange", package: "DebouncedOnChange"),
                .product(name: "ExpandableText", package: "swiftui-expandable-text"),
                .product(name: "JapaneseLanguageTools", package: "JapaneseLanguageTools"),
                .product(name: "LRUCache", package: "LRUCache"),
                .product(name: "LakeImage", package: "LakeImage"),
                .product(name: "LakeKit", package: "LakeKit"),
                .product(name: "Logging", package: "swift-log"),
                .product(name: "OrderedCollections", package: "swift-collections"),
                .product(name: "Perception", package: "swift-perception"),
                .product(name: "Pow", package: "Pow"),
                .product(name: "RealmSwift", package: "realm-swift"),
                .product(name: "RealmSwiftGaps", package: "RealmSwiftGaps"),
                .product(name: "SwiftCloudDrive", package: "SwiftCloudDrive"),
                .product(name: "SwiftReadability", package: "swift-readability"),
                .product(name: "SwiftSoup", package: "SwiftSoup"),
                .product(name: "SwiftUIBackports", package: "SwiftUIBackports"),
                .product(name: "SwiftUIDownloads", package: "SwiftUIDownloads"),
                .product(name: "SwiftUIWebView", package: "swiftui-webview"),
                .product(name: "SwiftUtilities", package: "SwiftUtilities"),
                .product(name: "ZIPFoundation", package: "ZipFoundation"),
            ],
            resources: [
                .copy("Resources/"),
            ]
        ),
        .target(
            name: "LakeOfFire",
            dependencies: [
                "LakeOfFireCore",
                "LakeOfFireAdblock",
                "LakeOfFireContent",
                "LakeOfFireContentUI",
                "LakeOfFireFiles",
                "LakeOfFireWeb",
                "LakeOfFireLibrary",
                "LakeOfFireReader",
            ]
        ),
        .testTarget(
            name: "LakeOfFireOPDSTests",
            dependencies: ["LakeOfFireOPDS"],
            path: "Tests/LakeOfFireOPDSTests",
            resources: [
                .copy("Samples"),
            ]
        ),
        .testTarget(
            name: "LakeOfFireTests",
            dependencies: [
                .product(name: "JapaneseLanguageTools", package: "JapaneseLanguageTools"),
                .product(name: "LakeKit", package: "LakeKit"),
                .product(name: "RealmSwift", package: "realm-swift"),
                .product(name: "SwiftUIWebView", package: "swiftui-webview"),
                .product(name: "RealmSwiftGaps", package: "RealmSwiftGaps"),
                .product(name: "BigSyncKit", package: "BigSyncKit"),
                .product(name: "SwiftCloudDrive", package: "SwiftCloudDrive"),
                .product(name: "OPML", package: "swift-opml"),
                "LakeOfFireFiles",
                "LakeOfFireContent",
                "LakeOfFireCore",
                "LakeOfFireLibrary",
                "LakeOfFire",
                "LakeOfFireReader",
                "LakeOfFireWeb",
                "LakeOfFireOPDS",
                "LakeOfFire",
                .product(name: "SwiftReadability", package: "swift-readability"),
                .product(name: "ZIPFoundation", package: "ZipFoundation"),
            ],
            path: "Tests/LakeOfFireTests",
            resources: [
                .copy("Fixtures/Asahi/"),
                .copy("Fixtures/BEPAL/"),
                .copy("Fixtures/Readability/mozilla-wikipedia-minerva.html"),
            ]
        ),
    ]
)
