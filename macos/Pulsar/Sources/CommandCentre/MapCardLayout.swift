import Foundation

/// Pure canvas geometry. Reserve the upper 200°–340° arc for the command layer.
struct MapCardLayout {
    static let edgeInset: CGFloat = 20
    static let cardGap: CGFloat = 12
    static let ringLineWidth: CGFloat = 1
    static let ringGap: CGFloat = 8
    let centre: CGPoint
    let radius: CGFloat
    let cardSize: CGSize
    let frames: [CGRect]

    static func controlFrame(size: CGSize, expanded: Bool = false) -> CGRect {
        CGRect(x: size.width - edgeInset - (expanded ? 104 : 76), y: edgeInset,
               width: expanded ? 104 : 76, height: 32)
    }

    init(size: CGSize, count: Int) {
        let centre = CGPoint(x: size.width / 2, y: size.height / 2)
        self.centre = centre
        let clusterSpace: CGFloat = 32
        let height: CGFloat = 56 + clusterSpace
        var width: CGFloat = 156
        var orbit: CGFloat = 0
        var available: [CGRect] = []
        repeat {
            // Budget the full cards outside the ring, rather than clamping their centres.
            orbit = max(0, min(size.width / 2 - width - 28, size.height / 2 - height - 28))
            available = []
            for step in 0...2200 {
                let angle = (-20 + Double(step) / 10) * .pi / 180
                let dx = cos(angle), dy = sin(angle)
                var low = orbit, high = orbit + width + height
                // Exact nearest-point distance from the ring centre to the card rectangle.
                for _ in 0..<24 {
                    let distance = (low + high) / 2
                    let nearest = hypot(max(0, abs(dx * distance) - width / 2),
                                        max(0, abs(dy * distance) - height / 2))
                    if nearest < orbit + Self.ringGap + Self.ringLineWidth / 2 { low = distance }
                    else { high = distance }
                }
                let box = CGRect(x: centre.x + dx * high - width / 2,
                                 y: centre.y + dy * high - height / 2, width: width, height: height)
                let bounds = CGRect(origin: .zero, size: size).insetBy(dx: Self.edgeInset, dy: Self.edgeInset)
                if bounds.contains(box), !available.contains(where: {
                    $0.insetBy(dx: -Self.cardGap, dy: -Self.cardGap).intersects(box)
                }) { available.append(box) }
            }
            if available.count >= count || width <= 100 { break }
            width -= 8
        } while true
        radius = orbit
        cardSize = CGSize(width: width, height: 56)
        let shown = min(max(0, count), available.count)
        if shown == 1 {
            frames = [CGRect(x: centre.x + orbit + Self.ringGap + Self.ringLineWidth / 2,
                             y: centre.y - height / 2 + clusterSpace, width: width, height: 56)]
        } else {
            frames = (0..<shown).map { index in
                let box = available[Int((Double(index) * Double(available.count - 1) / Double(shown - 1)).rounded())]
                return CGRect(x: box.minX, y: box.minY + clusterSpace, width: box.width, height: 56)
            }
        }
    }
}
