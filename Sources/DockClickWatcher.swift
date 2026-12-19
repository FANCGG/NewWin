import AppKit
import ApplicationServices
import Carbon

/// 监听对 Dock 上「访达」图标的点击。
///
/// 原理：Dock 与访达都是受 SIP 保护的系统进程，不能注入、也不能改它们的行为。
/// 这里只做「旁听 + 补动作」：
///   1. 全局监听鼠标左键按下（不拦截，系统自己的反应照常发生）；
///   2. 用辅助功能接口对点击坐标做命中测试，确认点的是 Dock 里的访达图标；
///   3. 命中后回调给 AppDelegate，由它决定要不要补一个新访达窗口。
///
/// 需要「辅助功能」权限（系统设置 → 隐私与安全性 → 辅助功能）。
final class DockClickWatcher {

    /// 命中访达 Dock 图标时的回调（主线程派发）
    private let onFinderIconClick: () -> Void
    private var monitor: Any?

    /// 是否已在监听
    var isMonitoring: Bool { monitor != nil }

    init(onFinderIconClick: @escaping () -> Void) {
        self.onFinderIconClick = onFinderIconClick
    }

    deinit { stop() }

    // MARK: - 权限

    /// macOS 27.3（Golden Gate）起授权方式改变：原来的「辅助功能」权限改为「系统与 App 保护覆盖」，
    /// 需要用户在 系统设置 → 隐私与安全性 → 系统与 App 保护覆盖 里点「+」添加 App、选「覆盖系统保护」、
    /// 逐项确认风险说明，最后点「允许系统与 App 保护覆盖」；且授权后要重新打开 App 才生效。
    static var isNewPermissionModel: Bool {
        ProcessInfo.processInfo.isOperatingSystemAtLeast(
            OperatingSystemVersion(majorVersion: 27, minorVersion: 3, patchVersion: 0)
        )
    }

    /// 当前系统里这项权限在设置面板中的名字（27.3 起叫「系统与 App 保护覆盖」，之前叫「辅助功能」）
    static var permissionPanelName: String {
        isNewPermissionModel ? "系统与 App 保护覆盖" : "辅助功能"
    }

    /// 当前系统里去开这项权限的菜单路径
    static var permissionSettingsPath: String {
        "系统设置 → 隐私与安全性 → \(permissionPanelName)"
    }

    /// 辅助功能是否已授权
    static var isTrusted: Bool { AXIsProcessTrusted() }

    /// 请求辅助功能授权：系统会弹窗说明，并把 NewWin 加进「辅助功能」列表
    static func requestTrust() {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
    }

    /// 打开 系统设置 → 隐私与安全性 → 辅助功能（用户手动打开 NewWin 开关的地方）
    static func openAccessibilitySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: - 自动化权限（控制访达，新建窗口必需）

    /// 「允许 NewWin 控制访达」的授权状态。对应 系统设置 → 隐私与安全性 → 自动化。
    enum AutomationPermission: Equatable {
        case authorized        // 已授权：可以用 AppleScript 让访达新建窗口
        case notDetermined     // 还没问过：可触发系统弹窗询问
        case denied            // 曾被拒绝：不会再弹窗，只能去系统设置里手动勾选
        case unavailable       // 访达未运行或系统返回其它错误
    }

    private static let aeNotPermitted: OSStatus = -1743       // errAEEventNotPermitted
    private static let aeWouldRequireConsent: OSStatus = -1744 // errAEEventWouldRequireUserConsent

    private static func automationTarget() -> NSAppleEventDescriptor {
        NSAppleEventDescriptor(bundleIdentifier: "com.apple.finder")
    }

    /// 查询「控制访达」是否已授权（不会弹任何窗口）
    static func automationStatus() -> AutomationPermission {
        let raw = automationTarget().aeDesc
        let st = AEDeterminePermissionToAutomateTarget(
            raw, AEEventClass(typeWildCard), AEEventID(typeWildCard), false
        )
        switch st {
        case noErr: return .authorized
        case aeWouldRequireConsent: return .notDetermined
        case aeNotPermitted: return .denied
        default: return .unavailable
        }
    }

    /// 触发系统的「允许 NewWin 控制访达」弹窗（仅在还没问过时有效），返回最新状态
    @discardableResult
    static func requestAutomation() -> AutomationPermission {
        let raw = automationTarget().aeDesc
        _ = AEDeterminePermissionToAutomateTarget(
            raw, AEEventClass(typeWildCard), AEEventID(typeWildCard), true
        )
        return automationStatus()
    }

