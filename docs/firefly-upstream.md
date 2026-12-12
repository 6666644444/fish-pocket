# Firefly 每日上游检查

默认分支 main 仅部署检查流程。应用基线由仓库变量 FIREFLY_STABLE_BRANCH 指定，缺省为 stable/firefly-v3。初始基线为 be4284717e26956ea36f2205cf012772814f3f8f，已通过 [iOS CI](https://github.com/6666644444/fish-pocket/actions/runs/48982371170) 并[构建个人版 IPA](https://github.com/6666644444/fish-pocket/actions/runs/48986499797)。检查只读基线，不自动更新 main、稳定分支或开发分支。

每天 UTC 03:17（北京时间 11:17）运行 [Upstream merge check](https://github.com/6666644444/fish-pocket/actions/workflows/upstream-check.yml)。GitHub 可能延迟调度。公共仓库连续 60 天无活动可能暂停定时工作流，届时在 Actions 页面重新启用。[调度规则](https://docs.github.com/en/actions/reference/workflows-and-actions/events-that-trigger-workflows#schedule)

- 比较稳定分支与 imsai-sh/fish-pocket 的 main，以唯一共同祖先为基准。每次上传 plan.json 和 plan.md，保留 30 天。up-to-date 表示上游提交已在基线历史中。
- low-risk 仅限允许列表中的少量文档文字修改。只有 Linux 和 macOS 针对同一候选通过后，才允许写入独立的 sync/validated-… 测试分支。相同树和父提交已存在时不重复发布。该判断只用于避免重复运行，不作为发布凭据。
- review 会让人工审查任务明确报错，禁止对整个上游创建候选。先下载报告，从稳定提交开独立适配分支，逐项检查冲突、依赖、数据迁移、插件、原生权限、签名和回归结果。分析任务本身失败时，先修复抓取、历史或工作流问题。
- 手动从 main 触发时默认 report_only 为 true。只有使用已配置基线并关闭 report_only 才能进入完整自动路径。scripts/sync-upstream.sh 是本地辅助脚本，不是定时入口。不要在稳定分支直接执行本地合并。
- 后续升级须人工验收并保留旧基线。可新建指向已验收 SHA 的稳定分支，再更新仓库变量。CI 复用流程固定到已验收提交，升级时同时核对并更新 upstream-check.yml 内的 ios-ci.yml 引用和测试契约。回退时恢复先前稳定引用和变量，必要时在 main 撤销对应部署提交。保留本机数据备份。

积压期间仍单独分析允许列表中的文档。queue.json 将随代码或其他待审内容修改的说明留在 held，只有独立、未重叠的普通文字可以进入 eligible。对实际进入上游主线的每次变更，按第一父提交核对涉及文件，连带保留相互依赖的文档。无法确认祖先关系时不自动提取。分离时只从共同祖先构造文档父提交，再用原三方规则复查路径、内容和合并树。测试分支第二段哈希指向该父提交，真实上游 SHA 见 queue.json 的 target。上游其他文件后续变化不会重复测试相同文档。完整风险检查与人工阻止依然独立生效。未经过人工核对的文档也不得直接晋升。

每日同时核对稳定版 npm 生产依赖。changes.json 记录新增路径与功能线索。候选交付、升级及回退见 [维护入口](firefly-maintenance.md)。
