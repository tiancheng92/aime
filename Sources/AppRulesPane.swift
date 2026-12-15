import AppKit
import ServiceManagement
import UniformTypeIdentifiers

protocol LoginSelectionService {
    var status: SMAppService.Status { get }
    func register() throws
    func unregister() throws
}

extension SMAppService: LoginSelectionService {}

@MainActor
final class AppRulesPane: NSView {
    private static let rulesHint = "没有匹配的规则时，使用这个输入状态。"
    private let status = SettingsLayout.caption("")
    private let defaultMode = NSPopUpButton(frame: .zero, pullsDown: false)
    private let list = NSStackView()
    private let emptyState = NSStackView()
    private let applicationPage = NSView()
    private lazy var add = NSButton(title: "添加应用…", target: self, action: #selector(chooseApplication))
    private lazy var browserButton = NSButton(title: "浏览器规则…", target: self, action: #selector(showBrowserRules))
    private var browserPage: BrowserRulesPane?
    private var store: PinyinLexicon?
    private var rules = [AppInputRule]()

    static func loginAgentPlist(in bundle: Bundle) -> URL? {
        PinyinSettingsPane.loginAgentPlist(in: bundle)
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        applicationPage.frame = bounds
        applicationPage.autoresizingMask = [.width, .height]
        addSubview(applicationPage)

        let column = SettingsLayout.column(in: applicationPage, bottomInset: 16)

        defaultMode.setAccessibilityLabel("默认输入状态")
        defaultMode.addItems(withTitles: ["中文拼音", "英文直输"])
        defaultMode.target = self
        defaultMode.action = #selector(changeDefaultMode)
        let defaultRow = SettingsLayout.row(title: "默认输入状态", subtitle: Self.rulesHint, control: defaultMode)

        browserButton.bezelStyle = .rounded
        let browserRow = SettingsLayout.row(
            title: "浏览器规则",
            subtitle: "在兼容的浏览器中，可为地址栏或指定网站（如 GitHub）设置默认输入模式。",
            control: browserButton
        )
        SettingsLayout.group("输入模式", symbol: "globe", tint: .systemGreen, in: column,
                             rows: [defaultRow, browserRow], rowSpacing: 9)

        add.bezelStyle = .rounded
        add.image = NSImage(systemSymbolName: "plus", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 11, weight: .semibold))
        add.imagePosition = .imageLeading

        let scroll = NSScrollView()
        scroll.borderType = .noBorder
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        let document = FlippedDocumentView()
        document.translatesAutoresizingMaskIntoConstraints = false
        list.orientation = .vertical
        list.alignment = .leading
        list.spacing = 8
        list.edgeInsets = .init(top: 2, left: 0, bottom: 2, right: 0)
        list.translatesAutoresizingMaskIntoConstraints = false
        document.addSubview(list)
        scroll.documentView = document
        NSLayoutConstraint.activate([
            document.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
            document.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            document.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
            list.topAnchor.constraint(equalTo: document.topAnchor),
            list.leadingAnchor.constraint(equalTo: document.leadingAnchor),
            list.trailingAnchor.constraint(equalTo: document.trailingAnchor),
            list.bottomAnchor.constraint(equalTo: document.bottomAnchor),
            scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 180)
        ])

        let (_, appsBox) = SettingsLayout.group("按应用例外", symbol: "macwindow.on.rectangle", tint: .systemBlue, in: column, rows: [scroll], separated: false, trailing: add, spacingAfter: 8)
        let icon = NSImageView()
        icon.image = NSImage(systemSymbolName: "macwindow.on.rectangle", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 32, weight: .regular))
        icon.contentTintColor = .secondaryLabelColor
        let heading = SettingsLayout.heading("还没有添加应用例外")
        let hint = SettingsLayout.caption("点「添加应用…」，为常用应用单独选择中文或英文。")
        emptyState.orientation = .vertical
        emptyState.alignment = .centerX
        emptyState.spacing = 7
        emptyState.addArrangedSubview(icon)
        emptyState.addArrangedSubview(heading)
        emptyState.addArrangedSubview(hint)
        emptyState.setCustomSpacing(12, after: icon)
        emptyState.translatesAutoresizingMaskIntoConstraints = false
        emptyState.isHidden = true
        appsBox.contentView?.addSubview(emptyState)
        NSLayoutConstraint.activate([
            emptyState.centerXAnchor.constraint(equalTo: scroll.centerXAnchor),
            emptyState.centerYAnchor.constraint(equalTo: scroll.centerYAnchor),
            emptyState.widthAnchor.constraint(lessThanOrEqualTo: scroll.widthAnchor)
        ])
        appsBox.setContentHuggingPriority(.defaultLow, for: .vertical)
        column.addArrangedSubview(status)
        column.bottomAnchor.constraint(equalTo: applicationPage.bottomAnchor, constant: -16).isActive = true
    }

    required init?(coder: NSCoder) { nil }

    @objc private func showBrowserRules() {
        guard let store, browserPage == nil else { return }
        let page = BrowserRulesPane(store: store) { [weak self] in
            guard let self else { return }
            SettingsLayout.animateTransition(on: self)
            browserPage?.removeFromSuperview()
            browserPage = nil
            applicationPage.isHidden = false
            refresh()
        }
        page.frame = bounds
        page.autoresizingMask = [.width, .height]
        SettingsLayout.animateTransition(on: self)
        applicationPage.isHidden = true
        addSubview(page)
        browserPage = page
    }

    func refresh() {
        do {
            let connection = try store ?? PinyinLexicon(url: PinyinLexicon.settingsURL)
            defaultMode.selectItem(at: try connection.defaultInputMode() == .english ? 1 : 0)
            rules = try connection.appRules()
            store = connection
            status.stringValue = ""
        } catch {
            store = nil
            rules = []
            status.stringValue = error.localizedDescription
        }
        add.isEnabled = store != nil
        browserButton.isEnabled = store != nil
        browserPage?.reload()
        defaultMode.isEnabled = store != nil
        for row in list.arrangedSubviews { list.removeArrangedSubview(row); row.removeFromSuperview() }
        emptyState.isHidden = store == nil || !rules.isEmpty
        for (index, rule) in rules.enumerated() {
            if index > 0 {
                let divider = SettingsLayout.hairline()
                list.addArrangedSubview(divider)
                divider.widthAnchor.constraint(equalTo: list.widthAnchor).isActive = true
            }
            let iconView = NSImageView()
            iconView.imageScaling = .scaleProportionallyUpOrDown
            if let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: rule.bundleID) {
                iconView.image = NSWorkspace.shared.icon(forFile: appURL.path)
            } else {
                iconView.image = NSImage(systemSymbolName: "app.dashed", accessibilityDescription: nil)?
                    .withSymbolConfiguration(.init(pointSize: 18, weight: .regular))
                iconView.contentTintColor = .secondaryLabelColor
            }
            iconView.setContentHuggingPriority(.required, for: .horizontal)
            NSLayoutConstraint.activate([
                iconView.widthAnchor.constraint(equalToConstant: 26),
                iconView.heightAnchor.constraint(equalToConstant: 26)
            ])

            let name = NSTextField(labelWithString: rule.name)
            name.font = .systemFont(ofSize: 13, weight: .medium)
            let identifier = NSTextField(labelWithString: rule.bundleID)
            identifier.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
            identifier.textColor = .secondaryLabelColor
            for label in [name, identifier] {
                label.lineBreakMode = .byTruncatingTail
                label.toolTip = label.stringValue
                label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            }
            let labels = NSStackView(views: [name, identifier])
            labels.orientation = .vertical
            labels.alignment = .leading
            labels.spacing = 1
            let mode = NSPopUpButton(frame: .zero, pullsDown: false)
            mode.addItems(withTitles: ["中文", "英文"])
            mode.selectItem(at: rule.mode == .english ? 1 : 0)
            mode.identifier = NSUserInterfaceItemIdentifier(rule.bundleID)
            mode.setAccessibilityLabel("\(rule.name) 输入模式")
            mode.target = self
            mode.action = #selector(changeMode(_:))
            mode.widthAnchor.constraint(greaterThanOrEqualToConstant: 74).isActive = true
            let remove = NSButton(title: "移除", target: self, action: #selector(removeRule(_:)))
            remove.bezelStyle = .rounded
            remove.identifier = mode.identifier
            remove.setAccessibilityLabel("移除 \(rule.name)")
            let spacer = NSView()
            spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
            let domains = DomainRuleButton(choices: store?.availableDomains ?? [], inherit: "跟随全局")
            domains.setAccessibilityLabel("\(rule.name) 专业词库")
            domains.identifier = .init("app-domains." + rule.bundleID)
            domains.selection = try? store?.appDomainIDs(for: rule.bundleID)
            domains.onChange = { [weak self] ids in
                guard let self, let store else { return }
                do {
                    try store.setAppDomainIDs(ids, for: rule.bundleID)
                    status.stringValue = "已保存专业词库，下次组字时生效。"
                } catch {
                    refresh()
                    status.stringValue = error.localizedDescription
                }
            }
            let row = NSStackView(views: [iconView, labels, spacer, mode, domains, remove])
            row.alignment = .centerY
            row.spacing = 10
            list.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: list.widthAnchor).isActive = true
        }
    }

    @objc private func changeDefaultMode() {
        guard let store else { return }
        do {
            try store.setDefaultInputMode(defaultMode.indexOfSelectedItem == 1 ? .english : .chinese)
            status.stringValue = ""
        } catch {
            refresh()
            status.stringValue = error.localizedDescription
        }
    }

    @objc private func chooseApplication() {
        guard let window else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.applicationBundle]
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.treatsFilePackagesAsDirectories = false
        panel.directoryURL = FileManager.default.urls(for: .applicationDirectory, in: .localDomainMask).first
        panel.prompt = "添加应用"
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let url = panel.url, let self else { return }
            do { try addApplication(at: url) }
            catch { status.stringValue = error.localizedDescription }
        }
    }

    func addApplication(at url: URL) throws {
        guard let store else { throw PinyinDataError("无法读取应用设置。") }
        guard url.pathExtension.lowercased() == "app", let app = Bundle(url: url),
              let bundleID = app.bundleIdentifier, !bundleID.isEmpty else {
            throw PinyinDataError("请选择具有 Bundle ID 的 macOS 应用。")
        }
        let name = (app.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
            ?? (app.object(forInfoDictionaryKey: "CFBundleName") as? String)
            ?? url.deletingPathExtension().lastPathComponent
        let modes = try store.inputModes(for: bundleID)
        try store.setAppRule(AppInputRule(bundleID: bundleID, name: name, mode: modes.rule ?? modes.defaultMode))
        refresh()
    }

    @objc private func changeMode(_ sender: NSPopUpButton) {
        guard let store, let id = sender.identifier?.rawValue, let rule = rules.first(where: { $0.bundleID == id }) else { return }
        do {
            try store.setAppRule(AppInputRule(bundleID: id, name: rule.name, mode: sender.indexOfSelectedItem == 1 ? .english : .chinese))
            status.stringValue = ""
        } catch {
            refresh()
            status.stringValue = error.localizedDescription
        }
    }

    @objc private func removeRule(_ sender: NSButton) {
        guard let store, let id = sender.identifier?.rawValue else { return }
        do {
            try store.removeAppRule(bundleID: id)
            refresh()
        } catch { status.stringValue = error.localizedDescription }
    }
}

