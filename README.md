# Orkyn

https://toolula.com/

A local-first AI assistant for the Mac. You can run it entirely on your own machine with local models, or connect cloud models when you want them.

Orkyn was previously named Pelorus and Toolula Core. The CLI remains `toolula`. Updating keeps all your data, which stays in `~/Toolula`. The app keeps the existing bundle identifier. Project instructions prefer `ORKYN.md`, falling back to `PELORUS.md` and `TOOLULA.md`. Saving notes in the inspector writes `ORKYN.md` without modifying older files. After a manual upgrade, re-enable an existing login scheduler with `scripts/runtime-login.sh enable` to update its executable path. The source installer updates an existing scheduler automatically.

Orkyn is a native SwiftUI app for **macOS 14 or later on Apple Silicon** (M1 and newer). Its interface is available in English, Simplified and Traditional Chinese, Japanese, Korean, German, French, Spanish, Portuguese and Russian.

![Orkyn 1.9 coding workspace with an example conversation](docs/screenshots/workspace.png)

| Tools | Photo editing |
|---|---|
| ![Tools](docs/screenshots/home.png) | ![Photo editing with the original and the edit side by side](docs/screenshots/photo.png) |

| Video | Models |
|---|---|
| ![Video generation](docs/screenshots/video.png) | ![Cloud model providers](docs/screenshots/models.png) |

## Features

- **Assistant**: chat with local or cloud models.
  - Tools for files, the browser, documents and MCP servers.
  - Long-term memory.
  - Voice input.
  - Quick Ask from anywhere.
