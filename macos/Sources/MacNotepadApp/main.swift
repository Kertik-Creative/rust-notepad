import AppKit
import MacNotepadCore

final class NotepadAppDelegate: NSObject, NSApplicationDelegate, @unchecked Sendable {
    private var windows: [NotepadWindowController] = []
    private var ipcServer: NotepadIpcServer?
    private var bugReporterWC: BugReporterWindowController?

    let initialFiles: [URL]
    let newWindowMode: Bool
    let smokeExitMs: Int?

    init(initialFiles: [URL], newWindowMode: Bool, smokeExitMs: Int?) {
        self.initialFiles = initialFiles
        self.newWindowMode = newWindowMode
        self.smokeExitMs = smokeExitMs
    }

    func registerWindow(_ wc: NotepadWindowController) {
        if !windows.contains(where: { $0 === wc }) {
            windows.append(wc)
        }
    }

    func unregisterWindow(_ wc: NotepadWindowController) {
        windows.removeAll(where: { $0 === wc })
        if windows.isEmpty {
            NSApp.terminate(nil)
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        buildMainMenu()

        let isSmoke = (smokeExitMs != nil)
        DiagnosticLog.shared.record(
            "App launched (initialFiles: \(initialFiles.count), newWindow: \(newWindowMode), smoke: \(isSmoke))"
        )
        if BugReportBuilder.loadLastCrashReport() != nil {
            DiagnosticLog.shared.record("Previous uncaught exception report detected")
        }

        let primary = NotepadWindowController(
            initialFiles: initialFiles,
            restoreSession: !newWindowMode && !isSmoke,
            smokeMode: isSmoke
        )
        registerWindow(primary)
        primary.showWindow(nil)
        primary.window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)

        if !newWindowMode && !isSmoke {
            let server = NotepadIpcServer { msg in
                DispatchQueue.main.async { [weak self] in
                    self?.handleIpc(msg)
                }
            }
            server.start()
            self.ipcServer = server
        }

        if let ms = smokeExitMs {
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(ms)) {
                for wc in self.windows {
                    wc.window?.close()
                }
                NSApp.terminate(nil)
            }
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if smokeExitMs != nil {
            return .terminateNow
        }
        for wc in windows {
            if !wc.confirmAllDirtyTabsForClose() {
                return .terminateCancel
            }
        }
        return .terminateNow
    }

