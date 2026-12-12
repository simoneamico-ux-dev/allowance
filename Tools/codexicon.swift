/* DESIGN ------------------------------------------------------------------
 * Derives the menu bar Codex logo from the color icon of ChatGPT.app.
 * Usage: swift codexicon.swift <icon.png> <out.png>
 *
 * There is no monochrome version, so I build one by keeping the saturated
 * pixels (the blue cloud) and dropping the light ones (the background and the
 * ">_", which becomes a hole). The result is a template image that macOS tints
 * on its own for light and dark menu bars.
 * ------------------------------------------------------------------------- */

import AppKit

let a = CommandLine.arguments
guard a.count == 3, let src = NSImage(contentsOfFile: a[1]),
      let cg = src.cgImage(forProposedRect: nil, context: nil, hints: nil) else { exit(1) }
let w = cg.width, h = cg.height
var px = [UInt8](repeating: 0, count: w * h * 4)
guard let ctx = CGContext(data: &px, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                          space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { exit(1) }
ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
var minX = w, minY = h, maxX = 0, maxY = 0
for i in 0..<(w * h) {
    let r = Double(px[i*4]), g = Double(px[i*4+1]), b = Double(px[i*4+2]), al = Double(px[i*4+3]) / 255
    let mx = max(r, g, b), mn = min(r, g, b)
    let sat = mx > 0 ? (mx - mn) / mx : 0
    // Thresholds tuned on the icon: the ">_" reaches 0.08 saturation, the light edge of the cloud 0.25
    let t = min(max((sat - 0.11) / 0.08, 0), 1)
    let alpha = UInt8(t * t * (3 - 2 * t) * al * 255)
    px[i*4] = 0; px[i*4+1] = 0; px[i*4+2] = 0; px[i*4+3] = alpha
    if alpha > 40 { let x = i % w, y = i / w; minX = min(minX, x); maxX = max(maxX, x); minY = min(minY, y); maxY = max(maxY, y) }
}
// A monochrome or redesigned icon leaves nothing saturated: I give up and the app shows a symbol instead
guard maxX > minX, maxY > minY, let mask = ctx.makeImage() else { exit(1) }
let side = max(maxX - minX, maxY - minY) + 1
guard let crop = mask.cropping(to: CGRect(x: minX - (side - (maxX - minX + 1)) / 2, y: minY - (side - (maxY - minY + 1)) / 2, width: side, height: side)) else { exit(1) }
let out = 64
guard let octx = CGContext(data: nil, width: out, height: out, bitsPerComponent: 8, bytesPerRow: 0,
                           space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { exit(1) }
octx.interpolationQuality = .high
octx.draw(crop, in: CGRect(x: 0, y: 0, width: out, height: out))
guard let image = octx.makeImage(), let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]),
      (try? png.write(to: URL(fileURLWithPath: a[2]))) != nil else { exit(1) }
