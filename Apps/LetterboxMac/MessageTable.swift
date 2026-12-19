import AppKit
import LetterboxCore
import SwiftUI

/// The message list as a cell-reusing NSTableView, so memory stays flat however far you scroll.
struct MessageTable: NSViewRepresentable {
    @Environment(\.theme) private var theme
    let sections: [ListSection]
    let selection: ListSelection
    /// Search words to highlight in rows.
    let highlights: [String]
    let focusRequest: ListFocusRequest
    let mail: MailStore
    let model: AppModel

    enum Item: Equatable {
        case header(DayGroup)
        case row(ListRow)
        /// The last row while a label or folder has older mail to fetch.
        case loadingMore
    }

    static let rowHeight: CGFloat = 86
    static let headerHeight: CGFloat = 30
    static let footerHeight: CGFloat = 44

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSView {
        let table = ListTableView()
        table.coordinator = context.coordinator
        table.headerView = nil
        table.style = .plain
        table.intercellSpacing = .zero
        table.selectionHighlightStyle = .none
        table.floatsGroupRows = false
        table.usesAutomaticRowHeights = false
        table.allowsEmptySelection = true
        table.allowsMultipleSelection = true
        table.menu = context.coordinator.contextMenu
        table.focusRingType = .none
        table.setAccessibilityIdentifier("messageList")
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
        private var selection = ListSelection()
        let contextMenu = NSMenu()
        private var updatingSelection = false
        private var pinnedTitle: String?
        var pinned: HeaderCellView?
        private var scrollObserver: NSObjectProtocol?
        private var highlights: [String] = []
        private var focusToken: Int

        func observeScrolling(_ scroll: NSScrollView) {
            scroll.contentView.postsBoundsChangedNotifications = true
            scrollObserver = NotificationCenter.default.addObserver(forName: NSView.boundsDidChangeNotification, object: scroll.contentView, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.updatePinnedHeader()
                    self?.loadMoreNearEnd()
                }
            }
        }

        /// Asks for the next page of a label or folder once the last rows come into view.
        private func loadMoreNearEnd() {
            guard let table, parent.mail.canLoadMore, table.rows(in: table.visibleRect).upperBound >= items.count - 5 else { return }
            parent.mail.loadMore()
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
            focusToken = parent.focusRequest.token
            super.init()
            contextMenu.delegate = self
        }

        func id(at row: Int) -> String? {
            guard row >= 0, row < items.count, case .row(let item) = items[row] else { return nil }
            return item.id
        }

        private func index(of id: String?) -> Int? {
            guard let id else { return nil }
            return items.firstIndex { if case .row(let row) = $0 { row.id == id } else { false } }
        }

        // MARK: Selection input

        func click(row: Int, modifiers: NSEvent.ModifierFlags) {
            guard let id = id(at: row) else { return }
            let mail = parent.mail
            if modifiers.contains(.command) {
                mail.listSelection.toggle(id, in: mail.rowIDs)
            } else if modifiers.contains(.shift) {
                mail.listSelection.extend(to: id, in: mail.rowIDs)
            } else {
                mail.listSelection.select(id)
            }
        }

        func arrow(_ delta: Int, extending: Bool) {
            let mail = parent.mail
            if extending {
                mail.listSelection.extend(by: delta, in: mail.rowIDs)
            } else {
                mail.listSelection.move(by: delta, in: mail.rowIDs)
            }
        }

        func selectAll() {
            parent.mail.listSelection.selectAll(parent.mail.rowIDs)
        }

        func rightClick(row: Int) {
            guard let id = id(at: row), !parent.mail.listSelection.contains(id) else { return }
            parent.mail.listSelection.select(id)
        }

