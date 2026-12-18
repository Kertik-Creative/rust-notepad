import AppKit

protocol TabStripDelegate: AnyObject {
    func tabStrip(_ strip: TabStripView, didSelectTabAt index: Int)
    func tabStrip(_ strip: TabStripView, didCloseTabAt index: Int)
    func tabStripDidClickNewTab(_ strip: TabStripView)
    func tabStrip(_ strip: TabStripView, didMoveTabFrom fromIndex: Int, to toIndex: Int)
    func tabStrip(_ strip: TabStripView, didTearOffTabAt index: Int, screenPoint: NSPoint)
}

final class TabStripView: NSView {
    static let height: CGFloat = 38.0
    static let tabWidth: CGFloat = 168.0
    static let tabGap: CGFloat = 4.0
    static let leftTrafficLightPad: CGFloat = 78.0

    weak var delegate: TabStripDelegate?
    var tabs: [EditorTabModel] = [] { didSet { needsDisplay = true } }
    var activeIndex: Int = 0 { didSet { needsDisplay = true } }

    private var hoverTabIndex: Int?
    private var hoverCloseIndex: Int?
    private var hoverPlus: Bool = false
    private var draggingIndex: Int?
    private var dragStartPoint: NSPoint = .zero
    private var trackingAreaRef: NSTrackingArea?

    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let ta = trackingAreaRef { removeTrackingArea(ta) }
        let ta = NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(ta)
        trackingAreaRef = ta
    }

    private func effectiveTabWidth() -> CGFloat {
        guard !tabs.isEmpty else { return Self.tabWidth }
        let rightReserve: CGFloat = 42.0 // '+' button (28) + padding (14)
        let gaps = CGFloat(max(0, tabs.count - 1)) * Self.tabGap
        let available = max(0, bounds.width - Self.leftTrafficLightPad - rightReserve - gaps)
        return min(Self.tabWidth, max(56.0, floor(available / CGFloat(tabs.count))))
    }

    private func tabRect(at index: Int) -> CGRect {
        let w = effectiveTabWidth()
        let x0 = Self.leftTrafficLightPad + CGFloat(index) * (w + Self.tabGap)
        return CGRect(x: x0, y: 6.0, width: w, height: Self.height - 6.0)
    }

    private func closeRect(for tabRect: CGRect) -> CGRect {
        CGRect(x: tabRect.maxX - 24.0, y: tabRect.minY + 6.0, width: 18.0, height: 18.0)
    }

    private func plusRect() -> CGRect? {
        let w = effectiveTabWidth()
        let x = Self.leftTrafficLightPad + CGFloat(tabs.count) * (w + Self.tabGap) + 2.0
        if x + 28.0 > bounds.width - 8.0 { return nil }
        return CGRect(x: x, y: 6.0, width: 28.0, height: Self.height - 8.0)
    }

    override func draw(_ dirtyRect: NSRect) {
        let theme = NotepadTheme.current(for: effectiveAppearance)

        for (i, tab) in tabs.enumerated() {
            let rect = tabRect(at: i)
            if rect.maxX > bounds.width - 8.0 { break }
            let isActive = (i == activeIndex)
            let isHover = (hoverTabIndex == i)

            if isActive {
                theme.tabActive.setFill()
                let path = NSBezierPath(roundedRect: CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: rect.height + 6.0), xRadius: 6.0, yRadius: 6.0)
                path.fill()
            } else if isHover {
                theme.tabHover.setFill()
                let path = NSBezierPath(roundedRect: rect, xRadius: 6.0, yRadius: 6.0)
                path.fill()
            }

            let titleStr = tab.buffer.dirty ? "• \(tab.title)" : tab.title
            let font = isActive ? NSFont.systemFont(ofSize: 12.5, weight: .semibold) : NSFont.systemFont(ofSize: 12.5, weight: .regular)
            let para = NSMutableParagraphStyle()
            para.lineBreakMode = .byTruncatingTail
            let attrs: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: theme.textPrimary,
                .paragraphStyle: para
            ]
            let titleRect = CGRect(x: rect.minX + 10.0, y: rect.minY + 7.0, width: rect.width - 36.0, height: 18.0)
            (titleStr as NSString).draw(in: titleRect, withAttributes: attrs)

            let cRect = closeRect(for: rect)
            if hoverCloseIndex == i {
                theme.controlHover.setFill()
                NSBezierPath(roundedRect: cRect, xRadius: 4.0, yRadius: 4.0).fill()
            }
            let closePara = NSMutableParagraphStyle()
            closePara.alignment = .center
            let closeAttrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 12.5, weight: .regular),
                .foregroundColor: theme.textSecondary,
                .paragraphStyle: closePara
            ]
            ("×" as NSString).draw(in: CGRect(x: cRect.minX, y: cRect.minY + 1.0, width: cRect.width, height: cRect.height), withAttributes: closeAttrs)
        }

        if let plus = plusRect() {
            if hoverPlus {
                theme.controlHover.setFill()
                NSBezierPath(roundedRect: plus, xRadius: 6.0, yRadius: 6.0).fill()
            }
            let pPara = NSMutableParagraphStyle()
            pPara.alignment = .center
            let pAttrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 15.0, weight: .regular),
                .foregroundColor: theme.textPrimary,
                .paragraphStyle: pPara
            ]
            ("+" as NSString).draw(in: CGRect(x: plus.minX, y: plus.minY + 4.0, width: plus.width, height: 22.0), withAttributes: pAttrs)
        }
    }

    override func mouseMoved(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        var newHoverTab: Int?
        var newHoverClose: Int?
        for i in 0..<tabs.count {
            let r = tabRect(at: i)
            if r.contains(pt) {
                newHoverTab = i
                if closeRect(for: r).contains(pt) {
                    newHoverClose = i
                }
                break
            }
        }
        let newPlus = plusRect()?.contains(pt) ?? false
        if newHoverTab != hoverTabIndex || newHoverClose != hoverCloseIndex || newPlus != hoverPlus {
            hoverTabIndex = newHoverTab
            hoverCloseIndex = newHoverClose
            hoverPlus = newPlus
            needsDisplay = true
        }
    }

    override func mouseExited(with event: NSEvent) {
        hoverTabIndex = nil
        hoverCloseIndex = nil
        hoverPlus = false
        needsDisplay = true
    }

    override func mouseDown(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        if let plus = plusRect(), plus.contains(pt) {
            delegate?.tabStripDidClickNewTab(self)
            return
        }
        for i in 0..<tabs.count {
            let r = tabRect(at: i)
            if r.contains(pt) {
                if pt.x >= r.maxX - 24.0 {
                    delegate?.tabStrip(self, didCloseTabAt: i)
                    return
                }
                delegate?.tabStrip(self, didSelectTabAt: i)
                draggingIndex = i
                dragStartPoint = pt
                return
            }
        }
        window?.performDrag(with: event)
    }

    override func mouseDragged(with event: NSEvent) {
        guard let dragIdx = draggingIndex else { return }
        let pt = convert(event.locationInWindow, from: nil)
        if abs(pt.y - dragStartPoint.y) > 42.0 && tabs.count > 1 {
            draggingIndex = nil
            let screenPt = NSEvent.mouseLocation
            delegate?.tabStrip(self, didTearOffTabAt: dragIdx, screenPoint: screenPt)
            return
        }
        let step = effectiveTabWidth() + Self.tabGap
        let targetIdx = max(0, min(tabs.count - 1, Int(floor((pt.x - Self.leftTrafficLightPad) / max(1.0, step)))))
        if targetIdx != dragIdx {
            draggingIndex = targetIdx
            delegate?.tabStrip(self, didMoveTabFrom: dragIdx, to: targetIdx)
        }
    }

    override func mouseUp(with event: NSEvent) {
        draggingIndex = nil
    }
}
