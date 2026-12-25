import Foundation

/// A sentence with a mark in front of it.
struct Remark: Equatable {
    enum Kind { case good, warning, bad, absent, plain }
    let kind: Kind
    let text: String
}

/// What went wrong, in words for someone who does not know what a codec is.
struct Problem {
    enum Remedy { case none, chooseAnother, saveElsewhere, skipPictures, tryAgain }
    let text: String
    var details: String?
    var remedy = Remedy.tryAgain
}

/// All sentences about a film in one place.
enum FilmText {
    // MARK: Before converting

    static func plan(_ plan: ConversionPlan, for media: MediaInfo) -> [Remark] {
        if let problem = plan.problem { return [Remark(kind: .bad, text: self.problem(problem).text)] }
        var remarks: [Remark] = []

        if !plan.copiesVideo {
            remarks.append(Remark(kind: .good, text: plan.mode == .automatic
                ? "Picture: converted, because many players cannot show this format. Takes longer, with a small loss of quality."
                : "Picture: converted. Takes longer, with a small loss of quality."))
        } else if ConversionPlan.playsWidely(media.video) {
            remarks.append(Remark(kind: .good, text: "Picture: copied, no quality lost"))
        } else {
            remarks.append(Remark(kind: .warning, text: "Picture: copied, but older devices may not play it. Play almost anywhere is safer."))
        }

        let converted = plan.copiesAudio.filter { !$0 }.count
        if media.audio.isEmpty {
            remarks.append(Remark(kind: .absent, text: "Sound: none in this film"))
        } else if converted == 0 {
            let quiet = media.audio.contains { !ConversionPlan.copyableAudio.contains($0.codec) }
            remarks.append(quiet
                ? Remark(kind: .warning, text: "Sound: copied, but may be silent in QuickTime and on iPhone")
                : Remark(kind: .good, text: "Sound: copied, no quality lost"))
        } else if converted == media.audio.count {
            remarks.append(Remark(kind: .good, text: "Sound: \(tracks(converted)) converted"))
        } else {
            remarks.append(Remark(kind: .good, text: "Sound: \(converted) of \(tracks(media.audio.count)) converted"))
        }

        let included = plan.textSubtitles.count + plan.pictureSubtitles.count
        if media.subtitles.isEmpty {
            remarks.append(Remark(kind: .absent, text: "Subtitles: none in this film"))
        } else if included == media.subtitles.count {
            let read = plan.pictureSubtitles.count
            remarks.append(Remark(kind: .good, text: "Subtitles: \(tracks(included)) included" + (read == 0 ? "" : ", \(read) read from pictures")))
        } else {
            remarks.append(Remark(kind: .warning, text: "Subtitles: \(included) included, \(media.subtitles.count - included) left out"))
        }
        return remarks
    }

    private static func tracks(_ count: Int) -> String { count == 1 ? "1 track" : "\(count) tracks" }

