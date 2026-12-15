import zlib
import Foundation

/// Little-endian byte offsets relative to the start of the file. Zero is
/// reserved for absent fields. Keep the record layout in sync with terminal.rs.
@main
private final class TerminalPacker {
    typealias Rules = TerminalCompletionRules
    private var bytes = Data(count: 5 * 4)
    private var strings = [String: UInt32]()
    private var maxItems = 0

    private func append(_ words: [UInt32]) -> UInt32 {
        if words.isEmpty { return 0 }
        let start = UInt32(bytes.count)
        words.withUnsafeBytes { bytes.append(contentsOf: $0) }
        return start
    }

    private func string(_ text: String?) -> UInt32 {
        guard let text else { return 0 }
        if let hit = strings[text] { return hit }
        let start = append([UInt32(text.utf8.count)])
        bytes.append(contentsOf: text.utf8)
        while bytes.count % 4 != 0 { bytes.append(0) }
        strings[text] = start
        return start
    }

    private func items(_ list: [Rules.Item]) -> UInt32 {
        maxItems = max(maxItems, list.count)
        return append(list.flatMap { [string($0.value), string($0.detail)] })
    }

    private func node(_ command: Rules.Command, terraform: Bool, paths: String? = nil) -> UInt32 {
        let children = append(command.children.map { node($0, terraform: terraform) })
        let first = items(command.first)
        maxItems = max(maxItems, command.first.count + command.children.count)
        var options = [UInt32]()
        var flagsCount = 0
        for option in command.options {
            precondition(option.group != "")
            flagsCount += option.short == nil ? 1 : 2
            let values = option.values ?? []
            let excludes = option.excludes ?? []
            let equals = option.values != nil && option.separate != true &&
                (option.name.hasPrefix("--") || terraform)
            let flags: UInt32 = (option.values != nil ? 1 : 0) |
                (option.separate == true ? 2 : 0) | (option.optionalValue == true ? 4 : 0)
            options += [string(option.name), string(option.detail), string(option.short), string(option.group),
                        flags, items(values), UInt32(values.count), append(excludes.map { string($0) }),
                        UInt32(excludes.count), string(equals ? option.name + "=" : option.name)]
        }
        maxItems = max(maxItems, flagsCount)
        let source: UInt32 = switch command.source {
        case nil: 0
        case .branches: 1
        case .scripts: 2
        case .directories: 3
        case .paths: 4
        }
        let flags: UInt32 = (command.flagsOnBlank ? 1 : 0) | (paths == "files" ? 2 : paths == "directories" ? 4 : 0)
        return append([string(command.name), string(command.detail), source, flags,
                       children, UInt32(command.children.count), first, UInt32(command.first.count),
                       append(options), UInt32(command.options.count)])
    }

    static func main() throws {
        let pack = TerminalPacker()
        var roots = [UInt32]()
        try Rules.compileRoots { root, paths in
            roots.append(pack.node(root, terraform: root.name == "terraform", paths: paths))
        }
        let table = pack.append(roots)
        precondition((1...16_384).contains(pack.maxItems))
        let header: [UInt32] = [0x31315441, UInt32(pack.bytes.count), table, UInt32(roots.count), UInt32(pack.maxItems)]
        header.withUnsafeBytes { pack.bytes.replaceSubrange(0..<$0.count, with: $0) }
        let checksum = pack.bytes.withUnsafeBytes {
            crc32(0, $0.bindMemory(to: UInt8.self).baseAddress, UInt32($0.count))
        }
        _ = pack.append([UInt32(checksum)])
        try pack.bytes.write(to: URL(fileURLWithPath: CommandLine.arguments[1]), options: .atomic)
        print("已预编译终端规则，\(roots.count) 个命令名，每步最多 \(pack.maxItems) 项。")
    }
}

// Catalog construction belongs to the build tool. Only terminal.bin is queried at runtime.
extension TerminalCompletionRules {
    private static let pathCommands: [String: String] = {
        guard let url = Bundle.main.url(forResource: "path-commands", withExtension: "txt", subdirectory: "TerminalCatalog"),
              let text = try? String(contentsOf: url, encoding: .utf8) else { return [:] }
        var result: [String: String] = [:]
        for line in text.split(separator: "\n") {
            let fields = line.split(separator: "\t")
            guard fields.count == 2, fields[1] == "files" || fields[1] == "directories" else { continue }
            result[String(fields[0])] = String(fields[1])
        }
        return result
    }()

    struct Option: Decodable, Sendable {
        let name: String
        let detail: String
        let short: String?
        // nil is a switch. An empty list takes one value without a static enumeration.
        let values: [Item]?
        let group: String?
        let persistent: Bool?
        let separate: Bool?
        let optionalValue: Bool?
        let excludes: [String]?

