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
        let w = bounds.width
        let leftPad: CGFloat = 10
        let rightPad: CGFloat = 10
        let gap: CGFloat = 6

        let closeW: CGFloat = 24
        let replaceAllW: CGFloat = 92
        let nextW: CGFloat = 58
        let regexW: CGFloat = 38

        let closeX = max(leftPad, w - rightPad - closeW)
        let replaceAllX = closeX - gap - replaceAllW
        let nextX = replaceAllX - gap - nextW
        let regexX = nextX - gap - regexW

        let fieldsRight = regexX - gap
        let availableForFields = max(40, fieldsRight - leftPad - gap)
        let queryW = floor(availableForFields * 0.53)
        let replaceW = max(20, availableForFields - queryW)

        queryField.frame = NSRect(x: leftPad, y: 8, width: queryW, height: 24)
        replaceField.frame = NSRect(x: leftPad + queryW + gap, y: 8, width: replaceW, height: 24)
        regexButton.frame = NSRect(x: regexX, y: 7, width: regexW, height: 26)
        nextButton.frame = NSRect(x: nextX, y: 7, width: nextW, height: 26)
        replaceAllButton.frame = NSRect(x: replaceAllX, y: 7, width: replaceAllW, height: 26)
        closeButton.frame = NSRect(x: closeX, y: 8, width: closeW, height: 24)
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
