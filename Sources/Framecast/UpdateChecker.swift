import AppKit

/// Tells people when a newer Framecast is on GitHub Releases. Checks at most once a day,
/// shortly after launch, and on demand from the Framecast menu. It only reads the public
/// "latest release" page: nothing about the person or their recordings is sent.
@MainActor
final class UpdateChecker {
    static let shared = UpdateChecker()

    static let repository = "Rishit30G/framecast"
    private let latestURL = URL(string: "https://api.github.com/repos/\(UpdateChecker.repository)/releases/latest")!
    private let releasesPage = URL(string: "https://github.com/\(UpdateChecker.repository)/releases/latest")!

    private enum Keys {
        static let lastCheck = "updates.lastCheck"
        static let skipped = "updates.skippedVersion"
        static let automatic = "updates.automatic"
    }

    struct Release {
        let version: String
        let notes: String
        let page: URL
        let download: URL?
    }

    /// The version of this copy of the app, e.g. "0.2.0".
    static var currentVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
    }

    var automaticChecks: Bool {
        get { UserDefaults.standard.object(forKey: Keys.automatic) as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: Keys.automatic) }
    }

    /// Called at launch. `canInterrupt` should be false while recording.
    func checkInBackground(canInterrupt: @escaping () -> Bool) {
        guard automaticChecks else { return }
        if let last = UserDefaults.standard.object(forKey: Keys.lastCheck) as? Date,
           Date().timeIntervalSince(last) < 20 * 60 * 60 { return }
        Task {
            try? await Task.sleep(nanoseconds: 8_000_000_000)   // let the app settle first
            guard let release = try? await fetchLatest() else { return }
            UserDefaults.standard.set(Date(), forKey: Keys.lastCheck)
            guard Self.isNewer(release.version, than: Self.currentVersion),
                  UserDefaults.standard.string(forKey: Keys.skipped) != release.version,
                  canInterrupt() else { return }
            present(release, manual: false)
        }
    }

    /// "Check for Updates…" in the menu: always answers, even when up to date.
    func checkNow() {
        Task {
            do {
                let release = try await fetchLatest()
                UserDefaults.standard.set(Date(), forKey: Keys.lastCheck)
                if Self.isNewer(release.version, than: Self.currentVersion) {
                    present(release, manual: true)
                } else {
                    let alert = NSAlert()
                    alert.messageText = "You're up to date"
                    alert.informativeText = "Framecast \(Self.currentVersion) is the latest version."
                    alert.runModal()
                }
            } catch {
                let alert = NSAlert()
                alert.messageText = "Couldn't check for updates"
                alert.informativeText = "Check your internet connection and try again, or visit the releases page."
                alert.addButton(withTitle: "OK")
                alert.addButton(withTitle: "Open Releases Page")
                if alert.runModal() == .alertSecondButtonReturn { NSWorkspace.shared.open(releasesPage) }
            }
        }
    }

    private func present(_ release: Release, manual: Bool) {
        let alert = NSAlert()
        alert.messageText = "Framecast \(release.version) is available"
        var info = "You have \(Self.currentVersion)."
        let notes = Self.plainText(release.notes)
        if !notes.isEmpty { info += "\n\nWhat's new:\n" + String(notes.prefix(600)) + (notes.count > 600 ? "…" : "") }
        info += "\n\nDownload the new version, open the .dmg and drag Framecast to Applications, replacing the old one. Your recordings are kept."
        alert.informativeText = info
        alert.addButton(withTitle: "Download")
        alert.addButton(withTitle: "Later")
        if !manual { alert.addButton(withTitle: "Skip This Version") }
        alert.showsSuppressionButton = !manual
        alert.suppressionButton?.title = "Don't check automatically"
        let answer = alert.runModal()
        if alert.suppressionButton?.state == .on { automaticChecks = false }
        switch answer {
        case .alertFirstButtonReturn: NSWorkspace.shared.open(release.download ?? release.page)
        case .alertThirdButtonReturn: UserDefaults.standard.set(release.version, forKey: Keys.skipped)
        default: break
        }
    }

    private func fetchLatest() async throws -> Release {
        var request = URLRequest(url: latestURL, timeoutInterval: 15)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("Framecast/\(Self.currentVersion)", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tag = json["tag_name"] as? String else { throw URLError(.badServerResponse) }
        let assets = json["assets"] as? [[String: Any]] ?? []
        let dmg = assets.first { ($0["name"] as? String)?.lowercased().hasSuffix(".dmg") == true }
        return Release(
            version: tag.hasPrefix("v") ? String(tag.dropFirst()) : tag,
            notes: json["body"] as? String ?? "",
            page: (json["html_url"] as? String).flatMap(URL.init(string:)) ?? releasesPage,
            download: (dmg?["browser_download_url"] as? String).flatMap(URL.init(string:)))
    }

    /// Release notes are Markdown; the alert shows plain text.
    nonisolated static func plainText(_ markdown: String) -> String {
        markdown
            .replacingOccurrences(of: "**", with: "")
            .replacingOccurrences(of: "__", with: "")
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { line -> String in
                var l = String(line)
                while l.hasPrefix("#") { l.removeFirst() }
                if l.hasPrefix("- ") || l.hasPrefix("* ") { l = "• " + l.dropFirst(2) }
                return l.trimmingCharacters(in: .whitespaces)
            }
            .joined(separator: "\n")
            .replacingOccurrences(of: "\n\n\n", with: "\n\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Compares dotted versions numerically: 0.10.0 is newer than 0.9.2.
    nonisolated static func isNewer(_ candidate: String, than current: String) -> Bool {
        func parts(_ v: String) -> [Int] {
            v.split(whereSeparator: { $0 == "." || $0 == "-" }).map { Int($0.prefix(while: \.isNumber)) ?? 0 }
        }
        let a = parts(candidate), b = parts(current)
        for i in 0..<max(a.count, b.count) {
            let x = i < a.count ? a[i] : 0, y = i < b.count ? b[i] : 0
            if x != y { return x > y }
        }
        return false
    }
}
