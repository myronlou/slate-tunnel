import SwiftUI

// Keep the palette local to the app. The tunnel extension never loads UI resources.
enum Palette {
    private static func adaptive(_ light: UInt32, _ dark: UInt32) -> Color {
        Color(uiColor: UIColor { traits in
            let hex = traits.userInterfaceStyle == .dark ? dark : light
            return UIColor(red: CGFloat(hex >> 16) / 255, green: CGFloat((hex >> 8) & 255) / 255,
                           blue: CGFloat(hex & 255) / 255, alpha: 1)
        })
    }

    static let canvas = adaptive(0xEEF1F6, 0x0D1017)
    static let header = adaptive(0xFAFBFD, 0x11151D)
    static let card = adaptive(0xFFFFFF, 0x191E29)
    static let field = adaptive(0xF6F7FB, 0x222936)
    static let line = adaptive(0xE0E5ED, 0x333B49)
    static let ink = adaptive(0x1C2233, 0xF6F7FB)
    static let muted = adaptive(0x606979, 0xAFB8C9)
    static let accent = adaptive(0xF97316, 0xFF9147)
    static let action = adaptive(0xE6530A, 0xFF9147)
    static let actionText = adaptive(0xFFFFFF, 0x191E29)
    static let link = adaptive(0xB94205, 0xFFA564)
    static let warm = adaptive(0xFFF1E5, 0x3E2C23)
    static let success = adaptive(0x196747, 0x7EDDAE)
    static let successSurface = adaptive(0xE4F4EA, 0x173629)
    static let danger = adaptive(0xB91C1C, 0xFF9999)
}

enum TypeStyle {
    static func heading(_ size: CGFloat, relativeTo style: Font.TextStyle = .headline) -> Font {
        .custom("SpaceGrotesk-Light_Bold", size: size, relativeTo: style)
    }

    static let body = Font.custom("Manrope-Medium", size: 16, relativeTo: .body)
    static let strong = Font.custom("Manrope-Bold", size: 16, relativeTo: .headline)
    static let label = Font.custom("Manrope-Bold", size: 14, relativeTo: .subheadline)
    static let detail = Font.custom("Manrope-Medium", size: 13, relativeTo: .footnote)
    static let badge = Font.custom("Manrope-Bold", size: 13, relativeTo: .footnote)
    static let eyebrow = Font.custom("Manrope-Bold", size: 9, relativeTo: .caption2)
}

struct PageBackground: View {
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        ZStack {
            Palette.canvas
            if scheme == .light {
                LinearGradient(colors: [.white.opacity(0.9), .clear], startPoint: .top, endPoint: .center)
                RadialGradient(colors: [Palette.accent.opacity(0.12), .clear],
                               center: UnitPoint(x: 0.10, y: 0.20), startRadius: 0, endRadius: 310)
                RadialGradient(colors: [Color(red: 0.055, green: 0.65, blue: 0.91).opacity(0.12), .clear],
                               center: UnitPoint(x: 0.91, y: 0.05), startRadius: 0, endRadius: 295)
            }
        }
        .ignoresSafeArea()
        .accessibilityHidden(true)
    }
}

extension View {
    func portalPanel() -> some View {
        let shape = RoundedRectangle(cornerRadius: 18, style: .continuous)
        return background {
            shape.fill(Palette.card)
                .shadow(color: Color(red: 0.06, green: 0.09, blue: 0.16).opacity(0.065), radius: 16, y: 9)
        }
        .overlay { shape.strokeBorder(Palette.line).allowsHitTesting(false) }
    }
}

struct Rule: View {
    @Environment(\.displayScale) private var scale

    var body: some View {
        Palette.line.frame(height: max(1 / scale, 0.7)).accessibilityHidden(true)
    }
}

struct ActionButtonStyle: ButtonStyle {
    var secondary = false
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.colorSchemeContrast) private var contrast

    func makeBody(configuration: Configuration) -> some View {
        let subdued = secondary || !isEnabled
        let fill = contrast == .increased ? Palette.link : Palette.action
        return configuration.label
            .font(TypeStyle.heading(19))
            .multilineTextAlignment(.center)
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, minHeight: 52)
            .foregroundStyle(isEnabled ? (secondary ? Palette.ink : Palette.actionText) : Palette.muted)
            .background(subdued ? Palette.field : fill, in: RoundedRectangle(cornerRadius: 12))
            .overlay {
                if subdued {
                    RoundedRectangle(cornerRadius: 12).strokeBorder(Palette.line)
                }
            }
            .opacity(configuration.isPressed ? 0.78 : 1)
    }
}

// A pair of arches with an open path through the center.
struct TunnelMark: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        for radius in [CGFloat(14), 8] {
            path.move(to: CGPoint(x: 16 - radius, y: 28))
            path.addLine(to: CGPoint(x: 16 - radius, y: 16))
            path.addArc(center: CGPoint(x: 16, y: 16), radius: radius, startAngle: .degrees(180),
                        endAngle: .degrees(360), clockwise: false)
            path.addLine(to: CGPoint(x: 16 + radius, y: 28))
        }
        path.move(to: CGPoint(x: 16, y: 18))
        path.addLine(to: CGPoint(x: 16, y: 28))
        return path.applying(CGAffineTransform(scaleX: rect.width / 32, y: rect.height / 32))
    }
}
