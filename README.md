# Splash Finish

A little landing strip for AI agents. **Splash Finish** is a native macOS menu bar app that collects finished work and requests for attention from Claude Code, Codex, GitHub Copilot CLI, Antigravity (`agy`), pi, and Oh My Pi (OMP) in one quiet window. Because one agent interrupting you is a notification; six agents doing it is a committee.

![Splash Finish inbox](screenshots/splash-finish.png)

## 🚀 Install

Requires **macOS 14 or later** on Apple silicon or Intel. Choose Homebrew or the standalone installer. Both use the same Developer ID signed, notarized universal app. Xcode and notification permissions are not required.

### Homebrew

```sh
brew install --cask bobuk-io/tap/splash-finish
open "/Applications/Splash Finish.app"
```

Homebrew installs the app and the `splash-finish` CLI. If it requests cask trust, run `brew trust --cask bobuk-io/tap/splash-finish` and repeat the install command.

Keep one installation method. To move from the standalone installer, quit Splash Finish, remove only its old app (`/Applications/Splash Finish.app`, or `~/Applications/Splash Finish.app` from older installers) and its old CLI symlink, then install with Homebrew. Keep `~/Library/Application Support/Splash Finish` to preserve the inbox. Run `splash-finish install-skills` afterward to refresh paths in agent integrations. Do not use `--force` to overwrite a different copy.

### Standalone installer

Python **3.10+** is required; no Python packages, Homebrew or `sudo` are needed.

```sh
curl -fsSL https://raw.githubusercontent.com/bobuk-io/splash-finish/main/install.py \
  | python3 -
```

The installer downloads the latest release, checks its SHA-256 and Developer ID signature, installs `Splash Finish.app` in `/Applications` (an administrator account needs no `sudo`; otherwise pass `--app-dir ~/Applications`), replaces and removes a copy that older installers put in `~/Applications`, and adds `splash-finish` to the first of `~/.local/bin`, `~/bin`, or `~/.bin` already on `PATH`. Otherwise it uses `~/.local/bin` and prints the line to add to your shell. Run it again to update.

The release is signed with Developer ID and notarized by Apple.

Then connect your agents:

```sh
splash-finish install-skills
```

- **Claude Code:** start a new session to load the hooks and skill.
- **Codex:** open `/hooks`, review and trust the new hooks, then restart if needed. Splash Finish does not bypass Codex's hook trust. Hooks must be enabled in your Codex configuration.
- **GitHub Copilot CLI:** restart existing sessions to load the skill and hooks. This integration is for the local CLI, not GitHub's cloud coding agent.
- **Antigravity (`agy`):** start a new session to load the plugin installed under `~/.gemini/config/plugins/splash-finish`. Works with Antigravity CLI (`agy`), Antigravity 2.0, and Antigravity IDE.
- **pi:** use `/reload` in running sessions, or start a new one. Requires pi **1.5.0+** for the `agent_settled` and `ui_prompt_start` events.
- **Oh My Pi (OMP):** start a new session or restart and resume the current one to load the skill and extension.

Installation of integrations is explicit. The app will not edit agent settings just because you opened it.

## Updates

A copy managed by Homebrew shows **Update Splash Finish via Homebrew…** in the menu. Sparkle is disabled for that copy. The action runs only `brew upgrade --cask --greedy bobuk-io/tap/splash-finish` with the owning Homebrew installation, shows live output and the actual result, and restarts the updated app. The progress window survives replacement of the app. Errors and cancellation are shown; closing the window does not cancel an update.

You can also quit the app, run that command in Terminal, and reopen it. Other casks are not upgraded. Your inbox and agent integrations are retained.

Standalone copies keep **Check for Updates…** and Sparkle updates from `https://bobuk.io/apps/splash-finish/appcast.xml`, with signed archives hosted on GitHub Releases. You can also rerun the standalone installer. Versions through 0.3.12 keep using the GitHub feed, which remains published for migration.

## ✨ Use

The three bars in your menu bar are Splash Finish. One floating panel is shared by all agents:

- **Needs attention** appears above **Completed**. A new result expands the same window; a long list scrolls.
- Three separate actions tidy up. Each is in the menu bar menu with the same name and shortcut:

  | Action | Shortcut | What it does |
  |---|---|---|
  | **Hide Inbox** | `⌘W` | Only takes the panel off the screen. Notifications, the selected row, open questions, answers you have typed or chosen, and Snooze all stay as they are. |
  | **Dismiss Notification** | `Backspace` | Removes the selected notification, whether it needs attention or is completed. **×** on a row and **Dismiss Notification** in its right-click menu do the same for that row. |
  | **Clear Completed** | `⇧⌘Backspace` | Removes completed notifications only. Requests for attention and questions stay. The **Clear Completed** button does the same. |

