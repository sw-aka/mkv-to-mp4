import AVFoundation
import Foundation
import Vision

extension URL {
    /// A slash in a name that Finder shows is a colon on the disk.
    var nameInFinder: String { lastPathComponent.replacingOccurrences(of: ":", with: "/") }
}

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

/// Differs once a file has been written to or replaced.
struct FileState: Equatable {
    private let identity: FileIdentity
    private let size: off_t
    private let seconds: Int
    private let nanoseconds: Int

    init?(_ url: URL) {
        var info = stat()
        guard let identity = FileIdentity(url, followingLinks: true), stat(url.path, &info) == 0 else { return nil }
        self.identity = identity
        size = info.st_size
        seconds = info.st_mtimespec.tv_sec
        nanoseconds = info.st_mtimespec.tv_nsec
    }
}

/// A file or folder that is found again if it is renamed or moved during a long conversion.
final class HeldPlace {
    let url: URL
    let identity: FileIdentity?
    private let descriptor: Int32

    init(_ url: URL) {
        self.url = url
        identity = FileIdentity(url, followingLinks: true)
        // Opened like this, it does not keep its disk from being ejected, and a pipe does not make the app wait.
        descriptor = open(url.path, O_EVTONLY | O_NONBLOCK)
    }

    deinit { if descriptor >= 0 { close(descriptor) } }

    /// Where it is now.
    var current: URL {
        guard FileIdentity(url, followingLinks: true) != identity else { return url }
        var path = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard descriptor >= 0, fcntl(descriptor, F_GETPATH, &path) == 0 else { return url }
        return URL(fileURLWithPath: path.withUnsafeBufferPointer { String(cString: $0.baseAddress!) })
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
    /// The numbers of the subtitle tracks that are larger than any real one, and were left out.
    var tooLargeSubtitles: Set<Int> = []
    /// How many subtitle tracks have so many lines on top of each other that each line ends when the next one starts.
    var crowdedSubtitleCount = 0
}

/// What is wrong with the result, because the original turned out to be damaged.
struct Damage {
    let text: String
    /// What FFmpeg said about it.
    var details = ""
}

enum ConversionStage {
    case inspecting
    /// Reads the whole film once. That can take minutes for a large film on a slow disk.
    case checkingSound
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
    /// The silence takes about 8 bytes for each sample of each channel. This is twice what the longest gap needs in 5.1 at
    /// 48 kHz, about 550 MB. A crafted film with more channels and samples would use many gigabytes.
    private static let mostSamples = 2 * longestGap * 48_000 * 6
    /// In seconds.
    private let gapLimit: Double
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
    /// If the film does not say how many samples there are, the most that is usual counts.
    init(codec: String, sampleRate: Int, channels: Int) {
        usualLength = ["truehd", "mlp"].contains(codec) ? 1 / 1200 : nil
        gapLimit = min(Self.longestGap, Self.mostSamples / (Double(sampleRate > 0 ? sampleRate : 192_000) * Double(max(channels, 1))))
    }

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
            if time < position - Self.allowedOverlap || time > position + gapLimit { isWrong = true }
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
    /// The most bytes of a picture subtitle track that are read. Smaller in tests.
    var pictureLimit = TextSubtitles.maximumPictureSize
    /// The same for a text track.
    var textLimit = TextSubtitles.maximumSize

