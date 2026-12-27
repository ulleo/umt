import Foundation

/// Sidebar choices start a new path. Links between a disk and its volumes are reversible.
struct DriveNavigation {
    enum Page: Equatable {
        case overview
        case drive(UInt64)
        case volume(String?)
    }

    // Keep the overview's expansion state alive even when the sidebar resets history.
    private(set) var hasOverview = false
    private(set) var page: Page = .volume(nil) {
        didSet { if page == .overview { hasOverview = true } }
    }
    private var history: [Page] = []
    var canGoBack: Bool { !history.isEmpty }
    var browsing: Bool {
        if case .volume = page { return false }
        return true
    }

    mutating func select(_ destination: Page) {
        history = []
        page = destination
    }

    mutating func open(_ destination: Page) {
        guard destination != page else { return }
        if let index = history.firstIndex(of: destination) {
            history.removeSubrange(index...)
        } else {
            history.append(page)
        }
        page = destination
    }

    mutating func back() {
        if let previous = history.popLast() { page = previous }
    }

    mutating func update(drives: [UInt64], volumes: [String], preferredVolume: String?) {
        func available(_ page: Page) -> Bool {
            switch page {
            case .overview: return true
            case .drive(let id): return drives.contains(id)
            case .volume(let uuid): return uuid.map(volumes.contains) ?? false
            }
        }
        history.removeAll { !available($0) }
        if !available(page) {
            page = history.popLast() ?? (browsing ? .overview : .volume(preferredVolume))
        }
    }
}
