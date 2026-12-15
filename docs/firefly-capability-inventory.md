# Adaptive Harness：现有线路与保护边界（阶段六 P0-A）

基线 `496fdc2f8925e40e5827c65dcf4d6d0449909ef9`，只读盘点，不是运行配置或另一份模型表。交付条件沿用[开发路线](firefly-development-roadmap.md)。路径以仓库根为准，`E/` = `engine/`，`D/` = `engine/node_modules/@deepseek-ai/`，`P/` = `D/dsh-llm-pi-ai/src/`，`A/` = `app/DshIOS/`。锁定版本见 `E/package-lock.json`，本机比对 DSH 与 LLM 适配器 0.2.2-rc.5、pi-ai 1.5.2、ds-bot 0.4.6、dsh-image-gen 0.11.4。

**证据边界**：默认指空白 web profile 叠加 `E/ios.patch.yml`；首次启动写入的可修改设置另列。注册指临时空目录、无凭据、合成 host 捕获实际插件的注册回调；回环指本机假服务请求，不含真实登录或推理。没有读取用户配置，实际启用的线路、模型权重/版本、权限、可用额度、服务端行为和 iPhone 表现均未知。

## 线路、设置与默认值

| 入口及源码 | 注册 / 默认 | 可配置与生效条件 | 已核对 / 不可推断 |
|---|---|---|---|
| DeepSeek 直连：`D/dsh-base/cordis.patch.yml:90,549`；`D/dsh-llm-deepseek-api-key/src/index.ts`、`D/dsh-llm-deepseek-account/src/index.ts`；`D/dsh-llm-deepseek/src/adapter.ts:142` | 两个插件各注册一条线路及目录项：`deepseek-official`、`deepseek-account`。空白配置的 `agent-default-model` 为 `deepseek-official/deepseek-flash` | 原生 DeepSeek Messages；前者引用 API key，后者须有目标允许的账号授权；不与 pi-ai 的 `deepseek` 互换 | 配置转储、注册已核；未实测目录刷新、授权、图像或续跑 |
| 第三方 / 自定义：`P/index.ts:210–338`、`P/provider.ts:29–64`、`P/config.ts:358` | `llm-pi-ai` 默认提供目录和模型发现；空配置 42 个候选、0 个已声明、0 条适配器线路 | `providers` 指定后注册；目录线路可沿用原生认证和协议。指定凭据缺失须报错，不可偷换账号；合法别名不可按模型名合并 | 4 种自定义协议各用一个虚构 profile 注册成功，未发请求。目录数不等于可用服务数 |
| 积分：`E/plugins/fish-pocket/index.mjs:56–99,139–166,174–282` | 独立注册 `fish-pocket`，不注册设置目录或发现服务；初始模型标识 `deepseek-flash`，协议为 Chat Completions | 依赖网关和运行时凭据；同服务缓存与异步列表更新，按条目取 compat，过滤不满足聊天要求的条目，不覆盖用户 providers | 回环验证凭据门槛、配额错误和工具对；异步刷新用例有一次失败，见下。非原生 Responses |
| 原生界面：`A/Views/ModelProvidersView.swift:40–128,1673–1697,1878–1912`、`A/Models/ThinkingLevel.swift`、`A/Models/FishPocketEverywhere.swift` | 合并 `llm/listProviders` 与 `llm/listConfigurableProviders`，再读设置、凭据状态和账号模型目录；积分单列 | 自定义协议由配置图提供；区分 active、configured、usable。用户显式“一键使用”才切换全局默认，不能重写会话/Bot 单独选择 | 静态源码；未测原生设置保存、登录及升级。思考显示不是请求实际档位 |

## pi-ai 目录快照（42 个 provider，1,643 个模型条目，非去重模型数）

取实际空配置目录 ID，按 `@earendil-works/pi-ai/providers/all` 的 `getBuiltinModels(id)` 中各条目的 `api` 集合分组；入口过滤见 `P/catalog.ts:176–217`。**不是**根据品牌推断，混合组按每个模型解析，不代表同一模型支持整组协议。只有 C/R/A/G 能由显式 `api` 指定；其他协议由目录原生实现提供，不可直接塞入自定义表单。

| 内置条目协议集合 | 目录 ID |
|---|---|
| C = `openai-completions` | ant-ling, baseten, cerebras, cloudflare-workers-ai, deepseek, groq, huggingface, kimi-coding, moonshotai, moonshotai-cn, nvidia, qwen-token-plan, qwen-token-plan-cn, qwen-token-plan-individual, qwen-token-plan-individual-cn, together, xiaomi, xiaomi-token-plan-ams, xiaomi-token-plan-cn, xiaomi-token-plan-sgp, zai, zai-coding-cn |
| R = `openai-responses` | meta, openai, xai |
| A = `anthropic-messages` | anthropic, minimax, minimax-cn, vercel-ai-gateway |
| G = `google-generative-ai` | google |
| A + C | fireworks, openrouter |
| A + C + R | cloudflare-ai-gateway, github-copilot |
| A + C + G + R | opencode, opencode-go |
| C + `azure-openai-responses` | azure |
| `bedrock-converse-stream` | amazon-bedrock |
| `google-vertex` | google-vertex |
| `mistral-conversations` | mistral |
| `openai-codex-responses` | openai-codex |
| `pi-messages` | radius |

## 交叉能力：不能只看聊天请求

