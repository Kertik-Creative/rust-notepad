import AppKit

protocol StatusBarDelegate: AnyObject {
    func statusBarDidToggleEncoding(_ bar: StatusBarView)
    func statusBarDidToggleLineEnding(_ bar: StatusBarView)
    func statusBarDidToggleWrap(_ bar: StatusBarView)
    func statusBarDidResetZoom(_ bar: StatusBarView)
}

final class StatusBarView: NSView {
    static let height: CGFloat = 28.0

    weak var delegate: StatusBarDelegate?
    var leftText: String = "Ln 1, Col 1   |   1 lines" { didSet { needsDisplay = true } }
    var zoomText: String = "100%" { didSet { needsDisplay = true } }
    var wrapText: String = "Wrap: Off" { didSet { needsDisplay = true } }
    var eolText: String = "LF" { didSet { needsDisplay = true } }
    var encodingText: String = "UTF-8" { didSet { needsDisplay = true } }

    override var isFlipped: Bool { true }

    private var encodingRect: NSRect { NSRect(x: bounds.width - 90, y: 2, width: 82, height: 24) }
    private var eolRect: NSRect { NSRect(x: bounds.width - 150, y: 2, width: 56, height: 24) }
    private var wrapRect: NSRect { NSRect(x: bounds.width - 234, y: 2, width: 80, height: 24) }
    private var zoomRect: NSRect { NSRect(x: bounds.width - 294, y: 2, width: 56, height: 24) }

    override func draw(_ dirtyRect: NSRect) {
        let theme = NotepadTheme.current(for: effectiveAppearance)
        theme.statusBg.setFill()
        bounds.fill()

        theme.borderHairline.setFill()
        NSRect(x: 0, y: 0, width: bounds.width, height: 1).fill()

        let para = NSMutableParagraphStyle()
        para.lineBreakMode = .byTruncatingTail
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 12.0),
            .foregroundColor: theme.textSecondary,
            .paragraphStyle: para
        ]

        let leftRect = NSRect(x: 12, y: 6, width: max(40, bounds.width - 310), height: 16)
        (leftText as NSString).draw(in: leftRect, withAttributes: attrs)

        let centerPara = NSMutableParagraphStyle()
        centerPara.alignment = .center
        let rightAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 12.0),
            .foregroundColor: theme.textSecondary,
            .paragraphStyle: centerPara
        ]
        for (rect, txt) in [(zoomRect, zoomText), (wrapRect, wrapText), (eolRect, eolText), (encodingRect, encodingText)] {
            (txt as NSString).draw(in: NSRect(x: rect.minX, y: 6, width: rect.width, height: 16), withAttributes: rightAttrs)
        }
    }

    override func mouseDown(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        if encodingRect.contains(pt) {
            delegate?.statusBarDidToggleEncoding(self)
        } else if eolRect.contains(pt) {
            delegate?.statusBarDidToggleLineEnding(self)
        } else if wrapRect.contains(pt) {
            delegate?.statusBarDidToggleWrap(self)
        } else if zoomRect.contains(pt) {
            delegate?.statusBarDidResetZoom(self)
        }
    }
}
