import Foundation
import ServiceManagement

/// 登录时自动启动（macOS 13+ 官方接口 SMAppService）。
/// 注册后 NewWin 会出现在「系统设置 → 通用 → 登录项」里，用户可随时自行关闭。
enum LoginItem {

    /// 是否已注册为登录项并处于启用状态
    static var isEnabled: Bool {
        SMAppService.mainApp.status == .enabled
    }

    /// 已被用户禁止，需要到系统设置里允许
    static var requiresApproval: Bool {
        SMAppService.mainApp.status == .requiresApproval
    }

    /// 供日志与自检使用的状态文字
    static var statusDescription: String {
        switch SMAppService.mainApp.status {
        case .enabled: return "enabled（已启用）"
        case .notRegistered: return "notRegistered（未注册）"
        case .requiresApproval: return "requiresApproval（需在系统设置中允许）"
        case .notFound: return "notFound（找不到主应用）"
        @unknown default: return "unknown"
        }
    }

    /// 开启/关闭登录时自动启动。返回 nil 表示成功，否则为错误说明。
    @discardableResult
    static func setEnabled(_ enabled: Bool) -> String? {
        let service = SMAppService.mainApp
        do {
            if enabled {
                if service.status != .enabled { try service.register() }
            } else {
                if service.status == .enabled || service.status == .requiresApproval {
                    try service.unregister()
                }
            }
            return nil
        } catch {
            let ns = error as NSError
            return "\(ns.localizedDescription)（\(ns.domain) \(ns.code)）"
        }
    }

    /// 关闭时打开「系统设置 → 通用 → 登录项」
    static func openSystemSettingsLoginItems() {
        SMAppService.openSystemSettingsLoginItems()
    }
}
