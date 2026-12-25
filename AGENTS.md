# Splash Finish project rules

- The repository folder is `splash-fihish` (the name has a typo); the GitHub repository is
  `bobuk-io/splash-finish`. Use
  `io.bobuk.splash-finish` for the app and `io.bobuk` for new identifiers.
- Shared UI and infrastructure come from the public BobukKit package, pinned in
  `Package.resolved`; its checkout is `.build/checkouts/BobukKit` (read-only). Read `README.md`,
  `AGENTS.md` and `COOKBOOK.md` there before adding windows, panels, controls, hotkeys, file
  stores, processes or update code here, and follow the Project rules in your Handoff (the root
  `AGENTS.md` of the bobuk-io workspace). When the checkout is missing, run
  `Scripts/update_bobukkit.sh --locked`. The release kit in `Scripts/release/` and the entry
  points marked `managed` in `Scripts/release/ENTRIES` are copies from the same revision; never
  edit them here. A new kit comes in with `Scripts/check.sh` without arguments, never with a ref
  passed to `Scripts/update_bobukkit.sh`.
- Releases use the shared release kit (`Scripts/release/README.md`); app facts live in
  `release.env`.
- A release is a work Ticket «Release Splash Finish <version>»: it runs `Scripts/release/prepare.sh`
  (raises `version.env` only; the version reaches the app through `Info.plist`) and writes `docs/releases/v<version>.md`. It
  lands through the Merge train; then the app's Deploy publishes the release. Afterwards
  `cm deploy landing` publishes the site with the feed. Never run `Scripts/release_next.sh`,
  `Scripts/release.sh`, `Scripts/publish.sh` or `Scripts/install.sh` in a Ticket;
  `Scripts/release/doctor.sh` and the offline `Scripts/release/test_kit.sh` are safe checks.
- The app's Deploy makes a release: signed with Developer ID, notarized and stapled, signed for
  Sparkle, published to GitHub Releases with `SHA256SUMS` and `appcast.xml`, published to the
  Homebrew tap (the cask), and **installed at `/Applications/Splash Finish.app` and restarted**.
- The Sparkle EdDSA private key stays in the login Keychain under account
  `io.bobuk.splash-finish`. Never export, print, commit or upload it.
- Release artifacts must also pass `Tests/test_packaged_resources.py`.
- When a release changes what the Splash Finish pages on the landing site say, the Request also
  carries a Ticket in the landing repository.
