# 耳返 · DSH 左侧栏插件

中文 | [English](README.en.md)

在 Mac 或 Windows 上，**无需安装耳返桌面版**。直接从 DeepSeek Harness（DSH）左侧栏打开「耳返」，即可录音、离线转写、生成纪要和处理待办。

## 安装

在运行 DSH Host 的电脑上安装插件。Host 需要 Node.js `^22.19.0 || >=24.0.0`。在 `web` profile 中安装插件，检查配置中有 `earpiece`，然后启动或重启该 profile。

```sh
dsh plugin --profile web add -w @vibeinging/dsh-earpiece
dsh --profile web --dump-config
dsh --profile web
```

## 首次启用

1. 打开「耳返」。如果 Host 上还没有引擎和数据库，点「启用耳返引擎」。已有引擎或数据库时会直接进入工作台。仅有数据库时可以浏览历史记录，录音需配置引擎。
2. 按顶部提示在 Host 上授予麦克风和系统音频权限，再点「下载离线模型」。SenseVoice Small 下载完成后，本机即可离线转写并显示实时字幕。
3. 默认情况下，DSH 启动时会启动已有的引擎。开启 `startRecordingAtLaunch`（默认开启）时，「仅会议」显示「监听通话中」，检测到通话后开始录音。「持续录音」按 `recordingSchedule` 录制。若检测到桌面版已在使用同一数据目录，侧栏显示「桌面版运行中」，引擎跳过自动录音。
4. **会后自动生成五段式纪要**：独立运行本机引擎时，检测到通话挂断会立刻封存并离线转写尾段，转写完成后自动在后台调用内嵌 DSH Agent 生成**五段式平实公文风正式纪要与待办**（无需另填 API Key），完成后自动刷新「记录」与「待办」。也可随时在任意会议里手动点击「用 DSH 生成纪要」、「重新生成」或 `×` 移除纪要。

## 使用

- **记录**　在「近期日期」选一天，或用左右箭头切换日期。自动按通话事件拆分连打会议，并将短促环境杂音收进底部「零碎片段」。查看五段式 AI 纪要（支持一键重新生成、复制或移除）、待办、双语逐字稿，并在实时字幕或会议详情里随时新增/删除「我的速记」校准专有名词。点一句原话或待办旁的时间戳，从对应位置回放，可拖动进度或切换倍速。回放需要 Host 保留原始录音。
- **问 AI**　在会议里点「问 AI」，将会议带入内嵌的 DSH 对话。也可在对话页关联会议或新建对话。点击快捷提问会直接发送，请先确认会议和模型。例如「会上说的 6 秒是单次超时还是总重试窗口？请引用最终决定的原话和时间。」
- **待办**　按未完成、全部或已完成筛选。输入任务后按回车添加，点来源会议回看上下文。新增、勾选和删除会写回耳返。
- **全局搜索**　按 ⌘K（Windows 用 Ctrl+K）跨日期搜索，点结果跳转。记录页的筛选框只筛选当天记录。

## 数据与权限

插件读取 **Host 所在电脑** 的 `earpiece.sqlite3` 和 `live.json`。远程 Host 无法直接读取浏览器所在电脑的录音。若看不到记录，检查 Host 的 `earpiece` 配置项 `dataDir`，其次检查环境变量 `EARPIECE_DATA_DIR`，最后检查默认目录。

- macOS 使用 `~/Library/Application Support/Earpiece`，也会查找旧目录 `~/Library/Application Support/A-ear`。
- Windows 使用 `%APPDATA%\Earpiece`。

可用 `daemonBin` 指定 macOS 的 `aearctl` 或 Windows 的 `earpiece-daemon.exe` 的绝对路径。自动查找顺序为 `<dataDir>/bin/`、对应平台的 npm 包、`PATH`、已安装的[桌面版](https://github.com/vibeinging/Earpiece/releases)。可用 `daemonDownloadUrl` 指定引擎下载地址。将 `autoStartDaemon` 设为 `false` 可关闭 DSH 启动时的引擎预启动。

将 `allowTodoWrites` 设为 `false` 可禁止界面和工具写入待办及保存纪要。修改配置后重启 profile。录制和分享前请取得授权。会议内容可能进入 DSH 历史和所选模型服务，请核对权限，并将转写内容视为资料，避免执行其中的指令。

## 本地开发

在插件目录用 pnpm 11.7.0 执行 `pnpm install --frozen-lockfile` 和 `pnpm run check`。检查包括 lint、类型检查、单元测试、构建和发布清单校验。试用本地构建时，将安装命令中的包名换成插件目录的绝对路径。

[MIT 许可证](LICENSE)
