// Modified for Barc: conservative live-page hibernation checks, 2026-10-26.
import AppKit
import WebKit

extension Notification.Name {
    static let pageRealtimeActivityDidChange = Notification.Name("barc.pageRealtimeActivityDidChange")
}

/// Checks every registered frame in both content worlds. A missing, busy or
/// unresponsive frame never grants permission to discard its document.
@MainActor
final class PageHibernationGuard: NSObject, WKScriptMessageHandler {
    static let shared = PageHibernationGuard()
    private let controllers = NSHashTable<WKUserContentController>.weakObjects()
    private let pages = NSMapTable<WKWebView, Page>.weakToStrongObjects()

    private final class Page: NSObject {
        var frames: [String: Frame] = [:]
        var mainTokens: [String: String] = [:]
        var generation = 0
        var activityRevision = 0
        var approvedRevision: Int?
        var overflow = false
        var viewport: PageViewport?
        var realtimeFrames: Set<String> = []
        var busyWorkFrames: Set<String> = []
        /// Local files the person gave this page whose contents have not been
        /// seen to leave it; see `ImportedFiles`.
        var imports: [ImportedFiles] = []
        /// Every file given to this document so far went to its server, so one
        /// still listed in an `<input type="file">` is no longer at risk.
        var importsUploaded = false
        /// When the last upload finished; the next chunk may be about to start.
        var lastUploadAt: TimeInterval = 0
        /// Host + main-frame document token the imports belong to. They
        /// survive SPA `history.pushState`/`replaceState` URL changes and
        /// cleared/unmounted `<input type="file">` elements, and go with a real
        /// new document load or cross-host navigation.
        var importedFileHost: String?
        var importedMainToken: String?
        /// Wall-clock timestamp (ms since Unix epoch) when the latest file import
        /// was recorded, used to match Web Worker / NetworkProcess uploads.
        var importedAtEpochMS: UInt64 = 0
        /// Last cumulative bytes already accounted for from NetworkProcess uploads.
        var accountedNetworkUploadBytes: UInt64 = 0
        var protection = "Waiting for page safety check"
        /// Which field or request the refusal is about, for the measurement log.
        var protectionDetail = ""
    }

    /// One selection, drop or paste of local content. A page often reads a file
    /// into memory and clears its input, so nothing in the document shows that
    /// closing it would lose the file. Watching the page's requests does: once
    /// the content has been sent and accepted, the server has it. Holding the
    /// page for as long as the document lived kept Flow, TikTok and Gmail awake
    /// for days at around a gigabyte each.
    struct ImportedFiles {
        /// Smaller files are recognised by their exact size. A page's own
        /// reports are often a few kilobytes, so "something about as big was
        /// sent" would prove nothing. Above this, a request large enough to be
        /// an upload counts, since pages resize or re-encode what they send.
        static let uploadSize = 65_536
        /// The document entry that reported it, or nil for Barc's own picker.
        let frame: String?
        private(set) var smallFiles: [Int]
        private(set) var largeFiles: Int
        private var sent = 0

        /// A nil size is unknown (a folder) and counts as a large file.
        init(frame: String?, sizes: [Int?]) {
            self.frame = frame
            let known: [Int?] = sizes.isEmpty ? [nil] : sizes
            smallFiles = known.compactMap { $0 }.filter { $0 > 0 && $0 < Self.uploadSize }
            largeFiles = known.count { ($0 ?? Self.uploadSize) >= Self.uploadSize }
        }

        var isUploaded: Bool { smallFiles.isEmpty && sent >= largeFiles * Self.uploadSize }

        /// A request that carried `size` bytes in all, with `files` the sizes
        /// of the whole files or buffers in its body. Returns whether it looked
        /// like part of an upload: pages also send small binary reports every
        /// few seconds for as long as they are open, and those say nothing.
        @discardableResult
        mutating func requestFinished(size: Int, files: [Int], succeeded: Bool) -> Bool {
            var counted = size >= Self.uploadSize
            if succeeded {
                for file in files {
                    if let index = smallFiles.firstIndex(of: file) { smallFiles.remove(at: index); counted = true }
                }
                if size >= Self.uploadSize { sent += size }
            } else if size >= Self.uploadSize {
                // One failed chunk leaves the server with part of a file.
                sent = 0
            }
            return counted
        }
    }

    /// How long after an upload the page must stay quiet before it counts as
    /// finished: a large file goes in chunks, with a gap between requests.
    var uploadSettleTime: TimeInterval = 30

    private struct Frame {
        let kind: String
        let info: WKFrameInfo
        let token: String
        let world: WKContentWorld
    }

    private static let cachedScripts: [(name: String, world: WKContentWorld, script: WKUserScript)] = [
        ("barcDraftGuard", .defaultClient, WKUserScript(source: PageHibernationGuard.draftsScript, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: .defaultClient)),
        ("barcWorkGuard", .page, WKUserScript(source: PageHibernationGuard.workScript, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: .page))
    ]