        func apply(_ parent: MessageTable, force: Bool) {
            self.parent = parent
            guard let table else { return }
            let newItems = parent.sections.flatMap { [Item.header($0.group)] + $0.rows.map(Item.row) } + (parent.mail.canLoadMore ? [.loadingMore] : [])
            let themeChanged = theme != parent.theme
            theme = parent.theme
            table.backgroundColor = NSColor(parent.theme.color(.list))
            table.enclosingScrollView?.backgroundColor = table.backgroundColor
            let highlightsChanged = highlights != parent.highlights
            highlights = parent.highlights
            if force || themeChanged || highlightsChanged || newItems != items {
                items = newItems
                let focusChanged = selection.focus != parent.selection.focus
                selection = parent.selection
                updatingSelection = true
                table.reloadData()
                updatingSelection = false
                syncSelection()
                if focusChanged, let row = index(of: selection.focus) { reveal(row) }
                pinnedTitle = nil
                updatePinnedHeader()
                loadMoreNearEnd()
            } else if selection != parent.selection {
                let focusChanged = selection.focus != parent.selection.focus
                selection = parent.selection
                refreshVisible()
                syncSelection()
                if focusChanged, let row = index(of: selection.focus) { reveal(row) }
            }
            if parent.focusRequest.token != focusToken {
                focusToken = parent.focusRequest.token
                table.window?.makeFirstResponder(table)
            }
        }

        private func syncSelection() {
            guard let table else { return }
            updatingSelection = true
            defer { updatingSelection = false }
            let indexes = IndexSet(selection.ids.compactMap { index(of: $0) })
            if indexes != table.selectedRowIndexes {
                table.selectRowIndexes(indexes, byExtendingSelection: false)
            }
        }

        /// Scrolls a row into view without leaving it under the pinned day header.
        private func reveal(_ row: Int) {
            guard let table, let scroll = table.enclosingScrollView else { return }
            let rect = table.rect(ofRow: row)
            let clip = scroll.contentView
            let top = clip.bounds.minY + MessageTable.headerHeight
            if rect.minY < top && clip.bounds.minY > 0 {
                clip.scroll(to: NSPoint(x: 0, y: max(rect.minY - MessageTable.headerHeight, 0)))
                scroll.reflectScrolledClipView(clip)
            } else {
                table.scrollRowToVisible(row)
            }
        }

        private func refreshVisible() {
            guard let table else { return }
            let visible = table.rows(in: table.visibleRect)
            for index in visible.lowerBound ..< visible.upperBound {
                guard case .row(let row) = items[index],
                      let cell = table.view(atColumn: 0, row: index, makeIfNecessary: false) as? MessageCellView else { continue }
                cell.configure(row, isSelected: selection.contains(row.id), highlights: highlights, theme: parent.theme)
            }
        }

        func numberOfRows(in tableView: NSTableView) -> Int { items.count }

        func tableView(_ tableView: NSTableView, isGroupRow row: Int) -> Bool {
            if case .header = items[row] { return true }
            return false
        }

        func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
            switch items[row] {
            case .header: return MessageTable.headerHeight
            case .row: return MessageTable.rowHeight
            case .loadingMore: return MessageTable.footerHeight
            }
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
                cell.configure(item, isSelected: selection.contains(item.id), highlights: highlights, theme: parent.theme)
                if row == items.count - 1 { parent.mail.reachedEndOfList() }
                return cell
            case .loadingMore:
                let cell = tableView.makeView(withIdentifier: LoadingCellView.identifier, owner: nil) as? LoadingCellView ?? LoadingCellView()
                cell.configure(theme: parent.theme)
                return cell
            }
        }

        func tableViewSelectionDidChange(_ notification: Notification) {
            guard !updatingSelection, let table else { return }
            let ids = table.selectedRowIndexes.compactMap { id(at: $0) }
            guard Set(ids) != selection.ids else { return }
            // Selection changed through accessibility; mirror it into the model.
            var next = ListSelection()
            for id in ids { next.toggle(id, in: parent.mail.rowIDs) }
            parent.mail.listSelection = next
        }
    }
}

