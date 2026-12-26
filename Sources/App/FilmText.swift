import CoreMedia
import Foundation
import VideoToolbox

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
    /// The same place can work as well, once something there has been deleted.
    var canMakeSpace = false
}

/// All sentences about a film in one place.
enum FilmText {
    // MARK: Adding films

    static let searching = "Looking for films…"

    /// What was not added, and why. Nil if there is nothing to say.
    static func leftOut(_ search: FilmSearch) -> String? {
        var sentences: [String] = []
        if search.others > 0 {
            sentences.append(search.films.isEmpty
                ? "Only MKV films can be converted."
                : "\(search.others == 1 ? "1 file was" : "\(search.others) files were") skipped, because only MKV films can be converted.")
        }
        // Only the names were compared, so this does not say that the MP4 was made from the film.
        if let film = search.withMP4.first {
            sentences.append(search.withMP4.count == 1
                ? "“\(film.nameInFinder)” was left out, because it has an MP4 already. Add the film itself to convert it anyway."
                : "\(search.withMP4.count) films were left out, because they have an MP4 already. Add the films themselves to convert them anyway.")
        }
        if let folder = search.empty.first {
            sentences.append(search.empty.count == 1
                ? "“\(folder)” has no MKV films directly in it. Folders inside it are not searched."
                : "\(search.empty.count) folders have no MKV films directly in them. Folders inside them are not searched.")
        }
        if let folder = search.unreadable.first {
            sentences.append(search.unreadable.count == 1
                ? "“\(folder)” cannot be opened. Check that its disk is connected and that you may read it."
                : "\(search.unreadable.count) folders cannot be opened. Check that their disks are connected and that you may read them.")
        }
        return sentences.isEmpty ? nil : sentences.joined(separator: " ")
    }

    // MARK: Before converting

    /// Apple's players show AV1 only with hardware for it, which Macs have since the M3 chip.
    static let macShowsAV1 = VTIsHardwareDecodeSupported(kCMVideoCodecType_AV1)

    static func plan(_ plan: ConversionPlan, for media: MediaInfo, picturesFailed: Bool = false, showsAV1: Bool = FilmText.macShowsAV1) -> [Remark] {
        if let problem = plan.problem { return [Remark(kind: .bad, text: self.problem(problem).text)] }
        var remarks: [Remark] = []

        if !plan.copiesVideo {
            let reason = plan.mode == .automatic ? ", because many players cannot show this format" : ""
            let colours = media.video.hdr != nil ? " HDR becomes standard colours." : ""
            remarks.append(Remark(kind: .good, text: "Picture: converted\(reason).\(colours) Takes longer, with a small loss of quality."))
        } else if media.video.isPureDolbyVision {
            remarks.append(Remark(kind: .warning, text: "Picture: copied, but its colours are only right on devices with Dolby Vision"))
        } else if media.video.hasSecondLayer {
            remarks.append(Remark(kind: .good, text: "Picture: copied, but without its Dolby Vision, which Macs, iPhones and Apple TV cannot show in this form."
                + (media.video.hdr != nil ? " HDR stays." : "")))
        } else if media.video.codec == "av1" {
            remarks.append(Remark(kind: .warning, text: showsAV1
                ? "Picture: copied, but many devices from before 2024 cannot play it. “Play almost anywhere” is safer."
                : "Picture: copied, but this Mac probably cannot show it in QuickTime Player. “Play almost anywhere” is safer."))
        } else if ConversionPlan.playsWidely(media.video) {
            remarks.append(Remark(kind: .good, text: "Picture: copied, no quality lost"))
        } else {
            remarks.append(Remark(kind: .warning, text: "Picture: copied, but older devices may not play it. “Play almost anywhere” is safer."))
        }

        let converted = plan.copiesAudio.filter { !$0 }.count
        if media.audio.isEmpty {
            remarks.append(Remark(kind: .absent, text: "Sound: none in this film"))
        } else if converted == 0 {
            let quiet = media.audio.contains { !ConversionPlan.copies($0) }
            remarks.append(quiet
                ? Remark(kind: .warning, text: "Sound: copied, but may be silent in QuickTime and on iPhone")
                : Remark(kind: .good, text: "Sound: copied, no quality lost"))
        } else if converted == media.audio.count {
            remarks.append(Remark(kind: .good, text: "Sound: \(tracks(converted)) converted, with a small loss of quality"))
        } else {
            remarks.append(Remark(kind: .good, text: "Sound: \(converted) of \(tracks(media.audio.count)) converted, with a small loss of quality"))
        }

        let included = plan.textSubtitles.count + plan.pictureSubtitles.count
        if media.subtitles.isEmpty {
            remarks.append(Remark(kind: .absent, text: "Subtitles: none in this film"))
        } else if included == media.subtitles.count {
            let read = plan.pictureSubtitles.count
            remarks.append(Remark(kind: .good, text: "Subtitles: \(tracks(included)) included" + (read == 0 ? "" : ", \(read) read from pictures, which can cause mistakes")))
        } else {
            let known = Set((plan.textSubtitles + plan.pictureSubtitles).map(\.index))
            let leftOut = media.subtitles.filter { !known.contains($0.index) }
            let reasons = Set(leftOut.map { reason(for: $0, isOnly: leftOut.count == 1, picturesFailed: picturesFailed) })
            remarks.append(Remark(kind: .warning, text: "Subtitles: \(included) included, \(leftOut.count) left out"
                + (reasons.count == 1 ? ", because \(reasons.first!)" : "")))
        }
        return remarks
    }

