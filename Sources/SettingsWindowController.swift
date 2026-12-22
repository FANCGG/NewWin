import AppKit

/// 可点击的文字链接：平时是灰色带细下划线，鼠标移上去变手型、文字加深并加粗下划线。
/// 目的：既不像蓝色链接那样抢眼，又能让人一眼看出「这里可以点」。
private final class LinkButton: NSButton {
    private let plainTitle: String
    private var hovering = false
    private var hoverTrackingArea: NSTrackingArea?

    init(title: String, target: AnyObject?, action: Selector?) {
        self.plainTitle = title
        super.init(frame: .zero)
        self.target = target
        self.action = action
        isBordered = false
        setButtonType(.momentaryChange)
        focusRingType = .none
        translatesAutoresizingMaskIntoConstraints = false
        applyTitle()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let old = hoverTrackingArea { removeTrackingArea(old) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        hoverTrackingArea = area
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .pointingHand)
    }

    override func mouseEntered(with event: NSEvent) {
        hovering = true
        applyTitle()
        window?.invalidateCursorRects(for: self)
    }

    override func mouseExited(with event: NSEvent) {
        hovering = false
        applyTitle()
        window?.invalidateCursorRects(for: self)
    }

    private func applyTitle() {
        let color: NSColor = hovering ? .labelColor : .secondaryLabelColor
        let underlineColor: NSColor = hovering ? .labelColor : .secondaryLabelColor.withAlphaComponent(0.55)
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 12),
            .foregroundColor: color,
            .underlineStyle: NSUnderlineStyle.single.rawValue,
            .underlineColor: underlineColor,
        ]
        attributedTitle = NSAttributedString(string: plainTitle, attributes: attrs)
        invalidateIntrinsicContentSize()
        needsDisplay = true
    }

    /// 宽度/高度只按文字本身算（上下留 2px 给下划线，避免被裁）。
    override var intrinsicContentSize: NSSize {
        let s = attributedTitle.size()
        return NSSize(width: ceil(s.width) + 1, height: ceil(s.height) + 4)
    }

    /// NSButton 自带的标题绘制会按单元格边框内缩几像素，导致这两行比上面的 NSTextField 文案偏右；
    /// 这里自己从 x = 0 绘制，保证与上方正文严格左对齐。
    override func draw(_ dirtyRect: NSRect) {
        let title = attributedTitle
        let s = title.size()
        let y = floor((bounds.height - s.height) / 2)
        title.draw(at: NSPoint(x: 0, y: y))
    }
}

/// 让滚动视图内容从顶部开始排（AppKit 默认原点在左下角）
private final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}

/// NewWin 的设置窗口：文件夹设置、功能特点说明、关于（版本/开发者/反馈/更新）。
/// 入口：菜单栏 NewWin 图标 →「设置…」，或右键 Dock 图标 →「设置…」，或应用菜单 ⌘,。
final class SettingsWindowController: NSObject, NSWindowDelegate {

    static let shared = SettingsWindowController()

    private var window: NSWindow?
    private let pathLabel = NSTextField(labelWithString: "")
    private let statusLabel = NSTextField(labelWithString: "")
    private var resetButton: NSButton?

    private var updateButton: NSButton?
    private var updateDot: NSView?
    private var updateStateLabel: NSTextField?
    private var progressBar: NSProgressIndicator?
    private var menuBarCheckbox: NSButton?
    private var autoUpdateCheckbox: NSButton?
    private var updateIntervalPopup: NSPopUpButton?
    private var loginCheckbox: NSButton?

    private var permStatusLabel: NSTextField?
    private var permButton: NSButton?
    private var relaunchButton: NSButton?
    private var permHintLabel: NSTextField?
    private var automationStatusLabel: NSTextField?
    private var automationButton: NSButton?
    private var headerIconView: NSImageView?
    private var uninstallHintLabel: NSTextField?

