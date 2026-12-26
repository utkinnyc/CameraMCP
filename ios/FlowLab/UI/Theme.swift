import SwiftUI

/// CameraMCP uses one yellow accent for actions and selections across the iPhone app.
enum Theme {
    static let bg = Color("LaunchBackground")
    static let surface = Color(hex: 0x181818)
    static let surface2 = Color(hex: 0x202020)
    static let surface3 = Color(hex: 0x2B2B2B)
    static let line = Color(hex: 0x363636)
    static let text = Color(hex: 0xF5F5F5)
    static let muted = Color(hex: 0xA8A8A8)
    static let accent = Color("AccentColor")
    static let accentInk = Color(hex: 0x171308)
    static let ok = Color(hex: 0x4FD18B)
    static let warn = Color(hex: 0xF2B84B)
    static let danger = Color(hex: 0xFF5D6C)
    /// Red that white text can sit on (4.8:1); `danger` is for fills and for text on dark.
    static let dangerDeep = Color(hex: 0xD92D3F)
    static let hot = accent
    static let chip = Color(hex: 0x262626)
    static let radius: CGFloat = 12
}

extension Color {
    init(hex: UInt32, alpha: Double = 1) {
        self.init(.sRGB,
                  red: Double((hex >> 16) & 0xFF) / 255,
                  green: Double((hex >> 8) & 0xFF) / 255,
                  blue: Double(hex & 0xFF) / 255,
                  opacity: alpha)
    }
}

/// A rounded panel like the webapp's cards.
struct Card<Content: View>: View {
    let title: String
    var trailing: AnyView? = nil
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(title).font(.headline).foregroundStyle(Theme.text)
                Spacer()
                if let trailing { trailing }
            }
            content
        }
        .padding(14)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: Theme.radius))
        .overlay(RoundedRectangle(cornerRadius: Theme.radius).stroke(Theme.line, lineWidth: 1))
    }
}

struct StatusDot: View {
    let color: Color
    var pulsing = false
    @State private var on = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Circle().fill(color).frame(width: 8, height: 8)
            .opacity(pulsing && on ? 0.35 : 1)
            .onAppear {
                // With Reduce Motion the dot stays solid; the label beside it says "…" while busy.
                guard pulsing, !reduceMotion else { return }
                withAnimation(.easeInOut(duration: 0.8).repeatForever()) { on = true }
            }
    }
}

struct ChipButtonStyle: ButtonStyle {
    var selected = false
    var tint: Color = Theme.accent
    /// Text on a selected chip. White only on a tint dark enough for it (`Theme.dangerDeep`).
    var ink: Color = Theme.accentInk

    func makeBody(configuration: Configuration) -> some View {
        Chip(configuration: configuration, selected: selected, tint: tint, ink: ink)
    }

    private struct Chip: View {
        let configuration: Configuration
        let selected: Bool
        let tint: Color
        let ink: Color
        @Environment(\.isEnabled) private var isEnabled

        var body: some View {
            configuration.label
                .font(.system(size: 13, weight: .semibold))
                .padding(.horizontal, 12).padding(.vertical, 8)
                .foregroundStyle(selected ? ink : configuration.role == .destructive ? Theme.danger : Theme.text)
                .background(selected ? tint : Theme.chip, in: Capsule())
                .overlay(Capsule().stroke(selected ? .clear : Theme.line, lineWidth: 1))
                .opacity(!isEnabled ? 0.4 : configuration.isPressed ? 0.7 : 1)
                .hitSlop(vertical: 5)
        }
    }
}

/// The one main action on a screen: accent fill, dark ink, full width.
struct PrimaryButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { Face(configuration: configuration) }

    private struct Face: View {
        let configuration: Configuration
        @Environment(\.isEnabled) private var isEnabled

        var body: some View {
            configuration.label
                .font(.body.weight(.semibold))
                .frame(maxWidth: .infinity, minHeight: 44)
                .padding(.horizontal, 16)
                .foregroundStyle(Theme.accentInk)
                .background(Theme.accent, in: RoundedRectangle(cornerRadius: Theme.radius))
                .opacity(!isEnabled ? 0.4 : configuration.isPressed ? 0.7 : 1)
        }
    }
}

/// The other choice beside a primary action: same size, quiet fill.
struct SecondaryButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { Face(configuration: configuration) }

    private struct Face: View {
        let configuration: Configuration
        @Environment(\.isEnabled) private var isEnabled

        var body: some View {
            configuration.label
                .font(.body.weight(.semibold))
                .frame(maxWidth: .infinity, minHeight: 44)
                .padding(.horizontal, 16)
                .foregroundStyle(Theme.text)
                .background(Theme.surface3, in: RoundedRectangle(cornerRadius: Theme.radius))
                .overlay(RoundedRectangle(cornerRadius: Theme.radius).stroke(Theme.line, lineWidth: 1))
                .opacity(!isEnabled ? 0.4 : configuration.isPressed ? 0.7 : 1)
        }
    }
}

extension View {
    /// Grows the tappable area outward without moving or redrawing anything, for controls drawn
    /// smaller than the 44 pt a finger needs. Apply to a button's label, and give the button an
    /// explicit style (`.plain` or a custom one): the default style keeps the label's own bounds.
    /// Checked on an iPhone over the live viewfinder, which otherwise takes the tap.
    func hitSlop(horizontal h: CGFloat = 0, vertical v: CGFloat = 0) -> some View {
        contentShape(OutsetRect(h: h, v: v))
    }
}

private struct OutsetRect: Shape {
    let h: CGFloat, v: CGFloat
    func path(in rect: CGRect) -> Path { Path(rect.insetBy(dx: -h, dy: -v)) }
}