- **Photo editing**: AI culling and grading for RAW and JPEG.
  - Global adjustments plus local adjustments for face, skin, eyes, lips, teeth, subject, sky and background.
  - Portrait retouching built on face landmarks: texture-preserving skin smoothing, blemish removal (moles are kept), under-eye softening, even skin tone, dodge & burn, and brighter eyes, whiter teeth and richer lip color.
  - AI recognition streams its answer, so the scene and the first suggested look appear within seconds.
  - Landscape tools: luminosity masks (highlights / shadows), vegetation, auto straighten, HDR merge of bracketed shots, and matching a whole shoot to one reference photo.
  - Optional components you can add on the Models page: a semantic segmentation model (Apple's DETR, 85 MB) for water, mountain and building areas, and the AI eraser model (LaMa, 216 MB). Neither is bundled with the app or stored in this repository.
  - Before/after comparison.
  - Batch editing by scene.
- **Lightroom Classic integration**: send edits to Lightroom as RAW plus XMP, with editable AI masks. The preview is calibrated to match Lightroom's rendering. Source builds can bundle the companion Lightroom plugin when `LR_PLUGIN_DIR` points to it.
- **Image generation**: through a local ComfyUI, or an image model of a connected cloud provider with an OpenAI-compatible `images/generations` endpoint.
- **Video**: create short videos from images.
- **Music**: write songs from a description and optional lyrics on an Apple silicon Mac, with [ACE Music](https://acemusic.ai). The chat model you pick, local or cloud, can expand the description and draft original lyrics. Orkyn downloads the official program and weights (about 11 GB) after you accept the model license; it does not bundle them.
- **Automation**: scheduled and repeatable tasks.
- **Skills**: reusable skills, including skills imported from GitHub.
- **Models**: manage local MLX models and connect providers:
  - Local servers: LM Studio and Ollama.
  - Cloud APIs include OpenAI, Anthropic Claude, Google Gemini, DeepSeek, Qwen, Kimi, Zhipu GLM, Z.ai, MiniMax, SiliconFlow, Together AI, Fireworks AI, OpenRouter, Groq and Mistral.
  - In **Settings → Cloud APIs**, search by provider name or domain. Choose the region that issued your key. For another OpenAI-compatible service, choose **Custom** and enter its base URL without the final `/chat/completions`. Save your key, then select models or enter an exact model ID if the service does not list them. Manually added IDs are kept on refresh.
  - Select an enabled model in **Chat**. Cloud API keys are separate from sign-ins for coding assistants.
- **System integration**: Finder Services menu ("Summarize / Edit / Make a Video with Orkyn", "Ask Orkyn"), Shortcuts actions, a desktop widget and a command palette (⌘K).

## Download and install

1. Download `Orkyn-<version>.dmg` from the [latest release](../../releases/latest).
2. Open the DMG and drag **Orkyn** into **Applications**.
3. Open the app for the first time. It is not notarized by Apple, so macOS will block it:
   - Open **System Settings → Privacy & Security**.
   - Scroll down and click **Open Anyway** next to "Orkyn".
   - On macOS 14 you can also right-click the app and choose **Open**.

   If macOS says the app is "damaged", run this once in Terminal:
   ```
   xattr -dr com.apple.quarantine "/Applications/Orkyn.app"
   ```
4. The setup wizard guides you through choosing models. Local models need a lot of memory: 16 GB of RAM is the minimum, and 32 GB or more is recommended. Cloud providers need an API key.

From version 1.8, Orkyn checks GitHub for updates once a day, verifies their signature and installs them when you quit. Change this in **Settings → General**. Upgrade earlier versions manually once.

Optional:
- [LM Studio](https://lmstudio.ai) or [Ollama](https://ollama.com) for local models.
- ComfyUI for image generation.
- Adobe Lightroom Classic for the Lightroom features.

## Build from source

Use a Swift 6.2 or newer toolchain on macOS. SwiftPM resolves the versions in `Package.resolved`, including [SwiftTerm](https://github.com/migueldeicaza/SwiftTerm/tree/v1.99.6) for the terminal. Its license is included in [NOTICE](NOTICE).

```
./build_app.sh             # release build -> build/Orkyn.app (warns about missing translations)
./build_app.sh --selftest  # self-test build -> build/selftest/Orkyn.app (adds --snapshot and other switches, see Sources/ToolulaAI/SelfTest.swift)
scripts/install.sh         # install the release build to /Applications and re-register it
scripts/make_dmg.sh        # package build/Orkyn.app as build/Orkyn-<version>.dmg
scripts/make_appcast.sh    # sign the DMG and the update feed for a GitHub release
```

The build is signed with a local certificate called "Toolula Local Signing", which is kept in the Keychain and is not part of this repository. A stable signature means that macOS permissions such as Accessibility survive rebuilds. If the certificate is missing, the app is signed ad hoc.

## Workbench files

Select a project and worktree in the Workbench. With no project selected, the search shortcuts open the Add Project dialog. **⇧⌘F** opens the Files inspector. Expand a folder to browse it. **+** or the context menu creates files and folders; a name such as `pages/home/index.ts` creates the folders too. The context menu also renames, duplicates, moves to the Trash, copies paths and opens a terminal in a folder. Drag an item to another folder to move it, or drop files from Finder to copy them in. Nothing is ever overwritten. **Undo** appears for a few seconds after each change. Open tabs follow a renamed file; save drafts first. A green dot marks a new file, a grey one a changed file.

- **⌘P** opens a file by name or path. Type a line number after a colon, for example `Sources/ToolulaAI/App.swift:42`.
- **⌥⌘F** searches the current worktree for literal text. Toggle **Aa** to match case. Each matching line has its own result.
- Use **↑** and **↓** to select a result, **Return** to open it in the focused pane, and **Esc** to cancel. A second result in the same file reuses its tab in that pane.

Git worktrees include tracked and non-ignored untracked files. The Files menu can also include visible ignored files. Ordinary folder scans skip hidden paths and `node_modules`. Searches run locally and skip symbolic links. Text search covers UTF-8 files up to 2 MB, with up to 200 results per query. The native editor opens existing UTF-8 files up to 1 MB. Larger files up to 8 MB, files with mixed line endings and Git metadata are read-only. Syntax highlighting uses the built-in highlighter for supported files up to 256 KB.

**Editing code** — With the editor focused, use **⌘F** to search and **⌘S** to save. The toolbar also offers Find and Replace. Each tab keeps its own in-memory draft, cursor and undo history. Drafts are not recovered after a crash. Closing a modified tab, split or quitting the app asks whether to save. A save checks the original bytes and uses a temporary file in the same directory. It preserves UTF-8 BOM, LF/CRLF/CR line endings and executable permissions. Files with multiple hard links are not replaced. If the file changed on disk, copy the draft before reloading. Review changes in the Changes inspector.

**Sharing a selection** — Select code, choose **Add to agent draft** in the footer and pick Claude Code, Codex or Gemini. The new session includes the worktree-relative path, line range and selected text. Review the draft and add instructions before sending. The selection can include unsaved edits. Agents reading the worktree will see the last saved file.

## Agents and local tools

Conversations run Claude Code, Codex, Gemini CLI, Antigravity (`agy`), Kimi Code (`kimi`), DeepSeek Harness (`dsh`), OpenCode (`opencode`), GitHub Copilot (`copilot`) or Grok (`grok`). Menus list the ones that are installed; **Settings > Agents** links to the install pages of the others. OpenCode, which runs commands without asking by default, asks first in Orkyn. Install and sign in to the CLI first; its own subscription or balance applies. **Settings > General** sets how many run at once (1 to 12, default 6). Bots have a separate allowance of the same size, and a workspace runs one task at a time.

While Orkyn is open, these agents can use its tools: pictures, video, music, photo editing, browsers and computer control. Switch this off under **Settings > Computer control**. Orkyn asks once per conversation before an agent sees the screen or controls an app, and every time before it runs AppleScript or a shortcut. Press **Esc** to stop. Password managers, System Settings, macOS permission dialogs and Orkyn itself cannot be controlled. macOS must grant Orkyn Accessibility and Screen Recording. Terminal handoffs and background Bots do not get these tools.

An agent in a conversation can also give work to other agents. Ask for it in plain words, for example "send two workers to fix these two problems, each in its own workspace". Workers appear above the composer with their state and result; click one to open its conversation. A worker can ask its coordinator, and the coordinator continues by itself when its workers have finished. Stopping the coordinator stops its workers. Workers have no more rights than the conversation that started them, and every worker uses your quota. **Settings > Orchestration** has the switch, the available agents, the limits and whether finished workers close automatically. **Settings > Agents** sets the default agent and whether new sessions open as a chat or in a terminal.

Drop, paste or choose pictures in the message field of a coding conversation. Orkyn keeps a scaled copy without metadata in `~/Toolula/Attachments/Agent` and sends it in the agent's own format. An agent that cannot see pictures gets the file path. Type `@` to find a file of the workspace and reference it. Dropped files that are not pictures become references too.

You can keep writing while an agent works. **Return** queues the message for the end of the turn. **Command-Return** adds it to the running turn, which Claude Code and Codex support. After a failure or a stop, queued messages wait until you send them. Claude's questions and plans appear in the conversation and under **Needs You**: choose an option, write your own answer, approve the plan or send it back with feedback. **Settings > Agents** controls notifications and whether the Mac stays awake while tasks run.

Type `/` in a Claude Code conversation to see its commands and skills with a short description. **Plan first** (**Shift-Tab**) lets the agent look around and propose a plan before it changes anything. The water level beside it shows how full the conversation is. Click it to see the numbers and, with Claude Code, to compress the conversation.

Under each of your messages to Claude Code, **Go back to here** opens a new conversation from that point and can also restore the files to that moment. Orkyn lists the affected files first and puts copies of their present versions in the Trash. Only edits Claude made with its own file tools can be restored, not changes made by commands. **New conversation from here** leaves the files alone. The original conversation always stays.

### Workspaces

**New workspace…** gives a task its own folder and branch. Type what you want to do, or a branch, a `#number` or a GitHub link. Orkyn fetches the latest state first and opens your agent; for an issue it prepares an unsent message. **Bring local settings** copies the `.env` files Git ignores, plus the ignored files and folders listed in `.worktreeinclude`. **Advanced** has a command, such as `npm install`, that runs in a terminal of every new workspace of this project. Pull requests from other people's repositories get neither the settings nor the command.

**Tidy up workspaces…** in the menu of the main workspace lists workspaces whose work is already in the main branch. Workspaces with changes, unmerged commits, their own version of a `.env` file or running tasks are never listed. **Tidy up automatically** removes them one day after the merge and is off at first. Removing a workspace moves its conversations to the main workspace.

## Local Bot gateway

Orkyn starts a local HTTP server on launch. Use the Bots board to copy its address, inspect recent connector events, or stop it. To run the gateway without the app, use `swift run toolula serve --port 0` in a separate terminal. Port zero selects a free port. Use one gateway per data directory.

The following example creates a manual Bot and queues a local test event. Run these commands from the repository root with the gateway running.

```sh
swift run toolula daemon status
swift run toolula bots create --name Review --prompt "Review the latest changes"
swift run toolula bots connector-add --bot Review --kind github --target owner/repo
swift run toolula webhook send --kind github --target owner/repo --event push --summary "Check the latest commit"
swift run toolula bots runs --json
```

Open the Bots board in Orkyn to review the queued request and select **Run now**. By default the standalone gateway queues work in SQLite for review. A connector target matches a complete repository, channel, or team name, ignoring case. HTTP and HTTPS targets receive outbound notifications.

- Use `GET /health` for service status and `GET /v1/events` for a live SSE stream. Use `GET /v1/connectors/events?limit=20` for recent history.
- Send JSON to `POST /v1/webhooks/{github|slack|linear|discord|webhook}` or include a `kind` field at `POST /v1/connectors/ingest`. The server accepts fixed-length request bodies up to 4 MiB.
- Bind to `127.0.0.1`, `localhost`, or `::1`. The gateway trusts local processes and verifies provider signatures only for repositories with a [GitHub comment trigger](#github-comment-triggers). Channels and teams with a [Slack, Discord or Linear trigger](#slack-discord-and-linear-triggers) refuse these endpoints and take requests only through the authenticated connection. Keep it private. Do not expose it through a public tunnel.

## Coding sessions in Orkyn

[Orkyn roadmap and acceptance criteria for Phases 6–11](docs/ROADMAP.md)

Open a project in **Code**. Choose **New coding session** and select **Claude Code**, **Codex** or **Gemini CLI**. Install and sign in to the corresponding CLI first. Orkyn looks on PATH and in standard installation folders, including the bundled Codex executable in Codex.app or ChatGPT.app. It uses the CLI’s configured account, model and permissions. Prompts and project context can go to the configured provider.

- **Chat** displays the response and expandable command, file and tool activity. Stop interrupts the current turn. Check the worktree for partial changes before retrying.
- **Terminal** becomes available between turns when the CLI supplies a session ID. Review any trust prompts in the terminal. Use `/exit` to return to Chat. Both modes resume the same ID. The Codex terminal requires a CLI with `resume --no-daemon` support so it can release the session when you exit. The local transcript marks the handoff and leaves terminal-only messages in the CLI’s history.
- **Hand off** (the arrow in the session header) opens a new Codex, Claude Code or Gemini CLI session with a brief in the composer: the original request, the latest instruction, files the session edited, `git status` and the most recent progress, capped at 12,000 characters. Orkyn builds it locally without calling a model. Review or edit it before sending. Repeated handoffs keep a short history of prior replies and preserve the original goal as the conversation title. The other CLI receives the brief and, for supervisor tasks, fresh Fleet context. It does not receive the full transcript.
- Use the **model menu in the composer** to change the model and effort for the next turn. The list comes from the installed CLI, so it matches the models and effort levels of your account. Search to enter any other name the CLI accepts. The conversation keeps its context.
- Orkyn starts the CLI when you begin typing and keeps it running between turns, so replies start about as fast as in the CLI itself. An idle CLI closes after 20 minutes, when you close the tab or when you quit. At most three stay open. **Confirm before running** starts it only after approval.
- **Local sessions** appear automatically in the Code sidebar. Orkyn groups Claude Code and Codex sessions under the closest matching project, including subfolders and nested worktrees. Before you add a project, you can select a session to add its folder and continue working. Use **Search** to find sessions by title or folder.
- Orkyn reads Claude Code conversations from `~/.claude/projects` and Codex threads from the system login and registered Codex identities. Selecting one imports prompts, replies and tool calls (not reasoning or tool output) and continues the same session with `--resume`, so the CLI keeps its full context. Codex threads continue in the identity whose home holds them. Long transcripts show the original request and the latest 400 entries. Orkyn never modifies Claude’s files. Selecting an imported session again picks up turns added in a terminal. Avoid running the same session in a terminal and Orkyn at the same time.
- **Coding session history** reopens a conversation in the current worktree. Orkyn saves prompts, replies, tool excerpts and the session ID in `~/Toolula/Data/toolula-core.sqlite`. Closing a tab or quitting Orkyn leaves submitted Chat turns running in the bundled helper. Reopen the session from history or select a running task in the sidebar. Interactive terminals close on quit. Resuming requires the original CLI session to remain available. See the [Gemini CLI session guide](https://geminicli.com/docs/cli/session-management/) for its session controls.

### File previews

Open a file from **Files** or **⌘P**. Markdown starts in the editor. Choose **Preview** to render the current text, including unsaved edits. Return to **Source** to keep editing. Long documents and large tables stay available as source. The rendered view supports up to 256 KiB and 3,000 lines.

The workspace opens PDFs in a continuous native PDF view. Use the magnifier buttons or **Fit to window** to resize a PDF or image. PDF and image previews read up to 64 MiB from regular files inside the checkout. The image preview shows the first frame with up to 4,096 pixels on the longest edge. Encrypted PDFs, unsupported image encodings and images above 150 megapixels may require an external viewer.

Run `swift test --filter WorkspacePreviewTests` and `python3 scripts/check_previews.py` with the self-test app. PDFKit draws pages in a separate layer. The script checks the visible page text in the window and verifies that the files remain unchanged.

### Browser for AI conversations

The built-in WebKit browser gives each conversation its own page, history and element handles. Website sign-ins are shared. A closed browser window may be released when several conversations are open. The browser window title includes the beginning of the conversation ID.

Choose **Settings → Control Mac → AI browser**. The built-in browser is the default. Chrome uses your existing tabs and needs computer control enabled for the local assistant. Changing this setting leaves workspace previews, scheduled automations and your macOS default browser alone.

For **Ego Lite**, install the [official Mac app](https://www.egolite.ai/) in Applications, open it and complete setup. Start a new conversation if an existing agent has cached its tools. Each conversation gets separate tabs in the active Ego Lite profile. They can share signed-in sessions, and page content goes to the selected model. Choose a dedicated profile if needed.

Orkyn asks before opening a space and before each click or input. When Ego Lite hands control to you, complete the step in its window and select **Allow** in Orkyn to resume. **Deny** leaves control with you. Orkyn controls the original task tab and does not automatically follow pop-ups. If you quit Orkyn, change browsers or reset permissions, close any leftover tabs in Ego Lite.

### Browser design mode

In a workspace browser tab, choose the pointer with rays and click an element in the main page. The panel shows its position in the document, size, colors, spacing, font size and top-left radius. Try font size or corner radius changes on the page. Select another element, choose **Restore** or close the panel to undo the preview. The tool does not write these edits to project files.

Add a note and choose **Create agent draft**. Check the draft before sending it. The draft includes the note, structural selector, dimensions and style values. It omits the page address, page text, form values, element IDs and class names. Embedded frames and shadow DOM internals are outside this picker. A dynamic site can replace the selected element during preview.

Run `swift test --filter DesignInspectorTests` and `python3 scripts/check_design.py` with the self-test app to exercise WebKit, style restoration and the unsent draft.

### Interactive terminals

Open **+ → Terminal** for a shell rooted in the worktree. The terminal supports ANSI colors, cursor movement, screen redraws, alternate-screen programs such as Vim, Unicode input, resizing, scrollback and Ctrl+C. Switching tabs keeps the same terminal. Clearing the screen leaves the running command alone. Quitting the app ends interactive sessions.

### Git changes and review

Open a Git project and select **Changes** in the inspector. Use the branch menu to create a branch from the current checkout or switch to an existing local branch. Save editor drafts first. Switching to an existing branch requires a clean checkout.

- **+** stages the file on disk. **−** removes it from the index and preserves working edits. A file can appear in both groups. Commit uses the staged content only.
- Select a file to see its differences. **Side by side** shows before on the left and now on the right, with the changed words marked; **One column** suits narrow windows. The arrows jump between changes. The **…** menu shows the whole file or ignores changes in spaces. Pictures appear as before and now.
- **Read through all changes** lists every changed file in one tab, either since the last commit or for the **whole branch** compared with the main branch. Tick **Read** to fold a file; the water level shows how far you are. A file that changes afterwards opens again.
- Point at a line and select the comment icon to write a note. Notes collect at the bottom of the tab. **Hand to AI** puts them, with file, line and quoted code, into the message field of an open or new conversation. You check and send them. Notes are kept until you hand them over or quit.
- Open a conflicted file in the editor, resolve the markers, save and select **Mark resolved**. Complete the merge with a commit, even if keeping the current branch left the staged diff empty.
- Choose **Push**, select an existing remote and verify the branch and commit. This sends the selected commit to the same branch name without force. Local Git hooks, signing and existing Git authentication still apply.

Run `swift test --filter GitWorkbenchTests` for temporary repository tests, including push to a local bare remote. Run `./build_app.sh --selftest` and `python3 scripts/check_git_workbench.py` for light and dark screenshots.

### Find a task

Press **⇧⌘K** to search tasks, or choose **Tasks** in the **⌘K** command palette. Typing in the regular palette also includes task results. Use the arrow keys to select a result and press Return to open it.

- Search across loaded projects and worktrees by project, branch, agent, session title or state. Agent session text stays out of the task index. A running session appears once even when it also has saved history.
- Search recent Fleet runs by worker name, role or branch to open the parent run. Bot results include unfinished runs and the latest 100 runs. Selecting one highlights it in the Bot log.
- **Needs You** separates requests that require a decision from Claude tasks waiting for credit. Open the session to inspect its progress or manage accounts from the credit section. Opening a task leaves its approval and retry state unchanged.

Run `swift test --filter TaskNavigationTests` and, with the self-test app built, `python3 scripts/check_task_search.py` to check search results and pending tasks in an isolated workspace.

### Linear in the workspace

Open **+ → Linear** in a folder or Git worktree. Enter a personal API key from [Linear Security & access](https://linear.app/settings/account/security) with read access to the intended teams. Orkyn verifies the first list request before saving the key in this Mac’s Keychain. Linear tabs share one account and list. Disconnect from the tab menu to remove the key. Local sessions and their issue references remain.

Switch between **Assigned to me** and **All issues**. The [Linear GraphQL client](https://linear.app/developers/graphql) reads 25 issues per page, most recently updated first. Filter the current page by issue number, title, team, project, state or assignee. Use the Linear link to make changes on the website. Orkyn does not post comments or change status.

**Create agent draft** opens an unsent prompt in the selected checkout. Review it before submitting to Claude Code, Codex or Gemini CLI. The local database links the issue ID and identifier to the agent session. Find it with **⇧⌘K** and the issue number, or open **Linked sessions** in Linear. Unsent edits stay in memory. Opening an empty linked session from the issue rebuilds the draft from the loaded issue.

Run `swift test --filter LinearTests` and `python3 scripts/check_linear.py` after building the self-test app. These checks use fixture data without a real Linear account.

### GitHub in the workspace

Add a GitHub.com remote to a Git project, install [GitHub CLI](https://cli.github.com/) and sign in with `gh auth login`. In Orkyn choose **+ → GitHub** or open **Changes → GitHub**. The tab uses [gh api](https://cli.github.com/manual/gh_api) with your local CLI account. Opening the tab reads GitHub data. The repository picker uses fetch remotes, prefers `origin` and collapses duplicates.

- **PR** shows the branch pair, head commit, checks, discussions, reviews and file patches. Expand a file to read its patch. Open local code from a current right-side comment when the commit matches and the file is unchanged.
- **Issues** lists issues separately from pull requests. The filter searches the current 25-item page. Include closed items to look up resolved work.
- **CI** lists Actions runs and their jobs. Failed steps are shown where available. Active checks in the selected detail refresh every 45 seconds while visible. Use refresh to discover new runs and the GitHub link to open full logs. Detail responses show at most 100 records of each type.
- **Review draft** prepares a new local agent draft from a bounded excerpt of GitHub content. Review the draft before sending it to the provider. **Fix in worktree** creates a child checkout from your local commit. The PR or run revision must match the checkout. For issues the current commit is the base. Local uncommitted edits are excluded. Review the request in **Needs You**. After approval, normal queue, cancellation and managed Claude credit recovery apply. A repair does not automatically publish its result.
- **New draft PR** uses a branch already pushed to the same repository under the same name. Enter a base branch and verify the account and destination. **Review or comment** lets you comment, approve or request changes on another author's open, ready PR. Reviews target the displayed commit. Issues, drafts and your own PRs only offer comments. **Watch this PR** checks once a minute while Orkyn is running and stops on merge or closure. Manage tracked PRs from the bell menu. This is a snapshot monitor and can miss intermediate changes or replies in existing threads. Publishing requires confirmation. When the result is uncertain, check GitHub before submitting again.

GitHub Enterprise hosts and cross-repository draft creation are outside this workflow. The app does not fetch arbitrary fork code. Remote access depends on your CLI account and repository permissions. Run `swift test --filter GitHubTests` and, with the self-test app built, `python3 scripts/check_github.py` for offline coverage using a temporary remote and a simulated CLI.

### Claude accounts and credit fallback

Open **Settings → Provider accounts → Claude** or the accounts button in a Claude Code conversation.

1. Choose **Add account** and enter an Anthropic API key you are authorized to use. For subscription sign-in use the official CLI and keep managed routing off. Existing login tokens are never used by the managed router. An enabled legacy token blocks managed Claude Code requests until you explicitly disable or remove that entry. Disabling retains its Keychain entry.
2. Enable the accounts you want to use. The **…** menu can move any account to the front or remove its Keychain entry. Turn on **Use these accounts for Claude Code** for managed native Claude turns, Fleet workers, Claude CLI Bots and new interactive Claude handoffs. With this off, existing CLI authentication continues unchanged.
3. Optionally enable the separate cloud chat switch. Only API keys participate and only for an existing Anthropic provider using `https://api.anthropic.com/v1`. Claude Code login tokens never participate in cloud chat. Custom gateways and other providers keep their existing credentials.
4. Enable **Use the next API key when credit runs out** only if you consent to sending the request and its context to each eligible account and charging it for work. The three switches start off. macOS may ask you to allow Keychain access for the app or the bundled helper.

A confirmed insufficient-credit rejection marks the entry as depleted. With automatic switching enabled, Orkyn tries each eligible account once per attempt in priority order. API keys from one organization may share a balance.

When a key runs out after the turn already did work, Orkyn keeps that progress and continues the same Claude session on the next key with `--resume` and a short instruction to pick up where it stopped. It never restarts the request from scratch. If every key is out, the conversation shows a follow-up turn waiting for credit; background Bots remember the session and resume it the same way. Without a session ID, or with automatic switching off, the turn stops with its progress kept. Send “continue” after adding credit.

If all accounts run out of credit, managed Claude Code turns, Fleet workers and background Claude Bots keep their original job in SQLite and release the worker slot. Each rejected account becomes eligible for that job again after 15 minutes. The original request tests availability and can incur charges when accepted. Orkyn makes no separate balance request. Add a funded account or select **Reactivate** after refilling to resume on the next queue check. You can stop a waiting job. Disabling managed routing or automatic switching suspends automatic resumption.

Keep Orkyn open or run the background scheduler (`toolula runtime watch` or `toolula serve --execute-schedules`). With both closed, the next scheduler start picks up waiting jobs. Regular cloud chat requires a new request after exhausting the list.

Orkyn does not replay a turn on a login error, on a rate limit, or on an ambiguous failure. Interactive Claude terminals pick an account at launch and keep it until exit. Shell commands typed manually retain their shell environment. Changes to the switches affect future launches. Orkyn stores the credentials in the local Keychain and passes the selected credential to Claude Code via its environment. Trust the CLI, project and hooks before use. Account names, priority and availability are saved in SQLite. Avoid putting private information in account names.

### Codex identities and quota switching

**Settings → Provider accounts → Codex** registers extra Codex logins. Each identity has its own `CODEX_HOME`; the Codex CLI owns authentication. Choose which identity runs Codex Bots.

Turn on **Switch automatically and continue the task** to let Orkyn move work between identities. It applies to Codex Bots and native Codex sessions:

- Before each turn, Orkyn reads each identity's own Codex usage. If the current one has reached the 5-hour limit (90% by default) or weekly limit (98%), the turn runs on the next identity with quota left. Identities without readings are used after those known to have quota.
- If Codex reports `usage_limit_exceeded` mid-turn, Orkyn marks the identity until its window resets, clones the thread into the next identity's home and finishes the same turn there with `resume`. The clone is copy-on-write on APFS and leaves the original untouched.
- A thread whose context is above the resume limit (50K tokens by default) continues from a locally built handoff brief in a new thread instead. Replaying the whole thread on an account without its prompt cache costs far more input tokens. The brief calls no model.

If the next identity cannot resume the moved thread, Orkyn retries once from a brief. If every identity is out, the turn stops with its progress kept. The pod's quota steward judges scheduled runs by the selected identity and does not hold a run that already switched. [Integration check](scripts/check_codex_switching.py) uses the real Codex CLI with two local model fixtures.

### Gemini accounts

**Settings → Provider accounts → Gemini** adds named Gemini CLI logins, each with its own `GEMINI_CLI_HOME` (Gemini CLI 0.68 or later). **Add and sign in in Terminal** opens Terminal with that home; choose Google sign-in there. Native Gemini sessions, terminals and Gemini Bots use the selected login. A quota error marks the login for an hour and continues the turn on the next login from a local brief, because Gemini sessions stay in the home that created them.

### Handoff between assistants

**Settings → Cross-assistant relay** is off by default. When on, and every account of one assistant is out of quota (all Claude keys, all Codex identities, all Gemini logins), Orkyn builds a brief locally and continues in a new session with the next installed assistant in your order. The original conversation links to it. Background Bots continue in the same run. The receiving CLI uses its own sign-in; managed Claude keys are not charged by a Bot handoff. Fleet has a separate per-plan **Failover** setting. You can also hand off an idle supervisor task manually from its session header.

### Supervisor plans and isolated workers

Select a Git worktree with a committed branch and open **Fleet → Supervisor**. Describe the goal and choose a configured Orkyn chat model. **Generate plan** sends the goal and planning instructions to this model without tools, repository contents or chat history. A cloud model can receive the goal and charge for the request. The supervisor proposes 1–6 tasks with roles, acceptance criteria and dependencies. Orkyn rejects invalid or cyclic plans. A successful response saves one draft per parent worktree. Editing and saving the plan replaces that draft. Generating again replaces it only after validation.

Select a signed-in Claude Code, Codex or Gemini CLI as the worker for this plan. Confirm the first batch after reviewing it. Each ready task gets its own Git worktree at the parent’s committed HEAD, a dedicated native Chat session and the shared task list. Uncommitted parent edits stay in the parent checkout. These CLI sessions use the selected CLI’s own account and permissions. Up to two tasks can run at once across the native queue. **Go → Needs You** shows runtime approvals.

Inspect each diff and use **Adopt** to merge the task into its parent. Each merge needs your confirmation. New plans enable **Start ready tasks automatically after I merge prerequisites** by default. You can turn it off before dispatch or while a run is in progress. This pauses future dispatches and leaves existing workers running. Older plans stay manual. In manual mode use **Start next tasks** after reviewing the newly eligible tasks. The **Manual** tab still supports racing alternatives and specifying individual assignments.

Orkyn records the approved parent commit and the final assistant reply from the accepted turn (up to 1,800 characters). Dependent workers receive these handoffs with their assignment. A recorded commit must still be in the parent history. A legacy merge without a recorded commit requires manual continuation. A checkout or launch error pauses automatic dispatch until you retry or switch to manual mode. For a failed worker, reopen its checkout and continue the chat after reviewing partial edits. Discarding a prerequisite blocks its dependents. Replan the remaining work if needed.

The app, a local **fleet adopt** command and the background watcher can pick up saved continuations. A completed worker alone cannot trigger a merge. With the app closed you can still inspect branches and explicitly merge a reviewed worker with `toolula fleet adopt --worker <worker-id>`.

#### Usage and budget

In **Fleet → Supervisor**, open **Edit budget** on the draft or on a running plan. The supervisor may suggest a token allowance. The suggestion has no effect until you apply and save it. Blank limits leave the plan uncapped. The budget covers the saved planning response, native worker turns, follow-ups, automatic repairs and independent reviews. Expand **Usage and budget** for the breakdown. The acceptance report includes totals and a per-worker ledger summary. Earlier drafts, manual fleets and separate terminal activity are outside the meter.

The meter uses reported token counts where available. Otherwise it approximates one token per three UTF-8 bytes of visible input and output. Hidden context and tool traffic can make this inaccurate. Reported USD costs take precedence. Enter a blended USD rate per million tokens to estimate all unpriced requests, including past ones. A dollar limit requires this rate. No live pricing feed or billing API is used.

On reaching either limit, Orkyn pauses new dispatches, queued turns (including repairs) and independent reviews for that plan. Local Git checks, tests and manual adoption remain available. Running CLI turns and model requests may finish and exceed the limit. The limit controls admission to new work and cannot guarantee a provider invoice. Raising or clearing the limit resumes eligible work. Reviews require the app to be running.

```sh
toolula fleet budget --run <run-id> --json
toolula fleet budget --run <run-id> --tokens 100000 --usd 2 --rate 5
toolula fleet budget --run <run-id> --tokens off --usd off
toolula fleet report --run <run-id> --json
```

#### Pre-merge checks

New supervisor plans preview Git integration by default. Under **Pre-merge checks** you can select the project test command, independent review, or both. These settings are saved with the plan. Automatic repairs are off by default. The project markers suggest a command. The model cannot provide a shell command for this step.

- **Git** uses a private index and `git merge-tree --write-tree` to preview the worker’s committed changes and current files against the parent. A conflict blocks adoption before a commit is made. The preview needs a Git version supporting this merge-tree mode.
- **Integration tests** run against a temporary export of that merged tree. Select SwiftPM, npm, Go, Cargo, unittest or pytest. Dependencies must be available locally. There is no installation step or Git metadata in the export. Tests execute repository code with the local user's permissions. Only enable tests on trusted projects. The temporary directory separates build products from your worktrees and does not sandbox the test process. The timeout is ten minutes. The report retains the final 6,000 bytes of command output.
- **Automatic repair** can send a failed test log back to the original worker once per task. It resumes the same native session, keeps its approval settings and runs checks again. A repeated failure, conflict or invalid review requires attention. A failed launch or missing test suite is not evidence that the project passes.
- **Independent review** uses a fresh, tool-free request to the plan's original supervisor model. It receives the goal, assignment, acceptance criteria, integration diff and selected test evidence. Enabling this can send source code and logs to a cloud provider. Keep secrets out of the checkout and logs. A binary diff, a diff over 48,000 bytes, a malformed reply or a request for changes blocks approval. The reviewer runs while Orkyn is open. Checks awaiting review can continue when the app reopens. If a checking process exits during a check, use **Recheck**.
- **Adoption** remains manual. Orkyn compares the worker revision, exported contents and parent commit to the checked snapshot. After adopting a sibling, remaining candidates need fresh evidence against the new parent. This can cause additional model calls. If the code changes externally, use **Recheck** on the worker card before adopting.

**Acceptance report** lists each task's criteria, worker status, merge commit, checks and review history. A Git-only pass does not imply tests ran. View the report from Fleet or export it with the CLI. The check command reruns a worker’s saved verification settings. Read the resulting state, including `awaitingReview` if a model verdict is pending.

```sh
"$cli" fleet check --worker "$worker_id" --json
"$cli" fleet report --run "$run_id" --json
```

#### Project memory and automatic progress

[中文交接指南](docs/AGENT_HANDOFF.md)

Use the book button in a native coding conversation or **Project memory** in the planner to record conventions, decisions and verification commands. All worktrees of the same registered project share this document. It starts empty. New native coding turns, including Fleet workers and their replacements, share the saved text with the selected assistant. Planner requests, Bots and duty shifts do not receive it through this feature. Avoid secrets. Saving requires the current revision, and you can load a previous version into your draft. Limits are 4,096 characters, 16 KiB and 20 versions.

A submitted turn uses the version selected at submission only if it is still current at launch. Changing or clearing the document while a turn waits for approval suppresses that attachment. Clearing removes its version history. It cannot recall copies already sent to a provider or included in an existing approval preview. The runtime treats the text as reference material and never promotes transcripts into project memory automatically.

From a registered worktree, read the current revision before replacing the document. These examples assume a new document.

```sh
toolula project memory --json
printf '%s' 'Keep public names stable. Run swift test before review.' | toolula project memory --save --revision 0
toolula project memory --clear --revision 1
```

Open **Automatic progress** in the conversation header or run `toolula runtime agent-progress --session UUID --json` for the latest 30 observations. The runtime updates one record per turn as events arrive, including a bounded reply excerpt, reported file edits, tool outcomes and interruption state. Records omit raw tool output. A process can exit before it reports a change. Check the actual diff and tests even when the assistant replied successfully. An interrupted or failed turn can supply context for a follow-up. Stopped or failed turns still hold queued messages until you release them.

#### Hand off a supervisor task

Open the worker’s conversation and use the arrow in its header to choose another assistant. Review the draft, then send it. The first successful submission moves the worker to the new session and leaves a link in the old one. The branch, worktree, budget, approval requirement and acceptance criteria stay with the task. Opening a draft leaves ownership unchanged. Finish or remove queued messages first. If another agent takes over or the source conversation or checkpoint changes, reopen the current worker and prepare a fresh draft.

From the worker checkout, use the bundled CLI path shown in the assignment. Read the current assignment and evidence before resuming. After each milestone or blocker, save a cumulative update with the revision you read. Start at zero if there is no `current.lastCheckpoint`.

```sh
toolula fleet context --json
toolula fleet checkpoint --revision 0 --done 'Added the photo index in Index.swift' \
  --verification 'Duplicate import test fails' --blocker 'Existing rows have no ID' \
  --next 'Backfill IDs and rerun the duplicate import test'
```

Each field takes up to 1,024 UTF-8 bytes. Omit `--blocker` when resolved. If a revision conflicts, read the current context and reconcile the reports before writing again. The active plan shows the latest update. **Acceptance report** and `fleet report --run ID --json` show previous revisions, newest first.

The runtime prompts workers to save updates. A worker that stops before saving can leave an incomplete record. Check the actual branch and test results. Agent reports cannot approve a merge or release a dependency. Dependent tasks receive the latest checkpoints, recorded commits, final summaries and check results along their dependency chain. Directed notes go only to their recipient. The model may see this information, so keep secrets out of reports and notes.

**Failover** defaults to off. Pick a backup in the draft or active plan. The CLI can show or change an active plan’s setting.

```sh
toolula fleet backup --run ID
toolula fleet backup --run ID --provider claude
toolula fleet backup --run ID --provider off
```

If the runtime detects a dead helper, an unavailable or unexpectedly terminated CLI, or exhausted quota, it can transfer each worker once to the configured backup. Managed Claude credit waiting takes precedence when enabled. The replacement uses the same checkout and receives its assignment, acceptance criteria, recent progress, checkpoint, dependency evidence and directed notes. Check **Team activity** for the outcome. Both turns count against the plan budget. The original conversation links to the replacement. Existing approval requirements still apply.

Cancellation, a tool permission request, an unresolved tool result, queued user input, a paused budget or the global stop can prevent automatic transfer. A live but unresponsive helper is left alone. Check the workspace yourself in these cases. Changing the backup affects future transfers. Stop an already submitted replacement from its conversation.

#### Team notes

From a supervisor worker checkout, use the bundled CLI path supplied in its prompt. For example, task 1 can send a short message to task 3 before that checkout exists.

```sh
toolula fleet send --to 3 --body 'Search returns an empty list for duplicate files.'
toolula fleet inbox --json
```

The current checkout identifies the sender and plan. Task numbers refer to the current plan. A new task receives excerpts of the eight most recent notes addressed to it (up to 800 characters each). Running workers can read their full inbox on demand. Sending a note does not interrupt an active turn or start another one. The plan’s **Team activity** section shows messages and merge receipts. Notes and summaries are stored locally, visible to the local user and can reach the selected model provider. Keep credentials and private data out of them. These are coordination tools for a trusted local user. Provider sandboxes and approval settings may limit CLI access.

Inspect a draft or an active plan locally. These commands do not launch workers.

```sh
cli="$PWD/build/Orkyn.app/Contents/MacOS/toolula"
"$cli" fleet plan --worktree "path:$PWD" --json
"$cli" fleet list
"$cli" fleet plan --run "$run_id"
"$cli" fleet workers --run "$run_id"
```

For an isolated end-to-end check, run `./build_app.sh --selftest` then `python3 scripts/check_fleet_plan.py`. Add `--failover`, `--failover quota` or `--failover empty` to simulate a CLI crash, quota exhausted mid-turn or no credit at the start. A scripted Claude process checks the handoff and finishes the task. The test uses a loopback model fixture, a scripted Codex process and a real disposable Git repository. It checks draft restoration, parallel dispatch, two-way notes, checkpoint revision conflicts and scoped handoffs, a real failing unittest, a single scripted repair, automatic retesting, isolated model review, reviewed merges, and automatic continuation with the GUI closed. UI captures go to `build/fleet-check`.

### Detached Chat turns

Orkyn runs up to six native Chat turns in distinct worktrees by default. You can set the limit from one to twelve. Additional turns wait in the local database. Native Chat and background CLI Bots share checkout occupancy checks across their two queues. A blocked job can start when the previous worker releases that directory, even with Orkyn closed. Interactive terminals and unrelated editors are outside those queues.

Use a registered checkout and an installed provider (`claude`, `codex` or `gemini`). The submit command accepts a prompt on standard input or via `--prompt`. The internal `runtime agent-drain` helper starts automatically.

```sh
cli="$PWD/build/Orkyn.app/Contents/MacOS/toolula"
session=$(printf '%s' 'Review the test suite' | "$cli" runtime agent-submit --provider codex --worktree "path:$PWD")
"$cli" runtime agent-status --json
"$cli" runtime agent-status --session "$session" --json
# After a completed turn, use the same provider, worktree and session to continue.
printf '%s' 'Summarize the failures' | "$cli" runtime agent-submit --provider codex --worktree "path:$PWD" --session "$session"
# To stop a running or queued turn
"$cli" runtime agent-cancel --session "$session"
```

Orkyn, `runtime watch` and `serve --execute-schedules` can pick up queued turns. When a worker dies, recovery marks the turn interrupted. Review partial edits before resubmitting. The **Go → Needs You** menu collects Orkyn tool approvals, automation requests, pending Bot triggers and Fleet messages requiring attention.

### Reviewing background actions

Turn on **Confirm before running** in a native Chat session or add `--require-approval` to `runtime agent-submit`. This is optional and applies to subsequent submissions in that session. Orkyn stores the prompt and checkout before starting a worker. Open **Go → Needs You** to allow or decline the request. A pending submission holds no worker slot.

During a native Chat turn, **Go → Needs You** shows the proposed action. The worker keeps the checkout reserved while it waits. Closing Orkyn leaves the request available to other local clients. Stopping the task, losing its worker or receiving a withdrawal invalidates it.

| Provider | Required interface | What Orkyn can approve |
| --- | --- | --- |
| Claude Code | Stream JSON input and output with stdio permission prompts | One tool call at a time. Questions and plans requiring a personal answer need Terminal. |
| Codex | App Server over stdio with a human reviewer | A command or a file change once. A separate permission grant is limited to the current turn. Orkyn lists affected paths before file diffs. |
| Gemini CLI | ACP with session loading and default approval mode | A single tool call, using a unique `allow_once` option offered by the CLI. An option to always allow cannot substitute for it. |

Orkyn sends no approval for an unsupported form. Continue interactively in Terminal if a provider requests input that the card cannot represent. Native Chat and command-line continuation use the same local session UUID. A live interactive terminal owns its session until it exits. Background CLI Bots continue to use their separate batch commands.

```sh
"$cli" runtime agent-requests --json
# Choose one action and supply the request UUID, not the session UUID.
"$cli" runtime agent-approve --request "$request"
"$cli" runtime agent-reject --request "$request"
```

The local database contains prompts and pending tool inputs, which can include sensitive content. The approval commands are intended for the local user who owns the database. They are separate from the webhook API.

Orkyn implements tool approval with [Codex App Server](https://developers.openai.com/codex/app-server/), [Claude permissions](https://code.claude.com/docs/en/agent-sdk/permissions) and [ACP tool calls](https://agentclientprotocol.com/protocol/tool-calls). Display filtering follows [ECMA-48](https://ecma-international.org/publications-and-standards/standards/ecma-48/). Original input is retained for the provider. A Codex grant lasts one turn. ACP requires an unambiguous single-use choice.

Run the lifecycle checks with a scripted CLI in a temporary directory. The second check restarts an isolated copy of the self-test app and captures its windows in `build/runtime-check`.

```sh
swift build
python3 scripts/check_agent_runtime.py --cli .build/debug/toolula
./build_app.sh --selftest
python3 scripts/check_agent_runtime.py --app build/selftest/Orkyn.app
```

These optional checks run installed CLI binaries in isolated homes against loopback model fixtures. They use no cloud accounts. The approval checks exercise a file write inside the temporary checkout, reopen the self-test app twice while a request is pending, and verify that the next turn resumes the same provider session. Run the Gemini check with the Gemini CLI and Node on PATH.

```sh
python3 scripts/check_claude_approvals.py --app build/selftest/Orkyn.app
python3 scripts/check_codex_session.py
python3 scripts/check_native_reviews.py --provider codex --app build/selftest/Orkyn.app
python3 scripts/check_native_reviews.py --provider gemini --app build/selftest/Orkyn.app
```

## Bot memory

Open **Bots → Memory** on a Bot card. Choose a document and save it with **⌘S**. Each document has its own draft. A dot marks unsaved changes. If another process edits the same file, copy your draft before reloading. **Open memory folder** opens the same files in Finder.

- **SOUL.md** adds responsibilities, preferences and boundaries to the Bot’s existing instructions.
- **MEMORY.md** holds project conventions and decisions you want the Bot to remember.
- **Run log** keeps the last 12 summaries in SQLite. They still accompany the next task. Choose **Add to draft** to keep an entry in MEMORY.md, review it and save. Bot output never automatically replaces either Markdown document.

The app and the detached worker read both files when preparing a new task. An approved background job keeps its original prompt through queueing, retries and credit waits. Editing the files affects subsequent new requests. A pending webhook still requires approval. The selected model can receive the documents, journal and task together. Keep secrets out of them.

The files live under `~/Toolula/Data/Bots/`, scoped by Bot ID, assigned project and configured worktree. A rename keeps the same files. Rebinding switches to a separate pair and journal. Temporary child checkouts share their parent Bot’s configured memory. **A Bot without a project binding uses one shared memory across the projects it visits.** Bind it to a project for isolation. Removing a Bot leaves its Markdown files on disk.

Each file accepts up to 16 KiB of UTF-8 text with consistent line endings. New files start empty. A missing file is recreated on access. An unreadable or malformed file blocks that Bot’s new request. For scheduled background jobs, check the failed run and mailbox, repair the file, then submit a new request.

Use the local CLI to print the directory, read a document or replace it from standard input. The final example replaces all of MEMORY.md.

```sh
toolula bots memory --bot Checker
toolula bots memory --bot Checker --file SOUL.md
toolula bots memory --bot Checker --file MEMORY.md --write < reviewed-notes.md
```

Run `swift test --filter 'BotMemory|DaemonBotTests|BotRuntimeTests'` to check upgrades, isolation, stale writes and retry behavior. After building both app variants, run `python3 scripts/check_bot_memory.py` to verify CLI edits, light and dark views and detached execution with a local test runner in a temporary home.

## Bot delegation

A supervisor Bot can hand independent follow-up tasks to other CLI Bots in the same project. Open **Task delegation** from the menu on the supervisor's Bot card and check the teammates it may use. Only enabled CLI Bots bound to the same project appear in the list.

When a teammate list exists, the supervisor's next task includes the roster and a short protocol. At the end of a successful run it may propose up to four tasks, one per teammate, each up to 1536 bytes. Orkyn records each proposal as a request that needs your approval. Model output never starts a job by itself. Repeated proposals for the same teammate in one run are ignored.

The **Delegation report** groups proposals by supervisor run and shows that run's summary at the top. Choose **Run in background** or **Deny** for each assignment. The recipient receives only the task text, together with its own instructions, memory and permissions. The supervisor's prompt and memory are not sent. Orkyn checks the team setting, project binding and memory scope again at approval, at retry and when the worker claims the job. Removing a teammate or disabling either Bot stops pending work. When an assignment finishes, its result is posted once to the supervisor's mailbox. The group shows **Ready for review** when every assignment has finished or been rejected.

```sh
toolula bots team --bot PhotoShelf --allow bot_b254d425
toolula bots team --bot PhotoShelf --remove bot_b254d425
toolula bots report --run brun_d6af1e45
toolula runtime approve --run <assignment run>
toolula runtime reject --run <assignment run>
```

Run `swift test --filter BotRuntimeTests` for authorization, duplicates and restart recovery. After building both app variants, run `python3 scripts/check_bot_delegation.py` to drive a supervisor and two teammates through a local stand-in for Codex, approve one task, reject the other, and capture light and dark views in `build/bot-delegation-check/`.

## GitHub comment triggers

Let selected GitHub accounts request work from a Bot by commenting on an issue or pull request. The comment only creates a request. You approve it locally, and the reply goes back to the same thread after you review it.

1. Bind a CLI Bot to a project and add a **github** connector whose target is the repository, for example `octo/photoshelf`.
2. On the Bots board choose **GitHub triggers**, enter the repository and the GitHub logins allowed to send commands, and choose **Add**. Orkyn creates a webhook secret. You can copy it from the repository menu if needed.
3. With an authenticated GitHub CLI, enable **Automatically fetch new comments**. The first successful sync skips existing comments. Orkyn then polls once a minute while running and saves its cursor across restarts. Edited comments are ignored. Only the comment, author and link are available from this feed. A backlog spanning ten full pages without a known comment stops the cursor from advancing. Check the repository before resetting the baseline by toggling polling off and on.
4. Alternatively, with the gateway running, open **Advanced · Webhook forwarding**, choose **Copy command** and run it in a terminal. It uses the [gh webhook](https://docs.github.com/en/webhooks/testing-and-troubleshooting-webhooks/using-the-github-cli-to-forward-webhooks-for-testing) extension (`gh extension install cli/gh-webhook`), which needs admin access to the repository. It receives `issue_comment` events from GitHub and replays them to the local gateway, so the gateway never needs a public address. GitHub describes this forwarding as a testing tool. The webhook exists only while the command runs, and comments made while it is stopped are not replayed.
5. Comment `/orkyn check duplicate imports and add tests`. When several Bots are bound, start with a Bot name or ID: `/orkyn PhotoShelf Fixer: …`.

Once a trigger exists, every incoming GitHub webhook for that repository needs a valid `X-Hub-Signature-256`. Unsigned or forged requests, repeated delivery IDs, accounts outside the list and comments that don't start with the command never create a request. Each comment creates at most one request per Bot. The request appears in **Needs You** with the comment's author and link. The Bot receives the link, task and, for webhooks, the issue title. The prompt marks them as untrusted input, and the Bot uses its own instructions, memory and permissions. Orkyn checks the trigger, the account list and the Bot's connector again at approval, at retry and before the job starts. Removing an account or the connector withdraws pending work.

When the run finishes or fails, Needs You shows the reply draft. **Publish to GitHub** posts it as one issue comment through your `gh` account. **Dismiss** drops it. If Orkyn can't confirm whether GitHub accepted the comment, check the thread before choosing **Checked, publish again**. Turn on **Publish replies automatically** for a repository only if you accept unreviewed Bot output in that thread. Rejected or cancelled requests never get a reply.

The secret is stored in the local SQLite database under `~/Toolula/Data`, not in the Keychain, so the standalone gateway can verify events without a prompt. **Rotate secret** issues a new one. Update the webhook after rotating.

```sh
toolula github trigger --repo octo/photoshelf --allow alice,bob     # prints a new secret once
toolula github trigger --repo octo/photoshelf --auto-reply off --rotate
toolula github triggers
toolula github replies
toolula github reply --run brun_1a2b3c4d            # read the draft
toolula github reply --run brun_1a2b3c4d --post     # or --dismiss
```

Run `swift test --filter GitHubTriggerTests` for signatures, replay, allowlists, revocation, retries and reply states. After building both app variants, run `python3 scripts/check_github_trigger.py`. It signs comments the way GitHub does and sends them to a gateway in a temporary home. A local stand-in for Codex runs the Bot, and a stand-in `gh` records the published reply. The script captures light and dark views in `build/github-trigger-check/` and never contacts GitHub.

## Work from a Feishu chat

On the Bots board choose **Work from chats → Feishu** and scan the QR code with Feishu on your phone. Confirming creates a bot named Orkyn in your own Feishu, through Feishu's official app registration. You type no IDs and no keys.

1. Send Orkyn a message in Feishu, or add it to a group and @mention it.
2. The message appears under **Work from chats**. Choose which Bot takes it and select **Allow**.
3. From then on that person can hand over work from that chat, without a command word. You still confirm each task in **Needs You**, and check each reply before it goes back, unless you choose **Reply when done** for the chat.

Orkyn keeps one outgoing connection to Feishu, so it needs no public address, and messages don't pass through any Toolula server. The bot can read messages sent to it, reply and react to them, and see group names and members. It ignores pictures and files. Your Mac must be awake with Orkyn running; Orkyn does not fetch messages it missed.

Some companies require approval by an administrator. To use your own app instead, enter its App ID and App Secret under **Use an app you made yourself**. Accounts on Lark, the service outside China, are recognised during the scan. **Disconnect** removes the key from the Keychain; delete the bot itself on the Feishu Open Platform.

`swift test --filter FeishuTests` covers the connection format, messages, replies, registration and access. With `ORKYN_LIVE_TASKS=1` it also asks the real servers for a code and checks that they refuse a made-up app.

## Slack, Discord and Linear triggers

Let selected members of a Slack or Discord channel, or of a Linear team, request work from a Bot. As with GitHub, a message only creates a request: you approve it locally, and the reply goes back to the message's thread after you review it.

Orkyn opens an outbound connection to each service (Slack Socket Mode and the Discord Gateway) and polls Linear for new issue comments every 30 seconds, so the gateway never needs a public address. The connection runs while the Orkyn app or `toolula serve` hosts the gateway, and only when a token is saved. Linear also needs at least one team. Orkyn drops messages that are not requests. Slack and Discord messages sent while it is offline are not replayed. For Linear, comments from the 10 minutes before the gateway starts are checked.

1. Create the bot.
   - **Slack:** **Create** under **Work from chats → Slack** opens Slack with name, permissions and events filled in. To do it by hand, at [api.slack.com/apps](https://api.slack.com/apps) turn on Socket Mode and create an App-Level Token with `connections:write`. Under Event Subscriptions subscribe to `message.channels`, plus `message.groups` for private channels. Give the bot token `chat:write` and `channels:history` (`groups:history` for private channels), install the app and add it to the channel.
   - **Discord:** in the [Developer Portal](https://discord.com/developers/applications) turn on **Message Content Intent** on the Bot page and reset the token. Once connected, **Invite to server** adds the bot with the permissions it needs: View Channels, Send Messages and Read Message History.
   - **Linear:** create a personal API key under Settings → Security & access → API keys. Orkyn shares it with the Linear inbox, and replies are posted as you.
2. On the Bots board choose **Work from chats** and the service, paste the token(s) and choose **Connect**.
3. **Slack and Discord:** send `!orkyn` and a task in a channel the bot is in. The message appears in Orkyn. Choose a Bot that has a project and a coding agent, and select **Allow**. **Add by ID** takes channel and member IDs instead. **Linear:** enter the team key, such as `ENG`, the email addresses of the people who may ask, and the Bot.
4. From then on, in the channel, or in a comment on an issue of that team, send `!orkyn check duplicate imports and add tests`. For Linear the Bot also gets the issue ID and title as context. When several Bots are bound, start with a Bot name or ID: `!orkyn PhotoShelf Fixer: …`.

Messages from bots, edits, messages without the command and members outside the list never create a request. Each message creates at most one request per Bot, and a channel holds at most 20 unapproved requests. Requests appear in **Needs You** with the author and an excerpt. The prompt marks the text as untrusted input. Orkyn checks the channel, the member list and the Bot's connector again at approval, at retry and before the job starts. A configured channel or team refuses requests sent to the local `/v1/webhooks/slack`, `/v1/webhooks/discord` or `/v1/webhooks/linear` endpoint, so only the authenticated connection can create them.

When the run finishes or fails, Needs You shows the reply draft. **Reply in thread** posts it once, in the same thread as the request. In Slack it is a thread reply. In Discord it replies to the original message, with mentions disabled. In Linear it is a reply in the comment's thread. If Orkyn can't confirm the post, check the channel before choosing **Checked, publish again**. **Reply when done** per channel skips the review, so choose it only if you accept unreviewed Bot output there.

Tokens are stored in the login Keychain: service `com.toolula.orkyn.chat`, and for the Linear key the inbox's `com.toolula.ai.linear`. `toolula chat connect` reads them from standard input so they don't appear in the process list or shell history.

```sh
printf '%s\n%s\n' "$SLACK_APP_TOKEN" "$SLACK_BOT_TOKEN" | toolula chat connect --platform slack
toolula chat trigger --platform slack --channel C0123ABCD --label photos --allow U0123ABCD,U0456EFGH
toolula chat trigger --platform discord --channel 223456789012345678 --allow 123456789012345678
printf '%s\n' "$LINEAR_API_KEY" | toolula chat connect --platform linear
toolula chat trigger --platform linear --channel ENG --allow alice@example.com
toolula chat status
toolula chat replies
toolula chat reply --run brun_1a2b3c4d --post     # or --dismiss
toolula chat disconnect --platform discord
```

Run `swift test --filter ChatTriggerTests` for member lists, commands, revocation, retries, reply states, the Slack and Discord frame parsers and the Linear comment parser and query. After building both app variants, run `python3 scripts/check_chat_trigger.py`. It uses a temporary home where tokens go to a local file, the gateway stays offline and replies are written to `chat-outbox.jsonl`. It feeds messages through the same checks with `toolula chat simulate`, runs the Bot with a stand-in Codex and captures light and dark views in `build/chat-trigger-check/`. It never contacts Slack, Discord or Linear.

## Remote workspaces and phone pairing

Open **Go → Remote & Devices** (⌥⌘R) or choose it in a worktree’s **+** menu.

* **Server** opens an interactive SSH terminal in the current worktree. Enter a host or choose a name from `~/.ssh/config`, optionally a port and an absolute remote path. Orkyn remembers the last target per worktree. OpenSSH handles authentication and host verification. Forward remote loopback ports to 127.0.0.1 on this Mac for the lifetime of the SSH session. The remote panel includes files, an editor, Git and commands. The local Agent keeps its original working directory. On Linux, **Run in background** starts one bounded job per account and directory. Reconnect to see its exit status and the first 64 KiB of output. Remove the finished record before starting another job. This requires nohup, setsid, timeout and flock.
* **Resident agent** queues jobs for a Linux account and workspace. Choose Bash or an installed remote coding CLI. Jobs run sequentially after disconnect. Stop drains the current job and preserves queued work. User-level systemd startup at login is optional on supported hosts. The queue retains 32 records, up to 64 KiB of output per job, with a 24-hour timeout. See [setup and acceptance](docs/ROADMAP.md).
* **Phone** shares one saved native Agent session, one live terminal, or both. Default access is read-only. Enabling control lets the phone submit turns, queue follow-ups, stop the displayed turn, approve or decline requests, enter commands and interrupt the selected terminal. A terminal can run arbitrary commands as its user. Only grant control to a trusted device. File access and Git access are separate opt-ins. Pair up to eight devices, issue read-only codes and adjust each device within the original sharing permissions. An open file follows changes automatically unless it has an unsaved draft.
* **Isolated workspace** is an additional opt-in for writable phone access to an ordinary Git agent session. Each grant may start one new worktree from the selected commit. The new task awaits approval on the Mac. The phone can check its status, while the original file and conversation permissions stay scoped to the shared worktree.
* **Simulators** lists available iOS runtimes and Android virtual devices, with start, screenshot and shutdown controls. Use Xcode and the Android SDK in `ANDROID_HOME`, `ANDROID_SDK_ROOT` or `~/Library/Android/sdk`. The list refreshes automatically. Enable **Touch controls** to tap and swipe on the Android preview. Home, Back and Recent apps are also available. Physical Android devices are excluded.

The phone connects through your own [Tailscale](https://tailscale.com/download) network. Install Tailscale on the Mac and the phone, sign in to the same account, choose **Show QR code** and scan it. The link pairs the phone by itself; the code in it is valid for two minutes and for one phone. While sharing, Orkyn runs `tailscale serve` for one random port, so nothing is published on the internet and your other Tailscale settings stay as they are. Tailscale may ask once to enable HTTPS certificates. This enters the Mac's name in the public certificate log.

Without Tailscale, choose **Without Tailscale** and forward **127.0.0.1:PORT** on the phone to **127.0.0.1:PORT** on the Mac in an SSH client, then open the displayed address and enter the code. The HTTP listener is loopback-only, separate from the local Bot gateway. Do not publish it over a network.

The mobile view shows the latest 60 entries (up to 6,000 characters each), the current approval details and recent terminal text. Actions carry a per-device sequence number. After disconnection the page reads the last accepted number before accepting another action. Revoke a device from the Mac to prevent further access. Sharing continues when the window closes and is shown in the status bar. Stopping it or quitting Orkyn invalidates all grants. The phone page follows the phone's language (Chinese, English or German).

Run `swift test --filter 'RemoteWorkspaceTests|RemotePageTests|TailscaleTests|SimulatorTests'`. For a real OpenSSH tunnel on loopback, run `uv run --no-project --with asyncssh python scripts/check_remote.py` after the test build. This creates a temporary SSH listener with fresh test keys and leaves system Remote Login settings unchanged.

## Workbench appearance and navigation

First launch offers a choice of adding a project, setting up local models or choosing themes. Reopen the guide with **⌥⌘/**. Open the command palette with **⌘K**, search tasks with **⇧⌘K**, review pending requests with **⌥⌘J**, and change the shortcuts under **Settings > Shortcuts**. If the new keys are taken, Orkyn says by what and can move them. General settings lists active light, dark and terminal themes and offers a reset for each.

Run `swift test --filter 'WorkbenchExperienceTests|WorkspaceLayoutTests|StorageLayoutTests'`, `python3 scripts/check_translations.py` and `python3 scripts/check_a11y.py`. For visual checks, set `ORKYN_PREVIEW_DIR` to an existing directory. Set `TOOLULA_TEST_HOME` to a separate empty directory and `ORKYN_TEST_MARKET=offline` to include offline market, account and remote window previews. The following macOS test runs two independent PTYs with repeated mobile requests, then reopens the database. Change the final argument to choose a duration in seconds.

```sh
swift build
mkdir -p build
swiftc -parse-as-library -I .build/debug scripts/check_remote_soak.swift .build/debug/ToolulaCore.o .build/debug/SwiftTerm.o -lsqlite3 -o build/remote-soak
/usr/bin/time -l build/remote-soak 120
```

## Plugin marketplace

Open **Bots → Plugin marketplace** or press **⌥⌘P**. The offline catalog includes 17 original packs with separate light and dark palettes for the UI and terminal. Import a local JSON theme, review both modes and choose Install. Manage installed themes in the Installed tab. Upgrades keep previous selections. The external catalog and its updates are no longer fetched.

See [Plugin SDK 1](docs/PLUGIN_SDK.md) for a theme example and a trusted local worker. After a debug build, run `python3 scripts/check_independent_runtime.py` with Node installed to check login selection using a fixture, status input and the worker example in an isolated home. Add `--app build/selftest/Orkyn.app` to verify the local bundle and its license files. Run `swift test --filter 'PluginMarketplaceTests|PluginThemesTests'` for local tests.

## Bot profiles and quota sources

**Settings → Provider accounts → Codex** runs [Codex CLI sign-in](https://developers.openai.com/codex/auth/) locally. Register a profile and explicitly select it for future Codex Bot launches, including queued jobs. The CLI owns its authentication state inside the profile home. Native chats, Fleet and interactive terminals keep their original authentication. The usage scanner shows the selected Bot profile's Codex logs. If a selected profile goes missing its Bot jobs fail rather than using another account.

```sh
toolula account login studio
toolula account list
toolula account use studio
toolula account use default
toolula account logout studio
```

Sign-out runs Codex logout for an inactive profile and unregisters it. It keeps local session history. Reusing the name reuses the same directory under `~/Toolula/BotProfiles`.

For default Claude Code subscription usage, optionally configure the official [status line](https://code.claude.com/docs/en/statusline) to run the bundled command. Preserve any existing status line by forwarding a copy of its JSON input from your own script. Orkyn never edits your CLI settings.

```json
{"statusLine":{"type":"command","command":"/Applications/Orkyn.app/Contents/MacOS/toolula account claude-status"}}
```

Orkyn keeps only window percentages and timing metadata in `~/Toolula/Cache/claude-status.json`. Use this feed for one default login only. Without current readings the scheduler does not assume a limit has been reached. Antigravity transcript statistics remain local, with no external quota feed.

## The pod

**New Bot** opens the pod: six ready-made members, each an ordinary Bot with a tuned role, schedule and workspace. You can still edit them after hiring.

| Member | Does | Runs |
| --- | --- | --- |
| Night Watch (orca) | Runs the full test suite nightly on an isolated branch and tries to fix failures | CLI, 02:00 |
| Reviewer (narwhal) | Reviews a PR when someone comments `/orkyn` | CLI, GitHub comment |
| Channel Concierge (beluga) | Answers questions about the repo in Slack or Discord | CLI, chat message |
| Pod Lead (humpback) | Writes a weekly report and delegates work | CLI, Monday 09:00 |
| Quota Keeper (octopus) | Holds scheduled runs while a tool is over its quota limit | Local |
| Photo Steward (manta) | Finds bursts and duplicate photos and keeps the sharpest | Local |

The two local members never call a model in the cloud. Each keeps a logbook of what it decided.

- **Quota Keeper.** Scheduled runs (cron, interval, heartbeat) wait when the selected Codex Bot profile or default Claude login reaches a configured threshold. Defaults are 85% of the five-hour window and 95% of the weekly window. Manual runs, message triggers and retries are unaffected. The previous subscription rotation flag is ignored. Managed Claude API billing is independent of the default CLI login. [Configure quota sources](#bot-profiles-and-quota-sources).
- **Photo Steward.** Reads one folder you choose. It groups photos taken within 10 minutes whose Apple Vision feature prints are close, along with byte-identical files from any date, and suggests keeping the sharpest. **Move out** moves the rest into `Orkyn 待整理/<date>/` inside that folder, with a `moves.json` record. Nothing is deleted, and the last tidy can be undone.

## Background CLI Bots

In **Bots**, choose a CLI runner and a project. **Run now** opens an interactive session in the app. **Run in background** starts the bundled worker, which can finish after you quit Orkyn. The board distinguishes requests waiting for approval from authorized jobs waiting for a worker. Cancel a background run from its row. Retry creates a new run with the saved input. Review partial edits before retrying.

Claude Code, Codex, Gemini CLI and Aider use the installed CLI and its own credentials. The worker runs without interactive input. A command that requires a live terminal may fail or wait for input. Use **Run now** for interactive work and for the built-in Orkyn chat. A new isolated worktree requires Git. Choose the main checkout explicitly to work in a plain folder.

The following commands use the helper from a local release build. Substitute a registered project name and an installed runner.

```sh
cli="$PWD/build/Orkyn.app/Contents/MacOS/toolula"
"$cli" bots create --name Checker --runner codex --project MyRepo --prompt "Review the latest changes"
"$cli" runtime submit --bot Checker --prompt "Review the test suite"
"$cli" runtime status --json
# Replace brun_example with the ID from submit.
"$cli" runtime status --run brun_example
"$cli" runtime cancel --run brun_example
"$cli" runtime retry --run brun_example
```

- A webhook or HTTP trigger always needs local approval. Inspect the queued task in the board or in `bots runs --json`, then use **Run in background** or `runtime approve --run <run-id>`.
- The app and `runtime watch` schedule project-bound CLI Bots. Use `runtime watch` to keep schedules active with the app closed. It has no listening socket. Alternatively, `serve --execute-schedules` combines the local gateway and CLI scheduling. Plain `serve` retains queue-only behavior. Use one scheduling mode per data directory.
- To enable the watcher at login, install Orkyn in Applications and run `scripts/runtime-login.sh enable`. Use `status`, `preview`, or `disable` to inspect or remove it. Enabling it starts eligible scheduled jobs. No login item is installed by the build.
- Up to two background jobs can run concurrently. Jobs for one Bot or the same shared project checkout wait for each other. When a worker disappears, the next queue drain marks its job failed for review. Run `runtime drain` to check interrupted workers and process approved jobs manually. The system never automatically repeats an interrupted command.
- Worker output is stored under `~/Toolula/Logs/<run-id>.log`. The queue, approved prompts, output excerpts and results are in the local database. Logs can contain sensitive data. Enabled outbound webhook targets receive the result summary.

## Tests

```
swift test                       # unit tests (ToolulaCoreTests and ToolulaAITests)
python3 scripts/check_code_editor.py  # after ./build_app.sh --selftest
python3 scripts/check_terminal.py     # after ./build_app.sh --selftest
python3 scripts/check_claude_accounts.py  # after swift test, with Claude Code installed. Loopback and dummy keys only.
scripts/regress.sh --quick       # regression: screenshot every page and run the features that need no large model, pixel-compared with the previous run
scripts/regress.sh               # full regression (adds chat with tools, compaction, warm-up, photo analysis, Quick Ask)
scripts/check_translations.py    # find untranslated UI strings (whitelist: Localization/untranslated_whitelist.txt)
scripts/check_a11y.py            # find icon-only buttons without an accessibilityLabel
```

Regression results go to `regress-results/<timestamp>/summary.md`, which is not committed.

## Project layout

- `Sources/ToolulaAI/`: the app.
- `Widget/`: the WidgetKit extension.
- `Tests/`: the unit tests.
- The Lightroom plugin lives at `$LR_PLUGIN_DIR` (defaults to `../AIPhotoEdit.lrplugin`), which is a separate git repository. `build_app.sh` copies its `ai_edit.py`, `*.lua` and `desktop_process.py` into the app.
- User data is stored in `~/Toolula/` (the folder keeps its name from before the rename), outside the repository: chats, data, models, engines, exports and logs, each in its own subfolder.
- Translations live in `Localization/translations.json`. Each key is the original Chinese UI string. `Localization/make_strings.py` generates the `.lproj` folders from it.

## License

Orkyn is licensed under the [Apache License 2.0](LICENSE). The Orkyn name, logos and app icons are not covered by the license, and neither is the Lightroom plugin, which lives in a separate repository.

The engines and models Orkyn downloads at run time (llama.cpp, ComfyUI, the chat, image and video models …) keep their own licenses. Some models limit commercial use: Qwen-Image 2.1 is for non-commercial use only, and MiniMax-H3 has its own community license. [ACE Music](https://acemusic.ai) v1 Flash also has its own [community license](https://huggingface.co/ACE-Music/ACE-Music-V1-Flash/blob/main/LICENSE): commercial use is free up to USD 500,000 in yearly revenue, and the music must not imitate real artists without their consent. [NOTICE](NOTICE) lists them all.
