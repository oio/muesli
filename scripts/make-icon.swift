// Regenerates muesli's app icon set: the same shape as ora's (dark rounded
// square, one disc) with an oat-yellow disc instead of mauve, so the two
// apps can be told apart in /Applications, Login Items and permission
// dialogs when both are installed.
//
// Usage: swift scripts/make-icon.swift muesli/Assets.xcassets/AppIcon.appiconset
import AppKit

let outDir = URL(fileURLWithPath: CommandLine.arguments.dropFirst().first ?? ".")
let sizes: [(name: String, pixels: Int)] = [
    ("icon_16x16", 16), ("icon_16x16@2x", 32), ("icon_32x32", 32), ("icon_32x32@2x", 64),
    ("icon_128x128", 128), ("icon_128x128@2x", 256), ("icon_256x256", 256),
    ("icon_256x256@2x", 512), ("icon_512x512", 512), ("icon_512x512@2x", 1024),
]

func color(_ hex: UInt32) -> CGColor {
    CGColor(srgbRed: CGFloat((hex >> 16) & 0xff) / 255, green: CGFloat((hex >> 8) & 0xff) / 255,
            blue: CGFloat(hex & 0xff) / 255, alpha: 1)
}

for (name, pixels) in sizes {
    let side = CGFloat(pixels)
    let context = CGContext(data: nil, width: pixels, height: pixels, bitsPerComponent: 8,
                            bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    let square = CGRect(x: 0, y: 0, width: side, height: side)
    context.addPath(CGPath(roundedRect: square, cornerWidth: side * 0.225,
                           cornerHeight: side * 0.225, transform: nil))
    context.setFillColor(color(0x11111b))        // Catppuccin Mocha crust
    context.fillPath()
    let inset = side * 0.11
    context.setFillColor(color(0xf9e2af))        // Catppuccin Mocha yellow
    context.fillEllipse(in: square.insetBy(dx: inset, dy: inset))
    let rep = NSBitmapImageRep(cgImage: context.makeImage()!)
    let png = rep.representation(using: .png, properties: [:])!
    try png.write(to: outDir.appendingPathComponent("\(name).png"))
}
print("wrote \(sizes.count) icons to \(outDir.path)")
