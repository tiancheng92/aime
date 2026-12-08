import AppKit

@MainActor
private final class EndpointForm: NSObject {
    let url = NSTextField()
    let model = NSPopUpButton()
    let password = NSSecureTextField()
    let catalogStatus = SettingsLayout.caption("")
    let retry = NSButton(title: "重试", target: nil, action: nil)
    private let clear = NSButton(title: "清除", target: nil, action: nil)
    private var removeSavedKey = false
    private var typedKeyEndpoint: AIEndpoint?
    var didClearKey: (() -> Void)?

    override init() {
        super.init()
        url.placeholderString = "接口基础地址"
        url.bezelStyle = .roundedBezel
        password.bezelStyle = .roundedBezel
        model.setAccessibilityLabel("文本模型")
        model.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        model.setContentHuggingPriority(.defaultLow, for: .horizontal)
        model.cell?.lineBreakMode = .byTruncatingTail
        catalogStatus.maximumNumberOfLines = 2
        retry.isHidden = true
        retry.bezelStyle = .rounded
        clear.bezelStyle = .rounded
        clear.target = self
        clear.action = #selector(clearKey)
    }

    func load(_ endpoint: AIEndpoint) {
        url.stringValue = endpoint.baseURL
        showModels([], selection: endpoint.model)
        password.stringValue = ""
        typedKeyEndpoint = nil
        removeSavedKey = false
        password.placeholderString = endpoint.sealedKey == nil ? "输入 API Key 后自动拉取可用模型" : "已保存 Key，输入新值可替换"
        clear.isEnabled = endpoint.sealedKey != nil
        retry.isHidden = true
        catalogStatus.stringValue = ""
    }

    var endpoint: AIEndpoint { AIEndpoint(baseURL: url.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)) }
    var modelID: String { model.selectedItem?.representedObject as? String ?? "" }

    func showModels(_ ids: [String], selection: String) {
        model.removeAllItems()
        model.addItem(withTitle: "请选择模型")
        let choices = !selection.isEmpty && !ids.contains(selection) ? [selection] + ids : ids
        for id in choices {
            model.addItem(withTitle: id)
            model.lastItem?.representedObject = id
        }
        if let index = choices.firstIndex(of: selection) { model.selectItem(at: index + 1) }
        model.isEnabled = !ids.isEmpty
    }

    func edited(_ field: NSTextField, original: AIEndpoint) {
        if field === password {
            typedKeyEndpoint = password.stringValue.isEmpty ? nil : endpoint
        } else if let typedKeyEndpoint, endpoint.changedOrigin(from: typedKeyEndpoint) {
            password.stringValue = ""
            self.typedKeyEndpoint = nil
        }
        clear.isEnabled = !password.stringValue.isEmpty || (!removeSavedKey && original.sealedKey != nil)
        if !removeSavedKey {
            password.placeholderString = original.sealedKey != nil && !endpoint.changedOrigin(from: original)
                ? "已保存 Key，输入新值可替换" : "输入 API Key 后自动拉取可用模型"
        }
    }

    func makeView() -> NSView {
        let keyRow = NSStackView(views: [password, clear])
        keyRow.alignment = .centerY
        keyRow.spacing = 6
        let modelRow = NSStackView(views: [model, retry])
        modelRow.alignment = .centerY
        modelRow.spacing = 6
        func fieldLabel(_ text: String) -> NSTextField {
            let label = NSTextField(labelWithString: text)
            label.font = .systemFont(ofSize: 12.5, weight: .regular)
            label.textColor = .secondaryLabelColor
            label.alignment = .right
            return label
        }
        let grid = NSGridView(views: [[fieldLabel("接口地址"), url],
                                      [fieldLabel("API Key"), keyRow],
                                      [fieldLabel("模型名称"), modelRow],
                                      [NSGridCell.emptyContentView, catalogStatus]])
        grid.column(at: 0).width = 64
        grid.column(at: 0).xPlacement = .trailing
        grid.column(at: 1).xPlacement = .fill
        grid.rowSpacing = 9
        grid.columnSpacing = 12
        grid.translatesAutoresizingMaskIntoConstraints = false
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 520, height: 130))
        container.autoresizingMask = [.width, .height]
        container.addSubview(grid)
        let bottom = grid.bottomAnchor.constraint(lessThanOrEqualTo: container.bottomAnchor)
        bottom.priority = .defaultHigh
        NSLayoutConstraint.activate([
            grid.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            grid.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            grid.topAnchor.constraint(equalTo: container.topAnchor, constant: 4),
            bottom
        ])
        return container
    }

    var keyUpdate: String? {
        if !password.stringValue.isEmpty { return password.stringValue }
        return removeSavedKey ? "" : nil
    }

    func markSaved(_ endpoint: AIEndpoint) {
        password.stringValue = ""
        typedKeyEndpoint = nil
        removeSavedKey = false
        password.placeholderString = endpoint.sealedKey == nil ? "输入 API Key 后自动拉取可用模型" : "已保存 Key，输入新值可替换"
        clear.isEnabled = endpoint.sealedKey != nil
    }

    @objc private func clearKey() {
        password.stringValue = ""
        typedKeyEndpoint = nil
        password.placeholderString = "输入 API Key 后自动拉取可用模型"
        removeSavedKey = true
        clear.isEnabled = false
        didClearKey?()
    }
}