- None of the three answers, skips or closes a pending question: **Dismiss Notification** is unavailable while a question is selected, and only the question's own buttons (**Submit**, **Answer in …**, **Skip**) end it. After a removal the selection moves to the row that took its place, or to the one before it at the end of the list. When nothing is left, the panel hides.
- While you type in a text field, `Backspace` edits the text, and `⌘C`, `⌘V`, `⌘X`, `⌘A` and `⌘Z` work as usual. `⌘W` and `⇧⌘Backspace` keep their inbox meaning there and leave your text alone. Outside a field, a held key acts once.
- Right-click a row to open its source, copy its text, or dismiss it.
- Drag the panel anywhere; it reappears where you left it as long as that screen is still connected.
- **Snooze** on the panel, `Esc`, and `splash-finish snooze` hide the panel until a new notification arrives or 15 minutes pass, whichever comes first. An identical repeat does not wake it.
- The menu bar's **15 minutes**, **1 hour**, and **until tomorrow morning** (8:00 a.m. local time) options keep the panel hidden until the selected deadline, even if the inbox is empty or the app restarts. New notifications still collect and update the menu bar count. **Show Inbox**, `⌥⌘S`, and `splash-finish show` cancel either kind of snooze.
- While snoozed, the menu bar icon dims without dimming the notification count. Hover over it to see when snooze ends. **Unsnooze** ends either kind of snooze without opening the inbox.
- Click a row to return to its source when possible. A supplied session link, such as `agterm://session/<UUID>`, is preferred; Rex session/block IDs, Orca terminal/workspace coordinates and WezTerm pane IDs are captured when available. In Orca, a click switches to the original project, terminal tab and split pane via its CLI. A successful exact transition (source link, Rex pane, Orca terminal or WezTerm pane), whether by `Return`, the card or its arrow, dismisses that notification; if it was the last one, the panel hides. If exact navigation fails, the card stays and Splash Finish may activate the originating app; it never chooses another Orca project or launches a replacement agent. Other terminals do not guarantee the original tab or window can be selected.
- Notification titles/details support inline Markdown: **bold**, *italic*, ~~strikethrough~~, `code`, and `[links](https://example.com)`. Web links open in the browser without dismissing the notification; other card clicks still return to the agent. Markdown is parsed before preview clipping, so long destinations do not leak into the label. Block layouts (headings, tables, lists) and images are not rendered.
- The inbox keeps at most the 200 most recent notifications; when it overflows, the oldest entries are dropped even if they were asking for attention.
- Use the menu bar to reopen the inbox, snooze, send a test notification, or open **Settings…** (`⌘,`). Settings holds the **Light / Dark** appearance switch, **Start at Login**, **Respect Do Not Disturb**, and buttons to install or uninstall agent skills. The panel stays dark until you choose Light. **Respect Do Not Disturb** hides automatic reveals, including the one at launch, while macOS Focus is on; events still land in the inbox and update the badge, and an explicit `show` always opens it. When the panel appears, it takes keyboard focus: `Esc` snoozes, `⌘W` hides the inbox, `Backspace` dismisses the selected notification, `⇧⌘Backspace` clears completed ones, `↑` / `↓` select a notification, and `Return` opens its source. A new notification in an already-visible panel does not steal focus back if you switched away.
- `⌥⌘S` opens the inbox from anywhere, even when Splash Finish is not the active app.

```sh
splash-finish show
splash-finish snooze
splash-finish clear              # everything except pending questions
splash-finish status             # short summary of the local inbox
splash-finish status --raw       # full inbox state as JSON
splash-finish doctor             # integration status, repair hints and last event
splash-finish --help
```

A manually reported task looks like this:

```sh
splash-finish notify --agent Codex --task auth-refactor \
  --status done --title 'Authentication fixed' --detail 'Ready for review'

splash-finish notify --agent 'Claude Code' --task migration \
  --status attention --title 'Apply the migration?'
```

Keep `--agent` and `--task` stable for the same session: an update replaces its earlier notification instead of adding a duplicate. A new notification can reveal the panel unless a timed menu bar snooze is active; an identical repeated event does not. `--status running` removes an outdated notification without waking the panel. `--project` sets a label; otherwise the current directory name is used. A verified originating session URL can be supplied with `--source-url`.

