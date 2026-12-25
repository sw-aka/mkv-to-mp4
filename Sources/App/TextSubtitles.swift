import Foundation

/// Gets subtitles ready for MP4, which can only show one at a time.
enum TextSubtitles {
    struct Cue: Equatable {
        var start: Int
        var end: Int
        var text: String
    }

    /// Copies the PGS tracks and the text tracks out of the video, in one pass because films are large.
    static func extract(
        _ streams: [SubtitleStream], from input: URL, using ffmpeg: Tool, duration: Double, folder: URL,
        progress: @escaping (Double) -> Void, cancellation: CancellationState
    ) throws -> (files: [Int: URL], errors: String) {
        guard !streams.isEmpty else { return ([:], "") }
        var arguments = ["-hide_banner", "-nostdin", "-loglevel", "error", "-progress", "pipe:1", "-nostats"]
        arguments += MediaInfo.inputOptions(format: "matroska") + ["-i", MediaInfo.argument(for: input)]
        var files: [Int: URL] = [:]
        for stream in streams {
            let format = stream.isPGS ? "sup" : "srt"
            let file = folder.appendingPathComponent("track-\(stream.index).\(format)")
            files[stream.index] = file
            arguments += ["-map", "0:\(stream.index)", "-c:s", stream.isPGS ? "copy" : "subrip", "-f", format, MediaInfo.argument(for: file)]
        }
        let result = try ffmpeg.run(arguments, cancellation: cancellation) { line in
            if let value = Converter.progress(in: line, duration: duration) { progress(value) }
        }
        guard !cancellation.isCancelled else { throw ConverterError.cancelled }
        guard result.status == 0 else { throw Converter.failure(result.errors) }
        // FFmpeg leaves out lines it cannot read and still reports success.
        return (files, result.errors)
    }

    struct Rewritten: Equatable {
        /// Nil if the track can be used as it is, empty if there is no text in it.
        var cues: [Cue]?
        /// True if more lines were shown at once than anyone could read, so that some had to go.
        var leftOutLines = false
    }

    /// Longer texts are cut. No person can read them, and a few would fill the memory when repeated.
    static let maximumTextLength = 2000
    static let maximumLines = 8
    /// 6 hours. MP4 cannot hold a line that stays longer, and FFmpeg then refuses the whole film.
    static let maximumDuration = 6 * 3_600_000
    private static let maximumSize = 64 * 1024 * 1024

    /// Rewrites the SRT file if lines in it overlap. FFmpeg would end each line when the next one starts.
    static func separateOverlaps(in file: URL, isCancelled: () -> Bool) throws -> Rewritten {
        // No real track comes near this size.
        guard let size = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize, size < maximumSize else { return Rewritten() }
        let cues = try parse(String(decoding: try Data(contentsOf: file), as: UTF8.self), isCancelled: isCancelled)
        let result = try separate(cues, isCancelled: isCancelled)
        if let cues = result.cues { try Data(srt(cues).utf8).write(to: file, options: .atomic) }
        return result
    }

    /// Cuts the time at every start and end, and joins the lines shown in each piece.
    static func separate(_ cues: [Cue], isCancelled: () -> Bool = { false }) throws -> Rewritten {
        struct Line {
            let cue: Cue
            let plain: String
            /// Animated words come as single letters. They must not push out a sentence.
            let isFragment: Bool
        }
        var ordered: [Line] = []
        var hasDrawings = false
        for (index, cue) in cues.enumerated() where cue.end > cue.start && !cue.text.isEmpty {
            if index % 1024 == 0, isCancelled() { throw ConverterError.cancelled }
            let plain = withoutTags(cue.text)
            if isDrawing(plain) { hasDrawings = true } else if !plain.isEmpty { ordered.append(Line(cue: cue, plain: plain, isFragment: plain.count <= 2)) }
        }
        ordered = ordered.enumerated().sorted { ($0.element.cue.start, $0.offset) < ($1.element.cue.start, $1.offset) }.map(\.element)
        var lastEnd = Int.min
        var overlaps = false
        for line in ordered {
            if line.cue.start < lastEnd { overlaps = true }
            lastEnd = max(lastEnd, line.cue.end)
        }
        guard overlaps || hasDrawings || ordered.contains(where: { $0.cue.end - $0.cue.start > maximumDuration }) else { return Rewritten() }
        guard !ordered.isEmpty else { return Rewritten(cues: []) }

        var result: [Cue] = []
        var size = 0
        var leftOutLines = false
        var active: [Line] = []
        var next = 0
        var time = ordered[0].cue.start
        while next < ordered.count || !active.isEmpty {
            if isCancelled() { throw ConverterError.cancelled }
            active.removeAll { $0.cue.end <= time }
            while next < ordered.count, ordered[next].cue.start <= time {
                active.append(ordered[next])
                next += 1
                if active.count > 200 { active.remove(at: active.firstIndex(where: \.isFragment) ?? 0) }
            }
            guard !active.isEmpty else {
                guard next < ordered.count else { break }
                time = ordered[next].cue.start
                continue
            }
            var end = active.map(\.cue.end).min()!
            if next < ordered.count { end = min(end, ordered[next].cue.start) }

            // Whole lines first, and the newest first: a sentence matters more than a sign that has been there for a while.
            // Shadows and outlines are often the same text again.
            var chosen: [Int] = []
            var seen: Set<String> = []
            for wantsFragments in [false, true] {
                for index in active.indices.reversed() where active[index].isFragment == wantsFragments && !seen.contains(active[index].plain) {
                    if chosen.count < maximumLines {
                        chosen.append(index)
                        seen.insert(active[index].plain)
                    } else {
                        if !wantsFragments { leftOutLines = true }
                        break
                    }
                }
            }
            let text = chosen.sorted().map { active[$0].cue.text }.joined(separator: "\n")
            if let last = result.last, last.end == time, last.text == text {
                result[result.count - 1].end = end
            } else {
                size += text.utf8.count + 40
                // The track is used as it is, which cuts lines short where they overlap.
                guard size < maximumSize else { return Rewritten(cues: nil, leftOutLines: true) }
                result.append(Cue(start: time, end: end, text: text))
            }
            time = end
        }
        return Rewritten(cues: result, leftOutLines: leftOutLines)
    }

