import Foundation

/// Mail.app-style list selection over row ids in list order: anchor for ranges, focus for the reader.
public struct ListSelection: Equatable, Sendable {
    public private(set) var ids: Set<String> = []
    public private(set) var anchor: String?
    /// The most recently reached row; the reader shows it.
    public private(set) var focus: String?

    public init() {}

    public var isEmpty: Bool { ids.isEmpty }
    public var count: Int { ids.count }
    public func contains(_ id: String) -> Bool { ids.contains(id) }

    public func ordered(in rows: [String]) -> [String] {
        rows.filter(ids.contains)
    }

    public mutating func clear() {
        self = ListSelection()
    }

    /// Plain click or arrow: just this row.
    public mutating func select(_ id: String) {
        ids = [id]
        anchor = id
        focus = id
    }

    /// ↑/↓: a single selection one row from the focus.
    public mutating func move(by delta: Int, in rows: [String]) {
        guard !rows.isEmpty else { return }
        guard let focus, let index = rows.firstIndex(of: focus) else {
            select(delta > 0 ? rows[0] : rows[rows.count - 1])
            return
        }
        select(rows[clamp(index + delta, rows)])
    }

    /// ⇧↑/⇧↓: moves the focus and selects from the anchor to it, shrinking when heading back towards the anchor.
    public mutating func extend(by delta: Int, in rows: [String]) {
        guard let focus, let anchor, let index = rows.firstIndex(of: focus), rows.contains(anchor) else {
            move(by: delta, in: rows)
            return
        }
        extend(to: rows[clamp(index + delta, rows)], in: rows)
    }

    /// ⇧-click: the range from the anchor to `id`, keeping rows added with ⌘-click.
    public mutating func extend(to id: String, in rows: [String]) {
        guard let anchor, rows.contains(anchor), rows.contains(id) else {
            select(id)
            return
        }
        let old = focus.flatMap { range(anchor, $0, rows) } ?? []
        ids.subtract(old)
        ids.formUnion(range(anchor, id, rows) ?? [id])
        focus = id
    }

    /// ⌘-click: adds or removes one row.
    public mutating func toggle(_ id: String, in rows: [String]) {
        if ids.contains(id) {
            ids.remove(id)
            let remaining = ordered(in: rows)
            if focus == id || focus.map({ !ids.contains($0) }) == true { focus = remaining.last }
            anchor = focus
        } else {
            ids.insert(id)
            anchor = id
            focus = id
        }
    }

    public mutating func selectAll(_ rows: [String]) {
        guard !rows.isEmpty else { return }
        ids = Set(rows)
        anchor = rows[0]
        if focus == nil || !ids.contains(focus!) { focus = rows[0] }
    }

    /// Keeps the selection valid after the list changes; when every selected row has gone, selects the next one.
    public mutating func reconcile(old: [String], new: [String]) {
        guard !ids.isEmpty else { return }
        let present = Set(new)
        let remaining = ids.intersection(present)
        if !remaining.isEmpty {
            ids = remaining
            if let focus, !present.contains(focus) { self.focus = new.last(where: remaining.contains) }
            if let anchor, !present.contains(anchor) { self.anchor = focus }
            return
        }
        if let next = Self.next(afterRemoving: ids, in: old, keeping: present) {
            select(next)
        } else {
            clear()
        }
    }

    /// The row that takes over when `removed` go: the first one left after the removed block, else the nearest before it.
    public static func next(afterRemoving removed: Set<String>, in rows: [String]) -> String? {
        next(afterRemoving: removed, in: rows, keeping: Set(rows).subtracting(removed))
    }

    private static func next(afterRemoving removed: Set<String>, in rows: [String], keeping present: Set<String>) -> String? {
        let removedIndexes = rows.indices.filter { removed.contains(rows[$0]) }
        guard let first = removedIndexes.first, let last = removedIndexes.last else { return nil }
        return rows[(last + 1)...].first(where: present.contains) ?? rows[..<first].last(where: present.contains)
    }

    private func clamp(_ index: Int, _ rows: [String]) -> Int {
        min(max(index, 0), rows.count - 1)
    }

    private func range(_ a: String, _ b: String, _ rows: [String]) -> Set<String>? {
        guard let i = rows.firstIndex(of: a), let j = rows.firstIndex(of: b) else { return nil }
        return Set(rows[min(i, j) ... max(i, j)])
    }
}
