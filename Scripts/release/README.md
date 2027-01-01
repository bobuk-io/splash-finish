# bobuk.io release kit

One release scheme for every native `bobuk-io` app (Ting, Splash Finish, HAScS, lowkey, Groundwork, Ahti).
The files in `Scripts/release/` and the entry points in `Scripts/` (listed in `ENTRIES`) are the
same in every app at the same kit revision. The canonical copy is `BobukKit/ReleaseKit` (`release/` and `entry/`), next to the
shared Swift package. Change it there, run `ReleaseKit/release/test_kit.sh` and raise the kit's
`VERSION`; each app then takes the landed kit in its own Ticket with `Scripts/check.sh`,
and `Scripts/update_bobukkit.sh --check` finds drift. `.bobukkit-release` marks a managed copy and
`.bobukkit-files` lists its hashes. Never edit the copy in an app repository.

## Commands

| Command | What it does |
| --- | --- |
| `Scripts/release/prepare.sh [X.Y.Z]` | In a Release Ticket: raise the version (default: the next patch), add 1 to `BUILD_NUMBER`, update `VERSION_SWIFT_FILE`. Needs the notes first; no git, no network. |
| `Scripts/release_next.sh` | The Deploy: release the version that is on `main`, below. No arguments. |
| `Scripts/release.sh` | Test, build, sign, notarize, staple, archive, sign the appcast, install and restart. Publishes nothing. |
| `Scripts/publish.sh` | GitHub release (draft, assets with `appcast.xml`, then published), the check of its feed, the Homebrew cask. |
| `Scripts/install.sh [App.app]` | Install an already notarized app in `INSTALL_DIR` and restart it. |
| `Scripts/release/homebrew.sh [--publish]` | Print or publish the cask from `Scripts/homebrew_cask.rb`. |
| `Scripts/package_app.sh [debug|release]` | Build and sign the app bundle (see Packaging). |
| `Scripts/check.sh` | A new verification cycle: public BobukKit `main`, then the app's build and tests (below). |
| `Scripts/check.sh --locked` | The same checks with the committed `Package.resolved`. |
| `Scripts/update_bobukkit.sh [--locked|--check]` | Only the kit: a new cycle without the app's checks, the locked resolution, or a read-only comparison. |
| `Scripts/release/test_spm_consumer.sh [app]` | The app's SwiftPM contract, offline with mocks, under a minute. |
| `Scripts/release/verify_spm_build.sh [app|--fixture]` | Clean real builds, all tests and an ad hoc universal bundle; several minutes. |
| `Scripts/release/doctor.sh` | Readiness check: configuration, tools, identity and notary profile (and where they come from), the store of the notary credentials, Sparkle tools and key, GitHub. Publishes nothing. |
| `Scripts/release/test_kit.sh` | Offline tests of the kit with mocks. Safe to run any time. |

`release_next.sh`, `release.sh` and `publish.sh` make a real release. Never run them to check
something; use `doctor.sh` and `test_kit.sh`.

## The kit revision: new cycle and locked checks

An app declares `.package(url: "https://github.com/bobuk-io/BobukKit.git", branch: "main")`. Its
tracked `Package.resolved` holds one revision, for the Swift package and for these scripts.
`dependency.sh` implements all of it.

**A new cycle**, `Scripts/check.sh`:

1. clones public `main` once; the commit of that clone is the revision of the whole cycle, also when
   `main` moves on meanwhile. An older or rewritten `main`, which does not contain the locked
   revision, is refused. So are a ref and `BOBUKKIT_REPO`, before anything is fetched;
2. writes the revision into `Package.resolved` and lets SwiftPM resolve exactly that. The pins of other
   packages must stay as they were; when anything fails here, the old lock is put back;
3. copies `Scripts/release` and the entry points of `ENTRIES` from the same clone, and removes a marked
   `Vendor/BobukKit`;
4. compares everything (`--check`), then runs `swift build`, the full `swift test` with `TEST_ARGS`, and
   `EXTRA_TESTS`.

Any failure ends the cycle with an error; there is no fallback to an older kit. A new revision needs a
**new commit of the app** with `Package.resolved` and `Scripts/` together, after the checks pass.

**Locked verification**, `Scripts/check.sh --locked`, repeats step 4 with the committed lock
(`--force-resolved-versions`) and changes no tracked file. Review, the Merge train, packaging and a
Deploy use only this: `doctor.sh`, `release.sh`, `package_app.sh` and the Sparkle tools resolve the locked
versions first, also in `.build/release-tests` and for both architectures, and never start a new
cycle. A mismatch stops them before the tests, signing, installation or publication.

