import AppKit
import Foundation
import CryptoKit

/// 一键更新：下载 → 校验 SHA-256 → 挂载 → 复制 → 起后台脚本 → 自己退出 → 脚本替换并重开。
///
/// 为什么必须用外部脚本：运行中的 App 不能删掉自己（整个 bundle 正在被系统持有），
/// 只能先退出，由独立进程接手替换。脚本每一步都有回滚：替换失败会把旧版本挪回来。
final class UpdateInstaller {
    static let shared = UpdateInstaller()

    /// 本机自签名证书名（与 build.sh 一致）。装完新版本后重签回同一身份，
    /// 否则「控制访达」的自动化授权会因为签名身份变化而失效。
    static let signingIdentity = "Nod Self Signed"

    private(set) var busy = false
    private var runner: Process?
    private var silentMode = false
    private let logPath = NSHomeDirectory() + "/Library/Logs/NewWinUpdate.log"

    /// 返回 nil = 已开始（随后 App 会自己退出）；否则是给人看的失败原因。
    /// silent = true 用于后台自动更新：失败时只写日志，不弹任何窗口。
    func start(silent: Bool = false) -> String? {
        guard !busy else { return "已经在更新了，稍等一下" }

        let c = UpdateChecker.shared
        guard let url = c.downloadURL else { return "下载地址缺失，先点一次「检查更新」" }

        let appPath = Bundle.main.bundlePath
        let parent = (appPath as NSString).deletingLastPathComponent
        guard FileManager.default.isWritableFile(atPath: parent) else {
            return "NewWin 所在的 \(parent) 没有写权限，只能手动更新"
        }

        silentMode = silent
        busy = true
        DispatchQueue.global(qos: .userInitiated).async {
            self.prepare(url: url, appPath: appPath)
        }
        return nil
    }

    // MARK: - 主流程（后台线程）

