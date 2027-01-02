// Gives a disk image's folder its look: the Retina background, and the .DS_Store that has Finder open it as a 640×400
// window with both icons in place. Written here rather than by scripting Finder, which needs a desktop session and can
// hang on a CI runner. Used by build-dmg.sh.
//   swift scripts/dmg-layout.swift <folder> <volume name>
import AppKit

/// Points, with the origin at the top left, as Finder counts them.
enum Layout {
    static let size = CGSize(width: 640, height: 400)
    /// Finder counts it in. Taller on newer versions of macOS, which then cut off a sliver of the bottom.
    static let titleBar: CGFloat = 28
    static let iconSize: CGFloat = 128
    static let app = CGPoint(x: 180, y: 195)
    static let applications = CGPoint(x: 460, y: 195)
    /// Above the icons: whoever has Finder's path and status bars on loses the bottom of the window to them.
    static let captionBaseline: CGFloat = 80
    static let caption = "Drag Renn to Applications"
    static let background = ".background/background.png"
    /// Out of the window for whoever has Finder show hidden files.
    static let hidden = [".background", ".DS_Store", ".fseventsd", ".VolumeIcon.icns"]
}

// MARK: - Background

func color(_ hex: Int, _ alpha: CGFloat = 1) -> CGColor {
    let parts = [16, 8, 0].map { CGFloat(hex >> $0 & 0xFF) / 255 }
    return CGColor(srgbRed: parts[0], green: parts[1], blue: parts[2], alpha: alpha)
}

func drawBackground(scale: CGFloat) -> Data {
    let (size, space) = (Layout.size, CGColorSpace(name: CGColorSpace.sRGB)!)
    let context = CGContext(
        data: nil, width: Int(size.width * scale), height: Int(size.height * scale), bitsPerComponent: 8, bytesPerRow: 0,
        space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
    )!
    context.scaleBy(x: scale, y: scale)
    context.translateBy(x: 0, y: size.height)
    context.scaleBy(x: 1, y: -1)

    context.setFillColor(color(0xF7F7F5))
    context.fill(CGRect(origin: .zero, size: size))

    // Lit from above, like every surface in Renn.
    let light = CGGradient(colorsSpace: space, colors: [color(0xFFFFFF), color(0xFFFFFF, 0)] as CFArray, locations: nil)!
    context.drawLinearGradient(light, start: .zero, end: CGPoint(x: 0, y: 150), options: [])
    let shade = CGGradient(colorsSpace: space, colors: [color(0x1B1A17, 0), color(0x1B1A17, 0.03)] as CFArray, locations: nil)!
    context.drawLinearGradient(shade, start: CGPoint(x: 0, y: 250), end: CGPoint(x: 0, y: size.height), options: [])
    context.setFillColor(color(0x1B1A17, 0.07))
    context.fill(CGRect(x: 0, y: 0, width: size.width, height: 1 / scale))

    // From one icon to the other, with the same air at both ends.
    let (start, end, middle) = (Layout.app.x + 100, Layout.applications.x - 100, Layout.app.y)
    context.setStrokeColor(color(0x171717, 0.34))
    context.setLineWidth(2)
    context.setLineCap(.round)
    context.setLineJoin(.round)
    context.move(to: CGPoint(x: start, y: middle))
    context.addLine(to: CGPoint(x: end, y: middle))
    context.move(to: CGPoint(x: end - 8, y: middle - 8))
    context.addLine(to: CGPoint(x: end, y: middle))
    context.addLine(to: CGPoint(x: end - 8, y: middle + 8))
    context.strokePath()

    let caption = CTLineCreateWithAttributedString(NSAttributedString(string: Layout.caption, attributes: [
        .font: NSFont.systemFont(ofSize: 15, weight: .medium),
        .foregroundColor: NSColor(cgColor: color(0x62626B))!,
    ]))
    context.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
    context.textPosition = CGPoint(
        x: (size.width - CTLineGetTypographicBounds(caption, nil, nil, nil)) / 2, y: Layout.captionBaseline
    )
    CTLineDraw(caption, context)

    let image = NSBitmapImageRep(cgImage: context.makeImage()!)
    // Points, not pixels: what tells Finder this is a 2× image.
    image.size = size
    return image.representation(using: .png, properties: [:])!
}

// MARK: - .DS_Store

extension Data {
    /// Big-endian, like everything in these formats.
    mutating func append<Number: FixedWidthInteger>(_ value: Number) {
        Swift.withUnsafeBytes(of: value.bigEndian) { append(contentsOf: $0) }
    }

    mutating func append(ascii text: String) { append(contentsOf: Array(text.utf8)) }

    mutating func append(utf16 text: String) { for unit in text.utf16 { append(unit) } }

    mutating func pad(to length: Int) { append(Data(count: length - count)) }
}

/// Points Finder at the background. It looks for the volume by name and the file by path, so neither has to exist yet.
func backgroundAlias(volume: String) -> Data {
    let name = (Layout.background as NSString).lastPathComponent
    func pascal(_ text: String, _ length: Int) -> Data {
        var data = Data([UInt8(text.utf8.count)])
        data.append(ascii: text)
        data.pad(to: length)
        return data
    }
    func tag(_ kind: Int16, _ value: Data) -> Data {
        var data = Data()
        data.append(kind)
        data.append(Int16(value.count))
        data.append(value)
        if value.count % 2 == 1 { data.append(0 as UInt8) }
        return data
    }
    func unicode(_ text: String) -> Data {
        var data = Data()
        data.append(Int16(text.utf16.count))
        data.append(utf16: text)
        return data
    }

    var body = Data()
    body.append(2 as Int16) // version
    body.append(0 as Int16) // a file
    body.append(pascal(volume, 28))
    body.append(0 as UInt32) // the volume's date
    body.append(ascii: "H+")
    body.append(5 as Int16) // an ejectable disk
    body.append(0 as UInt32) // the folder's number
    body.append(pascal(name, 64))
    body.append(Data(count: 16)) // the file's number, date, creator and type
    body.append(-1 as Int16)
    body.append(-1 as Int16)
    body.append(Data(count: 16)) // the volume's flags and file system
    body.append(tag(0, Data(".background".utf8)))
    body.append(tag(14, unicode(name)))
    body.append(tag(15, unicode(volume)))
    body.append(tag(18, Data("/\(Layout.background)".utf8)))
    body.append(tag(19, Data("/Volumes/\(volume)".utf8)))
    body.append(-1 as Int16)
    body.append(0 as Int16)

    var alias = Data(count: 4)
    alias.append(Int16(body.count + 6))
    alias.append(body)
    return alias
}