@MainActor
final class AISettingsPane: NSObject, NSTabViewDelegate, NSComboBoxDelegate {
    let view = NSView()
    private let settings: AISettings
    private let providerSwitch = NSSegmentedControl()
    private let tabs = NSTabView()
    private let forms = [AIProvider.compatible: EndpointForm(), .deepSeek: EndpointForm()]
    private let automatic = NSButton(checkboxWithTitle: "达到字数门槛时自动触发 AI 联想", target: nil, action: nil)
    private let manual = NSButton(checkboxWithTitle: "允许通过「直接转换」手势请求 AI 候选", target: nil, action: nil)
    private let count = NSTextField()
    private let delay = NSTextField()
    private let firstLanguage = NSComboBox()
    private let secondLanguage = NSComboBox()
    private let dictationSource = NSPopUpButton()
    private let deepSeekSpeech = NSButton(checkboxWithTitle: "启用 DeepSeek 语音识别", target: nil, action: nil)
    private let speechModel = NSComboBox()
    private let modelList = NSButton(title: "获取模型", target: nil, action: nil)
    private var modelRow = NSStackView()
    private let dictationHelp = SettingsLayout.caption("")
    private let status = SettingsLayout.caption("")
    private var original: AIConfiguration?
    private let fetchModels: (AIEndpoint, String) async throws -> [String]
    private var catalogTask: Task<Void, Never>?
    private var active = false
    private var loading = false

