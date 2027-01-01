# Releasing Stow

How a signed, notarized `Stow-<version>.dmg` and its Sparkle `appcast.xml` are built (#32, #34,
#35). The **Release** workflow stops at a **draft** GitHub release; a person publishes it (the human
gate). Publishing triggers the Homebrew cask workflow (`.github/workflows/homebrew-cask.yml`), which
renders and audits the cask, commits `Casks/stow.rb` to
[Beastry/homebrew-tap](https://github.com/Beastry/homebrew-tap) when `HOMEBREW_TAP_TOKEN` is set, and
then tests the install on a Mac.

| Piece | What it does |
| --- | --- |
| `scripts/package.sh` | Archives Release (Universal 2), re-signs every piece inside-out with Developer ID — each `7zz` (`Engine/7zz.entitlements`), Sparkle's helpers (`Installer.xpc`, `Downloader.xpc` with its own entitlements, `Autoupdate`, `Updater.app`) then `Sparkle.framework`, both `StowEngine.xpc` copies, the Quick Look and Finder extensions, then the app — with hardened runtime, a secure timestamp and the App Sandbox entitlements Xcode gave each target. Notarizes and staples the app, builds the DMG (Stow.app + /Applications link, LZMA), signs, notarizes and staples the DMG, then verifies. Output: `build/release/`. |
| `scripts/verify-app-bundle.sh` | `--mode adhoc\|signed\|notarized`: layout (Sparkle's helpers included), Universal 2, sandbox on every executable we build (Sparkle's helpers run outside it by design), the Sparkle keys and mach-lookup exceptions, no `get-task-allow`, size limits for the app and the DMG (#515), `codesign --verify --deep --strict`; signed adds Developer ID authority, Team ID, runtime and timestamp on every piece; notarized adds `stapler validate` and `spctl -a -vvv` for app and DMG. Ad-hoc CI packages omit hardened runtime because its library validation requires a Team ID to load Sparkle; distributed Developer ID builds keep it. |
| `scripts/smoke-test-app.py` | Packaging also launches the final app in its empty welcome snapshot scene and requires a fresh rendered window within 30 seconds. This catches dynamic library loading failures that static signature checks miss; it works with a locked screen and never starts the updater. |
| `scripts/check-release-build.py` | Drives a copy of a finished app through what only finished builds have got wrong: archives in Downloads, copying, extracting, everyday tasks, USB sticks, dragging out, closing windows, Glance, quitting. The step before publishing (below). |
| `scripts/generate-appcast.sh` | Signs the notarized DMG with Stow's EdDSA key (Sparkle's `sign_update`, key on stdin only), checks the signature against the app's `SUPublicEDKey` (CryptoKit, `scripts/sparkle-ed25519.swift`), refuses a build number that isn't above the published appcast's, and writes `appcast.xml` (version, build, length, `edSignature`, `minimumSystemVersion`, release page link, optional Markdown notes from `website/release-notes/v<version>.md`). Skips without `SPARKLE_ED_PRIVATE_KEY`. |
| `scripts/fetch-sparkle.sh` | Finds Sparkle's tools for the pinned version (Xcode's resolved package, else the checksum-verified download). |
| `.github/workflows/release.yml` | Runs the above on the `xcode-27` runner with a temporary keychain. |
| `ci.yml` → `universal` | On every PR: an ad-hoc dry run of `package.sh` on the Release build, then of `generate-appcast.sh` with a throwaway key (no secrets). |

## GitHub secrets

Set on `Beastry/stow` → Settings → Secrets and variables → Actions. Values never go in the repo,
in an issue, or in chat.

**Signing — already provisioned:**

| Secret | Content |
| --- | --- |
| `DEVELOPER_ID_P12_BASE64` | The Developer ID Application certificate + private key, exported as `.p12`, base64 |
| `DEVELOPER_ID_P12_PASSWORD` | The password chosen when exporting that `.p12` |
| `DEVELOPER_ID_IDENTITY` | `Developer ID Application: Xincao Xu (YNQ2233752)` |
| `APPLE_TEAM_ID` | `YNQ2233752` |
| `KEYCHAIN_PASSWORD` | Any random string; locks the throwaway CI keychain (a random one is used if empty) |

