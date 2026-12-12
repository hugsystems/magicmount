import SwiftUI

/// How a table in Settings is sorted: by one column, up or down. Without one,
/// in the order things were added.
struct ListSort: Equatable {
    enum Column: String { case name, use, auto }
    var column: Column
    var ascending = true

    /// A click on a column title: first up, then down, then back to the order added.
    static func next(after sort: ListSort?, clicking column: Column) -> ListSort? {
        guard let sort, sort.column == column else { return ListSort(column: column) }
        return sort.ascending ? ListSort(column: column, ascending: false) : nil
    }

    /// Saved as "name" or "-name".
    init?(text: String?) {
        guard let text, !text.isEmpty else { return nil }
        let descending = text.hasPrefix("-")
        guard let column = Column(rawValue: descending ? String(text.dropFirst()) : text) else { return nil }
        self.init(column: column, ascending: !descending)
    }

    init(column: Column, ascending: Bool = true) {
        self.column = column
        self.ascending = ascending
    }

    var text: String { (ascending ? "" : "-") + column.rawValue }

    /// Names like the Finder: "pc2" before "pc10", case doesn't matter.
    static func compareNames(_ a: String, _ b: String) -> ComparisonResult {
        a.localizedStandardCompare(b)
    }

    /// Sorts stably, so equal items keep the order they were added in.
    /// Use and Auto-Mount put the servers with the most checked shares first.
    func sorted(_ servers: [Server]) -> [Server] {
        stable(servers) { a, b in
            switch column {
            case .name: Self.compareNames(a.title, b.title)
            case .use: Self.compare(b.chosen.count, a.chosen.count)
            case .auto: Self.compare(b.chosen.filter(b.connectsAutomatically).count,
                                     a.chosen.filter(a.connectsAutomatically).count)
            }
        }
    }

    /// The shares of one server, in the same order.
    func sorted(_ shares: [String], of server: Server) -> [String] {
        stable(shares) { a, b in
            switch column {
            case .name: Self.compareNames(a, b)
            case .use: Self.compare(server.isChosen(b) ? 1 : 0, server.isChosen(a) ? 1 : 0)
            case .auto: Self.compare(server.connectsAutomatically(b) ? 1 : 0, server.connectsAutomatically(a) ? 1 : 0)
            }
        }
    }

    func sorted(_ credentials: [Credential]) -> [Credential] {
        stable(credentials) { a, b in Self.compareNames(a.user, b.user) }
    }

    private func stable<T>(_ items: [T], by compare: (T, T) -> ComparisonResult) -> [T] {
        items.enumerated().sorted { a, b in
            var result = compare(a.element, b.element)
            if !ascending { result = Self.flipped(result) }
            return result == .orderedSame ? a.offset < b.offset : result == .orderedAscending
        }.map(\.element)
    }

    private static func compare(_ a: Int, _ b: Int) -> ComparisonResult {
        a == b ? .orderedSame : (a < b ? .orderedAscending : .orderedDescending)
    }

    private static func flipped(_ result: ComparisonResult) -> ComparisonResult {
        switch result {
        case .orderedAscending: .orderedDescending
        case .orderedDescending: .orderedAscending
        case .orderedSame: .orderedSame
        }
    }
}

extension Optional where Wrapped == ListSort {
    func sorted(_ servers: [Server]) -> [Server] { self?.sorted(servers) ?? servers }
    func sorted(_ shares: [String], of server: Server) -> [String] { self?.sorted(shares, of: server) ?? shares }
    func sorted(_ credentials: [Credential]) -> [Credential] { self?.sorted(credentials) ?? credentials }
}

/// A column title that sorts its table when clicked, with an arrow while it does.
struct SortTitle: View {
    let title: LocalizedStringKey
    let column: ListSort.Column
    @Binding var sort: ListSort?
    var alignment: Alignment = .center

    var body: some View {
        Button {
            sort = ListSort.next(after: sort, clicking: column)
        } label: {
            HStack(spacing: 3) {
                Text(title)
                if sort?.column == column {
                    Image(systemName: sort!.ascending ? "chevron.up" : "chevron.down")
                        .font(.caption2.weight(.semibold))
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(title))
        .accessibilityValue(sort?.column == column ? Text(sort!.ascending ? "Ascending" : "Descending") : Text(""))
        .frame(maxWidth: alignment == .leading ? .infinity : nil, alignment: alignment)
    }
}
