# Sign-in when switching between WebKit and Blood

**Return to the engine where you signed in.** A WebKit profile and a windowed Blood tab have independent website data. Neither Barc's custom WebKit nor Blood v0.1.13 exposes a supported storage provider that both engines can use. Switching can preserve each engine's own sign-in if the site still accepts it. It cannot sign an arbitrary site into the other engine.

| Action | What the site can see |
| --- | --- |
| WebKit → Blood for the first time | A fresh Blood context. Expect the site's signed-out page. |
| WebKit → Blood → WebKit | The current data of the original WebKit profile, including changes made in other WebKit tabs in that profile. |
| Blood → WebKit → Blood | Blood uses its own data according to the selected [sign-in mode](blood-browser.md#returning-to-blood). |
| Duplicate, reopen or move to a different profile | Profile modes share data only within the destination profile. Same-tab retention stays with the original tab. |
| Restart | Normal persistent WebKit data can survive subject to site lifetime and clearing settings. Private WebKit and in-memory Blood contexts end. With **Remember across restarts**, Blood can reuse its own unexpired persistent cookies and local storage. |

The site decides whether its session is still valid. Expiry, revocation, reauthentication requirements and browser policy still apply. A newly created page can lose open forms, unsaved work, JavaScript state and [window-scoped session storage](https://html.spec.whatwg.org/multipage/webstorage.html#introduction-16). Keep sensitive browsing and sign-in in WebKit while Blood is experimental.

## Where the boundary lives

- **WebKit.** [WebEnvironment](../Sources/Barc/Web/WebEnvironment.swift) caches one [WKWebsiteDataStore](https://developer.apple.com/documentation/webkit/wkwebsitedatastore) per [Space.Identity](../Sources/Barc/Spaces/Space.swift). Spaces using the same profile share it. Standard uses the default store, isolated uses a persistent UUID, and each private identity gets its own in-memory store. [Tab](../Sources/Barc/Tabs/Tab.swift) can retire the view and later create a new one with the same identity. Keeping the old view or sharing a process pool is unnecessary.
- **Custom build.** The sibling WebKit checkout at base `aa9b09cf67` retains the [Cocoa store API](https://github.com/WebKit/WebKit/blob/aa9b09cf670187495dc2426b0c06e5f3c86e52d7/Source/WebKit/UIProcess/API/Cocoa/WKWebsiteDataStore.h#L37-L117) and [UUID lookup](https://github.com/WebKit/WebKit/blob/aa9b09cf670187495dc2426b0c06e5f3c86e52d7/Source/WebKit/UIProcess/WebsiteData/WebsiteDataStore.cpp#L284-L296). The local networking, cache and process changes add no Blood storage backend. The macOS 26 serialized-data APIs operate on snapshots. They provide no live storage provider for Blood. The [Storage Access API](https://webkit.org/blog/8124/introducing-storage-access-api/) concerns embedded sites within one browser.
- **Blood.** The [front process](https://github.com/context-dot-dev/blood-browser/blob/v0.1.13/pkg/app/cdp_front.blood#L37-L55) owns each context's cookies, origin storage and database images. [Closing a target](https://github.com/context-dot-dev/blood-browser/blob/v0.1.13/pkg/app/cdp_target.blood#L125-L153) ends a page. [Disposing the context](https://github.com/context-dot-dev/blood-browser/blob/v0.1.13/pkg/app/cdp_target.blood#L189-L193) removes the context and closes its remaining pages. Only targets in the same Blood context participate in [its storage model](https://github.com/context-dot-dev/blood-browser/blob/v0.1.13/docs/CDP.md#how-it-works). The [window patch](../Tools/blood-native/patches/0001-barc-native-surface.patch) adds a pixel surface and leaves the context model intact.
- **Disk profiles.** Blood documents persistence of selected default-context data. Its [profile gate](https://github.com/context-dot-dev/blood-browser/blob/v0.1.13/pkg/app/control_profile.blood#L13-L23) and [launch configuration](https://github.com/context-dot-dev/blood-browser/blob/v0.1.13/pkg/app/cdp_cli.blood#L60-L74) exclude Barc's private, authenticated service with local file access disabled. [Barc's launcher](../Sources/Barc/Blood/BloodCDPClient.swift) supplies no user-data directory. The patched window helper uses separate encrypted storage for explicitly selected regular profiles. The upstream plaintext store stays disabled.

## Where single sign-on can help

A site can offer **its own sign-in approval** from a device or browser already signed in. Keep the destination page open and use a separate WebKit tab in the intended profile for the site's approval screen. Let the site confirm the account and create its own destination session. This requires explicit service support. The [OAuth device grant](https://www.rfc-editor.org/rfc/rfc8628.html#section-1) is designed for constrained clients. It gives Barc no general website sign-in capability.

[OpenID Connect](https://openid.net/specs/openid-connect-core-1_0.html#AuthRequest) may avoid a prompt if the provider already recognizes the user **in the requesting browser** and consent is sufficient. An identity provider signed in only in WebKit cannot assume the same browser state in Blood. [Apple web authentication sessions](https://developer.apple.com/documentation/authenticationservices/aswebauthenticationsession) complete an app's registered sign-in flow. [Managed SSO](https://support.apple.com/guide/deployment/extensible-sso-declarative-configuration-dep196b71b72/web) requires an extension and configured hosts or provider URLs. Neither supplies a common data store. Blood's [WebDriver fixtures](https://github.com/context-dot-dev/blood-browser/blob/v0.1.13/docs/WEBDRIVER.md#L257-L263) do not establish support for platform passkeys or third-party FedCM login.

## Integration checklist for windowed tabs

1. **Scope retention to a live tab, its profile identity and the original helper.** Keep only an opaque context reference in memory. Release the surface, page and related targets before creating a new target in that context. Serialize rapid switches. Blood [publishes committed page changes before replying to ordinary commands](https://github.com/context-dot-dev/blood-browser/blob/v0.1.13/pkg/app/cdp_page.blood#L244-L263), but a pending request can still be lost. Check that all targets closed. If closing fails, the helper dies or the context expires, discard the reference and start fresh. Never save it in session snapshots or reuse it for a duplicate, another profile, headless work or another engine.
2. **Treat private browsing separately.** Keep WebKit's temporary store only for the private profile's lifetime. Prefer disabling Blood retention in private mode. Always dispose on final close, private profile teardown, profile reassignment, feature disable and quit.
3. **Respect clearing.** [WebsiteData](../Sources/Barc/Storage/WebsiteData.swift) operates on WebKit stores. Its bulk store selection skips private identities, while `clearSpaceData` targets the specified identity directly. Review [BrowserSession](../Sources/Barc/Session/BrowserSession.swift) for scheduled cookie deletion, forget-on-close, profile clear and full reset, [privacy settings](../Sources/Barc/Settings/PrivacySettingsViewController.swift) for site removal, and [quit cleanup](../Sources/Barc/Application/AppDelegate.swift). Invalidate affected active and retained Blood contexts before reloading. A context can include many sites, so matching only its last URL misses earlier visits. If only whole-context disposal is available, disclose the broader loss before a site-specific reset. A cache purge alone should leave sign-ins alone.
4. **Explain logout.** A site's logout may end only the current engine's session. Use the site's sign-out-everywhere control where available. Coordinated [provider logout](https://openid.net/specs/openid-connect-backchannel-1_0.html) requires participation. Offer an explicit local Blood reset. Avoid inferring logout from a URL or title. Never restore stale state over a site reset.
5. **Keep sign-in redirects in one browser.** Even a public HTTPS URL can contain sensitive callback details in its path, query or fragment. Avoid automatic handoff, logging or saving of sign-in links. When uncertain, start from a clean site address. See [RFC 9700 §4.3](https://www.rfc-editor.org/rfc/rfc9700.html#section-4.3).
6. **Bound memory.** A hidden surface stops painting but can leave a runnable page. [Three RGBA buffers](../Sources/Barc/Blood/BloodNativeSurface.swift) at 2048 × 1536 reserve about 36 MiB, up to 192 MiB at 4096 × 4096, before headers and other allocations. These figures describe mapped capacity. Resident memory varies. Closing pages can still leave the front process, context storage and [pooled workers](https://github.com/context-dot-dev/blood-browser/blob/v0.1.13/docs/ARCHITECTURE.md#pages-popups-and-processes) resident. Cap retained contexts, expire idle ones and evict under pressure. Allow idle shutdown when none remain.

## Verification

[WebKitContinuityTests](../Tests/BarcTests/WebKitContinuityTests.swift) uses inline HTML, a cosmetic theme preference and fresh identities. It exercises the real tab switches at the start page with the Blood executable deliberately unavailable. It verifies the original WebKit store is reused, a second identity sees no preference, clearing while away takes effect, a reset in another same-profile page is respected, and a released private store starts empty. It does not authenticate a user, start a native Blood worker or test an external identity provider.

Run from the Barc checkout on macOS with Xcode installed.

```sh
scratch="$HOME/AgentWork/scratch/barc-webkit-continuity"
mkdir -p "$scratch/home" "$scratch/tmp"
HOME="$scratch/home" CFFIXED_USER_HOME="$scratch/home" TMPDIR="$scratch/tmp/" \
  swift test --scratch-path "$scratch/build" --cache-path "$scratch/cache" \
  -Xswiftc -plugin-path -Xswiftc "$(xcode-select -p)/usr/lib/swift/host/plugins/testing" \
  --filter WebKitContinuityTests
```

On 2026-12-31 the two tests (three cases) passed with system WebKit and again with Barc's staged custom WebKit in a separate test home. The installed application and user profiles were left untouched. To repeat the custom run after building the tests above, set `frameworks` to the absolute `Contents/Frameworks` directory of a trusted, staged Barc build. Check the loader output for the expected WebKit framework path before attributing the results to that build.

```sh
mkdir -p "$scratch/custom-home"
HOME="$scratch/custom-home" CFFIXED_USER_HOME="$scratch/custom-home" TMPDIR="$scratch/tmp/" \
  DYLD_FRAMEWORK_PATH="${frameworks:?Set the staged framework directory}" \
  DYLD_LIBRARY_PATH="$frameworks" DYLD_PRINT_LIBRARIES=1 \
  "$(dirname "$(xcrun -f swift)")/swift-test" --skip-build --disable-xctest \
  --scratch-path "$scratch/build" --cache-path "$scratch/cache" \
  -Xswiftc -plugin-path -Xswiftc "$(xcode-select -p)/usr/lib/swift/host/plugins/testing" \
  --filter WebKitContinuityTests >"$scratch/loader.log" 2>&1
grep -E '/WebKit.framework/Versions/A/WebKit$|Test run with|recorded an issue' "$scratch/loader.log"
```