The `.p12` holds only the leaf certificate. The workflow imports Apple's *Developer ID Certification
Authority* (G2) intermediate from apple.com (SHA-256 pinned) when the runner doesn't have it.

> **The certificate expires on 2027-02-02.** Before then, create a new Developer ID Application
> certificate on Mac mini A (Xcode → Settings → Accounts → Manage Certificates, or
> developer.apple.com → Certificates), export it as below, and replace `DEVELOPER_ID_P12_BASE64`
> and `DEVELOPER_ID_P12_PASSWORD` (and `DEVELOPER_ID_IDENTITY` if the name changes). Apps signed
> and notarized before expiry keep launching; only new builds need the new certificate.

**Notarization — provisioned:**

| Secret | Content |
| --- | --- |
| `ASC_API_KEY_ID` | App Store Connect API key ID (10 characters) |
| `ASC_API_ISSUER_ID` | Issuer ID (UUID shown above the keys list) |
| `ASC_API_KEY_P8_BASE64` | The downloaded `AuthKey_<KEYID>.p8`, base64 |

**Updates (#35, Sparkle) — provisioned:**

| Secret | Content |
| --- | --- |
| `SPARKLE_ED_PRIVATE_KEY` | Stow's **own** Ed25519 private key in Sparkle's exported format (base64 of the 32-byte seed, what `generate_keys -x` writes) |

Its public half is `SUPublicEDKey` in `project.yml` (and the committed `App/Info.plist`):
`w/8KK7rFz8EqDr/3GTf/oncwRrzfnsh1Jucno8bdKMo=`. The key was generated for Stow alone (never reuse
another app's, e.g. MijiaBar's) and piped straight into the secret; **no other copy exists**. A
GitHub secret can't be read back, so it can't be exported later either. Without the secret no
appcast is made; the release workflow fails if the secret doesn't match `SUPublicEDKey`.

Every installed copy trusts only that public key. Until the first public release ships, replacing
the pair costs nothing: generate a new one (`generate_keys` on a Mac, then `generate_keys -x` to
export it, or any Ed25519 tool producing the same format), `gh secret set SPARKLE_ED_PRIVATE_KEY`
from stdin, and change `SUPublicEDKey`. **After** a release is public, installed copies keep
trusting this key, so losing it makes updating them hard (they reject updates signed with any other
key); if you rotate it before then, keep an offline backup of the new one.

### Exporting the `.p12` (Mac mini A)

1. Keychain Access → *login* keychain → *My Certificates* → expand
   **Developer ID Application: Xincao Xu (YNQ2233752)** and check the private key is under it.
2. Select the certificate (not the key alone) → File → Export Items… → format *Personal Information
   Exchange (.p12)* → save to a temporary folder outside any repository → set a **new** password.
3. Upload, then delete the file:

   ```sh
   base64 -i /tmp/stow-devid.p12 | gh secret set DEVELOPER_ID_P12_BASE64 -R Beastry/stow
   gh secret set DEVELOPER_ID_P12_PASSWORD -R Beastry/stow        # prompts; paste the password
   gh secret set DEVELOPER_ID_IDENTITY -R Beastry/stow -b 'Developer ID Application: Xincao Xu (YNQ2233752)'
   gh secret set APPLE_TEAM_ID -R Beastry/stow -b YNQ2233752
   openssl rand -hex 24 | gh secret set KEYCHAIN_PASSWORD -R Beastry/stow
   rm -P /tmp/stow-devid.p12
   ```

### Creating the App Store Connect API key

1. [App Store Connect → Users and Access → Integrations → App Store Connect API](https://appstoreconnect.apple.com/access/integrations/api)
   (Account Holder or Admin; request access once if the tab asks).
2. *Team Keys* → **+** → name it `Stow notarization` → access **Developer** (enough for
   `notarytool`) → Generate.
3. Note the **Key ID** and the **Issuer ID**, then **Download API Key** — `AuthKey_<KEYID>.p8` can
   only be downloaded once.
4. Upload, then delete the file:

   ```sh
   gh secret set ASC_API_KEY_ID -R Beastry/stow -b '<KEYID>'
   gh secret set ASC_API_ISSUER_ID -R Beastry/stow -b '<issuer uuid>'
   base64 -i ~/Downloads/AuthKey_<KEYID>.p8 | gh secret set ASC_API_KEY_P8_BASE64 -R Beastry/stow
   rm -P ~/Downloads/AuthKey_<KEYID>.p8
   ```

Check with `gh secret list -R Beastry/stow` (names only; values can't be read back).

**Homebrew tap push — provision once:**

`GITHUB_TOKEN` from the Stow workflow cannot write to another repository. The cask workflow needs a
fine-grained personal access token scoped **only** to `Beastry/homebrew-tap`:

| Secret | Content |
| --- | --- |
| `HOMEBREW_TAP_TOKEN` | Fine-grained PAT: Resource owner **Beastry**, repository access **Only select repositories** → `homebrew-tap`, permission **Contents: Read and write** (no other scopes). Expiration: 1 year or less; rotate before expiry. |

Create the token at [GitHub → Settings → Developer settings → Fine-grained tokens](https://github.com/settings/personal-access-tokens), then:

```sh
gh secret set HOMEBREW_TAP_TOKEN -R Beastry/stow   # paste the token when prompted
```

Without the secret, a published release still builds and uploads the `homebrew-cask` artifact, but
the tap-push step fails with a clear error (draft → publish stays the only ship switch).

Install from the tap: `brew install --cask Beastry/tap/stow`.

## Making a release build

1. Bump `MARKETING_VERSION` in `project.yml` in a PR (or pass the version to the workflow).
   Optionally add Markdown release notes as `website/release-notes/v<version>.md`; Sparkle's update
   window shows them (the GitHub release page is always linked as the full notes).
2. Actions → **Release** → *Run workflow* on `main`: version (empty = `project.yml`), build number
   (empty = the commit count of `main`), *draft-release* on. Pushing a tag `v<version>` does the same.
3. The run uploads the DMG, its `.sha256`, `appcast.xml`, dSYMs and notary logs as an artifact. If it
   is notarized (and *draft-release* is on, or a tag was pushed) it also creates or updates the
   **draft** release `v<version>` with the DMG, `.sha256` and `appcast.xml`. A draft doesn't create
   the tag; publishing it does. The workflow refuses to touch a release that is already published,
   and the tag push that publishing makes skips the build (a short check job, then nothing).
4. Download the DMG on a clean Mac, open it, drag Stow to Applications and launch: Gatekeeper must
   not warn (ROADMAP tests #17). Then publish the draft by hand. Publishing starts the **Homebrew
   cask** workflow: it audits the cask, pushes `Casks/stow.rb` to `Beastry/homebrew-tap` (with
   `HOMEBREW_TAP_TOKEN`), then installs it once on a Mac, which can wait a while for one (#492).
   Drafts never trigger that push.

**When to release.** Every one or two weeks, with what has been merged by then. Sooner only for a fault that loses
files, crashes Stow or keeps archives from opening. Between the draft and publishing, use the draft's app for two or
three days, as your own Stow: some faults only show in ordinary use.

**Before publishing, run the long test on the draft's app.** Check out the commit the draft was built from, mount the
DMG and run

```sh
scripts/long-release-test.py /Volumes/Stow/Stow.app
```

on an unlocked Mac that's plugged in and left alone, overnight for example; it takes a little over two hours. CI can't do
this: it runs each test once, with the same archives every time, on Macs that are often hard to get. This one uses
new archives and new sequences each time, so it finds what shows once in a thousand. **Publish only when every line
of its table says `ok`. A failure that nobody can explain holds the release, also when it doesn't come back the
second time.** Rare faults look just like that: #460 closed most windows without a crash. When it's explained,
fixed or shown to be the test's own, run that part again (`--only`). `speed` compares with the installed Stow, or
with `--previous`: what got slower without a reason counts as well (#571).

It starts with the check of the finished app, which can be run by itself, in about five minutes:

```sh
scripts/check-release-build.py /Volumes/Stow/Stow.app
```

Every line of that table has to say `ok` as well. It drives a copy that keeps Stow's sandbox and has settings of its own; the installed Stow isn't touched.
Each part is there because a release or a build on its way to one had that fault, and tests didn't show it:

| Part | What it caught, or would have |
| --- | --- |
| `folders` | 0.1.24 hung on every archive in Downloads until a macOS question was answered, and had to be withdrawn. Uses a name macOS has never been asked about, as every new user's Mac hasn't, and reads macOS's log, which takes an administrator's account (`check-protected-folder.sh`). |
| `opening` | The first fix for that copied every archive in full and looked fine (#533). |
| `extracting` | The files are the ones that were packed, and written once (#534). |
| `everyday` | Nothing yet: it does whole tasks in one go, as #570 asks. Preview, close, open again, extract some of it; and an app from a disk image over an older one, where Cancel has to keep the old one. |
| `closing` | Closing a window crashed Stow in up to one close out of four on a busy Mac (#460). |
| `glance` | Glance and back, and quitting: no hang, no crash, nothing left running. |
| `disks` | Up to 0.1.26 nothing could be extracted to a FAT32 stick, and no links to an exFAT one (#559). |
| `forward` | Up to 0.1.27 Glance stayed behind another app when Stow was opened again with the Tray open (#561). Every state Stow can be in, opened again in three ways. |
| `update` | What the version before had open is still in Open Recent. Only with `--previous`, which the long test gives it. |

A build that fails `folders` may leave a question from macOS on the screen, about “StowFolderCheck”. The answer
doesn't matter. What the check can't see: the copy isn't signed by the team, so hardened runtime, notarization
and the App Group are left to `verify-app-bundle.sh` and the first launch on a clean Mac (step 4). Nor does the copy
update itself, which only builds signed by the team do: update the installed Stow right after publishing, and look.

GitHub runs what its Macs can show: `opening`, `extracting` and `glance`, in CI on the app it packages and in the
release workflow on the app it has signed, before there's a draft. The release workflow adds `group`: whether
Stow really writes to its App Group, which up to 0.1.16 it never did, and said nothing (#431). Tried on a runner,
`opening` fails 0.1.23, `extracting` the commit before #529, and `group` 0.1.16.

**`folders` and `closing` are only checked by the command above.** On the runners, with macOS 27.0.1, 0.1.24 opens
an archive in Downloads without a question, and Stow from before #529 closed 42 first windows without a crash
(macOS 27.3: 17 crashes in 46). A pass there would mean nothing, so the script says `NOT CHECKED` before 27.3,
and nothing from GitHub replaces the command. Try them there again once the runners have 27.3.

If a published release turns out bad, `gh release edit v<previous> --latest` stops the update feed from
offering it, and *Homebrew cask* › *Run workflow* with the previous version puts the tap back. Nothing is
deleted; Macs that have the bad release keep it until the next one, which needs a higher version.

The long test measures memory too. By itself, on a Release build of the release commit (#441):
`xcodebuild -project Stow.xcodeproj -scheme Stow -configuration Release -derivedDataPath build build`,
then `scripts/measure-memory.sh` and `scripts/register-extensions.sh /Applications/Stow.app`.
Every closed step must stay within its budget (DEVELOPING.md). Note the summary in the release PR,
and compare it with the last release's: a step that grows between releases is worth a memory graph
(`--memgraph`) even within budget.

### Sparkle updates

- **Feed:** `SUFeedURL` = `https://github.com/Beastry/stow/releases/latest/download/appcast.xml`.
  GitHub resolves `latest` to the newest *published*, non-pre-release release, so a draft (or a
  pre-release) is never offered to anyone, and publishing the draft is the one switch that ships
  both the download and the update. No Pages deploy or commit per release; each release carries a
  one-item appcast, which is all Sparkle needs (no delta updates). Don't mark a release as
  pre-release if it should update people, and don't delete `appcast.xml` from the latest release.
- **Repository transfer compatibility:** versions released before the Beastry migration request
  the feed and assets under `skyswordw/stow`. Preserve GitHub's repository redirects and verify
  both feed URLs and the older appcasts' DMG links after infrastructure changes. Never recreate
  a repository or fork at `skyswordw/stow`, which would remove those redirects. Keep the existing
  Sparkle key pair and Apple signing identity for this repository move.
- **Build numbers:** Sparkle compares `CFBundleVersion`. The workflow and `package.sh` default it to
  the commit count, which only grows on `main`; `generate-appcast.sh` fails if it isn't above the
  published appcast's. Re-running a release for the same commit gives the same number: fine for
  re-building a draft, but a new release needs a new commit (or a higher *build-number*).
- **In the app:** Sparkle 2.10 via Swift Package Manager. Sandboxed setup per Sparkle's guide:
  `SUEnableInstallerLauncherService` + the `-spks`/`-spki` mach-lookup exceptions in
  `App/Stow.entitlements`; `SUEnableDownloaderService` keeps update downloads in Sparkle's
  service. The main app's network-client entitlement is required by WebKit for Office/HTML
  Quick Look; the archive engines and their 7-Zip children must remain without network entitlements.
  Only Developer ID release builds start the updater (`App/Updates/UpdatePolicy.swift`); Debug,
  ad-hoc, tests and `-Stow…` demo scenes never do. Checks run daily (`SUEnableAutomaticChecks`), and
  installs ask first unless people turn on automatic installs in Settings › General › Updates.
- **The first release with Sparkle** is the first one that can update itself; whatever people
  install before it has to be replaced by hand once.

### App Group Finder hand-off (#32)

`App/Stow.entitlements` and `FinderSync/StowFinderSync.entitlements` both list
`YNQ2233752.app.stow.Stow`, Team-ID-prefixed rather than `group.…`: Stow ships with Developer ID
and no provisioning profile, and macOS only honours `group.` ids that a profile authorizes
(otherwise a launch prompt or a refused launch). If the Team ID ever changes, update both
entitlements and `AppGroup.teamID` in `Handoff/AppGroup.swift`. Builds signed with that Team ID
share the container for the one-time Finder mailbox and the menu settings, and read Tray packets
there from a helper that 0.1.17–0.1.19 may have left running (#440); ad-hoc / CI builds fall back
to the private pasteboard because macOS only opens the group to binaries signed with the Team ID
(#431). `scripts/verify-app-bundle.sh` checks the group is on the app and the Finder extension in
every mode, and that the bundle has no Tray helper.

What each credential state produces:

| Secrets present | Result |
| --- | --- |
| none, or a pull request | ad-hoc `Stow-<v>-unsigned.dmg` (dry run) |
| signing only | Developer ID signed `Stow-<v>.dmg`, **not notarized**, no draft release |
| signing + notarization | signed, notarized, stapled `Stow-<v>.dmg` + draft release |

## Locally (Mac mini A)

```sh
zsh scripts/fetch-7zip.sh
# Once: a notarytool profile for Stow (Apple ID + app-specific password, or the API key above)
xcrun notarytool store-credentials Stow-notary --key AuthKey_<KEYID>.p8 --key-id <KEYID> --issuer <issuer>
VERSION=0.1.0 TEAM_ID=YNQ2233752 NOTARY_PROFILE=Stow-notary scripts/package.sh
# Appcast, with the key in a file outside any repository (never commit it):
SPARKLE_ED_KEY_FILE=~/stow-private/sparkle_ed25519.key scripts/generate-appcast.sh build/release/Stow-0.1.0.dmg
```

`SIGN_IDENTITY` defaults to the first *Developer ID Application* identity in the keychain;
`SIGN_IDENTITY=-` makes an ad-hoc dry run. Without `NOTARY_PROFILE` (or `ASC_API_KEY_*`) the build
is signed but not notarized; `REQUIRE_NOTARIZATION=1` turns that into an error.

## If notarization fails

`build/release/notary-<app|dmg>-log.json` (also in the workflow artifact) lists every rejected
file. Typical causes: a binary without hardened runtime or timestamp, `get-task-allow`, or an
unsigned nested executable — `verify-app-bundle.sh --mode signed` catches these before upload.
