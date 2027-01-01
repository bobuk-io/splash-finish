# How to try Splash Finish

Splash Finish is a menu bar app and a command-line tool in one program (macOS 14 or later).
Run the commands from the root of the repository.

## 1. Start with made-up data, stop and clean up

Command line, no window (`ran`). The links that normally open the app go to a file instead:

```sh
swift build --force-resolved-versions
T=$(mktemp -d "$TMPDIR/try.XXXXXX")
t() { env -u SPLASH_FINISH_DISABLED SPLASH_FINISH_HOME="$T/home" SPLASH_FINISH_QUESTION_DIR="$T/q" .build/debug/SplashFinish "$@"; }
t status
t notify --agent Codex --task demo --title 'Demo finished'
echo '{"session_id":"demo-2","hook_event_name":"Stop","cwd":"/tmp/demo","last_assistant_message":"Done"}' | t hook claude
cat "$T/q/links"
rm -rf "$T"
```

- Always set both variables. Without `SPLASH_FINISH_QUESTION_DIR` a link opens the installed app.
- Agent sessions often set `SPLASH_FINISH_DISABLED=1`; then `notify` and `hook` do nothing and exit
  with 0. That is why `t` removes it.
- Do not run `install-skills` or `uninstall-skills` by hand: they change the real agent settings.
  The tests use a temporary home for them.

Pictures of the inbox, Settings and Integrations, with no window on the screen (`ran` without the
variable, `not run` with it). The Integrations pictures show the real agent states of this Mac:

```sh
BOBUKKIT_PREVIEW_DIR="$TMPDIR/previews" swift test --force-resolved-versions --filter SharedPanelTests
```

A packaged app in a temporary folder, with its resource check; it installs and opens nothing (`ran`):

```sh
out=$(mktemp -d "$TMPDIR/pkg.XXXXXX")
APP_OUTPUT_DIR="$out" ARCHES="$(uname -m)" SIGNING_MODE=adhoc bash Scripts/package_app.sh debug
python3 Tests/test_packaged_resources.py "$out/Splash Finish.app"
rm -rf "$out"
```

The real menu bar app with a temporary inbox (`not run`): `SPLASH_FINISH_HOME="$T/home" Scripts/run.sh`.
It builds `build/Splash Finish.app`; stop it with Quit Splash Finish in its menu.

## 2. What a person can see and do

- Inbox panel: menu bar icon → Show Inbox, or ⌥⌘S. Rows of finished tasks and requests for attention,
  question cards, Snooze, Clear Completed. Menu → Send Test Notification makes a row.
- Settings: menu → Settings… (⌘,): theme, Start at Login, Respect Do Not Disturb, agent skills.
- Integrations: menu → Integrations…: one card for each agent, then local model and chat apps.
- Command line: `help`, `status`, `notify`, `doctor`, `mcp`; `help` prints all of them.

## 3. What to expect, and limits

- `status` of a new folder prints `attention: 0  completed: 0  snoozed: no`.
- `notify` prints nothing and exits with 0; `hook claude` prints `{}`. Each adds one
  `splash-finish://event?…` line to `links`. `status` stays at 0: only the running app fills the inbox.
- `notify` without `--task` prints an error and exits with 1.
- Real questions need an agent program and its login; `docs/testing.md` has the mock and live tests.
- The app allows one copy for each inbox folder. ⌥⌘S works in only one copy at a time.
- Start at Login and updates are real actions of this Mac: do not use them in a trial.
