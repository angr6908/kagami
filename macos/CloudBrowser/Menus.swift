import AppKit

/// Kagami's menu bar. Browser commands have no target, so they go to the
/// browser when its window is in front and are disabled (leaving their keys
/// to the viewer) otherwise.
@MainActor
enum MainMenu {
    static func install() {
        let app = NSApplication.shared
        let main = NSMenu()

        let services = NSMenu(title: "Services")
        main.addItem(submenu("Kagami", [
            item("About Kagami", #selector(NSApplication.orderFrontStandardAboutPanel(_:))),
            .separator(),
            submenuItem("Services", services),
            .separator(),
            item("Hide Kagami", #selector(NSApplication.hide(_:)), "h"),
            item("Hide Others", #selector(NSApplication.hideOtherApplications(_:)), "h", [.command, .option]),
            item("Show All", #selector(NSApplication.unhideAllApplications(_:))),
            .separator(),
            item("Quit Kagami", #selector(NSApplication.terminate(_:)), "q"),
        ]))

        main.addItem(submenu("File", [
            item("Open…", #selector(AppCommands.openLocal(_:)), "o", target: AppCommands.shared),
            item("Show Browser", #selector(AppCommands.showBrowser(_:)), "o", [.command, .shift],
                 target: AppCommands.shared),
            .separator(),
            item("Open", #selector(BrowserController.openSelection(_:)), arrow(NSDownArrowFunctionKey)),
            item("View", #selector(BrowserController.viewSelection(_:))),
            .separator(),
            item("Close Window", #selector(NSWindow.performClose(_:)), "w"),
        ]))

        main.addItem(submenu("Edit", [
            item("Undo", Selector(("undo:")), "z"),
            item("Redo", Selector(("redo:")), "z", [.command, .shift]),
            .separator(),
            item("Cut", #selector(NSText.cut(_:)), "x"),
            item("Copy", #selector(NSText.copy(_:)), "c"),
            item("Paste", #selector(NSText.paste(_:)), "v"),
            item("Select All", #selector(NSText.selectAll(_:)), "a"),
            .separator(),
            item("Copy Path", #selector(BrowserController.copyPath(_:)), "c", [.command, .option]),
            .separator(),
            item("Find", #selector(BrowserController.startSearch(_:)), "f"),
        ]))

        main.addItem(submenu("View", [
            item("Show Sidebar", #selector(NSSplitViewController.toggleSidebar(_:)), "s", [.command, .control]),
            .separator(),
            item("Refresh", #selector(BrowserController.refresh(_:)), "r"),
            .separator(),
            item("Enter Full Screen", #selector(NSWindow.toggleFullScreen(_:)), "f", [.command, .control]),
        ]))

        main.addItem(submenu("Go", [
            item("Back", #selector(BrowserController.goBack(_:)), "["),
            item("Forward", #selector(BrowserController.goForward(_:)), "]"),
            item("Enclosing Folder", #selector(BrowserController.goToEnclosingFolder(_:)),
                 arrow(NSUpArrowFunctionKey)),
        ]))

        let window = submenu("Window", [
            item("Minimize", #selector(NSWindow.performMiniaturize(_:)), "m"),
            item("Zoom", #selector(NSWindow.performZoom(_:))),
            .separator(),
            item("Bring All to Front", #selector(NSApplication.arrangeInFront(_:))),
        ])
        main.addItem(window)

        app.mainMenu = main
        app.servicesMenu = services
        app.windowsMenu = window.submenu
    }

    private static func arrow(_ key: Int) -> String {
        String(Character(UnicodeScalar(UInt16(key))!))
    }

    private static func item(
        _ title: String, _ action: Selector, _ key: String = "",
        _ modifiers: NSEvent.ModifierFlags = .command, target: AnyObject? = nil
    ) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.keyEquivalentModifierMask = modifiers
        item.target = target
        return item
    }

    private static func submenuItem(_ title: String, _ menu: NSMenu) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.submenu = menu
        return item
    }

    private static func submenu(_ title: String, _ items: [NSMenuItem]) -> NSMenuItem {
        let menu = NSMenu(title: title)
        menu.items = items
        return submenuItem(title, menu)
    }
}

/// Commands that work whichever window is in front.
@MainActor
final class AppCommands: NSObject {
    static let shared = AppCommands()

    /// Pick local files or folders and show them in the viewer.
    @objc func openLocal(_ sender: Any?) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        NSApp.activate()
        guard panel.runModal() == .OK, !panel.urls.isEmpty else { return }
        do {
            try Host.viewLocal(panel.urls)
            BrowserController.shared.window?.orderOut(nil)
        } catch {
            NSApp.presentError(error)
        }
    }

    @objc func showBrowser(_ sender: Any?) {
        BrowserController.shared.present()
    }
}