    private func prepare(url: URL, appPath: String) {
        let fm = FileManager.default
        let tag = String(UUID().uuidString.prefix(8))
        let work = NSTemporaryDirectory() + "newwin-update-" + tag
        // 脚本放在 work 之外：脚本最后要删掉 work，不能把自己一起删了
        let scriptPath = NSTemporaryDirectory() + "newwin-replace-" + tag + ".sh"
        try? fm.createDirectory(atPath: NSHomeDirectory() + "/Library/Logs", withIntermediateDirectories: true)

        do {
            try fm.createDirectory(atPath: work, withIntermediateDirectories: true)
        } catch {
            return fail("没法创建临时目录")
        }

        guard let data = download(url), data.count > 20000 else {
            return fail("下载失败，检查网络后重试")
        }

        // 校验：宁可中止，也不要装一个坏包。GitHub Release 资产自带 digest（sha256:xxx）。
        let expectSHA = UpdateChecker.shared.remoteSHA256
        if !expectSHA.hasPrefix("sha256:") {
            return fail("这个版本没有校验值，为安全起见已中止，请稍后重试")
        }
        let want = String(expectSHA.dropFirst("sha256:".count))
        let got = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        guard got == want else {
            return fail("安装包校验没通过（可能下载被截断），已中止")
        }

        let dmg = work + "/NewWin.dmg"
        do { try data.write(to: URL(fileURLWithPath: dmg)) } catch { return fail("写入磁盘失败") }

        let mnt = work + "/mnt"
        try? fm.createDirectory(atPath: mnt, withIntermediateDirectories: true)
        guard shell("/usr/bin/hdiutil", ["attach", dmg, "-nobrowse", "-quiet", "-mountpoint", mnt]) else {
            return fail("打不开安装包")
        }

        guard let appName = (try? fm.contentsOfDirectory(atPath: mnt))?.first(where: { $0.hasSuffix(".app") }) else {
            _ = shell("/usr/bin/hdiutil", ["detach", mnt, "-quiet"])
            return fail("安装包里没找到 NewWin.app")
        }

        let newApp = work + "/" + appName
        guard shell("/usr/bin/ditto", [mnt + "/" + appName, newApp]) else {
            _ = shell("/usr/bin/hdiutil", ["detach", mnt, "-quiet"])
            return fail("复制新版本失败")
        }
        _ = shell("/usr/bin/hdiutil", ["detach", mnt, "-quiet"])

        // 交给脚本：等本进程退出 → 备份旧版 → 换上新版 → 清隔离属性 → 重签 → 重开
        let script = """
        #!/bin/sh
        APP='\(appPath)'
        NEW='\(newApp)'
        BAK='\(work)/old.app'
        WORK='\(work)'
        LOG='\(logPath)'
        IDENTITY='\(Self.signingIdentity)'

        i=0
        while pgrep -x NewWin >/dev/null 2>&1 && [ $i -lt 300 ]; do
          sleep 0.1
          i=$((i+1))
        done
        sleep 0.4

        if [ ! -d "$NEW" ]; then
          echo "$(date '+%F %T') missing new app" >> "$LOG"
          open "$APP" 2>/dev/null
          rm -rf "$WORK"
          exit 1
        fi

        rm -rf "$BAK"
        if ! mv "$APP" "$BAK" 2>>"$LOG"; then
          echo "$(date '+%F %T') backup failed" >> "$LOG"
          open "$APP" 2>/dev/null
          rm -rf "$WORK"
          exit 1
        fi

        if ditto "$NEW" "$APP" 2>>"$LOG"; then
          xattr -cr "$APP" 2>/dev/null

          # 本机装了自签名证书就重签回同一身份，避免更新后「控制访达」授权失效
          if security find-identity -v -p codesigning 2>/dev/null | grep -q "$IDENTITY"; then
            if codesign --force --sign "$IDENTITY" "$APP" 2>>"$LOG"; then
              echo "$(date '+%F %T') resigned with local cert" >> "$LOG"
            fi
          fi

          touch "$APP"
          rm -rf "$BAK"
          open "$APP"
          echo "$(date '+%F %T') updated ok" >> "$LOG"
          rm -rf "$WORK"
          exit 0
        else
          rm -rf "$APP"
          mv "$BAK" "$APP" 2>>"$LOG"
          open "$APP"
          echo "$(date '+%F %T') ditto failed, rolled back" >> "$LOG"
          rm -rf "$WORK"
          exit 1
        fi
        """

        do {
            try script.write(toFile: scriptPath, atomically: true, encoding: .utf8)
        } catch { return fail("写入更新脚本失败") }
        _ = shell("/bin/chmod", ["755", scriptPath])

        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = [scriptPath]
        do { try p.run() } catch { return fail("启动更新脚本失败") }
        runner = p

        // 给脚本一点启动时间再退出
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            exit(0)
        }
    }

    /// 清理上次更新留下的临时目录（脚本异常退出时会残留）
    func cleanStale() {
        let fm = FileManager.default
        let tmp = NSTemporaryDirectory()
        guard let items = try? fm.contentsOfDirectory(atPath: tmp) else { return }
        for name in items {
            guard name.hasPrefix("newwin-update-") || name.hasPrefix("newwin-replace-") else { continue }
            let path = tmp + name
            let created = (try? fm.attributesOfItem(atPath: path))?[.creationDate] as? Date ?? Date()
            if Date().timeIntervalSince(created) > 1800 {
                try? fm.removeItem(atPath: path)
            }
        }
    }

    private func fail(_ message: String) {
        busy = false
        appendLog("自动更新中止：\(message)")
        guard !silentMode else { return }   // 后台静默更新：失败不弹窗，下次启动再试
        DispatchQueue.main.async {
            let alert = NSAlert()
            alert.messageText = "自动更新中止了"
            alert.informativeText = message + "\n\n旧版本没有动过，可以继续用。想重试就再点一次「检查更新」。"
            alert.addButton(withTitle: "知道了")
            alert.addButton(withTitle: "去下载页")
            if alert.runModal() == .alertSecondButtonReturn {
                NSWorkspace.shared.open(UpdateChecker.pageURL)
            }
        }
    }

    private func appendLog(_ message: String) {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        let line = "\(formatter.string(from: Date())) [NewWin] \(message)\n"
        if let data = line.data(using: .utf8) {
            if let h = FileHandle(forWritingAtPath: logPath) {
                h.seekToEndOfFile()
                h.write(data)
                try? h.close()
            } else {
                try? data.write(to: URL(fileURLWithPath: logPath))
            }
        }
    }

    private func download(_ url: URL) -> Data? {
        var out: Data?
        let sem = DispatchSemaphore(value: 0)
        var req = URLRequest(url: url)
        req.timeoutInterval = 60
        req.cachePolicy = .reloadIgnoringLocalCacheData
        URLSession.shared.dataTask(with: req) { data, resp, _ in
            if let http = resp as? HTTPURLResponse, http.statusCode == 200 { out = data }
            sem.signal()
        }.resume()
        _ = sem.wait(timeout: .now() + 90)
        return out
    }

    @discardableResult
    private func shell(_ path: String, _ args: [String]) -> Bool {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return false }
        p.waitUntilExit()
        return p.terminationStatus == 0
    }
}
