import AppKit
import CoreGraphics
import Darwin

// NewWin
// Dock 上只留访达一个图标：NewWin 常驻后台（无 Dock 图标，可留一个菜单栏小图标），
// 监听对 Dock 上「访达」图标的点击，按下面的规则补窗口：
//   1. 点击前访达在屏幕最前        → 新建一个访达窗口（核心）
//   2. 否则                        → 交给系统默认行为：唤起已有访达窗口；一个窗口都没有时系统会新建
// 窗口本身全部是真正的访达窗口，其余功能与访达完全一致。

// MARK: - 进程生命周期（退出 / 单实例）

private let fileLogQueue = DispatchQueue(label: "com.fancg.newwin.filelog")

/// 日志同时写 stderr（终端启动时可见）和 ~/Library/Logs/NewWin.log（从访达启动时用于远程排障）。
/// 全局函数：AppDelegate 与设置窗口都能调用，权限/菜单栏等设置变更统一留痕，便于事后排查。
func logNewWin(_ msg: String) {
    let fmt = DateFormatter()
    fmt.dateFormat = "MM-dd HH:mm:ss.SSS"
    let line = "[\(fmt.string(from: Date()))] [NewWin] \(msg)\n"
    if let data = line.data(using: .utf8) {
        FileHandle.standardError.write(data)
    }
    fileLogQueue.async {
        let fm = FileManager.default
        let dir = NSHomeDirectory() + "/Library/Logs"
        let path = dir + "/NewWin.log"
        try? fm.createDirectory(atPath: dir, withIntermediateDirectories: true)
        if let attrs = try? fm.attributesOfItem(atPath: path),
           let size = attrs[.size] as? NSNumber, size.intValue > 2_000_000 {
            try? fm.removeItem(atPath: path)
        }
        if !fm.fileExists(atPath: path) {
            fm.createFile(atPath: path, contents: nil)
        }
        if let handle = FileHandle(forWritingAtPath: path) {
            handle.seekToEndOfFile()
            handle.write(Data(line.utf8))
            try? handle.close()
        }
    }
}

/// 真正退出常驻进程：macOS 27.3 上 NSApp.terminate(nil) 出现过「窗口已关、后台常驻进程仍存活」，
/// 所以所有退出入口（设置窗「退出 NewWin」、菜单栏、⌘Q、安装提醒里的退出按钮）统一走这里。
func quitNewWin() -> Never {
    // 先把偏好同步落盘再 exit(0)：直接 exit 会跳过 AppKit 的退出收尾，
    // 防止刚改过的设置（例如菜单栏图标开关）在关机/重启后又恢复成旧值。
    UserDefaults.standard.synchronize()
    CFPreferencesAppSynchronize(kCFPreferencesCurrentApplication)
    FileHandle.standardError.write(Data("[NewWin] 退出（exit 0）\n".utf8))
    exit(0)
}

/// 单实例锁文件描述符：进程存活期间一直持有，进程退出时内核自动释放 flock。
private var instanceLockFD: Int32 = -1
private let instanceLockPath: String = {
    let dir = NSHomeDirectory() + "/Library/Application Support/NewWin"
    try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    return dir + "/instance.lock"
}()

/// 单实例（flock）：NewWin 常驻后台，多开会出现两个菜单栏图标、点一次 Dock 建两个窗口。
/// 返回 false 表示已有实例在运行，本次启动应立即退出。
/// - Parameter waitSeconds: 最多等待多久（「重新打开 NewWin」用：新进程先起、旧进程约 0.8 秒后才退出）
func acquireSingleInstanceLock(waitSeconds: TimeInterval) -> Bool {
    let fd = open(instanceLockPath, O_CREAT | O_RDWR, 0o644)
    guard fd >= 0 else { return true }   // 锁文件打不开时不阻止启动
    let deadline = Date().addingTimeInterval(waitSeconds)
    while true {
        if flock(fd, LOCK_EX | LOCK_NB) == 0 {
            instanceLockFD = fd
            return true
        }
        if Date() >= deadline {
            close(fd)
            return false
        }
        usleep(100_000)
    }
}

/// 只有「真实启动」（无命令行参数）和「重新打开 NewWin」（--relaunch）才占单实例锁；
/// 自检 / 排障入口带参数，App 正在运行时也可以随时执行。
let needsSingleInstanceLock = CommandLine.arguments.count <= 1 || CommandLine.arguments.contains("--relaunch")
if needsSingleInstanceLock {
    let relaunchWait: TimeInterval = CommandLine.arguments.contains("--relaunch") ? 5.0 : 0
    if !acquireSingleInstanceLock(waitSeconds: relaunchWait) {
        FileHandle.standardError.write(Data("[NewWin] 已有另一个 NewWin 在运行，本次启动直接退出（单实例）\n".utf8))
        exit(0)
    }
}

/// 标准「编辑」菜单的响应链动作（由当前第一响应者如 NSTextView 实现）
@objc private protocol EditMenuActions {
    func undo(_ sender: Any?)
    func redo(_ sender: Any?)
    func cut(_ sender: Any?)
    func copy(_ sender: Any?)
    func paste(_ sender: Any?)
    func selectAll(_ sender: Any?)
}

/// 安装位置检查：NewWin 必须放进「应用程序」文件夹里运行，授权 / 开机自启 / 自动更新才可靠。
/// 直接在安装包（DMG）或「下载」文件夹里双击运行时，macOS 会把它放到临时只读路径（App Translocation），
/// 授权会绑在临时路径上，自动更新和登录项也会失效 —— 首次启动就弹窗提醒用户正确安装。
enum InstallLocation {
    case applications                    // 在「应用程序」里（正确）
    case development                     // 开发/自检路径（dist/、/tmp），不提醒
    case misplaced(String)               // 位置不对，附给用户看的说明

    static let alertTitle = "请先把 NewWin 装进「应用程序」文件夹"

