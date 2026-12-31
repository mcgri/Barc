# Experimental Blood tabs on Apple Silicon

Barc ships custom WebKit and includes Blood as an opt-in engine. To build a development app for testing Blood on an Apple Silicon Mac, run these commands from the Barc checkout after installing the usual Barc build dependencies.

```sh
make setup-blood
./Tools/blood-native/build-blood-native.sh --source /path/to/blood-browser-0.1.13
make bundle-blood
```

The first command downloads Blood Browser v0.1.13 and verifies both the archive and the executable. The second builds a separate window helper from the v0.1.13 source tree. The last produces `build/Barc-Blood.app`. For an existing verified binary, replace the first command with `./Tools/setup-blood-browser.sh --from /path/to/blood-browser`. Node is unnecessary.

## Try a tab

1. Quit the regular Barc app first. The experimental build uses the same Barc bundle identifier and settings.
2. Open Barc-Blood and enable **Settings → Advanced → Enable experimental Blood Browser engine (per-tab)**.
3. Open a public HTTPS page such as https://example.com. Right-click the tab and select **Switch to Blood Engine (Experimental)**.
4. Follow a link and try Back. Use **Return to WebKit** in the banner to open the current address in WebKit. The filled droplet takes you back to the original WebKit page even after visiting a different page in Blood.

## Trying a signed-in page

Blood opens the public address in a separate browser context. If X shows its signed-out landing page, click the red droplet to return to your original WebKit page. Barc also sends the banner button back to the original page after a recognised login redirect or load error. The switch guard recognises common authentication callbacks and leaves them in their starting engine. Finish signing in before switching.

To avoid keeping a second live page around, Barc releases the WebKit view. It holds the original address and title in memory and can restore WebKit’s own navigation history when its saved state fits within 1 MiB. Blood never receives that history. Clearing site data removes the return record for that profile. A restored page may reload and lose unsaved edits.

X’s public landing page starts at a maximum width of 740 points to avoid overlap between its QR card and cookie choices. **Full width** expands the page and **Narrow view** restores the limit. Posts, timelines and other sites use the full available width. See [signed-out compatibility checks](blood-public-compatibility.md).

Switching engines reloads the address and loses unsaved page state. By default each Blood tab has a separate temporary browsing context. Barc can still save the tab URL and title in the session and reopen that URL in WebKit after a restart. Use public test pages only. Avoid logins, sensitive URLs and confidential content.

The helper uses a private pipe and reuses an isolated font index across workers. Blood paints directly into shared memory and Barc presents those pixels with Metal. See [the window renderer](blood-native-window.md). Expect limitations with animation, media, text editing, pop-ups and downloads. WebKit extensions, password filling and Reader Mode are unavailable in Blood tabs. Blood tabs are exempt from automatic hibernation. Close them to release their workers.

## Returning to Blood

Choose **Settings → Advanced → Blood sign-ins** before opening a page in Blood. WebKit and Blood sign in separately in every mode. Signing out in one engine may leave the other signed in.

- **Forget on switch** is the default. It also applies to private tabs in every mode.
- **Same tab for 15 minutes** keeps up to eight temporary contexts while you use WebKit. Closing or unloading the tab, switching to Chromium or quitting ends retention. Barc drops the oldest context first.
- **Blood tabs in this profile until quit** keeps one in-memory Blood context per non-private profile, including after closing the last Blood tab. Tabs in that profile share Blood site data and permissions. Different profiles remain separate. The helper stays resident, but closing the last page releases its page workers. Quitting Barc, a helper restart or clearing the profile ends continuity.
- **Remember across restarts** saves persistent cookies and local storage in a separate encrypted Blood profile. Sign in once inside Blood and choose the site's “Stay signed in” option if offered. With session restoration enabled, saved Blood tabs reopen in Blood when selected. Private tabs and session-only cookies stay temporary. Expired or revoked logins still require sign-in.

Changing modes resets participating Blood tabs and deletes saved Blood profiles. Clearing website data on quit removes all saved Blood data, even for sites on WebKit’s allowlist. Clearing even one site's data resets participating Blood tabs across the affected profiles, including other sites. Active tabs being reset return to the start page. Open forms, page history and sessionStorage in Blood are lost on switch. See [Blood continuity](blood-continuity.md) and [WebKit sign-in behavior](webkit-blood-sign-in.md).

## Run the live integration tests

```sh
BARC_BLOOD_NATIVE_ENGINE_PATH="$PWD/build/Barc-Blood.app/Contents/MacOS/barc-blood-native-engine" \
  swift test -Xswiftc -plugin-path -Xswiftc "$(xcode-select -p)/usr/lib/swift/host/plugins/testing" --filter 'BloodEngineTests|BloodRestartTests|BloodPersistentStoreTests'
```

The live tests use the Barc home page and release notes. The restart test uses an intercepted appearance preferences page and temporary profiles, with no accounts required. Without a resolved helper the live test returns early. A passing unit suite alone does not verify a working engine.

## Switching engines from the tab

An outlined drop beside the favicon switches a tab to Blood. The filled red drop returns it to WebKit. The drop is visible in both the sidebar and horizontal tab strip when the Blood setting is enabled.

## Combined build

After building both Blood helpers, run the following commands.

```sh
./Tools/chromium-native/build-chromium-native.sh
make bundle-native
```

Open `build/Barc.app` and choose **Switch Tab to Chromium (Experimental)** from the View menu or the tab menu. [Embedded Chromium](chromium-native.md) uses a native child view and a temporary context for each tab. The banner returns to WebKit and the drop switches directly to Blood. Switching engines reloads the address. Cookies, sign-ins, history and unsaved form state stay with the original engine and temporary contexts are discarded on close. Headless operation uses the existing entry point.
