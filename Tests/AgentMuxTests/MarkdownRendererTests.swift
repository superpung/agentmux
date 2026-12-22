import AppKit
import Testing
@testable import AgentMux

struct MarkdownRendererTests {
    @MainActor
    @Test func redrawQuotedTableAndTrailingEmptyCell() throws {
        _ = NSApplication.shared
        let text = MarkdownRenderer.render("""
        # Results

        > | A | B |
        > |---|---|
        > | 1 | 2 |

        | A | B |
        |---|---|
        | 1 | 2 |
        | 3 |   |
        """)
        let last = try #require(text.attribute(.paragraphStyle, at: text.length - 1,
                                               effectiveRange: nil) as? NSParagraphStyle)
        let cell = try #require(last.textBlocks.last as? NSTextTableBlock)
        #expect(cell.startingRow == 2)
        #expect(cell.startingColumn == 1)
        #expect(cell.width(for: .border, edge: .minX) == 0)
        #expect(cell.width(for: .border, edge: .maxX) == 1)

        // Layout alone succeeds. The exception occurs during background drawing.
        let view = NSTextView(usingTextLayoutManager: false)
        view.isEditable = false
        view.isRichText = true
        view.isVerticallyResizable = true
        view.textStorage?.setAttributedString(text)
        let layout = try #require(view.layoutManager)
        layout.allowsNonContiguousLayout = true
        let container = try #require(view.textContainer)
        for width in [440, 220] {
            let size = NSSize(width: width, height: 800)
            view.setFrameSize(size)
            container.containerSize = size
            layout.ensureLayout(for: container)
            let range = layout.glyphRange(for: container)
            #expect(range.length == layout.numberOfGlyphs)
            #expect(layout.usedRect(for: container).height > 100)
            let image = NSImage(size: size)
            image.lockFocus()
            defer { image.unlockFocus() }
            layout.drawBackground(forGlyphRange: range, at: .zero)
            let firstCell = layout.glyphIndexForCharacter(at: (text.string as NSString).range(of: "A").location)
            layout.drawBackground(forGlyphRange: NSRange(location: firstCell, length: 1), at: .zero)
        }
    }
}
