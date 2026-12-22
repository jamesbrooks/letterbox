import AppKit
import LetterboxCore

/// Mail-style suggestion list shown under a recipient field.
@MainActor
final class CompletionPopup: NSObject, NSTableViewDataSource, NSTableViewDelegate {
    private static let rowHeight: CGFloat = 24
    private static let padding: CGFloat = 6
    private static let maxVisibleRows = 10

    var onPick: (EmailAddress) -> Void = { _ in }
    private(set) var items: [EmailAddress] = []
    private let panel: NSPanel
    private let table = PopupTable()
    private let scroll = NSScrollView()

    override init() {
        panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        super.init()
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isReleasedWhenClosed = false

        let background = NSVisualEffectView()
        background.material = .menu
        background.state = .active
        background.blendingMode = .behindWindow
        background.maskImage = Self.roundedMask(radius: 10)

        let border = NSView()
        border.wantsLayer = true
        border.layer?.cornerRadius = 10
        border.layer?.borderWidth = 1
        border.layer?.borderColor = NSColor.separatorColor.cgColor

        let column = NSTableColumn(identifier: .init("address"))
        table.addTableColumn(column)
        table.headerView = nil
        table.style = .plain
        table.backgroundColor = .clear
        table.intercellSpacing = .zero
        table.rowHeight = Self.rowHeight
        table.focusRingType = .none
        table.refusesFirstResponder = true
        table.dataSource = self
        table.delegate = self
        table.onClick = { [weak self] row in self?.pick(row) }

        scroll.documentView = table
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        scroll.contentInsets = NSEdgeInsets(top: Self.padding, left: 0, bottom: Self.padding, right: 0)
        scroll.automaticallyAdjustsContentInsets = false

        let content = NSView()
        for view in [background, scroll, border] {
            view.autoresizingMask = [.width, .height]
            content.addSubview(view)
        }
        panel.contentView = content
    }

    var isVisible: Bool { panel.isVisible }

    var selected: EmailAddress? {
        let row = table.selectedRow
        return items.indices.contains(row) ? items[row] : nil
    }

    func show(_ items: [EmailAddress], below field: NSView) {
        guard !items.isEmpty, let window = field.window else { return hide() }
        self.items = items
        table.reloadData()
        table.selectRowIndexes([0], byExtendingSelection: false)
        table.scrollRowToVisible(0)

        let font = NSFont.systemFont(ofSize: 13)
        let widest = items.map { (Self.label(for: $0) as NSString).size(withAttributes: [.font: font]).width }.max() ?? 0
        let width = min(max(widest + 2 * (Self.padding + 12), 260), 600)
        let rows = min(items.count, Self.maxVisibleRows)
        let height = CGFloat(rows) * Self.rowHeight + 2 * Self.padding

        let anchor = field.convert(field.bounds, to: nil)
        let origin = window.convertPoint(toScreen: NSPoint(x: anchor.minX - 8, y: anchor.minY - 4))
        panel.setFrame(NSRect(x: origin.x, y: origin.y - height, width: width, height: height), display: true)
        for view in panel.contentView?.subviews ?? [] { view.frame = panel.contentView?.bounds ?? .zero }
        panel.appearance = window.effectiveAppearance
        if panel.parent == nil { window.addChildWindow(panel, ordered: .above) }
        panel.orderFront(nil)
        panel.invalidateShadow()
    }

    func hide() {
        guard panel.isVisible else { return }
        panel.parent?.removeChildWindow(panel)
        panel.orderOut(nil)
        items = []
    }

    func move(by offset: Int) {
        guard !items.isEmpty else { return }
        let row = min(max(table.selectedRow + offset, 0), items.count - 1)
        table.selectRowIndexes([row], byExtendingSelection: false)
        table.scrollRowToVisible(row)
    }

    private func pick(_ row: Int) {
        guard items.indices.contains(row) else { return }
        onPick(items[row])
    }

    static func label(for address: EmailAddress) -> String {
        guard let name = address.name, !name.isEmpty, !name.contains("@") else { return address.address }
        return "\(name) — \(address.address)"
    }

    private static func roundedMask(radius: CGFloat) -> NSImage {
        let size = NSSize(width: radius * 2 + 1, height: radius * 2 + 1)
        let image = NSImage(size: size, flipped: false) { rect in
            NSColor.black.setFill()
            NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
            return true
        }
        image.capInsets = NSEdgeInsets(top: radius, left: radius, bottom: radius, right: radius)
        image.resizingMode = .stretch
        return image
    }

    func numberOfRows(in tableView: NSTableView) -> Int { items.count }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? { PopupRow() }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let cell = tableView.makeView(withIdentifier: .init("cell"), owner: nil) as? NSTableCellView ?? {
            let cell = NSTableCellView()
            cell.identifier = .init("cell")
            let text = NSTextField(labelWithString: "")
            text.font = .systemFont(ofSize: 13)
            text.lineBreakMode = .byTruncatingTail
            text.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(text)
            cell.textField = text
            NSLayoutConstraint.activate([
                text.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: Self.padding + 10),
                text.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -(Self.padding + 10)),
                text.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            ])
            return cell
        }()
        cell.textField?.stringValue = Self.label(for: items[row])
        return cell
    }
}

private final class PopupTable: NSTableView {
    var onClick: (Int) -> Void = { _ in }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        let row = row(at: convert(event.locationInWindow, from: nil))
        if row >= 0 { onClick(row) }
    }
}

private final class PopupRow: NSTableRowView {
    override var isEmphasized: Bool {
        get { true }
        set {}
    }

    override func drawSelection(in dirtyRect: NSRect) {
        NSColor.selectedContentBackgroundColor.setFill()
        NSBezierPath(roundedRect: bounds.insetBy(dx: 6, dy: 0), xRadius: 6, yRadius: 6).fill()
    }
}