| 边界及源码 | 现有路径、默认和条件 | 本机证据 / 集成前保护项 |
|---|---|---|
| 协议与历史：`P/catalog.ts`、`P/replay.ts:81–105,190–224`、`E/node_modules/@earendil-works/pi-ai/dist/api/openai-responses-shared.js:12–26,237–269` | 目录声明 text/image、各模型自己的推理映射；Responses 中 phase 可随 textSignature 序列化、重放；另有推理签名、工具签名 | R/A/G 回环仅核请求投影；未证明全链路 phase、终止/取消、工具并行、签名、长上下文或视频/音频/PDF。优先补同路由连续两轮、切换路由及失败终止对照；不能把 C 当 R 的无损回退 |
| 启动与授权：`E/boot.mjs:107–166`、`E/runtime/{permission-default,web-fetch-default}.mjs`、`E/ios.patch.yml:6–78` | 首次缺少对应配置时种入可修改的 `danger-full-access`、搜索 auto / 抓取 http；iOS 替换 subprocess/sandbox，关闭上游遥测、开发上下文和 office-kit/skill-office | 本机测了首次写入、已有选择与不重复写入；这不是 iOS 系统权限，也不授权跨会话或隐私数据操作 |
| 工具和恢复：`D/dsh-base/cordis.patch.yml`、`D/dsh-web-app/{cordis.patch.yml,presets/ptc.patch.yml}`、`E/runtime/freehand-checkpoint-host.mjs` | 合成 profile 顶层有 agent-loop、llm-retry、jobs、session-checkpoint-policy、spill、结果裁剪、MCP、原生执行器；顶层 PTC、subagent 工具和 workflow 关闭，另有预设及进程内 spawn/fork 服务 | 配置转储不代表每轮工具可见。文件检查点仅见可信 host/CLI 入口，不能据此承诺中断后无副作用恢复。保留执行前权限检查、工具 ID 对、取消和重试边界 |
| 设备能力：`E/ios.patch.yml:106–159` → `E/plugins/<id>/index.mjs`；[现有动作目录](action-catalog.md) | 插入 subprocess-ios、sandbox-ios、ios-host、ios-native、ios-speech、ios-jobs、ios-call、ios-voice-message、ios-connectors、fish-pocket、learning、ios-documents、freehand-context | 13 项配置存在，不代表原生桥/授权或 MCP 已就绪；保留设备、语音、文档与连接器各自入口，不用聊天模型能力推断工具权限 |
| Bot / 插件：`E/plugins/ios-host/{pins.json,builtins.mjs}`、`E/runtime/chat-plugin-install.mjs:9–16`、`E/ios.patch.yml:80–104` | ds-bot、dsh-image-gen 首次启用，保留用户停用；Bot 配置禁自动更新、memoryTidy、遥测和 commandShield。另有 dsh-feiyu-mood、dsh-memewiki、dsh-fish-tone、dsh-fish-tone-flavor、@ssamurias/dsh-fish、@kanadego/dsh-heartbeat 的安装逻辑 | 空白 profile 尚未选择内置插件，提示缺 bot（测试明确允许），不证明 Bot 已运行。保留 `E/runtime/heartbeat-authorization.mjs` 与 `E/plugins/learning/companion-bridge.mjs` 边界；不可另开后台循环 |
| FreeHand：[设计与已有保护](firefly-freehand.md)；`E/plugins/freehand-context/index.mjs:39–147`、`E/runtime/{freehand-observation,freehand-route,freehand-context,package-compatibility}.mjs` | 开发编辑、Bot/群测量与日志默认关，nativeObservation 入口开但观察偏好默认关。固定版本补丁传递 prepared route；摘要含 provider、模型、API、baseUrl、适配器版本，内存快照另判失效 | 本机验证选择加入、撤回丢弃、投影不拆工具对和端点切换。摘要不能证明账号或价格；未知绑定不可复用为能力凭证，禁止记录原始 URL、密钥或用户内容 |
| 学习：`E/plugins/learning/index.mjs:632–725`、`quiz-tool.mjs`（同目录） | 独立 API，模式切换校验学习者及会话归属；quiz 有学习资格检查；KB、笔记、记忆、论文、掌握、可视化、研究在 mainSession 下注册，排除子代理和心跳引擎会话 | 静态；mainSession 不是通用写授权。保护普通/Bot/群归属、重复提交、切换会话、成绩读回与记忆隔离 |
| 研究与检索：`E/plugins/learning/research-tool.mjs:42–83`、`E/plugins/learning/research-config.mjs:25–53,605–738,1073–1205` | 默认 session、无候补、搜索 auto；app-provider 和会话走 llm.stream，自定义走独立非流式 C/R/A/G。专选 Bocha/Tavily/Brave/Exa 或 app-web 不等于 auto 的多源尝试 | 静态；单独测 Web 撤权/恢复、KB 限定、指定来源失败、候补模型与凭据绑定。部分统计会估算或缺值归零，不可推断真实缓存命中率、账单或主对话兼容性 |

## 定向证据与缺口

Node 24.24.0，Linux，独立空 HOME；从 `engine/` 执行 `node --test test/{fish-pocket-route,ios-patch,permission-default,web-fetch-default,freehand-provider-wire,freehand-observation}.test.mjs`（Bash），**并行 30/31，零跳过**。仅 `test/fish-pocket-route.test.mjs:193` 在固定 50 ms 后读取的首条列表请求尚不存在；`plugins/fish-pocket/index.mjs:263` 以 `void readListing()` 异步刷新。隔离该文件、`--test-concurrency=1` 对照 16/16，不抵消前次失败。建议用有界的实际请求和更新事件同步代替睡眠，保留全部断言，复核并发。未改运行时代码、测试、默认值或用户数据。

升级锁文件时重跑：空白目录下 `dsh web --patch <绝对路径>/ios.patch.yml --dump-config` 检查主配置和预设；合成 host 分别挂载四个入口，捕获 `registerConfigurableProviders` 与 `registerAdapter`，比较目录、`supportedProtocols()` 和逐模型协议差异。目录变化不是自动选用、自动移除或调用服务的许可。以上为基线证据，非后续提交的放行凭证。
