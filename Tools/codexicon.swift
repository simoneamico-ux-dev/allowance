/* DESIGN ------------------------------------------------------------------
 * Ricava il logo di Codex per la barra dei menu dall'icona a colori di
 * ChatGPT.app. Uso: swift codexicon.swift <icona.png> <uscita.png>
 *
 * Una versione monocromatica non esiste, quindi la costruisco tenendo i pixel
 * saturi (la nuvola blu) e scartando quelli chiari (lo sfondo e il ">_", che
 * diventa un foro). Il risultato è un'immagine template, che macOS colora da sé
 * su barra chiara e scura.
 * ------------------------------------------------------------------------- */

import AppKit

let a = CommandLine.arguments
guard a.count == 3, let src = NSImage(contentsOfFile: a[1]),
      let cg = src.cgImage(forProposedRect: nil, context: nil, hints: nil) else { exit(1) }
let w = cg.width, h = cg.height
var px = [UInt8](repeating: 0, count: w * h * 4)
let ctx = CGContext(data: &px, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                    space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
var minX = w, minY = h, maxX = 0, maxY = 0
for i in 0..<(w * h) {
    let r = Double(px[i*4]), g = Double(px[i*4+1]), b = Double(px[i*4+2]), al = Double(px[i*4+3]) / 255
    let mx = max(r, g, b), mn = min(r, g, b)
    let sat = mx > 0 ? (mx - mn) / mx : 0
    // Soglie tarate sull'icona: il ">_" arriva a 0,08 di saturazione, il bordo chiaro della nuvola a 0,25
    let t = min(max((sat - 0.11) / 0.08, 0), 1)
    let alpha = UInt8(t * t * (3 - 2 * t) * al * 255)
    px[i*4] = 0; px[i*4+1] = 0; px[i*4+2] = 0; px[i*4+3] = alpha
    if alpha > 40 { let x = i % w, y = i / w; minX = min(minX, x); maxX = max(maxX, x); minY = min(minY, y); maxY = max(maxY, y) }
}
let mask = ctx.makeImage()!
let side = max(maxX - minX, maxY - minY) + 1
let crop = mask.cropping(to: CGRect(x: minX - (side - (maxX - minX + 1)) / 2, y: minY - (side - (maxY - minY + 1)) / 2, width: side, height: side))!
let out = 64
let octx = CGContext(data: nil, width: out, height: out, bitsPerComponent: 8, bytesPerRow: 0,
                     space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
octx.interpolationQuality = .high
octx.draw(crop, in: CGRect(x: 0, y: 0, width: out, height: out))
let rep = NSBitmapImageRep(cgImage: octx.makeImage()!)
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: a[2]))
