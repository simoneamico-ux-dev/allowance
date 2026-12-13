/* DESIGN ------------------------------------------------------------------
 * The service logos are not shipped with Allowance: I read them at launch from
 * the installed apps, Claude.app and ChatGPT.app, and without them the bar shows
 * a symbol. Reading them at launch rather than at build time lets a downloaded
 * copy show them too, and a redesign arrives with the next start.
 *
 * Claude.app has a monochrome tray icon I use as it is. For Codex there is only
 * a color icon, so I build a monochrome one by keeping the saturated pixels (the
 * blue cloud) and dropping the light ones (the background and the ">_", which
 * becomes a hole). The result is drawn as a template, tinted for light and dark
 * menu bars. A monochrome or redesigned icon leaves nothing saturated, and the
 * symbol takes its place.
 * ------------------------------------------------------------------------- */

import Cocoa

extension Service {
    // Where each app usually is, the identifiers that find it elsewhere, and the file I read
    var logoSource: (paths: [String], ids: [String], file: String) {
        self == .claude
            ? (["/Applications/Claude.app"], ["com.anthropic.claudefordesktop"], "TrayIconTemplate@3x.png")
            : (["/Applications/ChatGPT.app"], ["com.openai.codex", "com.openai.chat"], "icon-codex-light.png")
    }
}

// The usual place first, then wherever Launch Services knows the app is
func installedApps(_ service: Service) -> [URL] {
    let source = service.logoSource
    return source.paths.map { URL(fileURLWithPath: $0) }
        + source.ids.flatMap { NSWorkspace.shared.urlsForApplications(withBundleIdentifier: $0) }
}

// Launch Services is asked only when the app is not in its usual place
func serviceLogo(_ service: Service) -> NSImage? {
    let usual = service.logoSource.paths.filter { FileManager.default.fileExists(atPath: $0) }.map { URL(fileURLWithPath: $0) }
    return logo(service, in: usual.isEmpty ? installedApps(service) : usual)
}

// The first app that has the file gives the logo; nil means the symbol
func logo(_ service: Service, in apps: [URL]) -> NSImage? {
    let file = service.logoSource.file
    for app in apps {
        guard let image = NSImage(contentsOf: app.appendingPathComponent("Contents/Resources/" + file)) else { continue }
        if service == .claude { return trimmed(image) }
        guard let color = image.cgImage(forProposedRect: nil, context: nil, hints: nil), let mark = codexMark(color) else { return nil }
        return trimmed(NSImage(cgImage: mark, size: NSSize(width: mark.width, height: mark.height)))
    }
    return nil
}

// A 64 pixel black mask of the saturated part of the icon, centered in a square; nil when nothing is saturated
func codexMark(_ color: CGImage) -> CGImage? {
    let w = color.width, h = color.height
    guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                              space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
          let data = ctx.data else { return nil }
    ctx.draw(color, in: CGRect(x: 0, y: 0, width: w, height: h))
    let px = data.bindMemory(to: UInt8.self, capacity: w * h * 4)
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
    guard maxX > minX, maxY > minY, let mask = ctx.makeImage() else { return nil }
    let side = max(maxX - minX, maxY - minY) + 1
    guard let crop = mask.cropping(to: CGRect(x: minX - (side - (maxX - minX + 1)) / 2, y: minY - (side - (maxY - minY + 1)) / 2,
                                              width: side, height: side)) else { return nil }
    let out = 64
    guard let octx = CGContext(data: nil, width: out, height: out, bitsPerComponent: 8, bytesPerRow: 0,
                               space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
    octx.interpolationQuality = .high
    octx.draw(crop, in: CGRect(x: 0, y: 0, width: out, height: out))
    return octx.makeImage()
}