        init(_ name: String, _ detail: String, _ short: String? = nil,
             values: [Item]? = nil, group: String? = nil) {
            self.name = name
            self.detail = detail
            self.short = short
            self.values = values
            self.group = group
            persistent = nil
            separate = nil
            optionalValue = nil
            excludes = nil
        }
    }

    struct Command: Sendable {
        let name: String
        let detail: String
        let options: [Option]
        let children: [Command]
        let first: [Item]
        let source: Source?
        let flagsOnBlank: Bool

        init(_ name: String, _ detail: String, _ options: [Option] = [], children: [Command] = [],
             first: [Item] = [], source: Source? = nil, flagsOnBlank: Bool = true) {
            self.name = name
            self.detail = detail
            self.options = options
            self.children = children
            self.first = first
            self.source = source
            self.flagsOnBlank = flagsOnBlank
        }
    }

    private struct Supplement: Decodable {
        let children: [Item]
        let options: [Option]
    }

    // Only built-in rules can opt into reading local data. Local rules also win
    // collisions so a catalog update cannot override their option semantics.
    private static let commands: [String: Command] = {
        var result = Dictionary(uniqueKeysWithValues: builtins.map { ($0.name, $0) })
        guard let url = Bundle.main.url(forResource: "rules", withExtension: "json", subdirectory: "TerminalCatalog"),
              let data = try? Data(contentsOf: url),
              let catalog = try? JSONDecoder().decode([String: Supplement].self, from: data)
        else { return result }

        for name in catalog.keys where !name.contains(" ") {
            let base = result[name] ?? Command(name, name, flagsOnBlank: false)
            result[name] = extend(base, path: name, catalog: catalog)
        }
        return result
    }()

    private static func extend(_ base: Command, path: String, catalog: [String: Supplement], inherited: [Option] = []) -> Command {
        let extra = catalog[path]
        var options = base.options
        var used = Set(options.map(\.name) + options.compactMap(\.short))
        for option in (extra?.options ?? []) + inherited {
            guard !used.contains(option.name), option.short.map(used.contains) != true else { continue }
            options.append(option)
            used.insert(option.name)
            if let short = option.short { used.insert(short) }
        }
        let passing = (extra?.options.filter { $0.persistent == true } ?? []) + inherited
        var children = base.children
        var names = Set(children.map(\.name))
        for item in extra?.children ?? [] where names.insert(item.value).inserted {
            // Leave empty paths, hosts and other positional arguments to native Tab.
            children.append(Command(item.value, item.detail, flagsOnBlank: false))
        }
        return Command(base.name, base.detail, options, children: children.map {
            extend($0, path: path + " " + $0.name, catalog: catalog, inherited: passing)
        }, first: base.first, source: base.source, flagsOnBlank: base.flagsOnBlank)
    }

    // Extended definitions are independent JSON records. Index the byte ranges
    // once and decode just the requested command, including its descendants.
    private final class ExtendedCatalog: Sendable {
        let index: [String: [Int]]
        let bytes: Data

        init?() {
            guard let dir = Bundle.main.resourceURL?.appendingPathComponent("TerminalCatalog"),
                  let data = try? Data(contentsOf: dir.appendingPathComponent("index.json")),
                  let index = try? JSONDecoder().decode([String: [Int]].self, from: data),
                  let bytes = try? Data(contentsOf: dir.appendingPathComponent("extended.jsonl"), options: .mappedIfSafe)
            else { return nil }
            self.index = index
            self.bytes = bytes
        }

        func command(_ name: String) -> Command? {
            guard let range = index[name], range.count == 2,
                  range[0] >= 0, range[1] > 0, range[1] <= bytes.count - range[0] else { return nil }
            let record = bytes[range[0]..<(range[0] + range[1])]
            guard let catalog = try? JSONDecoder().decode([String: Supplement].self, from: record),
                  catalog[name] != nil else { return nil }
            return extend(Command(name, name, flagsOnBlank: false), path: name, catalog: catalog)
        }
    }

    private static let extended = ExtendedCatalog()

    // Never publish a partial set of commands or a different root order.
    static func compileRoots(_ emit: (Command, String?) -> Void) throws {
        let file = Bundle.main.resourceURL!.appendingPathComponent("TerminalCatalog/commands.txt")
        let names = try String(contentsOf: file, encoding: .utf8).split(separator: "\n").map(String.init)
        precondition(names == supportedCommands.sorted() && !names.isEmpty)
        for name in names.sorted(by: { $0.utf8.lexicographicallyPrecedes($1.utf8) }) {
            guard let root = commands[name] ?? extended?.command(name) else {
                fatalError("无法编译终端命令规则 \(name)")
            }
            emit(root, pathCommands[name])
        }
    }
    static var supportedCommands: Set<String> {
        var names = Set(commands.keys)
        if let extended { names.formUnion(extended.index.keys) }
        return names
    }

