import RoomyCore
import SwiftUI

/// Find in scan in the main window: the search field in the toolbar, ⌘F, and the search's effect on the list.
extension View {
    /// Adds the toolbar search field and runs the search whenever its criteria or the scan change.
    func findInScan() -> some View {
        modifier(FindInScanModifier())
    }
}

private struct FindInScanModifier: ViewModifier {
    @Environment(AppModel.self) private var model

    func body(content: Content) -> some View {
        @Bindable var find = model.find
        content
            .searchable(text: $find.criteria.text, isPresented: $find.isPresented, placement: .toolbar,
                        prompt: Text("Find in scan"))
            .background(alignment: .topLeading) {
                // Hidden button: ⌘F opens the search field, the way Find works in other Mac apps.
                Button { find.isPresented = true } label: { Color.clear.frame(width: 1, height: 1) }
                    .keyboardShortcut("f", modifiers: .command)
                    .opacity(0)
                    .accessibilityHidden(true)
            }
            .onChange(of: model.find.criteria) { _, _ in model.find.refresh(tree: model.tree) }
            .onChange(of: model.treeVersion) { _, _ in model.find.refresh(tree: model.tree) }
            // The scan may have changed while no window was open to see it: search the one shown now.
            .onAppear { if model.find.results(in: model.tree) == nil { model.find.refresh(tree: model.tree) } }
    }
}

/// The kind, size, age and folder chips above the list, shown while the search field is open or a filter is set.
struct FindFilterBar: View {
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        @Bindable var find = model.find
        HStack(spacing: 6) {
            Menu {
                Picker("Kind", selection: $find.criteria.kind) {
                    Text("All kinds").tag(FileCategory?.none)
                    ForEach(FileCategory.allCases.filter { $0 != .folder }, id: \.self) { category in
                        Label(category.title, systemImage: category.symbol).tag(Optional(category))
                    }
                }
                .labelsHidden()
            } label: {
                FindChip(title: find.criteria.kind?.title ?? String(localized: "All kinds"),
                         symbol: find.criteria.kind?.symbol ?? "square.grid.2x2",
                         isOn: find.criteria.kind != nil)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .accessibilityLabel(String(localized: "Kind"))

            Menu {
                Picker("Size", selection: $find.criteria.size) {
                    ForEach(SizeFilter.allCases) { Text($0.label).tag($0) }
                }
                .labelsHidden()
            } label: {
                FindChip(title: find.criteria.size.label, symbol: "scalemass", isOn: find.criteria.size != .any)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .accessibilityLabel(String(localized: "Size"))

            Menu {
                Picker("Age", selection: $find.criteria.age) {
                    ForEach(AgeFilter.allCases) { Text($0.label).tag($0) }
                }
                .labelsHidden()
            } label: {
                FindChip(title: find.criteria.age.label, symbol: "clock", isOn: find.criteria.age != .any)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .accessibilityLabel(String(localized: "Age"))

            Button {
                find.criteria.includeFolders.toggle()
            } label: {
                FindChip(title: String(localized: "Folders too"), symbol: "folder", isOn: find.criteria.includeFolders)
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(find.criteria.includeFolders ? .isSelected : [])
            .help(String(localized: "Also list folders that match"))

            Spacer(minLength: 0)

            if find.isActive {
                Button {
                    find.clear()
                } label: {
                    Text("Clear search")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(Color.accentColor)
                }
                .buttonStyle(.plain)
                .transition(.opacity)
            }
        }
        .padding(.horizontal, Space.l)
        .padding(.bottom, Space.xs)
        .animation(Motion.quick.unless(reduceMotion), value: find.isActive)
    }
}

/// One capsule of the filter bar: filled while it narrows the scan.
private struct FindChip: View {
    let title: String
    let symbol: String
    let isOn: Bool

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: symbol)
                .font(.system(size: 10, weight: .semibold))
            Text(title)
                .font(.caption.weight(.medium))
                .lineLimit(1)
            Image(systemName: "chevron.down")
                .font(.system(size: 8, weight: .bold))
                .opacity(0.6)
        }
        .foregroundStyle(isOn ? Color.white : Color.secondary)
        .padding(.horizontal, 9)
        .padding(.vertical, 4)
        .background(Capsule().fill(isOn ? Color.accentColor : Color.primary.opacity(0.06)))
        .overlay(Capsule().strokeBorder(Palette.border, lineWidth: isOn ? 0 : 1))
        .contentShape(Capsule())
        .fixedSize()
    }
}