    /// Without `<i>` and the like, and `{\an8}`.
    static func withoutTags(_ text: String) -> String {
        guard text.contains(where: { $0 == "<" || $0 == "{" }) else { return text.trimmingCharacters(in: .whitespacesAndNewlines) }
        return text.replacingOccurrences(of: #"</?[A-Za-z][^<>]*>|\{\\[^{}]*\}"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Styled subtitles can hold shapes, which FFmpeg writes out as text: "m 0 0 l 100 0 100 100".
    /// A long one has been cut, perhaps just after a minus sign.
    private static func isDrawing(_ plain: String) -> Bool {
        plain.range(of: #"^m\s+-?[0-9.]+\s+-?[0-9.]+(\s+[mnlbspc]|\s+-?[0-9.]+)*(\s+-)?\s*$"#, options: .regularExpression) != nil
    }

    static func parse(_ srt: String, isCancelled: () -> Bool = { false }) throws -> [Cue] {
        var cues: [Cue] = []
        var lines: [Substring] = []
        func finish(droppingNumber: Bool) {
            guard !cues.isEmpty else { return }
            if droppingNumber, let last = lines.last, last.allSatisfy(\.isNumber) { lines.removeLast() }
            // An empty line inside a subtitle would end it.
            var text = ""
            for line in lines where !line.allSatisfy(\.isWhitespace) {
                text += (text.isEmpty ? "" : "\n") + line.prefix(maximumTextLength)
                if text.count >= maximumTextLength { break }
            }
            cues[cues.count - 1].text = String(text.prefix(maximumTextLength))
        }
        for (index, line) in srt.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).enumerated() {
            if index % 1024 == 0, isCancelled() { throw ConverterError.cancelled }
            if let (start, end) = times(in: line) {
                finish(droppingNumber: true)
                cues.append(Cue(start: start, end: end, text: ""))
                lines = []
            } else {
                lines.append(line)
            }
        }
        finish(droppingNumber: false)
        return cues
    }

    static func srt(_ cues: [Cue]) -> String {
        cues.enumerated().map { index, cue in
            "\(index + 1)\n\(timestamp(cue.start)) --> \(timestamp(min(cue.end, cue.start + maximumDuration)))\n\(cue.text)\n\n"
        }.joined()
    }

    private static func times(in line: Substring) -> (Int, Int)? {
        guard line.utf8.count < 100, let arrow = line.range(of: " --> ") else { return nil }
        guard let start = milliseconds(line[..<arrow.lowerBound]), let end = milliseconds(line[arrow.upperBound...]) else { return nil }
        return (start, end)
    }

    /// "01:02:03,456"
    private static func milliseconds(_ text: Substring) -> Int? {
        let parts = text.split(whereSeparator: { $0 == ":" || $0 == "," }).map { $0.count <= 6 ? Int($0) : nil }
        guard parts.count == 4, let h = parts[0], let m = parts[1], let s = parts[2], let ms = parts[3] else { return nil }
        return ((h * 60 + m) * 60 + s) * 1000 + ms
    }

    static func timestamp(_ milliseconds: Int) -> String {
        let seconds = milliseconds / 1000
        return String(format: "%02d:%02d:%02d,%03d", seconds / 3600, seconds / 60 % 60, seconds % 60, milliseconds % 1000)
    }
}
