<div align="center">

<img src="A-ear/Assets.xcassets/AppIcon.appiconset/icon_256x256.png" width="104" alt="耳返图标" />

# 耳返 Earpiece

**开会时，只有你自己看得见的 Mac「隐形提词器」**

看过演唱会的人都知道，歌手耳朵里都戴着一副**「耳返」**：台下观众什么都听不见，但歌手能听见节拍和实时提示，所以永远不会忘词、不会抢拍。  
我们做的，就是装在你 Mac 里的这副「隐形耳返」：**共享屏幕时别人看不见它，但整场会它都在悄悄帮你翻代码、译英语、递台词，挂断电话顺手把纪要和待办全理好。**

<sub>不用拉机器人进会 · 不用找主持人要权限 · 不弹窗提示「正在录制」 · 数据全留自己硬盘 · MIT 永久免费开源</sub>

<h3>
  🌐 <a href="https://vibeinging.github.io/Earpiece/">访问官方网站（在线体验 &amp; 一键下载）</a>
  &nbsp;&nbsp;|&nbsp;&nbsp;
  👉 <a href="https://github.com/vibeinging/Earpiece/releases">GitHub Releases 下载安装包</a>
</h3>

<p>
  <code>macOS 14.0+（M 芯片 &amp; Intel 都能装）</code> &nbsp;|&nbsp;
  <a href="https://github.com/vibeinging/Earpiece/releases/latest">最新版 v0.2.0（通用版 &amp; Intel 专享版）</a> &nbsp;|&nbsp;
  <code>本地 10ms 查代码</code> &nbsp;|&nbsp;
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

为了把上面这四件事彻底解决，我们没搞花哨的云端账号，而是在 Mac 底层死磕了 5 件事：

### 1. 共享屏幕也看不见的「隐身小窗」（`⌥⌘E`）
通话中按一下 **`⌥⌘E`**，耳返小窗就会浮在手边。我们在 macOS 窗口底层直接开了系统级防捕获属性——**哪怕你正在腾讯会议、飞书、Zoom 里投屏演示，对方屏幕上也干干净净，只有你自己看得见提示。**
- **对方话里藏着什么顾虑？** 一眼给你标出来；
- **该怎么接话？** 实时给你**两条不同态度的口语原话**，不用动脑子，照着念就行，还会提示你怎么自然插话；
- **对方飙英语？** 原话底下**实时滚出中文字幕**，连给你的接话提示都配好了「地道英文照念句 + 中文意思」；开完会搜中文也能直接翻出那句英文。

### 2. 本地查代码压到「10 毫秒以内」，对方说错了当场亮 `⚠️`
开会前花 **10 秒**，把今天要聊的代码/文档文件夹和以前相关的老会议勾进去（支持 `.swift / .py / .go / .ts / .rs / .java / .md / .pdf / .docx` 等）。  
开会时只要对方问到具体逻辑，不用你动手搜，耳返在本地 **不到 10 毫秒**（比人眨一次眼还快 30 倍）就能把对应的代码文件路径和上次会议的原话翻出来递到嘴边。  
**更狠的是：如果对方记错了线上逻辑或以前的结论，小窗会当场亮起 `⚠️` 提醒你哪里对不上。** 而且 `.env*`、私钥、证书默认碰都不碰，没搜到的代码一行都不会往外发。

### 3. 不装虚拟声卡、不拉机器人，左右声道直接分清「我」和「对方」
不用找主持人要权限，不会拉机器人进会，也不会弹任何录制提示。  
只要检测到微信语音、腾讯会议、飞书、钉钉、Zoom、Teams、FaceTime 或网页通话响起：**左声道只录你的麦克风（「我」），右声道走系统音频底层回环录电脑里的声音（「对方」）。**  
戴着 AirPods / 蓝牙耳机照样录得清清楚楚，绝不把蓝牙强行切进渣音质通话模式；平时听网易云、QQ 音乐、Apple Music、Spotify 或刷视频还会自动跳过，绝不把伴奏录进纪要。

### 4. 塞进本地多语种小模型，8G 内存轻薄本和老 Intel 电脑也不卡
系统自带听写一遇到“中英夹杂 + 技术词”就满屏乱码。我们直接内置了开源 **`SenseVoice-Small`** 端侧语音小模型，还会自动拿你项目里的类名、接口名给同音字纠错。  
担心本地跑模型吃内存？我们专门做了动态内存管家：**开完会闲置满 10 分钟，模型自动从内存卸载，干干净净腾出约 450MB 内存。哪怕是 8G 内存的 MacBook Air，或者几年前的老款 Intel Mac，照样丝滑运行。**

### 5. 8 秒认出你的声音 + 挂断 30 秒待办自动挂上屏幕顶
- **8 秒录一句你的声音**：办公室隔壁工位聊得再热闹，没你开口就自动折叠成「旁听」，绝不乱塞进你的待办；开大会只听不说，点一下「闭麦听会（仅电脑声）」就只录对方，硬件静音键还会自动联动。
- **挂断 30 秒出纪要和悬浮待办**：精炼好的重点和待办自动挂进屏幕最上方的极简小条——**鼠标滑过去就展开，点哪条待办直接跳回当时的总结，点一下时间戳立刻回听那句原声。** 还能一键导出 `earpiece` Skill，让 Claude Code、Codex、Antigravity 直接查你以前的会议记录。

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