    private override init() {
        super.init()
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(updateStateChanged),
            name: .newWinUpdateStateChanged,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(permissionStateChanged),
            name: .newWinPermissionChanged,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(updateProgressChanged),
            name: UpdateInstaller.progressChanged,
            object: nil
        )
    }

    @objc private func updateStateChanged() {
        guard window?.isVisible == true else { return }
        refreshUpdateUI()
    }

    @objc private func updateProgressChanged() {
        guard window?.isVisible == true else { return }
        applyUpdateProgressUI()
    }

    @objc private func permissionStateChanged() {
        refreshPermissionUI()
    }

    // MARK: - 显示

    func show() {
        let win = window ?? makeWindow()
        window = win
        refresh()
        refreshUpdateUI()
        refreshPermissionUI()
        win.center()
        // NewWin 是 .accessory 后台应用（不占 Dock）。macOS 14 起应用激活是协作式的：
        // NSApp.activate() 对这类应用经常被系统忽略——窗口建出来了，但被别的 App 窗口压在后面，
        // 用户看到的就是「点了设置，什么都没发生」（Nod 4.0.34 在 2026-11-16 已实测并记录，NewWin 1.4.22 补上）。
        // 所以走完整链路：强制激活 + NSRunningApplication 激活 + makeKeyAndOrderFront，
        // 再把窗口临时提到浮动层 orderFrontRegardless（全局排序，不依赖激活），2.5 秒后落回普通层。
        if win.isMiniaturized { win.deminiaturize(nil) }
        NSApp.unhide(nil)
        NSApp.activate(ignoringOtherApps: true)
        NSRunningApplication.current.activate(options: [.activateAllWindows, .activateIgnoringOtherApps])
        win.makeKeyAndOrderFront(nil)
        win.level = .floating
        win.orderFrontRegardless()
        let shownWin = win
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) {
            if shownWin.level == .floating { shownWin.level = .normal }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            logNewWin("显示设置窗口：visible=\(shownWin.isVisible) key=\(shownWin.isKeyWindow) active=\(NSApp.isActive) level=\(shownWin.level.rawValue)")
        }
    }

    /// 自检用（--test-show）：返回设置窗口的显示状态（可见 / 是否拿到焦点 / 当前层级）
    func selftestShowState() -> (visible: Bool, key: Bool, level: Int) {
        guard let w = window else { return (false, false, 0) }
        return (w.isVisible, w.isKeyWindow, w.level.rawValue)
    }

    // MARK: - 构建界面

    private func makeWindow() -> NSWindow {
        // 窗口大小与 Nod 的设置窗口一致（480×620），内容放进滚动视图，不把窗口撑大
        let w = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 480, height: 620),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        w.title = "NewWin 设置"
        w.isReleasedWhenClosed = false
        w.delegate = self

        guard let content = w.contentView else { return w }

        // ── 权限区：辅助功能（监听对访达 Dock 图标的点击）──
        let permLabel = NSTextField(labelWithString: "")
        permLabel.font = NSFont.systemFont(ofSize: 12.5, weight: .medium)
        permLabel.lineBreakMode = .byTruncatingTail
        permLabel.translatesAutoresizingMaskIntoConstraints = false
        permStatusLabel = permLabel

        let permBtn = NSButton(title: "去授权…", target: self, action: #selector(requestAccessibility))
        permBtn.bezelStyle = .rounded
        permBtn.controlSize = .small
        permBtn.font = NSFont.systemFont(ofSize: 11.5)
        permButton = permBtn

        // macOS 27.3 起新授权只对新启动的进程生效：授权后必须退出重开，这里放一个一键「重新打开」
        let relaunchBtn = NSButton(title: "重新打开 NewWin", target: self, action: #selector(relaunchAfterPermissionChange))
        relaunchBtn.bezelStyle = .rounded
        relaunchBtn.controlSize = .small
        relaunchBtn.font = NSFont.systemFont(ofSize: 11.5)
        relaunchBtn.toolTip = "授权或修改权限后，退出并重新打开 NewWin 才会生效"
        relaunchBtn.isHidden = true
        relaunchButton = relaunchBtn

        let permSpacer = NSView()
        permSpacer.setContentHuggingPriority(.init(1), for: .horizontal)
        permSpacer.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        let permRow = NSStackView(views: [permLabel, permSpacer, relaunchBtn, permBtn])
        permRow.orientation = .horizontal
        permRow.spacing = 8
        permRow.alignment = .centerY
        permRow.translatesAutoresizingMaskIntoConstraints = false

        // 自动化权限（允许 NewWin 控制访达，新建窗口必需；首次点击时系统会弹窗询问）
        let autoLabel = NSTextField(labelWithString: "")
        autoLabel.font = NSFont.systemFont(ofSize: 12.5, weight: .medium)
        autoLabel.lineBreakMode = .byTruncatingTail
        autoLabel.toolTip = "在 系统设置 → 隐私与安全性 → 自动化 里勾选 NewWin 下的「访达」"
        autoLabel.translatesAutoresizingMaskIntoConstraints = false
        automationStatusLabel = autoLabel

        let autoBtn = NSButton(title: "去授权…", target: self, action: #selector(requestAutomationPermission))
        autoBtn.bezelStyle = .rounded
        autoBtn.controlSize = .small
        autoBtn.font = NSFont.systemFont(ofSize: 11.5)
        autoBtn.toolTip = "在 系统设置 → 隐私与安全性 → 自动化 里勾选 NewWin 下的「访达」"
        autoBtn.translatesAutoresizingMaskIntoConstraints = false
        automationButton = autoBtn

        let autoSpacer = NSView()
        autoSpacer.setContentHuggingPriority(.init(1), for: .horizontal)
        autoSpacer.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        let autoRow = NSStackView(views: [autoLabel, autoSpacer, autoBtn])
        autoRow.orientation = .horizontal
        autoRow.spacing = 8
        autoRow.alignment = .centerY
        autoRow.translatesAutoresizingMaskIntoConstraints = false

        let permHint = NSTextField(wrappingLabelWithString: Self.accessibilityHintText)
        permHint.font = NSFont.systemFont(ofSize: 11)
        permHint.textColor = NSColor.secondaryLabelColor
        permHint.maximumNumberOfLines = 8
        permHint.translatesAutoresizingMaskIntoConstraints = false
        permHintLabel = permHint

        // ── 设置区：新建窗口打开的文件夹 ──
        let titleLabel = NSTextField(labelWithString: "点击 Dock 上的访达图标新建窗口时，打开这个文件夹：")
        titleLabel.font = NSFont.systemFont(ofSize: 13)

        let box = NSBox()
        box.boxType = .custom
        box.cornerRadius = 8
        box.borderWidth = 1
        box.borderColor = NSColor.separatorColor
        box.fillColor = NSColor.controlBackgroundColor
        box.contentViewMargins = .zero
        box.translatesAutoresizingMaskIntoConstraints = false
        if let boxContent = box.contentView {
            pathLabel.font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
            pathLabel.lineBreakMode = .byTruncatingMiddle
            pathLabel.isSelectable = true
            pathLabel.translatesAutoresizingMaskIntoConstraints = false
            boxContent.addSubview(pathLabel)
            NSLayoutConstraint.activate([
                box.heightAnchor.constraint(equalToConstant: 36),
                pathLabel.leadingAnchor.constraint(equalTo: boxContent.leadingAnchor, constant: 10),
                pathLabel.trailingAnchor.constraint(equalTo: boxContent.trailingAnchor, constant: -10),
                pathLabel.centerYAnchor.constraint(equalTo: boxContent.centerYAnchor),
            ])
        }

        statusLabel.font = NSFont.systemFont(ofSize: 11)
        statusLabel.textColor = NSColor.secondaryLabelColor
        statusLabel.lineBreakMode = .byWordWrapping
        statusLabel.maximumNumberOfLines = 2

        let chooseButton = NSButton(title: "选择文件夹…", target: self, action: #selector(chooseFolder))
        chooseButton.bezelStyle = .rounded

        let reset = NSButton(title: "恢复默认", target: self, action: #selector(resetToDefault))
        reset.bezelStyle = .rounded
        resetButton = reset

        let doneButton = NSButton(title: "完成", target: self, action: #selector(closeSettings))
        doneButton.bezelStyle = .rounded
        doneButton.keyEquivalent = "\r"

        // 退出软件：菜单栏图标被隐藏时也能从这里彻底退出 NewWin 后台进程
        let quitButton = NSButton(title: "退出 NewWin", target: self, action: #selector(quitApp))
        quitButton.bezelStyle = .rounded
        quitButton.toolTip = "彻底退出 NewWin（后台监听同时停止；点「应用程序」里的 NewWin 可重新启动）"

        let spacer = NSView()
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        spacer.setContentCompressionResistancePriority(.init(1), for: .horizontal)

        let buttonRow = NSStackView(views: [chooseButton, reset, spacer, quitButton, doneButton])
        buttonRow.orientation = .horizontal
        buttonRow.spacing = 8
        buttonRow.translatesAutoresizingMaskIntoConstraints = false

        // ── 分隔线：功能特点 / 设置 ──
        let separator = NSBox()
        separator.boxType = .separator
        separator.translatesAutoresizingMaskIntoConstraints = false

        // ── 顶部：软件图标 + 名称 + 定位一句话 ──
        let iconView = NSImageView()
        iconView.image = NSImage(named: NSImage.applicationIconName) ?? NSImage(named: "AppIcon")
        if iconView.image == nil {
            iconView.image = NSImage(systemSymbolName: "macwindow.badge.plus", accessibilityDescription: "NewWin")
        }
        iconView.imageScaling = .scaleProportionallyUpOrDown
        iconView.translatesAutoresizingMaskIntoConstraints = false
        headerIconView = iconView

        let nameLabel = NSTextField(labelWithString: "NewWin")
        nameLabel.font = NSFont.systemFont(ofSize: 20, weight: .semibold)
        nameLabel.textColor = NSColor.labelColor
        nameLabel.translatesAutoresizingMaskIntoConstraints = false

        let subtitleLabel = NSTextField(wrappingLabelWithString: "访达增强软件：不替代访达，也不是文件管理器，只给它加一个「再来一个窗口」按钮。")
        subtitleLabel.font = NSFont.systemFont(ofSize: 12)
        subtitleLabel.textColor = NSColor.secondaryLabelColor
        subtitleLabel.maximumNumberOfLines = 2
        subtitleLabel.lineBreakMode = .byWordWrapping
        subtitleLabel.translatesAutoresizingMaskIntoConstraints = false

        let headerText = NSStackView(views: [nameLabel, subtitleLabel])
        headerText.orientation = .vertical
        headerText.alignment = .leading
        headerText.spacing = 2
        headerText.translatesAutoresizingMaskIntoConstraints = false

        let headerView = NSView()
        headerView.translatesAutoresizingMaskIntoConstraints = false
        headerView.addSubview(iconView)
        headerView.addSubview(headerText)
        NSLayoutConstraint.activate([
            iconView.leadingAnchor.constraint(equalTo: headerView.leadingAnchor),
            iconView.centerYAnchor.constraint(equalTo: headerView.centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: 56),
            iconView.heightAnchor.constraint(equalToConstant: 56),
            iconView.topAnchor.constraint(greaterThanOrEqualTo: headerView.topAnchor),
            iconView.bottomAnchor.constraint(lessThanOrEqualTo: headerView.bottomAnchor),
            headerText.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 14),
            headerText.trailingAnchor.constraint(equalTo: headerView.trailingAnchor),
            headerText.topAnchor.constraint(equalTo: headerView.topAnchor),
            headerText.bottomAnchor.constraint(equalTo: headerView.bottomAnchor),
        ])

        // ── 说明区：功能特点（紧跟顶部，先讲清楚它是什么） ──
        let sectionTitle = NSTextField(labelWithString: "功能特点")
        sectionTitle.font = NSFont.systemFont(ofSize: 13, weight: .semibold)
        sectionTitle.translatesAutoresizingMaskIntoConstraints = false

        let item1 = featureItem(
            title: "自动判断：",
            body: "访达窗口在屏幕最前时，点 Dock 上的访达图标直接新开一个访达窗口；访达不在前台时，交给系统唤起已有窗口，一个窗口都没有才新建。"
        )
        let item2 = featureItem(
            title: "打开哪个文件夹由你决定：",
            body: "默认是用户主目录（点访达图标看到的文件夹），可在下方设置里改成任意文件夹；路径失效时自动回退。"
        )
        let item3 = featureItem(
            title: "真正的访达窗口：",
            body: "只负责窗口调度，不模拟访达；标签页、侧边栏、拖拽、快捷键与访达完全一致。"
        )
        let item4 = featureItem(
            title: "Dock 只留访达：",
            body: "NewWin 不占 Dock 图标，只在菜单栏留一个小图标（可隐藏）；它在后台监听你对访达图标的点击，系统自己的反应照旧发生。"
        )

        // ── 设置区标题 ──
        let settingsTitle = NSTextField(labelWithString: "设置")
        settingsTitle.font = NSFont.systemFont(ofSize: 13, weight: .semibold)
        settingsTitle.translatesAutoresizingMaskIntoConstraints = false

        // ── 设置区（权限 / 文件夹 / 开关）之后的分隔线 ──
        let separator3 = NSBox()
        separator3.boxType = .separator
        separator3.translatesAutoresizingMaskIntoConstraints = false

        // ── 关于区（放在最底部） ──
        let aboutTitle = NSTextField(labelWithString: "关于")
        aboutTitle.font = NSFont.systemFont(ofSize: 13, weight: .semibold)
        aboutTitle.translatesAutoresizingMaskIntoConstraints = false

        // 版本号只在 Info.plist 维护一份，界面运行时读取
        let shortVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "—"
        let versionLabel = NSTextField(labelWithString: "版本 \(shortVersion)")
        versionLabel.font = NSFont.boldSystemFont(ofSize: 13)
        versionLabel.translatesAutoresizingMaskIntoConstraints = false

        let upBtn = NSButton(title: "检查更新", target: self, action: #selector(checkUpdateTapped))
        upBtn.bezelStyle = .rounded
        upBtn.font = NSFont.systemFont(ofSize: 11.5)
        upBtn.controlSize = .small
        updateButton = upBtn

        let dot = NSView()
        dot.wantsLayer = true
        dot.layer?.backgroundColor = NSColor.controlAccentColor.cgColor
        dot.layer?.cornerRadius = 3.5
        dot.translatesAutoresizingMaskIntoConstraints = false
        dot.widthAnchor.constraint(equalToConstant: 7).isActive = true
        dot.heightAnchor.constraint(equalToConstant: 7).isActive = true
        dot.isHidden = true
        updateDot = dot

        let versionRow = NSStackView(views: [versionLabel, upBtn, dot])
        versionRow.orientation = .horizontal
        versionRow.spacing = 8
        versionRow.alignment = .centerY
        versionRow.translatesAutoresizingMaskIntoConstraints = false

        let stateLabel = NSTextField(labelWithString: "")
        stateLabel.font = NSFont.systemFont(ofSize: 11.5)
        stateLabel.textColor = NSColor.secondaryLabelColor
        stateLabel.lineBreakMode = .byWordWrapping
        stateLabel.maximumNumberOfLines = 2
        stateLabel.isHidden = true
        stateLabel.translatesAutoresizingMaskIntoConstraints = false
        updateStateLabel = stateLabel

        let bar = NSProgressIndicator()
        bar.style = .bar
        bar.controlSize = .small
        bar.minValue = 0
        bar.maxValue = 100
        bar.isIndeterminate = false
        bar.doubleValue = 0
        bar.isHidden = true
        bar.translatesAutoresizingMaskIntoConstraints = false
        progressBar = bar

        let devLabel = NSTextField(labelWithString: "开发者：大脑袋饭同学")
        devLabel.font = NSFont.systemFont(ofSize: 12)
        devLabel.textColor = NSColor.secondaryLabelColor
        devLabel.translatesAutoresizingMaskIntoConstraints = false

        let mailBtn = linkButton(title: "反馈邮箱：fancg0324@gmail.com", action: #selector(openMail))
        mailBtn.toolTip = "点击给开发者发邮件"
        let mailSpacer = NSView()
        mailSpacer.setContentHuggingPriority(.init(1), for: .horizontal)
        mailSpacer.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        let linksRow = NSStackView(views: [mailBtn, mailSpacer])
        linksRow.orientation = .horizontal
        linksRow.spacing = 14
        linksRow.translatesAutoresizingMaskIntoConstraints = false

        // 更新地址只保留这一条（GitHub 仓库链接与它是同一个页面，不再重复展示）
        let updateLinkBtn = linkButton(
            title: "更新地址：\(UpdateChecker.releasesPage)",
            action: #selector(openReleases)
        )
        updateLinkBtn.toolTip = "在浏览器中打开更新页"
        updateLinkBtn.translatesAutoresizingMaskIntoConstraints = false

        // 卸载顺序：必须「先退出进程，再删 App」——NewWin 是后台常驻程序，
        // 运行中把 App 拖进废纸篓不会结束进程，会继续留在后台。
        let uninstallHint = NSTextField(wrappingLabelWithString: "卸载：① 先点本窗口的「退出 NewWin」（或菜单栏 NewWin 图标 →「退出 NewWin」）；② 再把 NewWin 从「应用程序」拖到废纸篓；③ 卸载后可在 系统设置 → 通用 → 登录项与扩展 里移除残留的 NewWin 条目。后台常驻软件只删 App 不会自动退出，先退出再删才干净。")
        uninstallHint.font = NSFont.systemFont(ofSize: 11)
        uninstallHint.textColor = NSColor.secondaryLabelColor
        uninstallHint.maximumNumberOfLines = 5
        uninstallHint.translatesAutoresizingMaskIntoConstraints = false
        uninstallHintLabel = uninstallHint

        let autoCheck = NSButton(
            checkboxWithTitle: "自动更新（发现新版本自动下载安装，无需手动退出旧版）",
            target: self,
            action: #selector(autoUpdateToggled(_:))
        )
        autoCheck.font = NSFont.systemFont(ofSize: 12.5)
        autoCheck.translatesAutoresizingMaskIntoConstraints = false
        autoUpdateCheckbox = autoCheck

        // 自动检测更新的周期：每天 / 每周 / 每月（用户自选）
        let intervalLabel = NSTextField(labelWithString: "检测更新频率：")
        intervalLabel.font = NSFont.systemFont(ofSize: 12.5)
        intervalLabel.translatesAutoresizingMaskIntoConstraints = false
        let intervalPopup = NSPopUpButton(frame: .zero, pullsDown: false)
        intervalPopup.addItems(withTitles: UpdateCheckInterval.allCases.map { $0.title })
        intervalPopup.font = NSFont.systemFont(ofSize: 12.5)
        intervalPopup.controlSize = .regular
        intervalPopup.target = self
        intervalPopup.action = #selector(updateIntervalChanged(_:))
        intervalPopup.toolTip = "自动检测新版本的频率：每天、每周或每月检查一次；点「检查更新」按钮可随时立即检查"
        intervalPopup.translatesAutoresizingMaskIntoConstraints = false
        updateIntervalPopup = intervalPopup
        let intervalRow = NSStackView(views: [intervalLabel, intervalPopup])
        intervalRow.orientation = .horizontal
        intervalRow.alignment = .centerY
        intervalRow.spacing = 6
        intervalRow.translatesAutoresizingMaskIntoConstraints = false

        let loginCheck = NSButton(
            checkboxWithTitle: "登录时自动启动（重启后自动在后台待命）",
            target: self,
            action: #selector(loginItemToggled(_:))
        )
        loginCheck.font = NSFont.systemFont(ofSize: 12.5)
        loginCheck.translatesAutoresizingMaskIntoConstraints = false
        loginCheckbox = loginCheck

        let menuCheck = NSButton(
            checkboxWithTitle: "在菜单栏显示 NewWin 图标（隐藏后双击应用仍可打开设置）",
            target: self,
            action: #selector(menuBarToggled(_:))
        )
        menuCheck.font = NSFont.systemFont(ofSize: 12.5)
        menuCheck.translatesAutoresizingMaskIntoConstraints = false
        menuBarCheckbox = menuCheck

        // ── 底部灰色提示：首次授权与入口 ──
        let hintLabel = NSTextField(wrappingLabelWithString: "要修改设置或退出 NewWin，点屏幕右上角菜单栏的 NewWin 图标；隐藏了菜单栏图标时，双击「应用程序」或启动台里的 NewWin 也能打开本窗口。")
        hintLabel.font = NSFont.systemFont(ofSize: 11)
        hintLabel.textColor = NSColor.secondaryLabelColor
        hintLabel.maximumNumberOfLines = 3
        hintLabel.translatesAutoresizingMaskIntoConstraints = false

        let stack = NSStackView(views: [
            headerView,
            sectionTitle, item1, item2, item3, item4,
            separator,
            settingsTitle, permRow, autoRow, permHint,
            titleLabel, box, statusLabel, buttonRow,
            autoCheck, intervalRow, loginCheck, menuCheck,
            hintLabel,
            separator3,
            aboutTitle, versionRow, stateLabel, bar, devLabel, linksRow, updateLinkBtn, uninstallHint,
        ])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.setCustomSpacing(16, after: headerView)
        stack.setCustomSpacing(6, after: sectionTitle)
        stack.setCustomSpacing(14, after: item3)
        stack.setCustomSpacing(16, after: item4)
        stack.setCustomSpacing(16, after: separator)
        stack.setCustomSpacing(10, after: settingsTitle)
        stack.setCustomSpacing(6, after: permRow)
        stack.setCustomSpacing(6, after: autoRow)
        stack.setCustomSpacing(14, after: permHint)
        stack.setCustomSpacing(14, after: statusLabel)
        stack.setCustomSpacing(18, after: buttonRow)
        stack.setCustomSpacing(6, after: autoCheck)
        stack.setCustomSpacing(10, after: intervalRow)
        stack.setCustomSpacing(6, after: loginCheck)
        stack.setCustomSpacing(12, after: menuCheck)
        stack.setCustomSpacing(16, after: hintLabel)
        stack.setCustomSpacing(16, after: separator3)
        stack.setCustomSpacing(10, after: aboutTitle)
        stack.setCustomSpacing(8, after: versionRow)
        stack.setCustomSpacing(8, after: stateLabel)
        stack.setCustomSpacing(8, after: bar)
        stack.setCustomSpacing(8, after: devLabel)
        stack.setCustomSpacing(4, after: linksRow)
        stack.setCustomSpacing(12, after: updateLinkBtn)
        stack.translatesAutoresizingMaskIntoConstraints = false

        // 内容装进滚动视图：固定窗口高度，内容长了可以滚动（与 Nod 设置窗口一致）
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.scrollerStyle = .overlay
        scroll.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(scroll)
        NSLayoutConstraint.activate([
            scroll.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            scroll.topAnchor.constraint(equalTo: content.topAnchor),
            scroll.bottomAnchor.constraint(equalTo: content.bottomAnchor),
        ])

        let doc = FlippedView()
        doc.translatesAutoresizingMaskIntoConstraints = false
        scroll.documentView = doc
        doc.addSubview(stack)

        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: doc.topAnchor, constant: 18),
            stack.leadingAnchor.constraint(equalTo: doc.leadingAnchor, constant: 22),
            stack.trailingAnchor.constraint(equalTo: doc.trailingAnchor, constant: -22),
            stack.bottomAnchor.constraint(equalTo: doc.bottomAnchor, constant: -14),
            doc.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            doc.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
            doc.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
        ])
        NSLayoutConstraint.activate([
            headerView.widthAnchor.constraint(equalTo: stack.widthAnchor),
            permRow.widthAnchor.constraint(equalTo: stack.widthAnchor),
            autoRow.widthAnchor.constraint(equalTo: stack.widthAnchor),
            permHint.widthAnchor.constraint(equalTo: stack.widthAnchor),
            box.widthAnchor.constraint(equalTo: stack.widthAnchor),
            statusLabel.widthAnchor.constraint(equalTo: stack.widthAnchor),
            buttonRow.widthAnchor.constraint(equalTo: stack.widthAnchor),
            separator.widthAnchor.constraint(equalTo: stack.widthAnchor),
            item1.widthAnchor.constraint(equalTo: stack.widthAnchor),
            item2.widthAnchor.constraint(equalTo: stack.widthAnchor),
            item3.widthAnchor.constraint(equalTo: stack.widthAnchor),
            item4.widthAnchor.constraint(equalTo: stack.widthAnchor),
            hintLabel.widthAnchor.constraint(equalTo: stack.widthAnchor),
            separator3.widthAnchor.constraint(equalTo: stack.widthAnchor),
            stateLabel.widthAnchor.constraint(equalTo: stack.widthAnchor),
            bar.widthAnchor.constraint(equalTo: stack.widthAnchor),
            linksRow.widthAnchor.constraint(equalTo: stack.widthAnchor),
            updateLinkBtn.widthAnchor.constraint(lessThanOrEqualTo: stack.widthAnchor),
            uninstallHint.widthAnchor.constraint(equalTo: stack.widthAnchor),
        ])

        return w
    }

    /// 一条功能说明：圆点 + 小标题（深色加粗） + 正文（灰色），整体自动换行
    private func featureItem(title: String, body: String) -> NSTextField {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 2
        paragraph.paragraphSpacing = 1

        let text = NSMutableAttributedString()
        for (part, font, color) in [
            ("• ", NSFont.systemFont(ofSize: 12, weight: .semibold), NSColor.labelColor),
            (title, NSFont.systemFont(ofSize: 12, weight: .semibold), NSColor.labelColor),
            (body, NSFont.systemFont(ofSize: 12), NSColor.secondaryLabelColor),
        ] {
            text.append(NSAttributedString(string: part, attributes: [
                .font: font,
                .foregroundColor: color,
                .paragraphStyle: paragraph,
            ]))
        }

        let label = NSTextField(labelWithAttributedString: text)
        label.maximumNumberOfLines = 0
        label.lineBreakMode = .byWordWrapping
        label.isSelectable = false
        label.translatesAutoresizingMaskIntoConstraints = false
        return label
    }

    /// 灰色带下划线的可点击文字链接（悬停变手型并加深）
    private func linkButton(title: String, action: Selector) -> NSButton {
        LinkButton(title: title, target: self, action: action)
    }

    /// 自检用：返回设置窗口里以指定文字开头的控件（文本框 / 链接按钮）的窗口坐标左边缘 minX。
    /// 用途：核对「开发者 / 反馈邮箱 / 更新地址」这组文字是否严格左对齐（NSButton 自带绘制会有几像素内缩）。
    func textLeftEdges(prefixes: [String]) -> [String: CGFloat] {
        var result: [String: CGFloat] = [:]
        guard let content = window?.contentView else { return result }
        content.layoutSubtreeIfNeeded()
        func visit(_ v: NSView) {
            var text: String?
            var edge: CGFloat = 0
            if let tf = v as? NSTextField {
                text = tf.stringValue
                // NSTextField 的文字绘制起点 = alignment rect 左边缘（frame.minX + alignmentRectInsets.left）
                edge = v.convert(v.bounds, to: nil).minX + v.alignmentRectInsets.left
            } else if let btn = v as? NSButton {
                text = btn.attributedTitle.string
                // LinkButton 在 draw 里直接从 x = 0 画文字；普通按钮不在本自检关注范围
                if v is LinkButton { edge = v.convert(v.bounds, to: nil).minX }
            }
            if let t = text {
                for p in prefixes where t.hasPrefix(p) {
                    result[p] = edge
                }
            }
            for sub in v.subviews { visit(sub) }
        }
        visit(content)
        return result
    }

    /// 自检用：把当前设置窗口内容渲染成 PNG 存到指定路径（核对文字对齐、间距等视觉细节）
    @discardableResult
    func writeSnapshot(to path: String) -> Bool {
        guard let content = window?.contentView else { return false }
        content.layoutSubtreeIfNeeded()
        content.displayIfNeeded()
        guard let rep = content.bitmapImageRepForCachingDisplay(in: content.bounds) else { return false }
        content.cacheDisplay(in: content.bounds, to: rep)
        guard let png = rep.representation(using: .png, properties: [:]) else { return false }
        return (try? png.write(to: URL(fileURLWithPath: path))) != nil
    }

    /// 自检用：输出顶部 header 布局、各分区标题位置与窗口尺寸（核对图标/名称/分区顺序）
    func headerLayoutReport() -> String {
        guard let window = window, let content = window.contentView else { return "no-window" }
        content.layoutSubtreeIfNeeded()
        func allViews(_ root: NSView) -> [NSView] {
            var out: [NSView] = [root]
            for s in root.subviews { out += allViews(s) }
            return out
        }
        let views = allViews(content)
        let doc = views.first { $0 is FlippedView } ?? content
        var lines: [String] = []
        for v in views {
            if let tf = v as? NSTextField, ["NewWin", "功能特点", "设置", "关于"].contains(tf.stringValue) {
                let r = v.convert(v.bounds, to: doc)
                lines.append("\(tf.stringValue):y=\(String(format: "%.1f", r.minY))")
            }
        }
        if let icon = headerIconView {
            let r = icon.convert(icon.bounds, to: doc)
            lines.append("icon:y=\(String(format: "%.1f", r.minY)),\(Int(r.width))x\(Int(r.height)),image=\(icon.image == nil ? "nil" : "ok")")
        }
        if let hint = uninstallHintLabel {
            let r = hint.convert(hint.bounds, to: doc)
            lines.append("卸载说明:y=\(String(format: "%.1f", r.minY)),\(Int(r.width))x\(Int(r.height))")
        }
        lines.append("window=\(Int(window.frame.width))x\(Int(window.frame.height))")
        return lines.joined(separator: " | ")
    }

    /// 自检用：确认某个标题的按钮存在于设置窗口内（如「退出 NewWin」）
    func hasButton(titled title: String) -> Bool {
        guard let content = window?.contentView else { return false }
        func visit(_ v: NSView) -> Bool {
            if let btn = v as? NSButton, btn.title == title || btn.attributedTitle.string == title { return true }
            return v.subviews.contains { visit($0) }
        }
        return visit(content)
    }

    /// 自检用：卸载说明是否已显示在设置窗口内，且文案包含「先退出再删」的关键步骤
    func hasUninstallHint() -> Bool {
        guard let label = uninstallHintLabel, label.superview != nil else { return false }
        return label.stringValue.contains("退出 NewWin") && label.stringValue.contains("废纸篓")
    }

    // MARK: - 刷新显示

    private func refresh() {
        let current = SettingsStore.currentFolderURL
        pathLabel.stringValue = current.path
        pathLabel.toolTip = current.path

        if let saved = SettingsStore.savedFolderPath {
            if SettingsStore.isValidDirectory(saved) {
                statusLabel.stringValue = "已自定义位置；点击「恢复默认」可改回用户主目录（\(SettingsStore.defaultFolderURL.path)）"
            } else {
                statusLabel.stringValue = "原来设置的文件夹已不存在（\(saved)），当前临时使用用户主目录，请重新选择。"
            }
            resetButton?.isEnabled = true
        } else {
            statusLabel.stringValue = "默认位置：用户主目录（\(SettingsStore.defaultFolderURL.path)）"
            resetButton?.isEnabled = false
        }

        menuBarCheckbox?.state = SettingsStore.showMenuBarIcon ? .on : .off
        autoUpdateCheckbox?.state = SettingsStore.autoUpdate ? .on : .off
        if let idx = UpdateCheckInterval.allCases.firstIndex(of: SettingsStore.updateCheckInterval) {
            updateIntervalPopup?.selectItem(at: idx)
        }
        loginCheckbox?.state = LoginItem.isEnabled ? .on : .off
        if LoginItem.isEnabled {
            loginCheckbox?.title = "登录时自动启动（重启后自动在后台待命）"
            loginCheckbox?.toolTip = "NewWin 已登记为登录项，重启电脑后会自动在后台启动"
        } else if LoginItem.requiresApproval {
            loginCheckbox?.title = "登录时自动启动（被系统禁止，需到 登录项 里允许）"
            loginCheckbox?.toolTip = "被系统禁止了：勾选后会弹窗，点「打开登录项设置」在 系统设置 → 通用 → 登录项 里允许 NewWin"
        } else {
            loginCheckbox?.title = "登录时自动启动（重启后自动在后台待命）"
            loginCheckbox?.toolTip = nil
        }
        refreshPermissionUI()
    }

    /// 辅助功能权限状态（监听对访达 Dock 图标点击所需）
    private func refreshPermissionUI() {
        let trusted = DockClickWatcher.isTrusted
        let newModel = DockClickWatcher.isNewPermissionModel
        if trusted {
            permStatusLabel?.stringValue = "\(DockClickWatcher.permissionPanelName)：已授权 ✓，正在监听访达图标点击"
            permStatusLabel?.textColor = NSColor.secondaryLabelColor
            permButton?.title = "已授权"
            permButton?.isEnabled = false
            permHintLabel?.isHidden = true
            relaunchButton?.isHidden = true
        } else {
            if newModel {
                permStatusLabel?.stringValue = "系统与 App 保护覆盖：未授权"
            } else {
                permStatusLabel?.stringValue = "辅助功能权限：未授权 —— 点访达图标暂时不会多开窗口"
            }
            // 全界面唯一的红字：真正未授权时的状态行（其余状态一律中性色）
            permStatusLabel?.textColor = NSColor.systemRed
            permButton?.title = "打开系统设置…"
            permButton?.isEnabled = true
            permHintLabel?.stringValue = Self.accessibilityHintText
            permHintLabel?.isHidden = false
            // 27.3 起新授权只对新启动的进程生效，显示一键重新打开按钮
            relaunchButton?.isHidden = !newModel
        }
        refreshAutomationUI()
    }

    /// 未授权时显示的说明文字（按系统版本区分：macOS 27.3 起授权方式改为「系统与 App 保护覆盖」）
    private static var accessibilityHintText: String {
        if DockClickWatcher.isNewPermissionModel {
            return "macOS 27.3 起授权方式变了：原「辅助功能」改为「系统与 App 保护覆盖」。点「打开系统设置…」→ 在 系统设置 → 隐私与安全性 → 系统与 App 保护覆盖 里点「+」选 NewWin → 点「覆盖系统保护」（不要选「选取 App」）→ 逐项点确认 → 点「允许系统与 App 保护覆盖」并验证密码或触控 ID。授权后点上方「重新打开 NewWin」才生效。自动化权限：第一次点访达图标时系统会问「是否允许 NewWin 控制访达」，点「允许」；误点拒绝则在上方「自动化权限」点按钮去 隐私与安全性 → 自动化 勾选 NewWin 的「访达」。"
        }
        return "点「打开系统设置…」后在 系统设置 → 隐私与安全性 → 辅助功能 里打开 NewWin 的开关（列表里没有 NewWin 就点「+」从 应用程序 添加）。首次新建窗口时系统会问「是否允许控制访达」，点「允许」；误点拒绝则在上方「自动化权限」点「打开设置…」勾选 NewWin 的「访达」。NewWin 只调用访达开窗，不读取也不上传任何文件。"
    }

    /// 自动化权限（允许 NewWin 控制访达）的状态显示：
    /// 只给「辅助功能」不工作，因为新建窗口走的是 AppleScript 控制访达，需要「自动化」里的「访达」开关。
    private func refreshAutomationUI() {
        switch DockClickWatcher.automationStatus() {
        case .authorized:
            automationStatusLabel?.stringValue = "自动化权限：已授权 ✓（新建窗口由访达执行）"
            automationStatusLabel?.textColor = NSColor.secondaryLabelColor
            automationButton?.title = "已授权"
            automationButton?.isEnabled = false
        case .denied:
            automationStatusLabel?.stringValue = "自动化权限：被拒绝 —— 请到 系统设置 → 自动化 勾选"
            automationStatusLabel?.textColor = NSColor.secondaryLabelColor
            automationButton?.title = "打开设置…"
            automationButton?.isEnabled = true
        case .notDetermined, .unavailable:
            automationStatusLabel?.stringValue = "自动化权限：未授权 —— 点右侧按钮允许控制访达"
            automationStatusLabel?.textColor = NSColor.secondaryLabelColor
            automationButton?.title = "去授权…"
            automationButton?.isEnabled = true
        }
    }

    @objc private func requestAccessibility() {
        if DockClickWatcher.isNewPermissionModel {
            // macOS 27.3 起要在「系统与 App 保护覆盖」里手动点「+」添加并逐项确认，直接打开该面板
            DockClickWatcher.openAccessibilitySettings()
            return
        }
        // 先触发系统授权弹窗（会把 NewWin 加进辅助功能列表）；
        // 之前拒绝过导致系统不再弹窗时，0.8 秒后仍在未授权状态就直接打开辅助功能设置面板
        DockClickWatcher.requestTrust()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
            if !DockClickWatcher.isTrusted {
                DockClickWatcher.openAccessibilitySettings()
            }
        }
    }

    /// 退出并重新打开 NewWin：macOS 27.3 起授权更改只对新启动的进程生效。
    /// 新进程带 --relaunch 启动，会等旧进程释放单实例锁（最多 5 秒）再继续，避免被单实例锁挡掉。
    @objc private func relaunchAfterPermissionChange() {
        let path = Bundle.main.bundlePath
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        task.arguments = ["-n", path, "--args", "--relaunch"]
        do {
            try task.run()
        } catch {
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
            quitNewWin()
        }
    }

    @objc private func requestAutomationPermission() {
        if DockClickWatcher.automationStatus() == .denied {
            DockClickWatcher.openAutomationSettings()
        } else {
            DockClickWatcher.requestAutomation()
        }
        refreshAutomationUI()
    }

    /// 检查更新按钮与小红点的状态
    private func refreshUpdateUI() {
        let c = UpdateChecker.shared
        if UpdateInstaller.shared.busy {
            applyUpdateProgressUI()
            return
        }
        hideProgressBarIfNeeded()
        updateButton?.isEnabled = !c.checking
        if c.checking {
            updateButton?.title = "检查中…"
            return
        }
        if c.hasUpdate {
            updateButton?.title = "升级到 \(c.latest)"
            updateDot?.isHidden = false
            updateStateLabel?.stringValue = "发现新版本 \(c.latest)：点「升级到 \(c.latest)」自动下载、替换并重启。"
            updateStateLabel?.isHidden = false
        } else {
            updateButton?.title = "检查更新"
            updateDot?.isHidden = true
            updateStateLabel?.isHidden = true
        }
    }

    /// 下载/安装进度条与状态文字（手动升级与后台静默升级共用）
    private func applyUpdateProgressUI() {
        let installer = UpdateInstaller.shared
        let p = installer.progress
        guard installer.busy, p.phase != .idle else {
            hideProgressBarIfNeeded()
            return
        }

        updateButton?.title = "正在更新…"
        updateButton?.isEnabled = false
        updateDot?.isHidden = true
        updateStateLabel?.isHidden = false

        let bar = progressBar
        let wasHidden = bar?.isHidden ?? true
        if wasHidden {
            bar?.isHidden = false
        }

        var text = "正在下载新版本…"
        switch p.phase {
        case .downloading:
            if p.total > 0 {
                let frac = max(0, min(1, p.fraction))
                bar?.isIndeterminate = false
                bar?.stopAnimation(nil)
                bar?.doubleValue = frac * 100
                let pct = Int((frac * 100).rounded(.down))
                let received = ByteCountFormatter.string(fromByteCount: p.received, countStyle: .file)
                let total = ByteCountFormatter.string(fromByteCount: p.total, countStyle: .file)
                text = "正在下载新版本 \(pct)%（\(received) / \(total)）"
            } else {
                bar?.isIndeterminate = true
                bar?.doubleValue = 0
                bar?.startAnimation(nil)
                if p.received > 0 {
                    let received = ByteCountFormatter.string(fromByteCount: p.received, countStyle: .file)
                    text = "正在下载新版本（已下载 \(received)）"
                } else {
                    text = "正在连接下载服务器…"
                }
            }
        case .verifying:
            if bar?.isIndeterminate == false || bar?.isHidden == true {
                bar?.isIndeterminate = true
                bar?.doubleValue = 0
                bar?.startAnimation(nil)
            }
            text = "下载完成，正在校验安装包…"
        case .preparing:
            if bar?.isIndeterminate == false {
                bar?.isIndeterminate = true
                bar?.doubleValue = 0
                bar?.startAnimation(nil)
            }
            text = "校验通过，正在准备新版本…"
        case .installing:
            if bar?.isIndeterminate == false {
                bar?.isIndeterminate = true
                bar?.doubleValue = 0
                bar?.startAnimation(nil)
            }
            text = "正在替换旧版本，马上重启…"
        case .idle:
            break
        }
        updateStateLabel?.stringValue = text

    }

    private func hideProgressBarIfNeeded() {
        guard let bar = progressBar, !bar.isHidden else { return }
        bar.stopAnimation(nil)
        bar.isHidden = true
    }

    // MARK: - 动作

    @objc private func checkUpdateTapped() {
        let c = UpdateChecker.shared

        // 已知有新版：直接下载并自动替换（会自己退出再重开），不经过浏览器
        if c.hasUpdate {
            if let err = UpdateInstaller.shared.start() {
                let alert = NSAlert()
                alert.messageText = "这个版本没法自动装"
                alert.informativeText = err + "\n\n点「去下载页」手动装一次也行。"
                alert.addButton(withTitle: "去下载页")
                alert.addButton(withTitle: "取消")
                if alert.runModal() == .alertFirstButtonReturn {
                    NSWorkspace.shared.open(UpdateChecker.pageURL)
                }
                return
            }
            refreshUpdateUI()
            return
        }

        // 手动检查：强制请求一次更新源并给出结果
        updateButton?.title = "检查中…"
        updateButton?.isEnabled = false
        updateStateLabel?.stringValue = "正在连接 GitHub…"
        updateStateLabel?.isHidden = false
        c.checkIfNeeded(force: true) { [weak self] _ in
            guard let self = self else { return }
            self.refreshUpdateUI()
            if !c.hasUpdate {
                if c.lastCheckFailed {
                    self.updateStateLabel?.stringValue = "检查失败，请确认网络能访问 api.github.com 后再试。"
                } else {
                    self.updateStateLabel?.stringValue = "已是最新版本（\(c.current)）。"
                }
                self.updateStateLabel?.isHidden = false
                DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
                    guard let self = self else { return }
                    if !UpdateChecker.shared.hasUpdate && !UpdateChecker.shared.checking {
                        self.updateStateLabel?.isHidden = true
                    }
                }
            }
        }
    }

    @objc private func openMail() {
        if let url = URL(string: "mailto:fancg0324@gmail.com") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func openReleases() {
        NSWorkspace.shared.open(UpdateChecker.pageURL)
    }

    @objc private func menuBarToggled(_ sender: NSButton) {
        let visible = sender.state == .on
        SettingsStore.setShowMenuBarIcon(visible)
        logNewWin("设置：菜单栏图标 → \(visible ? "显示" : "隐藏")（已写入偏好与镜像）")
    }

    @objc private func autoUpdateToggled(_ sender: NSButton) {
        SettingsStore.setAutoUpdate(sender.state == .on)
    }

    @objc private func updateIntervalChanged(_ sender: NSPopUpButton) {
        let all = UpdateCheckInterval.allCases
        let idx = sender.indexOfSelectedItem
        guard idx >= 0, idx < all.count else { return }
        let interval = all[idx]
        SettingsStore.setUpdateCheckInterval(interval)
        logNewWin("设置：检测更新频率 → \(interval.title)（已写入偏好与镜像）")
    }

    @objc private func loginItemToggled(_ sender: NSButton) {
        let want = sender.state == .on
        SettingsStore.setLaunchAtLogin(want)
        if let err = LoginItem.setEnabled(want) {
            let alert = NSAlert()
            alert.messageText = want ? "没能开启登录时自动启动" : "没能关闭登录时自动启动"
            alert.informativeText = err + "\n\n也可以在 系统设置 → 通用 → 登录项（新系统叫「登录项与扩展」）里手动打开 NewWin。"
            alert.addButton(withTitle: "打开登录项设置")
            alert.addButton(withTitle: "好")
            if alert.runModal() == .alertFirstButtonReturn {
                LoginItem.openSystemSettingsLoginItems()
            }
        } else if want && LoginItem.requiresApproval {
            let alert = NSAlert()
            alert.messageText = "需要在系统设置里允许 NewWin 开机自动启动"
            alert.informativeText = "请在 系统设置 → 通用 → 登录项（新系统叫「登录项与扩展」）里把 NewWin 打开，允许后下次开机会自动在后台待命。"
            alert.addButton(withTitle: "打开登录项设置")
            alert.addButton(withTitle: "稍后")
            if alert.runModal() == .alertFirstButtonReturn {
                LoginItem.openSystemSettingsLoginItems()
            }
        }
        refresh()
    }

    @objc private func chooseFolder() {
        guard let win = window else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        panel.prompt = "选择"
        panel.message = "选择新建访达窗口时要打开的文件夹"
        panel.directoryURL = SettingsStore.currentFolderURL
        panel.beginSheetModal(for: win) { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            SettingsStore.save(folderURL: url)
            self?.refresh()
        }
    }

    @objc private func resetToDefault() {
        SettingsStore.reset()
        refresh()
    }

    @objc private func closeSettings() {
        window?.performClose(nil)
    }

    @objc private func quitApp() {
        quitNewWin()
    }

    /// 自检入口（--test-quit）：走与「退出 NewWin」按钮完全相同的退出路径
    func simulateQuitForSelfTest() {
        quitApp()
    }

    /// 自检入口（--test-menubar）：像用户点击一样触发「在菜单栏显示 NewWin 图标」复选框，
    /// 返回点击后复选框是否变化、SettingsStore 读到的值、UserDefaults 里的原始值。
    func simulateMenuBarToggleForSelfTest() -> (toggled: Bool, stored: Bool, raw: Any?) {
        guard let box = menuBarCheckbox else { return (false, SettingsStore.showMenuBarIcon, nil) }
        let before = box.state
        box.performClick(nil)
        let toggled = box.state != before
        let stored = SettingsStore.showMenuBarIcon
        let raw = UserDefaults.standard.object(forKey: SettingsStore.menuBarIconKey)
        return (toggled, stored, raw)
    }

    /// 自检入口（--test-update-interval）：读取「检测更新频率」下拉框的选项与当前选中项
    func updateIntervalSelftestState() -> (titles: [String], selected: Int, stored: UpdateCheckInterval) {
        let titles = updateIntervalPopup?.itemTitles ?? []
        let selected = updateIntervalPopup?.indexOfSelectedItem ?? -1
        return (titles, selected, SettingsStore.updateCheckInterval)
    }

    /// 模拟用户在下拉框里选第 index 项
    func simulateUpdateIntervalSelect(_ index: Int) -> Bool {
        guard let popup = updateIntervalPopup, index >= 0, index < popup.numberOfItems else { return false }
        popup.selectItem(at: index)
        popup.sendAction(popup.action, to: popup.target)
        return true
    }
}
