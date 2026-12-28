import AppKit
import UniformTypeIdentifiers

/// Dates, sizes and counts the way Finder shows them.
@MainActor
enum Format {
    private static let dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        formatter.doesRelativeDateFormatting = true
        return formatter
    }()

    private static let byteFormatter: ByteCountFormatter = {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter
    }()

    private static let numberFormatter: NumberFormatter = {
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        return formatter
    }()

    static func date(_ secondsSince1970: Double?) -> String {
        guard let secondsSince1970 else { return "--" }
        return dateFormatter.string(from: Date(timeIntervalSince1970: secondsSince1970))
    }

    static func size(_ bytes: Int64) -> String {
        bytes < 0 ? "--" : byteFormatter.string(fromByteCount: bytes)
    }

    static func count(_ number: Int) -> String {
        numberFormatter.string(from: number as NSNumber) ?? String(number)
    }

    static func items(_ number: Int) -> String {
        number == 1 ? "1 item" : "\(count(number)) items"
    }
}

/// Finder's icon and kind for an item, looked up once per file extension.
@MainActor
enum FileTypes {
    struct Info {
        let icon: NSImage
        let kind: String
    }

    static let folder = Info(icon: NSWorkspace.shared.icon(for: .folder), kind: kind(of: .folder) ?? "Folder")

    private static var byExtension: [String: Info] = [:]

    /// Finder's icon and kind for `entry`, which is at `location`. Folders and
    /// packages (apps, libraries) on this Mac get their own icons, as in
    /// Finder: Downloads, Pictures, an app's.
    static func info(for entry: Entry, at location: Location) -> Info {
        guard let url = location.url else { return info(for: entry) }
        if entry.isDir {
            return Info(icon: NSWorkspace.shared.icon(forFile: url.path), kind: folder.kind)
        }
        if entry.isPackage == true {
            let kind = (try? url.resourceValues(forKeys: [.localizedTypeDescriptionKey]))?.localizedTypeDescription
            return Info(icon: NSWorkspace.shared.icon(forFile: url.path), kind: kind ?? info(for: entry).kind)
        }
        return info(for: entry)
    }

    static func info(for entry: Entry) -> Info {
        if entry.isDir { return folder }
        let ext = (entry.name as NSString).pathExtension.lowercased()
        if let known = byExtension[ext] { return known }
        let info: Info
        if let type = UTType(filenameExtension: ext), !ext.isEmpty, !type.isDynamic {
            info = Info(icon: NSWorkspace.shared.icon(for: type), kind: kind(of: type) ?? "Document")
        } else {
            info = Info(icon: NSWorkspace.shared.icon(for: .data), kind: "Document")
        }
        byExtension[ext] = info
        return info
    }

    /// A type's name as Finder's Kind column shows it: "Folder", "JPEG image".
    private static func kind(of type: UTType) -> String? {
        guard let name = type.localizedDescription, let first = name.first else { return nil }
        return first.uppercased() + name.dropFirst()
    }

    /// A copy of `image` at `size` points, for places that draw an icon at
    /// its own size (path bars).
    static func small(_ image: NSImage, size: CGFloat = 16) -> NSImage {
        let copy = image.copy() as! NSImage
        copy.size = NSSize(width: size, height: size)
        return copy
    }

    /// A symbol centred in a `size`-point square, so that a path bar, which
    /// draws every icon square, doesn't stretch it.
    static func symbol(_ name: String, size: CGFloat = 16) -> NSImage? {
        let config = NSImage.SymbolConfiguration(pointSize: size * 0.8, weight: .regular)
        guard let symbol = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(config) else { return nil }
        let image = NSImage(size: NSSize(width: size, height: size), flipped: false) { rect in
            let fit = symbol.size
            symbol.draw(in: NSRect(
                x: rect.midX - fit.width / 2, y: rect.midY - fit.height / 2,
                width: fit.width, height: fit.height))
            return true
        }
        image.isTemplate = true
        return image
    }
}
