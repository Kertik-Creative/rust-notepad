import AppKit
import CoreText
import MacNotepadCore

protocol EditorViewDelegate: AnyObject {
    func editorDidUpdateState(_ editor: EditorView)
    func editorDidZoom(_ editor: EditorView, deltaSteps: Double)
}

final class EditorTabModel {
    let id: UUID = UUID()
    var url: URL?
    var title: String
    var buffer: TextBuffer
    var cursor: Int = 0
    var anchor: Int = 0
    var scrollLine: Int = 0
    var scrollX: CGFloat = 0
    var externalChangePending: Bool = false
    var watcher: FileWatcher?
    var generation: UInt64 = 0

    init(url: URL? = nil, title: String = "Untitled", buffer: TextBuffer = TextBuffer()) {
        self.url = url
        self.title = title
        self.buffer = buffer
    }

    var selectionRange: Range<Int>? {
        if cursor == anchor { return nil }
        return min(cursor, anchor)..<max(cursor, anchor)
    }
}

private final class CachedCTLine {
    let ctLine: CTLine
    let lineTextUTF8Len: Int
    let wrappedLines: [CTLine]
    let wrappedLineOffsets: [Int] // UTF-16 start offsets

    init(ctLine: CTLine, lineTextUTF8Len: Int, wrappedLines: [CTLine], wrappedLineOffsets: [Int]) {
        self.ctLine = ctLine
        self.lineTextUTF8Len = lineTextUTF8Len
        self.wrappedLines = wrappedLines
        self.wrappedLineOffsets = wrappedLineOffsets
    }
}

final class EditorView: NSView, NSTextInputClient {
    static let gutterWidth: CGFloat = 54.0
    static let textLeftPadding: CGFloat = 10.0

    weak var delegate: EditorViewDelegate?
    var tab: EditorTabModel {
        didSet {
            lineCache.removeAllObjects()
            needsDisplay = true
        }
    }
    var wordWrap: Bool = false {
        didSet {
            if wordWrap { tab.scrollX = 0 }
            lineCache.removeAllObjects()
            needsDisplay = true
        }
    }
    var zoom: Double = 1.0 {
        didSet {
            lineCache.removeAllObjects()
            needsDisplay = true
        }
    }

    private let lineCache = NSCache<NSString, CachedCTLine>()
    private var caretVisible = true
    private var caretTimer: Timer?
    private var markedTextStorage: NSMutableAttributedString = NSMutableAttributedString()
    private var markedRangeStorage: NSRange = NSRange(location: NSNotFound, length: 0)
    private var markedSelectionRange: NSRange = NSRange(location: 0, length: 0)
    private var isDraggingSelection = false

