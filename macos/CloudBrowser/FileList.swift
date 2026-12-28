import AppKit

/// One row of the file list.
@MainActor
struct Item {
    let entry: Entry
    let location: Location
    let type: FileTypes.Info

    init(_ entry: Entry, in folder: Location) {
        self.entry = entry
        self.location = folder.appending(entry.name)
        self.type = FileTypes.info(for: entry, at: location)
    }

    var name: String { entry.name }
    var isFolder: Bool { entry.isDir }
    /// Whether the viewer can show it; folders always can.
    var isViewable: Bool { entry.viewable }
}

enum SortKey: String {
    case name, date, size, kind
}

struct SortOrder: Equatable {
    var key: SortKey
    var ascending: Bool

    /// Folders first (in either direction, like Finder's "Keep folders on
    /// top"), then by `key`, then by name.
    @MainActor
    func areInIncreasingOrder(_ a: Item, _ b: Item) -> Bool {
        if a.isFolder != b.isFolder { return a.isFolder }
        var order: ComparisonResult
        switch key {
        case .name: order = .orderedSame
        case .date: order = compare(a.entry.modified ?? -.infinity, b.entry.modified ?? -.infinity)
        case .size: order = compare(a.entry.size, b.entry.size)
        case .kind: order = a.type.kind.localizedStandardCompare(b.type.kind)
        }
        if order == .orderedSame { order = a.name.localizedStandardCompare(b.name) }
        return ascending ? order == .orderedAscending : order == .orderedDescending
    }

    private func compare<T: Comparable>(_ a: T, _ b: T) -> ComparisonResult {
        a < b ? .orderedAscending : a > b ? .orderedDescending : .orderedSame
    }
}

/// The folder's contents: a sortable list, the path bar and item count
/// below it, the View button, and a message in place of the list when there
/// is nothing to show.
@MainActor
final class FileListController: NSViewController, NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate {
    enum Placeholder: Equatable {
        case loading
        case message(title: String, detail: String? = nil, button: String? = nil, action: Selector? = nil)
    }

    /// Double-click on a row.
    var onOpen: ((Item) -> Void)?
    /// Click on a folder in the path bar.
    var onPathClick: ((Location) -> Void)?
    var onSortChange: ((SortOrder) -> Void)?
    var onSelectionChange: (() -> Void)?
    /// The context menu's items for a row, or for the folder when `nil`.
    var contextMenuItems: ((Int?) -> [NSMenuItem])?
    /// Where the View button and the placeholder's button send their
    /// actions. Set explicitly: through the responder chain they would be
    /// lost when Kagami isn't the active app, which has no key window then.
    weak var actionTarget: AnyObject? {
        didSet {
            viewButton.target = actionTarget
            placeholderButton.target = actionTarget
        }
    }

    private(set) var items: [Item] = []

