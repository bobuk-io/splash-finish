# Testing Splash Finish

Three layers of tests. The first runs on every `swift test`; the other two are opt-in.

| Suite | What it checks | Turned on by |
|---|---|---|
| Unit tests (`SplashFinishCoreTests`, `SplashFinishTests`, Python and Node tests) | parsing, the inbox, forms, hooks run in-process, the installer, MCP, release kit | always |
| End-to-end (`SplashFinishE2ETests`) | real agent programs ask questions through Splash Finish against a mock model server | `SPLASH_FINISH_E2E=1` |
| Live (`LiveQuestionsTests`, in the same target) | the same question scenarios with real models and your own logins | `SPLASH_FINISH_LIVE=1` |

## Inbox commands

**Hide Inbox** (`⌘W`), **Dismiss Notification** (`Backspace`) and **Clear Completed**
(`⇧⌘Backspace`) are three separate commands; the README says what each keeps. Focused checks:

```sh
swift test --filter KeyboardNavigationTests   # keys, and the selection after a removal
swift test --filter SplashPanelTests          # what the panel takes and what reaches a text field
swift test --filter InboxCommandTests         # model, delegate, menu, hosted controls and a pending form
swift test --filter QuestionModelTests        # leaving a question stays an explicit act
swift test --filter SnoozeWakeTests           # Snooze and wake rules
python3 -m unittest discover -s Tests -p test_inbox_command_contract.py   # documents and wiring
Tests/check_packaged_resources.sh             # a debug app in a temporary folder and its resources
```

`swift test` exits 0 when a filter matches nothing, so read the number of executed tests.

- No window appears and no key is posted to the system: `NSEvent`s go straight to a panel that is
  never shown, and `AppDelegate.connect` takes a `PanelPresenter` that only records show and hide.
- Do Not Disturb comes from `AppModel.isFocusActive`, preferences from an isolated `UserDefaults`
  suite, the inbox from a temporary `SPLASH_FINISH_HOME`. Questions come from a local
  `QuestionTransport` in a temporary folder, so a test sees any answer or refusal the app sends.
- Pending questions: every command is checked against an open question, which must stay open, keep
  its typed text and chosen options, and send nothing until **Submit** or its leave button.
- Editing: in a focused field `Backspace` must edit the text, and `⌘W` and `⇧⌘Backspace` must
  leave it alone.

`Tests/check_packaged_resources.sh` builds for this Mac's architecture with ad-hoc signing, runs
`Tests/test_packaged_resources.py` on that bundle and removes it. It installs and opens nothing.

## End-to-end suite

```sh
SPLASH_FINISH_E2E=1 swift test --filter SplashFinishE2ETests
```

Every test runs in a temporary root under `/private/tmp/sfe2e-…`: `HOME`, `CODEX_HOME`,
`CLAUDE_CONFIG_DIR`, `SPLASH_FINISH_HOME`, `TMPDIR` and the XDG folders point into it, and a
real `AppModel` stands in for the running app. Models are a local mock server; no request
leaves the machine and no login is read.

- `HarnessE2ETests`: the reduced environment, links from the real CLI into the model, the
  installer, the PTY driver, the mock server and the check for leftover processes.
- `MCPQuestionsE2ETests`: `ask_choice` from the official MCP Python client over stdio
  (`SplashFinish mcp`) and Streamable HTTP: answer, cancel and timeout.
- `ClaudeQuestionsE2ETests`: interactive Claude Code asks `AskUserQuestion` through the opt-in
  hook; answer in Splash Finish, and Answer in terminal.
- `CodexQuestionsE2ETests`: the Codex CLI asks two `request_user_input_async` questions; one
  is answered with Submit through `codex queue`, the other card stays.
- `AgyConfigE2ETests`: the configuration the live agy test gives agy, read back by the real
  `agy --settings <file> mcp list` (no model, no login): `splash-finish` is listed with the
  root's SplashFinish, and the session settings carry only `settings.json` keys.

After each test nothing may still run with the root in its command line (`pgrep -f <root>`).
A passing test removes its root; a failing one keeps it and prints its path for the logs.

Without `SPLASH_FINISH_E2E=1` every test of the target is skipped. A missing program (`codex`,
`claude`, `uv`, `agy`) skips its tests with `missing program: <name>`; with
`SPLASH_FINISH_E2E_REQUIRE=1` it fails them instead. `swift test` exits 0 when tests are
skipped or none match, so scripts check the counts with `Tests/E2E/expect_tests.sh`:

```sh
SPLASH_FINISH_E2E=1 SPLASH_FINISH_E2E_REQUIRE=1 Tests/E2E/expect_tests.sh only=LiveQuestionsTests SplashFinishE2ETests
```

