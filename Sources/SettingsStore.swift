import Foundation

extension Notification.Name {
    /// 菜单栏图标显示偏好变化（设置窗口 → AppDelegate）
    static let newWinMenuBarIconChanged = Notification.Name("NewWinMenuBarIconChanged")
    /// 检查更新状态变化（UpdateChecker → 设置窗口刷新按钮/红点）
    static let newWinUpdateStateChanged = Notification.Name("NewWinUpdateStateChanged")
    /// 辅助功能授权状态变化（AppDelegate → 设置窗口刷新权限区）
    static let newWinPermissionChanged = Notification.Name("NewWinPermissionChanged")
    /// 自动检测更新的周期变了（设置窗口 → AppDelegate 立即按新周期判断要不要查一次）
    static let newWinUpdateIntervalChanged = Notification.Name("NewWinUpdateIntervalChanged")
}

/// 自动检测更新的周期：按天 / 按周 / 按月（每月按自然月算）
enum UpdateCheckInterval: String, CaseIterable {
    case daily = "daily"
    case weekly = "weekly"
    case monthly = "monthly"

    var title: String {
        switch self {
        case .daily: return "每天"
        case .weekly: return "每周"
        case .monthly: return "每月"
        }
    }

    /// 距上次检查（last）之后，下一次该检查的时间
    func nextCheckDate(after last: Date) -> Date {
        switch self {
        case .daily:
            return last.addingTimeInterval(24 * 3600)
        case .weekly:
            return last.addingTimeInterval(7 * 24 * 3600)
        case .monthly:
            return Calendar.current.date(byAdding: .month, value: 1, to: last)
                ?? last.addingTimeInterval(30 * 24 * 3600)
        }
    }
}

/// 软件配置读写，统一存在 UserDefaults（domain: com.fancg.newwin）。
enum SettingsStore {

    static let openFolderKey = "openFolderPath"
    static let menuBarIconKey = "showMenuBarIcon"
    static let autoUpdateKey = "autoUpdate"
    static let launchAtLoginKey = "launchAtLogin"

    // MARK: - 新建窗口打开的文件夹

    /// 默认文件夹：用户主目录
    static var defaultFolderURL: URL {
        URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
    }

    /// 用户自定义的路径（已展开 ~），未设置则为 nil
    static var savedFolderPath: String? {
        guard let p = UserDefaults.standard.string(forKey: openFolderKey), !p.isEmpty else { return nil }
        return (p as NSString).expandingTildeInPath
    }

    static func isValidDirectory(_ path: String) -> Bool {
        var isDir: ObjCBool = false
        let exists = FileManager.default.fileExists(atPath: path, isDirectory: &isDir)
        return exists && isDir.boolValue
    }

    /// 实际生效的文件夹：自定义有效路径优先，否则回退到用户主目录
    static var currentFolderURL: URL {
        if let p = savedFolderPath, isValidDirectory(p) {
            return URL(fileURLWithPath: p, isDirectory: true)
        }
        return defaultFolderURL
    }

    static func save(folderURL: URL) {
        UserDefaults.standard.set(folderURL.path, forKey: openFolderKey)
    }

    static func reset() {
        UserDefaults.standard.removeObject(forKey: openFolderKey)
    }

    // MARK: - 菜单栏图标

    /// 设置项的第二份镜像文件：菜单栏图标开关单独存一份文本。
    /// 原因：曾出现「设置里取消菜单栏图标，重启电脑后又回来」——重启前 UserDefaults 里并没有这次写入，
    /// 偏好丢失只剩默认值 true。镜像文件用原子写入，UserDefaults 里没有记录时用它兜底。
    /// 文件名带 bundle id，测试包（不同 bundle id）与正式包互不影响。
    private static var menuBarMirrorURL: URL {
        let dir = NSHomeDirectory() + "/Library/Application Support/NewWin"
        let tag = Bundle.main.bundleIdentifier ?? "default"
        return URL(fileURLWithPath: dir + "/menuBarIcon-" + tag + ".txt")
    }

    private static var menuBarMirrorValue: Bool? {
        guard let s = try? String(contentsOf: menuBarMirrorURL, encoding: .utf8) else { return nil }
        switch s.trimmingCharacters(in: .whitespacesAndNewlines) {
        case "0": return false
        case "1": return true
        default: return nil
        }
    }