`Scripts/update_bobukkit.sh --check` writes nothing. It refuses, with the reason: a missing or malformed
lock; another source, branch or a short revision; a local path, `swift package edit` or a mirror; a
checkout in `.build` that is missing, at another commit, from another origin, not on `main`, or
changed; and a changed, missing, extra or obsolete managed file. It compares with the scripts of
the locked revision, taken from the checkout's git objects; a sibling `../BobukKit` and the current
`main` do not matter.

### No GitHub account

The kit is a public repository, read over HTTPS. The scripts that fetch it run Git and SwiftPM with
`HOME=/var/empty`, `GIT_CONFIG_GLOBAL=/dev/null`, `GIT_CONFIG_NOSYSTEM=1`, `GIT_TERMINAL_PROMPT=0` and
`--disable-netrc --disable-keychain`. They read no token, netrc, SSH key, credential helper or Git setting
of the person, never ask for one, and change no access setting. (`gh` is still needed to publish a
release; that is a Deploy.)

### Recovery

| Message | What to do |
| --- | --- |
| `Cannot fetch …; nothing was changed` | Check the network and start the cycle again. To work offline, use `--locked` with a resolved `.build`. |
| `Package.resolved is missing` or `malformed` | `git checkout -- Package.resolved`. After a merge conflict: take either side and run `Scripts/check.sh`. |
| `SwiftPM cannot resolve … other new dependencies`, `would change other pins` | Another package changed in `Package.swift`: run `swift package resolve`, check and commit that change, then start the cycle again. |
| `does not contain the locked …; refusing an older or rewritten kit` | Public `main` went back or was rewritten. Find out why before you delete the BobukKit pin. |
| `A pinned app follows only public main`, `takes the kit only from …` | Run it without a ref and without `BOBUKKIT_REPO`. To go back to the committed kit: `git checkout -- Package.resolved Scripts`. |
| `is an older kit than the one in this app` | The fetched kit does not know pinned apps. For `main`: find out why it went back. A ref that old works only in an app with `Vendor/BobukKit` and an intact `Scripts/release/dependency.sh`. |
| `No SwiftPM checkout`, `is at …, not at the locked`, `has local changes`, `came from …`, `not on branch main` | Remove `.build` and run `Scripts/check.sh --locked`. |
| `edit mode`, `Packages/BobukKit replaces` | `swift package unedit BobukKit`. |
| `A SwiftPM mirror replaces` | `swift package config unset-mirror --original https://github.com/bobuk-io/BobukKit.git`, or unset `SWIFTPM_MIRROR_CONFIG`. |
| `The managed files differ from the locked …` | `git checkout -- Scripts`, or a new cycle. Move your own changes to the kit. |
| `belongs to the app, and the kit now has an entry point of that name` | Rename the app's script. |
| `no longer an entry point of the kit but has local changes` | Rename or remove that file. |
| `Vendor/BobukKit … has files that are not of the kit's snapshot`, `Refusing unmarked directory` | Move the app's own files out, then run the cycle again. |
| Build or tests fail after a new cycle | Fix the app in the same Ticket, or `git checkout -- Package.resolved Scripts` to stay at the old revision, and `Scripts/check.sh --locked`. |

### What a locked build repeats, and what not

The lock fixes the sources: the revision of every package and every kit script. It does not fix Xcode,
the Swift toolchain, the SDK or macOS, and a bundle has its build time, git commit and signature inside, so
two bundles are not equal byte for byte. A clean build needs GitHub, or SwiftPM's cache, to still have the
revision. `--check` proves which files are used, not that a revision is good; that is what the app's
tests are for. `verify_spm_build.sh --fixture` shows with the real SwiftPM that clean rebuilds stay at
the locked revision after `main` moved.

### Apps that still have Vendor/BobukKit

They work as before: `Scripts/update_bobukkit.sh [ref]` copies the snapshot and `--check [ref]` compares it
with the kit at `ref`; `BOBUKKIT_REPO` names another clone. `Scripts/check.sh` updates the snapshot and runs
the checks, `--locked` only runs them. For the migration see the kit's `README.md`.

## One release

The version is raised in a Ticket and lands through the Merge train; the Deploy only publishes.
Nothing in the kit commits, pushes or touches a landing checkout.

