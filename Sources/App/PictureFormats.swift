import CoreMedia
import CoreVideo
import Foundation

/// The size, the colours and other properties of the picture can change on the way, as in recordings from television or in
/// films joined from parts. In an MKV the pictures themselves carry the new description. An MP4 needs all of them in its header,
/// or Apple's players stop at the first picture of another kind. FFmpeg writes them there if asked, with small mistakes.
enum PictureFormats {
    /// A description as the film has it, and for which layer of the picture it is. 3D films describe each layer.
    struct Format: Hashable {
        let layer: UInt8
        let bytes: [UInt8]
    }

    /// No real film has nearly as many. Someone could make one with a new description for each picture, to keep the app busy.
    private static let maximumCount = 64
    /// The same for everything that comes with them. FFmpeg writes a description for each of these, and reads no more than 1024.
    private static let maximumDescriptions = 512

    /// Finds the descriptions in a copy of the film that has nothing but them. Damaged ones cannot go into a header, and too many
    /// are not looked at one by one. `hasMore` is true then.
    static func found(in file: URL, isAV1: Bool = false, isCancelled: () -> Bool = { false }) throws -> (formats: Set<Format>, hasMore: Bool) {
        // Two hours of film have less than one megabyte, or some more if each picture stands on its own.
        guard let size = try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize else { return ([], false) }
        guard size < 256 * 1024 * 1024 else { return ([], true) }
        guard let data = (try? Data(contentsOf: file)).map({ [UInt8]($0) }) else { return ([], false) }
        // FFmpeg writes only one description of AV1, so all that can be done is to say so.
        if isAV1 { return ([], Set(pictures(in: data).flatMap { units(in: data, $0) }).count > 1) }
        guard let entry = entries(in: data).first else { return ([], false) }
        var formats = formats(in: data), damaged = 0
        let usual = parts(of: entry, in: data)
        // Those of one picture each, and nearly always the same ones
        var known: Set<ArraySlice<UInt8>> = []
        for (index, place) in pictures(in: data).enumerated() {
            if index % 256 == 0, isCancelled() { throw ConverterError.cancelled }
            guard known.insert(data[place]).inserted else { continue }
            let picture = parts(in: data, place)
            let new = picture.compactMap { format($0, isHEVC: entry.isHEVC) }.filter { !formats.contains($0) }
            guard !new.isEmpty else { continue }
            let kinds = Set(picture.map { kind($0, isHEVC: entry.isHEVC) })
            let all = usual.filter { !kinds.contains(kind($0, isHEVC: entry.isHEVC)) } + picture
            if description(all, isHEVC: entry.isHEVC) == nil { damaged += 1 } else { formats.formUnion(new) }
            guard formats.count + damaged <= maximumCount else { return ([], true) }
        }
        if areDifferent(formats), known.count > maximumDescriptions { return ([], true) }
        return (formats, damaged > 0)
    }

    /// Where the small copy has something for each picture.
    private static func pictures(in data: [UInt8]) -> [Range<Int>] {
        guard
            let moov = MP4Header.box("moov", in: data, 0..<data.count), let track = MP4Header.box("trak", in: data, moov),
            let sizes = MP4Header.box("mdia/minf/stbl/stsz", in: data, track), sizes.count >= 12,
            let content = MP4Header.box("mdat", in: data, 0..<data.count)
        else { return [] }
        let same = MP4Header.number(data, sizes.lowerBound + 4), count = MP4Header.number(data, sizes.lowerBound + 8)
        guard same > 0 || sizes.count >= 12 + 4 * count else { return [] }
        var pictures: [Range<Int>] = [], at = content.lowerBound
        for index in 0..<count {
            let end = at + (same > 0 ? same : MP4Header.number(data, sizes.lowerBound + 12 + 4 * index))
            guard end <= content.upperBound else { break }
            pictures.append(at..<end)
            at = end
        }
        return pictures
    }

    /// The pieces of one picture, each with its length in front.
    private static func parts(in data: [UInt8], _ picture: Range<Int>) -> [[UInt8]] {
        var parts: [[UInt8]] = [], at = picture.lowerBound
        while at + 4 < picture.upperBound {
            let next = at + 4 + MP4Header.number(data, at)
            guard next <= picture.upperBound else { break }
            parts.append(Array(data[(at + 4)..<next]))
            at = next
        }
        return parts
    }

