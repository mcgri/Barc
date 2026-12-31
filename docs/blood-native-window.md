# Native Window Rendering for Blood in Barc (Apple Silicon)

Windowed Blood tabs in Barc render directly from Blood Browser's software rasterizer into a host-managed shared-memory pixel surface presented through Metal (`CAMetalLayer` / IOSurface-backed CoreAnimation drawables), replacing PNG/base64 `Page.captureScreenshot` polling.

Headless Blood Browser behavior, CLI/HTTP/WebDriver modes, and the original v0.1.13 helper (`_local/blood-browser/blood-browser`) remain completely unchanged.

## Architecture

1. **Window-only engine variant (`barc-blood-native-engine`)**
   - Built reproducibly from the pinned Blood Browser v0.1.13 source tree via [`Tools/blood-native/build-blood-native.sh`](../Tools/blood-native/build-blood-native.sh) and [`Tools/blood-native/patches/0001-barc-native-surface.patch`](../Tools/blood-native/patches/0001-barc-native-surface.patch).
   - Adds a gated `--barc-native-surface` flag that is accepted **only** alongside `--remote-debugging-pipe` (refused on TCP/WebSocket listeners). Without `--barc-native-surface`, the binary behaves identically to upstream headless `blood-browser`.
   - Exposes `Blood.getNativeSurfaceCapabilities`, `Blood.attachSurface`, `Blood.setSurfaceVisibility`, `Blood.requestSurfaceFrame`, `Blood.detachSurface`, and `Blood.getSurfaceStats` on page sessions.
   - Emits lightweight metadata-only `Blood.surfaceFrame` and `Blood.surfaceNeedsResize` events over the private CDP pipe; zero pixel bytes, PNGs, or base64 payloads cross the pipe.

2. **Triple-buffered shared-memory pixel surface (`BloodNativeSurface`)**
   - Each tab allocates its own `0600` backing file inside `<cacheDir>/surfaces/` (already permitted inside the strict Seatbelt profile and macOS App Sandbox cache directory; `/Users` and `/Volumes` remain denied).
   - Header (`16 KiB` page-aligned) + 3 page-aligned raw premultiplied RGBA8 slots with `>=256`-byte row alignment.
   - Immediately after `Blood.attachSurface` succeeds, Barc unlinks the `.shm` directory entry while both processes retain coherent `MAP_SHARED` access to the underlying VM object, leaving zero `.shm` files on disk even after abnormal termination.
   - Lock-free acquire/release coordination via `latest_slot`, `published_seq`, and host-owned `in_flight_mask` prevents CPU/GPU races on every slot.
   - Resizing past the current surface capacity allocates a new generation, atomically switches the engine to it, and unmaps/closes the previous generation.

3. **Zero-copy Metal presentation (`BloodMetalRenderer` + `BloodSurfaceView`)**
   - Wraps the `mmap` region directly with `MTLDevice.makeBuffer(bytesNoCopy:length:options:.storageModeShared)` and creates per-slot `MTLTexture` views via `MTLBuffer.makeTexture(descriptor:offset:bytesPerRow:)`.
   - Renders onto a `CAMetalLayer` (`.bgra8Unorm`, sRGB, 3 drawables) with a fullscreen-triangle shader and releases the slot's `in_flight_mask` bit in `MTLCommandBuffer.addCompletedHandler`.
   - Visibility-aware: switching tabs, hiding the view, miniaturizing, or occluding the window calls `Blood.setSurfaceVisibility(visible: false)`, halting all engine surface paints immediately.

4. **Strict non-fallback policy**
   - Windowed Blood tabs verify `Blood.getNativeSurfaceCapabilities` on attach and refuse to silently fall back to `Page.captureScreenshot` or `Page.startScreencast` if pointed at an unpatched headless binary.

## Reproducible Build

```sh
./Tools/blood-native/build-blood-native.sh
```