1. **Release Ticket** «Release <App> <version>»: write `docs/releases/v<version>.md`, run
   `Scripts/release/prepare.sh` (the next patch) or `Scripts/release/prepare.sh X.Y.Z`, and
   commit `version.env`, the Swift version file and the notes. When the release changes what
   the site says, the same Request has a Ticket in landing for the copy.
2. **Merge train**: lands the Ticket on `main` and pushes it.
3. **Deploy** («Выложить»): `Scripts/release_next.sh`. It needs no environment: the signing
   identity, the notary profile and the Sparkle tools have defaults (below);
   `Scripts/release/doctor.sh` shows what a release would use. It:
   1. checks, before the build: no arguments and `GITHUB_REPO`; `version.env` equal to
      `VERSION_SWIFT_FILE`; a clean tree and the commit (`check_release_commit` in `common.sh`,
      below: `CM_DEPLOY_COMMIT` on `main` of GitHub in the Deploy folder of CM, otherwise `HEAD`
      equal to `main` of GitHub); committed, non-empty notes; then the
      GitHub release of the version (table below); for a build, the version greater than the latest GitHub release, (with
      Sparkle) the build number greater than the published feeds, and the signing identity and
      notary profile;
   2. runs `Scripts/release.sh`: first the locked dependencies (above); then the full test suite runs in the background in
      `.build/release-tests` while the universal app builds, is checked and notarized; nothing
      is installed or published unless the tests pass. A request to Apple's notary service that ends with
      a network error, HTTP 429 or 5xx is sent again (10 attempts, 15 s apart; `RELEASE_NOTARY_ATTEMPTS`,
      `RELEASE_NOTARY_PAUSE`), and the wait goes on with the same submission; `Invalid` or a rejected
      login stops at once;
   3. runs `Scripts/publish.sh`: first the same check of the commit, then
      the GitHub release with the archive, the checksums and (with Sparkle) `appcast.xml`; then
      a read-only check that
      `https://github.com/<repo>/releases/latest/download/appcast.xml` has the new build; then
      the Homebrew cask.
4. **Site**: for an app with `LANDING_SLUG`, `release_next.sh` ends with `RELEASE_SITE_DEPLOY`
   (default `cm deploy landing`; empty turns it off). The site reads the feeds from the GitHub
   releases when it builds. Without `cm` in `PATH` it prints the command to run and succeeds.

It prints `RELEASE_DONE` and the time of each stage. A failed run is started again with the
same command; the state of the GitHub release decides what is left:

| GitHub release of the version | What `release_next.sh` does |
| --- | --- |
| none | build and publish |
| draft | refuses: publish or delete the draft first |
| published, cask stale | publishes only the cask (`homebrew.sh --publish`), no build |
| published, cask current or no cask | prints `NOTHING_TO_RELEASE v<version>` and exits 0: no build, publish or site deploy |

`NOTHING_TO_RELEASE` means the version on `main` is out already, with its cask: a Deploy of an
app without a new Release Ticket succeeds and changes nothing. A new version needs a Release
Ticket (`prepare.sh`). The checks of a clean tree, `HEAD` equal to `main` on GitHub and the notes
still run first, so a dirty or unlanded tree still fails. When only the site step failed, run `cm deploy landing`
again; `release_next.sh` does not deploy the site for a version that is out. Without a local `dist/`, `homebrew.sh` takes the cask's sha256 from the digest of the archive in
the published release.

## The commit: the Deploy folder of CM or a manual run

`check_release_commit` (`common.sh`) checks the commit a release is made from; `release_next.sh`,
`publish.sh` and `doctor.sh` use it. It is read-only, always wants a clean tree, never looks at the
branch name and never touches `origin`.

- **Deploy folder of CM** (`CM_DEPLOY_COMMIT` set). CM makes the folder with `git init`,
  `git fetch <app> '+refs/heads/*:refs/remotes/cm/*'` and `git checkout -f --detach <sha>`: a
  detached `HEAD` and no `origin`. `HEAD` must be `CM_DEPLOY_COMMIT` (any name of the same
  commit), and `gh api repos/<repo>/compare/<commit>...main` must say `identical` or `ahead`, so
  `main` on GitHub has the commit even when it moved on since the Deploy started. `behind`,
  `diverged` or any API error (a 404 of an unknown commit) refuses: "Commit <sha> is not on main
  of <repo> on GitHub yet; deploy only what the Merge train landed." The GitHub release targets
  `HEAD`. `doctor.sh` runs the same check and counts a failure as a problem.