    static func size(of url: URL, duration: Double) -> String {
        var parts: [String] = []
        if duration >= 1 {
            let formatter = DateComponentsFormatter()
            formatter.allowedUnits = duration >= 60 ? [.hour, .minute] : [.second]
            formatter.unitsStyle = .short
            if let text = formatter.string(from: duration) { parts.append(text) }
        }
        if let bytes = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize {
            parts.append(ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file))
        }
        return parts.joined(separator: " • ")
    }

    // MARK: While converting

    static func remaining(_ seconds: Double) -> String? {
        guard seconds.isFinite, seconds < 360_000 else { return nil }
        if seconds < 10 { return "A few seconds remaining" }
        let formatter = DateComponentsFormatter()
        formatter.allowedUnits = seconds >= 90 ? [.hour, .minute] : [.second]
        formatter.unitsStyle = .full
        formatter.maximumUnitCount = 2
        // Whole tens of seconds: a number that changes all the time says nothing.
        let rounded = seconds >= 90 ? (seconds / 60).rounded() * 60 : max((seconds / 10).rounded() * 10, 10)
        return formatter.string(from: rounded).map { "About \($0) remaining" }
    }

    // MARK: Afterwards

    static func ready(_ notes: [String]) -> String {
        switch notes.count {
        case 0: return "Your MP4 is ready"
        case 1: return "Your MP4 is ready, with a note"
        default: return "Your MP4 is ready, with notes"
        }
    }

    static func ready(_ count: Int, of total: Int) -> String {
        count == total ? "\(total) films are ready" : "\(count) of \(total) films \(count == 1 ? "is" : "are") ready"
    }

    static func notes(about summary: ConversionSummary, readsPictures: Bool) -> [String] {
        var notes: [String] = []
        if let damage = summary.damage {
            notes.append("\(damage.text) Watch the MP4 before you delete the original.")
        }
        let unread = summary.skippedSubtitles.filter(\.isPGS).count
        let shapes = summary.skippedSubtitles.filter(\.isText).count
        let impossible = summary.skippedSubtitles.count - unread - shapes
        if shapes > 0 {
            notes.append("\(subtitles(shapes)) left out, because \(shapes == 1 ? "it holds" : "they hold") only drawn shapes and no text.")
        }
        if impossible > 0 {
            notes.append("\(subtitles(impossible)) left out, because MP4 cannot hold \(impossible == 1 ? "it" : "them").")
        }
        if unread > 0, readsPictures {
            notes.append("\(subtitles(unread)) left out, because macOS found no text in \(unread == 1 ? "it" : "them") or cannot read the language.")
        } else if unread > 0 {
            notes.append("\(subtitles(unread)) left out. To include \(unread == 1 ? "it" : "them"), turn on “\(pictureOption)” and convert again.")
        }
        if summary.leftOutLines {
            notes.append("The subtitles show more than \(TextSubtitles.maximumLines) lines at once in places. The MP4 has the newest ones there.")
        }
        if summary.usedSimplerReading {
            notes.append("The picture subtitles were read in a simpler way on this Mac. Expect more mistakes in them.")
        }
        return notes
    }

    private static func subtitles(_ count: Int) -> String {
        count == 1 ? "1 subtitle track was" : "\(count) subtitle tracks were"
    }

    static let pictureOption = "Turn picture subtitles into text"

    static func problem(_ error: Error) -> Problem {
        if let error = error as? CocoaError, error.code == .fileWriteOutOfSpace { return problem(ConverterError.diskFull(error.localizedDescription)) }
        guard let error = error as? ConverterError else {
            return Problem(text: "Something went wrong. Your original is unchanged.", details: error.localizedDescription)
        }
        switch error {
        case .toolMissing(let tool):
            return Problem(text: "Part of this app is missing. Download the app again.", details: "Missing: \(tool)", remedy: .none)
        case .probeFailed(let details):
            return Problem(text: "This file is damaged, incomplete or not an MKV film.", details: details, remedy: .chooseAnother)
        case .cannotRead(let details):
            return Problem(text: "This file cannot be opened. Check that its disk is connected and that you may read it.", details: details)
        case .noVideo:
            return Problem(text: "This file has no picture in it.", remedy: .chooseAnother)
        case .tooLarge(let width, let height):
            return Problem(text: "The picture is larger than 8K, which this app does not support.", details: "\(width) × \(height)", remedy: .chooseAnother)
        case .dolbyVisionOnly:
            return Problem(text: "This film only has Dolby Vision colours, which would come out wrong. Choose “Keep the quality”, which copies them.")
        case .cannotCopy(let codecs):
            return Problem(text: "MP4 cannot hold this film unchanged. Choose “Keep the quality”.", details: codecs.joined(separator: ", "))
        case .notEnoughSpace(let needed, let available):
            let format = { (bytes: Int64) in ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) }
            return Problem(text: "The MP4 needs about \(format(needed)). Only \(format(available)) is free.", remedy: .saveElsewhere)
        case .diskFull(let details):
            return Problem(text: "The disk filled up. The unfinished MP4 was removed.", details: details, remedy: .saveElsewhere)
        case .fileTooLarge(let details):
            return Problem(text: "This disk cannot hold files over 4 GB.", details: details, remedy: .saveElsewhere)
        case .cannotWrite(let folder, let details):
            let name = FileManager.default.displayName(atPath: folder)
            return Problem(text: "The MP4 cannot be saved in “\(name)”.", details: "\(folder)\n\(details)", remedy: .saveElsewhere)
        case .ocrFailed(let details):
            return Problem(text: "The picture subtitles could not be read.", details: details, remedy: .skipPictures)
        case .damaged(let details):
            return Problem(text: "The picture in this file is damaged and could not be converted.", details: details, remedy: .chooseAnother)
        case .missingSubtitles(let details):
            return Problem(text: "Some subtitles were missing from the MP4, so it was not kept.", details: details)
        case .conversionFailed(let details):
            return Problem(text: "Something went wrong while converting. Your original is unchanged.", details: details.isEmpty ? nil : details)
        case .cancelled:
            return Problem(text: "Conversion cancelled. The unfinished MP4 was removed.")
        }
    }
}
