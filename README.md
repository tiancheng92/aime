<div align="center">

<img src="docs/assets/logo.png" alt="AIME Logo" width="112" />

# AIME

**面向 Apple Silicon Mac 的原生 Swift 6 中英文智能输入法**

离线 **万象大词库 + 万象 LTS 语法模型 + 知意 CoreML 神经网络引擎上下文重排**，兼得传统拼音的毫秒级离线手感与类似 **[UnimeType](https://unimetype.com)** 的「英文模式无干扰直输 → 一键原地整句转换」双语混输体验。

![macOS 14+](https://img.shields.io/badge/macOS-14%2B%20Apple%20Silicon-0071e3?style=flat-square&logo=apple)
![Swift 6](https://img.shields.io/badge/Swift-6-F05138?style=flat-square&logo=swift&logoColor=white)
![CoreML ANE](https://img.shields.io/badge/CoreML-ANE%200.43ms-34c759?style=flat-square)
![librime 1.18](https://img.shields.io/badge/librime-1.18%20%2B%20万象-5856d6?style=flat-square)
![MCP Built-in](https://img.shields.io/badge/MCP-Built--in%20stdio-0ea5e9?style=flat-square)

<p>
  <a href="#一离线中文引擎与上下文神经重排">离线中文引擎</a> ·
  <a href="#二英文模式转换与-ai-动作菜单参考-unimetype-范式">英文模式转换</a> ·
  <a href="#三屏蔽原生-abc-切换与按应用--浏览器域名自动切中英文">防切 ABC 与智能规则</a> ·
  <a href="#四内置-mcp-入口ai-agent-一键造词与导入">MCP 接入</a> ·
  <a href="#五双槽位手势与快捷键系统">快捷键与手势</a> ·
  <a href="#六ai-服务语音听写与可视化使用统计">AI 服务与统计</a> ·
  <a href="#八构建测试与安装">构建与安装</a>
</p>

<img src="docs/assets/demo-typing.gif" alt="AIME 试打界面动态演示：中文上下文神经重排与英文模式一键转换" width="760" />

*▲ 真实试打界面录制：前半段演示「请检查数学 + `gongshi` → **公式**」「请核对学校 + `gongshi` → **公示**」离线上下文重排；后半段演示英文模式直输 `wo gang push le new build, mingtian kan xia metrics` 后一键原地转换。*

</div>

---

## 为什么做 AIME？

日常在 macOS 上写代码、记笔记、聊工作时，中文输入法常面临两难：

1. **传统离线拼音不看上文**：词库再大，也不知道前一句写的是「数学题」还是「学校通知」，遇到 `gongshi`（公式/公示）、`tashuo`（他说/她说）或专业混输词总要手动翻选。
2. **中英高频混打切来切去太打断**：像 **[UnimeType](https://unimetype.com)** 所指出的，在终端、IDE、Vim 或技术文档中，传统输入法的预编辑（Preedit）缓冲区与候选窗容易吞掉英文单词或与快捷键冲突。

**AIME 把两条路线融进了同一个原生输入法里**：

- **中文模式（离线毫秒级精排）**：内置 **万象 Base `v18.2.4`（173 万词条）** + **万象 LTS 语法模型** + **知意 `zhen-feather-1127` CoreML 上下文重排器（仅 31 MB，跑在 Apple 神经网络引擎上 p50 仅 0.43 ms）**，日常打字完全离线、零云端依赖、启动即用；支持 **全拼** 与 **小鹤 / 微软 / 搜狗双拼**，共用同一套词库、词频与个人词库。
- **英文模式（UnimeType 风格直输转换）**：保持标准纯 ASCII 直输、无候选框干扰；写完一整句中英混输拼音草稿后，轻按转换键即可原地转成自然中文并自动脱敏保留英文、代码、命令与路径，支持连续换词与一键撤销。
- **单一输入源常驻 + 场景自动切换**：原生屏蔽对 macOS 自带 **ABC** 输入法的误切换，**锁屏/休眠唤醒与开机重启登录后自动切回 AIME**；并可按 **应用（Bundle ID）** 与 **浏览器地址栏 / 网站域名** 自动决定中英文输入状态。
- **内置 MCP 服务端与可视化统计**：二进制自带 `AIME --mcp` 入口，直接让 Claude Code / Codex / Cursor / Antigravity 为你整理并热导入专业词库；内置 14 天可交互趋势图与一键 2× 分享图导出。

---

## 一、离线中文引擎与上下文神经重排

AIME 的每一次中文击键都沿着一条严格控制延迟的本地流水线运行（实测 380 次含上下文重排的热输入端到端 **p95 = 6.07 ms**，远低于单帧 16.7 ms 预算）。

<table>
  <tr>
    <td width="50%" align="center">
      <img src="docs/assets/trial-context-rerank.png" alt="离线上下文神经重排实拍" />
      <br />
      <sub><b>离线上下文神经重排</b>：读取光标前文「请核对学校」，知意 CoreML 将 <code>gongshi</code> 首位实时重排为「公示」</sub>
    </td>
    <td width="50%" align="center">
      <img src="docs/assets/trial-expanded-grid.png" alt="非线性弹簧动画与网格展开实拍" />
      <br />
      <sub><b>非线性弹簧动画与网格展开</b>：按 <code>=</code> 平滑展开多行候选网格，<code>-</code> 或 <code>Esc</code> 收起</sub>
    </td>
  </tr>
</table>

<div align="center">
  <img src="docs/assets/settings-pinyin.png" alt="拼音与词库设置界面实拍" width="680" />
  <br />
  <sub><b>拼音与词库设置</b>：输入方案（全拼 / 三种双拼）、万象词库、上下文神经重排开关、Emoji 联想、54 组专业词库、11 组双向模糊音与个人词库管理</sub>
</div>

### 完整输入流水线（从按键、候选排序到上屏）

```mermaid
flowchart TD
    A["用户按键 (IMK / 试打编辑区)"] --> B["PinyinComposition.handle()<br/>模式判定 & 快捷键 / 双槽位手势分流"]
    B -->|英文模式| E["直输纯 ASCII（无候选窗干扰）<br/>EnglishInputCounter 追踪连续片段"]
    B -->|扩展前缀| X["快捷扩展模式<br/>u 部件拆字 / v 大写与算式 / rq·sj·xq"]
    B -->|中文拼音组字| C["首字起字时一次性读取光标前文<br/>CompositionTarget.anchor() → initialContext"]

    C --> D["PinyinEngine.candidates(input, limit, context)"]

    subgraph GEN["1. 多路离线候选生成（热查询 p95 < 0.3 ms）"]
        G1["个人词库内存索引 PersonalWordIndex<br/>O(1) 精确 / 模糊匹配 + 长句前缀组合"]
        G2["54 组专业领域词库 domain-lexicons.sqlite3<br/>含中英混合术语（如 HTTP状态码 / Wi-Fi密码）"]
        G3["librime 1.18 + 万象词库 v18.2.4 (173 万词条)<br/>+ 万象 LTS 语法模型 (librime-octagram)<br/>+ 手滑转置纠错 + 动态编译模糊音 prism"]
        G4["melt_eng 英文词库<br/>英文前缀补全与大小写保留"]
    end

    D --> G1 & G2 & G3 & G4
    G1 & G2 & G3 & G4 --> M["候选去重与分层合并<br/>保留各自来源标记与 Rime 原始索引"]

    M --> R{"2. 知意 CoreML 神经重排门控<br/>applyNeuralRerank()"}
    R -->|关闭 / 纯英文大小写 / 无上文短词| K["保持万象与用户调频原序"]
    R -->|满足门控（≥2 条覆盖全键的 Rime 中文候选）| N["ZhiyiReranker.mlmodelc (Apple ANE/GPU)<br/>32k Unigram 分词 → mmap PQ16 哈希记忆表<br/>→ 8 层 ModernBERT 整页打分（p50 0.43 ms）"]
    N --> F["融合万象排位先验：score = logit - 0.35 × rank<br/>原地重排 Rime 槽位（绝不覆盖个人词 / 专业词 / 精确全拼保护）"]

    K --> UI
    F --> UI

    subgraph VIEW["3. 候选窗渲染与可选 AI 增强"]
        UI["附加日期展开 / Emoji 联想<br/>首屏惰性取前 18 条，翻页或展开时加载至 90 条"]
        UI --> WIN["CandidateWindow 玻璃悬浮窗<br/>非线性弹簧选中滑块 + 流畅尺寸过渡"]
        UI -. "满足长度与停顿去抖 / 手动触发" .-> AI["可选云端 AI 整句联想<br/>异步附在候选条下方（Tab 接受 / Esc 收起）"]
    end

    WIN --> PICK["4. 选择与上屏<br/>空格 / 1–9 / 点击 / [ ] 以词定字 / 分段确认 / ↩ 原样"]
    PICK -->|尚有剩余拼音| SEG["记录已选分段 converted<br/>自动拼入下段重排上下文，继续组字"]
    SEG --> D
    PICK -->|整段确认上屏| COMMIT["写入宿主编辑器 (IMK / TrialTextView)"]
    COMMIT --> LEARN["后台学习与统计<br/>更新 Rime 动态词频 + 自动收词查重 (system-words.sqlite3)"]
```

### 候选生成、排序与防冲突门控要点

- **上游生成（万象词库 + 万象 LTS 语法模型）**：内置 `zi`、`jichu`、`cuoyin`、`duoyin`、`diming`、`mingren`、`yiren` 全部 7 张官方词表（**1,735,603 词条 / 416 音节**）与 366 MB `librime-octagram` 语法模型，负责超高召回率与无上文基础排序。
- **下游精排（知意 `zhen-feather-1127` CoreML，31 MB）**：读取光标前最多 **128 token 上下文 + 当前拼音音节单元**，在 Apple Silicon 神经网络引擎上一次前向给整页候选打分（**p50 0.43 ms**），专门补齐 Rime 看不到上文的短板。
- **四道防冲突门控**：
  1. **只比覆盖全键的候选**：不拿短前缀词与整句混排；
  2. **高优先词永不被顶掉**：个人词库、已勾选的 54 组专业领域词库固定在原高优先槽位；
  3. **尊重模糊音精确优先**：未勾选「允许高频模糊词置顶」时，模糊音候选不越过精确全拼首项；
  4. **温和融合与无上文保守策略**：有上文时叠加 `-0.35 × rank` 万象排位先验；无上文时跳过短词以保护 Rime 用户调频习惯。
- **快捷扩展与防污染收词**：内置 `u` 部件拆字（`umumumu → 森 sēn`）、`v` 中文/金融大写与算式计算（`v(12+34)*5`）、`rq`/`sj`/`xq` 日期时间星期、`[`/`]` 以词定字；自动收词前查重 173 万系统词索引 `system-words.sqlite3`，确认满门槛（默认 3 次）再沉淀进个人词库。
- **个人词编码取自词条本身**：不论按键是半拼（`nih`）、简拼、打反顺序还是双拼，个人词库一律记录词条的标准全拼；多音字优先采用万象词组读音（`重排模型 → chongpaimoxing`），只有你打的读音同样被词典收录时才保留（`卡住了吗` 打 `kazhulema` 记 `ka`）。升级后首次输入时会自动把旧版本按键原样记录的编码一次性修正并合并重复项。
- **拼错提示**：错音、按键误触或模糊音命中候选时，在候选旁标注带声调的正确拼音（如 `角色 jué sè`），标准全拼、简拼、补全尾音与输入中途的前缀均不提示，可在设置中关闭。

### 双拼（小鹤 / 微软 / 搜狗）

在「设置 → 拼音与词库 → 输入方案」中切换，即时生效、无需重新部署：

- **复用万象方案**：构建时由 `scripts/prepare-shuangpin.py` 从万象 Base 的 `wanxiang_algebra.yaml` 生成三种双拼的 Rime 方案与 prism，与全拼共用同一份万象词库和 Rime 用户词频（`ai_pinyin_wanxiang`）。
- **个人词库互通**：个人词与专业词按全拼编码存储，双拼输入先解码为全拼再查询，在任一方案中收录的词在其他方案中都能直接打出。
- **手滑纠错**：两个键打反顺序（如小鹤 `inhc` → 你好）自动纠正，并配合拼错提示标出正确读音；模糊音规则先作用于全拼再转为双拼键位，同样可用。
- **分号键**：微软 / 搜狗双拼中 `;` 代表韵母 `ing`，仅在单独一个声母键之后生效（`x;` → 行），其余位置仍是中文分号。
- **自动关闭的全拼专属功能**：双拼下 `v` / `u` 是声母键，`rq` 等也是普通编码，因此 V 模式、U 拆字与日期缩写自动关闭；AI 整句建议会收到解码后的全拼。候选框预编辑区显示原始按键。

---

## 二、英文模式转换与 AI 动作菜单（参考 UnimeType 范式）

受 **[UnimeType](https://unimetype.com)** 「免切换直输 + 一键转换」理念启发，AIME 在**英文模式**下提供无干扰草稿输入与原地整句转换，同时提供双模式就地 AI 动作菜单（转换 / 润色 / 解释 / 双向翻译）。

<div align="center">

<img src="docs/assets/demo-english-convert.gif" alt="英文模式无干扰直输、脱敏转换、换词与恢复原文动态演示" width="760" />

*▲ 英文模式转换完整交互实拍：① 纯 ASCII 无干扰直输含行内代码的双语草稿 → ② 轻按 `中/英` 脱敏保护 `` `git status` `` 并原地转换 → ③ 再按 `中/英` 秒切换词（`看下` → `查看一下`）→ ④ 动作菜单 `5`（或 `⌥Esc`）一键恢复原文。*

</div>

<table>
  <tr>
    <td width="33%" align="center">
      <img src="docs/assets/trial-action-menu.png" alt="双模式动作菜单实拍" />
      <br />
      <sub><b>动作菜单</b>（默认 <code>⌥⌘空格</code>，亦可加绑双按 <code>中/英</code>）：中英文下就地触发「1 转换 / 2 润色 / 3 解释 / 4 翻译」</sub>
    </td>
    <td width="33%" align="center">
      <img src="docs/assets/trial-explain.png" alt="AI 解释只读卡片实拍" />
      <br />
      <sub><b>AI 解释</b>（<code>3</code>）：选中术语 <code>idempotent</code> 弹出只读解释卡片，<code>↩</code> 复制、<code>Esc</code> 关闭</sub>
    </td>
    <td width="33%" align="center">
      <img src="docs/assets/trial-translate.png" alt="AI 双向翻译预览卡片实拍" />
      <br />
      <sub><b>AI 双向翻译</b>（<code>4</code>）：就地预览译文，支持一键切换方向、<code>↩</code> 替换原文或 <code>Esc</code> 取消</sub>
    </td>
  </tr>
</table>

> [!TIP]
> **英文模式直输转换示例**
>
> 在英文模式下直接键入（无任何候选框弹出）：
> ```text
> wo gang push le new build, yong `git status` kan xia metrics
> ```
> 轻按一次 **`中/英`** 键（或打开动作菜单选 `1 转换`），本机先将行内代码 `` `git status` `` 替换为随机盐占位符再发送，原地变为：
> ```text
> 我刚 push 了 new build，用 `git status` 看下 metrics
> ```

### 英文模式转换实现链路

```mermaid
flowchart TD
    S1["1. 英文模式纯 ASCII 直输<br/>无 Preedit、无候选框、零终端 / 快捷键冲突"] --> S2["EnglishInputCounter 监听连续键入<br/>跟踪退格修正并通过 noteInsertion 记录 recent 区间"]
    S2 --> S3["2. 一键触发转换<br/>轻按 中/英 键 (directConvert) 或 动作菜单 → 1"]

    S3 --> S4["3. 源区间智能定位与上下文采集"]
    S4 --> S4a{"当前是否有文本选区？"}
    S4a -->|有选区| SRC1["转换选中范围"]
    S4a -->|无选区且光标在刚输入末尾| SRC2["优先采用 recentSource 连续输入片段"]
    S4a -->|否则| SRC3["通过 IMK / AX 自动提取光标前当前句<br/>actionSource(.precedingSentence)"]
    SRC1 & SRC2 & SRC3 --> CTX["附带前文 256 字 (before) 与后文 128 字 (after)"]

    CTX --> P["4. 本机零泄漏保护 AITextProtection<br/>使用本次随机 UUID 盐值替换为 ⟦P&lt;uuid&gt;:n⟧"]
    P --> PDetail["自动脱敏保护：<br/>• 围栏 / 行内代码、驼峰与下划线标识符<br/>• URL（含 query 参数）、文件路径、CLI 命令<br/>• 私钥块、Bearer / API Key / 密码凭据<br/>（跨选区边界或围栏残缺时本机直接中止）"]

    PDetail --> H["5. 本地习惯注入与缓存友好构造<br/>PinyinLexicon.conversionHints + NSSpellChecker"]
    H --> HDetail["注入 fixedForms / personalForms / 多音 readings<br/>固定字段置于 excluding 之前以命中服务端 Prefix Cache"]

    HDetail --> LLM["6. AIService.convertTextCandidates()<br/>要求输出严格对齐原文的分段 JSON"]
    LLM --> V["7. 严格防幻觉与逐段校验"]
    V --> VDetail["• 全部 source 拼接须与原文逐字节一致（否则自动纠错重试 1 次）<br/>• 还原全部 ⟦P...⟧ 占位符，确保代码 / 网址 / 凭据一字不改<br/>• hasUnspelledSuffix 与长度校验，拒绝模型凭空扩写"]

    VDetail --> APPLY["8. 原地替换与后续闭环 EditorActionMenu.apply()"]
    APPLY --> C1["再按一次转换键 → 换词<br/>首批多候选存入 round.remaining 本地秒切；耗尽后带 excluding 续拉"]
    APPLY --> C2["按 ⌥Esc → 一步恢复转换前原文"]
    APPLY --> C3["若用户原地手动微调某词 → observeCorrection()<br/>1 秒后自动差分学习 recordAICorrection，后续优先采用"]
```

### 与 UnimeType 的异同对比

| 维度 | UnimeType | AIME |
| :--- | :--- | :--- |
| **英文模式无干扰混输 → 一键原地转换** | 核心交互范式（先打拉丁草稿，按转换键原地替换） | 完整支持：英文模式纯 ASCII 直输，轻按 `中/英` 键原地转换、再按秒切换词、`⌥Esc` 撤销 |
| **传统中文模式离线实时打字** | 无传统候选窗（纯延迟转换流） | **同时内置完整离线中文引擎**：万象词库 + 万象 LTS + 知意 CoreML（p95 6.07 ms），日常中文无需联网、零等待 |
| **代码 / 凭据隐私保护** | 依靠模型遵循或本地自托管模型 | **本机正则 + 滑动窗口强制脱敏（`AITextProtection`）**：发往云端前将代码、命令、路径、密钥替换为随机盐占位符，回传后本机还原 |
| **原地微调自学习** | 静态模型推理 | 转换后若手动改字，`observeCorrection` 自动捕获并写入 `ai_word_forms`，下次转换优先沿用你的个人写法 |
| **辅助动作与听写** | 聚焦转写 | 额外内置动作菜单（转换 / 润色 / 解释 / 双向翻译）与长按地球键语音听写（本机 / 云端双路由） |

---

## 三、屏蔽原生 ABC 切换与按应用 / 浏览器域名自动切中英文

macOS 第三方输入法长期存在两个系统级痛点：一是按 `中/英`（Caps Lock）或经过锁屏、休眠、重启后，系统频繁强行切回原生 **ABC** 输入法；二是切换终端、IDE、聊天工具或浏览器不同网站时总要反复手动切中英文。

<div align="center">
  <img src="docs/assets/settings-input.png" alt="输入与系统集成设置界面实拍" width="680" />
  <br />
  <sub><b>输入与系统集成</b>：自动补全成对括号/引号、候选数调节、生僻字字体安装引导、「登录后自动选用 AIME」与辅助功能权限状态</sub>
</div>

<table>
  <tr>
    <td width="50%" align="center">
      <img src="docs/assets/settings-app-rules.png" alt="按应用设置界面实拍" />
      <br />
      <sub><b>按应用自动切中英文</b>：全局默认模式 + 按 Bundle ID 为终端、Ghostty、Safari、微信等分别指定默认语言</sub>
    </td>
    <td width="50%" align="center">
      <img src="docs/assets/settings-browser-rules.png" alt="浏览器地址栏与域名规则界面实拍" />
      <br />
      <sub><b>浏览器地址栏与域名规则</b>：Chrome / Safari 地址栏独立模式 + 精确域名 / 正则表达式有序匹配</sub>
    </td>
  </tr>
</table>

### 1. 屏蔽对原生 ABC 输入法的切换（休眠 / 锁屏 / 重启主动切回）

- **单输入源承载中英双模**：AIME 内部已完整包含「中文拼音」与「纯 ASCII 英文直输」两种状态，日常无需在系统输入源列表里切到原生 ABC。
- **HID 层接管 `中/英`（Caps Lock），阻止系统切回 ABC**：当 AIME 处于激活状态且启用 `中/英` 键手势时，`CapsLockMapping` 仅在本次开机期间按键盘设备将物理 Caps Lock 映射为 `F20` 交由 AIME 处理（切出 AIME 或进程退出时自动无损恢复原键盘映射），彻底避免误按 `中/英` 被 macOS 切走至原生 ABC。
- **休眠 / 锁屏解锁后主动切回 AIME**：`UnlockInputSourceMonitor` 监听 `com.apple.screenIsLocked` / `com.apple.screenIsUnlocked`，等待桌面会话就绪且键盘焦点真正回到前台应用（非 `loginwindow`、非安全输入）后，通过 `FocusedInputSourceSelection` 向目标应用的 TSM 通道（`com.apple.tsm.portname`，兼容回退 `TISSelectInputSource`）主动切回 AIME；若解锁后用户主动手动切源，则尊重用户操作绝不抢占。
- **开机重启 / 登录后自动选用 AIME**：在「设置 → 输入 → 登录后自动选用 AIME」中启用内置 `SMAppService` 登录项（`--select-at-login`），开机或重新登录后自动切回 AIME。
- **兼容浮窗 / 辅助应用焦点**：结合 `CPSGetKeyFocusProcess` 检测实际键盘焦点进程，确保 Raycast、桌宠浮窗等 `LSUIElement` 应用的输入与上下文辅助同样顺畅。

### 2. 按应用 & 按浏览器域名自动决定中英文输入

> [!NOTE]
> **四层输入模式优先级**（进入新应用、切换网站或进出地址栏时自动清除上次临时手动覆盖）：
>
> `本次临时手动切换（⌥E）` **>** `浏览器规则（地址栏 / 网站域名）` **>** `按应用例外（Bundle ID）` **>** `全局默认输入状态（中文拼音 / 英文直输）`

- **按应用例外（`AppRulesPane`）**：设定全局默认模式（如默认中文），再按 `.app` 的 `Bundle ID` 为终端、Ghostty、IDE、文档或聊天软件逐一指定默认「中文」或「英文」。
- **浏览器地址栏 & 网站域名规则（`BrowserFocus` + `BrowserRulesPane`）**：
  - 原生支持 **Safari / Safari Technology Preview** 与 **Google Chrome（含 Beta / Dev / Canary）**；授权「辅助功能」后在后台队列异步读取 AX 树与文档 URL，零主线程阻塞。
  - **地址栏独立模式**：聚焦地址栏自动切英文输网址，切回正文自动恢复。
  - **精确域名 & 域名正则有序匹配**：支持如 `github.com` 与 `(^|\.)stackoverflow\.com$`，按列表从上到下命中首条即生效。

---

## 四、内置 MCP 入口：AI Agent 一键造词与导入

AIME 二进制文件原生内置 **stdio MCP（Model Context Protocol）服务端**（`AIME --mcp`），无需额外安装 Python/Node 运行时或常驻后台服务。你可以在 **Claude Code、Codex、Cursor、Antigravity** 等支持 MCP 的 AI Agent 中直接接入 AIME，让 AI 为你一键整理并导入任意垂直领域词库（例如《暗黑破坏神 4》神话暗金装备名、行业术语、内部项目代号），**写入后输入法立即热生效，无需重启**。

<div align="center">
  <img src="docs/assets/settings-mcp.png" alt="MCP 接入设置界面实拍" width="680" />
  <br />
  <sub><b>MCP 接入配置页</b>：展示本机 stdio 入口命令、一键自检 MCP 状态、按客户端一键复制 CLI/JSON/TOML 配置与 AI 造词示例提示词</sub>
</div>

### 终端一键注册示例

```sh
# Claude Code
claude mcp add aime -- "$HOME/Library/Input Methods/AIME.app/Contents/MacOS/AIME" --mcp

# Codex CLI
codex mcp add aime -- "$HOME/Library/Input Methods/AIME.app/Contents/MacOS/AIME" --mcp
```

### 内置 MCP 能力清单（6 个 Tools + 1 个 Prompt）

| 类型 | 名称 | 功能说明 |
| :--- | :--- | :--- |
| Tool | `import_words` | 批量导入结构化词条或 TSV 文本；省略拼音时自动生成无声调小写拼音（`ü → v`），支持去重、调权与 `dry_run` 预览 |
| Tool | `list_personal_words` | 分页检索、浏览已收录及「学习中」的个人词条 |
| Tool | `remove_words` | 按词条 / 拼音编码批量清理个人词库 |
| Tool | `get_lexicon_info` | 查看当前 AIME 版本号、个人词库规模与已启用的专业词库概览 |
| Tool | `list_domain_lexicons` | 列出全部 54 组内置专业领域词库及其启用状态 |
| Tool | `set_domain_lexicon` | 按领域 ID 开启或关闭指定内置专业词库 |
| Prompt | `build_domain_lexicon` | 输入主题（如「暗黑破坏神 4」），引导 AI Agent 自动整理术语、核对拼音并调用 `import_words` 导入 |

---

## 五、双槽位手势与快捷键系统

AIME 将高频触发动作统一归入「快捷手势」，并为每个手势动作提供 **最多两条独立键位（按键 1 / 按键 2）** 及精准的触发方式约束：

- **听写**：仅允许 **长按**（默认 `地球键（Fn）`，可增配第二条长按按键），松手即上屏。
- **直接转换／换词** 与 **动作菜单**：支持 **单按** 与 **双按**，各自允许配置两条按键——例如为「动作菜单」同时绑定 **按键 1：单按 `⌥⌘空格`** 与 **按键 2：双按 `中/英`**，满足不同手指习惯；仅绑定单按的组合键按下即响应、零释放延迟。
- **输入与候选**：已将 **接受 AI 建议（`Tab`）** 合并至「输入与候选」分组，结构更紧凑直观。

<div align="center">
  <img src="docs/assets/settings-shortcuts.png" alt="快捷键与双槽位手势设置界面实拍" width="680" />
  <br />
  <sub><b>快捷键与双槽位手势设置</b>：直接转换／换词与动作菜单支持单按 / 双按双键位，听写锁定仅长按，「接受 AI 建议」归入输入与候选</sub>
</div>

### 默认快捷键一览

| 场景 | 按键与说明 |
| :--- | :--- |
| 选择候选 | 单行：`↑` / `↓` 选词；首项且光标在拼写末尾时 `→` 选词、`←` 回到首项后按音节左移；`⌥←` / `⌥→` 按字符微调光标。 |
| 展开 / 收起网格 | `=` 展开候选网格并逐行下移，`-` 逐行上移或在首行收起，`Esc` 收起；展开时支持方向键自由移动。 |
| 选词与上屏 | `空格` 确认当前候选，`1–9` 或鼠标点击直选，`[` / `]` 以词定字，`↩` 原样上屏原始拼写，`Tab` 接受 AI 建议。 |
| 中英文切换 | `⌥E` 临时切换中英文（可在设置中自定义，支持绑定 `⌘空格` 等组合键）。 |
| 直接转换／换词（双槽位，单按/双按） | 默认按键 1 轻按 `中/英`：拼音组字中触发 AI 整句建议；**英文模式或已上屏时原地整句转换**，再按秒切换词。 |
| 动作菜单（双槽位，单按/双按） | 默认按键 1 单按 `⌥⌘空格`（可在按键 2 加绑如双按 `中/英`）：打开「1 转换 / 2 润色 / 3 解释 / 4 翻译」，`⌥Esc` 恢复原文。 |
| 语音听写（双槽位，仅长按） | 默认按键 1 长按 `地球键（Fn）` 开始说话，松手立即上屏并自动润色；支持在按键 2 增加备用长按快捷键。 |
| 扩展输入（仅全拼） | `u` + 部件拼音拆字；`v` + 数字/算式转大写或计算；`rq` / `sj` / `xq` 展开日期、时间、星期。 |

---

## 六、AI 服务、语音听写与可视化使用统计

AIME 的全部核心打字功能完全离线可用；当你按需接入 AI 服务后，可在统一设置窗内管理模型接口、听写路由与每日成本统计：

<table>
  <tr>
    <td width="50%" align="center">
      <img src="docs/assets/settings-ai.png" alt="AI 服务与语音听写设置实拍" />
      <br />
      <sub><b>AI 服务与听写配置</b>：支持 DeepSeek 与任意 OpenAI 兼容接口（自动拉取可用模型）、触发阈值 / 停顿去抖、双向翻译语言与 Apple 设备端 / 云端语音听写</sub>
    </td>
    <td width="50%" align="center">
      <img src="docs/assets/settings-usage.png" alt="可视化使用统计与导出图实拍" />
      <br />
      <sub><b>可视化使用统计</b>：今日 / 近 7 天 / 近 30 天 / 全部 KPI 磁贴、14 天可交互渐变柱状图（字数 / Token / 费用）、本地与服务端缓存命中率进度条、一键导出 2× Retina 统计图</sub>
    </td>
  </tr>
</table>

- **双模型服务与高缓存命中**：支持 **DeepSeek** 与任意 **OpenAI 兼容接口**（如 OpenRouter），通过稳定 JSON 前缀最大化命中服务端 Prompt Cache 显著降低调用费用。
- **双路由语音听写**：实时波形浮窗反馈，支持 **Apple 设备端离线识别** 与 **云端转写**（云端异常时同一段录音自动无缝回退本机识别），松手立即上屏并异步润色。
- **直观可出图的使用统计**：4 张等宽 KPI 磁贴 + 14 天趋势柱状图（含日均虚线、峰值标注、点击柱条与明细表双向联动）+ 本地/服务端缓存命中进度条，并支持一键 **「导出图…」** 生成 2× 高清 PNG 分享卡片。
- **实时版本号显示**：系统输入法菜单栏「设置…」下方实时显示当前运行版本号（如 `版本 0.5.0 (40)`），便于快速确认升级状态。

---

## 七、实测性能指标（Apple Silicon）

| 指标 | 实测结果 | 说明 |
| :--- | :---: | :--- |
| 离线词库热查询（90 候选） | **p95 0.28 ms** | 万象 173 万词条 + 万象 LTS 语法模型 |
| 知意 CoreML 神经上下文重排 | **p50 0.43 ms / p95 0.52 ms** | 纯 Swift 分词 + `mmap` PQ16 哈希 + ANE 推理（`L=64` 0.57 ms，`L=128` 1.53 ms） |
| 含实时神经重排端到端按键响应 | **p95 6.07 ms** | 380 次热输入（按键分发 → 万象 → 知意 CoreML → 候选窗渲染） |
| 2,000 条个人词库长句查询 | **3.56 ms** | `PersonalWordIndex` 内存索引 + `PRAGMA data_version` 跨连接同步 |
| 知意神经重排总占用体积 | **31 MB** | `ZhiyiReranker.mlmodelc` (15 MB) + `zhiyi_ngram.bin` (15 MB) + `zhiyi_vocab.json` (960 KB) |

---

## 八、构建、测试与安装

**环境要求**：Apple Silicon Mac、macOS 14+、Xcode（提供 `coremlc`）及 Command Line Tools、[`uv`](https://docs.astral.sh/uv/)（首次构建自动创建隔离 Python 环境转换 CoreML，后续命中本地 SHA-256 缓存无需重复转换）。

```sh
# 1. 构建并签名 dist/AIME.app（Swift 6 严格并发模式，零警告；首次会下载并校验固定 SHA-256 的词库与模型）
./scripts/build.sh

# 2. 运行全部 16 项离线自动化测试（含知意 CoreML 上下文消歧、MCP 协议、双槽位手势、设置窗与试打端到端验收）
./scripts/check.sh

# 3. 覆盖安装到 ~/Library/Input Methods/AIME.app 并平滑重启输入法进程
./scripts/install.sh
```

- **本机隔离试打**：双击根目录的 [试打.command](试打.command) 即可立即打开试打窗口体验，不影响当前系统输入法。
- **启用系统输入源**：首次安装后前往「系统设置 → 键盘 → 文字输入 → 编辑 → ＋」添加 **AIME**；若暂未出现，注销重新登录后再次添加。
- **本机数据目录**：
  - 设置、个人词库、AI 纠错记忆与每日统计：`~/Library/Application Support/AIME/settings.sqlite3`
  - Rime 动态词频与模糊音缓存：`~/Library/Application Support/AIME/Rime/`
- **宿主机联调测试**（启用 AIME 输入源后可选）：`./scripts/check.sh --host`

---

## 开源许可与致谢

本项目打包的全部第三方引擎、插件、词库与模型的完整版本、校验和与许可声明见 [Engine/Licenses/Sources.txt](Engine/Licenses/Sources.txt) 及 [Engine/Licenses/](Engine/Licenses/) 目录：

- [`librime 1.18.0`](https://github.com/rime/librime)（BSD-3-Clause）与 [`librime-octagram`](https://github.com/lotem/librime-octagram)（GPL-3.0）
- **万象拼音 Base `v18.2.4` 词库**与 **万象 LTS 简体语法模型**（[`amzxyz/rime-wanxiang`](https://github.com/amzxyz/rime-wanxiang) / [`amzxyz/rime-wanxiang-data`](https://github.com/amzxyz/rime-wanxiang-data)，CC BY 4.0）
- **知意 `zhen-feather-1127` 候选重排模型**（[`zhiyi-ime/zhiyi-zhen-feather-E28M`](https://huggingface.co/zhiyi-ime/zhiyi-zhen-feather-E28M)，Apache-2.0；32k 词表源自 `jhu-clsp/mmBERT-small`，MIT）
- 小鹤 / 微软 / 搜狗双拼键位规则取自万象 Base 的 `wanxiang_algebra.yaml`（CC BY 4.0）
- [`rime-ice`](https://github.com/iDvel/rime-ice) 提供的 `melt_eng` 英文词库、`radical_pinyin` 拆字反查与 `opencc/emoji.txt`（GPL-3.0 / Apache-2.0）
- 清华大学开放中文词库 THUOCL（MIT）与 CC-CEDICT（CC BY-SA 4.0）
- 英文模式直输转换交互参考了 [UnimeType](https://unimetype.com) 的免切换双语混输理念
