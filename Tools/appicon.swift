/* DESIGN ------------------------------------------------------------------
 * This script draws the app icon, "Rings", namely two concentric rings, Claude
 * outside in terracotta and Codex inside in blue. It's used with `swift
 * appicon.swift <out.png>`.
 *
 * I chose an icon made only of shapes and colors, with no logos, because it
 * reads even at 16 px and comes out the same on any Mac, without depending on
 * other apps. It follows the macOS grid, with a body of 824 px on a canvas of
 * 1024 px, and macOS adds the Liquid Glass treatment on its own.
 * ------------------------------------------------------------------------- */

import AppKit

let terracotta = NSColor(srgbRed: 0.851, green: 0.467, blue: 0.341, alpha: 1)
let codexBlue = NSColor(srgbRed: 0.33, green: 0.38, blue: 1.0, alpha: 1)
let track = NSColor(white: 0.9, alpha: 1)
let body = NSRect(x: 100, y: 100, width: 824, height: 824)
let center = NSPoint(x: body.midX, y: body.midY)

func arc(_ radius: CGFloat, _ width: CGFloat, _ fraction: CGFloat, _ color: NSColor) {
    let p = NSBezierPath()
    p.appendArc(withCenter: center, radius: radius * body.width, startAngle: 90, endAngle: 90 - 360 * fraction, clockwise: true)
    p.lineWidth = width * body.width
    p.lineCapStyle = .round
    color.setStroke()
    p.stroke()
}

let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 1024, pixelsHigh: 1024, bitsPerSample: 8, samplesPerPixel: 4,
                           hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
let shape = NSBezierPath(roundedRect: body, xRadius: 185, yRadius: 185)
NSGraphicsContext.current!.saveGraphicsState()
let shadow = NSShadow()
shadow.shadowColor = NSColor(white: 0, alpha: 0.28)
shadow.shadowBlurRadius = 24
shadow.shadowOffset = NSSize(width: 0, height: -10)
shadow.set()
NSColor.white.setFill()
shape.fill()
NSGraphicsContext.current!.restoreGraphicsState()
NSGradient(starting: NSColor(white: 0.965, alpha: 1), ending: .white)!.draw(in: shape, angle: 90)
arc(0.33, 0.10, 1, track)
arc(0.33, 0.10, 0.72, terracotta)
arc(0.19, 0.10, 1, track)
arc(0.19, 0.10, 0.40, codexBlue)
NSGraphicsContext.restoreGraphicsState()
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
