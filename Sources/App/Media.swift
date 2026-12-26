import Foundation

struct VideoStream {
    let index: Int
    let codec: String
    let profile: String
    let width: Int
    let height: Int
    /// FFmpeg's name for the way the colours are stored, like "yuv420p". Empty if it is not known.
    let pixelFormat: String
    /// Dolby Vision without a normal picture inside: other players show it in the wrong colours.
    let isPureDolbyVision: Bool
    /// Dolby Vision in two layers, as on a Blu-ray. The first one is a complete HDR10 picture.
    let hasSecondLayer: Bool
    /// What players need to know before the first picture is only stored with the pictures, not in the header of the file.
    let hasEmptyHeader: Bool
    /// How many pictures a player must collect before it can show the first one, because they are stored out of order.
    let reordering: Int
    /// When the pictures at the beginning are shown. Only known for HEVC with an empty header.
    var start: PictureStart? = nil
    /// MPEG-4 as in AVI files, or with pictures out of order. Such files often claim the Simple Profile, but are not simple.
    let isFromDivXDays: Bool
    /// FFmpeg's name for the way brightness is stored in a film for HDR screens: PQ, as in HDR10, or HLG, as on television
    /// and in videos from phones. Its colours look pale where a player does not expect them. Nil for all other films.
    let hdr: String?
    /// Stored as red, green and blue, as some screen recorders do.
    let isRGB: Bool
    /// Black and white, with black stored as 16 as on television. FFmpeg takes all grey pictures for those of a computer,
    /// where black is 0, and would make them pale.
    var isGreyForTV = false
    /// Does not say how its colours are mixed. Players then go by the size, and FFmpeg always takes the way of old TVs.
    var isUnlabelledHD = false

    /// The format for all pictures until they are deinterlaced: the film's own, so that nothing has to be converted.
    /// A film that starts in grey can turn to colour. FFmpeg can read some rare formats but not write them; it then chooses.
    var workingFormat: String? {
        if pixelFormat.range(of: "^(gray|ya)[0-9f]", options: .regularExpression) != nil, pixelFormat != "ya8" { return "yuv420p10le" }
        if pixelFormat.hasPrefix("gray") || pixelFormat == "ya8" || pixelFormat.hasPrefix("mono") { return "yuv420p" }
        // The same colours in another order, which `bwdif` does not take. FFmpeg would choose a format that mixes the two moments.
        if ["uyvy422", "yuyv422", "yvyu422"].contains(pixelFormat) { return "yuv422p" }
        let usual = "^(yuvj?a?4[0-4][0-4]p|gbra?p)((9|10|12|14|16)le)?$|^(rgb24|bgr24|[rb]g[br][0a]|[0a][rb]g[br])$"
        return pixelFormat.range(of: usual, options: .regularExpression) != nil ? pixelFormat : nil
    }
}

/// Of the first pictures in a film, in the order of the file.
struct PictureStart {
    /// In seconds since the film starts. Pictures from before the first one can follow it.
    let earliest: Double
    /// The numbers of pictures from before zero, for which FFmpeg gives no time.
    let withoutTime: [Int]
}

struct AudioStream {
    let index: Int
    let codec: String
    let channels: Int
    /// Samples per second; 0 if the file does not say.
    let sampleRate: Int
    let language: String?
    let title: String?
    let isDefault: Bool
    /// Seconds without sound between the packets. Only known for an MP4.
    let gaps: Double
    /// E-AC-3 in packets shorter than usual. An MP4 needs several of them joined, and FFmpeg can start with the wrong one.
    let hasShortPackets: Bool
}

struct SubtitleStream {
    let index: Int
    var codec: String
    let language: String?
    let title: String?
    /// What players need to know, such as "default" and "forced".
    let flags: [String]

    /// Matroska's own name for WebVTT, as MKVToolNix writes it. FFmpeg only knows the one of WebM files.
    static let matroskaWebVTT = "S_TEXT/WEBVTT"

