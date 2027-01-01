import AppKit
import Carbon

@main
@MainActor
struct TerminalCompletionCheck {
    static func main() throws {
        checkLayout()
        typealias Frame = TerminalCompletionFrame
        let text = "kubectl get pods --output=js"
        guard case .line(let edit) = Frame("LINE\t14\t28\t/tmp\t" + text) else { fatalError() }
        let items = TerminalCompletionRules.suggestions(beforeCursor: edit.before, afterCursor: edit.after)
        precondition(edit.reply(for: items[0], local: .init()) == "APPLY\t14\t28\t28\ton")
        precondition(edit.reply(for: .init(value: "js;bad", detail: ""), local: .init()) == nil)
        precondition(!edit.alternateKey)
        for kind in ["EDIT", "OPEN", "FILTER"] {
            guard case .line(let current) = Frame(kind + "\t14\t28\t/tmp\t" + text) else { fatalError() }
            precondition(current.kind.rawValue == kind && current.before == text && current.after.isEmpty)
        }
        precondition(Frame("PREV\t3") == .previous(3))
        precondition(Frame("FILES\t4\tsrc/\t文件 名.swift") == .files(4, ["src/", "文件 名.swift"]))
        precondition(Frame("FILES\t4") == .files(4, []))
        for name in ["", "..", "./", "dir/child", "bad\nname", "\u{1b}"] {
            precondition(Frame("FILES\t4\t" + name) == nil)
        }
        precondition(Frame("FILES\t4" + String(repeating: "\tf", count: 65)) == nil)
        guard case .line(let path) = Frame("OPEN\t2\t4\t/tmp\tbat \tPATHS") else { fatalError() }
        precondition(path.pathOffer == .contextual && edit.pathOffer == nil)
        precondition(Frame("PAGE\t3") == .page(3))
        guard case .line(let dynamic) = Frame("OPEN\t3\t0\t/\t\tFILES") else { fatalError() }
        precondition(dynamic.pathOffer == .files && dynamic.before.isEmpty)
        guard case .line(let query) = Frame("OPEN\t4\t0\t/\t\tPATHS\tZSH") else { fatalError() }
        precondition(query.offersArguments && query.before.isEmpty && !dynamic.offersArguments)
        precondition(dynamic.request().pathKind == "files" && query.request().pathKind == nil)
        for kind in ["OPEN", "FILTER"] {
            guard case .line(let shell) = Frame(kind + "\t8\t0\t/\t\tBARE\tZSH") else { fatalError() }
            let request = shell.request()
            let commands = [TerminalCompletionRules.Item(value: "bat", detail: "命令")]
            let menu = request.menu(arguments: commands)
            precondition(request.source == nil && request.pathKind == nil && request.menu().isEmpty)
            precondition(menu.items == commands && menu.argumentPosition(at: 0, in: commands) == 1)
        }
        precondition(Frame("ARGS\t4\t--color=\t选择颜色\tblue\t") == .arguments(4, [
            .init(value: "--color=", detail: "选择颜色"), .init(value: "blue", detail: "")]))
        precondition(Frame("ARGS\t4") == .arguments(4, []))
        let full = String(repeating: "\t--flag\t", count: 64)
        precondition(Frame("ARGS\t4" + full) == .arguments(4, Array(repeating: .init(value: "--flag", detail: ""), count: 64)))
        precondition(Frame("ARGS\t4" + full + "\t") == nil)
        precondition(Frame("ARGS\t4" + String(repeating: "\t", count: 1600)) == nil)
        for invalid in ["OPEN\t4\t0\t/\t\tPATHS\tOTHER", "EDIT\t4\t0\t/\t\tPATHS\tZSH",
                        "ARGS\t4\t--x", "ARGS\t4\t\tlabel", "ARGS\t4\t--a|b\tlabel",
                        "ARGS\t4\tbad name\t", "ARGS\t4\t--flag\t\u{1b}[31m",
                        "ARGS\t4" + String(repeating: "\t--x\t", count: 65)] {
            precondition(Frame(invalid) == nil)
        }
        precondition(Frame("EDIT\t2\t4\t/tmp\tbat \tPATHS") == nil)
        precondition(Frame("UNKNOWN\t14\t28\t/tmp\t" + text) == nil)
        guard case .line(let alternate) = Frame("LINE\t14\t28\t/tmp\t" + text + "\tSEMICOLON") else { fatalError() }
        precondition(alternate.alternateKey && alternate.before == text)
        precondition(Frame("LINE\t14\t28\t/tmp\t" + text + "\tOTHER") == nil)
        guard case .line(let middle) = Frame("LINE\t15\t28\t/tmp\t" + text + " -q") else { fatalError() }
        precondition(middle.reply(for: items[0], local: .init()) == nil)
        let action = TerminalCompletionRules.suggestions(beforeCursor: "git sw", afterCursor: "")[0]
        for kind in ["OPEN", "FILTER", "EDIT"] {
            guard case .line(let word) = Frame(kind + "\t16\t6\t/tmp\tgit swch") else { fatalError() }
            precondition(word.selectable && word.before == "git sw" && word.after == "ch")
            precondition(word.reply(for: action, local: .init()) == "APPLY\t16\t6\t6\titch")
        }
        for text in ["LINE\t16\t6\t/tmp\tgit swch", "OPEN\t16\t6\t/tmp\tgit swch main",
                     "OPEN\t16\t6\t/tmp\tgit swch|cat"] {
            guard case .line(let word) = Frame(text) else { fatalError() }
            precondition(!word.selectable && word.reply(for: action, local: .init()) == nil)
        }
        for bad in ["LINE\t0\t1\t/tmp\tgit", "LINE\t2\t999\t/tmp\tgit", "ACCEPT\t2\t3",
                    "LINE\t1\t0\t/tmp\tgit\n", "HIDE", "NEXT\t-1", "IN", "LINE\t1\t1\t.\tgit"] {
            precondition(Frame(bad) == nil)
        }
        guard case .line(let unicode) = Frame("LINE\t2\t4\t/tmp\t中文😀A -q") else { fatalError() }
        precondition(unicode.before == "中文😀A" && unicode.after == " -q")
        precondition(Frame("OPEN\t2\t3\t/tmp\t中文") == nil)
        precondition(Frame("OPEN\t2\t\(Int.max)\t/tmp\tabc") == nil)
        // ZLE can put the cursor between the base and combining scalar.
        guard case .line(let accent) = Frame("OPEN\t3\t5\t/tmp\tbat e\u{301}中") else { fatalError() }
        precondition(accent.before == "bat e" && accent.after == "\u{301}中")
        guard !IsSecureEventInputEnabled(), NSScreen.main != nil else {
            print("终端补全协议通过。系统安全输入已启用或无显示器，跳过真实候选窗交互。")
            return
        }
        try checkPrompt()
        print("终端参数补全通过：Tab 与自动触发、空闲后保持选框、ZLE 连按、过滤与循环、回车补入、本地脚本、关闭后取消。")
    }

