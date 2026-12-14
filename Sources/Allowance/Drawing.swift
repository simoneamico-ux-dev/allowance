/* DESIGN ------------------------------------------------------------------
 * The menu bar item as an image: for each service its mark, two thin bars and the
 * percentages. Colors resolve when the image is drawn, so the item follows a
 * light or dark menu bar on its own.
 * ------------------------------------------------------------------------- */

import Cocoa

func rounded(_ l: Limit?, at now: Date) -> Int? { l.map { Int(min($0.used(at: now), 999).rounded()) } }
func pct(_ l: Limit?, at now: Date = Date()) -> String { rounded(l, at: now).map { "\($0)%" } ?? "–" }

/*
 * A bar in its last tenth takes the color of its service in the app icon, so the
 * menu bar speaks the language of the icon and tells at a glance which service is
 * close to its limit: a calm cue rather than an alarm. The digits stay black or
 * white, readable on any bar. The threshold reads the rounded number, so the cue
 * always matches the digits.
 */
func fillColor(_ l: Limit?, service color: NSColor, at now: Date = Date()) -> NSColor { (rounded(l, at: now) ?? 0) >= 90 ? color : .labelColor }

// The empty part reads like the body of the battery: a white veil needs more weight on a dark bar than a black one on a light bar
let trackColor = NSColor(name: nil) { appearance in
    appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? .white.withAlphaComponent(0.45) : .black.withAlphaComponent(0.25)
}
func str(_ s: String, _ f: NSFont, _ c: NSColor = .labelColor) -> NSAttributedString {
    NSAttributedString(string: s, attributes: [.font: f, .foregroundColor: c])
}

// Strictly proportional, so 16% never looks like 20%; a hair of 1.5 points keeps any usage above zero visible
func fillWidth(_ used: Double, track: CGFloat) -> CGFloat {
    used <= 0 ? 0 : max(1.5, track * CGFloat(min(used, 100)) / 100)
}

// Colors resolve on every draw, so the item follows a light or dark menu bar on its own
func barImage(_ list: [Reading], at now: Date = Date()) -> NSImage {
    let H: CGFloat = 22, iconSize: CGFloat = 15, barW: CGFloat = 16, gap: CGFloat = 9
    let font = NSFont.monospacedDigitSystemFont(ofSize: 8.5, weight: .medium)
    let lineH = str("0", font).size().height
    // An empty bar already means 0%: a value I cannot vouch for has no bar at all, only a short dash in its place
    let dashW: CGFloat = 7
    let colW = list.map { s in
        s.current ? iconSize + 3 + barW + 3 + [s.usage.session, s.usage.weekly].map { str(pct($0, at: now), font).size().width }.max()!
                  : iconSize + 3 + dashW
    }
    let width = ceil(colW.reduce(0, +) + CGFloat(max(list.count - 1, 0)) * gap)

    return NSImage(size: NSSize(width: width, height: H), flipped: true) { _ in
        var x0: CGFloat = 0
        for (i, s) in list.enumerated() {
            let iconRect = NSRect(x: x0, y: (H - iconSize) / 2, width: iconSize, height: iconSize)
            NSImage(size: iconRect.size, flipped: false) { b in
                s.service.mark.draw(in: b)
                NSColor.labelColor.set()
                b.fill(using: .sourceAtop)
                return true
            }.draw(in: iconRect)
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
                if let used = l?.used(at: now), used > 0 {
                    var fill = track
                    fill.size.width = fillWidth(used, track: barW)
                    let radius = min(2, fill.width / 2)
                    fillColor(l, service: s.service.color, at: now).setFill()
                    NSBezierPath(roundedRect: fill, xRadius: radius, yRadius: radius).fill()
                }
                let t = str(pct(l, at: now), font)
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
