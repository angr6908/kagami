import AppKit

/// Folders on this Mac: listing them, and the places the sidebar offers.
enum LocalFiles {
    /// A folder the sidebar offers.
    struct Place {
        let title: String
        let location: Location
        let symbolName: String
    }

    /// The folder's contents, leaving out hidden files as Finder does. Reads
    /// the disk, so call it off the main thread.
    static func list(_ location: Location) throws -> [Entry] {
        guard let folder = location.url else { return [] }
        let keys: Set<URLResourceKey> = [
            .isDirectoryKey, .isPackageKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey,
        ]
        let urls = try FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles])

        struct Found {
            let name: String
            let isDir: Bool
            let isPackage: Bool
            let size: Int64
            let modified: Double?
        }
        let found: [Found] = urls.map { url in
            var values = try? url.resourceValues(forKeys: keys)
            if values?.isSymbolicLink == true {
                // Show where a link points, as Finder does with aliases.
                values = try? url.resolvingSymlinksInPath().resourceValues(forKeys: keys)
            }
            // Packages (apps, photo libraries) are files to the user.
            let isPackage = values?.isPackage == true
            let isDir = values?.isDirectory == true && !isPackage
            return Found(
                name: url.lastPathComponent,
                isDir: isDir,
                isPackage: isPackage,
                size: isDir ? -1 : Int64(values?.fileSize ?? -1),
                modified: values?.contentModificationDate?.timeIntervalSince1970)
        }
        // One question to Kagami about which files it can show.
        let files = found.filter { !$0.isDir }
        let viewable = Dictionary(
            zip(files.map(\.name), Host.viewable(files.map(\.name))), uniquingKeysWith: { a, _ in a })
        return found.map {
            Entry(name: $0.name, size: $0.size, isDir: $0.isDir, modified: $0.modified,
                  viewable: $0.isDir || viewable[$0.name] == true, isPackage: $0.isPackage)
        }
    }

    /// The home folder and the usual folders in it, as in Finder's sidebar.
    static func favorites() -> [Place] {
        let fm = FileManager.default
        var places = [Place(
            title: fm.displayName(atPath: fm.homeDirectoryForCurrentUser.path),
            location: .home, symbolName: "house")]
        let folders: [(FileManager.SearchPathDirectory, String)] = [
            (.desktopDirectory, "menubar.dock.rectangle"),
            (.documentDirectory, "doc"),
            (.downloadsDirectory, "arrow.down.circle"),
            (.picturesDirectory, "photo"),
            (.moviesDirectory, "film"),
        ]
        for (directory, symbol) in folders {
            guard let url = fm.urls(for: directory, in: .userDomainMask).first,
                  fm.fileExists(atPath: url.path) else { continue }
            places.append(Place(title: fm.displayName(atPath: url.path), location: Location(url), symbolName: symbol))
        }
        return places
    }

    /// The startup disk and other mounted volumes.
    static func volumes() -> [Place] {
        let keys: [URLResourceKey] = [
            .volumeLocalizedNameKey, .volumeIsRootFileSystemKey, .volumeIsLocalKey, .volumeIsInternalKey,
        ]
        let urls = FileManager.default.mountedVolumeURLs(
            includingResourceValuesForKeys: keys, options: [.skipHiddenVolumes]) ?? []
        return urls.compactMap { url in
            guard let values = try? url.resourceValues(forKeys: Set(keys)) else { return nil }
            let symbol = if values.volumeIsRootFileSystem == true || values.volumeIsInternal == true {
                "internaldrive"
            } else if values.volumeIsLocal == false {
                "network"
            } else {
                "externaldrive"
            }
            let title = values.volumeLocalizedName ?? url.lastPathComponent
            return Place(title: title, location: Location(url), symbolName: symbol)
        }
        .sorted { a, b in
            // The startup disk first.
            a.location.path.isEmpty != b.location.path.isEmpty
                ? a.location.path.isEmpty
                : a.title.localizedStandardCompare(b.title) == .orderedAscending
        }
    }

    /// The volume `location` is on: its top folder and name.
    static func volume(of location: Location) -> (Location, String)? {
        guard let url = location.url,
              let values = try? url.resourceValues(forKeys: [.volumeURLKey, .volumeLocalizedNameKey]),
              let root = values.volume else { return nil }
        return (Location(root), values.volumeLocalizedName ?? root.lastPathComponent)
    }

    /// What to say when a folder can't be read.
    static func explain(_ error: any Error, folder name: String) -> String {
        let error = error as NSError
        if error.domain == NSCocoaErrorDomain, error.code == NSFileReadNoPermissionError {
            return "Kagami doesn’t have permission to see the contents of “\(name)”. "
                + "You can allow it in System Settings › Privacy & Security › Files & Folders."
        }
        return error.localizedDescription
    }
}