    func applicationWillTerminate(_ notification: Notification) {
        DiagnosticLog.shared.record("App terminating")
        ipcServer?.stop()
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        guard let target = windows.first else { return }
        for url in urls {
            target.openFileInTab(url: url)
        }
        target.window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func handleIpc(_ msg: NotepadIpcMessage) {
        if windows.isEmpty {
            let wc = NotepadWindowController(initialFiles: [], restoreSession: false)
            registerWindow(wc)
            wc.showWindow(nil)
        }
        guard let target = windows.first else { return }
        switch msg {
        case .activate:
            DiagnosticLog.shared.record("IPC received: activate")
        case .openFile(let path):
            DiagnosticLog.shared.record("IPC received: openFile")
            target.openFileInTab(url: URL(fileURLWithPath: path))
        case .mergeTab(let title, let path, let content):
            DiagnosticLog.shared.record("IPC received: mergeTab")
            target.appendMergedTab(
                title: title,
                url: path.map { URL(fileURLWithPath: $0) },
                content: content
            )
        }
        target.window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    @objc func openNewWindow(_ sender: Any?) {
        let wc = NotepadWindowController(initialFiles: [], restoreSession: false, smokeMode: smokeExitMs != nil)
        registerWindow(wc)
        wc.showWindow(nil)
        wc.window?.makeKeyAndOrderFront(nil)
    }

    @objc func openBugReporter(_ sender: Any?) {
        let activeWC = (NSApp.keyWindow?.windowController as? NotepadWindowController) ?? windows.first
        let state = activeWC?.currentBugReportStateSummary()
            ?? BugReportStateSummary(lastCrashReport: BugReportBuilder.loadLastCrashReport())

        if let wc = bugReporterWC {
            wc.refreshDiagnostics(stateSummary: state)
        } else {
            bugReporterWC = BugReporterWindowController(stateSummary: state)
        }
        bugReporterWC?.showWindow(nil)
        bugReporterWC?.window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        DiagnosticLog.shared.record("Opened Bug Reporter (openTabs: \(state.openTabCount))")
    }

    private func buildMainMenu() {
        let mainMenu = NSMenu()

        // App menu
        let appItem = NSMenuItem()
        mainMenu.addItem(appItem)
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "About Mac Notepad", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Quit Mac Notepad", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu

        // File menu
        let fileItem = NSMenuItem(title: "File", action: nil, keyEquivalent: "")
        mainMenu.addItem(fileItem)
        let fileMenu = NSMenu(title: "File")
        fileMenu.addItem(withTitle: "New Tab", action: #selector(NotepadWindowController.newTab(_:)), keyEquivalent: "t")
        let newWinItem = fileMenu.addItem(withTitle: "New Window", action: #selector(openNewWindow(_:)), keyEquivalent: "n")
        newWinItem.keyEquivalentModifierMask = [.command, .shift]
        let newTabCmdN = fileMenu.addItem(withTitle: "New", action: #selector(NotepadWindowController.newTab(_:)), keyEquivalent: "n")
        newTabCmdN.keyEquivalentModifierMask = [.command]
        fileMenu.addItem(withTitle: "Open...", action: #selector(NotepadWindowController.openDocument(_:)), keyEquivalent: "o")
        fileMenu.addItem(withTitle: "Save", action: #selector(NotepadWindowController.saveDocument(_:)), keyEquivalent: "s")
        let saveAs = fileMenu.addItem(withTitle: "Save As...", action: #selector(NotepadWindowController.saveDocumentAs(_:)), keyEquivalent: "S")
        saveAs.keyEquivalentModifierMask = [.command, .shift]
        fileMenu.addItem(.separator())
        fileMenu.addItem(withTitle: "Close Tab", action: #selector(NotepadWindowController.closeCurrentTab(_:)), keyEquivalent: "w")
        fileItem.submenu = fileMenu

        // Edit menu
        let editItem = NSMenuItem(title: "Edit", action: nil, keyEquivalent: "")
        mainMenu.addItem(editItem)
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(withTitle: "Undo", action: #selector(NotepadWindowController.undoEdit(_:)), keyEquivalent: "z")
        let redo = editMenu.addItem(withTitle: "Redo", action: #selector(NotepadWindowController.redoEdit(_:)), keyEquivalent: "Z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        let redoCtrlY = editMenu.addItem(withTitle: "Redo (Ctrl+Y)", action: #selector(NotepadWindowController.redoEdit(_:)), keyEquivalent: "y")
        redoCtrlY.keyEquivalentModifierMask = [.control]
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "Cut", action: #selector(NotepadWindowController.cutSelection(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NotepadWindowController.copySelection(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NotepadWindowController.pasteClipboard(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Select All", action: #selector(NotepadWindowController.selectAllText(_:)), keyEquivalent: "a")
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "Find / Replace...", action: #selector(NotepadWindowController.openFindBar(_:)), keyEquivalent: "f")
        let replaceItem = editMenu.addItem(withTitle: "Replace...", action: #selector(NotepadWindowController.openFindBar(_:)), keyEquivalent: "f")
        replaceItem.keyEquivalentModifierMask = [.command, .option]
        editItem.submenu = editMenu

        // View menu
        let viewItem = NSMenuItem(title: "View", action: nil, keyEquivalent: "")
        mainMenu.addItem(viewItem)
        let viewMenu = NSMenu(title: "View")
        viewMenu.addItem(withTitle: "Toggle Word Wrap", action: #selector(NotepadWindowController.toggleWordWrap(_:)), keyEquivalent: "")
        viewMenu.addItem(.separator())
        viewMenu.addItem(withTitle: "Zoom In", action: #selector(NotepadWindowController.zoomIn(_:)), keyEquivalent: "+")
        viewMenu.addItem(withTitle: "Zoom Out", action: #selector(NotepadWindowController.zoomOut(_:)), keyEquivalent: "-")
        viewMenu.addItem(withTitle: "Actual Size", action: #selector(NotepadWindowController.zoomReset(_:)), keyEquivalent: "0")
        viewItem.submenu = viewMenu

        // Help menu
        let helpItem = NSMenuItem(title: "Help", action: nil, keyEquivalent: "")
        mainMenu.addItem(helpItem)
        let helpMenu = NSMenu(title: "Help")
        let reportBugItem = helpMenu.addItem(
            withTitle: "Report a Bug...",
            action: #selector(openBugReporter(_:)),
            keyEquivalent: "b"
        )
        reportBugItem.keyEquivalentModifierMask = [.command, .option]
        reportBugItem.target = self
        helpItem.submenu = helpMenu
        NSApp.helpMenu = helpMenu

        NSApp.mainMenu = mainMenu
    }
}

// MARK: - Entrypoint

let args = Array(CommandLine.arguments.dropFirst())
var newWindow = false
var smokeExitMs: Int? = nil
var fileArgs: [URL] = []

var idx = 0
while idx < args.count {
    let arg = args[idx]
    if arg == "--new-window" {
        newWindow = true
    } else if arg == "--smoke-exit-ms" {
        if idx + 1 < args.count, let ms = Int(args[idx + 1]) {
            smokeExitMs = ms
            idx += 1
        }
    } else if !arg.hasPrefix("-") {
        fileArgs.append(URL(fileURLWithPath: arg))
    }
    idx += 1
}

if !newWindow && smokeExitMs == nil {
    if fileArgs.isEmpty {
        if NotepadIpc.trySend(.activate) {
            exit(0)
        }
    } else {
        var forwarded = false
        for url in fileArgs {
            if NotepadIpc.trySend(.openFile(url.path)) {
                forwarded = true
            }
        }
        if forwarded {
            exit(0)
        }
    }
}

NSSetUncaughtExceptionHandler { exception in
    let formatter = ISO8601DateFormatter()
    let timestamp = formatter.string(from: Date())
    let reason = exception.reason ?? "No reason provided"
    let stack = exception.callStackSymbols.prefix(40).joined(separator: "\n")
    let report = """
    Timestamp: \(timestamp)
    Exception: \(exception.name.rawValue)
    Reason: \(reason)
    Stack Trace:
    \(stack)
    """
    BugReportBuilder.recordUncaughtCrashReport(report)
}

let app = NSApplication.shared
app.setActivationPolicy(.regular)
let delegate = NotepadAppDelegate(initialFiles: fileArgs, newWindowMode: newWindow, smokeExitMs: smokeExitMs)
app.delegate = delegate
app.run()