    /// The pieces of one picture in AV1, where the length comes after one or two other bytes.
    private static func units(in data: [UInt8], _ picture: Range<Int>) -> [ArraySlice<UInt8>] {
        var units: [ArraySlice<UInt8>] = [], at = picture.lowerBound
        while at < picture.upperBound {
            let start = at, first = data[at]
            at += first & 4 != 0 ? 2 : 1
            guard first & 2 != 0 else { return units + [data[start..<picture.upperBound]] }
            var length = 0
            for place in 0..<4 {
                guard at < picture.upperBound else { return units }
                length |= Int(data[at] & 127) << (7 * place)
                at += 1
                if data[at - 1] & 128 == 0 { break }
            }
            guard at + length <= picture.upperBound else { return units }
            units.append(data[at..<(at + length)])
            at += length
        }
        return units
    }

    static func areDifferent(_ formats: Set<Format>) -> Bool { Set(formats.map(\.layer)).count < formats.count }

    /// Corrects the header of an MP4 with several descriptions. FFmpeg gives all of them the size, the shape of the pixels and the
    /// colours of the first one. And it only keeps descriptions with the pictures, where some are needed as well, if HEVC has a
    /// name that Apple's players do not accept. Returns the descriptions that the header has.
    static func correct(_ file: URL, isCancelled: () -> Bool = { false }) throws -> Set<Format> {
        var described: Set<Format> = []
        try MP4Header.change(file) { header in
            described = formats(in: header)
            return changes(in: header, isCancelled: isCancelled)
        }
        if isCancelled() { throw ConverterError.cancelled }
        return described
    }

    // MARK: Reading the header

    private typealias Entry = (content: Range<Int>, isHEVC: Bool)

    private static func entries(in data: [UInt8]) -> [Entry] {
        // A header alone has the size of its box in front as well.
        let isHeader = data.count > 8 && data[4..<8].elementsEqual("moov".utf8)
        let tracks = isHeader ? MP4Header.boxes("trak", in: data, 8..<data.count)
            : MP4Header.boxes("moov", in: data, 0..<data.count).flatMap { MP4Header.boxes("trak", in: data, $0) }
        return tracks.flatMap { track -> [Entry] in
            guard let list = MP4Header.box("mdia/minf/stbl/stsd", in: data, track), list.count > 8 else { return [] }
            let range = (list.lowerBound + 8)..<list.upperBound
            return MP4Header.boxes("avc1", in: data, range).map { ($0, false) }
                + ["hev1", "hvc1", "dvh1"].flatMap { MP4Header.boxes($0, in: data, range) }.map { ($0, true) }
        }.filter { $0.content.count > 78 }
    }

    private static func inside(_ entry: Entry) -> Range<Int> { (entry.content.lowerBound + 78)..<entry.content.upperBound }

    private static func formats(in data: [UInt8]) -> Set<Format> {
        Set(entries(in: data).flatMap { entry in parts(of: entry, in: data).compactMap { format($0, isHEVC: entry.isHEVC) } })
    }

    private static func kind(_ part: [UInt8], isHEVC: Bool) -> UInt8 { part.first.map { isHEVC ? $0 >> 1 & 63 : $0 & 31 } ?? 0 }

    /// Nil if it is something else, such as the settings for single pictures.
    private static func format(_ part: [UInt8], isHEVC: Bool) -> Format? {
        guard part.count > 4, kind(part, isHEVC: isHEVC) == (isHEVC ? 33 : 7) else { return nil }
        return Format(layer: isHEVC ? (part[0] & 1) << 5 | part[1] >> 3 : 0, bytes: part)
    }

    /// What a decoder has to know before the first picture, piece by piece.
    private static func parts(of entry: Entry, in data: [UInt8]) -> [[UInt8]] {
        guard let box = MP4Header.box(entry.isHEVC ? "hvcC" : "avcC", in: data, inside(entry)) else { return [] }
        var at = box.lowerBound + (entry.isHEVC ? 22 : 5), parts: [[UInt8]] = []
        func number(_ length: Int) -> Int {
            defer { at += length }
            return at + length <= box.upperBound ? data[at..<(at + length)].reduce(0) { $0 << 8 | Int($1) } : 0
        }
        func read(_ count: Int, _ isWanted: Bool = true) {
            for _ in 0..<count {
                let length = number(2)
                guard length > 0, at + length <= box.upperBound else { return at = box.upperBound }
                if isWanted { parts.append(Array(data[at..<(at + length)])) }
                at += length
            }
        }
        if entry.isHEVC {
            for _ in 0..<number(1) {
                let isWanted = (32...34).contains(number(1) & 63)
                read(number(2), isWanted)
            }
        } else {
            read(number(1) & 31)
            read(number(1))
        }
        return parts
    }

    // MARK: Correcting it