/// Shared by app and browser rows. A pull-down menu keeps all installed
/// dictionaries selectable without expanding the settings window.
@MainActor
final class DomainRuleButton: NSPopUpButton {
    private let choices: [PinyinDomain]
    private let inherit: String
    var selection: Set<String>? { didSet { updateTitle() } }
    var onChange: ((Set<String>?) -> Void)?

    init(choices: [PinyinDomain], inherit: String) {
        self.choices = choices
        self.inherit = inherit
        super.init(frame: .zero, pullsDown: true)
        widthAnchor.constraint(equalToConstant: 148).isActive = true
        addItem(withTitle: "专业词库")
        func add(_ title: String, tag: Int) {
            let item = NSMenuItem(title: title, action: #selector(change(_:)), keyEquivalent: "")
            item.tag = tag
            item.target = self
            menu?.addItem(item)
        }
        add(inherit, tag: -2)
        add("停用专业词库", tag: -1)
        menu?.addItem(.separator())
        for (i, domain) in choices.enumerated() { add(domain.title, tag: i + 1) }
        isEnabled = !choices.isEmpty
        updateTitle()
    }

    required init?(coder: NSCoder) { nil }

    func summary(for ids: Set<String>?) -> String {
        guard let ids else { return inherit }
        guard !ids.isEmpty else { return "停用" }
        let selected = choices.filter { ids.contains($0.rawValue) }
        if selected.isEmpty { return inherit }
        return selected.count == 1 ? selected[0].title : "已选 \(selected.count) 个"
    }

    private func updateTitle() {
        item(at: 0)?.title = "词库 · " + summary(for: selection)
        for item in itemArray {
            let checked: Bool
            if item.tag == -2 { checked = selection == nil }
            else if item.tag == -1 { checked = selection?.isEmpty == true }
            else if item.tag > 0 { checked = selection?.contains(choices[item.tag-1].rawValue) == true }
            else { continue }
            item.state = checked ? .on : .off
        }
        let names = choices.filter { selection?.contains($0.rawValue) == true }.map(\.title)
        toolTip = names.isEmpty ? summary(for: selection) : "仅启用 " + names.joined(separator: "、")
        synchronizeTitleAndSelectedItem()
    }

    @objc private func change(_ item: NSMenuItem) {
        if item.tag == -2 { selection = nil }
        else if item.tag == -1 { selection = [] }
        else if choices.indices.contains(item.tag - 1) {
            var ids = selection ?? []
            let id = choices[item.tag - 1].rawValue
            if ids.remove(id) == nil { ids.insert(id) }
            selection = ids
        }
        onChange?(selection)
    }
}
