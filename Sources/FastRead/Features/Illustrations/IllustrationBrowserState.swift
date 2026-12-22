import FastReadCore
import Observation

@MainActor
@Observable
final class IllustrationBrowserState {
    private(set) var items: [IllustrationItem]?
    private(set) var index = 0
    private(set) var loadError: String?
    var showsGrid = false
    var hidesSmallImages = false {
        didSet { applyFilters() }
    }
    var hidesDuplicates = false {
        didSet { applyFilters() }
    }

    @ObservationIgnored private var allItems: [IllustrationItem] = []

    var current: IllustrationItem? {
        guard let items, items.indices.contains(index) else { return nil }
        return items[index]
    }
    var hasPrevious: Bool { index > 0 }
    var hasNext: Bool { index + 1 < (items?.count ?? 0) }

    func load(from source: IllustrationSource) async {
        guard items == nil else { return }
        let loaded: [IllustrationItem]
        loadError = nil
        do {
            switch source {
            case .epub(let epub):
                loaded = await epub.illustrations()
            case .pdf(let pdf):
                loaded = try await pdf.illustrations()
            }
        } catch {
            if !Task.isCancelled { loadError = error.localizedDescription }
            return
        }
        guard !Task.isCancelled else { return }
        allItems = loaded
        items = []
        applyFilters()
    }

    func show(_ item: IllustrationItem) {
        guard let next = items?.firstIndex(where: { $0.id == item.id }) else { return }
        index = next
        showsGrid = false
    }

    func step(_ delta: Int) {
        guard let items, items.indices.contains(index + delta) else { return }
        index += delta
        showsGrid = false
    }

    private func applyFilters() {
        guard items != nil else { return }
        let previous = current?.occurrenceIndex
        let filtered = EPUBIllustrationExtractor.filter(
            allItems,
            hideSmallOrnaments: hidesSmallImages,
            hideDuplicates: hidesDuplicates
        )
        index = previous.flatMap { occurrence in
            filtered.firstIndex { $0.occurrenceIndex >= occurrence } ?? filtered.indices.last
        } ?? 0
        items = filtered
    }
}