    static func checkLayout() {
        typealias Panel = TerminalCompletionPanel
        let screen = NSRect(x: 0, y: 0, width: 1440, height: 900)
        let bottom = NSRect(x: 200, y: 200, width: 9, height: 20)
        let open = Panel.layout(items: 23, index: 0, tabs: true, at: bottom, in: screen)!
        precondition(open.side == .above && open.frame.minY == bottom.maxY + 4)
        precondition(open.frame.width == 464 && open.frame.minX == bottom.minX)
        // Filtering to one item and paging to the end must stay on the same side.
        let short = Panel.layout(items: 1, index: 0, tabs: false, at: bottom, in: screen,
                                 preferred: open.side)!
        precondition(short.side == .above && short.frame.origin == open.frame.origin && short.frame.width == open.frame.width)
        let last = Panel.layout(items: 8, index: 7, tabs: true, at: bottom, in: screen)!
        precondition(last.side == .above && last.start == 7 && last.count == 1)
        let compact = NSRect(x: -1000, y: 0, width: 1000, height: 516)
        let middle = NSRect(x: -20, y: 250, width: 9, height: 20)
        for index in 0..<24 {
            let page = Panel.layout(items: 24, index: index, tabs: true, at: middle, in: compact)!
            precondition(page.count < 7 && (page.start..<(page.start + page.count)).contains(index))
            precondition(compact.contains(page.frame) && !page.frame.intersects(middle))
        }
        let high = NSRect(x: 1300, y: 878, width: 8, height: 20)
        let below = Panel.layout(items: 14, index: 0, tabs: false, at: high, in: screen, preferred: .above)!
        precondition(below.side == .below && below.frame.maxX == screen.maxX - 8)
        for (available, width, inset): (CGFloat, CGFloat, CGFloat) in [(480, 464, 8), (420, 404, 8), (390, 384, 3), (384, 384, 0)] {
            let narrow = NSRect(x: -available, y: 0, width: available, height: 900)
            let left = NSRect(x: narrow.minX, y: 450, width: 8, height: 20)
            let page = Panel.layout(items: 7, index: 0, tabs: true, at: left, in: narrow)!
            precondition(page.frame.width == width && page.frame.minX == narrow.minX + inset)
            precondition(narrow.contains(page.frame) && !page.frame.intersects(left))
        }
        precondition(Panel.layout(items: 7, index: 0, tabs: true, at: .zero, in: screen) == nil)
    }

