# Answering questions in Splash Finish

Splash Finish can show a question with choices from an agent as a card in its inbox and
send your answer back. pi (through pi-agent-ask), Claude Code (`AskUserQuestion`), Codex
(`request_user_input_async`) and MCP clients (the `ask_choice` tool of `splash-finish mcp`) use it.

## The shared form

Every client sends the same form. A card shows:

- the header `<CLIENT> / <PROJECT>`, for example `CLAUDE CODE / DEMO`, and the tool that
  asked (`PI-AGENT-ASK`, `ASKUSERQUESTION`, …);
- each question with its short label, its text and its options; an option shows its
  description under the label;
- single choice (circles) or multiple choice (squares);
- a field for your own answer, when the client takes one;
- question and option notes, for pi only.

The form says what the client can take: a custom answer, multiple choice and notes. A
form from a client that cannot take multiple choice is refused rather than shown with
choices the client would lose.

Keys: `⌘1`…`⌘9` toggle options, `⌘Return` submits. Plain digits keep working in the
text fields. Snooze keeps a pending card, and so do **Hide Inbox** (`⌘W`, which also keeps a
half-filled form), **Clear Completed** (`⇧⌘Backspace`) and `splash-finish clear`.
**Dismiss Notification** (`Backspace`) does nothing while a question is selected.

## Leaving a question to the client

The button on the left closes the card without an answer:

| Client | Button | What happens |
|---|---|---|
| pi | **Answer in pi** | pi's own dialog stays open; an Orca or Rex terminal is brought forward |
| Claude Code | **Answer in terminal** | the hook prints `{}` and Claude Code asks its usual question; the terminal is brought forward |
| Codex | **Answer in Codex** | the question stays in Codex; the terminal is brought forward |
| MCP client | **Skip** | the tool call gets no answer |

Leaving or dismissing the card always closes its socket first, so the client is released
even when the way back to the terminal fails: Rex Remote Control is off, several Rex
clients are connected, or the Rex CLI fails or times out. Splash Finish then shows the
navigation error instead of keeping the card.

## Transport

1. The command-line side (`splash-finish hook claude AskUserQuestion`, `splash-finish hook codex`, `splash-finish mcp`,
   the local MCP endpoint in the app, or the pi extension) creates the folder `/tmp/sf-<uid>` with mode `0700` if it is missing and
   refuses it when it is not a folder owned by you with no group or other access.
2. It listens on a new socket `/tmp/sf-<uid>/<id>.sock`, where `<id>` is 32 random hex
   characters, and opens `splash-finish://question?id=<id>`.
3. The app checks the folder and the socket the same way, connects, and reads one JSON
   line: the form. The command-line side accepts one connection, from your user only,
   and removes the socket file.
4. Submit sends one JSON line: `{"kind":"answer","answers":{"<question id>":{"values":[…],"customText":"…"}}}`.
5. The command-line side checks the answer against the form and replies
   `{"type":"result","ok":true}` or `{"type":"result","ok":false,"message":"…"}`; the card
   shows the message and you can try again. After an accepted answer it sends
   `{"type":"closed"}` and closes.
6. When the card is closed, the connection closes; when the command-line side gives up,
   it sends `{"type":"closed"}` and the card goes away.

## Privacy

Question text and answers travel only over the socket. The deep link carries only the
random id, and the inbox saves only a placeholder card ("Question awaiting your answer",
the client and the project). Placeholders of every client are removed when the app
restarts, because their sockets are gone. Other processes running as your user are not a
security boundary.

## Timeouts

- The app has 5 seconds to connect after the link opens. If it does not, the client asks
  as usual.
- A Claude Code question waits up to 3590 seconds, just under the hook's 3600-second
  timeout, then the card goes away and Claude Code asks in the terminal.
- When Claude Code ends the call (you answer in the terminal, interrupt, or it stops the
  hook), the hook exits, the socket closes and the card goes away.
- pi waits 5 seconds for pi-agent-ask to confirm a submitted answer.
- An `ask_choice` call waits 900 seconds by default (`splash-finish mcp --timeout N`, N from
  30 to 86400), then the card goes away and the call returns an error result, "no answer".

