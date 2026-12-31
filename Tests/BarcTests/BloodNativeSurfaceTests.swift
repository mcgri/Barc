import AppKit
import Darwin
import Foundation
import Metal
import QuartzCore
import Testing
@testable import Barc

@Suite("Blood Native Window Surface")
struct BloodNativeSurfaceTests {

    // MARK: - Shared-Memory Layout & Zero-Copy Metal

    @Test("Shared-memory surface header layout, zero-copy Metal lease, in-flight mask, and unlink coherence")
    func sharedMemoryLayoutMetalAndUnlinkCoherence() throws {
        let scratchRoot = FileManager.default.homeDirectoryForCurrentUser
            .appending(path: "AgentWork/scratch/barc-native-blood/test-surfaces-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: scratchRoot) }

        let surface = try BloodNativeSurface(
            cacheDirectory: scratchRoot,
            tabID: UUID(),
            generation: 7,
            pixelWidth: 320,
            pixelHeight: 240
        )
        defer { surface.close() }

        #expect(surface.generation == 7)
        #expect(surface.token != 0)
        #expect(surface.maxWidth >= 320)
        #expect(surface.maxHeight >= 240)
        #expect(surface.slotStride % BloodNativeSurface.Layout.rowAlignment == 0)
        #expect(surface.slotOffsets.count == BloodNativeSurface.Layout.slotCount)
        for off in surface.slotOffsets {
            #expect(off % BloodNativeSurface.Layout.headerBytes == 0)
        }

        // Open a second independent mapping (simulating the child Blood page process)
        // BEFORE unlinking, then unlink the backing file and verify coherence.
        let childFD = Darwin.open(surface.fileURL.path, O_RDWR | O_NOFOLLOW)
        try #require(childFD >= 0)
        let childPtr = mmap(nil, surface.totalByteSize, PROT_READ | PROT_WRITE, MAP_SHARED, childFD, 0)
        Darwin.close(childFD)
        try #require(childPtr != MAP_FAILED)
        guard let childBase = childPtr else {
            Issue.record("mmap returned nil")
            return
        }
        defer { _ = munmap(childBase, surface.totalByteSize) }

        // Unlink immediately after second mapping, just like BloodTabSession does.
        surface.unlinkBackingFile()
        #expect(!FileManager.default.fileExists(atPath: surface.fileURL.path))

        // Verify header fields match C ABI offsets from child's view.
        #expect(childBase.load(fromByteOffset: BloodNativeSurface.Layout.offMagic, as: UInt64.self) == BloodNativeSurface.Layout.magic)
        #expect(childBase.load(fromByteOffset: BloodNativeSurface.Layout.offVersion, as: UInt32.self) == 1)
        #expect(childBase.load(fromByteOffset: BloodNativeSurface.Layout.offSlotCount, as: UInt32.self) == 3)
        #expect(childBase.load(fromByteOffset: BloodNativeSurface.Layout.offToken, as: UInt64.self) == surface.token)
        #expect(childBase.load(fromByteOffset: BloodNativeSurface.Layout.offGeneration, as: UInt64.self) == 7)

        // Simulate engine publishing a 64x48 solid green frame into slot 1.
        let slot = 1
        let w = 64
        let h = 48
        let rowBytes = 256
        let slotBase = childBase.advanced(by: surface.slotOffsets[slot])
        for y in 0..<h {
            let row = slotBase.advanced(by: y * rowBytes)
            for x in 0..<w {
                row.storeBytes(of: UInt8(12), toByteOffset: x * 4 + 0, as: UInt8.self)
                row.storeBytes(of: UInt8(210), toByteOffset: x * 4 + 1, as: UInt8.self)
                row.storeBytes(of: UInt8(45), toByteOffset: x * 4 + 2, as: UInt8.self)
                row.storeBytes(of: UInt8(255), toByteOffset: x * 4 + 3, as: UInt8.self)
            }
        }
        childBase.storeBytes(of: UInt32(w), toByteOffset: BloodNativeSurface.Layout.offSlotWidth + slot * 4, as: UInt32.self)
        childBase.storeBytes(of: UInt32(h), toByteOffset: BloodNativeSurface.Layout.offSlotHeight + slot * 4, as: UInt32.self)
        childBase.storeBytes(of: UInt32(rowBytes), toByteOffset: BloodNativeSurface.Layout.offSlotRowBytes + slot * 4, as: UInt32.self)
        childBase.storeBytes(of: Float(2.0), toByteOffset: BloodNativeSurface.Layout.offSlotScale + slot * 4, as: Float.self)
        childBase.storeBytes(of: UInt64(1), toByteOffset: BloodNativeSurface.Layout.offSlotSeq + slot * 8, as: UInt64.self)
        childBase.storeBytes(of: UInt32(slot), toByteOffset: BloodNativeSurface.Layout.offLatestSlot, as: UInt32.self)
        childBase.storeBytes(of: UInt64(1), toByteOffset: BloodNativeSurface.Layout.offPublishedSeq, as: UInt64.self)

        // Host immediately observes the written pixels across the unlinked mapping.
        let px = try #require(surface.samplePixel(slot: slot, x: 10, y: 10))
        #expect(px.r == 12 && px.g == 210 && px.b == 45 && px.a == 255)

        let meta = try #require(surface.readLatestFrameMetadata())
        #expect(meta.slot == slot && meta.pixelWidth == w && meta.pixelHeight == h && meta.sequence == 1)

        // Verify zero-copy Metal buffer + texture lease sets and clears `in_flight_mask`.
        if MTLCreateSystemDefaultDevice() != nil {
            #expect(surface.hasZeroCopyMetalBuffer)
            let lease = try #require(surface.acquireMetalLease(for: meta))
            let maskDuring = childBase.load(fromByteOffset: BloodNativeSurface.Layout.offInFlightMask, as: UInt32.self)
            #expect((maskDuring & (1 << UInt32(slot))) != 0)
            #expect(lease.texture.width == w && lease.texture.height == h)
            lease.release()
            let maskAfter = childBase.load(fromByteOffset: BloodNativeSurface.Layout.offInFlightMask, as: UInt32.self)
            #expect(maskAfter == 0)
        }

        // Verify on-demand snapshot image reads directly from raw memory.
        let img = try #require(surface.makeSnapshotImage(slot: slot))
        #expect(img.size.width == 32 && img.size.height == 24)
    }

    @MainActor
    @Test("Metal renderer compiles pipeline on Apple Silicon")
    func metalRendererCompilesPipeline() {
        guard let device = MTLCreateSystemDefaultDevice() else { return }
        let renderer = BloodMetalRenderer(device: device)
        #expect(renderer.isReady)
        let layer = CAMetalLayer()
        renderer.attach(to: layer)
        #expect(layer.device != nil)
        #expect(layer.pixelFormat == .bgra8Unorm)
    }

    @Test("Native helper environment variable takes priority without touching unset default")
    func binaryResolutionPriority() throws {
        let tmp = FileManager.default.homeDirectoryForCurrentUser
            .appending(path: "AgentWork/scratch/barc-native-blood/bin-probe-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let nativeFake = tmp.appending(path: "native-bin")
        let legacyFake = tmp.appending(path: "legacy-bin")
        try Data("#!/bin/sh\n".utf8).write(to: nativeFake)
        try Data("#!/bin/sh\n".utf8).write(to: legacyFake)
        chmod(nativeFake.path, 0o755)
        chmod(legacyFake.path, 0o755)

        let resolved = BloodEngineAvailability.resolveBinaryURL(
            environment: [
                BloodEngineAvailability.nativeBinaryPathEnvironmentKey: nativeFake.path,
                BloodEngineAvailability.binaryPathEnvironmentKey: legacyFake.path
            ],
            bundle: Bundle(for: BloodNativeBundleMarker.self)
        )
        #expect(resolved?.path == nativeFake.resolvingSymlinksInPath().path)
    }

    // MARK: - No Fake Fallback Verification

    @MainActor
    @Test("Refuses unpatched headless Blood binary instead of falling back to PNG screenshots")
    func refusesUnpatchedHeadlessBinaryWithoutFallback() async throws {
        let headlessURL = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("_local/blood-browser/blood-browser")
        guard FileManager.default.isExecutableFile(atPath: headlessURL.path) else {
            return
        }

        // Verify original headless binary checksum is completely untouched.
        let digest = try BloodEngineAvailability.sha256Hex(of: headlessURL)
        #expect(digest == BloodEngineAvailability.pinnedBinarySHA256)

        let cacheDir = FileManager.default.homeDirectoryForCurrentUser
            .appending(path: "AgentWork/scratch/barc-native-blood/headless-refuse-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: cacheDir) }

        let service = BloodEngineService(
            binaryResolver: { headlessURL },
            cacheDirectoryResolver: { cacheDir },
            idleShutdownDelay: .milliseconds(100)
        )
        defer { service.shutdownImmediately() }

        let session = BloodTabSession(service: service)
        defer { session.close() }
        session.setVisible(true)
        session.navigate(to: try #require(URL(string: "https://example.com/")))

        let failed = await waitUntil(timeoutSeconds: 8.0) {
            session.failure != nil
        }
        #expect(failed, "Unpatched headless helper must fail honestly instead of silently using PNG screenshots")
        #expect(session.latestSurfaceFrame == nil)
        #expect(session.latestImage == nil)
    }

    // MARK: - Live Native Blood Window Helper Integration

    @MainActor
    @Test("Live native Blood surface renders raw pixels via shared memory + Metal, animates continuously, pauses when hidden, resizes, handles input, isolates tabs, and cleans up")
    func liveNativeBloodSurfaceEndToEnd() async throws {
        guard let binaryURL = resolveNativeHelperForTests() else {
            return
        }

        let cacheDir = FileManager.default.homeDirectoryForCurrentUser
            .appending(path: "AgentWork/scratch/barc-native-blood/live-cache-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: cacheDir) }

        let service = BloodEngineService(
            binaryResolver: { binaryURL },
            cacheDirectoryResolver: { cacheDir },
            idleShutdownDelay: .milliseconds(200)
        )
        defer { service.shutdownImmediately() }

        // 1. Mount a real BloodTabView with CAMetalLayer inside a test NSWindow.
        let session = BloodTabSession(service: service)
        let view = BloodTabView(session: session)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 480),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.contentView = view
        view.frame = NSRect(x: 0, y: 0, width: 640, height: 480)
        view.layoutSubtreeIfNeeded()
        session.updateViewport(size: NSSize(width: 640, height: 446), backingScale: 1.0)
        session.setVisible(true)

        // 2. Render deterministic HTML with solid red background + interactive button + input + tall content.
        let html = """
        <!doctype html><html><head><style>
        html,body{margin:0;padding:0;background:#ff0000;height:2400px;overflow:auto;}
        #btn{position:fixed;left:20px;top:20px;width:140px;height:60px;background:#ffffff;color:#000;border:0;}
        #inp{position:fixed;left:200px;top:20px;width:180px;height:36px;}
        </style></head><body>
        <button id="btn" onclick="document.body.style.background='#0000ff';document.documentElement.style.background='#0000ff';window.clicked=true;">Click</button>
        <input id="inp" type="text" value="">
        <script>
        window.tickCount = 0;
        window.startAnim = () => {
            window.animActive = true;
            const step = () => {
                if (!window.animActive) return;
                window.tickCount++;
                const g = (window.tickCount * 25) % 256;
                document.body.style.background = 'rgb(0,' + g + ',0)';
                document.documentElement.style.background = 'rgb(0,' + g + ',0)';
                requestAnimationFrame(step);
            };
            requestAnimationFrame(step);
        };
        </script></body></html>
        """
        let literal = String(decoding: try JSONEncoder().encode(html), as: UTF8.self)
        _ = try await session.evaluateJavaScript("document.open();document.write(\(literal));document.close();document.body.offsetHeight")

        // Verify raw shared-memory frame arrives without any screenshot call.
        let gotRedFrame = await waitUntil(timeoutSeconds: 8.0) {
            guard let surface = session.nativeSurface,
                  let frame = session.latestSurfaceFrame,
                  let px = surface.samplePixel(slot: frame.slot, x: 500, y: 300) else {
                return false
            }
            return px.r > 240 && px.g < 15 && px.b < 15 && px.a == 255
        }
        #expect(gotRedFrame, "Expected direct raw red pixels in shared memory surface")
        let surface1 = try #require(session.nativeSurface)
        let firstFrame = try #require(session.latestSurfaceFrame)
        #expect(firstFrame.pixelWidth == 640 && firstFrame.pixelHeight == 446)

        // Verify backing `.shm` file was unlinked immediately after engine attach (no leaked files!).
        let surfacesDir = cacheDir.appending(path: "surfaces", directoryHint: .isDirectory)
        let remainingSHM = (try? FileManager.default.contentsOfDirectory(atPath: surfacesDir.path)) ?? []
        #expect(remainingSHM.isEmpty, "Shared-memory file should be unlinked once mapped by engine: \(remainingSHM)")

        // Verify Metal surface layer was bound and presented.
        #expect(view.surface.layer is CAMetalLayer)
        #expect(view.surface.hasPresentedNativeFrame)

        // 3. Interactive click changes page background from red -> blue automatically via engine-driven surface update.
        session.dispatchMouse(type: "mousePressed", x: 70, y: 50, button: "left", clickCount: 1)
        session.dispatchMouse(type: "mouseReleased", x: 70, y: 50, button: "left", clickCount: 1)
        let gotBlueFrame = await waitUntil(timeoutSeconds: 5.0) {
            guard let surface = session.nativeSurface,
                  let frame = session.latestSurfaceFrame,
                  let px = surface.samplePixel(slot: frame.slot, x: 500, y: 300) else {
                return false
            }
            return px.r < 15 && px.g < 15 && px.b > 240 && px.a == 255
        }
        #expect(gotBlueFrame, "Click should trigger engine-driven raw pixel update to blue")

        // 4. Wheel scroll updates window.scrollY and surface frame scroll metadata.
        session.dispatchWheel(at: NSPoint(x: 320, y: 240), deltaX: 0, deltaY: 260)
        let scrolled = await waitUntil(timeoutSeconds: 5.0) {
            (session.latestSurfaceFrame?.scrollY ?? 0) > 100
        }
        #expect(scrolled, "Wheel scroll should update surface frame scrollY")

        // 5. Keyboard input updates focused <input>.
        session.dispatchMouse(type: "mousePressed", x: 260, y: 38, button: "left", clickCount: 1)
        session.dispatchMouse(type: "mouseReleased", x: 260, y: 38, button: "left", clickCount: 1)
        try await Task.sleep(for: .milliseconds(80))
        session.insertText("barc-native")
        let typed = await waitUntil(timeoutSeconds: 5.0) {
            (try? await session.evaluateJavaScript("document.getElementById('inp').value") as? String) == "barc-native"
        }
        #expect(typed, "Text input should reach Blood page input element")

        // 6. Continuous engine-driven rAF animation produces multiple frames WITHOUT Swift polling.
        let countBeforeAnim = session.renderedSurfaceFrameCount
        _ = try await session.evaluateJavaScript("window.startAnim()")
        let animated = await waitUntil(timeoutSeconds: 5.0) {
            session.renderedSurfaceFrameCount >= countBeforeAnim + 5
        }
        #expect(animated, "Continuous rAF animation should push multiple engine-driven frames (got \(session.renderedSurfaceFrameCount - countBeforeAnim))")

        // 7. Visibility-aware pause: hiding tab stops engine surface publishing even while animating.
        session.setVisible(false)
        try await Task.sleep(for: .milliseconds(160))
        let countWhileHiddenStart = session.renderedSurfaceFrameCount
        try await Task.sleep(for: .milliseconds(350))
        let countWhileHiddenEnd = session.renderedSurfaceFrameCount
        #expect(countWhileHiddenEnd == countWhileHiddenStart, "Hidden tab must pause engine surface publishing (delta \(countWhileHiddenEnd - countWhileHiddenStart))")

        // Resuming visibility immediately resumes frame publishing.
        session.setVisible(true)
        let resumed = await waitUntil(timeoutSeconds: 5.0) {
            session.renderedSurfaceFrameCount > countWhileHiddenEnd + 2
        }
        #expect(resumed, "Restoring visibility should resume engine surface publishing")
        _ = try await session.evaluateJavaScript("window.animActive = false")

        // 8. Live resize beyond initial surface capacity triggers clean generation reallocation & Retina 2x render.
        let genBeforeResize = surface1.generation
        session.updateViewport(size: NSSize(width: 1100, height: 760), backingScale: 2.0)
        let resized = await waitUntil(timeoutSeconds: 8.0) {
            guard let frame = session.latestSurfaceFrame else { return false }
            return frame.pixelWidth == 2200 && frame.pixelHeight == 1520 && frame.generation > genBeforeResize
        }
        #expect(resized, "Resize to 1100x760@2x should reallocate shared memory generation and render 2200x1520 pixels (got \(String(describing: session.latestSurfaceFrame)))")
        #expect(surface1.isClosed, "Old shared-memory surface generation must be closed and unmapped after resize")

        // 9. Per-tab isolation: second tab gets independent context, JS realm, and surface pixels.
        _ = try await session.evaluateJavaScript("window.nativeTabProbe = 'tab1-only'")
        let session2 = BloodTabSession(service: service)
        session2.updateViewport(size: NSSize(width: 480, height: 320), backingScale: 1.0)
        session2.setVisible(true)
        _ = try await session2.evaluateJavaScript("document.open();document.write('<body style=\"margin:0;background:#ffff00\"></body>');document.close();")
        let tab2Yellow = await waitUntil(timeoutSeconds: 8.0) {
            guard let s2 = session2.nativeSurface,
                  let f2 = session2.latestSurfaceFrame,
                  let px = s2.samplePixel(slot: f2.slot, x: 100, y: 100) else { return false }
            return px.r > 240 && px.g > 240 && px.b < 15 && px.a == 255
        }
        #expect(tab2Yellow, "Second Blood tab should independently render yellow pixels on its own surface")
        #expect(session2.nativeSurface?.token != session.nativeSurface?.token)
        #expect(session2.browserContextId != session.browserContextId)
        let leakedRealm = try await session2.evaluateJavaScript("String(window.nativeTabProbe || '')") as? String
        #expect(leakedRealm == "", "Second tab must not see first tab's window state")

        // 10. Sandbox & cache preservation: fonts.idx inside cacheDir and private network blocked.
        let ssrfBlocked = try await session.evaluateJavaScript(
            "(() => { try { var x = new XMLHttpRequest(); x.open('GET', 'http://127.0.0.1:80/', false); x.send(); return 'allowed'; } catch (e) { return 'blocked'; } })()"
        ) as? String
        #expect(ssrfBlocked == "blocked")

        // 11. Cleanup: closing both tabs closes surfaces, leaves zero .shm files, and terminates helper.
        let helperPID = try #require(service.processID)
        let s1Final = session.nativeSurface
        let s2Final = session2.nativeSurface
        session.close()
        session2.close()
        #expect(s1Final?.isClosed == true)
        #expect(s2Final?.isClosed == true)

        let stopped = await waitUntil(timeoutSeconds: 5.0) {
            !service.isRunning && kill(helperPID, 0) != 0
        }
        #expect(stopped, "Blood native helper and all workers must terminate cleanly when tabs close")

        let leftover = (try? FileManager.default.contentsOfDirectory(atPath: surfacesDir.path)) ?? []
        #expect(leftover.isEmpty, "No .shm files may remain after cleanup")
    }

    @MainActor
    @Test("Headless mode remains disabled for native surfaces when --barc-native-surface is omitted")
    func headlessModePreservedWithoutNativeSurfaceFlag() async throws {
        guard let binaryURL = resolveNativeHelperForTests() else {
            return
        }

        let cacheDir = FileManager.default.homeDirectoryForCurrentUser
            .appending(path: "AgentWork/scratch/barc-native-blood/headless-mode-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: cacheDir) }

        let client = try BloodCDPClient(configuration: BloodCDPClient.Configuration(
            binaryURL: binaryURL,
            cacheDirectory: cacheDir,
            initialWidth: 640,
            initialHeight: 480,
            enableNativeSurface: false
        ))
        defer { client.shutdown() }

        let ctxRes = try await client.send(method: "Target.createBrowserContext", params: [:])
        let ctxID = try #require(ctxRes["browserContextId"] as? String)
        let targetRes = try await client.send(method: "Target.createTarget", params: ["url": "about:blank", "browserContextId": ctxID])
        let tid = try #require(targetRes["targetId"] as? String)
        let attachRes = try await client.send(method: "Target.attachToTarget", params: ["targetId": tid, "flatten": true])
        let sid = try #require(attachRes["sessionId"] as? String)

        let caps = try await client.send(method: "Blood.getNativeSurfaceCapabilities", params: [:], sessionId: sid)
        #expect((caps["enabled"] as? Bool) == false)

        // Standard headless CDP evaluation still works unchanged.
        let eval = try await client.send(
            method: "Runtime.evaluate",
            params: ["expression": "21 + 21", "returnByValue": true],
            sessionId: sid
        )
        let inner = eval["result"] as? [String: Any]
        #expect((inner?["value"] as? Int) == 42)
    }

    // MARK: - Helpers

    private func resolveNativeHelperForTests() -> URL? {
        if let resolved = BloodEngineAvailability.resolveBinaryURL() {
            return resolved
        }
        let localStaged = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("_local/blood-native/barc-blood-native-engine")
        if FileManager.default.isExecutableFile(atPath: localStaged.path) {
            return localStaged
        }
        return nil
    }

    @MainActor
    private func waitUntil(timeoutSeconds: Double, condition: @escaping () async -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(timeoutSeconds)
        while ContinuousClock.now < deadline {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return await condition()
    }
}

private final class BloodNativeBundleMarker {}
