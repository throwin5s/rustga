import SwiftUI

/// A shelf the reader makes, the way Aidoku's categories work: names in an
/// ordered list, and one series can sit in any number of them.
///
/// Kept in `UserDefaults`: there are a handful of names and one small set per
/// saved series, which is far less than a file is worth.
@MainActor
final class CategoryStore: ObservableObject {
    static let shared = CategoryStore()

    @Published private(set) var names: [String] = []
    /// `SavedManga.id` → the categories that series sits in.
    @Published private(set) var membership: [String: Set<String>] = [:]

    private static let namesKey = "libraryCategoryNames"
    private static let membershipKey = "libraryCategoryMembership"

    init() {
        names = UserDefaults.standard.stringArray(forKey: Self.namesKey) ?? []
        let stored = UserDefaults.standard.dictionary(forKey: Self.membershipKey) ?? [:]
        membership = stored.compactMapValues { value in
            guard let list = value as? [String] else { return nil }
            return Set(list)
        }
    }

    func categories(of series: String) -> Set<String> {
        membership[series] ?? []
    }

    func contains(_ name: String) -> Bool {
        names.contains { $0.caseInsensitiveCompare(name) == .orderedSame }
    }

    /// Adds a name once. Returns false for an empty name or one already there.
    @discardableResult
    func add(_ raw: String) -> Bool {
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, !contains(name) else { return false }
        names.append(name)
        saveNames()
        return true
    }

    @discardableResult
    func rename(_ old: String, to raw: String) -> Bool {
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, !contains(name), let index = names.firstIndex(of: old) else { return false }
        names[index] = name
        for (series, set) in membership where set.contains(old) {
            var updated = set
            updated.remove(old)
            updated.insert(name)
            membership[series] = updated
        }
        saveNames()
        saveMembership()
        return true
    }

    func remove(_ name: String) {
        names.removeAll { $0 == name }
        for (series, set) in membership where set.contains(name) {
            var updated = set
            updated.remove(name)
            membership[series] = updated.isEmpty ? nil : updated
        }
        saveNames()
        saveMembership()
    }

    func move(from source: Int, to destination: Int) {
        guard names.indices.contains(source) else { return }
        let name = names.remove(at: source)
        names.insert(name, at: min(max(destination, 0), names.count))
        saveNames()
    }

    func set(_ selected: Set<String>, for series: String) {
        membership[series] = selected.isEmpty ? nil : selected
        saveMembership()
    }

    func toggle(_ name: String, for series: String) {
        var picked = categories(of: series)
        if picked.contains(name) { picked.remove(name) } else { picked.insert(name) }
        set(picked, for: series)
    }

    /// Drops the categories of series that are no longer saved, so a removed
    /// series does not leave a row behind for ever.
    func prune(keeping ids: Set<String>) {
        let before = membership.count
        membership = membership.filter { ids.contains($0.key) }
        if membership.count != before { saveMembership() }
    }

    private func saveNames() {
        UserDefaults.standard.set(names, forKey: Self.namesKey)
    }

    private func saveMembership() {
        UserDefaults.standard.set(membership.mapValues { Array($0) }, forKey: Self.membershipKey)
    }
}

/// How long each series was when its reader last had all of it read. Only the
/// fact of having been caught up needs remembering: the chapter counts come
/// from the whole chapter lists the series page caches, so this is a small
/// list of series ids and one number each.
@MainActor
final class CatchUpStore: ObservableObject {
    static let shared = CatchUpStore()

    /// `SavedManga.id` → its chapter count the last time every chapter was read.
    @Published private(set) var counts: [String: Int] = [:]

    private static let key = "caughtUpChapterCounts"

    init() {
        let stored = UserDefaults.standard.dictionary(forKey: Self.key) ?? [:]
        counts = stored.compactMapValues { ($0 as? NSNumber)?.intValue }
    }

    func caughtUpThrough(_ series: String) -> Int? {
        counts[series]
    }

    /// Records that the reader has every chapter of a series read. A series
    /// that is only part read teaches this nothing, so a reader who is partway
    /// through is never mistaken for one who was caught up.
    func note(_ series: String, read: Int, total: Int) {
        guard total > 0, read >= total else { return }
        // A list shorter than the one this series was caught up on is a stale
        // or trimmed list, not the series losing chapters. Taking it would move
        // the catch-up point backwards and invent new chapters later.
        guard total >= counts[series, default: 0] else { return }
        guard counts[series] != total else { return }
        counts[series] = total
        save()
    }

