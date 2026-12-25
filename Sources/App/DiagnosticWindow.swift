import Cocoa

final class DiagnosticWindowController: NSWindowController {
    private let details: String
    private let copyButton = NSButton(title: "Copy", target: nil, action: nil)

    init(title: String, message: String, parentWindow: NSWindow?) {
        details = "\(title)\n\n\(message)"

        let visibleFrame = parentWindow?.screen?.visibleFrame ?? NSScreen.main?.visibleFrame
        let maximumWidth = max(420, (visibleFrame?.width ?? 900) - 80)
        let maximumHeight = max(300, (visibleFrame?.height ?? 700) - 80)
        let width = min(680, maximumWidth)
        let height = min(480, maximumHeight)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: width, height: height),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = title
        window.minSize = NSSize(width: min(420, width), height: min(280, height))
        window.isReleasedWhenClosed = false
        window.collectionBehavior = [.fullScreenAuxiliary]

        super.init(window: window)
        buildInterface(title: title, message: message)

        if let parentWindow {
            let parentFrame = parentWindow.frame
            let origin = NSPoint(
                x: parentFrame.midX - width / 2,
                y: parentFrame.midY - height / 2
            )
            window.setFrameOrigin(origin)
        } else {
            window.center()
        }
        window.setFrame(window.frame.constrainedToScreen(), display: false)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func buildInterface(title: String, message: String) {
        guard let window else { return }

        let titleLabel = NSTextField(labelWithString: title)
        titleLabel.font = .systemFont(ofSize: 18, weight: .bold)
        titleLabel.lineBreakMode = .byTruncatingMiddle
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let scrollView = NSScrollView(frame: .zero)
        scrollView.borderType = .bezelBorder
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true

        let initialSize = window.contentView?.bounds.size ?? NSSize(width: 640, height: 400)
        let textView = NSTextView(frame: NSRect(origin: .zero, size: initialSize))
        textView.string = message
        textView.isEditable = false
        textView.isSelectable = true
        textView.isRichText = false
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.minSize = NSSize(width: 0, height: 0)
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.font = .systemFont(ofSize: 13)
        textView.textColor = .labelColor
        textView.textContainerInset = NSSize(width: 8, height: 8)
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        textView.textContainer?.containerSize = NSSize(width: initialSize.width, height: CGFloat.greatestFiniteMagnitude)
        scrollView.documentView = textView

        copyButton.target = self
        copyButton.action = #selector(copyDetails)
        copyButton.toolTip = "Copy the complete error details"

        let okButton = NSButton(title: "OK", target: self, action: #selector(closeWindow))
        okButton.keyEquivalent = "\r"
        okButton.bezelStyle = .rounded

        let spacer = NSView(frame: .zero)
        let buttonRow = NSStackView(views: [copyButton, spacer, okButton])
        buttonRow.orientation = .horizontal
        buttonRow.alignment = .centerY
        buttonRow.spacing = 10
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let stack = NSStackView(views: [titleLabel, scrollView, buttonRow])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 12
        stack.translatesAutoresizingMaskIntoConstraints = false

        let contentView = NSView(frame: window.contentView?.bounds ?? .zero)
        window.contentView = contentView
        contentView.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 20),
            stack.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -20),
            stack.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 18),
            stack.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -18),
            titleLabel.widthAnchor.constraint(equalTo: stack.widthAnchor),
            scrollView.widthAnchor.constraint(equalTo: stack.widthAnchor),
            scrollView.heightAnchor.constraint(greaterThanOrEqualToConstant: 160),
            buttonRow.widthAnchor.constraint(equalTo: stack.widthAnchor)
        ])
    }

    @objc private func copyDetails() {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(details, forType: .string)
        copyButton.title = "Copied"
    }

    @objc private func closeWindow() {
        close()
    }
}

extension NSRect {
    func constrainedToScreen() -> NSRect {
        guard let screen = NSScreen.screens.first(where: { $0.visibleFrame.intersects(self) }) ?? NSScreen.main else {
            return self
        }
        let visible = screen.visibleFrame
        var frame = self
        frame.size.width = min(frame.width, visible.width)
        frame.size.height = min(frame.height, visible.height)
        frame.origin.x = min(max(frame.minX, visible.minX), visible.maxX - frame.width)
        frame.origin.y = min(max(frame.minY, visible.minY), visible.maxY - frame.height)
        return frame
    }
}
