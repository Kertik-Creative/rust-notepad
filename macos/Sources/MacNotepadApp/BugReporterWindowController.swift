import AppKit
import MacNotepadCore
import UniformTypeIdentifiers

/// Native AppKit Bug Reporter window allowing users to compose, preview, copy, save, and submit bug reports.
final class BugReporterWindowController: NSWindowController, NSWindowDelegate {
    private let categoryPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let summaryField = NSTextField()
    private let descriptionScrollView: NSScrollView
    private let descriptionTextView: NSTextView
    private let includeDiagnosticsCheckbox: NSButton
    private let includeLogsCheckbox: NSButton
    private let previewScrollView: NSScrollView
    private let previewTextView: NSTextView
    private let statusLabel = NSTextField(labelWithString: "")

    private var stateSummary: BugReportStateSummary
    private var statusResetGeneration: UInt64 = 0

    init(stateSummary: BugReportStateSummary = BugReportStateSummary()) {
        self.stateSummary = stateSummary

        let (descScroll, descText) = Self.makeScrolledTextView(
            editable: true,
            font: .systemFont(ofSize: 13)
        )
        self.descriptionScrollView = descScroll
        self.descriptionTextView = descText

        let (prevScroll, prevText) = Self.makeScrolledTextView(
            editable: false,
            font: .monospacedSystemFont(ofSize: 11, weight: .regular)
        )
        self.previewScrollView = prevScroll
        self.previewTextView = prevText

        self.includeDiagnosticsCheckbox = NSButton(
            checkboxWithTitle: "Include system & app diagnostics",
            target: nil,
            action: nil
        )
        self.includeLogsCheckbox = NSButton(
            checkboxWithTitle: "Include recent logs",
            target: nil,
            action: nil
        )

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 560, height: 540),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "Report a Bug — Mac Notepad"
        window.minSize = NSSize(width: 480, height: 440)
        window.isReleasedWhenClosed = false
        window.center()

        super.init(window: window)
        window.delegate = self

