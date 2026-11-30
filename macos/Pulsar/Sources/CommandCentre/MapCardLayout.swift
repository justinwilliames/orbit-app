import Foundation

/// Pure canvas geometry. Reserve the left-hand 80° arc for the two seats.
struct MapCardLayout {
    let centre: CGPoint
    let radius: CGFloat
    let cardSize: CGSize
    let frames: [CGRect]

    init(size: CGSize, count: Int) {
        centre = CGPoint(x: size.width / 2, y: size.height / 2)
        radius = min(size.width, size.height) / 2 * (count > 1 ? 0.9 : 0.7)
        let inset: CGFloat = 20
        let height = min(92, max(0, size.height - inset * 2))
        let maxWidth = min(260, max(0, size.width - inset * 2))
        let centre = self.centre
        let radius = self.radius
        func arrange(_ count: Int, width: CGFloat) -> [CGRect] {
            (0..<count).map { index in
                let degrees = count == 1 ? 0 : -140 + 280 * Double(index) / Double(count - 1)
                let angle = degrees * .pi / 180
                let x = min(max(inset, centre.x + cos(angle) * radius - width / 2), size.width - inset - width)
                let y = min(max(inset, centre.y + sin(angle) * radius - height / 2), size.height - inset - height)
                return CGRect(x: x, y: y, width: width, height: height)
            }
        }
        var shown = max(0, count)
        var width = maxWidth
        var boxes = arrange(shown, width: width)
        func overlaps(_ boxes: [CGRect]) -> Bool {
            boxes.enumerated().contains { index, box in
                boxes.prefix(index).contains { $0.insetBy(dx: -4, dy: -4).intersects(box) }
            }
        }
        // Dense canvases use narrower cards before falling back to the accessible list.
        while overlaps(boxes) {
            if width > min(100, maxWidth) { width = max(min(100, maxWidth), width - 8) }
            else if shown > 1 { shown -= 1; width = maxWidth }
            else { break }
            boxes = arrange(shown, width: width)
        }
        cardSize = CGSize(width: width, height: height)
        frames = boxes
    }
}
