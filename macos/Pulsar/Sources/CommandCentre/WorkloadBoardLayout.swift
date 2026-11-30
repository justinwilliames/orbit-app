import Foundation

/// Frames are in scroll-content coordinates; only columns beyond visibleCount overflow.
struct WorkloadBoardLayout {
    static let inset: CGFloat = 20
    static let spacing: CGFloat = 16
    let columnWidth: CGFloat
    let visibleCount: Int
    let frames: [CGRect]

    init(width: CGFloat, columnCount: Int) {
        let available = max(0, width - Self.inset * 2)
        visibleCount = max(1, min(max(1, columnCount), Int((available + Self.spacing) / (280 + Self.spacing))))
        columnWidth = max(280, min(360, (available - CGFloat(visibleCount - 1) * Self.spacing) / CGFloat(visibleCount)))
        let columnWidth = self.columnWidth
        frames = (0..<max(0, columnCount)).map { index in
            CGRect(x: Self.inset + CGFloat(index) * (columnWidth + Self.spacing), y: 0, width: columnWidth, height: 1)
        }
    }
}
