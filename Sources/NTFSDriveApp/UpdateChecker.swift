import AppKit
import Combine
import Foundation

struct GitHubReleaseInfo: Decodable {
    let tag_name: String
    let name: String?
    let body: String?
    let html_url: String
    let assets: [Asset]?

    struct Asset: Decodable {
        let name: String
        let browser_download_url: String
    }
}

@MainActor
final class UpdateChecker: ObservableObject {
    static let repoSlug = "creatorjosephkr/NTFS-Drive"

    @Published var isChecking = false
    @Published var availableVersion: String? = nil
    @Published var releaseNotes: String = ""
    @Published var downloadURL: URL? = nil
    @Published var showUpdateAlert = false
    @Published var lastCheckMessage: String? = nil

    var currentVersion: String {
        (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "1.0.0"
    }

    func checkForUpdates(manual: Bool = false) {
        guard !isChecking else { return }
        isChecking = true
        if manual {
            lastCheckMessage = nil
        }

        let urlStr = "https://api.github.com/repos/\(Self.repoSlug)/releases/latest"
        guard let url = URL(string: urlStr) else {
            isChecking = false
            return
        }

        var req = URLRequest(url: url, timeoutInterval: 10)
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        req.setValue("NTFSDrive/\(currentVersion)", forHTTPHeaderField: "User-Agent")

        Task {
            do {
                let (data, response) = try await URLSession.shared.data(for: req)
                guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                    self.isChecking = false
                    if manual {
                        self.lastCheckMessage = "릴리즈 정보를 불러올 수 없습니다."
                    }
                    return
                }

                let release = try JSONDecoder().decode(GitHubReleaseInfo.self, from: data)
                let latest = Self.normalizeVersion(release.tag_name)
                let current = Self.normalizeVersion(self.currentVersion)

                self.isChecking = false
                if Self.isNewer(latest, than: current) {
                    self.availableVersion = latest
                    self.releaseNotes = release.body ?? ""
                    if let dmgAsset = release.assets?.first(where: { $0.name.lowercased().hasSuffix(".dmg") }),
                       let dmgURL = URL(string: dmgAsset.browser_download_url) {
                        self.downloadURL = dmgURL
                    } else {
                        self.downloadURL = URL(string: release.html_url)
                    }
                    self.showUpdateAlert = true
                } else if manual {
                    self.lastCheckMessage = "현재 최신 버전(v\(current))을 사용 중입니다."
                }
            } catch {
                self.isChecking = false
                if manual {
                    self.lastCheckMessage = "업데이트 확인 실패: \(error.localizedDescription)"
                }
            }
        }
    }

    func openDownloadPage() {
        if let url = downloadURL {
            NSWorkspace.shared.open(url)
        } else if let url = URL(string: "https://github.com/\(Self.repoSlug)/releases/latest") {
            NSWorkspace.shared.open(url)
        }
    }

    private static func normalizeVersion(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "^[vV]", with: "", options: .regularExpression)
    }

    private static func isNewer(_ latest: String, than current: String) -> Bool {
        let a = latest.split(separator: ".").map { Int($0) ?? 0 }
        let b = current.split(separator: ".").map { Int($0) ?? 0 }
        let count = max(a.count, b.count)
        for i in 0..<count {
            let av = i < a.count ? a[i] : 0
            let bv = i < b.count ? b[i] : 0
            if av != bv { return av > bv }
        }
        return false
    }
}