    static func alertBody(detail: String) -> String {
        """
        检测到 NewWin 现在没在「应用程序」里运行：
        \(detail)

        正确安装只要 3 步：
        1. 退出 NewWin
        2. 把 NewWin 拖进「应用程序」文件夹（点下面「打开「应用程序」文件夹」可直接打开）
        3. 从「应用程序」里重新双击 NewWin 打开

        直接在安装包里运行，系统会把 NewWin 放到临时路径，授权、开机自启和自动更新都会失效。
        """
    }

    static func current(
        bundlePath: String = ProcessInfo.processInfo.environment["NEWWIN_FAKE_BUNDLE_PATH"] ?? Bundle.main.bundlePath
    ) -> InstallLocation {
        if bundlePath.hasPrefix("/Applications/") || bundlePath.hasPrefix(NSHomeDirectory() + "/Applications/") {
            return .applications
        }
        // 开发/自检路径不打扰（dist/、/tmp）
        if bundlePath.contains("/dist/") || bundlePath.hasPrefix("/tmp/") || bundlePath.hasPrefix("/private/tmp/") {
            return .development
        }
        if bundlePath.contains("/AppTranslocation/") {
            return .misplaced("· 系统临时只读路径（App Translocation）—— 说明是直接在安装包或「下载」文件夹里双击打开的")
        }
        return .misplaced("· 当前路径：\(bundlePath)")
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {

    private let finderBundleID = "com.apple.finder"
    private var handledLaunch = false
    private var isDryRun = false
    private var isSettingsLaunch = false
    private var statusItem: NSStatusItem?

    private var dockWatcher: DockClickWatcher?
    private var permissionTimer: Timer?
    private var updateCheckTimer: Timer?
    private var lastTrustedState: Bool?
    private var lastAutomationState: DockClickWatcher.AutomationPermission?
    /// 自动化权限未授权导致新建失败的提示框每次运行只弹一次，避免反复打扰
    private var warnedAutomation = false
    /// 未授权辅助功能时的引导弹窗每次运行只弹一次
    private var warnedAccessibility = false
    /// 开机自启未生效时的引导弹窗每次运行只弹一次
    private var warnedLoginItem = false
    /// 没装进「应用程序」时的提醒每次运行只弹一次
    private var warnedInstallLocation = false
    /// 新建窗口用的 AppleScript 复用缓存（避免每次点击都重新编译脚本）
    private var cachedCreateScript: NSAppleScript?
    private var cachedCreateScriptSource: String?

    // MARK: - 生命周期

    func applicationWillFinishLaunching(_ notification: Notification) {
        isDryRun = CommandLine.arguments.contains("--dry-run")
        isSettingsLaunch = CommandLine.arguments.contains("--settings")

        installMainMenu()
        applyMenuBarIconPreference()
        log("启动：菜单栏图标 \(SettingsStore.showMenuBarIcon ? "显示" : "隐藏")（\(SettingsStore.menuBarPrefDescription)）")

        // 设置窗口里勾选/取消「在菜单栏显示 NewWin 图标」时立即生效
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(menuBarIconSettingChanged),
            name: .newWinMenuBarIconChanged,
            object: nil
        )

        // 设置窗口里改了「检测更新频率」后，立即按新周期判断要不要查一次
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(updateIntervalSettingChanged),
            name: .newWinUpdateIntervalChanged,
            object: nil
        )
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard !handledLaunch else { return }
        handledLaunch = true

        // 自检入口：--test-quit 走与「退出 NewWin」按钮完全相同的退出路径，1 秒内进程必须消失（rc=0）
        if CommandLine.arguments.contains("--test-quit") {
            DispatchQueue.main.async {
                SettingsWindowController.shared.simulateQuitForSelfTest()
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                    print("FAIL --test-quit：1 秒后进程仍存活")
                    fflush(stdout)
                    exit(1)
                }
            }
            return
        }