    func attach(_ controller: WKUserContentController) {
        guard !controllers.contains(controller) else { return }
        controllers.add(controller)
        for entry in Self.cachedScripts {
            controller.add(self, contentWorld: entry.world, name: entry.name)
            controller.addUserScript(entry.script)
        }
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let view = message.webView, let body = message.body as? [String: Any],
              let token = body["token"] as? String, token.count < 80,
              let event = body["event"] as? String else { return }
        let page: Page
        if let existing = pages.object(forKey: view) { page = existing }
        else { page = Page(); pages.setObject(page, forKey: view) }
        let wasRealtime = page.overflow || !page.realtimeFrames.isEmpty
        defer {
            if wasRealtime != (page.overflow || !page.realtimeFrames.isEmpty) {
                NotificationCenter.default.post(name:.pageRealtimeActivityDidChange, object:view)
            }
        }
        let name = message.name
        let key = name + token
        // A document the main frame has already left can still be heard from.
        // On a cross-site hop WebKit swaps processes, and the old page's
        // pagehide, with any request it sends on the way out, runs after the
        // new page has registered. Its report would put the old document back
        // in the inventory, where it failed its token check on every sweep and
        // kept the tab awake until the next navigation: a day, for a Vercel
        // preview. Only a register makes a main-frame document current.
        if message.frameInfo.isMainFrame, event != "register",
           let current = page.mainTokens[name], current != token { return }
        if event == "register", message.frameInfo.isMainFrame {
            page.frames = page.frames.filter { !$0.key.hasPrefix(name) }
            page.mainTokens[name] = token
            page.realtimeFrames = page.realtimeFrames.filter { !$0.hasPrefix(name) }
            page.busyWorkFrames = page.busyWorkFrames.filter { !$0.hasPrefix(name) }
            page.overflow = false
            if name == "barcDraftGuard" { Self.forgetImports(page) }
        } else if event == "register", let frame = Self.frameID(message.frameInfo) {
            // A child frame has a new document. Its old document says "gone"
            // on pagehide, but that message can be lost (a process swap, a
            // frame torn down mid-navigation); the old entry would then fail
            // its token check against the new document on every sweep and keep
            // the tab awake for good, as GitHub's did for hours.
            for (stale, entry) in page.frames where entry.kind == name && entry.token != token && Self.frameID(entry.info) == frame {
                page.frames[stale] = nil
                page.realtimeFrames.remove(stale)
                page.busyWorkFrames.remove(stale)
                page.imports.removeAll { $0.frame == stale }
            }
        }
        page.activityRevision += 1
        page.approvedRevision = nil
        // Completed background POSTs can arrive during the native round trip.
        // Keep navigation and edits as strict invalidations, but validate work
        // against its current busy state instead of requiring network silence.
        if name != "barcWorkGuard" || event != "change" { page.generation += 1 }
        page.protection = "Page changed since last safety check"
        if event == "gone" {
            page.frames[key] = nil
            page.realtimeFrames.remove(key)
            page.busyWorkFrames.remove(key)
            page.imports.removeAll { $0.frame == key }
            return
        }
        guard page.frames.count < 256 || page.frames[key] != nil else { page.overflow = true; return }
        if body["realtime"] as? Bool == true { page.realtimeFrames.insert(key) }
        else { page.realtimeFrames.remove(key) }
        if name == "barcWorkGuard" {
            if body["busy"] as? Bool == false { page.busyWorkFrames.remove(key) }
            else { page.busyWorkFrames.insert(key) }
        }
        page.frames[key] = Frame(kind: name, info: message.frameInfo, token: token,
                                world: name == "barcDraftGuard" ? .defaultClient : .page)
        if name == "barcDraftGuard", event == "import" {
            let sizes = (body["files"] as? [Any] ?? []).prefix(256).map { Self.byteCount($0) }
            recordImport(ImportedFiles(frame: key, sizes: sizes), in: view, page: page)
        } else if name == "barcWorkGuard", let size = Self.byteCount(body["sent"]), !page.imports.isEmpty {
            let files = (body["files"] as? [Any] ?? []).prefix(256).compactMap { Self.byteCount($0) }
            let succeeded = body["ok"] as? Bool == true
            for index in page.imports.indices where page.imports[index].requestFinished(size: size, files: files, succeeded: succeeded) {
                page.lastUploadAt = ProcessInfo.processInfo.systemUptime
            }
        }
    }

    private static func byteCount(_ value: Any?) -> Int? {
        guard let number = (value as? NSNumber)?.doubleValue, number.isFinite, number >= 0, number < 1e12 else { return nil }
        return Int(number)
    }

    /// Files handed to the page by Barc's own picker. The page's script cannot
    /// report these itself when their input is not in the document.
    func markImportedFiles(_ urls: [URL], in view: WKWebView) {
        let page: Page
        if let existing = pages.object(forKey: view) { page = existing }
        else { page = Page(); pages.setObject(page, forKey: view) }
        let sizes = urls.map { url -> Int? in
            let values = try? url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
            return values?.isRegularFile == true ? values?.fileSize : nil
        }
        recordImport(ImportedFiles(frame: nil, sizes: sizes), in: view, page: page)
    }

    private func recordImport(_ files: ImportedFiles, in view: WKWebView, page: Page) {
        let host = view.url?.host()?.lowercased() ?? ""
        page.imports.append(files)
        page.importsUploaded = false
        page.importedFileHost = host
        page.importedMainToken = page.mainTokens["barcDraftGuard"]
        page.importedAtEpochMS = UInt64(max(0, Date().timeIntervalSince1970 * 1000))
        page.accountedNetworkUploadBytes = networkUploadLedger(for: host)?.bytes ?? 0
        page.activityRevision += 1
        page.approvedRevision = nil
        page.protection = Self.importedFileReason
        page.protectionDetail = view.url?.host() ?? ""
    }

    private static func forgetImports(_ page: Page) {
        page.imports = []
        page.importsUploaded = false
        page.importedFileHost = nil
        page.importedMainToken = nil
        page.importedAtEpochMS = 0
        page.accountedNetworkUploadBytes = 0
    }

    /// Cached reader for `filter-lists/recent-uploads.tsv` written by custom
    /// WebKit's `NetworkProcess` via `RustCore` when large HTTP uploads (>=64 KB)
    /// succeed — including uploads from Web Workers, Service Workers, and `sendBeacon`.
    private var uploadLedgerMtime: Date?
    private var uploadLedger: [String: (timestampMS: UInt64, bytes: UInt64)] = [:]

    private func networkUploadLedger(for host: String) -> (timestampMS: UInt64, bytes: UInt64)? {
        guard !host.isEmpty, Bundle.main.bundleIdentifier != nil else { return nil }
        let file = AppPaths.supportDirectory.appending(path: "filter-lists/recent-uploads.tsv")
        guard let values = try? file.resourceValues(forKeys: [.contentModificationDateKey]),
              let mtime = values.contentModificationDate else { return nil }
        if mtime != uploadLedgerMtime {
            uploadLedgerMtime = mtime
            var parsed: [String: (UInt64, UInt64)] = [:]
            if let text = try? String(contentsOf: file, encoding: .utf8) {
                for line in text.split(separator: "\n") {
                    let cols = line.split(separator: "\t")
                    if cols.count >= 3,
                       let ts = UInt64(cols[1]),
                       let bytes = UInt64(cols[2]) {
                        parsed[String(cols[0]).lowercased()] = (ts, bytes)
                    }
                }
            }
            uploadLedger = parsed
        }
        return uploadLedger[host]
    }

    static let importedFileReason = "A file added to this page may not be saved"
    /// Something going on in the page, rather than something held by it, so
    /// not worth telling the person their tab is stuck awake.
    static let activityReasons: Set<String> = [
        "Call or screen sharing in progress", "Media is playing", "Camera or microphone is in use", "Page is still loading"
    ]

    func hasRealtimeActivity(in view:WKWebView) -> Bool {
        guard let page = pages.object(forKey:view) else { return false }
        return page.overflow || !page.realtimeFrames.isEmpty
    }

    static func nativeActivityAllowsSleep(_ view: WKWebView) -> Bool {
        !view.isLoading && view.cameraCaptureState == .none && view.microphoneCaptureState == .none
    }

    /// Which native activity refused, rather than a generic wait.
    static func nativeActivityExplanation(_ view: WKWebView) -> String {
        view.isLoading ? "Page is still loading" : "Camera or microphone is in use"
    }

