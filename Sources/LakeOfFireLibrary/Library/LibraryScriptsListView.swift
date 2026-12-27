import LakeOfFireWeb
import SwiftUI
import LakeOfFireFiles
import LakeOfFireContentUI
import LakeOfFireReader
import LakeOfFireContent
import LakeOfFireCore
import Combine
import RealmSwift
import RealmSwiftGaps

@MainActor
class LibraryScriptsListViewModel: ObservableObject {
    let realmConfiguration: Realm.Configuration

    @Published var libraryConfiguration: LibraryConfiguration?
    @Published var userScripts: [UserScript]? = nil
    
    @RealmBackgroundActor
    private var cancellables = Set<AnyCancellable>()
    
    init(
        observesRealm: Bool = true,
        realmConfiguration: Realm.Configuration = LibraryDataManager.realmConfiguration
    ) {
        self.realmConfiguration = realmConfiguration
        guard observesRealm else { return }
        Task { @RealmBackgroundActor [weak self] in
            let realm = try await RealmBackgroundActor.shared.cachedRealm(for: realmConfiguration)
            
            realm.objects(LibraryConfiguration.self)
                .collectionPublisher
                .subscribe(on: libraryDataQueue)
                .map { @Sendable _ in }
                .debounceLeadingTrailing(for: .seconds(0.3), scheduler: libraryDataQueue)
                .sink(receiveCompletion: { @Sendable _ in }, receiveValue: { @Sendable [weak self] _ in
                    Task { @MainActor [weak self] in
                        libraryWriteTask("Failed to refresh library scripts") { [weak self] in
                            try await self?.refreshData().value
                        }
                    }
                })
                .store(in: &cancellables)

            realm.objects(UserScript.self)
                .collectionPublisher
                .subscribe(on: libraryDataQueue)
                .map { @Sendable _ in }
                .debounceLeadingTrailing(for: .seconds(0.3), scheduler: libraryDataQueue)
                .sink(receiveCompletion: { @Sendable _ in }, receiveValue: { @Sendable [weak self] _ in
                    Task { @MainActor [weak self] in
                        libraryWriteTask("Failed to refresh library scripts") { [weak self] in
                            try await self?.refreshData().value
                        }
                    }
                })
                .store(in: &cancellables)
        }
    }

    @discardableResult
    func refreshData() -> Task<Void, Error> {
        Task { @RealmBackgroundActor [realmConfiguration] in
            let libraryConfiguration = try await LibraryConfiguration.getConsolidatedOrCreate(
                realmConfiguration: realmConfiguration
            )
            let libraryConfigurationID = libraryConfiguration.id
            let userScriptIDs = Array(libraryConfiguration.getUserScripts() ?? []).map(\.id)

            try await { @MainActor [weak self] in
                guard let self else { return }
                let realm = try await RealmWriteExecutionProtection.open(configuration: realmConfiguration)
                await realm.asyncRefresh()
                self.userScripts = userScriptIDs.compactMap {
                    guard let script = realm.object(ofType: UserScript.self, forPrimaryKey: $0),
                          !script.isInvalidated,
                          !script.isDeleted else {
                        return nil
                    }
                    return script
                }
                if let configuration = realm.object(
                    ofType: LibraryConfiguration.self,
                    forPrimaryKey: libraryConfigurationID
                ), !configuration.isInvalidated, !configuration.isDeleted {
                    self.libraryConfiguration = configuration
                } else {
                    self.libraryConfiguration = nil
                }
            }()
        }
    }
    
    @MainActor
    func deleteScript(_ script: UserScript) async throws {
        guard let libraryConfiguration, !libraryConfiguration.isInvalidated, !script.isInvalidated else { return }
        try await deleteScript(
            scriptID: script.id,
            configurationID: libraryConfiguration.id,
            configurationCreatedAt: libraryConfiguration.createdAt
        )
    }
    
    #warning("TODO: add script restoration")
    //    func restoreScript(_ script: UserScript) {
//        guard script.isUserEditable else { return }
//        safeWrite(script) { _, script in
//            script.isArchived = false
//        }
//        safeWrite(libraryConfiguration) { realm, libraryConfiguration in
//            guard let script = realm?.object(ofType: UserScript.self, forPrimaryKey: script.id) else { return }
//            if !libraryConfiguration.userScripts.contains(script) {
//                libraryConfiguration.userScripts.append(script)
//            }
//        }
//    }
    