        // 自检入口：--test-show 验证「别的 App 在前台时触发打开设置窗口」窗口真的会到最前并拿到焦点
        // （防再犯：macOS 14+ 协作式激活对 .accessory 应用无效，窗口被压在后面 = 用户看到“没弹出来”）
        if CommandLine.arguments.contains("--test-show") {
            if let finder = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.finder").first {
                finder.activate(options: [.activateAllWindows])
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                SettingsWindowController.shared.show()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                    let st = SettingsWindowController.shared.selftestShowState()
                    let visible = st.visible
                    let key = st.key
                    let level = st.level
                    let front = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "nil"
                    let ok = visible && (key || level >= Int(NSWindow.Level.floating.rawValue))
                    print("test-show: visible=\(visible) key=\(key) level=\(level) front=\(front)")
                    print(ok ? "test-show PASS" : "test-show FAIL")
                    fflush(stdout)
                    exit(ok ? 0 : 1)
                }
            }
            return
        }

        // 自检入口：--selftest-menu 核对标准快捷键是否都有菜单项承载（防止再犯「⌘W 没反应」）
        if CommandLine.arguments.contains("--selftest-menu") {
            let required: [(String, String)] = [
                ("⌘W 关闭窗口", "w"), ("⌘M 最小化", "m"), ("⌘Q 退出", "q"),
                ("⌘H 隐藏", "h"), ("⌘, 设置", ","), ("⌘C 拷贝", "c"),
                ("⌘V 粘贴", "v"), ("⌘A 全选", "a"), ("⌘X 剪切", "x"), ("⌘Z 撤销", "z"),
            ]
            var keys: [String: String] = [:]
            for top in NSApp.mainMenu?.items ?? [] {
                for it in top.submenu?.items ?? [] where !it.keyEquivalent.isEmpty {
                    let mask = it.keyEquivalentModifierMask.intersection([.command, .shift, .option, .control]).rawValue
                    keys[it.keyEquivalent + "|" + String(mask)] = it.title
                }
            }
            var missing: [String] = []
            for (name, key) in required {
                if keys[key + "|" + String(NSEvent.ModifierFlags.command.rawValue)] == nil { missing.append(name) }
            }
            print("menu keys: " + keys.keys.sorted().joined(separator: ", "))
            print(missing.isEmpty ? "PASS 标准快捷键菜单项齐全" : "FAIL 缺少: " + missing.joined(separator: ", "))
            fflush(stdout)
            exit(missing.isEmpty ? 0 : 1)
        }

        // 自检入口：--selftest-settings 核对「开发者 / 反馈邮箱 / 更新地址」三行左对齐
        if CommandLine.arguments.contains("--selftest-settings") {
            SettingsWindowController.shared.show()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                let prefixes = ["开发者：", "反馈邮箱：", "更新地址："]
                let edges = SettingsWindowController.shared.textLeftEdges(prefixes: prefixes)
                let vals = prefixes.compactMap { edges[$0] }
                let report = prefixes.map { p in
                    "\(p)minX=\(edges[p].map { String(format: "%.2f", $0) } ?? "nil")"
                }
                print(report.joined(separator: " "))
                let out = "/tmp/NewWin-settings-selftest.png"
                let shot = SettingsWindowController.shared.writeSnapshot(to: out)
                print("snapshot=" + (shot ? out : "failed"))
                let quitOK = SettingsWindowController.shared.hasButton(titled: "退出 NewWin")
                print("退出按钮=" + (quitOK ? "存在" : "缺失"))
                let uninstallOK = SettingsWindowController.shared.hasUninstallHint()
                print("卸载说明=" + (uninstallOK ? "存在" : "缺失"))
                print("loginitem=\(LoginItem.statusDescription)")
                print("permissionPanel=\(DockClickWatcher.permissionPanelName) newPermissionModel=\(DockClickWatcher.isNewPermissionModel)")
                print("layout: " + SettingsWindowController.shared.headerLayoutReport())
                let ivInfo = SettingsWindowController.shared.updateIntervalSelftestState()
                print("updateInterval: items=\(ivInfo.titles.joined(separator: "/")) selected=\(ivInfo.selected) stored=\(ivInfo.stored.rawValue)")
                let intervalOK = ivInfo.titles == ["每天", "每周", "每月"]
                    && ivInfo.selected == UpdateCheckInterval.allCases.firstIndex(of: ivInfo.stored)
                let aligned = vals.count == prefixes.count && ((vals.max() ?? 0) - (vals.min() ?? 0) < 0.6) && quitOK && uninstallOK && intervalOK
                print(aligned ? "PASS 关于区文字左边缘对齐、退出按钮、卸载说明与检测更新频率选项齐全" : "FAIL 自检未通过")
                fflush(stdout)
                exit(aligned ? 0 : 1)
            }
            return
        }

        // 自检入口：--test-menubar 模拟点击「在菜单栏显示 NewWin 图标」复选框，核对写入 UserDefaults 与镜像文件；测完还原原值
        if CommandLine.arguments.contains("--test-menubar") {
            SettingsWindowController.shared.show()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                let hadValue = UserDefaults.standard.object(forKey: SettingsStore.menuBarIconKey)
                let original = SettingsStore.showMenuBarIcon
                let r1 = SettingsWindowController.shared.simulateMenuBarToggleForSelfTest()
                let expect = !original
                let ok1 = r1.toggled && r1.stored == expect && r1.raw != nil
                print("toggle1: original=\(original ? "显示" : "隐藏") → stored=\(r1.stored ? "显示" : "隐藏") raw=\(r1.raw.map { "\($0)" } ?? "nil") \(ok1 ? "OK" : "BAD")")
                // 再点一次切回原值，然后把 UserDefaults 精确还原，避免污染真实设置
                let r2 = SettingsWindowController.shared.simulateMenuBarToggleForSelfTest()
                if let hadValue {
                    UserDefaults.standard.set(hadValue, forKey: SettingsStore.menuBarIconKey)
                } else {
                    UserDefaults.standard.removeObject(forKey: SettingsStore.menuBarIconKey)
                }
                UserDefaults.standard.synchronize()
                NotificationCenter.default.post(name: .newWinMenuBarIconChanged, object: nil)
                let ok2 = r2.toggled && r2.stored == original && SettingsStore.showMenuBarIcon == original
                print("restore: stored=\(r2.stored ? "显示" : "隐藏") original=\(original ? "显示" : "隐藏") \(ok2 ? "OK" : "BAD")")
                let ok = ok1 && ok2
                print(ok ? "PASS 菜单栏图标开关点击后会写入 UserDefaults 与镜像文件，可还原" : "FAIL 菜单栏图标开关自检未通过")
                fflush(stdout)
                exit(ok ? 0 : 1)
            }
            return
        }

        // 自检入口：--test-update-interval 验证「检测更新频率」下拉框：选项、点击写入 UserDefaults+镜像、周期计算、还原
        if CommandLine.arguments.contains("--test-update-interval") {
            SettingsWindowController.shared.show()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                let hadRaw = UserDefaults.standard.object(forKey: SettingsStore.updateIntervalKey)
                let original = SettingsStore.updateCheckInterval
                let origIdx = UpdateCheckInterval.allCases.firstIndex(of: original) ?? 0
                let st0 = SettingsWindowController.shared.updateIntervalSelftestState()
                print("popup: items=\(st0.titles.joined(separator: "/")) selected=\(st0.selected) stored=\(st0.stored.rawValue)")
                let uiOK = st0.titles == ["每天", "每周", "每月"] && st0.selected == origIdx

                var storeOK = true
                for (i, iv) in UpdateCheckInterval.allCases.enumerated() {
                    let sel = SettingsWindowController.shared.simulateUpdateIntervalSelect(i)
                    let raw = UserDefaults.standard.string(forKey: SettingsStore.updateIntervalKey)
                    let mirror = (try? String(contentsOf: URL(fileURLWithPath: NSHomeDirectory() + "/Library/Application Support/NewWin/updateInterval-" + (Bundle.main.bundleIdentifier ?? "default") + ".txt"), encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
                    let ok = sel && SettingsStore.updateCheckInterval == iv && raw == iv.rawValue && mirror == iv.rawValue
                    print("select \(iv.title): stored=\(SettingsStore.updateCheckInterval.rawValue) raw=\(raw ?? "nil") mirror=\(mirror ?? "nil") \(ok ? "OK" : "BAD")")
                    if !ok { storeOK = false }
                }

                // 周期计算：每天 +24h、每周 +7 天、每月按自然月（1 月 31 日 → 2 月 28 日，2026 非闰年）
                let cal = Calendar.current
                let base = cal.date(from: DateComponents(year: 2026, month: 1, day: 31, hour: 10, minute: 0)) ?? Date()
                let dOk = UpdateCheckInterval.daily.nextCheckDate(after: base).timeIntervalSince(base) == 24 * 3600
                let wOk = UpdateCheckInterval.weekly.nextCheckDate(after: base).timeIntervalSince(base) == 7 * 24 * 3600
                let mDate = UpdateCheckInterval.monthly.nextCheckDate(after: base)
                let mOk = cal.component(.month, from: mDate) == 2 && cal.component(.day, from: mDate) == 28
                print("period: daily=\(dOk) weekly=\(wOk) monthly=\(mOk) (\(mDate))")

                // 还原原设置
                _ = SettingsWindowController.shared.simulateUpdateIntervalSelect(origIdx)
                if let hadRaw {
                    UserDefaults.standard.set(hadRaw, forKey: SettingsStore.updateIntervalKey)
                } else {
                    UserDefaults.standard.removeObject(forKey: SettingsStore.updateIntervalKey)
                }
                UserDefaults.standard.synchronize()
                try? original.rawValue.write(to: URL(fileURLWithPath: NSHomeDirectory() + "/Library/Application Support/NewWin/updateInterval-" + (Bundle.main.bundleIdentifier ?? "default") + ".txt"), atomically: true, encoding: .utf8)
                let restored = SettingsStore.updateCheckInterval == original
                print("restore: stored=\(SettingsStore.updateCheckInterval.rawValue) original=\(original.rawValue) \(restored ? "OK" : "BAD")")
                let ok = uiOK && storeOK && dOk && wOk && mOk && restored
                print(ok ? "PASS 检测更新频率选项、写入落盘与周期计算正确，可还原" : "FAIL 检测更新频率自检未通过")
                fflush(stdout)
                exit(ok ? 0 : 1)
            }
            return
        }

        // 自检入口：--selftest-dock 核对辅助功能权限与 Dock 访达图标命中测试（排障用）
        if CommandLine.arguments.contains("--selftest-dock") {
            let r = DockClickWatcher.diagnose()
            print(r.text)
            fflush(stdout)
            exit(r.ok ? 0 : 1)
        }

        // 自检入口：--check-loginitem 打印当前登录项注册状态（不修改状态，排障用）
        if CommandLine.arguments.contains("--check-loginitem") {
            print("loginitem status=\(LoginItem.statusDescription) enabled=\(LoginItem.isEnabled)")
            fflush(stdout)
            exit(0)
        }

        // 排障/测试入口：--loginitem-on / --loginitem-off 显式注册/注销登录项并打印结果
        if CommandLine.arguments.contains("--loginitem-on") || CommandLine.arguments.contains("--loginitem-off") {
            let on = CommandLine.arguments.contains("--loginitem-on")
            if let err = LoginItem.setEnabled(on) {
                print("loginitem action=\(on ? "on" : "off") error=\(err)")
            } else {
                print("loginitem action=\(on ? "on" : "off") ok status=\(LoginItem.statusDescription)")
            }
            fflush(stdout)
            exit(0)
        }

        // 自检入口：--check-update 强制查一次更新源并打印结果（供脚本/排障用）
        if CommandLine.arguments.contains("--check-update") {
            UpdateChecker.shared.checkIfNeeded(force: true) { _ in
                let c = UpdateChecker.shared
                print("current=\(c.current) latest=\(c.latest) has_update=\(c.hasUpdate) failed=\(c.lastCheckFailed)")
                print("download=\(c.downloadURL?.absoluteString ?? "nil")")
                print("sha256=\(c.remoteSHA256.isEmpty ? "nil" : "present")")
                print("cmp 1.10>1.9 = \(UpdateChecker.isNewer("1.10", than: "1.9")) (应为 true)")
                fflush(stdout)
                exit(0)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 15) {
                print("timeout")
                fflush(stdout)
                exit(1)
            }
            return
        }

        UpdateInstaller.shared.cleanStale()

        // 自检入口：--check-install 输出安装位置判断（可配合 NEWWIN_FAKE_BUNDLE_PATH 模拟不同路径）
        if CommandLine.arguments.contains("--check-install") {
            switch InstallLocation.current() {
            case .applications:
                print("INSTALL=applications（已装进应用程序，不提醒）")
            case .development:
                print("INSTALL=development（开发/测试路径，不提醒）")
            case .misplaced(let detail):
                print("INSTALL=misplaced（\(detail)）")
                presentInstallLocationAlertIfNeeded()
            }
            fflush(stdout)
            exit(0)
        }

        if isDryRun {
            log("dry-run：不启动监听、不执行窗口动作")
            return
        }

        configureLoginItemOnLaunch()
        startDockWatcher()

        if isSettingsLaunch {
            // 调试/直达入口：--settings 直接打开设置窗口
            SettingsWindowController.shared.show()
            return
        }

        // 主动引导，不等用户自己发现：先提醒是否正确安装（放进「应用程序」），
        // 再逐项检查辅助功能权限 / 开机自启。
        // 只有真实启动（无命令行参数）才提醒，自检、--settings、--dry-run 不打扰。
        if CommandLine.arguments.count <= 1 {
            presentInstallLocationAlertIfNeeded()
        }
        guideAfterLaunch()

        // 静默检查更新：启动 6 秒后按设置周期（每天 / 每周 / 每月）查一次；不弹窗、不打扰。
        // 另外每小时判断一次是否到点：NewWin 常驻后台不退出，跨天 / 跨周 / 跨月也能按周期自动检查。
        // 发现新版且开启了自动更新（默认开启）→ 后台直接下载、校验、替换、重启，
        // 不需要用户先手动退出旧版，也不需要拖 DMG 覆盖。
        DispatchQueue.main.asyncAfter(deadline: .now() + 6) { [weak self] in
            self?.runScheduledUpdateCheck()
        }
        let timer = Timer(timeInterval: 3600, repeats: true) { [weak self] _ in
            self?.runScheduledUpdateCheck()
        }
        RunLoop.main.add(timer, forMode: .common)
        updateCheckTimer = timer
    }

    /// 设置里「检测更新频率」变了：按新周期立即判断一次（例如从每月改成每天且已过 24 小时 → 马上查）
    @objc private func updateIntervalSettingChanged() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            self?.runScheduledUpdateCheck()
        }
    }

    /// 按设置周期（每天 / 每周 / 每月）静默检查更新；发现新版且开启自动更新 → 后台下载、替换、重启
    private func runScheduledUpdateCheck() {
        let args = CommandLine.arguments
        // 自检 / 排障参数启动时不联网查更新，避免测试数据写进正式偏好
        guard args.count <= 1 || args.contains("--relaunch") else { return }
        UpdateChecker.shared.checkIfNeeded { [weak self] didCheck in
            guard didCheck, SettingsStore.autoUpdate, UpdateChecker.shared.hasUpdate else { return }
            self?.startSilentAutoUpdate()
        }
    }

    /// 带命令行参数（测试/自检）或位于开发目录 dist/ 下时不碰登录项，避免污染系统登录项
    private var shouldAutoConfigureLoginItem: Bool {
        CommandLine.arguments.count <= 1 && !Bundle.main.bundlePath.contains("/dist/")
    }

    /// 提醒用户正确安装：没装在「应用程序」里（比如直接在 DMG / 下载文件夹里双击）时弹窗，
    /// 说清为什么、怎么拖进「应用程序」。每次运行只弹一次；用户选「仍要运行」不阻拦。
    private func presentInstallLocationAlertIfNeeded() {
        guard !warnedInstallLocation else { return }
        guard case .misplaced(let detail) = InstallLocation.current() else { return }
        warnedInstallLocation = true
        log("安装位置提醒：\(detail)")
        // 自检/文案核对用：只打印不弹窗
        if ProcessInfo.processInfo.environment["NEWWIN_INSTALL_ALERT_DRYRUN"] == "1" {
            print("=== install alert ===")
            print(InstallLocation.alertTitle)
            print("---")
            print(InstallLocation.alertBody(detail: detail))
            print("=== /install alert ===")
            fflush(stdout)
            return
        }
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = InstallLocation.alertTitle
        alert.informativeText = InstallLocation.alertBody(detail: detail)
        alert.addButton(withTitle: "打开「应用程序」文件夹")
        alert.addButton(withTitle: "退出 NewWin")
        alert.addButton(withTitle: "仍要运行")
        switch alert.runModal() {
        case .alertFirstButtonReturn:
            NSWorkspace.shared.open(URL(fileURLWithPath: "/Applications"))
            quitNewWin()
        case .alertSecondButtonReturn:
            quitNewWin()
        default:
            break
        }
    }

    /// 启动后主动检查两项「需要用户手动处理」的事，逐项弹窗给出路径与直达按钮：
    /// 1) 辅助功能未授权 → 亮出设置窗口 + 权限引导（同时说明开机自启已自动开启）；
    /// 2) 开机自启没生效（被系统禁止 / 注册失败）→ 登录项引导，带「打开登录项设置…」直达。
    private func guideAfterLaunch() {
        if !DockClickWatcher.isTrusted {
            SettingsWindowController.shared.show()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                guard let self else { return }
                // runModal 会等用户关掉第一个引导弹窗，再检查下一项
                self.presentAccessibilityGuideIfNeeded()
                self.presentLoginItemGuideIfNeeded()
            }
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                self?.presentLoginItemGuideIfNeeded()
            }
        }
    }

    /// 登录时自动启动：默认开启（NewWin 无 Dock 图标、菜单栏图标又可隐藏，不自启等于重启后失效）。
    /// 用户关掉后不再自动注册。
    private func configureLoginItemOnLaunch() {
        guard shouldAutoConfigureLoginItem else { return }
        guard SettingsStore.launchAtLogin else {
            log("登录时自动启动：用户已关闭")
            return
        }
        if LoginItem.isEnabled {
            log("登录时自动启动：已启用")
            return
        }
        if let err = LoginItem.setEnabled(true) {
            log("登录时自动启动注册失败：\(err)")
        } else {
            log("登录时自动启动：已注册（状态 \(LoginItem.statusDescription)）")
        }
    }

    /// 开机自启没生效（被系统禁止在后台运行、或注册失败）时主动弹窗：
    /// 不等到用户重启电脑后发现不能自动待命才知道。用户自己关掉的功能不打扰。
    private func presentLoginItemGuideIfNeeded() {
        guard !warnedLoginItem, shouldAutoConfigureLoginItem, SettingsStore.launchAtLogin else { return }
        guard !LoginItem.isEnabled else { return }
        warnedLoginItem = true
        log("开机自启未生效（状态 \(LoginItem.statusDescription)）→ 弹出登录项引导")
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        if LoginItem.requiresApproval {
            alert.messageText = "还需要允许 NewWin 开机自动启动"
            alert.informativeText = """
            NewWin 已登记为登录项，但被系统禁止了，所以重启电脑后它不会自动在后台待命。

            点下面「打开登录项设置…」，在 系统设置 → 通用 → 登录项（新系统叫「登录项与扩展」）里把 NewWin 打开即可。允许后不用重启电脑，下次开机会自动启动。
            """
        } else {
            alert.messageText = "NewWin 没能自动开启「开机自动启动」"
            alert.informativeText = """
            NewWin 要登录时自动启动，重启电脑后才能自动在后台待命；否则重启后点访达图标不会多开窗口。

            点下面「打开登录项设置…」，在 系统设置 → 通用 → 登录项（新系统叫「登录项与扩展」）里把 NewWin 加到「登录时打开」并打开开关。也可以在 NewWin 设置窗口里勾选「登录时自动启动」重试一次。
            """
        }
        alert.addButton(withTitle: "打开登录项设置…")
        alert.addButton(withTitle: "稍后")
        if alert.runModal() == .alertFirstButtonReturn {
            LoginItem.openSystemSettingsLoginItems()
        }
    }

    /// 后台静默自动更新：无窗口、无弹窗，替换完成后自动重启回新版
    private func startSilentAutoUpdate() {
        let c = UpdateChecker.shared
        if let err = UpdateInstaller.shared.start(silent: true) {
            log("自动更新未启动：\(err)")
        } else {
            log("发现新版本 \(c.latest)，开始静默自动更新")
        }
    }

    /// NewWin 常驻后台、没有 Dock 图标：再次双击「应用程序」或启动台里的 NewWin = 打开设置
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        SettingsWindowController.shared.show()
        return false
    }

    /// ⌘Q 与应用菜单「退出 NewWin」走 NSApplication.terminate(_:)：27.3 上它可能只关窗口不结束进程，
    /// 统一转到 quitNewWin() 直接 exit(0)。
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        quitNewWin()
    }

    /// 应用被激活时（打开设置窗、从菜单栏点开等）按偏好校正一次菜单栏图标，
    /// 保证「设置里是什么，菜单栏就显示什么」，不会出现设置隐藏了图标还残留的情况。
    func applicationDidBecomeActive(_ notification: Notification) {
        applyMenuBarIconPreference()
    }

    @objc private func menuBarIconSettingChanged() {
        applyMenuBarIconPreference()
    }

    /// 按用户设置显示或移除菜单栏图标
    private func applyMenuBarIconPreference() {
        if SettingsStore.showMenuBarIcon {
            // 图标被系统移除过（例如按住 ⌘ 把它拖出了菜单栏）时旧 NSStatusItem 已失效，重建一次并记日志
            if let item = statusItem, item.button?.window == nil {
                log("菜单栏图标已不在菜单栏上（可能被系统移除）→ 按设置重建")
                NSStatusBar.system.removeStatusItem(item)
                statusItem = nil
            }
            if statusItem == nil { installStatusItem() }
        } else if let item = statusItem {
            NSStatusBar.system.removeStatusItem(item)
            statusItem = nil
        }
    }

    /// 常驻菜单栏图标：点开即可看到「设置…」「退出 NewWin」。
    private func installStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = item.button {
            let image = NSImage(systemSymbolName: "macwindow.badge.plus", accessibilityDescription: "NewWin")
            image?.isTemplate = true
            button.image = image
            button.toolTip = "NewWin：点访达 Dock 图标时，访达在最前就多开一个访达窗口"
        }
        let menu = NSMenu()
        let settingsItem = NSMenuItem(title: "设置…", action: #selector(openSettings), keyEquivalent: ",")
        settingsItem.target = self
        menu.addItem(settingsItem)
        menu.addItem(.separator())
        let quitItem = NSMenuItem(title: "退出 NewWin", action: #selector(quitApp), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)
        item.menu = menu
        statusItem = item
    }

    @objc private func quitApp() {
        quitNewWin()
    }

    private func installMainMenu() {
        let mainMenu = NSMenu()
        let appItem = NSMenuItem()
        mainMenu.addItem(appItem)
        let appMenu = NSMenu()
        appItem.submenu = appMenu

        let settingsItem = NSMenuItem(title: "设置…", action: #selector(openSettings), keyEquivalent: ",")
        settingsItem.target = self
        appMenu.addItem(settingsItem)
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "隐藏 NewWin", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        appMenu.addItem(withTitle: "退出 NewWin", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")

        // 「编辑」菜单：设置窗里的路径文本可选中，没有编辑菜单时 ⌘C / ⌘A 没人响应（与 ⌘W 同一类坑）
        let editItem = NSMenuItem()
        mainMenu.addItem(editItem)
        let editMenu = NSMenu(title: "编辑")
        editItem.submenu = editMenu
        editMenu.addItem(withTitle: "撤销", action: #selector(EditMenuActions.undo(_:)), keyEquivalent: "z")
        let redo = editMenu.addItem(withTitle: "重做", action: #selector(EditMenuActions.redo(_:)), keyEquivalent: "z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "剪切", action: #selector(EditMenuActions.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "拷贝", action: #selector(EditMenuActions.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "粘贴", action: #selector(EditMenuActions.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "全选", action: #selector(EditMenuActions.selectAll(_:)), keyEquivalent: "a")

        // 「窗口」菜单：没有它，系统自带的 ⌘W（关闭窗口）和 ⌘M（最小化）就没有菜单项承载，
        // 在设置窗口里按 ⌘W 会毫无反应。action 走响应链，由 key window 自己执行关闭。
        let windowItem = NSMenuItem()
        mainMenu.addItem(windowItem)
        let windowMenu = NSMenu(title: "窗口")
        windowItem.submenu = windowMenu
        windowMenu.addItem(withTitle: "关闭窗口", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        windowMenu.addItem(withTitle: "最小化", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        NSApp.windowsMenu = windowMenu

        NSApp.mainMenu = mainMenu
    }

    @objc private func openSettings() {
        SettingsWindowController.shared.show()
    }

    // MARK: - 访达 Dock 图标监听

    /// 启动全局点击监听，并每秒检查一次辅助功能授权状态（授权/收回后自动启停）
    private func startDockWatcher() {
        let watcher = DockClickWatcher { [weak self] in
            self?.finderDockIconClicked()
        }
        dockWatcher = watcher
        lastTrustedState = DockClickWatcher.isTrusted
        lastAutomationState = DockClickWatcher.automationStatus()
        let started = watcher.startIfNeeded()
        log("访达 Dock 图标监听：\(started ? "已启动" : "未启动（辅助功能未授权）")")
        log("自动化权限（控制访达）：\(DockClickWatcher.automationDescription(lastAutomationState!))")

        let timer = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
            self?.pollAccessibilityPermission()
        }
        RunLoop.main.add(timer, forMode: .common)
        permissionTimer = timer
    }

    /// 每秒检查「辅助功能」和「自动化（控制访达）」两项权限：变化时启停监听并刷新设置窗口
    private func pollAccessibilityPermission() {
        var changed = false

        let trusted = DockClickWatcher.isTrusted
        if trusted != lastTrustedState {
            lastTrustedState = trusted
            if trusted {
                _ = dockWatcher?.startIfNeeded()
                log("辅助功能已授权 → 访达 Dock 图标监听：\(dockWatcher?.isMonitoring == true ? "已启动" : "启动失败")")
            } else {
                dockWatcher?.stop()
                log("辅助功能授权被收回 → 访达 Dock 图标监听已停止")
            }
            changed = true
        }

        let automation = DockClickWatcher.automationStatus()
        if automation != lastAutomationState {
            lastAutomationState = automation
            log("自动化权限（控制访达）状态变化：\(DockClickWatcher.automationDescription(automation))")
            changed = true
        }

        if changed {
            NotificationCenter.default.post(name: .newWinPermissionChanged, object: nil)
        }
    }

    /// Dock 上的访达图标被点击：
    /// - 点击时访达不在前台 → 系统默认反应就是「唤起访达窗口；没有窗口则新建」，正好符合预期，不插手；
    /// - 点击时访达已在前台、一个窗口都没有 → 系统自己会新建一个，不插手（只留 0.8 秒兜底补建）；
    /// - 点击时访达已在前台、已有窗口 → 系统什么都不做，NewWin **立即**补一个新访达窗口。
    ///
    /// 速度优化（1.4.18）：不再像之前那样固定等 0.30 秒再看窗口数——
    /// 日志已验证「系统会新开窗口」只发生在原本 0 个窗口的情况，已有窗口时系统不会开，
    /// 所以直接按窗口数决定，去掉人为延时。
    private func finderDockIconClicked() {
        let front = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        let before = finderOnScreenWindowCount()
        log("访达 Dock 图标被点击：点击时前台 = \(front ?? "nil")，访达窗口数 = \(before)")
        guard front == finderBundleID else {
            log("访达不在前台 → 交给系统默认处理")
            return
        }
        if before == 0 {
            // 访达在前台且没有窗口：系统自己会新建。只留兜底，万一 0.8 秒后仍没有窗口再补建。
            log("访达在前台且当前没有访达窗口 → 交给系统新建（0.8 秒后仍无窗口才补建）")
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
                guard let self, self.finderOnScreenWindowCount() == 0 else { return }
                self.log("0.8 秒后仍无访达窗口 → NewWin 补建")
                self.performCreateNewFinderWindow()
            }
            return
        }
        log("访达在前台且已有窗口（\(before) 个）→ NewWin 立即新建访达窗口")
        performCreateNewFinderWindow()
    }

    /// 真正新建访达窗口，并记录从开始到完成的耗时（毫秒，写日志用于验证响应速度）
    private func performCreateNewFinderWindow() {
        let start = DispatchTime.now()
        let ok = createNewFinderWindow()
        let ms = Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1_000_000
        log(String(format: "新建访达窗口%@，耗时 %.0f ms", ok ? "完成" : "失败", ms))
        if !ok {
            fallbackNewWindow()
            if DockClickWatcher.automationStatus() != .authorized {
                presentAutomationAlertIfNeeded()
            }
        }
    }

    /// 未授权「辅助功能」时的引导弹窗：一次说清「去哪里开、怎么开」——
    /// 1) 监听权限：系统设置 → 隐私与安全性 → 辅助功能（27.3 起为「系统与 App 保护覆盖」）；
    /// 2) 自动化：首次点访达图标时系统弹窗点「允许」。
    /// 注意：Gatekeeper 首次放行发生在 App 启动之前（界面根本还没渲染），只写在安装说明 / README / 发布说明里。
    private func presentAccessibilityGuideIfNeeded() {
        guard !warnedAccessibility, !DockClickWatcher.isTrusted else { return }
        warnedAccessibility = true
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        if DockClickWatcher.isNewPermissionModel {
            // macOS 27.3 起：原「辅助功能」改为「系统与 App 保护覆盖」，改为在设置里手动 + 添加应用并逐项确认
            alert.messageText = "还需要在「系统与 App 保护覆盖」里授权 NewWin"
            alert.informativeText = """
            macOS 27.3 改了授权方式（原来的「辅助功能」已改为「系统与 App 保护覆盖」），需要手动添加 NewWin：

            1. 点下面「打开系统设置…」，进入 系统设置 → 隐私与安全性 → 系统与 App 保护覆盖
            2. 点列表左下角「+」，从 应用程序 里选 NewWin
            3. 点「覆盖系统保护」（不要点「选取 App」，那会限制 NewWin 只能控制选中的 App）
            4. 弹出的红色风险说明逐项点确认，最后点「允许系统与 App 保护覆盖」，用触控 ID 或密码确认
            5. 授权完成后回到 NewWin 设置窗口，点「重新打开 NewWin」（或退出后从 应用程序 重新打开）才会生效

            自动化权限（新建窗口用）：第一次点访达图标时系统会问「是否允许 NewWin 控制访达」，点「允许」。
            开机自动启动：默认已自动开启，无需操作。
            """
        } else {
            alert.messageText = "还需要你手动打开「辅助功能」权限"
            alert.informativeText = """
            NewWin 需要两项系统权限，授权后不用重启，会自动开始工作：

            1. 辅助功能（监听访达图标的点击）
               点下方「打开系统设置…」，在 系统设置 → 隐私与安全性 → 辅助功能 里打开 NewWin 的开关。

            2. 自动化（新建访达窗口）
               第一次点访达图标时系统会问「是否允许 NewWin 控制访达」，点「允许」。

            3. 开机自动启动（默认已自动开启，无需操作）
               NewWin 已登记到 系统设置 → 通用 → 登录项，重启电脑后会自动在后台待命；如果被系统拦下，还会再弹窗提示你去登录项里允许。
            """
        }
        alert.addButton(withTitle: "打开系统设置…")
        alert.addButton(withTitle: "稍后")
        if alert.runModal() == .alertFirstButtonReturn {
            if DockClickWatcher.isNewPermissionModel {
                // 27.3 起授权必须在设置面板里手动「+」添加并逐项确认，直接打开「系统与 App 保护覆盖」面板
                DockClickWatcher.openAccessibilitySettings()
            } else {
                // 先走系统弹窗（会把 NewWin 加进辅助功能列表）；
                // 如果之前拒绝过导致系统不再弹窗，就直接打开辅助功能设置面板兜底。
                DockClickWatcher.requestTrust()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                    if !DockClickWatcher.isTrusted {
                        DockClickWatcher.openAccessibilitySettings()
                    }
                }
            }
        }
    }

    /// 新建窗口失败（通常是「允许控制访达」被拒绝或没点到「允许」）时，明确告诉用户去哪里开权限。
    private func presentAutomationAlertIfNeeded() {
        guard !warnedAutomation else { return }
        warnedAutomation = true
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "NewWin 需要「控制访达」的权限才能多开窗口"
        alert.informativeText = "在 系统设置 → 隐私与安全性 → 自动化 里勾选 NewWin 下的「访达」。也可以打开 NewWin 设置窗口，在「自动化权限」那一行点「去授权…」或「打开设置…」。授权后再回到访达点一下 Dock 图标。"
        alert.addButton(withTitle: "去授权…")
        alert.addButton(withTitle: "稍后")
        if alert.runModal() == .alertFirstButtonReturn {
            if DockClickWatcher.automationStatus() == .denied {
                DockClickWatcher.openAutomationSettings()
            } else {
                DockClickWatcher.requestAutomation()
            }
            NotificationCenter.default.post(name: .newWinPermissionChanged, object: nil)
        }
    }

    // MARK: - AppleScript（主路径）

    /// 执行 AppleScript；新建窗口脚本会被缓存复用（同一文件夹时不再每次重新编译），省下编译耗时
    @discardableResult
    private func runAppleScript(_ source: String, cacheAsCreateScript: Bool = false) -> Bool {
        var error: NSDictionary?
        let script: NSAppleScript
        if cacheAsCreateScript, cachedCreateScriptSource == source, let cached = cachedCreateScript {
            script = cached
        } else {
            guard let compiled = NSAppleScript(source: source) else { return false }
            if cacheAsCreateScript {
                cachedCreateScriptSource = source
                cachedCreateScript = compiled
            }
            script = compiled
        }
        _ = script.executeAndReturnError(&error)
        if let error {
            let code = error[NSAppleScript.errorNumber] ?? "?"
            let msg = error[NSAppleScript.errorMessage] ?? ""
            log("AppleScript 失败: \(code) \(msg)")
            return false
        }
        return true
    }

    /// 目标文件夹的 AppleScript 字符串（转义反斜杠与双引号）
    private var targetFolderPathScript: String {
        SettingsStore.currentFolderURL.path
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
    }

    /// 新建一个访达窗口，打开设置里指定的文件夹（默认：用户主目录）。
    /// 访达此时一定在前台（调用前已检查），所以脚本里不再多写一句 activate（少一个 Apple Event 往返）。
    private func createNewFinderWindow() -> Bool {
        let path = targetFolderPathScript
        log("新建窗口的文件夹 = \(SettingsStore.currentFolderURL.path)")
        return runAppleScript("""
        tell application "Finder"
            make new Finder window to (POSIX file "\(path)" as alias)
        end tell
        """, cacheAsCreateScript: true)
    }

    // MARK: - 兜底（用户拒绝自动化权限时，不依赖 Apple Events）

    private func fallbackNewWindow() {
        // 通过 LaunchServices 让访达打开指定文件夹 → 会新开一个访达窗口
        NSWorkspace.shared.open(SettingsStore.currentFolderURL)
    }

    // MARK: - 窗口计数

    /// 屏幕上可见的访达窗口（普通层级、尺寸正常）数量。
    /// 注意：CGWindowListCopyWindowInfo 的 kCGWindowOwnerName 会被系统本地化（中文系统是「访达」而不是「Finder」），
    /// 不能用名字判断，必须用访达进程的 PID。
    private func finderOnScreenWindowCount() -> Int {
        guard let finderPID = NSRunningApplication.runningApplications(withBundleIdentifier: finderBundleID).first?.processIdentifier else {
            return 0
        }
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return 0
        }
        var count = 0
        for info in list {
            guard let pid = info[kCGWindowOwnerPID as String] as? Int32, pid == finderPID else { continue }
            let layer = info[kCGWindowLayer as String] as? Int ?? 0
            guard layer == 0 else { continue }
            if let b = info[kCGWindowBounds as String] as? [String: CGFloat] {
                let w = b["Width"] ?? 0
                let h = b["Height"] ?? 0
                if w > 120 && h > 80 { count += 1 }
            }
        }
        return count
    }

    // MARK: - 日志

    /// 日志同时写 stderr（终端启动时可见）和 ~/Library/Logs/NewWin.log（从访达启动时用于远程排障）
    private func log(_ msg: String) {
        logNewWin(msg)
    }
}

// MARK: - 入口

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory) // 常驻后台：Dock 只保留访达图标，NewWin 只在菜单栏留小图标
app.run()