Options:
- `--source <dir>`: pinned Blood Browser v0.1.13 source checkout (default: `~/AgentWork/scratch/barc-review/blood-browser-0.1.13`)
- `--scratch <dir>`: isolated scratch/toolchain/build directory (default: `~/AgentWork/scratch/barc-native-blood`)
- `--dest <path>`: output helper path (default: `_local/blood-native/barc-blood-native-engine`; refuses to overwrite `_local/blood-browser/blood-browser`)
- `--sign "<identity>"`: optional Developer ID signing identity (defaults to ad-hoc signing with identifier `io.github.mcgri.Barc.blood-native-engine`)
- `--clean`: rebuild Blood workspace without reusing cached objects

## Bundle & Makefile Integration

- **Local staged helper path:** `_local/blood-native/barc-blood-native-engine`
- **Bundled app path:** `Barc.app/Contents/MacOS/barc-blood-native-engine`
- **Signing identifier:** `$(BUNDLE_ID).blood-native-engine`
- **Runtime resolution order in `BloodEngineAvailability`:**
  1. `BARC_BLOOD_NATIVE_ENGINE_PATH` environment variable
  2. `BARC_BLOOD_ENGINE_PATH` environment variable
  3. `Barc.app/Contents/MacOS/barc-blood-native-engine`

Run `make bundle-blood` to include both Blood helpers or `make bundle-native` to include Chromium as well. The GUI never automatically selects the original headless binary.

## Testing

```sh
TESTING_PLUGINS="$(xcode-select -p)/usr/lib/swift/host/plugins/testing"

# Native shared-memory + Metal + visibility + animation + resize + input + non-fallback tests
BARC_BLOOD_NATIVE_ENGINE_PATH="$PWD/_local/blood-native/barc-blood-native-engine" \
  swift test --scratch-path ~/AgentWork/scratch/barc-native-blood/build \
  -Xswiftc -plugin-path -Xswiftc "$TESTING_PLUGINS" \
  --filter BloodNativeSurfaceTests

# Existing BloodEngineTests against the native helper
BARC_BLOOD_NATIVE_ENGINE_PATH="$PWD/_local/blood-native/barc-blood-native-engine" \
  swift test --scratch-path ~/AgentWork/scratch/barc-native-blood/build \
  -Xswiftc -plugin-path -Xswiftc "$TESTING_PLUGINS" \
  --filter BloodEngineTests
```

## Known Limitations

- **Apple Silicon only:** Blood Browser macOS builds target `Darwin arm64`.
- **Software rasterization inside Blood:** Blood rasterizes into CPU premultiplied RGBA8 bitmaps before publishing into shared memory; GPU acceleration covers presentation/compositing via zero-copy Metal (`MTLBuffer(bytesNoCopy:)` -> `CAMetalLayer`), not Blood's internal 2D path rasterizer.
- **Maximum surface dimension:** Individual shared-memory surfaces are capped at `4096x4096` physical pixels (`2048x2048` logical points at `2x` Retina).
- **Audio, video codecs, IME composition, native popups, and downloads:** Inherit Blood Browser v0.1.13's engine capabilities; IME marked-text composition and system cursor shapes are not yet bridged.
- **Window isolation scope:** Public HTTPS only, per-tab temporary `BrowserContext`, no shared cookies/passwords/history/extensions with Barc WebKit tabs.

## Remember across restarts

The second native patch adds profile storage to the private window pipe only. The builder outputs `_local/blood-native/barc-blood-persistent-engine`, which the bundle installs under the usual native helper name. The headless binary is unchanged.

Barc keeps a random 256-bit encryption key in the local macOS Keychain. The browser passes it to the native front process over a one-use anonymous pipe on descriptor 5. No key bytes appear in launch arguments or environment variables. The front closes the descriptor before starting page workers. A locked or unavailable Keychain prevents the durable profile from opening. Development helpers use a different Keychain account from the bundled app.

Each regular profile uses its own opaque filename in the owner-only BloodProfiles directory. Blood encrypts persistent cookies and local storage with CryptoKit AES-GCM. Private and temporary tabs use a separate service without the directory or key. Normal quit waits for a save acknowledgement. Clear-on-quit stops the helper and erases the saved profiles. Clearing one profile also rotates its filename, so a late write cannot restore that profile.

To run the restart suite, use a normal unlocked macOS login with the native helper built. The suite creates disposable site data and uses only a synthetic appearance page. A redirected CFFIXED_USER_HOME without a Keychain cannot exercise this path.
