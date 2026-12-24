import AppKit
import SwiftUI

// MARK: - Tokens

enum StudioTheme {
    /// Base canvas. Every region sits on this flat color; structure comes from hairlines, not boxes.
    static let background = Color(red: 0.075, green: 0.080, blue: 0.090)
    /// Slightly raised surface for side panes (inspector, tune control).
    static let surface = Color(red: 0.095, green: 0.100, blue: 0.112)
    /// Selection / hover wash.
    static let selection = Color.white.opacity(0.055)
    static let hover = Color.white.opacity(0.04)
    static let hairline = Color.white.opacity(0.08)
    static let control = Color.white.opacity(0.06)

    static let accent = Color(red: 0.49, green: 0.70, blue: 0.90)
    static let success = Color(red: 0.36, green: 0.80, blue: 0.52)
    static let warning = Color(red: 0.99, green: 0.66, blue: 0.12)
    static let danger = Color(red: 0.96, green: 0.38, blue: 0.33)

    static let strongText = Color.white.opacity(0.92)
    static let secondaryText = Color.white.opacity(0.62)
    static let mutedText = Color.white.opacity(0.42)

    static let radius: CGFloat = 5
    static let gutter: CGFloat = 16
}

// MARK: - Layout primitives

struct Hairline: View {
    enum Axis { case horizontal, vertical }
    var axis: Axis = .horizontal

    var body: some View {
        Rectangle()
            .fill(StudioTheme.hairline)
            .frame(width: axis == .vertical ? 1 : nil, height: axis == .horizontal ? 1 : nil)
    }
}

/// Flat section: a quiet title, optional trailing accessory, then content. No container chrome.
struct StudioSection<Content: View, Accessory: View>: View {
    let title: String
    @ViewBuilder let accessory: Accessory
    @ViewBuilder let content: Content

    init(
        _ title: String,
        @ViewBuilder accessory: () -> Accessory = { EmptyView() },
        @ViewBuilder content: () -> Content
    ) {
        self.title = title
        self.accessory = accessory()
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                StudioSectionTitle(title)
                Spacer(minLength: 0)
                accessory
            }
            .frame(minHeight: 20)
            content
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct StudioSectionTitle: View {
    let title: String

    init(_ title: String) {
        self.title = title
    }

    var body: some View {
        Text(title)
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(StudioTheme.mutedText)
    }
}

/// Settings-style row: right-aligned label column, control on the right.
struct StudioFormRow<Content: View>: View {
    let label: String
    let labelWidth: CGFloat
    @ViewBuilder let content: Content

    init(_ label: String, labelWidth: CGFloat = 140, @ViewBuilder content: () -> Content) {
        self.label = label
        self.labelWidth = labelWidth
        self.content = content()
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(label)
                .font(.system(size: 12))
                .foregroundStyle(StudioTheme.secondaryText)
                .frame(width: labelWidth, alignment: .trailing)
            content
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

struct StatusDot: View {
    let color: Color
    var size: CGFloat = 7

    var body: some View {
        Circle()
            .fill(color)
            .frame(width: size, height: size)
            .shadow(color: color.opacity(0.6), radius: color == StudioTheme.mutedText ? 0 : 3)
    }
}

/// Compact key/value line used for status and telemetry readouts.
struct StudioReadout: View {
    let label: String
    let value: String
    var tint: Color = StudioTheme.strongText

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(label)
                .font(.system(size: 11))
                .foregroundStyle(StudioTheme.mutedText)
                .frame(width: 92, alignment: .leading)
            Text(value)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(tint)
                .lineLimit(1)
                .truncationMode(.middle)
                .textSelection(.enabled)
            Spacer(minLength: 0)
        }
        .padding(.vertical, 5)
        .overlay(alignment: .bottom) { Hairline() }
    }
}

/// Muted icon + single line, used where a pane has nothing to show.
struct StudioEmptyState<Action: View>: View {
    let systemImage: String
    let message: String
    @ViewBuilder let action: Action

    init(systemImage: String, message: String, @ViewBuilder action: () -> Action = { EmptyView() }) {
        self.systemImage = systemImage
        self.message = message
        self.action = action()
    }

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: systemImage)
                .font(.system(size: 22, weight: .light))
                .foregroundStyle(StudioTheme.mutedText)
            Text(message)
                .font(.system(size: 12))
                .foregroundStyle(StudioTheme.secondaryText)
                .multilineTextAlignment(.center)
            action
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - Buttons

struct StudioPrimaryButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 12, weight: .semibold))
            .padding(.horizontal, 10)
            .frame(height: 24)
            .background(
                RoundedRectangle(cornerRadius: StudioTheme.radius, style: .continuous)
                    .fill(isEnabled ? StudioTheme.accent : StudioTheme.control)
            )
            .foregroundStyle(isEnabled ? Color(red: 0.05, green: 0.07, blue: 0.09) : StudioTheme.mutedText)
            .opacity(configuration.isPressed ? 0.8 : 1)
    }
}

