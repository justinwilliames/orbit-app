#!/usr/bin/env swift
// Annotate existing offscreen captures; never captures or opens a window.
import AppKit

let args = CommandLine.arguments
guard args.count == 2 else { fatalError("Usage: compare-module-layouts.swift LAYOUT_REVIEW_DIRECTORY") }
let root = URL(fileURLWithPath: args[1], isDirectory: true)
let output = root.appendingPathComponent("compare", isDirectory: true)
try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
let index = try String(contentsOf: root.appendingPathComponent("after/INDEX.md"), encoding: .utf8)
let themes = [("dusk-dark", "Dusk dark"), ("ember-light", "Ember light"), ("glacier-light", "Glacier light")]
let moves: [String: [(String, String)]] = [
    "default": [("Missions", "Needs you grows to a full-height 28% column."), ("Orchestrator", "Chat keeps full height at 48%."),
                ("Cast + transcript", "Cast moves right; Cast, Slack and Health start as headers."), ("Live map", "Map uses the remaining 24% column above support headers.")],
    "mission-control": [("Missions", "Needs you moves first and gets full height at 37%."), ("Orchestrator", "Chat moves beside Needs you, full height at 39%."),
                        ("Live map", "Map moves right: 55% of the open-row budget."), ("Cast + transcript", "Cast is compact (20%); Health gets 25%; Slack is a header.")],
    "map-focus": [("Missions", "Needs you gets full height in the first 28% column."), ("Live map", "Map remains central and largest at 44%."),
                  ("Orchestrator", "Chat fills the right 28% column above support headers."), ("Cast + transcript", "Cast moves right; Cast, Slack and Health start as headers.")],
    "single-column": [("Missions", "Needs you keeps at least 420 px."), ("Orchestrator", "Chat keeps at least 440 px, with history and composer."),
                      ("Live map", "Map, Cast, Slack and Health start as headers below chat."), ("System Health", "The native page scrolls vertically; nothing is squeezed to fit.")]
]
func frames(for name: String) -> [String: CGRect] {
    guard let row = index.components(separatedBy: "\n").first(where: { $0.hasPrefix("| [\(name)]") }) else { return [:] }
    let pattern = #"(Missions|Orchestrator|Live map|Cast \+ transcript|Slack|System Health) \(([-0-9.]+),([-0-9.]+),([-0-9.]+),([-0-9.]+)\)"#
    let regex = try! NSRegularExpression(pattern: pattern)
    let ns = row as NSString
    return Dictionary(uniqueKeysWithValues: regex.matches(in: row, range: NSRange(location: 0, length: ns.length)).map {
        (ns.substring(with: $0.range(at: 1)), CGRect(x: Double(ns.substring(with: $0.range(at: 2)))!, y: Double(ns.substring(with: $0.range(at: 3)))!,
          width: Double(ns.substring(with: $0.range(at: 4)))!, height: Double(ns.substring(with: $0.range(at: 5)))!))
    })
}
var rows = ["# Annotated layout comparisons", "Before left; after right. Numbers mark destinations and match the short move captions.",
            "Both halves render the same named theme. Previous layouts are re-rendered in before/ using current shipping content and fixes; original historical captures are preserved in ../before/.",
            "Desktop captures are 1512 px wide. Narrow captures use the original 760 x 900 viewport; after/ also contains 760 x 1512 full-height narrow captures."]
for (theme, label) in themes {
    for preset in ["default", "mission-control", "map-focus", "single-column"] {
        let width = preset == "single-column" ? 760 : 1512
        let beforeName = "layout-\(preset)-\(width)-\(theme).png"
        let afterName = "layout-\(preset)-\(width)-\(theme).png"
        let before = NSImage(contentsOf: output.appendingPathComponent("before/" + beforeName))!
        let after = NSImage(contentsOf: root.appendingPathComponent("after/" + afterName))!
        let height = preset == "single-column" ? 900 : 945
        let canvasWidth = width * 2 + 48, canvasHeight = height + 206
        let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: canvasWidth, pixelsHigh: canvasHeight,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
        func rect(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat) -> CGRect { CGRect(x: x, y: CGFloat(canvasHeight) - y - h, width: w, height: h) }
        func text(_ string: String, _ x: CGFloat, _ y: CGFloat, _ w: CGFloat, bold: Bool = false, size: CGFloat = 18) {
            (string as NSString).draw(in: rect(x, y, w, size + 12), withAttributes: [.font: bold ? NSFont.boldSystemFont(ofSize: size) : NSFont.systemFont(ofSize: size), .foregroundColor: NSColor.white])
        }
        NSColor(srgbRed: 0.075, green: 0.085, blue: 0.11, alpha: 1).setFill()
        CGRect(x: 0, y: 0, width: canvasWidth, height: canvasHeight).fill()
        text("BEFORE · \(label) · \(preset)", 16, 12, CGFloat(width), bold: true)
        text("AFTER · \(label) · \(preset)", CGFloat(width + 32), 12, CGFloat(width), bold: true)
        before.draw(in: rect(16, 50, CGFloat(width), CGFloat(height)))
        after.draw(in: rect(CGFloat(width + 32), 50, CGFloat(width), CGFloat(height)))
        let geometry = frames(for: afterName)
        for (i, move) in moves[preset]!.enumerated() {
            if let frame = geometry[move.0], frame.minY < CGFloat(height - 12) {
                let x = CGFloat(width + 32) + frame.minX, y = 50 + frame.minY
                NSColor.systemOrange.setStroke()
                let box = NSBezierPath(rect: rect(x + 1, y + 1, max(0, frame.width - 2), min(frame.height - 2, CGFloat(height) - frame.minY - 2)))
                box.lineWidth = 2; box.stroke()
                NSColor(srgbRed: 0.60, green: 0.23, blue: 0.02, alpha: 1).setFill()
                NSBezierPath(ovalIn: rect(x + 4, y + 3, 26, 26)).fill()
                text(String(i + 1), x + 11, y + 4, 24, bold: true, size: 16)
            }
            text("\(i + 1). \(move.1)", 16, CGFloat(height + 62 + i * 30), CGFloat(canvasWidth - 32), size: 17)
        }
        NSGraphicsContext.restoreGraphicsState()
        let name = "compare-\(preset)-\(theme).png"
        try bitmap.representation(using: .png, properties: [:])!.write(to: output.appendingPathComponent(name))
        rows.append("- [\(preset) — \(label)](\(name))")
    }
}
try (rows.joined(separator: "\n\n") + "\n").write(to: output.appendingPathComponent("INDEX.md"), atomically: true, encoding: .utf8)
print("Wrote 12 annotated comparisons to \(output.path)")