/// The results of the search, in place of the folder list while a search is active. Each row shows the item's
/// parent path, and every action of a row (selection, File Info, Quick Look, tray, the context menu) works as usual.
struct ScanSearchResultsView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        @Bindable var model = model
        let find = model.find

        if let tree = model.tree {
            if let results = find.results(in: tree) {
                // Indexes are checked against the scan again, as a safety net for a scan that changed under them.
                let rows = results.matches.filter { $0 < tree.count && !tree.flags($0).contains(.removed) }
                VStack(spacing: 0) {
                    summary(results)
                    if rows.isEmpty {
                        ContentUnavailableView("Nothing matches",
                                               systemImage: "magnifyingglass",
                                               description: Text("Try a shorter name, another kind, or a smaller size."))
                            .frame(maxHeight: .infinity)
                    } else {
                        let largest = max(1, tree.size(rows[0]))
                        let total = max(1, tree.size(ScanTree.root))
                        List(Array(rows.enumerated()), id: \.element, selection: $model.selection) { index, node in
                            ItemRow(node: node, fraction: Double(tree.size(node)) / Double(largest),
                                    share: Double(tree.size(node)) / Double(total), showsPath: true, index: index)
                                .itemRowStyle()
                        }
                        .listStyle(.plain)
                        .scrollContentBackground(.hidden)
                        // A new set of results plays its entrance again, one row after another.
                        .id(find.generation)
                        .accessibilityLabel(String(localized: "Search results"))
                        .contextMenu(forSelectionType: ScanTree.Index.self) { nodes in
                            if let node = nodes.first {
                                Button("Show in Folder") { showInFolder(node) }
                                NodeMenu(node: node)
                            }
                        } primaryAction: { nodes in
                            if let node = nodes.first { open(node) }
                        }
                        .onDeleteCommand {
                            if let node = model.selection { model.requestTrash(node) }
                        }
                    }
                }
            } else {
                ProgressView {
                    Text("Searching this scan…")
                }
                .controlSize(.large)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .transition(.opacity)
            }
        }
    }

    @ViewBuilder
    private func summary(_ results: ScanSearchResults) -> some View {
        let text = results.isTruncated
            ? String(format: String(localized: "Showing the %@ largest of %@ matches"),
                     ScanSearch.defaultLimit.formatted(), results.total.formatted())
            : String(format: String(localized: "%@ matches"), results.total.formatted())
        HStack {
            Text(text)
                .font(.caption)
                .foregroundStyle(.secondary)
                .contentTransition(.numericText(value: Double(results.total)))
            Spacer()
        }
        .padding(.horizontal, Space.l)
        .padding(.bottom, Space.xs)
        .accessibilityElement(children: .combine)
    }

    /// Opens a folder in the list (leaving the search), or opens a file in its app.
    private func open(_ node: ScanTree.Index) {
        guard let tree = model.tree else { return }
        if tree.kind(node) == .directory {
            leaveSearch()
            model.open(node)
        } else {
            model.activate(node)
        }
    }

    /// Leaves the search and selects the item in the folder that holds it.
    private func showInFolder(_ node: ScanTree.Index) {
        guard let tree = model.tree, let parent = tree.parent(node) else { return }
        leaveSearch()
        model.go(to: parent)
        model.selection = node
    }

    /// Back to the folder list, with the folder filter cleared too, so the item is listed where it lives.
    private func leaveSearch() {
        model.find.clear()
        model.tab = .folders
        model.searchText = ""
    }
}
