# 耳返 Earpiece · Windows x64

耳返把麦克风和电脑声音分轨记录，在本机生成逐字稿。开会时可在提词小窗里看翻译、提问。模型把口语转成代码关键词，实时 `grep` 并读取相关行，小窗显示查询进度并流式给出结论。会后可按日期回听、检索或整理待办。录音前请先征得参会者同意。

## 安装与首次使用

1. 从 [GitHub Releases](https://github.com/vibeinging/Earpiece/releases) 选择带 Windows 附件的版本，或从 Actions 下载 `earpiece-windows-x64` 并解压。选择当前用户安装包 `*-setup.exe` 或 Windows Installer 包 `*.msi`，二选一即可。下载同一批次的 `SHA256SUMS.txt`，在 PowerShell 中用 `Get-FileHash .\*.exe, .\*.msi -Algorithm SHA256` 对照对应文件名的摘要。
2. 安装 Microsoft Edge WebView2 Runtime。已有运行时可跳过，缺少时安装器会尝试联网下载。到 Windows 的麦克风隐私设置允许桌面应用使用麦克风。
3. 按下文安装语音运行时，打开「会前备战与设置 → 本地语音与声纹」，点「下载语音模型」。需要识别本人声音时再下载声纹模型，在安静环境录入 8 秒本人声纹。
4. 在「录音与存储」选择录音模式并保存。仅会议模式会等待通话，连续录音可手动开始或暂停。建议先录一小段，检查双方电平、逐字稿和时间线回放，再用于正式会议。
5. 需要会议副驾、翻译或纪要时，在「语言模型」配置服务地址、模型和密钥。使用远程服务时，相关会议文本和检索到的项目内容可能发送给该服务。只希望本地转写时，保持语言模型关闭。
6. 关闭主窗口后可从系统托盘重新打开。要结束后台录音和释放 DLL，请用托盘菜单退出。

### 系统与采集范围

- 推荐 Windows 11 x64。Windows 10 2004 起支持[从屏幕捕获中排除窗口](https://learn.microsoft.com/windows/win32/api/winuser/nf-winuser-setwindowdisplayaffinity)。此选项用于提词小窗，无法保证所有录屏或投屏方式都隐藏它。正式共享前请在接收端确认。
- [按进程回环采集](https://learn.microsoft.com/en-us/samples/microsoft/windows-classic-samples/applicationloopbackaudio-sample/)需要 Windows 10 build 20348 及以上或 Windows 11。运行 `winver` 查看内部版本号。没有指定进程或进程采集失败时，音频模块会采集输出设备上的系统声音，其他应用的声音也可能被录入。
- 初次下载安装包依赖、DLL 和模型需要联网。准备好文件后，SenseVoice 转写和 CAM++ 声纹推理都可在本地运行。

## 与 Mac 版对照

| 能力 | Windows | macOS |
| --- | --- | --- |
| 桌面入口 | 系统托盘、主窗口、提词小窗、悬浮待办和速记 | 菜单栏与原生窗口 |
| 双轨录音 | WASAPI 麦克风与进程或设备回环 | CoreAudio 与 SystemAudioTap |
| 本地语音 | SenseVoice、CAM++，单独安装 x64 DLL | SenseVoice、CAM++，使用 Mac 端运行环境 |
| 会议副驾 | 实时 `grep`、术语纠错、流式提示、翻译 | 实时 `grep`、术语纠错、流式提示、翻译 |
| 会后整理 | SQLite 时间线、回听、搜索、纪要、待办和 Skill 导出 | 本地时间线、回听、搜索、纪要、待办和 Skill 导出 |
| 安装 | NSIS EXE 或 MSI | [Mac 版下载与使用说明](../README.md) |

两端查代码都采用零预索引，只保存目录、README 摘要等信息，没有源码倒排索引常驻内存。刚保存的改动即可查到，大仓库也不会只搜前 4,000 个文件。检索时一律跳过 `.env*`、`*.pem`、`*.key`。两端各自保存数据。Windows 默认数据目录是 `%APPDATA%\Earpiece`，其中 `earpiece.sqlite3` 保存本地记录，`recordings\` 存放音频，`transcripts\` 存放导出文本。API 密钥由 Windows 凭据管理器保存。导出的 Skill 可读取会议资料，请只交给信任的 Agent。

| 操作 | Windows 默认快捷键 | Mac |
| --- | --- | --- |
| 显示或隐藏提词小窗 | `Alt+Ctrl+E` | `⌥⌘E` |
| 开始或暂停录音 | `Alt+Ctrl+R` | `⌥⌘R` |
| 打开速记 | `Alt+Ctrl+N` | `⌥⌘N` |
| 搜索历史 | `Ctrl+K` | `⌘K` |

## 离线模型与运行时

以下命令在仓库的 `windows\` 目录下用 PowerShell 执行。仅安装应用的用户也可从同一版本源码取出 [fetch-sherpa-runtime.ps1](scripts/fetch-sherpa-runtime.ps1) 单独运行。先退出耳返，再执行脚本。

```powershell
.\scripts\fetch-sherpa-runtime.ps1

# 可选：将应用和下载脚本指向同一个数据根目录
$env:EARPIECE_DATA_DIR = 'D:\Earpiece'
.\scripts\fetch-sherpa-runtime.ps1 -DataDir $env:EARPIECE_DATA_DIR
```

脚本按 `-DataDir`、环境变量 `EARPIECE_DATA_DIR`、`%APPDATA%\Earpiece` 的顺序选择目录。参数只改变这次安装位置。自定义目录时，从同一终端启动应用，或在用户环境变量中保存该设置后重新登录。切换目录不会自动迁移历史数据。

- 脚本下载 [sherpa-onnx v1.12.14](https://github.com/k2-fsa/sherpa-onnx/releases/tag/v1.12.14) 的 `sherpa-onnx-v1.12.14-win-x64-shared.tar.bz2`，核对固定 SHA-256，再用 Windows 的 `tar.exe` 提取 `lib/` 中的两个 DLL。镜像参数 `-Mirror 'https://mirror.example.org/sherpa-onnx/v1.12.14/'` 指向存放同名原始压缩包的 HTTPS 目录，脚本会自动拼接文件名。
- DLL 与模型权重分别安装。安装包不包含本机下载的语音文件。要在离线机器使用，可在联网机器完成下载并退出应用，再按下表复制文件到目标用户的数据根目录。

| 相对目录 | 文件 | 用途 |
| --- | --- | --- |
| `models\runtime\` | `sherpa-onnx-c-api.dll`、`onnxruntime.dll` | 下载脚本的安装位置 |
| `runtime\` | 同一对 DLL，脚本同步写入 | 当前 Rust 端实际加载的位置 |
| `models\sensevoice\` | `model.int8.onnx`、`tokens.txt` | 本地语音转写 |
| `models\campplus\` | `campplus.onnx` | 本人声纹 |

若模型已下载却无法转写，先核对应用实际使用的根目录和 `runtime\` 中两个 DLL 的版本。若只有对方声音缺失，检查会议软件与系统输出设备是否一致。语音模型空闲约 10 分钟后会释放内存，下次使用会重新加载。

## 本地开发

按 [Tauri Windows 环境要求](https://v2.tauri.app/start/prerequisites/) 安装 Visual Studio Build Tools 的「使用 C++ 的桌面开发」和 Windows SDK。使用 x64 MSVC Rust stable、Clippy、Node.js 22、npm、pnpm 10 和 PowerShell 7。生成 MSI 如遇 `light.exe` 错误，请确认 Windows 可选功能中的 VBSCRIPT 已启用。

```powershell
cd windows
rustup default stable-x86_64-pc-windows-msvc
rustup component add clippy
npm install --global pnpm@10
pnpm install --frozen-lockfile
pnpm dev                  # 仅前端，http://localhost:1420
```

启动桌面端前先停止独立的 Vite 服务。项目的 `tauri` 脚本需要 PATH 中有 CLI。构建脚本会自动安装到构建目录，手动开发可按下列方式设置当前终端。

```powershell
npm install --prefix .\target\tauri-cli --no-save --no-package-lock @tauri-apps/cli@2.13.1
$env:PATH = "$PWD\target\tauri-cli\node_modules\.bin;$env:PATH"
pnpm tauri dev            # 自动启动 Vite 和 Rust 桌面端
```

调试提词小窗时可在启动前设置 `$env:EARPIECE_SHOW_COPILOT = '1'`。浏览器预览只能验证前端交互，录音、托盘、全局快捷键和防捕获需在 Windows 桌面端验证。

### 测试与打包

```powershell
cargo test --workspace
cargo clippy --workspace --all-targets -- -D warnings
pnpm test
pnpm build

# 一键构建，自行安装依赖并执行测试
.\scripts\build-windows.ps1                         # Debug
.\scripts\build-windows.ps1 -Release                # Release
.\scripts\build-windows.ps1 -Release -FetchRuntime  # 另装本机语音运行时
.\scripts\build-windows.ps1 -Release -SkipTests     # 跳过 Rust 测试、Clippy 和 Vitest

# 已配置 CLI 时也可直接打包
pnpm tauri build --bundles nsis,msi --target x86_64-pc-windows-msvc
```

Tauri 打包前通过 `beforeBuildCommand` 执行 `pnpm build`，包含 TypeScript 检查与 Vite 构建。脚本默认输出到 `target\x86_64-pc-windows-msvc\<debug 或 release>\bundle\`。若设置了 `CARGO_TARGET_DIR`，它会替换路径中的 `target`。查看 `nsis\*-setup.exe`、`msi\*.msi` 和脚本生成的 `SHA256SUMS.txt`。

[Windows 工作流](../.github/workflows/windows-release.yml) 在 Windows 目录或工作流变更的 PR 和分支推送、手动触发、推送 `v*` 标签时运行。构建成功后下载 Actions 中的 `earpiece-windows-x64`。仅推送版本标签会尝试发布，有写权限时创建或补充同名 Release，重跑会替换同名附件。发布前核对标签与 `Cargo.toml`、`package.json`、`src-tauri/tauri.conf.json` 的版本。当前流程未配置代码签名。

## 架构与排查入口

```mermaid
flowchart TD
  UI["React 五窗口 · src/"] <-->|"tauriClient.ts 命令和事件"| Shell["src-tauri · AppState"]
  Shell --> Platform["earpiece-win-platform · 路径、凭据、热键、窗口"]
  Shell --> Audio["earpiece-win-audio · WASAPI、分块、转写、声纹"]
  Audio -->|音频与逐字稿| Shell
  Shell --> Storage["earpiece-storage · SQLite、工作区、检索、导出"]
  Shell --> Copilot["earpiece-copilot · 翻译、提示、纪要"]
  Copilot --> LLM["用户配置的模型服务"]
  Shell -.-> Types["earpiece-types · 共享数据类型与接口"]
```

排查窗口操作从 `src/lib/tauriClient.ts` 对照 `src-tauri/src/commands.rs`。排查录音从 `src-tauri/src/state.rs` 跟到音频模块的 `wasapi.rs` 和 `asr.rs`。排查模型位置从平台模块的 `paths.rs` 开始。
