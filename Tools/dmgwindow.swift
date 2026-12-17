/* DESIGN ------------------------------------------------------------------
 * This script lays out the window Finder opens on the release image: the app
 * at the top, the Applications folder below it and between them an arrow
 * made of the two rings of the icon as straight lines, terracotta on the
 * right stopping before the head and blue going on into it. It writes the
 * picture behind the icons in `.background/background.tiff` and the layout
 * in `.DS_Store`, both hidden in the folder that becomes the image. It's used
 * with `swift dmgwindow.swift <folder> <volume name>`.
 *
 * I chose a white picture for the light and the dark appearance alike,
 * because the window of a disk image can't follow them: Finder shows the
 * picture as it is, keeps the names black on it and draws only the light
 * variant of a dynamic picture. I chose a vertical window 320 points wide, so
 * the drag goes straight down into the folder.
 *
 * `.DS_Store` is the file where Finder keeps the view of a folder and the
 * place of its icons. Its format isn't documented, and I write it the way
 * Chromium's installer does: the records in a single node, and the picture
 * reached by an alias with a fixed date and no file numbers, without the
 * bookmark that hid the background on macOS 26.2.
 * ------------------------------------------------------------------------- */

import Foundation
import CoreGraphics
import ImageIO

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(1)
}
guard CommandLine.arguments.count == 3 else { fail("Usage: swift dmgwindow.swift <folder> <volume name>") }
let folder = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true), volume = CommandLine.arguments[2]
// The name goes into the alias in more than one encoding, and on macOS 27 an accented name kept the picture from being
// found, so it must be plain ASCII, without the separators of either kind of path, in the 27 bytes the alias holds.
guard (1...27).contains(volume.utf8.count),
      volume.unicodeScalars.allSatisfy({ (32...126).contains($0.value) && $0 != ":" && $0 != "/" }) else {
    fail("The volume name must be 1 to 27 ASCII characters, without : or /")
}
var isFolder: ObjCBool = false
guard FileManager.default.fileExists(atPath: folder.path, isDirectory: &isFolder), isFolder.boolValue else {
    fail("No folder at \(folder.path)")
}

/*
 * Sizes and places in points, counted from the top left corner of the area
 * under the title bar, as Finder stores them. On macOS 27 that area is 24
 * points shorter than the window height written here, so the picture is as
 * tall as the whole height and no system shows where it ends. At these
 * heights the edge of the app's icon sits 75 points under the title bar and
 * the name Applications ends 82.5 points above the bottom, margins chosen by
 * eye in Finder.
 */
let window = CGSize(width: 320, height: 574), iconSize = 128.0, textSize = 13.0
let app = CGPoint(x: 160, y: 129), applications = CGPoint(x: 160, y: 377)
// The names release.sh gives the app and the link, which the layout finds its icons by
let appName = "Allowance.app", linkName = "Applications", pictureName = "background.tiff"

// MARK: The picture

// The colors of the rings in appicon.swift, so the arrow reads as the icon's own rings
let terracotta = CGColor(srgbRed: 0.851, green: 0.467, blue: 0.341, alpha: 1)
let codexBlue = CGColor(srgbRed: 0.33, green: 0.38, blue: 1.0, alpha: 1)

/*
 * The arrow runs from 110 to 186 points under the app's center, between its
 * name and the folder. The two lines are 7.5 points wide with 3 points
 * between them, the 5 to 2 of the rings in the icon. Terracotta stops 25
 * points before the tip, 5.4 points clear of the head, and blue goes on into
 * a head with arms 15 points long. A quarter point off the icons' center puts
 * the lines, 15 pixels wide at 2x, on whole pixels, so their edges stay sharp.
 */
func picture(scale: Int) -> CGImage {
    let context = CGContext(data: nil, width: Int(window.width) * scale, height: Int(window.height) * scale, bitsPerComponent: 8,
                            bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
    // Heights grow downward here as in the layout, so the drawing and the icons use the same numbers
    context.translateBy(x: 0, y: window.height * CGFloat(scale))
    context.scaleBy(x: CGFloat(scale), y: -CGFloat(scale))
    context.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
    context.fill(CGRect(origin: .zero, size: window))
    context.setLineWidth(7.5)
    context.setLineCap(.round)
    context.setLineJoin(.round)
    func stroke(_ color: CGColor, _ points: [CGPoint]) {
        context.setStrokeColor(color)
        context.addLines(between: points)
        context.strokePath()
    }
    let x = app.x + 0.25, top = app.y + 110, tip = app.y + 186, arm = 15.0, spread = 0.62
    stroke(codexBlue, [CGPoint(x: x - arm * sin(spread), y: tip - arm * cos(spread)), CGPoint(x: x, y: tip),
                       CGPoint(x: x + arm * sin(spread), y: tip - arm * cos(spread))])
    stroke(terracotta, [CGPoint(x: x + 10.5, y: top), CGPoint(x: x + 10.5, y: tip - 25)])
    stroke(codexBlue, [CGPoint(x: x, y: top), CGPoint(x: x, y: tip)])
    return context.makeImage()!
}

// One TIFF holding the picture at 72 and at 144 pixels per inch, the pair `tiffutil -cathidpicheck` makes, so Finder
// takes the sharp one on a Retina screen.
let backgroundFolder = folder.appendingPathComponent(".background", isDirectory: true)
do { try FileManager.default.createDirectory(at: backgroundFolder, withIntermediateDirectories: true) } catch {
    fail("The folder of the picture could not be made: \(error.localizedDescription)")
}
guard let tiff = CGImageDestinationCreateWithURL(backgroundFolder.appendingPathComponent(pictureName) as CFURL,
                                                 "public.tiff" as CFString, 2, nil) else { fail("The picture could not be created") }
for scale in [1, 2] {
    // Compression 5 is LZW, which keeps a picture that is almost all white small
    let properties: [CFString: Any] = [kCGImagePropertyDPIWidth: 72 * scale, kCGImagePropertyDPIHeight: 72 * scale,
                                       kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFCompression: 5]]
    CGImageDestinationAddImage(tiff, picture(scale: scale), properties as CFDictionary)
}
guard CGImageDestinationFinalize(tiff) else { fail("The picture could not be written") }

