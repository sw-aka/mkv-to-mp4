import Foundation

/// What happens to a film. The window shows it and the converter follows it, so the two cannot differ.
struct ConversionPlan {
    let mode: ConversionMode
    let copiesVideo: Bool
    /// One for each audio track.
    let copiesAudio: [Bool]
    let textSubtitles: [SubtitleStream]
    /// Picture subtitles that will be read as text: those in a language macOS knows.
    let pictureSubtitles: [SubtitleStream]
    /// Why this film cannot be converted in this mode.
    let problem: ConverterError?

    static let copyableVideo: Set<String> = ["h264", "hevc", "av1", "mpeg4"]
    /// Not MP3: Apple's players do not find it in an MP4, so the film would be silent.
    static let copyableAudio: Set<String> = ["aac", "alac", "ac3", "eac3"]
    /// What MP4 can hold at all, though not every player understands it.
    private static let remuxableVideo = copyableVideo.union(["vp9", "vvc", "mpeg1video", "mpeg2video", "vc1", "mjpeg"])
    private static let remuxableAudio = copyableAudio.union(["mp3", "mp2", "flac", "opus", "vorbis", "dts"])

    /// Whether the recommended mode copies this video. Apple's players show no picture for the MPEG-4 of DivX and
    /// Xvid films, which use more than the Simple Profile.
    static func copies(_ video: VideoStream) -> Bool {
        copyableVideo.contains(video.codec) && (video.codec != "mpeg4" || video.profile == "Simple Profile")
    }

    /// Whether most devices of the last ten years can show this video without converting it.
    static func playsWidely(_ video: VideoStream) -> Bool {
        switch video.codec {
        // "High 10", "High 4:2:2" and "High 4:4:4 Predictive" have more colours than most players expect.
        case "h264": return !video.profile.hasPrefix("High ")
        case "hevc": return true
        case "mpeg4": return copies(video)
        default: return false
        }
    }

    init(_ media: MediaInfo, mode: ConversionMode, readsPictures: Bool) {
        self.mode = mode
        copiesVideo = mode == .remux || (mode == .automatic && Self.copies(media.video))
        copiesAudio = media.audio.map { mode == .remux || (mode == .automatic && Self.copyableAudio.contains($0.codec)) }
        textSubtitles = media.subtitles.filter(\.isText)
        pictureSubtitles = !readsPictures ? [] : media.subtitles.filter { $0.isPGS && PGSOCR.recognitionLanguages(for: $0.language, level: .accurate) != nil }

        var obstacles: [String] = []
        if mode == .remux {
            if !Self.remuxableVideo.contains(media.video.codec) { obstacles.append(media.video.codec.uppercased() + " video") }
            for codec in Set(media.audio.map(\.codec)).subtracting(Self.remuxableAudio).sorted() { obstacles.append(codec.uppercased() + " audio") }
        }
        if !obstacles.isEmpty {
            problem = .cannotCopy(obstacles)
        } else if !copiesVideo, media.video.isPureDolbyVision {
            problem = .dolbyVisionOnly
        } else {
            problem = nil
        }
    }
}