    init(tab: EditorTabModel) {
        self.tab = tab
        super.init(frame: .zero)
        lineCache.countLimit = 512
        wantsLayer = true
        startCaretTimer()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) not supported")
    }

    deinit {
        caretTimer?.invalidate()
    }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    override func setFrameSize(_ newSize: NSSize) {
        let oldWidth = frame.size.width
        super.setFrameSize(newSize)
        if newSize.width != oldWidth {
            lineCache.removeAllObjects()
            needsDisplay = true
        }
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .iBeam)
    }

    private func startCaretTimer() {
        caretTimer?.invalidate()
        caretTimer = Timer.scheduledTimer(withTimeInterval: 0.53, repeats: true) { [weak self] _ in
            guard let self = self, self.window?.firstResponder === self else { return }
            self.caretVisible.toggle()
            self.needsDisplay = true
        }
    }

    private func resetCaretBlink() {
        caretVisible = true
        needsDisplay = true
    }

    var lineHeight: CGFloat {
        max(12.0, CGFloat(20.0 * zoom))
    }

    var editorFont: NSFont {
        let size = max(8.0, min(48.0, CGFloat(13.5 * zoom)))
        return NSFont.monospacedSystemFont(ofSize: size, weight: .regular)
    }

    var gutterFont: NSFont {
        NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .regular)
    }

    var visibleLineCapacity: Int {
        max(1, Int(floor((bounds.height - 8.0) / lineHeight)))
    }

    func invalidateLineCache() {
        lineCache.removeAllObjects()
        needsDisplay = true
    }

    func ensureCursorVisible() {
        let (curLine, _) = tab.buffer.offsetToLineCol(tab.cursor)
        let cap = max(1, visibleLineCapacity)
        if curLine < tab.scrollLine {
            tab.scrollLine = curLine
        } else if curLine >= tab.scrollLine + cap {
            tab.scrollLine = max(0, curLine - cap + 1)
        }
        needsDisplay = true
    }

    // MARK: - CoreText Line Building & Caching

    private func getCachedLine(lineIndex: Int, theme: NotepadTheme) -> CachedCTLine {
        let text = tab.buffer.lineText(lineIndex: lineIndex)
        let maxW = wordWrap ? max(64.0, bounds.width - Self.gutterWidth - Self.textLeftPadding - 14.0) : 100_000.0
        let zoomKey = Int((zoom * 100.0).rounded())
        let key = "\(lineIndex)|\(zoomKey)|\(wordWrap ? 1 : 0)|\(Int(maxW.rounded()))|\(theme.isDark ? 1 : 0)|\(text.hashValue)" as NSString
        if let cached = lineCache.object(forKey: key) {
            return cached
        }

        let attrs: [NSAttributedString.Key: Any] = [
            .font: editorFont,
            .foregroundColor: theme.textPrimary
        ]
        let attrStr = NSAttributedString(string: text, attributes: attrs)
        let (singleLine, wrappedLines, offsets) = buildWrappedCTLines(attrStr: attrStr, maxW: maxW)

        let entry = CachedCTLine(
            ctLine: singleLine,
            lineTextUTF8Len: text.utf8.count,
            wrappedLines: wrappedLines,
            wrappedLineOffsets: offsets
        )
        lineCache.setObject(entry, forKey: key)
        return entry
    }

    private func buildWrappedCTLines(attrStr: NSAttributedString, maxW: CGFloat) -> (CTLine, [CTLine], [Int]) {
        let singleLine = CTLineCreateWithAttributedString(attrStr)
        var wrappedLines: [CTLine] = [singleLine]
        var offsets: [Int] = [0]

        let utf16Len = attrStr.length
        if wordWrap && utf16Len > 0 {
            let typesetter = CTTypesetterCreateWithAttributedString(attrStr)
            var start = 0
            var lines: [CTLine] = []
            var offs: [Int] = []
            while start < utf16Len {
                let count = CTTypesetterSuggestLineBreak(typesetter, start, Double(maxW))
                let safeCount = max(1, count)
                let ct = CTTypesetterCreateLine(typesetter, CFRange(location: start, length: safeCount))
                lines.append(ct)
                offs.append(start)
                start += safeCount
            }
            if !lines.isEmpty {
                wrappedLines = lines
                offsets = offs
            }
        }
        return (singleLine, wrappedLines, offsets)
    }

    // MARK: - Drawing

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let theme = NotepadTheme.current(for: effectiveAppearance)

        // Editor & Gutter backgrounds
        theme.editorBg.setFill()
        ctx.fill(bounds)

        let gutterRect = CGRect(x: 0, y: 0, width: Self.gutterWidth, height: bounds.height)
        theme.gutterBg.setFill()
        ctx.fill(gutterRect)

        theme.borderHairline.setFill()
        ctx.fill(CGRect(x: Self.gutterWidth, y: 0, width: 1.0, height: bounds.height))

        let lh = lineHeight
        let textX = Self.gutterWidth + Self.textLeftPadding - (wordWrap ? 0 : tab.scrollX)
        let topInset: CGFloat = 4.0
        let totalLines = tab.buffer.lineCount
        let maxVisible = visibleLineCapacity + 2
        let firstLine = min(max(0, tab.scrollLine), max(0, totalLines - 1))
        let lastLine = min(totalLines, firstLine + maxVisible)

        let font = editorFont
        let ascent = CTFontGetAscent(font as CTFont)
        let descent = CTFontGetDescent(font as CTFont)
        let baselineOffset = (lh - (ascent + descent)) * 0.5 + ascent

        let selRange = tab.selectionRange
        let (curLine, curColBytes) = tab.buffer.offsetToLineCol(tab.cursor)

        let gutterPara = NSMutableParagraphStyle()
        gutterPara.alignment = .right
        let gutterAttrs: [NSAttributedString.Key: Any] = [
            .font: gutterFont,
            .foregroundColor: theme.textSecondary,
            .paragraphStyle: gutterPara
        ]

        var visualRow = 0

        for li in firstLine..<lastLine {
            let lineRange = tab.buffer.lineRange(lineIndex: li)
            let lineStartByte = lineRange.lowerBound
            let lineText = tab.buffer.lineText(lineIndex: li)
            let lineTextBytes = lineText.utf8.count
            let showInlineMarked = (li == curLine && hasMarkedText())

            let subLines: [CTLine]
            let subOffsets: [Int]
            let displayUtf16Length: Int
            let markedInsertU16: Int

            if showInlineMarked {
                let baseAttr = NSMutableAttributedString(
                    string: lineText,
                    attributes: [.font: font, .foregroundColor: theme.textPrimary]
                )
                let insertIdx = min(max(0, utf8ByteToUtf16Offset(min(curColBytes, lineTextBytes), in: lineText)), baseAttr.length)
                let markedAttr = NSAttributedString(
                    string: markedTextStorage.string,
                    attributes: [
                        .font: font,
                        .foregroundColor: theme.textPrimary,
                        .underlineStyle: NSUnderlineStyle.single.rawValue,
                        .underlineColor: theme.textPrimary
                    ]
                )
                baseAttr.insert(markedAttr, at: insertIdx)
                let maxW = wordWrap ? max(64.0, bounds.width - Self.gutterWidth - Self.textLeftPadding - 14.0) : 100_000.0
                let (singleLine, wrappedLines, offsets) = buildWrappedCTLines(attrStr: baseAttr, maxW: maxW)
                subLines = wordWrap ? wrappedLines : [singleLine]
                subOffsets = wordWrap ? offsets : [0]
                displayUtf16Length = baseAttr.length
                markedInsertU16 = insertIdx
            } else {
                let cached = getCachedLine(lineIndex: li, theme: theme)
                subLines = wordWrap ? cached.wrappedLines : [cached.ctLine]
                subOffsets = wordWrap ? cached.wrappedLineOffsets : [0]
                displayUtf16Length = (lineText as NSString).length
                markedInsertU16 = 0
            }

            // Draw line number on first visual row of logical line
            let lineNumY = topInset + CGFloat(visualRow) * lh
            if lineNumY > bounds.height { break }

            let numRect = CGRect(x: 4.0, y: lineNumY + (lh - 15.0) * 0.5, width: Self.gutterWidth - 12.0, height: 18.0)
            ("\(li + 1)" as NSString).draw(in: numRect, withAttributes: gutterAttrs)

            ctx.saveGState()
            ctx.clip(to: CGRect(x: Self.gutterWidth + 1.0, y: 0, width: max(0, bounds.width - Self.gutterWidth - 1.0), height: bounds.height))

            for (subIdx, ctLine) in subLines.enumerated() {
                let y = topInset + CGFloat(visualRow) * lh
                if y > bounds.height { break }

                let utf16SubStart = subOffsets[subIdx]
                let utf16SubEnd = (subIdx + 1 < subOffsets.count) ? subOffsets[subIdx + 1] : displayUtf16Length

                // Draw selection highlight
                if let sel = selRange, !showInlineMarked {
                    let lineContentEndByte = lineStartByte + lineTextBytes
                    if sel.lowerBound <= lineContentEndByte && sel.upperBound >= lineStartByte {
                        let selStartInLineByte = max(0, sel.lowerBound - lineStartByte)
                        let selEndInLineByte = min(lineTextBytes, sel.upperBound - lineStartByte)
                        let selStartU16 = utf8ByteToUtf16Offset(selStartInLineByte, in: lineText)
                        let selEndU16 = utf8ByteToUtf16Offset(selEndInLineByte, in: lineText)

                        let segStart = max(utf16SubStart, selStartU16)
                        let segEnd = min(utf16SubEnd, selEndU16)
                        let includesNewline = (sel.upperBound > lineContentEndByte) && (subIdx == subLines.count - 1)

                        if segEnd > segStart || includesNewline {
                            let x0 = textX + CTLineGetOffsetForStringIndex(ctLine, segStart, nil)
                            let x1 = textX + CTLineGetOffsetForStringIndex(ctLine, max(segStart, segEnd), nil) + (includesNewline ? 6.0 : 0.0)
                            let w = max(4.0, x1 - x0)
                            theme.selectionBg.setFill()
                            ctx.fill(CGRect(x: x0, y: y, width: w, height: lh))
                        }
                    }
                }

                // Draw CoreText line (CTLineDraw assumes unflipped Y-up; flip locally)
                ctx.saveGState()
                ctx.textMatrix = .identity
                ctx.translateBy(x: textX, y: y + baselineOffset)
                ctx.scaleBy(x: 1.0, y: -1.0)
                CTLineDraw(ctLine, ctx)
                ctx.restoreGState()

                // Draw caret if on this line & subline
                if li == curLine && caretVisible && window?.firstResponder === self {
                    let curU16: Int
                    if showInlineMarked {
                        let markedOffset = min(markedSelectionRange.location + markedSelectionRange.length, markedTextStorage.length)
                        curU16 = markedInsertU16 + markedOffset
                    } else {
                        curU16 = utf8ByteToUtf16Offset(min(curColBytes, lineTextBytes), in: lineText)
                    }
                    let isLastSub = (subIdx == subLines.count - 1)
                    if curU16 >= utf16SubStart && (curU16 < utf16SubEnd || (isLastSub && curU16 == utf16SubEnd)) {
                        let cx = textX + CTLineGetOffsetForStringIndex(ctLine, curU16, nil)
                        theme.caret.setFill()
                        ctx.fill(CGRect(x: cx, y: y + 1.0, width: 1.5, height: max(4.0, lh - 2.0)))
                    }
                }

                visualRow += 1
            }
            ctx.restoreGState()
        }

        // Draw scrollbar indicator if document exceeds viewport
        if totalLines > visibleLineCapacity {
            let trackH = bounds.height - 8.0
            let thumbH = max(24.0, trackH * CGFloat(visibleLineCapacity) / CGFloat(totalLines))
            let maxScroll = max(1, totalLines - visibleLineCapacity)
            let frac = CGFloat(min(tab.scrollLine, maxScroll)) / CGFloat(maxScroll)
            let thumbY = 4.0 + frac * (trackH - thumbH)
            let thumbRect = CGRect(x: bounds.width - 8.0, y: thumbY, width: 5.0, height: thumbH)
            theme.textSecondary.withAlphaComponent(0.35).setFill()
            let path = CGPath(roundedRect: thumbRect, cornerWidth: 2.5, cornerHeight: 2.5, transform: nil)
            ctx.addPath(path)
            ctx.fillPath()
        }
    }

    // MARK: - Hit Testing

    private func hitTestByteOffset(at point: NSPoint) -> Int {
        let theme = NotepadTheme.current(for: effectiveAppearance)
        let lh = lineHeight
        let topInset: CGFloat = 4.0
        let targetRow = max(0, Int(floor((point.y - topInset) / lh)))
        let totalLines = tab.buffer.lineCount
        let firstLine = min(max(0, tab.scrollLine), max(0, totalLines - 1))

        var currentRow = 0
        let textX = Self.gutterWidth + Self.textLeftPadding - (wordWrap ? 0 : tab.scrollX)

        for li in firstLine..<totalLines {
            let lineText = tab.buffer.lineText(lineIndex: li)
            let cached = getCachedLine(lineIndex: li, theme: theme)
            let subLines = wordWrap ? cached.wrappedLines : [cached.ctLine]
            if targetRow < currentRow + subLines.count {
                let subIdx = targetRow - currentRow
                let ctLine = subLines[subIdx]
                let relX = max(0.0, point.x - textX)
                let strIdx = CTLineGetStringIndexForPosition(ctLine, CGPoint(x: relX, y: 0))
                let u16 = max(0, min((lineText as NSString).length, strIdx))
                let byteCol = utf16OffsetToUtf8Byte(u16, in: lineText)
                return tab.buffer.lineColToOffset(line: li, colBytes: byteCol)
            }
            currentRow += subLines.count
        }
        return tab.buffer.totalBytes
    }

    // MARK: - Mouse & Wheel

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        let pt = convert(event.locationInWindow, from: nil)
        let off = hitTestByteOffset(at: pt)
        if event.modifierFlags.contains(.shift) {
            tab.cursor = off
        } else {
            tab.cursor = off
            tab.anchor = off
        }
        isDraggingSelection = true
        resetCaretBlink()
        delegate?.editorDidUpdateState(self)
    }

    override func mouseDragged(with event: NSEvent) {
        guard isDraggingSelection else { return }
        let pt = convert(event.locationInWindow, from: nil)
        tab.cursor = hitTestByteOffset(at: pt)
        resetCaretBlink()
        delegate?.editorDidUpdateState(self)
    }

    override func mouseUp(with event: NSEvent) {
        isDraggingSelection = false
    }

    override func scrollWheel(with event: NSEvent) {
        if event.modifierFlags.contains(.command) || event.modifierFlags.contains(.control) {
            let dy = event.scrollingDeltaY
            if abs(dy) > 0.1 {
                let steps = dy > 0 ? 1.0 : -1.0
                delegate?.editorDidZoom(self, deltaSteps: steps)
            }
            return
        }

        let dy = event.hasPreciseScrollingDeltas ? event.scrollingDeltaY / 16.0 : event.scrollingDeltaY * 3.0
        if abs(dy) > 0.01 {
            let maxLine = max(0, tab.buffer.lineCount - 1)
            let deltaLines = Int((-dy).rounded())
            if deltaLines != 0 {
                tab.scrollLine = min(max(0, tab.scrollLine + deltaLines), maxLine)
                needsDisplay = true
            } else if dy < 0 {
                tab.scrollLine = min(maxLine, tab.scrollLine + 1)
                needsDisplay = true
            } else if dy > 0 {
                tab.scrollLine = max(0, tab.scrollLine - 1)
                needsDisplay = true
            }
        }

        if !wordWrap {
            let dx = event.hasPreciseScrollingDeltas ? event.scrollingDeltaX : event.scrollingDeltaX * 24.0
            if abs(dx) > 0.1 {
                tab.scrollX = max(0, tab.scrollX - dx)
                needsDisplay = true
            }
        }
    }

    // MARK: - Keyboard & Text Input

    override func keyDown(with event: NSEvent) {
        interpretKeyEvents([event])
    }

    override func doCommand(by selector: Selector) {
        let extend = NSApp.currentEvent?.modifierFlags.contains(.shift) ?? false
        switch selector {
        case #selector(insertNewline(_:)):
            insertText(tab.buffer.lineEnding.stringValue, replacementRange: NSRange(location: NSNotFound, length: 0))
        case #selector(insertTab(_:)):
            insertText("    ", replacementRange: NSRange(location: NSNotFound, length: 0))
        case #selector(deleteBackward(_:)):
            if let sel = tab.selectionRange {
                let next = tab.buffer.delete(range: sel, cursorForUndo: tab.cursor)
                tab.cursor = next
                tab.anchor = next
            } else if tab.cursor > 0 {
                let prev = tab.buffer.prevCharOffset(tab.cursor)
                let next = tab.buffer.delete(range: prev..<tab.cursor, cursorForUndo: tab.cursor)
                tab.cursor = next
                tab.anchor = next
            }
            finishEditMutation()
        case #selector(deleteForward(_:)):
            if let sel = tab.selectionRange {
                let next = tab.buffer.delete(range: sel, cursorForUndo: tab.cursor)
                tab.cursor = next
                tab.anchor = next
            } else if tab.cursor < tab.buffer.totalBytes {
                let nextOff = tab.buffer.nextCharOffset(tab.cursor)
                let next = tab.buffer.delete(range: tab.cursor..<nextOff, cursorForUndo: tab.cursor)
                tab.cursor = next
                tab.anchor = next
            }
            finishEditMutation()
        case #selector(moveLeft(_:)), #selector(moveLeftAndModifySelection(_:)):
            if !extend && tab.cursor != tab.anchor {
                tab.cursor = min(tab.cursor, tab.anchor)
            } else {
                tab.cursor = tab.buffer.prevCharOffset(tab.cursor)
            }
            if !extend { tab.anchor = tab.cursor }
            finishCursorMove()
        case #selector(moveRight(_:)), #selector(moveRightAndModifySelection(_:)):
            if !extend && tab.cursor != tab.anchor {
                tab.cursor = max(tab.cursor, tab.anchor)
            } else {
                tab.cursor = tab.buffer.nextCharOffset(tab.cursor)
            }
            if !extend { tab.anchor = tab.cursor }
            finishCursorMove()
        case #selector(moveUp(_:)), #selector(moveUpAndModifySelection(_:)):
            let (line, col) = tab.buffer.offsetToLineCol(tab.cursor)
            if line > 0 {
                tab.cursor = tab.buffer.lineColToOffset(line: line - 1, colBytes: col)
            } else {
                tab.cursor = 0
            }
            if !extend { tab.anchor = tab.cursor }
            finishCursorMove()
        case #selector(moveDown(_:)), #selector(moveDownAndModifySelection(_:)):
            let (line, col) = tab.buffer.offsetToLineCol(tab.cursor)
            if line + 1 < tab.buffer.lineCount {
                tab.cursor = tab.buffer.lineColToOffset(line: line + 1, colBytes: col)
            } else {
                tab.cursor = tab.buffer.totalBytes
            }
            if !extend { tab.anchor = tab.cursor }
            finishCursorMove()
        case #selector(moveToBeginningOfLine(_:)), #selector(moveToBeginningOfLineAndModifySelection(_:)),
             #selector(moveToLeftEndOfLine(_:)), #selector(moveToLeftEndOfLineAndModifySelection(_:)):
            let (line, _) = tab.buffer.offsetToLineCol(tab.cursor)
            tab.cursor = tab.buffer.lineRange(lineIndex: line).lowerBound
            if !extend { tab.anchor = tab.cursor }
            finishCursorMove()
        case #selector(moveToEndOfLine(_:)), #selector(moveToEndOfLineAndModifySelection(_:)),
             #selector(moveToRightEndOfLine(_:)), #selector(moveToRightEndOfLineAndModifySelection(_:)):
            let (line, _) = tab.buffer.offsetToLineCol(tab.cursor)
            let start = tab.buffer.lineRange(lineIndex: line).lowerBound
            tab.cursor = start + tab.buffer.lineText(lineIndex: line).utf8.count
            if !extend { tab.anchor = tab.cursor }
            finishCursorMove()
        case #selector(moveToBeginningOfDocument(_:)), #selector(moveToBeginningOfDocumentAndModifySelection(_:)):
            tab.cursor = 0
            if !extend { tab.anchor = 0 }
            finishCursorMove()
        case #selector(moveToEndOfDocument(_:)), #selector(moveToEndOfDocumentAndModifySelection(_:)):
            tab.cursor = tab.buffer.totalBytes
            if !extend { tab.anchor = tab.cursor }
            finishCursorMove()
        case #selector(pageUp(_:)), #selector(pageUpAndModifySelection(_:)):
            let (line, col) = tab.buffer.offsetToLineCol(tab.cursor)
            let target = max(0, line - visibleLineCapacity)
            tab.cursor = tab.buffer.lineColToOffset(line: target, colBytes: col)
            if !extend { tab.anchor = tab.cursor }
            finishCursorMove()
        case #selector(pageDown(_:)), #selector(pageDownAndModifySelection(_:)):
            let (line, col) = tab.buffer.offsetToLineCol(tab.cursor)
            let target = min(tab.buffer.lineCount - 1, line + visibleLineCapacity)
            tab.cursor = tab.buffer.lineColToOffset(line: target, colBytes: col)
            if !extend { tab.anchor = tab.cursor }
            finishCursorMove()
        case #selector(cancelOperation(_:)):
            window?.tryToPerform(#selector(NotepadWindowController.closeFindBar(_:)), with: nil)
        default:
            super.doCommand(by: selector)
        }
    }

    private func finishEditMutation() {
        lineCache.removeAllObjects()
        ensureCursorVisible()
        resetCaretBlink()
        delegate?.editorDidUpdateState(self)
    }

    private func finishCursorMove() {
        ensureCursorVisible()
        resetCaretBlink()
        delegate?.editorDidUpdateState(self)
    }

    // MARK: - NSTextInputClient

    func insertText(_ string: Any, replacementRange: NSRange) {
        let str: String
        if let s = string as? String {
            str = s
        } else if let attr = string as? NSAttributedString {
            str = attr.string
        } else {
            return
        }
        markedTextStorage = NSMutableAttributedString()
        markedRangeStorage = NSRange(location: NSNotFound, length: 0)
        markedSelectionRange = NSRange(location: 0, length: 0)

        if let sel = tab.selectionRange {
            let next = tab.buffer.replace(range: sel, with: str, cursorForUndo: tab.cursor)
            tab.cursor = next
            tab.anchor = next
        } else {
            let next = tab.buffer.insert(offset: tab.cursor, text: str, cursorForUndo: tab.cursor)
            tab.cursor = next
            tab.anchor = next
        }
        finishEditMutation()
    }

    func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        if let s = string as? String {
            markedTextStorage = NSMutableAttributedString(string: s)
        } else if let attr = string as? NSAttributedString {
            markedTextStorage = NSMutableAttributedString(attributedString: attr)
        } else {
            markedTextStorage = NSMutableAttributedString()
        }

        if markedTextStorage.length == 0 {
            markedRangeStorage = NSRange(location: NSNotFound, length: 0)
            markedSelectionRange = NSRange(location: 0, length: 0)
        } else {
            let docUtf16Loc = byteOffsetToDocumentUtf16(tab.cursor)
            markedRangeStorage = NSRange(location: docUtf16Loc, length: markedTextStorage.length)
            let selLoc = min(max(0, selectedRange.location), markedTextStorage.length)
            let selLen = min(max(0, selectedRange.length), markedTextStorage.length - selLoc)
            markedSelectionRange = NSRange(location: selLoc, length: selLen)
        }
        needsDisplay = true
    }

    func unmarkText() {
        markedTextStorage = NSMutableAttributedString()
        markedRangeStorage = NSRange(location: NSNotFound, length: 0)
        markedSelectionRange = NSRange(location: 0, length: 0)
        needsDisplay = true
    }

    func selectedRange() -> NSRange {
        if hasMarkedText() {
            return NSRange(
                location: markedRangeStorage.location + markedSelectionRange.location,
                length: markedSelectionRange.length
            )
        }
        if let sel = tab.selectionRange {
            let start = byteOffsetToDocumentUtf16(sel.lowerBound)
            let end = byteOffsetToDocumentUtf16(sel.upperBound)
            return NSRange(location: start, length: max(0, end - start))
        }
        return NSRange(location: byteOffsetToDocumentUtf16(tab.cursor), length: 0)
    }

    func markedRange() -> NSRange {
        markedRangeStorage
    }

    func hasMarkedText() -> Bool {
        markedRangeStorage.location != NSNotFound && markedRangeStorage.length > 0
    }

    func attributedSubstring(forProposedRange range: NSRange, actualRange: NSRangePointer?) -> NSAttributedString? {
        nil
    }

    func validAttributesForMarkedText() -> [NSAttributedString.Key] {
        []
    }

    func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect {
        let theme = NotepadTheme.current(for: effectiveAppearance)
        let (line, colBytes) = tab.buffer.offsetToLineCol(tab.cursor)
        let lineText = tab.buffer.lineText(lineIndex: line)
        let cached = getCachedLine(lineIndex: line, theme: theme)
        let curU16 = utf8ByteToUtf16Offset(min(colBytes, lineText.utf8.count), in: lineText)
        let textX = Self.gutterWidth + Self.textLeftPadding - (wordWrap ? 0 : tab.scrollX)
        let relRow = max(0, line - tab.scrollLine)
        let x = textX + CTLineGetOffsetForStringIndex(cached.ctLine, curU16, nil)
        let y = 4.0 + CGFloat(relRow) * lineHeight
        let local = NSRect(x: x, y: y, width: 2.0, height: lineHeight)
        let inWindow = convert(local, to: nil)
        return window?.convertToScreen(inWindow) ?? local
    }

    func characterIndex(for point: NSPoint) -> Int {
        NSNotFound
    }

    // MARK: - Helpers

    private func byteOffsetToDocumentUtf16(_ byteOffset: Int) -> Int {
        let clamped = tab.buffer.snapToCharBoundary(byteOffset)
        if clamped <= 0 { return 0 }
        if clamped <= 1_048_576 {
            return tab.buffer.textInRange(0..<clamped).utf16.count
        }
        return clamped
    }

    private func utf8ByteToUtf16Offset(_ byteOffset: Int, in str: String) -> Int {
        let clamped = min(max(0, byteOffset), str.utf8.count)
        let idx = str.utf8.index(str.startIndex, offsetBy: clamped)
        return str.utf16.distance(from: str.startIndex, to: idx)
    }

    private func utf16OffsetToUtf8Byte(_ utf16Offset: Int, in str: String) -> Int {
        let clamped = min(max(0, utf16Offset), str.utf16.count)
        let idx = str.utf16.index(str.startIndex, offsetBy: clamped)
        return str.utf8.distance(from: str.startIndex, to: idx)
    }
}