    /// Text formats that FFmpeg can turn into MP4 Timed Text.
    var isText: Bool { ["subrip", "ass", "ssa", "webvtt", Self.matroskaWebVTT, "mov_text", "text"].contains(codec) }
    /// Goes before the `-i` of the film: a format FFmpeg does not know is read like SRT, which looks the same inside an MKV.
    var inputOptions: [String] { codec == Self.matroskaWebVTT ? ["-c:\(index)", "subrip"] : [] }
    /// Text that an MKV and an SRT file hold in the same form.
    var isPlainText: Bool { ["subrip", "text", Self.matroskaWebVTT].contains(codec) }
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
    var audio: [AudioStream]
    let subtitles: [SubtitleStream]
    /// Which chapters have no name. Empty if it is not certain that FFmpeg will count them the same way.
    let unnamedChapters: [Int]

    /// Whether a track only translates what is foreign in the film. A track that is alone in its language can be a full one with a
    /// wrong mark. It does not count, because Apple's players would no longer offer it.
    func hasOnlyForcedLines(_ track: SubtitleStream) -> Bool {
        track.flags.contains("forced") && subtitles.contains { $0.language == track.language && !$0.flags.contains("forced") }
    }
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
    case tooManySubtitles(Int)
    case notEnoughSpace(needed: Int64, available: Int64)
    case diskFull(String)
    /// The disk of the MP4 does not answer.
    case diskLost(String)
    /// FAT32 cannot hold files over 4 GB.
    case fileTooLarge(String)
    case cannotWrite(String, String)
    case damaged(String)
    case missingSubtitles(String)
    /// FFmpeg here has no decoder for it, and often not even a name.
    case unknownFormat(String?)
    case conversionFailed(String)
    case cancelled
}

extension MediaInfo {
    /// Options that go before every `-i`: read the named local file as the named format and nothing else.
    /// Without them FFmpeg guesses the format from the content, and some formats point to other files.
    /// `patiently`: also for a film whose header is empty. FFmpeg then has to decode the first pictures to learn in which order
    /// they are shown, and gives up after 5 seconds of film. Those can be two pictures in a film of slides.
    static func inputOptions(format: String, patiently: Bool = false) -> [String] {
        ["-protocol_whitelist", "file", "-f", format] + (format == "srt" ? [] : ["-max_pixels", String(maximumPixels)])
            + (patiently ? ["-analyzeduration", "600M", "-probesize", "100M"] : [])
    }

    /// 8K. A tiny file can claim a far larger picture and make FFmpeg use all memory.
    static let maximumPixels = 8192 * 4320

    /// "file:" stops FFmpeg from reading a file name as an option or as another protocol.
    static func argument(for url: URL) -> String { "file:" + url.path }

