import BigSyncKit
import XCTest
import RealmSwift
import RealmSwiftGaps
import SwiftUIDownloads
@testable import LakeOfFireContent

final class FeedDirectoryTests: XCTestCase {
    @RealmBackgroundActor
    func testExportedFeedContentKindSurvivesXMLImportWithoutRejournaling() async throws {
        let realm = try await makeOPMLRoundTripRealm()
        let manager = LibraryDataManager(observesChanges: false)
        let categoryID = UUID()
        let feedID = UUID()
        let inputURL = try writeOPMLRoundTripXML("""
        <opml version="2.0"><head/><body>
          <outline text="Local" uuid="\(categoryID)">
            <outline text="Listing" uuid="\(feedID)" type="rss" xmlUrl="https://example.org/listing.xml" entryContentKind="contentListing"/>
          </outline>
        </body></opml>
        """)
        try await manager.importOPML(fileURL: inputURL, realmConfiguration: realm.configuration)
        realm.refresh()
        XCTAssertEqual(
            realm.object(ofType: Feed.self, forPrimaryKey: feedID)?.entryContentKind,
            .contentListing
        )

        let exported = try await manager.exportUserOPML(realmConfiguration: realm.configuration)
        let exportedURL = try writeOPMLRoundTripXML(exported.xml)
        try await manager.importOPML(fileURL: exportedURL, realmConfiguration: realm.configuration)
        realm.refresh()

        let importedFeed = try XCTUnwrap(realm.object(ofType: Feed.self, forPrimaryKey: feedID))
        XCTAssertEqual(importedFeed.entryContentKind, .contentListing)
        let generations = Dictionary(uniqueKeysWithValues: realm.objects(BigSyncPendingMutation.self).map {
            ($0.recordName, $0.generation)
        })
        XCTAssertFalse(generations.isEmpty)

        try await manager.importOPML(fileURL: exportedURL, realmConfiguration: realm.configuration)
        realm.refresh()
        XCTAssertEqual(
            Dictionary(uniqueKeysWithValues: realm.objects(BigSyncPendingMutation.self).map {
                ($0.recordName, $0.generation)
            }),
            generations
        )
        XCTAssertEqual(
            realm.object(ofType: Feed.self, forPrimaryKey: feedID)?.entryContentKind,
            .contentListing
        )
    }

    @RealmBackgroundActor
    func testExportRetainsAttributedLocalCategoriesAndExcludesManagedCategories() async throws {
        let source = try await makeOPMLRoundTripRealm()
        let manager = LibraryDataManager(observesChanges: false)
        let categoryID = UUID()
        let feedID = UUID()
        let inputURL = try writeOPMLRoundTripXML("""
        <opml version="2.0"><head><ownerName>Alice</ownerName></head><body>
          <outline text="Local" uuid="\(categoryID)">
            <outline text="Local Feed" uuid="\(feedID)" type="rss" xmlUrl="https://example.org/local.xml"/>
          </outline>
        </body></opml>
        """)
        try await manager.importOPML(fileURL: inputURL, realmConfiguration: source.configuration)
        source.refresh()
        let localCategory = try XCTUnwrap(source.object(ofType: FeedCategory.self, forPrimaryKey: categoryID))
        XCTAssertEqual(localCategory.opmlOwnerName, "Alice")
        XCTAssertTrue(localCategory.isUserEditable)

        let managedCategory = FeedCategory()
        managedCategory.title = "Managed"
        managedCategory.opmlURL = try XCTUnwrap(URL(string: "https://example.org/managed.opml"))
        let configuration = try XCTUnwrap(source.objects(LibraryConfiguration.self).filter("isDeleted == false").first)
        let now = Date()
        try source.write {
            source.add(managedCategory)
            managedCategory.refreshChangeMetadata(explicitlyModified: true, at: now)
            configuration.categoryIDs.append(managedCategory.id)
            configuration.refreshChangeMetadata(explicitlyModified: true, at: now)
        }

        let exported = try await manager.exportUserOPML(realmConfiguration: source.configuration)
        let localOutline = try XCTUnwrap(exported.entries.first { $0.attributeUUIDValue("uuid") == categoryID })
        XCTAssertTrue(localOutline.children?.contains { $0.attributeUUIDValue("uuid") == feedID } == true)
        XCTAssertFalse(exported.entries.contains { $0.attributeUUIDValue("uuid") == managedCategory.id })
        XCTAssertEqual(localCategory.opmlOwnerName, "Alice")
        XCTAssertNil(localCategory.opmlURL)

        let destination = try await makeOPMLRoundTripRealm()
        let exportedURL = try writeOPMLRoundTripXML(exported.xml)
        try await manager.importOPML(fileURL: exportedURL, realmConfiguration: destination.configuration)
        destination.refresh()
        let importedCategory = try XCTUnwrap(destination.object(ofType: FeedCategory.self, forPrimaryKey: categoryID))
        XCTAssertTrue(importedCategory.isUserEditable)
        XCTAssertNil(importedCategory.opmlURL)
        XCTAssertNotNil(destination.object(ofType: Feed.self, forPrimaryKey: feedID))
        XCTAssertNil(destination.object(ofType: FeedCategory.self, forPrimaryKey: managedCategory.id))

        let reexported = try await manager.exportUserOPML(realmConfiguration: destination.configuration)
        XCTAssertTrue(reexported.entries.contains { $0.attributeUUIDValue("uuid") == categoryID })
    }

