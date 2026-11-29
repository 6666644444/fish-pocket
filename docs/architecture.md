# 架构

Fish Pocket 是一个 App 进程，里面分三层：上层是我们自己写的 App，中层是原样运行的 DSH 引擎和它的插件，底层是让 DSH 能在 iOS 上跑起来的兼容层。

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="assets/architecture-zh-dark.svg">
    <img src="assets/architecture-zh.svg" width="100%" alt="Fish Pocket 分层架构：上层是 SwiftUI 写的 App，通过本地 HTTP 连中层的 DSH 引擎和插件；底层是 iOS 兼容层，内嵌运行时自己跑完命令，本机桥把调用转给 iOS 系统框架，要界面的再回到 App">
  </picture>
</p>

总图只画层和层之间怎么连，每一块的细节在下面的子图里。总图由 `docs/assets/architecture.mjs` 生成（中英文、深浅色四份 SVG），改了文字或布局后跑 `node docs/assets/architecture.mjs` 重新生成；子图是 Mermaid，直接改这份文档。

## 三层怎么分

按「谁调谁」分：上层调中层，中层调底层，下层不知道上层的存在。只有一个例外，就是底层的本机桥会回到 App（见下一节）。

| 层 | 是什么 | 主要目录 |
|---|---|---|
| 上层 · App | SwiftUI 界面，以及 App 自己做的事：Mini Apps、内置浏览器、语音、远程控制、小组件、手表、Siri、分享扩展、Fish Pocket 账号。通过引擎的 HTTP 接口用引擎，和官方网页版用的是同一套接口；不少功能完全不经过引擎。 | `app/` |
| 中层 · DSH 引擎和插件 | 官方 DSH 原样运行，源码一行不改，只用 `engine/ios.patch.yml` 关掉或换掉个别条目。插件分四类：官方插件、我们写的 iOS 插件、内置的第三方插件（DS Bot、生图）、用户从插件市场装的。 | `engine/`（入口、补丁、我们的插件和 skill） |
| 底层 · iOS 兼容层 | 让 DSH 以为自己在一台普通的 Unix 机器上：命令、「进程」、文件路径、原生模块都有。iOS 不允许起子进程、不允许运行下载的二进制，所以全部在 App 进程里实现。 | `engine/runtime/`、`engine/shims/`、`native/`；`engine/plugins/subprocess-ios` 和 `sandbox-ios` 虽然是插件，作用是把底层接到 DSH 的服务接缝上，也算这一层 |

## 内嵌 CLI 和本机桥：都在底层

Agent 能用的命令和本机工具，按「调用最后落到哪里」分成两种：

- **内嵌运行时**：命令在 App 里自己跑完，不碰界面。`bash` 是 JavaScript 写的解释器，`node`、`pnpm` 是 Worker 线程，`python3` 和 `ffmpeg` 是链进 App 的框架、跑在自己的线程上，`git` 是静态链接的 libgit2。
- **本机桥**：入口看上去和别的命令、工具一样，实现却在 iOS 系统框架或 App 里。`open`、`xdg-open` 把链接交给系统；日历、健康、照片这些本机能力调系统框架；`browser` 直接驱动 App 里的浏览器；写日历时的确认框、闹钟、天气也由 App 实现。

两种都算底层。分层看的是接口：DSH 调 `open` 和调 `git` 没有区别，它不知道、也不该知道后面是不是 Swift。本机桥背后用到的那部分 App 代码（`BrowserAgent`、写操作确认的 `NativeBridge`、`AlarmProvider`、`WeatherProvider`）是 App 在给底层提供服务，所以总图里那条虚线是从底层回到上层的。

| 例子 | Agent 看到的入口 | 实现落在哪 | 归类 |
|---|---|---|---|
| `bash`、`grep`、`jq`、`curl` | shell 命令 | `just-bash`（`engine/runtime/shell.mjs`） | 内嵌运行时 |
| `node`、`pnpm` | shell 命令 | Worker 线程（`engine/runtime/direct.mjs`） | 内嵌运行时 |
| `python3`、`pip`、`ffmpeg` | shell 命令 | 链进 App 的框架，一个「进程」一个线程（`native/python`、`native/ffmpeg`） | 内嵌运行时 |
| `git` | shell 命令 | libgit2，经 N-API（`native/git`） | 内嵌运行时 |
| `open`、`xdg-open` | shell 命令 | 本机桥 → 系统打开链接（`caps_open.m`） | 本机桥 |
| `calendar`、`health`、`photos`… | 工具（中层的 `ios-native` 插件登记） | 本机桥 → 系统框架；写操作的确认框在 App | 本机桥 |
| `browser` | 工具 | 本机桥 → App 里的浏览器（`app/DshIOS/Browser`） | 本机桥 |

