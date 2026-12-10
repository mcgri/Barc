// Added for Barc: files and pastes stop holding a page awake once they are safe, 2026-12-10.
import AppKit
import Foundation
import Testing
import WebKit
@testable import Barc

@Suite("Files and pastes given to a page", .serialized)
@MainActor
struct ImportedFileHibernationTests {
    /// A page whose fetch is answered by the test: `answer(status)` settles
    /// the oldest request. Nothing leaves the process.
    private func page(_ html: String = "<p>Fixture</p>") async throws -> WKWebView {
        let network = "window.waiting = []; window.fetch = () => new Promise((resolve, reject) => waiting.push({resolve, reject})); window.answer = status => { waiting.shift().resolve({status}); return true; };"
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.userContentController.addUserScript(WKUserScript(source: network, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        PageHibernationGuard.shared.attach(config.userContentController)
        let view = WKWebView(frame: NSRect(x: 0, y: 0, width: 640, height: 480), configuration: config)
        try await MemoryTestPage.load(view, html: html)
        #expect(await MemoryTestPage.safe(view))
        return view
    }

    private func settle(_ time: TimeInterval = 0, _ body: () async throws -> Void) async rethrows {
        let original = PageHibernationGuard.shared.uploadSettleTime
        PageHibernationGuard.shared.uploadSettleTime = time
        defer { PageHibernationGuard.shared.uploadSettleTime = original }
        try await body()
    }

    private func run(_ script: String, in view: WKWebView) async throws {
        _ = try await view.evaluateJavaScript("(() => { \(script) })(); true")
        try await Task.sleep(for: .milliseconds(60))
    }

    private func file(bytes: Int) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appending(path: "barc-import-\(UUID()).bin")
        try Data(count: bytes).write(to: url)
        return url
    }

    private let paste = "const paste = (el, text, files = []) => { const data = new DataTransfer(); if (text) data.setData('text/plain', text); for (const f of files) data.items.add(f); el.dispatchEvent(new ClipboardEvent('paste', {clipboardData: data, bubbles: true, cancelable: true})); };"
    private let letter = "'Dear customer,\\nthank you for your order of the twelfth.\\nKind regards'"

    // MARK: Files

    @Test("A picked file holds the page until its upload is accepted")
    func uploadedFile() async throws {
        let view = try await page()
        let url = try file(bytes: 300_000); defer { try? FileManager.default.removeItem(at: url) }
        try await settle {
            PageHibernationGuard.shared.markImportedFiles([url], in: view)
            #expect(!(await MemoryTestPage.safe(view)))
            #expect(PageHibernationGuard.shared.sleepExplanation(for: view) == PageHibernationGuard.importedFileReason)
            try await run("fetch('/upload', {method: 'POST', body: new Blob([new Uint8Array(300000)])})", in: view)
            #expect(!(await MemoryTestPage.safe(view)), "Still being sent")
            try await run("answer(200)", in: view)
            #expect(await MemoryTestPage.safe(view), "The server has it")
        }
    }

    @Test("A file the page only read into memory keeps it awake, whatever small reports it sends")
    func unsentFile() async throws {
        let view = try await page()
        let url = try file(bytes: 2_000); defer { try? FileManager.default.removeItem(at: url) }
        try await settle {
            PageHibernationGuard.shared.markImportedFiles([url], in: view)
            try await run("fetch('/log', {method: 'POST', body: 'x'.repeat(9000)}); answer(200); fetch('/log', {method: 'POST', body: new Blob(['y'.repeat(4000)])}); answer(200)", in: view)
            #expect(!(await MemoryTestPage.safe(view)))
            try await run("const form = new FormData(); form.append('file', new File([new Uint8Array(2000)], 'a.json')); fetch('/upload', {method: 'POST', body: form}); answer(201)", in: view)
            #expect(await MemoryTestPage.safe(view), "This one was the file itself")
        }
    }

    @Test("A refused or broken upload does not count as saved", arguments: ["answer(500)", "waiting.shift().reject(new Error('offline'))"])
    func failedUpload(outcome: String) async throws {
        let view = try await page()
        let url = try file(bytes: 300_000); defer { try? FileManager.default.removeItem(at: url) }
        try await settle {
            PageHibernationGuard.shared.markImportedFiles([url], in: view)
            try await run("fetch('/upload', {method: 'PUT', body: new Uint8Array(300000)}).catch(() => {}); \(outcome)", in: view)
            #expect(!(await MemoryTestPage.safe(view)))
        }
    }

    @Test("A page between two chunks is not finished")
    func chunkGap() async throws {
        let view = try await page()
        let url = try file(bytes: 300_000); defer { try? FileManager.default.removeItem(at: url) }
        try await settle(3_600) {
            PageHibernationGuard.shared.markImportedFiles([url], in: view)
            try await run("fetch('/chunk', {method: 'PUT', body: new Uint8Array(150000)}); answer(308)", in: view)
            #expect(!(await MemoryTestPage.safe(view)), "The next chunk may be about to start")
        }
        try await settle { #expect(await MemoryTestPage.safe(view), "Quiet for long enough") }
    }

    @Test("A file sent by its own input stops counting once uploaded; choosing another one counts again")
    func inputKeepsFile() async throws {
        let view = try await page("<input type='file' id='pick'>")
        let choose = "const data = new DataTransfer(); data.items.add(new File([new Uint8Array(size)], 'a.bin')); pick.files = data.files; pick.dispatchEvent(new Event('change', {bubbles: true}));"
        try await settle {
            try await run("const size = 90000; \(choose)", in: view)
            #expect(!(await MemoryTestPage.safe(view)))
            try await run("fetch('/upload', {method: 'POST', body: pick.files[0]}); answer(200)", in: view)
            #expect(await MemoryTestPage.safe(view), "Still selected, but already on the server")
            try await run("const size = 80000; \(choose)", in: view)
            #expect(!(await MemoryTestPage.safe(view)))
        }
    }

    @Test("Every file has to go, and an earlier upload does not cover a later file")
    func severalFiles() {
        var files = PageHibernationGuard.ImportedFiles(frame: nil, sizes: [500, 500, 200_000])
        files.requestFinished(size: 200_000, files: [200_000], succeeded: true)
        #expect(!files.isUploaded)
        files.requestFinished(size: 700, files: [500], succeeded: true)
        #expect(!files.isUploaded)
        files.requestFinished(size: 700, files: [500], succeeded: true)
        #expect(files.isUploaded)
        let report = files.requestFinished(size: 3_000, files: [3_000], succeeded: true)
        #expect(!report, "A binary log report must not look like more uploading")
        #expect(files.isUploaded)
        #expect(!PageHibernationGuard.ImportedFiles(frame: nil, sizes: [nil]).isUploaded, "An unknown size is not a saved file")
        #expect(!PageHibernationGuard.ImportedFiles(frame: nil, sizes: []).isUploaded)
    }

    // MARK: Pastes

    @Test("A long paste into a message is a draft until the message is cleared or closed", arguments: ["editor.textContent = ''", "editor.remove()"])
    func pastedMessage(finish: String) async throws {
        let view = try await page("<div id='editor' contenteditable='true'></div>")
        _ = try await view.callAsyncJavaScript("globalThis.__barcTestRemovedDraftMs = 300", arguments: [:], in: nil, contentWorld: .defaultClient)
        // As Gmail does: the app inserts the text itself, with no input event.
        try await run("\(paste) const text = \(letter); paste(editor, text); editor.innerText = text;", in: view)
        try await Task.sleep(for: .milliseconds(500))
        #expect(!(await MemoryTestPage.safe(view)), "Not sent yet")
        try await run(finish, in: view)
        _ = await MemoryTestPage.safe(view)
        try await Task.sleep(for: .milliseconds(500))
        #expect(await MemoryTestPage.safe(view), "This held Gmail awake for days")
    }

    @Test("A paste the app turns into an attachment is protected until that is uploaded")
    func pasteBecomesAttachment() async throws {
        let view = try await page("<div id='editor' contenteditable='true'></div>")
        try await settle {
            try await run("\(paste) window.text = \(letter); paste(editor, text);", in: view)
            #expect(!(await MemoryTestPage.safe(view)))
            try await Task.sleep(for: .milliseconds(2200))
            #expect(!(await MemoryTestPage.safe(view)), "The editor is empty, but the text went somewhere")
            try await run("fetch('/attach', {method: 'POST', body: new File([text], 'pasted.txt')}); answer(200)", in: view)
            #expect(await MemoryTestPage.safe(view))
        }
    }

    @Test("A paste with no editor to hold it stays protected")
    func pasteIntoCanvas() async throws {
        let view = try await page("<canvas id='board'></canvas>")
        try await run("\(paste) paste(board, 'a shape')", in: view)
        #expect(!(await MemoryTestPage.safe(view)))
    }

    // MARK: Telling the person

    @Test("Only heavy pages that have been hidden a while are mentioned, and not repeatedly")
    func noticePolicy() {
        let heavy: UInt64 = 900 * 1024 * 1024
        #expect(TabSuspension.shouldNoticeKeptAwake(memory: heavy, idle: 3_600, lastNotice: nil, now: 10_000))
        #expect(!TabSuspension.shouldNoticeKeptAwake(memory: 50 * 1024 * 1024, idle: 3_600, lastNotice: nil, now: 10_000))
        #expect(!TabSuspension.shouldNoticeKeptAwake(memory: heavy, idle: 60, lastNotice: nil, now: 10_000))
        #expect(!TabSuspension.shouldNoticeKeptAwake(memory: heavy, idle: 3_600, lastNotice: 9_000, now: 10_000))
        #expect(TabSuspension.shouldNoticeKeptAwake(memory: heavy, idle: 3_600, lastNotice: 9_000, now: 40_000))
    }

    @Test("Sleep Now sleeps a protected hidden tab but never the one on screen")
    func sleepNow() async throws {
        let (session, hidden, visible) = try await sessionWithHiddenDraft()
        #expect(await session.sleepNow(hidden))
        #expect(!hidden.isLoaded)
        #expect(!(await session.sleepNow(visible)))
        #expect(visible.isLoaded)
    }

    @Test("A heavy draft that will not sleep is mentioned once, with a way to sleep it")
    func keptAwakeNotice() async throws {
        let (session, hidden, _) = try await sessionWithHiddenDraft()
        var toasts: [Toast] = []
        session.showToast = { toasts.append($0) }
        let threshold = TabSuspension.noticeThreshold
        TabSuspension.noticeThreshold = 1
        defer { TabSuspension.noticeThreshold = threshold }
        var time: TimeInterval = 0
        var frontmost = false
        let settings = Settings(defaults: UserDefaults(suiteName: "barc.notice.\(UUID())")!)
        let driver = TabSuspender(session: session, settings: settings, uptime: { time },
                                  additionalVisibleProfiles: { [] }, isFrontmost: { frontmost })
        time = 14 * 60
        await driver.evaluate(.idle)
        #expect(toasts.isEmpty, "Not hidden long enough")
        time = 20 * 60
        await driver.evaluate(.idle)
        #expect(toasts.isEmpty, "Nobody is looking at Barc")
        frontmost = true
        for minute in 30...34 { time = Double(minute) * 60; await driver.evaluate(.idle) }
        #expect(toasts.count == 1)
        #expect(toasts.first?.action != nil)
        #expect(toasts.first?.message.contains("127.0.0.1") == true)
        #expect(hidden.isLoaded, "Telling the person is all that happens")
    }

    private func sessionWithHiddenDraft() async throws -> (BrowserSession, hidden: Tab, visible: Tab) {
        let session = TestSession.make().0
        let profile = try #require(session.addProfile(named: "Notice fixture"))
        session.addSpace(named: "Fixture", profile: profile)
        let draft = try await MemoryTestPage.make(identity: profile.identity, html: "<textarea id='note'></textarea>")
        _ = try await draft.evaluateJavaScript("note.value='unfinished'; note.dispatchEvent(new Event('input', {bubbles:true})); true")
        let hidden = session.adoptGlancedTab(draft, after: session.activeTab)
        let visible = session.adoptGlancedTab(try await MemoryTestPage.make(identity: profile.identity), after: hidden)
        session.selectTab(visible)
        #expect(hidden.isLoaded && visible.isLoaded)
        return (session, hidden, visible)
    }
}
