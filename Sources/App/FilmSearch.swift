import Foundation

/// Finds the films in what was dropped or chosen. A folder stands for the films directly in it: the folders inside it
/// often hold samples and extras, and searching a whole disk could take minutes.
struct FilmSearch {
    private(set) var films: [URL] = []
    /// How many things were neither a film nor a folder.
    private(set) var others = 0
    /// Films in folders that were left out, because they have an MP4 already.
    private(set) var withMP4: [URL] = []
    /// The names of folders without films.
    private(set) var empty: [String] = []
    /// The names of folders that could not be read.
    private(set) var unreadable: [String] = []

    /// Reads the folders, which can take a while on a network disk. `made`: films that were converted, and where their MP4s went.
    init(_ urls: [URL], made: [URL: URL] = [:]) {
        for url in urls {
            if Self.isFilm(url) { films.append(url) } else if Self.isFolder(url) { search(url, made: made) } else { others += 1 }
        }
        guard !withMP4.isEmpty else { return }
        // A film that was dropped together with its folder is added all the same.
        forget(Set(films.map(\.standardizedFileURL)))
    }

    /// Films that are in the window already are not left out.
    mutating func forget(_ listed: Set<URL>) { withMP4.removeAll { listed.contains($0.standardizedFileURL) } }

    static func isFilm(_ url: URL) -> Bool {
        url.pathExtension.lowercased() == "mkv" && (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == false
    }

    /// Not an app or another folder that Finder shows as a file, and not a link.
    static func isFolder(_ url: URL) -> Bool {
        guard (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else { return false }
        // Takes longer to find out, which counts when thousands of files are dragged.
        return (try? url.resourceValues(forKeys: [.isPackageKey]).isPackage) != true
    }

    private mutating func search(_ folder: URL, made: [URL: URL]) {
        // On some disks macOS keeps a hidden "._" file next to every film, with the same ending.
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: [.isDirectoryKey], options: .skipsHiddenFiles
        ) else { return unreadable.append(FileManager.default.displayName(atPath: folder.path)) }
        let all = files.filter(Self.isFilm)
        if all.isEmpty { empty.append(FileManager.default.displayName(atPath: folder.path)) }
        // Dropping a folder again goes on with the rest of it, instead of making a second MP4 of every film.
        let names = Set(files.map { $0.lastPathComponent.lowercased() })
        var rest: [URL] = []
        for film in all {
            let isBesideIt = names.contains(film.deletingPathExtension().lastPathComponent.lowercased() + ".mp4")
            // An MP4 that went to another folder counts as long as it is there.
            let isElsewhere = made[film.standardizedFileURL].map { FileManager.default.fileExists(atPath: $0.path) } == true
            if isBesideIt || isElsewhere { withMP4.append(film) } else { rest.append(film) }
        }
        // The order Finder shows: episode 2 comes before episode 10.
        films += rest.sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
    }
}