// MARK: The layout

// Every number in the file is big-endian
struct Bytes {
    var data = Data()
    mutating func u8(_ value: UInt8) { data.append(value) }
    mutating func u16(_ value: UInt16) { u8(UInt8(value >> 8)); u8(UInt8(value & 0xff)) }
    mutating func u32(_ value: UInt32) { u16(UInt16(value >> 16)); u16(UInt16(value & 0xffff)) }
    mutating func raw(_ bytes: [UInt8]) { data.append(contentsOf: bytes) }
    mutating func utf16(_ text: String) { text.utf16.forEach { u16($0) } }
    // A name in a field of fixed size, after the byte of its length
    mutating func pascal(_ text: String, size: Int) {
        let bytes = Array(text.utf8)
        u8(UInt8(bytes.count)); raw(bytes); raw([UInt8](repeating: 0, count: size - 1 - bytes.count))
    }
    // A tagged field of the alias, padded to an even length
    mutating func tag(_ tag: UInt16, _ bytes: [UInt8]) {
        u16(tag); u16(UInt16(bytes.count)); raw(bytes)
        if bytes.count % 2 == 1 { u8(0) }
    }
}

/*
 * The alias, version 2, that leads Finder to the picture. The dates and the
 * file numbers of the volume exist only once hdiutil has made the image, so
 * the alias carries a fixed date, the one Chromium uses, and no numbers, and
 * Finder finds the picture by the name of the volume and the path inside it.
 */
var utc = Calendar(identifier: .gregorian)
utc.timeZone = TimeZone(identifier: "UTC")!
let fixedDate = UInt32(utc.date(from: DateComponents(year: 2000, month: 5, day: 7, hour: 21, minute: 10))!
    .timeIntervalSince(utc.date(from: DateComponents(year: 1904, month: 1, day: 1))!))
var alias = Bytes()
alias.raw([0, 0, 0, 0]); alias.u16(0); alias.u16(2)    // no creator, the length written at the end, version 2
alias.u16(0)                                           // a file
alias.pascal(volume, size: 28)
alias.u32(fixedDate)
alias.raw(Array("H+".utf8)); alias.u16(5)              // HFS+, on an ejectable disk
alias.u32(0xffff_ffff)                                 // no folder number
alias.pascal(pictureName, size: 64)
alias.u32(0xffff_ffff)                                 // no file number
alias.u32(fixedDate)
alias.raw([UInt8](repeating: 0, count: 8))             // no type, no creator
alias.u16(0xffff); alias.u16(0xffff)                   // no levels counted to a common folder
alias.raw([UInt8](repeating: 0, count: 16))            // volume attributes, file system and reserved bytes
// The same place in the forms the different readers look for: the old path with colons, the two names in UTF-16, and
// the paths inside the volume and to where it's mounted.
var exactDate = Bytes(); exactDate.u32(fixedDate >> 16); exactDate.u32(fixedDate << 16)
alias.tag(16, Array(exactDate.data)); alias.tag(17, Array(exactDate.data))
alias.tag(2, Array("\(volume):.background:\(pictureName)".utf8))
var name = Bytes(); name.u16(UInt16(pictureName.utf16.count)); name.utf16(pictureName)
alias.tag(14, Array(name.data))
var volumeName = Bytes(); volumeName.u16(UInt16(volume.utf16.count)); volumeName.utf16(volume)
alias.tag(15, Array(volumeName.data))
alias.tag(18, Array("/.background/\(pictureName)".utf8))
alias.tag(19, Array("/Volumes/\(volume)".utf8))
alias.u16(0xffff); alias.u16(0)
alias.data[4] = UInt8(alias.data.count >> 8); alias.data[5] = UInt8(alias.data.count & 0xff)

