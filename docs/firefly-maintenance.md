# Firefly 长期维护入口

## 分支与发布

- **应用源码**从 `stable/firefly-v3` 取。初始稳定版 1.2.3（14），提交 [be42847](https://github.com/6666644444/fish-pocket/commit/be4284717e26956ea36f2205cf012772814f3f8f)。[完整验收](https://github.com/6666644444/fish-pocket/actions/runs/48982371170) 和 [个人版 IPA](https://github.com/6666644444/fish-pocket/actions/runs/48986499797) 对应同一 SHA。不要从 main 构建 Firefly 或用 main 覆盖稳定源码。稳定分支规则要求 PR，禁止强推和删除，不要求第二人批准。维护者负责核对签名、数据和验收凭据。
- **维护入口**为默认分支 main。[每日检查](https://github.com/6666644444/fish-pocket/actions/workflows/upstream-check.yml) 按 [同步说明](firefly-upstream.md) 分流。下载 upstream-analysis 中的 plan.md、plan.json、queue.json 和 changes.json。queue.json 列出积压期间独立测试和连带保留的文档。changes.json列出非合并提交标题、新路径、工具、迁移及原生接口线索，不执行未审查的上游代码。review 会触发红色人工审查告警，先检查分析与依赖审计各自是否成功。解决后需把上游提交纳入稳定版的祖先历史，否则每天还会识别到同一差异。不得通过伪造合并关系清除告警。
- **准备版本**时，从稳定分支开 `sync/candidate-简短英文代号`（代号用字母、数字、点、下划线或短横线），仅将经过人工功能审查的代码推入。分支名即提名。其余开发分支不自动打包。低风险自动测试分支只含文档，不打包。候选需要继承稳定版的 ios-ci.yml、ios-ipa.yml 和校验器。若改动这些文件，先独立复核并手动验收。技能的 SKILL.md 也会随包分发，单改 Markdown 时原 CI 可能跳过，可在候选分支手动运行 iOS CI。
- **交付**由 main 的 [验收入口](https://github.com/6666644444/fish-pocket/actions/workflows/ios-ipa.yml) 监听独立 iOS CI。核对两端必需步骤、提交、attempt、仓库、当前分支头及稳定祖先。跳过同 SHA 正在构建或已有验收包、无产品变化、仅维护或文档的更新。只有派发任务有 Actions 写权限。既有候选分支的同名工作流再次核对 CI、打包 arm64 个人版并核对 V3 源码、Bundle ID、App Group、分享和 LiveActivity 扩展。手动在 main 输入 CI 编号只预检。手动补包使用应用候选分支和对应 acceptance_run，不要使用 main 或无验收参数的测试包。
- **取包**看 [Firefly package notice](https://github.com/6666644444/fish-pocket/actions/workflows/firefly-notice.yml) 的 Summary 和产物内 Firefly-ipa-verification.json。核对版本、改动、SHA、CI 编号和 SHA-256。Actions 产物默认 10 天，及时把已验收 IPA 和凭据保存到私有备份。候选不自动发布。正式升级应在构建前提高 MARKETING_VERSION，验收后手动发布同提交的正式 GitHub Release，附安装说明与可用下载。侧载版 UpdateChecker 在启动或回到前台按约 24 小时间隔检查 releases/latest，只提示更高版本号。同版本新 build、草稿、预发布和 Actions 附件均不会触发该提醒。发布前确认授权及第三方许可。

## 不能丢的能力

| 边界 | 复核内容 |
|---|---|
| DSH、DS Bot、FreeHand | 保留 engine/runtime 下的兼容补丁摘要、私聊与群聊归属、历史分段、工具 ID、委派与取消。新版本必须重新检查补丁命中，不放宽摘要。标准上下文默认，缓存观测可选，主动裁剪留在实验范围。 |
| 大肥鱼、学习、Hermes | 六插件离线资源、绑定与停用、长期记忆与成长、心情挂饰、学习库、OCR、研究断点和私聊 PDF 必须分别验证。用户主动关闭优先。技能按需加载，任务结束提案默认关闭，安装仍需审核。 |
| 原生能力 | 逐项核对注册、会话可见性、权限拒绝与撤销、实际返回和重启后偏好。图片需要视觉线路。外部连接、付费、系统权限及危险操作保留授权。分享与灵动岛扩展必须保留，小组件位于 app/LiveActivity/DshLiveActivity.swift 的 WidgetBundle。个人变体不带 Watch。 |
| 持久测试 | main 跑 node --test scripts/test/upstream-plan.test.mjs 及 python3 scripts/test/test_firefly_delivery.py。应用分支跑 engine 的 npm test、scripts/test/test_ipa_acceptance.py、插件回环、原生 XCTest、容器迁移及 17 页截图。界面出现不代表实际功能通过。 |

## 数据和回滚

1. 覆盖前做加密设备备份并核对可恢复性，另存学习库 SQLite 快照和导出、Bot 导出、重要会话与工作区文件、技能和可导出的 Mini App 数据。保留旧 IPA、签名团队和应用标识。不要卸载旧版。重签需核对 com.firefly.learn.2gafst、group.com.firefly.learn.2gafst 及扩展实际授权。系统备份不保证所有密钥、沙盒和第三方状态都可跨设备恢复。
2. Bot 导出包含所选人设、记忆和私聊摘要内容，不能代替全量还原。学习库备份不包含 Bot 记忆、用户技能目录、独立人格与心情事件、所有会话或 WebKit 数据。Mini App 存储按应用 ID 隔离，删应用可能连同数据删除。模型凭据和个性化设置单独确认，保留安全的重新授权途径。不要把密钥写入迁移报告。
3. 学习库 JSON 仅导入空库，自动提案不从文件授予新授权。SQLite 恢复先验证结构和外键，再保留现有快照。引擎启动恢复只恢复配置。FreeHand 观测与排除项、Hermes 开关需分别复核。禁止用老版本直接打开更高版本数据库。遇到升级失败先冻结副本，再用匹配旧版本的升级前备份恢复。
4. 在包含旧版和候选 Git 对象的仓库，用 Node 24 执行 main 上的 `node scripts/test/learning-rollback.mjs <可信新提交> <可信旧提交>`。只运行可信提交，使用临时合成库。0d10ccc、7c44f45 与 be42847 的学习库均为 schema 15，测试涵盖笔记、学习记忆、知识库、关闭偏好和备份。无法据此确认整机降级。

## 排障与性能

每日 npm audit 覆盖稳定版生产锁文件，高危及以上阻断测试发布。原生库、Python、插件锁定版本和供应商公告仍需升级时分别核对。CI 不需要独立测试线路或用户凭据。
故障先记录版本、SHA、系统、操作顺序、时间、错误码及频率。只分享复现所需的合成样本和脱敏片段。会话导出含子会话，原始日志、图片、数据库和模型输入可能含隐私，不可直接上传。Worker 外网异常仅复现时开启 FIREFLY_FETCH_TRACE=1，取分段时延后关闭。Shell 池最多六个，保留一个空闲实例，额外实例约 30 秒后释放。用 worker-stop、shell、freehand-context 测试和本地 freehand-benchmark 复查。真机发热、耗电和长时内存要单独量测，不能用桌面耗时替代。不要用按目录清空或按年龄删除的办法清理用户数据。