    @RealmBackgroundActor
    private func makeOPMLRoundTripRealm() async throws -> Realm {
        var configuration = Realm.Configuration(inMemoryIdentifier: UUID().uuidString)
        configuration.objectTypes = [
            LibraryConfiguration.self, FeedCategory.self, FeedDirectory.self, Feed.self,
            UserScript.self, UserScriptAllowedDomain.self,
        ]
        configureLakeOfFireMutationTrackingForTesting(&configuration)
        let fixtureConfiguration = configuration
        addTeardownBlock {
            await RealmBackgroundActor.shared.removeCachedRealm(for: fixtureConfiguration)
        }
        return try await RealmBackgroundActor.shared.cachedRealm(for: configuration)
    }

    private func writeOPMLRoundTripXML(_ xml: String) throws -> URL {
        let fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("library-roundtrip-\(UUID().uuidString).opml")
        try xml.write(to: fileURL, atomically: true, encoding: .utf8)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: fileURL)
        }
        return fileURL
    }


    private static let realmConfigurationSemaphore = DispatchSemaphore(value: 1)

    func testCategoryExposesRootDirectoriesAndRootFeedsSeparately() throws {
        var config = Realm.Configuration(inMemoryIdentifier: UUID().uuidString)
        config.objectTypes = [FeedCategory.self, FeedDirectory.self, Feed.self]
        configureLakeOfFireMutationTrackingForTesting(&config)
        let fixtureConfiguration = config
        addTeardownBlock {
            await RealmBackgroundActor.shared.removeCachedRealm(for: fixtureConfiguration)
        }
        let realm = try Realm(configuration: config)

        let categoryID = UUID()
        let directoryID = UUID()
        let category = FeedCategory()
        category.id = categoryID
        category.title = "News"
        category.backgroundImageUrl = URL(string: "https://example.com/news.jpg")!

        let directory = FeedDirectory()
        directory.id = directoryID
        directory.categoryID = categoryID
        directory.title = "Asahi Shimbun"
        directory.ordinal = 1

        let rootFeed = Feed()
        rootFeed.id = UUID()
        rootFeed.categoryID = categoryID
        rootFeed.title = "Apple Newsroom"
        rootFeed.ordinal = 0
        rootFeed.rssUrl = URL(string: "https://example.com/root.xml")!
        rootFeed.iconUrl = URL(string: "https://example.com/root.ico")!

        let earlierRootFeed = Feed()
        earlierRootFeed.id = UUID()
        earlierRootFeed.categoryID = categoryID
        earlierRootFeed.title = "Asahi Easy News"
        earlierRootFeed.ordinal = 2
        earlierRootFeed.rssUrl = URL(string: "https://example.com/earlier-root.xml")!
        earlierRootFeed.iconUrl = URL(string: "https://example.com/earlier-root.ico")!

        let directoryFeed = Feed()
        directoryFeed.id = UUID()
        directoryFeed.categoryID = categoryID
        directoryFeed.directoryID = directoryID
        directoryFeed.title = "Directory Feed"
        directoryFeed.ordinal = 0
        directoryFeed.rssUrl = URL(string: "https://example.com/directory.xml")!
        directoryFeed.iconUrl = URL(string: "https://example.com/directory.ico")!

        try realm.write {
            realm.add([category, directory, rootFeed, earlierRootFeed, directoryFeed])
        }

        XCTAssertEqual(category.getDirectories()?.map(\.id), [directoryID])
        XCTAssertEqual(category.getFeeds()?.map(\.id), [rootFeed.id, earlierRootFeed.id])
        XCTAssertEqual(category.getFeeds()?.map(\.ordinal), [0, 2])
        XCTAssertEqual(category.getCollectionChildren()?.map(\.id), [rootFeed.id, earlierRootFeed.id, directoryID])
        XCTAssertEqual(category.getCollectionChildren()?.map(\.ordinal), [0, 2, 1])
        XCTAssertEqual(directory.getFeeds()?.map(\.id), [directoryFeed.id])
    }

    func testOPMLDirectoryImportAndManagedRootFeedMigration() async throws {
        Self.realmConfigurationSemaphore.wait()
        defer { Self.realmConfigurationSemaphore.signal() }

        try await verifyNestedOPMLImportAssignsMetadataAndSiblingOrdinals()
        try await verifyManagedOPMLImportMovesExistingRootFeedIntoNewDirectory()
    }

    private func verifyNestedOPMLImportAssignsMetadataAndSiblingOrdinals() async throws {
        let originalConfiguration = LibraryDataManager.realmConfiguration
        defer { LibraryDataManager.realmConfiguration = originalConfiguration }
        let realmURL = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).realm")
        var config = DefaultRealmConfiguration.configuration
        config.inMemoryIdentifier = nil
        config.fileURL = realmURL
        configureLakeOfFireMutationTrackingForTesting(&config)
        let fixtureConfiguration = config
        addTeardownBlock {
            await RealmBackgroundActor.shared.removeCachedRealm(for: fixtureConfiguration)
            try? FileManager.default.removeItem(at: realmURL)
        }
        XCTAssertNotNil(config.fileURL)
        LibraryDataManager.realmConfiguration = config

        let categoryID = UUID()
        let rootFeedID = UUID()
        let directoryID = UUID()
        let directoryFeedID = UUID()
        let nestedDirectoryID = UUID()
        let nestedFeedID = UUID()
        let fileURL = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).opml")
        defer { try? FileManager.default.removeItem(at: fileURL) }
        let opmlXML = """
        <?xml version="1.0" encoding="UTF-8"?>
        <opml version="2.0">
          <head>
            <ownerName>alex</ownerName>
          </head>
          <body>
            <outline text="News" title="News" uuid="\(categoryID.uuidString)" backgroundImageUrl="https://example.com/news.jpg">
              <outline text="Root Feed" uuid="\(rootFeedID.uuidString)" xmlUrl="https://example.com/root.xml" iconUrl="https://example.com/root.ico" />
              <outline text="Asahi Shimbun" title="Asahi Shimbun" uuid="\(directoryID.uuidString)" markdownDescription="Asahi Shimbun news feeds grouped by topic." iconUrl="https://example.com/asahi.ico">
                <outline text="Breaking News" uuid="\(directoryFeedID.uuidString)" xmlUrl="https://example.com/breaking.xml" iconUrl="https://example.com/breaking.ico" />
                <outline text="Nested Directory" uuid="\(nestedDirectoryID.uuidString)">
                  <outline text="Nested Feed" uuid="\(nestedFeedID.uuidString)" xmlUrl="https://example.com/nested.xml" iconUrl="https://example.com/nested.ico" />
                </outline>
              </outline>
            </outline>
          </body>
        </opml>
        """
        try opmlXML.write(to: fileURL, atomically: true, encoding: .utf8)

        let manager = LibraryDataManager()
        try await manager.importOPML(fileURL: fileURL, realmConfiguration: config)

        let snapshot = try await { @RealmBackgroundActor in
            let realm = try await RealmBackgroundActor.shared.cachedRealm(for: config)
            let category = realm.object(ofType: FeedCategory.self, forPrimaryKey: categoryID)
            let directory = realm.object(ofType: FeedDirectory.self, forPrimaryKey: directoryID)
            let nestedDirectory = realm.object(ofType: FeedDirectory.self, forPrimaryKey: nestedDirectoryID)
            let rootFeed = realm.object(ofType: Feed.self, forPrimaryKey: rootFeedID)
            let directoryFeed = realm.object(ofType: Feed.self, forPrimaryKey: directoryFeedID)
            let nestedFeed = realm.object(ofType: Feed.self, forPrimaryKey: nestedFeedID)
            return (
                category?.title,
                directory?.categoryID,
                directory?.parentDirectoryID,
                directory?.ordinal,
                directory?.markdownDescription,
                directory?.iconUrl,
                rootFeed?.categoryID,
                rootFeed?.directoryID,
                rootFeed?.ordinal,
                directoryFeed?.directoryID,
                directoryFeed?.ordinal,
                nestedDirectory?.parentDirectoryID,
                nestedDirectory?.ordinal,
                nestedFeed?.directoryID,
                nestedFeed?.ordinal
            )
        }()

        XCTAssertEqual(snapshot.0, "News")
        XCTAssertEqual(snapshot.1, categoryID)
        XCTAssertNil(snapshot.2)
        XCTAssertEqual(snapshot.3, 1)
        XCTAssertEqual(snapshot.4, "Asahi Shimbun news feeds grouped by topic.")
        XCTAssertEqual(snapshot.5, URL(string: "https://example.com/asahi.ico"))
        XCTAssertEqual(snapshot.6, categoryID)
        XCTAssertNil(snapshot.7)
        XCTAssertEqual(snapshot.8, 0)
        XCTAssertEqual(snapshot.9, directoryID)
        XCTAssertEqual(snapshot.10, 0)
        XCTAssertEqual(snapshot.11, directoryID)
        XCTAssertEqual(snapshot.12, 1)
        XCTAssertEqual(snapshot.13, nestedDirectoryID)
        XCTAssertEqual(snapshot.14, 0)
        let exported = try await { @RealmBackgroundActor in
            let realm = try await RealmBackgroundActor.shared.cachedRealm(for: config)
            let category = try XCTUnwrap(realm.object(ofType: FeedCategory.self, forPrimaryKey: categoryID))
            try realm.write {
                category.opmlOwnerName = nil
                category.opmlURL = nil
                category.refreshChangeMetadata(explicitlyModified: true)
            }
            return try await manager.exportUserOPML()
        }()
        let categoryOutline = try XCTUnwrap(exported.entries.first { $0.text == "News" })
        let directoryOutline = try XCTUnwrap(categoryOutline.children?.first { $0.text == "Asahi Shimbun" })
        XCTAssertTrue(directoryOutline.children?.contains { $0.text == "Breaking News" } == true)
        let nestedOutline = try XCTUnwrap(directoryOutline.children?.first { $0.text == "Nested Directory" })
        XCTAssertTrue(nestedOutline.children?.contains { $0.text == "Nested Feed" } == true)

    }

    private func verifyManagedOPMLImportMovesExistingRootFeedIntoNewDirectory() async throws {
        let originalConfiguration = LibraryDataManager.realmConfiguration
        let originalOPMLURLs = LibraryConfiguration.opmlURLs
        defer {
            LibraryDataManager.realmConfiguration = originalConfiguration
            LibraryConfiguration.opmlURLs = originalOPMLURLs
        }
        var config = DefaultRealmConfiguration.configuration
        let realmURL = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).realm")
        config.inMemoryIdentifier = nil
        config.fileURL = realmURL
        configureLakeOfFireMutationTrackingForTesting(&config)
        let fixtureConfiguration = config
        addTeardownBlock {
            await RealmBackgroundActor.shared.removeCachedRealm(for: fixtureConfiguration)
            try? FileManager.default.removeItem(at: realmURL)
        }
        XCTAssertNotNil(config.fileURL)
        LibraryDataManager.realmConfiguration = config

        let oldOPMLURL = URL(string: "https://reader.manabi.io/static/reader/manabi-reader-defaults.opml")!
        let newOPMLURL = URL(string: "https://reader.manabi.io/static/reader/manabi-reader-defaults.v2.opml")!
        LibraryConfiguration.opmlURLs = [newOPMLURL]

        let categoryID = UUID()
        let directoryID = UUID()
        let feedID = UUID()
        let oldFeedURL = URL(string: "https://manabi.io/media/feeds/asahi.rss")!
        let newFeedURL = URL(string: "https://www.asahi.com/rss/asahi/newsheadlines.rdf")!
        let fileURL = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).opml")
        defer { try? FileManager.default.removeItem(at: fileURL) }

        try await { @RealmBackgroundActor in
            let realm = try await RealmBackgroundActor.shared.cachedRealm(for: config)
            let configuration = LibraryConfiguration()
            let category = FeedCategory()
            category.id = categoryID
            category.title = "News"
            category.backgroundImageUrl = URL(string: "https://example.com/news.jpg")!
            category.opmlURL = oldOPMLURL
            let feed = Feed()
            feed.id = feedID
            feed.categoryID = categoryID
            feed.title = "Asahi Shimbun"
            feed.rssUrl = oldFeedURL
            feed.iconUrl = URL(string: "https://www.asahi.com/favicon.ico")!

            try await realm.asyncWrite {
                configuration.categoryIDs.append(categoryID)
                realm.add(configuration, update: .modified)
                realm.add(category, update: .modified)
                realm.add(feed, update: .modified)
            }
        }()

        let opmlXML = """
        <?xml version="1.0" encoding="UTF-8"?>
        <opml version="2.0">
          <body>
            <outline text="News" title="News" uuid="\(categoryID.uuidString)" backgroundImageUrl="https://example.com/news.jpg">
              <outline text="Asahi Shimbun" title="Asahi Shimbun" uuid="\(directoryID.uuidString)" markdownDescription="A leading Japanese daily." iconUrl="https://www.asahi.com/favicon.ico">
                <outline text="Asahi Shimbun Breaking News" title="Asahi Shimbun Breaking News" uuid="\(feedID.uuidString)" type="rss" xmlUrl="\(newFeedURL.absoluteString)" iconUrl="https://www.asahi.com/favicon.ico" />
              </outline>
            </outline>
          </body>
        </opml>
        """
        try opmlXML.write(to: fileURL, atomically: true, encoding: .utf8)
        let download = Downloadable(url: newOPMLURL, name: "Defaults v2", localDestination: fileURL)

        let manager = LibraryDataManager()
        try await manager.importOPML(fileURL: fileURL, fromDownload: download, realmConfiguration: config)

        let snapshot = try await { @RealmBackgroundActor in
            let realm = try await RealmBackgroundActor.shared.cachedRealm(for: config)
            let category = realm.object(ofType: FeedCategory.self, forPrimaryKey: categoryID)
            let directory = realm.object(ofType: FeedDirectory.self, forPrimaryKey: directoryID)
            let feed = realm.object(ofType: Feed.self, forPrimaryKey: feedID)
            return (
                category?.opmlURL,
                category?.getFeeds()?.map(\.id),
                category?.getDirectories()?.map(\.id),
                directory?.categoryID,
                directory?.opmlURL,
                feed?.title,
                feed?.rssUrl,
                feed?.categoryID,
                feed?.directoryID
            )
        }()

        XCTAssertEqual(snapshot.0, newOPMLURL)
        XCTAssertEqual(snapshot.1, [])
        XCTAssertEqual(snapshot.2, [directoryID])
        XCTAssertEqual(snapshot.3, categoryID)
        XCTAssertEqual(snapshot.4, newOPMLURL)
        XCTAssertEqual(snapshot.5, "Asahi Shimbun Breaking News")
        XCTAssertEqual(snapshot.6, newFeedURL)
        XCTAssertEqual(snapshot.7, categoryID)
        XCTAssertEqual(snapshot.8, directoryID)
    }

    @RealmBackgroundActor
    func testFeedDirectoryOPMLImportEnforcesOwnershipAndDownloadURLParity() async throws {
        let realm = try await makeOPMLRoundTripRealm()
        let manager = LibraryDataManager(observesChanges: false)

        let managedCategoryID = UUID()
        let userCategoryID = UUID()
        let userDirectoryID = UUID()
        let managedDirectoryID = UUID()
        let deletedDirectoryID = UUID()
        let rejectedManagedChildFeedID = UUID()
        let rejectedManagedChildDirectoryID = UUID()
        let rejectedUserChildFeedID = UUID()
        let managedURL = URL(string: "https://example.com/managed.opml")!
        let newManagedURL = URL(string: "https://example.com/managed-v2.opml")!

        let managedCategory = FeedCategory()
        managedCategory.id = managedCategoryID
        managedCategory.title = "Managed News"
        managedCategory.opmlURL = newManagedURL

        let userCategory = FeedCategory()
        userCategory.id = userCategoryID
        userCategory.title = "News"

        let userDirectory = FeedDirectory()
        userDirectory.id = userDirectoryID
        userDirectory.categoryID = managedCategoryID
        userDirectory.title = "User Folder"
        userDirectory.opmlURL = nil

        let managedDirectory = FeedDirectory()
        managedDirectory.id = managedDirectoryID
        managedDirectory.categoryID = userCategoryID
        managedDirectory.title = "Managed Folder"
        managedDirectory.opmlURL = managedURL

        let deletedDirectory = FeedDirectory()
        deletedDirectory.id = deletedDirectoryID
        deletedDirectory.categoryID = managedCategoryID
        deletedDirectory.title = "Old Deleted"
        deletedDirectory.opmlURL = managedURL
        deletedDirectory.isDeleted = true

        try realm.write {
            realm.add([managedCategory, userCategory, userDirectory, managedDirectory, deletedDirectory])
        }

        // Managed OPML import must not overwrite a user-owned directory or flatten its children,
        // but must revive a deleted directory and adopt newManagedURL.
        let managedOPMLFile = try writeOPMLRoundTripXML("""
        <opml version="2.0"><head/><body>
          <outline text="Managed News" uuid="\(managedCategoryID.uuidString)">
            <outline text="Hijacked User Folder" uuid="\(userDirectoryID.uuidString)">
              <outline text="Flattened Managed Feed" uuid="\(rejectedManagedChildFeedID.uuidString)" type="rss" xmlUrl="https://example.com/flattened-managed.xml" />
              <outline text="Flattened Managed Subfolder" uuid="\(rejectedManagedChildDirectoryID.uuidString)" />
            </outline>
            <outline text="Revived Folder" uuid="\(deletedDirectoryID.uuidString)" />
          </outline>
        </body></opml>
        """)
        let newManagedDownload = Downloadable(url: newManagedURL, name: "Managed v2", localDestination: managedOPMLFile)
        try await manager.importOPML(fileURL: managedOPMLFile, fromDownload: newManagedDownload, realmConfiguration: realm.configuration)
        realm.refresh()

        XCTAssertEqual(userDirectory.title, "User Folder")
        XCTAssertNil(userDirectory.opmlURL)
        XCTAssertNil(realm.object(ofType: Feed.self, forPrimaryKey: rejectedManagedChildFeedID))
        XCTAssertNil(realm.object(ofType: FeedDirectory.self, forPrimaryKey: rejectedManagedChildDirectoryID))
        XCTAssertEqual(managedCategory.getFeeds()?.map(\.id), [])
        XCTAssertFalse(deletedDirectory.isDeleted)
        XCTAssertEqual(deletedDirectory.title, "Revived Folder")
        XCTAssertEqual(deletedDirectory.opmlURL, newManagedURL)

        let generationsAfterRevive = Dictionary(uniqueKeysWithValues: realm.objects(BigSyncPendingMutation.self).map {
            ($0.recordName, $0.generation)
        })
        // Re-importing the exact same managed OPML must be a no-op with no spurious journal update.
        try await manager.importOPML(fileURL: managedOPMLFile, fromDownload: newManagedDownload, realmConfiguration: realm.configuration)
        realm.refresh()
        XCTAssertEqual(
            Dictionary(uniqueKeysWithValues: realm.objects(BigSyncPendingMutation.self).map {
                ($0.recordName, $0.generation)
            }),
            generationsAfterRevive
        )

        // User OPML import (download == nil) must not overwrite a managed directory, clear its opmlURL, or flatten its children.
        let userOPMLFile = try writeOPMLRoundTripXML("""
        <opml version="2.0"><head/><body>
          <outline text="News" uuid="\(userCategoryID.uuidString)">
            <outline text="User Attempt Overwrite" uuid="\(managedDirectoryID.uuidString)">
              <outline text="Flattened User Feed" uuid="\(rejectedUserChildFeedID.uuidString)" type="rss" xmlUrl="https://example.com/flattened-user.xml" />
            </outline>
          </outline>
        </body></opml>
        """)
        try await manager.importOPML(fileURL: userOPMLFile, realmConfiguration: realm.configuration)
        realm.refresh()

        XCTAssertEqual(managedDirectory.title, "Managed Folder")
        XCTAssertEqual(managedDirectory.opmlURL, managedURL)
        XCTAssertNil(realm.object(ofType: Feed.self, forPrimaryKey: rejectedUserChildFeedID))
        XCTAssertEqual(userCategory.getFeeds()?.map(\.id), [])
    }

    @RealmBackgroundActor
    func testLocalOPMLRevivalOfDeletedManagedDirectoryClearsOpmlURLAndAllowsSubsequentLocalUpdates() async throws {
        let realm = try await makeOPMLRoundTripRealm()
        let manager = LibraryDataManager(observesChanges: false)

        let categoryID = UUID()
        let directoryID = UUID()
        let childFeedID = UUID()
        let remoteOPMLURL = URL(string: "https://example.com/managed.opml")!

        let category = FeedCategory()
        category.id = categoryID
        category.title = "News"

        let deletedRemoteDirectory = FeedDirectory()
        deletedRemoteDirectory.id = directoryID
        deletedRemoteDirectory.categoryID = categoryID
        deletedRemoteDirectory.title = "Deleted Managed Folder"
        deletedRemoteDirectory.opmlURL = remoteOPMLURL
        deletedRemoteDirectory.isDeleted = true

        try realm.write {
            realm.add([category, deletedRemoteDirectory])
        }

        let reviveOPMLFile = try writeOPMLRoundTripXML("""
        <opml version="2.0"><head/><body>
          <outline text="News" uuid="\(categoryID.uuidString)">
            <outline text="Revived Local Folder" uuid="\(directoryID.uuidString)" />
          </outline>
        </body></opml>
        """)
        try await manager.importOPML(fileURL: reviveOPMLFile, realmConfiguration: realm.configuration)
        realm.refresh()

        let revived = try XCTUnwrap(realm.object(ofType: FeedDirectory.self, forPrimaryKey: directoryID))
        XCTAssertFalse(revived.isDeleted)
        XCTAssertEqual(revived.title, "Revived Local Folder")
        XCTAssertNil(revived.opmlURL)

        let updatedOPMLFile = try writeOPMLRoundTripXML("""
        <opml version="2.0"><head/><body>
          <outline text="News" uuid="\(categoryID.uuidString)">
            <outline text="Updated Local Folder" uuid="\(directoryID.uuidString)">
              <outline text="Local Child Feed" uuid="\(childFeedID.uuidString)" type="rss" xmlUrl="https://example.com/local-child.xml" />
            </outline>
          </outline>
        </body></opml>
        """)
        try await manager.importOPML(fileURL: updatedOPMLFile, realmConfiguration: realm.configuration)
        realm.refresh()

        XCTAssertFalse(revived.isDeleted)
        XCTAssertEqual(revived.title, "Updated Local Folder")
        XCTAssertNil(revived.opmlURL)
        let childFeed = try XCTUnwrap(realm.object(ofType: Feed.self, forPrimaryKey: childFeedID))
        XCTAssertEqual(childFeed.directoryID, directoryID)
    }
}
