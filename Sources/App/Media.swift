import Foundation

struct VideoStream {
    let index: Int
    let codec: String
    let profile: String
    let width: Int
    let height: Int
    let isInterlaced: Bool
    /// Dolby Vision without a normal picture inside: other players show it in the wrong colours.
    let isPureDolbyVision: Bool
}

struct AudioStream {
    let index: Int
    let codec: String
    let channels: Int
    let language: String?
    let title: String?
    let isDefault: Bool
    /// Seconds without sound between the packets. Only known for an MP4.
    let gaps: Double
}

struct SubtitleStream {
    let index: Int
    let codec: String
    let language: String?
    let title: String?
    /// What players need to know, such as "default" and "forced".
    let flags: [String]

    /// Text formats that FFmpeg can turn into MP4 Timed Text.
    var isText: Bool { ["subrip", "ass", "ssa", "webvtt", "mov_text", "text"].contains(codec) }
    var isPGS: Bool { codec == "hdmv_pgs_subtitle" }

    var formatName: String {
        switch codec {
        case "hdmv_pgs_subtitle": return "PGS"
        case "dvd_subtitle": return "VobSub"
        case "dvb_subtitle": return "DVB Subtitle"
        case "xsub": return "XSUB"
        default: return codec
        }
    }
}

struct MediaInfo {
    /// In seconds; 0 when the file does not say.
    let duration: Double
    let video: VideoStream
    let audio: [AudioStream]
    let subtitles: [SubtitleStream]
    /// Which chapters have no name. Empty if it is not certain that FFmpeg will count them the same way.
    let unnamedChapters: [Int]
}

/// The texts in here are what FFmpeg or macOS said. FilmText puts them into words.
enum ConverterError: Error {
    case toolMissing(String)
    case probeFailed(String)
    case ocrFailed(String)
    case cannotRead(String)
    case noVideo
    case tooLarge(Int, Int)
    case dolbyVisionOnly
    case cannotCopy([String])
    case notEnoughSpace(needed: Int64, available: Int64)
    case diskFull(String)
    /// FAT32 cannot hold files over 4 GB.
    case fileTooLarge(String)
    case cannotWrite(String, String)
    case damaged(String)
    case missingSubtitles(String)
    case conversionFailed(String)
    case cancelled
}

extension MediaInfo {
    /// Options that go before every `-i`: read the named local file as the named format and nothing else.
    /// Without them FFmpeg guesses the format from the content, and some formats point to other files.
    static func inputOptions(format: String) -> [String] {
        ["-protocol_whitelist", "file", "-f", format] + (format == "srt" ? [] : ["-max_pixels", String(maximumPixels)])
    }

    /// 8K. A tiny file can claim a far larger picture and make FFmpeg use all memory.
    static let maximumPixels = 8192 * 4320

    /// "file:" stops FFmpeg from reading a file name as an option or as another protocol.
    static func argument(for url: URL) -> String { "file:" + url.path }