For notifications from local Agterm sessions, `notify` and installed hooks pick up the session link automatically from `AGTERM_ENABLED=1` and a full `AGTERM_SESSION_ID`. An explicit `--source-url` takes precedence. The link selects the Agterm session, not a specific split pane.

### Returning to Orca

Agents started in a **local Orca terminal** automatically pass their terminal handle, workspace and pane identity to Splash Finish. This works with pi, Claude Code, Codex and manual `splash-finish notify` calls; no per-project setup is needed. Changing the agent's working directory does not change the captured workspace. For question cards, **Answer in pi** and **Answer in terminal** also return to that terminal (reload the updated question adapter first).

Agents running in Orca's **built-in chat** have no terminal of their own; they pass their chat session identity instead. Clicking such a notification opens that exact chat and brings its workspace on screen, so a chat stays reachable even after you moved on to other work. Chats and terminals are ordered attempts: if one is gone, the other is still tried.

Orca is contacted only when you click a notification, not on every agent event. Splash Finish uses the CLI bundled with the installed Orca app, so Finder's `PATH` does not matter, and it opens chats through Orca's own bundled runtime client rather than reimplementing its protocol. If Orca restarted, it re-discovers the same pane using workspace/tab/pane IDs rather than reusing a stale terminal handle. A closed or unresolvable chat or pane produces an unavailable-source message instead of selecting a different agent. Existing notifications created before this support was added cannot recover coordinates retroactively. Remote/paired Orca runtimes are not supported.

New in **0.3.12 (build 18)**: return to the original local Rex pane.

Rex terminals inherit `REX_SESSION` and `REX_BLOCK`. Splash Finish captures both full IDs when the event is sent through manual `notify`, pi, Claude Code or Codex hooks. Question cards from pi and Claude Code also carry these IDs, and **Answer in pi** or **Answer in terminal** returns to that pane. The card closes and the agent is released even when this return fails. A click resolves the saved block inside the saved session, then uses these commands (all with `--autostart=false --timeout 3s`):

```sh
rex block inspect -s SESSION BLOCK --json
rex client ls --json
rex focus -s SESSION BLOCK
rex -C CLIENT do session.select session_id=SESSION window_id=WINDOW --json
rex session inspect SESSION --json
```

`SESSION` and `BLOCK` are the original full IDs; `WINDOW` is resolved from that block. Only one connected local macOS app client with a matching Rex process is accepted. The client must be open and **Remote Control** must be enabled by the user. Splash Finish never changes that setting. It requires a successful client action acknowledgement, verified exact server session/tab/pane focus, and successful app activation before dismissing a card. A closed pane, missing CLI, ambiguous clients, refused action or failed confirmation keeps the card and shows a useful error. It does not select a replacement session. The CLI is found in the installed app helper or the standard local Rex server installation, without relying on Finder's `PATH`.

Rex support is local only. SSH and explicitly remote `REX_SERVER` environments are excluded; remote hosts, floating/unplaced panes and older events without Rex coordinates cannot return exactly. A custom local socket is not saved: clicks use Rex's default local server and fail if the original IDs are absent there. Rex currently exposes a synchronous client action acknowledgement and server pane focus, but no independent query for the app's visible session; this is the available confirmation boundary. Live navigation requires a separate manual check, as automated tests do not switch the user's visible session.

### Deep links

The CLI uses `splash-finish://` URLs; automation can use them too. Percent-encode parameter values:

```sh
open 'splash-finish://event?agent=Codex&task=auth&status=done&title=Authentication%20fixed'
open 'splash-finish://show'
```

`agent`, `task`, and `status` (`done`, `attention`, or `running`) are required. Optional fields: `id` (event replay ID), `title`, `detail`, `project`, `source-pid`, `source-bundle`, and `source-url`. Rex coordinates use `rex-session` and `rex-block` (full typed UUIDs; both required). Orca coordinates use `orca-terminal` (runtime handle), `orca-worktree` (workspace identity), `orca-pane` (`tabId:leafId`) and `orca-session` (built-in chat identity); these are captured automatically by the CLI when inherited from Orca. Source URLs accept only `https`, `http`, `vscode`, `vscode-insiders`, `cursor`, `windsurf`, `zed`, `iterm2`, `codex`, or `agterm`. An `id` may be replayed safely; duplicate query parameters are rejected. Optional `run` and `sequence` are non-negative integers and must be provided together. They order updates per agent/task; older generations and non-increasing sequences are ignored, even after dismissing a notification. Once a task sends ordered updates, legacy unordered updates for that same task are ignored while the bounded ordering record remains. Pi supplies these fields; Claude and Codex hooks currently do not expose a reliable common ordering guarantee.

