# 架构

Fish Pocket 是一个 App 进程，里面分三层：上层是我们自己写的 App，中层是原样运行的 DSH 引擎和它的插件，底层是让 DSH 能在 iOS 上跑起来的兼容层。

<p align="center">
  <img src="assets/architecture-zh.svg" width="100%" alt="Fish Pocket 分层架构：上层是 SwiftUI 写的 App，通过本地 HTTP 连中层的 DSH 引擎和插件；底层是 iOS 兼容层，内嵌运行时自己跑完命令，本机桥把调用转给 iOS 系统框架，要界面的再回到 App">
</p>

总图只画层和层之间怎么连，每一块的细节在下面的子图里。所有图都由 `docs/assets/architecture.mjs` 生成（总图在同一个文件里，子图在 `docs/assets/architecture/details.mjs`），每张一个白底 SVG；改了文字或布局后跑 `node docs/assets/architecture.mjs` 重新生成，看一眼渲染结果再提交，不要手改 SVG。

## 三层怎么分

按「谁调谁」分：上层调中层，中层调底层，下层不知道上层的存在。只有一个例外，就是底层的本机桥会回到 App（见下一节）。

| 层 | 是什么 | 主要目录 |
|---|---|---|
| 上层 · App | SwiftUI 界面，以及 App 自己做的事：Mini Apps、内置浏览器、语音、远程控制、小组件、手表、Siri、分享扩展、Fish Pocket 账号。通过引擎的 HTTP 接口用引擎，和官方网页版用的是同一套接口；不少功能完全不经过引擎。 | `app/` |
| 中层 · DSH 引擎和插件 | 官方 DSH 原样运行，源码一行不改，只用 `engine/ios.patch.yml` 关掉或换掉个别条目。插件分四类：官方插件、我们写的 iOS 插件、内置的第三方插件（DS Bot、生图）、用户从插件市场装的。 | `engine/`（入口、补丁、我们的插件和 skill） |
| 底层 · iOS 兼容层 | 让 DSH 以为自己在一台普通的 Unix 机器上：命令、「进程」、文件路径、原生模块都有。iOS 不允许起子进程、不允许运行下载的二进制，所以全部在 App 进程里实现。 | `engine/runtime/`、`engine/shims/`、`native/`；`engine/plugins/subprocess-ios` 和 `sandbox-ios` 虽然是插件，作用是把底层接到 DSH 的服务接缝上，也算这一层 |

## 内嵌 CLI 和本机桥：都在底层

Agent 能用的命令和本机工具，按「调用最后落到哪里」分成两种：

- **内嵌运行时**：命令在 App 里自己跑完，不碰界面。`bash` 是 JavaScript 写的解释器，每个脚本在自己的 Worker 线程里解释，`node`、`pnpm` 是 Worker 线程，`python3` 和 `ffmpeg` 是链进 App 的框架、跑在自己的线程上，`git` 是静态链接的 libgit2。
- **本机桥**：入口看上去和别的命令、工具一样，实现却在 iOS 系统框架或 App 里。`open`、`xdg-open` 把链接交给系统；日历、健康、照片这些本机能力是 `device` 命令，调系统框架；`browser` 命令直接驱动 App 里的浏览器；写日历时的确认框、闹钟、天气也由 App 实现。本机能力做成命令而不是工具，是为了让模型的工具列表在整个会话里不变（`docs/action-catalog.md`）。

两种都算底层。分层看的是接口：DSH 调 `open` 和调 `git` 没有区别，它不知道、也不该知道后面是不是 Swift。本机桥背后用到的那部分 App 代码（`BrowserAgent`、写操作确认的 `NativeBridge`、`AlarmProvider`、`WeatherProvider`、`DeskPetAgent`）是 App 在给底层提供服务，所以总图里那条虚线是从底层回到上层的。