    /// Drops series that are no longer saved, so a removed series does not
    /// leave a row behind for ever.
    func prune(keeping ids: Set<String>) {
        let kept = counts.filter { ids.contains($0.key) }
        guard kept.count != counts.count else { return }
        counts = kept
        save()
    }

    private func save() {
        UserDefaults.standard.set(counts, forKey: Self.key)
    }
}

/// A shelf worked out from reading progress instead of stored, so it is always
/// right and the reader never has to file anything.
enum SmartShelf: String, CaseIterable, Identifiable {
    case reading = "Reading"
    case caughtUp = "Caught Up"
    case behind = "Behind"
    case completed = "Completed"
    case notStarted = "Not Started"

    var id: String { rawValue }

    var icon: String {
        switch self {
        case .reading: return "book"
        case .caughtUp: return "checkmark.circle"
        case .behind: return "arrow.up.circle"
        case .completed: return "flag.checkered"
        case .notStarted: return "circle.dashed"
        }
    }

    /// The shelf for one series. `total` is 0 while its chapter list is not
    /// known, which puts the series on no smart shelf rather than the wrong one.
    /// `caughtUpThrough` is how many chapters the series had when the reader
    /// last had all of it read, so a longer list now means new chapters have
    /// appeared since and the reader is behind rather than still reading.
    static func shelf(status: String, read: Int, total: Int, caughtUpThrough: Int? = nil) -> SmartShelf? {
        guard total > 0 else { return nil }
        if read >= total {
            return isFinished(status) ? .completed : .caughtUp
        }
        if read == 0 {
            return .notStarted
        }
        if let caughtUpThrough, total > caughtUpThrough {
            return .behind
        }
        return .reading
    }

    /// A series the source has finished publishing, so having read all of it
    /// means the series is done rather than the reader being caught up.
    private static func isFinished(_ status: String) -> Bool {
        let value = status.lowercased()
        return value.contains("completed") || value.contains("finished")
    }
}

/// The Library's shelf picker: All, Uncategorized, the four smart shelves and
/// the reader's own categories, in the shape Aidoku gives the same menu.
struct ShelfMenu: View {
    @ObservedObject var categories = CategoryStore.shared
    /// The selected shelf, or nil for All.
    @Binding var selection: String?
    /// Opens the screen that adds, renames and deletes categories.
    let onEdit: () -> Void

    var body: some View {
        Menu {
            Picker("Shelf", selection: $selection) {
                Text("All").tag(String?.none)
                Text("Uncategorized").tag(String?.some(Self.uncategorized))
                Section("Smart") {
                    ForEach(SmartShelf.allCases) { shelf in
                        Label(shelf.rawValue, systemImage: shelf.icon).tag(String?.some(shelf.rawValue))
                    }
                }
                if !categories.names.isEmpty {
                    Section("Categories") {
                        ForEach(categories.names, id: \.self) { name in
                            Text(name).tag(String?.some(name))
                        }
                    }
                }
            }
            .pickerStyle(.inline)
            Divider()
            Button("Edit Categories…", action: onEdit)
        } label: {
            Label(selection ?? "All", systemImage: "line.3.horizontal.decrease.circle")
                .font(.callout)
                .lineLimit(1)
        }
        .frame(maxWidth: 200, alignment: .leading)
        .buttonStyle(.glass)
        .menuStyle(.button)
        .help("Filter the library by shelf")
        .accessibilityLabel("Library shelf")
    }

    /// A tag of its own, so "Uncategorized" cannot collide with a category
    /// someone names the same way.
    static let uncategorized = "\u{0}uncategorized"
}

extension String {
    /// Whether this shelf tag is the Uncategorized one.
    var isUncategorizedShelf: Bool { self == ShelfMenu.uncategorized }
}

/// Which shelves a series sits in: the checkmark list Aidoku opens from a long
/// press on the bookmark.
struct CategoryPickerView: View {
    @ObservedObject var categories = CategoryStore.shared
    /// `SavedManga.id` of the series being filed.
    let series: String
    let title: String
    @Environment(\.dismiss) private var dismiss
    @State private var adding = false
    @State private var newName = ""