    static func checkAppearance(at caret: NSRect) {
        let panel = TerminalCompletionPanel()
        panel.alphaValue = 0
        let words = TerminalCompletionRules.Menu(items: [.init(value: "bat", detail: "命令"),
                                                         .init(value: "bash", detail: "命令")])
        guard let surface = panel.contentView as? CandidatePopoverView,
              let grid = surface.subviews.compactMap({ $0 as? CandidateGrid }).first,
              let tabs = surface.subviews.compactMap({ $0 as? TerminalCompletionTabs }).first,
              let tab = tabs.layer?.sublayers?.first(where: { $0.name == "terminal-tab-selection" }),
              let divider = surface.subviews.compactMap({ $0 as? CandidateHairlineView }).first,
              let emblem = surface.subviews.compactMap({ $0 as? CandidateEmblem }).first else {
            fatalError("补全框应和输入法共用候选框、网格及点阵标志")
        }
        let pill = surface.depth.grid
        func settle(rows: Int, hasTabs: Bool, at anchor: NSRect) {
            let target = TerminalCompletionPanel.layout(items: rows, index: 0, tabs: hasTabs, at: anchor,
                                                        in: NSScreen.main!.visibleFrame)!
            let limit = Date().addingTimeInterval(1)
            while panel.frame != target.frame && Date() < limit {
                precondition(!panel.frame.intersects(anchor) && panel.isPresenting)
                RunLoop.current.run(until: Date().addingTimeInterval(0.01))
            }
            precondition(panel.frame == target.frame)
        }
        for mode in [NSAppearance.Name.aqua, .darkAqua] {
            panel.appearance = NSAppearance(named: mode)
            precondition(panel.present(words, index: 0, selectable: true, at: caret, level: 0))
            precondition(tabs.isHidden)
            if !CandidateMotion.reduceMotion {
                precondition(surface.layer?.animation(forKey: "strip-offset") != nil)
                precondition(!panel.hasShadow, "终端补全入场时不能先显示阴影")
                precondition(grid.frame.height < CandidateGrid.totalHeight(forRows: words.count))
                precondition(pill.animation(forKey: "pill-pop") != nil)
                precondition(panel.present(words, index: 0, selectable: true, at: caret, level: 0))
                precondition(pill.animation(forKey: "pill-pop") != nil, "光标复核不能中断选中框入场")
            }
            settle(rows: words.count, hasTabs: false, at: caret)
            precondition(panel.ignoresMouseEvents && !panel.canBecomeKey && !panel.canBecomeMain)
            precondition(surface.depth.enabled && !emblem.isHidden && surface.bounds.contains(emblem.frame))
            precondition(!pill.isHidden && pill.superlayer === grid.layer)
            precondition(pill.cornerRadius == CandidateTheme.current.skin.radius)
            let labels = grid.subviews.compactMap { $0 as? NSTextField }
            let bat = labels.first { $0.stringValue == "bat" }!
            let start = pill.frame
            let first = grid.convert(start, to: surface)
            precondition(start.height == CandidateGrid.buttonHeight && start.width < grid.bounds.width / 2)
            precondition(abs(start.midY - bat.frame.midY) <= 1)
            precondition(bat.frame.width >= bat.intrinsicContentSize.width + 4)
            precondition(bat.font?.pointSize == CandidateWindow.makeCandidateFonts().first.pointSize)
            precondition(panel.present(words, index: 1, selectable: true, at: caret, level: 0))
            precondition(pill.frame.minY == start.minY + CandidateGrid.rowPitch)
            let last = grid.convert(pill.frame, to: surface)
            precondition(emblem.frame.midY == (first.midY + last.midY) / 2, "标志应在可见候选行之间居中")
            if !CandidateMotion.reduceMotion {
                precondition(pill.animation(forKey: "pill-move") != nil)
                precondition(panel.present(words, index: 1, selectable: true, at: caret, level: 0))
                precondition(pill.animation(forKey: "pill-move") != nil, "重复显示同一选择不能中断滑动")
            }
            let flags = TerminalCompletionRules.Menu(items: [.init(value: "--list-languages", detail: "列出支持的语言")])
            precondition(panel.present(flags, index: 0, selectable: true, at: caret, level: 0))
            settle(rows: flags.count, hasTabs: false, at: caret)
            precondition(emblem.frame.midY == grid.convert(pill.frame, to: surface).midY)
            precondition(emblem.frame.minY > divider.frame.maxY, "单条候选的标志不能压到底部分隔线")
            let longKey = pill.frame
            let short = TerminalCompletionRules.Menu(items: [.init(value: "-h", detail: "帮助")])
            precondition(panel.present(short, index: 0, selectable: true, at: caret, level: 0))
            let shortKey = pill.frame
            precondition(bat.stringValue == "-h" && shortKey.width < longKey.width, "同一位置的新候选应重新测量")
            let detail = labels.first { $0.stringValue == "帮助" }!
            let compactWidth = bat.frame.width
            precondition(detail.alignment == .right)
            let expanded = TerminalCompletionRules.Menu(items: [.init(value: "-h", detail: "显示完整帮助信息")])
            precondition(panel.present(expanded, index: 0, selectable: true, at: caret, level: 0))
            precondition(detail.stringValue == expanded[0].detail && detail.alignment == .left &&
                         bat.frame.width < compactWidth && pill.frame == shortKey,
                         "仅说明变长时应重新分栏并保留选中框")
            precondition(panel.present(short, index: 0, selectable: false, at: caret, level: 0))
            precondition(pill.isHidden && bat.font == CandidateWindow.makeCandidateFonts().other &&
                         bat.frame.width == compactWidth && detail.alignment == .right)
            precondition(panel.present(short, index: 0, selectable: true, at: caret, level: 0))
            precondition(!pill.isHidden && pill.frame == shortKey && bat.font == CandidateWindow.makeCandidateFonts().first)
            let paths = TerminalCompletionRules.Menu(items: [.init(value: "中文 文档.txt", detail: "文件")])
            precondition(panel.present(paths, index: 0, selectable: true, paths: true, otherCount: 9, at: caret, level: 0))
            settle(rows: paths.count, hasTabs: true, at: caret)
            precondition(emblem.frame.midY == grid.convert(pill.frame, to: surface).midY, "标签栏不应影响标志对齐")
            precondition(!tabs.isHidden && !tab.isHidden && tab.position.x < tabs.bounds.midX)
            precondition(!tabs.frame.intersects(grid.frame))
            let originalTheme = CandidateTheme.current
            let withLogo = pill.frame
            CandidateTheme.current = .graphite
            precondition(tab.shadowOpacity == 0 && tab.backgroundColor != nil)
            precondition(emblem.isHidden && tabs.frame.minX == CandidateGrid.horizontalInset &&
                         pill.frame.minX == tabs.frame.minX && bat.frame.minX == pill.frame.minX + 7)
            CandidateTheme.current = originalTheme
            precondition((tab.shadowOpacity == 0) == (originalTheme == .graphite))
            precondition(!emblem.isHidden && pill.frame == withLogo && tabs.frame.minX == withLogo.minX)
            let path = labels.first { $0.stringValue == paths[0].value }!
            precondition(path.lineBreakMode == .byTruncatingMiddle && grid.bounds.contains(pill.frame))
            precondition(grid.frame.width == panel.frame.width && divider.frame.width == panel.frame.width)
            precondition(path.frame.maxX == panel.frame.width - CandidateGrid.horizontalInset - 70 - 7)
            let moved = caret.offsetBy(dx: 48, dy: 0)
            precondition(panel.present(flags, index: 0, selectable: true, otherCount: 1, at: moved, level: 0))
            precondition(tab.position.x > tabs.bounds.midX)
            if !CandidateMotion.reduceMotion {
                precondition(tab.animation(forKey: "tab-slide") != nil)
                precondition(panel.present(flags, index: 0, selectable: true, otherCount: 2, at: moved, level: 0))
                precondition(tab.animation(forKey: "tab-slide") != nil, "只更新计数时标签应继续滑动")
                precondition(panel.frame.minX == caret.minX.rounded())
            }
            settle(rows: flags.count, hasTabs: true, at: moved)
            precondition(panel.present(flags, index: 0, selectable: true, otherCount: 3, at: moved, level: 0))
            let captions = tabs.subviews.compactMap { $0 as? NSTextField }
            precondition(captions.contains { $0.stringValue == "路径  3" && !$0.isAccessibilitySelected() } &&
                         captions.contains { $0.stringValue == "参数  1" && $0.isAccessibilitySelected() })
            let tabbedFrame = panel.frame
            let tabbedHeight = grid.frame.height
            precondition(panel.present(words, index: 1, selectable: true, at: moved, level: 0))
            precondition(panel.frame == tabbedFrame && tabs.isHidden && grid.frame.height == tabbedHeight + CandidateGrid.rowPitch &&
                         grid.bounds.contains(pill.frame), "窗口等高时移除标签栏也要让出一行候选空间")
            precondition(panel.present(flags, index: 0, selectable: true, otherCount: 3, at: moved, level: 0))
            precondition(panel.frame == tabbedFrame && !tabs.isHidden && grid.frame.height == tabbedHeight)
            panel.dismiss(animated: true)
            precondition(!panel.isPresenting && (!panel.isVisible || !panel.hasShadow))
            precondition(panel.present(words, index: 0, selectable: false, at: caret, level: 0))
            RunLoop.current.run(until: Date().addingTimeInterval(0.28))
            precondition(panel.isPresenting && panel.hasShadow && tabs.isHidden && tab.isHidden, "旧退场回调不能关闭新窗口")
            precondition(pill.isHidden && !panel.frame.intersects(caret))
            panel.dismiss()
            precondition(!panel.isVisible && labels.allSatisfy { $0.stringValue.isEmpty })
        }
    }

