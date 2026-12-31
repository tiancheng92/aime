# AIME 核心回归与性能测试

M01–M12 的算法和历史基线见[统一使用 Rust 后的验收](RustOnly.md)。M13–M19 的按页处理、Rime 调用计数、只读索引与对照结果见[批量调用对照](Batch.md)。构建时 Cargo 按锁文件生成静态库，Swift 通过 [C 接口](../../Engine/CAimeCore/aime_core.h) 调用。每个测试进程都使用独立的临时目录和合成数据。集成驱动不会注册输入源。

[输入引擎和宿主协议](../../Engine/InputEngine.md)说明预编辑状态、候选行号、余码和窗口回调的生命周期。[会话检查](../CompositionBridgeCheck.swift)覆盖分段、光标、原始按键和多会话隔离。试打回归还会模拟光标查询期间的翻页，以及首批恰好填满后继续下移并点击。热输入驱动直接读取宿主的只读候选列表，快照采集放在计时区间外。

分阶段数据、测试边界和复现命令见[多会话内存和输入开销](ResourceUsage.md)、[输入响应、词库与交互复测](PerformanceNext.md)和[候选、输入与个人词库回归](Stages.md)。

设置 `AIME_CANDIDATE_AUDIT=1` 后，检查脚本还会运行 [ResourceUsage](ResourceUsage.swift)。默认构造 1 万条个人词，可用 `AIME_RESOURCE_COUNT` 指定 0 到 50 万条。驱动依次打开 1 个和 5 个读者，记录进程的物理占用、已分配堆内存和累计 CPU 用时。另有两组各 100 次的候选设置读取，核对使用统计、选项和语境学习对退格缓存的影响。

`AIME_CANDIDATE_AUDIT=1 ./scripts/check.sh` 会额外核验句中消歧冷、热缓存和两组专业词库交替切换。已有签名应用时，运行 `./scripts/benchmark-frames.sh` 可测独立测试输入进程与原生、WebKit 窗口的像素变化。需要现成的屏幕录制权限，不会申请权限、录制桌面或保存图像。默认每个窗口 8 轮，`AIME_FRAME_ROUNDS` 范围 1～100。输出依次是宿主、轮次、按键、收到标记消息、行内变化、候选变化、低对比区域达到最终变化量的 85%、有效帧数。各耗时以毫秒计，缺样及不适用项显示 `-`。

可选 `./scripts/benchmark-frames.sh --installed` 只适合已经选中待测 AIME 中文模式的专用测试会话。该模式把测试按键投递到自己的窗口，由系统 IMK 接管，使用当前安装包和当前输入法设置，可能触发正常输入统计或自动建议。失焦或输入源不匹配时终止，不会替换输入法。该模式没有管道标记消息。

## 构建和回归

从仓库根目录运行。构建环境和一键安装命令见[项目说明](../../README.md)，词库更新步骤见[词库维护](../../Engine/Lexicons.md)。

```sh
./scripts/build.sh
./scripts/check.sh
```

检查脚本核对签名包主程序中的核心符号，随后运行 Rust 单元测试、Swift 接口测试、拼音、终端、模型和交互回归。只改了 Rust 时，也可先单独检查核心。

```sh
cargo test --locked --manifest-path Engine/AimeCore/Cargo.toml
cargo clippy --locked --manifest-path Engine/AimeCore/Cargo.toml --all-targets -- -D warnings
```

指定 `AIME_BUILD_ROOT` 可隔离输出。已有同版本、同签名的应用时，下列命令复用它的 Rime、模型与框架，重新打包核心和静态索引，退出后清理临时目录。词频检查需要完整构建在 `.build/engine` 缓存的[万象词库压缩包](../../Engine/Lexicons.md)。缺少这份缓存或需要更新词库时，先运行完整构建。

```sh
(
    set -e
    work=$(mktemp -d)
    trap 'rm -rf "$work"' EXIT
    AIME_BUILD_ROOT="$work" AIME_ENGINE_FROM="$PWD/dist/AIME.app" ./scripts/build.sh
    AIME_BUILD_ROOT="$work" ./scripts/check.sh
)
```

`check.sh` 在退出时清理测试程序和 Rust 测试产物。基准脚本将驱动和测量结果保留在 macOS 当前用户的临时目录，每份仓库按路径独立存放。可在仓库根目录运行以下命令查看位置。系统清理该目录后，需重新构建驱动才能使用 `--run-only`。

