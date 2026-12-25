import AVFoundation
import Foundation
import Vision

enum ConversionMode: Int {
    case automatic = 0
    case remux = 1
    case compatible = 2
}

/// Which file is at a place, whatever its name. A link counts as itself unless it is followed.
struct FileIdentity: Equatable {
    private let device: dev_t
    private let number: ino_t

    init?(_ url: URL, followingLinks: Bool = false) {
        var info = stat()
        guard (followingLinks ? stat(url.path, &info) : lstat(url.path, &info)) == 0 else { return nil }
        device = info.st_dev
        number = info.st_ino
    }
}

struct ConversionRequest {
    let input: URL
    let output: URL
    /// The file the person agreed to replace. Any other file found at `output` is left alone.
    let replaceable: FileIdentity?
    let mode: ConversionMode
    let readImageSubtitles: Bool
}

struct ConversionSummary {
    /// Where the MP4 is. Differs from the requested place if another file appeared there in the meantime.
    let output: URL
    let subtitleCount: Int
    let skippedSubtitles: [SubtitleStream]
    let readSubtitleCount: Int
    /// True if macOS could only read them the simpler, less accurate way.
    let usedSimplerReading: Bool
    /// True if a subtitle track shows so many lines at once that some were left out.
    let leftOutLines: Bool
    let damage: Damage?
}

/// What is wrong with the result, because the original turned out to be damaged.
struct Damage {
    let text: String
    /// What FFmpeg said about it.
    var details = ""
}

enum ConversionStage {
    case inspecting
    case readingSubtitles
    case converting(String)
    /// Checking the MP4 and putting it in its place.
    case finishing
}

/// Tells real gaps in the sound from wrong times, packet by packet, by counting along with FFmpeg.
///
/// FFmpeg can fill gaps with silence. But where the times stand still or jumped ahead before, it then drops good sound
/// until they fit again, and it holds the silence in memory. So gaps are only filled if nothing speaks against it.
struct SoundTimes {
    private static let longestGap = 120.0
    /// FFmpeg starts to drop sound, or to fill, at 0.1 seconds. Healthy films stay close to 0.
    private static let allowedOverlap = 0.08
    private static let smallestGap = 0.1
    /// For packets that do not say how long they are.
    private let usualLength: Double?
    private var firstLength: Double?
    /// Where the sound so far ends.
    private var end: Double?
    private var last: (time: Double, length: Double?)?
    private var gaps = 0.0
    private var isWrong = false
    private var packets = 0
    private var longSteps = 0
    /// Packets without a time, or without a length that can be trusted. Healthy films can have one at each end.
    /// With more, the sound cannot be counted.
    private var unknown = 0

    /// TrueHD never says how long its packets are. They hold 1/1200 of a second, or a little more.
    init(codec: String) { usualLength = ["truehd", "mlp"].contains(codec) ? 1 / 1200 : nil }

    private var isCounted: Bool { unknown <= 2 }
    var hasGapsToFill: Bool { isCounted && !isWrong && gaps > Self.smallestGap }
    /// The sound is kept as it is, and may not fit the picture.
    var areBroken: Bool { isWrong || !isCounted && longSteps > 0 && longSteps * 2 < packets }

    mutating func add(_ time: Double?, length: Double?) {
        packets += 1
        let length = length ?? usualLength
        if firstLength == nil { firstLength = length }
        // A film that was an MP4 before has the time to the next packet here instead of a length. Such lengths vary.
        let isUsual = length.map { abs($0 - (firstLength ?? $0)) < 0.0015 } ?? false
        if time == nil || !isUsual { unknown += 1 }
        if let time {
            let position = end ?? time
            if time < position - Self.allowedOverlap || time > position + Self.longestGap { isWrong = true }
            if let last {
                // Times are rounded to thousandths. That is no gap.
                if let length = last.length, time - last.time - length > 0.005 { gaps += time - last.time - length }
                if time - last.time > 0.9 { longSteps += 1 }
            }
            end = max(position, time)
            last = (time, length)
        }
        // Slightly less than the full length, so that a clock that runs a little wrong does not add up over a whole film.
        if let end, let length { self.end = end + length * 0.98 }
    }
}

