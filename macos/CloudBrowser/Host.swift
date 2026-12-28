import Foundation
import KagamiHost

/// A folder on an rclone remote, such as `onedrive:Pixiv/artist`, or on this
/// Mac.
struct Location: Hashable, Sendable {
    /// The rclone remote, or `nil` for this Mac.
    let remote: String?
    /// Slash-separated, without leading or trailing slashes: within the
    /// remote, or from `/` on this Mac. Empty for the top level.
    let path: String

    init(remote: String, path: String = "") {
        self.init(remote: Optional(remote), path: path)
    }

    /// A folder on this Mac.
    init(localPath: String) {
        self.init(remote: nil, path: localPath)
    }

    init(_ url: URL) {
        self.init(localPath: url.standardizedFileURL.path)
    }

    private init(remote: String?, path: String) {
        self.remote = remote
        self.path = path.split(separator: "/").joined(separator: "/")
    }

    /// Parses `remote:path`, or an absolute path on this Mac.
    init?(saved string: String) {
        if string.hasPrefix("/") {
            self.init(localPath: string)
            return
        }
        guard let colon = string.firstIndex(of: ":"), colon != string.startIndex else { return nil }
        self.init(remote: String(string[..<colon]), path: String(string[string.index(after: colon)...]))
    }

    static let home = Location(FileManager.default.homeDirectoryForCurrentUser)

    var isLocal: Bool { remote == nil }

    /// `remote:path`, or the path on this Mac: what Copy Path copies.
    var displayPath: String {
        if let remote { "\(remote):\(path)" } else { "/" + path }
    }

    /// The file's or folder's URL, on this Mac.
    var url: URL? {
        isLocal ? URL(fileURLWithPath: "/" + path) : nil
    }

    var components: [String] { path.isEmpty ? [] : path.components(separatedBy: "/") }
    var name: String { components.last ?? "" }

    var parent: Location? {
        path.isEmpty ? nil : Location(remote: remote, path: components.dropLast().joined(separator: "/"))
    }

    func appending(_ name: String) -> Location {
        Location(remote: remote, path: path.isEmpty ? name : "\(path)/\(name)")
    }

    /// Whether this is `other` or inside it.
    func isWithin(_ other: Location) -> Bool {
        remote == other.remote && (other.path.isEmpty || path == other.path || path.hasPrefix(other.path + "/"))
    }

    /// The name of the child folder of this location that leads to
    /// `descendant`, if `descendant` is inside it.
    func childName(toward descendant: Location) -> String? {
        let mine = components
        let theirs = descendant.components
        guard descendant.remote == remote, theirs.count > mine.count,
              Array(theirs.prefix(mine.count)) == mine else { return nil }
        return theirs[mine.count]
    }
}

/// A remote in the rclone configuration.
struct Remote: Decodable, Hashable, Sendable {
    let name: String
    /// The rclone backend, such as `onedrive` or `dropbox`.
    let kind: String

    var displayName: String {
        switch (kind, name.lowercased()) {
        case ("onedrive", "onedrive"): "OneDrive"
        case ("dropbox", "dropbox"): "Dropbox"
        case ("drive", "drive"), ("drive", "gdrive"), ("drive", "google drive"): "Google Drive"
        default: name
        }
    }

    var symbolName: String {
        switch kind {
        case "onedrive", "drive", "box", "pcloud", "mega", "jottacloud", "koofr", "yandex",
             "zoho", "hidrive", "pikpak", "protondrive", "putio", "sharefile":
            "cloud"
        case "dropbox":
            "shippingbox"
        case "s3", "b2", "azureblob", "azurefiles", "gcs", "swift", "storj", "oracleobjectstorage", "qingstor":
            "externaldrive.connected.to.line.below"
        case "sftp", "ftp", "smb", "webdav", "http":
            "network"
        case "local", "alias", "union", "combine":
            "folder"
        default:
            "externaldrive"
        }
    }
}

/// An item in a folder.
struct Entry: Decodable, Sendable {
    let name: String
    /// In bytes; for a folder, everything inside it when the remote reports
    /// that, otherwise -1.
    let size: Int64
    let isDir: Bool
    /// Seconds since 1970.
    let modified: Double?
    /// Whether Kagami can show it. Folders always can.
    let viewable: Bool
    /// A folder that is a document to the user, such as an app; on this Mac
    /// only.
    var isPackage: Bool? = nil
}

struct HostError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

