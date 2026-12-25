import Cocoa

final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private let controller = ConverterViewController()
    private var window: NSWindow!

    func applicationWillFinishLaunching(_ notification: Notification) {
        NSApp.mainMenu = makeMenu()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        window = NSWindow(contentViewController: controller)
        window.title = AppInfo.name
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        window.delegate = self
        window.setContentSize(NSSize(width: 560, height: 420))
        window.center()
        window.setFrameAutosaveName("Main")
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    /// Called before the window exists when the app is started by opening a video.
    func application(_ application: NSApplication, open urls: [URL]) {
        controller.add(urls)
        NSApp.activate(ignoringOtherApps: true)
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        NSApp.terminate(nil)
        return false
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard controller.isConverting else { return .terminateNow }
        let alert = NSAlert()
        alert.messageText = "Stop the conversion and quit?"
        alert.informativeText = "The unfinished MP4 will be removed. Your originals are not changed."
        alert.addButton(withTitle: "Keep Converting")
        alert.addButton(withTitle: "Stop and Quit")
        guard alert.runModal() == .alertSecondButtonReturn else { return .terminateCancel }
        controller.stopConversion { NSApp.reply(toApplicationShouldTerminate: true) }
        return .terminateLater
    }

    // MARK: Menu

    private func makeMenu() -> NSMenu {
        let app = NSMenu()
        app.addItem(withTitle: "About \(AppInfo.name)", action: #selector(showAbout), keyEquivalent: "").target = self
        if AppInfo.repository != nil {
            app.addItem(withTitle: "Look for a New Version…", action: #selector(openReleases), keyEquivalent: "").target = self
        }
        app.addItem(.separator())
        app.addItem(withTitle: "Hide \(AppInfo.name)", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        let others = app.addItem(withTitle: "Hide Others", action: #selector(NSApplication.hideOtherApplications(_:)), keyEquivalent: "h")
        others.keyEquivalentModifierMask = [.command, .option]
        app.addItem(withTitle: "Show All", action: #selector(NSApplication.unhideAllApplications(_:)), keyEquivalent: "")
        app.addItem(.separator())
        app.addItem(withTitle: "Quit \(AppInfo.name)", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")

        let file = NSMenu(title: "File")
        file.addItem(withTitle: "Choose Films…", action: #selector(ConverterViewController.chooseFilms), keyEquivalent: "o").target = controller
        file.addItem(withTitle: "Save As…", action: #selector(ConverterViewController.chooseOutput), keyEquivalent: "s").target = controller
        file.addItem(.separator())
        file.addItem(withTitle: "Convert", action: #selector(ConverterViewController.startConversion), keyEquivalent: "\r").target = controller
        file.addItem(withTitle: "Cancel Conversion", action: #selector(ConverterViewController.cancelConversion), keyEquivalent: ".").target = controller
        file.addItem(withTitle: "Show in Finder", action: #selector(ConverterViewController.revealOutput), keyEquivalent: "R").target = controller
        file.addItem(.separator())
        file.addItem(withTitle: "Close Window", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")

        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")

        let windowMenu = NSMenu(title: "Window")
        windowMenu.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowMenu.addItem(withTitle: "Zoom", action: #selector(NSWindow.performZoom(_:)), keyEquivalent: "")
        windowMenu.addItem(.separator())
        windowMenu.addItem(withTitle: "Bring All to Front", action: #selector(NSApplication.arrangeInFront(_:)), keyEquivalent: "")
        NSApp.windowsMenu = windowMenu

        let help = NSMenu(title: "Help")
        help.addItem(withTitle: "Licenses", action: #selector(openNotices), keyEquivalent: "").target = self
        help.addItem(withTitle: "Source Code…", action: #selector(openSourceCode), keyEquivalent: "").target = self

        let main = NSMenu()
        for menu in [app, file, edit, windowMenu, help] {
            let item = NSMenuItem()
            item.submenu = menu
            main.addItem(item)
        }
        return main
    }

    @objc private func showAbout() {
        let credits = "Free software under the GNU AGPL, version 3. Includes FFmpeg, x264 and dav1d.\nThe licenses and source code are in the Help menu."
        let style = NSMutableParagraphStyle()
        style.alignment = .center
        NSApp.orderFrontStandardAboutPanel(options: [
            .credits: NSAttributedString(string: credits, attributes: [
                .font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.labelColor, .paragraphStyle: style
            ])
        ])
    }

    @objc private func openReleases() {
        guard let repository = AppInfo.repository else { return }
        NSWorkspace.shared.open(repository.appendingPathComponent("releases/latest"))
    }

    @objc private func openSourceCode() {
        guard let repository = AppInfo.repository else { return }
        NSWorkspace.shared.open(repository)
    }

    @objc private func openNotices() {
        guard let folder = Bundle.main.url(forResource: "Licenses", withExtension: nil) else { return }
        NSWorkspace.shared.open(folder)
    }
}