    let tableView = NSTableView()
    /// Shows the selection (or the folder) in the viewer; the default button.
    let viewButton = NSButton(title: "View", target: nil, action: #selector(BrowserController.viewSelection(_:)))
    private let pathControl = NSPathControl()
    private var pathLocations: [Location] = []
    private let statusLabel = NSTextField(labelWithString: "")
    private let statusSpinner = NSProgressIndicator()
    private let placeholderView = NSStackView()
    private let placeholderSpinner = NSProgressIndicator()
    private let placeholderTitle = NSTextField(labelWithString: "")
    private let placeholderDetail = NSTextField(wrappingLabelWithString: "")
    private let placeholderButton = NSButton(title: "", target: nil, action: nil)
    private var placeholder: Placeholder?
    /// Spinners wait a moment before appearing, so quick loads don't flicker.
    private var statusSpinnerDelay: Task<Void, Never>?
    private var placeholderDelay: Task<Void, Never>?
    private static let spinnerDelay = Duration.milliseconds(300)

    var selectedItem: Item? { item(at: tableView.selectedRow) }

    func item(at row: Int) -> Item? {
        items.indices.contains(row) ? items[row] : nil
    }

    override func loadView() {
        let root = NSView()

        let scrollView = NSScrollView()
        scrollView.documentView = tableView
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        setUpTable()

        let separator = NSBox()
        separator.boxType = .separator

        pathControl.pathStyle = .standard
        pathControl.controlSize = .small
        pathControl.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        pathControl.target = self
        pathControl.action = #selector(pathClicked(_:))
        pathControl.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        statusLabel.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.setContentHuggingPriority(.required, for: .horizontal)
        statusLabel.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)

        statusSpinner.style = .spinning
        statusSpinner.controlSize = .small
        statusSpinner.isDisplayedWhenStopped = false
        statusSpinner.toolTip = "Updating…"

        viewButton.keyEquivalent = "\r"
        viewButton.toolTip = "View the selected item, or this folder, in Kagami"

        setUpPlaceholder()

        for view in [scrollView, separator, pathControl, statusSpinner, statusLabel, viewButton, placeholderView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(view)
        }
        NSLayoutConstraint.activate([
            scrollView.topAnchor.constraint(equalTo: root.topAnchor),
            scrollView.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: separator.topAnchor),

            separator.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            separator.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            separator.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -44),

            pathControl.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 14),
            pathControl.centerYAnchor.constraint(equalTo: viewButton.centerYAnchor),
            statusSpinner.leadingAnchor.constraint(greaterThanOrEqualTo: pathControl.trailingAnchor, constant: 8),
            statusSpinner.centerYAnchor.constraint(equalTo: viewButton.centerYAnchor),
            statusLabel.leadingAnchor.constraint(equalTo: statusSpinner.trailingAnchor, constant: 6),
            statusLabel.centerYAnchor.constraint(equalTo: viewButton.centerYAnchor),
            viewButton.leadingAnchor.constraint(equalTo: statusLabel.trailingAnchor, constant: 14),
            viewButton.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -14),
            viewButton.centerYAnchor.constraint(equalTo: separator.bottomAnchor, constant: 22),
            viewButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 76),

            placeholderView.centerXAnchor.constraint(equalTo: scrollView.centerXAnchor),
            placeholderView.centerYAnchor.constraint(equalTo: scrollView.centerYAnchor),
            placeholderView.widthAnchor.constraint(lessThanOrEqualTo: scrollView.widthAnchor, constant: -48),
        ])
        view = root
    }

    private func setUpTable() {
        let columns: [(SortKey, String, CGFloat, CGFloat, Bool)] = [
            (.name, "Name", 320, 140, true),
            (.date, "Date Modified", 180, 100, false),
            (.size, "Size", 84, 56, false),
            (.kind, "Kind", 130, 60, true),
        ]
        for (key, title, width, minWidth, ascending) in columns {
            let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(key.rawValue))
            column.title = title
            column.width = width
            column.minWidth = minWidth
            column.sortDescriptorPrototype = NSSortDescriptor(key: key.rawValue, ascending: ascending)
            if key == .size { column.headerCell.alignment = .right }
            tableView.addTableColumn(column)
        }
        tableView.usesAlternatingRowBackgroundColors = true
        tableView.allowsMultipleSelection = false
        tableView.allowsColumnReordering = true
        tableView.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        tableView.autosaveName = "KagamiCloudBrowser.Columns"
        tableView.autosaveTableColumns = true
        tableView.dataSource = self
        tableView.delegate = self
        tableView.target = self
        tableView.doubleAction = #selector(doubleClicked(_:))
        let menu = NSMenu()
        menu.delegate = self
        tableView.menu = menu
    }

    private func setUpPlaceholder() {
        placeholderSpinner.style = .spinning
        placeholderSpinner.controlSize = .regular
        placeholderTitle.font = .preferredFont(forTextStyle: .title3)
        placeholderTitle.textColor = .secondaryLabelColor
        placeholderTitle.alignment = .center
        placeholderDetail.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        placeholderDetail.textColor = .secondaryLabelColor
        placeholderDetail.alignment = .center
        placeholderDetail.preferredMaxLayoutWidth = 340
        placeholderDetail.isSelectable = true
        for view in [placeholderSpinner, placeholderTitle, placeholderDetail, placeholderButton] {
            placeholderView.addArrangedSubview(view)
        }
        placeholderView.orientation = .vertical
        placeholderView.alignment = .centerX
        placeholderView.spacing = 6
        placeholderView.setCustomSpacing(14, after: placeholderDetail)
        placeholderView.isHidden = true
    }

    // MARK: Updating

    func setSortOrder(_ order: SortOrder) {
        tableView.sortDescriptors = [NSSortDescriptor(key: order.key.rawValue, ascending: order.ascending)]
    }

    /// Show `items`, keeping the row named `selecting` selected (and
    /// scrolled into view) if there is one, else no selection, scrolled to
    /// the top when `scrollToTop`.
    func show(_ items: [Item], selecting name: String?, scrollToTop: Bool) {
        self.items = items
        tableView.reloadData()
        if let name, let row = items.firstIndex(where: { $0.name == name }) {
            tableView.selectRowIndexes([row], byExtendingSelection: false)
            tableView.scrollRowToVisible(row)
        } else {
            tableView.deselectAll(nil)
            if scrollToTop, !items.isEmpty { tableView.scrollRowToVisible(0) }
        }
    }

    /// The path bar: each part's location, title and icon, outermost first.
    func setPath(_ parts: [(Location, String, NSImage?)]) {
        pathLocations = parts.map(\.0)
        pathControl.pathItems = parts.map { _, title, image in
            let item = NSPathControlItem()
            item.title = title
            item.image = image
            return item
        }
    }

    func setStatus(_ text: String, busy: Bool, toolTip: String?) {
        statusLabel.stringValue = text
        statusLabel.toolTip = toolTip
        if !busy {
            statusSpinnerDelay?.cancel()
            statusSpinnerDelay = nil
            statusSpinner.stopAnimation(nil)
        } else if statusSpinnerDelay == nil {
            statusSpinnerDelay = Task { [weak self] in
                try? await Task.sleep(for: Self.spinnerDelay)
                if !Task.isCancelled { self?.statusSpinner.startAnimation(nil) }
            }
        }
    }

    func setPlaceholder(_ placeholder: Placeholder?) {
        guard placeholder != self.placeholder else { return }
        self.placeholder = placeholder
        placeholderDelay?.cancel()
        placeholderDelay = nil
        guard let placeholder else {
            placeholderView.isHidden = true
            placeholderSpinner.stopAnimation(nil)
            return
        }
        switch placeholder {
        case .loading:
            placeholderView.isHidden = true
            placeholderSpinner.isHidden = false
            placeholderTitle.isHidden = true
            placeholderDetail.isHidden = true
            placeholderButton.isHidden = true
            placeholderDelay = Task { [weak self] in
                try? await Task.sleep(for: Self.spinnerDelay)
                guard let self, !Task.isCancelled else { return }
                placeholderView.isHidden = false
                placeholderSpinner.startAnimation(nil)
            }
        case let .message(title, detail, button, action):
            placeholderView.isHidden = false
            placeholderSpinner.stopAnimation(nil)
            placeholderSpinner.isHidden = true
            placeholderTitle.isHidden = false
            placeholderTitle.stringValue = title
            placeholderDetail.isHidden = detail == nil
            placeholderDetail.stringValue = detail ?? ""
            placeholderButton.isHidden = button == nil
            placeholderButton.title = button ?? ""
            placeholderButton.action = action
        }
    }

    // MARK: Actions

    @objc private func doubleClicked(_ sender: Any?) {
        if let item = item(at: tableView.clickedRow) { onOpen?(item) }
    }

    @objc private func pathClicked(_ sender: NSPathControl) {
        guard let clicked = sender.clickedPathItem,
              let index = sender.pathItems.firstIndex(of: clicked),
              pathLocations.indices.contains(index) else { return }
        onPathClick?(pathLocations[index])
    }

    // MARK: NSTableViewDataSource, NSTableViewDelegate

    func numberOfRows(in tableView: NSTableView) -> Int {
        items.count
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let column = tableColumn, let key = SortKey(rawValue: column.identifier.rawValue),
              let item = item(at: row) else { return nil }
        // Files the viewer can't show are dimmed, as in an Open panel.
        let dimmed = !item.isViewable
        let cell = reusableCell(column.identifier, withImage: key == .name, alignment: key == .size ? .right : .left)
        switch key {
        case .name:
            cell.textField?.stringValue = item.name
            cell.textField?.textColor = dimmed ? .tertiaryLabelColor : .labelColor
            cell.imageView?.image = item.type.icon
            cell.imageView?.alphaValue = dimmed ? 0.5 : 1
        case .date:
            cell.textField?.stringValue = Format.date(item.entry.modified)
        case .size:
            cell.textField?.stringValue = Format.size(item.entry.size)
        case .kind:
            cell.textField?.stringValue = item.type.kind
        }
        if key != .name {
            cell.textField?.textColor = dimmed ? .tertiaryLabelColor : .secondaryLabelColor
        }
        return cell
    }

    func tableView(_ tableView: NSTableView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) {
        guard let first = tableView.sortDescriptors.first, let key = first.key.flatMap(SortKey.init) else { return }
        onSortChange?(SortOrder(key: key, ascending: first.ascending))
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        onSelectionChange?()
    }

    func tableView(_ tableView: NSTableView, typeSelectStringFor tableColumn: NSTableColumn?, row: Int) -> String? {
        tableColumn?.identifier.rawValue == SortKey.name.rawValue ? item(at: row)?.name : nil
    }

    // MARK: NSMenuDelegate (the context menu)

    func menuNeedsUpdate(_ menu: NSMenu) {
        let row = tableView.clickedRow
        menu.items = contextMenuItems?(item(at: row) == nil ? nil : row) ?? []
    }

    private func reusableCell(
        _ identifier: NSUserInterfaceItemIdentifier, withImage: Bool, alignment: NSTextAlignment
    ) -> NSTableCellView {
        if let cell = tableView.makeView(withIdentifier: identifier, owner: self) as? NSTableCellView {
            return cell
        }
        let cell = NSTableCellView()
        cell.identifier = identifier
        let text = NSTextField(labelWithString: "")
        text.lineBreakMode = withImage ? .byTruncatingMiddle : .byTruncatingTail
        text.alignment = alignment
        text.translatesAutoresizingMaskIntoConstraints = false
        text.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        cell.addSubview(text)
        cell.textField = text
        var constraints = [
            text.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            text.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -2),
        ]
        if withImage {
            let image = NSImageView()
            image.imageScaling = .scaleProportionallyUpOrDown
            image.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(image)
            cell.imageView = image
            constraints += [
                image.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 2),
                image.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                image.widthAnchor.constraint(equalToConstant: 16),
                image.heightAnchor.constraint(equalToConstant: 16),
                text.leadingAnchor.constraint(equalTo: image.trailingAnchor, constant: 5),
            ]
        } else {
            constraints.append(text.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 2))
        }
        NSLayoutConstraint.activate(constraints)
        return cell
    }
}
