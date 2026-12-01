# 决定记录（DECISIONS.md）

每条记录写明四件事：定了什么、为什么这么定、还考虑过哪些方案、要改回去怎么办。

## D1 技术分工：SQLite 和检索放在 Node（node:sqlite），Swift 只负责界面和系统能力（2026-11-25，M1）

- **定了什么**：学习库的读写、迁移、检索、各种状态机，都放在 `engine/plugins/learning/` 里，用 Node 24 自带的 `node:sqlite`。Swift 侧只负责界面、桥接，以及 PDFKit、Keychain、NLEmbedding、后台任务这些只有原生代码能做的事。
- **为什么**：
  - DSH 自己的会话检索（`@deepseek-ai/dsh-session-query-sqlite` 0.2.2-rc.4）就是 `import("node:sqlite")` 加 FTS5，用同一套东西最省事，也不用另起一套；
  - 如果把 SQL 放到 Swift，每次查询都要多走一层 JS↔Swift 的往返，还得新写一套绑定；
  - iOS 上 V8 很可能跑在 jitless 模式下，WASM（sql.js、wa-sqlite）不一定能用。
- **考虑过的其他方案**：
  - Swift 侧调用系统自带的 `libsqlite3`，通过一个窄桥只暴露 exec、query、事务三个原语，SQL 仍然由 Node 组装；
  - WASM 版 SQLite；
  - JSON 文件加原子写入。
- **要改回去怎么办**：`store.mjs` 是唯一出现 SQL 的地方，换后端只需要改这一个文件，接口不变。
- **现状**：node:sqlite 在 iPhone 模拟器的 NodeMobile 上能不能用，**还没有验证**（交给 M1 的模拟器检查，见 D5）。

## D2 学习库放在 `$DSH_HOME/learning/learning.db`（M1）

- **为什么**：
  - `engine/runtime/recovery.mjs` 的 `settingsFiles()` 会把 `$DSH_HOME` 根目录和 `profiles/web` 里所有不超过 1 MB 的文件都当成设置，启动时打检查点，「恢复」时回滚，「重置」时移走。把库放在下一层的子目录里，这几种操作就都碰不到它；
  - `Documents` 目录会被「文件」App 共享出去，所以也不能放那里。
- **测试**：`learning-store.test.mjs` 里的「the library lives where recovery never takes it for a setting」，直接断言 `settingsFiles()` 的结果里不包含学习库的任何文件。
- **考虑过的其他方案**：`DSH_IOS_DATA`（`/home/dsh/.ios`）。没选它，因为那是 App 和引擎之间交换小文件的目录。
- **要改回去怎么办**：改 `libraryFile()`，再写一次性的搬移逻辑。M1 不需要。

## D3 文件标识和版本（M1）

- `PRAGMA application_id = 0x4C524E31`（'LRN1'），和 DSH 会话检索用的 1146308689 不重复。schema 版本记在 `user_version` 里。
- 打开时遇到下面三种情况就拒绝，并且不改动文件：application_id 不是我们的；库里已经有表但不带 id；版本比当前代码新。
- 迁移按顺序执行，每一步只新增东西，不删、不重写。

## D4 中文检索：trigram FTS5，查询词有 1 到 2 个字时退回 LIKE（M1）