    func capturedViewport(of view: WKWebView) -> PageViewport? { pages.object(forKey:view)?.viewport }
    /// Moves on every report from the page, so a sweep can tell whether a
    /// page it refused has done anything since.
    func activityRevision(of view: WKWebView) -> Int? { pages.object(forKey: view)?.activityRevision }
    func sleepExplanation(for view: WKWebView) -> String {
        pages.object(forKey: view)?.protection ?? "Waiting for page safety check"
    }
    func sleepDetail(for view: WKWebView) -> String {
        pages.object(forKey: view)?.protectionDetail ?? ""
    }

    /// Whether the page holds a file that may exist nowhere else.
    private func hasUnsavedImport(_ page: Page, in view: WKWebView) -> Bool {
        guard !page.imports.isEmpty, let importedHost = page.importedFileHost else { return false }
        let currentHost = view.url?.host()?.lowercased() ?? ""
        let sameHost = importedHost.isEmpty || currentHost == importedHost
        let sameDoc = page.importedMainToken == nil || page.mainTokens["barcDraftGuard"] == page.importedMainToken
        guard sameHost && sameDoc else { Self.forgetImports(page); return false }
        // Reconcile any large HTTP uploads observed by custom WebKit's
        // NetworkProcess (covers Web Workers, Service Workers, and GCS PUTs
        // invisible to page-world XHR/fetch hooks).
        if !page.imports.allSatisfy(\.isUploaded),
           let ledger = networkUploadLedger(for: importedHost),
           ledger.timestampMS >= page.importedAtEpochMS,
           ledger.bytes > page.accountedNetworkUploadBytes {
            let delta = Int(min(ledger.bytes - page.accountedNetworkUploadBytes, UInt64(Int.max)))
            page.accountedNetworkUploadBytes = ledger.bytes
            let ageSeconds = max(0, (Date().timeIntervalSince1970 * 1000 - Double(ledger.timestampMS)) / 1000)
            let uploadUptime = max(0, ProcessInfo.processInfo.systemUptime - ageSeconds)
            for index in page.imports.indices {
                if page.imports[index].requestFinished(size: delta, files: [], succeeded: true) {
                    page.lastUploadAt = max(page.lastUploadAt, uploadUptime)
                }
            }
        }
        guard page.imports.allSatisfy(\.isUploaded),
              ProcessInfo.processInfo.systemUptime - page.lastUploadAt >= uploadSettleTime else { return true }
        page.imports = []
        page.importsUploaded = true
        return false
    }

    /// An earlier member of a split can change while another is inspected.
    /// Call immediately before retiring the group, without another suspension.
    func hasCurrentApproval(for view: WKWebView) -> Bool {
        guard let page = pages.object(forKey: view), let approved = page.approvedRevision else { return false }
        if hasUnsavedImport(page, in: view) { return false }
        return approved == page.activityRevision && page.busyWorkFrames.isEmpty && !page.overflow
            && Self.nativeActivityAllowsSleep(view)
    }

    func permitsHibernation(of view: WKWebView) async -> Bool {
        // A view no document has reported from is still checked, through the
        // frame inventory below: a restored tab whose server is down (a
        // stopped dev server) never commits a page, and used to wait for one
        // for good. Only an empty about:blank main frame passes that check.
        let page: Page
        if let existing = pages.object(forKey: view) { page = existing }
        else { page = Page(); pages.setObject(page, forKey: view) }
        page.approvedRevision = nil
        page.protection = "Waiting for complete frame safety check"
        page.protectionDetail = ""
        if hasUnsavedImport(page, in: view) {
            page.protection = Self.importedFileReason
            page.protectionDetail = view.url?.host() ?? ""
            return false
        }
        guard Self.nativeActivityAllowsSleep(view) else { page.protection = Self.nativeActivityExplanation(view); return false }
        guard !page.overflow else { page.protection = "Too many frames to check"; return false }
        page.viewport = nil
        var viewport: PageViewport?
        let generation = page.generation
        let frames = Array(page.frames.values)
        var childCounts: [String: Int] = [:]
        var frameCounts: [String: Int] = [:]
        for frame in frames {
            guard !Task.isCancelled else { return false }
            let token = WebNotificationCentre.javaScriptString(frame.token)
            let script = "({stale: !(window.__barcHibernation && window.__barcHibernation.token === \(token)), safe: !!(window.__barcHibernation && window.__barcHibernation.token === \(token) && window.__barcHibernation.isSafe(\(page.importsUploaded))), reason: window.__barcHibernation && window.__barcHibernation.reason, children: document.querySelectorAll('iframe, frame').length, url: location.href, x: scrollX, y: scrollY, detail: window.__barcHibernation && window.__barcHibernation.detail})"
            guard let inspection = await inspect(script, frame: frame, in: view) else {
                page.protection = frame.info.isMainFrame ? "Page did not answer the safety check" : "A frame did not answer the safety check (\(frame.info.securityOrigin.host))"
                return false
            }
            if inspection.gone || inspection.stale {
                // A stale entry names a document this frame no longer shows: a
                // child frame that navigated, or a main-frame document the tab
                // has left. The one it shows now is checked by its own entry
                // or, if it never registered, by the frame inventory below.
                let key = frame.kind + frame.token
                page.frames[key] = nil
                page.realtimeFrames.remove(key)
                page.busyWorkFrames.remove(key)
                if frame.info.isMainFrame, page.mainTokens[frame.kind] == frame.token { page.mainTokens[frame.kind] = nil }
                continue
            }
            guard inspection.safe else {
                page.protection = inspection.reason
                page.protectionDetail = inspection.detail
                return false
            }
            if frame.info.isMainFrame, frame.kind == "barcDraftGuard" { viewport = inspection.viewport }
            childCounts[frame.kind, default: 0] += inspection.children
            frameCounts[frame.kind, default: 0] += 1
        }
        // A frame Barc's scripts never reached makes the inventory incomplete:
        // most often one the content blocker stopped, which keeps an empty
        // document Barc cannot register in. Look such frames up in WebKit's
        // own frame tree and inspect them directly; anything that could hold
        // input, or any frame that cannot be inspected, still refuses.
        let registered = page.mainTokens.count == 2 && page.mainTokens.allSatisfy({ page.frames[$0.key + $0.value] != nil })
        if !registered || !frameCounts.allSatisfy({ $0.value == 1 + (childCounts[$0.key] ?? 0) }) {
            guard await unregisteredFramesAreInert(in: view, page: page) else {
                page.protection = !registered ? "Page safety scripts have not registered"
                    : "An embedded frame could not be checked (\(frameCounts.map { "\($0.key) \($0.value) of \(1 + (childCounts[$0.key] ?? 0))" }.sorted().joined(separator: ", ")))"
                return false
            }
        }
        guard !Task.isCancelled, page.generation == generation else { page.protection = "Page changed during the safety check"; return false }
        guard page.busyWorkFrames.isEmpty else {
            page.protection = "Upload or form request in progress"
            page.protectionDetail = "a frame reported work after its check"
            return false
        }
        guard Self.nativeActivityAllowsSleep(view) else { page.protection = Self.nativeActivityExplanation(view); return false }
        page.viewport = viewport
        page.protection = "Ready to sleep when idle"
        page.approvedRevision = page.activityRevision
        return true
    }

