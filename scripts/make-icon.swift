#!/usr/bin/env swift
import CoreGraphics
import CoreText
import Foundation
import ImageIO
import UniformTypeIdentifiers

// Regenerate the app icon, its pre-Liquid Glass fallback, and the standalone logos.
// swift scripts/make-icon.swift [--keep-pngs <directory>] [--output <fallback.icns>]

private let grid: CGFloat = 1024
private let plate: CGFloat = 824
private let inset = (grid - plate) / 2
private let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!
private let plateColors: [UInt32] = [0x397F6C, 0x153D35]
private let fanColors: [UInt32] = [0xF0FBF6, 0xAFDBC9]
private let posix = Locale(identifier: "en_US_POSIX")

private struct Options {
    let support: URL
    var fallback: URL
    var previews: URL?

    init() throws {
        let script = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL
        support = script.deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Support", isDirectory: true)
        fallback = support.appendingPathComponent("AppIcon.icns")

        var args = CommandLine.arguments.dropFirst().makeIterator()
        while let flag = args.next() {
            switch flag {
            case "--keep-pngs", "--output":
                guard let path = args.next(), !path.isEmpty, !path.hasPrefix("--") else {
                    throw GeneratorError("\(flag) requires a path")
                }
                if flag == "--keep-pngs" {
                    previews = URL(fileURLWithPath: path, isDirectory: true)
                } else {
                    fallback = URL(fileURLWithPath: path)
                }
            default:
                throw GeneratorError("unknown argument \(flag)")
            }
        }
    }
}

private struct GeneratorError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

private func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: x, y: y) }

private func channels(_ hex: UInt32) -> [CGFloat] {
    [hex >> 16 & 255, hex >> 8 & 255, hex & 255].map { CGFloat($0) / 255 }
}

private func color(_ hex: UInt32, alpha: CGFloat = 1) -> CGColor {
    CGColor(colorSpace: sRGB, components: channels(hex) + [alpha])!
}

private func composerColor(_ hex: UInt32) -> String {
    let components = (channels(hex) + [1]).map { String(format: "%.5f", locale: posix, Double($0)) }
    return "extended-srgb:" + components.joined(separator: ",")
}

private func gradient(_ context: CGContext, _ colors: [UInt32], from start: CGPoint, to end: CGPoint) {
    let fill = CGGradient(colorsSpace: sRGB, colors: colors.map { color($0) } as CFArray, locations: nil)!
    context.drawLinearGradient(fill, start: start, end: end,
                               options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
}

// One continuous outline. Each swept blade leads into the next through the same
// rounded valley, leaving three open channels visible at menu-sized scales.
private func fanOutline() -> CGPath {
    let outline = CGMutablePath()
    let bladeRoot = point(-53, -66)
    let center = point(512, 520)
    func rotation(_ blade: Int) -> CGAffineTransform {
        CGAffineTransform(translationX: center.x, y: center.y)
            .rotated(by: (.pi / 18) + CGFloat(blade) * (2 * .pi / 3))
    }

    outline.move(to: bladeRoot.applying(rotation(0)))
    for blade in 0..<3 {
        let transform = rotation(blade)
        func curve(_ end: CGPoint, _ first: CGPoint, _ second: CGPoint) {
            outline.addCurve(to: end.applying(transform),
                             control1: first.applying(transform), control2: second.applying(transform))
        }

        curve(point(-135, -187), point(-57, -102), point(-106, -140))
        curve(point(-71, -306), point(-172, -247), point(-134, -289))
        curve(point(120, -278), point(-8, -326), point(85, -317))
        curve(point(79, -132), point(158, -235), point(109, -174))
        let next = rotation((blade + 1) % 3)
        outline.addCurve(to: bladeRoot.applying(next),
                         control1: point(46, -86).applying(transform),
                         control2: point(-49, -30).applying(next))
    }
    outline.closeSubpath()
    return outline
}

private let fan = fanOutline()

// Match the inset and continuous shoulders of the sibling ICNS. Icon Composer
// applies the native mask to its own full-bleed background at render time.
private func fallbackPlate() -> CGPath {
    let path = CGMutablePath()
    let shoulder = point(650, inset)
    path.move(to: shoulder)
    for quarter in 0..<4 {
        let transform = CGAffineTransform(translationX: grid / 2, y: grid / 2)
            .rotated(by: CGFloat(quarter) * .pi / 2).translatedBy(x: -grid / 2, y: -grid / 2)
        path.addLine(to: shoulder.applying(transform))
        path.addCurve(to: point(grid - inset, 374).applying(transform),
                      control1: point(846, inset).applying(transform),
                      control2: point(grid - inset, 178).applying(transform))
    }
    path.closeSubpath()
    return path
}

private func raster(_ size: CGSize, scale: CGFloat, draw: (CGContext) -> Void) -> CGImage {
    let width = Int((size.width * scale).rounded(.up))
    let height = Int((size.height * scale).rounded(.up))
    let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                            bytesPerRow: width * 4, space: sRGB,
                            bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue |
                                CGImageAlphaInfo.premultipliedLast.rawValue)!
    context.translateBy(x: 0, y: CGFloat(height))
    context.scaleBy(x: scale, y: -scale)
    draw(context)
    return context.makeImage()!
}

