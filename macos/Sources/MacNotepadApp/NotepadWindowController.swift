import AppKit
import MacNotepadCore
import UniformTypeIdentifiers

final class NotepadRootView: NSView {
    var onLayout: (() -> Void)?
    override var isFlipped: Bool { true }
    override func layout() {
        super.layout()
        onLayout?()
    }
}

final class NotepadWindowController: NSWindowController,
    NSWindowDelegate,
    TabStripDelegate,
    FindBarDelegate,
    ReloadBannerDelegate,
    StatusBarDelegate,
    EditorViewDelegate
{
    private var tabs: [EditorTabModel] = []
    private var activeTabIndex: Int = 0
    private var showFindBar: Bool = false
    private var wordWrap: Bool = false
    private var zoom: Double = 1.0
    private var statusNote: String = ""

    private let rootView = NotepadRootView()
    private let titleVisualEffect = NSVisualEffectView()
    private let tabStrip = TabStripView()
    private let findBar = FindBarView()
    private let reloadBanner = ReloadBannerView()
    private let editorView: EditorView
    private let statusBar = StatusBarView()

    private let smokeMode: Bool
    private var nextGeneration: UInt64 = 1

    init(initialFiles: [URL] = [], restoreSession: Bool = true, smokeMode: Bool = false) {
        self.smokeMode = smokeMode
        let placeholder = EditorTabModel()
        self.tabs = [placeholder]
        self.editorView = EditorView(tab: placeholder)

        let window = NSWindow(
            contentRect: NSRect(x: 120, y: 120, width: 1060, height: 720),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = "Mac Notepad"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.minSize = NSSize(width: 520, height: 360)
        window.isReleasedWhenClosed = false

        super.init(window: window)
        window.delegate = self

        setupUI()
        loadInitialState(initialFiles: initialFiles, restoreSession: restoreSession)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) not supported")
    }

    private func setupUI() {
        guard let window = window else { return }

        titleVisualEffect.material = .titlebar
        titleVisualEffect.blendingMode = .withinWindow
        titleVisualEffect.state = .followsWindowActiveState

        tabStrip.delegate = self
        findBar.delegate = self
        findBar.isHidden = true
        reloadBanner.delegate = self
        reloadBanner.isHidden = true
        editorView.delegate = self
        statusBar.delegate = self

        rootView.onLayout = { [weak self] in self?.layoutSubviews() }
        rootView.addSubview(titleVisualEffect)
        rootView.addSubview(tabStrip)
        rootView.addSubview(findBar)
        rootView.addSubview(reloadBanner)
        rootView.addSubview(editorView)
        rootView.addSubview(statusBar)

        window.contentView = rootView
        layoutSubviews()
    }

    private func layoutSubviews() {
        let w = rootView.bounds.width
        let h = rootView.bounds.height
        var y: CGFloat = 0

        titleVisualEffect.frame = NSRect(x: 0, y: 0, width: w, height: TabStripView.height)
        tabStrip.frame = NSRect(x: 0, y: 0, width: w, height: TabStripView.height)
        y += TabStripView.height

        if showFindBar {
            findBar.isHidden = false
            findBar.frame = NSRect(x: 0, y: y, width: w, height: FindBarView.height)
            y += FindBarView.height
        } else {
            findBar.isHidden = true
        }

        if activeTab.externalChangePending {
            reloadBanner.isHidden = false
            reloadBanner.frame = NSRect(x: 0, y: y, width: w, height: ReloadBannerView.height)
            y += ReloadBannerView.height
        } else {
            reloadBanner.isHidden = true
        }

        let edBottom = max(y + 24, h - StatusBarView.height)
        editorView.frame = NSRect(x: 0, y: y, width: w, height: edBottom - y)
        statusBar.frame = NSRect(x: 0, y: edBottom, width: w, height: StatusBarView.height)
    }

    private var activeTab: EditorTabModel {
        tabs[min(max(0, activeTabIndex), tabs.count - 1)]
    }

    /// Returns a privacy-safe snapshot of window state for diagnostics.
    func currentBugReportStateSummary() -> BugReportStateSummary {
        BugReportStateSummary(
            openTabCount: tabs.count,
            wordWrap: wordWrap,
            zoom: zoom,
            lastCrashReport: BugReportBuilder.loadLastCrashReport()
        )
    }

    private func loadInitialState(initialFiles: [URL], restoreSession: Bool) {
        if !initialFiles.isEmpty {
            tabs.removeAll()
            for url in initialFiles {
                openFileInTab(url: url)
            }
            if tabs.isEmpty {
                tabs = [EditorTabModel()]
            }
        } else if restoreSession && !smokeMode {
            let session = NotepadSession.load()
            wordWrap = session.wordWrap
            zoom = min(max(0.5, session.zoom), 3.0)
            editorView.wordWrap = wordWrap
            editorView.zoom = zoom

            var restored: [EditorTabModel] = []
            for st in session.tabs {
                if let p = st.path {
                    let url = URL(fileURLWithPath: p)
                    if FileManager.default.fileExists(atPath: url.path) {
                        if let tab = buildTabFromFile(url: url) {
                            let cursor = tab.buffer.snapToCharBoundary(st.cursorOffset)
                            tab.cursor = cursor
                            tab.anchor = cursor
                            tab.scrollLine = max(0, st.scrollLine)
                            restored.append(tab)
                        }
                    }
                } else if let draft = st.draftContent, !draft.isEmpty {
                    let tb = TextBuffer(string: draft)
                    let tab = EditorTabModel(url: nil, title: st.title, buffer: tb)
                    tab.cursor = min(st.cursorOffset, tb.totalBytes)
                    tab.anchor = tab.cursor
                    tab.scrollLine = max(0, st.scrollLine)
                    restored.append(tab)
                }
            }
            if !restored.isEmpty {
                tabs = restored
                activeTabIndex = min(max(0, session.activeTab), tabs.count - 1)
                DiagnosticLog.shared.record(
                    "Restored session (tabs: \(restored.count), wordWrap: \(wordWrap), zoom: \(Int((zoom * 100).rounded()))%)"
                )
            }
        }
        syncUI()
        window?.makeFirstResponder(editorView)
    }

    private func attachWatcher(to tab: EditorTabModel, url: URL) {
        tab.watcher?.stop()
        tab.watcher = FileWatcher(url: url) { [weak self, weak tab] in
            guard let self = self, let tab = tab else { return }
            tab.externalChangePending = true
            self.statusNote = "Modified externally"
            DiagnosticLog.shared.record("External file change detected; reload banner shown (openTabs: \(self.tabs.count))")
            self.syncUI()
        }
    }

    private func startBackgroundIndex(for tab: EditorTabModel) {
        guard !tab.buffer.fullyIndexed else { return }
        nextGeneration += 1
        let gen = nextGeneration
        tab.generation = gen
        let clone = tab.buffer.cloneForBackgroundScan()
        DispatchQueue.global(qos: .userInitiated).async { [weak self, weak tab] in
            let starts = clone.scanMappedLineStarts()
            DispatchQueue.main.async {
                guard let self = self, let tab = tab, tab.generation == gen else { return }
                tab.buffer.applyBackgroundLineStarts(starts)
                self.syncUI()
            }
        }
    }

    private func buildTabFromFile(url: URL) -> EditorTabModel? {
        let tb: TextBuffer
        do {
            tb = try TextBuffer.openMapped(url: url)
        } catch {
            let nsErr = error as NSError
            DiagnosticLog.shared.record("Failed to open file (\(nsErr.domain) code \(nsErr.code))")
            return nil
        }
        let tab = EditorTabModel(url: url, title: url.lastPathComponent, buffer: tb)
        attachWatcher(to: tab, url: url)
        startBackgroundIndex(for: tab)
        return tab
    }

    func openFileInTab(url: URL) {
        let stdURL = url.standardizedFileURL
        if let existing = tabs.firstIndex(where: { $0.url?.standardizedFileURL == stdURL }) {
            activeTabIndex = existing
            syncUI()
            return
        }

        if let tab = buildTabFromFile(url: stdURL) {
            if tabs.count == 1 && tabs[0].url == nil && !tabs[0].buffer.dirty && tabs[0].buffer.totalBytes == 0 {
                tabs[0] = tab
                activeTabIndex = 0
            } else {
                tabs.append(tab)
                activeTabIndex = tabs.count - 1
            }
            statusNote = "Opened \(stdURL.lastPathComponent)"
            DiagnosticLog.shared.record(
                "Opened file in tab (encoding: \(tab.buffer.encoding.label), lineEnding: \(tab.buffer.lineEnding.label), lines: \(tab.buffer.lineCount), openTabs: \(tabs.count))"
            )
        } else {
            statusNote = "Failed to open \(stdURL.lastPathComponent)"
        }
        syncUI()
        window?.makeFirstResponder(editorView)
    }

    func adoptTornOffTab(_ tab: EditorTabModel) {
        tab.watcher?.stop()
        tab.watcher = nil
        tabs = [tab]
        activeTabIndex = 0
        if let url = tab.url {
            attachWatcher(to: tab, url: url)
        }
        startBackgroundIndex(for: tab)
        syncUI()
        window?.makeFirstResponder(editorView)
    }

    func appendMergedTab(title: String, url: URL?, content: String) {
        let tb = TextBuffer(string: content)
        let tab = EditorTabModel(url: url, title: title, buffer: tb)
        tabs.append(tab)
        activeTabIndex = tabs.count - 1
        syncUI()
        window?.makeFirstResponder(editorView)
    }

    func syncUI() {
        let tab = activeTab
        if editorView.tab !== tab {
            editorView.tab = tab
        }
        editorView.wordWrap = wordWrap
        editorView.zoom = zoom
        editorView.needsDisplay = true

        tabStrip.tabs = tabs
        tabStrip.activeIndex = activeTabIndex

        let (line, colBytes) = tab.buffer.offsetToLineCol(tab.cursor)
        var left = "Ln \(line + 1), Col \(colBytes + 1)   |   \(tab.buffer.lineCount) lines"
        if !tab.buffer.fullyIndexed {
            left += " (indexing...)"
        }
        if !statusNote.isEmpty {
            left += "   |   \(statusNote)"
        }
        statusBar.leftText = left
        statusBar.zoomText = "\(Int((zoom * 100).rounded()))%"
        statusBar.wrapText = wordWrap ? "Wrap: On" : "Wrap: Off"
        statusBar.eolText = tab.buffer.lineEnding.label
        statusBar.encodingText = tab.buffer.encoding.label

        window?.title = "\(tab.title) — Mac Notepad"
        layoutSubviews()
    }

    // MARK: - Actions (Menu & Keyboard)

    @objc func newTab(_ sender: Any?) {
        tabs.append(EditorTabModel())
        activeTabIndex = tabs.count - 1
        statusNote = ""
        syncUI()
        window?.makeFirstResponder(editorView)
    }

    @objc func openDocument(_ sender: Any?) {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        if panel.runModal() == .OK {
            for url in panel.urls {
                openFileInTab(url: url)
            }
        }
    }

    @objc func saveDocument(_ sender: Any?) {
        _ = saveTabSync(activeTab)
    }

    @objc func saveDocumentAs(_ sender: Any?) {
        _ = saveTabAsSync(activeTab)
    }

    @discardableResult
    private func saveTabSync(_ tab: EditorTabModel) -> Bool {
        guard let url = tab.url else {
            return saveTabAsSync(tab)
        }
        do {
            tab.watcher?.suppressBriefly()
            try tab.buffer.save(to: url)
            tab.externalChangePending = false
            attachWatcher(to: tab, url: url)
            tab.watcher?.suppressBriefly(seconds: 0.3)
            statusNote = "Saved \(url.lastPathComponent)"
            DiagnosticLog.shared.record(
                "Saved tab (encoding: \(tab.buffer.encoding.label), lineEnding: \(tab.buffer.lineEnding.label), lines: \(tab.buffer.lineCount))"
            )
            syncUI()
            return true
        } catch {
            let nsErr = error as NSError
            DiagnosticLog.shared.record("Save failed (\(nsErr.domain) code \(nsErr.code))")
            statusNote = "Save failed: \(error.localizedDescription)"
            syncUI()
            return false
        }
    }

    @discardableResult
    private func saveTabAsSync(_ tab: EditorTabModel) -> Bool {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = tab.url?.lastPathComponent ?? "\(tab.title).txt"
        panel.allowedContentTypes = [.plainText, .data]
        panel.allowsOtherFileTypes = true
        guard panel.runModal() == .OK, let url = panel.url else {
            return false
        }
        do {
            tab.watcher?.stop()
            try tab.buffer.save(to: url)
            tab.url = url
            tab.title = url.lastPathComponent
            tab.externalChangePending = false
            attachWatcher(to: tab, url: url)
            tab.watcher?.suppressBriefly(seconds: 0.3)
            statusNote = "Saved \(url.lastPathComponent)"
            DiagnosticLog.shared.record(
                "Saved tab via Save As (encoding: \(tab.buffer.encoding.label), lineEnding: \(tab.buffer.lineEnding.label), lines: \(tab.buffer.lineCount))"
            )
            syncUI()
            return true
        } catch {
            let nsErr = error as NSError
            DiagnosticLog.shared.record("Save As failed (\(nsErr.domain) code \(nsErr.code))")
            statusNote = "Save failed: \(error.localizedDescription)"
            syncUI()
            return false
        }
    }

    private func confirmDiscardOrSave(for tab: EditorTabModel) -> Bool {
        if smokeMode || !tab.buffer.dirty {
            return true
        }
        window?.makeKeyAndOrderFront(nil)
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Do you want to save changes made to the document “\(tab.title)”?"
        alert.informativeText = "Your changes will be lost if you don’t save them."
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Don't Save")
        let cancelBtn = alert.addButton(withTitle: "Cancel")
        cancelBtn.keyEquivalent = "\u{1b}"

        switch alert.runModal() {
        case .alertFirstButtonReturn:
            return saveTabSync(tab)
        case .alertSecondButtonReturn:
            return true
        default:
            return false
        }
    }

    func confirmAllDirtyTabsForClose() -> Bool {
        if smokeMode { return true }
        for i in 0..<tabs.count {
            let tab = tabs[i]
            if tab.buffer.dirty {
                activeTabIndex = i
                syncUI()
                if !confirmDiscardOrSave(for: tab) {
                    return false
                }
            }
        }
        return true
    }

    @objc func closeCurrentTab(_ sender: Any?) {
        closeTab(at: activeTabIndex)
    }

    private func closeTab(at index: Int) {
        guard index >= 0 && index < tabs.count else { return }
        if !smokeMode && tabs[index].buffer.dirty {
            activeTabIndex = index
            syncUI()
            if !confirmDiscardOrSave(for: tabs[index]) {
                return
            }
        }
        if tabs.count > 1 {
            tabs[index].watcher?.stop()
            tabs.remove(at: index)
            if activeTabIndex >= tabs.count {
                activeTabIndex = tabs.count - 1
            }
        } else {
            tabs[0].watcher?.stop()
            tabs[0] = EditorTabModel()
            activeTabIndex = 0
        }
        statusNote = ""
        syncUI()
    }

    private var activeFieldEditor: NSTextView? {
        guard let first = window?.firstResponder as? NSTextView, first !== editorView else {
            return nil
        }
        return first
    }

    @objc func undoEdit(_ sender: Any?) {
        if let fieldEditor = activeFieldEditor {
            fieldEditor.undoManager?.undo()
            return
        }
        let tab = activeTab
        if let cur = tab.buffer.undo(currentCursor: tab.cursor) {
            tab.cursor = cur
            tab.anchor = cur
            editorView.invalidateLineCache()
            editorView.ensureCursorVisible()
            syncUI()
        }
    }

    @objc func redoEdit(_ sender: Any?) {
        if let fieldEditor = activeFieldEditor {
            fieldEditor.undoManager?.redo()
            return
        }
        let tab = activeTab
        if let cur = tab.buffer.redo(currentCursor: tab.cursor) {
            tab.cursor = cur
            tab.anchor = cur
            editorView.invalidateLineCache()
            editorView.ensureCursorVisible()
            syncUI()
        }
    }

    @objc func copySelection(_ sender: Any?) {
        if let fieldEditor = activeFieldEditor {
            fieldEditor.copy(sender)
            return
        }
        let tab = activeTab
        guard let sel = tab.selectionRange else { return }
        let text = tab.buffer.textInRange(sel)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    @objc func cutSelection(_ sender: Any?) {
        if let fieldEditor = activeFieldEditor {
            fieldEditor.cut(sender)
            return
        }
        let tab = activeTab
        guard let sel = tab.selectionRange else { return }
        let text = tab.buffer.textInRange(sel)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        let next = tab.buffer.delete(range: sel, cursorForUndo: tab.cursor)
        tab.cursor = next
        tab.anchor = next
        editorView.invalidateLineCache()
        editorView.ensureCursorVisible()
        syncUI()
    }

    @objc func pasteClipboard(_ sender: Any?) {
        if let fieldEditor = activeFieldEditor {
            fieldEditor.paste(sender)
            return
        }
        guard let str = NSPasteboard.general.string(forType: .string), !str.isEmpty else { return }
        let tab = activeTab
        if let sel = tab.selectionRange {
            let next = tab.buffer.replace(range: sel, with: str, cursorForUndo: tab.cursor)
            tab.cursor = next
            tab.anchor = next
        } else {
            let next = tab.buffer.insert(offset: tab.cursor, text: str, cursorForUndo: tab.cursor)
            tab.cursor = next
            tab.anchor = next
        }
        editorView.invalidateLineCache()
        editorView.ensureCursorVisible()
        syncUI()
    }

    @objc func selectAllText(_ sender: Any?) {
        if let fieldEditor = activeFieldEditor {
            fieldEditor.selectAll(sender)
            return
        }
        let tab = activeTab
        tab.anchor = 0
        tab.cursor = tab.buffer.totalBytes
        syncUI()
    }

    @objc func openFindBar(_ sender: Any?) {
        showFindBar = true
        layoutSubviews()
        findBar.focusQuery()
    }

    @objc func closeFindBar(_ sender: Any?) {
        showFindBar = false
        layoutSubviews()
        window?.makeFirstResponder(editorView)
    }

    @objc func zoomIn(_ sender: Any?) {
        zoom = min(3.0, ((zoom + 0.1) * 10.0).rounded() / 10.0)
        syncUI()
    }

    @objc func zoomOut(_ sender: Any?) {
        zoom = max(0.5, ((zoom - 0.1) * 10.0).rounded() / 10.0)
        syncUI()
    }

    @objc func zoomReset(_ sender: Any?) {
        zoom = 1.0
        syncUI()
    }

    @objc func toggleWordWrap(_ sender: Any?) {
        wordWrap.toggle()
        syncUI()
    }

    // MARK: - Delegates

    func editorDidUpdateState(_ editor: EditorView) {
        syncUI()
    }

    func editorDidZoom(_ editor: EditorView, deltaSteps: Double) {
        zoom = min(3.0, max(0.5, ((zoom + deltaSteps * 0.1) * 10.0).rounded() / 10.0))
        syncUI()
    }

    func tabStrip(_ strip: TabStripView, didSelectTabAt index: Int) {
        activeTabIndex = index
        syncUI()
        window?.makeFirstResponder(editorView)
    }

    func tabStrip(_ strip: TabStripView, didCloseTabAt index: Int) {
        closeTab(at: index)
    }

    func tabStripDidClickNewTab(_ strip: TabStripView) {
        newTab(nil)
    }

    func tabStrip(_ strip: TabStripView, didMoveTabFrom fromIndex: Int, to toIndex: Int) {
        guard fromIndex != toIndex, fromIndex >= 0, toIndex >= 0, fromIndex < tabs.count, toIndex < tabs.count else { return }
        let moved = tabs.remove(at: fromIndex)
        tabs.insert(moved, at: toIndex)
        activeTabIndex = toIndex
        syncUI()
    }

    func tabStrip(_ strip: TabStripView, didTearOffTabAt index: Int, screenPoint: NSPoint) {
        guard tabs.count > 1, index >= 0 && index < tabs.count else { return }
        let tab = tabs.remove(at: index)
        tab.watcher?.stop()
        if activeTabIndex >= tabs.count {
            activeTabIndex = tabs.count - 1
        }
        syncUI()

        let appDelegate = NSApp.delegate as? NotepadAppDelegate
        let newWC = NotepadWindowController(initialFiles: [], restoreSession: false, smokeMode: smokeMode)
        newWC.adoptTornOffTab(tab)
        if let w = newWC.window {
            w.setFrameOrigin(NSPoint(x: screenPoint.x - 100, y: screenPoint.y - w.frame.height + 20))
            w.makeKeyAndOrderFront(nil)
        }
        appDelegate?.registerWindow(newWC)
    }

    func findBarDidRequestNext(_ bar: FindBarView, query: String, regex: Bool) {
        guard !query.isEmpty else { return }
        let tab = activeTab
        let start = max(tab.cursor, tab.anchor)
        if let found = tab.buffer.findNext(query: query, fromOffset: start, regex: regex) {
            tab.anchor = found.lowerBound
            tab.cursor = found.upperBound
            editorView.ensureCursorVisible()
            statusNote = ""
        } else {
            statusNote = "No match for \"\(query)\""
        }
        syncUI()
    }

    func findBarDidRequestReplaceAll(_ bar: FindBarView, query: String, replacement: String, regex: Bool) {
        guard !query.isEmpty else { return }
        let count = activeTab.buffer.replaceAll(query: query, replacement: replacement, regex: regex)
        activeTab.cursor = min(activeTab.cursor, activeTab.buffer.totalBytes)
        activeTab.anchor = activeTab.cursor
        editorView.invalidateLineCache()
        statusNote = "Replaced \(count) occurrence(s)"
        syncUI()
    }

    func findBarDidRequestClose(_ bar: FindBarView) {
        closeFindBar(nil)
    }

    func reloadBannerDidClickReload(_ banner: ReloadBannerView) {
        let tab = activeTab
        guard let url = tab.url else { return }
        do {
            let tb = try TextBuffer.openMapped(url: url)
            tab.buffer = tb
            tab.cursor = tb.snapToCharBoundary(tab.cursor)
            tab.anchor = tab.cursor
            tab.externalChangePending = false
            attachWatcher(to: tab, url: url)
            startBackgroundIndex(for: tab)
            editorView.invalidateLineCache()
            statusNote = "Reloaded \(tab.title)"
            DiagnosticLog.shared.record("Reloaded tab from disk (encoding: \(tb.encoding.label), lines: \(tb.lineCount))")
            syncUI()
        } catch {
            let nsErr = error as NSError
            DiagnosticLog.shared.record("Reload failed (\(nsErr.domain) code \(nsErr.code))")
            statusNote = "Reload failed: \(error.localizedDescription)"
            syncUI()
        }
    }

    func reloadBannerDidClickIgnore(_ banner: ReloadBannerView) {
        activeTab.externalChangePending = false
        statusNote = ""
        DiagnosticLog.shared.record("Ignored external modification banner")
        syncUI()
    }

    func statusBarDidToggleEncoding(_ bar: StatusBarView) {
        activeTab.buffer.encoding = activeTab.buffer.encoding.next()
        activeTab.buffer.dirty = true
        syncUI()
    }

    func statusBarDidToggleLineEnding(_ bar: StatusBarView) {
        let target = activeTab.buffer.lineEnding.toggled()
        activeTab.buffer.convertLineEnding(to: target)
        activeTab.cursor = min(activeTab.cursor, activeTab.buffer.totalBytes)
        activeTab.anchor = activeTab.cursor
        editorView.invalidateLineCache()
        syncUI()
    }

    func statusBarDidToggleWrap(_ bar: StatusBarView) {
        toggleWordWrap(nil)
    }

    func statusBarDidResetZoom(_ bar: StatusBarView) {
        zoomReset(nil)
    }

    // MARK: - Window Lifecycle

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        confirmAllDirtyTabsForClose()
    }

    func windowWillClose(_ notification: Notification) {
        if !smokeMode {
            let savedTabs: [SavedTab] = tabs.map { tab in
                let draft: String? = (tab.url == nil && tab.buffer.totalBytes <= 1_048_576) ? tab.buffer.fullText() : nil
                return SavedTab(
                    path: tab.url?.path,
                    title: tab.title,
                    draftContent: draft,
                    cursorOffset: tab.cursor,
                    scrollLine: tab.scrollLine
                )
            }
            let session = NotepadSession(
                tabs: savedTabs,
                activeTab: activeTabIndex,
                wordWrap: wordWrap,
                zoom: zoom
            )
            try? session.save()
        }
        for tab in tabs {
            tab.watcher?.stop()
        }
        (NSApp.delegate as? NotepadAppDelegate)?.unregisterWindow(self)
    }
}