func directoryStore(volume: String) throws -> Data {
    func plist(_ values: [String: Any]) throws -> Data {
        try PropertyListSerialization.data(fromPropertyList: values, format: .binary, options: 0)
    }
    func record(_ file: String, _ code: String, _ type: String, _ value: Data) -> Data {
        var data = Data()
        data.append(UInt32(file.utf16.count))
        data.append(utf16: file)
        data.append(ascii: code + type)
        data.append(value)
        return data
    }
    func blob(_ file: String, _ code: String, _ value: Data) -> Data {
        var data = Data()
        data.append(UInt32(value.count))
        data.append(value)
        return record(file, code, "blob", data)
    }
    func location(_ file: String, _ point: CGPoint) -> Data {
        var data = Data()
        data.append(UInt32(point.x))
        data.append(UInt32(point.y))
        data.append(0xFFFF_FFFF as UInt32)
        data.append(0xFFFF_0000 as UInt32)
        return blob(file, "Iloc", data)
    }

    // Finder looks records up by file name, so they are in order.
    let records = [
        blob(".", "bwsp", try plist([
            "WindowBounds": "{{240, 240}, {\(Int(Layout.size.width)), \(Int(Layout.size.height + Layout.titleBar))}}",
            "ShowSidebar": false, "ContainerShowSidebar": false, "SidebarWidth": 0, "ShowToolbar": false, "ShowTabView": false,
            "ShowStatusBar": false, "ShowPathbar": false, "PreviewPaneVisibility": false,
        ])),
        blob(".", "icvp", try plist([
            "viewOptionsVersion": 1, "backgroundType": 2, "backgroundImageAlias": backgroundAlias(volume: volume),
            "backgroundColorRed": 0.969, "backgroundColorGreen": 0.969, "backgroundColorBlue": 0.961,
            "iconSize": Double(Layout.iconSize), "textSize": 13.0, "gridSpacing": 100.0, "gridOffsetX": 0.0, "gridOffsetY": 0.0,
            "arrangeBy": "none", "labelOnBottom": true, "showIconPreview": true, "showItemInfo": false,
            "scrollPositionX": 0.0, "scrollPositionY": 0.0,
        ])),
        record(".", "vSrn", "long", Data([0, 0, 0, 1])),
    ] + Layout.hidden.map { location($0, CGPoint(x: Layout.app.x, y: 900)) } + [
        location("Applications", Layout.applications),
        location("Renn.app", Layout.app),
    ]

    var leaf = Data()
    leaf.append(0 as UInt32)
    leaf.append(UInt32(records.count))
    records.forEach { leaf.append($0) }
    precondition(leaf.count <= 4096, "The records need a second block")

    var tree = Data()
    for value: UInt32 in [2, 0, UInt32(records.count), 1, 4096] { tree.append(value) }

    // Blocks are named by their offset, whose low bits hold the logarithm of their size.
    let blocks: [UInt32] = [2048 | 11, 32 | 5, 4096 | 12]
    var root = Data()
    root.append(UInt32(blocks.count))
    root.append(0 as UInt32)
    blocks.forEach { root.append($0) }
    root.pad(to: 8 + 256 * 4)
    root.append(1 as UInt32)
    root.append(4 as UInt8)
    root.append(ascii: "DSDB")
    root.append(1 as UInt32)
    for power in 0..<32 {
        // Everything else is free, in powers of two.
        let isFree = (6...10).contains(power) || (13...30).contains(power)
        root.append((isFree ? 1 : 0) as UInt32)
        if isFree { root.append(1 << power as UInt32) }
    }

    // Offsets count from after the first four bytes.
    var file = Data()
    file.append(1 as UInt32)
    file.append(ascii: "Bud1")
    for value in [2048, UInt32(root.count), 2048] { file.append(value) }
    file.append(contentsOf: [0, 0, 0x10, 0x0C, 0, 0, 0, 0x87, 0, 0, 0x20, 0x0B, 0, 0, 0, 0] as [UInt8])
    file.append(tree)
    file.pad(to: 4 + 2048)
    file.append(root)
    file.pad(to: 4 + 4096)
    file.append(leaf)
    file.pad(to: 4 + 8192)
    return file
}

// MARK: - Main

guard CommandLine.arguments.count == 3 else {
    FileHandle.standardError.write(Data("usage: dmg-layout.swift <folder> <volume name>\n".utf8))
    exit(64)
}
let folder = URL(filePath: CommandLine.arguments[1], directoryHint: .isDirectory)
let background = folder.appending(path: Layout.background)
try FileManager.default.createDirectory(at: background.deletingLastPathComponent(), withIntermediateDirectories: true)
try drawBackground(scale: 2).write(to: background)
try directoryStore(volume: CommandLine.arguments[2]).write(to: folder.appending(path: ".DS_Store"))
