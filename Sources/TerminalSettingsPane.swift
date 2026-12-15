import AppKit

private let zshConfiguration = #"source "$HOME/Library/Input Methods/AIME.app/Contents/Resources/aime-terminal.zsh""#

@MainActor
final class TerminalSettingsPane: NSView {
    private let modes: [(title: String, value: AppInputMode?)] = [
        ("跟随应用", nil), ("中文拼音", .chinese), ("英文直输", .english)
    ]
    private let triggers: [(title: String, value: PinyinLexicon.TerminalCompletionTrigger)] = [
        ("Tab 触发", .tab), ("自动触发", .automatic)
    ]
    private let mode = NSPopUpButton(frame: .zero, pullsDown: false)
    private let completion = NSSwitch()
    private let trigger = NSPopUpButton(frame: .zero, pullsDown: false)
    private let resources = NSSwitch()
    private let permission = SettingsLayout.caption("")
    private let status = SettingsLayout.caption("")
    private let copyButton = NSButton(title: "复制 Zsh 配置", target: nil, action: nil)
    private var store: PinyinLexicon?
    private(set) var terminalHelp: NSPopover?
    lazy var pasteboard: NSPasteboard = .general

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        let column = SettingsLayout.column(in: self)
        let hint = "进入终端时切换，离开时恢复。选择「跟随应用」可关闭自动切换。"
        mode.setAccessibilityLabel("内置终端输入模式")
        mode.setAccessibilityHelp(hint)
        mode.addItems(withTitles: modes.map(\.title))
        mode.target = self
        mode.action = #selector(changeTerminalMode)
        let help = NSButton(title: "Shell 焦点上报…", target: self, action: #selector(showTerminalHelp))
        help.setAccessibilityLabel("内置终端使用说明")
        help.bezelStyle = .rounded
        SettingsLayout.group("输入模式", symbol: "keyboard", tint: .systemBlue, in: column, rows: [
            SettingsLayout.row(title: "内置终端", subtitle: hint, control: mode),
            SettingsLayout.row(title: "终端识别", subtitle: "如果切换不准确，可为 Zsh、Bash 或 fish 配置焦点上报。", control: help)
        ], trailing: permission, rowSpacing: 9)

        completion.setAccessibilityLabel("终端补全")
        completion.target = self
        completion.action = #selector(changeCompletion)
        trigger.setAccessibilityLabel("终端补全触发方式")
        trigger.addItems(withTitles: triggers.map(\.title))
        trigger.target = self
        trigger.action = #selector(changeTrigger)
        resources.setAccessibilityLabel("本地项目候选")
        resources.target = self
        resources.action = #selector(changeResources)
        SettingsLayout.group("命令补全", symbol: "terminal", tint: .systemTeal, in: column, rows: [
            SettingsLayout.row(title: "终端补全", subtitle: "英文直输时显示命令、路径和参数候选。按键补入需先加载下方的 Zsh 配置。", control: completion),
            SettingsLayout.row(title: "触发方式", subtitle: "按 Tab 时显示，或随输入自动显示。未加载脚本时，自动触发可在兼容终端显示只读提示。", control: trigger),
            SettingsLayout.row(title: "本地项目候选", subtitle: "额外读取本地分支、脚本名和当前目录。按 Tab 补全路径无需开启。", control: resources)
        ], rowSpacing: 9)

        copyButton.target = self
        copyButton.action = #selector(copyScript)
        let script = SettingsLayout.caption(zshConfiguration)
        script.setAccessibilityLabel("Zsh 终端配置命令")
        SettingsLayout.group("Zsh 集成", symbol: "chevron.left.forwardslash.chevron.right", tint: .systemIndigo,
                             in: column, rows: [
            SettingsLayout.caption("在本机 Zsh 中运行这一行，或放在 ~/.zshrc 末尾。旧版两行配置不含 AI 动作，可用这一行替换。"),
            terminalCommandBox(script),
            SettingsLayout.caption("输入 bat 后按 Tab，按 Shift + Tab 切换路径和参数。用 Tab 或 ↓ 选下一项，↑ 选上一项，回车补入，Esc 取消。选择目录后可继续补全下一级。没有候选时沿用原有补全。"),
            SettingsLayout.caption("补全在本机处理，只读提示可能读取远端回显。主动执行 AI 动作时，AIME 读取本机 Zsh 可编辑行，只将目标文字发给模型。")
        ], separated: false, trailing: copyButton, rowSpacing: 9, spacingAfter: 8)
        column.addArrangedSubview(status)
        status.widthAnchor.constraint(equalTo: column.widthAnchor).isActive = true
    }

