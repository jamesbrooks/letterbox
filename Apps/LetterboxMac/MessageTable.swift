import AppKit
import LetterboxCore
import SwiftUI

/// The message list as a cell-reusing NSTableView, so memory stays flat however far you scroll.
struct MessageTable: NSViewRepresentable {
    @Environment(\.theme) private var theme
    let sections: [ListSection]
    @Binding var selectedID: Conversation.ID?

    enum Item: Equatable {
        case header(DayGroup)
        case row(ListRow)
    }

    static let rowHeight: CGFloat = 86
    static let headerHeight: CGFloat = 30

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSView {
        let table = NSTableView()
        table.headerView = nil
        table.style = .plain
        table.intercellSpacing = .zero
        table.selectionHighlightStyle = .none
        table.floatsGroupRows = false
        table.usesAutomaticRowHeights = false
        table.allowsEmptySelection = true
        table.focusRingType = .none
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("message"))
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        table.dataSource = context.coordinator
        table.delegate = context.coordinator

        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = true
        scroll.automaticallyAdjustsContentInsets = false
        scroll.contentInsets = NSEdgeInsetsZero
        let header = HeaderCellView()
        header.isHidden = true
        let container = NSView()
        for view in [scroll, header] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            container.addSubview(view)
        }
        NSLayoutConstraint.activate([
            scroll.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            scroll.topAnchor.constraint(equalTo: container.topAnchor),
            scroll.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            header.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            header.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -14),
            header.topAnchor.constraint(equalTo: container.topAnchor),
            header.heightAnchor.constraint(equalToConstant: MessageTable.headerHeight),
        ])
        context.coordinator.table = table
        context.coordinator.pinned = header
        context.coordinator.observeScrolling(scroll)
        context.coordinator.apply(self, force: true)
        return container
    }

    func updateNSView(_ container: NSView, context: Context) {
        context.coordinator.apply(self, force: false)
    }

    @MainActor
    final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate {
        var parent: MessageTable
        weak var table: NSTableView?
        private var items: [Item] = []
        private var theme: Theme?
        private var selectedID: Conversation.ID?
        private var updatingSelection = false
        private var pinnedTitle: String?
        var pinned: HeaderCellView?
        private var scrollObserver: NSObjectProtocol?

        func observeScrolling(_ scroll: NSScrollView) {
            scroll.contentView.postsBoundsChangedNotifications = true
            scrollObserver = NotificationCenter.default.addObserver(forName: NSView.boundsDidChangeNotification, object: scroll.contentView, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.updatePinnedHeader() }
            }
        }

        private func updatePinnedHeader() {
            guard let table, let scroll = table.enclosingScrollView else { return }
            let top = scroll.contentView.bounds.minY
            let index = table.row(at: NSPoint(x: 1, y: top + 1))
            var title: String?
            if top > 0, index >= 0 {
                for candidate in stride(from: index, through: 0, by: -1) {
                    if case .header(let group) = items[candidate] {
                        title = group.title
                        break
                    }
                }
            }
            pinned?.isHidden = title == nil
            if let title, title != pinnedTitle {
                pinnedTitle = title
                pinned?.configure(title: title, theme: parent.theme)
            }
        }

        init(_ parent: MessageTable) {
            self.parent = parent
        }

        func apply(_ parent: MessageTable, force: Bool) {
            self.parent = parent
            guard let table else { return }
            let newItems = parent.sections.flatMap { [Item.header($0.group)] + $0.rows.map(Item.row) }
            let themeChanged = theme != parent.theme
            theme = parent.theme
            table.backgroundColor = NSColor(parent.theme.color(.list))
            table.enclosingScrollView?.backgroundColor = table.backgroundColor
            if force || themeChanged || newItems != items {
                items = newItems
                selectedID = parent.selectedID
                updatingSelection = true
                table.reloadData()
                updatingSelection = false
                syncSelection()
                pinnedTitle = nil
                updatePinnedHeader()
            } else if selectedID != parent.selectedID {
                let previous = selectedID
                selectedID = parent.selectedID
                refresh(ids: [previous, selectedID])
                syncSelection()
            }
        }

        private func syncSelection() {
            guard let table else { return }
            updatingSelection = true
            defer { updatingSelection = false }
            if let selectedID, let index = items.firstIndex(where: { if case .row(let row) = $0 { row.id == selectedID } else { false } }) {
                table.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false)
            } else {
                table.deselectAll(nil)
            }
        }

        private func refresh(ids: [Conversation.ID?]) {
            guard let table else { return }
            let visible = table.rows(in: table.visibleRect)
            for index in visible.lowerBound ..< visible.upperBound {
                guard case .row(let row) = items[index], ids.contains(row.id),
                      let cell = table.view(atColumn: 0, row: index, makeIfNecessary: false) as? MessageCellView else { continue }
                cell.configure(row, isSelected: row.id == selectedID, theme: parent.theme)
            }
        }

        func numberOfRows(in tableView: NSTableView) -> Int { items.count }

        func tableView(_ tableView: NSTableView, isGroupRow row: Int) -> Bool {
            if case .header = items[row] { return true }
            return false
        }

        func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
            if case .header = items[row] { return MessageTable.headerHeight }
            return MessageTable.rowHeight
        }

        func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool {
            if case .row = items[row] { return true }
            return false
        }

        func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
            let view = tableView.makeView(withIdentifier: PlainRowView.identifier, owner: nil) as? PlainRowView ?? PlainRowView()
            view.identifier = PlainRowView.identifier
            view.fill = tableView.backgroundColor
            return view
        }

        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            switch items[row] {
            case .header(let group):
                let cell = tableView.makeView(withIdentifier: HeaderCellView.identifier, owner: nil) as? HeaderCellView ?? HeaderCellView()
                cell.configure(title: group.title, theme: parent.theme)
                return cell
            case .row(let item):
                let cell = tableView.makeView(withIdentifier: MessageCellView.identifier, owner: nil) as? MessageCellView ?? MessageCellView()
                cell.configure(item, isSelected: item.id == selectedID, theme: parent.theme)
                return cell
            }
        }

        func tableViewSelectionDidChange(_ notification: Notification) {
            guard !updatingSelection, let table else { return }
            let index = table.selectedRow
            guard index >= 0, case .row(let row) = items[index] else { return }
            let previous = selectedID
            selectedID = row.id
            refresh(ids: [previous, row.id])
            parent.selectedID = row.id
        }
    }
}

