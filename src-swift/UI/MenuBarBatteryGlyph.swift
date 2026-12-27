import AppKit

/// Vector-drawn macOS menu-bar battery glyph showing live charge level and
/// charging/low-battery cues at crisp Retina resolution.
///
/// Drawn explicitly in the menu bar's resolved appearance ink (`isTemplate = false`)
/// because `NSTextAttachment` images inside `NSStatusBarButton.attributedTitle` do
/// not reliably inherit system template tinting across all macOS versions.
enum MenuBarBatteryGlyph {

    /// Compact native macOS battery proportions (`22 × 11.5 pt`).
    static let size = NSSize(width: 22.0, height: 11.5)

    /// Key for caching the rendered `NSImage` so the 1 Hz tick only redraws on state change.
    struct CacheKey: Equatable {
        let percentage: Int
        let isCharging: Bool
        let isPluggedIn: Bool
        let isDarkMenuBar: Bool
    }

    static func image(for reading: BatteryReading, isDarkMenuBar: Bool) -> NSImage {
        let clampedPct = max(0, min(100, reading.percentage))
        let img = NSImage(size: size, flipped: true) { _ in
            draw(percentage: clampedPct,
                 isCharging: reading.isCharging,
                 isPluggedIn: reading.isPluggedIn,
                 isDarkMenuBar: isDarkMenuBar)
            return true
        }
        img.isTemplate = false
        return img
    }

    private static func draw(percentage: Int,
                             isCharging: Bool,
                             isPluggedIn: Bool,
                             isDarkMenuBar: Bool) {
        let baseInk: NSColor = isDarkMenuBar ? .white : .black

        // Outer battery shell
        let bodyRect = NSRect(x: 0.75, y: 0.75, width: 18.5, height: 10.0)
        let bodyPath = NSBezierPath(roundedRect: bodyRect, xRadius: 2.5, yRadius: 2.5)
        bodyPath.lineWidth = 1.1
        baseInk.withAlphaComponent(0.88).setStroke()
        bodyPath.stroke()

        // Positive terminal nub on the right
        let capRect = NSRect(x: 19.95, y: 3.75, width: 1.55, height: 4.0)
        let capPath = NSBezierPath(roundedRect: capRect, xRadius: 0.75, yRadius: 0.75)
        baseInk.withAlphaComponent(0.65).setFill()
        capPath.fill()

        // Proportional inner charge bar
        if percentage > 0 {
            let inset: CGFloat = 2.0
            let maxFillW = bodyRect.width - inset * 2
            let fillH = bodyRect.height - inset * 2
            let fillW = max(1.5, maxFillW * CGFloat(percentage) / 100.0)
            let fillRect = NSRect(
                x: bodyRect.minX + inset,
                y: bodyRect.minY + inset,
                width: fillW,
                height: fillH
            )
            let radius = min(1.2, fillW / 2.0)
            let fillPath = NSBezierPath(roundedRect: fillRect, xRadius: radius, yRadius: radius)
            fillColor(percentage: percentage,
                      isCharging: isCharging,
                      isPluggedIn: isPluggedIn,
                      baseInk: baseInk).setFill()
            fillPath.fill()
        }

        // Crisp lightning bolt when actively charging
        if isCharging {
            drawChargingBolt(centeredIn: bodyRect, isDarkMenuBar: isDarkMenuBar)
        }
    }

    private static func fillColor(percentage: Int,
                                  isCharging: Bool,
                                  isPluggedIn: Bool,
                                  baseInk: NSColor) -> NSColor {
        if isCharging {
            return NSColor(srgbRed: 0.19, green: 0.82, blue: 0.35, alpha: 1.0)
        }
        if !isPluggedIn {
            if percentage <= 15 {
                return NSColor(srgbRed: 1.0, green: 0.27, blue: 0.23, alpha: 1.0)
            }
            if percentage <= 20 {
                return NSColor(srgbRed: 1.0, green: 0.62, blue: 0.04, alpha: 1.0)
            }
        }
        return baseInk.withAlphaComponent(0.95)
    }

    private static func drawChargingBolt(centeredIn rect: NSRect, isDarkMenuBar: Bool) {
        let cx = rect.midX
        let cy = rect.midY
        // Sharp compact bolt (~5.5 × 8.5 pt) in flipped (y-down) space
        let bolt = NSBezierPath()
        bolt.move(to: NSPoint(x: cx + 1.1, y: cy - 4.2))
        bolt.line(to: NSPoint(x: cx - 2.4, y: cy + 0.4))
        bolt.line(to: NSPoint(x: cx - 0.1, y: cy + 0.4))
        bolt.line(to: NSPoint(x: cx - 1.1, y: cy + 4.2))
        bolt.line(to: NSPoint(x: cx + 2.4, y: cy - 0.4))
        bolt.line(to: NSPoint(x: cx + 0.1, y: cy - 0.4))
        bolt.close()

        // Subtle contrast halo so the bolt stays crisp across both filled and empty halves
        let haloColor: NSColor = isDarkMenuBar
            ? NSColor.black.withAlphaComponent(0.60)
            : NSColor.white.withAlphaComponent(0.80)
        haloColor.setStroke()
        bolt.lineWidth = 1.4
        bolt.lineJoinStyle = .round
        bolt.stroke()

        (isDarkMenuBar ? NSColor.white : NSColor.black).setFill()
        bolt.fill()
    }
}