    /// 是否显示菜单栏常驻图标，默认显示；隐藏后不影响使用（双击「应用程序」里的 NewWin 仍可打开设置）
    static var showMenuBarIcon: Bool {
        if UserDefaults.standard.object(forKey: menuBarIconKey) != nil {
            return UserDefaults.standard.bool(forKey: menuBarIconKey)
        }
        // UserDefaults 没有记录：先用镜像文件恢复上次选择；都没有才是默认显示
        if let mirror = menuBarMirrorValue { return mirror }
        return true
    }

    /// 启动日志用：一眼看清当前偏好从哪来、值是什么
    static var menuBarPrefDescription: String {
        let defaultsRaw = UserDefaults.standard.object(forKey: menuBarIconKey).map { "\($0)" } ?? "nil"
        let mirrorRaw = menuBarMirrorValue.map { $0 ? "1" : "0" } ?? "nil"
        return "defaults=\(defaultsRaw) mirror=\(mirrorRaw) 生效=\(showMenuBarIcon ? "显示" : "隐藏")"
    }

    static func setShowMenuBarIcon(_ visible: Bool) {
        UserDefaults.standard.set(visible, forKey: menuBarIconKey)
        // 立即同步落盘，避免异常退出/重启时这次修改还停留在内存缓存里
        UserDefaults.standard.synchronize()
        // 镜像文件原子写入
        let dir = menuBarMirrorURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? (visible ? "1" : "0").write(to: menuBarMirrorURL, atomically: true, encoding: .utf8)
        NotificationCenter.default.post(name: .newWinMenuBarIconChanged, object: nil)
    }

    // MARK: - 自动更新

    /// 是否开启静默自动更新：发现新版本后自动下载、校验、替换并重启，无需手动退出旧版。
    /// 默认开启（NewWin 重启无感，不会有窗口打断）。
    static var autoUpdate: Bool {
        if UserDefaults.standard.object(forKey: autoUpdateKey) == nil { return true }
        return UserDefaults.standard.bool(forKey: autoUpdateKey)
    }

    static func setAutoUpdate(_ enabled: Bool) {
        UserDefaults.standard.set(enabled, forKey: autoUpdateKey)
        UserDefaults.standard.synchronize()
    }

    // MARK: - 自动检测更新的周期（每天 / 每周 / 每月）

    static let updateIntervalKey = "updateCheckInterval"

    /// 与菜单栏开关同样的双保险：UserDefaults + 原子镜像文件，避免重启后设置丢失
    private static var updateIntervalMirrorURL: URL {
        let dir = NSHomeDirectory() + "/Library/Application Support/NewWin"
        let tag = Bundle.main.bundleIdentifier ?? "default"
        return URL(fileURLWithPath: dir + "/updateInterval-" + tag + ".txt")
    }

    private static var updateIntervalMirrorValue: UpdateCheckInterval? {
        guard let s = try? String(contentsOf: updateIntervalMirrorURL, encoding: .utf8) else { return nil }
        return UpdateCheckInterval(rawValue: s.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// 自动检测更新的周期，默认每天（与旧版 24 小时一次的行为一致）
    static var updateCheckInterval: UpdateCheckInterval {
        if let raw = UserDefaults.standard.string(forKey: updateIntervalKey),
           let v = UpdateCheckInterval(rawValue: raw) {
            return v
        }
        if let mirror = updateIntervalMirrorValue { return mirror }
        return .daily
    }

    static func setUpdateCheckInterval(_ interval: UpdateCheckInterval) {
        UserDefaults.standard.set(interval.rawValue, forKey: updateIntervalKey)
        UserDefaults.standard.synchronize()
        let dir = updateIntervalMirrorURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? interval.rawValue.write(to: updateIntervalMirrorURL, atomically: true, encoding: .utf8)
        NotificationCenter.default.post(name: .newWinUpdateIntervalChanged, object: nil)
    }

    // MARK: - 登录时自动启动

    /// 是否希望登录时自动启动。默认开启（NewWin 常驻后台且不占 Dock，不自启等于重启后失效）。
    /// 真实状态以系统的 SMAppService 登录项为准，这里只记用户意愿，避免用户关掉后下次启动又被自动注册。
    static var launchAtLogin: Bool {
        if UserDefaults.standard.object(forKey: launchAtLoginKey) == nil { return true }
        return UserDefaults.standard.bool(forKey: launchAtLoginKey)
    }

    static func setLaunchAtLogin(_ enabled: Bool) {
        UserDefaults.standard.set(enabled, forKey: launchAtLoginKey)
    }
}
