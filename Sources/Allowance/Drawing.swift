/* DESIGN ------------------------------------------------------------------
 * The menu bar item as an image: for each service its logo, two thin bars and the
 * percentages. Colors resolve when the image is drawn, so the item follows a
 * light or dark menu bar on its own.
 * ------------------------------------------------------------------------- */

import Cocoa

func rounded(_ l: Limit?) -> Int? { l.map { Int(min($0.used, 999).rounded()) } }
func pct(_ l: Limit?) -> String { rounded(l).map { "\($0)%" } ?? "–" }

/*
 * A bar in its last tenth takes the color of its service in the app icon, so the
 * menu bar speaks the language of the icon and tells at a glance which service is
 * close to its limit: a calm cue rather than an alarm. The digits stay black or
 * white, readable on any bar. The threshold reads the rounded number, so the cue
 * always matches the digits.
 */
func fillColor(_ l: Limit?, service color: NSColor) -> NSColor { (rounded(l) ?? 0) >= 90 ? color : .labelColor }

// The empty part reads like the body of the battery: a white veil needs more weight on a dark bar than a black one on a light bar
let trackColor = NSColor(name: nil) { appearance in
    appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? .white.withAlphaComponent(0.45) : .black.withAlphaComponent(0.25)
}
func str(_ s: String, _ f: NSFont, _ c: NSColor = .labelColor) -> NSAttributedString {
    NSAttributedString(string: s, attributes: [.font: f, .foregroundColor: c])
}

// The official Claude icon has a transparent margin: without trimming it looks smaller than the Codex one
func trimmed(_ img: NSImage) -> NSImage {
    guard let cg = img.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return img }
    let w = cg.width, h = cg.height
    var px = [UInt8](repeating: 0, count: w * h * 4)
    guard let ctx = CGContext(data: &px, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                              space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return img }
    ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
    var minX = w, minY = h, maxX = -1, maxY = -1
    for y in 0..<h { for x in 0..<w where px[(y * w + x) * 4 + 3] > 20 {
        minX = min(minX, x); maxX = max(maxX, x); minY = min(minY, y); maxY = max(maxY, y)
    } }
    guard maxX >= minX else { return img }
    let side = max(maxX - minX, maxY - minY) + 1
    let r = CGRect(x: minX - (side - (maxX - minX + 1)) / 2, y: minY - (side - (maxY - minY + 1)) / 2, width: side, height: side)
    guard let crop = ctx.makeImage()?.cropping(to: r) else { return img }
    return NSImage(cgImage: crop, size: NSSize(width: side, height: side))
}

// Strictly proportional, so 16% never looks like 20%; a hair of 1.5 points keeps any usage above zero visible
func fillWidth(_ used: Double, track: CGFloat) -> CGFloat {
    used <= 0 ? 0 : max(1.5, track * CGFloat(min(used, 100)) / 100)
}

// What the item shows for one service; a reading that is not current gets dashes instead of bars
struct Shown {
    let icon: NSImage?, symbol: String, usage: Usage
    var current = true
    var color: NSColor = .labelColor
}

// Colors resolve on every draw, so the item follows a light or dark menu bar on its own
func barImage(_ list: [Shown]) -> NSImage {
    let H: CGFloat = 22, iconSize: CGFloat = 15, barW: CGFloat = 16, gap: CGFloat = 9
    let font = NSFont.monospacedDigitSystemFont(ofSize: 8.5, weight: .medium)
    let lineH = str("0", font).size().height
    // An empty bar already means 0%: a value I cannot vouch for has no bar at all, only a short dash in its place
    let dashW: CGFloat = 7
    let colW = list.map { s in
        s.current ? iconSize + 3 + barW + 3 + [s.usage.session, s.usage.weekly].map { str(pct($0), font).size().width }.max()!
                  : iconSize + 3 + dashW
    }
    let width = ceil(colW.reduce(0, +) + CGFloat(max(list.count - 1, 0)) * gap)

    return NSImage(size: NSSize(width: width, height: H), flipped: true) { _ in
        var x0: CGFloat = 0
        for (i, s) in list.enumerated() {
            let iconRect = NSRect(x: x0, y: (H - iconSize) / 2, width: iconSize, height: iconSize)
            if let icon = s.icon {
                NSImage(size: iconRect.size, flipped: false) { b in
                    icon.draw(in: b)
                    NSColor.labelColor.set()
                    b.fill(using: .sourceAtop)
                    return true
                }.draw(in: iconRect)
            } else {
                str(s.symbol, .systemFont(ofSize: 13)).draw(at: NSPoint(x: x0, y: (H - 16) / 2))
            }
            for (row, l) in [s.usage.session, s.usage.weekly].enumerated() {
                let y = row == 0 ? H / 2 - lineH + 0.5 : H / 2 - 0.5
                guard s.current else {
                    NSColor.secondaryLabelColor.setFill()
                    NSBezierPath(roundedRect: NSRect(x: x0 + iconSize + 3, y: y + lineH / 2 - 0.6, width: dashW, height: 1.2),
                                 xRadius: 0.6, yRadius: 0.6).fill()
                    continue
                }
                let track = NSRect(x: x0 + iconSize + 3, y: y + (lineH - 4) / 2, width: barW, height: 4)
                trackColor.setFill()
                NSBezierPath(roundedRect: track, xRadius: 2, yRadius: 2).fill()
                if let used = l?.used, used > 0 {
                    var fill = track
                    fill.size.width = fillWidth(used, track: barW)
                    let radius = min(2, fill.width / 2)
                    fillColor(l, service: s.color).setFill()
                    NSBezierPath(roundedRect: fill, xRadius: radius, yRadius: radius).fill()
                }
                let t = str(pct(l), font)
                t.draw(at: NSPoint(x: x0 + colW[i] - t.size().width, y: y))
            }
            x0 += colW[i] + gap
        }
        return true
    }
}

// The app icon in miniature, shown while there is nothing to report
func ringsImage() -> NSImage {
    let img = NSImage(size: NSSize(width: 16, height: 16), flipped: false) { r in
        for inset in [1.5, 5.0] as [CGFloat] {
            let p = NSBezierPath(ovalIn: r.insetBy(dx: inset, dy: inset))
            p.lineWidth = 2
            NSColor.black.setStroke()
            p.stroke()
        }
        return true
    }
    img.isTemplate = true
    return img
}
