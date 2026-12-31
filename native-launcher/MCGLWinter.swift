import Cocoa
import QuartzCore

/// Behind the controls. The compositor moves a fixed set of small layers.
/// No display link, timer, full-window redraw or per-frame particle allocation.
final class GalaxySnowfall: NSView {
    var running = false {
        didSet { if running != oldValue { refresh() } }
    }
    private var field: CALayer?
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func layout() { super.layout(); refresh() }

    private func refresh() {
        guard running, let host = layer, !bounds.isEmpty else {
            field?.removeFromSuperlayer()
            field = nil
            return
        }
        guard field?.frame != bounds else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        field?.removeFromSuperlayer()
        let snow = CALayer()
        snow.frame = bounds
        snow.masksToBounds = true
        host.addSublayer(snow)
        field = snow
        let now = snow.convertTime(CACurrentMediaTime(), from: nil)
        for i in 0..<24 {
            let flake = CAShapeLayer()
            let size: CGFloat = [1.5, 2, 2.5, 5][i % 4]
            flake.bounds = CGRect(x: 0, y: 0, width: size, height: size)
            let path = CGMutablePath()
            if size < 4 { path.addRect(flake.bounds) }
            else {
                path.addRect(CGRect(x: 2, y: 0, width: 1, height: 5))
                path.addRect(CGRect(x: 0, y: 2, width: 5, height: 1))
            }
            flake.path = path
            flake.fillColor = NSColor(srgbRed: 0.84, green: 0.91, blue: 1, alpha: 1).cgColor
            flake.opacity = 0.35 + Float(i % 4) * 0.13
            flake.contentsScale = window?.backingScaleFactor ?? 2
            snow.addSublayer(flake)
            let x = bounds.width * (CGFloat((i * 13) % 24) + 0.5) / 24
            let drift: CGFloat = i.isMultiple(of: 3) ? -16 : 21
            let fall = CAKeyframeAnimation(keyPath: "position")
            fall.values = (0...4).map { step in
                CGPoint(x: x + (step.isMultiple(of: 2) ? 0 : drift),
                        y: bounds.height + 5 - (bounds.height + 10) * CGFloat(step) / 4)
            }
            fall.duration = Double(bounds.height) / (20 + Double(i % 4) * 6)
            fall.beginTime = now - fall.duration * Double((i * 7) % 24) / 24
            fall.repeatCount = .infinity
            fall.preferredFrameRateRange = CAFrameRateRange(minimum: 10, maximum: 24, preferred: 20)
            flake.add(fall, forKey: "snowfall")
        }
    }
}

/// A static foreground drawing. Caps follow the actual card frames, including
/// layout changes when a multi-line launch status moves the news panel.
final class GalaxyWinterTrim: NSView {
    var showsSnowCaps = true {
        didSet { if oldValue != showsSnowCaps { needsDisplay = true } }
    }
    weak var graphics: NSView?
    weak var news: NSView?
    weak var play: NSView?
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let colors: [NSColor] = [
            .init(srgbRed: 1, green: 0.76, blue: 0.39, alpha: 1),
            .init(srgbRed: 0.42, green: 0.94, blue: 0.93, alpha: 1),
            .init(srgbRed: 0.78, green: 0.62, blue: 1, alpha: 1),
            .init(srgbRed: 1, green: 0.48, blue: 0.61, alpha: 1)
        ]
        let spans = max(3, Int(bounds.width / 185))
        let width = (bounds.width - 80) / CGFloat(spans)
        for span in 0..<spans {
            let x = 80 + CGFloat(span) * width
            let top = bounds.height + 2
            let depth: CGFloat = span.isMultiple(of: 2) ? 19 : 15
            let wire = NSBezierPath()
            wire.move(to: NSPoint(x: x, y: top))
            wire.curve(to: NSPoint(x: x + width, y: top),
                       controlPoint1: NSPoint(x: x + width / 3, y: top - depth * 4 / 3),
                       controlPoint2: NSPoint(x: x + width * 2 / 3, y: top - depth * 4 / 3))
            NSColor(srgbRed: 0.52, green: 0.57, blue: 0.79, alpha: 0.68).setStroke()
            wire.lineWidth = 1.3
            wire.stroke()
            for bulb in 0..<5 {
                let t = (CGFloat(bulb) + 0.5) / 5
                let color = colors[(span * 5 + bulb) % colors.count]
                ctx.saveGState()
                ctx.translateBy(x: (x + width * t).rounded(), y: (top - 4 * depth * t * (1 - t)).rounded())
                ctx.rotate(by: (t - 0.5) * 0.6)
                ctx.setFillColor(GalaxyTheme.muted.cgColor)
                ctx.fill(CGRect(x: -1.5, y: -3, width: 3, height: 3))
                ctx.setShadow(offset: .zero, blur: 9, color: color.cgColor)
                ctx.setFillColor(color.cgColor)
                ctx.fill(CGRect(x: -2.5, y: -9, width: 5, height: 6))
                ctx.fill(CGRect(x: -1.5, y: -10, width: 3, height: 1))
                ctx.setFillColor(NSColor.white.withAlphaComponent(0.85).cgColor)
                ctx.fill(CGRect(x: -1.5, y: -7, width: 1.5, height: 3))
                ctx.restoreGState()
            }
        }
        guard showsSnowCaps else { return }
        for card in [graphics, news, play].compactMap({ $0 }) where card.window === window {
            let edge = convert(card.bounds, from: card)
            cap(ctx, x: edge.minX + 14, y: edge.maxY, unit: card === play ? 2 : 3)
            if card !== play { cap(ctx, x: edge.maxX - 68, y: edge.maxY, unit: 2, mirror: true) }
        }
    }

    private func cap(_ ctx: CGContext, x: CGFloat, y: CGFloat, unit: CGFloat, mirror: Bool = false) {
        let heights: [CGFloat] = [1,2,2,3,3,4,4,4,3,3,3,2,2,2,1,1,2,2,2,1,1,1,1]
        ctx.saveGState()
        defer { ctx.restoreGState() }
        ctx.setShouldAntialias(false)
        for (i, h) in heights.enumerated() {
            let at = x.rounded() + CGFloat(mirror ? heights.count - 1 - i : i) * unit
            let bottom = y.rounded() - (i == 4 || i == 16 ? 5 : i == 5 || i == 10 ? 3 : 1)
            ctx.setFillColor(NSColor(srgbRed: 0.62, green: 0.73, blue: 0.97, alpha: 1).cgColor)
            ctx.fill(CGRect(x: at, y: bottom - 1, width: unit, height: h * 2 + y - bottom))
            ctx.setFillColor(NSColor(srgbRed: 0.90, green: 0.95, blue: 1, alpha: 1).cgColor)
            ctx.fill(CGRect(x: at, y: bottom + 1, width: unit, height: h * 2 + y - bottom - 1))
        }
    }
}
