# Fish Pocket 本机命令

模型的工具列表在整个会话里固定不变：它在每次请求的最前面，中途变一次，整段对话就要按未命中重读。所以工作台浏览器和 iOS 设备能力不作为工具出现，而是两个固定的命令，经已有的 `bash` 调用。新会话从 Skill 目录看到 `device`、`browser-cli` 两个 skill 的一句话说明，知道有这两个命令；用之前加载对应的 skill（几千字），不去读两万字的 `ios-environment`。

例外是本地通知 `notify`：它要和 DSH 的 `schedule_create` 并排出现，模型才会把「20 分钟后提醒我」交给它，所以它仍是常驻的工具（`engine/plugins/ios-native/cli.mjs` 的 `LISTED`）。常驻也不会让列表变化。以后只有「模型做决定时必须看得到、否则会被别的工具抢走」的小能力才加进 `LISTED`。

| 命令 | 作用 |
| --- | --- |
| `device --help` | 列出当前调用者可用的设备能力，每项一行，带动作 |
| `device calendar --help`、`device calendar list` | 查看参数、查询日程 |
| `device reminders create --title '交水费'` | 在「提醒事项」App 里加一条 |
| `browser --help`、`browser help upload` | 从已安装的浏览器目录读取动作和参数 |
| `browser screenshot`、`browser pdf --path page.pdf` | 返回图片、保存工作区 PDF |

引擎为每次命令临时解析当前调用者的原生定义，经 DSH 的 `tools.resolve` 和 `tools.execute` 执行，结束后释放。原生处理器负责系统授权、写入确认、取消反馈及活动记录。新增的设备定义由同一注册入口提供给 CLI，浏览器动作以 Swift 的 `BrowserCatalog` 为准。
