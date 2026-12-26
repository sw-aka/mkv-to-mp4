import CoreGraphics
import Foundation
import Vision

/// How the pictures are read. Starts with the accurate way; macOS cannot run that everywhere (it fails in
/// virtual machines, for example), and then everything is read the simpler way.
final class TextReader {
    private(set) var level = VNRequestTextRecognitionLevel.accurate

    func useSimplerLevel() -> Bool {
        guard level == .accurate else { return false }
        level = .fast
        return true
    }
}

/// Reads PGS subtitles, which are pictures, as text with macOS Vision.
///
/// The tracks come from the video file, so nothing in them can be trusted: every size and position is checked.
enum PGSOCR {
    private struct PaletteEntry {
        let red: UInt8
        let green: UInt8
        let blue: UInt8
        let alpha: UInt8
    }

    private struct BitmapObject {
        let width: Int
        let height: Int
        var rle: Data
    }

    private struct CompositionObject {
        let id: Int
        let x: Int
        let y: Int
        let cropX: Int
        let cropY: Int
        let cropWidth: Int?
        let cropHeight: Int?
    }

    private struct RenderPart {
        let item: CompositionObject
        let object: BitmapObject
        let sourceX: Int
        let sourceY: Int
        let width: Int
        let height: Int
    }

    struct RenderedFrame {
        let time: Double
        let image: CGImage?
        let signature: UInt64?
    }

    struct Frame {
        let time: Double
        let text: String
    }

    /// The track is in a language that macOS cannot read. Reading it as another one gives nonsense.
    private struct UnreadableLanguage: Error {}

    /// Writes one SRT file per PGS track with recognizable text into `folder`, and returns them by stream number.
    /// `tooLarge` are the tracks with more text than anyone could read.
    static func makeSRT(
        streams pgsStreams: [SubtitleStream],
        files: [Int: URL],
        folder: @autoclosure () -> URL,
        duration: Double,
        realDuration: () throws -> Double,
        reader: TextReader,
        limit: Int = TextSubtitles.maximumSize,
        progress: @escaping (Double) -> Void,
        cancellation: CancellationState
    ) throws -> (files: [Int: URL], tooLarge: Set<Int>) {
        let isCancelled = { cancellation.isCancelled }
        var tooLarge: Set<Int> = []
        var subtitles: [Int: URL] = [:]

        let trackCount = Double(pgsStreams.count)
        for (streamIndex, stream) in pgsStreams.enumerated() {
            guard !isCancelled() else { throw ConverterError.cancelled }
            guard let file = files[stream.index] else { continue }
            let data = try Data(contentsOf: folder().appendingPathComponent(file.lastPathComponent), options: .mappedIfSafe)
            guard !data.isEmpty else { continue }
            // The same picture can mean different text in another language, so nothing is shared between tracks.
            var recognized: [UInt64: String] = [:]
            let totalFrames = countDisplaySets(in: data)
            var processedFrames = 0
            var finalFrames: [Frame] = []
            var buffered: [RenderedFrame] = []
            var bufferedImageBytes = 0
            var pendingSignatures = Set(recognized.keys)

            func report(_ batchProgress: Double = 0) {
                let completed = Double(processedFrames) + batchProgress * Double(buffered.count)
                let trackProgress = min(completed / Double(totalFrames), 1)
                progress((Double(streamIndex) + trackProgress) / trackCount)
            }

            func flush() throws {
                guard !buffered.isEmpty else { return }
                var images: [UInt64: CGImage] = [:]
                for frame in buffered {
                    if let signature = frame.signature, let image = frame.image, recognized[signature] == nil {
                        images[signature] = image
                    }
                }
                func read() throws -> [UInt64: String] {
                    guard let languages = recognitionLanguages(for: stream.language, level: reader.level) else {
                        throw UnreadableLanguage()
                    }
                    return try recognizeAll(
                        images: images,
                        languages: languages,
                        level: reader.level,
                        progress: { report($0) },
                        isCancelled: isCancelled
                    )
                }
                let newText: [UInt64: String]
                do {
                    newText = try read()
                } catch ConverterError.ocrFailed where reader.useSimplerLevel() {
                    newText = try read()
                }
                recognized.merge(newText) { current, _ in current }
                finalFrames += buffered.map { frame in
                    Frame(time: frame.time, text: frame.signature.flatMap { recognized[$0] } ?? "")
                }
                processedFrames += buffered.count
                buffered.removeAll(keepingCapacity: true)
                bufferedImageBytes = 0
                report()
            }

            do {
                try parse(data: data, isCancelled: isCancelled) { rendered in
                    var frame = rendered
                    if let signature = rendered.signature {
                        if pendingSignatures.contains(signature) {
                            frame = RenderedFrame(time: rendered.time, image: nil, signature: signature)
                        } else {
                            pendingSignatures.insert(signature)
                            if let image = rendered.image {
                                bufferedImageBytes += image.bytesPerRow * image.height
                            }
                        }
                    }
                    buffered.append(frame)
                    if bufferedImageBytes >= 64 * 1024 * 1024 || buffered.count >= 128 {
                        try autoreleasepool { try flush() }
                    }
                }
                try autoreleasepool { try flush() }
            } catch is UnreadableLanguage {
                continue
            }

            let cues = try TextSubtitles.cut(makeCues(from: finalFrames), after: duration, realDuration: realDuration)
            guard !cues.isEmpty else { continue }
            // A small track can show the same pictures millions of times.
            guard cues.reduce(0, { $0 + $1.text.utf8.count + 40 }) < limit else {
                tooLarge.insert(stream.index)
                continue
            }
            let url = folder().appendingPathComponent("read-\(stream.index).srt")
            try Data(TextSubtitles.srt(cues).utf8).write(to: url, options: .atomic)
            subtitles[stream.index] = url
        }
        progress(1)
        return (subtitles, tooLarge)
    }

