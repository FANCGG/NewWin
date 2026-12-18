import AppKit
import CoreGraphics

// NewWin
// 点击图标（含冷启动 / 再次点击 Dock 图标）时：
//   1. 若点击前访达在前台        → 新建一个访达窗口
//   2. 否则                      → 激活已有访达窗口；若一个窗口都没有 → 新建一个
// 窗口本身全部是真正的访达窗口，其余功能与访达完全一致。

/// 标准「编辑」菜单的响应链动作（由当前第一响应者如 NSTextView 实现）
@objc private protocol EditMenuActions {
    func undo(_ sender: Any?)
    func redo(_ sender: Any?)
    func cut(_ sender: Any?)
    func copy(_ sender: Any?)
    func paste(_ sender: Any?)
    func selectAll(_ sender: Any?)
}

final class AppDelegate: NSObject, NSApplicationDelegate {

    private let finderBundleID = "com.apple.finder"
    private var myBundleID: String { Bundle.main.bundleIdentifier ?? "com.fancg.newwin" }

    /// 最近一次处于前台的非自身应用（用于判断“点击前访达是否在前台”）
    private var lastExternalBundleID: String?
    private var handledLaunch = false
    private var isDryRun = false
    private var isSettingsLaunch = false
    private var statusItem: NSStatusItem?

    // MARK: - 生命周期

    func applicationWillFinishLaunching(_ notification: Notification) {
        isDryRun = CommandLine.arguments.contains("--dry-run")
        isSettingsLaunch = CommandLine.arguments.contains("--settings")

        installMainMenu()
        applyMenuBarIconPreference()

        // 设置窗口里勾选/取消「在菜单栏显示 NewWin 图标」时立即生效
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(menuBarIconSettingChanged),
            name: .newWinMenuBarIconChanged,
            object: nil
        )

        // 在任何激活发生之前，记录点击图标那一刻的前台应用
        if let front = NSWorkspace.shared.frontmostApplication,
           front.bundleIdentifier != myBundleID {
            lastExternalBundleID = front.bundleIdentifier
        }
        log("willFinish: 点击前的前台应用 = \(lastExternalBundleID ?? "nil")")