### 3. 两种录音模式，还带可选的手机/手表伴侣端
- **📞 仅通话 / 开会时自动录（默认推荐）**：平时静悄悄待命，不开麦、几乎零占用；一检测到通话立刻切入双轨录音并跳出 **「我 / 对方」双轨电平**。菜单栏一排直切 **「全天录 / 仅通话 / 暂停」**，也能顺手勾选 **「电脑声」** 录直播或网课。
- **🕰️ 全天持续记忆（可选 iPhone / Watch 伴侣端）**：Mac 版自己就能完整用；如果你经常离开工位去会议室面谈，可以用 Xcode 自编译装上开源的 iPhone / Apple Watch 伴侣端（手表支持**垂腕纯黑隐蔽模式**，`DEVELOPMENT_TEAM=<你的TeamID> scripts/ios.sh`），回到电脑边上自动局域网加密同步回来。

<table>
  <tr>
    <td width="34%" align="center">
      <img src="assets/screenshots/ios-timeline.png" width="240" alt="iPhone 端时间轴界面" />
      <br /><sub><b>iPhone 伴侣端</b>（可选自编译 · 手机本地转文字 + 自动传回 Mac）</sub>
    </td>
    <td width="66%" align="center">
      <img src="assets/screenshots/watch-modes.png" alt="Apple Watch 待机、录音中与纯黑息屏界面" />
      <br /><sub><b>Apple Watch 端</b>（可选自编译 · 省电录 · 抬腕打标记 · 垂腕纯黑息屏）</sub>
    </td>
  </tr>
</table>

---

## 3 步用起来