    // Asking takes a moment, and the window asks often.
    private static let accurateLanguages = supportedLanguages(.accurate)
    private static let fastLanguages = supportedLanguages(.fast)
    private static func supportedLanguages(_ level: VNRequestTextRecognitionLevel) -> [String] {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = level
        return (try? request.supportedRecognitionLanguages()) ?? []
    }

    /// Vision's names for the language a track says it is in. Empty when it does not say: Vision then expects
    /// English. Nil when Vision cannot read that language.
    static func recognitionLanguages(for tag: String?, level: VNRequestTextRecognitionLevel) -> [String]? {
        guard let tag, let code = Locale(identifier: tag).languageCode, !["und", "mul", "mis", "zxx"].contains(code) else { return [] }
        // Matroska uses three-letter codes and, for some languages, the older bibliographic ones.
        let bibliographic = [
            "fre": "fr", "ger": "de", "chi": "zh", "cze": "cs", "dut": "nl", "gre": "el", "ice": "is", "rum": "ro", "slo": "sk"
        ]
        let wanted = bibliographic[code] ?? Locale.canonicalLanguageIdentifier(from: code)
        let supported = level == .fast ? fastLanguages : accurateLanguages
        // "nb" and "nn" are the two written forms of Norwegian, "no".
        let names = ["nb", "nn", "no"].contains(wanted) ? [wanted, "no", "nb"] : [wanted]
        let languages = supported.filter { language in names.contains { language == $0 || language.hasPrefix($0 + "-") } }
        return languages.isEmpty ? nil : languages
    }

