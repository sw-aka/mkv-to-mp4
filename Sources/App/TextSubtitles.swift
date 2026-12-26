import Foundation

/// Gets subtitles ready for MP4, which can only show one at a time.
enum TextSubtitles {
    struct Cue: Equatable {
        var start: Int
        var end: Int
        var text: String
    }

    /// Copies the PGS tracks and the text tracks out of the video, in one pass because films are large. FFmpeg gives up at
    /// the first damaged picture. That must not cost the film and the other tracks, so it then starts again without that track.
    static func extract(
        _ streams: [SubtitleStream], from input: @autoclosure () -> URL, using ffmpeg: Tool, duration: Double, folder: @autoclosure () -> URL,
        pictureLimit: Int = TextSubtitles.maximumPictureSize, textLimit: Int = TextSubtitles.maximumSize, progress: @escaping (Double) -> Void, cancellation: CancellationState
    ) throws -> (files: [Int: URL], tooLarge: Set<Int>, errors: String) {
        var streams = streams
        var errors: [String] = []
        var shown = 0.0
        while !streams.isEmpty {
            // "repeat": every complaint in full, so that harmless ones can be told apart.
            var arguments = ["-hide_banner", "-nostdin", "-y", "-loglevel", "repeat+error", "-progress", "pipe:1", "-nostats"]
            // FFmpeg would refuse text that is not UTF-8. `decode` reads it.
            arguments += ["-sub_charenc_mode", "ignore"] + streams.flatMap(\.inputOptions) + MediaInfo.inputOptions(format: "matroska") + ["-i", MediaInfo.argument(for: input())]
            let folder = folder()
            // A small file can hold many tracks that unpack to a thousand times their size and would fill the disk.
            let limit = min(pictureLimit, maximumPicturesSize / max(1, streams.filter(\.isPGS).count))
            var files: [Int: URL] = [:]
            for stream in streams {
                let format = stream.isPGS ? "sup" : "srt"
                let file = folder.appendingPathComponent("track-\(stream.index).\(format)")
                files[stream.index] = file
                // Text that looks the same inside an SRT is copied. FFmpeg would drop everything after an empty line in it.
                // "-copyinkf": otherwise FFmpeg drops lines at the start that are not marked as a place to start from.
                arguments += ["-map", "0:\(stream.index)", "-c:s", stream.isPGS || stream.isPlainText ? "copy" : "subrip", "-copyinkf"]
                // A film that was cut can have lines from before its start. FFmpeg would move the whole track until the first one fits.
                // Text can have times before zero. Pictures cannot, and all from before the start go there; the last one stays.
                arguments += ["-avoid_negative_ts", "disabled"] + (stream.isPGS ? ["-bsf:s", "setts=ts='max(TS,0)'"] : [])
                // FFmpeg stops writing this file, and only this one, once it has that size.
                arguments += ["-fs", String(stream.isPGS ? limit : textLimit), "-f", format, MediaInfo.argument(for: file)]
            }
            let result = try ffmpeg.run(arguments, cancellation: cancellation) { line in
                // The bar does not go back when FFmpeg starts again.
                if let value = Converter.progress(in: line, duration: duration), value > shown {
                    shown = value
                    progress(value)
                }
            }
            guard !cancellation.isCancelled else { throw ConverterError.cancelled }
            // If the disk stopped answering, FFmpeg can also report success, and no track is to blame.
            guard !Converter.couldNotRead(result.errors) else { throw Converter.failure(result.errors) }
            // FFmpeg leaves out lines it cannot read and still reports success.
            if !result.errors.isEmpty { errors.append(result.errors) }
            if result.status == 0 {
                var tooLarge: Set<Int> = []
                for stream in streams {
                    // The end is missing, so the track is left out.
                    if let size = try? files[stream.index]?.resourceValues(forKeys: [.fileSizeKey]).fileSize, size >= (stream.isPGS ? limit : textLimit) {
                        files[stream.index] = nil
                        tooLarge.insert(stream.index)
                    }
                }
                return (files, tooLarge, errors.joined(separator: "\n"))
            }
            guard let damaged = damagedOutput(in: result.errors), streams.indices.contains(damaged) else { throw Converter.failure(result.errors) }
            // The others may need the space.
            if let file = files[streams.remove(at: damaged).index] { try? FileManager.default.removeItem(at: file) }
        }
        return ([:], [], errors.joined(separator: "\n"))
    }