    init(settings: AISettings = .shared, fetchModels: @escaping (AIEndpoint, String) async throws -> [String] = {
        try await $0.models(apiKey: $1)
    }) {
        self.settings = settings
        self.fetchModels = fetchModels
        super.init()

        status.maximumNumberOfLines = 2
        status.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let footer = NSStackView(views: [status])
        footer.alignment = .centerY

        let (_, stack) = SettingsLayout.scrollableColumn(in: view, footer: footer)

        providerSwitch.segmentCount = AIProvider.allCases.count
        providerSwitch.trackingMode = .selectOne
        providerSwitch.segmentStyle = .rounded
        providerSwitch.target = self
        providerSwitch.action = #selector(switchProvider(_:))
        for (index, provider) in AIProvider.allCases.enumerated() {
            providerSwitch.setLabel(provider.title, forSegment: index)
        }
        providerSwitch.selectedSegment = 0

        let usage = SettingsLayout.caption("隐私说明：AI 候选、转换与解释会携带光标前后文；润色与翻译仅发送待处理原文。")
        tabs.tabViewType = .noTabsNoBorder
        for provider in AIProvider.allCases {
            let item = NSTabViewItem(identifier: provider.rawValue)
            item.label = provider.title
            item.view = forms[provider]!.makeView()
            tabs.addTabViewItem(item)
            forms[provider]?.url.delegate = self
            forms[provider]?.url.target = self
            forms[provider]?.url.action = #selector(autoSave)
            forms[provider]?.password.delegate = self
            forms[provider]?.password.target = self
            forms[provider]?.password.action = #selector(autoSave)
            forms[provider]?.model.target = self
            forms[provider]?.model.action = #selector(autoSave)
            forms[provider]?.retry.target = self
            forms[provider]?.retry.action = #selector(retryCatalog)
            forms[provider]?.didClearKey = { [weak self] in
                self?.persistSettings()
                self?.updateDictationHelp()
                self?.updateCatalog(credentialsChanged: true)
            }
        }
        tabs.delegate = self
        tabs.heightAnchor.constraint(equalToConstant: 130).isActive = true
        let providerRow = SettingsLayout.row(title: "当前服务", control: providerSwitch)
        SettingsLayout.group("模型服务", symbol: "cpu", in: stack, rows: [providerRow, SettingsLayout.hairline(), tabs, usage],
                             separated: false, rowSpacing: 10)
        tabs.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -(SettingsLayout.cardPaddingH * 2)).isActive = true

        manual.target = self
        manual.action = #selector(autoSave)
        automatic.target = self
        automatic.action = #selector(autoSave)
        count.bezelStyle = .roundedBezel
        count.widthAnchor.constraint(equalToConstant: 60).isActive = true
        count.alignment = .right
        count.delegate = self
        count.target = self
        count.action = #selector(autoSave)
        let countControl = NSStackView(views: [count, SettingsLayout.caption("字")])
        countControl.alignment = .centerY
        countControl.spacing = 5
        delay.bezelStyle = .roundedBezel
        delay.widthAnchor.constraint(equalToConstant: 60).isActive = true
        delay.alignment = .right
        delay.delegate = self
        delay.target = self
        delay.action = #selector(autoSave)
        let delayControl = NSStackView(views: [delay, SettingsLayout.caption("秒")])
        delayControl.alignment = .centerY
        delayControl.spacing = 5
        let countRow = SettingsLayout.row(title: "触发字数门槛", subtitle: "本地最长候选达到该字数时，自动请求 AI 建议。", control: countControl)
        let delayRow = SettingsLayout.row(title: "刷新停顿间隔", subtitle: "连续输入后停顿满该时间，再刷新 AI 建议。", control: delayControl)
        let triggerToggles = NSStackView(views: [manual, automatic])
        triggerToggles.orientation = .vertical
        triggerToggles.alignment = .leading
        triggerToggles.spacing = 7
        SettingsLayout.group("拼音 AI 候选", symbol: "sparkles", in: stack, rows: [triggerToggles, countRow, delayRow])

        for (field, label) in [(firstLanguage, "第一种翻译语言"), (secondLanguage, "第二种翻译语言")] {
            field.addItems(withObjectValues: ["简体中文", "繁体中文", "英语", "日语", "韩语", "法语", "德语", "西班牙语", "俄语"])
            field.isEditable = true
            field.completes = true
            field.delegate = self
            field.target = self
            field.action = #selector(autoSave)
            field.setAccessibilityLabel(label)
            field.toolTip = "选择或输入语言名称"
            field.widthAnchor.constraint(equalToConstant: 112).isActive = true
        }
        let swapGlyph = NSTextField(labelWithString: "↔")
        swapGlyph.font = .systemFont(ofSize: 13, weight: .medium)
        swapGlyph.textColor = .secondaryLabelColor
        let langControls = NSStackView(views: [firstLanguage, swapGlyph, secondLanguage])
        langControls.alignment = .centerY
        langControls.spacing = 7
        let langRow = SettingsLayout.row(title: "双向翻译语言", subtitle: "执行「翻译」时自动识别原文并互译。", control: langControls)
        SettingsLayout.group("双向翻译", symbol: "globe", in: stack, rows: [langRow])