    static func parse(
        data: Data,
        isCancelled: () -> Bool,
        emit: (RenderedFrame) throws -> Void
    ) throws {
        let bytes = data
        var offset = bytes.startIndex
        var segmentCount = 0
        var palettes: [Int: [Int: PaletteEntry]] = [:]
        var objects: [Int: BitmapObject] = [:]
        var objectOrder: [Int] = []
        var objectBytes = 0
        let maximumObjectBytes = 64 * 1024 * 1024
        var pendingTime: Double?
        var pendingPaletteID = 0
        var pendingComposition: [CompositionObject] = []

        while offset + 13 <= bytes.count {
            segmentCount += 1
            if segmentCount % 256 == 0, isCancelled() {
                throw ConverterError.cancelled
            }
            guard bytes[offset] == 0x50, bytes[offset + 1] == 0x47 else { offset += 1; continue }
            let pts = UInt64(
                UInt32(bytes[offset + 2]) << 24 |
                UInt32(bytes[offset + 3]) << 16 |
                UInt32(bytes[offset + 4]) << 8 |
                UInt32(bytes[offset + 5])
            )
            let type = bytes[offset + 10]
            let length = Int(UInt16(bytes[offset + 11]) << 8 | UInt16(bytes[offset + 12]))
            let start = offset + 13
            guard start + length <= bytes.count else { break }
            let segment = Array(bytes[start..<(start + length)])
            offset = start + length

            switch type {
            case 0x14 where segment.count >= 2:
                let paletteID = Int(segment[0])
                var entries = palettes[paletteID] ?? [:]
                var index = 2
                while index + 4 < segment.count {
                    let entryID = Int(segment[index])
                    let y = Double(segment[index + 1])
                    let cr = Double(segment[index + 2]) - 128
                    let cb = Double(segment[index + 3]) - 128
                    entries[entryID] = PaletteEntry(
                        red: UInt8(max(0, min(255, y + 1.402 * cr))),
                        green: UInt8(max(0, min(255, y - 0.34414 * cb - 0.71414 * cr))),
                        blue: UInt8(max(0, min(255, y + 1.772 * cb))),
                        alpha: segment[index + 4]
                    )
                    index += 5
                }
                palettes[paletteID] = entries

            case 0x15 where segment.count >= 4:
                let objectID = Int(readUInt16(segment, 0))
                let first = (segment[3] & 0x80) != 0
                let rleStart = first ? 11 : 4
                guard segment.count >= rleStart else { continue }
                if first {
                    let width = Int(readUInt16(segment, 7))
                    let height = Int(readUInt16(segment, 9))
                    guard
                        width > 0, height > 0,
                        width <= 4096, height <= 2160,
                        width * height <= 8_847_360
                    else { continue }
                    if let previous = objects[objectID] { objectBytes -= previous.rle.count }
                    let rle = Data(segment[rleStart..<segment.count])
                    objects[objectID] = BitmapObject(width: width, height: height, rle: rle)
                    objectBytes += rle.count
                    objectOrder.removeAll { $0 == objectID }
                    objectOrder.append(objectID)
                } else if objects[objectID] != nil {
                    // In place: a copy of the whole picture for every few bytes could take hours.
                    objects[objectID]?.rle.append(contentsOf: segment[rleStart..<segment.count])
                    objectBytes += segment.count - rleStart
                }
                while objectBytes > maximumObjectBytes, objectOrder.count > 1 {
                    let victim = objectOrder.removeFirst()
                    guard victim != objectID, let removed = objects.removeValue(forKey: victim) else { continue }
                    objectBytes -= removed.rle.count
                }
                if objectBytes > maximumObjectBytes, let removed = objects.removeValue(forKey: objectID) {
                    objectBytes -= removed.rle.count
                    objectOrder.removeAll { $0 == objectID }
                }

            case 0x16 where segment.count >= 11:
                let compositionState = segment[7]
                if (compositionState & 0x80) != 0 {
                    objects.removeAll(keepingCapacity: true)
                    objectOrder.removeAll(keepingCapacity: true)
                    objectBytes = 0
                }
                pendingTime = Double(pts) / 90_000
                pendingPaletteID = Int(segment[9])
                pendingComposition = []
                // The format allows two. More would let a few bytes cost a lot of drawing.
                let count = min(Int(segment[10]), 2)
                var index = 11
                for _ in 0..<count where index + 7 < segment.count {
                    let flags = segment[index + 3]
                    let cropped = (flags & 0x80) != 0 && index + 15 < segment.count
                    pendingComposition.append(CompositionObject(
                        id: Int(readUInt16(segment, index)),
                        x: Int(readUInt16(segment, index + 4)),
                        y: Int(readUInt16(segment, index + 6)),
                        cropX: cropped ? Int(readUInt16(segment, index + 8)) : 0,
                        cropY: cropped ? Int(readUInt16(segment, index + 10)) : 0,
                        cropWidth: cropped ? Int(readUInt16(segment, index + 12)) : nil,
                        cropHeight: cropped ? Int(readUInt16(segment, index + 14)) : nil
                    ))
                    index += cropped ? 16 : 8
                }

            case 0x80:
                if let time = pendingTime {
                    let palette = palettes[pendingPaletteID] ?? palettes.values.first ?? [:]
                    if isCancelled() { throw ConverterError.cancelled }
                    // Without a pool of its own, every picture would stay in memory until the end of the track.
                    try autoreleasepool {
                        let rendered = render(composition: pendingComposition, objects: objects, palette: palette)
                        try emit(RenderedFrame(time: time, image: rendered?.image, signature: rendered?.signature))
                    }
                }
                pendingTime = nil
                pendingComposition = []

            default:
                continue
            }
        }
    }