    func run(_ request: ConversionRequest) throws -> ConversionSummary {
        onStage(.inspecting)
        let original = HeldPlace(request.input), folder = HeldPlace(request.output.deletingLastPathComponent())
        let before = FileState(request.input)
        let media = try MediaInfo.probe(request.input, using: ffprobe, cancellation: cancellation)
        onMedia(media)
        let plan = ConversionPlan(media, mode: request.mode, readsPictures: request.readImageSubtitles)
        if let problem = plan.problem { throw problem }
        try Self.checkWritable(request.output.deletingLastPathComponent())
        try Self.checkSpace(for: request, plan: plan)

        // `check` reports the tracks that are missing.
        var used = media
        var unknownSounds = 0
        used.audio = try zip(media.audio, plan.copiesAudio).filter { track, isCopied in
            if isCopied { return true }
            let found = try listen(to: track, in: original.current)
            if found == .unknownFormat { unknownSounds += 1 }
            return found == .sound
        }.map(\.0)
        let usedPlan = ConversionPlan(used, mode: request.mode, readsPictures: request.readImageSubtitles)

        // It can be inside the folder of the output, and is then renamed with it.
        let workFolder = HeldPlace(try Self.makeWorkFolder(for: request.output))
        WorkFolders.add(workFolder.url)
        defer { WorkFolders.remove(workFolder) }
        var unfinished: URL { workFolder.current.appendingPathComponent("output.mp4") }
        var formats: URL { workFolder.current.appendingPathComponent("formats.mp4") }

        let sound = usedPlan.copiesAudio.contains(false) ? try readSoundTimes(of: used, in: original.current, duration: media.duration) : [:]
        let reader = TextReader()
        let (prepared, tooLarge, readingErrors) = try prepareSubtitles(from: original, plan: plan, media: media, workFolder: workFolder, reader: reader)
        // Apple's players only show the forced lines of the first track in a language.
        let subtitles = prepared.filter { media.hasOnlyForcedLines($0.stream) } + prepared.filter { !media.hasOnlyForcedLines($0.stream) }
        let defaultSubtitle = prepared.first { $0.stream.flags.contains("default") }?.stream.index
        let readCount = subtitles.filter(\.stream.isPGS).count

        func convert(_ way: Way) throws -> Tool.Result {
            let result = try ffmpeg.run(
                Self.arguments(
                    input: original.current, output: unfinished, plan: usedPlan, media: used, subtitles: subtitles, defaultSubtitle: defaultSubtitle,
                    sound: sound, way: way
                ),
                cancellation: cancellation,
                onLine: { line in
                    if let progress = Self.progress(in: line, duration: media.duration) { onProgress(progress) }
                }
            )
            guard !cancellation.isCancelled else { throw ConverterError.cancelled }
            return result
        }
        func startAgain(_ text: String) {
            try? FileManager.default.removeItem(at: unfinished)
            onStage(.converting(text))
        }
        onStage(.converting(plan.copiesVideo ? (plan.copiesAudio.contains(false) ? "Converting the sound" : "Copying the film") : "Converting the picture"))
        let looksForFormats = plan.copiesVideo && ["h264", "hevc", "av1"].contains(media.video.codec)
        var result = try convert(looksForFormats ? .notingFormats(formats) : .usual)
        var foundFormats: Set<PictureFormats.Format> = [], hasFormatsLeft = false
        if looksForFormats {
            if result.status != 0, result.errors.contains(Self.formatFilter) {
                // A damaged description must not stop a film that can be copied.
                startAgain("Copying the film")
                result = try convert(.usual)
            } else {
                result = Tool.Result(status: result.status, output: result.output, errors: Self.withoutFormatErrors(result.errors))
                (foundFormats, hasFormatsLeft) = try PictureFormats.found(in: formats, isAV1: media.video.codec == "av1", isCancelled: { cancellation.isCancelled })
            }
        } else if result.status != 0, result.errors.contains("The bottom field has fewer chroma rows") {
            startAgain("Converting the picture once more")
            result = try convert(.withFullColourLines)
        }
        guard result.status == 0, !Self.couldNotRead(result.errors) else { throw Self.failure(result.errors) }
        var describesFormats = PictureFormats.areDifferent(foundFormats)
        if describesFormats {
            startAgain("Copying the film once more, because its picture changes on the way")
            result = try convert(.describingFormats)
            if result.errors.contains(Self.formatFilter) {
                // It leaves out damaged pictures that others would keep.
                startAgain("Copying the film")
                result = try convert(.usual)
                (describesFormats, hasFormatsLeft) = (false, true)
            }
            guard result.status == 0, !Self.couldNotRead(result.errors) else { throw Self.failure(result.errors) }
        }

        onStage(.finishing)
        if describesFormats {
            do {
                if try !foundFormats.isSubset(of: PictureFormats.correct(unfinished, isCancelled: { cancellation.isCancelled })) { hasFormatsLeft = true }
            } catch ConverterError.cancelled {
                throw ConverterError.cancelled
            } catch {
                throw Self.headerFailure(error)
            }
        }
        if !subtitles.isEmpty {
            do {
                try MP4Header.correct(unfinished, subtitles: subtitles.map {
                    (isDefault: $0.stream.index == defaultSubtitle, hasOnlyForcedLines: media.hasOnlyForcedLines($0.stream))
                })
            } catch {
                throw Self.headerFailure(error)
            }
        }
        let hasBrokenSound = zip(media.audio, plan.copiesAudio).contains { !$1 && sound[$0.index]?.areBroken == true }
        var damage = try check(
            unfinished, against: media, plan: plan, hasBrokenSound: hasBrokenSound, hasFormatsLeft: hasFormatsLeft, unknownSounds: unknownSounds, subtitleCount: subtitles.count,
            errors: [readingErrors, result.errors].filter { !$0.isEmpty }.joined(separator: "\n")
        )
        // A recording that is still being written ends where it ends at that moment, without an error.
        if damage == nil, let now = FileState(original.current), now != before {
            damage = Damage(text: "The original changed while it was converted, so the MP4 may be incomplete.")
        }
        try Self.flush(unfinished)
        guard !cancellation.isCancelled else { throw ConverterError.cancelled }
        let output = try Self.move(
            unfinished, to: folder.current.appendingPathComponent(request.output.lastPathComponent),
            replaceable: damage == nil ? request.replaceable : nil, original: original.identity
        )
        if let found = damage, request.replaceable != nil, output.lastPathComponent != request.output.lastPathComponent {
            damage = Damage(text: "\(found.text) The older “\(request.output.nameInFinder)” was kept.", details: found.details)
        }

        let included = Set(subtitles.map(\.stream.index))
        return ConversionSummary(
            output: output,
            subtitleCount: subtitles.count,
            skippedSubtitles: media.subtitles.filter { !included.contains($0.index) },
            readSubtitleCount: readCount,
            usedSimplerReading: readCount > 0 && reader.level == .fast,
            leftOutLines: subtitles.contains(where: \.leftOutLines),
            damage: damage,
            tooLargeSubtitles: tooLarge,
            crowdedSubtitleCount: subtitles.filter(\.endedLinesEarly).count
        )
    }

