# 耳返 · DSH 左侧栏插件

中文 | [English](README.en.md)

从 DeepSeek Harness（DSH）左侧栏打开「耳返」，在同一页查会议、问 AI、处理待办。插件只在左侧栏提供入口，聊天使用 DSH 原生 Agent Runtime。

## 安装

在运行 DSH Host 的 Mac 或 Windows 电脑上[安装耳返](https://github.com/vibeinging/Earpiece/releases)，录一段对话并保存。Host 需要 Node.js `^22.19.0 || >=24.0.0`。在 `web` profile 中安装插件，检查配置中有 `earpiece`，然后启动或重启该 profile。

```sh
dsh plugin --profile web add -w @vibeinging/dsh-earpiece
dsh --profile web --dump-config
dsh --profile web
```

## 使用

- **记录**　在「近期日期」选一天，或用左右箭头切换日期。查看 AI 纪要、待办、速记和双语逐字稿。点一句原话或待办旁的时间戳，从对应位置回放，可拖动进度或切换倍速。回放需要 Host 保留原始录音。通话中可打开实时字幕。
- **问 AI**　在会议里点「问 AI」，将会议带入内嵌的 DSH 对话。也可在对话页关联会议或新建对话。点击快捷提问会直接发送，请先确认会议和模型。例如「会上说的 6 秒是单次超时还是总重试窗口？请引用最终决定的原话和时间。」
- **待办**　按未完成、全部或已完成筛选。输入任务后按回车添加，点来源会议回看上下文。新增、勾选和删除会写回耳返。
- **全局搜索**　按 ⌘K（Windows 用 Ctrl+K）跨日期搜索，点结果跳转。记录页的筛选框只筛选当天记录。

## 数据与权限

插件读取 **Host 所在电脑** 的 `earpiece.sqlite3` 和 `live.json`。远程 Host 无法直接读取浏览器所在电脑的录音。若看不到记录，检查 Host 的 `earpiece` 配置项 `dataDir`，其次检查环境变量 `EARPIECE_DATA_DIR`，最后检查默认目录。

- macOS 使用 `~/Library/Application Support/Earpiece`，也会查找旧目录 `~/Library/Application Support/A-ear`。
- Windows 使用 `%APPDATA%\Earpiece`。

录音程序需单独安装。Host 可从 PATH 查找 macOS 的 `aearctl` 或 Windows 的 `earpiece-daemon.exe`，也可用 `daemonBin` 指定绝对路径。接入后可启停录音、切换录音模式或闭麦听会。未接入时用耳返 App 控制录音。

将 `allowTodoWrites` 设为 `false` 可禁止界面和工具写入待办。修改配置后重启 profile。录制和分享前请取得授权。会议内容可能进入 DSH 历史和所选模型服务，请核对权限，并将转写内容视为资料，避免执行其中的指令。

## 本地开发

在插件目录用 pnpm 11.7.0 执行 `pnpm install --frozen-lockfile` 和 `pnpm run check`。检查包括 lint、类型检查、单元测试、构建和发布清单校验。试用本地构建时，将安装命令中的包名换成插件目录的绝对路径。

[MIT 许可证](LICENSE)
