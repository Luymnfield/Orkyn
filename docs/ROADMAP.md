# Orkyn 开发路线 · Phase 6–14

[Orca 工作流对照与后续验收](ORCA_AUDIT.md)记录了 2026-12-26 的源码快照和当前差距。

按顺序推进。每个阶段写清用户能做什么、如何验证、还有什么限制。已有的探索性功能保留，阶段完成以用户能走通完整流程为准。

## Phase 6 · 独立 Agent Runtime（本地验收通过）

**验收场景**　在工作区提交任务，完全退出 Orkyn，任务仍有新进度。重新打开后能看到同一会话、最新进度和最终结果。整个过程只提交一次，用户可以取消。

| 范围 | 目前做到哪一步 |
| --- | --- |
| 进程与队列 | 原生 Chat 任务由独立进程执行。两个工作区可并行，同一工作区的原生任务排队。已授权的 CLI Bot 与原生任务按目录互斥。任一方结束后会唤醒另一队列。登录启动可选。 |
| 恢复与重试 | 持久化会话、进度及队列。发现执行进程消失时标记中断，避免重复修改。用户检查后可重新提交，Bot 可按原输入重试。 |
| 原生会话 | Claude Code、Codex App Server 和 Gemini CLI ACP 可续接同一会话。切换到 Terminal 时保留会话 ID，防止别的客户端同时向该会话提交任务。交互终端随应用退出。 |
| 待处理 | 三种原生会话支持执行前确认、运行中工具审批和撤回。Codex 额外权限仅授权本轮，Gemini 只选单次允许。支持从界面或本地 CLI 处理，退出界面后后台请求仍有效。 |
| 验收边界 | 三种真实 CLI 使用本地模拟模型验证，未消耗云端额度。Chat 与交互终端往返采用脚本化 CLI。供应商账号登录、在线模型响应和特定组织策略需在实际部署环境验证。 |

