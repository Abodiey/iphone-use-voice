import Foundation

/// Version/build shown in Settings, the chat drawer, and the run log so it is
/// always obvious which sideloaded IPA is installed.
enum AppVersion {
    static var short: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
    }

    static var build: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?"
    }

    static var display: String { "\(short) (\(build))" }
}
