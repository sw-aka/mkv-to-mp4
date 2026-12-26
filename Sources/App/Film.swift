import Foundation

/// One film in the window.
final class Film {
    enum Phase {
        case checking
        case ready
        case waiting
        case converting
        case finished(ConversionSummary, notes: [String])
        case failed(Problem)
        case cancelled
    }

    let url: URL
    var phase = Phase.checking
    var media: MediaInfo?
    /// Where the MP4 goes. Nil: beside the original, under the next free name.
    var chosenOutput: URL?
    /// The file at `chosenOutput`, if the person agreed in the save dialog to replace it.
    var replaceable: FileIdentity?
    /// Its picture subtitles could not be read, and the person went on without them.
    var picturesFailed = false
    /// Stops the look at the film when it is removed from the window.
    let check = CancellationState()

    init(_ url: URL) { self.url = url }

    var name: String { url.nameInFinder }
    var output: URL { chosenOutput ?? Converter.suggestedOutput(for: url) }

    func save(in folder: URL) {
        chosenOutput = folder.appendingPathComponent(url.deletingPathExtension().lastPathComponent + ".mp4")
        // Nobody was asked about a file that is there already; the MP4 gets a free name.
        replaceable = nil
    }

    /// It has not been converted, but could be.
    var isOpen: Bool {
        switch phase {
        case .ready: return true
        default: return media != nil && canTryAgain
        }
    }
    /// It was stopped, or failed for a reason that can go away.
    var canTryAgain: Bool {
        switch phase {
        case .cancelled: return true
        case .failed(let problem): return ![.none, .chooseAnother].contains(problem.remedy)
        default: return false
        }
    }
    var isDone: Bool {
        switch phase {
        case .finished, .failed, .cancelled: return true
        default: return false
        }
    }
    var isWaiting: Bool { if case .waiting = phase { return true } else { return false } }
    var isChecking: Bool { if case .checking = phase { return true } else { return false } }
    var summary: ConversionSummary? { if case .finished(let summary, _) = phase { return summary } else { return nil } }
}