    /// Which output FFmpeg gave up on because of a damaged PGS picture. It counts them in the order of the arguments.
    static func damagedOutput(in errors: String) -> Int? {
        guard
            errors.contains("Not enough data, skipping") || errors.contains("bytes after last segment in frame"),
            let place = errors.range(of: #"(?<=\[out#)[0-9]+(?=/sup )"#, options: .regularExpression)
        else { return nil }
        return Int(errors[place])
    }

    struct Rewritten: Equatable {
        /// Nil if nothing had to be separated, empty if there is no text in it.
        var cues: [Cue]?
        /// True if more lines were shown at once than anyone could read, so that some had to go.
        var leftOutLines = false
        /// True if repeating all lines that overlap took too much space, so that each one ends when the next one starts.
        var endedLinesEarly = false
    }

    /// Longer texts are cut. No person can read them, and a few would fill the memory when repeated.
    static let maximumTextLength = 2000
    static let maximumLines = 8
    /// 6 hours, for films of unknown length. MP4 cannot hold a line that stays longer, and FFmpeg then refuses the whole film.
    static let maximumDuration = 6 * 3_600_000
    /// For one text track. No real one comes near this size.
    static let maximumSize = 64 * 1024 * 1024
    /// For all text tracks of a film together.
    static let maximumTextsSize = 2 * 1024 * 1024 * 1024
    /// For one PGS track. Those of real films are rarely over 200 MB.
    static let maximumPictureSize = 512 * 1024 * 1024
    /// For all PGS tracks of a film together.
    private static let maximumPicturesSize = 8 * 1024 * 1024 * 1024

    /// Rewrites the SRT file with only what MP4 players can show, and with lines that overlap separated. FFmpeg would end
    /// each line when the next one starts.
    static func prepare(
        _ file: URL, of stream: SubtitleStream, duration: Double, realDuration: () throws -> Double = { 0 },
        limit: Int = TextSubtitles.maximumSize, isCancelled: () -> Bool
    ) throws -> Rewritten {
        var cues = try parse(decode(try Data(contentsOf: file), language: stream.language), isCancelled: isCancelled)
        let isStyled = ["ass", "ssa"].contains(stream.codec)
        for index in cues.indices {
            if index % 64 == 0, isCancelled() { throw ConverterError.cancelled }
            cues[index].text = clean(stream.codec == "webvtt" ? withoutEscapes(cues[index].text) : cues[index].text, isStyled: isStyled)
            // An SRT line without a length stays until the next one. ASS uses such lines for things that are not meant to be seen.
            let start = cues[index].start
            if cues[index].end <= start, !isStyled {
                let next = index + 1 < cues.count ? cues[index + 1].start : Int.max
                cues[index].end = start + (next > start ? min(next - start, 5_000) : 5_000)
            }
        }
        // What was over before the film starts, for example because the film was cut
        cues = cues.compactMap { $0.end <= 0 && $0.start < 0 ? nil : Cue(start: max(0, $0.start), end: $0.end, text: $0.text) }
        cues = withoutFlashes(try cut(cues, after: duration, realDuration: realDuration))
        var result = try separate(cues, limit: limit, isCancelled: isCancelled)
        if result.cues == nil { result.cues = cues.filter { $0.end > $0.start && !$0.text.isEmpty } }
        result.cues = result.cues?.map { cue in
            // FFmpeg counts an emoji as one letter and Apple's players as two, so italics after it would start one letter early.
            guard let emoji = cue.text.unicodeScalars.firstIndex(where: { $0.value > 0xFFFF }), cue.text[emoji...].contains("<") else { return cue }
            return Cue(start: cue.start, end: cue.end, text: withoutTags(cue.text))
        }
        if let cues = result.cues { try Data(srt(cues).utf8).write(to: file, options: .atomic) }
        return result
    }

    /// Without what goes on after the film, which would make the MP4 longer than the film. In seconds; 0 if it is not known.
    static func cut(_ cues: [Cue], after duration: Double) -> [Cue] {
        guard duration > 0, duration < 1_000_000 else { return cues }
        let end = Int((duration * 1000).rounded(.up))
        // With so many lines after the end, it is rather the length that is wrong. Some programs keep an old one when they change a film.
        guard cues.reduce(0, { $0 + ($1.start < end ? 0 : 1) }) <= 20 else { return cues }
        return cues.filter { $0.start < end }.map { Cue(start: $0.start, end: min($0.end, end), text: $0.text) }
    }

    /// The film can go on after the length it states, for example if two parts were joined. Finding out means reading all of it,
    /// so `realDuration` is only asked if a line would be left out or shortened.
    static func cut(_ cues: [Cue], after duration: Double, realDuration: () throws -> Double) rethrows -> [Cue] {
        guard duration > 0, cues.contains(where: { !$0.text.isEmpty && Double($0.end) > duration * 1000 }) else { return cut(cues, after: duration) }
        return cut(cues, after: max(duration, try realDuration()))
    }

    /// Ends a line that goes on for a moment after the next one starts. The two are not meant to be seen together, and joining
    /// them would make the text jump for one or two pictures.
    static func withoutFlashes(_ cues: [Cue]) -> [Cue] {
        var ordered = cues.enumerated().sorted { ($0.element.start, $0.offset) < ($1.element.start, $1.offset) }.map(\.element)
        for (index, next) in ordered.enumerated().dropFirst() {
            let line = ordered[index - 1], overlap = line.end - next.start
            // Short animated words can be meant to overlap.
            if next.start > line.start, (1...100).contains(overlap), overlap * 4 <= min(line.end - line.start, next.end - next.start) {
                ordered[index - 1].end = next.start
            }
        }
        return ordered
    }

    /// The text in an MKV should be UTF-8, but some hold an old encoding, such as Windows-1251 for Russian.
    static func decode(_ data: Data, language: String?) -> String {
        if let text = String(data: data, encoding: .utf8) { return text }
        // UTF-8 that is damaged in places still has more letters than holes. In an old encoding, few letters pass for UTF-8.
        let text = String(decoding: data, as: UTF8.self)
        var letters = 0, holes = 0
        for letter in text.unicodeScalars where letter.value > 0x7F {
            if letter == "\u{FFFD}" { holes += 1 } else { letters += 1 }
        }
        if holes <= letters { return text }
        let lines = data.split(separator: 0x0A, omittingEmptySubsequences: false)
        let foreign = lines.filter { String(data: $0, encoding: .utf8) == nil }
        var options: [StringEncodingDetectionOptionsKey: Any] = [.allowLossyKey: false]
        // An MKV that does not name the language counts as English, so that says nothing.
        if let language, language != "eng" { options[.likelyLanguageKey] = Locale.canonicalLanguageIdentifier(from: language) }
        let sample = Data(foreign.prefix(1_000).map { $0.prefix(1_000) }.joined(separator: [0x0A]))
        let guess = NSString.stringEncoding(for: sample, encodingOptions: options, convertedString: nil, usedLossyConversion: nil)
        let encoding = guess == 0 ? String.Encoding.windowsCP1252 : String.Encoding(rawValue: guess)
        return lines.map { String(data: $0, encoding: encoding) ?? String(decoding: $0, as: UTF8.self) }.joined(separator: "\n")
    }

    /// Only the words, with bold, italics and underlines. MP4 has room for fonts, sizes and colours, but not for the outline
    /// that makes black letters readable. In styled subtitles (ASS), anything in braces is a code or a translator's note.
    static func clean(_ text: String, isStyled: Bool) -> String {
        var text = text
        func replace(_ pattern: String, with replacement: String) {
            text = text.replacingOccurrences(of: pattern, with: replacement, options: .regularExpression)
        }
        // Some programs end a text with a zero. FFmpeg reads no further either.
        if let end = text.unicodeScalars.firstIndex(of: "\0") { text = String(text[..<end]) }
        if text.contains("<") {
            replace(#"(?i)<\s*+/?+\s*+br\s*+/?+\s*+>"#, with: "\n")
            // Machine translation and careless programs leave "</ i>", "<i >" and "<i/>", and some add a style.
            let names = "[bius]|font|span|div|p|em|strong|strike|del|small|big|sub|sup|center|h[1-6]|tt|nobr|body|html|a"
            replace("(?i)<\\s*/\\s*(\(names))\\s*>", with: "</$1>")
            replace("(?i)<(\(names))\\s+>", with: "<$1>")
            replace("(?i)<(\(names))\\s*/\\s*>", with: "")
            replace(#"(?i)<([bius])\s[^<>=]*=[^<>]*>"#, with: "<$1>")
            // WebVTT also names the speaker, `<v Anna>`, and says when each word is sung, `<00:00:01.000>`. Its tags have small letters.
            replace(#"(?i:</?font([\s.][^<>]*)?>)|</?[cv]([\s.][^<>]*)?>|<[biu]\.[^<>]*>|<[0-9:]+\.[0-9]{3}>"#, with: "")
            // The other tags of WebVTT, and those of web pages, which can have "name=value" in them. Anything else is text, like "<Next week>" or
            // "<Ruby sighs>".
            if !isStyled {
                replace(#"</?lang([\s.][^<>]*)?>|</?(ruby|rt|rp)(\.[^<>]*)?>|(?i:</?(span|div)(\.[^<>]*)?>|</?(p|em|strong|s|strike|del|small|big|sub|sup|center|h[1-6]|tt|nobr|body|html)>|<[a-z][a-z0-9]*\s+[a-z][a-z0-9:_-]*\s*=[^<>]*>|<a href[^<>]*>|</a>)"#, with: "")
            }
        }
        if text.contains("{") { text = withoutBraces(text, onlyCodes: !isStyled) }
        // A space where the line must not break. In other subtitles it can be part of a name, as in "C:\home".
        if isStyled { text = text.replacingOccurrences(of: "\\h", with: " ") }
        if text.contains("&") { text = withoutReferences(text) }
        // FFmpeg would start a new line in the middle of "C:\news" or "C:\News".
        if text.contains(":\\") { replace(#"(?<=\b[A-Za-z]:\S{0,100})\\(?=[nN])"#, with: "\\\\\u{2060}") }
        text = withProtectedTags(text)
        guard !withoutTags(text).isEmpty else { return "" }
        return text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.joined(separator: "\n")
    }

    /// For text without any codes in it: an invisible character keeps FFmpeg from taking a part of it for one.
    static func literal(_ text: String) -> String {
        text.replacingOccurrences(of: #"<(?=[/A-Za-z0-9_])|\{(?=\\|[A-Za-z]:)|\\(?=[nN])"#, with: "$0\u{2060}", options: .regularExpression)
    }

    /// FFmpeg would take "<Next week>" for a tag and leave it out. An invisible character prevents that.
    private static func withProtectedTags(_ text: String) -> String {
        guard text.contains("<") else { return text }
        let tag = #"(?i)(?<!<)<(?!/?([bius]|br ?/?)>)(?=/?[a-z0-9_/]+( [^<>]*)?>)"#
        return text.replacingOccurrences(of: tag, with: "<\u{2060}", options: .regularExpression)
    }

    /// FFmpeg hands over WebVTT with braces and firm spaces written as codes. It has taken out the tags, so what looks like
    /// one is text.
    private static func withoutEscapes(_ text: String) -> String {
        // A brace that FFmpeg wrote into the film as a code itself comes as two.
        withProtectedTags(text.replacingOccurrences(of: "\\\u{2060}\\{{}\\{{}}", with: "{").replacingOccurrences(of: "\\{{}", with: "{").replacingOccurrences(of: "\\h", with: " "))
    }

    private static let reference = try! NSRegularExpression(pattern: "&(?:#([0-9]{1,7})|#[xX]([0-9A-Fa-f]{1,6})|([A-Za-z]{2,6}[0-9]{0,2}));")

    /// Letters that are written as in a web page: "&amp;", "&eacute;" or "&#8217;".
    private static func withoutReferences(_ text: String) -> String {
        let source = text as NSString
        var result = "", position = 0
        for match in reference.matches(in: text, range: NSRange(location: 0, length: source.length)) {
            func part(_ number: Int) -> String? {
                match.range(at: number).location == NSNotFound ? nil : source.substring(with: match.range(at: number))
            }
            let number = part(1).flatMap { UInt32($0) } ?? part(2).flatMap { UInt32($0, radix: 16) } ?? part(3).flatMap { letters[$0] }
            guard let number, number >= 32, let letter = Unicode.Scalar(number) else { continue }
            result += source.substring(with: NSRange(location: position, length: match.range.location - position)) + String(Character(letter))
            position = match.range.location + match.range.length
        }
        return result + source.substring(from: position)
    }

    /// The names of the letters from 160 to 255 in a web page, in order, and of a few others.
    private static let letters: [String: UInt32] = {
        let names = """
            nbsp iexcl cent pound curren yen brvbar sect uml copy ordf laquo not shy reg macr deg plusmn sup2 sup3 acute micro para middot
            cedil sup1 ordm raquo frac14 frac12 frac34 iquest Agrave Aacute Acirc Atilde Auml Aring AElig Ccedil Egrave Eacute Ecirc Euml
            Igrave Iacute Icirc Iuml ETH Ntilde Ograve Oacute Ocirc Otilde Ouml times Oslash Ugrave Uacute Ucirc Uuml Yacute THORN szlig
            agrave aacute acirc atilde auml aring aelig ccedil egrave eacute ecirc euml igrave iacute icirc iuml eth ntilde ograve oacute
            ocirc otilde ouml divide oslash ugrave uacute ucirc uuml yacute thorn yuml
            """.split(whereSeparator: \.isWhitespace).enumerated().map { (String($1), UInt32($0) + 160) }
        let others: [String: UInt32] = [
            "nbsp": 32, "amp": 38, "lt": 60, "gt": 62, "quot": 34, "apos": 39, "lrm": 0x200E, "rlm": 0x200F, "zwnj": 0x200C, "zwj": 0x200D,
            "ndash": 0x2013, "mdash": 0x2014, "lsquo": 0x2018, "rsquo": 0x2019, "sbquo": 0x201A, "ldquo": 0x201C, "rdquo": 0x201D, "bdquo": 0x201E,
            "bull": 0x2022, "hellip": 0x2026, "euro": 0x20AC, "trade": 0x2122, "OElig": 0x152, "oelig": 0x153, "Scaron": 0x160, "scaron": 0x161
        ]
        return Dictionary(uniqueKeysWithValues: names).merging(others) { $1 }
    }()

    /// Without what is in braces, or only without codes such as `{\an8}`. A search with a pattern would look through the whole
    /// rest again for every brace that is never closed. In styled subtitles, `\{` and `\}` are braces to be shown.
    private static func withoutBraces(_ text: String, onlyCodes: Bool) -> String {
        var result = String.UnicodeScalarView()
        var rest = text.unicodeScalars[...]
        while let open = rest.firstIndex(of: "{") {
            let inside = rest[rest.index(after: open)...]
            if onlyCodes, inside.first != "\\" {
                result += rest[...open]
                rest = inside
                continue
            }
            if !onlyCodes, let escape = rest[..<open].last, escape == "\\" {
                result += rest[..<open].dropLast()
                result.append("{")
                // FFmpeg would take "{S: Shop}" for a code.
                if inside.first == "\\" || inside.dropFirst().first == ":" { result.append("\u{2060}") }
                rest = inside
                continue
            }
            guard let close = inside.firstIndex(of: "}") else { break }
            result += rest[..<open]
            rest = inside[inside.index(after: close)...]
        }
        let words = String(result + rest)
        return onlyCodes ? words : words.replacingOccurrences(of: "\\}", with: "}")
    }

    /// Cuts the time at every start and end, and joins the lines shown in each piece.
    static func separate(_ cues: [Cue], limit: Int = TextSubtitles.maximumSize, isCancelled: () -> Bool = { false }) throws -> Rewritten {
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
                guard size < limit else { return oneAfterAnother(ordered.map(\.cue)) }
                result.append(Cue(start: time, end: end, text: text))
            }
            time = end
        }
        return Rewritten(cues: result, leftOutLines: leftOutLines)
    }

    /// Ends each line when the next one starts, so that none has to be repeated. The lines must be in order.
    private static func oneAfterAnother(_ cues: [Cue]) -> Rewritten {
        var result: [Cue] = []
        var lines = 0
        var leftOutLines = false
        for cue in cues {
            if let last = result.last, last.start == cue.start {
                lines += 1
                if lines > maximumLines { leftOutLines = true; continue }
                result[result.count - 1] = Cue(start: cue.start, end: max(last.end, cue.end), text: last.text + "\n" + cue.text)
            } else {
                if let last = result.last { result[result.count - 1].end = min(last.end, cue.start) }
                result.append(cue)
                lines = 1
            }
        }
        return Rewritten(cues: result, leftOutLines: leftOutLines, endedLinesEarly: true)
    }

    /// Without `<i>` and the like, and `{\an8}`. `clean` leaves no other tags, so anything else is text, like "<It's raining>".
    static func withoutTags(_ text: String) -> String {
        guard text.contains(where: { $0 == "<" || $0 == "{" }) else { return text.trimmingCharacters(in: .whitespacesAndNewlines) }
        return text.replacingOccurrences(of: #"(?i)</?([bius]|br ?/?)>|\{\\[^{}]*\}"#, with: "", options: .regularExpression)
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
                // Not counted in letters: a single one can carry a million accents.
                text += (text.isEmpty ? "" : "\n") + String(line.unicodeScalars.prefix(maximumTextLength))
                if text.unicodeScalars.count >= maximumTextLength { break }
            }
            cues[cues.count - 1].text = String(text.unicodeScalars.prefix(maximumTextLength))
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