    @MainActor
    @discardableResult
    func deleteScript(
        at offsets: IndexSet,
        displayedScriptIDs: [UUID]? = nil
    ) -> Task<Void, Error> {
        let visibleIDs = displayedScriptIDs ?? userScripts?.map(\.id) ?? []
        let scriptIDs = offsets.compactMap { offset -> UUID? in
            guard visibleIDs.indices.contains(offset) else { return nil }
            return visibleIDs[offset]
        }
        let configurationID = libraryConfiguration?.id
        let configurationCreatedAt = libraryConfiguration?.createdAt
        return libraryWriteTask("Failed to remove script") {
            guard let configurationID, let configurationCreatedAt else { return }
            for scriptID in scriptIDs {
                try await self.deleteScript(
                    scriptID: scriptID,
                    configurationID: configurationID,
                    configurationCreatedAt: configurationCreatedAt
                )
            }
        }
    }
    
    @MainActor
    @discardableResult
    func moveScripts(
        fromOffsets: IndexSet,
        toOffset: Int,
        displayedScriptIDs: [UUID]? = nil,
        displayedEditableScriptIDs: Set<UUID>? = nil
    ) -> Task<Void, Error>? {
        guard let libraryConfiguration else { return nil }
        let originalIDs = Array(libraryConfiguration.userScriptIDs)
        let visibleIDs = displayedScriptIDs ?? userScripts?.map(\.id) ?? []
        let editableIDs = displayedEditableScriptIDs
            ?? Set((userScripts ?? []).filter(\.isUserEditable).map(\.id))
        guard !visibleIDs.isEmpty,
              Set(visibleIDs).count == visibleIDs.count,
              fromOffsets.allSatisfy(visibleIDs.indices.contains),
              fromOffsets.allSatisfy { editableIDs.contains(visibleIDs[$0]) },
              visibleIDs.indices.contains(toOffset) || toOffset == visibleIDs.endIndex else { return nil }
        var reorderedVisibleIDs = visibleIDs
        reorderedVisibleIDs.move(fromOffsets: fromOffsets, toOffset: toOffset)
        // A displayed locked row may be crossed by a drag but it is not a
        // mutable ordering slot. Keep its raw position, as with hidden IDs.
        let originalEditableIDs = visibleIDs.filter(editableIDs.contains)
        let reorderedIDs = reorderedVisibleIDs.filter(editableIDs.contains)
        guard reorderedIDs != originalEditableIDs else { return nil }
        let configurationID = libraryConfiguration.id
        let configurationCreatedAt = libraryConfiguration.createdAt
        return libraryWriteTask("Failed to reorder scripts") { [realmConfiguration] in
            try await Task { @RealmBackgroundActor [realmConfiguration] in
                let realm = try await RealmBackgroundActor.shared.cachedRealm(for: realmConfiguration)
                try await realm.asyncWritePreservingOwnership {
                    guard let libraryConfiguration = realm.object(
                        ofType: LibraryConfiguration.self,
                        forPrimaryKey: configurationID
                    ),
                    libraryConfiguration.createdAt == configurationCreatedAt,
                    Array(libraryConfiguration.userScriptIDs) == originalIDs else { return }
                    let visibleIDSet = Set(visibleIDs)
                    let currentVisibleIDs = originalIDs.compactMap { scriptID -> UUID? in
                        guard visibleIDSet.contains(scriptID),
                              let script = realm.object(ofType: UserScript.self, forPrimaryKey: scriptID),
                              !script.isDeleted else { return nil }
                        return scriptID
                    }
                    let currentEditableIDs = Set(currentVisibleIDs.filter {
                        realm.object(ofType: UserScript.self, forPrimaryKey: $0)?.isUserEditable == true
                    })
                    guard currentVisibleIDs == visibleIDs,
                          currentEditableIDs == editableIDs,
                          reorderedIDs.count == originalEditableIDs.count,
                          Set(reorderedIDs) == editableIDs else { return }
                    var nextRawIDs = originalIDs
                    var reorderedIndex = 0
                    for index in nextRawIDs.indices where editableIDs.contains(nextRawIDs[index]) {
                        guard reorderedIndex < reorderedIDs.count else { return }
                        nextRawIDs[index] = reorderedIDs[reorderedIndex]
                        reorderedIndex += 1
                    }
                    guard reorderedIndex == reorderedIDs.count,
                          nextRawIDs != originalIDs else { return }
                    libraryConfiguration.userScriptIDs.removeAll()
                    libraryConfiguration.userScriptIDs.append(objectsIn: nextRawIDs)
                    try libraryConfiguration.refreshChangeMetadataThrowing(explicitlyModified: true)
                }
            }.value
        }
    }