    var body: some View {
        NavigationStack {
            Form {
                Section("Categories") {
                    if categories.names.isEmpty {
                        Text("No categories yet. Add one below.")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(categories.names, id: \.self) { name in
                        Button {
                            categories.toggle(name, for: series)
                        } label: {
                            HStack {
                                Text(name).foregroundStyle(.primary)
                                Spacer()
                                if categories.categories(of: series).contains(name) {
                                    Image(systemName: "checkmark").foregroundStyle(.tint)
                                }
                            }
                        }
                    }
                    Button {
                        adding = true
                    } label: {
                        Label("New Category", systemImage: "plus")
                    }
                }
                Section {
                    Text("Reading, Caught Up, Behind, Completed and Not Started fill themselves from your progress.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .formStyle(.grouped)
            .navigationTitle(title)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .alert("New Category", isPresented: $adding) {
                TextField("Category name", text: $newName)
                Button("Cancel", role: .cancel) { newName = "" }
                Button("Add") {
                    if categories.add(newName) {
                        categories.toggle(newName.trimmingCharacters(in: .whitespacesAndNewlines), for: series)
                    }
                    newName = ""
                }
            }
        }
        #if os(iOS)
        .presentationDetents([.medium, .large])
        #else
        .frame(minWidth: 420, minHeight: 420)
        #endif
    }
}

/// Settings → Categories: add, rename, delete and reorder the reader's shelves.
struct CategoriesSettingsView: View {
    @ObservedObject var categories = CategoryStore.shared
    @Environment(\.dismiss) private var dismiss
    @State private var adding = false
    @State private var newName = ""
    @State private var renaming: String?
    @State private var renameText = ""

    var body: some View {
        NavigationStack {
            List {
                Section {
                    if categories.names.isEmpty {
                        Text("No categories yet.")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(categories.names, id: \.self) { name in
                        HStack {
                            Text(name)
                            Spacer()
                            Button {
                                renaming = name
                                renameText = name
                            } label: {
                                Image(systemName: "pencil")
                            }
                            .buttonStyle(.borderless)
                            .accessibilityLabel("Rename \(name)")
                        }
                    }
                    .onDelete { offsets in
                        for index in offsets where categories.names.indices.contains(index) {
                            categories.remove(categories.names[index])
                        }
                    }
                    .onMove { source, destination in
                        if let index = source.first {
                            categories.move(from: index, to: destination)
                        }
                    }
                    Button {
                        adding = true
                    } label: {
                        Label("Add Category", systemImage: "plus")
                    }
                } header: {
                    Text("Your categories")
                } footer: {
                    Text("File a series from its bookmark: tap and hold it to pick shelves.")
                }

                Section("Smart shelves") {
                    ForEach(SmartShelf.allCases) { shelf in
                        Label {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(shelf.rawValue)
                                Text(shelf.explanation)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        } icon: {
                            Image(systemName: shelf.icon)
                        }
                    }
                }
            }
            .navigationTitle("Categories")
            #if os(iOS)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
                ToolbarItem(placement: .topBarLeading) { EditButton() }
            }
            #else
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            #endif
            .alert("New Category", isPresented: $adding) {
                TextField("Category name", text: $newName)
                Button("Cancel", role: .cancel) { newName = "" }
                Button("Add") {
                    categories.add(newName)
                    newName = ""
                }
            }
            .alert("Rename Category", isPresented: Binding(
                get: { renaming != nil },
                set: { if !$0 { renaming = nil } }
            )) {
                TextField("Category name", text: $renameText)
                Button("Cancel", role: .cancel) { renaming = nil }
                Button("Rename") {
                    if let old = renaming {
                        categories.rename(old, to: renameText)
                    }
                    renaming = nil
                }
            }
        }
        #if os(iOS)
        .presentationDetents([.large])
        #else
        .frame(minWidth: 460, minHeight: 480)
        #endif
    }
}

extension SmartShelf {
    /// One line under the shelf's name, for the settings screen.
    var explanation: String {
        switch self {
        case .reading: return "Started, with chapters left to read."
        case .caughtUp: return "Every chapter read, and the series is still running."
        case .behind: return "You had read every chapter, and new ones have appeared since."
        case .completed: return "Every chapter read on a finished series."
        case .notStarted: return "Saved but not started."
        }
    }
}
