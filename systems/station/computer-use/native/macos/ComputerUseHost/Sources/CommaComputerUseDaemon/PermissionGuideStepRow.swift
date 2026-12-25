import AppKit
import SwiftUI

/// The step guide's look. Its ground shows the wallpaper, so its colors are Comma's (`clients/shared/tokens`) that stay
/// readable over a bright and a dark one.
enum PermissionGuideLook {
    static let textPrimary = ink(0x1A1B1D, 0xFFFFFF)
    static let textSecondary = ink(0x2C2E31, 0xF1F1F2)
    static let brand = ink(0x092FC0, 0xC4E3FF)
    static let success = ink(0x084C2E, 0xABEFC6)
    /// Fills go away from the text's color: the contrast of the text on them only grows.
    static let well = ink(0xFFFFFF, 0x000000, alpha: (0.3, 0.15))
    static let hover = ink(0xFFFFFF, 0x000000, alpha: (0.5, 0.25))
    static let edge = Color.primary.opacity(0.14)

    static let textSize: CGFloat = 13
    static let tracking: CGFloat = -0.13
    static let lineHeight: CGFloat = 20
    static let rowRadius: CGFloat = 8 // radius_md

    /// css_button_state_duration with ease_smooth_out.
    static let change = Animation.timingCurve(0.16, 1, 0.3, 1, duration: 0.15)
    /// ms_press_recoil with ease_press_recoil.
    static let check = Animation.timingCurve(0.25, 0.3, 0.25, 1.32, duration: 0.15)

    private static func ink(_ light: UInt32, _ dark: UInt32, alpha: (light: CGFloat, dark: CGFloat) = (1, 1)) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            let rgb = isDark ? dark : light
            return NSColor(
                srgbRed: CGFloat(rgb >> 16 & 0xFF) / 255, green: CGFloat(rgb >> 8 & 0xFF) / 255,
                blue: CGFloat(rgb & 0xFF) / 255, alpha: isDark ? alpha.dark : alpha.light
            )
        })
    }
}

/// A step: its number, or a check mark when it is done, and its words. All looks are laid out and one is visible, so the
/// height of the panel is the same in every state.
struct PermissionGuideStepRow: View {
    enum State: Equatable {
        case ahead, current, done
        /// The system has the grant.
        case granted
    }

    let number: Int
    let words: String
    /// What to do after the wrong button of this step.
    let astray: String?
    let isAstray: Bool
    let state: State

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let isDone = state == .done || state == .granted
        let isWrong = isAstray && astray != nil && state == .current
        HStack(alignment: .firstTextBaseline, spacing: 14) {
            ZStack {
                Text("\(number)")
                    .font(.system(size: PermissionGuideLook.textSize, weight: state == .current ? .semibold : .regular).monospacedDigit())
                    .foregroundStyle(state == .current ? PermissionGuideLook.brand : PermissionGuideLook.textSecondary)
                    .opacity(isDone ? 0 : 1)
                    .animation(reduceMotion ? nil : PermissionGuideLook.change, value: state)
                Image(systemName: "checkmark")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(state == .granted ? PermissionGuideLook.success : PermissionGuideLook.textSecondary)
                    .scaleEffect(isDone || reduceMotion ? 1 : 0.65)
                    .opacity(isDone ? 1 : 0)
                    .animation(reduceMotion ? nil : PermissionGuideLook.check, value: state)
                    .accessibilityHidden(true)
            }
            .frame(width: 24)
            ZStack(alignment: .topLeading) {
                line(words, .medium, .semibold)
                    .foregroundStyle(PermissionGuideLook.textPrimary)
                    .visible(state == .current && !isWrong)
                line(words, .regular, .regular)
                    .foregroundStyle(PermissionGuideLook.textSecondary)
                    .visible(state != .current)
                if let astray {
                    line(astray, .medium, .semibold)
                        .foregroundStyle(PermissionGuideLook.textPrimary)
                        .visible(isWrong)
                }
            }
            .animation(reduceMotion ? nil : PermissionGuideLook.change, value: state)
            .animation(reduceMotion ? nil : PermissionGuideLook.change, value: isWrong)
        }
        .padding(.leading, 11)
        .padding(.trailing, 4)
        .padding(.vertical, 4)
    }

    private func line(_ words: String, _ weight: Font.Weight, _ emphasis: Font.Weight) -> some View {
        Text(PermissionGuideSteps.text(words, emphasis: emphasis))
            .font(.system(size: PermissionGuideLook.textSize, weight: weight))
            .tracking(PermissionGuideLook.tracking)
            .fixedSize(horizontal: false, vertical: true)
            .frame(minHeight: PermissionGuideLook.lineHeight)
    }
}

private extension View {
    /// Keeps the room of a hidden view.
    func visible(_ isVisible: Bool) -> some View {
        opacity(isVisible ? 1 : 0).accessibilityHidden(!isVisible)
    }
}

struct PermissionGuideRowStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { Face(configuration: configuration) }

    private struct Face: View {
        let configuration: Configuration
        @Environment(\.accessibilityReduceMotion) private var reduceMotion
        @State private var isHovered = false

        var body: some View {
            let shape = RoundedRectangle(cornerRadius: PermissionGuideLook.rowRadius, style: .continuous)
            configuration.label
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(shape.fill(PermissionGuideLook.hover.opacity(isHovered ? 1 : 0)))
                .contentShape(shape)
                .scaleEffect(configuration.isPressed && !reduceMotion ? 0.98 : 1) // css_button_press_scale
                .modifier(PointingHandHoverModifier(isHovered: $isHovered))
                .animation(PermissionGuideLook.change, value: isHovered)
                .animation(PermissionGuideLook.change, value: configuration.isPressed)
        }
    }
}