    @MainActor
    func createScript() async throws -> UUID {
        try await Task { @RealmBackgroundActor [realmConfiguration] in
            try await LibraryDataManager.shared.createEmptyScript(
                addToLibrary: true,
                realmConfiguration: realmConfiguration
            )
        }.value
    }

    @MainActor
    private func deleteScript(
        scriptID: UUID,
        configurationID: UUID,
        configurationCreatedAt: Date
    ) async throws {
        try await Task { @RealmBackgroundActor [realmConfiguration] in
            let realm = try await RealmBackgroundActor.shared.cachedRealm(for: realmConfiguration)
            try await realm.asyncWritePreservingOwnership {
                guard let libraryConfiguration = realm.object(
                    ofType: LibraryConfiguration.self,
                    forPrimaryKey: configurationID
                ),
                !libraryConfiguration.isDeleted,
                libraryConfiguration.createdAt == configurationCreatedAt,
                let script = realm.object(ofType: UserScript.self, forPrimaryKey: scriptID),
                script.isUserEditable,
                !script.isDeleted else { return }
                let timestamp = Date()
                if let index = libraryConfiguration.userScriptIDs.firstIndex(of: scriptID) {
                    libraryConfiguration.userScriptIDs.remove(at: index)
                    try libraryConfiguration.refreshChangeMetadataThrowing(explicitlyModified: true, at: timestamp)
                }
                if script.isArchived {
                    script.isDeleted = true
                } else {
                    script.isArchived = true
                }
                try script.refreshChangeMetadataThrowing(explicitlyModified: true, at: timestamp)
            }
        }.value
    }
}

@available(iOS 16.0, macOS 13.0, *)
struct LibraryScriptsListView: View {
    @Binding var selectedScript: UserScript?
    
#if os(iOS)
    @ScaledMetric(relativeTo: .largeTitle) private var scaledCategoryHeight: CGFloat = 50
#else
    @ScaledMetric(relativeTo: .largeTitle) private var scaledCategoryHeight: CGFloat = 32
#endif
    
    @StateObject private var viewModel = LibraryScriptsListViewModel()
    
    func unfrozen(_ category: FeedCategory) -> FeedCategory {
        return category.isFrozen ? category.thaw() ?? category : category
    }
    
    var addScriptButtonPlacement: ToolbarItemPlacement {
#if os(iOS)
        return .bottomBar
#else
        return .automatic
#endif
    }
    