    /// WebKit's identifier for a frame, the same for every report about it.
    private static func frameID(_ info: WKFrameInfo) -> UInt64? {
        guard info.responds(to: Selector(("_handle"))), let handle = info.value(forKey: "_handle") as? NSObject,
              handle.responds(to: Selector(("frameID"))) else { return nil }
        return handle.value(forKey: "frameID") as? UInt64
    }

    /// Every frame in the page, from WebKit, including frames no script reached.
    private static func frameInfos(of view: WKWebView) async -> [WKFrameInfo]? {
        let selector = Selector(("_frames:"))
        guard view.responds(to: selector) else { return nil }
        return await withCheckedContinuation { continuation in
            let reply = FrameTreeReply(continuation)
            let block: @convention(block) (AnyObject?) -> Void = { root in
                var infos: [WKFrameInfo] = []
                func walk(_ node: NSObject) {
                    guard node.responds(to: Selector(("info"))), let info = node.value(forKey: "info") as? WKFrameInfo else { return }
                    infos.append(info)
                    guard node.responds(to: Selector(("childFrames"))) else { return }
                    for child in (node.value(forKey: "childFrames") as? [NSObject]) ?? [] { walk(child) }
                }
                if let root = root as? NSObject { walk(root) }
                reply.finish(root == nil ? nil : infos)
            }
            view.perform(selector, with: block)
        }
    }

    private final class FrameTreeReply: @unchecked Sendable {
        private var continuation: CheckedContinuation<[WKFrameInfo]?, Never>?
        init(_ continuation: CheckedContinuation<[WKFrameInfo]?, Never>) { self.continuation = continuation }
        func finish(_ infos: [WKFrameInfo]?) {
            let continuation = continuation
            self.continuation = nil
            continuation?.resume(returning: infos)
        }
    }

    /// True when every frame missing from either content world holds nothing
    /// to protect: no field, editor or design-mode document, and no script of
    /// its own that could be doing work. Checked from Barc's isolated world,
    /// which runs even where the page's scripts do not. An unregistered main
    /// frame passes only while it still shows the empty about:blank document
    /// a load that never committed leaves behind.
    private func unregisteredFramesAreInert(in view: WKWebView, page: Page) async -> Bool {
        guard let tree = await Self.frameInfos(of: view) else { return false }
        var registered: [String: Set<UInt64>] = [:]
        for frame in page.frames.values {
            guard let id = Self.frameID(frame.info) else { return false }
            registered[frame.kind, default: []].insert(id)
        }
        let script = "({editable: document.designMode === 'on' || !!document.querySelector('input:not([type=hidden]), textarea, select, [contenteditable]:not([contenteditable=\"false\"]), [role=\"textbox\"]'), scripts: document.scripts.length, blank: location.href === 'about:blank'})"
        for info in tree {
            guard let id = Self.frameID(info) else { return false }
            if registered["barcDraftGuard"]?.contains(id) == true, registered["barcWorkGuard"]?.contains(id) == true { continue }
            let inert: Bool = await withCheckedContinuation { continuation in
                let reply = InertReply(continuation)
                Task { @MainActor in
                    try? await Task.sleep(for: .seconds(1))
                    reply.finish(false)
                }
                view.evaluateJavaScript(script, in: info, in: .defaultClient) { outcome in
                    switch outcome {
                    case .success(let value):
                        let result = value as? [String: Any]
                        reply.finish(result?["editable"] as? Bool == false && (result?["scripts"] as? Int) == 0
                            && (!info.isMainFrame || result?["blank"] as? Bool == true))
                    // Left the page while we looked: nothing remains to protect.
                    case .failure(let error) where Self.isFrameGone(error): reply.finish(true)
                    case .failure: reply.finish(false)
                    }
                }
            }
            guard inert else { return false }
        }
        return true
    }

    private final class InertReply: @unchecked Sendable {
        private var continuation: CheckedContinuation<Bool, Never>?
        init(_ continuation: CheckedContinuation<Bool, Never>) { self.continuation = continuation }
        func finish(_ result: Bool) {
            let continuation = continuation
            self.continuation = nil
            continuation?.resume(returning: result)
        }
    }

    private static func exceptionMessage(_ error: Error) -> String? {
        let error = error as NSError
        guard error.domain == WKErrorDomain, error.code == WKError.javaScriptExceptionOccurred.rawValue else { return nil }
        return error.userInfo["WKJavaScriptExceptionMessage"] as? String
    }

    /// WebKit's refusal to run any script in a document whose sandbox forbids it.
    static func isScriptingDisabled(_ error: Error) -> Bool {
        exceptionMessage(error) == "Cannot execute JavaScript in this document"
    }

    /// WebKit's answer for a frame that has left the page.
    static func isFrameGone(_ error: Error) -> Bool {
        let error = error as NSError
        return error.domain == WKErrorDomain && error.code == WKError.javaScriptInvalidFrameTarget.rawValue
    }

    private struct Inspection {
        let safe: Bool
        let reason: String
        var detail = ""
        let children: Int
        let viewport: PageViewport?
        /// The frame is no longer in the page.
        var gone = false
        /// The frame shows a different document from the one this entry
        /// registered for.
        var stale = false
    }
    private final class Reply {
        var continuation: CheckedContinuation<Inspection?, Never>?
        var timeout: Task<Void, Never>?
        func finish(_ inspection: Inspection?) {
            let continuation = continuation
            self.continuation = nil
            timeout?.cancel()
            timeout = nil
            continuation?.resume(returning: inspection)
        }
    }

