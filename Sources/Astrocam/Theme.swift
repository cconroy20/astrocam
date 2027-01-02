import SwiftUI
import AppKit

/// A dark instrument-panel look, kept dark at all times so the screen stays dim at the telescope:
/// charcoal panels, a near-black image area, a light periwinkle as the one accent, monospaced
/// headings and readouts, flat square-cornered buttons. Data colors avoid red/green pairs.
enum Theme {
    static let accent = hex(0x9FA8F5)          // light periwinkle
    static let accentSoft = hex(0x23263D)
    static let selected = hex(0xA9B1BC)        // a chosen segment or value: neutral, so the accent marks only actions
    static let onSelected = hex(0x121417)
    static let onAccent = hex(0x13152A)        // dark text on the accent
    static let paper = hex(0x141619)           // toolbar and status bar
    static let panel = hex(0x1B1E22)           // side columns
    static let canvas = hex(0x08090A)          // behind the image
    static let heading = hex(0x8C939E)
    static let rule = hex(0x2B2F35)
    static let chip = hex(0x24282E)
    static let chipHover = hex(0x2E333A)
    static let text = hex(0xDADDE2)

    static let line = hex(0xE6E8EB)            // near white: temperature, FWHM (blue is the accent)
    static let second = hex(0xE69F00)          // amber: flux aperture, display levels
    static let warn = hex(0xE5652A)            // vermilion: saturation, errors
    static let gray = hex(0x8C8C8C)
    static let fill = hex(0x9AA3AF)            // histogram bars

    static func hex(_ v: UInt32) -> Color { Color(nsColor: rgb(v)) }

    static func rgb(_ hex: UInt32) -> NSColor {
        NSColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
                blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
    }

    static let mono = Font.system(size: 13.5, design: .monospaced)
}

/// Flat, square-cornered buttons: a charcoal face with a hairline edge, lighter under the pointer. `active` fills
/// the button light blue (the main action); `selected` marks the chosen value in a row of choices in neutral gray.
struct ChipStyle: ButtonStyle {
    var active = false
    var selected = false
    func makeBody(configuration: Configuration) -> some View { ChipBody(configuration: configuration, active: active, selected: selected) }
}

private struct ChipBody: View {
    let configuration: ButtonStyle.Configuration
    let active: Bool
    let selected: Bool
    @Environment(\.isEnabled) private var enabled
    @State private var hover = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 3, style: .continuous)
        configuration.label
            .font(.system(size: 13.5, weight: active || selected ? .semibold : .regular))
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .foregroundStyle(active ? Theme.onAccent : selected ? Theme.onSelected : Theme.text)
            .background(shape.fill(active ? Theme.accent : selected ? Theme.selected : (hover && enabled ? Theme.chipHover : Theme.chip)))
            .overlay(shape.strokeBorder(active ? Theme.accent : selected ? Theme.selected : Theme.rule, lineWidth: 1))
            .opacity(enabled ? (configuration.isPressed ? 0.75 : 1) : 0.4)
            .contentShape(shape)
            .onHover { hover = $0 }
    }
}

/// A row of choices drawn to match the buttons: the chosen segment light gray with dark text, the rest charcoal.
/// The system segmented control draws its own selection color, so it is not used.
struct Segmented<T: Hashable>: View {
    @Binding var selection: T
    let options: [(T, String)]
    var fill = false
    /// Options that cannot be chosen now, each with the reason, shown as the option's help.
    var unavailable: [T: String] = [:]
    @Environment(\.isEnabled) private var enabled

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 3, style: .continuous)
        HStack(spacing: 0) {
            ForEach(Array(options.enumerated()), id: \.offset) { i, o in
                let on = o.0 == selection
                if i > 0 { Rectangle().fill(Theme.rule).frame(width: 1) }
                Button { if unavailable[o.0] == nil { selection = o.0 } } label: {
                    Text(o.1)
                        .font(.system(size: 13.5, weight: on ? .semibold : .regular))
                        .foregroundStyle(on ? Theme.onSelected : Theme.text)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .frame(maxWidth: fill ? .infinity : nil)
                        .background(on ? Theme.selected : Theme.chip)
                        .opacity(unavailable[o.0] == nil ? 1 : 0.4)
                        .contentShape(Rectangle())
                }
                .buttonStyle(BareStyle())
                .accessibilityAddTraits(on ? .isSelected : [])
                .modifier(Tip(text: unavailable[o.0]))
            }
        }
        .fixedSize(horizontal: !fill, vertical: true)
        .clipShape(shape)
        .overlay(shape.strokeBorder(Theme.rule, lineWidth: 1))
        .opacity(enabled ? 1 : 0.4)
    }
}