- **为什么**：
  - DSH 用的 `unicode61` 分词器会把一整段连续的中文当成一个词，中文基本搜不到；
  - trigram 能做任意子串匹配，但只认 3 个字及以上。本机 SQLite 3.54 实测：「函数的」能命中，「函数」返回空；
  - 所以只要有一个查询词少于 3 个字，整个查询就改用 `LIKE`（`%`、`_`、`\` 都会转义）。
- **如果 SQLite 不带 trigram**：迁移 v2 会在 `meta.fts` 里记成 `none`，之后全部走 LIKE。这条路径有测试覆盖，用 `fts: false` 跑同一组用例。
- **考虑过的其他方案**：自己在 JS 里做 bigram 分词再建倒排表；ICU 分词器（nodejs-mobile 是 small-icu，不一定有）。
- **参数**：查询词按空白切分，词与词之间是 AND 关系，最多取 8 个词。

## D5 CI：新增 ubuntu job，只跑 `learning-*.test.mjs`（M1）

- **为什么**：
  - 公开仓库用 Linux 机器免费，几分钟就能出结果；
  - 其他引擎测试是按 App 的 macOS/iOS 目录结构写的（路径、shell、git addon）。本机 Windows + Node 26 的基线结果是 229 个用例里 32 个失败，全部来自这些上游测试，和学习功能无关。在 Linux 上跑它们说明不了我们的改动对不对，反而会让 job 一直是红的。
- **固定 Node 版本**：用 `24.20`，和 nodejs-mobile 24.20.0 一致。本机是 Node 26，最终以 CI 的结果为准。
- **macOS job 上的 node:sqlite 和 trigram 检查**：放到 M1 的第二步（Swift 部分）再加，用一个独立的新脚本，不改上游的 `conformance.mjs`。
- **要改回去怎么办**：在 `ios-ci.yml` 里删掉 `engine-tests` 这个 job。

## D6 接口：插件自己注册路由 `/api/learning/<method>`（M1）

- 写法参照 `ios-voice-message` 和 `ios-speech`，用 `ctx.connection.fetch.register`，和引擎共用同一个端口和 cookie，不另起服务。
- 方法名统一用 `learning` 前缀，下面分 `notebooks.*`、`notes.*`、`memories.*`、`status`，完整清单见 `docs/PLAN.md` 第 9 节。
- 学习库在第一次收到请求时才打开，不在引擎启动时打开。这样它出问题不会拖住或者卡死引擎启动。

## D7 界面入口：设置页里新增一个「学习」分区（M1）

- **决定**：在设置页「插件 / 自动化」那个分区下面，新增一个只有一行「学习」的分区。点进去是「学习记忆」入口和笔记本列表。代码放在 `app/DshIOS/Learning/`。
- **理由**：不改任何已有的行和页面，对现有功能没有影响，也最容易和上游合并。首页的 Tab 结构比较复杂（自适应 Tab，iPad 和 Duo 上一共三种布局），风险更高。
- **替代方案**：在探索页加一张卡片，或者在首页加一个 Tab。等功能多起来、在真机上看过之后再考虑。
- **回退**：删掉 `SettingsView.swift` 里新增的那 5 行。
- **未验证**：界面外观和交互只保证能编译通过，还没在模拟器或真机上看过。

## D8 Swift 和 Node 之间的桥接（M1）

- `LearningAPI` 只负责格式，不发请求：请求路径、请求体编码、响应解码、错误转换都在这里，所以 XCTest 不用启动引擎就能测。`LearningClient` 用引擎的 session 发请求，cookie 也沿用引擎的。
- 错误统一转成 `LearningError(kind, message, status)`。HTTP 200 但返回的数据形状不对，也按传输错误处理，不会当成成功静默吞掉。

## D9 模拟器上的 SQLite 验证：新增脚本，不改上游的 conformance 测试（M1）

- 新增 `scripts/test-learning-sim.sh` 和 `native/root/test/learning-sqlite.mjs`，写法照 `test-root-sim.sh`：不启动 App，在模拟器里直接用真实的 NodeMobile 加文件系统视图，跑 node:sqlite、trigram 分词，以及插件 store 的中文检索。
- 放在 CI macOS job 的单元测试之后执行，限时 10 分钟。

## D10 翻译（M1）

- 新增 34 条文案，en、es、ja、ko、zh-Hant 五种语言都按 CLAUDE.md「界面翻译」的要求逐条直接翻译，没有用简繁转换工具。zh-Hant 用台湾用词（儲存、裝置、搜尋、新增、建立）。
- 改法是在 `Localizable.xcstrings` 的 `strings` 末尾插入文本，文件其余部分一个字节都没动。以后 Xcode 同步时可能会重新排序，不影响结果。
- `scripts/strings-coverage.mjs` 结果：五种语言都是 3631/3631。

## D11 学习模式用随包 skill 加每轮注入，不用 Agent 预设（2026-11-25，M2）

- 查过的结论：
  - **skill 能直接复用**：`dsh-skill-filesystem` 已经从 `engine/skills`（随包根，rank 600）和 `$DSH_HOME/skills`（用户根，rank 400）加载 skill，格式是 `<name>/SKILL.md` 加 YAML 头（必填 `name`、`description`，可选 `whenToUse`、`metadata` 等），目录有监视，不用重启。
  - **Agent 预设不适合**：`dsh-agent-preset-registry` 不扫描目录，新增预设要往 profile 里装一份 bundle patch；用户一旦覆盖某个预设，会替换整份子插件列表，以后上游对它的修改也合不进来。为了三段提示词去改 profile，风险比收益大。
- 做法：三种模式写成三个随包 skill（learning-qa / learning-socratic / learning-quiz），学习插件在 `agent/pre-step` 里把模式说明注入学习会话（写法照 ios-call 的通话提示）。同一份 SKILL.md 既是注入的来源，也能在任何会话里 `/名称` 调用，只有一份文本。
- 注入只给学习库里记了模式的会话。普通会话一律原样通过，不改变现有功能的行为（总控第四节）。

## D12 模式说明只完整注入一次，之后每轮一行提醒（M2）

- 完整说明每轮都放会让长会话的上下文越来越大（每份 1.3–1.8 KB）。所以一个会话第一次进入某个模式时放完整正文，之后只放一行提醒，提醒里告诉模型看不到说明时去加载对应的 skill（会话被压缩后也能找回来）。
- `announced` 存在学习库里，引擎重启后不会重复完整注入。

## D13 学习记忆注入的参数初值（M2）

- 最多 3 条；每条最多 300 字；合计最多 800 字；剩余不到 40 字就不再加；只在最近更新的 500 条里挑。
- 相关度用「拉丁词 + 中日韩相邻两字」的 token 重合度，不用向量：M3 之前学习库里还没有 embedding，而且这样在 Node 里就能测。
- 没有任何一条相关时补 1 条最近更新的，让「我在准备考研」这类长期信息也能进来；有 3 条相关时不补。
- 默认开启；设置里关掉后只是不再附记忆，模式说明照常。设置存在学习库的 `meta` 表，不放在 `$DSH_HOME` 根目录（那里的文件会被当成设置，见 D2）。

## D14 自定义 Skills 放 DSH 自己的用户 skill 目录，只改这里建的（M2）

- 目录：`$DSH_HOME/skills/<name>/SKILL.md`，不另建一套。它在 `$DSH_HOME` 下一层，`recovery.mjs` 不会把它当设置。
- 这个目录里原来可能就有用户或 Agent 写的 skill。按总控第四节「不读写已有用户数据」，这些只列出和查看，不改不删；这里建的在 `metadata` 里带 `created-by: dsh-learning`，只有带标记的才能编辑和删除。删除时文件夹里有 SKILL.md 以外的文件就拒绝。
- 名字规则直接用 `@deepseek-ai/dsh-skill` 的 `isSkillName`；`learning-` 前缀保留给随包模式，避免用户 skill（rank 400）盖住随包的（rank 600）。description 最多 500 字，因为 dsh-tool-skill 在目录里只显示前 500 字。
- YAML：只写不读复杂结构，值一律写成 JSON 字符串（YAML 能读的双引号标量）。没有引入 YAML 库（`yaml` 包是 ISC 许可，按总控第四节不新增）；测试里用 node_modules 里已有的 `yaml`（dsh-skill-filesystem 的依赖）核对 DSH 能解析我们写出的文件，App 代码不依赖它。
- 这次测试抓到一个问题：随包 SKILL.md 的 description 里有 `": "`，YAML 会解析失败，DSH 会静默跳过这个 skill。已改成带引号的写法，测试会拦住同类问题。

## D15 学习会话怎么建（M2）

- 用 App 现成的 `AppModel.createSession(in:)`（会复用一个空白会话，和「新会话」按钮一样），再调 `sessions.setMode`。没有改会话列表或聊天界面。
- 已知限制：学习会话建好后如果一条消息都没发，之后点普通的「新会话」可能会复用它，这时它仍在学习模式里。设置 → 学习 → 学习会话里可以结束学习模式。记在 OPEN_QUESTIONS.md 第 7 条。

## D16 知识库分块参数（2026-11-25，M3）

- 初值：目标 500、上限 800、重叠 ≤80、最小尾块 40，都按 Unicode 码点算（kb.mjs `CHUNKING`）。
- 理由：中文 500 字大约一两段，检索时既能命中细节又带上下文；800 的上限让一次检索带 8 条结果时合计约 6000 字，进提示词不至于太大。重叠只放整句，避免半句话被两边各切一半。
- 中文按句号、问号、叹号、分号、省略号切；英文只在标点后跟空白时切，所以 `3.14`、`e.g.x` 不会被切开。

## D17 向量谁来算：Apple 的在引擎里，OpenAI 兼容的在 App 里（M3）

- Apple 句向量：在 native/ios-native 的 `nlp` 里加一个 `vectors` 操作（最小改动：一个函数加能力表里的一个名字），引擎用它给文档和查询算向量。这样 Deep Research（M5）在引擎里也能直接做语义检索，不用绕回 App。模型工具 `text_analysis` 不提供这个操作（模型用不上原始向量）。
- OpenAI 兼容服务：只在 App 里调用，Key 只存 Keychain、不交给引擎；App 取 `kb.vectors.pending`、算好后 `kb.vectors.put`，搜索时把查询向量放进 `queryVectors`。代价：M5 在引擎里用不了这个服务，只能用 Apple 向量和关键词。
- 向量按 model 分开存、分开比：model 名里带语言和修订号（Apple）或 host 和模型名（OpenAI 兼容），不同 model 的向量从不互相比较。

## D18 默认检索方案：关键词 + Apple 句向量，用 RRF 合并（M3）

- 默认开启 Apple 句向量：不联网、不要 Key、不花钱；设备没有该语言的句向量时这份资料只按关键词检索（`embedding_status = unavailable`，不反复重试）。
- 合并用 RRF（k=60）只看名次：native/ios-native 里的实测注释说明 Apple 句向量的余弦大小没有可比性（正确答案 0.10、无关 -0.32），名次才可靠。
- 关键词检索始终在：向量缺失、关闭或出错时，结果退化成纯关键词，不会没有结果。
- 这是在 NLEmbedding 中文效果还没测到之前的选择；评估结果见 PLAN.md §12.6，结果不好就把默认改成只用关键词。

## D19 NLEmbedding 中文评估怎么做（M3）

- 不在 Node 测（桌面没有 NaturalLanguage）。用 XCTest 在 CI 的 iPhone 模拟器上测中文、英文各一组：是否有句向量、维度、修订号、相关句和无关句的距离顺序，打印成 `NLEMBED …` 行。可用性和顺序只记录不判失败：这是评估，不是功能测试。
- 只算「CI：模拟器」结论。真机可能需要下载语言资源，标【待真机】。

## D20 简答题判分规则（2026-11-25，M4）

- 规则在 Node，可测：规范化后全文相同算对；否则按参考答案关键词的覆盖率，≥0.7 答对、≥0.3 部分正确、其余答错（quiz.mjs `SHORT_GRADING`）。
- 关键词覆盖只是粗判：意思对但用词不同会被判低。所以工具允许模型传 `judged`（它能读懂意思），App 里学习者可以改判；这两种都记在作答记录的 graded_by 里，能分清是谁判的。
- 单选题只认选项字母，模型的 `judged` 对单选无效，避免模型「宽松判分」。

## D21 错题本移出条件：连续答对 2 次（M4；**已被 D53 取代**：现在是按复习日连续答对 3 次）

- `MASTERY = 2`：答对一次可能是记住了答案位置或碰巧，连续两次才算掌握；再多会让错题本一直清不掉，打击积极性。
- 「部分正确」算没答对：进错题本、清零连对。

## D22 出题走模型工具，不走 App（M4）

- 题目由模型在学习会话里生成，经 `learning_quiz` 工具存库、判分。插件用 `ctx.tools.register(tool, { when })` 注册（ios-voice-message 的写法），`when` 只在学习会话里放行，普通会话看不到这个工具。
- 这一步同时验证了 M5 方案 C 的前提之一：插件可以给模型注册工具。

## D23 Deep Research 用方案 C：引擎内移植 DeepTutor 的研究流程，Skill 作入口（2026-11-25，M5）

- 比较过三种（评估全文在会话工作区的 评估_M5_DeepResearch.md）：A 原简化版（每个子问题检索一次，达不到多轮检索、交叉验证、盲区识别）；B 把 DeepTutor 的 Python 研究模块作为独立引擎、Skill 调脚本（DeepTutor 依赖 pydantic、openai、tiktoken、psutil、mcp，含编译扩展，iOS 的 pip 装不了；还要另配一套模型和 Key、再起一套 Agent 循环）；C 在 learning 插件里用 JS 移植 DeepTutor 的流程，模型走 ctx.llm、搜索走 ctx.web。
- 选 C。移植了 DeepTutor（HKUDS/DeepTutor，Apache-2.0）的：子课题拆解、每块的多轮循环和 APPEND 动态队列、每条结果的 note 摘要、引用 ID 规则和无效引用清理、报告分节写作。DeepTutor 本身没有的、这里新写的：关键结论交叉验证、全局盲区检查、断点续跑、调用预算。M7 的 NOTICE 要保留 DeepTutor 的 Apache-2.0 声明。
- 没用 DSH 的 workflow 工具：README 写明不能在重启后恢复、没有 token 预算，每个子 Agent 带完整系统提示词，成本最高，iOS 上也没验证过。

## D24 研究联网默认开启（M5）

- 总控原文写「联网搜索默认关闭」，但多轮联网检索是用户要求的核心能力。2026-11-25 用户让编码代理定，定为：研究默认可以联网（用的是 DSH 里已配置的搜索服务），设置 → 学习 → 深度研究 可关；关掉后只查知识库，两者都没有就明确报错。

## D25 研究的模型和预算（M5）

- 模型：调用 `deep_research` 的会话最近路由的 provider/model，记在任务里，App 续跑时沿用。
- 预算初值（research.mjs `DEPTHS`）：quick 2 个子课题、队列 4、每块 3 轮、验证 3 条、盲区 1 轮、40 次调用；standard 4/8/5/6/2/90；deep 6/10/6/10/2/150。到上限停止扩展，报告照写并注明。

## D26 不做 BGProcessingTask（M5）

- 研究跑在引擎进程里，App 在后台时靠 BackgroundKeeper 已有的保活；被系统结束后靠逐步落盘续跑，用户点「继续研究」或让模型 resume。PLAN §10 设想的 BGProcessingTask 需要动 project.yml 的后台任务注册和 App 生命周期，收益不大，先不做。

## D27 导出用文件夹 + data.json，导入只进空库（2026-11-25，M6）

- 笔记和研究报告给人看，用 Markdown；其余（记忆、知识库、题库、错题本、研究来源）给程序读，放 data.json。不打 zip：Node 没有内置 zip，App 也没有现成依赖，引入就是新依赖；iOS 分享面板可以直接存文件夹。
- 导入只允许空库：合并会遇到同名笔记本、重复题目、错题本状态冲突，规则复杂又容易让用户以为数据被覆盖。要换数据用「备份与恢复」。

## D28 一键删除只删 `$DSH_HOME/learning/`（M6）

- 学习功能的全部数据（学习库、导出、备份）都在这个目录里；删整个目录最简单，也不会漏 WAL/SHM。
- 「我的 Skills」写在 DSH 的用户 skill 目录，属于 DSH 而不是学习库，不删（界面里写明）。学习模式记录在学习库里，随之删除；会话本身不删。
- 研究运行中不让删、不让恢复，避免后台还在写一个刚被替换的库。

## D29 不在列表里显示「分享 Fish Pocket」（2026-11-25，用户要求）

- 探索页「其他」分区（iPhone）和设置页顶部（iPad 等不用探索页的布局）各删了一行入口，各 1 行；「支持」弹窗（SupportDialog）去掉「分享给朋友」按钮，说明文字改成只提评分（新增 1 条文案，旧的两条留在目录里不删）。`ShareAppPage`、`ShareAppRow`、路由 `.share`、SupportDialog 的 `share` 参数和 MainView 里传进去的闭包、调试启动参数 `-dshOpen share` 都保留，不改上游其他代码。
- 来源仍然写明：设置和探索页「反馈与社区」里的「开源仓库 imsai-sh/fish-pocket」（D30 加上）、NOTICE、README。
- 同步上游：只有上游改了这两行附近时才会冲突，解决办法是保留上游改动、再删掉那一行。

## D30 只供个人使用：去掉评分、官网和自动求评分（2026-11-25，用户要求）

- 用户确认：不公开发布，只自己用。
- `SettingsView.swift` 的 `SupportLink.all`（设置和探索页「反馈与社区」共用）：去掉「给个评分」（上游的 App Store 页）和「官网」，在最前面加「开源仓库 imsai-sh/fish-pocket」，让来源在 App 里仍然看得到（本分支的代码里原本没有这一行；用户手机上官方版的那一行是上游更新的版本带的）。页脚改成「本分支基于 Fish Pocket 开源项目，只供个人使用。」（1 条新文案）。问题反馈、微信群、Discord、关注我们保留。
- 「加入公测 TestFlight」在本分支代码里不存在，是上游之后加的；以后同步上游时会在 `SupportLink.all` 这段冲突，解决时把上游新加的评分/官网/公测一类行再去掉即可。
- `SupportPrompt.noteCompletedTurn()` 直接返回 false：不再自动弹「喜欢 Fish Pocket 吗？」求评分的卡片（自己签名的包不是 App Store 渠道，原来会弹，且按钮指向上游 App Store）。上游的原逻辑原样留在 `upstreamNoteCompletedTurn`，合并时好对照。
- 没有改：检查更新（UpdateChecker 看上游的 GitHub Releases）、分享页里的二维码和链接、「本机能力 → 操控其他 App」的说明页（在上游官网上）。

## D31 显示名改为 Firefly（2026-11-25，用户决定）

- 只给自己用，取名 Firefly（「囊萤夜读」）。`app/project.yml` 里 4 个 target 的 `CFBundleDisplayName`（App、灵动岛/实时活动、分享扩展、手表）从 `Fish Pocket` 改成 `Firefly`；这个名字没有做本地化，各语言都显示 Firefly。
- **没有改**：Bundle ID、App Group、Keychain 分组、签名、图标（用户还没想好）。所以已有数据、设置、钥匙串都还在，和上游同步也只会在这 4 行可能冲突（保留 `Firefly` 即可）。
- App 内大量文案（如「喜欢 Fish Pocket 吗？」「Fish Pocket 额度」、手表设置页的说明）仍写 Fish Pocket：那些是上游的文案和功能名，逐条改会在每次同步时大面积冲突，先不动。

## D32 主图标换成 Firefly 黎明图（2026-11-25，用户选定）

- 图：用户选的剪纸风原图（夜空、大圆、黄外套红围巾的小人举星星棒），编码代理只调了颜色：天空下半部变成黎明渐变，大圆调成朝阳。原图和成品、各文件的来历在 `docs/design/brand/firefly/README.md`。
- 替换：主 App 图标的普通 / 深色 / 着色三张、手表图标、设置里的预览图；设置 → App 图标 里默认那一项的名字从「大肥鱼」改成「Firefly」（1 条文案）。
- 没动：上游的 10 个备选图标（还能切换）、Bot「大肥鱼」的头像和名字、启动图。上游以后改主图标时，合并会在这几张 PNG 上冲突，保留我们的（`git checkout --ours`）即可。

## D33 不签名的 IPA 打包任务（2026-11-25，用户要求）

- 用户没有 Mac，有自己的签名，要自签。新增 `.github/workflows/ios-ipa.yml`：和 ios-ci.yml 同样的依赖与引擎步骤，然后 Release 配置、真机 arm64、关闭签名编译，打成 `Payload/DshIOS.app` 的 `Firefly-<版本>-<build>.ipa`，作为 workflow artifact 保留 10 天。
- 不加密（用户决定）。仓库是公开的，登录 GitHub 的人能下载 artifact；用户认为风险可接受。不发 Release、不上传到任何商店。
- 触发：这个文件在 feat/** 分支上改动、推 `ipa-*` 标签、或手动运行。不随普通推送跑（macOS 分钟贵）。
- 自签注意：App 内有分享扩展、实时活动扩展和手表 App，要么一起签，要么在签名工具里去掉；App Group、HealthKit、HomeKit、通过 Apple 登录需要描述文件里有对应权限，没有则这些功能不可用，学习功能不依赖它们。Fish Pocket 额度服务在源码构建里默认隐藏（`FISH_POCKET_API_URL` 为空）。
- 用户的描述文件（2026-11-25 查看，只读了 .mobileprovision，没打开 p12 和密码）：Ad Hoc，一个明确的 App ID、只含用户这一台设备，2027-01-07 到期；有 App Group、HealthKit、HomeKit，没有「通过 Apple 登录」。所以另出一个 `-single-profile` 包：去掉两个扩展和手表 App（它们各需要自己的 App ID），并用仓库变量 `IPA_BUNDLE_ID`、`IPA_APP_GROUP` 把 Info.plist 里的 Bundle ID、App Group 和后台任务前缀改成描述文件的。变量只存在仓库设置里，不进代码。
- 用户想保留扩展和手表 App（2026-11-25）：再出一个 `-full-profile` 包，保留全部，每个 bundle 的 ID 把上游前缀 `com.wsw.dsh-ios` 换成 `IPA_BUNDLE_ID`（`.Share`、`.LiveActivity`、`.watchkitapp` 后缀不变），扩展的 `DshAppGroup` 换成 `IPA_APP_GROUP`，手表 App 的 `WKCompanionAppBundleIdentifier` 换成主 App 的新 ID。用户去要同一个 Team 下这三个 ID 的描述文件（两个扩展要开 App Group，手表的要包含手表 UDID）。

## D35 免费 Apple ID 自签用的包（2026-11-26，用户决定）

- 用户改用自己的免费 Apple ID（Windows 上用 Sideloadly 一类工具）签名。Apple ID 只在用户自己的签名工具里登录，不经过编码代理。
- 打包任务多出 `Firefly-…-free-apple-id.ipa`：用只属于用户的新 ID（仓库变量 `IPA_FREE_BUNDLE_ID` = `com.firefly.learn.2gafst`，`IPA_FREE_APP_GROUP` = `group.com.firefly.learn.2gafst`），上游的 ID 免费账号注册不了；保留分享扩展和小组件/实时活动扩展，去掉手表 App（免费账号一台手机最多 3 个自签 App，扩展也算）；每个 bundle 用 ad hoc 签名写入 App Group 权限，让签名工具知道要申请什么。HealthKit、HomeKit 没写进去：免费账号是否支持没能在官方页面确认，写了可能导致签名失败；需要时再试。
- 限制：每 7 天重签（同一个包、同一个 Apple ID，覆盖安装，数据保留）；免费账号 7 天内最多注册 10 个 App ID，这个包占 3 个，所以不要频繁换 ID。签名工具若没申请到 App Group，主 App 照常可用，分享扩展和小组件拿不到数据。
- 2026-11-26：用户实际改用 LocalDevVPN + AltLoad（手机上自签）。真机结果：灵动岛正常，小组件和分享失败（分享显示「没能读取分享的内容」，即打不开 App Group）→ D36。

## 第一批真机问题（2026-11-26，用户测试后逐条确认）

### D36 App Group 在运行时从签名里确定

- 问题：免费 Apple ID 的签名工具会用自己注册的 App Group（常见是原名加 Team ID），而代码只读 Info.plist 里写死的 `DshAppGroup`，分享扩展和小组件就打不开共享文件夹。
- 做法：新增 `app/Shared/AppGroup.swift`。候选是 Info.plist 的名字，再加本 bundle 自带 `embedded.mobileprovision` 里 `com.apple.security.application-groups` 列出的组；顺序固定（构建名 → 包含构建名的组 → 其余按名字排），取第一个 `containerURL` 能打开的，App 和每个扩展算出来一样。ShareInbox、WidgetSnapshotStore（MiniAppCatalog 跟着它）、CallAvatarFile 改用它。
- 诊断：设置 → 学习 最下面「诊断」显示用的是哪个组、来自哪里；分享扩展打不开时在出错页上也显示。
- 签名工具根本没申请到 App Group 时，代码无法补救，诊断里会显示「无」。聊天和学习数据都在 App 自己的目录，不在 App Group，覆盖安装不受影响。
- 顺带（1b）：用户看得到的 App 名统一改成 Firefly：分享扩展、「不支持的设备」页、侧边栏标题、小组件和控制中心按钮、快捷指令动作说明、快捷指令/Siri 指南、主屏幕快捷方式说明、手表设置页和手表 App、插件市场说明（「Firefly 不提供插件市场」）、插件版本提示、IM 说明、健康权限说明、语言切换提示、「新功能」页里提到 App 的几句、对话分享图和录屏视频外框上的字、卡住时复制的报告头。翻译照抄原句五种语言并换名（40 条，脚本 `.tmp/firefly-strings.mjs`）。
- 不改（指的是 Fish Pocket 这项服务或没有入口）：「Fish Pocket 账号」、额度/充值/登录/服务器、语音和生图的 Fish Pocket 线路、插件举报和下架（Fish Pocket 人工审核）、远程控制登录的设备名、语音文件里的编码器标识；隐藏的「分享 Fish Pocket」页和分享文案、「支持」弹窗（D37 5b）；「新功能」里写着 Fish Pocket 的字标图标（图标上就是这几个字）。

### D37 反馈与社区只留一行来源说明

- 探索页和 iOS 18 以前 iPad 设置页都不再列链接（开源仓库、问题反馈、微信群、Discord、关注我们），也不显示「反馈与社区」标题，只留页脚「本分支基于 Fish Pocket 和 DeepTutor 两大开源项目，只供 CDW 个人使用。」。取代 D30 里「保留问题反馈、微信群、Discord、关注我们」那一条。
- `SupportLink.all` 和 `AppLinks` 留着不用，同步上游时少冲突。「支持」弹窗和远程控制页的开源仓库链接不动（用户决定）。

### D38 LaunchMark 换成 Firefly

- `LaunchMark.imageset` 的 4 张图（144/216，深色同图）由 `docs/design/brand/firefly/firefly-icon-dawn.png` 缩放、切成圆角（半径 22.5%）得到。它用在启动画面、「正在启动 DSH 引擎」页、主 Bot 默认头像、通话头像，用户选了全部换。手表的 Mascot、ShareMascot 没动。生成脚本在本机 `.tmp/firefly-launchmark.ps1`。
- iOS 会缓存启动画面：覆盖安装后第一次可能还是旧图，重启手机后就是新的。

### D39 备份和导出

- 「立即备份」先确认；点备份 = 恢复（原有，带确认）；长按 = 「恢复 / 删除」，删除再确认一次；不做左滑（用户没要）。引擎新增 `backup.delete`：只接受 `backup.list` 列出的同名文件，不接受路径，恢复进行中拒绝。
- 文件名改成 `learning-YYYY-MM-DD-HH-mm-ss.db`（导出文件夹同样），用**手机本地时间**：App 把时间传给引擎（iOS 上的 Node 不一定知道时区），引擎校验格式，没有就用 UTC。恢复前自动做的那份名字带 `-before-restore`，列表里写「恢复前自动备份」。列表按文件写入时间排（新旧两种名字混在一起按名字排会乱），显示本地日期时间，文件名作小字。旧备份不改名。
- 「导出全部学习数据」再点一次收起「分享或存到文件」，收起后再点才重新导出；每次新导出先删掉 `exports/` 里旧的 `learning-export-*` 文件夹，只留最新一份。

### D40 学习记录：结束学习模式不再忘掉会话（schema 7）

- `session_modes` 加 `ended_at`、`hidden`、`left_mode` 三列（迁移 7，只加列）。结束学习模式 = 记下结束时间，不再删行；学习页新增「学习记录」（点开会话；长按重新开启某种模式，或从记录里移除，会话本身不删）。新路由 `sessions.history`、`sessions.hide`。导出/导入带上这两个字段。
- 结束后的下一轮附一句「用户已退出学习模式，按普通对话回答」，只附一次；换模式时新模式的说明里写明「之前的学习模式不再适用」。

### D41 深度研究：续跑、一次一个、读网页

- 一个会话同时只跑一个研究：工具 `start` 和 App 的「继续研究」遇到同会话已有在跑的，都不开新的，返回那一个。同会话里有暂停的、题目相近（topicSimilarity ≥ 0.6）的任务时，`start` 改为续跑它。
- 会话里有因关 App 而暂停的研究时，下一轮给模型一条说明（每个任务每次引擎启动只一次）：用 `resume` 续跑、不要另开，并告诉用户也可在 设置 → 学习 → 深度研究 继续。续跑仍是手动的（用户没选自动）。
- 网页：正文提取去掉 script/style/nav/footer/aside/form 等，解码实体，取 `<title>`。DSH 拒绝的 GBK/GB2312/GB18030/Big5 页面，或只在 `<meta>` 里写编码、被当成 UTF-8 乱码的页面，插件再读一次并按 GB18030/Big5 解码（`webtext.mjs`）：只读 DSH 已接受的同一地址、只跟同源跳转、最多 3 MB、20 秒。需要 Node 带 full ICU；CI 证实 NodeMobile 是 small ICU、没有 GBK 解码器（`GBK decoder on NodeMobile: no`），所以用户决定自带编码表（2026-11-27）：`gbk-table.mjs`（GBK 双字节 23940 个码位，Uint16 base64，源文件 67 KB，由本机带 full ICU 的 Node 生成、逐码核对，生成脚本 `.tmp/gen-gbk-table.mjs`），没有原生解码器时用它；四字节 GB18030 码位极少见，显示为 U+FFFD。Big5 仍只在 Node 自带解码器时可读。来源 WHATWG Encoding Standard（CC BY 4.0），已写进 NOTICE。模拟器检查新增一项「GBK pages decode with the bundled table」。没改 node_modules。
- 省调用：搜索和知识库结果本身就是短摘录，直接当笔记，不再每条花一次模型调用（以前一次搜索最多花 5 次，是快速版 40 次预算很快用光的主因）；只有读到 600 字以上正文的网页才让模型摘要。正文不到 200 字或读取失败的网页不引用、不花调用，报告末尾注明有几个网页没读到。

### D42 模型工具的返回值一律是无损 JSON

- 真机上题库评分报「value is not lossless JSON」：DSH 把工具结果交给模型前用 `isRemoteJsonValue` 检查，任何一个字段是 `undefined` 就整个拒掉。`answerQuestion` 的 `chosen`（简答题）和 `streak`（不在错题本 / 刚移出）会是 `undefined`，所以只有「选择题答错」能过。报错发生在写库之后：失败的那些答题记录其实已经存下。
- 修法：空字段不写；`learning_quiz` 和 `deep_research` 的返回值都过 `wire.mjs` 的 `plain()`；测试用 DSH 自己的 `isRemoteJsonValue` 断言各种情况。单元测试以前直接调用工具函数、绕过了这道检查，且恰好只测了「选择题答错」。

## 第二批：Bot 与群聊的学习模式（2026-11-27，方案见本机 `.tmp/fp-control/第二批方案.md`）

### D43 学习模式跟着 Bot 或群走；插件只读 ds-bot 自己的 state.json

- 对象三种：普通会话（照旧 `session_modes`）、Bot（它单聊的所有会话段）、群（所有成员的群会话）。新表 `learning_owners` / `learning_owner_sessions`（schema 8，只加表）。后者按会话记「给过哪种完整说明」和「告知过哪次结束」：Bot 换新段、成员新进群、换了群主，都会再拿一次完整说明；结束后每个用过的会话各告知一次。
- 会话属于谁：`engine/plugins/learning/dsbot.mjs` 只读 `$DSH_HOME/bot/state.json`（ds-bot 0.3.8 index.js:74–80，iOS 上 ds-bot 没改 home），按 mtime+size 缓存，绝不写。读不到 / 格式不对 → 当普通会话。不靠 App 同步：ds-bot 给 App 的数据里把成员会话和 Bot 的对应拍扁了（channel.js:92），而且 App 没打开 Bot 页时（IM 来消息）也没法同步。
- 哪些回合按学习模式（`learningTurn`，按来源判断）：普通会话——除定时提醒（source.kind `schedule`）外都按；Bot 单聊——用户消息（含 IM，ds-bot 用 sessionController.prompt 发，kind `user`）、relay 的 continue/resume；群成员——relay 的 room/report/continue/resume。不按：别的 Bot 来办事（request/reply/report/stopped，单聊里）、kickoff、update、secret、goal、定时提醒。群自己的会话（只转发）什么都不附。
- 绑定 ds-bot 0.3.8 的 state.json 格式和 relay role；ds-bot 是固定版本（pins.json），升级时要重新核对这两处（测试 `learning-team.test.mjs` 里的假数据就是按 0.3.8 写的）。

### D44 群里群主就是老师

- 学习模式下群主 = 老师，普通模式下群主照原样工作（用户决定）。不另设老师、不存老师；换老师 = 在群详情里换群主，下一轮生效。
- 老师：完整学习规则 + 学习记忆 + 出题工具，外加一句「你是老师，其他成员只补充；需要时可用自己的话转述一两条相关学习记忆，不整份贴」。其他成员：短说明（首轮完整、之后一行），不直接给答案、不出题、没补充就跳过；没有出题工具、不给学习记忆（用户决定）。学习记忆从 relay 里用户那几行挑（`learnerTextOf`）。
- 没有群主的群开不了学习模式（`owners.set` 409）；学习中没了群主 → 暂停（不附说明），小条提示，设了群主自动恢复。群目标（goal）的回合不按学习模式。
- 其他成员的说明按模式区分（`MEMBER_ROLE`，2026-11-27 用户要求）：普通问答——可以补充答案、举例、纠错；引导式——只给小提示和鼓励，不说答案或下一步，不另外提问；出题测验——不出题，学习者答之前不透露答案，老师批改后可以补充讲解。三种都是「没东西补充就跳过」。换模式时成员会重新拿到完整说明。

### D45 入口与界面

- 普通会话标题菜单、Bot / 群的「…」菜单加「学习模式」子菜单（普通模式 / 三种模式，当前打勾；群里显示老师或「先设群主」）。输入框上方模式小条（普通会话在 ConversationView dock，Bot / 群放进各自 accessory），点它同一组选项。两者共用 `LearningModes` 缓存，小条在聊天打开时和群主变化时读。D49 起普通会话的菜单和小条已去掉，只剩 Bot / 群。
- 学习页：「和 Bot 一起学」（选 Bot / 群 + 模式 → 打开那个聊天；没有群主的群置灰）；「学习会话」「学习记录」列出 Bot / 群；错题本里标出题目来自哪个 Bot / 群。

### D46 深度研究按对象「一次一个」

- 「同时只跑一个」、暂停研究的提醒、相近题目自动续跑，都从按会话改为按对象（`ownerKey`）：同一个 Bot 的各段、同一个群的各成员算一个。

### D47 深度研究的后台任务永远不结束（严重 bug，2026-11-27 用户真机发现）

- 现象：研究跑完后，DSH 的后台任务一直显示「运行中」（真机 10 小时 50 分），点「停止」也清不掉；用户额度被用光。
- 原因：M5 起我们交给 dsh-jobs 的结束结果写成了 `{ kind: 'completed' | 'killed' | 'failed', result }`，而 dsh-jobs 要的是 `JobOutcome { status, detail? }`（dsh-jobs types.d.ts:62；dsh-jobs-local settle() 直接 `job.status = outcome.status`）。于是每个研究任务的状态都变成 undefined：既不算结束（isTerminal 只认 completed/killed/failed），也停不掉（kill 把它设成 stopping 后，再没有人来收尾），完成通知写着「[status: undefined]」照样唤醒会话。单元测试的假 jobs 把错的格式当成正确的断言了下来，所以测试一直是绿的。
- 额度怎么花掉的：手机上看不到日志，没法逐条确认。能确定的是：每次研究结束都会唤醒一次会话（一次带完整上下文的模型调用），模型看到「paused / status undefined」，按工具说明可以自己 resume 或再 start，而每跑一次研究就是几十次模型调用；任务看起来一直在跑，也给了模型和用户错误的信号。
- 修法：`jobOutcome()` 按 JobOutcome 返回（done → completed，cancelled/paused → killed，其他 → failed，均带 detail）；任务最后一行写明「已暂停，不要自己继续，告诉用户」。新增护栏：一轮对话如果只是被后台任务的完成通知唤醒（source.kind `tool-jobs`），这一轮里 `start` / `resume` 一律拒绝——一个研究结束，永远不会自己引出下一个；用户发话的轮次、App 研究页的「继续研究」不受影响。工具说明也改成「resume 只在用户要求时」。
- 测试：所有结束方式都断言 status ∈ completed/killed/failed、没有 kind 字段；通过任务停止 → killed + 暂停说明；通知唤醒的轮次 start/resume 被拒且没建任何任务，用户发话后可以继续；App 研究页照常续跑。

## 同步上游

### D48 2026-11-27 合并上游 f43b35d（25 个提交）

- 用 merge，不用 rebase（分支已推送，rebase 要强推）。先在 `feat/sync-upstream-1127` 上合并、测试、跑 iOS CI，绿了再快进 `feat/learning-tool`，单独打包（不和我们的改动混在同一个包里验收）。
- 没有文字冲突。两边都改过的 5 个文件（`DshIOSApp.swift`、`ConversationView.swift`、`DrawerView.swift`、`SettingsView.swift`、`Localizable.xcstrings`）逐个看过：改动位置不重叠，上游删掉的类型（`FishPocketPerks`、`RemoteFile*`）我们没用。
- 语义检查：上游没动引擎和 ds-bot 版本锁定（`PluginPins`）；上游 App 的 `BotInfo.chatSessions` 把 `openParts` 也算作 Bot 自己的对话，和我们 `dsbot.mjs` 的认定一致。
- 文案：上游新加 26 条，覆盖率 3874/3874。其中提到 Fish Pocket 的 2 条是账号和服务器的名字（「Fish Pocket 账号」「Fish Pocket 服务器」），按 D36 不改。
- 测试：learning 165/165；全量 395，失败 32 = 基线，无新增。

### D49 去掉「学习会话」的界面，学习只跟 Bot 和群聊（2026-11-27 用户决定）

- 用户只用 Bot 学。App 里去掉：学习页「开始学习」（新建学习会话）、普通会话标题菜单的「学习模式」、普通会话输入框上方的模式小条、学习记录里给会话「重新开启学习模式」。保留：和 Bot 一起学、Bot / 群的菜单和小条、学习记录、题库、错题本、深度研究。
- 引擎和数据不动：`session_modes`、`sessions.*` 路由照旧；以前的学习会话仍在「学习记录」里能打开。还开着学习模式的旧会话列在「正在学习」里，只为了能打开和结束。
- 顺带消掉一个 bug：旧的「开始学习」用 `app.workspaces.first` 建会话，而引擎列在第一个的是 Bot 团队的工作区（`MainView.workspace` 特意避开它），学习会话都建在那里，旧版「按工作区」会整组藏起来，结束学习模式后在会话列表里找不到；还可能复用那个工作区里的空白会话。入口去掉后不会再发生。
- `ConversationView.swift`、`SessionHeader.swift` 回到和上游完全一致。文案 +3（正在学习、两条页脚），覆盖率 3877/3877。

### D50 学习模式不再单独占一行（2026-11-27 用户真机反馈：小条挡住消息）

- 去掉输入框上方的 `LearningModeBar`。群聊：模式是 @ 那一行最前面的一个小胶囊 `LearningModeChip`（和 @ 胶囊同样大小，显示模式名或「已暂停」，点它切换；老师在菜单里）。Bot 单聊没有 @ 行：标题胶囊里一个小书本图标 `LearningModeMark`，在「…」菜单里切换。没开学习模式时什么都不显示。
- 读取时机不变（打开聊天、群主变化时），改由 `.learningModeRefresh(owner)` 挂在 accessory 上；`LearningModes.refresh` 只在值变了时写入。
- 没有新文案。小条用过的 3 条（`%@ · 学习模式` 等）留在 xcstrings 里没删，不影响。

### D51 分享可以发到已有的会话（2026-11-27 用户真机反馈）

- 上游的分享扩展只列「新对话」和 Bot / 群聊。现在在它们下面加「最近的会话」：最近更新的 10 个会话，和会话列表的取法一样（`AppModel.sessions(in:)`：不含 Bot / 群的会话、已归档、空白、子代理），标题用 `app.title(of:)`，下面一行是工作区名。
- 数据：`ShareTargets` 加 `sessions`（id、标题、工作区名，不含消息），旧文件没有这一项照样能读；由 `ShareTargetsWriter` 一起写，Bot 团队还没回应时不写（分不清哪些是 Bot 的会话）。`ShareInbox.Target` 加 `.session(id)`（`session:<id>`）。
- App 收到后：等会话列表里出现这个会话（最多 10 秒），把文字和文件放进它的输入框并打开它，不自动发送；会话已删或已归档 → 提示「找不到这个会话了，内容放进了新对话」，放进新对话。
- 文案 +2，覆盖率 3879/3879。测试 `ShareTargetsTests`。

### D52（已撤销）排版插件和彩色提示框

- 2026-11-27 做过：第三方插件 firefly-typeset（往系统提示词加排版说明）+ App 把 `> [!TIP]` 这类引用画成彩色提示框（提交 6bff1cb）。
- 同日撤销（revert 6bff1cb），代码回到 d41666c：用户看了预览觉得不好看；插件「最后给出加框答案」会和学习模式（引导式不给答案、测验答前不透露）冲突；多种排版会让说明变长、输出变长、回答更慢。
- 以后要再做，从 6bff1cb 取代码，先解决和学习模式的冲突。

## 第三批：错题复习、学习统计、小组件、Bot 页冷启动（2026-11-27 用户选定）

### D53 错题按时间复习（间隔重复）+ 学习统计 + 「错题复习」小组件

- 规则（`quiz.mjs` 的 `REVIEW_DAYS = [1, 3, 7]`、`nextMistake`）：答错（含部分正确）→ 进错题本、连对清零、第二天复习；在复习日当天或之后答对 → 连对 +1，下次分别隔 3 天、7 天；第 3 次按时答对移出（`MASTERY = 3`，取代 D21 的 2）。没到复习日就答对不计入（`early`）：刚看过答案答对不说明记住了，这是间隔重复的关键。用户「其实我答对了」改判算按时。
- 为什么是 1/3/7 天：艾宾浩斯曲线常见的前几档；高三题量大，再长（15、30 天）会让错题本长期清不掉。改档位只改 `REVIEW_DAYS`。
- 「哪天」按手机的时区算：App 的 `quiz.answer`、`quiz.review`、`stats.get` 带 `tzOffset`（UTC 以东分钟数），引擎存在 meta `tz_offset`，模型批改时（工具不带时区）用它。复习日是当地 0 点。
- schema 9：`quiz_mistakes` 加 `due_at`；已在错题本里的题立即到期。导出带 `dueAt`，旧导出导入时用 `updatedAt`（立即到期）。`EXPORT_VERSION` 不变（只多一个可选字段）。
- 模型工具 `learning_quiz`：说明写了复习规则；`list` 加 `due: true`（今天要复习的）；批改结果说明下次复习在几天后、提前答对不计入。
- App：学习页最上面「今日复习 N 题」（一题接一题，最后显示答对几题）和「学习统计」（连续学习天数、最近 14 天每天答题柱状图、累计、按主题正确率）；题库列表显示每道错题哪天复习。“学习过的一天”：那天答过题、写过笔记、存过学习记忆或开过研究。
- 小组件（`LiveActivity/ReviewWidget.swift`，小/中/锁屏圆形/锁屏长条）：App 把错题本里每道题的复习时间和前 3 道题干写进 App Group（`Shared/ReviewCatalog.swift`），小组件自己按时间数，到 0 点自己加上；点开 `fishpocket://review` 进今日复习。App 在学习页、复习结束、回到前台、冷启动 3 秒后各写一次；模型在聊天里批改后要等 App 回到前台才更新。
- 文案 +51（含 D54 1 条），覆盖率 3930/3930。测试：引擎 `learning-quiz.test.mjs` +5，App `ReviewTests`。