    private enum Heard { case sound, nothing, unknownFormat }

    /// Finds tracks that are announced but empty, or damaged from beginning to end, or in a format that FFmpeg does not know. It would
    /// give up on the whole film if it had to convert one, and in some formats, such as DTS, only find out at the end. Listens to the
    /// beginning, and to the whole track if there is nothing to hear.
    private func listen(to track: AudioStream, in film: URL) throws -> Heard {
        if track.codec == "unknown" { return .unknownFormat }
        for part in ["%+#100", "%"] {
            var packets = 0, sounds = 0
            let result = try ffprobe.run(
                ["-v", "error"] + MediaInfo.inputOptions(format: "matroska") + [
                    "-select_streams", String(track.index), "-read_intervals", part,
                    "-show_entries", "packet=size:frame=nb_samples", "-of", "compact=nk=1", "-i", MediaInfo.argument(for: film)
                ],
                cancellation: cancellation,
                onLine: { line in
                    if line.hasPrefix("packet|") { packets += 1 }
                    if line.hasPrefix("frame|") { sounds += 1 }
                }
            )
            guard !cancellation.isCancelled else { throw ConverterError.cancelled }
            if sounds > 0 || Self.couldNotRead(result.errors) { return .sound }
            if packets == 0 { return result.status != 0 ? .sound : .nothing }
            if try !knows(track, in: film) { return .unknownFormat }
        }
        return .nothing
    }

    /// FFmpeg has names for some formats that it cannot read. It only mentions that among its warnings.
    private func knows(_ track: AudioStream, in film: URL) throws -> Bool {
        let result = try ffprobe.run(
            ["-v", "warning"] + MediaInfo.inputOptions(format: "matroska") + [
                "-select_streams", String(track.index), "-read_intervals", "%+#1", "-show_entries", "packet=size", "-i", MediaInfo.argument(for: film)
            ],
            cancellation: cancellation
        )
        guard !cancellation.isCancelled else { throw ConverterError.cancelled }
        return !result.errors.split(whereSeparator: \.isNewline).contains { $0.contains("Unsupported codec") && $0.hasSuffix("input stream \(track.index)") }
    }

    /// A subtitle track for the MP4, with its text in an SRT file.
    struct Subtitle {
        let stream: SubtitleStream
        let file: URL
        var leftOutLines = false
        var endedLinesEarly = false
    }

    private func prepareSubtitles(
        from original: HeldPlace, plan: ConversionPlan, media: MediaInfo, workFolder: HeldPlace, reader: TextReader
    ) throws -> (subtitles: [Subtitle], tooLarge: Set<Int>, errors: String) {
        let text = plan.textSubtitles, pictures = plan.pictureSubtitles
        guard !text.isEmpty || !pictures.isEmpty else { return ([], [], "") }

        onStage(.readingSubtitles)
        // How much of the bar is full after taking the tracks out and after reading the pictures.
        let extracted = pictures.isEmpty ? 0.8 : 0.1, recognized = pictures.isEmpty ? 0.8 : 0.9
        // Reading the film to its end can come in between at any time. It gets half of what is left of the bar.
        var place = 0.0, shown = 0.0, scale = 1.0
        func show(_ value: Double) {
            shown += max(0, value - place) * scale
            place = max(place, value)
            onProgress(min(shown, 1))
        }
        // The film and the folder can be renamed at any time, so the places are looked up again for each step.
        func now(_ file: URL) -> URL { workFolder.current.appendingPathComponent(file.lastPathComponent) }
        var foundDuration: Double?
        func realDuration() throws -> Double {
            if let foundDuration { return foundDuration }
            let start = shown, share = (1 - shown) / 2
            let duration = try readRealDuration(of: media, in: original.current) {
                shown = max(shown, start + $0 * share)
                onProgress(shown)
            }
            scale = place < 1 ? (1 - shown) / (1 - place) : 0
            foundDuration = duration
            return duration
        }
        // Many tracks together must not fill the disk either.
        let limit = min(textLimit, TextSubtitles.maximumTextsSize / (text.count + pictures.count))
        let (files, cutOff, errors) = try TextSubtitles.extract(
            text + pictures, from: original.current, using: ffmpeg, duration: media.duration, folder: workFolder.current,
            pictureLimit: pictureLimit, textLimit: limit, progress: { show($0 * extracted) }, cancellation: cancellation
        )
        show(extracted)
        let (read, tooLong) = try PGSOCR.makeSRT(
            streams: pictures, files: files, folder: workFolder.current, duration: media.duration, realDuration: realDuration, reader: reader,
            limit: limit, progress: { show(extracted + $0 * (recognized - extracted)) }, cancellation: cancellation
        )
        let prepared: [Subtitle] = try text.enumerated().compactMap { number, stream in
            show(recognized + Double(number) / Double(text.count) * (1 - recognized))
            guard let file = files[stream.index] else { return nil }
            let result = try TextSubtitles.prepare(now(file), of: stream, duration: media.duration, realDuration: realDuration, limit: limit, isCancelled: { cancellation.isCancelled })
            // A track without text: empty, or nothing but notes and drawn shapes.
            if result.cues?.isEmpty == true { return nil }
            return Subtitle(stream: stream, file: file, leftOutLines: result.leftOutLines, endedLinesEarly: result.endedLinesEarly)
        } + pictures.compactMap { stream in read[stream.index].map { Subtitle(stream: stream, file: $0) } }
        show(1)
        return (prepared.map { Subtitle(stream: $0.stream, file: now($0.file), leftOutLines: $0.leftOutLines, endedLinesEarly: $0.endedLinesEarly) }, cutOff.union(tooLong), errors)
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
            let size = try? request.input.resolvingSymlinksInPath().resourceValues(forKeys: [.fileSizeKey]).fileSize,
            let values = try? request.output.deletingLastPathComponent().resourceValues(
                forKeys: [.volumeAvailableCapacityKey, .volumeAvailableCapacityForImportantUsageKey]
            )
        else { return }
        // The second value counts space macOS can free, but is 0 on disks that do not support it.
        let available = max(Int64(values.volumeAvailableCapacity ?? 0), values.volumeAvailableCapacityForImportantUsage ?? 0)
        // A network disk may not say. If it is really full, FFmpeg stops with an error.
        if available > 0, available < Int64(size) { throw ConverterError.notEnoughSpace(needed: Int64(size), available: available) }
    }

