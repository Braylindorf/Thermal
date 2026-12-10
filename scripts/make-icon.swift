#!/usr/bin/env swift
import CoreGraphics
import CoreText
import Foundation
import ImageIO
import UniformTypeIdentifiers

// Regenerate the app icon fallback (AppIcon.icns), Icon Composer manifest (AppIcon.icon),
// and standalone logos (Support/Logo/*) from Support/AppIcon.icon/Assets/AppIcon.png.
// swift scripts/make-icon.swift [--keep-pngs <directory>] [--output <fallback.icns>]

private let grid: CGFloat = 1024
private let plate: CGFloat = 824
private let inset = (grid - plate) / 2
private let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!
private let plateColors: [UInt32] = [0xDC1828, 0x7A0614]
private let posix = Locale(identifier: "en_US_POSIX")
private let appName = "Thermal"
private let masterAssetName = "AppIcon.png"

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

private func loadArtwork(in support: URL) throws -> CGImage {
    let url = support
        .appendingPathComponent("AppIcon.icon", isDirectory: true)
        .appendingPathComponent("Assets", isDirectory: true)
        .appendingPathComponent(masterAssetName)
    guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
          let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
        throw GeneratorError("missing or unreadable master icon artwork at \(url.path)")
    }
    guard image.width == image.height, image.width >= Int(grid) else {
        throw GeneratorError("expected square master artwork >= \(Int(grid))px, got \(image.width)x\(image.height)")
    }
    return image
}

// Match the inset and continuous shoulders of the standard macOS app icon plate.
// Icon Composer applies the native mask to its own full-bleed artwork at render time.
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

private func fitted(_ path: CGPath, in rect: CGRect) -> CGPath {
    let bounds = path.boundingBoxOfPath
    let scale = min(rect.width / bounds.width, rect.height / bounds.height)
    var transform = CGAffineTransform(translationX: rect.midX, y: rect.midY)
        .scaledBy(x: scale, y: scale).translatedBy(x: -bounds.midX, y: -bounds.midY)
    return path.copy(using: &transform)!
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

private func drawImage(_ image: CGImage, in rect: CGRect, context: CGContext) {
    context.saveGState()
    context.interpolationQuality = .high
    context.translateBy(x: rect.minX, y: rect.maxY)
    context.scaleBy(x: 1, y: -1)
    context.draw(image, in: CGRect(origin: .zero, size: rect.size))
    context.restoreGState()
}

private func drawSquircleIcon(_ artwork: CGImage, in rect: CGRect, context: CGContext) {
    let mask = fitted(fallbackPlate(), in: rect)
    context.saveGState()
    context.addPath(mask)
    context.clip()
    drawImage(artwork, in: rect, context: context)
    context.restoreGState()
}

private func appIcon(_ artwork: CGImage, at pixels: Int) -> CGImage {
    let scale = CGFloat(pixels) / grid
    return raster(CGSize(width: grid, height: grid), scale: scale) { context in
        drawSquircleIcon(artwork, in: CGRect(x: inset, y: inset, width: plate, height: plate), context: context)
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

private func makeFallback(_ artwork: CGImage, options: Options) throws {
    // Five standard point sizes with 1x and 2x renditions. The small 1x
    // renditions use ARGB and the rest use PNG.
    let representations = [
        ("ic04", 16), ("ic11", 32), ("ic05", 32), ("ic12", 64),
        ("ic07", 128), ("ic13", 256), ("ic08", 256), ("ic14", 512),
        ("ic09", 512), ("ic10", 1024),
    ]
    let sizes = Set(representations.map { $0.1 }).sorted()
    let images = Dictionary(uniqueKeysWithValues: sizes.map { ($0, appIcon(artwork, at: $0)) })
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
    let definition = """
    {
      "fill": {
        "linear-gradient": ["\(composerColor(plateColors[0]))", "\(composerColor(plateColors[1]))"]
      },
      "groups": [
        {
          "name": "Thermal",
          "layers": [
            {"name": "Thermal", "image-name": "\(masterAssetName)", "position": {"scale": 1, "translation-in-points": [0, 0]}}
          ],
          "shadow": {"kind": "none", "opacity": 0},
          "specular": true,
          "translucency": {"enabled": false, "value": 0}
        }
      ],
      "supported-platforms": {"squares": ["macOS"]}
    }

    """
    try definition.write(to: composer.appendingPathComponent("icon.json"), atomically: true, encoding: .utf8)
}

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

private func makeLogos(_ artwork: CGImage, in support: URL) throws {
    let logos = support.appendingPathComponent("Logo", isDirectory: true)
    let files = FileManager.default
    try files.createDirectory(at: logos, withIntermediateDirectories: true)

    let standalone = raster(CGSize(width: 256, height: 256), scale: 2) { context in
        drawSquircleIcon(artwork, in: CGRect(x: 16, y: 16, width: 224, height: 224), context: context)
    }
    try writePNG(standalone, to: logos.appendingPathComponent("icon.png"))

    let wordmark = try wordmarkOutline()
    let textBounds = wordmark.boundingBoxOfPath
    let placedText = fitted(wordmark, in: CGRect(x: 124, y: 60 - textBounds.height / 2,
                                                 width: textBounds.width, height: textBounds.height))
    let lockupSize = CGSize(width: ceil(124 + textBounds.width + 20), height: 120)
    let palettes: [(surface: String, text: UInt32)] = [
        ("light", 0x1D1A1B),
        ("dark", 0xF7F5F5),
    ]

    for palette in palettes {
        let png = raster(lockupSize, scale: 2) { context in
            drawSquircleIcon(artwork, in: CGRect(x: 16, y: 16, width: 88, height: 88), context: context)
            context.setFillColor(color(palette.text))
            context.addPath(placedText)
            context.fillPath()
        }
        try writePNG(png, to: logos.appendingPathComponent("lockup-on-\(palette.surface).png"))
    }
}

do {
    let options = try Options()
    let artwork = try loadArtwork(in: options.support)
    try makeFallback(artwork, options: options)
    try makeComposerIcon(in: options.support)
    try makeLogos(artwork, in: options.support)
    print("Wrote \(options.fallback.path), Support/AppIcon.icon, and Support/Logo")
} catch {
    let message = "make-icon: \(error.localizedDescription)\n"
    FileHandle.standardError.write(Data(message.utf8))
    exit(1)
}