Deep links are not authenticated: any local app can send them. They display bounded local text; Splash Finish never runs commands from a link. Open source links only if you trust the sender.

## 🧰 Agent integrations

```sh
splash-finish install-skills                 # all agents
splash-finish install-skills --agent omp     # claude | codex | copilot | agy | pi | omp
splash-finish install-skills --agent claude --questions on   # answer AskUserQuestion here (off by default)
splash-finish install-skills --agent lmstudio          # ask_choice MCP server in ~/.lmstudio/mcp.json
splash-finish install-skills --agent claude-desktop    # build splash-finish.mcpb and open it in Claude
splash-finish uninstall-skills               # remove all Splash Finish integrations
splash-finish uninstall-skills --agent codex
```

| Agent | What is installed | Signals |
|---|---|---|
| Claude Code | user skill and `~/.claude/settings.json` hooks | `Stop`, `StopFailure`, permission and supported input notifications |
| Claude Code questions (opt-in) | one `PreToolUse` group in `~/.claude/settings.json` with matcher `^AskUserQuestion$` and timeout 3600 s | `AskUserQuestion` is shown and answered in Splash Finish; no other tool is gated. See [Answering questions in Splash Finish](#answering-questions-in-splash-finish) |
| Codex | user skill and `~/.codex/hooks.json` hooks | `Stop`, `PermissionRequest`, and accepted async questions (`request_user_input_async` in `PostToolUse`): every question is a card, answered through `codex queue`, read-only when `codex` is not found (Codex Desktop: being checked by the issue author). See [Answering questions in Splash Finish](#answering-questions-in-splash-finish); `/hooks` trust required |
| GitHub Copilot CLI | user skill and `~/.copilot/hooks/splash-finish.json` | turn end, new prompt, session end, and supported permission/input notifications |
| Antigravity (`agy`) | native plugin at `~/.gemini/config/plugins/splash-finish` (`plugin.json`, `hooks.json`, and skill) | `Stop` (with final reply preview, errors, and cancellation), `ask_question` prompts, and new-turn clearing via `PreInvocation` |
| pi | user skill and `~/.pi/agent/extensions/splash-finish.ts` | settled, extension UI prompts, common question tools, errors and interruption |
| Oh My Pi (OMP) | user skill and `~/.omp/agent/extensions/splash-finish.ts` | settled turns, `ask`, tool approval and plan review requests |
| Local model and chat apps (MCP): LM Studio, Claude Desktop, Bionic, Unsloth Studio | the `splash-finish mcp` server: an entry in `~/.lmstudio/mcp.json`, a `splash-finish.mcpb` extension for Claude Desktop, or a command or local URL you paste; only with `--agent` or in **Integrations…** | the `ask_choice` tool: a question with choices is answered in Splash Finish and the choice goes back to the model. See [Local model and chat apps (MCP)](#local-model-and-chat-apps-mcp) |

Pi notifications are fire-and-forget and never delay the agent. User-opened menus while Pi is idle (such as `/jewter`) do not trigger attention notifications or clear completed items; blocking dialogs during an active agent run still report requests for input. Subagent sessions (pi-subagents background children and in-process `run-N` sessions) are filtered: only requests for input are forwarded, so a fan-out of workers does not flood the inbox.

Antigravity installs as a self-contained plugin (`~/.gemini/config/plugins/splash-finish`, honoring `ANTIGRAVITY_CONFIG_DIR`) without editing your own `~/.gemini/config/hooks.json`. You can also toggle it with `agy plugin disable splash-finish` / `agy plugin enable splash-finish`. `PreToolUse` and `PostToolUse` are matched strictly to `ask_question` (never gating other tools), and `Stop` reads only the tail of the current-user-owned local `transcriptPath` to show the latest reply preview without storing transcripts. User cancellations (`USER_CANCELED`) clear the card without raising an error; subagent non-attention events are ignored.

Copilot reports “Agent turn ended” without reading the answer or transcript. A turn can end while background work is still running; a later turn produces another notification. Only `permission_prompt` and `elicitation_dialog` notifications request attention; background notifications and subagent events are ignored. Tool completions cannot identify which question was resolved, so attention remains until a new prompt, turn end, or session end.

OMP sends notifications only for the main interactive terminal session. It waits for background work and queued messages before reporting completion. Prompts, answers and transcripts stay in OMP; use OMP itself to respond to questions, approve tools or review plans. The installer honors `PI_CONFIG_DIR` and the default profile's `PI_CODING_AGENT_DIR` override, or the named profile selected by `OMP_PROFILE` (legacy `PI_PROFILE`). Do not point pi and OMP at the same agent directory. If you already installed Splash Finish for OMP by hand, move the old skill and extension out of OMP's discovery paths before installing the managed copies, so notifications aren't sent twice.

Set `SPLASH_FINISH_DISABLED=1` in managed worker processes (for example pi-selecta workers) to suppress their lifecycle hooks, rich questions and explicit `notify` calls. Leave it unset in the coordinator so only the coordinator asks the human and reports completion. Available in 0.3.8 and later. Pi integrations, installed hook shell guards, and the CLI honor this opt-out. After updating, reinstall integrations with `splash-finish install-skills` and run `/reload` in existing Pi sessions.

In 0.3.11, Codex hook events with an explicitly null or empty transcript path are ignored. This keeps temporary sessions used for tab titles and suggestions out of the inbox. Normal sessions and older hook payloads without a transcript-path field remain supported; JSON answers are not filtered by their text.

Completions mean **the agent stopped responding**, not that its claims or tests were independently verified. Agent hook APIs and external tools vary by version; not every possible request for input is observable. Background agents, remote containers and hosts that do not expose the local macOS app may need to send events explicitly. Claude Code can emit the sandbox network permission notification after a delay. Other installed hooks may change agent behavior after a `Stop` event; Splash Finish is only an observer and cannot predict subsequent continuation.

Codex async questions (`request_user_input_async`) open as one card per question, with the question's options and a field for your own answer. They remain during tool activity. **Submit** runs `codex queue --thread <session>` once with Codex's reply envelope for that question; on an error the card stays and shows it, without a retry. An answer given in Codex closes only the cards it answers; any other prompt or the end of the session closes them all. The hook passes the absolute path of `codex` from its own `PATH`; when there is none, the cards are read-only. Live delivery needs Codex's local app-server daemon; Codex Desktop is being checked by the issue author. Details: [docs/codex-questions.md](docs/codex-questions.md). Availability depends on the Codex host exposing the question tool to hooks.

Open **Integrations…** in the menu bar or run `splash-finish doctor` to inspect installed files, hooks, update availability, and the last recorded event. Codex hook trust is not exposed to the inspector; use `/hooks` to check it. Event timestamps are recorded only by app versions supporting this feature.

The installer preserves unrelated hooks/settings, rejects unmanaged files and symlinked configuration paths, and writes a uniquely named backup before changing an existing shared JSON config, keeping the three newest backups. Reinstall updates only Splash Finish entries, and the app offers a repair when its version or location changed because hooks embed the absolute path of the binary. Config locations honor `CLAUDE_CONFIG_DIR`, `CODEX_HOME`, `COPILOT_HOME`, `ANTIGRAVITY_CONFIG_DIR`, and `PI_CODING_AGENT_DIR`; Copilot skills and hooks both use `COPILOT_HOME` when set, and Antigravity installs its plugin under `$ANTIGRAVITY_CONFIG_DIR/plugins/splash-finish`. Removal does not delete the app, unrelated hooks, or configuration backups. Start a new Antigravity / `agy` session, restart Copilot CLI, or run `/reload` in existing pi sessions after changes.

### Answering questions in Splash Finish

Questions with choices from pi, Claude Code, Codex (`request_user_input_async`) and MCP clients (`ask_choice`) open as a card in the inbox. Every client uses the same form: the header reads `<CLIENT> / <PROJECT>`, each question shows its options with their descriptions, single or multiple choice, and a field for your own answer when the client takes one. Note fields appear only for pi. In the card, `⌘1`…`⌘9` toggle options and `⌘Return` submits; plain digits keep working inside the text fields. Snooze, **Hide Inbox** and **Clear Completed** keep a pending card, and so does `splash-finish clear`.

The leave button closes the card without answering and leaves the question to the client: **Answer in pi**, **Answer in terminal** (Claude Code), **Answer in Codex**, or **Skip** for MCP clients. If the app is unavailable or a form is unsupported, the client asks as it always does.

Question text and answers travel over a per-request local Unix socket in a user-private directory (`/tmp/sf-<uid>`), not in the deep link (`splash-finish://question?id=…` carries only a random id) or in the saved inbox. Other processes running as your user are not a security boundary. Details: [docs/questions.md](docs/questions.md).

#### Claude Code

Turn it on with `splash-finish install-skills --agent claude --questions on`, or with **Answer Claude Code questions here** in **Integrations…** (applies at once). It is off on a first install; a reinstall without `--questions` keeps the current state, `--questions off` turns it off, and `uninstall-skills` removes it. Restart Claude Code after a change. `splash-finish doctor` shows the state.

The installer adds one `PreToolUse` group, matched only to `^AskUserQuestion$`, with a 3600-second timeout; other hooks are kept. When you submit the card, the hook allows `AskUserQuestion` with your answers filled in: the questions stay unchanged, each answer is keyed by its question text, several choices are joined with `, `, and your own answer goes in as text. It prints `{}` and Claude Code asks its usual question in the terminal when you press **Answer in terminal**, when the app cannot be reached, when `SPLASH_FINISH_DISABLED=1`, on unexpected input, or after 3590 seconds. When Claude Code ends the call, the card goes away. The hook never allows or denies any other tool.

#### pi

Install [pi-agent-ask](https://github.com/alexshpunt/pi-agent-ask) separately with `pi install npm:pi-agent-ask`. Do not install it alongside another provider of `ask_user`. Splash Finish checks the globally configured package and recommends installation if it is not detected; project-local and manually loaded packages cannot always be detected.

Run `splash-finish install-skills --agent pi` to install the integration. Rich questions are enabled automatically when pi-agent-ask is detected globally; an already-enabled integration is preserved on reinstall. Use the checkbox in **Integrations…** to enable or disable rich questions explicitly, including for project-local installations; the checkbox applies immediately. Run `/reload` in existing pi sessions after changes. Splash Finish never installs or removes pi-agent-ask itself.

The adapter uses pi-agent-ask's documented versioned lifecycle and submit events, without patching its UI. It supports multiple questions, single/multiple choices, custom answers, question and option notes. Submit waits for pi's acknowledgement; if the terminal answers first, the card closes. **Answer in pi** closes the card without answering it. A newer or older pi-agent-ask version may change its event contract; version 2.0.2 is the tested baseline.

### Local model and chat apps (MCP)

`splash-finish mcp` is a local [MCP](https://modelcontextprotocol.io) server with one tool, `ask_choice`. A model that can call tools uses it to ask you a question with choices; the card opens in Splash Finish and your choice comes back as the tool result. It speaks JSON-RPC over stdin and stdout (protocol versions 2025-06-18 and 2024-11-05) and writes logs only to stderr.

`ask_choice` takes `question` (up to 4000 characters), `options` (1 to 30, each with a `label` and an optional `description`), `multiple` and `allow_custom` (both default `false`), and optional `client` and `project` for the card header. The result has the chosen labels as text and as `structuredContent` `{"selected": [...], "custom": "..."}`. **Skip** or no answer within the timeout (900 seconds by default, `splash-finish mcp --timeout N` with N from 30 to 86400) returns an error result, never a default answer. When the app cancels a call or closes the connection, the card goes away. With `SPLASH_FINISH_DISABLED=1`, `ask_choice` returns an error at once.

- **LM Studio:** `splash-finish install-skills --agent lmstudio`, or **Install** in **Integrations…**, adds `"splash-finish": {"command": "<app>/Contents/MacOS/SplashFinish", "args": ["mcp"]}` to `mcpServers` in `~/.lmstudio/mcp.json`. Other servers are kept, a backup is written before a change, and an entry named `splash-finish` that Splash Finish did not write is left alone. Turn the server on for the chat and use a model that can call tools.
- **Claude Desktop:** `splash-finish install-skills --agent claude-desktop`, or **Open in Claude** in **Integrations…**, builds `~/Library/Application Support/Splash Finish/splash-finish.mcpb` (MCPB 0.3, a small script that runs `splash-finish mcp` from the installed app) and opens it. Confirm the install in Claude's dialog; remove it in Claude → **Settings → Extensions**.
- **Bionic** and **Unsloth Studio** add MCP servers only in their own windows and have no config file to write. **Integrations…** shows what to paste, with a Copy button: the command (`<app>/Contents/MacOS/SplashFinish`) with the argument `mcp`, or the local URL. In Unsloth Studio, local commands are refused while Remote or LAN access is on; use the URL.

For apps that take a URL, turn on **Serve ask_choice at a local URL** in **Integrations…**. While Splash Finish runs, it serves MCP over Streamable HTTP at `http://127.0.0.1:47821/mcp`, on 127.0.0.1 only. Every request needs `Authorization: Bearer <token>`; the token is created once and kept with mode 0600 in `~/Library/Application Support/Splash Finish/mcp-token`, and **Integrations…** shows it with a Copy button. A request without the right token gets 401 and shows no card, and a browser `Origin` other than a local one gets 403. Set the app's request timeout above the question timeout, for example 960 seconds. Details: [docs/questions.md](docs/questions.md#mcp-ask_choice).

`install-skills` with all agents does not add LM Studio or Claude Desktop. `uninstall-skills` with all agents also removes the LM Studio entry.

## 🔒 Local by default

- No accounts or analytics. Standalone copies check the public update feed on bobuk.io and download signed archives from GitHub; the **installer** contacts GitHub. Homebrew-managed copies use Homebrew when you request an update. These services receive normal network request metadata; inbox contents are not sent.
- The inbox is stored in `~/Library/Application Support/Splash Finish/state.json` with private file permissions. Event titles may contain short excerpts from the agent's final response; don't put secrets in them. Source URLs may also be persisted.
- Hooks receive agent-supplied JSON locally, but the app does not store whole transcripts or tool inputs. Titles and details retain at most 4 KiB of UTF-8 text each for Markdown parsing; the compact panel shows only a preview. `status --raw` includes these retained excerpts. Markdown URLs are clickable only for `http`/`https`, without embedded credentials; images/HTML are never loaded.
- Event payloads are bounded; malformed links and unsafe source URL schemes are rejected. Hook failures do not block the agent or approve permissions. The only hook that returns a decision is the opt-in Claude Code question hook, and only for `AskUserQuestion` you answered in the card.
- Opening an external source link is a user-initiated action. App activation is best-effort, not proof of the correct terminal tab.
- The local MCP endpoint is off until you turn it on in **Integrations…**. It listens on 127.0.0.1 only and needs its token on every request; keep the token private.
- This is a menu bar agent, not a background daemon. It runs after you open it (or enable Start at Login); a deep link or the CLI can also launch it.

## 🧹 Uninstall

```sh
splash-finish uninstall-skills
```

`uninstall-skills` also removes the LM Studio entry. Remove the Claude Desktop extension in Claude → **Settings → Extensions**, and paste-in servers in Bionic or Unsloth Studio in their own settings.

Quit Splash Finish from its menu. Remove `/Applications/Splash Finish.app` (or `~/Applications/Splash Finish.app` from older installers) and the `splash-finish` symlink from your local bin directory. If you also want to erase the inbox, remove `~/Library/Application Support/Splash Finish`. Existing hook backups are left beside the agent config files for you to inspect or remove.

For a Homebrew installation, turn off **Start at Login**, run `splash-finish uninstall-skills`, quit the app, then run `brew uninstall --cask bobuk-io/tap/splash-finish`. This retains your data. Add `--zap` only to deliberately remove the inbox and app preferences; agent configuration backups are still retained.

## 🛠️ Development

Splash Finish uses [BobukKit](https://github.com/bobuk-io/BobukKit) for the inbox
panel and its frame, the Settings and Integrations windows, shortcut hints, colors,
safe file writes, the ⌥⌘S hotkey, the login item, child processes and the
Homebrew/Sparkle update flow (Sparkle itself stays an app dependency). Notification
cards, link hit targets, question forms and keyboard commands remain app-owned.

`Package.resolved` pins one public BobukKit revision for both the Swift package and the managed
scripts: `Scripts/release/` and the entry points listed in `Scripts/release/ENTRIES`. No GitHub
account is needed. Build with Swift 6.2 or later (required by BobukKit).

```sh
Scripts/check.sh --locked              # build and run every suite, including the kit's own, at the committed revision
Scripts/check.sh                       # a new cycle: pin the current BobukKit main, copy its scripts, then the same checks
Scripts/update_bobukkit.sh --check     # read-only: compare the lock, the checkout and the managed scripts
Scripts/release/test_spm_consumer.sh   # the dependency contract, offline, under a minute
Scripts/release/verify_spm_build.sh    # clean isolated builds, all tests and a universal ad-hoc app, several minutes
```

- Only `Scripts/check.sh` without arguments moves to a newer kit. Review, landing, packaging and
  releases stay at the locked revision. After a new cycle passes, commit `Package.resolved` and
  `Scripts/` together; if it fails, fix Splash Finish or restore both from git.
- Before you add a window, panel, control, hotkey, file store or process, read the documents of the
  pinned kit: the catalog in `.build/checkouts/BobukKit/README.md`, the rules in `AGENTS.md` and the
  recipes in `COOKBOOK.md` next to it. They appear after `Scripts/check.sh --locked` or
  `swift package resolve`.
- Do not edit the checkout or the managed scripts here; change them in BobukKit.
  [The release kit's README](Scripts/release/README.md) explains how to recover from a failed check.

Single suites, for work on one part:

```sh
swift test --force-resolved-versions
bash Scripts/release/test_kit.sh    # offline release kit checks (publication order, feeds, cask, install)
python3 -m unittest discover -s Tests -v
node Tests/pi-extension.test.mjs       # Node 22.18+ for TypeScript stripping
node Tests/pi-questions.test.mjs
node Tests/omp-extension.test.mjs
Scripts/run.sh                         # ad-hoc local build in build/, started like the other bobuk-io apps
# With an active macOS desktop and no existing Splash Finish process:
SPLASH_FINISH_GUI_TESTS=1 python3 -m unittest discover -s Tests -p test_app_smoke.py -v
```

End-to-end and live question tests are opt-in; [docs/testing.md](docs/testing.md) says what
each suite checks, the codex, claude and uv versions they need, the variables and the cost
of a live run:

```sh
SPLASH_FINISH_E2E=1 swift test --filter SplashFinishE2ETests   # real agents against a mock model server
SPLASH_FINISH_LIVE=1 swift test --filter LiveQuestionsTests    # real models with your own logins
```

`Package.swift` builds a SwiftUI/AppKit app and a separate testable core, with the pinned Sparkle binary dependency. `Scripts/package_app.sh` assembles the `.app`; no Xcode project is required. `install.py` is a standalone standard-library installer. Tests use temporary directories and do not alter your agent configs.

The app icon is **Landing Signal** (three raised amber bars on slate). Editable artwork and native-size PNGs live in [`Assets/AppIcon`](Assets/AppIcon/README.md); the build packages them into `Icon.icns` using macOS tools only. The menu-bar symbol remains monochrome.

`version.env` is the single source of truth for the release version: `Scripts/package_app.sh` embeds it in `Info.plist`, the app reads it back for `--version`, and CI verifies the built bundle against the file.

### Release

Releases use the shared bobuk.io release kit in [`Scripts/release`](Scripts/release/README.md), the same scheme as Ting and HAScS. App facts live in `release.env`. A release Ticket runs `Scripts/release/prepare.sh` (it raises `version.env` only: `MARKETING_VERSION` and `BUILD_NUMBER`; the version reaches the app through `Info.plist`) and writes `docs/releases/v<next version>.md`. It lands through the merge train; then the app's Deploy publishes the release; afterwards `cm deploy landing` publishes the site with the feed.

The Deploy runs `Scripts/release_next.sh` (with `APP_IDENTITY` and `NOTARY_PROFILE` set to your Developer ID and notarytool profile). It runs the Swift, installer and pi tests in the background while it builds, checks, notarizes and staples the universal app, signs the Sparkle appcast, installs the release in `/Applications` and restarts it, and publishes the GitHub release (with `SplashFinish-<version>-universal.zip`, `SHA256SUMS` and `appcast.xml`) and the Homebrew cask `bobuk-io/homebrew-tap/Casks/splash-finish.rb` from the published archive digest. After a failure, run the same command again. `Scripts/release/doctor.sh` checks readiness without changing anything. The signing identity used by the installer is pinned to the project's Developer ID team; update `TEAM_ID` in `install.py` if the project changes hands.

### Sparkle updates

Standalone copies embed Sparkle 2.10.1 and check `https://bobuk.io/apps/splash-finish/appcast.xml`. Homebrew-managed copies never start Sparkle.

The Ed25519 private signing key is stored in the macOS login Keychain under account `io.bobuk.splash-finish`. Back it up securely offline: losing it prevents the current app from verifying updates. Never commit or publish it. The public key is embedded in the app and in `release.env`. On the signing machine, put the verified Sparkle 2.10.1 release tools in `.build/sparkle-tools/bin` or set `SPARKLE_BIN` to their `bin` directory. Never modify the archive after the appcast signed it.

---

Your agents can go back to work now. You can, too. ☕