    // Private PTY with its own HOME. No events are sent to the user's apps.
    static func checkPrompt() throws {
        let fm = FileManager.default
        let root = URL(fileURLWithPath: "/tmp/ac-\(UUID().uuidString.prefix(10))", isDirectory: true)
        let directory = root.appendingPathComponent("Library/Caches/io.github.tiancheng92.inputmethod.aime/Shell")
        try fm.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: root) }
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        let screen = NSScreen.main!.visibleFrame
        var caret = NSRect(x: screen.minX + 30, y: screen.midY, width: 1, height: 20)
        checkAppearance(at: caret)
        let completion = TerminalCompletion(directory: directory)
        let focus = TerminalShell(directory: directory)
        focus.setEnabled(true)
        completion.configure(.init(enabled: true, localResources: true))
        defer { completion.shutdown(); focus.shutdown() }
        func exists(_ name: String) -> Bool { fm.fileExists(atPath: root.appendingPathComponent(name).path) }
        func wait(_ name: String, _ condition: () -> Bool) {
            let deadline = Date().addingTimeInterval(5)
            while !condition() && Date() < deadline {
                RunLoop.current.run(until: Date().addingTimeInterval(0.01))
            }
            precondition(condition(), name)
        }
        func signal(_ name: String) { precondition(fm.createFile(atPath: root.appendingPathComponent(name).path, contents: Data())) }
        func panel() -> TerminalCompletionPanel? {
            app.windows.compactMap { $0 as? TerminalCompletionPanel }.first { $0.isVisible }
        }
        var checks = 0, measurements = 0
        func key(_ code: Int, _ modifiers: NSEvent.ModifierFlags = []) {
            let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0,
                windowNumber: 0, context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false,
                keyCode: UInt16(code))!
            completion.observe(event, pid: getpid(), placement: .init(isCurrent: {
                checks += 1
                return !exists("blurred")
            }, measure: {
                measurements += 1
                return (caret, 0)
            }))
        }
        wait("private sockets") {
            ["completion.sock", "focus.sock"].allSatisfy { fm.fileExists(atPath: directory.appendingPathComponent($0).path) }
        }
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        child.arguments = ["-B", "-c", #"""
        import os,pty,socket,sys,time
        from pathlib import Path
        sys.path.insert(0,'Tests')
        from TerminalShellCheck import Shell
        from TerminalCompletionZshCheck import SOURCE, ACCEPT, NEXT, paste
        home = Path(sys.argv[1])
        def ready(s): (home/s).touch()
        def wait(s, timeout=6):
            until = time.monotonic()+timeout
            while not (home/s).exists():
                assert time.monotonic() < until, s
                time.sleep(0.01)
        # Keep the old window visible while holding back the new ARGS.
        # Neither navigation nor Return may use a row from the previous SHOW.
        for action in (b"NEXT", b"ACCEPT", b"BLUR"):
            name = action.decode()
            ready("ready"+name); wait("type"+name)
            pid, master = pty.fork()
            if not pid:
                with socket.socket(socket.AF_UNIX) as conn:
                    conn.settimeout(2)
                    conn.connect(str(home/"Library/Caches/io.github.tiancheng92.inputmethod.aime/Shell/completion.sock"))
                    with conn.makefile("rb") as stream:
                        assert stream.readline() == b"MODE\tTAB\n"
                        conn.sendall(b"OPEN\t1\t6\t/tmp\tgit sw\n")
                        assert stream.readline() == b"SHOW\t1\n"
                        if action == b"BLUR":
                            # Even a valid cached anchor cannot authorize an edit after a focus switch.
                            ready("blurred")
                            conn.sendall(b"ACCEPT\t1\n")
                            assert stream.readline() == b"CLOSE\t1\n"
                            (home/"blurred").unlink()
                        else:
                            conn.sendall(b"FILTER\t2\t6\t/tmp\tgit sw\tPATHS\tZSH\n"+action+b"\t2\n")
                            assert stream.readline() == b"CLOSE\t2\n"
                os._exit(0)
            assert os.waitpid(pid, 0)[1] == 0, name
            os.close(master)
        with Shell(home) as shell:
            shell.prompt(b'export LANG=en_US.UTF-8; probe() { print -rn -- "$BUFFER" > "$HOME/result" }; zle -N probe; bindkey "^G" probe')
            (home/'package.json').write_text('{"scripts":{"build:web":"unused"}}')
            (home/'samples').mkdir()
            (home/'samples'/'中文 文档.txt').touch()
            (home/'samples'/'报告(终稿).txt').touch()
            (home/'samples'/'数据[2026].csv').touch()
            (home/'My Project'/'src').mkdir(parents=True)
            (home/'My Project'/'src'/'main.swift').touch()
            (home/'My Product').touch()  # Same ends, but a file can't be a parent.
            (home/'src'/'utils').mkdir(parents=True)
            (home/'src'/'main.swift').touch()
            (home/'bin').mkdir()
            (home/'bin'/'bat').symlink_to('/usr/bin/false')
            for i,(prompt,expected) in enumerate([("kubectl get pods --output=","kubectl get pods --output=jsonpath"),
                                                  ("yarn run bu","yarn run build:web"),
                                                  ("bat sam","bat samples/中文\\ 文档.txt"),
                                                  ("bat","bat -l"),
                                                  ("aimecheck --dy","aimecheck --dynamic-view"),
                                                  ("ba","bat"),
                                                  ('echo "123" | bat -','echo "123" | bat --list-themes'),
                                                  ("echo 一|sort | ba","echo 一|sort | bat"),
                                                  ("git sw│ && echo 后段","git switch && echo 后段"),
                                                  ("echo 'x; y' && aimecheck --dynamic-v│ || cat; echo 结束",
                                                   "echo 'x; y' && aimecheck --dynamic-view || cat; echo 结束"),
                                                  ("echo 中文; ba│|cat","echo 中文; bat|cat"),
                                                  ("git sw│ch","git switch"),
                                                  ("echo 中文 && git sw│ch main | sort","echo 中文 && git switch main | sort"),
                                                  ("aimecheck --dy│ew","aimecheck --dynamic-view"),
                                                  ("bat samples/中│.txt","bat samples/中文\\ 文档.txt"),
                                                  ("kubectl get pods --output=js│n","kubectl get pods --output=json"),
                                                  ('bat "samples/中│.txt" | cat','bat "samples/中文 文档.txt" | cat'),
                                                  ("bat 'samples/中│ 文档.txt'","bat 'samples/中文 文档.txt'"),
                                                  (r"bat samples/中│\ 文档.txt", r"bat samples/中文\ 文档.txt"),
                                                  ('cp "source file" "samples/中│.txt"', 'cp "source file" "samples/中文 文档.txt"'),
                                                  (r"bat samples/中\│ 文档.txt", r"bat samples/中文\ 文档.txt"),
                                                  (r"bat samples/中文\│ 档.txt", r"bat samples/中文\ 文档.txt"),
                                                  (r"bat samples/中\│ 档.txt | cat", r"bat samples/中文\ 文档.txt | cat"),
                                                  (r"bat samples/报\│(稿\).txt", r"bat samples/报告\(终稿\).txt"),
                                                  (r"bat samples/数据\│[26\].csv | cat", r"bat samples/数据\[2026\].csv | cat"),
                                                  (r"bat samples/数据\[20\│].csv", r"bat samples/数据\[2026\].csv"),
                                                  (r"cat My\ Pro│ct/src/main.swift", r"cat My\ Project/src/main.swift"),
                                                  ('cat "My Pro│ct/src/main.swift" | cat', 'cat "My Project/src/main.swift" | cat'),
                                                  ("cat sam│es/not-created/file.txt", "cat samples/not-created/file.txt"),
                                                  ("cat src/│/main.swift", "cat src/utils/main.swift"),
                                                  ('cat "src/│/" | cat', 'cat "src/utils/" | cat'),
                                                  ("git sw",None)]):
                ready("ready"+str(i)); wait("type"+str(i))
                # Force prompt initialization after IMK observed the first key.
                if i == 0:
                    shell.prompt(b'path=("$HOME/bin" $path); autoload -Uz compinit; compinit -D; '
                                 b'_aimecheck() { _arguments "--dynamic-color[Color]" "--dynamic-view[View]" }; '
                                 b'compdef _aimecheck aimecheck; '
                                 b'native() { print -r -- "$WIDGET" >> "$HOME/native" }; '
                                 b'zle -N native-return native; bindkey "^M" native-return; ' + SOURCE)
                left, _, right = prompt.partition("│")
                os.write(shell.fd,paste(left + right) + b"\x02" * len(right))
                if i not in (1, 15):
                    ready("typed"+str(i)); wait("tab"+str(i))
                    os.write(shell.fd,NEXT)
                wait("accept"+str(i), timeout=22)
                if expected is None: break
                if i == 0:
                    os.write(shell.fd,b'js')
                    time.sleep(.15)
                    # Previous wraps to the last choice. Two Tab presses then
                    # advance through the first choice to jsonpath.
                    os.write(shell.fd,b'\x1b[A'+NEXT+NEXT)
                if i == 2:
                    os.write(shell.fd,ACCEPT)
                    wait("childFiles")
                if i == 3:
                    # Different highlight on each page. Switching back to
                    # options must retain the second option and add a space.
                    page = b'\x1b[Z'
                    os.write(shell.fd,page+NEXT+page+NEXT+NEXT+page)
                if i == 4:
                    os.write(shell.fd,b'namic-v')
                    wait("narrowed")
                    os.write(shell.fd,b'\x7f')
                    wait("restored")
                    os.write(shell.fd,b'v')
                if i == 6:
                    os.write(shell.fd,paste("-list-th"))
                    wait("pipeFiltered")
                os.write(shell.fd,ACCEPT)
                until=time.monotonic()+3
                while time.monotonic()<until:
                    os.write(shell.fd,b'\x07')
                    time.sleep(.04)
                    assert not (home/'native').exists(), "menu Return reached the shell"
                    if (home/'result').exists() and (home/'result').read_text()==expected: break
                else: raise AssertionError("ZLE did not apply the selected suffix")
                shell.prompt(b'\x03')
        """#, root.path]
        try child.run()
        defer { if child.isRunning { child.terminate() } }
        for action in ["NEXT", "ACCEPT", "BLUR"] {
            wait("ready \(action)") { exists("ready\(action)") }
            key(kVK_Tab)
            signal("type\(action)")
        }
        let disableIndex = 31
        for i in 0...disableIndex {
            wait("ready \(i)") { exists("ready\(i)") }
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
            let automatic = i == 1 || i == 15
            completion.configure(.init(enabled: true, localResources: true, trigger: automatic ? .automatic : .tab))
            key(kVK_ANSI_S)
            signal("type\(i)")
            if !automatic {
                wait("typed \(i)") { exists("typed\(i)") }
                RunLoop.current.run(until: Date().addingTimeInterval(0.15))
                precondition(panel() == nil, "Tab 触发不能提前弹出")
                if i == 0 { key(kVK_Tab) } // Other terminals bypass IMK for Tab.
                signal("tab\(i)")
                if i == 0 {
                    // Hold the main thread while ZLE sends OPEN. A later
                    // arrow event can be delivered before that block runs.
                    Thread.sleep(forTimeInterval: 0.05)
                    key(kVK_DownArrow)
                }
            }
            wait("panel \(i)") { panel() != nil }
            guard let popup = panel() else { fatalError() }
            precondition(!popup.canBecomeKey && !popup.canBecomeMain && !popup.frame.intersects(caret))
            if i == 3 {
                // Emulate a terminal whose cursor catches up one frame after
                // the menu has opened, with no additional user keypress.
                caret.origin.x += 36
                wait("menu follows terminal redraw") { abs(popup.frame.minX - caret.minX) <= 1 }
            }
            if i < 2 {
                // Let the main loop process timers beyond the old 12-second
                // expiry. The PTY must still accept the selection on Return.
                RunLoop.current.run(until: Date().addingTimeInterval(13))
                precondition(panel() === popup, "空闲期间补全框不应消失")
                for code in [kVK_Tab, kVK_UpArrow, kVK_DownArrow, kVK_Return] {
                    key(code)
                    precondition(panel() != nil)
                }
            } else if i == 5 || i == 7 || i == 10 {
                func containsBat(_ view: NSView) -> Bool {
                    if view.isHidden { return false }
                    if let label = view as? NSTextField, label.stringValue == "bat" { return true }
                    return view.subviews.contains(where: containsBat)
                }
                precondition(popup.contentView.map(containsBat) == true, "ba + Tab 应显示 bat")
            } else if i == disableIndex {
                completion.configure(.init())
                precondition(panel() == nil)
            }
            let beforeNavigation = (checks, measurements)
            if i == 3 { precondition(completion.isEditing) }
            signal("accept\(i)")
            if i == 4 || i == 6 {
                func visible(_ text: String, in view: NSView) -> Bool {
                    if view.isHidden { return false }
                    if let label = view as? NSTextField, label.stringValue == text { return true }
                    return view.subviews.contains { visible(text, in: $0) }
                }
                if i == 6 {
                    wait("filter pipe options") {
                        guard let content = panel()?.contentView else { return false }
                        return visible("--list-themes", in: content) && !visible("--language=", in: content)
                    }
                    signal("pipeFiltered")
                } else {
                    wait("narrowed dynamic menu") {
                        guard let content = panel()?.contentView else { return false }
                        return visible("--dynamic-view", in: content) && !visible("--dynamic-color", in: content)
                    }
                    signal("narrowed")
                    wait("backspace restores both rows") {
                        guard let content = panel()?.contentView else { return false }
                        return visible("--dynamic-view", in: content) && visible("--dynamic-color", in: content)
                    }
                    signal("restored")
                }
            }
            if i == 2 {
                func hasFile(_ view: NSView) -> Bool {
                    if let label = view as? NSTextField, label.stringValue == "中文 文档.txt" { return true }
                    return view.subviews.contains(where: hasFile)
                }
                wait("child directory menu") { panel()?.contentView.map(hasFile) == true }
                signal("childFiles")
            }
            wait("dismiss \(i)") { panel() == nil }
            if i == 3 {
                // Three page switches, three moves and Enter all revalidate
                // focus, using the anchor already corrected after redraw.
                precondition(checks - beforeNavigation.0 == 7 && measurements == beforeNavigation.1,
                             "导航与确认应逐次验证焦点，不再读取光标和窗口层级")
                precondition(!completion.isEditing)
            }
        }
        wait("child exit") { !child.isRunning }
        precondition(child.terminationStatus == 0)
        wait("stop") { !fm.fileExists(atPath: directory.appendingPathComponent("completion.sock").path) }
        precondition(fm.fileExists(atPath: directory.appendingPathComponent("focus.sock").path))
    }
}