private func appIcon(at pixels: Int, layered: Bool = false) -> CGImage {
    let scale = CGFloat(pixels) / grid
    return raster(CGSize(width: grid, height: grid), scale: scale) { context in
        if layered {
            // Icon Composer maps the square artwork onto the inset macOS plate.
            context.translateBy(x: grid / 2, y: grid / 2)
            context.scaleBy(x: grid / plate, y: grid / plate)
            context.translateBy(x: -grid / 2, y: -grid / 2)
        } else {
            context.saveGState()
            context.addPath(fallbackPlate())
            context.clip()
            gradient(context, plateColors, from: point(512, inset), to: point(512, grid - inset))

            if pixels >= 64 {
                context.saveGState()
                context.setShadow(offset: CGSize(width: 0, height: -9 * scale),
                                  blur: 18 * scale, color: color(0x071F18, alpha: 0.32))
                context.setFillColor(color(fanColors[1]))
                context.addPath(fan)
                context.fillPath()
                context.restoreGState()
            }
        }

        context.addPath(fan)
        context.clip()
        let bounds = fan.boundingBoxOfPath
        gradient(context, fanColors, from: point(bounds.midX, bounds.minY),
                 to: point(bounds.midX, bounds.maxY))
        if !layered { context.restoreGState() }
    }
}

private func pngData(_ image: CGImage) throws -> Data {
    let data = NSMutableData()
    guard let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else {
        throw GeneratorError("can't create a PNG destination")
    }
    CGImageDestinationAddImage(destination, image, nil)
    guard CGImageDestinationFinalize(destination) else {
        throw GeneratorError("can't encode a PNG")
    }
    return data as Data
}

private func writePNG(_ image: CGImage, to url: URL) throws {
    try pngData(image).write(to: url, options: .atomic)
}

// The 1x 16 and 32 point slots use four premultiplied ARGB planes. Writing
// their samples directly avoids the bright fringe iconutil adds at these sizes.
private func smallIconData(_ image: CGImage) throws -> Data {
    guard let pixels = image.dataProvider?.data as Data?,
          pixels.count == image.width * image.height * 4 else {
        throw GeneratorError("can't read small icon pixels")
    }
    var payload = Data("ARGB".utf8)
    for channel in [3, 0, 1, 2] {
        let plane = stride(from: channel, to: pixels.count, by: 4).map { pixels[$0] }
        // A control byte below 128 encodes a literal run of length byte + 1.
        for start in stride(from: 0, to: plane.count, by: 128) {
            let end = min(start + 128, plane.count)
            payload.append(UInt8(end - start - 1))
            payload.append(contentsOf: plane[start..<end])
        }
    }
    return payload
}

private func iconChunk(_ type: String, payload: Data) -> Data {
    var chunk = Data(type.utf8)
    var length = UInt32(payload.count + 8).bigEndian
    withUnsafeBytes(of: &length) { chunk.append(contentsOf: $0) }
    chunk.append(payload)
    return chunk
}

