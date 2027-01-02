# Firefly 智能排版 · 原生候选版

这不是 ChatGPT iOS 源码移植。最新版 ChatGPT 的闭源渲染器、真实字体参数、帧率、自动选择策略未公开且未实测。这里以 [ChatGPT Intelligent UI 官方行为说明](https://help.openai.com/en/articles/20001598-intelligent-ui-in-chatgpt) 为对照：简单回答优先用文字，复杂数据按需使用内联交互，卡片留在会话，不应改变对话或工具权限。

## 实现路径

- **输出一次**：设置中的试用开关给合适的本机对话增加固定版本的生成说明，无新服务、无额外推理、无工具重注册。开关仅在新一轮生效，不打断同一轮工具链。不再注入不等于删除支持 in-history 的供应商已经留在会话历史中的旧系统提示。普通回答不必添加卡片。
- **同一原生消息**：模型可在 Markdown 文字之间发出封闭的 `firefly-view` 围栏。只有可信的本机助手时间线解释它；普通文件、原始 Markdown 预览、远程及群聊不启用这条原生交互路径。旧 `schemaJson`、Bot 卡片、Kit 下游扩展和公式不改协议。
- **按需加载** 同一条回复的有效内联卡片都可交互。聊天中距可见区域不足 0.75 屏时开始加载，离开超过 1.5 屏后释放控件并保留实测高度。滚回时恢复滑块、选项和展开状态。离开会话后，本机最多保留最近 64 张编辑过的卡片的控件位置。
- **单卡校验** 每张卡仍限 12 KiB、32 个节点和 6 层深度，并检查版本、属性和公式。本地 SwiftUI、Charts 和 Canvas 只接收数据。卡片不能执行脚本、读取文件、联网、触发工具或代用户提交。异常时显示文字，损坏的 JSON 不生成数据。
- **流式稳定**：围栏尾部可能仍在生成时只显示占位，完整卡片可以在后续正文前出现。提交前控件禁用，避免一次点击丢在流式到历史切换中。已完成结构缓存有限，避免随每个 token 反复校验。卡片只落本机有界控件值，不写到模型上下文或会话文件。分享图片和朗读使用纯文字总结，不渲染控件；原始 Markdown 导出仍保留数据。
- **渐进能力**：复用原有深卡片以及 Mini Apps。需要回传给 Agent 的表单继续走授权的 Bot `show_view`，自由 HTML、SVG、JavaScript 动画和交互画布继续走独立 Mini App/既有 Bot Web 容器，而不是将可执行内容塞进任何一条 Markdown 回答。

## 能力对照

| 能力 | 本分支 | 尚需验证或明确限制 |
|---|---|---|
| 自动选择排版 | 普通私人会话、当前私人 Bot、五种学习模式共用固定指引，模型自行选择文字或组件 | 未保存偏好时默认开启，显式关闭照旧生效。不同模型的首轮选择需逐一实测 |
| 文字和图表混排 | 文本、标注、表格、指标、进度、横/纵柱状、折线、面积、圆环、时间线、展开区和标签页 | 小屏、大字体、深浅色和长篇滚动待真机 |
| 表单、计算器 | 本机数字/滑杆/切换/选择，既有受限公式即时计算；Bot 的可提交表单仍走既有机制 | 内联不回传、不接受自由文本；不影响工具权限 |
| 原生图形 | Canvas 示意图和原生 Charts 函数图，允许本地输入改变曲线 | 每条曲线取 81 点，采样处无定义就断线。离散采样不能保证检出采样点之间的间断 |
| 流式 | 正文流式、闭合围栏逐块显现、无效回退 | 不预览半条 JSON 的复杂组件树 |
| 历史与状态 | 原文随会话恢复；控件以本机、会话、消息、区块和内容隔离 | 不承诺跨设备同步；没有迁移或清理历史 |
| 速度和成本 | 不加模型调用、无新的运行时依赖 | 卡片会多输出 token；开关可能造成已有前缀一次重新预热，模型选择与帧率实测不能用 CI 代替 |

## 长文、公式与评测

普通 Markdown 表格每页最多显示 256 格，表头占用一行。翻页保留表头。超过 64 列时，流式消息和历史记录统一保留为可展开、可复制的 Markdown 原文，保留缩进和换行。表内的链接和图片语法保持原样，表后的正文和组件继续独立解析。分享多页表格时保留所有行。原始会话与 Markdown 导出保持原文。

内联公式的选区按实际出现次数还原原文。长公式拆成多个附件时只还原一次。编辑菜单和键盘复制使用相同的公式还原逻辑。行内图片提供 LaTeX 无障碍说明，真机朗读质量单独核对。

函数图选中后显示最近采样点的横纵坐标。自动纵轴按数据变化范围留白，柱图默认保留零基线。旧版 schemaJson 图表先校验数据，再决定画图、显示数据表或保留整个围栏的可复制原文。每页的图点和表格单元格合计上限为 4096，表头和空格也计入。图表校验、坐标范围和时间线跟随判断在 Linux 和原生测试中使用同一份 Swift 代码，实际触控、键盘和滚动仍需原生验证。

[120 个自然问题](../engine/test/fixtures/intelligent-layout-questions.json) 分成 12 类。使用 `bash scripts/test/review-layout-outputs.sh --help` 查看离线输入格式，按来源、模型、推理档位和完整提交分别保存 JSONL。评测器调用本项目 Swift 解析器，区分首轮、重试、缺样和降级。计算器检查多个控件能否改变同一个结果，图形按实际采样位置对齐。结构检测无法判断答案是否正确、控件是否在屏幕上可见或实际可操作。

原生对照在同台模拟器运行旧版和候选版，沿用同一份 Markdown、数量计算器与宿主测试。生成对照页前须核对同次运行的 29 张候选图和 3 份指标文件及其 SHA-256。离线交付检查从同一份原生测试树核对 V3 与智能排版用例。导出的截图、布局耗时和最终状态需要人工核对。固定回答、正式模型、官方客户端和 iPhone 实测各自记录，未采集的项目保留为空。

## 开源源码核查

下列均为当次固定的提交；没有把上游实现整包搬进 Firefly，保留既有依赖和许可边界。

| 源码 | 许可证/边界 | 结论 |
|---|---|---|
| [dsh-intelligent-ui @ c4920ad](https://github.com/yunyv/dsh-intelligent-ui/tree/c4920ad2327ee5dfdfb42744e4696286868d934e) | MIT | 工具展示元数据、React 客户端及 Worker DSL；不是原生 iOS 插件。借鉴结构版本和交互隔离。 |
| [OpenUI @ d347e54](https://github.com/thesysdev/openui/tree/d347e541969ff2757e9f699977e5177bbfa3eb97) | MIT | 最新有 SwiftUI/流式语言模块，但整合 Swift 6.4 宏、依赖及新的布局语言有迁移成本。142 个 parser、134 个运行时测试可复跑。 |
| [open-intelligent-ui @ 068982d](https://github.com/thesysdev/open-intelligent-ui/tree/068982d3135664386641faab7f2c31feebb1969f) | MIT | Next 演示，72 项库/图库及计算测试；不移植它的 Web 运行时、长提示词或历史策略。 |
| [Disdjj demo @ 33297b8](https://github.com/Disdjj/intelligent-ui-demo/tree/33297b8629c82fa5b7cc15dcd157ce90821463f3) | 仓库 MIT；不复用抓包材料 | 11 项 DOM/流式集成及 9 项状态测试可跑；仅作为流式设计对照。 |
| [OpenAI Apps SDK UI @ 0f00143](https://github.com/openai/apps-sdk-ui/tree/0f00143c7a639906f1621fe58e1b6be7b5bea46d) | MIT | Markdown directive 和 UI tokens；102 项库测试及额外真实 React DOM 交互验证，重挂载仍需自管状态。 |
| [OpenAI ChatKit JS @ 2261384](https://github.com/openai/chatkit-js/tree/22613848a656077a408788f028c7727e38d10449) | 根 LICENSE Apache-2.0，两个包 manifest 标 MIT | 类型与 React 包装，不是 iOS 客户端。2 个包类型检查、16 项测试。 |
| [pi-generative-ui @ d1abf2c](https://github.com/Michaelliv/pi-generative-ui/tree/d1abf2cb38fbf54c4b91d06677c700193d495887) | 包声明 MIT，无独立 LICENSE | macOS 独立窗口；32 项主机侧会话/协议测试，借鉴流结束时最后一次刷新，不使用抓取资料、脚本通道或 CDN。 |
| [Vercel json-render @ bcf640a](https://github.com/vercel-labs/json-render/tree/bcf640a72b9bec62d43d340de8c38b4c1dddcb3e) | Apache-2.0 | SwiftUI 实现值得后续看；参考结构大小限制、状态差量与原生控件白名单；核心 227 项测试可复跑。 |

## 验收和回退

1. 在同版 IPA 核对「设置 → 智能排版（试用）」的初始状态，先测默认行为，再切换为关闭并重开验证。分别在新会话测试一句简答、并排表格、柱状图、滑杆计算器和函数图。对每个获准测试的模型记录首轮与重试结果。
2. 一次长答间插三个卡片，跟随滚动、停止生成、回到底部、杀 App 重进。旧会话、群聊和 Mini Apps 对照。确认无假成功或静默丢失；开启前后对照同样输入、线路、缓存、首字时间、帧间隔。
3. iPhone 分别在浅深色、较大动态字体、VoiceOver、减弱动态效果下操作。调整控件，再退出重开；切换其他会话确认不串值。测试老用户覆盖安装，不卸载原 App。
4. 回退优先关生成开关；若渲染层需回退，仅回退独立分支的代码提交。已有回复仍是 Markdown，旧版本可以用代码围栏读原文，原会话、Agent、记忆和插件数据不迁移、不删除。

### Follow-up safety review

- Only successfully completed turns enable persistent controls; stopped, failed, blocked, or token-truncated turns retain a readable fallback, not a live card. A layout moving into the tool-step disclosure keeps the same rendering policy rather than reverting to raw JSON.
- Copy/quote and text shares use the readable fallback; raw Markdown export retains the original layout declaration. A card-only answer exposes the normal text actions through its selectable fallback. These summaries describe the initial answer, not any private slider adjustments.
- Mask image-share fallbacks again after decoding JSON. Chart labels are copied as single-line literal spreadsheet cells on the inline surface; number cells remain numeric. No changes to provider selection, permissions, or chat history formats.

- Rotated Bot archives and search results display a readable summary. Archives lack original per-block identity, so controls in archived Bot segments are deliberately read-only. Chart tables and clipboard exports preserve round-trip numeric precision, and inline formulas may only reference controls declared by that same card.
- Complex inline cards also have an aggregate limit of six tables/charts/diagrams and 256 data cells, marks or shapes. Oversized output keeps its text fallback rather than changing timeline virtualization.
