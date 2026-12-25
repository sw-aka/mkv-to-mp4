import Cocoa
import UniformTypeIdentifiers
import UserNotifications

/// The window. It shows one film in full, or several as a list, and converts them one after the other.
final class ConverterViewController: NSViewController, NSMenuItemValidation {
    private(set) var films: [Film] = []
    private var mode = ConversionMode.automatic
    private var readsPictures = true
    /// Where all films of a list go. Nil: beside their originals.
    private var folder: URL?

    // The running conversion.
    private var current: Film?
    private var cancellation: CancellationState?
    private var activity: NSObjectProtocol?
    private var stage = ""
    /// The same with the progress, as the list shows it.
    private var stageText = ""
    private var stageStart = Date()
    private var conversionStart = Date()
    /// The part of the bar that reading the subtitles takes.
    private var readingShare = 0.0
    private var isReading = false
    private var shownRemaining = Date.distantPast
    private var onStopped: (() -> Void)?
    private var stopQuestion: NSAlert?

    private let column = NSStackView()
    private let table = NSTableView()
    private let list = NSScrollView()
    private let bar = NSProgressIndicator()
    private let stageLabel = NSTextField(labelWithString: "")
    private let remainingLabel = NSTextField(labelWithString: "")
    private let modePopup = NSPopUpButton()
    private let modeHint = NSTextField(wrappingLabelWithString: "")
    private let picturesCheckbox = NSButton(checkboxWithTitle: FilmText.pictureOption, target: nil, action: nil)
    private let notifyCheckbox = NSButton(checkboxWithTitle: "Notify me when finished", target: nil, action: nil)
    private let dock = DockProgress()
    private let checks = DispatchQueue(label: "checks", qos: .userInitiated)
    private var detailWindows: [DiagnosticWindowController] = []
    /// Said once under the films, for example that a file was skipped.
    private var message: String?

    private static let modes: [(ConversionMode, String, String)] = [
        (.automatic, "Keep the quality (recommended)", "Copies what it can and converts the rest."),
        (.compatible, "Play almost anywhere", "Converts everything. Slower, with a small loss of quality."),
        (.remux, "Exact copy", "Leaves picture and sound as they are. Some players may not play them.")
    ]

    var isConverting: Bool { cancellation != nil }

    // MARK: Building the window

    override func loadView() {
        let root = FileDropView(frame: NSRect(x: 0, y: 0, width: 560, height: 420))
        root.onDrop = { [weak self] in self?.add($0) }
        view = root

        column.orientation = .vertical
        column.alignment = .leading
        column.spacing = 8
        column.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(column)
        let fill = column.widthAnchor.constraint(equalTo: root.widthAnchor, constant: -40)
        fill.priority = .defaultHigh
        NSLayoutConstraint.activate([
            root.widthAnchor.constraint(greaterThanOrEqualToConstant: 480),
            root.heightAnchor.constraint(greaterThanOrEqualToConstant: 380),
            column.centerXAnchor.constraint(equalTo: root.centerXAnchor),
            column.widthAnchor.constraint(lessThanOrEqualToConstant: 640),
            column.widthAnchor.constraint(lessThanOrEqualTo: root.widthAnchor, constant: -40),
            fill,
            column.topAnchor.constraint(equalTo: root.topAnchor, constant: 20),
            column.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -20)
        ])

        for (mode, title, _) in Self.modes {
            modePopup.addItem(withTitle: title)
            modePopup.lastItem?.tag = mode.rawValue
        }
        modePopup.target = self
        modePopup.action = #selector(modeChanged)
        modePopup.setAccessibilityLabel("Result")
        modeHint.textColor = .secondaryLabelColor
        modeHint.font = .systemFont(ofSize: 11)
        picturesCheckbox.target = self
        picturesCheckbox.action = #selector(picturesChanged)
        picturesCheckbox.toolTip = "MP4 cannot hold subtitles stored as pictures. Reading them can cause mistakes."
        notifyCheckbox.target = self
        notifyCheckbox.action = #selector(notifyChanged)
        notifyCheckbox.state = UserDefaults.standard.bool(forKey: "Notify") ? .on : .off

        bar.style = .bar
        bar.minValue = 0
        bar.maxValue = 1
        bar.setAccessibilityLabel("Conversion progress")
        stageLabel.font = .monospacedDigitSystemFont(ofSize: 13, weight: .regular)
        remainingLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        remainingLabel.textColor = .secondaryLabelColor
        for label in [stageLabel, remainingLabel] { label.lineBreakMode = .byTruncatingTail; allowShrinking(label) }

        table.addTableColumn(NSTableColumn(identifier: NSUserInterfaceItemIdentifier("film")))
        table.headerView = nil
        table.rowHeight = 44
        table.dataSource = self
        table.delegate = self
        table.allowsMultipleSelection = true
        table.setAccessibilityLabel("Films")
        table.menu = NSMenu()
        table.menu?.addItem(withTitle: "Remove From List", action: #selector(removeSelected(_:)), keyEquivalent: "").target = self
        list.documentView = table
        list.hasVerticalScroller = true
        list.autohidesScrollers = true
        list.borderType = .bezelBorder
        list.setContentHuggingPriority(.init(1), for: .vertical)
        list.heightAnchor.constraint(greaterThanOrEqualToConstant: 96).isActive = true
        render()
    }