private func makeFallback(options: Options) throws {
    // Five standard point sizes with 1x and 2x renditions. The small 1x
    // renditions use ARGB and the rest use PNG.
    let representations = [
        ("ic04", 16), ("ic11", 32), ("ic05", 32), ("ic12", 64),
        ("ic07", 128), ("ic13", 256), ("ic08", 256), ("ic14", 512),
        ("ic09", 512), ("ic10", 1024),
    ]
    let sizes = Set(representations.map { $0.1 }).sorted()
    let images = Dictionary(uniqueKeysWithValues: sizes.map { ($0, appIcon(at: $0)) })
    let pngs = try images.mapValues(pngData)
    var payload = Data()
    for (type, pixels) in representations {
        let bytes = type == "ic04" || type == "ic05" ? try smallIconData(images[pixels]!) : pngs[pixels]!
        payload.append(iconChunk(type, payload: bytes))
    }

    let files = FileManager.default
    try files.createDirectory(at: options.fallback.deletingLastPathComponent(), withIntermediateDirectories: true)
    try iconChunk("icns", payload: payload).write(to: options.fallback, options: .atomic)

    if let previews = options.previews {
        try files.createDirectory(at: previews, withIntermediateDirectories: true)
        for (pixels, bytes) in pngs {
            try bytes.write(to: previews.appendingPathComponent("icon-\(pixels).png"), options: .atomic)
        }
    }
}

private func makeComposerIcon(in support: URL) throws {
    let composer = support.appendingPathComponent("AppIcon.icon", isDirectory: true)
    let assets = composer.appendingPathComponent("Assets", isDirectory: true)
    try FileManager.default.createDirectory(at: assets, withIntermediateDirectories: true)
    try writePNG(appIcon(at: Int(grid), layered: true), to: assets.appendingPathComponent("Fan.png"))

    let definition = """
    {
      "fill": {
        "linear-gradient": ["\(composerColor(plateColors[0]))", "\(composerColor(plateColors[1]))"]
      },
      "groups": [
        {
          "name": "Fan",
          "layers": [
            {"name": "Fan", "image-name": "Fan.png", "position": {"scale": 1, "translation-in-points": [0, 0]}}
          ],
          "shadow": {"kind": "neutral", "opacity": 0.30},
          "specular": true,
          "translucency": {"enabled": false, "value": 0}
        }
      ],
      "supported-platforms": {"squares": ["macOS"]}
    }

    """
    try definition.write(to: composer.appendingPathComponent("icon.json"), atomically: true, encoding: .utf8)
}

private func fitted(_ path: CGPath, in rect: CGRect) -> CGPath {
    let bounds = path.boundingBoxOfPath
    let scale = min(rect.width / bounds.width, rect.height / bounds.height)
    var transform = CGAffineTransform(translationX: rect.midX, y: rect.midY)
        .scaledBy(x: scale, y: scale).translatedBy(x: -bounds.midX, y: -bounds.midY)
    return path.copy(using: &transform)!
}

private let appName = "Mac Fan Control"

private func wordmarkOutline() throws -> CGPath {
    let font = CTFontCreateWithName("HelveticaNeue-Medium" as CFString, 54, nil)
    let fontKey = NSAttributedString.Key(kCTFontAttributeName as String)
    let line = CTLineCreateWithAttributedString(NSAttributedString(string: appName, attributes: [fontKey: font]))
    let outline = CGMutablePath()
    for run in CTLineGetGlyphRuns(line) as! [CTRun] {
        let count = CTRunGetGlyphCount(run)
        var glyphs = [CGGlyph](repeating: 0, count: count)
        var positions = [CGPoint](repeating: .zero, count: count)
        CTRunGetGlyphs(run, CFRange(location: 0, length: count), &glyphs)
        CTRunGetPositions(run, CFRange(location: 0, length: count), &positions)
        for (glyph, position) in zip(glyphs, positions) {
            // Spaces have no outline. Core Text's positions retain their advance and kerning.
            var transform = CGAffineTransform(translationX: position.x, y: -position.y).scaledBy(x: 1, y: -1)
            if let path = CTFontCreatePathForGlyph(font, glyph, &transform) {
                outline.addPath(path)
            }
        }
    }
    guard !outline.isEmpty else { throw GeneratorError("can't outline the wordmark") }
    return outline
}

