import SwiftUI

@main struct Icon {
    @MainActor static func main() throws {
        let folder = URL(fileURLWithPath: CommandLine.arguments[1])
        for size in [16,32,128,256,512] {
            for scale in [1,2] {
                let w = CGFloat(size*scale)
                let picture = Artwork(index: 0)
                    .frame(width: w * 0.85, height: w * 0.85)
                    .clipShape(RoundedRectangle(cornerRadius: w * 0.2, style: .continuous))
                    .frame(width: w, height: w)
                let image = ImageRenderer(content: picture)
                let bitmap = NSBitmapImageRep(cgImage: image.cgImage!)
                let file = "icon_\(size)x\(size)" + (scale == 2 ? "@2x" : "") + ".png"
                try bitmap.representation(using: .png, properties: [:])!.write(to: folder.appendingPathComponent(file))
            }
        }
    }
}