    required init?(coder: NSCoder) { nil }

    func refresh() {
        let trusted = AXIsProcessTrusted()
        permission.stringValue = trusted ? "辅助功能已授权" : "请在「系统设置 → 隐私与安全性 → 辅助功能」中允许 AIME"
        permission.textColor = trusted ? .secondaryLabelColor : .systemOrange
        copyButton.title = "复制 Zsh 配置"
        do {
            let connection = try store ?? PinyinLexicon(url: PinyinLexicon.settingsURL)
            let settings = try connection.terminalCompletionSettings()
            let inputMode = try connection.terminalInputMode()
            mode.selectItem(at: modes.firstIndex { $0.value == inputMode } ?? 0)
            completion.state = settings.enabled ? .on : .off
            trigger.selectItem(at: triggers.firstIndex { $0.value == settings.trigger } ?? 0)
            resources.state = settings.localResources ? .on : .off
            store = connection
            status.stringValue = ""
        } catch {
            store = nil
            status.stringValue = error.localizedDescription
        }
        for control in [mode, completion, trigger, resources] as [NSControl] {
            control.isEnabled = store != nil
        }
    }

    private func save(_ change: (PinyinLexicon) throws -> Void) {
        guard let store else { return }
        do {
            try change(store)
            status.stringValue = ""
        } catch {
            refresh()
            status.stringValue = error.localizedDescription
        }
    }

    @objc private func changeTerminalMode() {
        let index = mode.indexOfSelectedItem
        guard modes.indices.contains(index) else { refresh(); return }
        save { try $0.setTerminalInputMode(modes[index].value) }
    }

    @objc private func changeCompletion() {
        save { try $0.setTerminalCompletion(completion.state == .on) }
    }

    @objc private func changeTrigger() {
        let index = trigger.indexOfSelectedItem
        guard triggers.indices.contains(index) else { refresh(); return }
        save { try $0.setTerminalCompletionTrigger(triggers[index].value) }
    }

    @objc private func changeResources() {
        save { try $0.setTerminalLocalResources(resources.state == .on) }
    }

    @objc private func showTerminalHelp(_ sender: NSButton) {
        if let terminalHelp, terminalHelp.isShown { terminalHelp.performClose(sender); return }
        terminalHelp = SettingsLayout.presentPopover(TerminalHelpView(frame: .zero), relativeTo: sender.bounds,
                                                     of: sender, edge: .maxY, width: 440)
    }

    @objc private func copyScript() {
        pasteboard.clearContents()
        copyButton.title = pasteboard.setString(zshConfiguration, forType: .string) ? "已复制" : "复制失败，请重试"
    }
}

@MainActor
private func terminalCommandBox(_ command: NSTextField) -> NSView {
    command.font = .monospacedSystemFont(ofSize: 11.5, weight: .regular)
    command.textColor = .labelColor
    command.isSelectable = true
    command.lineBreakMode = .byCharWrapping
    command.translatesAutoresizingMaskIntoConstraints = false
    let box = SettingsInsetContainer()
    box.addSubview(command)
    NSLayoutConstraint.activate([
        command.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 10),
        command.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -10),
        command.topAnchor.constraint(equalTo: box.topAnchor, constant: 8),
        command.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -8)
    ])
    return box
}

@MainActor
final class TerminalHelpView: NSStackView {
    private enum Shell: String, CaseIterable {
        case zsh = "Zsh", bash = "Bash", fish

        var command: String {
            if self == .zsh { return zshConfiguration }
            let script = #""$HOME/Library/Input Methods/AIME.app/Contents/Resources/aime-focus.\#(rawValue.lowercased())""#
            return self == .fish ? "test -r \(script); and source \(script)" : "[[ -r \(script) ]] && source \(script)"
        }

