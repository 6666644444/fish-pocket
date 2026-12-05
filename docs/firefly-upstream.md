# Firefly 上游维护

## 依赖关系

~~~mermaid
flowchart TD
  UIKit["Firefly SwiftUI 和 UIKit"] -->|本机认证 HTTP、订阅和调度| Host["Fish Pocket iOS Host"]
  Host --> Runtime["NodeMobile、Bash Worker、本机桥"]
  Host --> DSH["固定版本的 DSH 和 DS Bot"]
  DSH -->|agent 事件、设置与工具接口| Firefly["Firefly 学习与聊天插件"]
  Bootstrap["Firefly 插件初始化与兼容层"] --> Firefly
  BotState["DS Bot 会话和记忆存储"] -->|只读会话归属| Bootstrap
  Firefly --> LearningState["学习 SQLite 和备份"]
~~~

| 边界 | Firefly 负责 | 升级检查 |
| --- | --- | --- |
| Host 启动 | `engine/boot.mjs` 在加载 DSH 前调用 `engine/runtime/firefly-bootstrap.mjs`。Firefly 独立准备插件，保留禁用项和已有配置。 | 在干净的模拟器安装上核对离线插件文件、插件列表和本机 API。 |
| 会话归属 | `engine/runtime/bot-compatibility.mjs` 识别私聊、群聊、历史分段和任务。读取 DS Bot 状态，写入与迁移由 DS Bot 管理。 | 用当前 DS Bot 的真实存储模块迁移旧状态，验证所有会话 ID 和任务隔离。 |
| 聊天和学习 | `engine/plugins/learning` 通过 DSH 事件、工具和本机路由接入，学习开关按 Bot 或群聊保存。心情、语气和梗维基在提示组装时应用各自的策略。 | 验证群聊、记忆事件、心跳、主动消息、学习模式和插件开关的组合。 |
| 版本补丁 | `engine/runtime/package-compatibility.mjs` 集中保存已审核的加载期兼容补丁。每个补丁只匹配指定路径和 SHA-256。 | 升级任一关联插件前复核摘要、补丁锚点和行为。兼容表需要跟随包升级维护。 |
| 后台工作 | `BackgroundWork` 汇总本机任务、计划和聊天连接，`BackgroundKeeper` 对接 iOS 生命周期。已有的心跳投递开关也参与判断。 | 设备上检查静音音频、按需保活、来电恢复、心跳和系统后台刷新。 |
| 本机界面 | Firefly 的学习界面、输入框、文本选区和心情挂饰保留独立组件。上游桌宠通过布局障碍避开挂饰。 | 区分单元测试、模拟器接口检查和真实手势操作。 |

原位修改主要在 `engine/ios.patch.yml`、`engine/boot.mjs`、`module-redirects.mjs`、聊天/群聊/主导航容器和 `app/project.yml`。前两者处理插件装配与隐私默认值，加载器提供版本适配入口，界面容器处理本机组件接入，ProjectSpec 固定标识符与扩展。下次同步先更新兼容层与契约测试，再检查这些接入点。图和引擎说明可参照 [Fish Pocket 的架构文档](architecture.md)。

## 自动同步流程

1. `upstream-check.yml` 使用 `FIREFLY_STABLE_BRANCH` 指定的 Firefly 分支，默认使用 `feat/sync-upstream-1127`。它抓取 Fish Pocket 的 `main` 并固定两个提交及共同祖先。手动运行可指定分支，默认仅生成报告。
2. `upstream-plan.mjs` 记录路径、文本冲突、双方重叠、依赖版本及契约相关路径。自动合并限于少量、无重叠的已列入允许范围的文档文字修改。核心、配置、依赖、资源、协议文件的代码内容及任何重叠变更都需要人工审查。
3. 低风险更新用 Git 合并树生成双亲候选提交和 bundle。Linux 与 macOS 以只读令牌针对同一 SHA 运行校验。通过后，写权限任务再次检查 Firefly 基线和两位父提交，再推到独立的 `sync/validated-…` 测试分支。
4. 正式分支使用受保护的 PR 流程，要求当前 SHA 与 CI 匹配，完成相关模拟器和真机验收，审查数据与签名影响，再由维护者合入。GitHub 的定时工作流从默认分支加载工作流文件。默认分支部署流程和设置 `FIREFLY_STABLE_BRANCH` 时须指向已验收的稳定基线。自动化推送使用内置令牌，因此候选的 CI 通过可复用工作流在推送前运行。 [GitHub Actions 文档](https://docs.github.com/en/actions/reference/workflows-and-actions/events-that-trigger-workflows) [工作流触发规则](https://docs.github.com/en/actions/how-tos/write-workflows/choose-when-workflows-run/trigger-a-workflow)

复杂更新从已验收分支新建 Git worktree，保留旧稳定引用与临时数据副本。分析包提供 `plan.json` 和 `plan.md`。完成适配后推入 `sync/**`，以此触发直接 CI。正式升级和回退均从 PR 管理，与用户的本机数据备份分开处理。

## 后续接入 FreeHand

DSH 的 `ctx.agentLoop` 仍为唯一执行循环。当前接入端使用 DSH 的 agent 生命周期、原生工具执行器与 PTC 执行器、`ctx.subprocess` 和 iOS Worker。将来可以先验证上下文预算、执行与取消、缓存键和资源调度的契约，通过独立插件封装实际策略，再在同一执行循环中接入。保留会话 ID、权限检查、事件语义和中断清理。FreeHand 库、调度逻辑和界面均留待下一阶段。