```sh
bash -c 'source scripts/core-build.sh && aime_benchmark_root'
```

## 集成测试

```sh
./scripts/benchmark-integration.sh dist/AIME.app --build-only
AIME_BENCH_ROUNDS=3 ./scripts/benchmark-integration.sh dist/AIME.app --run-only
AIME_SOAK_SECONDS=1800 AIME_IDLE_SECONDS=600 ./scripts/benchmark-integration.sh dist/AIME.app --soak
```

不带参数时使用 `dist/AIME.app`，构建驱动并运行 10 轮。输出在基准目录的 `integration/run-*` 下。每一轮都核对逐键候选、注音、剩余输入、模拟宿主选区、上下文重排、模型解码和 MCP 握手。首屏在模型加载期间保持当前顺序，后台就绪时间单独记录。模拟宿主使用透明候选窗，不测量显示器出帧。

可将 `AIME_BENCH_REFERENCE` 指向一次已验收运行的结果目录，逐项对照其中的 `*-reference.json`。旧版基准不需要重新编译。对照时应保持词库和模型版本相同。MCP 握手包含应用版本。跨版本对照时，先按两个应用的 `Info.plist` 核实版本，仅在临时对照目录里更新 `mcp-reference.json` 的 `result.serverInfo.version` 预期值。更换模型前也需核对 [知意分词](../CoreParity/TokenizerCases.swift) 中与词表相关的固定摘要。单轮计时只用于定位明显异常。

`summary.json` 的 `warm_first` 单列每串的首键，`warm_continuation` 统计其余字母键。两组由同一轮 `warm` 的预编辑范围拆出，计时截至宿主同步处理返回。进程启动后的首键、窗口首帧和淡入对比度需要另测。

## 模块测试

```sh
./scripts/benchmark-core.sh --preedit
AIME_LARGE_PERSONAL=1 ./scripts/benchmark-core.sh --personal
./scripts/benchmark-core.sh --personal-typing
./scripts/benchmark-core.sh --terminal --build-only
AIME_BENCH_ROUNDS=3 ./scripts/benchmark-core.sh --terminal --run-only
```

默认执行一次，使用 `AIME_BENCH_APP` 指定其他包。结果写入基准目录的 `modules/<模块>/run-*`，包含驱动校验值、输入输出对照和各项耗时。模块测试与集成测试都校验复用的驱动是否对应当前代码和应用。

| 模块 | 参数 | 覆盖范围 |
| --- | --- | --- |
| [预编辑会话](CorePreedit.swift) | `--preedit` | Swift 调用 Rust，连续输入 11 键、重置，以及分段选词后移动和撤销 |
| [M01](M01.md) | `--typo` | 错拼匹配与连续输入 |
| [M02](M02.md) | `--spelling` | 音节边界、完整拼音切分和模糊音归一 |
| [M03](M03.md) | `--shuangpin` | 小鹤、微软、搜狗双拼 |
| [M04](M04.md) | `--hints` | 读音匹配与纠错提示 |
| [M05](M05.md) | `--personal`、`--personal-typing` | 0 至 10 万词索引、可选 50 万词、50,001 词连续输入 |
| [M06](M06.md) | `--abbr` | 简拼、尾词和学习后的排序 |
| [M07](M07.md) | `--rerank` | 重排、模型冷启动与选词 |
| [M08](M08.md) | `--tokenizer` | Unicode 分词、词表与模型评分 |
| [M09](M09.md) | 历史记录 | 旧模型的 N-Gram 查表，已由 [VimeML](VimeML.md) 替换 |
| [M10](M10.md) | `--beam` | 固定分数、真实模型搜索重放与解码 |
| [M11](M11.md) | `--terminal` | 预编译命令目录和路径规则 |
| [M12](M12.md) | `--completion` | 动态参数、候选去重、筛选与补入 |

`--preedit` 与应用一样启用 Swift 全模块优化。每项先预热 1,000 次，再测 10 批，每批 20,000 次。结果中的 `median_ns_per_sequence` 表示完成一整段操作的中位耗时，单位为纳秒。它不含 Rime 查词、IMK 通信或绘制时间。

表中链接、[集成对照](Integration.md)、[全量词库预编译](CompiledLexicons.md)和[早期模糊音对照](FuzzyStartup.md)记录迁移各阶段的实测数据。历史报告中混合构建、纯 Swift 和逐模块开关仅用于解释当时的对照组。
