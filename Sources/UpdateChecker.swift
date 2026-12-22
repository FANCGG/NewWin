import Foundation

/// 检查更新：只查 GitHub Releases 最新版（api.github.com）。
/// 静默检查（启动 6 秒后查一次，之后按设置周期 每天/每周/每月 只查一次）不弹窗、不打扰；
/// 查到有新版时设置窗口里出现「升级到 x.y.z」按钮和小红点，由用户点一下触发自动更新。
final class UpdateChecker {
    static let shared = UpdateChecker()

    // 更新源：GitHub Releases（仓库名只能是 ASCII）
    private static let ghOwner = "FANCGG"
    private static let ghRepo = "NewWin"

    static var releasesPage: String { "https://github.com/\(ghOwner)/\(ghRepo)/releases/latest" }
    static let pageURL = URL(string: releasesPage)!

    /// 更新接口（测试时可被环境变量覆盖）
    private static var ghAPI: String {
        ProcessInfo.processInfo.environment["NEWWIN_UPDATE_FEED"]
            ?? "https://api.github.com/repos/\(ghOwner)/\(ghRepo)/releases/latest"
    }

    private let d = UserDefaults.standard
    private let lock = NSLock()

    /// 测试/自检模式（NEWWIN_UPDATE_FEED 覆盖更新源，或 --check-update 命令行自检）：
    /// 结果只留在内存里，不读也不写 UserDefaults，避免假版本号污染正式安装。
    private let persistCache: Bool

    private(set) var latest = ""
    private(set) var downloadPath = ""      // 完整下载地址（GitHub Release 资产）
    private(set) var remoteSHA256 = ""      // "sha256:xxxx"，GitHub 会给
    private(set) var checking = false
    private(set) var lastCheckFailed = false
    private var checkedAt: TimeInterval = 0

    /// 版本号唯一来源：Info.plist（界面运行时读取，不硬编码）
    var current: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
    }

    var hasUpdate: Bool { Self.isNewer(latest, than: current) }

    var downloadURL: URL? {
        guard downloadPath.hasPrefix("http") else { return nil }
        return URL(string: downloadPath)
    }

    private init() {
        let args = CommandLine.arguments
        let hasFeedOverride = ProcessInfo.processInfo.environment["NEWWIN_UPDATE_FEED"] != nil
        let isCLICheck = args.contains("--check-update")
        persistCache = !hasFeedOverride && !isCLICheck

        guard persistCache else { return }
        latest = d.string(forKey: "update.latest") ?? ""
        downloadPath = d.string(forKey: "update.download") ?? ""
        remoteSHA256 = d.string(forKey: "update.sha256") ?? ""
        checkedAt = d.double(forKey: "update.checkedAt")
    }

    /// force = false 时按设置周期（每天 / 每周 / 每月）只查一次，周期内直接跳过。
    /// done 的参数：本次是否真的联网查了一次（缓存命中直接跳过时为 false）。
    func checkIfNeeded(force: Bool = false, done: ((Bool) -> Void)? = nil) {
        lock.lock()
        if checking { lock.unlock(); done?(false); return }
        if !force, checkedAt > 0 {
            let interval = SettingsStore.updateCheckInterval
            if Date() < interval.nextCheckDate(after: Date(timeIntervalSince1970: checkedAt)) {
                lock.unlock(); done?(false); return
            }
        }
        checking = true
        lock.unlock()
        notifyStateChanged()

        fetch(Self.ghAPI, timeout: 8) { [weak self] data in
            guard let self = self else { return }
            var ok = false
            if let data = data {
                ok = self.applyGitHub(data)
            }
            self.lock.lock()
            self.lastCheckFailed = !ok
            self.lock.unlock()
            self.finish(ok, done)
        }
    }

    private func finish(_ didCheck: Bool, _ done: ((Bool) -> Void)?) {
        lock.lock()
        checking = false
        checkedAt = Date().timeIntervalSince1970
        lock.unlock()
        if persistCache { d.set(checkedAt, forKey: "update.checkedAt") }
        notifyStateChanged()
        DispatchQueue.main.async { done?(didCheck) }
    }

    private func notifyStateChanged() {
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: .newWinUpdateStateChanged, object: nil)
        }
    }

    private func fetch(_ urlString: String, timeout: TimeInterval, done: @escaping (Data?) -> Void) {
        guard let url = URL(string: urlString) else { return done(nil) }
        var req = URLRequest(url: url)
        req.timeoutInterval = timeout
        req.cachePolicy = .reloadIgnoringLocalCacheData
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        URLSession.shared.dataTask(with: req) { data, resp, _ in
            if let http = resp as? HTTPURLResponse, http.statusCode != 200 { done(nil); return }
            done(data)
        }.resume()
    }

    /// 解析 GitHub Releases API 的响应
    private func applyGitHub(_ data: Data) -> Bool {
        guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              var tag = obj["tag_name"] as? String, !tag.isEmpty else { return false }
        if tag.hasPrefix("v") || tag.hasPrefix("V") { tag.removeFirst() }
        guard !tag.isEmpty else { return false }

        let assets = obj["assets"] as? [[String: Any]] ?? []
        guard let dmg = assets.first(where: {
            (($0["name"] as? String) ?? "").lowercased().hasSuffix(".dmg")
        }) else { return false }
        guard let url = dmg["browser_download_url"] as? String, !url.isEmpty else { return false }

        let digest = (dmg["digest"] as? String ?? "").lowercased()
        let sha = digest.hasPrefix("sha256:") ? digest : ""

        lock.lock()
        latest = tag
        downloadPath = url
        remoteSHA256 = sha
        lock.unlock()

        if persistCache {
            d.set(tag, forKey: "update.latest")
            d.set(url, forKey: "update.download")
            d.set(sha, forKey: "update.sha256")
        }
        return true
    }

    /// 逐段比大小：1.4 > 1.3（不能按字符串比）
    static func isNewer(_ a: String, than b: String) -> Bool {
        let pa = a.split(separator: ".").compactMap { Int($0) }
        let pb = b.split(separator: ".").compactMap { Int($0) }
        guard !pa.isEmpty else { return false }
        for i in 0..<max(pa.count, pb.count) {
            let x = i < pa.count ? pa[i] : 0
            let y = i < pb.count ? pb[i] : 0
            if x != y { return x > y }
        }
        return false
    }
}
