/// A drop names the rows the user could see. A sync may change the register before it lands.
public enum OverviewOrder: Equatable, Sendable {
    case automatic
    case manual([String])

    public var isManual: Bool {
        if case .manual = self { return true }
        return false
    }

    /// Only exchange the slots of accounts that are still present and were offered for moving.
    /// A returning account not in the drag keeps its place, as does a newly appended account.
    public func applying<Row>(to current: [Row], id: KeyPath<Row, String>) -> [Row] {
        guard case .manual(let ids) = self else { return current }
        var remaining = Dictionary(uniqueKeysWithValues: current.lazy.map { ($0[keyPath: id], $0) })
        var moved = ids.compactMap { remaining.removeValue(forKey: $0) }.makeIterator()
        return current.map { row in
            if remaining[row[keyPath: id]] != nil { return row }
            return moved.next() ?? row
        }
    }
}