/// Converts one file. `run` blocks, so call it away from the main thread.
///
/// The original is only ever read. The MP4 is written to a temporary folder on the same disk and moved to its
/// final name once it is complete, so a failure, a full disk or a cancellation leaves nothing behind.
struct Converter {
    let ffmpeg: Tool
    let ffprobe: Tool
    let cancellation: CancellationState
    /// Called once it is known what the film consists of.
    var onMedia: (MediaInfo) -> Void = { _ in }
    var onStage: (ConversionStage) -> Void = { _ in }
    var onProgress: (Double) -> Void = { _ in }

    func run(_ request: ConversionRequest) throws -> ConversionSummary {
        onStage(.inspecting)
        let media = try MediaInfo.probe(request.input, using: ffprobe, cancellation: cancellation)
        onMedia(media)
        let plan = ConversionPlan(media, mode: request.mode, readsPictures: request.readImageSubtitles)
        if let problem = plan.problem { throw problem }
        try Self.checkWritable(request.output.deletingLastPathComponent())
        try Self.checkSpace(for: request, plan: plan)

        let workFolder = try Self.makeWorkFolder(for: request.output)
        defer { try? FileManager.default.removeItem(at: workFolder) }

        let sound = plan.copiesAudio.contains(false) ? try readSoundTimes(of: media, in: request.input) : [:]
        let reader = TextReader()
        let (subtitles, readingErrors) = try prepareSubtitles(for: request, plan: plan, duration: media.duration, folder: workFolder, reader: reader)
        let readCount = subtitles.filter(\.stream.isPGS).count

        onStage(.converting(plan.copiesVideo ? (plan.copiesAudio.contains(false) ? "Converting the sound" : "Copying the film") : "Converting the picture"))
        let unfinished = workFolder.appendingPathComponent("output.mp4")
        let result = try ffmpeg.run(
            Self.arguments(input: request.input, output: unfinished, plan: plan, media: media, subtitles: subtitles, sound: sound),
            cancellation: cancellation,
            onLine: { line in
                if let progress = Self.progress(in: line, duration: media.duration) { onProgress(progress) }
            }
        )
        guard !cancellation.isCancelled else { throw ConverterError.cancelled }
        guard result.status == 0 else { throw Self.failure(result.errors) }

        onStage(.finishing)
        let hasBrokenSound = zip(media.audio, plan.copiesAudio).contains { !$1 && sound[$0.index]?.areBroken == true }
        var damage = try check(
            unfinished, against: media, copiedVideo: plan.copiesVideo, hasBrokenSound: hasBrokenSound, subtitleCount: subtitles.count,
            errors: [readingErrors, result.errors].filter { !$0.isEmpty }.joined(separator: "\n")
        )
        guard !cancellation.isCancelled else { throw ConverterError.cancelled }
        let output = try Self.move(unfinished, for: request, mayReplace: damage == nil)
        if let found = damage, request.replaceable != nil, output != request.output {
            damage = Damage(text: "\(found.text) The older “\(request.output.lastPathComponent)” was kept.", details: found.details)
        }

        let included = Set(subtitles.map(\.stream.index))
        return ConversionSummary(
            output: output,
            subtitleCount: subtitles.count,
            skippedSubtitles: media.subtitles.filter { !included.contains($0.index) },
            readSubtitleCount: readCount,
            usedSimplerReading: readCount > 0 && reader.level == .fast,
            leftOutLines: subtitles.contains(where: \.leftOutLines),
            damage: damage
        )
    }

    /// A subtitle track for the MP4. It comes from `file`, or from the video itself if that is nil.
    struct Subtitle {
        let stream: SubtitleStream
        let file: URL?
        var leftOutLines = false
    }

