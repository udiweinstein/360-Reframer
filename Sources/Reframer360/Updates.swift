import AppKit
import Foundation

/// App identity, feedback and "is this the latest version?" checks against GitHub Releases.
enum AppInfo {
    static let name = "360 Reframer"
    static let repo = "udiweinstein/360-Reframer"
    static let releasesPage = URL(string: "https://github.com/\(repo)/releases")!
    static let issuesPage = URL(string: "https://github.com/\(repo)/issues")!
    static let latestReleaseAPI = URL(string: "https://api.github.com/repos/\(repo)/releases/latest")!

    static var version: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
    }

    /// Where feedback goes: the "FeedbackEmail" key of Info.plist.
    static var feedbackAddress: String? {
        let s = (Bundle.main.object(forInfoDictionaryKey: "FeedbackEmail") as? String)?
            .trimmingCharacters(in: .whitespaces)
        return (s?.contains("@") == true) ? s : nil
    }

    static var macOSVersion: String {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        return "\(v.majorVersion).\(v.minorVersion).\(v.patchVersion)"
    }

    /// Opens a new e-mail with the app and macOS versions filled in
    /// (falls back to GitHub Issues when no address is configured).
    static func sendFeedback() {
        guard let address = feedbackAddress else {
            NSWorkspace.shared.open(issuesPage)
            return
        }
        var c = URLComponents()
        c.scheme = "mailto"
        c.path = address
        c.queryItems = [
            URLQueryItem(name: "subject", value: "\(name) \(version) – Feedback"),
            URLQueryItem(name: "body", value: "\n\n\n—\n\(name) \(version) · macOS \(macOSVersion)"),
        ]
        if let url = c.url, NSWorkspace.shared.open(url) { return }
        // No mail app set up: offer to copy the address instead.
        let a = NSAlert()
        a.messageText = "No e-mail app is set up"
        a.informativeText = "Send your feedback to \(address)."
        a.addButton(withTitle: "Copy Address")
        a.addButton(withTitle: "Cancel")
        if a.runModal() == .alertFirstButtonReturn {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(address, forType: .string)
        }
    }
}

final class UpdateChecker: ObservableObject {
    static let shared = UpdateChecker()

    private let autoKey = "checkForUpdatesAutomatically"
    private let lastCheckKey = "lastUpdateCheck"
    private let skippedKey = "skippedUpdateVersion"

    /// Check once a day when the app starts (on by default).
    @Published var automatic: Bool {
        didSet { UserDefaults.standard.set(automatic, forKey: autoKey) }
    }
    @Published private(set) var isChecking = false

    private init() {
        automatic = UserDefaults.standard.object(forKey: autoKey) as? Bool ?? true
    }

    struct Release: Decodable {
        let tag_name: String
        let html_url: String
        let draft: Bool?
        let prerelease: Bool?
    }

    /// Called at launch: checks at most once a day and stays silent unless a newer version exists.
    func checkOnLaunch() {
        guard automatic else { return }
        if let last = UserDefaults.standard.object(forKey: lastCheckKey) as? Date,
           Date().timeIntervalSince(last) < 24 * 3600 { return }
        check(userInitiated: false)
    }

    /// Menu command: always reports the result.
    func checkNow() { check(userInitiated: true) }

    private func check(userInitiated: Bool) {
        guard !isChecking else { return }
        isChecking = true
        var req = URLRequest(url: AppInfo.latestReleaseAPI, timeoutInterval: 15)
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        URLSession.shared.dataTask(with: req) { data, response, error in
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            let release = data.flatMap { try? JSONDecoder().decode(Release.self, from: $0) }
            DispatchQueue.main.async {
                self.isChecking = false
                guard error == nil, status == 200, let release, release.draft != true, release.prerelease != true else {
                    if userInitiated {
                        self.alert("Could not check for updates",
                                   "Check your internet connection and try again, or visit the releases page.",
                                   buttons: ["OK", "Open Releases Page"]) { if $0 == 1 { NSWorkspace.shared.open(AppInfo.releasesPage) } }
                    }
                    return
                }
                UserDefaults.standard.set(Date(), forKey: self.lastCheckKey)
                self.handle(release, userInitiated: userInitiated)
            }
        }.resume()
    }

    private func handle(_ r: Release, userInitiated: Bool) {
        let latest = Self.clean(r.tag_name)
        let current = AppInfo.version
        guard Self.compare(latest, current) == .orderedDescending else {
            if userInitiated {
                alert("You’re up to date", "\(AppInfo.name) \(current) is the latest version.", buttons: ["OK"]) { _ in }
            }
            return
        }
        if !userInitiated, UserDefaults.standard.string(forKey: skippedKey) == latest { return }
        let page = URL(string: r.html_url) ?? AppInfo.releasesPage
        var buttons = ["Download", "Later"]
        if !userInitiated { buttons.append("Skip This Version") }
        alert("\(AppInfo.name) \(latest) is available",
              "You have version \(current). Download the new version from GitHub, open the DMG and drag the app to Applications.",
              buttons: buttons) { i in
            switch i {
            case 0: NSWorkspace.shared.open(page)
            case 2: UserDefaults.standard.set(latest, forKey: self.skippedKey)
            default: break
            }
        }
    }

    /// Shows the alert as a sheet on the main window (so playback and loading keep going), else modal.
    private func alert(_ title: String, _ text: String, buttons: [String], then: @escaping (Int) -> Void) {
        let a = NSAlert()
        a.messageText = title
        a.informativeText = text
        buttons.forEach { a.addButton(withTitle: $0) }
        let index = { (r: NSApplication.ModalResponse) in r.rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue }
        if let w = NSApp.mainWindow ?? NSApp.windows.first(where: { $0.isVisible && $0.canBecomeMain }),
           w.attachedSheet == nil {
            a.beginSheetModal(for: w) { then(index($0)) }
        } else {
            then(index(a.runModal()))
        }
    }

    /// "v1.2" -> "1.2"
    static func clean(_ tag: String) -> String {
        tag.trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: "vV"))
    }

    /// Numeric version comparison: 1.10 > 1.9, 1.0 == 1.0.0.
    static func compare(_ a: String, _ b: String) -> ComparisonResult {
        let pa = a.split(separator: ".").map { Int($0.prefix { $0.isNumber }) ?? 0 }
        let pb = b.split(separator: ".").map { Int($0.prefix { $0.isNumber }) ?? 0 }
        for i in 0..<max(pa.count, pb.count) {
            let x = i < pa.count ? pa[i] : 0, y = i < pb.count ? pb[i] : 0
            if x != y { return x < y ? .orderedAscending : .orderedDescending }
        }
        return .orderedSame
    }
}
