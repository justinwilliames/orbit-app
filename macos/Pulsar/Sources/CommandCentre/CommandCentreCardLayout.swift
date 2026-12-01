import Foundation

/// Pure canvas geometry. Reserve the upper 200°–340° arc for the command layer.
struct CommandCentreCardLayout {
    /// Use text rows whenever a readable graph cannot show every session and child.
    static func requiresList(size: CGSize, visible: Int, total: Int, unmappedChildren: Int = 0, longNames: Bool = false) -> Bool {
        size.width < 680 || size.height < 560 || visible < total || unmappedChildren > 0 || longNames
    }
    static let edgeInset: CGFloat = 20
    static let footerInset: CGFloat = 40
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
        let height: CGFloat = 132 + clusterSpace
        var width: CGFloat = 240
        var orbit: CGFloat = 0
        var available: [CGRect] = []
        guard count > 0 else {
            radius = max(0, min(size.width / 2 - width - 28, size.height / 2 - height - 28))
            cardSize = CGSize(width: width, height: 132); frames = []; return
        }
        repeat {
            // Budget the full cards outside the ring, rather than clamping their centres.
            orbit = max(0, min(size.width / 2 - width - 28, size.height / 2 - height - 28))
            available = []
            // Equal angles keep the two sides balanced. Budget the drone strip
            // above each card without shifting the card off its angular slot.
            if count > 1 {
                var uniform: [CGRect] = []
                for index in 0..<count {
                    let angle = (-20 + 220 * Double(index) / Double(count - 1)) * .pi / 180
                    let dx = cos(angle), dy = sin(angle)
                    var low = orbit, high = orbit + width + height
                    for _ in 0..<24 {
                        let distance = (low + high) / 2
                        let nearest = hypot(max(0, abs(dx * distance) - width / 2), max(0, abs(dy * distance) - 66))
                        if nearest < orbit + Self.ringGap + Self.ringLineWidth / 2 { low = distance }
                        else { high = distance }
                    }
                    let box = CGRect(x: centre.x + dx * high - width / 2,
                                     y: centre.y + dy * high - 66 - clusterSpace, width: width, height: height)
                    let bounds = CGRect(x: Self.edgeInset, y: Self.edgeInset,
                                        width: max(0, size.width - Self.edgeInset * 2),
                                        height: max(0, size.height - Self.edgeInset - Self.footerInset))
                    guard bounds.contains(box), !uniform.contains(where: {
                        $0.insetBy(dx: -Self.cardGap, dy: -Self.cardGap).intersects(box)
                    }) else { break }
                    uniform.append(box)
                }
                if uniform.count == count { available = uniform; break }
                // Prefer smaller, evenly spaced cards before the dense-layout fallback.
                if count <= 8 && width > 220 { width -= 8; continue }
            }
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
                let bounds = CGRect(x: Self.edgeInset, y: Self.edgeInset,
                                        width: max(0, size.width - Self.edgeInset * 2),
                                        height: max(0, size.height - Self.edgeInset - Self.footerInset))
                if bounds.contains(box), !available.contains(where: {
                    $0.insetBy(dx: -Self.cardGap, dy: -Self.cardGap).intersects(box)
                }) { available.append(box) }
            }
            if available.count >= count || width <= 220 { break }
            width -= 8
        } while true
        radius = orbit
        cardSize = CGSize(width: width, height: 132)
        let shown = min(max(0, count), available.count)
        if shown == 1 {
            frames = [CGRect(x: centre.x + orbit + Self.ringGap + Self.ringLineWidth / 2,
                             y: centre.y - height / 2 + clusterSpace, width: width, height: 132)]
        } else {
            frames = (0..<shown).map { index in
                let box = available[Int((Double(index) * Double(available.count - 1) / Double(shown - 1)).rounded())]
                return CGRect(x: box.minX, y: box.minY + clusterSpace, width: box.width, height: 132)
            }
        }
    }
}
