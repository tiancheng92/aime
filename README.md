<div align="center">

<img src="docs/assets/logo.png" alt="AIME Logo" width="112" />

# AIME

**AI 原生的 macOS 中英文输入法（Apple Silicon · Swift 6）**

**本机 AI** 读上下文毫秒级精排候选，**云端大模型** 理解整句：边打拼音边给整句建议、英文草稿一键原地转中文、选中即润色 / 解释 / 翻译、长按说话自动润色。发往云端的代码、网址与密钥先在本机脱敏；不接入 AI 时，离线万象大词库照样毫秒出词。

![macOS 14+](https://img.shields.io/badge/macOS-14%2B%20Apple%20Silicon-0071e3?style=flat-square&logo=apple)
![Swift 6](https://img.shields.io/badge/Swift-6-F05138?style=flat-square&logo=swift&logoColor=white)
![CoreML ANE](https://img.shields.io/badge/CoreML-ANE%200.43ms-34c759?style=flat-square)
![librime 1.18](https://img.shields.io/badge/librime-1.18%20%2B%20万象-5856d6?style=flat-square)
![AI](https://img.shields.io/badge/AI-Suggest%20·%20Convert%20·%20Polish%20·%20Dictate-ff6f00?style=flat-square)
![MCP Built-in](https://img.shields.io/badge/MCP-Built--in%20stdio-0ea5e9?style=flat-square)

<p>
  <a href="#一ai-能力全景">AI 能力全景</a> ·
  <a href="#1-拼音组字中的-ai-候选">AI 候选</a> ·
  <a href="#2-英文模式无干扰直输一键原地整句转换">英文模式转换</a> ·
  <a href="#4-语音听写与-ai-润色">语音听写</a> ·
  <a href="#5-本机隐私脱敏发给-ai-的内容先在本机处理">隐私脱敏</a> ·
  <a href="#二离线中文引擎本机-ai-精排全拼与双拼">离线中文引擎</a> ·
  <a href="#三屏蔽原生-abc-切换与按应用--浏览器域名自动切中英文">防切 ABC</a> ·
  <a href="#四双槽位手势与快捷键">快捷键</a> ·
  <a href="#六构建测试与安装">构建与安装</a>
</p>

<img src="docs/assets/demo-typing.gif" alt="AIME 试打界面动态演示：中文上下文神经重排与英文模式一键转换" width="760" />

*▲ 真实试打界面录制：前半段演示「请检查数学 + `gongshi` → **公式**」「请核对学校 + `gongshi` → **公示**」离线上下文重排；后半段演示英文模式直输 `wo gang push le new build, mingtian kan xia metrics` 后一键原地转换。*

</div>

---

## 为什么做 AIME？

日常在 macOS 上写代码、记笔记、聊工作时，中文输入法常面临三个难题：

1. **传统离线拼音不看上文**：词库再大，也不知道前一句写的是「数学题」还是「学校通知」，遇到 `gongshi`（公式/公示）、`tashuo`（他说/她说）或专业混输词总要手动翻选。
2. **输入法只会查词，不懂整句**：漏打一个字母、「再 / 在」混用就只能回头逐字改；想润色、解释或翻译一段话，还得复制到别的 AI 工具里再贴回来。
3. **中英高频混打切来切去太打断**：像 **[UnimeType](https://unimetype.com)** 所指出的，在终端、IDE、Vim 或技术文档中，传统输入法的预编辑（Preedit）缓冲区与候选窗容易吞掉英文单词或与快捷键冲突。

**AIME 把 AI 直接放进了输入法**：

- **本机 AI：看上文排候选（离线）**：内置 **知意 `zhen-feather-1127` CoreML 上下文重排器（31 MB，跑在 Apple 神经网络引擎上 p50 仅 0.43 ms）**，读取光标前文把 `gongshi` 排成「公式」或「公示」；底层是 **万象 Base `v18.2.4`（173 万词条）+ 万象 LTS 语法模型**，支持 **全拼** 与 **小鹤 / 微软 / 搜狗双拼**，断网照常使用。
- **云端大模型：理解整句（按需接入）**：拼音组字时给出整句建议，顺手修正漏字和同音错字；**英文模式**下写完中英混输拼音草稿，轻按 `中/英` 原地转成自然中文；动作菜单就地 **润色 / 解释 / 翻译**；长按地球键说话，松手上屏并 **自动润色**。
- **隐私优先**：发往云端前，代码、命令、路径、网址与密钥都先在本机替换成随机占位符，返回后再在本机还原。
- **越用越懂你**：手动改过的 AI 结果会被记住，下次优先沿用；还能让 Claude Code / Codex 等 **AI Agent 通过内置 MCP** 一句话整理并导入专业词库。
- **单一输入源常驻 + 场景自动切换**：原生屏蔽对 macOS 自带 **ABC** 输入法的误切换，**锁屏/休眠唤醒与开机重启登录后自动切回 AIME**；并可按 **应用（Bundle ID）** 与 **浏览器地址栏 / 网站域名** 自动决定中英文输入状态。

---

## 一、AI 能力全景

AIME 的 AI 分两层：**本机 AI** 完全离线、默认开启；**云端大模型** 在「设置 → AI 服务」接入 DeepSeek 或任意 OpenAI 兼容接口后启用。不接入云端时，除下表标注「云端」的能力外，其余功能照常离线可用。

| 能力 | 运行位置 | 怎么触发 | 解决什么 |
| :--- | :--- | :--- | :--- |
| [上下文神经重排](#二离线中文引擎本机-ai-精排全拼与双拼) | 本机（Apple 神经网络引擎） | 打拼音时自动 | 读光标前文，把「公式 / 公示」「他说 / 她说」排到合适位置 |
| [拼音组字 AI 候选](#1-拼音组字中的-ai-候选) | 云端 | 组字中轻按 `中/英`，或停顿后自动 | 结合上下文给整句建议，修正漏字、同音错字，`Tab` 接受 |
| [英文模式整句转换](#2-英文模式无干扰直输一键原地整句转换) | 云端 | 英文模式下轻按 `中/英` | 中英混输拼音草稿原地转成自然中文，再按换词，`⌥Esc` 撤销 |
| [AI 动作菜单](#3-ai-动作菜单转换--润色--解释--翻译) | 云端 | `⌥⌘空格` | 对选中文字或当前句就地转换、润色、解释、双向翻译，可加 5 个自定义功能并调整顺序 |
| [语音听写 + 自动润色](#4-语音听写与-ai-润色) | 识别：本机或云端；润色：云端 | 长按 `地球键（Fn）` | 松手即上屏，去掉多余语气词，后台修正识别错误与专有名词、补全标点 |
| [本机隐私脱敏](#5-本机隐私脱敏发给-ai-的内容先在本机处理) | 本机 | 每次云端请求前自动 | 代码、命令、路径、网址、密钥不出本机 |
| AI 纠错记忆 | 本机 | 自动 | 你手动改过的 AI 结果，下次转换优先沿用 |
| [AI Agent 造词（MCP）](#7-ai-agent-造词内置-mcp-服务端) | Claude Code / Codex 等 | 在 Agent 中一句话 | 整理术语、核对拼音并热导入个人词库 |
| 拼错提示 | 本机 | 候选命中错音 / 误触 / 模糊音时 | 在候选旁标注带声调的正确拼音（如 `角色 jué sè`） |

### 1. 拼音组字中的 AI 候选

中文模式下边打拼音边出本地候选的同时，AI 可以给出一条**整句建议**，显示在候选窗下方（`AI  建议文字  [Tab]`），按 `Tab` 接受，`Esc` 取消；本地候选始终照常可用，AI 失败或超时不影响打字。

<div align="center">
  <img src="docs/assets/trial-ai-suggestion.png" alt="拼音组字中的 AI 整句建议实拍" width="760" />
  <br />
  <sub><b>AI 整句建议</b>：<code>taolu</code> 漏打了 n、「再 / 在」混用，本地首选为「这个问题需要在套路一下」；轻按 <code>中/英</code> 后 AI 结合整句给出「这个问题需要再讨论一下」，按 <code>Tab</code> 接受</sub>
</div>

- **两种触发方式**（「设置 → AI 服务」）：
  - **手动**（默认开启）：组字中轻按 `中/英` 立即请求；
  - **自动**（默认关闭，需先选好模型）：本地候选最长达到设定字数（默认 4 字）且停顿设定时长（默认 0.5 秒）后自动请求。
- **结合上下文与本地候选**：请求中带上光标前 256 字、光标后 128 字、当前模糊音设置与最多 12 个本地候选作为参考，AI 可据语义给出本地词库没有的整句表达；双拼下发送解码后的全拼。
- **发送前本机脱敏**：前后文、拼音与候选都先经 `AITextProtection` 把代码、命令、路径、URL、密钥替换为随机占位符，返回后在本机还原。
- **越用越准**：接受 AI 结果后若手动改了其中的词，改动会记入 `ai_word_forms`，以后的转换优先沿用你的写法。

### 2. 英文模式：无干扰直输，一键原地整句转换

受 **[UnimeType](https://unimetype.com)** 「免切换直输 + 一键转换」理念启发，AIME 在**英文模式**下提供无干扰草稿输入与原地整句转换。

<div align="center">

<img src="docs/assets/demo-english-convert.gif" alt="英文模式无干扰直输、脱敏转换、换词与恢复原文动态演示" width="760" />

*▲ 英文模式转换完整交互实拍：① 纯 ASCII 无干扰直输含行内代码的双语草稿 → ② 轻按 `中/英` 脱敏保护 `` `git status` `` 并原地转换 → ③ 再按 `中/英` 秒切换词（`看下` → `查看一下`）→ ④ 动作菜单 `0`（或 `⌥Esc`）一键恢复原文。*

</div>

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

#### 实现链路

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

#### 与 UnimeType 的异同

| 维度 | UnimeType | AIME |
| :--- | :--- | :--- |
| **英文模式无干扰混输 → 一键原地转换** | 核心交互范式（先打拉丁草稿，按转换键原地替换） | 完整支持：英文模式纯 ASCII 直输，轻按 `中/英` 键原地转换、再按秒切换词、`⌥Esc` 撤销 |
| **传统中文模式离线实时打字** | 无传统候选窗（纯延迟转换流） | **同时内置完整离线中文引擎**：万象词库 + 万象 LTS + 知意 CoreML（p95 6.07 ms），日常中文无需联网、零等待 |
| **代码 / 凭据隐私保护** | 依靠模型遵循或本地自托管模型 | **本机正则 + 滑动窗口强制脱敏（`AITextProtection`）**：发往云端前将代码、命令、路径、密钥替换为随机盐占位符，回传后本机还原 |
| **原地微调自学习** | 静态模型推理 | 转换后若手动改字，`observeCorrection` 自动捕获并写入 `ai_word_forms`，下次转换优先沿用你的个人写法 |
| **辅助动作与听写** | 聚焦转写 | 额外内置动作菜单（转换 / 润色 / 解释 / 双向翻译）与长按地球键语音听写（本机 / 云端双路由） |

### 3. AI 动作菜单：转换 / 润色 / 解释 / 翻译

中英文模式下都能用：默认按 `⌥⌘空格` 打开（可在快捷键设置的按键 2 加绑如双按 `中/英`），按数字执行。作用于选中的文字；没有选区时自动取光标所在的整句。

<div align="center">

<img src="docs/assets/demo-action-menu.gif" alt="动作菜单解释术语、翻译句子并替换原文的动态演示" width="760" />

*▲ 动作菜单实拍：选中 `idempotent` → `3` 解释 → `Esc` 关闭；再选中整句 → `4` 翻译预览 → `↩` 替换原文。*

</div>

<table>
  <tr>
    <td width="33%" align="center">
      <img src="docs/assets/trial-action-menu.png" alt="双模式动作菜单实拍" />
      <br />
      <sub><b>动作菜单</b>（默认 <code>⌥⌘空格</code>，亦可加绑双按 <code>中/英</code>）：中英文下就地触发「1 转换 / 2 润色 / 3 解释 / 4 翻译」，自定义功能（如「5 写成邮件」）依次排在后面</sub>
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

- **`1` 转换**：把拼音草稿原地转成中文，与英文模式的轻按 `中/英` 相同。
- **`2` 润色**：尽量少改，只修正错别字、同音误用、语病和标点，并参考前后文保持术语与语气一致。
- **`3` 解释**：弹出只读解释卡片，`↩` 复制、`Esc` 关闭。
- **`4` 翻译**：就地预览译文，可一键切换方向，`↩` 替换原文。
- **撤销**：转换后菜单出现 **`0` 恢复原文**，也可以随时按 `⌥Esc` 一步恢复。
- **自定义功能与排序**：在「设置 → AI 功能」中可以关闭润色、解释、翻译，调整它们的顺序，并最多新增 5 个自己的功能（默认不开启）。`0` 恢复原文与 `1` 转换位置固定，其余按设定的顺序从 `2` 起编号。
  - 提示词只需写清要做什么，可用变量 `{{文本}}`（选中的文字，未选中时为光标所在段落或句子）、`{{上文}}`、`{{下文}}`；没写 `{{文本}}` 时自动附在末尾。
  - 结果可选 **替换原文**（像润色一样写回）或 **显示结果**（像解释一样显示，`⌘C` 复制）。返回格式由输入法固定，提示词无法改动；变量的值发送前同样在本机脱敏，回复中的占位符在本机还原。

<div align="center">
  <img src="docs/assets/settings-ai-actions.png" alt="AI 功能设置页实拍" width="680" />
  <br />
  <sub><b>AI 功能设置</b>：左侧调整菜单里的功能与顺序（固定项带锁），右侧编写自定义功能的名称、作用范围、结果用法与提示词</sub>
</div>

### 4. 语音听写与 AI 润色

<div align="center">

<img src="docs/assets/demo-dictation.gif" alt="长按地球键语音听写、实时预览并松开上屏的动态演示" width="760" />

*▲ 语音听写实拍：长按 `地球键（Fn）`，浮窗显示录音状态与实时波形，识别中的文字逐步预览；松开即上屏，配置 AI 后自动补全标点。*

</div>

<table>
  <tr>
    <td width="50%" align="center">
      <img src="docs/assets/trial-dictation.png" alt="听写中的实时转写预览实拍" />
      <br />
      <sub><b>实时预览</b>：边说边显示识别中的文字，松开即上屏</sub>
    </td>
    <td width="50%" align="center">
      <img src="docs/assets/settings-dictation.png" alt="语音输入设置页实拍" />
      <br />
      <sub><b>语音输入设置</b>：三步上手说明、Apple 设备端 / 云端识别方式与模型选择</sub>
    </td>
  </tr>
</table>

- **长按说话、松手上屏**：默认长按 `地球键（Fn）` 开始听写（可在快捷键设置的按键 2 再绑一个长按快捷键），浮窗实时显示波形；松手后原文立即上屏。
- **识别来源**（「设置 → 语音输入 → 识别方式」）：
  - **Apple 设备端**（默认）：完全离线。macOS 26 及以上优先使用新一代 `SpeechAnalyzer` 识别引擎，中英混说（如 GitHub、Kubernetes）明显更准、单段最长约 2 分钟；普通话模型未下载时本次先用系统听写，并在后台自动下载，下次即可使用。更早的系统使用 `SFSpeechRecognizer`，需系统已下载中文设备端识别；
  - **云端大模型**：DeepSeek 官方语音识别，或 OpenRouter 上的音频转写模型（需使用官方接口地址并填好 API Key）。上传前先在本机裁掉开头和结尾较长的静音，减少上传体积、费用与等待（人声前后各留 0.5 秒，轻声的字照常保留，首尾没有明显静音时原样上传）；云端出错时，同一段录音自动回退到本机识别，不用重说。
- **去掉多余的语气词**：上屏前先在本机去掉思考停顿时说出的「嗯、啊、呃」和被停顿隔开的「那个、这个、就是」，并把说话停顿整理成标点；「好的」「对」这类应答和「好啊」「走吧」这类表达语气的词照常保留。不配置 AI 也生效。
- **自动润色**：配置好 AI 服务后，上屏的转写会在后台按整句语义润色：修正同音 / 近音识别错误、补全标点、去掉停顿时的语气词与说错后的自我更正，并把啰嗦的口语精简成通顺的表达，例如「我想一下..啊..叫那个小李来修一下 啊 那个 bug」→「我想一下，让小李修一下bug」。「好的」「行」「没问题」这类应答、句末语气和有意的叠用（如「对对对」）都会保留，拿不准时不删。**只替换本次转写的文字**；润色期间你继续编辑或请求超时，都保留原文。润色带上的前后文同样先脱敏。
- **认得你的专有名词**：润色时会从你的个人词库和已启用的专业词库里，找出与听写原文同音（如「之一」→「知意」）或拼写相近（如「Githop」→「GitHub」）的词一并提示给 AI；个人词库中的常用词也会提供给本机识别器作为参考词。
- **说过的话不会丢**：录音中或等待结果时切换了应用、换了输入框或移动了光标，听写结果不会写到新位置，而是复制到剪贴板并提示；最近 10 条听写也可在输入法菜单「最近听写」中点按复制（仅保存在内存中，退出即清空）。配置了 AI 时，复制到剪贴板和记入「最近听写」的都是润色后的文字（切走后润色不带旧输入框的前后文），润色失败则保留识别原文。按 `Esc` 则是明确放弃本次听写。

### 5. 本机隐私脱敏：发给 AI 的内容先在本机处理

每次云端请求（AI 候选、整句转换、润色、解释、翻译、听写润色）前，`AITextProtection` 都会先在本机处理请求中的全部文字，包括带上的前后文与本地候选：

- **用本次随机盐值的占位符替换敏感片段**：围栏 / 行内代码、驼峰与下划线标识符、URL（含 query 参数）、文件路径、CLI 命令、私钥块、Bearer / API Key / 密码等凭据。「A/B 测试」「CI/CD」「1/2」这类斜杠短语和「iPhone」「macOS」等产品名属于正文，照常发送。
- **宁可多遮也不中止**：选区或前后文窗口截断了网址、代码块、私钥或凭据时，把可能涉及的部分整段遮盖后照常请求，不弹错误；紧接在路径、网址或标识符后面输入的拼音照常转换。
- **返回后在本机还原并逐段校验**：占位符必须原样保留，代码、网址、凭据一字不改。
- **本机 AI 不联网**：上下文神经重排、拼错提示与 AI 纠错记忆全部在本机完成。
- **API Key 加密保存在本机**，请求只发往你在设置中填写的服务地址。

### 6. AI 服务接入、费用与使用统计

在统一设置窗内管理模型接口、听写路由与每日成本统计。设置窗口采用左侧边栏分组（输入 / AI / 更多），每页顶部用一句话说明用途、每个选项下方写明作用，所有页面无需滚动即可看全；切换页面时卡片依次弹入，动画遵循系统「减弱动态效果」设置：

<div align="center">

<img src="docs/assets/demo-settings.gif" alt="设置窗口侧边栏切换各页面的动态演示" width="760" />

*▲ 设置窗口实拍：侧边栏依次切换通用、拼音、词库、快捷键、AI 服务、AI 功能、语音输入与使用统计，卡片带弹性动画依次进入。*

</div>

<table>
  <tr>
    <td width="50%" align="center">
      <img src="docs/assets/settings-ai.png" alt="AI 服务设置实拍" />
      <br />
      <sub><b>AI 服务</b>：支持 DeepSeek 与任意 OpenAI 兼容接口（填好 Key 自动拉取可用模型）、自动建议的起点与停顿刷新、双向翻译语言</sub>
    </td>
    <td width="50%" align="center">
      <img src="docs/assets/settings-usage.png" alt="可视化使用统计与导出图实拍" />
      <br />
      <sub><b>可视化使用统计</b>：今日 / 近 7 天 / 近 30 天 / 全部 KPI 磁贴、14 天可交互渐变柱状图（字数 / Token / 费用）、本地与服务端缓存命中率、按币种分行的费用与每日明细</sub>
    </td>
  </tr>
</table>

- **看得懂的用量统计**：每日明细列出 AI 请求数、token 与费用；服务没有报告 token 时数字前标「≥」（实际只多不少），整天都没报告才显示「未知」；两项已知时自动推算第三项（如由总量和输出推出输入）；云端听写按时长计费，不再被误记为用量不全。人民币与美元分开汇总、**分行显示**，不会换算相加。点「统计说明」查看口径，双击某天（或点「当天详情」）弹出当日分币种明细。
- **双模型服务与高缓存命中**：支持 **DeepSeek** 与任意 **OpenAI 兼容接口**（如 OpenRouter），通过稳定 JSON 前缀最大化命中服务端 Prompt Cache 显著降低调用费用。
- **自动重试与限流**：网络中断、HTTP 429 / 5xx 或返回内容为空时自动重试，最多 2 次（间隔 0.5 秒、1 秒；429 优先按服务端的 `Retry-After` 等待，超过 5 秒直接放弃）；回复格式或内容不合要求时，换更严格的提示词重试 1 次。超时、凭据或接口配置错误不重试。所有 AI 请求合计每秒最多发出 5 次，超出的排队等待；联想请求只处理最新一个，被取代的不再发送或重试，已返回的有效结果仍存入本地缓存，删回同样的拼写时直接复用。
- **直观可出图的使用统计**：4 张等宽 KPI 磁贴 + 14 天趋势柱状图（含日均虚线、峰值标注、点击柱条与明细表双向联动）+ 本地/服务端缓存命中进度条，并支持一键 **「导出图…」** 生成 2× 高清 PNG 分享卡片。

### 7. AI Agent 造词：内置 MCP 服务端

AIME 二进制文件原生内置 **stdio MCP（Model Context Protocol）服务端**（`AIME --mcp`），无需额外安装 Python/Node 运行时或常驻后台服务。你可以在 **Claude Code、Codex、Cursor、Antigravity** 等支持 MCP 的 AI Agent 中直接接入 AIME，让 AI 为你一键整理并导入任意垂直领域词库（例如《暗黑破坏神 4》神话暗金装备名、行业术语、内部项目代号），**写入后输入法立即热生效，无需重启**。

<div align="center">
  <img src="docs/assets/settings-mcp.png" alt="MCP 接入设置界面实拍" width="680" />
  <br />
  <sub><b>MCP 接入配置页</b>：展示本机 stdio 入口命令、一键自检 MCP 状态、按客户端一键复制 CLI/JSON/TOML 配置与 AI 造词示例提示词</sub>
</div>

#### 终端一键注册示例

```sh
# Claude Code
claude mcp add aime -- "$HOME/Library/Input Methods/AIME.app/Contents/MacOS/AIME" --mcp

# Codex CLI
codex mcp add aime -- "$HOME/Library/Input Methods/AIME.app/Contents/MacOS/AIME" --mcp
```

#### 内置 MCP 能力清单（6 个 Tools + 1 个 Prompt）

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

## 二、离线中文引擎：本机 AI 精排、全拼与双拼

AIME 的每一次中文击键都沿着一条严格控制延迟的本地流水线运行（实测 380 次含上下文重排的热输入端到端 **p95 = 6.07 ms**，远低于单帧 16.7 ms 预算）。

<table>
  <tr>
    <td width="50%" align="center">
      <img src="docs/assets/trial-context-rerank.png" alt="离线上下文神经重排实拍" />
      <br />
      <sub><b>离线上下文神经重排</b>：读取光标前文「请核对学校」，知意 CoreML 将 <code>gongshi</code> 首位实时重排为「公示」</sub>
    </td>
    <td width="50%" align="center">
      <img src="docs/assets/demo-candidate-grid.gif" alt="非线性弹簧动画与网格展开动态演示" />
      <br />
      <sub><b>非线性弹簧动画与网格展开</b>：按 <code>=</code> 平滑展开多行候选网格，<code>-</code> 或 <code>Esc</code> 收起</sub>
    </td>
  </tr>
</table>

<table>
  <tr>
    <td width="50%" align="center">
      <img src="docs/assets/settings-pinyin.png" alt="拼音设置界面实拍" />
      <br />
      <sub><b>拼音</b>：输入方案（全拼 / 三种双拼）、上下文神经重排与拼错提示开关、按声母 / 韵母分组的 11 组双向模糊音</sub>
    </td>
    <td width="50%" align="center">
      <img src="docs/assets/settings-dictionary.png" alt="词库设置界面实拍" />
      <br />
      <sub><b>词库</b>：万象基础词库、Emoji 联想、自动记住新词与个人词库管理，54 组专业词库一屏勾选</sub>
    </td>
  </tr>
</table>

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
- **个人词编码取自词条本身**：不论按键是半拼（`nih`）、简拼、打反顺序还是双拼，个人词库一律记录词条的标准全拼；多音字优先采用万象词组读音（`重排模型 → chongpaimoxing`），只有你打的读音同样被词典收录时才保留（`卡住了吗` 打 `kazhulema` 记 `ka`）。
- **拼错提示**：错音、按键误触或模糊音命中候选时，在候选旁标注带声调的正确拼音（如 `角色 jué sè`），标准全拼、简拼、补全尾音与输入中途的前缀均不提示，可在设置中关闭。

### 双拼（小鹤 / 微软 / 搜狗）

在「设置 → 拼音 → 输入方案」中切换，即时生效、无需重新部署：

- **复用万象方案**：构建时由 `scripts/prepare-shuangpin.py` 从万象 Base 的 `wanxiang_algebra.yaml` 生成三种双拼的 Rime 方案与 prism，与全拼共用同一份万象词库和 Rime 用户词频（`ai_pinyin_wanxiang`）。
- **个人词库互通**：个人词与专业词按全拼编码存储，双拼输入先解码为全拼再查询，在任一方案中收录的词在其他方案中都能直接打出。
- **手滑纠错**：两个键打反顺序（如小鹤 `inhc` → 你好）自动纠正，并配合拼错提示标出正确读音；模糊音规则先作用于全拼再转为双拼键位，同样可用。
- **分号键**：微软 / 搜狗双拼中 `;` 代表韵母 `ing`，仅在单独一个声母键之后生效（`x;` → 行），其余位置仍是中文分号。
- **自动关闭的全拼专属功能**：双拼下 `v` / `u` 是声母键，`rq` 等也是普通编码，因此 V 模式、U 拆字与日期缩写自动关闭；AI 整句建议会收到解码后的全拼。候选框预编辑区显示原始按键。

---

## 三、屏蔽原生 ABC 切换与按应用 / 浏览器域名自动切中英文

macOS 第三方输入法长期存在两个系统级痛点：一是按 `中/英`（Caps Lock）或经过锁屏、休眠、重启后，系统频繁强行切回原生 **ABC** 输入法；二是切换终端、IDE、聊天工具或浏览器不同网站时总要反复手动切中英文。

<div align="center">
  <img src="docs/assets/settings-input.png" alt="通用设置界面实拍" width="680" />
  <br />
  <sub><b>通用</b>：候选数调节、生僻字字体安装引导、「登录后自动选用 AIME」与辅助功能权限状态，以及四张快速上手卡片</sub>
</div>

<table>
  <tr>
    <td width="50%" align="center">
      <img src="docs/assets/settings-app-rules.png" alt="按应用设置界面实拍" />
      <br />
      <sub><b>按应用自动切中英文</b>：全局默认模式 + 按 Bundle ID 为终端、Ghostty、Xcode、微信等分别指定默认语言</sub>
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
- **开机重启 / 登录后自动选用 AIME**：在「设置 → 通用 → 登录后自动选用 AIME」中启用内置 `SMAppService` 登录项（`--select-at-login`），开机或重新登录后自动切回 AIME。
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

## 四、双槽位手势与快捷键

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
| 动作菜单（双槽位，单按/双按） | 默认按键 1 单按 `⌥⌘空格`（可在按键 2 加绑如双按 `中/英`）：打开「1 转换 / 2 润色 / 3 解释 / 4 翻译」及自定义功能（顺序可调），`0` 或 `⌥Esc` 恢复原文。 |
| 语音听写（双槽位，仅长按） | 默认按键 1 长按 `地球键（Fn）` 开始说话，松手立即上屏并自动润色；支持在按键 2 增加备用长按快捷键。 |
| 扩展输入（仅全拼） | `u` + 部件拼音拆字；`v` + 数字/算式转大写或计算；`rq` / `sj` / `xq` 展开日期、时间、星期。 |

---

## 五、实测性能指标（Apple Silicon）

| 指标 | 实测结果 | 说明 |
| :--- | :---: | :--- |
| 离线词库热查询（90 候选） | **p95 0.28 ms** | 万象 173 万词条 + 万象 LTS 语法模型 |
| 知意 CoreML 神经上下文重排 | **p50 0.43 ms / p95 0.52 ms** | 纯 Swift 分词 + `mmap` PQ16 哈希 + ANE 推理（`L=64` 0.57 ms，`L=128` 1.53 ms） |
| 含实时神经重排端到端按键响应 | **p95 6.07 ms** | 380 次热输入（按键分发 → 万象 → 知意 CoreML → 候选窗渲染） |
| 2,000 条个人词库长句查询 | **3.56 ms** | `PersonalWordIndex` 内存索引 + `PRAGMA data_version` 跨连接同步 |
| 知意神经重排总占用体积 | **31 MB** | `ZhiyiReranker.mlmodelc` (15 MB) + `zhiyi_ngram.bin` (15 MB) + `zhiyi_vocab.json` (960 KB) |

---

## 六、构建、测试与安装

**环境要求**：Apple Silicon Mac、macOS 14+、Xcode（提供 `coremlc`）及 Command Line Tools、[`uv`](https://docs.astral.sh/uv/)（首次构建自动创建隔离 Python 环境转换 CoreML，后续命中本地 SHA-256 缓存无需重复转换）。

```sh
# 1. 构建并签名 dist/AIME.app（Swift 6 严格并发模式，零警告；首次会下载并校验固定 SHA-256 的词库与模型）
./scripts/build.sh

# 2. 运行全部 16 项离线自动化测试（含知意 CoreML 上下文消歧、MCP 协议、双槽位手势、设置窗与试打端到端验收）
./scripts/check.sh

# 3. 覆盖安装到 ~/Library/Input Methods/AIME.app 并平滑重启输入法进程
./scripts/install.sh
```

> [!IMPORTANT]
> **首次编译安装后，至少要注销（或重启）一次 macOS，才能在系统设置中添加 AIME。**
> macOS 只在登录时扫描 `~/Library/Input Methods/` 里的新输入法；不注销直接去「系统设置 → 键盘 → 文字输入 → 编辑 → ＋」是找不到 AIME 的。

> [!NOTE]
> **关于自签名证书**
>
> - 首次运行 `./scripts/build.sh` 时，`scripts/sign.sh` 会在登录钥匙串中生成一张名为 **`AI Pinyin Local Code Signing`** 的本机自签名代码签名证书（RSA 3072，有效期 10 年，仅用于代码签名，不会加入系统信任），之后每次构建都用它为 `AIME.app` 与内置的 `librime` 动态库签名。
> - 首次签名时钥匙串可能弹窗询问 `codesign` 是否可以使用该私钥：输入登录密码并选「始终允许」，以后构建就不会再问。
> - 这张证书只在本机有效，既不是 Apple 开发者证书，也没有经过公证，因此 **构建产物不能直接拷给别人使用**（对方会被 Gatekeeper 拦截），请让对方在自己的 Mac 上自行构建。
> - **请勿删除或重建这张证书**：辅助功能、麦克风、语音识别等系统授权都绑定在签名身份上，换了证书 macOS 会视为另一个应用，需要在「系统设置 → 隐私与安全性」里重新授权。
> - 若构建时提示「钥匙串已有同名证书，但缺少可用的私钥」，说明钥匙串中残留了只有证书、没有私钥的同名条目：在「钥匙串访问」中删除它后重新构建即可（随后按上一条重新授权）。

- **本机隔离试打**：双击根目录的 [试打.command](试打.command) 即可立即打开试打窗口体验，不影响当前系统输入法。
- **启用系统输入源**：注销并重新登录后，前往「系统设置 → 键盘 → 文字输入 → 编辑 → ＋」添加 **AIME**（见上方提示）。之后升级只需再次运行 `./scripts/install.sh`，不必再注销。
- **宿主机联调测试**（启用 AIME 输入源后可选）：`./scripts/check.sh --host`
- **重新生成 README 截图与 GIF**：`./scripts/screenshots.sh`（暗色外观；用临时目录和模拟的 AI / 识别结果，不联网、不读本机设置；通过 ScreenCaptureKit 只录 AIME 自己的窗口，需要给终端「屏幕录制」权限，录制约两分钟，期间不要操作鼠标键盘）
- **实时版本号显示**：系统输入法菜单栏「设置…」下方实时显示当前运行版本号（如 `版本 0.6.2 (52)`），便于快速确认升级状态。
- **本机数据目录**：
  - 设置、个人词库、AI 纠错记忆与每日统计：`~/Library/Application Support/AIME/settings.sqlite3`
  - Rime 动态词频与模糊音缓存：`~/Library/Application Support/AIME/Rime/`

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