### D54 Bot 页冷启动先显示上次的列表

- 冷启动时 ds-bot 要等引擎和插件加载（几秒），以前这段时间是「正在准备…」。现在每次拿到新的 team 就把 bots/rooms/mainBotIds 存到 Caches `bot-team-preview.json`；状态是 `.unknown` 且有缓存时显示 `BotPreviewList`（变淡、「正在连接 Bot…」、行点不开），ds-bot 一回答就换成真列表。
- 只用来看：不放进 `team`，所以会话归属、语音消息、学习模式等读 `team` 的地方都不受影响；插件关掉/没装/版本不对时状态不是 `.unknown`，照旧显示 `BotSetupView`。

### D55 AI 伙伴：ds-bot 记忆（事实层）+ Firefly 伙伴层（情景、了解、情绪、主动开口）

- 读了 4 个项目的源码（只读副本 `.tmp/companion-src`），**一个都不装**，原因见本机 `.tmp/fp-control/伙伴方案.md`：
  - dsh-fish-memory：记忆按会话存，ds-bot 的 Bot 一换分段就接不上；设置页只在网页版；和 ds-bot 记忆重叠会抢着注入。
  - dsh-identity：以 QQ 为主，带支付、pwsh、Edge、WSL 语音等桌面能力；身份段注入所有会话，会和 Bot 自己的人设、学习模式冲突。
  - LivingMemory：AstrBot 的 Python 插件（faiss/numpy），手机引擎跑不了；AGPL。
  - dsh-speak-up：靠引擎内定时器，iPhone 进后台引擎就停，正好在需要它的时候不工作。
