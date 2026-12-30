<div align="center">

<img src="A-ear/Assets.xcassets/AppIcon.appiconset/icon_256x256.png" width="104" alt="耳返图标" />

# 耳返 Earpiece

**开会时，只有你自己看得见的桌面「隐形提词器」（macOS & Windows）**

<a href="https://vibeinging.github.io/Earpiece/demo/"><img src="website/demo/lab.webp" width="720" alt="播放 60 秒组会演示。导师突然点名，去掉数据增强后，准确率降了多少？" /></a>

**[▶ 观看 60 秒组会演示](https://vibeinging.github.io/Earpiece/demo/)** · [下载视频](https://github.com/vibeinging/Earpiece/releases/download/v0.2.0/Earpiece-Lab-Demo-zh-CN.mp4)

导师追问实验数据，耳返自动核对实验表和上周的组会记录，给出回复建议，标明数据出处。

<sub>macOS 开发版演示 · 示例数据 · 合成旁白<br />角色原型 上善无形 · 鲸鱼娘设计 ZipZipPipe · 视频及封面改编自 DSH-Grind 演示，按 <a href="https://creativecommons.org/licenses/by-nc-sa/4.0/deed.zh-hans">CC BY-NC-SA 4.0</a> 分享</sub>

看过演唱会的人都知道，歌手耳朵里都戴着一副**「耳返」**：台下观众什么都听不见，但歌手能听见节拍和实时提示，所以永远不会忘词、不会抢拍。  
我们做的，就是装在你电脑里的这副「隐形耳返」：**共享屏幕时别人看不见它，但整场会它都在悄悄帮你翻代码、译英语、递台词，挂断电话顺手把纪要和待办全理好，还能直接接进 DeepSeek Harness（DSH）、Codex、Claude Code 接着改代码。**

<sub>macOS &amp; Windows 双端支持 · 不用拉机器人进会 · 不用找主持人要权限 · 不弹窗提示「正在录制」 · 数据全留自己硬盘 · MIT 永久免费开源</sub>

<h3>
  🌐 <a href="https://vibeinging.github.io/Earpiece/">访问官方网站（在线体验 &amp; 一键下载）</a>
  &nbsp;&nbsp;|&nbsp;&nbsp;
  👉 <a href="https://github.com/vibeinging/Earpiece/releases">GitHub Releases 下载安装包</a>
</h3>

<p>
  <code>macOS 14.0+（M 芯片 &amp; Intel）</code> &nbsp;|&nbsp;
  <a href="windows/README.md"><code>Windows 10/11（Tauri + WASAPI）</code></a> &nbsp;|&nbsp;
  <a href="plugins/dsh-earpiece/README.md"><code>DSH 插件 @vibeinging/dsh-earpiece</code></a> &nbsp;|&nbsp;
  <code>零预索引，实时 grep 查代码</code> &nbsp;|&nbsp;
  <a href="LICENSE">MIT 免费开源</a>
</p>

[为什么做耳返](#为什么做耳返) · [我们是怎么死磕解决的](#我们是怎么死磕解决的) · [界面预览](#界面预览) · [3 步用起来](#3-步用起来) · [我们的诚意底牌](#我们的诚意底牌) · [常见问题](#常见问题)

</div>

---

## 为什么做耳返

说实话，做这个工具之前，我们发现市面上的“AI 会议纪要”全在干同一件事——**等开完会，给你发一篇几千字没人看的流水账。**

可真正让人冒冷汗的，明明是**正在开会的那 45 分钟**啊：

- **突然被点名问细节，脑子一片空白**  
  正开着方案评审会，老板或客户突然问：*“上次说的那个超时重试逻辑，代码里到底设的几秒？跟上礼拜定的一样吗？”*  
  你明明写过，可一时半会儿哪记得到在哪一行？当场切 IDE 翻代码手忙脚乱，胡乱答一句又怕当众翻车。
- **听懂了字面意思，没反应过来怎么接话**  
  对方绕了一大圈说*“这个排期我们再评估一下资源”*，话里有话是在推活还是嫌工作量大？怎么回既不把话说死、又能把球接住？想插句话，又总找不到自然的口子。
- **跨国会 / 英文讨论，慢半拍就彻底掉队**  
  对方一连串英语飙过来，带点口音再夹几个缩写，等你脑子里翻译完上一句，话题已经跳到下一页了；轮到你开口，嘴边的话又不知道英文怎么说才地道。
- **想用 AI 记个会，结果社死又闹心**  
  买了个每月几十上百块的云端会议助手，一进腾讯会议或 Zoom，它先派个“AI 机器人”闯进会议室，或者全屏弹窗**「某某正在录制会议」**——跟客户聊敏感业务时尴尬得脚趾抠地；更别提戴着 AirPods 分不清谁是谁、中英混聊转出一堆乱码、隔壁工位同事聊晚饭吃啥都被算成了你的待办。

---

## 我们是怎么死磕解决的

为了把上面这四件事彻底解决，我们没搞花哨的云端账号，而是在桌面系统底层死磕了 5 件事：

### 1. 共享屏幕也看不见的「隐身小窗」（Mac `⌥⌘E` / Win `Alt+Ctrl+E`）
通话中按一下快捷键，耳返小窗就会浮在手边。我们在窗口底层直接开了系统级防捕获属性（macOS `NSPanel.sharingType = .none` / Windows `SetWindowDisplayAffinity(WDA_EXCLUDEFROMCAPTURE)`）——**哪怕你正在腾讯会议、飞书、Zoom 里投屏演示，对方屏幕上也干干净净，只有你自己看得见提示。**
- **对方话里藏着什么顾虑？** 一眼给你标出来；「对话焦点」下方自动保留**整场历史提词**，随时上下滚动回看前面的查证与建议；
- **该怎么接话？** 实时给你**两条不同态度的口语原话**，不用动脑子，照着念就行，还会提示你怎么自然插话；
- **对方飙英语？** 原话底下**实时滚出中文字幕**，连给你的接话提示都配好了「地道英文照念句 + 中文意思」；开完会搜中文也能直接翻出那句英文；
- **自由缩放、会中切工作区、挂断保留复盘**：任意拖拽边缘或右下角手柄调整小窗尺寸并自动记忆；开会中途忘选项目目录？直接在小窗里一键关联/切换工作区且不断字幕；挂断电话后小窗**不会自动关掉、也不清空现场记录**，同时在顶部显示自动总结进度，等你复盘完再手动关闭。

**会中只看自己需要的提示。** 浮窗左上角有两个独立开关：开启「自动提词」，耳返会在对方提问、点名或谈到先前约定时查资料、给出回复建议；开启「自动翻译」，英语发言下方会显示中文。两项都能随时暂停，原话和手动提问仍可用。使用前请先启用副驾并配置好 AI 模型。

### 2. 会上实时 `grep` 最新代码，对方说错了当场亮 `⚠️`
开会前花 **10 秒**，把今天要聊的代码/文档文件夹和以前相关的老会议勾进去（支持 `.swift / .py / .go / .ts / .rs / .java / .md / .pdf / .docx` 等）。  
对方问“超时设了几秒？”，模型会把口语换成 `timeout` 这样的代码词，在本地实时 `grep`，读命中的几行，再对照上次会议的原话。**小窗先显示正在查什么，再流式给出结论和出处。**  
**更狠的是：如果对方记错了线上逻辑或以前的结论，小窗会当场亮起 `⚠️` 提醒你哪里对不上。** 查代码采用**零预索引**，会前只留目录、README 摘要等信息，没有源码倒排索引常驻内存。刚保存的改动马上就能查，大仓库也不会只搜前 4,000 个文件。

### 3. 不装虚拟声卡、不拉机器人，左右声道直接分清「我」和「对方」
不用找主持人要权限，不会拉机器人进会，也不会弹任何录制提示。  
只要检测到微信语音、腾讯会议、飞书、钉钉、Zoom、Teams、FaceTime 或网页通话响起：**左声道只录你的麦克风（「我」），右声道走系统音频底层回环录电脑里的声音（「对方」）。**  
戴着 AirPods / 蓝牙耳机照样录得清清楚楚，绝不把蓝牙强行切进渣音质通话模式；平时听网易云、QQ 音乐、Apple Music、Spotify 或刷视频还会自动跳过，绝不把伴奏录进纪要。

### 4. 塞进本地多语种小模型，8G 内存轻薄本和老 Intel 电脑也不卡
系统自带听写一遇到“中英夹杂 + 技术词”就满屏乱码。我们直接内置了开源 **`SenseVoice-Small`** 端侧语音小模型，还会自动拿你项目里的类名、接口名给同音字纠错。  
担心本地跑模型吃内存？我们专门做了动态内存管家：**开完会闲置满 10 分钟，模型自动从内存卸载，干干净净腾出约 450MB 内存。哪怕是 8G 内存的 MacBook Air，或者几年前的老款 Intel Mac，照样丝滑运行。**

### 5. 8 秒认出你的声音 + 挂断即出「五段式」正式纪要与悬浮待办
- **8 秒录一句你的声音**：办公室隔壁工位聊得再热闹，没你开口就自动折叠成「旁听」，绝不乱塞进你的待办；开大会只听不说，点一下「闭麦听会（仅电脑声）」就只录对方，硬件静音键还会自动联动。
- **挂断立刻封存转写，自动生成五段式高管级纪要**：即使在全天录音模式下，挂断电话也会立刻切分并转写尾段，同时按新通话事件自动拆分 5 分钟内连打的两通电话。内置**五段式平实公文风纪要引擎**（`核心结论` → `核心现状/业务痛点梳理` → `解决方案/落地路径规划` → `后续行动安排` → `待办`），优先结合 `[我的速记]` 纠正 ASR 谐音、破除时间流水账、过滤个人排期寒暄并做角色抽象；一键复制即可直接发群，支持一键重新生成，提炼出的待办自动挂上屏幕顶部极简悬浮条——**鼠标滑过去就展开，点时间戳立刻回听原声。**

---

## 界面预览

### 1. 会议记录、双语逐字稿和自动纪要
每天的通话和面谈自动按场次分好：左边选哪场会（零碎杂音自动折起来），右边直接看 **AI 理好的重点和待办**，往下拉就是分清「我 / 对方」的原话（英语会自带中文译文）——点任意时间立刻**听当时原声**，按 **`⌘K`** 随时搜历史。

<p align="center">
  <img src="assets/screenshots/mac-timeline.png" width="820" alt="耳返 Mac 双栏记录阅读器与对话总结界面" />
</p>

### 2. 待办清单 & 屏幕顶部小悬浮条
会上答应要办的事自动收进「待办清单」，还能在屏幕最上面挂一条极简悬浮条——**鼠标滑过去自动展开**，点「固定」就能拖到顺手的地方，**点哪条待办都能直接跳回那场会的总结**。

<table>
  <tr>
    <td width="64%" align="center">
      <img src="assets/screenshots/mac-todos.png" alt="Mac 待办清单页面" />
      <br /><sub><b>待办清单汇总页</b>（能筛选、一键复制，也能直接回听原话）</sub>
    </td>
    <td width="36%" align="center">
      <img src="assets/screenshots/mac-floating-todo.png" width="320" alt="Mac 桌面顶部悬浮待办条" />
      <br /><sub><b>屏幕顶部悬浮条</b>（鼠标滑过展开 / 固定常驻 / 点开看总结）</sub>
    </td>
  </tr>
</table>

### 3. 开完会直接进 AI 写代码：DSH 左侧栏独立插件 · MCP Server · Agent Skill

开会只是上半场，落地改代码、拆任务才是下半场。耳返支持**两种独立使用形态**，底层共享同构本地库（`earpiece.sqlite3` + `live.json`）：

- **DeepSeek Harness（DSH）官方左侧栏插件 [`@vibeinging/dsh-earpiece`](plugins/dsh-earpiece/README.md)**（Mac / Windows 通用，**无需安装桌面 App 也能独立开箱即用**）：
  ```sh
  dsh plugin --profile web add -w @vibeinging/dsh-earpiece
  ```
  装好后在 DSH 左侧栏直接出现 **「耳返」工作台**：一键在 DSH 内启用本机录音引擎与 `SenseVoice-Small` 离线模型，支持「仅会议 / 持续录音」自动监听与「闭麦听会」；零碎环境音自动折叠、会中随手记 `[我的速记]`、点原话直接回听录音；**挂断电话自动调用 DSH Agent 生成五段式纪要与待办**（无需另填 API Key），并可在内嵌的当前工作区对话里直接对照会议原话改代码、勾掉待办。
- **标准 MCP Server & Agent Skill**：在桌面版「设置 → 连接外部 AI」里一键接入 **Codex / Claude Code / Cursor / Antigravity**，随时直接问 AI *“查一下今天评审会敲定的超时细节，顺手帮我改完”*。

---

## 3 步用起来

1. **下载安装**：去 [官方网站](https://vibeinging.github.io/Earpiece/) 或 [GitHub Releases](https://github.com/vibeinging/Earpiece/releases) 获取对应平台的安装包：
   - **macOS 14.0+**（双击拖进「应用程序」）：通用版 `Earpiece-0.2.1.dmg`（M1–M4 / Intel）或 Intel 专享轻量版 `Earpiece-0.2.1-intel-x86_64.dmg`
   - **Windows 10/11**（NSIS `.exe` / `.msi`，支持 WASAPI 进程回环与防投屏隐身）：见 [Windows 使用与构建说明](windows/README.md)（由 GitHub Actions `Windows release` 自动打包，也可本地一键构建）
2. **点两下授权，顺手配好模型**：
   - 跟着弹窗允许**麦克风**和系统音频采集（macOS 为「仅系统音频录制」，无需录屏画面权限；Windows 走原生 WASAPI 无需虚拟声卡）。默认推荐 **「仅通话 / 开会时自动录」**，平时静默待命零打扰，检测到会议自动双轨开录。
   - 在「设置 → AI 与声纹」里一键下好本机 **`SenseVoice-Small`** 离线语音模型，再填上你自己的大模型（DeepSeek、OpenAI、豆包，或者本机免费不联网的 Ollama / [Mako](https://github.com/vibeinging/mako) 都行；极速模型不填就默认用主模型）。
3. **会前或会中一键关联目录，挂断自动收口**：
   - 会前（或开会中途直接在小窗内）选好项目文件夹、勾一下相关的老会议；
   - 电话一通按 **`⌥⌘E`**（Windows 为 **`Alt+Ctrl+E`**）唤出可自由缩放的隐身小窗，切中文会议、英语同传或双语模式；挂断即刻自动生成五段式纪要与顶部待办，小窗保持打开方便复盘。
   - **常用快捷键**：
     - macOS：`⌥⌘E` 开关耳返小窗 · `⌘K` 搜历史 · `⌥⌘R` 开始/暂停录音 · `⌥⌘N` 随手记一笔
     - Windows：`Alt+Ctrl+E` 开关耳返小窗 · `Ctrl+K` 搜历史 · `Alt+Ctrl+R` 开始/暂停录音 · `Alt+Ctrl+N` 随手记一笔
   - **后续更新**：有新版会按你的平台架构静默提醒，也能在「设置 → 存储与更新 → 软件更新」检查升级。

---

## 我们的诚意底牌

市面上能做实时转写 + 翻译 + AI 纪要的工具，动辄 **每月几十到上百元订阅费**，限制转写时长，还逼着你把所有的商业对话上传到别人的云端服务器。

而 **耳返 Earpiece** 把底牌摊开给你看：

- **不用注册账号，没有月费，MIT 协议永久免费开源**。
- **数据 100% 存在你自己电脑硬盘里**：录音、逐字稿和声纹都存在本地，查代码也在本机完成，没有后台遥测；接上本机免费的 **Ollama / [Mako](https://github.com/vibeinging/mako)**，甚至连网都不用连。
- **代码里的密码文件碰都不碰**：扫描目录和查代码时一律跳过 `.env*`、`*.pem`、`*.key` 等敏感文件；如果接入远程模型，相关对话和查到的代码片段可能会发给你配置的服务。
- **系统级安全存 Key，旧录音到期自动删**：API Key 加密存在 macOS 钥匙串 / Windows 凭据管理器里；静音片段自动扔掉，旧录音可设 7 天 / 30 天后自动清理，只留几乎不占空间的文字记录。

---

## 常见问题

<details>
<summary><b>1. 共享屏幕的时候，别人真的看不到我的耳返小窗吗？</b></summary>

平时**看不到**。耳返小窗在底层开启了系统级防捕获属性（macOS 为 `NSPanel.sharingType = .none`，Windows 10 2004+ / Win11 为 `SetWindowDisplayAffinity(WDA_EXCLUDEFROMCAPTURE)`），在腾讯会议、飞书、Zoom、Teams 等常规屏幕共享或系统录屏中都会自动隐身。不过各家客户端版本或外接硬件采集卡实现偶尔有差异，第一次开重要会议前，建议在共享预览画面里顺眼确认一次。

</details>

<details>
<summary><b>2. 中英混着聊听得准吗？8G 内存或老电脑跑得动吗？</b></summary>

听得挺准的。耳返自带开源 **`SenseVoice-Small`** 离线语音模型，专门对付中英夹杂和标点断句，还会拿你绑定项目里的类名、接口名自动纠偏，比系统自带听写少很多乱码。  
性能方面：M 芯片走 GPU 加速，Intel Mac / Windows 走 CPU / ONNX 加速，而且**闲着 10 分钟不用会自动卸载模型，腾出约 450MB 内存**，8G 内存轻薄本和老电脑都能流畅用。

</details>

<details>
<summary><b>3. 戴蓝牙耳机开会、听歌会被拖垮音质吗？</b></summary>

不会。它只走麦克风输入和系统音频回环，不会把蓝牙耳机强行切到低音质通话模式；开了「仅通话自动录」之后，平时听歌看视频完全不会触发录音。

</details>

<details>
<summary><b>4. 办公室周围人说话很多，怎么防止同事闲聊变成我的待办？</b></summary>

在主窗口时间轴最上面花 8 秒录一句「我的声音」就行。以后只要没检测到你开口、也不是日历上的会议，周围闲聊会自动标成「旁听」，不生成总结和待办；线上开大会不想说话时，还能一键点「闭麦听会（仅电脑声）」。

</details>

<details>
<summary><b>5. Windows 版和 macOS 版功能一致吗？数据通用吗？</b></summary>

核心体验完全一致：防投屏隐身小窗、WASAPI 进程/系统回环双轨分人、自动检测开会、本地实时 `grep` 查代码、SenseVoice 离线识别与闲置卸载、`CAM++` 声纹、以及 Mini-Pi 问 AI 全部齐备。两端的本地数据库 `earpiece.sqlite3` 与 `live.json` 结构 **100% 同构**，配套的 `@vibeinging/dsh-earpiece` 插件和 Agent Skill 在 Mac 与 Windows 上通用。详见 [windows/README.md](windows/README.md)。

</details>

---

## 友情链接

- **[Mako](https://github.com/vibeinging/mako)** — 面向 Apple Silicon Mac 的原生大模型工作台与本机 Agent 钥匙串安全网关（`127.0.0.1:17321` 统一回环网关，可直接为耳返提供完全离线的本机大模型推理与密钥隔离路由）。
- **[DSH Desktop](https://dshdesktopstation.com/)** — DeepSeek Harness 社区桌面发行版（配合 [`@vibeinging/dsh-earpiece`](plugins/dsh-earpiece/README.md) 插件，实现开完会直接在 DSH 里核对原话、多窗口改代码并自动勾掉耳返待办）。

---

<details>
<summary><b>🛠️ 开发者文档（Monorepo 结构 / Mac &amp; Windows &amp; DSH 插件构建测试 / 环境变量 / 发版）</b></summary>

### 目录结构
- **macOS 客户端 & 核心库（Swift）**
  - `Sources/AearCore/`：纯核心业务层（WAL SQLite 存储、情景切分、目录摘要与按需读盘检索 `WorkspaceIndexer`、三层恒定窗口流式副驾 `MeetingCopilotEngine`、英语同传、Mini-Pi Agent Loop、标准 stdio `EarpieceMCPServer`、Skill 导出）
  - `Sources/AearAudio/`：音频与端侧 ML（CoreAudio `AUHAL`、`SystemAudioTap`、`MeetingDetector`、CoreML Silero VAD、`CAM++` 声纹、`SenseVoiceService`）
  - `Sources/aearctl/`：命令行工具与无头守护进程（`daemon` / `probe` / `transcribe` / `drain` / `export-skill`）
  - `A-ear/`：macOS 菜单栏 App、防投屏副驾悬浮窗、双栏记录阅读器、待办清单与桌面悬浮待办条
- **Windows 客户端 & 无头引擎（Tauri v2 + Rust 7-Crate + React/TS）**
  - `windows/crates/`：`earpiece-types`、`earpiece-storage`、`earpiece-copilot`、`earpiece-win-audio`（WASAPI Process Loopback / `IAudioSessionManager2` / `sherpa-onnx`）、`earpiece-win-platform`（`WDA_EXCLUDEFROMCAPTURE` / Windows 凭据管理器 / 自启）、`earpiece-daemon`（与 Mac `aearctl daemon` 同协议的 10 命令 NDJSON 无头引擎）
  - `windows/src-tauri/` & `windows/src/`：Tauri v2 桌面总装与 5 窗口 React/TS 界面
  - `.github/workflows/windows-release.yml`：Windows CI 门禁与 NSIS `.exe` / `.msi` 自动发版
- **DeepSeek Harness（DSH）官方插件**
  - `plugins/dsh-earpiece/`：`@vibeinging/dsh-earpiece` 独立 npm 包（Node 内置 `node:sqlite` 零编译、6 个 DSH Agent 工具含 `earpiece_save_summary`、DSH 左侧栏独立工作台、一键装引擎与离线模型、会后自动调用 DSH Agent 生成五段式纪要、零碎片段折叠与速记读写、原声回放、兼容 Mac `aearctl daemon` 与 Windows `earpiece-daemon`）
- **其他**：`website/`（官网源码）、`Tests/`（XCTest）、`scripts/`（`app.sh` / `cli.sh` / `release.sh`）

### 调试环境变量
- `EARPIECE_DATA_DIR`：指定独立数据目录（Mac / Windows / DSH 插件通用）。
- `EARPIECE_SHOW_COPILOT=1`：应用启动时自动弹出耳返副驾悬浮窗，方便本地 UI 与流式联调。

### 常用开发与验证命令

```zsh
# 1. macOS 端（需要 Xcode 26+ / xcodegen）
swift test
scripts/app.sh                                     # 启动 macOS App
swift build --product aearctl                      # 构建 Mac CLI / 无头 daemon
scripts/release.sh --notarize --also-intel         # 构建并公证 Universal & Intel 包

# 2. Windows 端（需要 Rust + Node 22+ + pnpm）
cd windows
cargo test --workspace                             # 运行全 7 个 Rust Crate 单测
pnpm test && pnpm build                            # 运行前端单测与生产构建
# Windows 本地打包（PowerShell）：.\scripts\build-windows.ps1 -Release -FetchRuntime

# 3. DSH 插件（@vibeinging/dsh-earpiece）
cd plugins/dsh-earpiece
pnpm install && pnpm run check                     # lint + typecheck + 75 单测 + 构建 + 包体纯度校验
dsh plugin --profile web add -w "$PWD"             # 本地装入 DSH web profile 联调
```

### Agent Skill 命令行工具

导出后的 `scripts/earpiece_read.py` 仅依赖 Python 3 标准库并以只读模式打开数据库：

```sh
python3 scripts/earpiece_read.py read                     # 读取今天完整对话（含 [实时] 内容）
python3 scripts/earpiece_read.py recent --hours 2         # 读取最近 2 小时对话与速记
python3 scripts/earpiece_read.py search "关键词" --days 7  # 关键词检索（--days 0 查全部）
python3 scripts/earpiece_read.py status                   # 查看待转写数量与数据路径
```

</details>

<div align="center">
  <br />
  <sub>基于 <a href="LICENSE">MIT License</a> 开源</sub>
</div>