    static func probe(
        _ url: URL,
        format: String = "matroska",
        patiently: Bool = false,
        using ffprobe: Tool,
        cancellation: CancellationState
    ) throws -> MediaInfo {
        let descriptor = open(url.path, O_RDONLY | O_NONBLOCK)
        guard descriptor >= 0 else { throw ConverterError.cannotRead(String(cString: strerror(errno))) }
        var file = stat()
        let isRegular = fstat(descriptor, &file) == 0 && file.st_mode & S_IFMT == S_IFREG
        close(descriptor)
        // FFmpeg would wait forever for a pipe that nobody writes to, and the films after it with it.
        guard isRegular else { throw ConverterError.probeFailed("This is not a regular file.") }
        let result = try ffprobe.run(
            ["-v", "error"] + inputOptions(format: format, patiently: patiently) + [
                "-show_entries",
                "format=start_time,duration:stream=index,codec_type,codec_name,codec_tag_string,profile,extradata_size,has_b_frames,width,height,pix_fmt,color_range,color_transfer,color_space,channels,sample_rate,duration,nb_frames"
                    + ":stream_disposition:stream_tags=language,title,DURATION:stream_side_data=side_data_type,dv_profile,el_present_flag,dv_bl_signal_compatibility_id:chapter=end_time:chapter_tags=title",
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
        if Converter.couldNotRead(result.errors) { throw ConverterError.cannotRead(String(result.errors.suffix(2_500))) }
        guard result.status == 0 else { throw ConverterError.probeFailed(String(result.errors.suffix(2_500))) }
        guard
            let object = try? JSONSerialization.jsonObject(with: result.output) as? [String: Any],
            let streams = object["streams"] as? [[String: Any]]
        else { throw ConverterError.probeFailed("The file's description could not be understood.") }

        let shortTracks = format == "matroska" && streams.contains(where: { $0["codec_name"] as? String == "eac3" })
            ? try tracksWithShortPackets(url, streams: streams, using: ffprobe, cancellation: cancellation) : []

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
                    let details = stream["side_data_list"] as? [[String: Any]] ?? []
                    let width = stream["width"] as? Int ?? 0, height = stream["height"] as? Int ?? 0
                    let pixelFormat = stream["pix_fmt"] as? String ?? "", rgb = stream["color_space"] as? String == "gbr" || isRGB(pixelFormat)
                    video = VideoStream(
                        index: index, codec: codec, profile: stream["profile"] as? String ?? "",
                        width: width, height: height, pixelFormat: pixelFormat,
                        isPureDolbyVision: details.contains {
                            let profile = $0["dv_profile"] as? Int
                            return profile == 5 || (profile == 10 && $0["dv_bl_signal_compatibility_id"] as? Int == 0)
                        },
                        hasSecondLayer: codec == "hevc" && details.contains {
                            $0["el_present_flag"] as? Int == 1 || $0["side_data_type"] as? String == "HEVC enhancement-layer decoder configuration"
                        },
                        hasEmptyHeader: emptyHeaders[codec].map { stream["extradata_size"] as? Int ?? .max <= $0 } ?? false,
                        reordering: stream["has_b_frames"] as? Int ?? 0,
                        isFromDivXDays: codec == "mpeg4" && (stream["codec_tag_string"] as? String != "[0][0][0][0]" || stream["has_b_frames"] as? Int != 0),
                        hdr: (stream["color_transfer"] as? String).flatMap { ["smpte2084", "arib-std-b67"].contains($0) ? $0 : nil },
                        isRGB: rgb,
                        isGreyForTV: pixelFormat.hasPrefix("gray") && stream["color_range"] as? String == "tv",
                        isUnlabelledHD: !rgb && (width >= 1280 || height > 576) && stream["color_space"] as? String ?? "unknown" == "unknown"
                    )
                }
            case "audio":
                audio.append(AudioStream(
                    index: index, codec: codec, channels: stream["channels"] as? Int ?? 2,
                    sampleRate: (stream["sample_rate"] as? String).flatMap(Int.init) ?? 0, language: language(in: tags), title: title,
                    isDefault: (stream["disposition"] as? [String: Any])?["default"] as? Int == 1, gaps: gaps(in: stream, codec: codec),
                    hasShortPackets: shortTracks.contains(index)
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
        guard var video else { throw ConverterError.noVideo }
        if format == "matroska", video.hasEmptyHeader {
            if video.pixelFormat.isEmpty, !patiently { return try probe(url, patiently: true, using: ffprobe, cancellation: cancellation) }
            if video.codec == "hevc" { video.start = try pictureStart(of: video, in: url, using: ffprobe, cancellation: cancellation) }
        }
        if format == "matroska", subtitles.contains(where: { $0.codec == "unknown" }) {
            // Attached files are no tracks.
            let unknown = streams.filter { $0["codec_name"] == nil && $0["codec_type"] as? String != "attachment" }.compactMap { $0["index"] as? Int }
            let names = try unknownCodecs(in: url, using: ffprobe, cancellation: cancellation)
            // If the numbers differ, it is not certain which name belongs to which track.
            for (index, name) in zip(unknown, names) where names.count == unknown.count && name == SubtitleStream.matroskaWebVTT {
                if let place = subtitles.firstIndex(where: { $0.index == index }) { subtitles[place].codec = name }
            }
        }
        let pixels = video.width.multipliedReportingOverflow(by: video.height)
        guard !pixels.overflow, pixels.partialValue <= maximumPixels else {
            throw ConverterError.tooLarge(video.width, video.height)
        }

        func seconds(_ key: String) -> Double {
            ((object["format"] as? [String: Any])?[key] as? String).flatMap(Double.init) ?? 0
        }
        // Some recordings count from a later moment than zero, and their duration then includes that.
        var duration = seconds("duration") - max(0, seconds("start_time"))
        // Subtitles can go on after the film, and the length of the file then includes them. Most tracks name their own length.
        let lengths = streams.filter { stream in
            let isCover = (stream["disposition"] as? [String: Any])?["attached_pic"] as? Int == 1
            return ["video", "audio"].contains(stream["codec_type"] as? String ?? "") && !isCover
        }.map { length(in: $0["tags"] as? [String: Any]) }
        if !lengths.contains(nil), let longest = lengths.compactMap({ $0 }).max(), longest > 0 { duration = min(duration, longest) }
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

    /// The E-AC-3 tracks whose first packets hold less than the usual 1536 samples.
    private static func tracksWithShortPackets(
        _ url: URL, streams: [[String: Any]], using ffprobe: Tool, cancellation: CancellationState
    ) throws -> Set<Int> {
        let result = try ffprobe.run(
            ["-v", "error"] + inputOptions(format: "matroska") + [
                "-select_streams", "a", "-read_intervals", "%+2", "-show_entries", "packet=stream_index,duration_time", "-of", "csv=p=0",
                "-i", argument(for: url)
            ],
            cancellation: cancellation
        )
        guard !cancellation.isCancelled else { throw ConverterError.cancelled }
        var rates: [Int: Double] = [:]
        for stream in streams where stream["codec_name"] as? String == "eac3" {
            if let index = stream["index"] as? Int, let rate = (stream["sample_rate"] as? String).flatMap(Double.init) { rates[index] = rate }
        }
        var tracks = Set<Int>()
        for line in String(decoding: result.output, as: UTF8.self).split(separator: "\n") {
            let fields = line.split(separator: ",")
            guard fields.count >= 2, let index = Int(fields[0]), let length = Double(fields[1]), let rate = rates[index] else { continue }
            if length > 0, length * rate < 1400 { tracks.insert(index) }
        }
        return tracks
    }

    /// At most 16 pictures can come before one that is stored earlier, so the earliest is among the first.
    private static func pictureStart(of video: VideoStream, in url: URL, using ffprobe: Tool, cancellation: CancellationState) throws -> PictureStart? {
        let result = try ffprobe.run(
            ["-v", "error"] + inputOptions(format: "matroska", patiently: true) + [
                "-select_streams", String(video.index), "-read_intervals", "%+#40", "-show_entries", "packet=pts_time:format=start_time",
                "-of", "csv", "-i", argument(for: url)
            ],
            cancellation: cancellation
        )
        guard !cancellation.isCancelled else { throw ConverterError.cancelled }
        let lines = String(decoding: result.output, as: UTF8.self).split(separator: "\n").map { $0.split(separator: ",") }
        let times = lines.filter { $0.first == "packet" }.map { $0.count > 1 ? Double($0[1]) : nil }
        let filmStart = lines.last { $0.first == "format" }.flatMap { $0.count > 1 ? Double($0[1]) : nil } ?? 0
        return times.compactMap { $0 }.min().map { PictureStart(earliest: $0 - filmStart, withoutTime: times.indices.filter { times[$0] == nil }) }
    }

    /// How long the header of these formats is at most if nothing is in it, in bytes.
    private static let emptyHeaders = ["h264": 11, "hevc": 23]

    /// What the file calls the formats that FFmpeg does not know, in the order of the tracks. FFmpeg only says so in its messages.
    private static func unknownCodecs(in url: URL, using ffprobe: Tool, cancellation: CancellationState) throws -> [String] {
        // "repeat": two tracks with the same name are two messages.
        let result = try ffprobe.run(
            ["-hide_banner", "-v", "repeat+info"] + inputOptions(format: "matroska") + ["-i", argument(for: url)], cancellation: cancellation
        )
        guard !cancellation.isCancelled else { throw ConverterError.cancelled }
        return result.errors.split(separator: "\n").compactMap { line in
            guard line.hasPrefix("[matroska"), line.hasSuffix("."), let name = line.range(of: "] Unknown/unsupported AVCodecID ") else { return nil }
            return String(line[name.upperBound...].dropLast())
        }
    }

    /// Many files in RGB do not say so. These are FFmpeg's names for it, like "bgr0", "argb" and "x2rgb10le".
    private static func isRGB(_ pixelFormat: String) -> Bool {
        pixelFormat.range(of: "^(gbr|x2|[a0]?(rgb|bgr)|pal8)", options: .regularExpression) != nil
    }

    /// "01:02:03.500000000"
    private static func length(in tags: [String: Any]?) -> Double? {
        let parts = (tag("DURATION", in: tags) ?? "").split(separator: ":").compactMap { Double($0) }
        guard parts.count == 3, parts.allSatisfy(\.isFinite) else { return nil }
        return (parts[0] * 60 + parts[1]) * 60 + parts[2]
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