- **Manual run** (no `CM_DEPLOY_COMMIT`): `HEAD` equal to the commit of `main` of `GITHUB_REPO`
  read through GitHub (`gh api repos/<repo>/commits/main`, `check_head_is_github_main`); a failed
  read stops the release. `doctor.sh` only notes a `HEAD` that is not `main`.

## Defaults: signing and Sparkle

A release needs no environment. `APP_IDENTITY` and `NOTARY_PROFILE` from the environment or
`release.env` always win; otherwise `signing_defaults` (`common.sh`, used by `release_next.sh`,
`release.sh` and `doctor.sh`) takes:

- `APP_IDENTITY`: the only `Developer ID Application` identity that
  `security find-identity -v -p codesigning` lists. Lines with the same SHA-1 (one identity in
  two keychains) count as one. With none or several it refuses with
  `found N, set APP_IDENTITY` and lists the names (never the hashes).
- `NOTARY_PROFILE`: `ting`, the notarytool Keychain profile of the team.

Nothing secret is printed or stored. `doctor.sh` prints `APP_IDENTITY: <name> (from Keychain)` or
`(set)`, and `NOTARY_PROFILE: <name> (default)` or `(set)`.

### The store of the notary credentials

`release.sh` (in its preflight) and `doctor.sh` look for the profile with `select_notary_store`
(`common.sh`), in this order:

1. the login Keychain: `notarytool history` with
   `--keychain "$HOME/Library/Keychains/login.keychain-db"`;
2. the legacy store: the same check without `--keychain`, only when the first one answered
   `No Keychain password item found`. After any other error (a rejected login, the network, a
   locked Keychain) the login Keychain stays selected and the other store is not tried.

The release selects the store once. `submit`, `wait`, `log` and every repeated request use the same
one; a missing profile after the preflight is an error and starts no new selection. The output
names the store apart from the source of the profile name: `Notary credentials: login Keychain` or
`Notary credentials: legacy store, without --keychain`.

notarytool cannot read the legacy store while the screen is locked, so a release with it fails on a
locked Mac. Store the profile in the login Keychain once (notarytool asks for the credentials):

```bash
xcrun notarytool store-credentials ting --keychain "$HOME/Library/Keychains/login.keychain-db"
```

A profile that is only in the legacy store still works: `doctor.sh` counts no problem and prints
this command with the name of the profile. It never runs it. A profile that is in neither store is
a problem.

For an app with `SPARKLE_ACCOUNT`, `sparkle_tools` (`common.sh`, used by `appcast.sh`,
`release.sh` and `doctor.sh`) finds the tools of the pinned Sparkle 2.10.1, in this order:

1. `SPARKLE_BIN`, when it is set;
2. the cache `.build/sparkle-tools/bin`, when the first line of `.build/sparkle-tools/CHANGELOG`
   is `# 2.10.1`;
3. after `swift package resolve` (in a pinned app the locked resolution, and a mismatch stops), the SwiftPM artifact `.build/artifacts/sparkle/Sparkle/bin`,
   when its `CHANGELOG` is 2.10.1;
4. otherwise the official `Sparkle-2.10.1.tar.xz` of the GitHub release, downloaded into a
   temporary directory, checked against the sha256 pinned in `common.sh` (the asset digest of
   the release) and only then extracted into `.build/sparkle-tools`. A wrong sha256 refuses and
   leaves nothing in `.build/sparkle-tools`.

`doctor.sh` prints `Sparkle tools: <dir> (SPARKLE_BIN|cache|SwiftPM artifact|downloaded archive)`.
Without `SPARKLE_ACCOUNT` nothing is resolved or downloaded. `swift package clean` removes the
cache; the next release finds the tools again. Tests point the download elsewhere with
`RELEASE_SPARKLE_URL` and `RELEASE_SPARKLE_SHA256`.

## release.env

App facts live in `release.env` at the repository root, next to `version.env`. Only the first
two keys are required.