/// A button that draws only its label, for controls with a look of their own. Being a button, it can be reached from the
/// keyboard and by VoiceOver.
struct BareStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { configuration.label.opacity(configuration.isPressed ? 0.75 : 1) }
}

/// Help text on a view, only when there is some, so an outer help still shows over the rest.
struct Tip: ViewModifier {
    let text: String?
    func body(content: Content) -> some View {
        if let text { content.help(text) } else { content }
    }
}

/// A section of a side column. The header bar is a button that collapses or expands the section; the app
/// remembers each section's state by its title.
struct Panel<Content: View>: View {
    let title: String
    /// A short note after the title, always shown ("simulated").
    let tag: String?
    /// The current values in one line, shown under the title while the section is collapsed.
    let summary: String?
    let onExpand: (() -> Void)?
    @ViewBuilder var content: Content
    @AppStorage private var open: Bool
    /// Snapshot hook: ASTRO_EXPAND=1 draws every section open without changing the saved state.
    private static var expandAll: Bool { ProcessInfo.processInfo.environment["ASTRO_EXPAND"] != nil }

    init(_ title: String, collapsed: Bool = false, tag: String? = nil, summary: String? = nil, onExpand: (() -> Void)? = nil,
         @ViewBuilder content: () -> Content) {
        self.title = title
        self.tag = tag
        self.summary = summary
        self.onExpand = onExpand
        self.content = content()
        _open = AppStorage(wrappedValue: !collapsed, "panel." + title)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                withAnimation(.easeOut(duration: 0.15)) { open.toggle() }
                if open { onExpand?() }
            } label: {
                HStack(spacing: 8) {
                    Rectangle().fill(Theme.accent).frame(width: 3, height: !open && summary != nil ? 32 : 15)
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            Text(title.uppercased())
                                .font(.system(size: 13.5, weight: .semibold, design: .monospaced))
                                .tracking(1.4)
                                .foregroundStyle(Theme.text)
                            if let tag { Text(tag).font(.system(size: 12.5)).foregroundStyle(Theme.heading) }
                        }
                        if !open, let summary {
                            Text(summary).font(.system(size: 12.5)).foregroundStyle(Theme.heading)
                                .lineLimit(1).truncationMode(.tail)
                        }
                    }
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Theme.heading)
                        .rotationEffect(.degrees(open ? 90 : 0))
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 9)
                .background(Theme.chip)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(open ? "Collapse" : "Expand")
            if open || Self.expandAll {
                VStack(alignment: .leading, spacing: 8) { content }
                    .padding(.horizontal, 14)
                    .padding(.top, 10)
                    .padding(.bottom, 12)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay(alignment: .bottom) { Rectangle().fill(Theme.rule).frame(height: 1) }
    }
}

/// A label and a value on one line, the value right-aligned in monospaced digits.
struct Readout: View {
    let label: String, value: String
    var tint: Color? = nil
    init(_ label: String, _ value: String, tint: Color? = nil) { self.label = label; self.value = value; self.tint = tint }
    var body: some View {
        HStack {
            Text(label).foregroundStyle(.secondary)
            Spacer(minLength: 6)
            Text(value).font(Theme.mono).foregroundStyle(tint ?? Theme.text)
        }
        .font(.system(size: 13.5))
    }
}