    override func keyDown(with event: NSEvent) {
        // Delete or forward delete.
        if films.count > 1, [51, 117].contains(event.keyCode) { removeSelected(nil) } else { super.keyDown(with: event) }
    }

    /// Builds the window for the state the films are in. Called when that changes, not for progress.
    func render(focus: Bool = false) {
        guard isViewLoaded else { return }
        let window = view.window
        let focused = (window?.firstResponder as? NSView).flatMap { $0.isDescendant(of: column) ? $0 : nil }
        for view in column.arrangedSubviews { column.removeArrangedSubview(view); view.removeFromSuperview() }
        var mainButton: NSButton?

        if films.isEmpty {
            mainButton = renderEmpty()
        } else if films.count == 1 {
            mainButton = render(films[0])
        } else {
            mainButton = renderList()
        }
        window?.recalculateKeyViewLoop()
        // The keyboard stays where it was, or goes on to the main button if that is gone.
        if focused != nil || (focus && NSApp.isFullKeyboardAccessEnabled) {
            window?.makeFirstResponder(focused?.window === window && focused != nil ? focused : mainButton)
        }
    }

    private func renderEmpty() -> NSButton {
        let symbol = NSImageView(image: NSImage(systemSymbolName: "film", accessibilityDescription: nil) ?? NSImage())
        symbol.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 40, weight: .light)
        symbol.contentTintColor = .secondaryLabelColor
        symbol.setAccessibilityElement(false)
        let title = label("Drop MKV films here", size: 17, weight: .semibold)
        let text = label("You get an MP4 of each film. The MKV stays as it is.")
        let button = button("Choose Films…", #selector(chooseFilms), isDefault: true)
        let promise = label("Everything happens on this Mac. Nothing is uploaded.", size: 11, color: .secondaryLabelColor)
        let stack = NSStackView(views: [symbol, title, text, button, promise])
        var warning: NSView?
        if let message {
            let row = remarkRow(Remark(kind: .warning, text: message), font: .systemFont(ofSize: 13), wraps: false)
            stack.insertArrangedSubview(row, at: 3)
            warning = row
        }
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 8
        stack.setCustomSpacing(14, after: symbol)
        stack.setCustomSpacing(18, after: text)
        if let warning { stack.setCustomSpacing(18, after: warning) }
        stack.setCustomSpacing(18, after: button)
        let above = spacer(), below = spacer()
        for view in [above, stack, below] { column.addArrangedSubview(view) }
        stack.widthAnchor.constraint(equalTo: column.widthAnchor).isActive = true
        above.heightAnchor.constraint(equalTo: below.heightAnchor).isActive = true
        return button
    }

    // MARK: One film