        setupUI()
        updateDiagnosticsPreview()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) not supported")
    }

    /// Updates captured app/system diagnostics and refreshes the preview text.
    func refreshDiagnostics(stateSummary: BugReportStateSummary) {
        self.stateSummary = stateSummary
        updateDiagnosticsPreview()
    }

    private static func makeScrolledTextView(editable: Bool, font: NSFont) -> (NSScrollView, NSTextView) {
        let scrollView = NSScrollView()
        scrollView.borderType = .bezelBorder
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.translatesAutoresizingMaskIntoConstraints = false

        let textView = NSTextView(frame: NSRect(x: 0, y: 0, width: 400, height: 120))
        textView.isEditable = editable
        textView.isSelectable = true
        textView.isRichText = false
        textView.importsGraphics = false
        textView.allowsUndo = editable
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.font = font
        textView.textColor = .textColor
        textView.backgroundColor = editable ? .textBackgroundColor : .controlBackgroundColor
        textView.textContainerInset = NSSize(width: 6, height: 6)
        textView.minSize = NSSize(width: 0, height: 0)
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainer?.containerSize = NSSize(width: 400, height: CGFloat.greatestFiniteMagnitude)
        textView.textContainer?.widthTracksTextView = true

        scrollView.documentView = textView
        return (scrollView, textView)
    }

    private func setupUI() {
        guard let contentView = window?.contentView else { return }

        let categoryLabel = NSTextField(labelWithString: "Category:")
        categoryLabel.font = .systemFont(ofSize: 13, weight: .medium)
        categoryLabel.alignment = .right
        categoryLabel.translatesAutoresizingMaskIntoConstraints = false

        categoryPopup.removeAllItems()
        categoryPopup.addItems(withTitles: BugReportCategory.allCases.map(\.rawValue))
        categoryPopup.translatesAutoresizingMaskIntoConstraints = false

        let summaryLabel = NSTextField(labelWithString: "Summary:")
        summaryLabel.font = .systemFont(ofSize: 13, weight: .medium)
        summaryLabel.alignment = .right
        summaryLabel.translatesAutoresizingMaskIntoConstraints = false

        summaryField.placeholderString = "Short summary of the issue"
        summaryField.font = .systemFont(ofSize: 13)
        summaryField.translatesAutoresizingMaskIntoConstraints = false

        let descriptionLabel = NSTextField(labelWithString: "Description / Steps to Reproduce:")
        descriptionLabel.font = .systemFont(ofSize: 13, weight: .medium)
        descriptionLabel.translatesAutoresizingMaskIntoConstraints = false

        includeDiagnosticsCheckbox.state = .on
        includeDiagnosticsCheckbox.target = self
        includeDiagnosticsCheckbox.action = #selector(optionsChanged(_:))
        includeDiagnosticsCheckbox.translatesAutoresizingMaskIntoConstraints = false

        includeLogsCheckbox.state = .on
        includeLogsCheckbox.target = self
        includeLogsCheckbox.action = #selector(optionsChanged(_:))
        includeLogsCheckbox.translatesAutoresizingMaskIntoConstraints = false

        let previewLabel = NSTextField(labelWithString: "Diagnostics Preview:")
        previewLabel.font = .systemFont(ofSize: 12, weight: .medium)
        previewLabel.textColor = .secondaryLabelColor
        previewLabel.translatesAutoresizingMaskIntoConstraints = false

        statusLabel.font = .systemFont(ofSize: 12)
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.lineBreakMode = .byTruncatingTail
        statusLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        statusLabel.translatesAutoresizingMaskIntoConstraints = false

        let copyButton = NSButton(title: "Copy Report", target: self, action: #selector(copyReport(_:)))
        copyButton.bezelStyle = .rounded
        copyButton.translatesAutoresizingMaskIntoConstraints = false

        let saveButton = NSButton(title: "Save Report...", target: self, action: #selector(saveReport(_:)))
        saveButton.bezelStyle = .rounded
        saveButton.translatesAutoresizingMaskIntoConstraints = false

        let githubButton = NSButton(title: "Open GitHub Issue", target: self, action: #selector(openGitHubIssue(_:)))
        githubButton.bezelStyle = .rounded
        githubButton.translatesAutoresizingMaskIntoConstraints = false

        for subview in [
            categoryLabel, categoryPopup,
            summaryLabel, summaryField,
            descriptionLabel, descriptionScrollView,
            includeDiagnosticsCheckbox, includeLogsCheckbox,
            previewLabel, previewScrollView,
            statusLabel, copyButton, saveButton, githubButton
        ] {
            contentView.addSubview(subview)
        }

        NSLayoutConstraint.activate([
            categoryLabel.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 18),
            categoryLabel.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 16),
            categoryLabel.widthAnchor.constraint(equalToConstant: 72),

            categoryPopup.centerYAnchor.constraint(equalTo: categoryLabel.centerYAnchor),
            categoryPopup.leadingAnchor.constraint(equalTo: categoryLabel.trailingAnchor, constant: 8),
            categoryPopup.widthAnchor.constraint(equalToConstant: 190),

            summaryLabel.topAnchor.constraint(equalTo: categoryLabel.bottomAnchor, constant: 12),
            summaryLabel.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 16),
            summaryLabel.widthAnchor.constraint(equalToConstant: 72),

            summaryField.centerYAnchor.constraint(equalTo: summaryLabel.centerYAnchor),
            summaryField.leadingAnchor.constraint(equalTo: summaryLabel.trailingAnchor, constant: 8),
            summaryField.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -16),

            descriptionLabel.topAnchor.constraint(equalTo: summaryField.bottomAnchor, constant: 14),
            descriptionLabel.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 16),
            descriptionLabel.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -16),

            descriptionScrollView.topAnchor.constraint(equalTo: descriptionLabel.bottomAnchor, constant: 6),
            descriptionScrollView.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 16),
            descriptionScrollView.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -16),
            descriptionScrollView.heightAnchor.constraint(greaterThanOrEqualToConstant: 110),

            includeDiagnosticsCheckbox.topAnchor.constraint(equalTo: descriptionScrollView.bottomAnchor, constant: 10),
            includeDiagnosticsCheckbox.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 16),

            includeLogsCheckbox.centerYAnchor.constraint(equalTo: includeDiagnosticsCheckbox.centerYAnchor),
            includeLogsCheckbox.leadingAnchor.constraint(equalTo: includeDiagnosticsCheckbox.trailingAnchor, constant: 18),
            includeLogsCheckbox.trailingAnchor.constraint(lessThanOrEqualTo: contentView.trailingAnchor, constant: -16),

            previewLabel.topAnchor.constraint(equalTo: includeDiagnosticsCheckbox.bottomAnchor, constant: 12),
            previewLabel.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 16),
            previewLabel.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -16),

            previewScrollView.topAnchor.constraint(equalTo: previewLabel.bottomAnchor, constant: 6),
            previewScrollView.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 16),
            previewScrollView.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -16),
            previewScrollView.heightAnchor.constraint(equalTo: descriptionScrollView.heightAnchor, multiplier: 0.95),
            previewScrollView.heightAnchor.constraint(greaterThanOrEqualToConstant: 110),

            githubButton.topAnchor.constraint(equalTo: previewScrollView.bottomAnchor, constant: 14),
            githubButton.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -16),
            githubButton.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -16),

            saveButton.centerYAnchor.constraint(equalTo: githubButton.centerYAnchor),
            saveButton.trailingAnchor.constraint(equalTo: githubButton.leadingAnchor, constant: -8),

            copyButton.centerYAnchor.constraint(equalTo: githubButton.centerYAnchor),
            copyButton.trailingAnchor.constraint(equalTo: saveButton.leadingAnchor, constant: -8),

            statusLabel.centerYAnchor.constraint(equalTo: githubButton.centerYAnchor),
            statusLabel.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 16),
            statusLabel.trailingAnchor.constraint(lessThanOrEqualTo: copyButton.leadingAnchor, constant: -8)
        ])
    }

    private var selectedCategory: BugReportCategory {
        guard let title = categoryPopup.selectedItem?.title,
              let cat = BugReportCategory(rawValue: title) else {
            return .bug
        }
        return cat
    }

    private func buildCurrentMarkdown() -> String {
        BugReportBuilder.formatMarkdownReport(
            title: summaryField.stringValue,
            category: selectedCategory,
            description: descriptionTextView.string,
            includeDiagnostics: includeDiagnosticsCheckbox.state == .on,
            includeLogs: includeLogsCheckbox.state == .on,
            stateSummary: stateSummary,
            logs: DiagnosticLog.shared.recentLogs()
        )
    }

    private func updateDiagnosticsPreview() {
        let includeDiag = includeDiagnosticsCheckbox.state == .on
        let includeLogs = includeLogsCheckbox.state == .on
        let preview = BugReportBuilder.formatDiagnosticsSection(
            includeDiagnostics: includeDiag,
            includeLogs: includeLogs,
            stateSummary: stateSummary,
            logs: DiagnosticLog.shared.recentLogs()
        )
        previewTextView.string = preview.isEmpty
            ? "Diagnostics and recent logs are excluded from this report."
            : preview
    }

    private func showConfirmation(_ message: String) {
        statusResetGeneration += 1
        let gen = statusResetGeneration
        statusLabel.stringValue = message
        DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(4)) { [weak self] in
            guard let self = self, self.statusResetGeneration == gen else { return }
            self.statusLabel.stringValue = ""
        }
    }

    // MARK: - Actions

    @objc private func optionsChanged(_ sender: Any?) {
        updateDiagnosticsPreview()
    }

    @objc private func copyReport(_ sender: Any?) {
        let markdown = buildCurrentMarkdown()
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(markdown, forType: .string)
        showConfirmation("Copied report to clipboard")
    }

    @objc private func saveReport(_ sender: Any?) {
        guard let window = window else { return }
        let markdown = buildCurrentMarkdown()

        let panel = NSSavePanel()
        panel.nameFieldStringValue = "MacNotepad-BugReport.md"
        panel.allowedContentTypes = [.plainText, .data]
        panel.allowsOtherFileTypes = true
        panel.beginSheetModal(for: window) { [weak self] response in
            guard let self = self, response == .OK, let url = panel.url else { return }
            do {
                try Data(markdown.utf8).write(to: url, options: .atomic)
                DiagnosticLog.shared.record("Saved bug report via Save panel")
                self.showConfirmation("Saved \(url.lastPathComponent)")
            } catch {
                let nsErr = error as NSError
                DiagnosticLog.shared.record("Failed to save bug report (\(nsErr.domain) code \(nsErr.code))")
                self.showConfirmation("Save failed: \(error.localizedDescription)")
            }
        }
    }

    @objc private func openGitHubIssue(_ sender: Any?) {
        let markdown = buildCurrentMarkdown()
        let rawSummary = summaryField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let issueTitle = "[\(selectedCategory.rawValue)] \(rawSummary.isEmpty ? "Bug Report" : rawSummary)"

        let maxBodyLength = 4000
        let copiedToClipboard: Bool
        if markdown.count > maxBodyLength {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(markdown, forType: .string)
            copiedToClipboard = true
        } else {
            copiedToClipboard = false
        }

        guard let url = BugReportBuilder.githubIssueURL(
            title: issueTitle,
            body: markdown,
            maxBodyLength: maxBodyLength
        ) else {
            showConfirmation("Unable to build GitHub URL")
            return
        }

        if NSWorkspace.shared.open(url) {
            DiagnosticLog.shared.record("Opened GitHub issue form (truncated: \(copiedToClipboard))")
            showConfirmation(copiedToClipboard ? "Full report copied; opened GitHub" : "Opened GitHub Issue")
        } else {
            showConfirmation("Could not open browser")
        }
    }

    // MARK: - Edit Menu Forwarding

    @objc func undoEdit(_ sender: Any?) {
        (window?.firstResponder as? NSTextView)?.undoManager?.undo()
    }

    @objc func redoEdit(_ sender: Any?) {
        (window?.firstResponder as? NSTextView)?.undoManager?.redo()
    }

    @objc func cutSelection(_ sender: Any?) {
        (window?.firstResponder as? NSText)?.cut(sender)
    }

    @objc func copySelection(_ sender: Any?) {
        (window?.firstResponder as? NSText)?.copy(sender)
    }

    @objc func pasteClipboard(_ sender: Any?) {
        (window?.firstResponder as? NSText)?.paste(sender)
    }

    @objc func selectAllText(_ sender: Any?) {
        (window?.firstResponder as? NSText)?.selectAll(sender)
    }
}
