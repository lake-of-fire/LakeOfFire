import SwiftUI
import LakeOfFireWeb
import LakeOfFireFiles
import LakeOfFireContentUI
import LakeOfFireContent
import LakeOfFireCore
import LakeOfFireOPDS
import RealmSwift
import RealmSwiftGaps

struct OPDSCatalogSnapshot: Identifiable, Hashable, Sendable {
    let id: UUID
    let title: String
    let url: String

    init(_ catalog: OPDSCatalog) {
        id = catalog.id
        title = catalog.title
        url = catalog.url
    }
}

@MainActor
class OPDSCatalogsViewModel: ObservableObject {
    private final class NotificationTokenBox: @unchecked Sendable {
        private let lock = NSLock()
        private var token: NotificationToken?

        func replace(_ newToken: NotificationToken?) -> NotificationToken? {
            lock.lock()
            defer { lock.unlock() }
            let previous = token
            token = newToken
            return previous
        }

        func take() -> NotificationToken? {
            lock.lock()
            defer { lock.unlock() }
            let current = token
            token = nil
            return current
        }
    }

    @Published var catalogs: [OPDSCatalogSnapshot] = []
    @Published var errorMessage: String?

    private let notificationTokenBox = NotificationTokenBox()

    init() {
        observeCatalogs()
    }

    deinit {
        let box = notificationTokenBox
        Task { @RealmBackgroundActor in
            box.take()?.invalidate()
        }
    }

    private func observeCatalogs() {
        Task { @RealmBackgroundActor [weak self] in
            guard let self else { return }
            do {
                let realm = try await RealmBackgroundActor.shared.cachedRealm(for: .defaultConfiguration)
                let results = realm.objects(OPDSCatalog.self)
                    .where { !$0.isDeleted }
                let token = results.observe { [weak self] changes in
                    switch changes {
                    case .initial(let catalogs),
                         .update(let catalogs, _, _, _):
                        let snapshots = Array(
                            catalogs.map(OPDSCatalogSnapshot.init)
                        )
                        Task { @MainActor [weak self] in
                            self?.catalogs = snapshots
                        }
                    case .error(let error):
                        Task { @MainActor [weak self] in
                            self?.errorMessage = "Realm error: \(error.localizedDescription)"
                        }
                    }
                }
                let previousToken = self.notificationTokenBox.replace(token)
                previousToken?.invalidate()
            } catch {
                Task { @MainActor [weak self] in
                    self?.errorMessage =
                        "Error observing catalogs: \(error.localizedDescription)"
                }
            }
        }
    }
    
    func fetchAllData() async {
        do {
            catalogs = try await Self.loadCatalogs()
        } catch {
            errorMessage = "Error loading catalogs: \(error.localizedDescription)"
        }
    }

    @RealmBackgroundActor
    private static func loadCatalogs() async throws -> [OPDSCatalogSnapshot] {
        let realm = try await RealmBackgroundActor.shared.cachedRealm(
            for: .defaultConfiguration
        )
        await realm.asyncRefresh()
        return Array(
            realm.objects(OPDSCatalog.self)
                .where { !$0.isDeleted }
                .map(OPDSCatalogSnapshot.init)
        )
    }
    
    @RealmBackgroundActor
    func addCatalog(title: String, url: String) async {
        do {
            let realm = try await RealmBackgroundActor.shared.cachedRealm(for: .defaultConfiguration)
            await realm.asyncRefresh()
            try await realm.asyncWritePreservingOwnership {
                _ = try OPDSCatalog.add(title: title, url: url, to: realm)
            }
        } catch {
            Task { @MainActor [weak self] in
                self?.errorMessage = "Error adding new catalog: \(error.localizedDescription)"
            }
        }
    }
    
    func deleteCatalogs(at offsets: IndexSet) {
        let catalogIDsToDelete = offsets.map { catalogs[$0].id }
        Task { @RealmBackgroundActor [weak self] in
            do {
                let realm = try await RealmBackgroundActor.shared.cachedRealm(
                    for: .defaultConfiguration
                )
                await realm.asyncRefresh()
                try await realm.asyncWritePreservingOwnership {
                    for catalog in Array(
                        realm.objects(OPDSCatalog.self)
                            .where { $0.id.in(catalogIDsToDelete) }
                    ) {
                        try catalog.softDelete()
                    }
                }
            } catch {
                Task { @MainActor [weak self] in
                    self?.errorMessage =
                        "Error deleting catalogs: \(error.localizedDescription)"
                }
            }
        }
    }
}
@available(macOS 13.0, iOS 16, *)
struct OPDSCatalogsView: View {
    @EnvironmentObject private var viewModel: OPDSCatalogsViewModel
    @State private var showingCatalogDetail: OPDSCatalogSnapshot?
    @Environment(\.dismiss) private var dismiss
    