- 采用：**ds-bot 自带记忆**继续管事实（跨会话、空闲复盘、每日整理矛盾、可撤销）；新写 Firefly 伙伴层（`engine/plugins/learning/companion.mjs` 纯逻辑、`companion-runtime.mjs` 接线），只借思路不搬代码，NOTICE 已注明来源。
- 只对用户选的**一个** Bot 的单聊生效（设置 › 学习 › AI 伙伴，默认不开）；群聊、其他 Bot、子智能体、定时提醒都不受影响。
- 情景记忆：对话停 20 分钟（或下一轮发现间隔 >30 分钟）后台调一次模型，整理成 0–4 条第一人称、带语境和感受的往事，附线索词、重要度、情绪、可选事实键和"没聊完的事"；同时记下观察到的性格/习惯（带依据）、ta 的情绪、要求忘掉的事。每天最多 6 次。
- 召回（每轮本地计算，不花 token）：命中词按稀有度加权（人人都有的词不算证据），线索词加倍，× 鲜活度；证据不够就什么都不给；每轮最多 2 条、每条 ≤160 字；同一段对话不重复、想起过的 2 天内不再想起。隔 3 小时以上回来时，3 天内"没聊完的事"可能被顺口问起（只问一次）。
- 遗忘：鲜活度 2^(-天数/H)，H = 21 天 × 2^(2×重要度−1) × (1+0.5×log2(1+被想起次数))，即随口一提 10.5 天减半、重要的事 42 天减半、常被想起的更久；<0.08 不再想起；从不自动删除，App 里可看、可"忘了它"。
- 冲突：同一事实键新的取代旧的（旧的留作历史、不再当现在想起）；"别记了"按关键词隐藏；性格观察要在 **≥2 个不同日子**看到才进提示，用户说"不对"即退出，60 天没再看到退休；提示里写明"往事可能过时，以 ta 现在说的为准"。
- 人格连续：Bot 的性格仍是 ds-bot 里的设定；每段对话开头只给一次（不破坏前缀缓存）：说话方式（不客服腔、不刻意展示记忆、不动不动列清单）+ 对 ta 的了解 + ta 最近 36 小时的状态。往事只在相关的那一轮附上。
- 主动开口：App 进后台时（申请几秒后台时间）引擎决定要不要、什么时候（安静时段默认 23–8 点、聊完至少 6 小时、每天最多 1 次、骰子随间隔天数提高、连续 2 次没回推后 3 天、4 次停到你再来聊），再让模型用 Bot 的设定写一句开场（没自然理由就不发）；App 用本地通知按时提醒（只在通知已允许时）。回到前台时，到点的那句由 Bot 在单聊里说出来（`source.kind = firefly-companion-reach`，ds-bot 不把它显示成你的消息）；过了 18 小时就作废；你先回来聊了就取消并撤掉通知。每 6 小时最多考虑一次（每次可能是一次模型调用）。
- schema 10：只新增 `companion_*` 表；导出/导入带往事、了解、情绪（不带计划和游标）。
- 测试：引擎 `learning-companion.test.mjs` 16 条（含"一个月"模拟：重要的事 70 天后还在、随口的事淡掉、作息改了只认新的）；App `CompanionTests`。真实模型的"活人感"评估脚本 `scripts/companion-eval.mjs`（需自己设置 `DEEPSEEK_API_KEY`，本机没有跑）。
- 已知限制：模型整理、开场和 ds-bot 显示主动消息都**没在真机和真实模型上测过**；冷启动时点通知能否直接跳到单聊取决于委托设置时机（已在 App init 里设置）。

