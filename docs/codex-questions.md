# Codex questions: can Splash Finish answer them?

**Yes, through `codex queue`.** A running Codex CLI takes a message queued with
`codex queue --thread <session> --message <envelope>` and treats a
`<send_user_message_question_reply>` envelope as the answer to exactly the questions it
names. Each answered question leaves Codex's question list; the others stay.

Splash Finish therefore shows every Codex question as its own card with **Submit**, and runs
`codex queue` once when you submit. When Splash Finish finds no `codex` command, the cards
are read-only: they show the questions and options, without Submit, and you answer in Codex.

Codex Desktop uses the same thread path (the same envelope and the same `questionItemId`;
the CLI's parser is written to read "the desktop's existing async-question reply envelope").
Desktop is **being checked by the issue author**.

## Source checked

- Repository: `openai/codex`, `main` at commit `47a3465a581e8d3f1c86628a6ba6d478d2a92e29`
  (2026-12-08).
- Local CLI: `codex-cli 0.172.0` (Homebrew). `codex queue --help` lists
  `--thread <THREAD>` ("Session UUID or exact session name"), `--message <TEXT>` and `--resume`.

## What the source shows

1. **The question and its id.** `codex-rs/core/src/tools/handlers/request_user_input_async.rs`
   turns a `request_user_input_async` call into an `AgentMessage` item whose id is the tool
   call id (`id: call_id.into()`) with `questions: [{title, options?}]`, and answers the model
   `{"accepted":true}`. Options are strings; free text is always allowed. The PostToolUse hook
   gets the same call id as `tool_use_id` (`codex-rs/hooks/src/schema.rs`,
   `PostToolUseCommandInput`), and the thread id as `session_id`.
2. **The per-question id.** `codex-rs/tui/src/bottom_pane/async_questions/state.rs`
   (`AsyncQuestions::append`) gives question `i` of message `m` the id
   `serde_json::json!(["request_user_input_async", m, i]).to_string()`, i.e. the string
   `["request_user_input_async","<call id>",<i>]` ("Match the desktop's
   JSON.stringify([tool name, item id, question index])").
3. **The envelope.** `codex-rs/context-fragments/src/answered_question.rs`
   (`AnsweredQuestion`) writes an answer as

   ```text
   <send_user_message_question_reply>
   [{"answer":"…","question":"…","questionItemId":"[\"request_user_input_async\",\"call_…\",0]"}]
   </send_user_message_question_reply>
   ```

   The question is cut to 512 bytes on one line; an id over 512 bytes falls back to plain
   text. `codex-rs/tui/src/async_question_reply.rs` (`parse`) reads one object or an array,
   also after the `# Context from my IDE setup:` prefix.
4. **Only that question closes.** When a user message with the envelope arrives on the
   thread (`codex-rs/tui/src/chatwidget/replay.rs`, `ThreadItemPayload::UserMessage`), the TUI
   calls `resolve_answers` with the envelope's ids, which removes exactly the pending
   questions with those ids (or, for older Desktop replies, the whole message id). The test
   `desktop_async_answer_dismisses_only_its_question_and_preserves_the_other_draft` in
   `codex-rs/tui/src/chatwidget/tests/questions_tests.rs` answers question 0 of two and
   checks that one question, with its draft, is left. A plain follow-up prompt clears the
   unanswered questions (`ordinary_follow_up_clears_unanswered_questions_after_accepted_input`).
5. **`codex queue` reaches the running thread.** `codex-rs/cli/src/queue_cmd.rs` and
   `codex-rs/tui/src/session_queue_commands.rs` (`run_session_queue_command`) send
   `thread/queue/add` to the app server; `codex-rs/app-server/src/request_processors/thread_queue_processor.rs`
   adds it to the thread's durable queue. `codex-rs/app-server/tests/suite/v2/thread_queue.rs`
   shows that an idle thread starts a turn with the queued user message at once
   (`idle_queue_dispatch_preserves_client_id`) and a busy one runs it after the current turn
   (`a_new_turn_preserves_queued_messages_until_it_completes`). That turn's user message is
   the envelope, so step 4 applies, and Codex's `UserPromptSubmit` hook sees the envelope as
   its `prompt`.

## Limits

- Live delivery needs the running Codex and `codex queue` to share an app server: the local
  app-server daemon, which both use when it runs (`app_server_target_for_launch` in
  `codex-rs/tui/src/lib.rs`). Without a daemon, `codex queue` writes through its own embedded
  server; the message waits in the thread's queue and runs when the thread is resumed.
  `codex queue` refuses `--no-daemon`, and refuses an embedded server while a daemon runs.
- The answer arrives as a user turn. If Codex is busy, it runs after the current turn.
- Splash Finish never passes `--resume`.

## What Splash Finish does

1. `splash-finish hook codex` gets PostToolUse for an accepted `request_user_input_async`.
   It sends the inbox event as before (the first question, "+N more questions"), then hands
   every question (title, options, session, call id, index) to the app over the private
   question socket ([questions.md](questions.md#transport)), with the absolute path of
   `codex` found on its own `PATH` and `CODEX_HOME` when set. The GUI app has no Homebrew
   `PATH`, so it never looks `codex` up itself.
2. The app shows one card per question. A card of a session hides the session's own
   "Codex has a question" entry.
3. **Submit** runs once:
   `codex queue --thread <session> --message '<send_user_message_question_reply>…'`
   with the chosen option's text or your own answer, `PATH` starting with the folder of
   `codex`, and `CODEX_HOME` from the hook. It has 60 seconds. On success the card closes.
   On an error the card stays and shows the error; nothing retries it. You may press Submit
   again or **Answer in Codex**.
4. When Codex gets a prompt that is a reply envelope (your answer in Codex, in Codex
   Desktop, or the queued one), `UserPromptSubmit` closes only the cards whose ids it names.
   When no card of the session is left, the session's question entry goes too.
5. Any other prompt, an interrupt or the end of the session closes all question cards and
   the question entry of the session, as before.
6. Without a `codex` path the cards are read-only.

## Commands used for this research

```sh
git clone --depth 1 https://github.com/openai/codex.git
git -C codex rev-parse HEAD
grep -rlE 'request_user_input_async|async_question_reply|send_user_message_question_reply' codex/codex-rs
codex --version
codex queue --help
```

The real Codex CLI is tested end to end: `CodexQuestionsE2ETests` runs it against a mock
model server, and `LiveQuestionsTests` against a real model with your own login (see
[testing.md](testing.md)). Codex Desktop stays a hand check by the issue author.
