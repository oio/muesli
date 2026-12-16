import AppKit

/// The menu bar icon: a spoon (SF Symbols has none), drawn as a template image
/// so it follows the menu bar's light and dark appearance. While a meeting is
/// active, a dot sits in the free corner, like a recording light.
enum StatusIcon {
    static let size = NSSize(width: 18, height: 18)

    static func image(recording: Bool) -> NSImage {
        let image = NSImage(size: size, flipped: false) { _ in
            NSColor.black.setFill()
            for part in spoonParts() { part.fill() }
            if recording {
                NSBezierPath(ovalIn: NSRect(x: 12.0, y: 12.0, width: 5.5, height: 5.5)).fill()
            }
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = recording ? "muesli, recording" : "muesli"
        return image
    }

    /// A spoon lying from bottom right (handle) to top left (bowl), leaving the top right free.
    /// Bowl and handle are filled one by one, so their overlap leaves no seam.
    static func spoonParts() -> [NSBezierPath] {
        // Bowl: an oval at the top.
        let bowl = NSBezierPath(ovalIn: NSRect(x: -3.4, y: 2.4, width: 6.8, height: 9.0))
        // Neck and handle: narrow at the bowl, a little wider at the end.
        let handle = NSBezierPath()
        handle.move(to: NSPoint(x: -0.75, y: 2.8))
        handle.line(to: NSPoint(x: 0.75, y: 2.8))
        handle.line(to: NSPoint(x: 1.15, y: -7.4))
        handle.appendArc(withCenter: NSPoint(x: 0, y: -7.4), radius: 1.15, startAngle: 0, endAngle: 180, clockwise: true)
        handle.close()
        var transform = AffineTransform()
        transform.translate(x: 9.4, y: 8.2)
        transform.rotate(byDegrees: 40)
        for part in [bowl, handle] { part.transform(using: transform) }
        return [bowl, handle]
    }
}
