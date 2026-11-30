import SwiftUI

/// PulsarMark — the Orbit planet glyph on an ink squircle (black in light mode,
/// white in dark), the app's compact brand anchor (popover header, About,
/// Command Centre). Uses Orbit's own logo, never a redraw.
struct PulsarMark: View {
    var size: CGFloat = 34

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: size * 0.265, style: .continuous)
                .fill(Color.ink)
            if let glyph = OrbitGlyph.mark {
                Image(nsImage: glyph)
                    .resizable()
                    .interpolation(.high)
                    .scaledToFit()
                    .foregroundStyle(Color.paper)
                    .padding(size * 0.17)
            }
        }
        .frame(width: size, height: size)
    }
}