    /// Why subtitles are left out, as far as that is known before converting.
    private static func reason(for subtitle: SubtitleStream, isOnly: Bool, picturesFailed: Bool) -> String {
        if !subtitle.isPGS { return "MP4 cannot hold \(isOnly ? "it" : "them")" }
        guard ConversionPlan.canRead(subtitle) else { return "macOS cannot read the language" }
        return picturesFailed ? "reading \(isOnly ? "it" : "them") failed" : "“\(pictureOption)” is off"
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
        // A link has a size of its own, a few bytes.
        if let bytes = try? url.resolvingSymlinksInPath().resourceValues(forKeys: [.fileSizeKey]).fileSize {
            parts.append(ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file))
        }
        return parts.joined(separator: " • ")
    }

    /// macOS first downloads a film that is only in the cloud, such as iCloud Drive, which can take an hour.
    static func checking(_ film: URL, inList: Bool = false) -> String {
        var info = stat()
        let isInCloud = stat(film.path, &info) == 0 && info.st_flags & UInt32(SF_DATALESS) != 0
        if inList { return isInCloud ? "Waiting for the cloud…" : "Checking…" }
        return isInCloud ? "Downloading this film from the cloud…" : "Checking this film…"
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

    /// All remarks as one text to be read aloud. Some of them end with a full stop already.
    static func spoken(_ remarks: [Remark]) -> String {
        remarks.map { $0.text.hasSuffix(".") ? $0.text : $0.text + "." }.joined(separator: " ")
    }

    static func ready(_ count: Int, of total: Int) -> String {
        count == total ? "\(total) films are ready" : "\(count) of \(total) films \(count == 1 ? "is" : "are") ready"
    }

    static func notes(about summary: ConversionSummary, readsPictures: Bool, picturesFailed: Bool = false) -> [String] {
        var notes: [String] = []
        if let damage = summary.damage {
            notes.append("\(damage.text) Watch the MP4 before you delete the original.")
        }
        let unread = summary.skippedSubtitles.filter(\.isPGS).count
        let shapes = summary.skippedSubtitles.filter { $0.isText && !summary.tooLargeSubtitles.contains($0.index) }.count
        let texts = summary.skippedSubtitles.filter(\.isText).count
        let impossible = summary.skippedSubtitles.count - unread - texts
        if shapes > 0 {
            notes.append("\(subtitles(shapes)) left out, because there is no text in \(shapes == 1 ? "it" : "them").")
        }
        if impossible > 0 {
            notes.append("\(subtitles(impossible)) left out, because MP4 cannot hold \(impossible == 1 ? "it" : "them").")
        }
        let foreign = summary.skippedSubtitles.filter { $0.isPGS && !ConversionPlan.canRead($0) && !summary.tooLargeSubtitles.contains($0.index) }.count
        if foreign > 0 {
            notes.append("\(subtitles(foreign)) left out, because macOS cannot read the language.")
        }
        let tooLarge = summary.skippedSubtitles.filter { summary.tooLargeSubtitles.contains($0.index) }.count
        if tooLarge > 0 {
            notes.append("\(subtitles(tooLarge)) left out, because \(tooLarge == 1 ? "it is" : "they are") too large for this app.")
        }
        let rest = unread - foreign - (tooLarge - (texts - shapes))
        if rest > 0, readsPictures {
            let reason = summary.damage == nil ? "or cannot read the language" : "or \(rest == 1 ? "it is" : "they are") damaged"
            notes.append("\(subtitles(rest)) left out, because macOS found no text in \(rest == 1 ? "it" : "them") \(reason).")
        } else if rest > 0, picturesFailed {
            notes.append("\(subtitles(rest)) left out, because reading picture subtitles failed.")
        } else if rest > 0 {
            notes.append("\(subtitles(rest)) left out. To include \(rest == 1 ? "it" : "them"), add the film again and turn on “\(pictureOption)”.")
        }
        if summary.leftOutLines {
            notes.append("The subtitles show more than \(TextSubtitles.maximumLines) lines at once in places. The MP4 has the newest ones there.")
        }
        if summary.crowdedSubtitleCount > 0 {
            let count = summary.crowdedSubtitleCount
            notes.append("\(count == 1 ? "1 subtitle track has" : "\(count) subtitle tracks have") too many lines that overlap. In the MP4, each of \(count == 1 ? "its" : "their") lines ends when the next one starts.")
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

    /// What went wrong, and what to do in a list. A single film has a button for that instead.
    static func inList(_ problem: Problem, picturesFailed: Bool = false) -> String {
        guard problem.remedy == .skipPictures else { return problem.text + (picturesFailed ? " \(withoutPictures)" : "") }
        return problem.text + (picturesFailed ? " The next try leaves them out." : " To convert the film without them, turn off “\(pictureOption)”.")
    }

    static func notConverted(_ problem: Problem, picturesFailed: Bool = false) -> String { "Not converted: \(inList(problem, picturesFailed: picturesFailed))" }

    static let withoutPictures = "Its picture subtitles will be left out, because reading them failed."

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
            return Problem(text: "This film cannot be read. Check that its disk is connected and that you may read it.", details: details)
        case .noVideo:
            return Problem(text: "This file has no picture in it.", remedy: .chooseAnother)
        case .tooLarge(let width, let height):
            return Problem(text: "The picture is larger than 8K, which this app does not support.", details: "\(width) × \(height)", remedy: .chooseAnother)
        case .dolbyVisionOnly:
            return Problem(text: "This film only has Dolby Vision colours, which would come out wrong. Choose “Keep the quality”, which copies them.")
        case .cannotCopy(let codecs):
            return Problem(text: "MP4 cannot hold this film unchanged. Choose “Keep the quality”.", details: codecs.joined(separator: ", "))
        case .tooManySubtitles(let count):
            return Problem(
                text: "This film has more than \(ConversionPlan.maximumSubtitles) subtitle tracks, which this app does not support.",
                details: "\(count) subtitle tracks", remedy: .chooseAnother
            )
        case .notEnoughSpace(let needed, let available):
            let format = { (bytes: Int64) in ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) }
            return Problem(text: "The MP4 needs about \(format(needed)), but its disk has only \(format(available)) free. Make space or save it on another disk.", remedy: .saveElsewhere, canMakeSpace: true)
        case .diskFull(let details):
            return Problem(text: "The disk filled up. The unfinished MP4 was removed. Make space or save the MP4 on another disk.", details: details, remedy: .saveElsewhere, canMakeSpace: true)
        case .diskLost(let details):
            return Problem(text: "The disk for the MP4 stopped answering. Check that it is connected, then try again.", details: details)
        case .fileTooLarge(let details):
            return Problem(text: "This disk cannot hold files over 4 GB.", details: details, remedy: .saveElsewhere)
        case .cannotWrite(let folder, let details):
            let name = FileManager.default.displayName(atPath: folder)
            // What macOS says if the person did not allow access. About an ordinary read-only folder it says "Permission denied".
            let hint = details == String(cString: strerror(EPERM))
                ? " If you did not allow this app to use it, change that in the Privacy & Security settings of your Mac, under Files & Folders." : ""
            return Problem(text: "The MP4 cannot be saved in “\(name)”.\(hint)", details: "\(folder)\n\(details)", remedy: .saveElsewhere)
        case .ocrFailed(let details):
            return Problem(text: "The picture subtitles could not be read.", details: details, remedy: .skipPictures)
        case .damaged(let details):
            return Problem(text: "The picture in this file is damaged and could not be converted.", details: details, remedy: .chooseAnother)
        case .missingSubtitles(let details):
            return Problem(text: "Some subtitles were missing from the MP4, so it was not kept.", details: details)
        case .unknownFormat(let codec):
            return Problem(text: "This app cannot convert the format of this film\(codec.map { " (\($0))" } ?? "").", details: codec, remedy: .chooseAnother)
        case .conversionFailed(let details):
            return Problem(text: "Something went wrong while converting. Your original is unchanged.", details: details.isEmpty ? nil : details)
        case .cancelled:
            return Problem(text: "Conversion cancelled. The unfinished MP4 was removed.")
        }
    }
}