final class PlainRowView: NSTableRowView {
    static let identifier = NSUserInterfaceItemIdentifier("plainRow")
    var fill: NSColor = .clear

    override func drawBackground(in dirtyRect: NSRect) {
        fill.setFill()
        dirtyRect.fill()
    }

    override func drawSelection(in dirtyRect: NSRect) {}

    override var isOpaque: Bool { true }
}

extension ThemeColor {
    var nsColor: NSColor { NSColor(srgbRed: red, green: green, blue: blue, alpha: alpha) }
}

/// Text field that draws an opaque background, so AppKit can smooth the glyphs.
@MainActor private func label(_ font: NSFont, lines: Int = 1) -> NSTextField {
    let field = NSTextField(labelWithString: "")
    field.font = font
    field.maximumNumberOfLines = lines
    field.lineBreakMode = lines == 1 ? .byTruncatingTail : .byWordWrapping
    field.usesSingleLineMode = lines == 1
    field.cell?.wraps = lines > 1
    field.cell?.truncatesLastVisibleLine = true
    field.drawsBackground = true
    return field
}

final class MessageCellView: NSTableCellView {
    static let identifier = NSUserInterfaceItemIdentifier("message")

    private let sender = label(.systemFont(ofSize: 13, weight: .bold))
    private let time = label(.systemFont(ofSize: 11))
    private let subject = label(.systemFont(ofSize: 12))
    private let count = label(.systemFont(ofSize: 11))
    private let snippet = label(.systemFont(ofSize: 12), lines: 2)
    private let dot = NSView()
    private let divider = NSView()
    private var fill = NSColor.clear