## Claude Code

Turn it on with `splash-finish install-skills --agent claude --questions on` or with
**Answer Claude Code questions here** in **Integrations…**. The installer adds one group to
`~/.claude/settings.json` (or `$CLAUDE_CONFIG_DIR/settings.json`):

```json
{"matcher": "^AskUserQuestion$",
 "hooks": [{"type": "command", "timeout": 3600,
            "command": "if [ \"${SPLASH_FINISH_DISABLED:-}\" != 1 ]; then '/Applications/Splash Finish.app/Contents/MacOS/SplashFinish' hook claude AskUserQuestion --managed-splash-finish; else printf '%s\\n' '{}'; fi"}]}
```

It is off on a first install, a reinstall without `--questions` keeps its state, and
`uninstall-skills` removes it with the other Splash Finish hooks; other hooks are kept and
a backup is written first. `splash-finish doctor` prints `Questions: on` or `Questions: off`.

The hook takes 1 to 4 questions, each with a `question`, a `header`, `options` with a
`label` and an optional `description`, and `multiSelect`. When you submit, it prints:

```json
{"hookSpecificOutput": {
  "hookEventName": "PreToolUse",
  "permissionDecision": "allow",
  "permissionDecisionReason": "Answered in Splash Finish",
  "updatedInput": {
    "questions": ["… unchanged …"],
    "answers": {"Which database?": "SQLite", "Which features?": "Auth, Search, Export"}}}}
```

Answers are keyed by the question text. Several chosen labels are joined with `, `; your
own answer is added as text. In every other case the hook prints `{}`, which is no
decision: **Answer in terminal**, the app cannot be reached, `SPLASH_FINISH_DISABLED=1`,
unexpected input, input for another tool, or the 3590-second timeout. It never allows or
denies any other tool.

## MCP: ask_choice

`splash-finish mcp` is a Model Context Protocol server on stdin and stdout: one JSON-RPC
message per line, protocol versions 2025-06-18 and 2024-11-05 (2025-03-26 is accepted too).
stdout carries only protocol messages; logs go to stderr. It answers `initialize`, `ping`,
`tools/list` and `tools/call`, and reads `notifications/initialized` and
`notifications/cancelled`. Input keeps being read while calls wait for you, and calls run
in parallel: each call gets its own socket and its own card.

### Arguments

| Argument | Type | |
|---|---|---|
| `question` | string, up to 4000 characters | required |
| `options` | 1 to 30 objects `{"label": "…", "description": "…"}`; labels are unique, `description` is optional | required |
| `multiple` | boolean, default `false` | several options may be chosen |
| `allow_custom` | boolean, default `false` | you may type your own answer |
| `client` | string | the name in the card header; the MCP client's name by default |
| `project` | string | the project in the card header |

The card header reads `<CLIENT> / <PROJECT>`, options show their descriptions, there are no
note fields, and the leave button is **Skip**.

### Result

The answer comes back in the same call, exactly once:

```json
{"content": [{"type": "text", "text": "{\"custom\":\"with WAL\",\"selected\":[\"SQLite\"]}"}],
 "structuredContent": {"selected": ["SQLite"], "custom": "with WAL"},
 "isError": false}
```

`selected` lists the chosen labels in the order of `options`; `custom` is there only when
you typed your own answer. With protocol 2025-06-18 the tool also has an `outputSchema`.

There is never a default answer:

| What happens | The call |
|---|---|
| You press **Skip** | `isError: true`, text starting with `skipped` |
| No answer before the timeout | `isError: true`, text starting with `no answer` |
| The app cannot show the question | `isError: true`, text starting with `no answer` |
| `SPLASH_FINISH_DISABLED=1` | `isError: true` at once, no card |
| Invalid arguments | `isError: true` with the reason, no card |
| The client sends `notifications/cancelled`, or closes stdin | no response; the card goes away |

When the call has a `progressToken` in `_meta`, the server sends `notifications/progress`
every 15 seconds while you have not answered, and none after the result.

### Local HTTP endpoint

For apps that take a URL instead of a command, turn on **Serve ask_choice at a local URL**
in **Integrations…**. While Splash Finish runs, it serves the same `ask_choice` over
Streamable HTTP at one endpoint, `http://127.0.0.1:47821/mcp`:

