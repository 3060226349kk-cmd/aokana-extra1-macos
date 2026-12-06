# 苍之彼方的四重奏 EXTRA1 · Mac 原生移植

**简体中文** | [日本語](README.ja.md) | [English](README.en.md)

把《苍之彼方的四重奏 EXTRA1》（原版 Unity 2017.4 Windows x86，经 AssetRipper + Unity 2021.3.15f1 升级并重编 Metal 着色器）做成在 Apple Silicon 上原生运行的 macOS 应用：arm64 指令、纯 Metal 渲染，不经过 Wine、CrossOver 或 Rosetta。

本仓库**不含任何游戏文件**，也不含 Unity 运行时二进制与编译后的着色器。请自行购买正版游戏。构建和运行时只原位只读挂载您自己的游戏目录，不会修改原目录，也不会把游戏资源包复制进应用。

> 这是非官方移植，与 sprite、NekoNyan、HIKARI FIELD、Unity Technologies 均无关。

## 原理

- **引擎升版与播放器替换**：原版游戏使用仅支持 Intel/旧版框架的 Unity 2017.4；本移植通过 `scripts/prepare_upgrade_project.py` 与 `scripts/stage_upgraded_data.py` 将资产工程与全部 4 个 SDF 字体图集升级至 Unity 2021.3.15f1（纯 Metal 管线，含 `Hidden/VideoDecode`/`Hidden/VideoComposite` 与 9 个自定义着色器 + 11 个 TextMeshPro 着色器），并以同版本 macOS arm64 Mono 播放器承载原游戏逻辑 `Assembly-CSharp.dll`。
- **共享 Unity Mono 原生层（`unity-mono-port/`）**：
  - `aokanaproc.dll`（WebP / Opus 解码与 `InitAspect`）、Win32/GDI+ 子集由静态链接 `libwebp`/`libopus`/`libopusfile` 的 `libunitymac.dylib` 实现；Steam 接口由 `libsteam_api.dylib` 桩库接管，无需启动 Steam（845/845 P/Invoke 100% 闭合）。
  - 托管引导层 `UnityMacCore.cs` + `AokanaSpriteProfile.cs` 负责 Metal 材质修复、POSIX 原子存档落盘、音频中断恢复、触控板步长与 CG 大图连续滚动切换、`SIGTERM` 优雅退出刷盘等。
- **原位只读挂载**：启动器按需将游戏目录中的 `.dat`、`sgip_patch.dat`、`adult.dat` 与视频文件以符号链接挂载至 `~/Library/Application Support/AokanaEXTRA1/Mount`，存档与日志均放在同一应用支持目录下。

## 测试环境

| 项目 | 版本 |
|---|---|
| 机型 | Apple M1 Pro（MacBook Pro 16 英寸） |
| 系统 | macOS 27.2.1（26B131） |
| Xcode | 27.2（27B52），Apple clang 21.0.0 |
| 构建工具 | `uv`、`mono`（仅用 `mcs` 编译器）、`spirv-cross`、Unity 2021.3.15f1（Apple Silicon） |

**系统要求**：Apple Silicon Mac，Xcode（或命令行工具）。生成的应用标注最低系统为 macOS 13，已在上述环境中完成全部静态审计与离屏 Metal 验收。

## 已测试的游戏版本

《苍之彼方的四重奏 EXTRA1》（NekoNyan / HIKARI FIELD，含简体中文 `sgip_patch.dat` 与成人补丁 `adult.dat`）。

| 文件 | SHA-256 |
|---|---|
| `AokanaEXTRA1_Data/data.unity3d` | `69b37391bd8ebc122bc1ce792c97227e327229a16f78009c31b1bbb9b1a14666` |
| `AokanaEXTRA1_Data/Managed/Assembly-CSharp.dll` | `99ce0fc35724c4f99a631acd53970c96a3e6b51fad98adfd2a739d5654291f42` |

哈希对不上不代表一定不能用，只说明那个版本没有测试过。

## 依赖

- Xcode（含命令行工具）
- Homebrew：`brew install uv mono spirv-cross`（mono 仅在构建期提供 `mcs`，成品零外部 dylib 依赖）
- Unity 2021.3.15f1 编辑器（Apple Silicon 版，changeset `e8e88683f834`，需激活免费的 Unity Personal 许可证）与 AssetRipper（首次升版原盘 Unity 2017.4 资产时使用）
- 网络：首次构建会下载校验 `libogg`/`libopus`/`opusfile`/`libwebp` 与 SMOL-V 源码及 `UnityPy`/`dnfile`。