func plist(_ object: [String: Any]) -> Data {
    guard let data = try? PropertyListSerialization.data(fromPropertyList: object, format: .binary, options: 0) else {
        fail("The view settings could not be encoded")
    }
    return data
}
// 560 points from the left puts the window in the middle of a screen 1440 points wide, common on laptops
let windowSettings: [String: Any] = [
    "WindowBounds": "{{560, 120}, {\(Int(window.width)), \(Int(window.height))}}", "ShowToolbar": false, "ShowSidebar": false,
    "ShowStatusBar": false, "ShowPathbar": false, "ShowTabView": false, "ContainerShowSidebar": false,
    "PreviewPaneVisibility": false, "SidebarWidth": 180,
]
let iconSettings: [String: Any] = [
    "viewOptionsVersion": 1, "backgroundType": 2, "backgroundImageAlias": alias.data, "arrangeBy": "none",
    "iconSize": iconSize, "textSize": textSize, "labelOnBottom": true, "showIconPreview": true, "showItemInfo": false,
    "gridSpacing": 100.0, "gridOffsetX": 0.0, "gridOffsetY": 0.0,
    "backgroundColorRed": 1.0, "backgroundColorGreen": 1.0, "backgroundColorBlue": 1.0,
]
// After the position come the 2 numbers Finder itself writes there
func position(_ point: CGPoint) -> Data {
    var bytes = Bytes()
    bytes.u32(UInt32(point.x)); bytes.u32(UInt32(point.y)); bytes.u32(0xffff_ffff); bytes.u32(0xffff_0000)
    return bytes.data
}
var one = Bytes(); one.u32(1)
// The view of the folder itself goes under the name ".": its window, its icon view settings, and icons as the view
var records: [(name: String, code: String, type: String, value: Data)] = [
    (".", "bwsp", "blob", plist(windowSettings)), (".", "icvp", "blob", plist(iconSettings)),
    (".", "icvl", "type", Data("icnv".utf8)), (".", "vSrn", "long", one.data),
    (appName, "Iloc", "blob", position(app)), (linkName, "Iloc", "blob", position(applications)),
]
// Finder looks the records up in order: by name regardless of case, then by code
records.sort { ($0.name.lowercased(), $0.code) < ($1.name.lowercased(), $1.code) }

var node = Bytes(); node.u32(0); node.u32(UInt32(records.count))    // a leaf, with no child nodes
for record in records {
    node.u32(UInt32(record.name.utf16.count)); node.utf16(record.name)
    node.raw(Array(record.code.utf8)); node.raw(Array(record.type.utf8))
    if record.type == "blob" { node.u32(UInt32(record.value.count)) }
    node.raw(Array(record.value))
}
guard node.data.count <= 4096 else { fail("The layout does not fit in one node") }

/*
 * The file is a buddy allocator: space split into halves, and halves of
 * halves, each at an offset that's a multiple of its size. After 4 bytes come
 * a header of 32 bytes, the description of the records at 32 (32 bytes), the
 * allocator's own block at 2048 (2048 bytes) and the node at 4096 (4096
 * bytes). The halves left over, in a space of 2 GB, are listed as free by
 * their size.
 */
var allocator = Bytes()
allocator.u32(3); allocator.u32(0)
// Each block by its offset, with the power of 2 of its size in the low bits
for block in [UInt32(2048 | 11), UInt32(32 | 5), UInt32(4096 | 12)] { allocator.u32(block) }
allocator.raw([UInt8](repeating: 0, count: 4 * 253))
allocator.u32(1); allocator.u8(4); allocator.raw(Array("DSDB".utf8)); allocator.u32(1)
for power in 0..<32 {
    let free = (6...10).contains(power) || (13...30).contains(power)
    allocator.u32(free ? 1 : 0)
    if free { allocator.u32(UInt32(1) << UInt32(power)) }
}
// Which node is the root, how many levels, records and nodes there are, and how large a node is
var description = Bytes()
description.u32(2); description.u32(0); description.u32(UInt32(records.count)); description.u32(1); description.u32(4096)

var file = Data(count: 4 + 8192)
func put(_ bytes: Data, at offset: Int) { file.replaceSubrange((4 + offset)..<(4 + offset + bytes.count), with: bytes) }
var header = Bytes()
header.u32(1); header.raw(Array("Bud1".utf8)); header.u32(2048); header.u32(2048); header.u32(2048)
// 16 bytes nobody has explained, the same in the files Finder writes
header.raw([0, 0, 0x10, 0x0c, 0, 0, 0, 0x87, 0, 0, 0x20, 0x0b, 0, 0, 0, 0])
file.replaceSubrange(0..<header.data.count, with: header.data)
put(description.data, at: 32)
put(allocator.data, at: 2048)
put(node.data, at: 4096)
do { try file.write(to: folder.appendingPathComponent(".DS_Store"), options: .atomic) } catch {
    fail("The layout could not be written: \(error.localizedDescription)")
}