private func svgPath(_ path: CGPath) -> String {
    var commands: [String] = []
    func coordinates(_ point: CGPoint) -> String {
        String(format: "%.2f %.2f", locale: posix, Double(point.x), Double(point.y))
    }
    path.applyWithBlock { pointer in
        let element = pointer.pointee
        let points = element.points
        switch element.type {
        case .moveToPoint: commands.append("M " + coordinates(points[0]))
        case .addLineToPoint: commands.append("L " + coordinates(points[0]))
        case .addQuadCurveToPoint: commands.append("Q " + (0..<2).map { coordinates(points[$0]) }.joined(separator: " "))
        case .addCurveToPoint: commands.append("C " + (0..<3).map { coordinates(points[$0]) }.joined(separator: " "))
        case .closeSubpath: commands.append("Z")
        @unknown default: fatalError("Unsupported path element")
        }
    }
    return commands.joined(separator: " ")
}

private func makeLogos(in support: URL) throws {
    let logos = support.appendingPathComponent("Logo", isDirectory: true)
    try FileManager.default.createDirectory(at: logos, withIntermediateDirectories: true)

    let standalone = fitted(fan, in: CGRect(x: 22, y: 22, width: 212, height: 212))
    let lockup = fitted(fan, in: CGRect(x: 16, y: 16, width: 88, height: 88))
    let wordmark = try wordmarkOutline()
    let textBounds = wordmark.boundingBoxOfPath
    let placedText = fitted(wordmark, in: CGRect(x: 128, y: 60 - textBounds.height / 2,
                                                 width: textBounds.width, height: textBounds.height))
    let designs: [(name: String, width: Int, height: Int, mark: CGPath, text: CGPath?)] = [
        ("mark", 256, 256, standalone, nil),
        ("lockup", Int(ceil(128 + textBounds.width + 20)), 120, lockup, placedText),
    ]
    let palettes: [(surface: String, mark: UInt32, text: UInt32)] = [
        ("light", 0x24594C, 0x162D27),
        ("dark", 0xC3EBDD, 0xF1FAF6),
    ]

    for design in designs {
        for palette in palettes {
            let name = "\(design.name)-on-\(palette.surface)"
            func svgElement(_ path: CGPath, fill: UInt32) -> String {
                "  <path fill=\"#\(String(format: "%06X", fill))\" d=\"\(svgPath(path))\"/>\n"
            }
            let svg = """
            <svg xmlns="http://www.w3.org/2000/svg" width="\(design.width)" height="\(design.height)" viewBox="0 0 \(design.width) \(design.height)" role="img" aria-labelledby="title">
              <title id="title">\(appName)</title>
            \(svgElement(design.mark, fill: palette.mark))\(design.text.map { svgElement($0, fill: palette.text) } ?? "")</svg>

            """
            try svg.write(to: logos.appendingPathComponent(name + ".svg"), atomically: true, encoding: .utf8)

            let size = CGSize(width: design.width, height: design.height)
            let png = raster(size, scale: 2) { context in
                context.setFillColor(color(palette.mark))
                context.addPath(design.mark)
                context.fillPath()
                if let text = design.text {
                    context.setFillColor(color(palette.text))
                    context.addPath(text)
                    context.fillPath()
                }
            }
            try writePNG(png, to: logos.appendingPathComponent(name + ".png"))
        }
    }
}

do {
    let options = try Options()
    try makeFallback(options: options)
    try makeComposerIcon(in: options.support)
    try makeLogos(in: options.support)
    print("Wrote \(options.fallback.path), Support/AppIcon.icon, and Support/Logo")
} catch {
    let message = "make-icon: \(error.localizedDescription)\n"
    FileHandle.standardError.write(Data(message.utf8))
    exit(1)
}
