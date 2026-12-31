# Orkyn 与 Orca 工作流对照

2026-12-30 更新 Orkyn 侧进度。本次选取 72 条工作流，其中 37 条已有入口，27 条部分覆盖，8 条仍有缺口。这些工作流规模不同，未加权，也未覆盖两个产品的全部功能。数字只用于跟踪这份清单，不能换算成产品完成率。

**版本范围**　Orca 以 2026-12-26 抓取的 [main 快照 d6769dd](https://github.com/stablyai/orca/commit/d6769dd0a1f69b43753536e2936da3129ea3cd06) 为准。提交时间为 14 时 39 分 UTC。对照时的[稳定版 v1.4.323](https://github.com/stablyai/orca/releases/tag/v1.4.323) 和本机 1.4.320 与这个快照不同。Orkyn 从[主线 f05e6db](https://github.com/Luymnfield/Orkyn/commit/f05e6db06469fde4fecf86e473040f1503c24493) 加上 [Ego Lite 分支 #27](https://github.com/Luymnfield/Orkyn/pull/27) 和当前分支的改动评估。正式版用户尚不能据此推断功能已经发布。

**读表方法**　“已有”表示能定位到相应代码及入口。“部分”表示能完成部分步骤或只覆盖部分平台。“缺口”表示在 Orkyn 中未找到可用的对应流程，链接指向最接近的接入点。源码对照用于追踪实现位置，未在两款产品上逐项进行同机实测。

## 先做什么

1. **验证真实 GitHub 与后台常驻的 PR 自动修复**。PR 跟踪游标、去重待审批修复卡片、批准后隔离修复以及换提交/关闭/合并/撤回停止的逻辑已接入 SQLite（schema v32）、应用和 `toolula serve --execute-schedules`，并通过替身测试。已用真实公开 PR 的 CI 失败验证无界面守护进程轮询、重启去重及审批前不执行。仍需在受控仓库验证批准后的修复、写入和撤销。 Orca 的 [watch-pr](https://github.com/stablyai/orca/blob/d6769dd0a1f69b43753536e2936da3129ea3cd06/src/cli/automations/automation-watch-pr.ts) 负责等事件，修复行为仍取决于任务和授权。
2. **完善 Linux 常驻任务**。已补齐 `SSHRemoteClient`（远端探测、文件树、SHA-256 防冲突原子保存、Git 状态/差异/暂存/提交、多端口回环转发、断线保留草稿重连）与 `RemoteWorkspaceView`，并通过 `fake-ssh` 和本机 `asyncssh` OpenSSH 回环校验。[真实 Linux 验收](../Tests/ToolulaCoreTests/LinuxWorkspaceTests.swift) 已覆盖并发保存、全新连接取回后台任务输出及退出码。已增加按目录运行的[常驻队列](../Sources/ToolulaCore/LinuxResidentAgent.swift)，验证断线、重复投递和重启队列。远端 systemd 登录启动及远端原生助手仍需实机验证。
3. **继续完善手机端验收与多设备实测**。已实现默认关闭的独立 `allowFiles` / `allowGit` 授权，支持手机端浏览与编辑文件（`openat` + `O_NOFOLLOW` 防越界、敏感/受保护路径拦截、强制 SHA-256 防冲突、冲突保留草稿）、查看 Git 差异、暂存/取消暂存及确认后提交（不在手机端直接推送），并通过 375pt WebKit 与 OpenSSH 回环测试。本轮在 Mac 与 Linux 上验证独立配对、动态权限、并发冲突和撤销。已加入独立授权的手机创建工作区和 Mac 审批，仍需真机弱网验收及原生推送。
4. **把并行任务变得可追踪**。Claude 子调用已能展开查看，下一步让多个工作区运行同一组测试。选择结果前展示差异，取消后检查资源回收。
5. **补平台与生态**。Android 和 iOS 分别跑启动、操作、截图、安装和异常恢复。插件目录需校验版本、权限变化和回滚。Windows 与 Linux 应先建立独立构建和测试通道。

## Orkyn 值得保留的能力

- [本地 MLX](../Sources/ToolulaAI/MLXEngine.swift) 与[机型推荐](../Sources/ToolulaAI/Recommender.swift)可用于本地草稿、分析和隐私敏感工作。
- [照片分析](../Sources/ToolulaAI/PhotoMeasure.swift)、[修图](../Sources/ToolulaAI/Retouch.swift)、[相册整理](../Sources/ToolulaAI/AlbumSweep.swift)、[绘图](../Sources/ToolulaAI/Images.swift)、[视频](../Sources/ToolulaAI/Video.swift)和[音乐](../Sources/ToolulaAI/MusicEngine.swift)可与工作区任务共用创作流程。
- [岗位工作室](../Sources/ToolulaAI/PositionStudio.swift)和[本机管家](../Sources/ToolulaAI/PodStewards.swift)适合把日常重复工作沉淀成可审批、可复查的任务。
- [可选 Ego Lite](../Sources/ToolulaAI/EgoBrowser.swift)支持按对话划分空间，遇到登录与验证交给用户。没有证据支持“绕过所有检测”的说法。

## 本轮复测入口

- [完整仓库验收](../scripts/check_large_project.py)在 Orkyn 主线 f05e6db 上运行三项限定任务，覆盖并行开发、合并后检查、原会话修复、独立复审和依赖项集成。所有合并都在临时仓库完成。

- [窗口自测](../scripts/check_pane_transfer.py) 使用隔离项目和真实 macOS 窗口，验证标签移出、跨窗口分屏、布局与焦点保存、返回主窗口和空窗口关闭。
- [完整项目](../scripts/check_project_acceptance.py) 使用本机 Claude Code 和本地脚本模型，检查 PhotoShelf 并行开发、失败后的原会话修复、独立验收及 Git 合并。[本地真实推理](../scripts/check_live_model.py) 另用 Qwen3 Coder Next 完成两个模块的规划、编码、集成修复、审查与合并。付费模型与大型项目的规划质量仍需另行评估。
- [Claude 子任务](../scripts/check_claude_trace.py) 用本机 Claude Code、真实执行器及本地脚本模型，在临时项目中调用 Agent 和 Read，核对落库的父子关系、读取内容、结果及用量。
- [额度耗尽后接管](../scripts/check_fleet_plan.py) 的 `--failover quota --real-claude` 用脚本模拟 Codex 额度耗尽，已安装的 Claude Code 在同一工作区实际读取并改写未完成文件。模型响应由本地服务提供，未消耗真实账号额度。
- [GitHub 无界面监听](../scripts/check_live_watch.py) 通过真实 gh 读取有失败检查的公开 PR，在临时数据库里启动监听进程并重启一次，验证只有一条待审批建议。不执行 PR 代码，不向 GitHub 写入。
- [OpenSSH 回环](../scripts/check_remote.py) 在临时 Git 仓库上验证文件冲突、差异、暂存、提交与显式命令，并检查手机网页配对与撤销。远端仍是本机上的临时 SSH 服务。

- [PR 审查、跟踪和自动修复](../Tests/ToolulaCoreTests/GitHubTests.swift)、[PR 自动修复状态机](../Tests/ToolulaCoreTests/GitHubRepairTests.swift)与[评论派活](../Tests/ToolulaCoreTests/GitHubTriggerTests.swift)。只读查询另用真实 PR #27 核对。评审写入、权限错误、过期提交、重复评论、CI 失败去重、待审批修复卡片、批准前复核与隔离执行使用替身。PR 跟踪按分钟读取快照并持久化到 SQLite（`github_watches` / `github_repairs`），`toolula serve --execute-schedules` 会同步轮询并在检查失败时广播 SSE 事件及生成待审批任务；仍忽略轮询间已消失的变化，不能保证覆盖同一审查串的每条回复。轮询派活首次跳过旧评论，单次最多检查十页，积压过多会报错并保留游标。
- [工作台体验](../Tests/ToolulaAITests/WorkbenchParityTests.swift)与[编辑器](../Tests/ToolulaAITests/CodeEditorTests.swift)。验证对话历史、Bot 顺序、WebKit 页面隔离、建议条件和行注释。对话恢复限当前进程，浏览器按对话分开页面，登录资料仍共享。
- [手机网页](../Tests/ToolulaAITests/RemotePageTests.swift)、[远程权限](../Tests/ToolulaCoreTests/RemoteWorkspaceTests.swift)和[模拟器](../Tests/ToolulaAITests/SimulatorTests.swift)。手机使用 WebKit 视口和本地 HTTP 测试，SSH 新增项测试参数，Android 测试坐标映射和替身命令。真实网络、设备、延迟和耗电待测。

本轮完成 SSH 远端工作区第二阶段（`ServerAliveCountMax=3`、兼容旧版 Git 的 `listFiles`、`runCommand` 1 MiB 优雅截断、非阻塞 `SSHPortHealth` 回环端口健康探测、切换主机隔离重置、内联新建文件与“命令”执行页，并逐张目检浅/深色 6 张截图）、修复合并后健康检查在无未关闭 PR/无 issue 唤醒时被提前跳过的问题（`hasPendingPostMergeChecks()` + `Scripts/check_autonomy_daemon.py` 无头 `toolula serve --execute-schedules` 端到端通过），并交付默认关闭的手机端差异查看、防冲突文件编辑与显式提交（`RemoteWorkspaceDev.swift`、`RemotePage.swift`、`PhoneShare.swift`）。完整两个 XCTest 套件共 **639** 项，**632** 项通过，**7** 项按配置跳过，**0** 项失败（`ToolulaCoreTests` 417 项 / 7 跳过，`ToolulaAITests` 222 项）。`uv run --with asyncssh python Scripts/check_remote.py` 通过真实 OpenSSH ED25519 回环测试（2/2）。主翻译表检查 **2916** 条，英德译文无缺失。另七种语言的独立词表仍有 2197 条回退英文的条目。

## 分组统计

| 领域 | 已有 | 部分 | 缺口 |
| --- | ---: | ---: | ---: |
| 工作区、终端和界面 | 7 | 3 | 0 |
| 助手、账号和编排 | 8 | 6 | 1 |
| 编辑、Git 和任务平台 | 7 | 6 | 0 |
| 网页、电脑和模拟器 | 3 | 5 | 2 |
| Bots、自动化与插件 | 9 | 3 | 2 |
| 远程、手机和平台 | 3 | 4 | 3 |

## 工作区、终端和界面

| 状态 | 工作流 | 源码对照 | 当前边界和验收重点 |
| --- | --- | --- | --- |
| 已有 | 新分支、独立工作区与启动助手 | [Orkyn](../Sources/ToolulaCore/NewWorkspace.swift) · [Orca](https://github.com/stablyai/orca/blob/d6769dd0a1f69b43753536e2936da3129ea3cd06/src/cli/workspaces/worktree-create-agent-launch.ts) | 检查创建后任务工作目录，保留主工作区未提交修改。 |
| 已有 | 启动脚本与项目设置 | [Orkyn](../Sources/ToolulaAI/NewWorkspaceView.swift) · [Orca](https://github.com/stablyai/orca/blob/d6769dd0a1f69b43753536e2936da3129ea3cd06/src/cli/workspaces/worktree-setup-approval.ts) | 陌生仓库先检查脚本，记录失败时的恢复步骤。 |
| 已有 | 工作区清理 | [Orkyn](../Sources/ToolulaAI/NewWorkspaceView.swift) · [Orca](https://github.com/stablyai/orca/blob/d6769dd0a1f69b43753536e2936da3129ea3cd06/src/cli/workspaces/workspace-cleanup-rules.ts) | 保留有改动、运行中或仍有关联 PR 的目录。 |
| 部分 | 休眠和唤醒 | [Orkyn](../Sources/ToolulaAI/WorkbenchState.swift) · [Orca](https://github.com/stablyai/orca/blob/d6769dd0a1f69b43753536e2936da3129ea3cd06/src/main/runtime/rpc/methods/workspaces/worktree-sleep-method.ts) | 布局持久化已有，需验证恢复终端、网页和任务时不重复执行命令。 |
| 部分 | 多仓库统一状态 | [Orkyn](../Sources/ToolulaAI/WorkspaceGitStatus.swift) · [Orca](https://github.com/stablyai/orca/blob/d6769dd0a1f69b43753536e2936da3129ea3cd06/src/main/runtime/workspaces/source-control/multi-repo-status-aggregator.ts) | 可并列看多个项目，仍需组合工作区与逐仓库提交预览。 |
| 已有 | 多面板、终端分屏 | [Orkyn](../Sources/ToolulaAI/WorkbenchState.swift) · [Orca](https://github.com/stablyai/orca/blob/d6769dd0a1f69b43753536e2936da3129ea3cd06/src/main/runtime/terminal/launch/terminal-splits.ts) | 删除子面板后焦点可用，脏文件保留保护。 |
| 部分 | 终端恢复 | [Orkyn](../Sources/ToolulaAI/TerminalPaneView.swift) · [Orca](https://github.com/stablyai/orca/blob/d6769dd0a1f69b43753536e2936da3129ea3cd06/src/main/daemon/history/restoration/terminal-checkpoint-serializer.ts) | 运行中终端和会话布局有入口，仍需跨重启还原终端历史与滚动位置。 |
| 已有 | 恢复误关的会话 | [Orkyn](../Sources/ToolulaAI/ClosedChats.swift) · [Orca](https://github.com/stablyai/orca/blob/d6769dd0a1f69b43753536e2936da3129ea3cd06/src/renderer/src/components/terminal/tab-lifecycle/reopen-closed-chat-tab.ts) | 本轮新增 ⇧⌘T，按当前工作区恢复，进程内保留最近 30 条关闭记录。 |
| 已有 | 跨窗口拖放标签 | [Orkyn](../Sources/ToolulaAI/WorkspaceTransfer.swift) · [Orca](https://github.com/stablyai/orca/blob/d6769dd0a1f69b43753536e2936da3129ea3cd06/src/renderer/src/components/tab-group/drag/tab-window-drop.ts) | 同一工作区内可跨窗口移动标签，保留标签标识。自测覆盖窗口创建、分屏、分组恢复与回收，尚未用真实鼠标验证拖动中取消。 |
| 已有 | 任务看板 | [Orkyn](../Sources/ToolulaAI/TaskHubView.swift) · [Orca](https://github.com/stablyai/orca/blob/d6769dd0a1f69b43753536e2936da3129ea3cd06/src/renderer/src/components/dashboard/board/AgentKanbanCard.tsx) | 跨项目统一汇总原生会话、Fleet（含未启动任务）、Bot、PR 修复和余额等待，侧栏、底栏与看板共用状态快照。支持任务详情、筛选、批量暂停与恢复、重试、归档、实时监控、前置任务进度、全局时间线与记忆候选提炼。 |

## 助手、账号和编排

| 状态 | 工作流 | 源码对照 | 当前边界和验收重点 |
| --- | --- | --- | --- |
| 部分 | 助手接入范围 | [Orkyn](../Sources/ToolulaCore/AgentSession.swift) · [Orca](https://github.com/stablyai/orca/blob/d6769dd0a1f69b43753536e2936da3129ea3cd06/src/cli/agents/installed-agents.ts) | 已有多个原生 CLI 适配器，逐个核实登录、权限、流式输出、续聊。 |
| 缺口 | Muse 专用适配 | [Orkyn](../Sources/ToolulaCore/AgentCatalog.swift) · [Orca](https://github.com/stablyai/orca/blob/d6769dd0a1f69b43753536e2936da3129ea3cd06/src/main/muse/hook-service.ts) | 需验证实际可用的上游 CLI 和事件协议，普通终端启动不计入。 |
| 已有 | 任务后台运行与接力 | [Orkyn](../Sources/ToolulaCore/AgentHandoff.swift) · [Orca](https://github.com/stablyai/orca/blob/d6769dd0a1f69b43753536e2936da3129ea3cd06/src/shared/native-chat/transcript/agent-session-handoff-state.ts) | 连续交接保留目标、指示和最近进度。主管任务支持[按版本交接](../Sources/ToolulaCore/FleetHandoff.swift)，首次发送时切换负责人并保留预算与验收。已接入[自动进度](../Sources/ToolulaCore/AgentProgress.swift)、[项目记忆](../Sources/ToolulaCore/ProjectMemory.swift)和按计划开启的[故障接管](../Sources/ToolulaCore/FleetRecovery.swift)。真实多账号接力仍待实测。 |
| 已有 | 排队与插话 | [Orkyn](../Sources/ToolulaCore/AgentQueue.swift) · [Orca](https://github.com/stablyai/orca/blob/d6769dd0a1f69b43753536e2936da3129ea3cd06/src/main/acp/turns/acp-steer-mode.ts) | 支持的运行器允许插话，失败后排队消息待确认。 |
| 已有 | 对话分支 | [Orkyn](../Sources/ToolulaAI/AgentController.swift) · [Orca](https://github.com/stablyai/orca/blob/d6769dd0a1f69b43753536e2936da3129ea3cd06/src/shared/agent-session/lifecycle/records/agent-session-fork.ts) | 保留原会话，检查分支点之前的内容。 |
| 部分 | 工作区回退 | [Orkyn](../Sources/ToolulaCore/ClaudeBranches.swift) · [Orca](https://github.com/stablyai/orca/blob/d6769dd0a1f69b43753536e2936da3129ea3cd06/src/main/native-chat/checkpoints/rewind-checkpoint-restore-transaction.ts) | 有回退预览，需逐运行器核实文件还原、冲突及撤销。 |
| 部分 | 会话搜索 | [Orkyn](../Sources/ToolulaAI/WorkbenchState.swift) · [Orca](https://github.com/stablyai/orca/blob/d6769dd0a1f69b43753536e2936da3129ea3cd06/src/main/ai-vault-search/query/session-search-query-planner.ts) | 支持消息检索，需验证大量会话中的语义查询与来源过滤。 |
| 部分 | 下一步建议 | [Orkyn](../Sources/ToolulaAI/AgentFollowUp.swift) · [Orca](https://github.com/stablyai/orca/blob/d6769dd0a1f69b43753536e2936da3129ea3cd06/src/shared/native-chat/prompt-suggestions/prompt-suggestion-eligibility.ts) | 本轮增加本地规则，冲突、工具失败或 Git 改动可生成草稿。尚无原生预测接入。 |
| 部分 | Claude 内部子任务轨迹 | [Orkyn](../Sources/ToolulaCore/AgentEvents.swift) · [Orca](https://github.com/stablyai/orca/blob/d6769dd0a1f69b43753536e2936da3129ea3cd06/src/main/claude/subagents/claude-subagent-linkage.ts) | [详情面板](../Sources/ToolulaAI/TaskInspector.swift) 可展开最近 120 次工具调用，失败标记向上传递，区分后台启动和任务完成。仅展示 CLI 传回的用量与结果，旧记录不补推父子关系。 |
| 已有 | 账号配额切换 | [Orkyn](../Sources/ToolulaCore/CodexSwitching.swift) · [Orca](https://github.com/stablyai/orca/blob/d6769dd0a1f69b43753536e2936da3129ea3cd06/src/main/runtime/agent-session/usage-limits/automatic-switch.ts) | 覆盖范围随提供商不同，实账号耗尽和恢复仍需抽测。 |
| 已有 | 用量历史 | [Orkyn](../Sources/ToolulaCore/UsageHistory.swift) · [Orca](https://github.com/stablyai/orca/blob/d6769dd0a1f69b43753536e2936da3129ea3cd06/src/main/rate-limits/service/usage-reading-history.ts) | 逐账号比较重启后的历史和时间范围。 |
| 已有 | CLI 更新 | [Orkyn](../Sources/ToolulaCore/AgentUpdater.swift) · [Orca](https://github.com/stablyai/orca/blob/d6769dd0a1f69b43753536e2936da3129ea3cd06/src/main/agent-cli-update/agent-cli-update-service.ts) | 检查不同安装来源的版本探测和失败提示。 |
| 已有 | 任务拆分与派发 | [Orkyn](../Sources/ToolulaCore/FleetPlan.swift) · [Orca](https://github.com/stablyai/orca/blob/d6769dd0a1f69b43753536e2936da3129ea3cd06/src/main/runtime/orchestration/db/dispatch-context/dispatch-brief.ts) | 检查依赖、工作目录、取消传播和最终汇总。 |
| 已有 | 工作线程状态与结果 | [Orkyn](../Sources/ToolulaCore/OrchestrationTools.swift) · [Orca](https://github.com/stablyai/orca/blob/d6769dd0a1f69b43753536e2936da3129ea3cd06/src/shared/orchestration/dock/worker-dock.ts) | 可等待、转发与查看结果。验证并发任务之间的隔离。 |
| 部分 | 多方案择优 | [Orkyn](../Sources/ToolulaCore/FleetVerifier.swift) · [Orca](https://github.com/stablyai/orca/blob/d6769dd0a1f69b43753536e2936da3129ea3cd06/src/main/runtime/orchestration/db/tasks/task-store.ts) | 有验收与预算机制，需同输入、多工作区、统一验收与人工选用。 |

## 编辑、Git 和任务平台

| 状态 | 工作流 | 源码对照 | 当前边界和验收重点 |
| --- | --- | --- | --- |
| 已有 | 文件名与正文搜索 | [Orkyn](../Sources/ToolulaAI/ProjectFileSearch.swift) · [Orca](https://github.com/stablyai/orca/blob/d6769dd0a1f69b43753536e2936da3129ea3cd06/src/main/runtime/files/search/file-search.ts) | 搜索后可打开命中行，检查大仓库取消与结果上限。 |
| 部分 | 代码编辑和导航 | [Orkyn](../Sources/ToolulaAI/CodeEditor.swift) · [Orca](https://github.com/stablyai/orca/blob/d6769dd0a1f69b43753536e2936da3129ea3cd06/src/renderer/src/components/editor/monaco/attach-vim.ts) | 本轮增加 ⌘/ 切换行注释。定义跳转依赖规则，未覆盖完整语言服务和 Vim 模式。 |
| 已有 | PDF 预览 | [Orkyn](../Sources/ToolulaAI/WorkspacePreview.swift) · [Orca](https://github.com/stablyai/orca/blob/d6769dd0a1f69b43753536e2936da3129ea3cd06/src/renderer/src/components/editor/pdf/PdfViewer.tsx) | 确认多页、缩放和文件更新后重载。 |
| 已有 | 提交与分支操作 | [Orkyn](../Sources/ToolulaCore/GitWorkbench.swift) · [Orca](https://github.com/stablyai/orca/blob/d6769dd0a1f69b43753536e2936da3129ea3cd06/src/shared/git/commands/git-commit-action.ts) | 操作前复核工作区快照，检查外部变更保护。 |
| 已有 | PR 评审结论 | [Orkyn](../Sources/ToolulaAI/GitHubReader.swift) · [Orca](https://github.com/stablyai/orca/blob/d6769dd0a1f69b43753536e2936da3129ea3cd06/src/shared/github/pull-requests/pr-review-submission.ts) | 本轮增加批准和要求修改，确认账号与提交。已测模拟写入，未向真实 PR 发评审。 |
| 已有 | 查看检查与失败步骤 | [Orkyn](../Sources/ToolulaCore/GitHubClient.swift) · [Orca](https://github.com/stablyai/orca/blob/d6769dd0a1f69b43753536e2936da3129ea3cd06/src/main/github/client/check/get-pr-checks.ts) | 检查失败步骤可带入修复草稿。 |
| 已有 | 通过检查后自动合并 | [Orkyn](../Sources/ToolulaCore/GitHubClient.swift) · [Orca](https://github.com/stablyai/orca/blob/d6769dd0a1f69b43753536e2936da3129ea3cd06/src/main/github/client/merge/pr-auto-merge.ts) | 受仓库设置约束，复核目标、合并方式与取消。 |
| 已有 | 隔离修复 | [Orkyn](../Sources/ToolulaAI/GitHubReader.swift) · [Orca](https://github.com/stablyai/orca/blob/d6769dd0a1f69b43753536e2936da3129ea3cd06/src/shared/source-control/checks/pr-checks-fix-prompt.ts) | 版本吻合后可创建隔离任务，需批准。 |
| 部分 | 按 PR 事件唤醒任务 | [Orkyn](../Sources/ToolulaCore/GitHubRepairs.swift) · [Orca](https://github.com/stablyai/orca/blob/d6769dd0a1f69b43753536e2936da3129ea3cd06/src/cli/automations/automation-watch-pr.ts) | 跟踪游标和待审批修复任务已持久化到 SQLite（schema v32），支持 `toolula serve --execute-schedules` 轮询；开启自动修复后按 `(repo, PR, SHA)` 去重生成待处理卡片，批准后才创建隔离工作区，换提交/关闭/合并/撤回自动停止。无界面轮询与重启去重已用真实 PR 验证，真实 GitHub 写入仍待验收。 |
| 部分 | GitHub Issue 正文编辑 | [Orkyn](../Sources/ToolulaCore/GitHubClient.swift) · [Orca](https://github.com/stablyai/orca/blob/d6769dd0a1f69b43753536e2936da3129ea3cd06/src/main/github/issues/issue-update.ts) | 可评论，仍需正文局部更新、并发修改合并与冲突预览。 |
| 部分 | Linear 读写 | [Orkyn](../Sources/ToolulaCore/LinearClient.swift) · [Orca](https://github.com/stablyai/orca/blob/d6769dd0a1f69b43753536e2936da3129ea3cd06/src/main/runtime/integrations/linear/linear-save-update.ts) | 已有任务读取与评论触发，需补字段写回、权限错误和并发编辑。 |
| 部分 | GitLab 任务 | [Orkyn](../Sources/ToolulaCore/TaskSources.swift) · [Orca](https://github.com/stablyai/orca/blob/d6769dd0a1f69b43753536e2936da3129ea3cd06/src/main/gitlab/issues/issue-update.ts) | 已有读取与草稿，补写回、状态冲突与评论。 |
| 部分 | Jira 任务 | [Orkyn](../Sources/ToolulaCore/TaskSources.swift) · [Orca](https://github.com/stablyai/orca/blob/d6769dd0a1f69b43753536e2936da3129ea3cd06/src/renderer/src/components/task-page/jira/creation/IssueDialog.tsx) | 已有读取与草稿，补项目模板、创建和写回。 |

## 网页、电脑和模拟器

| 状态 | 工作流 | 源码对照 | 当前边界和验收重点 |
| --- | --- | --- | --- |
| 已有 | 浏览器资料隔离 | [Orkyn](../Sources/ToolulaAI/EmbeddedBrowserView.swift) · [Orca](https://github.com/stablyai/orca/blob/d6769dd0a1f69b43753536e2936da3129ea3cd06/src/main/runtime/browser/commands/browser-profiles.ts) | 内嵌网页按资料区分登录。与助手工具浏览器分开验收。 |
| 部分 | 并行对话浏览器 | [Orkyn](../Sources/ToolulaAI/Browser.swift) · [Orca](https://github.com/stablyai/orca/blob/d6769dd0a1f69b43753536e2936da3129ea3cd06/src/main/runtime/browser/tabs/browser-tab-listing.ts) | 本轮按对话分开 WebKit 文档、历史和元素编号。登录共享，仍缺对话内多标签管理。 |
| 部分 | 页面结构快照 | [Orkyn](../Sources/ToolulaAI/Browser.swift) · [Orca](https://github.com/stablyai/orca/blob/d6769dd0a1f69b43753536e2936da3129ea3cd06/src/main/browser/cdp/snapshots/snapshot-engine.ts) | 已有页面文字和控件编号，需补跨框架定位和变化后的元素重识别。 |
| 已有 | 网络与控制台 | [Orkyn](../Sources/ToolulaAI/BrowserLog.swift) · [Orca](https://github.com/stablyai/orca/blob/d6769dd0a1f69b43753536e2936da3129ea3cd06/src/main/runtime/browser/network/browser-network.ts) | 检查请求、错误与敏感字段处理。 |
| 已有 | 元素批注 | [Orkyn](../Sources/ToolulaAI/DesignInspector.swift) · [Orca](https://github.com/stablyai/orca/blob/d6769dd0a1f69b43753536e2936da3129ea3cd06/src/main/runtime/browser/tabs/browser-tab-annotations.ts) | 从选中元素生成可编辑草稿。 |
| 部分 | 桌面操作 | [Orkyn](../Sources/ToolulaAI/ComputerActions.swift) · [Orca](https://github.com/stablyai/orca/blob/d6769dd0a1f69b43753536e2936da3129ea3cd06/src/main/computer/desktop-script/actions/desktop-script-action.ts) | 可执行授权操作，仍需验证跨应用动作中断与恢复。 |
| 部分 | 设备管理 | [Orkyn](../Sources/ToolulaAI/SimulatorPanel.swift) · [Orca](https://github.com/stablyai/orca/blob/d6769dd0a1f69b43753536e2936da3129ea3cd06/src/cli/emulator/emulator-device-actions.ts) | iOS 和 Android 支持启动、预览与安装，需真实设备验证。 |
| 部分 | 触控操作 | [Orkyn](../Sources/ToolulaAI/SimulatorTools.swift) · [Orca](https://github.com/stablyai/orca/blob/d6769dd0a1f69b43753536e2936da3129ea3cd06/src/main/emulator/android/scrcpy-input-queue.ts) | 本轮增加 Android 点按、滑动和三个系统键。截图刷新不等于实时视频流，iOS 未支持触控。 |
| 缺口 | 按控件名称操作模拟器 | [Orkyn](../Sources/ToolulaAI/SimulatorTools.swift) · [Orca](https://github.com/stablyai/orca/blob/d6769dd0a1f69b43753536e2936da3129ea3cd06/src/cli/emulator/emulator-label-commands.ts) | 需无障碍树、定位冲突提示、操作后复验和设备身份检查。 |
| 缺口 | 模拟器专用文字输入 | [Orkyn](../Sources/ToolulaAI/SimulatorPanel.swift) · [Orca](https://github.com/stablyai/orca/blob/d6769dd0a1f69b43753536e2936da3129ea3cd06/src/cli/emulator/emulator-type-command.ts) | 需多语言输入、敏感字段保护和撤销。 |

## Bots、自动化与插件

| 状态 | 工作流 | 源码对照 | 当前边界和验收重点 |
| --- | --- | --- | --- |
| 已有 | Bot 置顶 | [Orkyn](../Sources/ToolulaAI/BotOrganization.swift) · [Orca](https://github.com/stablyai/orca/blob/d6769dd0a1f69b43753536e2936da3129ea3cd06/src/renderer/src/components/bots/sidebar/ordering/bot-pins.ts) | 本轮新增。最近置顶优先，取消后还原默认顺序。 |
| 已有 | Bot 分组与查找 | [Orkyn](../Sources/ToolulaAI/BotsBoardView.swift) · [Orca](https://github.com/stablyai/orca/blob/d6769dd0a1f69b43753536e2936da3129ea3cd06/src/renderer/src/components/bots/folders/BotFolderRow.tsx) | 本轮增加本机分组、搜索和未分组筛选，分组不改变权限。 |
| 已有 | 每个 Bot 的待处理数 | [Orkyn](../Sources/ToolulaAI/BotCards.swift) · [Orca](https://github.com/stablyai/orca/blob/d6769dd0a1f69b43753536e2936da3129ea3cd06/src/shared/bots/needs-you/bot-ask-row.ts) | 本轮将布尔提示改为数量，按请求所属 Bot 统计。 |
| 已有 | 持久化记忆 | [Orkyn](../Sources/ToolulaCore/BotMemory.swift) · [Orca](https://github.com/stablyai/orca/blob/d6769dd0a1f69b43753536e2936da3129ea3cd06/src/main/runtime/rpc/methods/bots-memory.ts) | 核对不同 Bot 的记忆边界、重启和编辑。 |
| 已有 | GitHub 派活 | [Orkyn](../Sources/ToolulaCore/GitHubPolling.swift) · [Orca](https://github.com/stablyai/orca/blob/d6769dd0a1f69b43753536e2936da3129ea3cd06/src/main/runtime/rpc/methods/bots-github.ts) | 本轮增加已登录 gh 的应用内轮询，原有签名 Webhook 保留。先过滤账号，再由用户审批。 |
| 已有 | 飞书接入 | [Orkyn](../Sources/ToolulaCore/Feishu.swift) · [Orca](https://github.com/stablyai/orca/blob/d6769dd0a1f69b43753536e2936da3129ea3cd06/src/main/runtime/rpc/methods/bots-lark.ts) | 需要真实企业应用验证回调、权限撤回和断线恢复。 |
| 已有 | Slack 接入 | [Orkyn](../Sources/ToolulaCore/ChatGateway.swift) · [Orca](https://github.com/stablyai/orca/blob/d6769dd0a1f69b43753536e2936da3129ea3cd06/src/main/runtime/rpc/methods/bots-slack.ts) | 需要真实工作区验证线程回复、去重与授权。 |
| 缺口 | Telegram 连接器 | [Orkyn](../Sources/ToolulaCore/ChatGateway.swift) · [Orca](https://github.com/stablyai/orca/blob/d6769dd0a1f69b43753536e2936da3129ea3cd06/src/main/runtime/rpc/methods/bots-telegram.ts) | 需要独立的连接、允许名单、消息去重和停止接收。 |
| 已有 | 定时任务 | [Orkyn](../Sources/ToolulaAI/Automation.swift) · [Orca](https://github.com/stablyai/orca/blob/d6769dd0a1f69b43753536e2936da3129ea3cd06/src/shared/automations/scheduling/automation-schedules.ts) | 验证时区、睡眠补跑、重复触发。 |
| 部分 | 事件等待和恢复 | [Orkyn](../Sources/ToolulaAI/BotOrchestrator.swift) · [Orca](https://github.com/stablyai/orca/blob/d6769dd0a1f69b43753536e2936da3129ea3cd06/src/main/bots/automations/bot-waits.ts) | 现有触发器可创建任务，需持久化任意等待条件、超时与取消。 |
| 部分 | 插件目录 | [Orkyn](../Sources/ToolulaCore/PluginMarketplace.swift) · [Orca](https://github.com/stablyai/orca/blob/d6769dd0a1f69b43753536e2936da3129ea3cd06/src/shared/plugins/catalog/plugin-catalog.ts) | 已有本地主题市场，需版本化在线目录、兼容性与离线回退。 |
| 部分 | 插件安装和更新 | [Orkyn](../Sources/ToolulaCore/Plugins.swift) · [Orca](https://github.com/stablyai/orca/blob/d6769dd0a1f69b43753536e2936da3129ea3cd06/src/main/plugins/catalog/plugin-update-approval.ts) | 可安装受信任的工作进程，需权限变更提示和失败回滚。 |
| 缺口 | 插件主动刷新面板 | [Orkyn](../Sources/ToolulaCore/Plugins.swift) · [Orca](https://github.com/stablyai/orca/blob/d6769dd0a1f69b43753536e2936da3129ea3cd06/src/main/ipc/plugins/plugin-panel-push-ipc.ts) | 需面板隔离、事件撤订和崩溃重启。 |
| 已有 | MCP 工具接入 | [Orkyn](../Sources/ToolulaAI/MCP.swift) · [Orca](https://github.com/stablyai/orca/blob/d6769dd0a1f69b43753536e2936da3129ea3cd06/src/main/mcp-servers/mcp-host-list.ts) | 检查不同连接类型、权限和服务重启。 |

## 远程、手机和平台

| 状态 | 工作流 | 源码对照 | 当前边界和验收重点 |
| --- | --- | --- | --- |
| 部分 | SSH 端口转发 | [Orkyn](../Sources/ToolulaCore/SSHRemoteClient.swift) · [Orca](https://github.com/stablyai/orca/blob/d6769dd0a1f69b43753536e2936da3129ea3cd06/src/main/ssh/port-forwarding/ssh-port-forward.ts) | 已支持逗号分隔的多端口 IPv4 回环映射、重复/越界校验、`ServerAliveCountMax=3` 及非阻塞本机端口健康探测（监听中/未监听），仍缺隧道自动重连托管。 |
| 部分 | 远端工作区服务 | [Orkyn](../Sources/ToolulaCore/SSHRemoteClient.swift) · [Orca](https://github.com/stablyai/orca/blob/d6769dd0a1f69b43753536e2936da3129ea3cd06/src/main/managed-server/lifecycle/orcad-managed-start-listener.ts) | 已打通基于系统 SSH 的远端文件树、新建文件、UTF-8 读写（SHA-256 防冲突原子保存、符号链接越界拦截）、Git 状态/差异/暂存/提交、显式命令执行页（1 MiB 优雅截断、超时与历史）及终端入口，断线保留草稿。已在真实 Linux 上验证短时后台命令和取回结果。常驻队列支持按目录串行运行、断线继续和显式启用 systemd 用户服务。登录自启仍待实测。 |
| 缺口 | 临时虚拟机 | [Orkyn](../Sources/ToolulaCore/RemoteWorkspace.swift) · [Orca](https://github.com/stablyai/orca/blob/d6769dd0a1f69b43753536e2936da3129ea3cd06/src/main/ipc/ephemeral-vm/ephemeral-vm.ts) | 需提供商凭证授权、预算、过期回收和残留资源检查。 |
| 部分 | 手机审批与继续任务 | [Orkyn](../Sources/ToolulaCore/RemotePage.swift) · [Orca](https://github.com/stablyai/orca/blob/d6769dd0a1f69b43753536e2936da3129ea3cd06/mobile/src/bots/items/MobileBotWorkerApprovalAnswers.tsx) | 本轮支持共享对话排队和停止指定轮次，多 Bot 审批和完整结构化回答仍有差距。 |
| 已有 | 手机终端输入 | [Orkyn](../Sources/ToolulaCore/RemoteWorkspace.swift) · [Orca](https://github.com/stablyai/orca/blob/d6769dd0a1f69b43753536e2936da3129ea3cd06/mobile/src/terminal/input-delivery/mobile-terminal-input-owner.ts) | 限定共享终端，可写授权与重试去重，仍需真机弱网测试。 |
| 已有 | 手机修改文件 | [Orkyn](../Sources/ToolulaCore/RemoteWorkspaceDev.swift) · [Orca](https://github.com/stablyai/orca/blob/d6769dd0a1f69b43753536e2936da3129ea3cd06/mobile/src/files/preview/mobile-worktree-file-save.ts) | 独立 `allowFiles` 开关（默认关闭）；`openat` + `O_NOFOLLOW` 防越界，拦截 `.git`/`.env`/密钥与受保护目录，强制 SHA-256 防冲突原子保存并在冲突时保留草稿。已通过 375pt WebKit 与 OpenSSH 回环测试；真机弱网待测。 |
| 已有 | 手机提交代码 | [Orkyn](../Sources/ToolulaCore/RemoteWorkspaceDev.swift) · [Orca](https://github.com/stablyai/orca/blob/d6769dd0a1f69b43753536e2936da3129ea3cd06/mobile/src/source-control/git/send-mobile-git-commit.ts) | 独立 `allowGit` 开关（默认关闭）；支持只读差异、按文件暂存/取消暂存及确认后提交（禁用 hooks、不支持从手机直接推送）。已通过 375pt WebKit 与 OpenSSH 回环测试；真机弱网待测。 |
| 部分 | 手机新建工作区 | [Orkyn](../Sources/ToolulaCore/RemotePage.swift) · [Orca](https://github.com/stablyai/orca/blob/d6769dd0a1f69b43753536e2936da3129ea3cd06/mobile/src/new-workspace/creation/worktree-create-capability.ts) | 可由授权设备基于当前提交创建隔离工作区并查看状态，执行须经 Mac 批准。尚无跨项目工作区列表。 |
| 缺口 | 原生手机推送 | [Orkyn](../Sources/ToolulaAI/PhoneShare.swift) · [Orca](https://github.com/stablyai/orca/blob/d6769dd0a1f69b43753536e2936da3129ea3cd06/mobile/src/notifications/push-registration/push-token.ts) | 网页配对已可用，需原生客户端注册、撤销、离线投递。 |
| 缺口 | Windows 和 WSL | [Orkyn](../Package.swift) · [Orca](https://github.com/stablyai/orca/blob/d6769dd0a1f69b43753536e2936da3129ea3cd06/src/renderer/src/store/slices/wsl/wsl-hosts.ts) | 需抽离 AppKit、进程、路径和密钥接口，再建立 Windows 构建及 WSL 验收。 |