    private static func choices(_ entries: [(String, String)]) -> [Item] {
        entries.map { Item(value: $0.0, detail: $0.1) }
    }

    private static let builtins: [Command] = {
        let help = Option("--help", "查看帮助")
        let version = Option("--version", "显示版本")
        let quiet = Option("--quiet", "减少输出", "-q")
        let verbose = Option("--verbose", "显示详细信息", "-v")
        let all = Option("--all", "列出全部", "-a")
        let follow = Option("--follow", "持续跟踪日志", "-f")
        let since = Option("--since", "指定起始时间或时长", values: [])
        let timestamps = Option("--timestamps", "显示时间戳")
        let tail = Option("--tail", "显示末尾行数", values: [])
        let output = Option("--output", "输出格式", "-o", values: choices([
            ("json", "JSON 格式"), ("yaml", "YAML 格式"), ("wide", "显示扩展信息"),
            ("name", "仅显示资源名称"), ("jsonpath", "使用 JSONPath 表达式"),
            ("jsonpath-file", "从文件加载 JSONPath"), ("jsonpath-as-json", "以 JSON 输出 JSONPath 结果"),
            ("custom-columns", "自定义列"), ("custom-columns-file", "从文件读取列定义"),
            ("go-template", "使用 Go 模板"), ("go-template-file", "从文件加载 Go 模板")
        ]))
        let scope = [
            Option("--namespace", "指定命名空间", "-n", values: [], group: "namespace"),
            Option("--context", "指定集群上下文", values: []), help
        ]
        let selectors = [
            Option("--all-namespaces", "所有命名空间", "-A", group: "namespace"),
            Option("--selector", "按标签筛选", "-l", values: []),
            Option("--field-selector", "按字段筛选", values: [])
        ]
        let container = Option("--container", "指定容器名", "-c", values: [])
        let resources = choices([
            ("pods", "容器组"), ("services", "服务"), ("deployments", "部署"), ("nodes", "节点"),
            ("namespaces", "命名空间"), ("configmaps", "配置映射"), ("ingresses", "入口"),
            ("events", "事件"), ("jobs", "任务"), ("cronjobs", "定时任务"),
            ("statefulsets", "有状态工作负载"), ("daemonsets", "守护进程集"), ("replicasets", "副本集")
        ])
        let kubectl = Command("kubectl", "管理 Kubernetes 资源", scope, children: [
            Command("get", "查看资源", [
                output, Option("--watch", "持续观察变化", "-w", group: "watch"),
                Option("--watch-only", "只显示后续变化", group: "watch"),
                Option("--show-labels", "显示所有标签"), Option("--no-headers", "隐藏表头"),
                Option("--sort-by", "按字段排序", values: [])
            ] + scope + selectors, first: resources),
            Command("describe", "查看资源详情", [
                Option("--show-events", "显示相关事件")
            ] + scope + selectors, first: resources),
            Command("logs", "查看容器日志", [
                follow, tail, since, timestamps, container,
                Option("--previous", "上次运行的日志", "-p"), Option("--all-containers", "所有容器")
            ] + scope),
            Command("exec", "在容器中运行命令", [
                container, Option("--stdin", "传递标准输入", "-i"), Option("--tty", "分配终端", "-t")
            ] + scope),
            Command("top", "查看资源用量", scope, children: [
                Command("pods", "容器组用量", [Option("--containers", "按容器显示")] + scope),
                Command("nodes", "节点用量", scope)
            ]),
            Command("config", "查看配置上下文", [help], children: [
                Command("get-contexts", "列出上下文", [Option("--no-headers", "隐藏表头"), help]),
                Command("current-context", "显示当前上下文", [help])
            ]),
            Command("version", "显示版本", [Option("--client", "仅显示客户端版本"), help])
        ])

        let stat = Option("--stat", "显示更改统计")
        let oneline = Option("--oneline", "每个提交显示一行")
        let switchOptions = [
            Option("--create", "创建新分支", "-c", values: [], group: "switch"),
            Option("--detach", "以分离 HEAD 模式打开", "-d", group: "switch"),
            Option("--track", "跟踪远程分支", "-t"), quiet, help
        ]
        let git = Command("git", "版本管理", [
            Option("-C", "指定仓库目录", values: []), Option("--no-pager", "关闭分页"), version, help
        ], children: [
            Command("switch", "切换分支", switchOptions, source: .branches),
            Command("status", "查看工作区状态", [
                Option("--short", "紧凑格式", "-s"), Option("--branch", "显示分支信息", "-b"),
                Option("--porcelain", "稳定的机器可读格式"), Option("--ignored", "显示忽略文件"), verbose, help
            ]),
            Command("log", "查看提交历史", [
                oneline, Option("--graph", "显示分支图"), Option("--decorate", "显示引用名称"),
                Option("--max-count", "限制提交数量", "-n", values: []), stat, all, help
            ]),
            Command("diff", "比较更改", [
                stat, Option("--staged", "查看暂存区更改"), Option("--name-only", "仅显示文件名"),
                Option("--name-status", "显示文件名和状态"), Option("--color", "着色方式", values: choices([
                    ("auto", "按终端自动判断"), ("always", "始终启用"), ("never", "禁用着色")
                ])), help
            ]),
            Command("branch", "查看或管理分支", [all, Option("--remotes", "查看远程分支", "-r"), verbose, help]),
            Command("checkout", "检出分支", [quiet, Option("--detach", "分离 HEAD", "-d"), help], source: .branches),
            Command("add", "暂存文件", [
                Option("--all", "包含所有更改", "-A"), Option("--patch", "按区块选择", "-p"),
                Option("--dry-run", "仅预览", "-n"), verbose, help
            ], source: .paths),
            Command("commit", "提交暂存的更改", [
                Option("--message", "指定提交说明", "-m", values: []), Option("--amend", "修改最近提交"),
                Option("--dry-run", "仅预览"), verbose, help
            ]),
            Command("show", "查看对象详情", [stat, oneline, help]),
            Command("fetch", "获取远程更新", [all, Option("--prune", "清理失效的远程引用", "-p"), verbose, help]),
            Command("pull", "拉取更新", [Option("--rebase", "变基整合"), Option("--ff-only", "仅允许快进"), help]),
            Command("push", "推送提交", [Option("--set-upstream", "设置上游分支", "-u"), Option("--dry-run", "仅预览", "-n"), help])
        ])

        let dockerLogs = Command("logs", "查看容器日志", [
            follow, Option("--tail", "显示末尾行数", "-n", values: choices([("all", "全部日志")])),
            since, Option("--until", "截止时间", values: []), Option("--timestamps", "显示时间戳", "-t"),
            Option("--details", "附加日志元数据"), help
        ])
        let list = [
            all, Option("--filter", "按条件筛选", "-f", values: []),
            Option("--format", "输出格式", values: choices([("json", "JSON 格式"), ("table", "表格格式")])),
            Option("--no-trunc", "不截断输出"), Option("--quiet", "只显示 ID", "-q"), help
        ]
        let docker = Command("docker", "管理容器", [version, help], children: [
            dockerLogs, Command("ps", "列出容器", list), Command("images", "列出镜像", list),
            Command("container", "管理容器", [help], children: [dockerLogs, Command("ls", "列出容器", list)]),
            Command("exec", "在容器中运行命令", [
                Option("--interactive", "保持标准输入", "-i"), Option("--tty", "分配终端", "-t"),
                Option("--workdir", "工作目录", "-w", values: []), help
            ]),
            Command("stats", "查看资源用量", [all, Option("--no-stream", "仅输出一次"), help]),
            Command("inspect", "查看对象详情", [Option("--format", "输出模板", "-f", values: []), help])
        ])
        let yarn = Command("yarn", "项目包管理", [version, help], children: [
            Command("run", "运行项目脚本", [help], source: .scripts),
            Command("install", "安装依赖", [help]), Command("add", "添加依赖", [Option("--dev", "开发依赖", "-D"), help]),
            Command("remove", "移除依赖", [help]), Command("why", "查看依赖来源", [help])
        ])

        let lines = Option("-n", "指定行数", values: [])
        return [
            kubectl, git, docker, yarn,
            Command("cd", "切换目录", [Option("-P", "使用物理路径"), Option("-L", "使用逻辑路径")], source: .directories),
            Command("ls", "列出文件", [
                Option("-l", "显示详细信息"), Option("-a", "包含隐藏文件"), Option("-h", "易读的文件大小"),
                Option("-t", "按修改时间排序"), Option("-R", "递归列出")
            ], source: .paths),
            Command("tail", "查看末尾", [Option("-f", "跟踪新增内容"), lines], source: .paths),
            Command("head", "查看开头", [lines], source: .paths),
            Command("grep", "搜索文本", [
                Option("--ignore-case", "忽略大小写", "-i"), Option("--line-number", "显示行号", "-n"),
                Option("--recursive", "递归搜索", "-r"), Option("--invert-match", "反向匹配", "-v"),
                Option("--files-with-matches", "仅显示文件名", "-l"), help
            ]),
            Command("tar", "处理归档文件", [Option("-t", "列出内容"), Option("-x", "解压文件"),
                                             Option("-f", "指定归档文件", values: []), Option("-v", "显示文件名")])
        ]
    }()
}
