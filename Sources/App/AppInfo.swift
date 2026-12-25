import Foundation

/// The app's name and links, read from Info.plist. App/app.conf is the one place that sets them.
enum AppInfo {
    static let name = value("CFBundleName") ?? "MKV to MP4"
    static let version = value("CFBundleShortVersionString") ?? "0.0.0"
    static let repository = value("ProjectRepositoryURL").flatMap(URL.init(string:))

    private static func value(_ key: String) -> String? {
        Bundle.main.object(forInfoDictionaryKey: key) as? String
    }
}
