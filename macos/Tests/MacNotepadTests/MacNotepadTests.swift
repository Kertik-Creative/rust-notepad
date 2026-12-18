import Foundation
import MacNotepadCore

func assertTrue(_ cond: Bool, _ msg: String, file: String = #file, line: Int = #line) {
    if !cond {
        fputs("FAIL [\(file):\(line)] \(msg)\n", stderr)
        exit(1)
    }
}

func runAllTests() throws {
    // 1. Encoding detection and roundtrip
    let utf8BomData = Data([0xEF, 0xBB, 0xBF]) + Data("Hello\nWorld".utf8)
    let (enc1, bom1) = EncodingUtil.detectEncoding(utf8BomData)
    assertTrue(enc1 == .utf8Bom && bom1 == 3, "UTF-8 BOM detection")

    let utf16Le = EncodingUtil.encodeText("Ahoj Svet", encoding: .utf16Le)
    let (enc2, bom2) = EncodingUtil.detectEncoding(utf16Le)
    assertTrue(enc2 == .utf16Le && bom2 == 2, "UTF-16 LE detection")
    let decoded = utf16Le.withUnsafeBytes { raw in
        EncodingUtil.decodeBytes(raw.bindMemory(to: UInt8.self), encoding: enc2, bomLen: bom2)
    }
    assertTrue(decoded == "Ahoj Svet", "UTF-16 LE decode")

    let utf16Be = EncodingUtil.encodeText("Mac Notepad", encoding: .utf16Be)
    let (enc3, bom3) = EncodingUtil.detectEncoding(utf16Be)
    assertTrue(enc3 == .utf16Be && bom3 == 2, "UTF-16 BE detection")

    // 2. Piece-table insert, delete, undo, redo, find, replace
    let tb = TextBuffer(string: "alpha beta\ngamma delta\n")
    assertTrue(tb.lineCount == 3, "lineCount == 3")
    assertTrue(tb.lineText(lineIndex: 0) == "alpha beta", "line 0")
    assertTrue(tb.lineText(lineIndex: 1) == "gamma delta", "line 1")

    let pos = tb.insert(offset: 6, text: "SUPER ", cursorForUndo: 6)
    assertTrue(pos == 12, "insert cursor pos")
    assertTrue(tb.lineText(lineIndex: 0) == "alpha SUPER beta", "after insert")
    assertTrue(tb.dirty, "dirty after insert")

    let undoCur = tb.undo(currentCursor: pos)
    assertTrue(undoCur == 6, "undo restores pre-insert cursor")
    assertTrue(tb.lineText(lineIndex: 0) == "alpha beta", "after undo")
    let redoCur = tb.redo(currentCursor: undoCur!)
    assertTrue(redoCur == 12, "redo restores pre-undo cursor")
    assertTrue(tb.lineText(lineIndex: 0) == "alpha SUPER beta", "after redo")

    let found = tb.findNext(query: "GAMMA", fromOffset: 0, regex: false)
    assertTrue(found != nil && tb.textInRange(found!) == "gamma", "findNext plain")
    let regexFound = tb.findNext(query: "s[u]per", fromOffset: 0, regex: true)
    assertTrue(regexFound != nil, "findNext regex")
    let replaced = tb.replaceAll(query: "alpha", replacement: "OMEGA", regex: false)
    assertTrue(replaced == 1 && tb.lineText(lineIndex: 0) == "OMEGA SUPER beta", "replaceAll")

    // 2b. Case-insensitive plain replaceAll
    let tbCase = TextBuffer(string: "Alpha beta ALPHA alpha")
    let caseCount = tbCase.replaceAll(query: "alpha", replacement: "X", regex: false)
    assertTrue(caseCount == 3 && tbCase.fullText() == "X beta X X", "case-insensitive plain replaceAll")

    // 2c. Atomic replace(range:with:) single undo entry & UTF-8 boundary cursor roundtrip
    let tbReplace = TextBuffer(string: "a😀b c")
    // "a" is 1 byte, "😀" is 4 bytes (offsets 1..<5), "b" at 5
    let afterReplace = tbReplace.replace(range: 1..<5, with: "Z", cursorForUndo: 5)
    assertTrue(tbReplace.fullText() == "aZb c" && afterReplace == 2, "atomic replace result")
    // Pass an unaligned offset inside multi-byte char or normal cursor; undo should restore "a😀b c" in 1 step
    let u1 = tbReplace.undo(currentCursor: afterReplace)
    assertTrue(u1 == 5 && tbReplace.fullText() == "a😀b c", "single undo restores pre-replace text and cursor")
    let uNone = tbReplace.undo(currentCursor: u1!)
    assertTrue(uNone == nil, "no second undo entry after atomic replace")
    let r1 = tbReplace.redo(currentCursor: 2) // mid-emoji byte offset 2 snaps to 1
    assertTrue(r1 == 2 && tbReplace.fullText() == "aZb c", "redo restores post-replace state")
    // Verify snapping when invalid UTF-8 offset is passed to undo
    let tbSnap = TextBuffer(string: "a😀b")
    let insPos = tbSnap.insert(offset: 5, text: "!", cursorForUndo: 2) // cursorForUndo 2 is mid-emoji -> snaps to 1
    let snappedUndo = tbSnap.undo(currentCursor: insPos)
    assertTrue(snappedUndo == 1, "undo snaps restored cursor to UTF-8 boundary")
    let snappedRedo = tbSnap.redo(currentCursor: 1)
    assertTrue(snappedRedo == 6, "redo restores pre-undo cursor")

    // 3. Mmap huge file lazy line indexing
    let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmpDir) }

    let fileURL = tmpDir.appendingPathComponent("huge.txt")
    let chunk = String(repeating: "0123456789abcdef\n", count: 6000)
    try chunk.write(to: fileURL, atomically: true, encoding: .utf8)

    let mappedTb = try TextBuffer.openMapped(url: fileURL)
    if case .owned = mappedTb.backing { } else {
        assertTrue(false, "files <= 4 MB should load into .owned backing")
    }
    assertTrue(!mappedTb.fullyIndexed, "initial partial index")
    assertTrue(mappedTb.lineCount == 4096, "initial 4096 lines")
    let fullStarts = mappedTb.scanMappedLineStarts()
    mappedTb.applyBackgroundLineStarts(fullStarts)
    assertTrue(mappedTb.fullyIndexed && mappedTb.lineCount == 6001, "full background index 6001 lines")
    assertTrue(mappedTb.lineText(lineIndex: 5999) == "0123456789abcdef", "line 5999 text")

    // 3b. > 4 MB file uses MappedFile, and non-regular file throws error
    let bigURL = tmpDir.appendingPathComponent("over4mb.txt")
    let bigLine = String(repeating: "A", count: 1023) + "\n"
    let bigContent = String(repeating: bigLine, count: 4200) // ~4.3 MB > 4 MB
    try bigContent.write(to: bigURL, atomically: true, encoding: .utf8)
    let bigTb = try TextBuffer.openMapped(url: bigURL)
    if case .mapped = bigTb.backing { } else {
        assertTrue(false, "files > 4 MB should use .mapped backing")
    }
    assertTrue(bigTb.lineCount == 4096 && !bigTb.fullyIndexed, "big mapped file partial index")

    var dirMapThrew = false
    do {
        _ = try MappedFile.open(url: tmpDir)
    } catch {
        dirMapThrew = true
    }
    assertTrue(dirMapThrew, "MappedFile.open rejects non-regular directory")

    var dirBufThrew = false
    do {
        _ = try TextBuffer.openMapped(url: tmpDir)
    } catch {
        dirBufThrew = true
    }
    assertTrue(dirBufThrew, "TextBuffer.openMapped rejects non-regular directory")

    // 4. Session roundtrip
    let sessionURL = tmpDir.appendingPathComponent("session.json")
    let session = NotepadSession(
        tabs: [SavedTab(path: nil, title: "Untitled", draftContent: "hello", cursorOffset: 5, scrollLine: 0)],
        activeTab: 0,
        wordWrap: true,
        zoom: 1.5
    )
    try session.save(to: sessionURL)
    let loaded = NotepadSession.load(from: sessionURL)
    assertTrue(loaded == session, "session roundtrip")

    // 5. DiagnosticLog ring buffer cap & thread safety
    let log = DiagnosticLog()
    assertTrue(log.capacity == 200, "DiagnosticLog default capacity == 200")
    for i in 1...250 {
        log.record("Event \(i)")
    }
    let recent = log.recentLogs()
    assertTrue(recent.count == 200, "DiagnosticLog capped at 200 entries")
    assertTrue(recent.first?.contains("Event 51") == true, "oldest retained entry is Event 51")
    assertTrue(recent.last?.contains("Event 250") == true, "newest retained entry is Event 250")
    assertTrue(recent.first?.hasPrefix("[") == true && recent.first?.contains("Z] ") == true, "timestamp prefix present")

    let smallLog = DiagnosticLog(capacity: 3)
    smallLog.record("one")
    smallLog.record("two")
    smallLog.record("three")
    smallLog.record("four")
    let smallRecent = smallLog.recentLogs()
    assertTrue(smallRecent.count == 3, "custom capacity 3")
    assertTrue(smallRecent[0].hasSuffix("] two") && smallRecent[2].hasSuffix("] four"), "ring wrap chronological order")

    // Concurrent recording stress check
    let concurrentLog = DiagnosticLog(capacity: 50)
    let group = DispatchGroup()
    for t in 0..<4 {
        DispatchQueue.global().async(group: group) {
            for j in 0..<100 {
                concurrentLog.record("t\(t)-\(j)")
            }
        }
    }
    group.wait()
    assertTrue(concurrentLog.recentLogs().count == 50, "concurrent DiagnosticLog cap == 50")

    // 6. BugReportBuilder Markdown formatting
    let state = BugReportStateSummary(
        openTabCount: 3,
        wordWrap: true,
        zoom: 1.25,
        lastCrashReport: "Exception: NSRangeException\nReason: Index out of bounds"
    )
    let fullReport = BugReportBuilder.formatMarkdownReport(
        title: "Scroll glitch on resize",
        category: .ui,
        description: "1. Resize window\n2. Observe gutter",
        includeDiagnostics: true,
        includeLogs: true,
        stateSummary: state,
        logs: ["[2026-12-18 10:00:00.000Z] App launched"]
    )
    assertTrue(fullReport.contains("## [UI / Layout] Scroll glitch on resize"), "markdown title & category")
    assertTrue(fullReport.contains("Mac Notepad 0.1.0"), "app name & version in diagnostics")
    assertTrue(fullReport.contains("Open Tabs:** 3"), "open tabs in diagnostics")
    assertTrue(fullReport.contains("Word Wrap:** On"), "word wrap in diagnostics")
    assertTrue(fullReport.contains("Zoom:** 125%"), "zoom in diagnostics")
    assertTrue(fullReport.contains("Last Uncaught Exception") && fullReport.contains("NSRangeException"), "crash report surfaced")
    assertTrue(fullReport.contains("### Recent Logs") && fullReport.contains("App launched"), "logs included")

    let minimalReport = BugReportBuilder.formatMarkdownReport(
        title: "Feature idea",
        category: .feature,
        description: "Add split view",
        includeDiagnostics: false,
        includeLogs: false,
        stateSummary: state,
        logs: ["[2026-12-18 10:00:00.000Z] App launched"]
    )
    assertTrue(!minimalReport.contains("System & App Diagnostics"), "diagnostics excluded when unchecked")
    assertTrue(!minimalReport.contains("Recent Logs"), "logs excluded when unchecked")

    // 7. BugReportBuilder saveReportToDisk
    let bugReportsDir = tmpDir.appendingPathComponent("BugReports", isDirectory: true)
    let fixedDate = Date(timeIntervalSince1970: 1_766_073_600)
    let saved1 = try BugReportBuilder.saveReportToDisk(fullReport, in: bugReportsDir, date: fixedDate)
    let saved2 = try BugReportBuilder.saveReportToDisk(fullReport, in: bugReportsDir, date: fixedDate)
    assertTrue(saved1.lastPathComponent.hasPrefix("bug-report-") && saved1.pathExtension == "md", "saved filename format")
    assertTrue(saved1 != saved2, "collision avoids overwrite")
    let savedContent = try String(contentsOf: saved1, encoding: .utf8)
    assertTrue(savedContent == fullReport, "saved report contents match")

    // 8. BugReportBuilder githubIssueURL
    let longBody = String(repeating: "A", count: 5000)
    let issueURL = BugReportBuilder.githubIssueURL(
        title: "[Bug] Crash on open & save?",
        body: longBody,
        maxBodyLength: 500
    )
    assertTrue(issueURL != nil, "githubIssueURL created")
    if let url = issueURL {
        assertTrue(url.absoluteString.hasPrefix("https://github.com/Kertik-Creative/rust-notepad/issues/new?"), "target repo URL")
        let comps = URLComponents(url: url, resolvingAgainstBaseURL: false)
        let titleItem = comps?.queryItems?.first(where: { $0.name == "title" })?.value
        let bodyItem = comps?.queryItems?.first(where: { $0.name == "body" })?.value
        assertTrue(titleItem == "[Bug] Crash on open & save?", "URL-encoded title roundtrips")
        assertTrue(bodyItem != nil && bodyItem!.count <= 500, "body truncated to maxBodyLength")
        assertTrue(bodyItem?.contains("truncated") == true, "truncation notice appended")
    }

    // 9. BugReportBuilder path redaction
    let homeDir = NSHomeDirectory()
    let sampleWithPaths = "Crash at \(homeDir)/Desktop/secret.txt and /Users/alice/Documents/file.txt"
    let redacted = BugReportBuilder.redactPaths(sampleWithPaths)
    assertTrue(!redacted.contains(homeDir), "redactPaths removes NSHomeDirectory()")
    assertTrue(!redacted.contains("/Users/alice"), "redactPaths removes /Users/<user>")
    assertTrue(redacted.contains("~/Desktop/secret.txt"), "home replaced with ~")
    assertTrue(redacted.contains("/Users/<redacted>/Documents/file.txt"), "other user replaced with /Users/<redacted>")

    let crashDir = tmpDir.appendingPathComponent("CrashLogs", isDirectory: true)
    BugReportBuilder.recordUncaughtCrashReport("Exception in \(homeDir)/dev/app.swift (/Users/bob/proj)", in: crashDir)
    let loadedCrash = BugReportBuilder.loadLastCrashReport(from: crashDir)
    assertTrue(loadedCrash != nil && !loadedCrash!.contains(homeDir) && !loadedCrash!.contains("/Users/bob"), "lastCrashReport redacted")

    let redactedState = BugReportStateSummary(openTabCount: 1, wordWrap: false, zoom: 1.0, lastCrashReport: "At /Users/charlie/test")
    let redactedReport = BugReportBuilder.formatMarkdownReport(
        title: "Issue at \(homeDir)/file.txt",
        category: .bug,
        description: "Opened /Users/dave/notes.md",
        includeDiagnostics: true,
        includeLogs: true,
        stateSummary: redactedState,
        logs: ["[2026-12-18 10:00:00.000Z] Read \(homeDir)/a.txt and /Users/eve/b.txt"]
    )
    assertTrue(!redactedReport.contains(homeDir), "markdown report redacts NSHomeDirectory")
    assertTrue(!redactedReport.contains("/Users/charlie") && !redactedReport.contains("/Users/dave") && !redactedReport.contains("/Users/eve"), "markdown report redacts /Users/<user>")

    if let redactedURL = BugReportBuilder.githubIssueURL(title: "Path \(homeDir)/x", body: "Log /Users/frank/y") {
        let comps = URLComponents(url: redactedURL, resolvingAgainstBaseURL: false)
        let qTitle = comps?.queryItems?.first(where: { $0.name == "title" })?.value ?? ""
        let qBody = comps?.queryItems?.first(where: { $0.name == "body" })?.value ?? ""
        assertTrue(!qTitle.contains(homeDir) && qTitle.contains("~/x"), "githubIssueURL redacts title")
        assertTrue(!qBody.contains("/Users/frank") && qBody.contains("/Users/<redacted>/y"), "githubIssueURL redacts body")
    } else {
        assertTrue(false, "githubIssueURL should succeed for redaction test")
    }

    // 10. IPC server & client roundtrip
    let shortSock = URL(fileURLWithPath: "/tmp/mnp-test-\(ProcessInfo.processInfo.processIdentifier).sock")
    defer { try? FileManager.default.removeItem(at: shortSock) }
    let ipcSem = DispatchSemaphore(value: 0)
    nonisolated(unsafe) var receivedPath: String?
    let server = NotepadIpcServer(socketURL: shortSock) { msg in
        if case .openFile(let p) = msg {
            receivedPath = p
        }
        ipcSem.signal()
    }
    server.start()
    Thread.sleep(forTimeInterval: 0.05)
    let sent = NotepadIpc.trySend(.openFile("/tmp/sample.txt"), socketURL: shortSock)
    assertTrue(sent, "IPC client send succeeds")
    let waited = ipcSem.wait(timeout: .now() + 2.0)
    assertTrue(waited == .success && receivedPath == "/tmp/sample.txt", "IPC server receives message")
    server.stop()

    print("MacNotepadSelfTest: ALL 10 TEST SUITES PASSED")
}

try runAllTests()