/// A number field with a fixed width. By default the value updates as the user types, which suits a value the
/// app only reads when a button is pressed. With `live: false` the field keeps a local draft and commits on
/// Return or when focus leaves, for a value that reaches the camera or starts a long computation at once: a
/// half-typed 8 on the way to 80 must not be sent. Expose and Save end any typing first, so a draft is never lost.
struct NumberField: View {
    let title: String
    @Binding var value: Double
    var width: CGFloat = 64
    var format: FloatingPointFormatStyle<Double> = .number.precision(.fractionLength(0...6)).grouping(.never)
    /// Values below this are raised to it. With a live field the text being typed is left alone and shows the
    /// minimum once the field loses focus or Return is pressed.
    var minimum: Double? = nil
    var live = true
    @State private var text = ""
    @FocusState private var focused: Bool

    private func parse(_ t: String) -> Double? {
        Double(t.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: "."))
    }

    private func commit() {
        if var v = parse(text) {
            if let m = minimum { v = max(v, m) }
            if v != value { value = v }
        }
        text = value.formatted(format)
    }

    var body: some View {
        TextField(title, text: $text)
            .focused($focused)
            .textFieldStyle(.roundedBorder)
            .multilineTextAlignment(.trailing)
            .frame(width: width)
            .font(.system(size: 13.5).monospacedDigit())
            .onAppear { text = value.formatted(format) }
            .onChange(of: text) { _, t in
                guard live, var v = parse(t) else { return }
                if let m = minimum { v = max(v, m) }
                if v != value { value = v }
            }
            .onChange(of: value) { _, v in
                // Show a value set elsewhere (a quick button, the histogram), but leave text being typed alone,
                // including text below the minimum.
                if !live { if !focused { text = v.formatted(format) }; return }
                let t = parse(text)
                let raisedWhileTyping = focused && minimum != nil && t != nil && t! < minimum! && v == minimum!
                if t != v && !raisedWhileTyping { text = v.formatted(format) }
            }
            .onChange(of: focused) { _, f in if !f { commit() } }
            .onSubmit { commit() }
    }
}

/// The integer version of `NumberField`, with the same `live` choice.
struct IntField: View {
    let title: String
    @Binding var value: Int
    var width: CGFloat = 56
    var live = true
    @State private var text = ""
    @FocusState private var focused: Bool

    private func commit() {
        if let v = Int(text.trimmingCharacters(in: .whitespaces)), v != value { value = v }
        text = String(value)
    }

    var body: some View {
        TextField(title, text: $text)
            .focused($focused)
            .textFieldStyle(.roundedBorder)
            .multilineTextAlignment(.trailing)
            .frame(width: width)
            .font(.system(size: 13.5).monospacedDigit())
            .onAppear { text = String(value) }
            .onChange(of: text) { _, t in if live, let v = Int(t.trimmingCharacters(in: .whitespaces)), v != value { value = v } }
            .onChange(of: value) { _, v in if Int(text) != v && (live || !focused) { text = String(v) } }
            .onChange(of: focused) { _, f in if !f { commit() } }
            .onSubmit { commit() }
    }
}

/// A text field that keeps what is typed in a local draft and commits it on Return or when focus leaves, so the
/// model never sees half-typed text. A value the model rejects (the binding keeps its old value) shows the old one again.
struct DraftText: View {
    let title: String
    @Binding var value: String
    var width: CGFloat? = nil
    @State private var draft = ""
    @FocusState private var focused: Bool

    private func commit() {
        value = draft.trimmingCharacters(in: .whitespaces)
        draft = value
    }

    var body: some View {
        TextField(title, text: $draft)
            .focused($focused)
            .textFieldStyle(.roundedBorder)
            .frame(width: width)
            .onAppear { draft = value }
            .onChange(of: value) { _, v in if !focused { draft = v } }
            .onChange(of: focused) { _, f in if !f { commit() } }
            .onSubmit { commit() }
    }
}