- It listens on 127.0.0.1 only.
- Every request needs `Authorization: Bearer <token>`. A missing or wrong token gets `401`
  and shows no card. The token is 64 random hex characters, created once and kept with
  mode 0600 in `~/Library/Application Support/Splash Finish/mcp-token` (or
  `$SPLASH_FINISH_HOME/mcp-token`). **Integrations…** shows it with a Copy button; it is
  never logged. Delete the file and turn the endpoint off and on to get a new token.
- A request with an `Origin` header that is not `localhost`, `127.0.0.1` or `[::1]` gets
  `403`.
- `initialize` returns an `Mcp-Session-Id`; send it on later requests. `DELETE` with the
  session id ends the session and closes its cards.
- A request answers with JSON. A `tools/call` that accepts `text/event-stream` gets an SSE
  stream with progress notifications and then the result.
- When the request or its session is dropped, the card goes away and no answer is sent.

Set the app's request timeout above the question timeout: 960 seconds or more for the
default 900 seconds.

### Clients

- **LM Studio**: `splash-finish install-skills --agent lmstudio` adds
  `"splash-finish": {"command": "/Applications/Splash Finish.app/Contents/MacOS/SplashFinish", "args": ["mcp"]}`
  to `mcpServers` in `~/.lmstudio/mcp.json`, with the hook rules: a backup before a change,
  other servers kept, an entry named `splash-finish` that Splash Finish did not write left
  alone, and no rewrite when nothing changes. `uninstall-skills` removes it.
- **Claude Desktop**: `splash-finish install-skills --agent claude-desktop` builds
  `splash-finish.mcpb` in Application Support and opens it. It is an MCPB 0.3 bundle with
  server type `binary`. MCPB expects the entry point inside the bundle, so the bundle holds
  `server/splash-finish-mcp`, a small script that runs `splash-finish mcp` from the
  installed app. Confirm the install in Claude's dialog; remove it in Claude →
  **Settings → Extensions**.
- **Bionic** and **Unsloth Studio** add MCP servers only in their own windows. Paste the
  command and the argument `mcp`, or the URL with the `Authorization` header, from
  **Integrations…**. Unsloth Studio refuses local commands while Remote or LAN access is on.

## Codex

Codex asks with `request_user_input_async` and keeps working while the question waits. The
Codex hooks (`splash-finish install-skills --agent codex`, trusted in `/hooks`) see each
accepted call in `PostToolUse`:

- Every question becomes its own card: its title, its options (plain strings in Codex) and
  a field for your own answer. A question may have no options; then you write the answer.
- The cards of a session hide its "Codex has a question" entry. They stay during tool
  activity and after the turn ends, because the question is still open in Codex.
- **Submit** runs `codex queue --thread <session> --message <reply>` once, with Codex's
  own reply envelope for that one question. On success the card closes. On an error the
  card stays and shows it; nothing retries. Codex runs the queued answer as your next
  message, at once when it is idle or after its current turn.
- When you answer in Codex (or Codex Desktop) instead, the reply closes only the cards it
  answers. Any other prompt, an interrupt or the end of the session closes all of them.
- `splash-finish hook codex` passes the absolute path of `codex` from its own `PATH`, and
  `CODEX_HOME` when set, because the app has no Homebrew `PATH`. Without a `codex` path the
  cards are read-only: questions and options, no Submit.
- The questions reach the app the same way as other forms (see Transport), except that the
  hook does not wait for an answer: the app confirms with `{"type":"received"}` and the
  socket closes. The cards live only in the app and are gone after a restart; the session's
  question entry stays.

Live delivery needs the running Codex and `codex queue` to share Codex's local app-server
daemon; otherwise the answer waits in the thread's queue until the thread is resumed. Codex
Desktop is being checked by the issue author. Research, Codex commit and source files:
[codex-questions.md](codex-questions.md).

## pi

See [Answering questions in Splash Finish](../README.md#pi) in the README: pi-agent-ask is
installed separately, and Splash Finish adds `~/.pi/agent/extensions/splash-finish-questions.ts`.