    /// 打开 系统设置 → 隐私与安全性 → 自动化（用户拒绝过弹窗后只能在这里手动打开）
    static func openAutomationSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation") {
            NSWorkspace.shared.open(url)
        }
    }

    static func automationDescription(_ s: AutomationPermission) -> String {
        switch s {
        case .authorized: return "authorized（已允许控制访达）"
        case .notDetermined: return "notDetermined（首次点击时需在系统弹窗点「允许」）"
        case .denied: return "denied（曾被拒绝，需去 系统设置 → 隐私与安全性 → 自动化 勾选 NewWin 的访达）"
        case .unavailable: return "unavailable"
        }
    }

    // MARK: - 监听

    /// 启动全局点击监听；未授权时返回 false（可反复调用，授权后会自动成功）
    @discardableResult
    func startIfNeeded() -> Bool {
        if monitor != nil { return true }
        guard Self.isTrusted else { return false }
        monitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown]) { [weak self] _ in
            self?.handleMouseDown()
        }
        return monitor != nil
    }

    func stop() {
        if let m = monitor {
            NSEvent.removeMonitor(m)
            monitor = nil
        }
    }

    private func handleMouseDown() {
        // CGEvent(source: nil)?.location 是左上角原点的全局坐标，与辅助功能接口的坐标系一致
        guard let loc = CGEvent(source: nil)?.location else { return }
        guard Self.hitTestFinderDockItem(at: loc) else { return }
        DispatchQueue.main.async { [weak self] in
            self?.onFinderIconClick()
        }
    }

    // MARK: - Dock 命中测试

    /// 点击坐标是否落在 Dock 的「访达」图标上
    static func hitTestFinderDockItem(at p: CGPoint) -> Bool {
        guard let dock = dockApplication() else { return false }
        let dockApp = AXUIElementCreateApplication(dock.processIdentifier)
        var hit: AXUIElement?
        let err = AXUIElementCopyElementAtPosition(dockApp, Float(p.x), Float(p.y), &hit)
        guard err == .success, let hit else { return false }
        return isFinderDockItem(hit)
    }

    /// 判断一个辅助功能元素是不是 Dock 里的访达图标：
    /// 角色 AXDockItem、子角色 AXApplicationDockItem、标题等于访达的本地化名字（中文系统是「访达」）。
    static func isFinderDockItem(_ el: AXUIElement) -> Bool {
        guard copyString(el, kAXRoleAttribute) == "AXDockItem",
              copyString(el, kAXSubroleAttribute) == "AXApplicationDockItem" else { return false }
        return finderNames.contains(copyString(el, kAXTitleAttribute))
    }

    /// 访达在 Dock 上的标题随系统语言变化（中文「访达」/ 英文「Finder」等）
    static var finderNames: Set<String> {
        var names: Set<String> = ["Finder", "访达", "訪達"]
        if let localized = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.finder").first?.localizedName {
            names.insert(localized)
        }
        return names
    }

    // MARK: - 自检（--selftest-dock）

    /// 核对权限与 Dock 命中测试是否可用，返回是否通过及诊断文本
    static func diagnose() -> (ok: Bool, text: String) {
        var lines: [String] = []
        guard isTrusted else {
            let newModel = isNewPermissionModel
                ? "\nmacOS 27.3 起：点「+」添加 NewWin → 点「覆盖系统保护」→ 逐项确认风险说明 → 点「允许系统与 App 保护覆盖」→ 退出并重新打开 NewWin。"
                : ""
            return (false, "AX_TRUSTED=false：未授权「\(permissionPanelName)」权限，无法监听点击或读取 Dock。\n请在 \(permissionSettingsPath) 中打开 NewWin。\(newModel)")
        }
        lines.append("AX_TRUSTED=true")
        lines.append("PERMISSION_MODEL=\(isNewPermissionModel ? "SystemAppProtectionOverride(27.3+)" : "Accessibility")")
        lines.append("AUTOMATION=\(automationDescription(automationStatus()))")
        guard let dock = dockApplication() else {
            return (false, lines.joined(separator: "\n") + "\n找不到 Dock 进程（com.apple.dock）")
        }
        let dockApp = AXUIElementCreateApplication(dock.processIdentifier)

        var found: AXUIElement?
        func walk(_ el: AXUIElement, _ depth: Int) {
            if found != nil || depth > 6 { return }
            if isFinderDockItem(el) { found = el; return }
            for child in (copyChildren(el)) { walk(child, depth + 1) }
        }
        walk(dockApp, 0)

        guard let item = found else {
            lines.append("Dock 节点里没找到访达图标（标题候选：\(finderNames.sorted().joined(separator: "/"))）")
            return (false, lines.joined(separator: "\n"))
        }
        lines.append("Dock 中找到访达图标：标题=\(copyString(item, kAXTitleAttribute))")
        guard let pos = copyPoint(item), let size = copySize(item) else {
            lines.append("读取访达图标位置/尺寸失败")
            return (false, lines.joined(separator: "\n"))
        }
        lines.append("位置=(\(Int(pos.x)),\(Int(pos.y))) 尺寸=\(Int(size.width))x\(Int(size.height))")
        let center = CGPoint(x: pos.x + size.width / 2, y: pos.y + size.height / 2)
        let hit = hitTestFinderDockItem(at: center)
        lines.append("中心点(\(Int(center.x)),\(Int(center.y))) 命中测试：\(hit ? "命中访达图标" : "未命中")")
        return (hit, lines.joined(separator: "\n"))
    }

    // MARK: - 辅助功能读取

    private static func dockApplication() -> NSRunningApplication? {
        NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first
    }

    private static func copyAttribute(_ el: AXUIElement, _ name: String) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, name as CFString, &value) == .success else { return nil }
        return value
    }

    private static func copyString(_ el: AXUIElement, _ name: String) -> String {
        (copyAttribute(el, name) as? String) ?? ""
    }

    private static func copyChildren(_ el: AXUIElement) -> [AXUIElement] {
        (copyAttribute(el, kAXChildrenAttribute) as? [AXUIElement]) ?? []
    }

    private static func copyPoint(_ el: AXUIElement) -> CGPoint? {
        guard let raw = copyAttribute(el, kAXPositionAttribute) else { return nil }
        var p = CGPoint.zero
        guard AXValueGetValue(raw as! AXValue, .cgPoint, &p) else { return nil }
        return p
    }

    private static func copySize(_ el: AXUIElement) -> CGSize? {
        guard let raw = copyAttribute(el, kAXSizeAttribute) else { return nil }
        var s = CGSize.zero
        guard AXValueGetValue(raw as! AXValue, .cgSize, &s) else { return nil }
        return s
    }
}