        var guide: String {
            switch self {
            case .zsh:
                return "将这行命令放在 ~/.zshrc 末尾。按键冲突时跳过焦点上报。\n本机 Zsh 的 AI 动作无需开启补全，不支持 SSH 或全屏终端程序。\n检测到失焦、光标移动或原文变化时取消替换。"
            case .bash:
                return "在使用默认 Emacs 键位的交互式 Bash 中运行即可试用。\n长期启用请加到 ~/.bashrc 末尾。登录 Shell 也需加载该文件。\nBash 3.2 会临时调整回车等按键，已自定义 Ctrl-X 组合时建议跳过。"
            case .fish:
                return "在本机交互式 fish 4.0 或更高版本中运行上面的命令即可试用。\n长期启用请将这一行加到 ~/.config/fish/config.fish 末尾。\n如已设置 XDG_CONFIG_HOME，请使用该目录下的 fish/config.fish。"
            }
        }
    }

    private let picker = NSSegmentedControl(labels: Shell.allCases.map(\.rawValue), trackingMode: .selectOne,
                                            target: nil, action: nil)
    private let command = SettingsLayout.caption("")
    private let guide = SettingsLayout.caption("")
    private let copyButton = NSButton(title: "", target: nil, action: nil)
    lazy var pasteboard: NSPasteboard = .general

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        orientation = .vertical
        alignment = .leading
        spacing = 9
        let trusted = AXIsProcessTrusted()
        let permission = SettingsLayout.tip(
            trusted ? "辅助功能已授权。" : "请在「系统设置 → 隐私与安全性 → 辅助功能」中允许 AIME。",
            symbol: trusted ? "checkmark.circle.fill" : "lock.shield.fill", tint: trusted ? .systemGreen : .systemOrange
        )
        picker.setAccessibilityLabel("终端 Shell 类型")
        picker.selectedSegment = 0
        picker.target = self
        picker.action = #selector(selectShell)
        copyButton.target = self
        copyButton.action = #selector(copyCommand)
        let controls = NSStackView(views: [picker, NSView(), copyButton])
        controls.alignment = .centerY

        command.setAccessibilityLabel("终端配置命令")
        let box = terminalCommandBox(command)
        selectShell()

        let content: [NSView] = [
            SettingsLayout.heading("内置终端输入模式"),
            permission,
            SettingsLayout.caption("选择「中文拼音」或「英文直输」后，终端规则优先于网站和应用规则。离开终端会恢复原模式，手动切换只在本次停留期间有效。"),
            SettingsLayout.caption("AIME 根据焦点控件或光标位置识别终端。选「跟随应用」可关闭自动切换，不影响独立的终端补全。"),
            SettingsLayout.hairline(),
            SettingsLayout.heading("Shell 焦点上报（可选）"),
            focusHint,
            controls, box, guide,
            SettingsLayout.caption("删除这行配置即可停用。配置改动在新开的终端中生效。远程会话、tmux 或全屏程序可能接管焦点事件。")
        ]
        for view in content {
            addArrangedSubview(view)
            view.widthAnchor.constraint(equalTo: widthAnchor).isActive = true
        }
    }

    required init?(coder: NSCoder) { nil }

    private let focusHint = SettingsLayout.caption("")

    @objc private func selectShell() {
        guard Shell.allCases.indices.contains(picker.selectedSegment) else { return }
        let shell = Shell.allCases[picker.selectedSegment]
        focusHint.stringValue = shell == .zsh
            ? "若识别不准，可在支持焦点上报的本机终端试用。已加载 Zsh 集成时，无需重复配置。"
            : "脚本只向本机 AIME 发送焦点状态，不发送命令或输出。"
        command.stringValue = shell.command
        guide.stringValue = shell.guide
        copyButton.title = "复制 \(shell.rawValue) 配置"
    }

    @objc private func copyCommand() {
        pasteboard.clearContents()
        copyButton.title = pasteboard.setString(command.stringValue, forType: .string) ? "已复制" : "复制失败，请重试"
    }
}