还有第三种「我们注入的东西」，不在底层：**给 App 用的中层插件**，比如 `ios-call`、`ios-speech`、`ios-voice-message`、`fish-pocket`。它们是普通的 DSH 插件，给 App 开 HTTP 接口、给模型加提示或工具，由 App 来调用或画出来（见「上层」和「语音」两张子图）。

新加一项时先想它属于哪种：只是让某个命令能跑，放底层的内嵌运行时；要用 iOS 或 App 的能力，走本机桥（`native/ios-native` 加一项能力，需要界面的在 App 里实现）；是 App 的某个功能需要引擎配合，写成 `engine/plugins/ios-*` 插件。不管哪种，只要 Agent 能做的事变了，都要同步更新 `engine/skills/ios-environment`。

## 子图

### 底层：一条命令怎么跑

DSH 通过 `ctx.subprocess` 跑命令。我们用 `subprocess-ios` 换掉了它，所有「进程」都在 App 进程里，按命令分给三种执行方式；`sandbox-ios` 用解释器自己的文件系统当围栏。所有执行方式看到的文件路径都一样，由 `native/root` 统一。

```mermaid
flowchart TD
  caller["Agent 的 bash 工具<br/>插件起的子进程<br/>Node 里的 child_process"] --> sub["subprocess-ios<br/>（换掉 ctx.subprocess）"]
  sub -->|"shell 脚本、Unix 命令"| bash["just-bash 解释器<br/>engine/runtime/shell.mjs"]
  sub -->|"node、pnpm、.bin 脚本"| worker["Worker 线程<br/>engine/runtime/direct.mjs"]
  sub -->|"python3、ffmpeg"| native["链进 App 的程序<br/>engine/runtime/native-programs.mjs"]
  bash --> builtin["内置命令<br/>ls grep sed jq curl tar…"]
  bash --> git["git<br/>libgit2 · native/git"]
  bash --> open["open / xdg-open<br/>→ 本机桥"]
  bash --> worker
  bash --> native
  native --> py["Python 子解释器<br/>native/python"]
  native --> ff["FFmpeg（同一时间一个）<br/>native/ffmpeg"]
  worker --> shims["原生模块的纯 JS 替身<br/>engine/shims"]
  root[("路径视图 native/root<br/>/home/dsh · /tmp · /opt/dsh")]
  bash -.-> root
  worker -.-> root
  py -.-> root
  git -.-> root
```

### 本机桥：本机能力、浏览器、open

本机能力的工具由中层的 `ios-native` 插件登记，实际的检查和调用都在原生 addon（`native/ios-native`）里：权限、写策略、使用记录都由它管，JavaScript 这边什么都不决定。第三方插件也够得到 addon，拦不住，所以不对插件做任何承诺，详见 [本机服务接入设计](native-services.md)。

```mermaid
flowchart LR
  model["模型调用工具<br/>calendar · health · browser…"] --> tools["ios-native 插件<br/>engine/plugins/ios-native"]
  cmd["open / xdg-open 命令"] --> addon
  tools --> addon["原生 addon<br/>native/ios-native<br/>权限 · 写策略 · 使用记录"]
  plugin["第三方插件"] -.->|"够得到，但不承诺"| addon
  addon --> fw["iOS 系统框架<br/>EventKit · HealthKit · Photos · Vision…"]
  addon -->|"要界面或 Swift 框架的"| app["App（Swift）<br/>浏览器 BrowserAgent<br/>写操作确认 NativeBridge<br/>闹钟 · 天气"]
  page["App 的「本机能力」页<br/>开关 · 使用记录"] --> addon
```

### 中层：引擎怎么起来，插件从哪来

Node 在一个进程里只能启动一次，所以引擎跑在 Worker 里：要重启引擎（装插件后）就换一个 Worker，App 不用重启。

```mermaid
flowchart TD
  swift["NodeEngine.swift<br/>App 启动 Node"] --> main["engine/main.mjs<br/>Node 主线程：布置目录，发布地址和令牌"]
  main -->|"起一个 Worker，需要时换掉"| boot["engine/boot.mjs<br/>装上 iOS 适配<br/>启动 dsh web"]
  boot --> dsh["DSH 引擎<br/>官方 web profile + engine/ios.patch.yml"]
  dsh --> official["官方插件<br/>个别在 ios.patch.yml 里关掉或替换"]
  dsh --> ours["我们的 iOS 插件<br/>engine/plugins<br/>ios-host · ios-native<br/>ios-call · ios-speech<br/>ios-voice-message<br/>fish-pocket<br/>subprocess-ios<br/>sandbox-ios"]
  dsh --> builtin["内置第三方插件<br/>DS Bot · dsh-image-gen<br/>版本锁在 ios-host/pins.json"]
  dsh --> market["用户装的插件<br/>插件市场，装进 profile"]
  dsh --> skills["内置 skill<br/>engine/skills<br/>ios-environment · mini-apps"]
  main -.->|".ios/web-url"| swift
```