    @EnvironmentObject private var bookLibraryModalsModel: BookLibraryModalsModel
    
    var body: some View {
        List {
            ForEach(Array(viewModel.catalogs.enumerated()), id: \.element.id) { index, catalog in
                Button(catalog.title) {
                    showingCatalogDetail = catalog
                }
#if os(macOS)
                .contextMenu {
                    Button(role: .destructive) {
                        deleteCatalogs(at: IndexSet(integer: index))
                    } label: {
                        Label("Delete", systemImage: "trash")
                    }
                }
#endif
            }
            .onDelete(perform: deleteCatalogs)
        }
        .sheet(item: $showingCatalogDetail) { catalog in
            NavigationStack {
                OPDSCatalogDetailView(catalog: catalog)
            }
#if os(macOS)
            .frame(minWidth: 420, idealWidth: 480, minHeight: 340, idealHeight: 420)
#endif
        }
        .navigationTitle("Ebook Catalogs")
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                if #available(iOS 26, macOS 26, *) {
                    Button(role: .close) { dismiss() }
                        .tint(.primary)
                } else {
                    Button("Done") { dismiss() }
                }
            }
            ToolbarItem(placement: .primaryAction) {
                Button("Add") { bookLibraryModalsModel.showingAddCatalog = true }
            }
        }
    }
    
    private func deleteCatalogs(at offsets: IndexSet) {
        viewModel.deleteCatalogs(at: offsets)
    }
}

struct OPDSCatalogDetailView: View {
    let catalog: OPDSCatalogSnapshot
    @Environment(\.dismiss) private var dismiss
    @State private var publications: [Publication] = []
    @State private var errorMessage: String?
    
    var body: some View {
        List(publications) { publication in
            Text(publication.title)
        }
        .navigationTitle("Catalog Details")
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                if #available(iOS 26, macOS 26, *) {
                    Button(role: .close) { dismiss() }
                        .tint(.primary)
                } else {
                    Button("Done") { dismiss() }
                }
            }
        }
        .onAppear {
            fetchCatalog()
        }
    }
    
    private func fetchCatalog() {
        guard let url = URL(string: catalog.url) else {
            errorMessage = "Invalid catalog URL"
            return
        }
        
        OPDSParser.parseURL(url: url) { parseData, error in
            DispatchQueue.main.async {
                if let feed = parseData?.feed {
                    self.publications = feed.publications.map { Publication(title: $0.metadata.title) }
                } else if let error = error {
                    self.errorMessage = "Failed to fetch catalog data: \(error.localizedDescription)"
                }
            }
        }
    }
}

struct AddCatalogView: View {
    @State private var title = ""
    @State private var url = ""
    @State private var errorMessage: String? = nil
    @Environment(\.dismiss) var dismiss
    
    var body: some View {
        Group {
            if #available(iOS 16, macOS 13, *) {
                NavigationStack {
                    addCatalogForm
                }
            } else {
                NavigationView {
                    addCatalogForm
                }
            }
        }
    }

    private var addCatalogForm: some View {
        Form {
            Section(header: Text("Catalog Details")) {
                TextField("Title", text: $title)
                TextField("URL", text: $url)
            }
            
            if let errorMessage = errorMessage {
                Section {
                    Text(errorMessage)
                        .foregroundColor(.red)
                }
            }
            
            Section {
                Button("Add") {
                    Task {
                        await addCatalog(title: title, url: url)
                    }
                }
                .disabled(title.isEmpty || url.isEmpty)
            }
        }
        .navigationTitle("Add New Catalog")
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                if #available(iOS 26, macOS 26, *) {
                    Button(role: .cancel) { dismiss() } label: {
                        Text("Cancel")
                    }
                    .tint(.primary)
                } else {
                    Button("Cancel") { dismiss() }
                }
            }
        }
    }
    
    @RealmBackgroundActor
    private func addCatalog(title: String, url: String) async {
        do {
            let realm = try await RealmBackgroundActor.shared.cachedRealm(for: .defaultConfiguration) 
            await realm.asyncRefresh()
            try await realm.asyncWritePreservingOwnership {
                _ = try OPDSCatalog.add(title: title, url: url, to: realm)
            }
            await MainActor.run { dismiss() }
        } catch {
            await MainActor.run {
                self.errorMessage = "Error adding new catalog: \(error.localizedDescription)"
            }
        }
    }
}
