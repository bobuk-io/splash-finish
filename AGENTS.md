# Splash Finish project rules

- The repository folder is `splash-fihish` (the name has a typo); the GitHub repository is
  `bobuk-io/splash-finish`. Use
  `io.bobuk.splash-finish` for the app and `io.bobuk` for new identifiers.
- Shared UI and infrastructure come from BobukKit (`Vendor/BobukKit`, read-only); read
  `Vendor/BobukKit/README.md` and `Vendor/BobukKit/COOKBOOK.md` before adding windows, panels,
  controls, hotkeys, file stores, processes or update code here, and follow the Project rules in
  your Handoff (the root `AGENTS.md` of the bobuk-io workspace). The release kit in
  `Scripts/release/` is a managed copy of BobukKit's `ReleaseKit`; never edit it here. A new kit
  comes in with `Scripts/update_bobukkit.sh`.
- Releases use the shared release kit (`Scripts/release/README.md`); app facts live in
  `release.env`.
- A release is a work Ticket «Release Splash Finish <version>»: it raises `version.env` (and the
  Swift version file), writes `docs/releases/v<version>.md` and, when the release needs it, the
  landing copy (a Ticket in landing). It lands through the Merge train; then the app's Deploy
  publishes it. Never run `Scripts/release_next.sh`, `Scripts/release.sh`, `Scripts/publish.sh`
  or `Scripts/install.sh` in a Ticket; `Scripts/release/doctor.sh` and the offline
  `Scripts/release/test_kit.sh` are safe checks.
- The app's Deploy makes a release: signed with Developer ID, notarized and stapled, signed for
  Sparkle, published to GitHub Releases with `SHA256SUMS` and the GitHub
  `appcast.xml` (for 0.3.12 and older), published to the Homebrew tap,
  **installed at `/Applications/Splash Finish.app` and restarted**, and the landing
  site with `public/apps/splash-finish/appcast.xml` deployed.
- The Sparkle EdDSA private key stays in the login Keychain under account
  `io.bobuk.splash-finish`. Never export, print, commit or upload it.
- Release artifacts must also pass `Tests/test_packaged_resources.py`.
- A release Ticket includes the Splash Finish pages on the landing site (a Ticket in landing)
  when the release changes what they say.
