import AppKit

// The entry points Kagami's Rust side calls (see src/cloud_browser.rs), all
// on the main thread.

@_cdecl("kagami_browser_init")
public func kagamiBrowserInit() {
    MainActor.assumeIsolated {
        MainMenu.install()
        _ = BrowserController.shared
    }
}

@_cdecl("kagami_browser_show")
public func kagamiBrowserShow() {
    MainActor.assumeIsolated { BrowserController.shared.present() }
}

@_cdecl("kagami_browser_toggle")
public func kagamiBrowserToggle() {
    MainActor.assumeIsolated { BrowserController.shared.toggle() }
}

/// The browser: pick a folder or file to view, on this Mac or on an rclone
/// remote, in a window laid out like Finder's. Remote listings come from
/// Kagami's cache straight away and are brought up to date in the background
/// when they may be stale, so a folder seen before never waits on the
/// network. Folders on this Mac are read again each time they're shown.
@MainActor
final class BrowserController: NSWindowController, NSWindowDelegate, NSToolbarDelegate,
    NSMenuItemValidation, NSToolbarItemValidation
{
    static let shared = BrowserController()

    private enum Defaults {
        static let location = "CloudBrowser.Location"
        static let sortKey = "CloudBrowser.SortKey"
        static let sortAscending = "CloudBrowser.SortAscending"
    }

    private enum ToolbarItem {
        static let back = NSToolbarItem.Identifier("kagami.back")
        static let forward = NSToolbarItem.Identifier("kagami.forward")
        static let action = NSToolbarItem.Identifier("kagami.action")
        static let search = NSToolbarItem.Identifier("kagami.search")
    }

    private enum RemotesState {
        case notLoaded, loading, loaded, failed
    }

    /// What a command acts on: a row of the list, the folder itself, or the
    /// selection (a row if one is selected, else the folder).
    private enum Target {
        case selection, row(Int), folder
    }

    private let sidebar = SidebarController()
    private let files = FileListController()
    private var searchItem: NSSearchToolbarItem?

    private var configuration: Host.Configuration?
    private var remotes: [Remote] = []
    private var remotesState = RemotesState.notLoaded
    private var location: Location?
    /// The window title for `location`.
    private var locationTitle = "Kagami"
    /// The folder's listing, sorted; `nil` until it has been listed once.
    private var listing: [Item]?
    /// The last listing of each folder on this Mac shown, so going back is
    /// instant; each is read again in the background.
    private var localListings: [Location: [Entry]] = [:]
    private var listingError: String?
    private var refreshing: Set<Location> = []
    private var backList: [Location] = []
    private var forwardList: [Location] = []
    private var filter = ""
    private var sortOrder: SortOrder
    private var cacheBytes: Int64?

    private init() {
        let defaults = UserDefaults.standard
        sortOrder = SortOrder(
            key: defaults.string(forKey: Defaults.sortKey).flatMap(SortKey.init) ?? .name,
            ascending: defaults.object(forKey: Defaults.sortAscending) as? Bool ?? true)

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 900, height: 560),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered, defer: true)
        window.title = "Kagami"
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed
        window.toolbarStyle = .unified
        super.init(window: window)
        window.delegate = self

        let split = NSSplitViewController()
        let sidebarItem = NSSplitViewItem(sidebarWithViewController: sidebar)
        sidebarItem.minimumThickness = 160
        sidebarItem.maximumThickness = 320
        sidebarItem.canCollapse = true
        let contentItem = NSSplitViewItem(contentListWithViewController: files)
        contentItem.minimumThickness = 420
        split.addSplitViewItem(sidebarItem)
        split.addSplitViewItem(contentItem)
        split.splitView.autosaveName = "KagamiCloudBrowser.Split"
        window.contentViewController = split
        window.setContentSize(NSSize(width: 900, height: 560))
        window.contentMinSize = NSSize(width: 620, height: 360)

        let toolbar = NSToolbar(identifier: "KagamiCloudBrowser")
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        window.toolbar = toolbar
        window.center()
        window.setFrameAutosaveName("KagamiCloudBrowser")

        sidebar.onSelect = { [weak self] location in self?.go(to: location) }
        files.loadViewIfNeeded()
        files.actionTarget = self
        files.setSortOrder(sortOrder)
        files.onOpen = { [weak self] item in self?.open(item) }
        files.onPathClick = { [weak self] location in self?.go(to: location) }
        files.onSortChange = { [weak self] order in self?.sort(by: order) }
        files.onSelectionChange = { [weak self] in self?.updateViewButton() }
        files.contextMenuItems = { [weak self] row in self?.contextMenuItems(for: row) ?? [] }
        render()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    // MARK: Showing the window

    func present() {
        NSApp.activate()
        showWindow(nil)
        if remotesState == .notLoaded {
            reload(force: false)
        } else {
            refreshIfStale()
        }
    }

    func toggle() {
        if window?.isVisible == true {
            window?.orderOut(nil)
        } else {
            present()
        }
    }

    func windowDidBecomeKey(_ notification: Notification) {
        refreshIfStale()
    }

    func windowWillClose(_ notification: Notification) {
        // Closing the browser before anything was opened quits, like
        // cancelling the Open panel at launch.
        if !Host.isViewerVisible() {
            DispatchQueue.main.async { NSApp.terminate(nil) }
        }
    }

    // MARK: Loading

    /// Re-read the configuration and remotes, and refresh the folder (even if
    /// it seems fresh when `force`).
    private func reload(force: Bool) {
        configuration = try? Host.configuration()
        loadCacheStats()
        if configuration?.config != nil {
            loadRemotes()
        } else {
            remotes = []
            remotesState = .loaded
            sidebar.setRemotes([])
        }
        if let location {
            show(location, force: force)
        } else {
            goToStartLocation()
        }
    }

    private func loadRemotes() {
        if remotes.isEmpty { remotesState = .loading }
        Task.detached(priority: .userInitiated) {
            let result = Result { try Host.remotes() }
            await self.remotesLoaded(result)
        }
    }

    private func remotesLoaded(_ result: Result<[Remote], any Error>) {
        switch result {
        case .success(let list):
            remotes = list
            remotesState = .loaded
            sidebar.setRemotes(list)
            if let remote = location?.remote, !list.contains(where: { $0.name == remote }) {
                location = nil
                listing = nil
            }
        case .failure:
            remotesState = .failed
        }
        if let location {
            describe(location)
            sidebar.highlight(location)
        } else {
            goToDefaultLocation()
        }
        render()
    }

    /// The last folder shown, if it's still there; on a remote, that is
    /// checked again when the remotes are known.
    private func goToStartLocation() {
        let saved = UserDefaults.standard.string(forKey: Defaults.location).flatMap(Location.init(saved:))
        if let saved {
            if let url = saved.url {
                var isFolder: ObjCBool = false
                if FileManager.default.fileExists(atPath: url.path, isDirectory: &isFolder), isFolder.boolValue {
                    return show(saved, force: false)
                }
            } else if configuration?.config != nil {
                return show(saved, force: false)
            }
        }
        if remotesState != .loading { goToDefaultLocation() } else { render() }
    }

    /// The first OneDrive (or other) remote, or else the home folder.
    private func goToDefaultLocation() {
        let remote = remotes.first { $0.kind == "onedrive" } ?? remotes.first
        show(remote.map { Location(remote: $0.name) } ?? .home, force: false)
    }

    private func loadCacheStats() {
        Task.detached(priority: .utility) {
            let stats = try? Host.cacheStats()
            await self.cacheStatsLoaded(stats)
        }
    }

    private func cacheStatsLoaded(_ stats: Host.CacheStats?) {
        cacheBytes = stats?.bytes
    }

    // MARK: Navigation

    /// Show `destination`, remembering the current folder for Back.
    func go(to destination: Location) {
        guard destination != location else { return }
        if let location { backList.append(location) }
        forwardList.removeAll()
        show(destination, force: false)
    }

    /// Show `destination`: its saved listing at once, then, if that may be
    /// stale (or `force`), an update in the background.
    private func show(_ destination: Location, force: Bool) {
        let previous = location
        let moved = previous != destination
        location = destination
        UserDefaults.standard.set(destination.displayPath, forKey: Defaults.location)
        if moved {
            listingError = nil
            clearSearch()
            describe(destination)
        }
        let entries: [Entry]?
        var stale = true
        if destination.isLocal {
            entries = localListings[destination]
        } else {
            let cached = try? Host.cached(destination)
            entries = cached?.entries
            stale = cached?.fresh != true
        }
        listing = entries.map { sorted($0.map { Item($0, in: destination) }) }
        // Coming up out of a subfolder selects it, as in Finder.
        let selecting = moved ? previous.flatMap { destination.childName(toward: $0) } : files.selectedItem?.name
        showListing(selecting: selecting, scrollToTop: moved)
        sidebar.highlight(destination)
        if force || stale || listing == nil {
            refresh(destination, force: force)
        }
        render()
    }

    private func refresh(_ target: Location, force: Bool) {
        guard refreshing.insert(target).inserted else { return }
        Task.detached(priority: .userInitiated) {
            let result = Result {
                target.isLocal ? try LocalFiles.list(target) : try Host.refresh(target, force: force)
            }
            await self.refreshed(target, result)
        }
    }

    private func refreshed(_ target: Location, _ result: Result<[Entry]?, any Error>) {
        refreshing.remove(target)
        if target.isLocal, case .success(let entries?) = result { localListings[target] = entries }
        guard target == location else { return }
        switch result {
        case .success(let entries?):
            listing = sorted(entries.map { Item($0, in: target) })
            listingError = nil
            showListing(selecting: files.selectedItem?.name, scrollToTop: false)
        case .success(nil):
            listingError = nil
        case .failure(let error):
            listingError = target.isLocal ? LocalFiles.explain(error, folder: locationTitle) : error.localizedDescription
        }
        render()
    }

    /// Bring the folder up to date if it may have changed: always on this
    /// Mac, where that is cheap, and on a remote once its listing is old.
    private func refreshIfStale() {
        guard let location, !refreshing.contains(location) else { return }
        if !location.isLocal {
            guard configuration?.config != nil, !Host.isFresh(location) else { return }
        }
        refresh(location, force: false)
        render()
    }

    private func open(_ item: Item) {
        if item.isFolder {
            go(to: item.location)
        } else if item.isViewable {
            view(item)
        }
    }

    // MARK: Sorting and searching

    private func sorted(_ items: [Item]) -> [Item] {
        items.sorted(by: sortOrder.areInIncreasingOrder)
    }

    private func sort(by order: SortOrder) {
        sortOrder = order
        UserDefaults.standard.set(order.key.rawValue, forKey: Defaults.sortKey)
        UserDefaults.standard.set(order.ascending, forKey: Defaults.sortAscending)
        listing = listing.map(sorted)
        showListing(selecting: files.selectedItem?.name, scrollToTop: false)
        render()
    }

    @objc func searchChanged(_ sender: NSSearchField) {
        filter = sender.stringValue
        showListing(selecting: files.selectedItem?.name, scrollToTop: true)
        render()
    }

    private func clearSearch() {
        filter = ""
        searchItem?.searchField.stringValue = ""
    }

    private func showListing(selecting name: String?, scrollToTop: Bool) {
        let query = filter.trimmingCharacters(in: .whitespaces)
        let all = listing ?? []
        let shown = query.isEmpty ? all : all.filter { $0.name.localizedCaseInsensitiveContains(query) }
        files.show(shown, selecting: name, scrollToTop: scrollToTop)
    }

    // MARK: Rendering

    /// Work out the window title and path bar for `location`.
    private func describe(_ location: Location) {
        var parts: [(Location, String, NSImage?)] = []
        if let url = location.url {
            // From the top of the disk the folder is on, as Finder shows it.
            let fm = FileManager.default
            let (root, rootName) = LocalFiles.volume(of: location)
                ?? (Location(localPath: "/"), fm.displayName(atPath: "/"))
            var part = root
            parts.append((part, rootName, FileTypes.small(NSWorkspace.shared.icon(forFile: "/" + part.path))))
            for name in location.components.dropFirst(root.components.count) {
                part = part.appending(name)
                let path = "/" + part.path
                parts.append((part, fm.displayName(atPath: path), FileTypes.small(NSWorkspace.shared.icon(forFile: path))))
            }
            locationTitle = location.path.isEmpty ? rootName : fm.displayName(atPath: url.path)
        } else {
            let remote = remotes.first { $0.name == location.remote }
            let rootTitle = remote?.displayName ?? location.remote ?? ""
            var part = Location(remote: location.remote ?? "")
            parts.append((part, rootTitle, FileTypes.symbol(remote?.symbolName ?? "cloud")))
            for name in location.components {
                part = part.appending(name)
                parts.append((part, name, FileTypes.small(FileTypes.folder.icon)))
            }
            locationTitle = location.path.isEmpty ? rootTitle : location.name
        }
        files.setPath(parts)
    }

    private func render() {
        guard let window else { return }
        window.title = location == nil ? "Kagami" : locationTitle
        if location == nil { files.setPath([]) }

        let busy = location.map(refreshing.contains) ?? false
        var status = ""
        if let listing {
            status = filter.isEmpty
                ? Format.items(listing.count)
                : "\(Format.count(files.items.count)) of \(Format.items(listing.count))"
            if listingError != nil { status += " — not up to date" }
        }
        files.setStatus(status, busy: busy && listing != nil, toolTip: listingError)
        files.setPlaceholder(placeholder(title: window.title))
        updateViewButton()
        window.toolbar?.validateVisibleItems()
    }

    private func placeholder(title: String) -> FileListController.Placeholder? {
        // Without a folder, the remotes are being listed to pick one.
        guard location != nil else { return .loading }
        guard let listing else {
            if let listingError {
                return .message(
                    title: "Can’t Open “\(title)”", detail: listingError,
                    button: "Try Again", action: #selector(refresh(_:)))
            }
            return .loading
        }
        if !files.items.isEmpty { return nil }
        if listing.isEmpty { return .message(title: "Empty Folder") }
        return .message(title: "No Results", detail: "Nothing in this folder matches “\(filter)”.")
    }

    private func updateViewButton() {
        files.viewButton.isEnabled = canView(.selection)
    }

    // MARK: Commands

    private func target(of sender: Any?) -> Target {
        if let row = (sender as? NSMenuItem)?.representedObject as? Int {
            return row < 0 ? .folder : .row(row)
        }
        return .selection
    }

    private func item(for target: Target) -> Item? {
        switch target {
        case .selection: files.selectedItem
        case .row(let row): files.item(at: row)
        case .folder: nil
        }
    }

    private func canView(_ target: Target) -> Bool {
        if let item = item(for: target) { return item.isViewable }
        if case .row = target { return false }
        return location != nil
    }

    /// Show the target in the viewer: a folder, a file (in its folder), or
    /// this folder.
    private func view(_ target: Target) {
        if canView(target) { view(item(for: target)) }
    }

    private func view(_ item: Item?) {
        guard let location else { return }
        do {
            switch item {
            case let item? where item.isFolder: try Host.view(folder: item.location, target: nil)
            case let item?: try Host.view(folder: location, target: item.location)
            case nil: try Host.view(folder: location, target: nil)
            }
            window?.orderOut(nil)
        } catch {
            show(error)
        }
    }

    private func path(of target: Target) -> Location? {
        if let item = item(for: target) { return item.location }
        if case .row = target { return nil }
        return location
    }

    /// What Show in Finder shows: the item or folder itself on this Mac; for
    /// a remote file, its downloaded copy if there is one.
    private func finderURL(of target: Target) -> URL? {
        if let url = path(of: target)?.url { return url }
        guard let item = item(for: target), !item.isFolder else { return nil }
        return Host.downloadedCopy(of: item.location, size: item.entry.size)
    }

    private func show(_ error: any Error) {
        guard let window else { return }
        presentError(error, modalFor: window, delegate: nil, didPresent: nil, contextInfo: nil)
    }

    @objc func goBack(_ sender: Any?) {
        guard let previous = backList.popLast() else { return }
        if let location { forwardList.append(location) }
        show(previous, force: false)
    }

    @objc func goForward(_ sender: Any?) {
        guard let next = forwardList.popLast() else { return }
        if let location { backList.append(location) }
        show(next, force: false)
    }

    @objc func goToEnclosingFolder(_ sender: Any?) {
        if let parent = location?.parent { go(to: parent) }
    }

    /// Go into a folder, or view a file.
    @objc func openSelection(_ sender: Any?) {
        if let item = item(for: target(of: sender)) { open(item) }
    }

    /// View the selection, or the folder when nothing is selected.
    @objc func viewSelection(_ sender: Any?) {
        view(target(of: sender))
    }

    @objc func refresh(_ sender: Any?) {
        reload(force: true)
    }

    @objc func startSearch(_ sender: Any?) {
        searchItem?.beginSearchInteraction()
    }

    @objc func copyPath(_ sender: Any?) {
        guard let path = path(of: target(of: sender)) else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(path.displayPath, forType: .string)
    }

    /// Edit > Copy with a row selected copies its path.
    @objc func copy(_ sender: Any?) {
        copyPath(nil)
    }

    @objc func showInFinder(_ sender: Any?) {
        if let url = finderURL(of: target(of: sender)) {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        }
    }

    @objc func chooseConfiguration(_ sender: Any?) {
        guard let window else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        // rclone keeps its configuration in the hidden ~/.config/rclone.
        panel.showsHiddenFiles = true
        panel.message = "Choose the rclone configuration file that lists your cloud storage."
        panel.prompt = "Choose"
        if let current = configuration?.config {
            panel.directoryURL = URL(fileURLWithPath: current).deletingLastPathComponent()
        } else {
            let usual = FileManager.default.homeDirectoryForCurrentUser.appending(path: ".config/rclone")
            if FileManager.default.fileExists(atPath: usual.path) { panel.directoryURL = usual }
        }
        panel.beginSheetModal(for: window) { response in
            MainActor.assumeIsolated {
                guard response == .OK, let url = panel.url else { return }
                self.useConfiguration(url)
            }
        }
    }

    private func useConfiguration(_ url: URL) {
        do {
            try Host.setConfiguration(url)
        } catch {
            show(error)
            return
        }
        remotes = []
        remotesState = .notLoaded
        location = nil
        listing = nil
        listingError = nil
        backList.removeAll()
        forwardList.removeAll()
        sidebar.setRemotes([])
        files.show([], selecting: nil, scrollToTop: true)
        reload(force: false)
    }

    @objc func showConfiguration(_ sender: Any?) {
        if let path = configuration?.config {
            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
        }
    }

    @objc func showDownloadCache(_ sender: Any?) {
        guard let path = configuration?.cache ?? (try? Host.configuration())?.cache else { return }
        let url = URL(fileURLWithPath: path)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    @objc func clearDownloadCache(_ sender: Any?) {
        guard let window else { return }
        let alert = NSAlert()
        alert.messageText = "Clear the download cache?"
        let amount = cacheBytes.map { " (\(Format.size($0)))" } ?? ""
        alert.informativeText = "Kagami keeps a copy of each file you view. Clearing removes these copies\(amount) from this Mac; files download again when you next view them."
        alert.addButton(withTitle: "Clear Cache").hasDestructiveAction = true
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { response in
            MainActor.assumeIsolated {
                guard response == .alertFirstButtonReturn else { return }
                self.cacheBytes = nil
                Task.detached(priority: .userInitiated) {
                    let result = Result { try Host.clearCache() }
                    await self.cacheCleared(result)
                }
            }
        }
    }

    private func cacheCleared(_ result: Result<Void, any Error>) {
        if case .failure(let error) = result { show(error) }
        loadCacheStats()
    }

    // MARK: Validation

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        let target = target(of: menuItem)
        switch menuItem.action {
        case #selector(goBack(_:)): return !backList.isEmpty
        case #selector(goForward(_:)): return !forwardList.isEmpty
        case #selector(goToEnclosingFolder(_:)): return location?.parent != nil
        case #selector(openSelection(_:)): return item(for: target).map { $0.isFolder || $0.isViewable } ?? false
        case #selector(viewSelection(_:)): return canView(target)
        case #selector(refresh(_:)): return configuration?.config != nil
        case #selector(startSearch(_:)): return searchItem != nil
        case #selector(copyPath(_:)): return path(of: target) != nil
        case #selector(NSText.copy(_:)): return files.selectedItem != nil
        case #selector(showInFinder(_:)): return finderURL(of: target) != nil
        case #selector(showConfiguration(_:)): return configuration?.config != nil
        case #selector(clearDownloadCache(_:)):
            if let bytes = cacheBytes, bytes > 0 {
                menuItem.title = "Clear Download Cache (\(Format.size(bytes)))…"
            } else {
                menuItem.title = "Clear Download Cache…"
            }
            return cacheBytes.map { $0 > 0 } ?? true
        default: return true
        }
    }

    func validateToolbarItem(_ item: NSToolbarItem) -> Bool {
        switch item.action {
        case #selector(goBack(_:)): !backList.isEmpty
        case #selector(goForward(_:)): !forwardList.isEmpty
        default: true
        }
    }

    // MARK: Menus

    /// The context menu for a row, or for the folder (`nil`). Items that
    /// don't apply are left out rather than disabled, as in Finder.
    private func contextMenuItems(for row: Int?) -> [NSMenuItem] {
        let target: Target = row.map { .row($0) } ?? .folder
        func item(_ title: String, _ action: Selector) -> NSMenuItem {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
            item.representedObject = row ?? -1
            // A context menu also opens on a window that isn't key.
            item.target = self
            return item
        }
        let clicked = row.flatMap(files.item(at:))
        var items: [NSMenuItem] = []
        if clicked?.isFolder == true { items.append(item("Open", #selector(openSelection(_:)))) }
        if canView(target) { items.append(item(clicked == nil ? "View Folder" : "View", #selector(viewSelection(_:)))) }
        items.append(.separator())
        if finderURL(of: target) != nil { items.append(item("Show in Finder", #selector(showInFinder(_:)))) }
        items.append(item("Copy Path", #selector(copyPath(_:))))
        if clicked == nil {
            items += [.separator(), item("Refresh", #selector(refresh(_:)))]
        }
        return items
    }

    private func actionMenu() -> NSMenu {
        let menu = NSMenu()
        let entries: [(String, Selector)?] = [
            ("View", #selector(viewSelection(_:))),
            ("Show in Finder", #selector(showInFinder(_:))),
            ("Copy Path", #selector(copyPath(_:))),
            nil,
            ("Refresh", #selector(refresh(_:))),
            nil,
            ("Choose rclone Configuration…", #selector(chooseConfiguration(_:))),
            ("Show rclone Configuration in Finder", #selector(showConfiguration(_:))),
            nil,
            ("Show Download Cache in Finder", #selector(showDownloadCache(_:))),
            ("Clear Download Cache…", #selector(clearDownloadCache(_:))),
        ]
        for entry in entries {
            if let (title, action) = entry {
                menu.addItem(withTitle: title, action: action, keyEquivalent: "").target = self
            } else {
                menu.addItem(.separator())
            }
        }
        return menu
    }

    // MARK: NSToolbarDelegate

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.toggleSidebar, .sidebarTrackingSeparator, ToolbarItem.back, ToolbarItem.forward,
         .flexibleSpace, ToolbarItem.action, ToolbarItem.search]
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar) + [.space]
    }

    func toolbar(
        _ toolbar: NSToolbar, itemForItemIdentifier identifier: NSToolbarItem.Identifier,
        willBeInsertedIntoToolbar flag: Bool
    ) -> NSToolbarItem? {
        switch identifier {
        case ToolbarItem.back:
            return navigationItem(identifier, "Back", "chevron.backward", #selector(goBack(_:)),
                                  "See folders you viewed previously")
        case ToolbarItem.forward:
            return navigationItem(identifier, "Forward", "chevron.forward", #selector(goForward(_:)),
                                  "See folders you viewed next")
        case ToolbarItem.action:
            let item = NSMenuToolbarItem(itemIdentifier: identifier)
            item.label = "Action"
            item.toolTip = "Show actions for the selected item"
            item.image = NSImage(systemSymbolName: "ellipsis.circle", accessibilityDescription: "Action")
            item.menu = actionMenu()
            return item
        case ToolbarItem.search:
            let item = NSSearchToolbarItem(itemIdentifier: identifier)
            item.searchField.placeholderString = "Search"
            item.searchField.target = self
            item.searchField.action = #selector(searchChanged(_:))
            searchItem = item
            return item
        default:
            return nil
        }
    }

    private func navigationItem(
        _ identifier: NSToolbarItem.Identifier, _ label: String, _ symbol: String, _ action: Selector,
        _ toolTip: String
    ) -> NSToolbarItem {
        let item = NSToolbarItem(itemIdentifier: identifier)
        item.label = label
        item.toolTip = toolTip
        item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)
        item.target = self
        item.action = action
        item.isNavigational = true
        item.isBordered = true
        return item
    }
}