1. **下载安装**：去 [官方网站](https://vibeinging.github.io/Earpiece/) 或 [GitHub Releases](https://github.com/vibeinging/Earpiece/releases) 下好安装包，双击把 **Earpiece.app** 拖进「应用程序」：
   - **通用版（M1–M4 / Intel 都能用）**：`Earpiece-0.2.0.dmg`
   - **Intel 专享轻量版（仅 `x86_64`）**：`Earpiece-0.2.0-intel-x86_64.dmg`
2. **点两下授权，顺手配好模型**：
   - 跟着弹窗允许**麦克风**和**「仅系统音频录制」**（不用给录屏画面权限），选好喜欢的录音模式。
   - 在「设置 → AI 与声纹」里一键下好本机 **`SenseVoice-Small`** 离线语音模型，再填上你自己的大模型（DeepSeek、OpenAI、豆包，或者本机免费不联网的 Ollama / ModelDock 都行；极速模型不填就默认用主模型）。
3. **会前 10 秒勾目录，会中按 `⌥⌘E` 叫出小窗**：
   - 会前选好项目文件夹、勾一下相关的老会议，写一句本场目标；
   - 电话一通按 **`⌥⌘E`** 唤出隐身小窗，切中文会议、英语同传或双语模式就行；挂断 30 秒自动出纪要和顶部待办。
   - **常用快捷键**：`⌥⌘E` 开关耳返小窗 · `⌘K` 搜历史 · `⌥⌘R` 开始/暂停录音 · `⌥⌘N` 随手记一笔
   - **后续更新**：有新版会按你的芯片架构静默提醒，也能在「设置 → 存储与更新 → 软件更新」一键升级重启。

> [!NOTE]
> **老版本 `A-ear` 怎么升级？** 第一次打开新版 `Earpiece` 之前，先退出旧版 `A-ear`。打开后它会自动把 `~/Library/Application Support/A-ear` 里的老数据原封不动搬到 `~/Library/Application Support/Earpiece/earpiece.sqlite3`，以前的录音、文字、纪要和声纹零丢失（因为换了应用名，系统可能会让你重新勾一次录音权限）。

---

## 我们的诚意底牌

市面上能做实时转写 + 翻译 + AI 纪要的工具，动辄 **每月几十到上百元订阅费**，限制转写时长，还逼着你把所有的商业对话上传到别人的云端服务器。

而 **耳返 Earpiece** 把底牌摊开给你看：

- **不用注册账号，没有月费，MIT 协议永久免费开源**。
- **数据 100% 存在你自己电脑硬盘里**：录音、逐字稿、声纹和代码索引全在本地，没有后台遥测；接上本机免费的 **Ollama / ModelDock**，甚至连网都不用连。
- **代码里的密码文件碰都不碰**：建索引时硬性跳过 `.env*`、`*.pem`、`*.key` 等敏感文件；没命中的代码正文绝不外发，只有真的触发查证时才把命中的几行和当前对话发给你自己配置的模型。
- **钥匙串存 Key，旧录音到期自动删**：API Key 加密存在苹果系统钥匙串里；静音片段自动扔掉，旧录音可设 7 天 / 30 天后自动清理，只留几乎不占空间的文字记录。

---

## 常见问题

<details>
<summary><b>1. 共享屏幕的时候，别人真的看不到我的耳返小窗吗？</b></summary>

平时**看不到**。耳返小窗在底层开启了 macOS 系统级的防捕获属性（`NSPanel.sharingType = .none`），在腾讯会议、飞书、Zoom、Teams 等常规屏幕共享或系统录屏中都会自动隐身。不过各家客户端版本或外接硬件采集卡实现偶尔有差异，第一次开重要会议前，建议在共享预览画面里顺眼确认一次。

</details>

<details>
<summary><b>2. 中英混着聊听得准吗？8G 内存或老 Intel 电脑跑得动吗？</b></summary>

听得挺准的。耳返自带开源 **`SenseVoice-Small`** 离线语音模型，专门对付中英夹杂和标点断句，还会拿你绑定项目里的类名、接口名自动纠偏，比系统自带听写少很多乱码。  
性能方面：M 芯片走 GPU 加速，Intel 电脑走 CPU 加速，而且**闲着 10 分钟不用会自动卸载模型，腾出约 450MB 内存**，8G 内存的 MacBook Air 和 Intel 老电脑都能流畅用（不想用也能随时切回苹果自带语音识别）。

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
<summary><b>5. iPhone 和 Apple Watch 伴侣端在哪下？必须装吗？</b></summary>

**不用必须装**——Mac 版单独就能用全套功能。手机和手表端是可选的开源伴侣端，目前没上 App Store，想要的话克隆仓库后用 Xcode 自己签名装到真机就行（`DEVELOPMENT_TEAM=<你的TeamID> scripts/ios.sh`）。

</details>

---

<details>
<summary><b>🛠️ 开发者文档（目录结构 / 本地编译 / 调试环境变量 / 测试 / 公证发版 / Agent Skill CLI）</b></summary>

### 目录结构
- `Sources/AearCore/`：纯核心业务层（WAL 双连接 SQLite 存储、情景切分、日导出、Skill 导出、LLM 流式客户端、局域网安全、按架构匹配的 `ReleaseUpdater`）
  - `Sources/AearCore/Copilot/`：毫秒级本地代码/文档/历史混合检索引擎（`WorkspaceIndexer`、`FastSearchTokenizer`、`Store+CopilotSearch`）、三层恒定窗口流式副驾引擎（`MeetingCopilotEngine`、`CopilotStreamParser`、`QuestionAndClaimDetector`）、英语实时双语同传（`LiveTranslationService`）与代码热词拼音消歧（`GlossaryCorrector`）
- `Sources/AearAudio/`：音频与端侧 ML（CoreAudio `AUHAL`、`SystemAudioTap`、`MeetingDetector`、缓冲写盘 `ChunkWriter`、CoreML Silero VAD、`CAM++` 声纹、`SenseVoiceService` 端侧多语种小模型与闲置内存卸载、多引擎 `SpeechEngine`、`LiveTranscriber`、`LanSyncServer`）
- `Sources/aearctl/`：命令行批处理与演示数据工具（`probe` / `demo-seed` / `transcribe` / `drain` / `export-skill`）
- `A-ear/`：macOS 菜单栏 App、防投屏副驾悬浮窗（`StealthCopilotPanel`、`CopilotCoordinator`）、双栏记录阅读器、待办清单、桌面悬浮待办条与自动更新控制器
- `A-ear-iOS/` & `A-ear-Watch/`：iPhone 与 Apple Watch 可选开源伴侣端
- `website/`：官方网站源码（通过 `.github/workflows/pages.yml` 自动部署到 GitHub Pages）
- `Tests/`：XCTest 单元测试（`AearCoreTests` + `AearAudioTests`）
- `scripts/`：开发构建（`app.sh`）、真机调试（`ios.sh`）、CLI（`cli.sh`）与公证发版脚本（`release.sh`）

### 调试与迁移环境变量
- `EARPIECE_DATA_DIR`：指定独立数据目录（设置后自动跳过默认 `A-ear -> Earpiece` 数据及偏好迁移；启动参数兼容历史 `AEAR_*` 前缀）。
- `EARPIECE_SHOW_COPILOT=1`：应用启动时自动弹出耳返副驾悬浮窗，方便本地 UI 与流式联调。

### 环境要求与常用命令

需要 Xcode 26+、`xcodegen`（`brew install xcodegen`）和 `gh`（发布时用）。

```zsh
# 运行全部单元测试
swift test

# 生成 Xcode 工程并运行 macOS App（经 LaunchServices 启动以确保 TCC 权限归属正确）
scripts/app.sh

# 编译安装 iPhone + Apple Watch 伴侣端到已连接真机
DEVELOPMENT_TEAM=<你的TeamID> scripts/ios.sh

# 同时构建并公证 Universal 通用包与纯 Intel (x86_64) 包（可选加 --publish 自动发布 GitHub Release）
scripts/release.sh --notarize --also-intel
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