        // 持续跟踪系统前台应用（忽略自己），供后续点击 Dock 图标时判断
        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(activeApplicationChanged(_:)),
            name: NSWorkspace.didActivateApplicationNotification,
            object: nil
        )
    }

    @objc private func activeApplicationChanged(_ note: Notification) {
        guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
              let bid = app.bundleIdentifier,
              bid != myBundleID else { return }
        lastExternalBundleID = bid
        log("前台应用 -> \(bid)")
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard !handledLaunch else { return }
        handledLaunch = true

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
                    keys[it.keyEquivalent + "|" + String(it.keyEquivalentModifierMask.intersection([.command, .shift, .option, .control]).rawValue)] = it.title
                }
            }
            var missing: [String] = []
            for (name, key) in required {
                let mods: NSEvent.ModifierFlags = [.command]
                let k = key + "|" + String(mods.rawValue)
                if keys[k] == nil { missing.append(name) } 
            }
            print("menu keys: " + keys.keys.sorted().joined(separator: ", "))
            print(missing.isEmpty ? "PASS 标准快捷键菜单项齐全" : "FAIL 缺少: " + missing.joined(separator: ", "))
            fflush(stdout)
            exit(missing.isEmpty ? 0 : 1)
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

        if isSettingsLaunch {
            // 调试/直达入口：--settings 直接打开设置窗口，不触发窗口逻辑
            SettingsWindowController.shared.show()
            return
        }
        handleIconClick(source: "launch")

        // 静默检查更新：启动 6 秒后查一次，24 小时内只查一次；不弹窗、不打扰。
        // 发现新版且开启了自动更新（默认开启）→ 后台直接下载、校验、替换、重启，
        // 不需要用户先手动退出旧版，也不需要拖 DMG 覆盖。
        if !isDryRun {
            DispatchQueue.main.asyncAfter(deadline: .now() + 6) { [weak self] in
                UpdateChecker.shared.checkIfNeeded { didCheck in
                    guard didCheck, SettingsStore.autoUpdate, UpdateChecker.shared.hasUpdate else { return }
                    self?.startSilentAutoUpdate()
                }
            }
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

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        handleIconClick(source: "reopen")
        return false
    }

    /// Dock 图标右键菜单：只放「设置…」。
    /// 系统会自动在下面补上「选项 / 显示所有窗口 / 隐藏 / 退出」，不要再自己加退出，否则重复。
    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        let menu = NSMenu()
        let settingsItem = NSMenuItem(title: "设置…", action: #selector(openSettings), keyEquivalent: "")
        settingsItem.target = self
        menu.addItem(settingsItem)
        return menu
    }

    @objc private func menuBarIconSettingChanged() {
        applyMenuBarIconPreference()
    }

    /// 按用户设置显示或移除菜单栏图标
    private func applyMenuBarIconPreference() {
        if SettingsStore.showMenuBarIcon {
            if statusItem == nil { installStatusItem() }
        } else if let item = statusItem {
            NSStatusBar.system.removeStatusItem(item)
            statusItem = nil
        }
    }

    /// 常驻菜单栏图标：点开即可看到「设置…」「退出 NewWin」。
    /// （菜单栏图标没有系统自带的退出项，所以这里保留自己的「退出 NewWin」；用户可在设置里关掉它。）
    private func installStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = item.button {
            let image = NSImage(systemSymbolName: "macwindow.badge.plus", accessibilityDescription: "NewWin")
            image?.isTemplate = true
            button.image = image
            button.toolTip = "NewWin：点一下再开一个访达窗口"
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
        NSApp.terminate(nil)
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

    // MARK: - 核心逻辑

    private func handleIconClick(source: String) {
        let finderWasFrontmost = (lastExternalBundleID == finderBundleID)
        log("图标被点击 [\(source)]：上次前台 = \(lastExternalBundleID ?? "nil")，访达在前台 = \(finderWasFrontmost)")
        let folderNote: String
        if let saved = SettingsStore.savedFolderPath {
            folderNote = SettingsStore.isValidDirectory(saved) ? "（自定义）" : "（自定义路径已失效，回退到用户主目录）"
        } else {
            folderNote = "（默认：用户主目录）"
        }
        log("目标文件夹 = \(SettingsStore.currentFolderURL.path)\(folderNote)")

        if finderWasFrontmost {
            // 需求 2（核心）：访达已经在屏幕最前 → 直接新建窗口
            log("→ 新建访达窗口")
            if !isDryRun && !createNewFinderWindow() {
                fallbackNewWindow()
            }
        } else {
            // 需求 1：激活已打开的访达窗口；没有窗口则新建
            log("→ 激活访达；若无窗口则新建")
            if !isDryRun && !activateFinderOrCreateWindow() {
                fallbackActivateOrNew()
            }
        }
    }

    // MARK: - AppleScript（主路径）

    @discardableResult
    private func runAppleScript(_ source: String) -> Bool {
        var error: NSDictionary?
        guard let script = NSAppleScript(source: source) else { return false }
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

    /// 新建一个访达窗口，打开设置里指定的文件夹（默认：用户主目录）
    private func createNewFinderWindow() -> Bool {
        let path = targetFolderPathScript
        log("新建窗口的文件夹 = \(SettingsStore.currentFolderURL.path)")
        return runAppleScript("""
        tell application "Finder"
            activate
            make new Finder window to (POSIX file "\(path)" as alias)
        end tell
        """)
    }

    /// 有窗口就激活；一个窗口都没有就新建
    private func activateFinderOrCreateWindow() -> Bool {
        let path = targetFolderPathScript
        log("无窗口时新建的文件夹 = \(SettingsStore.currentFolderURL.path)")
        return runAppleScript("""
        tell application "Finder"
            activate
            if (count of Finder windows) is 0 then
                make new Finder window to (POSIX file "\(path)" as alias)
            end if
        end tell
        """)
    }

    // MARK: - 兜底（用户拒绝自动化权限时，不依赖 Apple Events）

    private func fallbackNewWindow() {
        // 通过 LaunchServices 让访达打开指定文件夹 → 会新开一个访达窗口
        NSWorkspace.shared.open(SettingsStore.currentFolderURL)
    }

    private func fallbackActivateOrNew() {
        if let finder = NSRunningApplication.runningApplications(withBundleIdentifier: finderBundleID).first {
            finder.activate(options: [.activateAllWindows])
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            guard let self else { return }
            if !self.hasOnScreenFinderWindow() {
                self.fallbackNewWindow()
            }
        }
    }

    private func hasOnScreenFinderWindow() -> Bool {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return true // 拿不到窗口列表时倾向于不再重复开窗
        }
        for info in list {
            guard let owner = info[kCGWindowOwnerName as String] as? String, owner == "Finder" else { continue }
            let layer = info[kCGWindowLayer as String] as? Int ?? 0
            guard layer == 0 else { continue }
            if let b = info[kCGWindowBounds as String] as? [String: CGFloat] {
                let w = b["Width"] ?? 0
                let h = b["Height"] ?? 0
                if w > 120 && h > 80 { return true }
            }
        }
        return false
    }

    // MARK: - 日志

    private func log(_ msg: String) {
        let line = "[NewWin] \(msg)\n"
        if let data = line.data(using: .utf8) {
            FileHandle.standardError.write(data)
        }
    }
}

// MARK: - 入口

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.regular) // 需要常驻 Dock 图标
app.run()