    /// A folder on the same disk as the output, so that the finished file can be moved instead of copied.
    private static func makeWorkFolder(for output: URL) throws -> URL {
        let folder = output.deletingLastPathComponent()
        if
            let work = try? FileManager.default.url(
                for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: folder, create: true
            )
        {
            if canMove(from: work, to: folder) { return work }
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

    /// Tries it out. The numbers of the disks do not tell: one network share can span several disks of its server.
    static func canMove(from work: URL, to folder: URL) -> Bool {
        let name = ".\(UUID().uuidString)"
        let probe = work.appendingPathComponent(name), moved = folder.appendingPathComponent(name)
        let descriptor = open(probe.path, O_CREAT | O_EXCL | O_WRONLY, 0o600)
        guard descriptor >= 0 else { return false }
        close(descriptor)
        guard rename(probe.path, moved.path) == 0 else {
            unlink(probe.path)
            return false
        }
        unlink(moved.path)
        return true
    }

    // MARK: Converting

    /// How FFmpeg does its work. Most films need only the first or the second way.
    enum Way: Equatable {
        case usual
        /// Also writes a small file with the descriptions that come with the pictures, to find out whether they change.
        case notingFormats(URL)
        /// Puts all of these descriptions into the header.
        case describingFormats
        /// For interlaced pictures that have to be scaled, and whose height does not allow that with half the lines of colour.
        case withFullColourLines
    }

    /// This filter of FFmpeg is only used to look for the descriptions of pictures.
    private static let formatFilter = "filter_units"

    /// Leaves out what FFmpeg says about the small file. The film itself has all its pictures.
    private static func withoutFormatErrors(_ errors: String) -> String {
        errors.split(separator: "\n").filter { !$0.contains(formatFilter) && !$0.contains("[vost#0:") }.joined(separator: "\n")
    }

    /// The name of the error behind it says whether the disk of the MP4 is gone.
    private static func headerFailure(_ error: Error) -> ConverterError {
        let reason = (error as NSError).userInfo[NSUnderlyingErrorKey] as? NSError ?? error as NSError
        return failure(reason.domain == NSPOSIXErrorDomain ? String(cString: strerror(Int32(reason.code))) : reason.localizedDescription)
    }

    static func arguments(
        input: URL, output: URL, plan: ConversionPlan, media: MediaInfo, subtitles: [Subtitle], defaultSubtitle: Int?,
        sound: [Int: SoundTimes], way: Way
    ) -> [String] {
        // Without the last option FFmpeg would give up at the end if two thirds of a track are damaged.
        var arguments = ["-hide_banner", "-nostdin", "-loglevel", "level+error", "-progress", "pipe:1", "-nostats", "-max_error_rate", "1"]
        let looksForCombs = !plan.copiesVideo && min(media.video.width, media.video.height) >= 16
        if looksForCombs { arguments += ["-reinit_filter:v", "0"] }
        // H.264 from TV and cameras often does not say how far its pictures are out of order. FFmpeg then guesses, and moves
        // pictures if it guessed too low. Like this it expects the most that is allowed.
        if plan.copiesVideo, media.video.codec == "h264" { arguments += ["-strict:v", "strict"] }
        arguments += MediaInfo.inputOptions(format: "matroska", patiently: media.video.hasEmptyHeader) + ["-i", MediaInfo.argument(for: input)]
        for file in subtitles.map(\.file) {
            arguments += MediaInfo.inputOptions(format: "srt") + ["-i", MediaInfo.argument(for: file)]
        }

        // Makes FFmpeg fill an empty header from the first picture.
        let headerFilter = media.video.codec + "_mp4toannexb"
        if case .notingFormats(let file) = way {
            // Only pictures that do not depend on others can start a new format. The times do not matter.
            let filters = ["noise=drop=not(key)"] + (media.video.hasEmptyHeader ? [headerFilter] : [])
                + ["\(formatFilter)=pass_types=\(["hevc": "32-34", "av1": "1"][media.video.codec] ?? "7|8")", "setts=ts=N"]
            arguments += ["-map", "0:\(media.video.index)", "-map_metadata", "-1", "-map_chapters", "-1", "-c", "copy", "-bsf:v", filters.joined(separator: ",")]
            arguments += (media.video.codec == "hevc" ? ["-tag:v", "hev1"] : []) + ["-f", "mp4", MediaInfo.argument(for: file)]
        }

        // Phones and cameras note where a video was filmed. Someone who shares the MP4 may not know that, so it is left out.
        arguments += ["-map_metadata", "0", "-metadata", "location=", "-map_chapters", "0", "-map", "0:\(media.video.index)"]
        media.audio.forEach { arguments += ["-map", "0:\($0.index)"] }
        for number in subtitles.indices { arguments += ["-map", "\(number + 1):0"] }

        if plan.copiesVideo {
            arguments += ["-c:v", "copy"]
            var changes: [String] = []
            if media.video.hasSecondLayer {
                // Apple's players show no picture if the MP4 mentions a second layer.
                changes.append("dovi_split=mode=bl")
            } else {
                // FFmpeg calls the Dolby Vision details in an MP4 unofficial and leaves them out unless asked.
                arguments += ["-strict", "unofficial"]
            }
            if media.video.hasEmptyHeader {
                // FFmpeg reads the first packet before it knows the order of the pictures, so its first times for decoding are wrong.
                // They start just before the earliest picture here, and only ever go up.
                if let start = media.video.start {
                    let unsure = max(media.video.reordering, start.withoutTime.last ?? 0)
                    let first = "\(start.earliest)/TB-\(media.video.reordering + start.withoutTime.count + 2)"
                    let time = "if(eq(N,0),\(first),max(PREV_OUTDTS+1,if(lte(N,\(unsure)),NOPTS,DTS)))"
                    // Pictures from before zero have no time. They pass at once, right before the others.
                    let isUnknown = (["eq(PTS,NOPTS)"] + start.withoutTime.map { "eq(N,\($0))" }).joined(separator: "+")
                    // A picture without a length would not be shown if it is the only one.
                    changes.append("setts=dts='\(time)':pts='if(\(isUnknown),\(time),PTS)':duration='if(DURATION,DURATION,0.04/TB)'")
                }
                changes.append(headerFilter)
            }
            // The second filter needs the pictures in another form. The first one brings them into it and leaves out nothing:
            // there is no part with this number.
            if way == .describingFormats { changes += [formatFilter + "=remove_types=64", "extract_extradata"] }
            if !changes.isEmpty { arguments += ["-bsf:v", changes.joined(separator: ",")] }
            // Apple's players only accept HEVC under these tags. `PictureFormats` corrects the last one.
            if media.video.codec == "hevc" { arguments += ["-tag:v", media.video.isPureDolbyVision ? "dvh1" : way == .describingFormats ? "hev1" : "hvc1"] }
        } else {
            arguments += ["-c:v", "libx264", "-preset", "medium", "-crf", "20", "-pix_fmt", "yuv420p"]
            // Keep the time of every picture. FFmpeg would fit them to one frame rate and drop those in between.
            arguments += ["-enc_time_base", "demux"]
            // Above 4K, look at fewer pictures at a time; the normal settings would take many gigabytes of memory.
            if media.video.width * media.video.height > 4096 * 2304 {
                arguments += ["-threads", "4", "-rc-lookahead", "10"]
            }
            var filters: [String] = []
            // Old TV, tape and DVD video holds two moments in every picture, which show as combs on a modern screen.
            // Each picture says so, but the file often does not. The filter passes all others on as they are, at no
            // cost worth mentioning. It refuses pictures of a few pixels.
            // It always holds one picture back, and FFmpeg would throw that away and start the filters again whenever the
            // size or the pixel format changes. `reinit_filter` stops that, for the picture only: sound needs the new start.
            // `scale` gives all pictures the first size and the film's own format, so it leaves most films alone. Without
            // that format it would mix the colours of the two moments, or refuse some heights. "interl" keeps the moments apart
            // where the size changes.
            if looksForCombs {
                var scale = "scale=interl=-1", format = media.video.workingFormat
                // Leaves the numbers of the colours as they are if only some of the pictures say what they mean.
                if media.video.isUnlabelledHD { scale += ":in_color_matrix=bt709:out_color_matrix=bt709" }
                if media.video.isGreyForTV { scale += ":in_range=pc:out_range=pc" }
                if way == .withFullColourLines { format = media.video.pixelFormat.contains("10") || media.video.pixelFormat.contains("12") ? "yuv422p10le" : "yuv422p" }
                filters.append(scale)
                if let format { filters.append("format=" + format) }
                // Nothing was changed, so the numbers are still those of television.
                if media.video.isGreyForTV { filters.append("scale=interl=-1:in_range=tv:out_range=tv") }
                filters.append("bwdif=mode=send_frame:deint=interlaced")
            }
            // H.264 in this pixel format needs an even width and height.
            if media.video.width % 2 != 0 || media.video.height % 2 != 0 { filters.append("scale=trunc(iw/2)*2:trunc(ih/2)*2") }
            if let hdr = media.video.hdr {
                filters.append(standardColours(from: hdr))
            } else if media.video.isRGB {
                // FFmpeg would mix the colours in the way of old TVs and not say so. Players expect the way of HD.
                filters.append("scale=out_color_matrix=bt709:out_range=tv")
            }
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
                    // FFmpeg reads one channel of TTA as "1 channels", which its encoder refuses.
                    if audio.codec == "tta", audio.channels == 1 { arguments += ["-ac:a:\(index)", "1"] }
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
        for (index, subtitle) in subtitles.map(\.stream).enumerated() {
            let flags = subtitle.flags.filter { $0 != "default" || subtitle.index == defaultSubtitle }
            if let language = subtitle.language { arguments += ["-metadata:s:s:\(index)", "language=\(language)"] }
            arguments += ["-disposition:s:\(index)", flags.isEmpty ? "0" : flags.joined(separator: "+")]
            let fallback = subtitle.isPGS ? "Read from pictures" : nil
            if let title = subtitle.title ?? fallback { arguments += names(title, stream: "s:\(index)") }
        }

        // Players should learn that pure Dolby Vision has no ordinary colours. FFmpeg says nothing about unknown ones unless asked.
        let flags = "+faststart" + (plan.copiesVideo && media.video.isPureDolbyVision ? "+write_colr" : "")
        return arguments + ["-movflags", flags, "-f", "mp4", MediaInfo.argument(for: output)]
    }

    /// Turns HDR colours into those of ordinary screens, on which they would look pale. Highlights are compressed to fit.
    /// Only the file may say which colours come in, not the pictures, so the filter is told.
    private static func standardColours(from hdr: String) -> String {
        "scale=in_transfer=\(hdr):in_primaries=bt2020:in_color_matrix=bt2020nc"
            + ":out_transfer=bt709:out_primaries=bt709:out_color_matrix=bt709:out_range=tv:intent=perceptual"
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

    /// True if the disk of the film stopped answering. FFmpeg then ends the film early and reports success. It says other
    /// things about a film that is cut or damaged.
    static func couldNotRead(_ errors: String) -> Bool {
        errors.contains("Error during demuxing") || errors.contains("Read error")
    }

    static func failure(_ errors: String) -> ConverterError {
        let details = String(errors.suffix(2_500))
        if couldNotRead(errors) { return .cannotRead(details) }
        if errors.contains("No space left on device") || errors.contains("Disc quota exceeded") { return .diskFull(details) }
        if errors.contains("File too large") { return .fileTooLarge(details) }
        if ["Input/output error", "Device not configured", "Socket is not connected"].contains(where: { errors.contains($0) }) { return .diskLost(details) }
        if let name = errors.range(of: "(?<=no decoder found for: )[a-z0-9_]+", options: .regularExpression) { return .unknownFormat(errors[name] == "none" ? nil : errors[name].uppercased()) }
        return .conversionFailed(details)
    }

    // MARK: After converting

    /// FFmpeg also reports success for a file that ends halfway, so the result is compared with the original.
    private func check(
        _ output: URL, against media: MediaInfo, plan: ConversionPlan, hasBrokenSound: Bool, hasFormatsLeft: Bool, unknownSounds: Int, subtitleCount: Int, errors: String
    ) throws -> Damage? {
        let errors = errors.split(separator: "\n").filter { line in !Self.harmless.contains { line.contains($0) } }.joined(separator: "\n")
        let details = String(errors.suffix(2_500))
        let result: MediaInfo
        do {
            result = try MediaInfo.probe(output, format: "mov", using: ffprobe, cancellation: cancellation)
        } catch ConverterError.cancelled {
            throw ConverterError.cancelled
        } catch ConverterError.cannotRead(let reason) {
            throw ConverterError.diskLost(reason)
        } catch {
            throw ConverterError.damaged(details)
        }
        guard result.subtitles.count == subtitleCount else {
            throw ConverterError.missingSubtitles(details)
        }
        // A track can be announced but hold nothing, for example after an interrupted recording.
        let sounds = result.audio.count
        if sounds < media.audio.count {
            let rest = media.audio.count - sounds, others = rest == 1 ? "other" : "others", isUnknown = rest == unknownSounds
            return Damage(
                text: sounds == 0
                    ? "The MP4 has no sound, because \(isUnknown ? "this app does not know the format of the sound" : "no sound could be read from the original")."
                    : "Only \(sounds) of \(media.audio.count) sound tracks \(sounds == 1 ? "is" : "are") in the MP4. "
                        + (isUnknown ? "This app does not know the format of the \(others)." : "The \(others) may be empty or damaged."),
                details: details
            )
        }
        let shortest = media.duration - max(2, media.duration * 0.01)
        // The stated length is too short if pictures follow each other after many seconds, as in a film of slides.
        if media.duration > 0, result.duration < shortest, case let length = try readDuration(of: result, in: output, format: "mov").length, length < shortest {
            return Damage(
                text: "Only \(Self.time(length)) of \(Self.time(media.duration)) could be read. The original is probably incomplete.",
                details: details
            )
        }
        if hasBrokenSound {
            return Damage(
                text: "The times of the sound are damaged or have a very long gap. The sound may not fit the picture everywhere.",
                details: details
            )
        }
        // That mode refuses some films, and it cannot do more for sound that was converted already.
        let canConvertAll = ConversionPlan(media, mode: .compatible, readsPictures: false).problem == nil
        let advice = " Converting again with “Play almost anywhere” may repair that."
        if hasFormatsLeft {
            return Damage(
                text: "The picture changes its format on the way, and players may show nothing from there on." + (canConvertAll ? advice : ""),
                details: details
            )
        }
        // Exactly half of the length means that the sound is of another kind than it says.
        let withGaps = result.audio.indices.filter { index in
            let gaps = result.audio[index].gaps
            return gaps > 0.3 && abs(gaps / max(1, result.duration) - 0.5) > 0.02
        }
        if !withGaps.isEmpty {
            let isCopy = withGaps.contains { plan.copiesAudio.indices.contains($0) && plan.copiesAudio[$0] }
            return Damage(
                text: "The sound has gaps, and after them it may come too early." + (isCopy && canConvertAll ? advice : ""),
                details: details
            )
        }
        // MKV does not say in which order pictures are decoded. If FFmpeg guesses wrong, it moves pictures and only gives a warning.
        // They then follow each other by a tiny step that the clock of an MKV, in thousandths of a second, cannot have.
        // The step also appears where only the decoding was moved, so the times are then looked at themselves.
        if
            plan.copiesVideo, let step = AVURLAsset(url: output).tracks(withMediaType: .video).first?.minFrameDuration,
            step.isNumeric, step.seconds > 0, step.seconds < Self.tinyStep, try hasMovedPictures(output)
        {
            return Damage(
                text: "Some pictures are shown at the wrong time, so the film may stutter." + (canConvertAll ? advice : ""),
                details: details
            )
        }
        return errors.isEmpty ? nil : Damage(text: "The original seems damaged.", details: details)
    }

    private static let tinyStep = 0.0005

    /// What FFmpeg calls errors in films that are fine: old DivX films, and TV recordings that start in the middle.
    private static let harmless = ["low_delay flag set incorrectly", "mmco: unref short failure"]

    /// A few pictures at the same time can come from the original and do no harm.
    private func hasMovedPictures(_ output: URL) throws -> Bool {
        var times: [Double] = []
        try readPacketTimes(of: output, format: "mov", streams: "v:0") { _, time, _ in time.map { times.append($0) } }
        times.sort()
        return zip(times, times.dropFirst()).filter { $1 - $0 < Self.tinyStep }.count > 5
    }

    private func readSoundTimes(of media: MediaInfo, in input: URL, duration: Double) throws -> [Int: SoundTimes] {
        onStage(.checkingSound)
        var tracks = Dictionary(uniqueKeysWithValues: media.audio.map {
            ($0.index, SoundTimes(codec: $0.codec, sampleRate: $0.sampleRate, channels: $0.channels))
        })
        var shown = 0.0
        let isComplete = try readPacketTimes(of: input, format: "matroska", streams: "a") { track, time, length in
            tracks[track]?.add(time, length: length)
            // Not for each of the hundreds of thousands of packets.
            if let time, duration > 0, shown < 1, time / duration >= shown + 0.005 {
                shown = min(time / duration, 1)
                onProgress(shown)
            }
        }
        return isComplete ? tracks : [:]
    }

    /// How long the picture and sound really go on, whatever the film states. In seconds.
    /// With `after`, only the start and what comes after that time are read.
    private func readDuration(
        of media: MediaInfo, in input: URL, format: String = "matroska", after: Double? = nil, onProgress: ((Double) -> Void)? = nil
    ) throws -> (length: Double, isComplete: Bool) {
        let tracks = Set([media.video.index] + media.audio.map(\.index))
        var start = Double.infinity, end = 0.0
        let size = (try? input.resolvingSymlinksInPath().resourceValues(forKeys: [.fileSizeKey]).fileSize).flatMap { $0 }.map(Double.init) ?? .infinity
        var shown = 0.0
        let isComplete = try readPacketTimes(of: input, format: format, streams: nil, intervals: after.map { "%+1,\($0)%" }, onPosition: { position in
            // Not for every packet. The place in the file counts, because how long the film goes on is not known yet.
            guard let onProgress, position / size >= shown + 0.005 else { return }
            shown = min(position / size, 1)
            onProgress(shown)
        }) { track, time, length in
            guard tracks.contains(track), let time else { return }
            start = min(start, time)
            end = max(end, time + (length ?? 0))
        }
        return (max(0, end - start), isComplete)
    }

    /// The same for a film that may go on after the length it states. With an index, FFmpeg can skip what comes before that.
    private func readRealDuration(of media: MediaInfo, in input: URL, onProgress: @escaping (Double) -> Void) throws -> Double {
        if Self.hasIndex(input), case let end = try readDuration(of: media, in: input, after: media.duration, onProgress: onProgress), end.isComplete {
            return end.length
        }
        return try readDuration(of: media, in: input, onProgress: onProgress).length
    }

    /// Whether the start of the film names a place for its index ("Cues") that is inside the file. Without one, FFmpeg looks
    /// through the whole film to find a time in it, and says nothing until it is there.
    static func hasIndex(_ film: URL) -> Bool {
        guard
            let file = try? FileHandle(forReadingFrom: film), let start = try? file.read(upToCount: 1 << 20), let size = try? file.seekToEnd(),
            let name = start.range(of: Data([0x53, 0xAB, 0x84, 0x1C, 0x53, 0xBB, 0x6B, 0x53, 0xAC])),
            let length = start[name.upperBound...].first, (0x81...0x88).contains(length)
        else { return false }
        return start[name.upperBound...].dropFirst().prefix(Int(length & 15)).reduce(UInt64(0)) { $0 << 8 | UInt64($1) } < size
    }

    /// Hands over the track, time and length of every packet. False if not all could be read.
    @discardableResult
    private func readPacketTimes(
        of file: URL, format: String, streams: String?, intervals: String? = nil, onPosition: @escaping (Double) -> Void = { _ in },
        _ onPacket: (Int, Double?, Double?) -> Void
    ) throws -> Bool {
        func seconds(_ field: Substring) -> Double? { Double(field).flatMap { $0.isFinite ? $0 : nil } }
        let result = try withoutActuallyEscaping(onPacket) { onPacket in
            try ffprobe.run(
                ["-v", "error"] + MediaInfo.inputOptions(format: format) + (streams.map { ["-select_streams", $0] } ?? [])
                    + (intervals.map { ["-read_intervals", $0] } ?? []) + [
                    "-show_entries", "packet=stream_index,pts_time,duration_time,pos", "-of", "csv=p=0",
                    "-i", MediaInfo.argument(for: file)
                ],
                cancellation: cancellation,
                onLine: { line in
                    let fields = line.split(separator: ",")
                    if fields.count >= 3, let stream = Int(fields[0]) {
                        onPacket(stream, seconds(fields[1]), seconds(fields[2]).flatMap { $0 > 0 ? $0 : nil })
                        if fields.count > 3, let position = seconds(fields[3]) { onPosition(position) }
                    }
                }
            )
        }
        guard !cancellation.isCancelled else { throw ConverterError.cancelled }
        // The disk stopped answering. What was read until then says nothing about the film.
        if Self.couldNotRead(result.errors) {
            throw format == "mov" ? ConverterError.diskLost(result.errors) : ConverterError.cannotRead(result.errors)
        }
        return result.status == 0
    }

    /// Waits until the MP4 is on its disk. Until then a part of it is only in memory. Whoever pulls out the disk as soon as
    /// the app says "ready" would lose that part, and the file that it replaces as well.
    static func flush(_ file: URL) throws {
        let descriptor = open(file.path, O_RDONLY)
        defer { if descriptor >= 0 { close(descriptor) } }
        // Not every network disk knows this command.
        guard descriptor >= 0, fsync(descriptor) == 0 || errno == EINVAL || errno == ENOTSUP else {
            throw failure(String(cString: strerror(errno)))
        }
    }

    private static func time(_ seconds: Double) -> String {
        guard seconds < 360_000 else { return "over 100 hours" }
        let total = Int(seconds.rounded())
        return String(format: "%d:%02d:%02d", total / 3600, total / 60 % 60, total % 60)
    }

    /// Moves the finished file into place. Only the file the person agreed to replace is replaced, and never the
    /// original, which a link can lead to under another name. Otherwise the MP4 gets the next free name.
    /// A damaged film must not take the place of a good file, so nothing is `replaceable` then.
    private static func move(_ file: URL, to destination: URL, replaceable: FileIdentity?, original: FileIdentity?) throws -> URL {
        let folder = destination.deletingLastPathComponent().path
        if let existing = FileIdentity(destination), existing == replaceable, existing != original {
            // rename() swaps the directory entry, so a link at this place is replaced, not followed.
            // It fails if the file is locked. Hours of work are not thrown away for that: the MP4 gets a free name.
            if rename(file.path, destination.path) == 0 { return destination }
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