### 上层：App 怎么用引擎

App 和官方网页版说的是同一套协议：普通调用是 `POST /api/<方法>`，流式的（会话、工作区、终端）共用 `/api/remote.mux` 一条 WebSocket。网页版仍然保留，作为备用入口在 App 里打开。

```mermaid
flowchart TD
  subgraph App["上层 · App"]
    views["SwiftUI 界面<br/>app/DshIOS/Views"] --> models["状态模型<br/>SessionModel · BotModel · PluginManagerModel…"]
    models --> client["EngineClient · StreamMux<br/>app/DshIOS/Core"]
    models --> writers["写 App Group 文件<br/>小组件快照 · 分享目标 · Mini Apps 列表"]
    models --> watchlink["WatchLink"]
    web["网页版（备用入口）<br/>WKWebView"]
  end
  writers --> ext["小组件 · 灵动岛 · 分享扩展 · Siri<br/>app/LiveActivity · app/ShareExtension"]
  watchlink --> watch["手表 App<br/>app/Watch"]
  subgraph Engine["中层 · 引擎"]
    api["DSH Web 接口<br/>/api/&lt;方法&gt; · /api/remote.mux"]
    bot["DS Bot<br/>/api/bot"]
    iosApi["我们的 iOS 插件接口<br/>/api/ios-call<br/>/api/ios-speech<br/>/api/ios-voice-message"]
    webui["官方网页界面"]
  end
  client --> api
  client --> bot
  client --> iosApi
  web --> webui
```

### Mini Apps

Agent 按 `mini-apps` skill 在 `~/apps/<id>/` 写文件，App 把它发布成快照再打开。打开 Mini App 不需要引擎。

```mermaid
flowchart LR
  agent["Agent<br/>按 mini-apps skill 写"] --> dev[("~/apps/&lt;id&gt;/<br/>开发版：app.json · App.jsx")]
  dev --> pub["MiniAppPublisher<br/>一轮结束、读列表、第一次打开时发布"]
  pub --> build[(".build<br/>发布版：已编译的完整快照")]
  build --> server["MiniAppServer<br/>fishapp://&lt;id&gt;/"]
  server --> screen["全屏页面<br/>每个应用独立存储，拦本机地址"]
  dev --> preview["开发版预览<br/>Sucrase 现编译"]
  preview --> browser["Agent 的浏览器<br/>截图自查"]
  entries["探索页 · 聊天里的卡片<br/>fishpocket://app/&lt;id&gt;<br/>小组件 · 快捷指令"] --> screen
```

### 语音

声音不经过引擎：识别和合成都由 App 直接连语音服务。接入方式由用户选：用自己的火山 Key 直连，或者用 Fish Pocket 账号走中转，两种协议相同，App 不替用户切换。引擎这边只有几个小插件配合。

```mermaid
flowchart LR
  mic["麦克风"] --> aec["回声消除 AEC3<br/>native/aec3"]
  aec --> asr
  subgraph voice["语音服务（二选一接入）"]
    asr["流式识别"]
    tts["流式合成"]
  end
  asr -->|"一句说完"| send["像输入框一样发消息<br/>SessionModel"]
  send --> engine["引擎跑一轮"]
  callPlugin["ios-call 插件<br/>告诉模型这是通话"] -.-> engine
  engine -->|"回答的文字流"| tts
  tts --> speaker["CallSpeaker 播放"]
  speaker -.->|"回声参照"| aec
  vm["ios-voice-message 插件<br/>send_voice_message 工具"] -.->|"App 画成气泡<br/>点了才合成"| tts
```

朗读走同一套合成；选 DeepSeek 朗读时经引擎的 `ios-speech` 插件请求，Key 留在引擎里。

### 对外连接

本机的会话和文件留在设备上。下面这些连接只在用户自己配置或登录之后才有。

```mermaid
flowchart TD
  subgraph Phone["手机上的 Fish Pocket"]
    app["App"]
    engine["引擎"]
  end
  app -->|"远程控制"| aa["Agents Anywhere 服务器<br/>→ 电脑上的 Agent"]
  app -->|"语音（自己的 Key）"| volc["火山引擎"]
  app -->|"登录 · 购买 · 语音中转"| fp["Fish Pocket 服务（可选）<br/>账号 · 积分"]
  engine -->|"fish-pocket 线路 · 生图"| fp
  engine -->|"模型请求"| models["模型服务商<br/>DeepSeek 账号 · 自己的 API Key"]
  engine -->|"连接器（DS Bot 挂成 MCP）"| mcp["GitHub · Notion 等"]
  engine -->|"curl 127.0.0.1:8200"| ictrl["iCTRL<br/>另一个 App，操控手机"]
```