### D56 AI 伙伴进群聊（2026-11-27 用户决定）

- 用户要求：群主打造成真人感，像伙伴和朋友；私聊里的事群里不提（设置里可打开）；主动开口由群主来；选的伙伴 Bot 进群后还是它自己（说话方式 + 对用户的了解）；群在学习模式时语气和往事不能干扰出题、批改。
- 谁是伙伴：伙伴 Bot（单聊 + 它在的群）；**每个群的群主**在自己的群里（开关「群主也像朋友一样」，默认开）。群里其他成员不变。
- 群里的话怎么读：ds-bot 0.3.8 给成员的轮次文本（groups.js roomPrompt）里 `This round so far …:` / `Earlier in the group …:` 两节，`User: …` 是用户、`<Bot 名>: …` 是别的成员（`companion.mjs` relayEntries / groupUserText / groupLines）。只有这一轮用户说了话才算伙伴的一轮。**绑定 ds-bot 0.3.8 文本格式，升级 ds-bot 要重新核对。**
- 群里的笔记：会话开头一次 = 说话方式 + 对 ta 的了解 + 【在群里】（还是你自己、群主带气氛但别把每句话变成安排、私聊的事不在群里提或暗示）；学习模式时加「学习模式要求优先、不透露答案、不打乱出题批改」，且**不附往事、不问没聊完的事**。
- 记忆范围（schema 11：`companion_episodes.scope`，`'dm'` / `'room:<id>'`）：群里的对话整理成该群的往事（提示里写明在场成员，只有用户的话算性格/情绪依据）；单聊能想起它经历过的所有事（群里的标「在群「X」里」）；群里只想起这个群的事，打开「群里也能想起私聊的事」后私聊往事也可能想起，并标明「ta 私下跟你聊的，在群里提之前先想想」。不会想起别的群的事。
- 主动开口：单聊和所有群加起来**每天最多一次、同时只有一条计划**；地点 = 用户最近说过话的地方（伙伴单聊，或 14 天内去过、有群主的群）；群里由群主开口，开场只用群里的事、不提私聊；到点后以群主的身份发一条 **quiet** 群消息（同 ds-bot 自己的 `postToRoom`：进群自己的 Session，`source { kind:'bot', form:'relay', role:'post', quiet:true }`，不叫任何成员接话），不再调模型；通知标题「群主名 · 群名」，点开进群。用户在任何地方先开口都会取消计划。
- schema 11 只加两列（`companion_episodes.scope` 默认 'dm'、`companion_reaches.room_id`），已有数据不变。
- 召回改进：不再按文本长度打折；命中一个罕见的线索词、或两个以上不常见的共同词才想起；加了常用词表（今天、我们、觉得……不算证据）。
- 测试：`learning-companion-group.test.mjs` 7 条（轮次文本解析、谁受影响、私聊不进群/开关、群往事带场景并在单聊想起、学习模式不提往事、群主以 quiet 群消息开口、单聊和群每天合计一次且先开口即取消）；`CompanionTests` 加群的解码。

