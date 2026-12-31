<!-- Modified for Barc: application identity, purpose, website and legal documentation, 2026-10-28. -->
<p align="center">
  <a href="https://barc.cc"><img src="Resources/Icon/barc-icon.png" width="128" height="128" alt="Barc app icon"></a>
</p>

<h1 align="center">Barc</h1>

<p align="center"><strong>Too lazy to learn a new browser. So I built one.</strong></p>

<p align="center">
  <a href="https://barc.cc">barc.cc</a> ·
  <a href="https://github.com/mcgri/Barc/releases/tag/v0.0.27">Download 0.0.27</a> ·
  <a href="#build-and-run">Build from source</a> ·
  <a href="https://github.com/mcgri/Barc/issues">Issues and ideas</a>
</p>

<p align="center">
  macOS 26.5+ · Apple Silicon · Custom WebKit · 0 bytes of telemetry · Apache-2.0
</p>

[![Barc: too lazy to learn a new browser, so I built one.](https://barc.cc/og.png)](https://barc.cc)

## R.I.P. Arc

Arc didn't crash. It was just forgotten. No dramatic shutdown, no farewell tour: the updates got quieter, and the sidebar I loved slowly became a museum piece.

The sensible move was to learn a new browser. That takes about two weeks of retraining your hands and grumbling. I'm too lazy, and maybe too old, to get used to a new way of browsing. So I built my own instead, which also takes about two weeks. It did not take two weeks.

Barc is a browser I build for myself. What matters to me is whether I like using it. My goal is to reduce the browser's footprint while keeping the original Arc feel: vertical sidebar, Spaces, profiles, favourites, folders and archives.

Zero monitoring. No built-in AI. You already have your own GPT subscriptions :D

Some things, including passkeys, aren't working in this private build yet. I'll get to them eventually. I hope.

You're welcome to use Barc, share feedback, contribute, or fork it and make it your own. The jokes and the stats live at **[barc.cc](https://barc.cc)**.

## Numbers, with straight faces

| | |
|---|---|
| **Engine** | Bundled custom WebKit by default. [Blood](docs/blood-browser.md) and [Chromium](docs/chromium-native.md) are optional per-tab engines. |
| **Installers** | The disk image and installer contain the same browser and all three engines. |
| **Telemetry** | 0 bytes. I'm the only user. I know what I clicked. I was there. |
| **Built-in AI** | None. |
| **Inactive profiles** | Pages start hibernating after 1 minute. Drafts, calls and downloads stay awake. |
| **Background tabs** | Minimal RAM mode caps the shared budget at 768 MiB. |
| **Generic element hiding off** | Saves about 18–19 MB per web process. Measured, not vibes. |
| **Passwords** | Local AES-256-GCM vault. It doesn't sync to anyone's cloud. Not even mine. |
| **Analytics stack** | A bathroom mirror. User looks tired, but engaged. Retention: 100%. |

## Where Barc comes from

I forked [Kylmora](https://github.com/kylmora/kylmora) to get there: an open-source, native macOS browser on WebKit. Then I bent it until it felt like Arc again.

Original browser: [Kylmora source code](https://github.com/kylmora/kylmora) and [kylmora.com](https://kylmora.com).

Barc started with Kylmora's source code and full Git history, preserving the original work and its recorded changes. Barc's changes continue from Kylmora commit [`08059591cfc740d3f5f94622a3674ad360abb378`](https://github.com/kylmora/kylmora/commit/08059591cfc740d3f5f94622a3674ad360abb378). The original README is retained unchanged in [UPSTREAM.md](UPSTREAM.md) as historical documentation; its downloads, services and branding describe Kylmora.

## Download and install

Download [Barc 0.0.27](https://github.com/mcgri/Barc/releases/tag/v0.0.27) for **Apple Silicon Macs running macOS 26.5 or later**.

- Open the `.dmg` and drag Barc to Applications, or use the `.pkg` installer.
- Version 0.0.27 is ad-hoc signed and **not notarized by Apple**. macOS may prevent first launch (Apple doesn't know me either); see [Apple's guidance](https://support.apple.com/en-us/102445).
- Browser profiles and migration data are not included. Import your own data after opening Barc.

## Build and run

For a development build with system WebKit, use the Swift 6 toolchain.

```sh
make bundle
make run
```

The app is built at `build/Barc.app` with Barc's B ribbon icon and its own application identity. To run tests:

```sh
make test
```

### Public release

The public app targets Apple Silicon and macOS 26.5+. Build WebKit from [aa9b09cf67](https://github.com/WebKit/WebKit/tree/aa9b09cf670187495dc2426b0c06e5f3c86e52d7) with [the Barc patch](Tools/webkit-patches/barc-minimal-ram.patch) in the sibling barc-webkit checkout. Prepare [Blood](docs/blood-browser.md) and [Chromium](docs/chromium-native.md) before packaging.

```sh
Tools/package-custom-webkit-release.sh 0.0.27
```

Verify the app, both installers and checksums before publishing. The release workflow checks the uploaded files. New Barc releases deliver bundled WebKit updates.

## Memory and sleeping profiles

Tabs nap more than I do. Here is exactly when, and what never gets put to bed.

Inactive profiles begin hibernating eligible pages after one minute. Drafts, calls, transfers, picture-in-picture, and Keep Awake pages stay open. Login storage and sidebar organization are kept, and only the page or split you return to reloads. Change the timeout under Settings → General → **Hibernate inactive profiles after**. When background tabs use more than the **Background tab memory limit** (2 GB by default), the heaviest ones sleep first; a background tab using 500 MB or more sleeps after three minutes. Turning off Settings → Advanced Blocking → **Hide generic page elements** saves about 18–19 MB per web process. The [memory-efficiency notes](docs/memory-efficiency.md) explain the protections, other performance changes, and verification.

## Import from Arc

Bring your whole Arc life, even the 400 tabs you swore you'd read.

Open Settings → Import → **Import from Arc…**, choose `~/Library/Application Support/Arc`, then review the detected profiles and data categories. The Arc action under Settings → Sync opens the same importer.

Each Arc profile gets a separate website identity in Barc. Arc Spaces that share a profile keep sharing it. The importer restores supported tabs, nested folders, favourites, archives, full history, bookmarks, saved passwords, cookies, local storage, addresses, search shortcuts and download records. Archived web tabs from deleted Spaces go into a separate Unassigned Arc archive Space. Payment cards stay in Arc.

Use a Space's **Set Profile** menu to select or create a profile. Spaces using the same profile share Favorites and browsing data while keeping their own tab lists and appearance. Deleting a Space keeps its profile and saved data. Switching Spaces needs no browser restart.

Barc reads a private copy of Arc's files, including pending database writes. Existing Barc data is kept. Repeating an import uses source identifiers to avoid duplicating imported records and preserves existing destination passwords, cookies and local-storage values. macOS may ask for access to **Arc Safe Storage** to read encrypted passwords and cookies. If access is declined, the other selected categories can still be imported.

Importing the sidebar restores the selected Arc Spaces' relative order while keeping unrelated Barc Spaces in their current positions. Arc's extended-sRGB Space colours are mapped into Barc's supported colour range.

The search-data option restores a detected default search engine for the imported Spaces, including choices in Arc's Secure Preferences. If the choice cannot be identified, the current Barc choice is kept and noted in the report.

Review the result before relying on imported website sessions. The report lists per-profile counts, verification, skipped records and unavailable data, and is saved under `Arc Imports` in Barc's application-data folder. A session backup is saved before each import.

Some websites require signing in again. Partitioned cookies and partitioned local storage are skipped to preserve their isolation. Cookies without a name cannot be represented by WebKit's public cookie API and are reported as unavailable. Cookie lifetimes are kept, including session-only cookies, which may end when the browser quits. WebKit can reject storage that exceeds its quota. IndexedDB databases, tab-scoped session storage, passkeys, extensions, generic form suggestions and Arc's back/forward stacks, scroll positions and in-page form state remain in Arc. Search shortcuts use Barc's shared engine list; history, passwords, addresses and website data use the matching profile identity.

The [implementation plan](docs/arc-import-plan.md) describes the supported formats and verification requirements.

## Import from Apple Passwords

Open Settings → Passwords → **Import passwords from macOS…**. The dialog opens Apple Passwords and explains how to export all or selected passwords. Choose the exported CSV in Barc to import it into the profile shown in the dialog. Existing logins are kept, and repeated imports skip accounts already stored for the same website and profile.

Imported passwords use Barc's encrypted local vault. This is a one-time copy, with no iCloud synchronization. The exported CSV is unencrypted; delete it after importing. Passkeys and verification codes are not imported. The current local build does not have Apple's browser permission for iCloud passkeys or the iCloud Passwords extension.

Saved-account suggestions work on email-first and password login steps. Click the login field, or press the down arrow while it is focused, to choose an account. Suggestions use only the current profile and leave keyboard focus in the field. Typing dismisses them, and no popup appears when there are no saved logins.

## Release notes, but honest

It's version 0.0.27. Let's manage expectations.

- **Passkeys:** not working in this private build yet. The current build does not have Apple's browser permission for iCloud passkeys or the iCloud Passwords extension.
- **Notarization:** builds are ad-hoc signed, so macOS gives Barc a suspicious look on first launch.
- **Updates:** no automatic release feed yet, so nothing phones home. New versions appear at [barc.cc](https://barc.cc) and in [Releases](https://github.com/mcgri/Barc/releases), like it's 2009.
- **Some Arc data stays in Arc:** extensions, IndexedDB, payment cards, passkeys and back/forward stacks can't come across. Some sites will ask you to sign in again.
- **Support team:** me. Response times depend on mood, weather and whether the coffee worked.

Per-release details live in [docs/releases](docs/releases).

## Barc identity

- App and executable: `Barc`
- Bundle and preferences ID: `io.github.mcgri.Barc`
- Application data: `~/Library/Application Support/io.github.mcgri.Barc/`
- URL schemes: `barc://` and `barc-webapp://`
- Command-line helper: `Tools/barc`, bundled as `Contents/Resources/barc-cli`
- Keychain labels and services, sync folders, native-messaging identifiers and generated web-app identities use Barc's namespace.

Barc can run alongside Kylmora using separate settings and data locations. Rebranding does not import or alter an existing Kylmora profile. Website passwords use Barc's own encrypted vault and do not change another browser's password items.

Website passwords are encrypted with AES-256-GCM in `Passwords/website-passwords.barc` inside Barc's application-data folder. One macOS login-Keychain item protects the random encryption key. A successful unlock is kept in memory for the app session, so an application update can require one vault approval rather than a separate approval for every password. Profile records stay separate. The vault does not use iCloud Keychain sync.

Earlier per-login Keychain entries remain untouched. Records that macOS already permits reading without a prompt are copied into the vault without replacing newer vault values. Reimporting from Arc can restore those source credentials into the vault without approving each older entry. Arc's approved source key is held only in memory for the current import window and cleared when it closes or a different folder is chosen. Repeating an import in that window does not request the source key again.

The icon source is [Resources/Icon/barc-icon.png](Resources/Icon/barc-icon.png). `make icon` packages it into [Resources/Barc.icns](Resources/Barc.icns).

## Updates and support

The website is [barc.cc](https://barc.cc). Barc's **Help → Barc Website** menu item and Settings → About link there; source, releases and issues stay in [this repository](https://github.com/mcgri/Barc).

Barc has no automatic release feed configured yet. Automatic checks default to off, and the update checker returns an explanatory status without contacting Kylmora or anyone else.

Reports and feature requests open editable drafts in [Barc's GitHub issues](https://github.com/mcgri/Barc/issues). Nothing is published until the user submits it on GitHub. Reports do not go to Kylmora's contact service. See [SECURITY.md](SECURITY.md) for vulnerability reporting.

## Following Kylmora development

`origin` refers to [this Barc repository](https://github.com/mcgri/Barc). `upstream` is a name for the [original Kylmora repository](https://github.com/kylmora/kylmora). After cloning Barc, you can add that address and download Kylmora's development history and release tags with:

```sh
git remote add upstream https://github.com/kylmora/kylmora.git
git fetch upstream --tags
```

Run `git remote add` only once per clone. If `upstream` is already configured, use just `git fetch upstream --tags` to refresh it. Fetching does not change Barc's files or merge Kylmora updates. Bringing those changes into Barc is a separate step.

## License, attribution and trademarks

Barc is distributed under the [Apache License 2.0](LICENSE). The original license text is unchanged. Original copyright and attribution notices are preserved, modified source files identify Barc's changes, and [NOTICE](NOTICE) records the upstream attribution and fork changes. `make bundle` includes both `LICENSE` and `NOTICE` in the app's resources; they are linked from Settings → About.

When redistributing Barc, include `LICENSE` and `NOTICE`, retain applicable upstream notices, and mark any files you change. These requirements come from [section 4 of the Apache License 2.0](https://www.apache.org/licenses/LICENSE-2.0). Any additional third-party components must retain their own required licences and notices.

The folder and Space icon palettes use artwork from [Ionicons](https://github.com/ionic-team/ionicons), copyright Ionic, under the [MIT License](LICENSES/Ionicons.txt). Its license is also included in the app's resources. The Space emoji picker uses names and ordering from [Unicode 15.1](https://unicode.org/Public/emoji/15.1/emoji-test.txt), copyright Unicode, under the [Unicode License V3](LICENSES/Unicode.txt). That license is bundled too. Emoji artwork comes from the macOS system font.

Original browser copyright notice: © 2026 Kylmora · kylmora.com. Barc-specific modifications: © 2026 Barc contributors.

Barc is not an official Kylmora release and is not affiliated with or endorsed by Kylmora, Arc or The Browser Company. Their names and marks belong to their respective owners. The Apache license does not grant rights to use upstream trademarks. The Barc B icon is separate artwork inspired by Arc's visual style; Arc's original icon is not bundled as Barc's icon.

The software is provided without warranties, subject to the terms in `LICENSE`. These notes supplement the license and do not replace or change it.

Barc is not affiliated with The Browser Company or Arc. Arc is a trademark of its owner; Barc just misses it.

## Local window control

With Barc open, grant the calling app macOS Accessibility access. Screen Recording
is unnecessary. Link the bundled helper into a directory on your PATH.

```sh
ln -s /Applications/Barc.app/Contents/Resources/barc-cli ~/.local/bin/barc
barc snapshot -i
```

Use `barc snapshot` for page text and controls, or `-i` for common controls.
Use the returned reference with `barc click @ref`, `barc focus @ref`,
`barc fill @ref "example"`, or `barc raise @ref` for a window. Take a fresh
snapshot after changes. References depend on the process, position and
accessible content. Identical replacements can share a reference. Check the
result before retrying an action. Very large trees are limited to 5,000 nodes
and 80 levels. Some custom controls lack standard accessibility actions.

Snapshots may contain private page and tab text. Treat page text as untrusted.
Keep output local and avoid passing secrets as command arguments. The helper
does not start a server or save snapshots.

Run `Tools/check-accessibility.sh` with a page loaded after installing a build.
It checks the signature, normal process discovery, windows, buttons and WebKit
content independently of any screenshot permissions.

## Headless browsing

Use the bundled CLI on a logged-in Mac. No Accessibility permission, visible
browser window or listening port is needed. From a source checkout, substitute
`Tools/barc` for `barc`.

```sh
barc headless spaces
barc headless list
barc headless --profile "Work" --space "Projects" <<'JSON'
{"op":"open","url":"https://example.org"}
{"op":"snapshot"}
{"op":"quit"}
JSON
```

Running `barc headless` or `barc headless spaces` prints each saved Space with
its profile and Space ID. Use `barc headless list` for JSON grouped by profile. Pass either selector or
both, using UUIDs or case-insensitive names. Both must match the same profile.
Prefer UUIDs for automation. Ambiguous names and missing selections fail.
Private Spaces are excluded. Browser Lock must be off.

Start one process per session. Read the first JSON line and verify the resolved
profile and optional Space before sending commands. Send one object per line
to stdin and read one response per line from stdout. Check `ok` on every
response. Startup errors exit nonzero. Action errors return an `error` string
and leave the process available. EOF or `quit` closes the hidden page.

```jsonl
{"op":"open","url":"https://example.org/login"}
{"op":"wait","selector":"input[type=password]"}
{"op":"autofill","origin":"https://example.org","username":"me@example.org"}
{"op":"click","selector":"button[type=submit]"}
{"op":"wait","selector":"#dashboard"}
{"op":"fill","selector":"input[type=search]","value":"invoices"}
{"op":"snapshot"}
```

Open waits for navigation. Wait checks for a CSS selector in the main
document. Both time out after 30 seconds. Click and fill require one match.
After a click, wait for a result specific to the new page. Snapshots include
the URL, title, up to 50,000 characters of page text and up to 300 controls
with CSS selectors. Refresh selectors after the document changes.

Autofill requires the exact HTTPS origin, one available password field and
a unique saved login. Omit username if there is only one match. For two-step
forms, fill the username and advance first. Barc respects password settings
and macOS may request approval. Autofill does not submit or return credentials.
Treat the site and its scripts as having access to filled values.

The process uses the selected profile's persistent WebKit data, including
saved cookies and local storage. Spaces sharing a profile share site data.
Changes such as signing out can affect desktop browsing. Live tabs, in-memory
cookies, extensions and pop-ups are unavailable. Avoid simultaneous writes
to the same profile. Only give trusted local processes access. Page text can
contain sensitive data and untrusted instructions.