struct StudioSecondaryButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 12, weight: .medium))
            .padding(.horizontal, 10)
            .frame(height: 24)
            .background(
                RoundedRectangle(cornerRadius: StudioTheme.radius, style: .continuous)
                    .fill(Color.white.opacity(configuration.isPressed ? 0.10 : 0.06))
            )
            .foregroundStyle(isEnabled ? StudioTheme.strongText : StudioTheme.mutedText)
    }
}

struct StudioDestructiveButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 12, weight: .semibold))
            .padding(.horizontal, 10)
            .frame(height: 24)
            .background(
                RoundedRectangle(cornerRadius: StudioTheme.radius, style: .continuous)
                    .fill(StudioTheme.danger.opacity(configuration.isPressed ? 0.28 : 0.16))
            )
            .foregroundStyle(isEnabled ? StudioTheme.danger : StudioTheme.mutedText)
    }
}

/// Borderless icon button with a hover wash. Always pair with `.help(...)`.
struct StudioIconButtonStyle: ButtonStyle {
    var size: CGFloat = 26
    var tint: Color = StudioTheme.secondaryText
    var isActive: Bool = false

    func makeBody(configuration: Configuration) -> some View {
        StudioIconButtonBody(configuration: configuration, size: size, tint: tint, isActive: isActive)
    }
}

private struct StudioIconButtonBody: View {
    let configuration: ButtonStyleConfiguration
    let size: CGFloat
    let tint: Color
    let isActive: Bool
    @Environment(\.isEnabled) private var isEnabled
    @State private var isHovering = false

    var body: some View {
        configuration.label
            .font(.system(size: 12, weight: .medium))
            .frame(width: size, height: size)
            .foregroundStyle(foreground)
            .background(
                RoundedRectangle(cornerRadius: StudioTheme.radius, style: .continuous)
                    .fill(background)
            )
            .contentShape(Rectangle())
            .onHover { isHovering = $0 }
    }

    private var foreground: Color {
        guard isEnabled else { return StudioTheme.mutedText.opacity(0.5) }
        if isActive { return StudioTheme.accent }
        return isHovering ? StudioTheme.strongText : tint
    }

    private var background: Color {
        guard isEnabled else { return .clear }
        if configuration.isPressed { return Color.white.opacity(0.10) }
        if isActive { return StudioTheme.accent.opacity(0.14) }
        return isHovering ? StudioTheme.hover : .clear
    }
}

/// Row that highlights on hover; used for list items that act as buttons.
struct StudioRowButtonStyle: ButtonStyle {
    var isSelected: Bool = false

    func makeBody(configuration: Configuration) -> some View {
        StudioRowButtonBody(configuration: configuration, isSelected: isSelected)
    }
}

private struct StudioRowButtonBody: View {
    let configuration: ButtonStyleConfiguration
    let isSelected: Bool
    @State private var isHovering = false

    var body: some View {
        configuration.label
            .contentShape(Rectangle())
            .background(
                RoundedRectangle(cornerRadius: StudioTheme.radius, style: .continuous)
                    .fill(isSelected ? StudioTheme.selection : (isHovering || configuration.isPressed ? StudioTheme.hover : .clear))
            )
            .onHover { isHovering = $0 }
    }
}

// MARK: - Inline menu picker

/// Borderless menu that reads as plain text until hovered, keeping dense strips calm.
struct StudioInlinePicker<Value: Hashable>: View {
    let options: [Value]
    @Binding var selection: Value
    let title: (Value) -> String
    var tint: Color = StudioTheme.strongText

    var body: some View {
        Menu {
            Picker("", selection: $selection) {
                ForEach(options, id: \.self) { option in
                    Text(title(option)).tag(option)
                }
            }
            .pickerStyle(.inline)
            .labelsHidden()
        } label: {
            Text(title(selection))
                .font(.system(size: 12))
                .foregroundStyle(tint)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.visible)
        .tint(tint)
        .fixedSize()
    }
}

// MARK: - Title bar controls

extension View {
    /// Keeps a control inside the title bar area from starting a window drag. Without this, a click
    /// with slight pointer movement drags the window, and macOS restores a snapped window's old size.
    func preventsWindowDrag() -> some View {
        background(WindowDragBlocker())
    }
}

private struct WindowDragBlocker: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView {
        let view = BlockerControl()
        view.setAccessibilityElement(false)
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {}

    /// Must be an `NSControl`: AppKit leaves controls out of the title bar's drag region, but ignores
    /// `mouseDownCanMoveWindow` on a plain `NSView` there. SwiftUI still handles the clicks.
    private final class BlockerControl: NSControl {
        override var mouseDownCanMoveWindow: Bool { false }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}
