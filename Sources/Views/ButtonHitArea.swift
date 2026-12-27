import SwiftUI

extension View {
    /// Apply inside the label so padding and the space between children are clickable.
    func buttonHitArea(minHeight: CGFloat = 28) -> some View {
        padding(.horizontal, 4)
            .frame(minHeight: minHeight)
            .buttonSurface()
    }

    /// Borderless menus draw their own indicator. Plain button menus need one in the label.
    @ViewBuilder func menuLabelWithIndicator() -> some View {
        if #available(macOS 13, *) {
            HStack(spacing: 4) {
                self
                Image(systemName: "chevron.down").font(.caption2.bold()).accessibilityHidden(true)
            }
        } else {
            self
        }
    }

    /// Button-style menus use the full label bounds, including the padding.
    @ViewBuilder func actionMenuStyle() -> some View {
        if #available(macOS 13, *) {
            menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
        } else {
            menuStyle(.borderlessButton)
        }
    }

    /// For labels that already define their size, including full-width rows.
    func buttonSurface(cornerRadius: CGFloat = 6) -> some View {
        modifier(ButtonSurface(cornerRadius: cornerRadius))
    }
}

private struct ButtonSurface: ViewModifier {
    @Environment(\.isEnabled) private var isEnabled
    @State private var hovered = false
    let cornerRadius: CGFloat

    func body(content: Content) -> some View {
        content
            .contentShape(Rectangle())
            .background(Color.primary.opacity(isEnabled && hovered ? 0.08 : 0),
                        in: RoundedRectangle(cornerRadius: cornerRadius))
            .onHover { hovered = $0 }
    }
}