    private func prepareSubtitles(
        for request: ConversionRequest, plan: ConversionPlan, duration: Double, folder: URL, reader: TextReader
    ) throws -> (subtitles: [Subtitle], errors: String) {
        let text = plan.textSubtitles, pictures = plan.pictureSubtitles
        guard !text.isEmpty || !pictures.isEmpty else { return ([], "") }

        onStage(.readingSubtitles)
        let part = pictures.isEmpty ? 1 : 0.1
        let (files, errors) = try TextSubtitles.extract(
            text + pictures, from: request.input, using: ffmpeg, duration: duration, folder: folder,
            progress: { onProgress($0 * part) }, cancellation: cancellation
        )
        let read = try PGSOCR.makeSRT(
            streams: pictures, files: files, folder: folder, reader: reader,
            progress: { onProgress(part + $0 * (1 - part)) }, cancellation: cancellation
        )
        let prepared: [Subtitle] = try text.compactMap { stream in
            guard let file = files[stream.index] else { return Subtitle(stream: stream, file: nil) }
            let result = try TextSubtitles.separateOverlaps(in: file, isCancelled: { cancellation.isCancelled })
            // A track of nothing but drawn shapes.
            if result.cues?.isEmpty == true { return nil }
            return Subtitle(stream: stream, file: result.cues == nil ? nil : file, leftOutLines: result.leftOutLines)
        } + pictures.compactMap { stream in read[stream.index].map { Subtitle(stream: stream, file: $0) } }
        return (prepared, errors)
    }

    // MARK: Before converting

    /// Finds out now, rather than after an hour of converting, that the folder is read-only.
    private static func checkWritable(_ folder: URL) throws {
        let probe = folder.appendingPathComponent(".\(UUID().uuidString)")
        let descriptor = open(probe.path, O_CREAT | O_EXCL | O_WRONLY, 0o600)
        guard descriptor >= 0 else {
            throw ConverterError.cannotWrite(folder.path, String(cString: strerror(errno)))
        }
        close(descriptor)
        unlink(probe.path)
    }

    /// A copied video needs about as much space as the original. A converted one cannot be predicted;
    /// if the disk fills up, FFmpeg stops with an error.
    private static func checkSpace(for request: ConversionRequest, plan: ConversionPlan) throws {
        guard plan.copiesVideo else { return }
        guard
            let size = try? request.input.resourceValues(forKeys: [.fileSizeKey]).fileSize,
            let values = try? request.output.deletingLastPathComponent().resourceValues(
                forKeys: [.volumeAvailableCapacityKey, .volumeAvailableCapacityForImportantUsageKey]
            )
        else { return }
        // The second value counts space macOS can free, but is 0 on disks that do not support it.
        let available = max(Int64(values.volumeAvailableCapacity ?? 0), values.volumeAvailableCapacityForImportantUsage ?? 0)
        if available < Int64(size) { throw ConverterError.notEnoughSpace(needed: Int64(size), available: available) }
    }