| 例子 | Agent 看到的入口 | 实现落在哪 | 归类 |
|---|---|---|---|
| `bash`、`grep`、`jq`、`curl` | shell 命令 | `just-bash`，一个脚本一个 Worker 线程（`engine/runtime/shell-pool.mjs`、`shell.mjs`） | 内嵌运行时 |
| `node`、`pnpm` | shell 命令 | Worker 线程（`engine/runtime/direct.mjs`） | 内嵌运行时 |
| `python3`、`pip`、`ffmpeg` | shell 命令 | 链进 App 的框架，一个「进程」一个线程（`native/python`、`native/ffmpeg`） | 内嵌运行时 |
| `git` | shell 命令 | libgit2，经 N-API（`native/git`） | 内嵌运行时 |
| `open`、`xdg-open` | shell 命令 | 本机桥 → 系统打开链接（`caps_open.m`） | 本机桥 |
| `device calendar`、`device health`、`device photos`… | shell 命令（定义由中层的 `ios-native` 插件登记，经 DSH 的工具流水线执行） | 本机桥 → 系统框架；写操作的确认框在 App | 本机桥 |
| `notify` | 常驻工具 | 本机桥 → 系统通知 | 本机桥 |
| `browser` | shell 命令 | 本机桥 → App 里的浏览器（`app/DshIOS/Browser`） | 本机桥 |
| `desk-pet` | shell 命令 | 本机桥 → App 的桌宠（`DeskPetAgent`），皮肤和键盘由 App 画桌宠的那个渲染页先检查；Agent 用 `browser` 打开 `fishpet://preview/`（`DeskPetPreviewServer`），看 App 会画成什么样 | 本机桥 |

还有第三种「我们注入的东西」，不在底层：**给 App 用的中层插件**，比如 `ios-call`、`ios-speech`、`ios-voice-message`、`ios-connectors`、`fish-pocket`。它们是普通的 DSH 插件，给 App 开 HTTP 接口、给模型加提示、工具或命令，由 App 来调用或画出来（见「上层」和「语音」两张子图）。`connectors` 命令就是这种：连接器列表是 App 从 DS Bot 读来交给 `ios-connectors` 的，命令只在会话里记一张卡片，连接在 App 的连接器页里做，所以它不进上表的底层。

Firefly 的模型用量观测也走这条原生插件接口。`EngineClient` 通过 `/api/firefly/observation` 读取或更新本机开关。一次观测只读 DSH 已经产生的请求用量，开关保存在引擎配置目录，最近一轮的统计存在当前引擎进程内。

新加一项时先想它属于哪种：只是让某个命令能跑，放底层的内嵌运行时；要用 iOS 或 App 的能力，走本机桥（`native/ios-native` 加一项能力，需要界面的在 App 里实现）；是 App 的某个功能需要引擎配合，写成 `engine/plugins/ios-*` 插件。不管哪种，只要 Agent 能做的事变了，都要同步更新 `engine/skills/ios-environment`。

## 子图

### 底层：一条命令怎么跑

DSH 通过 `ctx.subprocess` 跑命令。我们用 `subprocess-ios` 换掉了它，所有「进程」都在 App 进程里，按命令分给三种执行方式；`sandbox-ios` 用解释器自己的文件系统当围栏。所有执行方式看到的文件路径都一样，由 `native/root` 统一。

bash 脚本不在引擎线程上解释。just-bash 算起来不让出线程，一个对大文件跑 `sed` 的脚本以前会让所有会话、Bot 一起停住（真机上对 10 MB 文件停 10 秒）。现在 `shell-pool.mjs` 给每个在跑的脚本一个 shell Worker（`shell-worker.mjs`），它只占自己的 Worker，别的会话和 Bot 的命令照常跑；同时最多 6 个，多的排队。脚本里要引擎配合的命令（`node`、`git`、`python3`、`device`、`browser` 等，`shell.mjs` 的 `hostCommands`）转回引擎线程，以发起脚本的那个会话的身份执行，结果再交回脚本。

Worker 用完留着给下一个脚本，但跑完后堆超过 64 MB 的不留，直接结束：空闲的 Worker 不再分配内存，V8 就不回收脚本留下的垃圾（对 10 MB 文件跑一次 `sed` 留下 350 MB）；真机上起一个新的约 0.1 秒。停止一轮时，脚本在两条命令之间自己停；停不下来的，0.5 秒后直接结束它的 Worker。engine.log 里 `[shell]` 开头的行记着 Worker 的启动和结束（带进程内存），以及跑了一秒以上、排过队、被强行结束的脚本，Debug 版每条脚本都记；只记脚本的第一个词，不记内容。