    private static func countDisplaySets(in data: Data) -> Int {
        var offset = data.startIndex
        var count = 0
        while offset + 13 <= data.endIndex {
            guard data[offset] == 0x50, data[offset + 1] == 0x47 else { offset += 1; continue }
            let type = data[offset + 10]
            let length = Int(UInt16(data[offset + 11]) << 8 | UInt16(data[offset + 12]))
            let next = offset + 13 + length
            guard next <= data.endIndex else { break }
            if type == 0x80 { count += 1 }
            offset = next
        }
        return max(count, 1)
    }

    private static func render(
        composition: [CompositionObject],
        objects: [Int: BitmapObject],
        palette: [Int: PaletteEntry]
    ) -> (image: CGImage, signature: UInt64)? {
        let visible = composition.compactMap { item -> RenderPart? in
            guard let object = objects[item.id], object.width > 0, object.height > 0 else { return nil }
            let sourceX = min(max(item.cropX, 0), object.width)
            let sourceY = min(max(item.cropY, 0), object.height)
            let requestedWidth = item.cropWidth ?? object.width
            let requestedHeight = item.cropHeight ?? object.height
            let visibleWidth = min(max(requestedWidth, 0), object.width - sourceX)
            let visibleHeight = min(max(requestedHeight, 0), object.height - sourceY)
            guard visibleWidth > 0, visibleHeight > 0 else { return nil }
            return RenderPart(
                item: item,
                object: object,
                sourceX: sourceX,
                sourceY: sourceY,
                width: visibleWidth,
                height: visibleHeight
            )
        }
        guard !visible.isEmpty else { return nil }

        let padding = 8
        let minX = visible.map { $0.item.x }.min() ?? 0
        let minY = visible.map { $0.item.y }.min() ?? 0
        let maxX = visible.map { $0.item.x + $0.width }.max() ?? minX
        let maxY = visible.map { $0.item.y + $0.height }.max() ?? minY
        guard maxX - minX <= 4096, maxY - minY <= 2160 else { return nil }
        let width = maxX - minX + padding * 2
        let height = maxY - minY + padding * 2

        var rgba = [UInt8](repeating: 0, count: width * height * 4)
        for part in visible {
            decode(object: part.object) { y, columns, paletteIndex in
                guard
                    y >= part.sourceY, y < part.sourceY + part.height,
                    let color = palette[Int(paletteIndex)]
                else { return }
                let first = max(columns.lowerBound, part.sourceX)
                let end = min(columns.upperBound, part.sourceX + part.width)
                guard first < end else { return }
                let py = part.item.y - minY + padding + (y - part.sourceY)
                for x in first..<end {
                    let px = part.item.x - minX + padding + (x - part.sourceX)
                    let target = (py * width + px) * 4
                    rgba[target] = color.red
                    rgba[target + 1] = color.green
                    rgba[target + 2] = color.blue
                    rgba[target + 3] = color.alpha
                }
            }
        }

        guard let image = makeImage(rgba: rgba, width: width, height: height) else { return nil }
        var signature: UInt64 = 14_695_981_039_346_656_037
        signature = (signature ^ UInt64(width)) &* 1_099_511_628_211
        signature = (signature ^ UInt64(height)) &* 1_099_511_628_211
        for byte in rgba { signature = (signature ^ UInt64(byte)) &* 1_099_511_628_211 }
        return (image, signature)
    }

