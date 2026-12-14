/* DESIGN ------------------------------------------------------------------
 * These are the marks Allowance uses in the bar, an asterisk for Claude and a
 * terminal prompt for Codex. I chose not to show the logos of Anthropic and
 * OpenAI, because their rules allow them only with permission and never
 * altered. Reading them from the installed apps would also make the bar depend
 * on files that aren't mine, and on apps that many people who work only in the
 * terminal (me included) don't have. These marks look the same on every Mac,
 * and nothing outside Allowance can change them.
 *
 * Both are drawn on a square of 64 units with the same stroke, the weight of a
 * medium system symbol at this size, and the bar tints them for light and dark
 * menu bars like the rest of the item.
 * ------------------------------------------------------------------------- */

import Cocoa

// About 1.6 points at the 15 points of the bar, like the outline of a medium system symbol
private let markStroke: CGFloat = 6.8

extension Service {
    var mark: NSImage { self == .claude ? asteriskMark() : promptMark() }
}

// Black on clear: the bar keeps only the shape and fills it with the color of the text
private func markImage(_ path: @escaping (CGContext) -> Void) -> NSImage {
    NSImage(size: NSSize(width: 64, height: 64), flipped: false) { _ in
        guard let c = NSGraphicsContext.current?.cgContext else { return false }
        c.setStrokeColor(NSColor.black.cgColor)
        c.setLineWidth(markStroke)
        c.setLineCap(.round)
        c.setLineJoin(.round)
        path(c)
        c.strokePath()
        return true
    }
}

// 4 strokes through the center, so 8 rays that reach the edges of the square
private func asteriskMark() -> NSImage {
    markImage { c in
        for k in 0..<4 {
            let a = CGFloat(k) * .pi / 4, r: CGFloat = 28
            c.move(to: CGPoint(x: 32 - cos(a) * r, y: 32 - sin(a) * r))
            c.addLine(to: CGPoint(x: 32 + cos(a) * r, y: 32 + sin(a) * r))
        }
    }
}

// The underscore reaches further right than the chevron reaches left, so the pair moves left to sit in the middle
private func promptMark() -> NSImage {
    markImage { c in
        let s: CGFloat = 2.1, x = 32 - 0.5 * s, y: CGFloat = 32
        c.move(to: CGPoint(x: x - 12 * s, y: y + 9 * s))
        c.addLine(to: CGPoint(x: x - 3 * s, y: y))
        c.addLine(to: CGPoint(x: x - 12 * s, y: y - 9 * s))
        c.move(to: CGPoint(x: x + 2 * s, y: y - 9 * s))
        c.addLine(to: CGPoint(x: x + 13 * s, y: y - 9 * s))
    }
}
