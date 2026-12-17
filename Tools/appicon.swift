/* DESIGN ------------------------------------------------------------------
 * This script draws the app icon, "Rings", namely two concentric rings, Claude
 * outside in terracotta and Codex inside in blue, as an Icon Composer document.
 * The app is built with the icon already compiled in Sources/Icon, so a change
 * here shows only after `sh Tools/icon.sh`, which runs this script and
 * compiles the document.
 *
 * I chose an icon made only of shapes and colors, with no logos, because it
 * reads even at 16 px and comes out the same on any Mac, without depending on
 * other apps. Each ring is a layer on the whole canvas, because macOS adds the
 * outline, the shadow and the Liquid Glass itself. So the glass follows every
 * new version of macOS, while the rings, their proportions and their colors
 * stay the same. The layers are opaque, so the glass leaves the colors full.
 * ------------------------------------------------------------------------- */

import AppKit

let document = CommandLine.arguments[1]
let terracotta = NSColor(srgbRed: 0.851, green: 0.467, blue: 0.341, alpha: 1)
let codexBlue = NSColor(srgbRed: 0.33, green: 0.38, blue: 1.0, alpha: 1)
let track = NSColor(white: 0.9, alpha: 1)
// The whole canvas is the icon, since macOS draws the outline on it
let side: CGFloat = 1024
let center = NSPoint(x: side / 2, y: side / 2)

func arc(_ radius: CGFloat, _ width: CGFloat, _ fraction: CGFloat, _ color: NSColor) {
    let p = NSBezierPath()
    p.appendArc(withCenter: center, radius: radius * side, startAngle: 90, endAngle: 90 - 360 * fraction, clockwise: true)
    p.lineWidth = width * side
    p.lineCapStyle = .round
    color.setStroke()
    p.stroke()
}

func layer(_ name: String, _ draw: () -> Void) {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(side), pixelsHigh: Int(side), bitsPerSample: 8, samplesPerPixel: 4,
                               hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    draw()
    NSGraphicsContext.restoreGraphicsState()
    try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: document + "/Assets/" + name + ".png"))
}

try! FileManager.default.createDirectory(atPath: document + "/Assets", withIntermediateDirectories: true)
layer("tracks") { arc(0.33, 0.10, 1, track); arc(0.19, 0.10, 1, track) }
layer("claude") { arc(0.33, 0.10, 0.72, terracotta) }
layer("codex") { arc(0.19, 0.10, 0.40, codexBlue) }
// The first layer is the one on top, and with translucency off the glass leaves the colors as they are
let description = """
{
  "fill" : { "solid" : "srgb:1.00000,1.00000,1.00000,1.00000" },
  "groups" : [
    {
      "layers" : [
        { "image-name" : "codex.png", "name" : "codex" },
        { "image-name" : "claude.png", "name" : "claude" },
        { "image-name" : "tracks.png", "name" : "tracks" }
      ],
      "shadow" : { "kind" : "neutral", "opacity" : 0.5 },
      "translucency" : { "enabled" : false, "value" : 0.5 }
    }
  ],
  "supported-platforms" : { "squares" : "shared" }
}
"""
try! description.write(toFile: document + "/icon.json", atomically: true, encoding: .utf8)