    private func render(_ film: Film) -> NSButton? {
        let name = label(film.name, size: 15, weight: .semibold)
        name.lineBreakMode = .byTruncatingMiddle
        name.toolTip = film.url.path
        allowShrinking(name)
        let change = button("Change…", #selector(chooseFilms))
        change.setAccessibilityLabel("Change film")
        // Afterwards there is a button below for another film.
        change.isHidden = isConverting || (film.isDone && !film.canTryAgain)
        addRow([name, spacer(), change])
        let size = label(FilmText.size(of: film.url, duration: film.media?.duration ?? 0), color: .secondaryLabelColor)
        column.addArrangedSubview(size)
        column.setCustomSpacing(20, after: size)

        var mainButton: NSButton?
        switch film.phase {
        case .checking:
            add(Remark(kind: .plain, text: "Checking this film…"))
            column.addArrangedSubview(spacer())
            mainButton = addButtons([button("Convert to MP4", #selector(startConversion), isDefault: true, isEnabled: false)])
        case .ready:
            let plan = film.media.map { ConversionPlan($0, mode: mode, readsPictures: readsPictures) }
            addPlan(for: film)
            addOptions(showsPictures: film.media?.subtitles.contains(where: \.isPGS) == true)
            addSaveRow(for: film)
            column.addArrangedSubview(spacer())
            mainButton = addButtons([button("Convert to MP4", #selector(startConversion), isDefault: true, isEnabled: plan?.problem == nil)])
        case .waiting, .converting:
            addPlan(for: film)
            column.addArrangedSubview(spacer())
            mainButton = addProgress()
        case .finished(let summary, let notes):
            addHeadline(notes.isEmpty ? .good : .warning, FilmText.ready(notes))
            let folder = FileManager.default.displayName(atPath: summary.output.deletingLastPathComponent().path)
            column.addArrangedSubview(wrapped("Saved as “\(summary.output.lastPathComponent)” in “\(folder)”. Your MKV was not changed."))
            for note in notes { column.addArrangedSubview(wrapped(note)) }
            column.addArrangedSubview(spacer())
            var buttons = [button("Convert Another…", #selector(chooseFilms)), button("Show in Finder", #selector(revealOutput), isDefault: true)]
            if summary.damage?.details.isEmpty == false { buttons.insert(button("Show Details…", #selector(showDetails)), at: 0) }
            mainButton = addButtons(buttons)
        case .failed(let problem):
            addHeadline(.bad, "This film was not converted")
            let text = wrapped(problem.text)
            column.addArrangedSubview(text)
            // Trying again the same way would often fail the same way.
            if problem.remedy == .tryAgain, let media = film.media {
                column.setCustomSpacing(20, after: text)
                addOptions(showsPictures: media.subtitles.contains(where: \.isPGS))
            }
            column.addArrangedSubview(spacer())
            var buttons: [NSButton] = problem.details == nil ? [] : [button("Show Details…", #selector(showDetails))]
            switch problem.remedy {
            case .none: break
            case .chooseAnother: buttons.append(button("Choose Another…", #selector(chooseFilms), isDefault: true))
            case .saveElsewhere: buttons.append(button("Save Somewhere Else…", #selector(chooseOutput), isDefault: true))
            case .skipPictures: buttons.append(button("Convert Without Them", #selector(convertWithoutPictures), isDefault: true))
            case .tryAgain: buttons.append(button("Try Again", #selector(tryAgain), isDefault: true))
            }
            mainButton = addButtons(buttons)
        case .cancelled:
            add(Remark(kind: .plain, text: "Conversion cancelled. The unfinished MP4 was removed."))
            column.addArrangedSubview(spacer())
            mainButton = addButtons([button("Try Again", #selector(tryAgain), isDefault: true)])
        }
        return mainButton
    }

    private func addPlan(for film: Film) {
        guard let media = film.media else { return }
        for remark in FilmText.plan(ConversionPlan(media, mode: mode, readsPictures: readsPictures), for: media) { add(remark) }
        if let message { column.addArrangedSubview(wrapped(message)) }
        if let last = column.arrangedSubviews.last { column.setCustomSpacing(20, after: last) }
    }

    private func addSaveRow(for film: Film) {
        let output = film.output
        let name = label(output.lastPathComponent)
        name.lineBreakMode = .byTruncatingMiddle
        name.toolTip = output.path
        let folder = label("in \(FileManager.default.displayName(atPath: output.deletingLastPathComponent().path))", size: 11, color: .secondaryLabelColor)
        folder.lineBreakMode = .byTruncatingMiddle
        for label in [name, folder] { allowShrinking(label) }
        let texts = NSStackView(views: [name, folder])
        texts.orientation = .vertical
        texts.alignment = .leading
        texts.spacing = 2
        let choose = button("Choose…", #selector(chooseOutput))
        choose.setAccessibilityLabel("Choose where to save")
        addRow([rowTitle("Save as"), texts, spacer(), choose], alignment: .top)
    }

    // MARK: Several films

    private func renderList() -> NSButton? {
        let done = films.filter { $0.summary != nil }.count
        let isOver = !isConverting && films.allSatisfy(\.isDone)
        if isOver {
            let notes = films.contains { if case .finished(_, let notes) = $0.phase { return !notes.isEmpty } else { return true } }
            addHeadline(notes ? .warning : .good, FilmText.ready(done, of: films.count))
        } else {
            column.addArrangedSubview(label("\(films.count) films", size: 15, weight: .semibold))
        }

        column.addArrangedSubview(list)
        list.widthAnchor.constraint(equalTo: column.widthAnchor).isActive = true
        table.reloadData()
        column.setCustomSpacing(14, after: list)

        if let message { column.addArrangedSubview(wrapped(message)) }
        if isConverting { return addProgress() }
        let open = films.filter { canConvert($0) }.count
        let show = done > 0 ? [button("Show in Finder", #selector(revealOutput))] : []
        if isOver, !films.contains(where: \.isOpen) {
            var buttons = [button("Convert Others…", #selector(chooseFilms))] + show
            if films.contains(where: \.canTryAgain) { buttons.append(button("Try Again", #selector(tryAgain))) }
            buttons.last?.keyEquivalent = "\r"
            return addButtons(buttons)
        }
        addOptions(showsPictures: true)
        let places = wrapped(savePlaces, color: .secondaryLabelColor)
        places.font = .systemFont(ofSize: 11)
        addRow([places, spacer(), button("Choose Folder…", #selector(chooseFolder))])
        let title = open == 1 ? "Convert 1 Film" : "Convert \(open) Films"
        let convert = button(open == 0 ? "Convert" : title, #selector(startConversion), isDefault: true)
        convert.isEnabled = open > 0 && !films.contains(where: \.isChecking)
        return addButtons([button("Add Films…", #selector(chooseFilms))] + show + [convert])
    }

    private var savePlaces: String {
        let open = films.filter { !$0.isDone || $0.isOpen }
        let elsewhere = open.compactMap(\.chosenOutput)
        if let folder, elsewhere.count == open.count, elsewhere.allSatisfy({ $0.deletingLastPathComponent() == folder }) {
            return "Each MP4 is saved in “\(FileManager.default.displayName(atPath: folder.path))”."
        }
        switch elsewhere.count {
        case 0: return "Each MP4 is saved next to its original."
        case 1:
            let folder = FileManager.default.displayName(atPath: elsewhere[0].deletingLastPathComponent().path)
            return "Each MP4 is saved next to its original, except “\(elsewhere[0].lastPathComponent)”, which goes in “\(folder)”."
        default: return "Each MP4 is saved next to its original, except \(elsewhere.count) for which you chose another place."
        }
    }

    private func canConvert(_ film: Film) -> Bool {
        guard film.isOpen, let media = film.media else { return false }
        return ConversionPlan(media, mode: mode, readsPictures: readsPictures).problem == nil
    }

    private func status(of film: Film) -> Remark {
        switch film.phase {
        case .checking: return Remark(kind: .plain, text: "Checking…")
        case .ready:
            guard let media = film.media else { return Remark(kind: .plain, text: "") }
            let remarks = FilmText.plan(ConversionPlan(media, mode: mode, readsPictures: readsPictures), for: media)
            return remarks.first { $0.kind == .bad } ?? remarks.first { $0.kind == .warning } ?? remarks[0]
        case .waiting: return Remark(kind: .plain, text: "Waiting")
        case .converting: return Remark(kind: .plain, text: stageText)
        case .finished(let summary, let notes):
            return notes.first.map { Remark(kind: .warning, text: "Finished, with a note: \($0)") }
                ?? Remark(kind: .good, text: "Finished: \(summary.output.lastPathComponent)")
        case .failed(let problem): return Remark(kind: .bad, text: "Not converted: \(problem.text)")
        case .cancelled: return Remark(kind: .plain, text: "Cancelled")
        }
    }

    // MARK: Parts of the window

    private func addOptions(showsPictures: Bool) {
        modePopup.selectItem(withTag: mode.rawValue)
        modeHint.stringValue = Self.modes.first { $0.0 == mode }?.2 ?? ""
        picturesCheckbox.state = readsPictures ? .on : .off
        let choices = NSStackView(views: showsPictures ? [modePopup, modeHint, picturesCheckbox] : [modePopup, modeHint])
        choices.orientation = .vertical
        choices.alignment = .leading
        choices.spacing = 4
        choices.setCustomSpacing(8, after: modeHint)
        let row = addRow([rowTitle("Result"), choices, spacer()], alignment: .top)
        column.setCustomSpacing(14, after: row)
    }

    private func addProgress() -> NSButton {
        column.addArrangedSubview(bar)
        bar.widthAnchor.constraint(equalTo: column.widthAnchor).isActive = true
        column.addArrangedSubview(stageLabel)
        column.addArrangedSubview(remainingLabel)
        stageLabel.widthAnchor.constraint(equalTo: column.widthAnchor).isActive = true
        column.setCustomSpacing(2, after: stageLabel)
        column.setCustomSpacing(14, after: remainingLabel)
        let cancel = button("Cancel", #selector(cancelConversion))
        cancel.keyEquivalent = "\u{1b}"
        cancel.isEnabled = cancellation?.isCancelled == false
        addRow([notifyCheckbox, spacer(), cancel])
        return cancel
    }

    private func addHeadline(_ kind: Remark.Kind, _ text: String) {
        let row = remarkRow(Remark(kind: kind, text: text), font: .systemFont(ofSize: 15, weight: .semibold))
        column.addArrangedSubview(row)
        row.widthAnchor.constraint(equalTo: column.widthAnchor).isActive = true
    }

    private func add(_ remark: Remark) {
        let row = remarkRow(remark, font: .systemFont(ofSize: 13))
        column.addArrangedSubview(row)
        row.widthAnchor.constraint(equalTo: column.widthAnchor).isActive = true
    }

    private func remarkRow(_ remark: Remark, font: NSFont, wraps: Bool = true) -> NSStackView {
        let text = wraps ? NSTextField(wrappingLabelWithString: remark.text) : NSTextField(labelWithString: remark.text)
        text.font = font
        text.isSelectable = false
        if !wraps { text.lineBreakMode = .byTruncatingTail }
        allowShrinking(text)
        let row = NSStackView(views: [text])
        row.spacing = 6
        row.alignment = .firstBaseline
        let symbol: (String, NSColor, String)?
        switch remark.kind {
        case .good: symbol = ("checkmark.circle.fill", .systemGreen, "")
        case .warning: symbol = ("exclamationmark.triangle.fill", .systemOrange, "Note: ")
        case .bad: symbol = ("xmark.octagon.fill", .systemRed, "Problem: ")
        case .absent: symbol = ("minus.circle", .secondaryLabelColor, "")
        case .plain: symbol = nil
        }
        if let (name, color, spoken) = symbol, let image = NSImage(systemSymbolName: name, accessibilityDescription: nil) {
            let view = NSImageView(image: image)
            view.contentTintColor = color
            view.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: font.pointSize, weight: .regular)
            view.setAccessibilityElement(false)
            view.setContentHuggingPriority(.required, for: .horizontal)
            view.setContentCompressionResistancePriority(.required, for: .horizontal)
            row.insertArrangedSubview(view, at: 0)
            text.setAccessibilityLabel(spoken + remark.text)
        }
        return row
    }

    @discardableResult
    private func addRow(_ views: [NSView], alignment: NSLayoutConstraint.Attribute = .centerY) -> NSStackView {
        let row = NSStackView(views: views)
        row.alignment = alignment == .top ? .firstBaseline : alignment
        row.spacing = 10
        column.addArrangedSubview(row)
        row.widthAnchor.constraint(equalTo: column.widthAnchor).isActive = true
        return row
    }

    /// The last one is the main one. Returns it.
    private func addButtons(_ buttons: [NSButton]) -> NSButton? {
        addRow([spacer()] + buttons)
        return buttons.last
    }

    private func label(_ text: String, size: CGFloat = 13, weight: NSFont.Weight = .regular, color: NSColor = .labelColor) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        label.font = .systemFont(ofSize: size, weight: weight)
        label.textColor = color
        return label
    }

    private func wrapped(_ text: String, color: NSColor = .labelColor) -> NSTextField {
        let label = NSTextField(wrappingLabelWithString: text)
        label.textColor = color
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return label
    }

    private func rowTitle(_ text: String) -> NSTextField {
        let title = label(text)
        title.widthAnchor.constraint(equalToConstant: 56).isActive = true
        return title
    }

    private func button(_ title: String, _ action: Selector, isDefault: Bool = false, isEnabled: Bool = true) -> NSButton {
        let button = NSButton(title: title, target: self, action: action)
        if isDefault { button.keyEquivalent = "\r" }
        button.isEnabled = isEnabled
        button.setContentCompressionResistancePriority(.required, for: .horizontal)
        return button
    }

    private func spacer() -> NSView {
        let view = NSView()
        view.setContentHuggingPriority(.init(1), for: .horizontal)
        view.setContentHuggingPriority(.init(1), for: .vertical)
        view.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        return view
    }

    private func allowShrinking(_ label: NSTextField) {
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    }

    // MARK: Choosing films

    @objc func chooseFilms() {
        let panel = NSOpenPanel()
        panel.message = "Choose MKV films"
        panel.prompt = "Choose"
        if let mkv = UTType(filenameExtension: "mkv") { panel.allowedContentTypes = [mkv] }
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        guard panel.runModal() == .OK else { return }
        // "Change…" for a single film means another one, not one more.
        if films.count == 1, !isConverting { remove(films) }
        add(panel.urls)
    }

    func add(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        _ = view // makes sure the controls exist
        let chosen = urls.filter(FileDropView.isFilm)
        let skipped = urls.count - chosen.count
        if chosen.isEmpty {
            message = "Only MKV films can be converted."
        } else {
            message = skipped == 0 ? nil : "\(skipped == 1 ? "1 file was" : "\(skipped) files were") skipped, because only MKV films can be converted."
            // Films that are finished make room for new ones.
            if !isConverting { remove(films.filter { $0.isDone && !$0.canTryAgain }) }
        }
        for url in chosen where !films.contains(where: { $0.url.standardizedFileURL == url.standardizedFileURL && !$0.isDone }) {
            let film = Film(url)
            if let folder { film.save(in: folder) }
            films.append(film)
            if isConverting { film.phase = .waiting } else { check(film) }
        }
        if let message { announce(message, .medium) }
        render()
    }

    private func remove(_ removed: [Film]) {
        for film in removed { film.check.cancel() }
        films.removeAll { film in removed.contains { $0 === film } }
        if films.isEmpty { folder = nil }
    }

    @objc private func removeSelected(_ sender: Any?) {
        var rows = table.selectedRowIndexes
        if sender is NSMenuItem, table.clickedRow >= 0, !rows.contains(table.clickedRow) { rows = [table.clickedRow] }
        remove(rows.filter { $0 < films.count }.map { films[$0] }.filter { $0 !== current })
        // So that the next Delete or arrow key goes on from here.
        if let first = rows.first, !films.isEmpty { table.selectRowIndexes([min(first, films.count - 1)], byExtendingSelection: false) }
        render()
    }

    /// Looks at the film, so that the window can say what will happen to it.
    private func check(_ film: Film) {
        checks.async {
            let result = Result { try MediaInfo.probe(film.url, using: Tool.bundled("ffprobe"), cancellation: film.check) }
            // Finds out which languages macOS can read before the window needs it.
            if let media = try? result.get() { _ = ConversionPlan(media, mode: .automatic, readsPictures: true) }
            DispatchQueue.main.async {
                guard case .checking = film.phase, self.films.contains(where: { $0 === film }) else { return }
                switch result {
                case .success(let media):
                    film.media = media
                    film.phase = .ready
                case .failure(let error):
                    film.phase = .failed(FilmText.problem(error))
                }
                self.render()
                if !self.films.contains(where: \.isChecking) { self.announceReady() }
            }
        }
    }

    private func announceReady() {
        if films.count == 1, case .failed(let problem) = films[0].phase {
            announce("This film cannot be converted. \(problem.text)", .high)
        } else if films.count == 1, let media = films[0].media {
            announce(FilmText.plan(ConversionPlan(media, mode: mode, readsPictures: readsPictures), for: media).map(\.text).joined(separator: ". "), .medium)
        } else {
            announce(FilmText.ready(films.filter(canConvert).count, of: films.count) + " to convert", .medium)
        }
    }

    @objc private func modeChanged() {
        mode = ConversionMode(rawValue: modePopup.selectedTag()) ?? .automatic
        render()
    }

    @objc private func picturesChanged() {
        readsPictures = picturesCheckbox.state == .on
        render()
    }

    @objc func chooseOutput() {
        guard films.count == 1, !isConverting, let film = films.first, film.media != nil else { return }
        let panel = NSSavePanel()
        panel.message = "Save MP4 as"
        panel.allowedContentTypes = [.mpeg4Movie]
        panel.canCreateDirectories = true
        panel.directoryURL = film.output.deletingLastPathComponent()
        panel.nameFieldStringValue = film.output.lastPathComponent
        guard panel.runModal() == .OK, let selected = panel.url else { return }
        let output = selected.pathExtension.lowercased() == "mp4" ? selected : selected.appendingPathExtension("mp4")
        film.chosenOutput = output
        // The dialog asks before replacing a file, but only about the name it returned.
        film.replaceable = output == selected ? FileIdentity(selected) : nil
        film.phase = .ready
        render()
    }

    /// For a list. Films that could not be saved where they were meant to go can be converted again.
    @objc private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.message = "Choose a folder for the MP4 files"
        panel.prompt = "Choose"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let selected = panel.url, !isConverting else { return }
        folder = selected.standardizedFileURL
        for film in films where film.summary == nil {
            film.save(in: selected.standardizedFileURL)
            if film.isOpen { film.phase = .ready }
        }
        render()
    }

    // MARK: Converting

    @objc func startConversion() {
        guard !isConverting else { return }
        for film in films where canConvert(film) { film.phase = .waiting }
        message = nil
        convertNext()
    }

    @objc private func tryAgain() {
        for film in films where film.canTryAgain {
            film.phase = film.media == nil ? .checking : .ready
            if film.isChecking { check(film) }
        }
        // Nothing starts if a film has to be looked at, or the choice above has to change first.
        if films.contains(where: canConvert), !films.contains(where: \.isChecking) { startConversion() } else { render() }
    }

    @objc private func convertWithoutPictures() {
        readsPictures = false
        tryAgain()
    }

    private func convertNext() {
        guard let film = films.first(where: \.isWaiting) else { return allFinished() }
        let tools: (Tool, Tool)
        do {
            tools = (try Tool.bundled("ffmpeg"), try Tool.bundled("ffprobe"))
        } catch {
            film.phase = .failed(FilmText.problem(error))
            return convertNext()
        }

        let wanted = film.output
        let request = ConversionRequest(
            input: film.url,
            output: film.replaceable != nil ? wanted : Converter.suggestedOutput(for: wanted),
            replaceable: film.replaceable, mode: mode, readImageSubtitles: readsPictures
        )
        let cancellation = CancellationState()
        self.cancellation = cancellation
        let isFirst = current == nil
        if isFirst { conversionStart = Date() }
        current = film
        film.phase = .converting
        show(.inspecting)
        render(focus: isFirst)

        // Keeps the Mac awake: a long film would otherwise stop halfway.
        if activity == nil {
            activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleSystemSleepDisabled], reason: "Converting a video")
        }
        var converter = Converter(ffmpeg: tools.0, ffprobe: tools.1, cancellation: cancellation)
        converter.onMedia = { media in DispatchQueue.main.async { film.media = media; self.setReadingShare(for: media) } }
        converter.onStage = { stage in DispatchQueue.main.async { self.show(stage) } }
        converter.onProgress = { progress in DispatchQueue.main.async { self.show(progress: progress) } }
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Result { try converter.run(request) }
            DispatchQueue.main.async { self.finish(film, result, readsPictures: request.readImageSubtitles) }
        }
    }

    private func finish(_ film: Film, _ result: Result<ConversionSummary, Error>, readsPictures: Bool) {
        let wasCancelled = cancellation?.isCancelled == true
        cancellation = nil
        switch result {
        case .success(let summary):
            film.phase = .finished(summary, notes: FilmText.notes(about: summary, readsPictures: readsPictures))
            // Another conversion of it gets a free name again.
            film.replaceable = nil
        case .failure where wasCancelled: film.phase = film.media == nil ? .checking : .cancelled
        case .failure(let error): film.phase = .failed(FilmText.problem(error))
        }
        if wasCancelled {
            for film in films where film.isWaiting { film.phase = film.media == nil ? .checking : .cancelled }
        }
        convertNext()
    }

    private func allFinished() {
        current = nil
        if let stopQuestion { view.window?.endSheet(stopQuestion.window) }
        if let activity { ProcessInfo.processInfo.endActivity(activity) }
        activity = nil
        dock.show(nil)
        render(focus: true)
        for film in films where film.isChecking { check(film) }

        let ready = films.filter { $0.summary != nil }.count
        if let stopped = onStopped {
            onStopped = nil
            announce("Conversion cancelled", .medium)
            stopped()
        } else if films.count == 1, case .failed(let problem) = films[0].phase {
            tell("This film was not converted", films[0].name, spoken: problem.text)
        } else if films.count == 1, case .finished(_, let notes) = films[0].phase {
            tell(FilmText.ready(notes), films[0].name, spoken: notes.isEmpty ? nil : notes.joined(separator: " "))
        } else if films.count > 1 {
            let withNotes = films.filter { if case .finished(_, let notes) = $0.phase { return !notes.isEmpty } else { return false } }.count
            let text = withNotes == 0 ? "" : "\(withNotes) with notes"
            tell(FilmText.ready(ready, of: films.count), text, spoken: text.isEmpty ? nil : text)
        }
    }

    // MARK: Progress

    private func setReadingShare(for media: MediaInfo) {
        let plan = ConversionPlan(media, mode: mode, readsPictures: readsPictures)
        if plan.textSubtitles.isEmpty, plan.pictureSubtitles.isEmpty { readingShare = 0 } else if !plan.copiesVideo { readingShare = 0.1 } else {
            readingShare = plan.pictureSubtitles.isEmpty ? 0.4 : 0.7
        }
    }

    private func show(_ stage: ConversionStage) {
        guard cancellation?.isCancelled == false else { return }
        isReading = false
        var isBusy = true
        switch stage {
        case .inspecting: self.stage = "Checking the film"; readingShare = 0; dock.show(0)
        case .readingSubtitles: self.stage = "Reading subtitles"; isReading = true; isBusy = false
        case .converting(let text): self.stage = text; isBusy = false
        case .finishing: self.stage = "Finishing the MP4"
        }
        stageStart = Date()
        shownRemaining = .distantPast
        remainingLabel.stringValue = " "
        setStage(self.stage + "…")
        bar.setAccessibilityValueDescription(self.stage)
        bar.isIndeterminate = isBusy || current?.media?.duration == 0
        if bar.isIndeterminate { bar.startAnimation(nil) } else { bar.stopAnimation(nil); bar.doubleValue = isReading ? 0 : readingShare }
    }

    private func show(progress: Double) {
        guard isConverting, cancellation?.isCancelled == false, !bar.isIndeterminate else { return }
        let value = isReading ? progress * readingShare : readingShare + progress * (1 - readingShare)
        bar.doubleValue = value
        dock.show(value)
        setStage("\(stage), \(NumberFormatter.localizedString(from: NSNumber(value: value), number: .percent))")

        bar.setAccessibilityValueDescription("\(Int(value * 100)) percent. \(remainingLabel.stringValue)")

        // How long reading takes says little about how long converting will take.
        let elapsed = Date().timeIntervalSince(stageStart)
        guard !isReading, elapsed > 5, progress > 0.03, Date().timeIntervalSince(shownRemaining) >= 2 else { return }
        shownRemaining = Date()
        let remaining = FilmText.remaining(elapsed * (1 - progress) / progress)
        remainingLabel.stringValue = remaining.map { films.count > 1 ? $0 + " for this film" : $0 } ?? " "
    }

    private func setStage(_ text: String) {
        stageText = text
        let position = films.count > 1 ? films.firstIndex { $0 === current }.map { "Film \($0 + 1) of \(films.count): " } ?? "" : ""
        stageLabel.stringValue = films.count > 1 ? position + text.prefix(1).lowercased() + text.dropFirst() : text
        if films.count > 1, let row = films.firstIndex(where: { $0 === current }) {
            (table.view(atColumn: 0, row: row, makeIfNecessary: false) as? FilmRow)?.status.stringValue = text
        }
    }

    // MARK: Cancelling

    @objc func cancelConversion() {
        guard isConverting, stopQuestion == nil, let window = view.window else { return }
        // A slip should not cost more than a minute.
        guard Date().timeIntervalSince(conversionStart) > 60 else { return stopConversion {} }
        let alert = NSAlert()
        alert.messageText = "Stop converting?"
        alert.informativeText = "The unfinished MP4 will be removed." + (films.count > 1 ? " Finished films are kept." : "")
        alert.addButton(withTitle: "Keep Converting").keyEquivalent = "\u{1b}"
        alert.addButton(withTitle: "Stop")
        stopQuestion = alert
        alert.beginSheetModal(for: window) { response in
            self.stopQuestion = nil
            if response == .alertSecondButtonReturn { self.stopConversion {} }
        }
    }

    /// Stops the running conversion and calls back once its unfinished files are gone.
    func stopConversion(then done: @escaping () -> Void) {
        guard let cancellation else { return done() }
        onStopped = done
        cancellation.cancel()
        render()
        setStage("Cancelling…")
        remainingLabel.stringValue = " "
    }

    // MARK: Afterwards

    @objc func revealOutput() {
        let outputs = films.compactMap(\.summary?.output)
        if !outputs.isEmpty { NSWorkspace.shared.activateFileViewerSelecting(outputs) }
    }

    @objc private func showDetails(_ sender: NSView) {
        let row = table.row(for: sender)
        guard let film = films.count == 1 ? films.first : (row >= 0 && row < films.count ? films[row] : nil) else { return }
        let text: String
        switch film.phase {
        case .finished(let summary, let notes): text = (notes + [summary.damage?.details ?? ""]).joined(separator: "\n\n")
        case .failed(let problem): text = "\(problem.text)\n\n\(problem.details ?? "")"
        default: return
        }
        let details = DiagnosticWindowController(title: film.name, message: text.trimmingCharacters(in: .whitespacesAndNewlines), parentWindow: view.window)
        detailWindows.removeAll { $0.window?.isVisible != true }
        detailWindows.append(details)
        details.showWindow(nil)
    }

    private func announce(_ text: String, _ priority: NSAccessibilityPriorityLevel) {
        NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested, userInfo: [.announcement: text, .priority: priority.rawValue])
    }

    /// Tells the person who has gone on to something else.
    private func tell(_ title: String, _ text: String, spoken: String?) {
        announce([title, spoken].compactMap { $0 }.joined(separator: ". "), spoken == nil ? .medium : .high)
        guard !NSApp.isActive else { return }
        NSApp.requestUserAttention(.informationalRequest)
        guard UserDefaults.standard.bool(forKey: "Notify") else { return }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = text
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
    }

    @objc private func notifyChanged() {
        let isOn = notifyCheckbox.state == .on
        UserDefaults.standard.set(isOn, forKey: "Notify")
        guard isOn else { return }
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { isAllowed, error in
            guard !isAllowed else { return }
            DispatchQueue.main.async {
                self.notifyCheckbox.state = .off
                UserDefaults.standard.set(false, forKey: "Notify")
                self.remainingLabel.stringValue = error == nil
                    ? "Notifications are off for this app. You can turn them on in System Settings." : "Notifications do not work for this app on this Mac."
                self.shownRemaining = Date().addingTimeInterval(8)
            }
        }
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        switch item.action {
        case #selector(chooseOutput): return films.count == 1 && !isConverting && films[0].media != nil && !films[0].isDone
        case #selector(startConversion): return !isConverting && films.contains(where: canConvert) && !films.contains(where: \.isChecking)
        case #selector(cancelConversion): return cancellation?.isCancelled == false
        case #selector(revealOutput): return films.contains { $0.summary != nil }
        case #selector(removeSelected(_:)): return table.clickedRow >= 0 || !table.selectedRowIndexes.isEmpty
        default: return true
        }
    }
}

// MARK: The list

/// A film in the list: its name, and below it what happens or happened to it.
private final class FilmRow: NSTableCellView {
    var status = NSTextField(labelWithString: "")
}

extension ConverterViewController: NSTableViewDataSource, NSTableViewDelegate {
    func numberOfRows(in tableView: NSTableView) -> Int { films.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let film = films[row]
        let name = label(film.name)
        name.lineBreakMode = .byTruncatingMiddle
        name.toolTip = film.url.path
        allowShrinking(name)
        let remark = status(of: film)
        let line = remarkRow(remark, font: .systemFont(ofSize: 11), wraps: false)
        let cell = FilmRow()
        cell.status = line.arrangedSubviews.last as! NSTextField
        // The text of the running film changes all the time.
        if film !== current { cell.status.toolTip = remark.text }
        if remark.kind == .plain { cell.status.textColor = .secondaryLabelColor }
        let texts = NSStackView(views: [name, line])
        texts.orientation = .vertical
        texts.alignment = .leading
        texts.spacing = 2
        let content = NSStackView(views: [texts, spacer()])
        if hasDetails(film) {
            let details = button("Details…", #selector(showDetails(_:)))
            details.controlSize = .small
            details.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
            details.setAccessibilityLabel("Details for \(film.name)")
            content.addArrangedSubview(details)
        }
        content.translatesAutoresizingMaskIntoConstraints = false
        cell.addSubview(content)
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 4),
            content.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -4),
            content.centerYAnchor.constraint(equalTo: cell.centerYAnchor)
        ])
        return cell
    }

    private func hasDetails(_ film: Film) -> Bool {
        switch film.phase {
        case .finished(_, let notes): return !notes.isEmpty
        case .failed: return true
        default: return false
        }
    }
}
