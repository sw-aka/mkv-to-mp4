import Foundation

/// Corrects what FFmpeg has no option for in a finished MP4. Only single bytes change, so everything stays in its place.
enum MP4Header {
    /// `subtitles` describes the subtitle tracks in the order of the file. FFmpeg turns on the first one if there is no default,
    /// and it has its own mark for forced lines, which Apple's players do not know.
    static func correct(_ file: URL, subtitles: [(isDefault: Bool, hasOnlyForcedLines: Bool)]) throws {
        try change(file) { changes(in: $0, subtitles: subtitles) }
    }

    static func change(_ file: URL, _ changes: ([UInt8]) -> [(at: Int, byte: UInt8)]) throws {
        let handle = try FileHandle(forUpdating: file)
        defer { try? handle.close() }
        // "+faststart" puts the header in front of the film.
        var start: UInt64 = 0
        while let head = try handle.read(upToCount: 8).map({ [UInt8]($0) }), head.count == 8, !head[4...].elementsEqual("mdat".utf8) {
            let size = number(head, 0)
            guard size >= 8 else { return }
            try handle.seek(toOffset: start)
            if head[4...].elementsEqual("moov".utf8) {
                let header = [UInt8](try handle.read(upToCount: size) ?? Data())
                guard header.count == size else { return }
                for (at, byte) in changes(header) {
                    try handle.seek(toOffset: start + UInt64(at))
                    try handle.write(contentsOf: [byte])
                }
                return
            }
            start += UInt64(size)
            try handle.seek(toOffset: start)
        }
    }

    private static func changes(in header: [UInt8], subtitles: [(isDefault: Bool, hasOnlyForcedLines: Bool)]) -> [(at: Int, byte: UInt8)] {
        var changes: [(at: Int, byte: UInt8)] = [], rest = subtitles[...]
        for track in boxes("trak", in: header, 8..<header.count) {
            guard
                let flags = box("tkhd", in: header, track), flags.count >= 4,
                let formats = box("mdia/minf/stbl/stsd", in: header, track), formats.count >= 28,
                // Chapters are a text track too, but of another format.
                header[(formats.lowerBound + 12)..<(formats.lowerBound + 16)].elementsEqual("tx3g".utf8),
                let subtitle = rest.popFirst()
            else { continue }
            // The lowest bit means that the track is on from the start.
            let at = flags.lowerBound + 3
            changes.append((at, header[at] & 0xFE | (subtitle.isDefault ? 1 : 0)))
            // The two highest bits mean that some and all lines are forced.
            let display = formats.lowerBound + 24
            if subtitle.hasOnlyForcedLines { changes.append((display, header[display] | 0xC0)) }
        }
        return changes
    }

    static func number(_ data: [UInt8], _ at: Int) -> Int { data[at..<(at + 4)].reduce(0) { $0 << 8 | Int($1) } }

    /// The contents of the first box that a path leads to.
    static func box(_ path: String, in data: [UInt8], _ range: Range<Int>) -> Range<Int>? {
        path.split(separator: "/").reduce(Optional(range)) { range, name in range.flatMap { boxes(name, in: data, $0).first } }
    }

    /// The contents of all boxes with this name directly inside a range.
    static func boxes(_ name: Substring, in data: [UInt8], _ range: Range<Int>) -> [Range<Int>] {
        var found: [Range<Int>] = [], at = range.lowerBound
        while at + 8 <= range.upperBound {
            let size = number(data, at)
            guard size >= 8, at + size <= range.upperBound else { break }
            if data[(at + 4)..<(at + 8)].elementsEqual(name.utf8) { found.append((at + 8)..<(at + size)) }
            at += size
        }
        return found
    }
}
