import AppKit

protocol ReloadBannerDelegate: AnyObject {
    func reloadBannerDidClickReload(_ banner: ReloadBannerView)
    func reloadBannerDidClickIgnore(_ banner: ReloadBannerView)
}

final class ReloadBannerView: NSView {
    static let height: CGFloat = 34.0

    weak var delegate: ReloadBannerDelegate?

    private let label = NSTextField(labelWithString: "This file was modified externally.")
    private let reloadButton = NSButton(title: "Reload", target: nil, action: nil)
    private let ignoreButton = NSButton(title: "Ignore", target: nil, action: nil)

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        label.font = NSFont.systemFont(ofSize: 12.5)
        reloadButton.bezelStyle = .rounded
        reloadButton.target = self
        reloadButton.action = #selector(onReload)
        ignoreButton.bezelStyle = .rounded
        ignoreButton.target = self
        ignoreButton.action = #selector(onIgnore)
        addSubview(label)
        addSubview(reloadButton)
        addSubview(ignoreButton)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) not supported")
    }

    override func layout() {
        super.layout()
        label.frame = NSRect(x: 14, y: 8, width: 290, height: 18)
        reloadButton.frame = NSRect(x: 314, y: 4, width: 76, height: 26)
        ignoreButton.frame = NSRect(x: 396, y: 4, width: 76, height: 26)
    }

    override func draw(_ dirtyRect: NSRect) {
        let theme = NotepadTheme.current(for: effectiveAppearance)
        theme.bannerBg.setFill()
        dirtyRect.fill()
        label.textColor = theme.textPrimary
        theme.borderHairline.setFill()
        NSRect(x: 0, y: bounds.height - 1, width: bounds.width, height: 1).fill()
    }

    @objc private func onReload() {
        delegate?.reloadBannerDidClickReload(self)
    }

    @objc private func onIgnore() {
        delegate?.reloadBannerDidClickIgnore(self)
    }
}
