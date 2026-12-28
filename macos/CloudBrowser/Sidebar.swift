import AppKit

/// The source list on the left, as in Finder: Favorites (the home folder and
/// the usual folders in it), Cloud (the rclone remotes) and Locations (this
/// Mac's disks).
@MainActor
final class SidebarController: NSViewController, NSOutlineViewDataSource, NSOutlineViewDelegate {
    /// Called when the user picks a place.
    var onSelect: ((Location) -> Void)?

    private final class Node: NSObject {
        let title: String
        let location: Location?
        let symbolName: String?
        var children: [Node] = []

        init(title: String, location: Location? = nil, symbolName: String? = nil) {
            self.title = title
            self.location = location
            self.symbolName = symbolName
        }
    }

    private let outlineView = NSOutlineView()
    private let favorites = Node(title: "Favorites")
    private let cloud = Node(title: "Cloud")
    private let locations = Node(title: "Locations")
    /// The place to highlight: the deepest one holding this folder.
    private var current: Location?
    /// Set while the selection is changed in code, so it isn't taken as the
    /// user picking a place.
    private var selectingInCode = false

    /// The sections that have something in them.
    private var sections: [Node] {
        [favorites, cloud, locations].filter { !$0.children.isEmpty }
    }

    override func loadView() {
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("name"))
        outlineView.addTableColumn(column)
        outlineView.outlineTableColumn = column
        outlineView.headerView = nil
        outlineView.style = .sourceList
        outlineView.floatsGroupRows = false
        outlineView.rowSizeStyle = .default
        outlineView.dataSource = self
        outlineView.delegate = self

        let scrollView = NSScrollView()
        scrollView.documentView = outlineView
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = false
        view = scrollView

        favorites.children = LocalFiles.favorites().map(node)
        updateVolumes()
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification,
                     NSWorkspace.didRenameVolumeNotification] {
            center.addObserver(self, selector: #selector(volumesChanged(_:)), name: name, object: nil)
        }
        reload()
    }

    func setRemotes(_ remotes: [Remote]) {
        cloud.children = remotes.map {
            Node(title: $0.displayName, location: Location(remote: $0.name), symbolName: $0.symbolName)
        }
        reload()
    }

    /// Highlight the place that holds `location`.
    func highlight(_ location: Location?) {
        current = location
        let node = location.flatMap(place(holding:))
        let row = node.map { outlineView.row(forItem: $0) } ?? -1
        guard row != outlineView.selectedRow else { return }
        selectingInCode = true
        if row >= 0 {
            outlineView.selectRowIndexes([row], byExtendingSelection: false)
        } else {
            outlineView.deselectAll(nil)
        }
        selectingInCode = false
    }

    private func place(holding location: Location) -> Node? {
        sections.flatMap(\.children)
            .filter { $0.location.map(location.isWithin) == true }
            .max { ($0.location?.components.count ?? 0) < ($1.location?.components.count ?? 0) }
    }

    private func node(_ place: LocalFiles.Place) -> Node {
        Node(title: place.title, location: place.location, symbolName: place.symbolName)
    }

    private func updateVolumes() {
        locations.children = LocalFiles.volumes().map(node)
    }

    @objc private func volumesChanged(_ notification: Notification) {
        updateVolumes()
        reload()
    }

    private func reload() {
        guard isViewLoaded else { return }
        outlineView.reloadData()
        for section in sections { outlineView.expandItem(section) }
        highlight(current)
    }

    // MARK: NSOutlineViewDataSource

    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        guard let node = item as? Node else { return sections.count }
        return node.children.count
    }

    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        guard let node = item as? Node else { return sections[index] }
        return node.children[index]
    }

    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
        (item as? Node)?.location == nil
    }

    // MARK: NSOutlineViewDelegate

    func outlineView(_ outlineView: NSOutlineView, isGroupItem item: Any) -> Bool {
        (item as? Node)?.location == nil
    }

    func outlineView(_ outlineView: NSOutlineView, shouldSelectItem item: Any) -> Bool {
        (item as? Node)?.location != nil
    }

    func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        guard let node = item as? Node else { return nil }
        guard node.location != nil else {
            let cell = reusableCell("Header", withImage: false)
            cell.textField?.stringValue = node.title
            return cell
        }
        let cell = reusableCell("Place", withImage: true)
        cell.textField?.stringValue = node.title
        cell.imageView?.image = node.symbolName.flatMap {
            NSImage(systemSymbolName: $0, accessibilityDescription: nil)
        }
        cell.toolTip = node.location?.displayPath
        return cell
    }

    func outlineViewSelectionDidChange(_ notification: Notification) {
        guard !selectingInCode,
              let location = (outlineView.item(atRow: outlineView.selectedRow) as? Node)?.location
        else { return }
        onSelect?(location)
    }

    private func reusableCell(_ identifier: String, withImage: Bool) -> NSTableCellView {
        let id = NSUserInterfaceItemIdentifier(identifier)
        if let cell = outlineView.makeView(withIdentifier: id, owner: self) as? NSTableCellView {
            return cell
        }
        let cell = NSTableCellView()
        cell.identifier = id
        let text = NSTextField(labelWithString: "")
        text.lineBreakMode = .byTruncatingTail
        text.translatesAutoresizingMaskIntoConstraints = false
        cell.addSubview(text)
        cell.textField = text
        var constraints = [
            text.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            text.trailingAnchor.constraint(lessThanOrEqualTo: cell.trailingAnchor, constant: -4),
        ]
        if withImage {
            let image = NSImageView()
            image.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(image)
            cell.imageView = image
            constraints += [
                image.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 2),
                image.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                image.widthAnchor.constraint(equalToConstant: 18),
                text.leadingAnchor.constraint(equalTo: image.trailingAnchor, constant: 6),
            ]
        } else {
            text.font = .systemFont(ofSize: NSFont.smallSystemFontSize, weight: .semibold)
            text.textColor = .secondaryLabelColor
            constraints.append(text.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 2))
        }
        NSLayoutConstraint.activate(constraints)
        return cell
    }
}
