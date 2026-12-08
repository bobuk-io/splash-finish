# Answering questions in Splash Finish

Splash Finish can show a question with choices from an agent as a card in its inbox and
send your answer back. pi (through pi-agent-ask) and Claude Code (`AskUserQuestion`) use
it today; Codex and MCP clients use the same form.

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
text fields. Snooze keeps a pending card; **Clear all** keeps pending questions.

## Leaving a question to the client

The button on the left closes the card without an answer:

| Client | Button | What happens |
|---|---|---|
| pi | **Answer in pi** | pi's own dialog stays open; an Orca or Rex terminal is brought forward |
| Claude Code | **Answer in terminal** | the hook prints `{}` and Claude Code asks its usual question; the terminal is brought forward |
| Codex | **Answer in Codex** | the question stays in Codex |
| MCP client | **Skip** | the tool call gets no answer |

Leaving or dismissing the card always closes its socket first, so the client is released
even when the way back to the terminal fails: Rex Remote Control is off, several Rex
clients are connected, or the Rex CLI fails or times out. Splash Finish then shows the
navigation error instead of keeping the card.

## Transport

1. The command-line side (`splash-finish hook claude AskUserQuestion`, or the pi
   extension) creates the folder `/tmp/sf-<uid>` with mode `0700` if it is missing and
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

## pi

See [Answering questions in Splash Finish](../README.md#pi) in the README: pi-agent-ask is
installed separately, and Splash Finish adds `~/.pi/agent/extensions/splash-finish-questions.ts`.
