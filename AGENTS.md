# AIME 项目约定

## 更新与编译

- 正式构建使用 `./scripts/build.sh`。需要同时安装时直接运行 `./scripts/install.sh --build`。构建完成后若只需安装已有包，运行 `./scripts/install.sh`，避免重复编译。
- 每次成功构建仓库的 `dist/AIME.app`，脚本自动将 `CFBundleShortVersionString` 的补丁号和 `CFBundleVersion` 各加 1，无需手动递增。脚本从 `Resources/Info.plist` 读取版本，签名前写入应用，替换构建产物成功后同步源码。构建失败、隔离测试构建、检查、单独安装和输入源修复都不升版。
- 更新、编译和安装时不另做备份，不保留旧应用、源码副本或历史包。使用脚本已有的原子替换和失败恢复，不影响用户的设置和个人词库。

## 构建目录

- `.build/` 仅保留当前构建需要的缓存。现有目录为 `cargo/`、`engine/`、`fuzzy-v1/`、`ml-venv/`。正式产物放在 `dist/AIME.app`。
- 临时编译、回归检查、调试脚本、日志和录屏使用系统临时目录，结束后清理。隔离构建将 `AIME_BUILD_ROOT` 指向独立临时目录。基准驱动和结果使用 `aime_benchmark_root`，见 [性能测试说明](Tests/Performance/README.md)。
- 构建结束后核对源码和应用内的两个版本号、签名和目录内容，清理本次生成的临时文件和失效缓存。
