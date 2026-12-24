import RoomyCore
import SwiftUI

/// The minimum sizes the Find in scan size chip offers.
enum SizeFilter: CaseIterable, Identifiable {
    case any, megabytes10, megabytes100, gigabyte

    var id: Self { self }

    var label: String {
        switch self {
        case .any: return String(localized: "Any size")
        case .megabytes10: return String(localized: "Over 10 MB")
        case .megabytes100: return String(localized: "Over 100 MB")
        case .gigabyte: return String(localized: "Over 1 GB")
        }
    }

    var minimumBytes: Int64 {
        switch self {
        case .any: return 0
        case .megabytes10: return 10_000_000
        case .megabytes100: return 100_000_000
        case .gigabyte: return 1_000_000_000
        }
    }
}

/// The state of Find in scan: what is typed and chosen, and the results of the last search of the current scan.
///
/// A search runs off the main thread on a snapshot of the scan. Each change to the criteria or the scan cancels the
/// search still running, after a short pause, so typing does not start a search for every key.
@MainActor
@Observable
final class ScanSearchModel {
    /// Everything the search is built from. `AgeFilter` supplies the "not modified for" cutoff.
    struct Criteria: Equatable {
        var text = ""
        var kind: FileCategory?
        var size: SizeFilter = .any
        var age: AgeFilter = .any
        var includeFolders = false
    }

    var criteria = Criteria()
    /// Whether the search field of the toolbar is showing and has the focus.
    var isPresented = false
    private(set) var results: ScanSearchResults?
    private(set) var isSearching = false
    /// Counts each new search, so the list can play its entrance again for it. The same search run again on a changed
    /// scan (after trashing a result, say) keeps the count, so the list keeps its place.
    private(set) var generation = 0
    /// The criteria the current results were found with.
    @ObservationIgnored private var resultsCriteria: Criteria?

    @ObservationIgnored private var pending: Task<Void, Never>?
    /// The scan the results were made from. Their indexes mean nothing in another scan, so they are shown only for it.
    @ObservationIgnored private weak var resultsTree: ScanTree?

    /// The results for `tree`, or nil while they are of another scan or not made yet.
    func results(in tree: ScanTree?) -> ScanSearchResults? {
        guard let tree, tree === resultsTree else { return nil }
        return results
    }

    /// True while any filter narrows the scan. The results replace the folder list only then.
    var isActive: Bool {
        !criteria.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || criteria.kind != nil || criteria.size != .any || criteria.age != .any
    }

    /// Back to the folder view, with every filter cleared.
    func clear() {
        criteria = Criteria()
        cancel()
        results = nil
        resultsTree = nil
        resultsCriteria = nil
        isSearching = false
    }

    /// Stops a search still running, before the scan it reads is changed on the main thread.
    func stopSearch() {
        cancel()
        isSearching = false
    }

    /// Searches `tree` for the current criteria. Call it when the criteria change and when the scan changes.
    func refresh(tree: ScanTree?) {
        cancel()
        guard isActive, let tree else {
            results = nil
            resultsTree = nil
            isSearching = false
            return
        }
        if tree !== resultsTree {
            // Results of another scan must not be shown, not even while this one is searched.
            results = nil
            resultsTree = nil
        }
        let search = makeSearch()
        let searched = criteria
        let snapshot = tree.searchSnapshot()
        isSearching = true
        pending = Task { [weak self] in
            // A short pause: a search for each key typed would only be thrown away.
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled else { return }
            let work = Task.detached(priority: .userInitiated) { try search.run(on: snapshot) }
            let found = await withTaskCancellationHandler {
                try? await work.value
            } onCancel: {
                work.cancel()
            }
            guard !Task.isCancelled, let self else { return }
            self.results = found
            self.resultsTree = tree
            self.isSearching = false
            if self.resultsCriteria != searched { self.generation += 1 }
            self.resultsCriteria = searched
        }
    }

    private func cancel() {
        pending?.cancel()
        pending = nil
    }

    private func makeSearch() -> ScanSearch {
        ScanSearch(
            text: criteria.text,
            kind: criteria.kind,
            minimumSize: criteria.size.minimumBytes,
            modifiedBefore: criteria.age.cutoff,
            includeFolders: criteria.includeFolders
        )
    }
}
