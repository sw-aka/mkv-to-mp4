import Cocoa

/// The window's content. Films and folders can be dropped anywhere on it.
final class FileDropView: NSView {
    var onDrop: (([URL]) -> Void)?
    private let highlight = DropHighlight()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        registerForDraggedTypes([.fileURL])
        highlight.isHidden = true
        highlight.frame = bounds
        highlight.autoresizingMask = [.width, .height]
        addSubview(highlight)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard areWelcome(files(from: sender)) else { return [] }
        // On top of everything that was added since.
        addSubview(highlight)
        highlight.isHidden = false
        return .copy
    }

    override func draggingExited(_ sender: NSDraggingInfo?) { highlight.isHidden = true }
    override func draggingEnded(_ sender: NSDraggingInfo) { highlight.isHidden = true }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let files = files(from: sender)
        guard areWelcome(files) else { return false }
        // Finder is still in front, and the next click should reach the Convert button.
        NSApp.activate(ignoringOtherApps: true)
        onDrop?(files)
        return true
    }

    /// A folder is welcome without a look inside, which could take long. If it has no films, the window says so after the drop.
    private func areWelcome(_ files: [URL]) -> Bool { files.contains { FilmSearch.isFilm($0) || FilmSearch.isFolder($0) } }

    private func files(from info: NSDraggingInfo) -> [URL] {
        let options: [NSPasteboard.ReadingOptionKey: Any] = [.urlReadingFileURLsOnly: true]
        return info.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: options) as? [URL] ?? []
    }
}

private final class DropHighlight: NSView {
    override func draw(_ dirtyRect: NSRect) {
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 5, dy: 5), xRadius: 8, yRadius: 8)
        NSColor.controlAccentColor.withAlphaComponent(0.08).setFill()
        path.fill()
        NSColor.controlAccentColor.setStroke()
        path.lineWidth = 3
        path.stroke()
    }
    /// Clicks and drops go to what is underneath.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}