        dictationSource.addItems(withTitles: DictationProvider.allCases.map(\.title))
        dictationSource.setAccessibilityLabel("听写识别来源")
        dictationSource.target = self
        dictationSource.action = #selector(dictationOptionChanged)
        deepSeekSpeech.target = self
        deepSeekSpeech.action = #selector(dictationOptionChanged)
        let dictationControls = NSStackView(views: [deepSeekSpeech, dictationSource])
        dictationControls.alignment = .centerY
        dictationControls.spacing = 10
        let dictationRow = SettingsLayout.row(title: "听写识别方式", control: dictationControls)

        speechModel.isEditable = true
        speechModel.completes = true
        speechModel.delegate = self
        speechModel.target = self
        speechModel.action = #selector(autoSave)
        speechModel.setAccessibilityLabel("OpenRouter 转写模型")
        speechModel.placeholderString = "选择或输入转写模型 ID"
        speechModel.widthAnchor.constraint(equalToConstant: 210).isActive = true
        modelList.bezelStyle = .rounded
        modelList.target = self
        modelList.action = #selector(loadModels)
        let modelControls = NSStackView(views: [speechModel, modelList])
        modelControls.alignment = .centerY
        modelControls.spacing = 6
        modelRow = SettingsLayout.row(title: "OpenRouter 转写模型", control: modelControls)
        SettingsLayout.group("语音听写", symbol: "mic", in: stack, rows: [dictationRow, modelRow, dictationHelp], separated: false, rowSpacing: 9)
    }

    func refresh() {
        do { load(try settings.configuration()); status.stringValue = "" }
        catch { original = nil; status.stringValue = error.localizedDescription }
    }

    @objc private func updateDictationHelp() {
        guard let original, let config = draft(), let form = forms[config.provider] else { return }
        let cloud = config.dictationProvider == .cloud
        deepSeekSpeech.isHidden = !cloud || config.provider != .deepSeek
        modelRow.isHidden = !cloud || config.provider != .compatible || !config.isOfficialDictationEndpoint
        let endpoint = config[config.provider]
        let existingKey = endpoint.sealedKey != nil && !endpoint.changedOrigin(from: original[config.provider])
        let hasKey = form.keyUpdate.map { !$0.isEmpty } ?? existingKey
        switch config.dictationRoute(hasKey: hasKey) {
        case .deepSeek: dictationHelp.stringValue = "松手后将本次录音发给 DeepSeek（使用其 API Key）；若云端失败则自动回退至 Apple 本机识别。"
        case .openRouter(let model): dictationHelp.stringValue = "松手后将本次录音发给 OpenRouter 的 \(model)（使用兼容接口 API Key）；若云端失败则自动回退至 Apple 本机识别。"
        case .apple:
            if !cloud { dictationHelp.stringValue = "录音完全在 Apple 本机离线识别，不上传音频。" }
            else if config.provider == .compatible && !config.isOfficialDictationEndpoint {
                dictationHelp.stringValue = "当前使用 Apple 设备端。如需启用 OpenRouter 听写，请将通用接口地址设为 https://openrouter.ai/api/v1，填写 API Key 并选择转写模型。"
            } else if config.provider == .deepSeek && !config.deepSeekDictationEnabled {
                dictationHelp.stringValue = "DeepSeek 语音识别未开启，当前使用 Apple 设备端识别。"
            } else if config.provider == .deepSeek && !config.isOfficialDictationEndpoint {
                dictationHelp.stringValue = "当前使用 Apple 设备端。DeepSeek 语音识别需使用官方地址 https://api.deepseek.com。"
            } else if !hasKey { dictationHelp.stringValue = "当前使用 Apple 设备端，请先填写当前服务的 API Key。" }
            else { dictationHelp.stringValue = "当前使用 Apple 设备端，请选择转写模型或输入有效的模型 ID。" }
        }
    }

    func setActive(_ value: Bool) {
        guard active != value else { return }
        if !value { persistSettings(silentIfInvalid: true) }
        active = value
        updateCatalog()
    }

    private var selectedProvider: AIProvider? {
        (tabs.selectedTabViewItem?.identifier as? String).flatMap(AIProvider.init(rawValue:))
    }

    func controlTextDidChange(_ obj: Notification) {
        if let provider = selectedProvider, let form = forms[provider], let saved = original?[provider],
           let field = obj.object as? NSTextField, field === form.url || field === form.password {
            form.edited(field, original: saved)
            updateCatalog(credentialsChanged: true)
        }
        updateDictationHelp()
    }

    func controlTextDidEndEditing(_ obj: Notification) {
        persistSettings()
    }

    @objc private func dictationOptionChanged() {
        updateDictationHelp()
        persistSettings()
    }

    @objc private func autoSave() {
        persistSettings()
    }

    @objc private func switchProvider(_ sender: NSSegmentedControl) {
        let index = sender.selectedSegment
        guard AIProvider.allCases.indices.contains(index) else { return }
        if view.window?.isVisible == true { SettingsLayout.animateTransition(on: tabs, duration: 0.14) }
        tabs.selectTabViewItem(withIdentifier: AIProvider.allCases[index].rawValue)
    }

    func tabView(_ tabView: NSTabView, didSelect tabViewItem: NSTabViewItem?) {
        if let provider = selectedProvider, let index = AIProvider.allCases.firstIndex(of: provider) {
            providerSwitch.selectedSegment = index
        }
        if !loading { persistSettings(silentIfInvalid: true) }
        updateDictationHelp()
        updateCatalog()
    }

    @objc private func retryCatalog() { updateCatalog() }

    private func updateCatalog(credentialsChanged: Bool = false) {
        catalogTask?.cancel()
        guard active, let provider = selectedProvider, let original, let form = forms[provider] else { return }
        let endpoint = form.endpoint
        let saved = original[provider]
        let enteredKey = form.keyUpdate
        let sameAddress = (try? endpoint.requestURL()) == (try? saved.requestURL())
        let selection = credentialsChanged ? (sameAddress ? saved.model : "") : form.modelID
        let keepSaved = sameAddress && enteredKey == nil && !selection.isEmpty && selection == saved.model
        form.showModels([], selection: selection)
        form.retry.isHidden = true
        guard (try? endpoint.requestURL()) != nil else {
            form.catalogStatus.stringValue = "请先填写完整的接口地址。"
            return
        }
        let hasSavedKey = saved.sealedKey != nil && !endpoint.changedOrigin(from: saved)
        guard enteredKey.map({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) ?? hasSavedKey else {
            form.catalogStatus.stringValue = "填写 API Key 后将自动获取可用模型列表。"
            return
        }
        form.catalogStatus.stringValue = "正在拉取模型列表…"
        catalogTask = Task { @MainActor [settings, fetchModels] in
            do {
                if credentialsChanged { try await Task.sleep(for: .milliseconds(500)) }
                try Task.checkCancellation()
                let key = try enteredKey ?? settings.apiKey(for: provider, in: original)
                let ids = try await fetchModels(endpoint, key)
                try Task.checkCancellation()
                let selected = ids.contains(selection) || keepSaved ? selection : ""
                form.showModels(ids, selection: selected)
                if ids.isEmpty { form.catalogStatus.stringValue = "未找到可用的文本模型。" }
                else if keepSaved && !ids.contains(selection) { form.catalogStatus.stringValue = "已保留原模型（当前目录中未列出此模型）。" }
                else { form.catalogStatus.stringValue = "已加载 \(ids.count) 个可用模型。" }
                form.retry.isHidden = !ids.isEmpty
            } catch {
                guard !Task.isCancelled else { return }
                form.catalogStatus.stringValue = error.localizedDescription
                form.retry.isHidden = false
            }
        }
    }
    func comboBoxSelectionDidChange(_ notification: Notification) {
        DispatchQueue.main.async { [weak self] in
            self?.updateDictationHelp()
            self?.persistSettings()
        }
    }

    @objc private func loadModels() {
        modelList.isEnabled = false
        modelList.title = "获取中…"
        Task {
            defer { modelList.isEnabled = true; modelList.title = "获取模型" }
            do {
                let models = try await CloudASR.openRouterModels()
                let value = speechModel.stringValue
                speechModel.removeAllItems()
                speechModel.addItems(withObjectValues: models)
                speechModel.stringValue = value
                status.stringValue = models.isEmpty ? "未找到可用的转写模型。" : "已更新 \(models.count) 个转写模型。"
            } catch { status.stringValue = error.localizedDescription }
        }
    }

    private func load(_ config: AIConfiguration) {
        loading = true
        defer { loading = false }
        original = config
        tabs.selectTabViewItem(withIdentifier: config.provider.rawValue)
        if let index = AIProvider.allCases.firstIndex(of: config.provider) {
            providerSwitch.selectedSegment = index
        }
        for provider in AIProvider.allCases { forms[provider]?.load(config[provider]) }
        automatic.state = config.automaticEnabled ? .on : .off
        manual.state = config.manualEnabled ? .on : .off
        count.stringValue = String(config.minimumLength)
        delay.stringValue = String(config.delay)
        firstLanguage.stringValue = config.translationLanguages.first
        secondLanguage.stringValue = config.translationLanguages.second
        dictationSource.selectItem(withTitle: config.dictationProvider.title)
        deepSeekSpeech.state = config.deepSeekDictationEnabled ? .on : .off
        speechModel.stringValue = config.openRouterDictationModel
        updateDictationHelp()
        updateCatalog()
    }

    private func draft() -> AIConfiguration? {
        guard var config = original, let id = tabs.selectedTabViewItem?.identifier as? String,
              let provider = AIProvider(rawValue: id) else { return nil }
        config.provider = provider
        config.dictationProvider = dictationSource.titleOfSelectedItem == DictationProvider.cloud.title ? .cloud : .apple
        config.deepSeekDictationEnabled = deepSeekSpeech.state == .on
        config.openRouterDictationModel = speechModel.stringValue
        for (provider, form) in forms {
            config[provider].baseURL = form.url.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            config[provider].model = form.modelID
        }
        return config
    }

    private func persistSettings(silentIfInvalid: Bool = false) {
        guard !loading else { return }
        do {
            guard let original, var config = draft() else { return }
            let trimmedCount = count.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            let trimmedDelay = delay.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let minimumLength = Int(trimmedCount), let seconds = Double(trimmedDelay) else {
                if !silentIfInvalid { status.stringValue = "请填写有效的字数和停顿秒数。" }
                return
            }
            config.automaticEnabled = automatic.state == .on
            config.manualEnabled = manual.state == .on
            config.minimumLength = minimumLength
            config.delay = seconds
            config.translationLanguages = TranslationLanguages(first: firstLanguage.stringValue, second: secondLanguage.stringValue)
            let keyUpdates = forms.compactMapValues(\.keyUpdate)
            try settings.save(config, replacing: original, keys: keyUpdates)
            let saved = try settings.configuration()
            self.original = saved
            for provider in AIProvider.allCases {
                forms[provider]?.markSaved(saved[provider])
            }
            updateDictationHelp()
            status.stringValue = "已自动保存，当前生效服务：\(saved.provider.title)。"
        } catch {
            if !silentIfInvalid { status.stringValue = error.localizedDescription }
        }
    }
}
