import AppKit

protocol FindBarDelegate: AnyObject {
    func findBarDidRequestNext(_ bar: FindBarView, query: String, regex: Bool)
    func findBarDidRequestReplaceAll(_ bar: FindBarView, query: String, replacement: String, regex: Bool)
    func findBarDidRequestClose(_ bar: FindBarView)
}

final class FindBarView: NSView, NSTextFieldDelegate {
    static let height: CGFloat = 40.0

    weak var delegate: FindBarDelegate?

    let queryField = NSTextField()
    let replaceField = NSTextField()
    private let regexButton = NSButton(title: ".*", target: nil, action: nil)
    private let nextButton = NSButton(title: "Next", target: nil, action: nil)
    private let replaceAllButton = NSButton(title: "Replace All", target: nil, action: nil)
    private let closeButton = NSButton(title: "✕", target: nil, action: nil)

    var regexEnabled: Bool = false {
        didSet {
            regexButton.state = regexEnabled ? .on : .off
            needsDisplay = true
        }
    }

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setup()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) not supported")
    }

    private func setup() {
        queryField.placeholderString = "Find..."
        queryField.font = NSFont.systemFont(ofSize: 12.5)
        queryField.delegate = self

        replaceField.placeholderString = "Replace..."
        replaceField.font = NSFont.systemFont(ofSize: 12.5)
        replaceField.delegate = self

        regexButton.setButtonType(.pushOnPushOff)
        regexButton.bezelStyle = .rounded
        regexButton.target = self
        regexButton.action = #selector(toggleRegex)

        nextButton.bezelStyle = .rounded
        nextButton.keyEquivalent = "\r"
        nextButton.target = self
        nextButton.action = #selector(onNext)

        replaceAllButton.bezelStyle = .rounded
        replaceAllButton.target = self
        replaceAllButton.action = #selector(onReplaceAll)

        closeButton.bezelStyle = .inline
        closeButton.isBordered = false
        closeButton.target = self
        closeButton.action = #selector(onClose)

        for v in [queryField, replaceField, regexButton, nextButton, replaceAllButton, closeButton] {
            addSubview(v)
        }
    }

    override func layout() {
        super.layout()
        queryField.frame = NSRect(x: 12, y: 8, width: 218, height: 24)
        replaceField.frame = NSRect(x: 240, y: 8, width: 190, height: 24)
        regexButton.frame = NSRect(x: 438, y: 7, width: 42, height: 26)
        nextButton.frame = NSRect(x: 486, y: 7, width: 64, height: 26)
        replaceAllButton.frame = NSRect(x: 556, y: 7, width: 96, height: 26)
        closeButton.frame = NSRect(x: max(660, bounds.width - 34), y: 8, width: 24, height: 24)
    }

    override func draw(_ dirtyRect: NSRect) {
        let theme = NotepadTheme.current(for: effectiveAppearance)
        theme.bannerBg.setFill()
        dirtyRect.fill()
        theme.borderHairline.setFill()
        NSRect(x: 0, y: bounds.height - 1, width: bounds.width, height: 1).fill()
    }

    func focusQuery() {
        window?.makeFirstResponder(queryField)
    }

    @objc private func toggleRegex() {
        regexEnabled.toggle()
    }

    @objc private func onNext() {
        delegate?.findBarDidRequestNext(self, query: queryField.stringValue, regex: regexEnabled)
    }

    @objc private func onReplaceAll() {
        delegate?.findBarDidRequestReplaceAll(
            self,
            query: queryField.stringValue,
            replacement: replaceField.stringValue,
            regex: regexEnabled
        )
    }

    @objc private func onClose() {
        delegate?.findBarDidRequestClose(self)
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if commandSelector == #selector(NSResponder.insertNewline(_:)) {
            onNext()
            return true
        }
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            onClose()
            return true
        }
        return false
    }
}
