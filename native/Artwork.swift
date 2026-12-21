import SwiftUI
import ImageIO

struct Artwork: View {
    let index: Int
    var thumbnail = false

    var body: some View {
        if let cover = Self.image(for: index, thumbnail: thumbnail) {
            Image(decorative: cover, scale: 3)
                .resizable()
                .interpolation(.high)
        } else {
            Color.secondary.opacity(0.12)
        }
    }

    // Keep decoded art out of the player's progress updates. The library uses
    // a smaller decode so scrolling never loads a full-size album per row.
    private static let cache: NSCache<NSNumber, CGImage> = {
        let images = NSCache<NSNumber, CGImage>()
        images.totalCostLimit = 16 * 1024 * 1024
        return images
    }()

    static func image(for index: Int, thumbnail: Bool) -> CGImage? {
        let key = NSNumber(value: thumbnail ? ~index : index)
        if let cached = cache.object(forKey: key) { return cached }
        let cover = illustration(for: index, thumbnail: thumbnail) ?? landscape(for: index)
        if let cover {
            cache.setObject(cover, forKey: key, cost: cover.bytesPerRow * cover.height)
        }
        return cover
    }

    private static func illustration(for index: Int, thumbnail: Bool) -> CGImage? {
        let name = String(format: "%02d", index)
        guard let url = Bundle.main.url(forResource: name, withExtension: "jpg", subdirectory: "Covers"),
              let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: thumbnail ? 96 : 512
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }

    private static let palettes: [[Int]] = [
        [0xf3d9b6, 0xffe7be, 0xef623c, 0xebae6a, 0x738686, 0x365566, 0x1b394d, 0xffdea0],
        [0xa9c4ce, 0xffe2b7, 0xfff0c7, 0xe8a568, 0x96a294, 0x467672, 0x21515a, 0xf7ddaa],
        [0x1f3957, 0x9898b2, 0xfcf8df, 0xb38b94, 0x696a87, 0x3a455f, 0x17253d, 0xeadacb],
        [0xe7aca5, 0xffdfb0, 0xffe8c0, 0xdb7961, 0xae6670, 0x774561, 0x422945, 0xffd6a5],
        [0xa0bcb6, 0xf7efc7, 0xfff5d4, 0xc6ae72, 0x6f9984, 0x346a63, 0x153e43, 0xfbe8ae],
        [0xa1b4da, 0xf1dadd, 0xef8177, 0xc29aaf, 0x6d799a, 0x414f7d, 0x253153, 0xf8cbab]
    ]

    // The app icon is drawn at build time, before the bundled paintings exist.
    private static func landscape(for index: Int) -> CGImage? {
        let variant = Int(index.magnitude % 12)
        let style = variant % palettes.count
        let size = 660
        let side = Double(size)
        let layout = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let c = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8,
                                bytesPerRow: size * 4, space: space, bitmapInfo: layout) else { return nil }
        c.translateBy(x: 0, y: side)
        c.scaleBy(x: 1, y: -1)
        let p = palettes[style].map { hex in
            CGColor(srgbRed: CGFloat(hex >> 16) / 255, green: CGFloat((hex >> 8) & 255) / 255,
                    blue: CGFloat(hex & 255) / 255, alpha: 1)
        }
        var seed = UInt32(truncatingIfNeeded: index) &* 531 &+ 21971
        func random() -> Double {
            seed = seed &* 1664525 &+ 1013904223
            return Double(seed) / 4294967296
        }
        func gradient(_ colors: [CGColor], _ stops: [CGFloat], from: Double, to: Double) {
            guard let g = CGGradient(colorsSpace: space, colors: colors as CFArray, locations: stops) else { return }
            c.drawLinearGradient(g, start: CGPoint(x: 0, y: from), end: CGPoint(x: 0, y: to),
                                 options: [.drawsAfterEndLocation])
        }

        gradient([p[0], p[1]], [0, 1], from: 0, to: side * 0.62)
        let sx = [394.0, 275, 360, 300, 390, 265][style]
        let sy = [243.0, 198, 145, 246, 214, 253][style]
        let radius = [91.0, 59, 38, 110, 70, 85][style]
        c.setFillColor(p[2])
        c.fillEllipse(in: CGRect(x: sx - radius, y: sy - radius, width: 2 * radius, height: 2 * radius))

        for layer in 0..<4 {
            c.setFillColor(p[3 + layer])
            c.move(to: CGPoint(x: 0, y: side))
            let k = Double(layer)
            var noise = 0.0
            for pixel in 0...size {
                noise = noise * 0.96 + 2 * (random() - 0.5)
                let t = Double(pixel) / side
                let distance = layer.isMultiple(of: 2) ? t : 1 - t
                var height = 327 + k * 28 - 156 * pow(distance, 2.7)
                height += sin(t * 13.7 + Double(variant) * 0.7 + k * 4.6) * 14
                height += sin(t * 25 + Double(variant) * 1.8 + k * 3.5) * 7 + noise
                c.addLine(to: CGPoint(x: Double(pixel), y: min(412, height)))
            }
            c.addLine(to: CGPoint(x: side, y: side))
            c.fillPath()
        }

        gradient([p[4], p[5], p[6]], [0, 0.55, 1], from: 398, to: side)
        for _ in 0..<2200 {
            let y = random() * 270, x = random() * side
            c.setFillColor(p[4 + Int(random() * 3)])
            c.setAlpha(0.22 + random() * 0.5)
            c.fill(CGRect(x: x, y: 398 + y, width: 3 + random() * (y * 0.18 + 12), height: 0.8 + random() * 2))
        }
        for _ in 0..<400 {
            let y = pow(random(), 1.6) * 250
            let x = sx + (random() + random() - 1) * (93 + y * 0.29)
            c.setFillColor(random() > 0.4 ? p[7] : p[3])
            c.setAlpha((1 - y / 275) * random())
            c.fill(CGRect(x: x - 10, y: 398 + y, width: random() * 40 + 2, height: 1.1 + random() * 2.5))
        }

        c.setAlpha(1)
        c.setStrokeColor(p[6])
        c.setLineWidth(2.2)
        c.setLineCap(.round)
        let birds: [(Double, Double, Double)] = [(178, 202, 14), (204, 185, 9), (233, 198, 7)]
        for (x, y, wing) in birds {
            c.saveGState()
            c.translateBy(x: x + Double(variant) * 6, y: y - Double(variant) * 12)
            c.rotate(by: -0.13)
            c.move(to: CGPoint(x: -wing, y: -wing * 0.35))
            c.addQuadCurve(to: CGPoint(x: 0, y: wing * 0.22), control: CGPoint(x: -wing * 0.4, y: -wing * 0.3))
            c.addQuadCurve(to: CGPoint(x: wing, y: -wing * 0.42), control: CGPoint(x: wing * 0.3, y: -wing * 0.45))
            c.strokePath()
            c.restoreGState()
        }

        // Vary luminance equally across RGB for paper grain, keeping alpha intact.
        c.flush()
        if let rgba = c.data?.assumingMemoryBound(to: UInt8.self) {
            for i in stride(from: 0, to: size * size * 4, by: 4) {
                let grain = Int(((random() + random() - 1) * 34).rounded())
                for j in i..<(i + 3) { rgba[j] = UInt8(clamping: Int(rgba[j]) + grain) }
            }
        }
        return c.makeImage()
    }
}