    private func inspect(_ script: String, frame: Frame, in view: WKWebView) async -> Inspection? {
        await withCheckedContinuation { continuation in
            let reply = Reply()
            reply.continuation = continuation
            reply.timeout = Task { @MainActor in
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                reply.finish(nil)
            }
            view.evaluateJavaScript(script, in: frame.info, in: frame.world) { result in
                switch result {
                case .success(let value):
                    let result = value as? [String: Any]
                    guard let safe = result?["safe"] as? Bool, let children = result?["children"] as? Int else { reply.finish(nil); return }
                    var viewport: PageViewport?
                    if let address = result?["url"] as? String, let url = URL(string:address),
                       let x = result?["x"] as? Double, let y = result?["y"] as? Double {
                        let position = PageViewport(url:url, x:x, y:y)
                        if position.isValid { viewport = position }
                    }
                    let code = result?["reason"] as? String
                    let reason = switch code {
                    case "draft": "Unfinished form or draft"
                    case "call": "Call or screen sharing in progress"
                    case "upload": "Upload or form request in progress"
                    case "media": "Media is playing"
                    case "unknown": "Page safety check could not hook into this page"
                    default: "Waiting for page safety check"
                    }
                    reply.finish(Inspection(safe:safe, reason:reason, detail:(result?["detail"] as? String).map { String($0.prefix(160)) } ?? "",
                                            children:children, viewport:viewport, stale: result?["stale"] as? Bool == true))
                case .failure(let error):
                    // Page JavaScript is switched off in this document: a
                    // sandboxed frame without allow-scripts, like the blank one
                    // YouTube embeds. Nothing the page runs there can start an
                    // upload, a call or media, so the page-world check has
                    // nothing to find. Drafts are still checked from Barc's own
                    // world, which does run there, and playing media natively.
                    // Any other failure still refuses.
                    if Self.isFrameGone(error) {
                        // Removed without a pagehide Barc could hear, as with a
                        // script-free ad frame. Its document, and any draft in
                        // it, no longer exists.
                        reply.finish(Inspection(safe: true, reason: "", children: 0, viewport: nil, gone: true))
                    } else if frame.kind == "barcWorkGuard", Self.isScriptingDisabled(error) {
                        reply.finish(Inspection(safe: true, reason: "", children: 0, viewport: nil))
                    } else {
                        reply.finish(nil)
                    }
                }
            }
        }
    }