extension MessageTable.Coordinator: NSMenuDelegate {
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let mail = parent.mail
        guard !mail.listSelection.isEmpty else { return }
        let shortcuts = parent.model.shortcuts
        func add(_ title: String, _ action: Selector, _ key: ShortcutAction?) {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
            item.target = self
            if let key { item.setShortcut(shortcuts[key]) }
            menu.addItem(item)
        }
        add(mail.selectionIsUnread ? "Mark as Read" : "Mark as Unread", #selector(toggleRead), .toggleRead)
        add(mail.selectionIsFlagged ? "Unflag" : "Flag", #selector(toggleFlag), .flag)
        menu.addItem(.separator())
        add("Archive", #selector(archive), .archive)
        let accounts = Set(mail.selectedConversations.map(\.accountID))
        let move = NSMenuItem(title: "Move To", action: nil, keyEquivalent: "")
        let submenu = NSMenu()
        for account in mail.accounts where accounts.contains(account.id) {
            if accounts.count > 1 { submenu.addItem(.sectionHeader(title: account.name)) }
            for label in mail.moveTargets(accountID: account.id) {
                let item = NSMenuItem(title: LabelNames.display(label), action: #selector(moveTo(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = MoveTarget(accountID: account.id, label: label)
                submenu.addItem(item)
            }
        }
        move.submenu = submenu
        menu.addItem(move)
        add("Delete", #selector(delete), .delete)
    }

    @objc private func toggleRead() { parent.model.toggleRead() }
    @objc private func toggleFlag() { parent.model.toggleFlag() }
    @objc private func archive() { parent.model.archive() }
    @objc private func delete() { parent.model.delete() }
    @objc private func moveTo(_ item: NSMenuItem) {
        guard let target = item.representedObject as? MoveTarget else { return }
        parent.model.move(to: target.label, accountID: target.accountID)
    }
}

private final class MoveTarget: NSObject {
    let accountID: String
    let label: GmailLabel
    init(accountID: String, label: GmailLabel) {
        self.accountID = accountID
        self.label = label
    }
}

extension NSMenuItem {
    func setShortcut(_ shortcut: Shortcut) {
        let key: String = switch shortcut.key {
        case .character(let character): String(character)
        case .delete: "\u{8}"
        case .forwardDelete: "\u{7F}"
        case .returnKey: "\r"
        case .escape: "\u{1B}"
        case .tab: "\t"
        case .space: " "
        default: ""
        }
        keyEquivalent = key
        var flags: NSEvent.ModifierFlags = []
        if shortcut.modifiers.contains(.command) { flags.insert(.command) }
        if shortcut.modifiers.contains(.shift) { flags.insert(.shift) }
        if shortcut.modifiers.contains(.option) { flags.insert(.option) }
        if shortcut.modifiers.contains(.control) { flags.insert(.control) }
        keyEquivalentModifierMask = flags
    }
}

/// Sends clicks, arrows and Select All to the list's `ListSelection`, so selection behaves like Mail's.
final class ListTableView: NSTableView {
    weak var coordinator: MessageTable.Coordinator?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard let window else { return }
        window.initialFirstResponder = self
        // Take focus as Mail does, but not from the search field while results appear.
        if coordinator?.parent.mail.isSearching != true { window.makeFirstResponder(self) }
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        let point = convert(event.locationInWindow, from: nil)
        let row = row(at: point)
        if row >= 0, event.modifierFlags.intersection([.command, .shift]).isEmpty,
           let cell = view(atColumn: 0, row: row, makeIfNecessary: false) as? MessageCellView,
           cell.copyChip(at: cell.convert(event.locationInWindow, from: nil)) {
            return
        }
        coordinator?.click(row: row, modifiers: event.modifierFlags)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        coordinator?.rightClick(row: row(at: convert(event.locationInWindow, from: nil)))
        return super.menu(for: event)
    }

    override func keyDown(with event: NSEvent) {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting([.numericPad, .function])
        switch event.keyCode {
        case 125 where flags.subtracting(.shift).isEmpty:
            coordinator?.arrow(1, extending: flags.contains(.shift))
        case 126 where flags.subtracting(.shift).isEmpty:
            coordinator?.arrow(-1, extending: flags.contains(.shift))
        default:
            super.keyDown(with: event)
        }
    }

    override func selectAll(_ sender: Any?) {
        coordinator?.selectAll()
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
    private let flag = NSImageView(image: NSImage(systemSymbolName: "flag.fill", accessibilityDescription: "Flagged") ?? NSImage())
    private let divider = NSView()
    private let chip = label(.systemFont(ofSize: 11, weight: .medium))
    private var copyValue: String?
    private var copiedTask: Task<Void, Never>?
    private var fill = NSColor.clear

    init() {
        super.init(frame: .zero)
        identifier = Self.identifier
        wantsLayer = true
        for view in [sender, time, subject, count, snippet, dot, divider, flag, chip] { addSubview(view) }
        chip.wantsLayer = true
        chip.layer?.cornerRadius = 4
        chip.drawsBackground = false
        chip.alignment = .center
        flag.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 9, weight: .regular)
        flag.contentTintColor = NSColor(srgbRed: 0xf5 / 255, green: 0xa6 / 255, blue: 0x23 / 255, alpha: 1)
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

    func configure(_ row: ListRow, isSelected: Bool, highlights: [String], theme: Theme) {
        let conversation = row.conversation
        fill = isSelected ? theme[.rowSelection].nsColor : theme[.list].nsColor
        let primary = isSelected ? theme[.rowSelectionText].nsColor : theme[.text].nsColor
        let secondary = isSelected ? theme[.rowSelectionSecondaryText].nsColor : theme[.secondaryText].nsColor
        layer?.backgroundColor = fill.cgColor
        for field in [sender, time, subject, count, snippet] { field.backgroundColor = fill }
        let mark = isSelected ? NSColor.white.withAlphaComponent(0.28) : theme[.accent].nsColor.withAlphaComponent(0.28)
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
        if !highlights.isEmpty {
            for field in [sender, subject, snippet] { field.attributedStringValue = Self.highlighted(field, highlights, mark) }
        }
        copiedTask?.cancel()
        copyValue = conversation.code ?? conversation.signInLink
        chip.isHidden = copyValue == nil
        chip.stringValue = conversation.code.map { "Copy \(CodeDetector.display($0))" } ?? "Copy Link"
        chip.textColor = primary
        chip.layer?.backgroundColor = (isSelected ? NSColor.white.withAlphaComponent(0.2) : theme[.accent].nsColor.withAlphaComponent(0.18)).cgColor
        chip.toolTip = conversation.code == nil ? "Copy the sign-in link" : "Copy the code"
        dot.isHidden = !conversation.isUnread || isSelected
        flag.isHidden = !conversation.isFlagged
        dot.layer?.backgroundColor = theme[.accent].nsColor.cgColor
        divider.layer?.backgroundColor = theme[.divider].nsColor.cgColor
        setAccessibilityLabel([conversation.isUnread ? "Unread" : nil, conversation.isFlagged ? "Flagged" : nil, conversation.sender, conversation.subject, row.time, conversation.snippet, conversation.code.map { "Code \(CodeDetector.display($0))" }].compactMap { $0 }.joined(separator: ", "))
        if let item = conversation.lens {
            showLens(item, conversation: conversation, needsYou: row.needsYou, isSelected: isSelected, accent: isSelected ? primary : theme[.accent].nsColor)
        } else if let item = conversation.inlineLens, copyValue == nil {
            showPill(item, text: item.inlinePill(), isSelected: isSelected)
            setAccessibilityLabel([accessibilityLabel(), item.inlinePill()].compactMap { $0 }.joined(separator: ", "))
        }
        needsLayout = true
    }

    /// A lens item's row: heading, its detail line with a state pill, and the latest event as the snippet.
    private func showLens(_ item: LensItem, conversation: Conversation, needsYou: Bool, isSelected: Bool, accent: NSColor) {
        sender.stringValue = item.heading
        subject.stringValue = item.detailLine
        if needsYou {
            let line = NSMutableAttributedString(string: "Needs you", attributes: [.font: NSFont.systemFont(ofSize: 12, weight: .semibold), .foregroundColor: accent])
            line.append(NSAttributedString(string: " · \(item.detailLine)", attributes: [.font: subject.font as Any, .foregroundColor: subject.textColor as Any]))
            let paragraph = NSMutableParagraphStyle()
            paragraph.lineBreakMode = .byTruncatingTail
            line.addAttribute(.paragraphStyle, value: paragraph, range: NSRange(location: 0, length: line.length))
            subject.attributedStringValue = line
        }
        snippet.stringValue = item.snippetLine
        count.stringValue = ""
        copyValue = nil
        showPill(item, text: item.stateTitle, isSelected: isSelected)
        setAccessibilityLabel([conversation.isUnread ? "Unread" : nil, conversation.isFlagged ? "Flagged" : nil, item.heading, item.stateTitle, needsYou ? "Needs you" : nil, item.detailLine, item.snippetLine].compactMap { $0 }.joined(separator: ", "))
    }

    /// The chip as the item's state pill.
    private func showPill(_ item: LensItem, text: String, isSelected: Bool) {
        chip.isHidden = false
        chip.stringValue = text
        chip.textColor = .white
        chip.toolTip = nil
        chip.layer?.backgroundColor = NSColor(LensPill.colour(item)).withAlphaComponent(isSelected ? 0.9 : 1).cgColor
    }

    /// Copies the row's code when the click lands on its chip.
    func copyChip(at point: NSPoint) -> Bool {
        guard let copyValue, !chip.isHidden, chip.frame.insetBy(dx: -2, dy: -3).contains(point) else { return false }
        Pasteboard.copy(copyValue)
        let title = chip.stringValue
        chip.stringValue = "Copied"
        needsLayout = true
        copiedTask?.cancel()
        copiedTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(1.5))
            guard let self, !Task.isCancelled else { return }
            self.chip.stringValue = title
            self.needsLayout = true
        }
        return true
    }

    /// The field's text with every word starting with a search term marked, as Mail does.
    private static func highlighted(_ field: NSTextField, _ terms: [String], _ mark: NSColor) -> NSAttributedString {
        let text = field.stringValue
        let result = NSMutableAttributedString(string: text, attributes: [.font: field.font as Any, .foregroundColor: field.textColor as Any])
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = field.lineBreakMode
        result.addAttribute(.paragraphStyle, value: paragraph, range: NSRange(location: 0, length: result.length))
        for found in SearchHighlight.ranges(of: terms, in: text) {
            result.addAttribute(.backgroundColor, value: mark, range: NSRange(found, in: text))
        }
        return result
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
        let chipWidth = chip.isHidden ? 0 : ceil(chip.intrinsicContentSize.width) + 12
        let chipRight = width - right - countWidth - (countWidth > 0 ? 6 : 0)
        chip.frame = NSRect(x: chipRight - chipWidth, y: 27, width: chipWidth, height: 16)
        let used = countWidth + (countWidth > 0 ? 6 : 0) + (chipWidth > 0 ? chipWidth + 6 : 0)
        subject.frame = NSRect(x: left, y: 28, width: max(content - used, 0), height: 15)
        snippet.frame = NSRect(x: left, y: 45, width: content, height: 30)
        dot.frame = NSRect(x: 12, y: 13, width: 9, height: 9)
        flag.frame = NSRect(x: 11, y: 29, width: 11, height: 12)
        divider.frame = NSRect(x: 0, y: bounds.height - 1, width: width, height: 1)
    }
}

/// A spinner and a line of text under the last message while older mail loads.
final class LoadingCellView: NSTableCellView {
    static let identifier = NSUserInterfaceItemIdentifier("loadingMore")
    private let spinner = NSProgressIndicator()
    private let text = label(.systemFont(ofSize: 11))

    init() {
        super.init(frame: .zero)
        identifier = Self.identifier
        wantsLayer = true
        spinner.style = .spinning
        spinner.controlSize = .small
        text.stringValue = "Loading older messages…"
        let row = NSStackView(views: [spinner, text])
        row.spacing = 6
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate([row.centerXAnchor.constraint(equalTo: centerXAnchor), row.centerYAnchor.constraint(equalTo: centerYAnchor)])
        setAccessibilityLabel(text.stringValue)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func configure(theme: Theme) {
        let fill = theme[.list].nsColor
        layer?.backgroundColor = fill.cgColor
        text.backgroundColor = fill
        text.textColor = theme[.secondaryText].nsColor
        spinner.startAnimation(nil)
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
