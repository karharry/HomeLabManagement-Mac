import SwiftUI
import AppKit

/// Distinct sidebar colours: machine names gold, category headers teal, page entries soft blue (light/dark variants).
enum SidebarColors {
    private static func dynamic(light: NSColor, dark: NSColor) -> Color {
        Color(nsColor: NSColor(name: nil) { $0.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light })
    }
    static let machine = dynamic(light: NSColor(srgbRed: 0.62, green: 0.42, blue: 0.0, alpha: 1), dark: NSColor(srgbRed: 0.96, green: 0.79, blue: 0.28, alpha: 1))
    static let group = dynamic(light: NSColor(srgbRed: 0.0, green: 0.45, blue: 0.45, alpha: 1), dark: NSColor(srgbRed: 0.31, green: 0.82, blue: 0.77, alpha: 1))
    static let page = dynamic(light: NSColor(srgbRed: 0.10, green: 0.36, blue: 0.75, alpha: 1), dark: NSColor(srgbRed: 0.58, green: 0.74, blue: 0.98, alpha: 1))
}