复现步骤见 [README](../README.md#coding-sessions-in-orkyn)。工具审批与终端显示规则见 [原生会话](../README.md#coding-sessions-in-orkyn)。验收使用隔离目录和本地模型模拟服务，不需要云端账号。

跨阶段目标是 GitHub Issue 触发任务、修复、测试、创建 PR、通知和恢复现场。当前外部触发仍需本地确认。后续分别接入协作、GitHub 和连接器权限。

## Phase 7 · 自主多 Agent 协作（本地验收通过）

| 阶段 | 进度与验收 |
| --- | --- |
| 7.1 主管规划 | 已接入 Orkyn 本地和云端对话模型。输入目标后生成 1 至 6 项分工，支持编辑角色、任务、验收标准和前置任务。检查重复、缺失和循环依赖。草稿按工作区保存，确认前不创建分支。 |
| 7.2 隔离执行 | 已接入 Phase 6 后台队列。用户选定一个 CLI 并确认后，按就绪任务创建独立 Git 工作区与原生会话。与其他原生会话共享并发上限，默认 6 项，可设为 1 至 12 项。支持取消、查看 Diff 和手动合并。 |
| 7.3 任务依赖与通信 | 前置任务经用户采纳后可自动推进，分支缺少已采纳提交时暂停。按任务编号投递消息，后续任务接收合并提交和结果摘要。支持关闭自动推进、派发失败后显式重试。旧计划默认手动。 |
| 7.4 测试与整合 | 已接入 Git 合并预演、临时目录集成测试、独立审查与验收报告。测试、模型审查和每项最多一次的修复均需在派发前开启。自动测试在后台执行，模型审查需要 Orkyn 运行，合并由用户确认。 |
| 7.5 预算 | 已支持主管建议、可选 Token 和美元上限、按 Agent 统计、超限暂停、调整后恢复与验收报告。主管建议须手动采纳。 |
| 7.6 [任务交接](AGENT_HANDOFF.md) | [交接记录](../Sources/ToolulaCore/FleetHandoff.swift) 按任务保留已完成项、验证、阻塞和下一步。分配台显示最新记录，验收报告保留历史。用 `fleet context --json` 读当前任务、前置链和定向消息，用 `fleet checkpoint` 按版本更新。手动更换助手在首次发送时切换负责人，沿用工作区、预算与验收标准。自报进度不会触发合并。 |
| 7.7 连续工作记录 | [自动进度](../Sources/ToolulaCore/AgentProgress.swift) 随原生编程事件更新，区分已回复、失败、中断和取消。分配台和验收报告显示进度，显式交接记录单独保留。[项目记忆](../Sources/ToolulaCore/ProjectMemory.swift) 由用户维护，跨同项目工作区共享，支持版本冲突检查和清空历史。 |
| 7.8 故障接管 | [备用助手](../Sources/ToolulaCore/FleetRecovery.swift) 按计划启用，支持多级备用顺序（如 Codex → Claude → Gemini，最多 4 个，兼容单备用），每个备用助手最多自动接手一次。遇到未安装的备用项可自动顺延，沿用原分支、预算、审批和验收条件。取消、工具审批、结果未知或仍有排队输入时交给用户处理。运行中的进程不会被强制抢占。 |
| 7.9 统一任务看板与时间线 | [任务看板](../Sources/ToolulaAI/TaskHubView.swift) 跨项目汇总原生会话、Fleet 任务（含尚未启动的前置任务）、Bot 运行、PR 修复和待审批/余额等待，一眼看清谁在做、卡在哪里和下一步操作。支持状态筛选、类型与项目筛选、全局[时间线](../Sources/ToolulaCore/TaskTimeline.swift)（接管、中断、交接、验收、合并和记忆变更）及从已合并验收成果提取待确认的[项目记忆候选](../Sources/ToolulaCore/ProjectMemoryCandidates.swift)。 |

本地验收用 [联调脚本](../scripts/check_fleet_plan.py) 模拟主管模型的流式响应和 Codex 执行。实际使用 Git、SQLite、应用和后台执行器。规划时只向模型发送目标和规划提示。独立审查开启后，审查请求还包括差异和测试日志。加上 `--failover` 可检查执行器异常退出后由备用助手继续完成未提交文件、复测和合并。真实模型的规划质量与账号策略需单独验证。

预算覆盖本次计划、执行、修复和模型审查。缺失 Token 时按可见文本估算，缺失费用时按用户输入的每百万 Token 单价估算。保存新单价会重新计算整份计划的估算费用。达到上限后，新的派发、队列执行与模型审查暂停。已启动的请求仍可产生费用，另开的终端和手动分工不纳入此预算。

**最终目标**

一句话提交“开发一个图片管理系统，做好界面、数据库、测试和性能优化”。主管分析需求、提出任务依赖和预算，按需创建 Worker 与独立 Worktree。各 Agent 共享必要上下文并互发消息。主管汇总测试和审查结果，检查冲突并整合可合并的分支。

**验收**　用户无需预先分工，能查看计划、每项任务的进度、Token 和费用、集成后的改动与测试证据。遇到冲突、超预算或需要决定的操作时暂停相应任务，提交用户验收。

## Phase 8 · 完整开发工作台

### 8.1 原生代码编辑器（本地验收通过）

从文件树或搜索结果打开文件，支持行号、基础语法高亮、查找替换、撤销和保存。切换标签保留选区和草稿。保存前检查磁盘版本，遇到外部修改时保留草稿，允许复制后重载。选中代码可将相对路径、行号和内容加入 Claude、Codex 或 Gemini 的新对话草稿，由用户确认发送。

当前支持编辑不超过 1 MiB 的现有 UTF-8 文件，高亮上限为 256 KiB。混合换行、Git 元数据和超过编辑上限的文件仅供预览，预览上限为 8 MiB。未保存的草稿只保留在内存中，崩溃后无法恢复。

运行 `swift test --filter 'WorktreeFilesTests|CodeEditorTests|ProjectFileSearchTests'` 验证读写、搜索定位、标签切换与快捷键。构建 `./build_app.sh --selftest` 后运行 [编辑器检查脚本](../scripts/check_code_editor.py)，生成深浅色界面与选区草稿截图，并检查示例文件没有改动、没有提交 Agent 请求。

### 8.2 终端仿真（本地验收通过）

工作台和 Agent 终端接入 SwiftTerm，支持 ANSI 色彩、光标移动、进度条重绘、中文输入、滚动历史、备用屏幕和窗口缩放。已通过实际 PTY、Ctrl+C、系统 Vim 输入与退出测试。切换标签保留终端。退出应用会结束交互终端，后台 Chat 任务独立运行。运行 [终端界面检查](../scripts/check_terminal.py) 查看示例。

### Claude 多账号（从 Phase 9 提前交付）

在“设置 → 账号中心 → Claude”添加多组 API Key，按需开启自动切换。原生会话、Fleet 与后台 Claude Bot 在执行前明确收到余额不足时可尝试下一账号。官方 Anthropic 云端对话可单独开启，仅使用 API Key。交互终端在启动时选择账号。限流和鉴权失败时不重发。已经产生输出或执行过工具后余额耗尽，保留进度，用下一账号 `--resume` 同一会话接着做，不从头重来。开启账号管理和自动切换后，全部账号余额不足时，原生会话、Fleet 与后台 Claude Bot 会释放执行名额并保留原任务。Orkyn 或后台调度器运行时，每个被拒账号在 15 分钟后可用原任务重试。添加或恢复账号可提前继续。普通云端对话耗尽后需手动重发。

[本地联调](../scripts/check_claude_accounts.py) 使用已安装的 Claude Code、临时凭据和本地模拟服务，验证余额不足、备用账号接手、下一轮续接，以及所有账号耗尽后重启并恢复原任务。真实账号计费、钥匙串授权和组织策略需在实际使用时验证。[配置说明](../README.md#claude-accounts-and-credit-fallback)

### 8.3 Git 与代码审查

工作台的“更改”面板支持新建与切换本地分支、按文件暂存和取消暂存、提交、确认后推送同名远端分支。冲突文件可编辑、保存并标记为已解决。逐行批注带上文件路径、版本、代码和真实行号，可加入 Claude Code、Codex 或 Gemini 草稿。发送前再次核对差异。

[Git 回归测试](../Tests/ToolulaCoreTests/GitWorkbenchTests.swift) 使用临时仓库和本地裸仓库。[界面检查](../scripts/check_git_workbench.py) 用独立配置生成浅色与深色截图，并检查仓库状态保持不变。

### 8.4 GitHub 与任务联动（本地验收）

从“＋”或“更改”打开 GitHub 标签页。选择 GitHub.com 仓库后可查看 PR、文件差异、逐行审查意见、Issues 和 Actions 失败步骤。选中记录的活动检查每 45 秒更新。支持同仓库草稿 PR、PR 审查评论及 Issue 评论，发布前复核账号与目标。可对他人已开放审查的 PR 批准或要求修改。开启跟踪后，Orkyn 在运行期间每分钟读取一次 PR 状态，合并或关闭后停止。

“审查草稿”整理 GitHub 上的资料供用户检查。“隔离修复”从本机已有提交创建独立工作区，任务经审批后进入后台队列。开启 PR 跟踪中的“CI 失败时生成修复任务”后，应用与 `toolula serve --execute-schedules` 会共享 SQLite 游标并按 `(repo, PR, SHA)` 去重，先在“待处理”生成一张修复卡片（批准前不创建工作区）；批准后复核 PR 状态、提交和本地检出，再创建隔离工作区修复并复测，结果在 PR 阅读器中展示。换提交、关闭、合并或关掉开关会自动停止待处理卡片。受管理的 Claude 任务沿用余额等待与恢复机制。PR 和 CI 修复要求版本一致，避免自动检出陌生分支。修复结果由用户验收后再提交或发布。

[核心测试](../Tests/ToolulaCoreTests/GitHubTests.swift)、[自动修复测试](../Tests/ToolulaCoreTests/GitHubRepairTests.swift) 和 [界面检查](../scripts/check_github.py) 使用临时 Git 仓库和本机模拟的 gh 响应。测试覆盖账号、版本和目标变更、发布请求内容、CI 失败去重、待审批卡片、撤回/换提交/关闭/合并停止、本地检出不一致保护、并发审批防护、修复任务审批与余额恢复。未向真实仓库写入数据。[使用说明](../README.md#github-in-the-workspace)

岗位（Position）自治链路现已接入 L2 低风险自动合并策略、事件唤醒、全局急停开关（`toolula autonomy pause|resume` 与 `GET/POST /v1/autonomy`）、`toolula serve --execute-schedules` 后台调度，以及合并后 24 小时 CI 健康检查与自动开 Revert PR（[风险与唤醒测试](../Tests/ToolulaCoreTests/PositionAutonomyTests.swift)、[急停测试](../Tests/ToolulaCoreTests/AutonomyControlTests.swift)、[回滚 PR 测试](../Tests/ToolulaCoreTests/PositionRevertTests.swift)、[无头守护进程端到端验证](../Scripts/check_autonomy_daemon.py)）。真实 GitHub 写入与退出应用后的长期驻留运行仍待实测。

### 8.5 任务导航与待处理中心（本地验收）

按 ⇧⌘K 搜索任务，也可以在 ⌘K 命令面板输入关键词。支持按项目、分支、Agent 会话标题、运行状态、Fleet 成员和角色检索，回车打开对应会话、工作区、协作任务或 Bot 运行记录。待处理中心分开显示待审批请求和等待 Claude 余额的任务，查看任务不会触发审批或重试。

[导航测试](../Tests/ToolulaAITests/TaskNavigationTests.swift) 覆盖历史会话去重、分支搜索和状态区分。[界面检查](../scripts/check_task_search.py) 使用独立工作区验证待审批请求和余额等待记录仍然保留。[快捷键与范围](../README.md#find-a-task)

### 8.6 Linear 任务联动（本地验收）

从工作区“＋”打开 Linear，使用本机钥匙串中的个人密钥只读查询分配给我或全部可见任务。支持分页、页内筛选、详情和按任务编号找回关联会话。选择 Agent 后生成可编辑草稿，发送前可以检查内容。双向消息与外部状态更新留到 Phase 9。

[核心测试](../Tests/ToolulaCoreTests/LinearTests.swift) 覆盖查询、分页、权限错误、部分响应和数据库升级。[界面检查](../scripts/check_linear.py) 使用模拟数据检查草稿未发送及重启后保留关联。未使用真实密钥访问 Linear。[使用说明](../README.md#linear-in-the-workspace)

### 8.7 浏览器设计模式（本地验收）

在内置浏览器中选取主页面元素，查看结构位置、尺寸、配色和间距，临时调整字号或圆角。切换元素或关闭面板时还原预览。可附上修改要求，生成 Claude Code、Codex 或 Gemini 草稿。草稿不自动发送，不包含表单值、页面正文、地址、元素 ID 或类名。暂不选取嵌套框架和 Shadow DOM 内部元素。

[WebKit 测试](../Tests/ToolulaAITests/DesignInspectorTests.swift) 验证选取、还原、页面更新和表单内容隔离。[界面检查](../scripts/check_design.py) 使用本地页面验证预览和草稿。[使用说明](../README.md#browser-design-mode)

### 8.8 工作区文件预览（本地验收）

Markdown 源码与渲染视图共享编辑器草稿，支持表格、引用和代码高亮。PDF 支持连续阅读，图片支持首帧预览，两者均可缩放、适应窗口和刷新。文件大小上限为 64 MiB，图片预览长边最多 4096 像素。保留现有代码编辑和行号跳转。

[预览测试](../Tests/ToolulaAITests/WorkspacePreviewTests.swift) 覆盖工作区边界、文件限制、Markdown 渲染和撤销。[界面检查](../scripts/check_previews.py) 读取示例 Markdown、PDF 和 PNG，校验原文件保持不变。[使用说明](../README.md#file-previews)

**验收**　用户可从任务跳到代码、终端或浏览器，选中元素或代码行交给 Agent，检查 Diff、提交并追踪 CI。

## Phase 9 · Bots 和插件生态（本地验收通过）

### 9.1 Bot 持久化记忆（本地验收）

从 Bot 卡片的“记忆”打开 SOUL.md、MEMORY.md 和运行日志。支持独立草稿、外部修改冲突提示、将运行摘要加入长期记忆草稿，以及通过 CLI 读写。前台与后台会在新任务开始前读取文件，已批准的后台任务和重试保留原始输入。数据库升级到第 18 版后会记录运行时的项目与工作区绑定，避免旧任务在改绑后携带原记忆重试。

记忆按 Bot、已绑定项目和配置的工作区分开。每次新建的临时工作区沿用同一 Bot 的绑定。未绑定项目的 Bot 使用共享记忆。每份文件上限为 16 KiB，日志保留最近 12 条摘要。[使用说明](../README.md#bot-memory) · [核心测试](../Tests/ToolulaCoreTests/BotMemoryTests.swift) · [界面与后台联调](../scripts/check_bot_memory.py)

### 9.2 Bot 间任务委派（本地验收）

在主管 Bot 卡片菜单中打开“任务委派”，勾选同一项目内已启用的 CLI Bot。主管完成任务后可为每个接收方提出一项任务，单次最多四项，每项不超过 1536 字节。每项委派都需用户确认，模型输出不会直接启动任务。接收方只收到任务文本，并使用自身的指令、记忆与权限。批准、重试和实际执行前都会重新检查授权、项目绑定和记忆范围。结果完成后只回传一次到主管信箱。“委派汇总”按主管运行分组，显示主管摘要、各项进度和结果，全部结束后标记为待验收。

[使用说明](../README.md#bot-delegation) · [核心测试](../Tests/ToolulaCoreTests/BotRuntimeTests.swift) · [后台与界面联调](../scripts/check_bot_delegation.py)

### 9.3 外部消息与插件（本地验收）

**GitHub 评论触发（本地验收）**　在 Bots 页面的“GitHub 派活”中为仓库设置允许的账号。GitHub 评论以 `/orkyn` 开头时，会向绑定该仓库的 CLI Bot 提出请求。配置后，该仓库发到网关的所有 Webhook 事件都必须带有效签名。重复投递、名单外账号和缺少命令的评论都不会创建请求。每项请求需在“待处理”中确认。批准、重试和执行前都会重新检查名单与连接器。结果先生成回复草稿，由用户发布到原 Issue 或 PR。发布结果不确定时需先到 GitHub 核对。自动发布需按仓库开启。已登录 gh 的用户可在应用内打开“自动接收新留言”，首次同步仅建立基线。也可通过 `gh webhook forward` 接收事件，网关无需公开地址。

[使用说明](../README.md#github-comment-triggers) · [核心测试](../Tests/ToolulaCoreTests/GitHubTriggerTests.swift) · [网关与界面联调](../scripts/check_github_trigger.py)

**Slack 与 Discord 触发（本地验收）**　在 Bots 页面的“聊天派活”中保存令牌，并为频道设置允许的成员。Orkyn 通过 Slack Socket Mode 和 Discord Gateway 主动连接，不需要公网地址；令牌保存在钥匙串。成员发送以 `!orkyn` 开头的消息时，会向绑定该频道的 CLI Bot 提出请求。机器人消息、编辑、名单外成员和缺少命令的消息都不会创建请求，每个频道最多积压 20 条待确认请求。已配置的频道拒绝本地 Webhook 注入。每项请求需在“待处理”中确认，批准、重试和执行前都会重新检查名单与连接器。结果先生成回复草稿，由用户回复到原讨论串；发布结果不确定时需先到频道核对。自动回复需按频道开启。[回归测试](../Tests/ToolulaCoreTests/ChatTriggerTests.swift) 覆盖名单、撤销、重试、回复状态和两种协议的消息解析；[联调脚本](../scripts/check_chat_trigger.py) 在隔离目录中走通完整流程并截图，不连接真实服务。真实工作区与服务器的连接需另行验证。

**Linear 评论触发（本地验收）**　在“消息触发”的 Linear 页保存个人 API 密钥（与 Linear 收件箱共用钥匙串条目），按团队 key 设置允许的成员邮箱。Orkyn 每 30 秒拉取这些团队的新评论，不需要公网地址。以 `!orkyn` 开头的评论会向绑定该团队的 CLI Bot 提出请求，issue 编号和标题作为不可信上下文附上。名单、审批、重试复查和回复状态与 Slack、Discord 相同。回复草稿发布到原评论串。查询字段已对照 Linear 公开 schema 核对；[回归测试](../Tests/ToolulaCoreTests/ChatTriggerTests.swift) 与 [联调脚本](../scripts/check_chat_trigger.py) 覆盖解析、名单和发布路径，真实工作区需另行验证。

**插件市场**　从 Bots 或窗口菜单打开。新版采用独立离线目录和自有主题格式。支持导入、更新、启停、卸载和重启恢复。[使用与验证](../README.md#plugin-marketplace) · [安装测试](../Tests/ToolulaCoreTests/PluginMarketplaceTests.swift) · [界面配色测试](../Tests/ToolulaAITests/PluginThemesTests.swift)

账号选择和额度等待规则已在 Phase 12 更新。

**验收**　受信事件按授权触发指定 Bot，结果回到原线程。无效签名或越权事件不会启动任务。重启后保留记忆和来源记录。

### 9.4 鲸群（本地验收）

“新建 Bot”打开鲸群，列出六位预设成员：守夜人（虎鲸）、审稿员（独角鲸）、频道值班（白鲸）、鲸群主管（座头鲸）、额度管家（章鱼）和相册管家（蝠鲼）。每位成员都是普通 Bot，加入后可以修改。头像沿用应用图标的双弧线风格。数据库升级到第 23 版，新增成员种类、成员设置、航海日志和额度暂缓记录。

额度管家与相册管家标有“全程本地”，不调用云端模型。

- **额度管家**：默认 Claude 或选定 Codex Bot 身份的额度达到上限（默认 5 小时窗口 85%、每周窗口 95%）时，定时、间隔和心跳任务先等待，额度重置或回落后放行。用户手动发起的任务、重试，以及评论、聊天和委派触发的任务不受影响。
- **相册管家**：用 Apple Vision 特征比对拍摄时间相近的照片，同时找出内容完全相同的文件，并建议保留最清晰的一张。其余照片移入所选文件夹内的“Orkyn 待整理”，不删除任何文件，可撤销上次整理。

[使用说明](../README.md#the-pod) · [额度测试](../Tests/ToolulaCoreTests/QuotaStewardTests.swift) · [相册测试](../Tests/ToolulaAITests/AlbumSweepTests.swift)

**版本变更**　1.5 中按订阅额度换号的行为已停止。新版使用明确指定的身份，定时任务在额度恢复后运行。

## Phase 10 · 远程与移动端（本地验收通过）

从工作台的“＋”或“前往 → 远程与设备”进入。SSH 终端按工作区记住主机、端口和远程目录，使用系统 SSH 的认证和主机验证。支持多端口 `local:remote` 回环转发至本机 127.0.0.1（带非阻塞本机端口健康探测与 `ServerAliveCountMax=3`），关闭会话后停止。已接入基于系统 SSH 的远端文件树、新建文件、UTF-8 读写（SHA-256 防冲突原子保存、符号链接越界拦截）、Git 状态/差异/暂存/提交、显式命令执行页（1 MiB 优雅截断、历史与超时）和断线保留草稿重连；Linux 真机和后台命令恢复见 Phase 15。仍需验证常驻 Agent 服务。

Orkyn Remote Server 只监听回环地址，手机通过 SSH 隧道或 Tailscale 加密传输。默认只读，可选开启对话/终端操作以及独立的 `allowFiles`（文件浏览与防冲突原子编辑）和 `allowGit`（只读差异、按文件暂存/取消暂存及确认后提交，不在手机端直接推送）授权，两项新权限默认关闭。一次性配对码两分钟有效，每台设备操作序号独立，可随时撤销。

模拟器页通过 Xcode 的 simctl 和 Android SDK 启动、关闭 iOS 模拟器和 Android 虚拟设备，显示实时画面，并可把画面放进对话、打开网址、安装 App、切换深浅色。Android 可开启触控预览进行点按、滑动和发送系统按键。缺少 iOS 系统时可以在页面里下载。Xcode 27 用 Device Hub 显示模拟器，旧版用 Simulator。本机没有 iOS 运行时和 Android SDK，以上流程用替身程序验证。

**验收**　[本地 HTTP 与 PTY 测试](../Tests/ToolulaCoreTests/RemoteWorkspaceTests.swift)覆盖会话隔离、只读限制、重复投递和撤销。[手机端测试](../Tests/ToolulaAITests/RemotePageTests.swift)在 375 点宽的 WebKit 页面完成配对、续聊和拒绝审批。在同一台 Mac 上通过[真实 OpenSSH 转发](../scripts/check_remote.py)复测通过。Mac 与 Linux 的跨机验收见 Phase 15，手机真机体验仍需实测。[使用与验证](../README.md#remote-workspaces-and-phone-pairing)

## Phase 11 · UI 与产品体验统一（本地验收通过）

首次引导可直接添加项目、选择模型工具或进入插件市场。从“前往”菜单或命令面板可再次打开。设置中可分别恢复浅色、深色、终端默认主题。快捷键、菜单和命令面板共用远程、插件、引导和待处理操作。搜索按匹配等级保留可见候选，同分保持原顺序。空查询只准备首屏所需的对话。

**验收**　[界面测试](../Tests/ToolulaAITests/WorkbenchExperienceTests.swift)覆盖深浅色引导、命令排序和一万项候选集。[布局测试](../Tests/ToolulaAITests/WorkspaceLayoutTests.swift)覆盖紧凑窗口、检查器与分屏。[数据库升级](../Tests/ToolulaCoreTests/DaemonServerTests.swift)覆盖版本 4 到 23 的 Bot 保留。主翻译表已补英、德语，其他语言缺译时使用英文。中文、英文和德文界面已截图检查。市场窗口覆盖 720 × 480 和 900 × 630，远程窗口覆盖 570 × 535 和 660 × 610。

[持续运行测试](../scripts/check_remote_soak.swift)在两个独立终端并行运行 120 秒，共发出 2,014 条命令，每条重复投递一次，未重复执行。测试进程峰值常驻内存约 33 MiB，重开数据库后保留两段会话。这个数字只反映该测试进程。全量回归共 144 项 Core 测试、146 项 App 测试，其中 1 项联网测试单独通过。真实外部账号和长时间生产负载需另行验证。[复现步骤](../README.md#workbench-appearance-and-navigation)

## Phase 12 · 独立运行与账号中心（本地验收）

### 12.1 原生会话

以独立的状态机过滤终端控制字符。审批只接受当前会话和当前轮次的请求。Codex 先列出全部文件，再显示补丁。Gemini ACP 只接受唯一的单次授权选项。协议来源见 [README](../README.md#coding-sessions-in-orkyn)。

### 12.2 账号与用量

设置中的账号中心可注册和指定 Codex Bot 身份。开启“自动换号并继续任务”前，已有原生会话不迁移身份。Claude Code 订阅通过官方 CLI 登录，受管路由只使用 API Key。旧令牌留在原钥匙串，可手动停用或移除。默认 Claude 用量可由状态栏提供，Codex 读取所选身份的会话记录。Antigravity 保留本机日志统计，暂缺独立额度来源。没有读数时不会推测额度。

### 12.3 主题与插件

离线目录提供 17 个原创主题包和 68 套配色。支持本地 JSON 导入和更新，保留已有配色。可执行插件仍需手动安装，具有本机用户权限。详见 [SDK 和示例](PLUGIN_SDK.md)。

### 12.4 验收

[独立运行](../Tests/ToolulaCoreTests/IndependentRuntimeTests.swift)覆盖外部数据隔离、状态栏字段最小化、过期窗口和授权边界。[账号测试](../Tests/ToolulaCoreTests/QuotaStewardTests.swift)使用临时目录与模拟 CLI。真实供应商登录与计费需另行验收。1.5 及更早版本的代码和声明仍随原标签保留。

[独立运行联调脚本](../scripts/check_independent_runtime.py)验证隔离目录下的身份选择、退出登录、订阅用量输入和插件存储。三种真实 CLI 已使用本机模拟模型验证审批和续聊。全量回归通过 149 项 Core 测试和 146 项 App 测试。自测包通过本地签名、许可文件和包内 CLI 检查。

### 12.5 换号续跑与会话接力（本地验收）

- **Claude 中途耗尽**：保留已完成的步骤，用下一个 API Key 续接同一会话；全部耗尽时排队等待并自动续接。[测试](../Tests/ToolulaCoreTests/ClaudeAccountsTests.swift)
- **Codex 自动换号**：两轮之间按各身份自己的用量选号；中途收到 `usage_limit_exceeded` 时，用写时复制把线程放到下一个身份并续接。上下文超过 50K 改用本地交接说明。[测试](../Tests/ToolulaCoreTests/CodexSwitchingTests.swift) · [真实 CLI 联调](../scripts/check_codex_switching.py)
- **导入本机 Claude Code 会话**：编程会话历史列出在当前工作区目录启动的会话，导入后用 `claude --resume` 继续，不修改原文件。[测试](../Tests/ToolulaCoreTests/ClaudeSessionImportTests.swift)
- **交接给其他助手**：本地生成不超过 12,000 字的交接说明，放进新会话的输入框，发送前可修改。连续交接保留原始目标、最近指示与精简的历次进度，工具失败和中断会提示接手者先核实现场。[接力测试](../Tests/ToolulaCoreTests/AgentHandoffTests.swift) · [任务归属与并发测试](../Tests/ToolulaCoreTests/FleetPlanTests.swift)
- **跨助手自动接力**（默认关闭）：一个助手的所有账号都没额度时，按设定顺序交给下一个已安装的助手，原会话留下链接。[测试](../Tests/ToolulaCoreTests/AgentRelayTests.swift)
- **每个会话选模型**：省钱档与强力档，或任意模型名，从下一轮起在同一会话中生效。Codex 通过协议传递模型，已用真实 CLI 验证。
- **导入 Codex 会话**：扫描系统登录和每个 Codex 身份的线程，导入后在原身份下继续。[测试](../Tests/ToolulaCoreTests/CodexSessionImportTests.swift)
- **Gemini 多账号**：每个账号独立的 `GEMINI_CLI_HOME`，额度用完时换下一个账号并用交接说明继续。本机未安装 Gemini CLI，只用模拟 CLI 验证。

真实账号的计费、订阅额度和 Claude 续接需在实际使用中验证。

## Phase 13 · 任务状态与执行详情

[统一状态](../Sources/ToolulaAI/TaskHubProvider.swift) 由同一份任务快照驱动。侧栏的看板徽标显示需要干预的任务数，其中 Fleet 与原生会话去重。底栏的运行中只计算进行中任务。侧栏、底栏与看板标题的待处理数都按待处理弹窗里的卡片统计，含等待额度。一个任务可能对应多项申请，故障也可能无需审批。

单击任务行或右侧详情图标可在原地查看[任务详情](../Sources/ToolulaAI/TaskInspector.swift)。窄窗口使用全宽详情，Esc 返回。打开详情只读取已有记录。Fleet 可查看任务要求、检查日志、进度、接管记录以及执行和审查用量。文件名取自自动进度，完整差异沿用工作区入口。Claude 的子任务按当前轮次内的工具 ID 关联，保存本地父条目引用，最近 120 次工具调用可展开。子任务用量不重复计入主任务，只有上游明确返回的美元金额才会显示为子任务费用。

## Phase 14 · 工作台窗口、批量任务与监控

- **[窗口与分屏](../Sources/ToolulaAI/WorkspaceTransfer.swift)**　右键标签选择「移到新窗口」。在同一工作区内，拖到标签前可排序，拖到面板中央可并入，拖到四边可向对应方向分屏。关闭独立窗口会把其面板放回主窗口。工作区分别保存分屏树、比例、选中标签、焦点和窗口分组。移动保留原标签 ID，退出应用后已终止的终端进程无法恢复。
- **[批量操作](../Sources/ToolulaAI/TaskBatch.swift)**　在任务看板选择「多选」，勾选任务或全选当前筛选结果。各按钮显示适用条数，确认时列出目标并提示跳过的数量。暂停、恢复适用于受运行时管理的原生编程任务和对应的 Fleet 助手。归档只收起已结束的记录，可以在「已归档」中取消。后续活动会让同一会话重新出现。
- **[实时监控](../Sources/ToolulaAI/AgentMonitor.swift)**　看板的「监控」视图每两秒更新运行轮次。工具图标依次表示成功、失败和结果未定。查看 Fleet 任务时，可检查前置任务合并进度、最近输出、执行和审查用量。上游未返回用量时，按可见内容估算并标注 ≈。无费用依据时不显示金额。
- **项目验收**　运行 `./build_app.sh --selftest` 后执行 [窗口验收](../scripts/check_pane_transfer.py)、[看板截图与数据库检查](../scripts/check_task_hub.py)和 [PhotoShelf 项目验收](../scripts/check_project_acceptance.py)。项目验收需要本机 Claude Code。临时仓库使用真实 Git 工作区、SQLite、Python 测试和本机 CLI，规划、编辑内容与审查响应由本地脚本提供。故意引入的转义错误必须先被测试拦截，再由原会话修复。通过后依次合并图库和索引，才可启动集成验收任务。在导出的项目包内再次运行测试，并用 [1,200 张合成小图](../scripts/check_gallery_export.py) 检查重复导入、过滤与 SQLite 完整性。结果输出到 `build/project-acceptance`。

## Phase 15 · 本地真实推理、Linux 后台任务和多设备协作

- **[真实模型验收](../scripts/check_live_model.py)**　使用本机 LM Studio 的 Qwen3 Coder Next、已安装的 Claude Code 和隔离 Git 仓库。需求限定两个独立模块和两个任务，模型生成分工、选择读写操作、编写 Python 代码并在独立请求中审查差异。适配器只允许读取测试和自己的模块，写入只限自己的模块。测试和合并由 Fleet 与验收脚本执行。首项合并会触发另一项重新集成和审查。
- **[Linux 工作区](../Sources/ToolulaAI/RemoteWorkspaceView.swift)**　同一路径的 Orkyn 保存请求在提供 `flock` 的 Linux 上串行校验 SHA-256。重连时，未修改的编辑器跟随远端更新。有冲突时显示最新内容和本地草稿，选择「保留草稿，基于最新版本编辑」只更新比较基准，仍需手动检查和保存。目录不存在时拒绝执行命令。
- **后台任务**　在「命令」输入非交互命令，选择 15 至 120 秒的超时后点「后台运行」。每个 Linux 账号和目录保留一个任务，通过 `nohup`、`setsid`、`timeout` 和 `flock` 运行，无需安装服务。打开命令页时每五秒检查运行状态。重新连接同一目录可取回退出码和前 64 KiB 合并输出。记录保存在远端私有临时目录，系统清理临时文件或重启会影响恢复。任务结束后点「移除记录」释放位置。没有退出记录的任务标为中断。

### 复测

先运行 `./build_app.sh --selftest`。在 LM Studio 的 127.0.0.1:1234 加载支持 JSON 输出的编程模型，将下面的 ID 换为本机已加载的标识符。仅在可运行临时测试的 SSH 主机上设置 `ORKYN_LINUX_HOST`。

```sh
python3 scripts/check_live_model.py --model orkyn-live-check
python3 scripts/check_live_model.py --model orkyn-live-check --repair
ORKYN_LINUX_HOST=my-linux ORKYN_LINUX_COLLAB=1 swift test --filter LinuxWorkspaceTests
swift test --filter 'RemotePageTests|RemoteWorkspaceTests|SSHRemoteClientTests'
```

基础验收导出四项测试。修复模式额外提供旧客户端的集成契约，检查非零退出、原会话修复、复审、两次本地合并和导出目录五项测试。两次运行分别写入 `build/live-model-acceptance` 和 `build/live-model-repair`，包含模型调用统计、检查历史和源码压缩包。[导出校验](../scripts/check_live_export.py) 为每个项目补充 1,000 组随机文件名，验证 Unicode 查询、分组、顺序及输入不变性。模型若第一次就满足旧接口，修复模式不会把没有发生的修复标为通过。以上仅验证该本地模型在限定任务中的执行链路。

[Linux 实测](../Tests/ToolulaCoreTests/LinuxWorkspaceTests.swift) 在远端 `/tmp` 创建并清理临时仓库，验证两端并发保存、权限位、差异、暂存、提交、后台任务和重连。设置 `ORKYN_LINUX_COLLAB=1` 还需要远端 curl 和 SSH Unix 套接字反向转发。Linux 客户端仅访问临时共享，验证配对、只读限制、提权、过期写入、降权和撤销。仍需另测手机真机弱网、系统休眠和跨重启常驻 Agent。

## Phase 16 · Linux 常驻助手、完整仓库开发和手机创建工作区

### Linux 常驻助手

在「远程与设备 → 服务器」连接一个 Linux 目录，打开「常驻助手」，确认启动。在任务框中选择 Bash 或远端已有的编程助手。Bash 输入会直接以该 SSH 账号执行。Claude Code、Codex 和 Gemini CLI 需要在远端安装并自行完成认证，命令行授权规则仍然生效。Orkyn 不转发 Mac 的密钥，也不为此服务监听网络端口。

[常驻队列](../Sources/ToolulaCore/LinuxResidentAgent.swift)使用 Bash、flock、setsid、nohup 和 GNU timeout。默认启动独立进程，远端系统清理登录会话可能令它退出。若主机提供可用的 systemd 用户服务，可另选「登录 Linux 时自动启动」。无人登录时能否运行取决于主机的用户服务策略。停止会取消自动启动，执行完当前任务再退出。下次启动继续排队项，已开始却没有退出记录的任务标为中断，需核对现场后自行重新提交。

每个远端用户、目录路径对应一条串行队列，保存在 `~/.local/state/orkyn/<目录路径摘要>`。每项最多 24 小时，保留前 64 KiB 合并输出。已结束记录也占用 32 个名额。清除记录会同时删除其去重标识。请避免把凭据粘贴到命令和提示词中。

[跨机模型审查](../scripts/check_linux_review.py)在临时 Linux 仓库中暂存一段有边界错误的 Swift 示例。常驻 Bash 队列通过临时 SSH Unix 套接字提交 Git 差异。Mac 仅接收规定的测试差异，交给 LM Studio 的本地模型审查。Linux 只保存回复文本，另一条 SSH 连接读取并检查建议。此项需要远端 curl 和 Unix 套接字反向转发。验收结束即停止测试进程并删除临时目录。它验证的是远端任务配合 Mac 推理，未验证 Linux 上安装的付费模型 CLI 或系统重启。

```sh
python3 -B scripts/check_linux_review.py --host my-linux --model orkyn-live-check
```

### 在 Orkyn 自身仓库进行模型验收

[验收脚本](../scripts/check_large_project.py)使用可信主线提交的完整归档。三个任务及依赖关系由[需求](../scripts/fixtures/orkyn_report/README.md)约束。模型生成结构化计划，两名工作者分别实现汇总和 Markdown 表格，再由第三名工作者接入 CLI。适配器限定读写范围并选择工具，Claude Code 执行读写。Swift 编译、行为断言、独立模型审查和依赖重新集成都通过后，脚本调用 Fleet 合并到临时仓库。审查与开发使用同一个本地模型的不同请求。模型输出会被编译和执行，只在可信的隔离开发环境运行。

使用 Phase 15 的自测包、已加载的 LM Studio 模型与 `build/live-model-repair/report.json`。下列命令假定基线存在于本地。修复模式额外验证 Markdown 表格对尖括号的处理，要求捕获一次非零退出、原会话修复及复审。若模型第一次就通过，不能据此判定修复流程通过。

```sh
python3 -B scripts/check_large_project.py --base f05e6db --model orkyn-live-check
python3 -B scripts/check_large_project.py --base f05e6db --model orkyn-live-check --repair
toolula fleet report --run "$RUN_ID" --format markdown
```

两种模式分别写入 `build/large-project` 和 `build/large-project-repair`，包含原始补丁、报告与截图。原始补丁基于主线，当前开发分支已另行整理实现、补充 Markdown 转义及测试。默认 CLI 输出保留，`--json` 优先。汇总的 Recovered 统计最新检查通过且历史上存在非零测试退出的任务数。

## 手机协同

手机可按需获得文件和 Git 权限，两者默认关闭。可以浏览和编辑文件，查看差异，暂存并在确认后提交，不会推送。敏感路径不可读，受保护路径不可写，保存时校验 SHA-256。

- **[多设备](../Sources/ToolulaAI/PhoneShare.swift)**　共享上限为八台设备。可操作的共享可以换发只读码，或为新设备单独生成只读码。每台设备可独立调整权限和断开，不能超过本次共享的权限。最近 15 秒有请求的设备显示在线。页面每两秒同步，未修改的文件跟随更新，草稿遇到外部改动时保留并提示。提交变更依旧需要用户确认。

### 手机创建隔离工作区

在「远程与设备 → 手机」选择 Git 项目中的普通原生会话，选择「可以发消息和批准」，再开启「允许每台设备创建一个隔离工作区」。每份可写设备授权可从当前提交创建一个工作区。工作区不带未提交改动，新任务等 Mac 批准。手机仅获得名称与状态，原来的授权范围不扩展到新会话、文件或终端。断线后先同步请求序号，在线时点「断开」会撤销该设备的访问权。若离线退出，请在 Mac 端撤销残留授权。

[真机验收工具](../scripts/check_phone_device.swift)只在回环地址提供临时测试仓库，五分钟后超时。使用手机 SSH 客户端将相同端口转发至 Mac 的回环地址，再用手机浏览器在两分钟内打开工具显示的一次性链接。创建隔离工作区，等到显示 Mac 待批准后点断开。工具核对提交隔离、审批数量和撤权，不记录配对码或设备令牌。命令行通过只能证明客户端流程，需另外记录手机型号和网络环境才能计作真机验收。

```sh
swift build --product toolula
mkdir -p build
swiftc -parse-as-library -I .build/debug scripts/check_phone_device.swift .build/debug/ToolulaCore.o .build/debug/SwiftTerm.o -lsqlite3 -o build/phone-check
build/phone-check
```

iPhone 用 USB 连接并解锁后，可以改用 [USB 自动验收](../scripts/check_phone_usb.py)。它需要先按上面的命令编译 `build/phone-check`，只经 USB 私有通道访问同一个临时仓库，不开启局域网共享。

```sh
python3 scripts/check_phone_usb.py
python3 scripts/check_phone_usb.py --sleep-check  # 另需手动锁屏约 20 秒再解锁
```

2026-12-30 在 iPhone 16 Pro Max（iOS 27.2.1，Safari，USB）通过完整流程：回执丢失后保留草稿并恢复、重复提交不多建工作区、Mac 与手机同时改文件时拒绝覆盖、手机保存并提交、断开后旧令牌失效。手动锁屏后页面隐藏约 76 秒，解锁后恢复同步，请求序号与待批准状态不变。测试由页面脚本驱动，不包含手指触控、蜂窝网络和局域网。

## 各阶段保留的 Toolula 能力

保留本地 MLX 和云端模型、AI 修图、Lightroom、图片与视频生成、ComfyUI、文档分析、桌面自动化、MCP、语音输入、长期记忆和快捷指令。逐步让 Agent Runtime 调用这些能力，保留原入口、已有数据与权限控制。
