import AppKit
import SwiftUI

enum MarkerColor: String, CaseIterable, Identifiable, Codable {
    case yellow, green, blue, pink, orange

    var id: String { rawValue }

    var title: String { rawValue.capitalized }

    var nsColor: NSColor {
        switch self {
        case .yellow: NSColor(srgbRed: 1.00, green: 0.90, blue: 0.20, alpha: 1)
        case .green:  NSColor(srgbRed: 0.55, green: 0.90, blue: 0.40, alpha: 1)
        case .blue:   NSColor(srgbRed: 0.45, green: 0.75, blue: 1.00, alpha: 1)
        case .pink:   NSColor(srgbRed: 1.00, green: 0.55, blue: 0.75, alpha: 1)
        case .orange: NSColor(srgbRed: 1.00, green: 0.70, blue: 0.30, alpha: 1)
        }
    }

    var color: Color { Color(nsColor: nsColor) }

    var swatch: NSImage {
        let image = NSImage(size: NSSize(width: 12, height: 12), flipped: false) { rect in
            self.nsColor.setFill()
            NSBezierPath(ovalIn: rect.insetBy(dx: 0.5, dy: 0.5)).fill()
            return true
        }
        return image
    }
}

enum ViewMode: String, CaseIterable, Identifiable {
    case singlePage, continuous

    var id: String { rawValue }

    var title: String {
        switch self {
        case .singlePage: "Single Page"
        case .continuous: "Continuous Scroll"
        }
    }

    var systemImage: String {
        switch self {
        case .singlePage: "doc"
        case .continuous: "rectangle.split.1x2"
        }
    }
}