    /// A folder on the same disk as the output, so that the finished file can be moved instead of copied.
    private static func makeWorkFolder(for output: URL) throws -> URL {
        let folder = output.deletingLastPathComponent()
        if
            let work = try? FileManager.default.url(
                for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: folder, create: true
            )
        {
            if device(of: work) == device(of: folder) { return work }
            try? FileManager.default.removeItem(at: work)
        }
        let work = folder.appendingPathComponent(".mkv-to-mp4-\(UUID().uuidString)", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: work, withIntermediateDirectories: false)
        } catch {
            throw ConverterError.cannotWrite(folder.path, error.localizedDescription)
        }
        return work
    }

    private static func device(of url: URL) -> dev_t? {
        var info = stat()
        return stat(url.path, &info) == 0 ? info.st_dev : nil
    }

    // MARK: Converting

    static func arguments(
        input: URL, output: URL, plan: ConversionPlan, media: MediaInfo, subtitles: [Subtitle], sound: [Int: SoundTimes]
    ) -> [String] {
        var arguments = ["-hide_banner", "-nostdin", "-loglevel", "level+error", "-progress", "pipe:1", "-nostats"]
        arguments += MediaInfo.inputOptions(format: "matroska") + ["-i", MediaInfo.argument(for: input)]
        for file in subtitles.compactMap(\.file) {
            arguments += MediaInfo.inputOptions(format: "srt") + ["-i", MediaInfo.argument(for: file)]
        }

        // Phones and cameras note where a video was filmed. Someone who shares the MP4 may not know that, so it is left out.
        arguments += ["-map_metadata", "0", "-metadata", "location=", "-map_chapters", "0", "-map", "0:\(media.video.index)"]
        media.audio.forEach { arguments += ["-map", "0:\($0.index)"] }
        var fileNumber = 0
        for subtitle in subtitles {
            if subtitle.file != nil { fileNumber += 1 }
            arguments += ["-map", subtitle.file == nil ? "0:\(subtitle.stream.index)" : "\(fileNumber):0"]
        }

        if plan.copiesVideo {
            // FFmpeg calls the Dolby Vision details in an MP4 unofficial and leaves them out unless asked.
            arguments += ["-c:v", "copy", "-strict", "unofficial"]
            // Apple's players only accept HEVC under these tags.
            if media.video.codec == "hevc" { arguments += ["-tag:v", media.video.isPureDolbyVision ? "dvh1" : "hvc1"] }
        } else {
            arguments += ["-c:v", "libx264", "-preset", "medium", "-crf", "20", "-pix_fmt", "yuv420p"]
            // Keep the time of every picture. FFmpeg would fit them to one frame rate and drop those in between.
            arguments += ["-enc_time_base", "demux"]
            // Above 4K, look at fewer pictures at a time; the normal settings would take many gigabytes of memory.
            if media.video.width * media.video.height > 4096 * 2304 {
                arguments += ["-threads", "4", "-rc-lookahead", "10"]
            }
            var filters: [String] = []
            // Old TV and DVD video holds two moments in every picture, which show as combs on a modern screen.
            if media.video.isInterlaced { filters.append("bwdif=mode=send_frame:deint=interlaced") }
            // H.264 in this pixel format needs an even width and height.
            if media.video.width % 2 != 0 || media.video.height % 2 != 0 { filters.append("scale=trunc(iw/2)*2:trunc(ih/2)*2") }
            if !filters.isEmpty { arguments += ["-vf", filters.joined(separator: ",")] }
        }

        // Chapters without a name do not show up in QuickTime Player.
        for index in media.unnamedChapters.prefix(1_000) {
            arguments += ["-metadata:c:\(index)", "title=Chapter \(index + 1)"]
        }

        // Players offer a choice of tracks only if a single one is the default. Many films mark all of them.
        let defaultAudio = media.audio.firstIndex(where: \.isDefault)
        for (index, audio) in media.audio.enumerated() {
            if audio.isDefault, index != defaultAudio { arguments += ["-disposition:a:\(index)", "-default"] }
            if let language = audio.language { arguments += ["-metadata:s:a:\(index)", "language=\(language)"] }
            if plan.copiesAudio[index] {
                arguments += ["-c:a:\(index)", "copy"]
            } else {
                arguments += ["-c:a:\(index)", "aac"]
                // Gaps are filled with silence. Apple's players skip them, and all later sound would come too early.
                if sound[audio.index]?.hasGapsToFill == true { arguments += ["-filter:a:\(index)", "aresample=async=1"] }
                if audio.channels > 2 {
                    // Surround sound becomes 5.1, which every AAC player understands.
                    arguments += ["-b:a:\(index)", "384k", "-ac:a:\(index)", "6"]
                } else {
                    arguments += ["-b:a:\(index)", "192k"]
                }
            }
            if let title = audio.title { arguments += names(title, stream: "a:\(index)") }
        }

        if !subtitles.isEmpty {
            // FFmpeg normally counts subtitles in millionths of a second. A gap of over 35 minutes does not fit then, and
            // every later line moves to the wrong time. This clock allows 6 hours. It must not be slower than that of the
            // sound, or FFmpeg moves lines that touch.
            arguments += ["-c:s", "mov_text", "-time_base:s", "1/96000"]
        }
        let defaultSubtitle = subtitles.firstIndex { $0.stream.flags.contains("default") }
        for (index, subtitle) in subtitles.map(\.stream).enumerated() {
            let flags = subtitle.flags.filter { $0 != "default" || index == defaultSubtitle }
            if let language = subtitle.language { arguments += ["-metadata:s:s:\(index)", "language=\(language)"] }
            // FFmpeg would mark the first track as the default if it could not find out.
            arguments += ["-disposition:s:\(index)", flags.isEmpty ? "0" : flags.joined(separator: "+")]
            let fallback = subtitle.isPGS ? "OCR subtitles" : nil
            if let title = subtitle.title ?? fallback { arguments += names(title, stream: "s:\(index)") }
        }

        return arguments + ["-movflags", "+faststart", "-f", "mp4", MediaInfo.argument(for: output)]
    }

    /// MP4 players look for a track's name in one of two places.
    private static func names(_ title: String, stream: String) -> [String] {
        ["-metadata:s:\(stream)", "title=\(title)", "-metadata:s:\(stream)", "handler_name=\(title)"]
    }

    static func progress(in line: Substring, duration: Double) -> Double? {
        let key = "out_time_us="
        guard duration > 0, line.hasPrefix(key), let time = Double(line.dropFirst(key.count)), time.isFinite else { return nil }
        return min(max(time / 1_000_000 / duration, 0), 0.999)
    }

    static func failure(_ errors: String) -> ConverterError {
        let details = String(errors.suffix(2_500))
        if errors.contains("No space left on device") { return .diskFull(details) }
        if errors.contains("File too large") { return .fileTooLarge(details) }
        return .conversionFailed(details)
    }

    // MARK: After converting

    /// FFmpeg also reports success for a file that ends halfway, so the result is compared with the original.
    private func check(
        _ output: URL, against media: MediaInfo, copiedVideo: Bool, hasBrokenSound: Bool, subtitleCount: Int, errors: String
    ) throws -> Damage? {
        let details = String(errors.suffix(2_500))
        let result: MediaInfo
        do {
            result = try MediaInfo.probe(output, format: "mov", using: ffprobe, cancellation: cancellation)
        } catch ConverterError.cancelled {
            throw ConverterError.cancelled
        } catch {
            throw ConverterError.damaged(details)
        }
        guard result.subtitles.count == subtitleCount else {
            throw ConverterError.missingSubtitles(details)
        }
        // A track can be announced but hold nothing, for example after an interrupted recording.
        if result.audio.count < media.audio.count {
            let rest = media.audio.count - result.audio.count
            return Damage(
                text: "Only \(result.audio.count) of \(media.audio.count) sound tracks could be converted. The \(rest == 1 ? "other" : "others") may be empty.",
                details: details
            )
        }
        if media.duration > 0, result.duration < media.duration - max(2, media.duration * 0.01) {
            return Damage(
                text: "Only \(Self.time(result.duration)) of \(Self.time(media.duration)) could be read. The original is probably incomplete.",
                details: details
            )
        }
        if hasBrokenSound {
            return Damage(
                text: "The times of the sound are damaged or have a very long gap. The sound may not fit the picture everywhere.",
                details: details
            )
        }
        // Gaps in sound that was copied. Exactly half of the length means that the sound is of another kind than it says.
        if result.audio.contains(where: { $0.gaps > 0.3 && abs($0.gaps / max(1, result.duration) - 0.5) > 0.02 }) {
            return Damage(
                text: "The sound has gaps, and after them it may come too early. Converting again with “Play almost anywhere” may repair that.",
                details: details
            )
        }
        // MKV does not say in which order pictures are decoded. If FFmpeg guesses wrong, it moves pictures and only gives a warning.
        // They then follow each other by a tiny step that the clock of an MKV, in thousandths of a second, cannot have.
        // The step also appears where only the decoding was moved, so the times are then looked at themselves.
        if
            copiedVideo, let step = AVURLAsset(url: output).tracks(withMediaType: .video).first?.minFrameDuration,
            step.isNumeric, step.seconds > 0, step.seconds < Self.tinyStep, try hasMovedPictures(output)
        {
            return Damage(
                text: "Some pictures are shown at the wrong time, so the film may stutter. Converting again with “Play almost anywhere” may repair that.",
                details: details
            )
        }
        return errors.isEmpty ? nil : Damage(text: "The original seems damaged.", details: details)
    }

    private static let tinyStep = 0.0005

    /// A few pictures at the same time can come from the original and do no harm.
    private func hasMovedPictures(_ output: URL) throws -> Bool {
        var times: [Double] = []
        try readPacketTimes(of: output, format: "mov", streams: "v:0") { _, time, _ in time.map { times.append($0) } }
        times.sort()
        return zip(times, times.dropFirst()).filter { $1 - $0 < Self.tinyStep }.count > 5
    }

    private func readSoundTimes(of media: MediaInfo, in input: URL) throws -> [Int: SoundTimes] {
        var tracks = Dictionary(uniqueKeysWithValues: media.audio.map { ($0.index, SoundTimes(codec: $0.codec)) })
        let isComplete = try readPacketTimes(of: input, format: "matroska", streams: "a") { tracks[$0]?.add($1, length: $2) }
        return isComplete ? tracks : [:]
    }

    /// Hands over the track, time and length of every packet. False if not all could be read.
    @discardableResult
    private func readPacketTimes(of file: URL, format: String, streams: String, _ onPacket: (Int, Double?, Double?) -> Void) throws -> Bool {
        func seconds(_ field: Substring) -> Double? { Double(field).flatMap { $0.isFinite ? $0 : nil } }
        let result = try withoutActuallyEscaping(onPacket) { onPacket in
            try ffprobe.run(
                ["-v", "error"] + MediaInfo.inputOptions(format: format) + [
                    "-select_streams", streams, "-show_entries", "packet=stream_index,pts_time,duration_time", "-of", "csv=p=0",
                    "-i", MediaInfo.argument(for: file)
                ],
                cancellation: cancellation,
                onLine: { line in
                    let fields = line.split(separator: ",")
                    if fields.count >= 3, let stream = Int(fields[0]) {
                        onPacket(stream, seconds(fields[1]), seconds(fields[2]).flatMap { $0 > 0 ? $0 : nil })
                    }
                }
            )
        }
        guard !cancellation.isCancelled else { throw ConverterError.cancelled }
        return result.status == 0
    }

    private static func time(_ seconds: Double) -> String {
        guard seconds < 360_000 else { return "over 100 hours" }
        let total = Int(seconds.rounded())
        return String(format: "%d:%02d:%02d", total / 3600, total / 60 % 60, total % 60)
    }

    /// Moves the finished file into place. Only the file the person agreed to replace is replaced, and never the
    /// original, which a link can lead to under another name. Otherwise the MP4 gets the next free name.
    /// A damaged film must not take the place of a good file.
    private static func move(_ file: URL, for request: ConversionRequest, mayReplace: Bool) throws -> URL {
        let destination = request.output
        let folder = destination.deletingLastPathComponent().path
        if
            mayReplace, let existing = FileIdentity(destination), existing == request.replaceable,
            existing != FileIdentity(request.input, followingLinks: true)
        {
            // rename() swaps the directory entry, so a link at this place is replaced, not followed.
            guard rename(file.path, destination.path) == 0 else {
                throw ConverterError.cannotWrite(folder, String(cString: strerror(errno)))
            }
            return destination
        }
        for candidate in outputNames(for: destination) {
            // Claim the name first; O_EXCL fails if anything is there, even a broken link.
            let descriptor = open(candidate.path, O_CREAT | O_EXCL | O_WRONLY, 0o644)
            if descriptor < 0 {
                if errno == EEXIST { continue }
                throw ConverterError.cannotWrite(folder, String(cString: strerror(errno)))
            }
            close(descriptor)
            guard rename(file.path, candidate.path) == 0 else {
                let reason = String(cString: strerror(errno))
                unlink(candidate.path)
                throw ConverterError.cannotWrite(folder, reason)
            }
            return candidate
        }
        throw ConverterError.cannotWrite(folder, "There are too many files with this name.")
    }

    /// The name itself, then "name-1.mp4", "name-2.mp4" and so on.
    static func outputNames(for url: URL) -> AnySequence<URL> {
        let folder = url.deletingLastPathComponent()
        let base = url.deletingPathExtension().lastPathComponent
        return AnySequence((0..<10_000).lazy.map { number in
            let ending = (number == 0 ? "" : "-\(number)") + ".mp4"
            // A file name can be 255 bytes long.
            var name = base
            while name.utf8.count + ending.utf8.count > 255 { name.removeLast() }
            return folder.appendingPathComponent(name + ending)
        })
    }

    static func suggestedOutput(for input: URL) -> URL {
        let first = input.deletingPathExtension().appendingPathExtension("mp4")
        return outputNames(for: first).first { url in
            var info = stat()
            return lstat(url.path, &info) != 0
        } ?? first
    }
}