## 构建

```sh
export GAME="/path/to/Aokana EXTRA1"   # 游戏根目录（含 AokanaEXTRA1_Data）
./stage_unity_runtime.sh               # 1. 提取并校验 Unity 2021.3.15f1 arm64 运行时到 vendor/
# 2. 首次升版：使用 AssetRipper 解包原盘后运行 scripts/prepare_upgrade_project.py、Unity 批处理构建及 scripts/stage_upgraded_data.py 生成 build/upgraded_data
./build_native.sh                      # 3. 静态编译依赖、原生启动器、libunitymac.dylib、Steam 桩库与 UnityPortRuntime.dll
./build_app.sh                         # 4. 组装、严格深度验签并原子安装 ~/Applications/苍之彼方的四重奏 EXTRA1.app
```

- 若 `~/Applications` 下已有同名 `.app`，安装前会先移入 `~/.Trash` 留作回滚副本；`build/upgraded_data` 生成完毕后，Unity 编辑器与临时升版工程即可卸载清理，后续重打包直接执行 `./build_app.sh`。
- 可选校验：`./verify_port.sh`（支持 `--smoke` 离屏隔离冒烟测试）。

## 运行

- 首次启动时如果在默认位置（`~/Projects/Gal/Aokana EXTRA1`）找不到游戏，会弹出中文对话框让您选择游戏目录并记住位置；挂载前自动检测全部数据文件可读权限。
- 存档、设置、自动备份与日志：`~/Library/Application Support/AokanaEXTRA1/`（`SaveData/`、`Backups/`、`Logs/Player.log`）。支持设置 `AOKANA_EX1_HOME` 隔离测试目录。
- 菜单栏（简体中文）：
  - 「编辑」：标准撤销/重做/剪切/拷贝/粘贴/全选，同时支持系统对话框与游戏内 `TMP_InputField`（`⌘V` 粘贴）
  - 「显示」：唯一全屏幕入口（`⌃⌘F`，自动扣除刘海安全区），「限 60 帧（省电）」在 120 Hz ProMotion 屏默认开启（硬件二分频 60 FPS，60 Hz 屏保持 60 FPS 不降半）
  - 存档管理：打开存档文件夹、立即备份全部存档、从 Windows `SaveData` 导入（先自动 `ditto` ZIP 备份，支持仅导入 `system.dat` 全局白名单模式，不覆盖进度槽）
- 触控板支持：剧情/履历按 26 pt 步长累加防连跳，CG 鉴赏大图模式自动切连续平滑滚动；音频中断后自动恢复流式播放；`SIGTERM` 自动原子刷盘后干净退出。

## 目录

| 路径 | 内容 |
|---|---|
| `port.env` | 《苍之彼方的四重奏 EXTRA1》声明式移植配置 |
| `build_app.sh`、`build_native.sh`、`build_shaders.sh`、`stage_unity_runtime.sh`、`verify_port.sh` | 指向仓库内 `unity-mono-port/` 的构建与验证入口 |
| `scripts/prepare_upgrade_project.py`、`scripts/stage_upgraded_data.py` | Unity 2017.4 → 2021.3.15f1 资产升版、SDF 字体/RenderTexture 修复与 `data.unity3d` 重映射脚本 |
| `unity-mono-port/` | 跨作品共享的 Unity Mono macOS arm64 原生层、Aokana 专属 Profile 与构建/静态审计工具集 |

## 致谢

- [leycec/aokana-linux](https://github.com/leycec/aokana-linux)
- [AssetRipper](https://github.com/AssetRipper/AssetRipper)、[UnityPy](https://github.com/K0lb3/UnityPy)、[SPIRV-Cross](https://github.com/KhronosGroup/SPIRV-Cross)、[SMOL-V](https://github.com/aras-p/smol-v)、[dnfile](https://github.com/malwarefrank/dnfile)
- libopus、libogg、opusfile（Xiph.Org）、libwebp（Google）

## 许可证

本仓库代码采用 [GPL-2.0-or-later](LICENSE) 发布。许可证不涵盖游戏本身、Unity 运行时及其他第三方组件。