### D58 移除 Firefly 内置 AI 伙伴

- 移除学习设置里的 AI 伙伴页、引擎的伙伴提示和主动开口。新版启动时撤掉旧版已排程或已送达的伙伴通知。
- 保留学习库 schema 10/11 和导入导出兼容性，已有伙伴历史数据留在存档中。Bot、群聊、ds-bot 自带记忆和学习模式照常使用。

### D59 2026-11-30 合并 Fish Pocket 上游 2c50ac7（74 个提交）

- 保留上游的模型选择、通话和 StoreKit 方案，以及 Firefly 的错题复习入口、DshIOSTests 和 App Group 配置。
- 探索和旧版 iPad 设置沿用 D29/D37 的个人版入口，未加入分享、社区和实物小店入口。合并的文案保留双方改动。
- D58 已移除的 AI 伙伴继续停用。学习库保持旧存档兼容。

### D60 四个聊天插件

- 原生「插件」页复用引擎的安装和启停。已有同名插件沿用当前安装，保留补丁、配置和数据。
- Claude 美化随插件开关改变 Bot 私聊和群聊的背景、消息气泡与输入框。鱼的心情在 Bot 私聊提供原生挂饰，从插件读取绑定的分数、情绪和近期记录。
- 人味语气按 Bot 或群聊开启，学习模式暂停语气和心情判断。梗百科通过查词工具按需使用。