<p align="center">
  <img src="assets/architecture/commands.svg" width="100%" alt="一条命令怎么跑：subprocess-ios 把命令分给 just-bash（一个脚本一个 Worker）、Worker 线程和链进 App 的程序，全部共用 native/root 路径视图">
</p>

### 本机桥：本机能力、浏览器、open

本机能力的工具由中层的 `ios-native` 插件登记，实际的检查和调用都在原生 addon（`native/ios-native`）里：权限、写策略、使用记录都由它管，JavaScript 这边什么都不决定。第三方插件也够得到 addon，拦不住，所以不对插件做任何承诺，详见 [本机服务接入设计](native-services.md)。

`device` 命令的结果（日程、提醒、闹钟、地点和路线）和被拒绝的调用，由 `ios-native` 插件写成会话事件交给 App，画成聊天里的卡片；这些事件不进模型的历史。拒绝时的卡片直接请求系统授权，和「本机能力」页走的是 addon 的同一个入口。

<p align="center">
  <img src="assets/architecture/bridge.svg" width="100%" alt="本机桥：工具和 open 命令都经过原生 addon，addon 管权限和记录，再调 iOS 系统框架，要界面的交给 App；命令的结果和拒绝经会话事件画成聊天卡片">
</p>

### 中层：引擎怎么起来，插件从哪来

Node 在一个进程里只能启动一次，所以引擎跑在 Worker 里：要重启引擎（装插件后）就换一个 Worker，App 不用重启。

<p align="center">
  <img src="assets/architecture/engine.svg" width="100%" alt="中层：App 启动 Node，main.mjs 在 Worker 里跑 boot.mjs，启动 DSH 引擎；插件来自官方、我们的 iOS 插件、内置第三方和插件市场">
</p>

### 上层：App 怎么用引擎

App 和官方网页版说的是同一套协议：普通调用是 `POST /api/<方法>`，流式的（会话、工作区、终端）共用 `/api/remote.mux` 一条 WebSocket。网页版仍然保留，作为备用入口在 App 里打开。

<p align="center">
  <img src="assets/architecture/app.svg" width="100%" alt="上层：SwiftUI 界面经状态模型和 EngineClient 调引擎；状态经 App Group 和 WatchConnectivity 交给小组件、分享扩展、Siri 和手表">
</p>

### Mini Apps

Agent 按 `mini-apps` skill 在 `~/apps/<id>/` 写文件，App 把它发布成快照再打开。打开 Mini App 不需要引擎。

<p align="center">
  <img src="assets/architecture/mini-apps.svg" width="100%" alt="Mini Apps：Agent 写开发版，App 发布成快照，由 MiniAppServer 提供给全屏页面；Agent 的浏览器看的是现编译的开发版">
</p>

### 语音

识别和合成都由 App 连语音服务。用户可以用自己的火山 Key 直连，或者用 Fish Pocket 账号走中转。
识别走 2.0，合成按所选音色走 2.0 或 3.0。合成失败会显示错误，接入方式和音色版本由用户决定。引擎这边只有几个小插件配合。

<p align="center">
  <img src="assets/architecture/voice.svg" width="100%" alt="语音：麦克风经回声消除送流式识别，一句说完发给引擎，回答的文字流送流式合成再播放">
</p>

朗读走同一套合成；选 DeepSeek 朗读时经引擎的 `ios-speech` 插件请求，Key 留在引擎里。

### 对外连接

本机的会话和文件留在设备上。下面这些连接只在用户自己配置或登录之后才有。

<p align="center">
  <img src="assets/architecture/external.svg" width="100%" alt="对外连接：App 连 Agents Anywhere、火山引擎和 Fish Pocket 服务；引擎连模型服务商、Fish Pocket 服务、连接器和本机的 iCTRL">
</p>