    private static func recognizeAll(
        images: [UInt64: CGImage],
        languages: [String],
        level: VNRequestTextRecognitionLevel,
        progress: @escaping (Double) -> Void,
        isCancelled: @escaping () -> Bool
    ) throws -> [UInt64: String] {
        guard !images.isEmpty else { return [:] }
        let queue = OperationQueue()
        queue.qualityOfService = .userInitiated
        queue.maxConcurrentOperationCount = min(4, max(2, ProcessInfo.processInfo.activeProcessorCount / 2))
        let lock = NSLock()
        let entries = Array(images)
        var results: [UInt64: String] = [:]
        var firstError: Error?
        var completed = 0
        var lastReported = 0.0

        for (signature, image) in entries {
            queue.addOperation {
                guard !isCancelled() else { return }
                do {
                    let text = try recognize(image: image, languages: languages, level: level)
                    lock.lock()
                    results[signature] = text
                    completed += 1
                    let fraction = Double(completed) / Double(entries.count)
                    let shouldReport = fraction - lastReported >= 0.002 || completed == entries.count
                    if shouldReport {
                        lastReported = fraction
                        progress(fraction)
                    }
                    lock.unlock()
                } catch {
                    lock.lock()
                    if firstError == nil { firstError = error }
                    queue.cancelAllOperations()
                    lock.unlock()
                }
            }
        }
        queue.waitUntilAllOperationsAreFinished()
        guard !isCancelled() else { throw ConverterError.cancelled }
        if let firstError { throw ConverterError.ocrFailed("macOS could not recognize the text: \(firstError.localizedDescription)") }
        return results
    }

    private static func recognize(image: CGImage, languages: [String], level: VNRequestTextRecognitionLevel) throws -> String {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = level
        request.usesLanguageCorrection = true
        if !languages.isEmpty { request.recognitionLanguages = languages }
        try VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
        let text = (request.results ?? [])
            .sorted { $0.boundingBox.minY > $1.boundingBox.minY }
            .compactMap { $0.topCandidates(1).first?.string }
            .joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return TextSubtitles.literal(String(text.unicodeScalars.prefix(TextSubtitles.maximumTextLength)))
    }

    /// Hands over each run of equal pixels. Runs are cut off at the picture's edge: a few hostile bytes can
    /// claim millions of pixels.
    private static func decode(object: BitmapObject, run handle: (_ y: Int, _ columns: Range<Int>, _ color: UInt8) -> Void) {
        let data = [UInt8](object.rle)
        var index = 0
        var x = 0
        var y = 0
        while index < data.count, y < object.height {
            var color = data[index]
            var length = 1
            index += 1
            if color == 0 {
                guard index < data.count else { break }
                let code = data[index]
                index += 1
                if code == 0 {
                    x = 0
                    y += 1
                    continue
                }
                length = Int(code & 0x3f)
                if (code & 0x40) != 0, index < data.count {
                    length = (length << 8) | Int(data[index])
                    index += 1
                }
                if (code & 0x80) != 0, index < data.count {
                    color = data[index]
                    index += 1
                }
            }
            let end = min(x + length, object.width)
            if x < end { handle(y, x..<end, color) }
            x = end
        }
    }

    private static func makeImage(rgba: [UInt8], width: Int, height: Int) -> CGImage? {
        guard let provider = CGDataProvider(data: Data(rgba) as CFData) else { return nil }
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                       bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }

    static func makeCues(from frames: [Frame]) -> [TextSubtitles.Cue] {
        var cues: [TextSubtitles.Cue] = []
        for (index, frame) in frames.enumerated() where !frame.text.isEmpty {
            let start = Int(frame.time * 1000)
            // Pictures from before the start of a cut film all come at zero. Only the last of them is still shown then.
            if start == 0, index + 1 < frames.count, frames[index + 1].time == 0 { continue }
            let next = index + 1 < frames.count ? Int(frames[index + 1].time * 1000) : start + 5000
            let end = max(start + 250, next)
            if let last = cues.last, last.text == frame.text, start <= last.end + 200 {
                cues[cues.count - 1].end = end
            } else {
                cues.append(TextSubtitles.Cue(start: start, end: end, text: frame.text))
            }
        }
        return cues
    }

    private static func readUInt16(_ bytes: [UInt8], _ offset: Int) -> UInt16 {
        UInt16(bytes[offset]) << 8 | UInt16(bytes[offset + 1])
    }
}