`only=LiveQuestionsTests` passes when every skipped test belongs to the live suite and every
other class ran with no skip.

## Live suite

```sh
SPLASH_FINISH_LIVE=1 swift test --filter LiveQuestionsTests
```

It is never a train or release check: it costs money and needs your logins. Without
`SPLASH_FINISH_LIVE=1` its tests are skipped (and still counted as executed).

| Client | Scenario | Default model |
|---|---|---|
| Codex | two questions, one answered with Submit (`codex queue`); the reply envelope reaches the thread and only that card closes | the cheapest model of your account that has `request_user_input_async` (from your `models_cache.json`; GPT-6.2-Sol at the time of writing), reasoning low |
| Claude Code | `AskUserQuestion` answered in Splash Finish, and Answer in terminal answered in Claude Code; the `tool_result` holds the chosen option | `haiku` |
| agy | `agy -p` with `SplashFinish mcp` over stdio in the temporary `~/.gemini/config/mcp_config.json`; agy prints the option chosen on the card | the first Flash model `agy models` lists |

`SPLASH_FINISH_LIVE_<CLIENT>_MODEL` picks another model: `SPLASH_FINISH_LIVE_CODEX_MODEL`,
`SPLASH_FINISH_LIVE_CLAUDE_MODEL` or `SPLASH_FINISH_LIVE_AGY_MODEL`.

Sessions run one at a time, each with a short prompt that asks for the tool directly. When
the model does not call the tool within 3 minutes, the test fails with a message that says so
and shows the screen or output; nothing retries.

### Logins

Everything is read, never written back.

- **Codex:** `auth.json` from your `CODEX_HOME` (or `~/.codex`) is copied into the temporary
  `CODEX_HOME` with an empty `refresh_token`, so the copy cannot refresh or rotate your login.
  When the access token expires in under 15 minutes the test is skipped with
  `run codex to refresh your login`. The test writes its own `config.toml` there (model,
  trusted work folder, and trust for Splash Finish's hooks with the hashes `codex app-server`
  reports in `hooks/list`) and starts its own app-server daemon from that folder.
- **Claude Code:** `CLAUDE_CODE_OAUTH_TOKEN`, or the token read from the login Keychain with
  `security find-generic-password -w` (service `Claude Code-credentials`, with the
  `-<sha256 of CLAUDE_CONFIG_DIR>` suffix when you set that folder). The read has 10 seconds;
  then the test is skipped. The token reaches Claude Code only as `CLAUDE_CODE_OAUTH_TOKEN`.
- **agy:** on macOS agy keeps its login in the Keychain (service `gemini`, account
  `antigravity`), and agy would reach that item from any `HOME`. Then the agy test is
  skipped. Otherwise `GEMINI_API_KEY` is passed through (with `"modelProvider": "gemini"` in
  the session's `--settings`, without which agy ignores the key), or a login file from
  `~/.gemini` is copied alone into the temporary `HOME`. agy reads MCP servers only from
  `mcp_config.json` (`--settings` rejects `mcpServers`), so the test writes the server there,
  in the temporary `HOME`; `--settings` holds only the MCP permission and the trusted folder.

### What the tests never touch

- your `~/.codex`, `~/.claude` (or `CLAUDE_CONFIG_DIR`), `~/.gemini` and Splash Finish's own
  data: no settings, hooks, history, sessions or logins are written;
- the Keychain: only read, and only for the Claude token;
- the running Splash Finish app, its MCP port 47821 and your Codex app-server daemon;
- `/usr/bin/open`: links go to a file in the temporary root.

After each live test, the test checks that your login and settings files of that client are
byte for byte unchanged and that your history files do not mention the test's marker
(`SFLIVE-…`).

### Cost

A full live run starts four sessions: about ten short model turns in total (the question
call and the turn after the answer, per session), mostly the agents' own system prompts. With
subscription logins it uses a little of your plan's usage; at API prices it is a few cents.
It takes about two minutes when every client is logged in.

## Versions

Checked with:

- Swift 6.2 or later (BobukKit needs it);
- `codex-cli` 0.172.0 (`codex queue`, `codex app-server`, `hooks/list`);
- Claude Code 2.1.339;
- `uv` 0.13.9 (runs `Tests/E2E/mcp_client.py` with the official `mcp` package);
- `agy` 1.5.26, for `AgyConfigE2ETests` and the live agy test.

Older versions may lack what a test drives: `codex queue` and the async question tool are
recent in Codex, and Claude Code's question screen is read from its terminal.
