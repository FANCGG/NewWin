import Foundation

extension Notification.Name {
    /// 菜单栏图标显示偏好变化（设置窗口 → AppDelegate）
    static let newWinMenuBarIconChanged = Notification.Name("NewWinMenuBarIconChanged")
    /// 检查更新状态变化（UpdateChecker → 设置窗口刷新按钮/红点）
    static let newWinUpdateStateChanged = Notification.Name("NewWinUpdateStateChanged")
    /// 辅助功能授权状态变化（AppDelegate → 设置窗口刷新权限区）
    static let newWinPermissionChanged = Notification.Name("NewWinPermissionChanged")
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

    /// 是否显示菜单栏常驻图标，默认显示；隐藏后不影响使用（双击「应用程序」里的 NewWin 仍可打开设置）
    static var showMenuBarIcon: Bool {
        if UserDefaults.standard.object(forKey: menuBarIconKey) == nil { return true }
        return UserDefaults.standard.bool(forKey: menuBarIconKey)
    }

    static func setShowMenuBarIcon(_ visible: Bool) {
        UserDefaults.standard.set(visible, forKey: menuBarIconKey)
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
