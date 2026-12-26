import Foundation

/// The temporary folders in use. One that is still listed when the app starts was left by a crash or a power cut.
enum WorkFolders {
    struct Entry {
        let path: String
        /// The number of the app's process that made the folder.
        let owner: pid_t
        /// The name of an empty file in the folder. Nobody else can know it, so it proves that this app made the folder.
        let mark: String
    }

    // One setting for each folder, so that two running copies of the app do not overwrite each other's list.
    private static let prefix = "WorkFolder "

    static var entries: [Entry] {
        UserDefaults.standard.dictionaryRepresentation().compactMap { key, value in
            guard key.hasPrefix(prefix), let values = value as? [String], values.count == 2, let owner = pid_t(values[0]) else { return nil }
            return Entry(path: String(key.dropFirst(prefix.count)), owner: owner, mark: values[1])
        }
    }

    static func add(_ folder: URL, owner: pid_t = getpid()) {
        let mark = UUID().uuidString
        guard FileManager.default.createFile(atPath: folder.appendingPathComponent(mark).path, contents: nil) else { return }
        UserDefaults.standard.set([String(owner), mark], forKey: prefix + folder.path)
    }

    static func remove(_ folder: HeldPlace) {
        // If its disk is gone, it stays listed for a later start.
        guard (try? FileManager.default.removeItem(at: folder.current)) != nil else { return }
        UserDefaults.standard.removeObject(forKey: prefix + folder.url.path)
    }

    /// Deletes what a conversion that was cut off has left. In doubt the folder stays: only files that a conversion writes
    /// are deleted, only beside our mark, and links are not followed.
    static func removeLeftovers() {
        for entry in entries {
            // Another copy of the app may be using it. If the number now belongs to some other program, a later start does this.
            if kill(entry.owner, 0) == 0 || errno == EPERM { continue }
            let folder = open(entry.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
            if folder >= 0 {
                defer { close(folder) }
                var mark = stat()
                if fstatat(folder, entry.mark, &mark, AT_SYMLINK_NOFOLLOW) == 0 {
                    for name in (try? FileManager.default.contentsOfDirectory(atPath: entry.path)) ?? [] where isOurs(name) {
                        unlinkat(folder, name, 0)
                    }
                    // The disk may not allow it now.
                    guard unlinkat(folder, entry.mark, 0) == 0 else { continue }
                    // Fails if there is anything else in the folder.
                    rmdir(entry.path)
                }
            } else if errno != ENOENT || !hasDisk(entry.path) {
                // Not allowed to look, or its disk is not connected.
                continue
            }
            UserDefaults.standard.removeObject(forKey: prefix + entry.path)
        }
    }

    /// False if the path is on a disk that is not connected, or if that is not certain. macOS shows other disks in /Volumes.
    static func hasDisk(_ path: String) -> Bool {
        let parts = path.split(separator: "/")
        guard parts.first == "Volumes", parts.count > 1 else { return true }
        var disk = stat(), volumes = stat()
        // An empty folder can stay behind where a disk was.
        return stat("/Volumes/\(parts[1])", &disk) == 0 && stat("/Volumes", &volumes) == 0 && disk.st_dev != volumes.st_dev
    }

    /// What Converter, TextSubtitles and PGSOCR write.
    private static func isOurs(_ name: String) -> Bool {
        name.range(of: #"^((output|formats)\.mp4|(track|read)-[0-9]+\.(srt|sup))$"#, options: .regularExpression) != nil
    }
}