    init() {
        super.init(frame: .zero)
        identifier = Self.identifier
        wantsLayer = true
        for view in [sender, time, subject, count, snippet, dot, divider] { addSubview(view) }
        time.alignment = .right
        count.alignment = .right
        dot.wantsLayer = true
        dot.layer?.cornerRadius = 4.5
        divider.wantsLayer = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isOpaque: Bool { true }
    override var isFlipped: Bool { true }

    func configure(_ row: ListRow, isSelected: Bool, theme: Theme) {
        let conversation = row.conversation
        fill = isSelected ? theme[.rowSelection].nsColor : theme[.list].nsColor
        let primary = isSelected ? theme[.rowSelectionText].nsColor : theme[.text].nsColor
        let secondary = isSelected ? theme[.rowSelectionSecondaryText].nsColor : theme[.secondaryText].nsColor
        layer?.backgroundColor = fill.cgColor
        for field in [sender, time, subject, count, snippet] { field.backgroundColor = fill }
        sender.stringValue = conversation.sender
        sender.textColor = primary
        time.stringValue = row.time
        time.textColor = secondary
        subject.stringValue = conversation.subject
        subject.textColor = primary
        count.stringValue = conversation.count > 1 ? "\(conversation.count)" : ""
        count.textColor = isSelected ? primary : theme[.threadCount].nsColor
        snippet.stringValue = conversation.snippet
        snippet.textColor = secondary
        dot.isHidden = !conversation.isUnread || isSelected
        dot.layer?.backgroundColor = theme[.accent].nsColor.cgColor
        divider.layer?.backgroundColor = theme[.divider].nsColor.cgColor
        setAccessibilityLabel([conversation.isUnread ? "Unread" : nil, conversation.sender, conversation.subject, row.time, conversation.snippet].compactMap { $0 }.joined(separator: ", "))
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let width = bounds.width
        let left: CGFloat = 30
        let right: CGFloat = 16
        let content = width - left - right
        let timeWidth = ceil(time.intrinsicContentSize.width)
        time.frame = NSRect(x: width - right - timeWidth, y: 10, width: timeWidth, height: 16)
        sender.frame = NSRect(x: left, y: 9, width: max(content - timeWidth - 8, 0), height: 17)
        let countWidth = count.stringValue.isEmpty ? 0 : ceil(count.intrinsicContentSize.width)
        count.frame = NSRect(x: width - right - countWidth, y: 28, width: countWidth, height: 15)
        subject.frame = NSRect(x: left, y: 28, width: max(content - countWidth - (countWidth > 0 ? 6 : 0), 0), height: 15)
        snippet.frame = NSRect(x: left, y: 45, width: content, height: 30)
        dot.frame = NSRect(x: 12, y: 13, width: 9, height: 9)
        divider.frame = NSRect(x: 0, y: bounds.height - 1, width: width, height: 1)
    }
}

final class HeaderCellView: NSTableCellView {
    static let identifier = NSUserInterfaceItemIdentifier("dayHeader")
    private let title = label(.systemFont(ofSize: 11, weight: .semibold))

    init() {
        super.init(frame: .zero)
        identifier = Self.identifier
        wantsLayer = true
        addSubview(title)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isOpaque: Bool { true }
    override var isFlipped: Bool { true }

    func configure(title text: String, theme: Theme) {
        let fill = theme[.list].nsColor
        layer?.backgroundColor = fill.cgColor
        title.backgroundColor = fill
        title.textColor = theme[.groupLabel].nsColor
        title.stringValue = text
        setAccessibilityLabel(text)
    }

    override func layout() {
        super.layout()
        title.frame = NSRect(x: 30, y: bounds.height - 19, width: max(bounds.width - 46, 0), height: 14)
    }
}
