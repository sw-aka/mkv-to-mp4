import Cocoa

/// A progress bar on the app's Dock icon.
final class DockProgress: NSView {
    private var value: Double?

    /// Nil removes the bar.
    func show(_ value: Double?) {
        guard value.map({ Int($0 * 100) }) != self.value.map({ Int($0 * 100) }) else { return }
        self.value = value
        NSApp.dockTile.contentView = value == nil ? nil : self
        NSApp.dockTile.display()
    }

    override func draw(_ dirtyRect: NSRect) {
        NSApp.applicationIconImage?.draw(in: bounds)
        guard let value else { return }
        let bar = NSRect(x: bounds.width * 0.12, y: bounds.height * 0.1, width: bounds.width * 0.76, height: bounds.height * 0.1)
        let radius = bar.height / 2
        NSColor.black.withAlphaComponent(0.65).setFill()
        NSBezierPath(roundedRect: bar.insetBy(dx: -2, dy: -2), xRadius: radius + 2, yRadius: radius + 2).fill()
        var filled = bar
        filled.size.width = max(bar.height, bar.width * min(max(value, 0), 1))
        NSColor.white.setFill()
        NSBezierPath(roundedRect: filled, xRadius: radius, yRadius: radius).fill()
    }
}
