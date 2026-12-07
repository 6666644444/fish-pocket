# Firefly V3 接续与交付

从 [交付清单](firefly-v3-delivery.json) 的第一项未通过工作接着做。每项完成后更新证据和下一项，继续执行；提交、推送和阶段汇报不是交付。遇到外部验证依赖时继续处理其余可做的项。独立复查可以并行，结果回到同一候选版本统一验证。审查证据记录在 [V3 台账](firefly-v3-review-ledger.md)。

Windows PowerShell 查当前缺项（macOS 用 `python3` 代替 `py -3.13`）：

```powershell
py -3.13 scripts/check-firefly-v3-delivery.py --candidate HEAD
```

待验收时输出 JSON，`ready: false` 并以 1 退出。`next` 是首个尚未通过、也未标记为阻塞的验收项；已阻塞的项仍列在 `pendingGates` 并阻止交付。未测试的项目保留 `open` 或 `blocked`。通过时记录基于该候选 SHA 的真实证据，填写 `passed`、`commit` 和证据路径或链接。随最终报告保存一份填好的清单副本，用 `--checklist` 传入；无需为更新验收元数据而修改已冻结的候选提交。

最终打包后，把 GitHub 上对应 iOS CI run 的 metadata 和同一次 attempt 的 jobs JSON、打包工作流的 IPA 与 `Firefly-ipa-verification.json` 下载到本地，再从 `TestResults-attempt-<n>` 下载 `Firefly-native-evidence.json`。用收据的 `acceptanceRunId` 和 `acceptanceRunAttempt` 定位证据；同一个 run 的另一次重跑不能代替打包时使用的 attempt。无需轮询 CI。然后运行：

```powershell
py -3.13 scripts/check-firefly-v3-delivery.py --candidate <已验收完整SHA> --checklist <验收清单.json> --run <ci-run.json> --jobs <ci-attempt-jobs.json> --receipt <Firefly-ipa-verification.json> --ipa <Firefly.ipa> --download <HTTPS下载链接> --report <验收报告.md> --reviews <独立审查清单.json> --native-evidence <Firefly-native-evidence.json>
```

检查复用仓库的 CI 与 IPA 验证器，重算下载文件的 SHA-256，并检查报告引用相同提交和哈希。V3 验证还会逐字节匹配构建脚本原样复制的引擎入口、配置与 `plugins/`、`shims/`、`runtime/`、`skills/`，拒绝四个目录中的额外文件。此检查不等于可重现构建，也不覆盖 npm 生成的文件、原生编译产物的源码对应关系或签名。离线脚本不认证本地 JSON 的来源、不请求下载地址，也不代替独立审查、模型对照或已签名安装后的验证。交付时人工确认输入来自对应的工作流、下载链接可访问，且报告明确记录已通过、未验证和任何签名限制。

独立审查清单是 `{ "candidate": "完整 SHA", "rounds": [...] }`。每轮提供 `round`（唯一正整数）、`area`（V3 §17 编号）、`baseline`、`target`（测试所用的完整 SHA）、`scope`、`sourceTrace`、`challengedAssumption`、`counterexample`、`testResult`、`disposition`、`remainingRisk`、`evidenceFile`（清单目录内的相对位置）和 `evidenceAnchor`（占据文件中独立一行的唯一标题或标记）。标记匹配忽略行首行尾空白和大小写。至少有 30 条，覆盖所有 30 个审查范围，且测试版本属于验收提交的历史。离线检查会拒绝缺项、重复反例及结果、证据标记重复、路径逃逸和无关提交；它无法代替逐轮验证证据内容、独立性和候选版上的回归。

拿到 macOS 的测试结果后，保留 `TestResults.xcresult`、`Firefly-native-tests.json` 和 `Firefly-native-evidence.json`。打包验收要求 `Verify Firefly native XCTest cases` 通过，它核对 `LearningSkillCandidateTests`、`MiniAppFilesTests` 和 `PDFPageExportTests` 指定用例是否实际通过；总测试数大于零不再足够。离线交付还会校验结果文件中的提交、run 和 attempt，并重新验证这些用例；仍需从对应的 Actions 产物获取文件，不能以手工构造的数据替代。可本地用 `python3 scripts/check-v3-native-tests.py < Firefly-native-tests.json` 复核。Office 保留同一提交的 Python 产物、`SHA256SUMS` 和 Quick Look 截图，按 [Office 验证步骤](firefly-v3-evidence/local-validation.md#office-desktop-cross-check) 核对内容与分享副本。自动截图只覆盖预览，分享和外部编辑保留单独结果。若没有已签名安装的证据，在最终报告中单列；Windows 本地通过不能填充这些项。
