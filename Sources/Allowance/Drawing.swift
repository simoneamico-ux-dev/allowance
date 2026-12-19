/* DESIGN ------------------------------------------------------------------
 * This file draws the menu bar item as an image, with the mark of each service,
 * a thin bar for each of its windows and the percentages. I chose not to fix
 * the colors when the image is created, so macOS picks them every time it
 * draws the image and the item adapts on its own to a light or dark menu bar.
 * ------------------------------------------------------------------------- */

import Cocoa

func rounded(_ l: Limit?, at now: Date) -> Int? { l.map { Int(min($0.used(at: now), 999).rounded()) } }
func pct(_ l: Limit?, at now: Date = Date()) -> String { rounded(l, at: now).map { "\($0)%" } ?? "–" }

/*
 * A bar in its last tenth takes the color of its service in the app icon, so
 * the menu bar and the icon speak the same language, and you can tell at a
 * glance which service is close to its limit, with a calm cue rather than an
 * alarm. The digits stay black or white, readable on any bar. The threshold
 * (`90`) reads the rounded number, so the cue always matches the digits.
 */
func fillColor(_ l: Limit?, service color: NSColor, at now: Date = Date()) -> NSColor { (rounded(l, at: now) ?? 0) >= 90 ? color : .labelColor }

// The empty part reads like the body of a battery: a white veil on a dark bar needs more weight (`0.45`) than a black
// one on a light bar (`0.25`).
let trackColor = NSColor(name: nil) { appearance in
    appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? .white.withAlphaComponent(0.45) : .black.withAlphaComponent(0.25)
}
// In the menu bar macOS gives its secondary color as an opaque middle grey, which vanishes on a bar of the same
// brightness, like a blue one. The dash takes that color as macOS gives it elsewhere, so Increase Contrast reaches it.
let dashColor = NSColor(name: nil) { appearance in
    let elsewhere: [NSAppearance.Name] = [.aqua, .darkAqua, .accessibilityHighContrastAqua, .accessibilityHighContrastDarkAqua]
    var color = NSColor.secondaryLabelColor
    NSAppearance(named: appearance.bestMatch(from: elsewhere) ?? .aqua)?.performAsCurrentDrawingAppearance {
        color = NSColor.secondaryLabelColor.usingColorSpace(.sRGB) ?? color
    }
    return color
}
func str(_ s: String, _ f: NSFont, _ c: NSColor = .labelColor) -> NSAttributedString {
    NSAttributedString(string: s, attributes: [.font: f, .foregroundColor: c])
}

// Strictly proportional, so 16% never looks like 20%; a sliver of 1.5 points keeps any use above zero visible
func fillWidth(_ used: Double, track: CGFloat) -> CGFloat {
    used <= 0 ? 0 : max(1.5, track * CGFloat(min(used, 100)) / 100)
}

func barImage(_ list: [Reading], at now: Date = Date()) -> NSImage {
    let H: CGFloat = 22, iconSize: CGFloat = 15, barW: CGFloat = 16, gap: CGFloat = 9
    let font = NSFont.monospacedDigitSystemFont(ofSize: 8.5, weight: .medium)
    let lineH = str("0", font).size().height
    // An empty bar already means 0%, so a value that can't be confirmed has no bar at all, only a short dash in its place
    let dashW: CGFloat = 7
    // A plan without the 5-hour window shows only the week, in one row centered on the mark
    let rows = { (u: Usage) in zip(u.noSession ? [(H - lineH) / 2] : [H / 2 - lineH + 0.5, H / 2 - 0.5], u.windows) }
    let colW = list.map { s in
        s.current ? iconSize + 3 + barW + 3 + s.usage.windows.map { str(pct($0, at: now), font).size().width }.max()!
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
            for (y, l) in rows(s.usage) {
                guard s.current else {
                    dashColor.setFill()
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

// The app icon in miniature, shown when there's nothing to report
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