| Key | Meaning | Default |
| --- | --- | --- |
| `APP_NAME` | Bundle name without `.app`, also used in titles | required |
| `BUNDLE_ID` | `CFBundleIdentifier` | required |
| `APP_EXECUTABLE` | `Contents/MacOS` executable | `APP_NAME` |
| `LEGACY_BUNDLE_IDS` | Older identifiers that an installed copy may have | none |
| `ARCHIVE_PREFIX` | `dist/<prefix>-<version>-universal.zip` | `APP_NAME` without spaces |
| `CHECKSUMS_FILE` | Checksum manifest in `dist/` and on GitHub | `SHA256SUMS.txt` |
| `INSTALL_DIR` | Where releases are installed | `/Applications` |
| `GITHUB_REPO` | `owner/name`; empty means local signed builds only | none |
| `LANDING_SLUG` | Page `bobuk.io/apps/<slug>/` and the site feed; empty skips the site deploy | none |
| `RELEASE_SITE_DEPLOY` | The command that publishes the site after a release (environment or `release.env`); empty turns it off | `cm deploy landing` |
| `SPARKLE_ACCOUNT`, `SPARKLE_PUBLIC_KEY` | Keychain account and public EdDSA key; empty means no Sparkle | none |
| `APP_IDENTITY`, `NOTARY_PROFILE` | Signing identity and notarytool profile (environment or `release.env`) | see Defaults |
| `HOMEBREW_CASK` | Cask name in `bobuk-io/homebrew-tap`; needs `Scripts/homebrew_cask.rb` | none |
| `TEST_ARGS` | Extra `swift test` arguments | none |
| `EXTRA_TESTS` | Other suites after `swift test`, run with `bash -c`; never an update of the kit | none |
| `VERSION_SWIFT_FILE`, `VERSION_SWIFT_PREFIX` | A source file that repeats the version after the prefix | none |
| `BUNDLE_CHECK` | App-specific check of the built bundle (`.swift`, `.py` or an executable), given the app path | none |

## What every app provides

- `version.env` with `MARKETING_VERSION=X.Y.Z` and `BUILD_NUMBER=N`.
- `docs/releases/v<version>.md` for every published release.
- `Scripts/homebrew_cask.rb` with `@VERSION@` and `@SHA256@` when `HOMEBREW_CASK` is set.
- `Assets/AppIcon.png` (1024×1024), or its own renderer in `PACKAGE_ICON`.
- Optional `Scripts/Info.extra.plist` (more Info.plist entries; `@BUNDLE_ID@` is replaced) and
  `Scripts/App.entitlements`.

## Packaging

`Scripts/package_app.sh [debug|release]` is a kit entry point that runs `package.sh`. It honours
`ARCHES` (space separated), `APP_OUTPUT_DIR` (default `build/`), `SIGNING_MODE=adhoc|developer-id`
and `APP_IDENTITY`, writes `$APP_OUTPUT_DIR/$APP_NAME.app`, builds each architecture of the locked
revision with `--build-system native`, strips debug maps (`strip -S`) in release builds, embeds SwiftPM
frameworks (Sparkle) and resource bundles, and signs inside out with the Hardened Runtime and a
secure timestamp for Developer ID. Release builds of apps with `SPARKLE_PUBLIC_KEY` and
`LANDING_SLUG` get `SUFeedURL` (`https://bobuk.io/apps/<slug>/appcast.xml`) and `SUPublicEDKey`.

| release.env key | Meaning | Default |
| --- | --- | --- |
| `PACKAGE_ARCHES` | Architectures when `ARCHES` is unset | this Mac's |
| `PACKAGE_MENU_BAR` | `1` sets `LSUIElement` (menu-bar app without a Dock icon) | `1` |
| `PACKAGE_CATEGORY` | `LSApplicationCategoryType` | `public.app-category.utilities` |
| `PACKAGE_HELPERS` | More executables: `product:folder[:codesign-identifier]`, space separated; folder under `Contents` | none |
| `PACKAGE_RESOURCES` | Files copied into `Contents/Resources`; empty for none | `LICENSE THIRD_PARTY_NOTICES.md` |
| `PACKAGE_ICON` | Own icon renderer: a `.swift` script gets the output folder, another executable the output file | `Scripts/release/icon.sh Assets/AppIcon.png` |
| `PACKAGE_REFUSE_RUNNING` | `1` refuses to replace a running build | `0` |
| `PACKAGE_SPARKLE_IN_DEBUG` | `1` also gives debug builds the update feed | `0` |
| `MACOS_MIN_VERSION` | `LSMinimumSystemVersion` | `14.0` |

## Rules

- Never modify a ZIP after the appcast signed it. Never edit a published `appcast.xml`.
- The Sparkle private key stays in the login Keychain; the kit only reads the public key.
- `localize.py` writes `en.lproj` from the `L("…")` of the code and checks the other languages of an app that has
  them (`--check` writes nothing). It is for the app's own tests; the release does not run it.
- `check_privacy.swift` refuses home, build and temporary paths and key files in the bundle.
- The kit has no hosted CI. Run tests and releases locally.