    private static func changes(in header: [UInt8], isCancelled: () -> Bool) -> [(at: Int, byte: UInt8)] {
        var changes: [(at: Int, byte: UInt8)] = []
        func write(_ value: Int, bytes: Int, at place: Int) {
            for index in 0..<bytes { changes.append((place + index, UInt8(truncatingIfNeeded: value >> (8 * (bytes - 1 - index))))) }
        }
        let entries = entries(in: header)
        guard let first = entries.first else { return [] }
        let usual = Set(parts(of: first, in: header).compactMap { format($0, isHEVC: first.isHEVC) })
        func isFullRange(_ description: CMFormatDescription?) -> Bool {
            description.flatMap { CMFormatDescriptionGetExtension($0, extensionKey: kCMFormatDescriptionExtension_FullRangeVideo) as? Bool } == true
        }
        let usualRange = isFullRange(description(parts(of: first, in: header), isHEVC: first.isHEVC))
        // A film can go back and forth between its formats very often.
        for (index, entry) in entries.enumerated() {
            if index % 256 == 0, isCancelled() { return [] }
            let start = entry.content.lowerBound, parts = parts(of: entry, in: header)
            if header[(start - 4)..<start].elementsEqual("hev1".utf8) { for (place, byte) in "hvc1".utf8.enumerated() { changes.append((start - 4 + place, byte)) } }
            // What FFmpeg says about the first format can come from the film's header, which counts more.
            guard
                Set(parts.compactMap { format($0, isHEVC: entry.isHEVC) }) != usual,
                let real = description(parts, isHEVC: entry.isHEVC)
            else { continue }
            let size = CMVideoFormatDescriptionGetDimensions(real)
            if MP4Header.number(header, start + 24) != Int(size.width) << 16 | Int(size.height) {
                write(Int(size.width), bytes: 2, at: start + 24)
                write(Int(size.height), bytes: 2, at: start + 26)
                if let shape = MP4Header.box("pasp", in: header, inside(entry)), shape.count >= 8 {
                    let pixel = CMFormatDescriptionGetExtension(real, extensionKey: kCMFormatDescriptionExtension_PixelAspectRatio) as? [CFString: Int]
                    write(pixel?[kCMFormatDescriptionKey_PixelAspectRatioHorizontalSpacing] ?? 1, bytes: 4, at: shape.lowerBound)
                    write(pixel?[kCMFormatDescriptionKey_PixelAspectRatioVerticalSpacing] ?? 1, bytes: 4, at: shape.lowerBound + 4)
                }
            }
            func text(_ key: CFString) -> CFString? {
                (CMFormatDescriptionGetExtension(real, extensionKey: key) as? String).map { $0 as CFString }
            }
            if
                let colours = MP4Header.box("colr", in: header, inside(entry)), colours.count >= 11,
                header[colours.lowerBound..<(colours.lowerBound + 4)].elementsEqual("nclx".utf8)
            {
                if
                    let primaries = text(kCMFormatDescriptionExtension_ColorPrimaries), let transfer = text(kCMFormatDescriptionExtension_TransferFunction),
                    let matrix = text(kCMFormatDescriptionExtension_YCbCrMatrix)
                {
                    write(Int(CVColorPrimariesGetIntegerCodePointForString(primaries)), bytes: 2, at: colours.lowerBound + 4)
                    write(Int(CVTransferFunctionGetIntegerCodePointForString(transfer)), bytes: 2, at: colours.lowerBound + 6)
                    write(Int(CVYCbCrMatrixGetIntegerCodePointForString(matrix)), bytes: 2, at: colours.lowerBound + 8)
                }
                // If the pictures say the same as before, or nothing, what the film's header says still counts.
                if isFullRange(real) != usualRange { write(isFullRange(real) ? 0x80 : 0, bytes: 1, at: colours.lowerBound + 10) }
            }
        }
        return changes
    }

    /// Lets macOS read a description.
    private static func description(_ parts: [[UInt8]], isHEVC: Bool) -> CMFormatDescription? {
        let sizes = parts.map(\.count)
        var description: CMFormatDescription?
        parts.flatMap { $0 }.withUnsafeBufferPointer { bytes in
            guard let base = bytes.baseAddress else { return }
            var at = 0
            let pointers = sizes.map { size -> UnsafePointer<UInt8> in
                defer { at += size }
                return base + at
            }
            if isHEVC {
                CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                    allocator: nil, parameterSetCount: sizes.count, parameterSetPointers: pointers, parameterSetSizes: sizes,
                    nalUnitHeaderLength: 4, extensions: nil, formatDescriptionOut: &description)
            } else {
                CMVideoFormatDescriptionCreateFromH264ParameterSets(
                    allocator: nil, parameterSetCount: sizes.count, parameterSetPointers: pointers, parameterSetSizes: sizes,
                    nalUnitHeaderLength: 4, formatDescriptionOut: &description)
            }
        }
        return description
    }
}