    static func probe(
        _ url: URL,
        format: String = "matroska",
        using ffprobe: Tool,
        cancellation: CancellationState
    ) throws -> MediaInfo {
        let descriptor = open(url.path, O_RDONLY | O_NONBLOCK)
        guard descriptor >= 0 else { throw ConverterError.cannotRead(String(cString: strerror(errno))) }
        close(descriptor)
        let result = try ffprobe.run(
            ["-v", "error"] + inputOptions(format: format) + [
                "-show_entries",
                "format=start_time,duration:stream=index,codec_type,codec_name,profile,width,height,field_order,channels,sample_rate,duration,nb_frames"
                    + ":stream_disposition:stream_tags=language,title:stream_side_data=dv_profile,dv_bl_signal_compatibility_id:chapter=end_time:chapter_tags=title",
                "-of", "json",
                "-i", argument(for: url)
            ],
            cancellation: cancellation
        )
        guard !cancellation.isCancelled else { throw ConverterError.cancelled }
        // FFmpeg refuses it first, so the size has to come from its message.
        if let refused = result.errors.range(of: #"Picture size \d+x\d+ exceeds"#, options: .regularExpression) {
            let size = result.errors[refused].split(whereSeparator: { !$0.isNumber }).compactMap { Int($0) }
            if size.count == 2 { throw ConverterError.tooLarge(size[0], size[1]) }
        }
        guard result.status == 0 else { throw ConverterError.probeFailed(String(result.errors.suffix(2_500))) }
        guard
            let object = try? JSONSerialization.jsonObject(with: result.output) as? [String: Any],
            let streams = object["streams"] as? [[String: Any]]
        else { throw ConverterError.probeFailed("The file's description could not be understood.") }

        var video: VideoStream?
        var audio: [AudioStream] = []
        var subtitles: [SubtitleStream] = []
        for stream in streams {
            guard let index = stream["index"] as? Int else { continue }
            let codec = stream["codec_name"] as? String ?? "unknown"
            let tags = stream["tags"] as? [String: Any]
            let title = tag("title", in: tags)
            switch stream["codec_type"] as? String {
            case "video":
                // Cover art is stored as a video stream too.
                let isCover = (stream["disposition"] as? [String: Any])?["attached_pic"] as? Int == 1
                if video == nil, !isCover {
                    video = VideoStream(
                        index: index, codec: codec, profile: stream["profile"] as? String ?? "",
                        width: stream["width"] as? Int ?? 0, height: stream["height"] as? Int ?? 0,
                        isInterlaced: ["tt", "bb", "tb", "bt"].contains(stream["field_order"] as? String ?? ""),
                        isPureDolbyVision: (stream["side_data_list"] as? [[String: Any]] ?? []).contains {
                            let profile = $0["dv_profile"] as? Int
                            return profile == 5 || (profile == 10 && $0["dv_bl_signal_compatibility_id"] as? Int == 0)
                        }
                    )
                }
            case "audio":
                audio.append(AudioStream(
                    index: index, codec: codec, channels: stream["channels"] as? Int ?? 2, language: language(in: tags), title: title,
                    isDefault: (stream["disposition"] as? [String: Any])?["default"] as? Int == 1, gaps: gaps(in: stream, codec: codec)
                ))
            case "subtitle":
                subtitles.append(SubtitleStream(
                    index: index, codec: codec, language: language(in: tags), title: title,
                    flags: ["default", "forced", "original", "comment", "hearing_impaired", "visual_impaired", "captions", "descriptions"]
                        .filter { (stream["disposition"] as? [String: Any])?[$0] as? Int == 1 }
                ))
            default:
                continue
            }
        }
        guard let video else { throw ConverterError.noVideo }
        let pixels = video.width.multipliedReportingOverflow(by: video.height)
        guard !pixels.overflow, pixels.partialValue <= maximumPixels else {
            throw ConverterError.tooLarge(video.width, video.height)
        }

        func seconds(_ key: String) -> Double {
            ((object["format"] as? [String: Any])?[key] as? String).flatMap(Double.init) ?? 0
        }
        // Some recordings count from a later moment than zero, and their duration then includes that.
        let duration = seconds("duration") - max(0, seconds("start_time"))
        // FFmpeg leaves out chapters that end before the film starts, and counts only the others.
        let chapters = object["chapters"] as? [[String: Any]] ?? []
        func endsBeforeStart(_ chapter: [String: Any]) -> Bool {
            guard let end = (chapter["end_time"] as? String).flatMap(Double.init) else { return true }
            return end < seconds("start_time") + 0.01
        }
        return MediaInfo(
            duration: duration.isFinite && duration > 0 ? duration : 0,
            video: video, audio: audio, subtitles: subtitles,
            unnamedChapters: chapters.contains(where: endsBeforeStart) ? [] : chapters.indices.filter { tag("title", in: chapters[$0]["tags"] as? [String: Any]) == nil }
        )
    }

    /// Every packet of these formats holds the same length of sound, so missing ones show in the total.
    private static func gaps(in stream: [String: Any], codec: String) -> Double {
        func number(_ key: String) -> Double { (stream[key] as? String).flatMap(Double.init) ?? 0 }
        let isHighEfficiency = (stream["profile"] as? String ?? "").hasPrefix("HE")
        let samples: Double = ["ac3", "eac3"].contains(codec) ? 1536 : codec == "alac" ? 4096 : codec == "aac" ? (isHighEfficiency ? 2048 : 1024) : 0
        let packets = number("nb_frames"), rate = number("sample_rate"), length = number("duration")
        guard samples > 0, packets > 0, rate > 0, length.isFinite else { return 0 }
        return max(0, length - packets * samples / rate)
    }

    /// MP4 only has room for a three-letter code, but some files say "en" or "en-US".
    private static func language(in tags: [String: Any]?) -> String? {
        guard let code = tag("language", in: tags)?.lowercased().split(whereSeparator: { "-_".contains($0) }).first.map(String.init) else { return nil }
        return longCodes[code] ?? code
    }

    private static let longCodes: [String: String] = {
        let pairs = """
            af afr am amh ar ara az aze be bel bg bul bn ben bs bos ca cat cs ces cy cym da dan de deu el ell en eng eo epo es spa
            et est eu eus fa fas fi fin fr fra ga gle gd gla gl glg gu guj he heb hi hin hr hrv hu hun hy hye id ind is isl it ita
            ja jpn ka kat kk kaz km khm kn kan ko kor la lat lb ltz lo lao lt lit lv lav mk mkd ml mal mn mon mr mar ms msa mt mlt
            my mya nb nob ne nep nl nld nn nno no nor pa pan pl pol pt por ro ron ru rus si sin sk slk sl slv sq sqi sr srp sv swe
            sw swa ta tam te tel th tha tl tgl tr tur uk ukr ur urd uz uzb vi vie xh xho yi yid zh zho zu zul
            """.split(whereSeparator: \.isWhitespace).map(String.init)
        return Dictionary(uniqueKeysWithValues: stride(from: 0, to: pairs.count, by: 2).map { (pairs[$0], pairs[$0 + 1]) })
    }()

    /// A tag from the file, shortened: a hostile file can hold megabytes of title.
    private static func tag(_ name: String, in tags: [String: Any]?) -> String? {
        guard let text = tags?[name] as? String else { return nil }
        let clean = text.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }.prefix(200)
        let result = String(String.UnicodeScalarView(clean)).trimmingCharacters(in: .whitespaces)
        return result.isEmpty ? nil : result
    }
}
