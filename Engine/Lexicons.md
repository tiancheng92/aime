# 维护 AIME 词库

| 要更新的内容 | 修改位置 |
| --- | --- |
| 万象基础词库 | 在 [lexicon-sources.conf](lexicon-sources.conf) 修改 `wanxiang_version` 和原始 ZIP 的 `wanxiang_base_sha256`，同步 [主词表](ai_pinyin_wanxiang.dict.yaml) 和 [子词表生成脚本](../scripts/prepare-wanxiang-dicts.py) 中的版本号。 |
| 万象 LTS 语法模型 | 在同一文件更新 `wanxiang_gram_sha256`。LTS 地址可能不变，下载的文件仍须匹配摘要。 |
| 雾凇英文、部件反查、Emoji | 在同一文件更新 `ice_revision`，逐一核对该提交下的 7 个文件及对应 `ice_*_sha256`。路径见 [prepare-engine.sh](../scripts/prepare-engine.sh) 的 `ice_file` 调用。 |
| 54 组内置专业词库 | 在 [DomainLexicons](DomainLexicons/) 更新各 TSV 的来源、摘要和署名。自维护词条写入 `local.tsv`，按已有格式填写领域 ID、名称、词条和读音。用户可在「设置 → 词库 → 专业词库」按组启用。 |
| 个人词库 | 在「设置 → 词库 → 管理词库…」编辑，或通过 MCP 的 `import_words` 导入。下次输入即生效，无需重建应用。 |

## 更新内置词库

1. 先核对上游版本及许可，对原始下载文件运行 `shasum -a 256 文件路径`。把 64 位十六进制摘要写入对应配置，按需同步 [来源说明](Licenses/Sources.txt) 或 [专业词库许可](Licenses/Domain-data.txt)。
2. 直接安装时，在仓库根目录运行 `./scripts/install.sh --build`，重新构建并安装。这个入口自动忽略用于对照测试的 `AIME_ENGINE_FROM` 和 `AIME_BUILD_ROOT`，按当前配置生成词库。单独运行 `./scripts/install.sh` 只安装已构建的应用。
3. 若希望先验证再安装，依次运行 `./scripts/build.sh`、`./scripts/check.sh`、`./scripts/install.sh`。检查会逐一核对所有键盘方案、模糊音目录、按键索引和读音分组。
4. 在更新后的输入法中用代表词检查候选和读音。专业词库需先启用对应领域。

构建脚本会复用 `.build/engine` 中校验通过的文件，并根据词库生成索引。若重新下载后摘要仍不匹配，构建会停止。请核对上游文件与版本，无需清空整个缓存或手动编辑应用包。

## 读音和预测词频

完整构建从万象词库生成读音库和预测词频表。应用保留读音库，预测词频只随包分发编译后的索引。更新内置词库仍使用完整构建。

- [prepare-readings.py](../scripts/prepare-readings.py) 生成 `pinyin-readings.bin`，保留字音、词音、常见错读以及相同权重时的读音顺序。批量注音使用该表，收词编码、旧资源和超长输入仍可查读音库。
- [prepare-prediction-words.py](../scripts/prepare-prediction-words.py) 的 `--pack` 入口生成 `prediction-words.bin`。按首字分桶，桶内按剩余汉字排序。文件末尾记录 SHA-256。若缺失或摘要不匹配，下词预测沿用模型原分。词频表中未收录的词仍应用原有降权。

复用引擎时，构建脚本会校验已有预测索引的格式标识和摘要。若旧包还带有预测词频数据库，则先重新生成索引。

`scripts/check.sh` 会核对批量注音，并用完整构建缓存的万象压缩包在临时目录重新生成预测词频数据库。脚本先比对整个索引文件，再逐条核对 Rust 查询结果。以上资源不包含用户学习记录。
