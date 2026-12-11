import Foundation

/// Version, build number, and build date reported by SimpleVector (status bar, About sheet, `--version`).
/// Stamped into the bundle's `Info.plist` by `Scripts/bundle.sh`.
struct AppVersion: Equatable, CustomStringConvertible, Sendable {
    static let defaultVersion = "0.2.5"

    let version: String
    let build: String?
    let buildDate: String?

    init(version: String = Self.defaultVersion, build: String? = nil, buildDate: String? = nil) {
        self.version = version
        self.build = build
        self.buildDate = buildDate ?? Self.executableModificationDateString()
    }

    init(infoDictionary info: [String: Any]?) {
        func value(_ key: String) -> String? {
            guard let s = (info?[key] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !s.isEmpty, !s.hasPrefix("@") else { return nil }
            return s
        }
        self.init(
            version: value("CFBundleShortVersionString") ?? Self.defaultVersion,
            build: value("CFBundleVersion"),
            buildDate: value("CFBundleBuildDate")
        )
    }

    static let current = AppVersion(infoDictionary: Bundle.main.bundleIdentifier == "net.cieadrienm.simplevector" ? Bundle.main.infoDictionary : nil)

    static func executableModificationDateString() -> String? {
        guard let url = Bundle.main.executableURL,
              let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let date = attrs[.modificationDate] as? Date else { return nil }
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.dateFormat = "yyyy-MM-dd HH:mm"
        return df.string(from: date)
    }

    var description: String { build.map { "\(version) (\($0))" } ?? version }
    var shortLabel: String { "v\(description)" }
    var buildDateLabel: String {
        switch (build, buildDate) {
        case let (b?, d?): return "Build \(b) · \(d)"
        case let (nil, d?): return "Build · \(d)"
        case let (b?, nil): return "Build \(b)"
        case (nil, nil): return ""
        }
    }
    var cliLine: String {
        if let d = buildDate { return "SimpleVector \(description) — \(d)" }
        return "SimpleVector \(description)"
    }

    static func runIfRequested(arguments: [String] = CommandLine.arguments) {
        guard arguments.dropFirst().contains("--version") || arguments.dropFirst().contains("-v") else { return }
        print(current.cliLine)
        exit(0)
    }
}