/// Kagami's Rust side: the rclone client, its listing and download caches,
/// and the viewer (see src/cloud_browser.rs). Calls block, so make the slow
/// ones (`remotes`, `refresh`, `cacheStats`, `clearCache`) off the main
/// thread. `view` and `viewLocal` must be called on the main thread.
enum Host {
    struct Configuration: Decodable, Sendable {
        /// The rclone.conf in use, if any.
        let config: String?
        /// Where downloaded files are kept.
        let cache: String
    }

    struct Listing: Decodable, Sendable {
        /// `nil` when the folder hasn't been listed yet (`cached`) or hasn't
        /// changed (`refresh`).
        let entries: [Entry]?
        let fresh: Bool?
    }

    struct CacheStats: Decodable, Sendable {
        let files: Int
        let bytes: Int64
    }

    private struct CachedFile: Decodable { let path: String? }
    private struct Nothing: Decodable {}

    static func configuration() throws -> Configuration {
        try call(["op": "config"])
    }

    static func setConfiguration(_ url: URL) throws {
        let _: Nothing = try call(["op": "setConfig", "path": url.path])
    }

    static func remotes() throws -> [Remote] {
        try call(["op": "remotes"])
    }

    /// A remote folder's saved listing, without touching the network.
    static func cached(_ location: Location) throws -> Listing {
        try call(["op": "cached", "remote": remote(of: location), "path": location.path])
    }

    /// Whether a remote folder's saved listing is recent enough to show as is.
    static func isFresh(_ location: Location) -> Bool {
        guard let remote = location.remote else { return false }
        return (try? call(["op": "isFresh", "remote": remote, "path": location.path])) ?? false
    }

    /// Bring a remote folder's listing up to date: the new entries, or `nil`
    /// when the saved listing is still current.
    static func refresh(_ location: Location, force: Bool) throws -> [Entry]? {
        let listing: Listing = try call(
            ["op": "refresh", "remote": remote(of: location), "path": location.path, "force": force])
        return listing.entries
    }

    /// The downloaded copy of a remote file, if there is one.
    static func downloadedCopy(of location: Location, size: Int64) -> URL? {
        guard let remote = location.remote else { return nil }
        let reply: CachedFile? = try? call(
            ["op": "cachedFile", "remote": remote, "path": location.path, "size": size])
        return reply?.path.map { URL(fileURLWithPath: $0) }
    }

    private static func remote(of location: Location) throws -> String {
        guard let remote = location.remote else { throw HostError(message: "Not a cloud folder") }
        return remote
    }

    static func cacheStats() throws -> CacheStats {
        try call(["op": "cacheStats"])
    }

    /// Delete downloaded files (folder listings are kept).
    static func clearCache() throws {
        let _: Nothing = try call(["op": "clearCache"])
    }

    /// Show a remote folder in the viewer, starting at `target` if given.
    static func view(folder: Location, target: Location?) throws {
        if let url = folder.url {
            try viewLocal([url], target: target?.url)
            return
        }
        var request: [String: Any] = ["op": "view", "remote": try remote(of: folder), "path": folder.path]
        if let target { request["target"] = target.path }
        let _: Nothing = try call(request)
    }

    /// Show files or folders on this Mac in the viewer, starting at `target`
    /// (a file in one of them) if given.
    static func viewLocal(_ urls: [URL], target: URL? = nil) throws {
        var request: [String: Any] = ["op": "viewLocal", "paths": urls.map(\.path)]
        if let target { request["target"] = target.path }
        let _: Nothing = try call(request)
    }

    /// Which of these file names the viewer can show.
    static func viewable(_ names: [String]) -> [Bool] {
        (try? call(["op": "viewable", "names": names])) ?? names.map { _ in false }
    }

    static func isViewerVisible() -> Bool {
        (try? call(["op": "viewerVisible"])) ?? false
    }

    private struct Reply<Value: Decodable>: Decodable {
        let ok: Value?
        let error: String?
    }

    private static func call<Value: Decodable>(_ request: [String: Any]) throws -> Value {
        let json = String(decoding: try JSONSerialization.data(withJSONObject: request), as: UTF8.self)
        guard let reply = json.withCString({ kagami_host_call($0) }) else {
            throw HostError(message: "Kagami didn’t answer.")
        }
        defer { kagami_host_free(reply) }
        let decoded = try JSONDecoder().decode(
            Reply<Value>.self, from: Data(bytes: reply, count: strlen(reply)))
        if let error = decoded.error { throw HostError(message: error) }
        guard let value = decoded.ok else { throw HostError(message: "Kagami sent an empty answer.") }
        return value
    }
}