    /// No field values cross the bridge or enter persistence. Protect current
    /// edits, including detached editors, but let untouched application data and
    /// explicitly cleared composers sleep. A submit event does not prove a save.
    static let draftsScript = #"""
    (() => {
      const bridge = window.webkit.messageHandlers.barcDraftGuard;
      const token = globalThis.crypto && crypto.randomUUID ? crypto.randomUUID() : String(Math.random()) + Date.now();
      const edited = new Set(), defaults = new WeakMap();
      let unknownEdit = false;
      // Content only the page's own memory holds, with no field to look at.
      let heldInMemory = '';
      const report = (event, extra) => bridge.postMessage({token, event, ...extra});
      // Only sizes cross the bridge. Barc stops protecting the files once the
      // page has sent them somewhere.
      const reportImport = files => report('import', {files: Array.from(files || [], file => file.size).slice(0, 256)});
      // Read the real target inside open shadow roots: at the document a
      // component's own text field is retargeted to its host element, which
      // is not an editor and would otherwise make every keystroke "unknown".
      const editorFor = event => {
        const path = typeof event.composedPath === 'function' ? event.composedPath() : [];
        const origin = path.length && path[0] instanceof Element ? path[0] : event.target;
        return origin instanceof Element
          ? origin.closest('input, textarea, select, [contenteditable]:not([contenteditable="false"]), [role="textbox"]') : null;
      };
      const rich = el => !el.matches('input, textarea, select');
      // A query typed into a search, filter, or SPA combobox (e.g. react-select)
      // is not unsaved work. Single-page apps keep it in the box indefinitely
      // (a Gmail search, a YouTube query, GitHub's "Go to file", react-select
      // dropdowns), which would otherwise keep the whole tab awake for days.
      // Internal captcha token textareas and hidden framework state inputs
      // (e.g. reCAPTCHA, Turnstile, Gmail's hidden `hist_state`) are written
      // by scripts, never by the user, and must not block hibernation forever.
      const internalFieldNames = /^(g-recaptcha-response|h-captcha-response|cf-turnstile-response|hist_state)$/i;
      const isInternalField = el => {
        const name = el.getAttribute('name') || '';
        const id = el.id || '';
        return internalFieldNames.test(name) || internalFieldNames.test(id);
      };
      const searchWords = /search|query|filter|\bfind\b|\bgo to\b|\bjump to\b|react-select/i;
      const isSearchField = el => isInternalField(el) || (el.tagName === 'INPUT'
        && (el.type === 'search' || el.getAttribute('role') === 'searchbox'
          || el.getAttribute('role') === 'combobox'
          || el.hasAttribute('aria-autocomplete')
          || !!el.closest('[role="search"], search')
          || el.name === 'q' || el.id === 'q'
          || [el.name, el.id, el.getAttribute('aria-label'), el.getAttribute('placeholder')]
               .some(value => !!value && searchWords.test(value))))
        || (el.tagName === 'INPUT' && ['checkbox', 'radio'].includes(el.type)
          && !!el.closest('[role="toolbar"], [role="search"], nav, header'));
      const hasContent = el => !!(el.textContent.trim() || el.querySelector('img, video, audio, object, embed, canvas, svg, input[type="file"]'));
      function initialState(el, beforeEdit = false) {
        // An input-only rich-editor event has an unknown original state.
        // Keep even an empty deletion protected without a pre-edit observation.
        if (rich(el)) return beforeEdit && !hasContent(el);
        if (el.tagName === 'SELECT') {
          const selected = Array.from(el.options, (o, i) => (beforeEdit ? o.selected : o.defaultSelected) ? i : -1).filter(i => i >= 0);
          return selected.length || el.multiple ? selected : (el.options.length ? [0] : []);
        }
        if (['checkbox','radio'].includes(el.type)) return beforeEdit ? el.checked : el.defaultChecked;
        return beforeEdit ? el.value : el.defaultValue;
      }
      function rememberBeforeEdit(event) {
        const editor = editorFor(event);
        // A framework can hydrate a field after focus. Refresh its baseline
        // until editing starts, then preserve that original state.
        if (editor && !edited.has(editor)) defaults.set(editor, initialState(editor, true));
      }
      // Code editors (Monaco, CodeMirror, Ace, Google Flow) route keystrokes
      // and pastes through a hidden proxy `<textarea>` and immediately clear
      // `textarea.value = ""` after copying into JS memory. Detect these so
      // clearing the proxy never fools Barc into sleeping unsaved editor state.
      const isCodeEditorProxy = el => {
        if (!el || el.tagName !== 'TEXTAREA') return false;
        if (el.closest('.monaco-editor, .CodeMirror, .cm-editor, .ace_editor, [role="code"]')) return true;
        if (el.getAttribute('aria-roledescription') === 'editor') return true;
        try {
          const rect = el.getBoundingClientRect();
          const cs = getComputedStyle(el);
          if ((rect.width <= 2 && rect.height <= 2) || cs.opacity === '0') return true;
        } catch (e) {}
        return false;
      };
      function markEdited(event) {
        const editor = editorFor(event);
        if (editor && editor.tagName === 'INPUT' && editor.type === 'file' && editor.files && editor.files.length) {
          // Web editors (Google Flow, Figma, JSON tools) often read a chosen
          // file into JS memory and immediately clear or unmount `<input type="file">`.
          reportImport(editor.files);
          return;
        }
        // Application-level custom events are not evidence of text entry.
        // Native editing in an unrecognised control must still fail closed.
        if (!editor && !event.isTrusted) return;
        if (editor && isSearchField(editor)) return;
        if (editor && isCodeEditorProxy(editor)) {
          heldInMemory = 'code editor';
          report('change');
          return;
        }
        // Saved read-only values can emit framework input/change events.
        // A field that already contains an edit stays protected if a save
        // temporarily locks it; becoming read-only is not proof of a save.
        if (editor && !edited.has(editor) && editor.matches('input[readonly], textarea[readonly], [aria-readonly="true"]')) return;
        if (!editor || (edited.size >= 256 && !edited.has(editor))) unknownEdit = true;
        else {
          // Keep the original defaults even if a framework changes them later.
          if (!defaults.has(editor)) defaults.set(editor, initialState(editor));
          edited.add(editor);
        }
        report('change');
      }
      // In a sandboxed document without allow-scripts no listener runs, not
      // even Barc's, so typing there is never observed. Find out once, and
      // in that case compare the fields themselves with their markup at check
      // time: with page scripts off, only the person (or a parent page)
      // changes them. Rich editors there count as drafts, to fail safe.
      let listenersRun = false;
      document.addEventListener('barc-draft-probe', () => { listenersRun = true; }, {once: true});
      document.dispatchEvent(new Event('barc-draft-probe'));
      function unobservedDraft() {
        if (document.designMode === 'on') return true;
        for (const el of document.querySelectorAll('input, textarea, select')) {
          if (el.tagName === 'SELECT') {
            if (Array.from(el.options).some(option => option.selected !== option.defaultSelected)) return true;
          } else if (['checkbox', 'radio'].includes(el.type)) {
            if (el.checked !== el.defaultChecked) return true;
          } else if (el.type === 'file') {
            if (el.files && el.files.length) return true;
          } else if (!['hidden', 'submit', 'button', 'reset', 'image'].includes(el.type) && !isSearchField(el)) {
            if (el.value !== el.defaultValue) return true;
          }
        }
        return Array.from(document.querySelectorAll('[contenteditable]:not([contenteditable="false"]), [role="textbox"]')).some(hasContent);
      }
      document.addEventListener('focusin', rememberBeforeEdit, true);
      document.addEventListener('pointerdown', rememberBeforeEdit, true);
      document.addEventListener('keydown', rememberBeforeEdit, true);
      document.addEventListener('beforeinput', event => { rememberBeforeEdit(event); markEdited(event); }, true);
      document.addEventListener('input', markEdited, true);
      document.addEventListener('change', markEdited, true);
      const onDrop = event => {
        const dt = event.dataTransfer;
        if (dt && ((dt.files && dt.files.length > 0) || (dt.items && Array.from(dt.items).some(i => i.kind === 'file')))) {
          reportImport(dt.files);
        }
      };
      window.addEventListener('drop', onDrop, true);
      document.addEventListener('paste', event => {
        const editor = editorFor(event);
        if (editor && isSearchField(editor)) return;
        const dt = event.clipboardData;
        if (dt && dt.files && dt.files.length > 0) {
          reportImport(dt.files);
          return;
        }
        const text = (dt && dt.getData) ? dt.getData('text/plain') : '';
        if (!text || !text.trim()) return;
        if (!editor || isCodeEditorProxy(editor)) {
          // A canvas app or a code editor's proxy textarea (Monaco,
          // CodeMirror, Flow) keeps the text where Barc cannot see it.
          heldInMemory = 'pasted content';
          report('change');
        } else {
          watchPaste(event, editor, text);
        }
      }, true);
      // A paste into an ordinary editor is a draft like any typing: protected
      // while it is there, released once it is sent, cleared or closed. Apps
      // that insert it themselves may send no input event, so the editor is
      // noted here. Some (ChatGPT, Claude) turn a long paste into an
      // attachment instead: if the text never shows up in the editor, it is
      // treated as a file given to the page.
      let pendingPastes = 0;
      function watchPaste(event, editor, text) {
        if (editor.matches('input[readonly], textarea[readonly], [aria-readonly="true"]')) return;
        rememberBeforeEdit(event);
        if (edited.size >= 256 && !edited.has(editor)) unknownEdit = true;
        else edited.add(editor);
        report('change');
        if (!text.includes('\n') && text.length < 80) return;
        const squash = value => String(value || '').replace(/\s+/g, '');
        const lines = text.split('\n').map(line => squash(line).slice(0, 40)).filter(line => line.length >= 4).slice(0, 20);
        if (!lines.length) return;
        const size = new Blob([text]).size;
        const arrived = () => [editor, document.activeElement].some(el => {
          if (!el) return false;
          const content = squash(typeof el.value === 'string' ? el.value : el.textContent);
          return lines.some(line => content.includes(line));
        });
        pendingPastes++;
        const settle = found => {
          pendingPastes--;
          if (found) report('change');
          else reportImport([{size}]);
        };
        const look = delays => setTimeout(() => {
          if (arrived()) settle(true);
          else if (delays.length > 1) look(delays.slice(1));
          else settle(false);
        }, delays[0]);
        look([0, 300, 1500]);
      }
      function hasDraft(el) {
        const initial = defaults.has(el) ? defaults.get(el) : initialState(el);
        if (rich(el)) {
          // Emptying an editor which already contained text can itself be an
          // unsaved deletion. Only an initially empty composer can clear here.
          return !initial || hasContent(el);
        }
        if (el.type === 'file') return !!(el.files && el.files.length);
        if (el.tagName === 'SELECT') {
          const selected = Array.from(el.options, (o, i) => o.selected ? i : -1).filter(i => i >= 0);
          return selected.length !== initial.length || selected.some((value, i) => value !== initial[i]);
        }
        if (['checkbox','radio'].includes(el.type)) return el.checked !== initial;
        return !['hidden','submit','button','reset','image'].includes(el.type) && el.value !== initial;
      }
      // An editor the page has taken out of the document still protects it for
      // a while: a framework can move a field and put it back, and a submit
      // event is no proof of a save. After that it is gone from the person's
      // view for good. Apps unmount the edit box of a sent message, a renamed
      // title or a closed dialog with the text still in it, and holding every
      // such page awake for days cost gigabytes. Read lazily for tests.
      const removedWindow = () => typeof globalThis.__barcTestRemovedDraftMs === 'number' ? globalThis.__barcTestRemovedDraftMs : 120000;
      const removedSince = new WeakMap();
      function abandoned(el) {
        if (el.isConnected) { removedSince.delete(el); return false; }
        if (!removedSince.has(el)) removedSince.set(el, performance.now());
        return performance.now() - removedSince.get(el) >= removedWindow();
      }
      // Which field holds the draft, for Barc's measurement log. Labels and
      // names only: field values never leave the page.
      let detail = '';
      const describe = el => {
        const label = el.getAttribute('aria-label') || el.getAttribute('placeholder') || el.getAttribute('name') || el.id || '';
        return el.tagName.toLowerCase() + (el.tagName === 'INPUT' ? '[' + el.type + ']' : '')
          + (label ? ' "' + String(label).slice(0, 40) + '"' : '') + (el.isConnected ? '' : ' (removed)');
      };
      // `filesUploaded` is Barc's word that every file given to this page has
      // been sent, so one still listed in its input is not waiting for anything.
      function isSafe(filesUploaded) {
        detail = '';
        if (heldInMemory) { detail = heldInMemory; return false; }
        if (pendingPastes > 0) { detail = 'pasted content'; return false; }
        if (unknownEdit) { detail = 'edit in a control Barc could not identify'; return false; }
        if (document.designMode === 'on') { detail = 'design mode'; return false; }
        if (!listenersRun && unobservedDraft()) { detail = 'field in a document without scripts'; return false; }
        for (const el of edited) {
          if (hasDraft(el) && !abandoned(el)) { detail = describe(el); return false; }
          edited.delete(el);
        }
        // Saved task titles and descriptions are not drafts just because they
        // contain text or differ from HTML defaults. File selections remain
        // protected even when no editing event was delivered.
        if (!filesUploaded) for (const el of document.querySelectorAll('input[type="file"]')) {
          if (el.files && el.files.length) { detail = describe(el); return false; }
        }
        return true;
      }
      Object.defineProperty(window, '__barcHibernation', {value: {token, isSafe, get reason() { return 'draft'; }, get detail() { return detail; }}});
      report('register');
      window.addEventListener('pagehide', () => report('gone'));
      window.addEventListener('pageshow', e => { if (e.persisted) report('register'); });
    })();
    """#

    /// Tracks calls, screen capture and requests carrying uploads in the page
    /// world. Native capture state is checked as well, including muted capture.
    static let workScript = #"""
    (() => {
      const bridge = window.webkit.messageHandlers.barcWorkGuard;
      const token = globalThis.crypto && crypto.randomUUID ? crypto.randomUUID() : String(Math.random()) + Date.now();
      const peers = new Set(), tracks = new Set(), streams = new WeakSet();
      let captureRequests = 0;
      // A peer is a call while it is being set up and once it has someone on
      // the other end. Bot-detection and fingerprinting scripts make peers only
      // to gather local network candidates and never connect them (signed-in
      // ChatGPT keeps one open); after the setup window those no longer keep a
      // tab awake. Read lazily so a test can shorten the window.
      const born = new WeakMap();
      const setupWindow = () => typeof globalThis.__barcTestPeerSetupMs === 'number' ? globalThis.__barcTestPeerSetupMs : 60000;
      const liveCall = peer => !!peer.remoteDescription || ['connecting', 'connected'].includes(peer.connectionState)
        || performance.now() - (born.get(peer) ?? 0) < setupWindow();
      const livePeers = () => Array.from(peers).filter(liveCall).length;
      const realtime = () => livePeers() > 0 || captureRequests > 0 || Array.from(tracks).some(t => t.readyState !== 'ended');
      // Requests that send something. One carrying a file or a lot of data is
      // an upload for as long as it takes. Anything else still open after a
      // minute is a long poll or a stream, not a form waiting to be saved:
      // Gmail keeps one open all day, which used to keep it awake for days.
      const requests = new Map();
      const requestWindow = () => typeof globalThis.__barcTestRequestWindowMs === 'number' ? globalThis.__barcTestRequestWindowMs : 60000;
      const bodySize = body => {
        try {
          if (body == null) return 0;
          if (typeof body === 'string') return body.length;
          if (body instanceof Blob) return body.size;
          if (body instanceof ArrayBuffer || ArrayBuffer.isView(body)) return body.byteLength;
          if (typeof ReadableStream === 'function' && body instanceof ReadableStream) return Infinity;
          if (body instanceof FormData) {
            let size = 0;
            for (const value of body.values()) size += value instanceof Blob ? value.size : String(value).length;
            return size;
          }
          return String(body).length;
        } catch (error) { return Infinity; }
      };
      const target = (method, url) => {
        try { const address = new URL(String(url), location.href); return method + ' ' + address.host + address.pathname.slice(0, 60); }
        catch (error) { return method; }
      };
      const openRequests = () => {
        const now = performance.now();
        return Array.from(requests.values()).filter(r => r.upload || now - r.start < requestWindow());
      };
      let reportedRealtime = false, reportedBusy = false, reason = '', detail = '';
      const busy = () => openRequests().length > 0 || realtime() || !reliable;
      const report = (event, extra) => {
        reportedRealtime = realtime();
        reportedBusy = busy();
        bridge.postMessage({token, event, realtime: reportedRealtime, busy: reportedBusy, ...extra});
      };
      // Sizes of the whole files or buffers in a body, which is how Barc tells
      // that a small file given to the page has been uploaded.
      const fileSizes = body => {
        try {
          if (body instanceof Blob) return [body.size];
          if (body instanceof ArrayBuffer || ArrayBuffer.isView(body)) return [body.byteLength];
          if (body instanceof FormData) return Array.from(body.values()).filter(value => value instanceof Blob).map(value => value.size).slice(0, 256);
        } catch (error) {}
        return [];
      };
      // 308 is how resumable uploads (Google, YouTube) accept a chunk.
      const accepted = status => (status >= 200 && status < 300) || status === 308;
      let ageCheck = 0;
      const begin = (key, body, label) => {
        // Forget long polls that never finished rather than let them pile up.
        if (requests.size >= 256) {
          for (const [other, request] of requests) {
            if (!request.upload && performance.now() - request.start >= requestWindow()) requests.delete(other);
          }
        }
        const size = bodySize(body);
        requests.set(key, {start: performance.now(), upload: size >= 65536, label, size, files: fileSizes(body)});
        report('change');
        // Tell Barc when the request stops counting.
        clearTimeout(ageCheck);
        ageCheck = setTimeout(() => report('change'), requestWindow() + 1);
      };
      const end = (key, ok = false) => {
        const request = requests.get(key);
        if (!request) return;
        requests.delete(key);
        // A stream's length is unknown; it counts as one upload-sized request.
        report('change', request.size > 0 ? {sent: request.size === Infinity ? 65536 : request.size, files: request.files, ok} : {});
      };
      let reliable = true;
      function trackCapture(track) {
        if (tracks.has(track)) return;
        tracks.add(track);
        const ended = () => { tracks.delete(track); report('change'); };
        track.addEventListener('ended', ended, {once:true});
        // Calling MediaStreamTrack.stop() changes readyState without
        // dispatching "ended". Notify the native protection state too.
        const stop = track.stop;
        if (typeof stop === 'function') {
          try {
            track.stop = function() {
              const result = stop.apply(this, arguments);
              if (track.readyState === 'ended') ended();
              return result;
            };
          } catch (error) { reliable = false; }
        }
      }
      function trackStream(stream) {
        streams.add(stream);
        for (const track of stream.getTracks()) trackCapture(track);
      }
      try {
        // Track both track.clone() and stream.clone(), including explicit
        // prototype calls. A stopped original does not end its live clones.
        for (const [type, tracked, register] of [
          [window.MediaStreamTrack, tracks, trackCapture],
          [window.MediaStream, streams, trackStream]
        ]) {
          if (!type || !type.prototype.clone) continue;
          const clone = type.prototype.clone;
          type.prototype.clone = function() {
            const copy = clone.apply(this, arguments);
            const captured = tracked.has(this) || (type === window.MediaStream && this.getTracks().some(track => tracks.has(track)));
            if (captured) { register(copy); report('change'); }
            return copy;
          };
        }
        if (window.RTCPeerConnection) {
          const Original = window.RTCPeerConnection;
          window.RTCPeerConnection = new Proxy(Original, {construct(target, args, newTarget) {
            const peer = Reflect.construct(target, args, newTarget);
            peers.add(peer); born.set(peer, performance.now()); report('change');
            // Tell Barc when an unanswered peer stops counting as a call.
            setTimeout(() => report('change'), setupWindow() + 1);
            peer.addEventListener('signalingstatechange', () => report('change'));
            peer.addEventListener('connectionstatechange', () => {
              if (peer.connectionState === 'closed') peers.delete(peer);
              report('change');
            });
            const close = peer.close;
            peer.close = function() { const result = close.apply(this, arguments); peers.delete(peer); report('change'); return result; };
            return peer;
          }});
          if (window.webkitRTCPeerConnection === Original) window.webkitRTCPeerConnection = window.RTCPeerConnection;
        }
        const devices = navigator.mediaDevices;
        if (devices) for (const name of ['getUserMedia', 'getDisplayMedia']) {
          if (!devices[name]) continue;
          const original = devices[name];
          devices[name] = function() {
            captureRequests++;
            report('change');
            try { return original.apply(this, arguments).then(stream => {
              trackStream(stream);
              return stream;
            }).finally(() => { captureRequests--; report('change'); }); }
            catch (error) { captureRequests--; report('change'); throw error; }
          };
        }
        const fetch = window.fetch;
        window.fetch = function(input, init) {
          const method = String(init && init.method || input && input.method || 'GET').toUpperCase();
          if (['GET','HEAD'].includes(method)) return fetch.apply(this, arguments);
          const key = {};
          begin(key, init && init.body, target(method, input && input.url || input));
          let ok = false;
          try {
            return fetch.apply(this, arguments)
              .then(response => { ok = accepted(response && response.status); return response; })
              .finally(() => end(key, ok));
          }
          catch (error) { end(key); throw error; }
        };
        const open = XMLHttpRequest.prototype.open, send = XMLHttpRequest.prototype.send;
        const methods = new WeakMap(), addresses = new WeakMap();
        XMLHttpRequest.prototype.open = function(method, url) {
          // Opening a request again cancels the one in flight without any
          // event, so it would otherwise count as in progress forever.
          end(this);
          methods.set(this, String(method).toUpperCase());
          addresses.set(this, url);
          return open.apply(this, arguments);
        };
        XMLHttpRequest.prototype.send = function(body) {
          const method = methods.get(this);
          // Treat empty-string GET/HEAD XHRs (e.g. Gmail's long-poll push channel
          // calling `xhr.send("")`) the same as `xhr.send(null)` rather than as uploads.
          if ((body == null || bodySize(body) === 0) && ['GET','HEAD'].includes(method)) return send.apply(this, arguments);
          const request = this;
          begin(request, body, target(method || 'POST', addresses.get(request)));
          request.addEventListener('loadend', () => end(request, accepted(request.status)), {once:true});
          try { return send.apply(this, arguments); } catch (error) { end(request); throw error; }
        };
      } catch (error) { reliable = false; }
      function isSafe() {
        for (const peer of peers) if (peer.signalingState === 'closed') peers.delete(peer);
        for (const track of tracks) if (track.readyState === 'ended') tracks.delete(track);
        // Recheck live state even when a site used a prototype method instead
        // of our instance wrapper, or a request aged out while timers were
        // throttled. Cached bridge state is not a sleep veto.
        if (reportedRealtime !== realtime() || reportedBusy !== busy()) report('change');
        detail = '';
        if (!reliable) { reason = 'unknown'; return false; }
        if (captureRequests > 0 || livePeers() > 0 || tracks.size > 0) { reason = 'call'; return false; }
        const inFlight = openRequests();
        if (inFlight.length) {
          const oldest = inFlight[0];
          reason = 'upload';
          detail = inFlight.length + (inFlight.length === 1 ? ' request, ' : ' requests, oldest ')
            + oldest.label + ' open ' + Math.round((performance.now() - oldest.start) / 1000) + ' s' + (oldest.upload ? ', large body' : '');
          return false;
        }
        // Audible media only. A muted autoplay clip (a news homepage, a feed)
        // is decoration, not something the person is listening to.
        if (Array.from(document.querySelectorAll('audio, video')).some(el => !el.paused && !el.ended && !el.muted && el.volume > 0)) { reason = 'media'; return false; }
        reason = '';
        return true;
      }
      Object.defineProperty(window, '__barcHibernation', {value: {token, isSafe, get reason() { return reason; }, get detail() { return detail; }}});
      report('register');
      window.addEventListener('pagehide', () => report('gone'));
      window.addEventListener('pageshow', e => { if (e.persisted) report('register'); });
    })();
    """#
}