### D61 聊天插件原生设置

- 原生移除 Claude 美化预设和配色适配。已有用户安装的插件仍可在常规插件管理中卸载。
- 三个设置页直接调用插件的本机接口。心情支持按会话、工作区和 Bot 私聊绑定，Firefly 通过 Bot 状态刷新同步换段。挂饰直接使用插件原图。
- 人味语气保留逐聊天开关，提供原版语气选项和本地改写预览。梗百科自动预查保持默认关闭，可在原生设置开启，学习时暂停。上传词条和纠正由用户在原生设置中提交。

## 改过的上游文件

| 文件 | 改了什么 | 为什么 |
|---|---|---|
| `engine/ios.patch.yml` | 只在 `insert` 末尾追加了 `learning` 一项，已有条目没动 | 注册学习插件 |
| `.github/workflows/ios-ci.yml` | 新增 `engine-tests` job，以及 macOS job 里的「Learning SQLite on NodeMobile」这一步、Test summary 里打印 NLEmbedding 评估（这个文件是 fork 自己加的，不是上游的） | 见 D5、D9 |
| `docs/PLAN.md` | 从仓库根目录挪进来（git mv），然后补充内容 | fork 自己的文档 |
| `app/DshIOS/Views/SettingsView.swift` | 新增一个 5 行的分区 | 见 D7 |
| `app/Shared/Localizable.xcstrings` | 只在末尾追加：M1 34 条、M2 34、M3 41、M4 27、M5 27、M6 20、D29 1、D30 1、D32 1、第一批真机问题 27、1b 换名 40、第二批 13，共 266 条；已有条目没动 | 见 D10；五种语言逐条翻译，覆盖率 3862/3862 |
| `README.md`、`README.en.md` | M7：在「常见问题 / FAQ」前插入「学习功能」一节（含同步上游步骤），其他内容没动 | 总控 M7 |
| `app/DshIOS/Views/ExploreTabView.swift` | 删去「分享 Fish Pocket」一行入口，换成一行注释 | D29 |
| `app/DshIOS/Views/SettingsView.swift`（第二处） | 顶部分区删去「分享 Fish Pocket」一行入口，换成一行注释 | D29 |
| `app/DshIOS/Views/SupportDialog.swift` | 去掉「分享给朋友」按钮（两行），说明文字换成只提评分的一句，`share` 参数保留 | D29 |
| `app/DshIOS/Views/SettingsView.swift`（第三处） | `SupportLink.all` 去掉评分和官网、加开源仓库；页脚换一句 | D30 |
| `app/DshIOS/Core/SupportPrompt.swift` | `noteCompletedTurn()` 返回 false，原逻辑改名保留 | D30 |
| `app/project.yml` | 4 处 `CFBundleDisplayName: Fish Pocket` → `Firefly`，其他没动 | D31 |
| `app/DshIOS/Assets.xcassets/AppIcon.appiconset/*.png`、`app/Watch/Assets.xcassets/AppIcon.appiconset/AppIcon.png`、`AppIconPreview/Default.imageset/Default.png` | 换成 Firefly 图标（Contents.json 没动） | D32 |
| `app/DshIOS/Views/AppIconPage.swift` | 默认图标的名字「大肥鱼」→「Firefly」 | D32 |
| `native/ios-native/caps_nlp.m` | M3：新增 `vectors` 函数和分发里的一行，已有操作没动 | 见 D17 |
| `native/ios-native/ios_native.m` | M3：能力表 `nlp` 一行里加了 `"vectors"` | 见 D17 |
| `native/root/test/learning-sqlite.mjs` | M3：加一项知识库检查（这是 fork 自己加的文件）；D41：末尾打印 GBK 解码器是否可用 | 模拟器上验证 v4 表、trigram、float32 向量 |
| `app/Shared/ShareInbox.swift`、`app/Shared/WidgetSnapshot.swift`、`app/Shared/CallActivity.swift` | 各 1 行：读 App Group 改成 `AppGroup.id` | D36 |
| `app/project.yml`（第二处） | `DshShare` 的 sources 加 `Shared/AppGroup.swift` 一行 | D36 |
| `app/ShareExtension/ShareView.swift` | 标题和两句提示里的 Fish Pocket → Firefly；打不开 App Group 时显示诊断 | D36 |
| `app/DshIOS/DshIOSApp.swift` | 「不支持的设备」页两句里的 Fish Pocket → Firefly | D36（1b） |
| `app/DshIOS/Views/SettingsView.swift`（第四处） | `SupportLinksSection` 只留页脚；页脚换成 D37 那一句 | D37 |
| `app/DshIOS/Views/ExploreTabView.swift`（第二处） | 「反馈与社区」分区只留页脚 | D37 |
| `app/DshIOS/Assets.xcassets/LaunchMark.imageset/*.png` | 4 张图换成 Firefly（同步上游冲突时 `git checkout --ours`） | D38 |
| `app/DshIOS/Views/BotChatView.swift` | accessory 加 `.learningModeRefresh`；`BotTitle` 末尾加 `LearningModeMark`；`BotChatMenu` 末尾加一个 Section | D45、D50 |
| `app/DshIOS/Views/BotRoomView.swift` | accessory 加 `.learningModeRefresh`；`RoomMentions` 的 @ 行最前面加 `LearningModeChip` | D45、D50 |
| `app/Shared/ShareInbox.swift` | `Target` 加 `.session`；`ShareTargets` 加 `sessions` | D51 |
| `app/DshIOS/ShareTargetsWriter.swift` | 一起写最近 10 个会话 | D51 |
| `app/ShareExtension/ShareView.swift` | Bot 和群聊下面加「最近的会话」 | D51 |
| `app/DshIOS/Views/MainView.swift` | `receive` 加 `.session`：放进那个会话的输入框并打开 | D51 |
| `app/DshIOS/Views/MainView.swift`（第二处） | `Sheet` 加 `.mistakeReview`；`follow` 加 `.review`；回到前台和冷启动后刷新小组件的复习数据 | D53 |
| `app/Shared/DshLink.swift` | 加 `.review`（`fishpocket://review`） | D53 |
| `app/DshIOS/DshIOSApp.swift`（第三处） | 启动时撤掉旧版伙伴通知 | D58 |
| `app/LiveActivity/DshLiveActivity.swift` | `DshWidgets` 加 `ReviewWidget()` 一行 | D53 |
| `app/DshIOS/Models/BotModel.swift` | 加 `preview`；`refreshState` 里 `team = value` 后存一份 | D54 |
| `app/DshIOS/Views/BotViews.swift` | `BotHomeView` 状态未知且有缓存时显示 `BotPreviewList` | D54 |
| `app/DshIOS/Models/PluginPins.swift` | 1b 批量换名误改了匹配引擎英文报错的正则，已改回 "in Fish Pocket" 并加测试 `PluginPinsTests` | D36（1b） |
| `HomeScreenShortcut.swift`、`WhatsNew.swift`、`PluginPins.swift`、`PhoneRecordingExport.swift`、`PhoneRecordingViews.swift`、`BotIMPage.swift`、`BotViews.swift`、`ConversationShare.swift`、`DrawerView.swift`、`NativeCapabilitiesView.swift`、`PluginStoreView.swift`、`ShortcutsGuidePage.swift`、`WatchSetupPage.swift`、`SettingsView.swift`（第五处）、`DshIOSApp.swift`（第二处）、`LiveActivity/*Widget*.swift`、`NewConversationControl.swift`、`DshLiveActivity.swift`、`Shared/NewConversationIntent.swift`、`Shared/OpenWebIntent.swift`、`Watch/Views/HomeView.swift`、`app/Watch/Localizable.xcstrings`（末尾 1 条） | 字符串里的 App 名 Fish Pocket → Firefly，只换名字；同步上游冲突时保留上游改动，再把名字换回来 | D36（1b） |

没有改：`node_modules`、引擎版本、`ios.patch.yml` 里已有的条目、`ios-build.yml`、`LICENSE`、`project.yml` 里除显示名以外的内容、Bundle ID、App Group、签名、`test-root-sim.sh`、`conformance.mjs`。

## 新增的依赖

无。
