# 终端补全离线规则

应用直接使用随源码提交的 [1,052 个命令名](../../Resources/TerminalCatalog/commands.txt) 和静态规则。普通构建无需安装补全工具，也不从上游拉取规则。Zsh 在加载脚本时读一次命令名清单，升级后新开标签页即可。

[核心规则](../../Resources/TerminalCatalog/rules.json) 与 Swift 内置项覆盖 78 个命令名。扩展规则增加 621 个来自 Carapace 的命令和 353 个来自 Fig 的命令。扩展部分按命令名写入 `extended.jsonl`，`index.json` 记录每条记录的字节偏移和长度。[打包工具](../prepare-terminal.swift)合并内置规则、翻译与继承项，在签名包内生成 `TerminalCatalog/terminal.bin`。应用只需这份二进制、命令名和别名路径清单以及许可证。修改目录后重新构建即可，无需提交生成文件。Rust 负责上下文匹配、Unicode 字符校验、候选筛选、动态参数合并和补入校验。Zsh 始终按原始序号处理动态候选和文件名，负责转义与最终补入。只有选项的命令通常需要输入 `-` 才会显示候选，空参数位置保留给原生补全。

## 路径参数

生成器从 Fig 根命令的位置参数中提取明确的文件或目录类型，跳过混合类型、子命令、动态定义和转发其他命令的参数。`path-overrides.tsv` 记录经核对的上游类型修正，每行是命令名、原始类型和修正类型。若上游类型改变，生成器会要求复核。生成的 [path-commands.txt](../../Resources/TerminalCatalog/path-commands.txt) 只含命令名及 `files` 或 `directories`，不含本机路径。

这份清单只提供参数类型提示。Zsh 还会查询当前会话的可执行程序、函数、别名和补全器注册信息。明确的路径前缀、通用文件补全器和没有专用补全器的本机命令均可触发路径匹配。对目录清单之外且没有静态规则的命令，脚本仅发送候选类型和显示名称，不发送命令行和工作目录。Swift 会排除已识别的子命令、选项值、脚本名和分支位置。

在用户按 Tab 后，Zsh 用独立补全控件收集按字面前缀匹配的文件或目录，通过本机套接字发送至多 64 个显示名称，整帧小于 2 KiB。若当前位置还可使用选项，则同时准备参数页，Shift + Tab 切换。选路径时 AIME 回传选中序号，Zsh 负责核对原行、转义并追加后缀。脚本保留原键位，不重定义 `compadd`，无结果时把 Tab 交还原控件。

## 别名从哪里来

[Zsh 集成脚本](../../Resources/aime-terminal.zsh) 实时查询当前会话的 `aliases`，只沿行首名称逐层查找。生成的 `alias-paths.txt` 只列出命令和子命令的组合，供脚本按需验证固定前缀。它不包含用户别名。定义改变后，脚本会在更新选框和补入前重新检查解析结果。

脚本接受简单命令、已知子命令、开关和形如 `--name=value` 的简单固定选项。固定长选项的等号右侧会替换成占位值。脚本拒绝全局别名、循环、尾随空格、复杂表达式和超出长度或层数限制的定义，不使用 `eval`。Tab 无法匹配时交还原键位。用户手动输入的参数仍受常规敏感信息过滤约束，无法保证所有值都可识别。

## 规则从哪里来

- [carapace-bin v1.8.6](https://github.com/carapace-sh/carapace-bin/releases/tag/v1.8.6) 提供分层子命令、选项、短写、取值方式、可继承选项和部分互斥关系。生成器验证 macOS arm64 归档的 SHA-256，在临时工作目录中使用空白的用户配置导出 YAML，只读入纯数据。上游未导出的动态候选不会进入应用。
- [Fig aef52ac](https://github.com/withfig/autocomplete/tree/aef52acff84c45edde61ae610cc2c964802b9a38) 为核心规则提供指定的静态选项值，包括 HTTP 方法、排序字段和输出样式。扩展规则使用 tree-sitter 从 TypeScript 语法树中提取字面量子命令和选项，跳过动态表达式、导入和生成器。两种提取方式都校验 SHA-256，不执行 TypeScript、命令或项目脚本。仓库 LICENSE 写明 MIT，package.json 标注 ISC。这里取自该提交的源文件，保留了其仓库许可，未引入 npm 包。
- [Swift 内置规则](../../Sources/TerminalCompletionRules.swift) 优先，负责原有中文候选、Git 分支、项目脚本和本地路径。新增规则不授予本地数据访问权限。选框和按键仍由 AIME 与原有 Zsh 脚本协作处理。

## 更新与检查

在 Apple 芯片 Mac 的仓库根目录运行。uv 根据生成脚本中的版本安装 PyYAML 和 tree-sitter 依赖。首次更新需要网络，下载缓存在 `~/Library/Caches/AIME/terminal-catalog/`。

```sh
uv run --python 3.12 scripts/terminal-catalog/generate.py
uv run --python 3.12 scripts/terminal-catalog/generate.py --check
uv run --python 3.12 --with tree-sitter==0.25.2 --with tree-sitter-typescript==0.23.2 python -B scripts/terminal-catalog/fig_static_test.py
python3 -B scripts/terminal-catalog/fig_test.py
python3 -B Tests/TerminalCompletionZshCheck.py
```

修改 `*.zh.tsv` 时按顺序填写完整父命令、子命令名或选项名、中文说明，三列以 Tab 分隔。每一行都要能在对应目录层级找到上游定义。长选项自动带入已有的短写。若 macOS 仅支持短写，就只写短名。工具存在版本差异时，先核对目标版本，再加入条目。添加新命令要检查敏感参数与原生补全回退。

扩展规则的通用说明放在 `common.tsv`，按完整路径核对的说明放在 `priority.tsv`，后者优先。没有匹配译文的候选保留可显示的上游说明。扩展命令至少需要三个不同的非帮助、非版本条目。

升级 Carapace 时同时更新版本、归档校验值并复核许可证。升级 Fig 时重新审查归档和文件摘要、数组位置、翻译和选项适用范围。检查生成的差异与许可文件，一起提交 `Resources/TerminalCatalog`。项目检查脚本会逐项核对核心候选，验证每个命令都能产生可补入的候选，并比较 Zsh 命令清单和 Swift 规则。