    @ViewBuilder func list(libraryConfiguration: LibraryConfiguration, userScripts: [UserScript]) -> some View {
        let validScripts = userScripts.filter { !$0.isInvalidated && !$0.isDeleted }
        let displayedScriptIDs = validScripts.map(\.id)
        let displayedEditableScriptIDs = Set(validScripts.filter(\.isUserEditable).map(\.id))
        ScrollViewReader { scrollProxy in
            List(selection: $selectedScript) {
                ForEach(Array(validScripts.enumerated()), id: \.element.id) { index, script in
                    if !script.isInvalidated && !script.isDeleted {
                    let previousEditableIndex = validScripts[..<index].lastIndex(where: \.isUserEditable)
                    let nextEditableIndex = validScripts[(index + 1)...].firstIndex(where: \.isUserEditable)
                    VStack(alignment: .leading) {
                        Group {
                            if script.title.isEmpty {
                                Text("Untitled Script")
                                    .foregroundColor(.secondary)
                            } else {
                                Text(script.title)
                            }
                        }
                        .foregroundColor(script.isArchived ? .secondary : .primary)
                        Group {
                            if script.isArchived {
                                Text("Disabled")
                                    .foregroundColor(.secondary)
                            } else {
                                if let opmlURL = script.opmlURL, LibraryConfiguration.opmlURLs.contains(opmlURL) {
                                    Text("Official Manabi Reader system script")
                                        .bold()
                                } else {
                                    if script.allowedDomainIDs.isEmpty {
                                        Label("Granted access to all web domains", systemImage: "exclamationmark.triangle.fill")
                                    }
                                }
                            }
                        }
                        .font(.caption)
                    }
                    .tag(script)
                    //                    .listRowSeparator(.hidden)
                    .deleteDisabled(!script.isUserEditable)
                    .moveDisabled(!script.isUserEditable)
                    .id("library-sidebar-\(script.id.uuidString)")
#if os(macOS)
                    .contextMenu {
                        if script.isUserEditable {
                            if let previousEditableIndex {
                                Button {
                                    _ = viewModel.moveScripts(
                                        fromOffsets: IndexSet(integer: index),
                                        toOffset: previousEditableIndex,
                                        displayedScriptIDs: displayedScriptIDs,
                                        displayedEditableScriptIDs: displayedEditableScriptIDs
                                    )
                                } label: {
                                    Label("Move Up", systemImage: "arrow.up")
                                }
                            }
                            if let nextEditableIndex {
                                Button {
                                    _ = viewModel.moveScripts(
                                        fromOffsets: IndexSet(integer: index),
                                        toOffset: nextEditableIndex + 1,
                                        displayedScriptIDs: displayedScriptIDs,
                                        displayedEditableScriptIDs: displayedEditableScriptIDs
                                    )
                                } label: {
                                    Label("Move Down", systemImage: "arrow.down")
                                }
                            }
                            if previousEditableIndex != nil || nextEditableIndex != nil {
                                Divider()
                            }
                            Button(role: .destructive) {
                                _ = viewModel.deleteScript(
                                    at: IndexSet(integer: index),
                                    displayedScriptIDs: displayedScriptIDs
                                )
                            } label: {
                                Label(script.isArchived ? "Delete" : "Disable", systemImage: "trash")
                            }
                        }
                    }
#endif
                    }
                }
//                .onMove(perform: $libraryConfiguration.userScripts.move)
                .onMove {
                    viewModel.moveScripts(
                        fromOffsets: $0, toOffset: $1,
                        displayedScriptIDs: displayedScriptIDs,
                        displayedEditableScriptIDs: displayedEditableScriptIDs
                    )
                }
                .onDelete {
                    viewModel.deleteScript(at: $0, displayedScriptIDs: displayedScriptIDs)
                }
            }
#if os(iOS)
            .listStyle(.insetGrouped)
#endif
#if os(macOS)
            .safeAreaInset(edge: .bottom) {
                HStack(spacing: 0) {
                    addScriptButton(scrollProxy: scrollProxy)
                        .buttonStyle(.borderless)
                        .padding()
                    Spacer(minLength: 0)
                }
            }
#endif
#if os(iOS)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    EditButton()
                }
                ToolbarItem(placement: addScriptButtonPlacement) {
                    addScriptButton(scrollProxy: scrollProxy)
                }
            }
#endif
        }
    }
    
    var body: some View {
//        Text("Hm \(viewModel.userScripts?.debugDescription ?? "-") \(viewModel.libraryConfiguration?.debugDescription ?? "-")")
        if let libraryConfiguration = viewModel.libraryConfiguration, let userScripts = viewModel.userScripts {
            list(libraryConfiguration: libraryConfiguration, userScripts: userScripts)
        }
    }
    
    @ViewBuilder
    func addScriptButton(scrollProxy: ScrollViewProxy) -> some View {
        let button = Button {
            libraryWriteTask("Failed to create script") {
                let scriptID = try await viewModel.createScript()
                scrollProxy.scrollTo("library-sidebar-\(scriptID.uuidString)")
            }
        } label: {
            Label("Add Script", systemImage: "plus.circle")
                .bold()
        }

        if #available(iOS 26, macOS 26, *) {
            button
                .labelStyle(.titleOnly)
                .keyboardShortcut("n", modifiers: [.command])
        } else {
            button
                .labelStyle(.titleAndIcon)
                .keyboardShortcut("n", modifiers: [.command])
        }
    }
}
