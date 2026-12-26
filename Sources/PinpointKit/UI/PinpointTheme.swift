import AppKit
import SwiftUI

/// Disciplined monochrome design system for Pinpoint.
///
/// Peripheral capture chrome (HUD, overlay, quick composer) lives in quiet smoked-obsidian dark glass.
/// Editorial surfaces (menubar popover, review document, settings) use calm macOS semantic neutrals.
/// A single restrained warm-ember accent is reserved strictly for live recording dots, whisper-thin
/// highlight borders, and active dictation states.
enum PinpointTheme {
    // MARK: - Accent (restrained warm ember — never chunky saturated buttons)

    /// Restrained warm vermilion/ember for tiny live dots, active mic waveforms, and crisp highlight frames.
    static let ember = Color(red: 0.96, green: 0.34, blue: 0.26)
    static let emberWash = ember.opacity(0.14)
    static let emberBorder = ember.opacity(0.42)

    // MARK: - Peripheral Dark Glass (HUD, Composer, Overlay Chrome)

    /// Deep warm-graphite obsidian glass tint layered over `.hudWindow` / `.ultraThickMaterial`.
    static let obsidian = Color(red: 0.082, green: 0.082, blue: 0.090)
    static let obsidianElevated = Color(red: 0.135, green: 0.135, blue: 0.145)
    static let darkHairline = Color.white.opacity(0.09)
    static let darkHairlineFocused = Color.white.opacity(0.24)
    static let darkDivider = Color.white.opacity(0.08)
    static let darkShadow = Color.black.opacity(0.34)
    static let darkSheen = LinearGradient(
        colors: [.white.opacity(0.07), .clear],
        startPoint: .top,
        endPoint: .bottom
    )

    // MARK: - Editorial Neutrals (MenuBar, Review, Settings)

    static let surface = Color.primary.opacity(0.038)
    static let surfaceElevated = Color.primary.opacity(0.06)
    static let surfaceHover = Color.primary.opacity(0.075)
    static let hairline = Color.primary.opacity(0.085)
    static let hairlineFocused = Color.primary.opacity(0.22)
    static let mutedPill = Color.primary.opacity(0.065)
    static let mutedPillSelected = Color.primary.opacity(0.12)
    static let canvasBackdrop = Color(red: 0.075, green: 0.075, blue: 0.082)

    // MARK: - Semantic Status (high contrast in both light and dark appearances)

    static let success = adaptive(
        light: NSColor(srgbRed: 0.10, green: 0.48, blue: 0.26, alpha: 1),
        dark: NSColor(srgbRed: 0.36, green: 0.80, blue: 0.54, alpha: 1)
    )
    static let warning = adaptive(
        light: NSColor(srgbRed: 0.64, green: 0.37, blue: 0.05, alpha: 1),
        dark: NSColor(srgbRed: 0.95, green: 0.68, blue: 0.30, alpha: 1)
    )

    // MARK: - Muted Pin Type Dots (subtle indicator inside monochrome pills)

    static let polishDot = adaptive(
        light: NSColor(srgbRed: 0.74, green: 0.46, blue: 0.12, alpha: 1),
        dark: NSColor(srgbRed: 0.92, green: 0.68, blue: 0.34, alpha: 1)
    )
    static let ideaDot = adaptive(
        light: NSColor(srgbRed: 0.24, green: 0.44, blue: 0.72, alpha: 1),
        dark: NSColor(srgbRed: 0.52, green: 0.70, blue: 0.94, alpha: 1)
    )

    private static func adaptive(light: NSColor, dark: NSColor) -> Color {
        Color(nsColor: NSColor(name: nil) { $0.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light })
    }

    // MARK: - Formatters

    @MainActor
    private static let relativeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        formatter.doesRelativeDateFormatting = true
        return formatter
    }()

    @MainActor
    static func relativeDate(_ date: Date) -> String { relativeFormatter.string(from: date) }

    static func pinCount(_ count: Int) -> String { count == 1 ? "1 pin" : "\(count) pins" }

    static func byteCount(_ bytes: Int) -> String { Int64(bytes).formatted(.byteCount(style: .file)) }

    /// `MM:SS`, or `H:MM:SS` from one hour.
    static func clock(_ interval: TimeInterval) -> String {
        let total = max(0, Int(interval))
        let (hours, minutes, seconds) = (total / 3600, total / 60 % 60, total % 60)
        return hours > 0
            ? String(format: "%d:%02d:%02d", hours, minutes, seconds)
            : String(format: "%02d:%02d", minutes, seconds)
    }
}

extension PinType {
    /// Compact editorial label for muted pill selectors (`Bug · Polish · Idea`).
    var shortLabel: String {
        switch self {
        case .bug: "Bug"
        case .uxPolish: "Polish"
        case .idea: "Idea"
        }
    }

    /// Subtle dot tint inside monochrome chips.
    var dotColor: Color {
        switch self {
        case .bug: PinpointTheme.ember
        case .uxPolish: PinpointTheme.polishDot
        case .idea: PinpointTheme.ideaDot
        }
    }

    var symbol: String {
        switch self {
        case .bug: "ladybug.fill"
        case .uxPolish: "paintbrush.pointed.fill"
        case .idea: "lightbulb.fill"
        }
    }
}

// MARK: - Shared Indicators & Micro-Visuals

struct ShortcutBadge: View {
    let keys: String
    var fontSize: CGFloat = 10.5
    var opacity: Double = 0.62

    init(_ keys: String, fontSize: CGFloat = 10.5, opacity: Double = 0.62) {
        self.keys = keys
        self.fontSize = fontSize
        self.opacity = opacity
    }

    var body: some View {
        HStack(spacing: 0) {
            if keys.first?.isLetter == true {
                Text(keys)
            } else {
                // SF Mono draws ⌘ and ⇧ wider than its own cell, so they overlap unless each key gets a slot.
                ForEach(Array(keys.enumerated()), id: \.offset) { _, key in
                    Text(String(key)).frame(width: fontSize)
                }
            }
        }
        .font(.system(size: fontSize, weight: .medium, design: .monospaced))
        .opacity(opacity)
        .accessibilityHidden(true)
    }
}

/// Understated keycap pill used in whisper guides and shortcut tables.
struct KeycapPill: View {
    let keys: String

    init(_ keys: String) { self.keys = keys }

    var body: some View {
        ShortcutBadge(keys, fontSize: 10.5, opacity: 0.85)
            .padding(.horizontal, 6)
            .frame(height: 20)
            .background(PinpointTheme.mutedPill, in: .rect(cornerRadius: 5, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .strokeBorder(PinpointTheme.hairline, lineWidth: 0.75)
            }
    }
}

struct ElapsedTime: View {
    let startedAt: Date

    init(since startedAt: Date) { self.startedAt = startedAt }

    var body: some View {
        TimelineView(.periodic(from: startedAt, by: 1)) { context in
            Text(PinpointTheme.clock(context.date.timeIntervalSince(startedAt) + 0.05))
                .monospacedDigit()
        }
    }
}

/// Pulses in the render server through Core Animation. A repeating SwiftUI animation would redraw on the
/// main thread for the whole session.
struct RecordingIndicator: View {
    var diameter: CGFloat = 6.5

    var body: some View {
        PulsingDisc(diameter: diameter)
            .accessibilityElement()
            .accessibilityLabel("Recording")
    }
}

struct PulsingDisc: View {
    let diameter: CGFloat
    var opacity: Float = 1

    var body: some View {
        PulsingLayer(diameter: diameter, opacity: opacity).frame(width: diameter, height: diameter)
    }

    private struct PulsingLayer: NSViewRepresentable {
        let diameter: CGFloat
        let opacity: Float
        func makeNSView(context: Context) -> PulsingView { PulsingView(diameter: diameter, opacity: opacity) }
        func updateNSView(_ view: PulsingView, context: Context) {}
    }

    private final class PulsingView: NSView {
        /// A sublayer, because SwiftUI resets the corner radius of the backing layer.
        private let disc = CALayer()
        private let diameter: CGFloat

        init(diameter: CGFloat, opacity: Float) {
            self.diameter = diameter
            super.init(frame: .zero)
            disc.opacity = opacity
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            wantsLayer = true
            disc.frame = CGRect(x: 0, y: 0, width: diameter, height: diameter)
            disc.cornerRadius = diameter / 2
            disc.backgroundColor = NSColor(PinpointTheme.ember).cgColor
            if disc.superlayer == nil { layer?.addSublayer(disc) }
            disc.removeAllAnimations()
            guard window != nil, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
            let pulse = CABasicAnimation(keyPath: "opacity")
            pulse.fromValue = disc.opacity
            pulse.toValue = disc.opacity * 0.28
            pulse.duration = 1.05
            pulse.autoreverses = true
            pulse.repeatCount = .infinity
            pulse.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            pulse.isRemovedOnCompletion = false
            disc.add(pulse, forKey: "pulse")
        }
    }
}

/// Wispr Flow-inspired 5-bar audio waveform. Given a `level`, the bars follow the microphone: dots in silence, crisp
/// bars while speaking. Without one, they breathe on their own, driven by Core Animation in the render server.
/// Pauses cleanly whenever `isActive` is false or the hosting window closes, keeping main-thread CPU near 0%.
struct AudioWaveform: View {
    let isActive: Bool
    /// 0…1 microphone level; nil breathes instead.
    var level: Float?
    var color: Color = PinpointTheme.ember
    var width: CGFloat = 17
    var height: CGFloat = 12

    var body: some View {
        WaveformLayer(isActive: isActive, level: level, color: color, size: CGSize(width: width, height: height))
            .frame(width: width, height: height)
            .accessibilityHidden(true)
    }

    private struct WaveformLayer: NSViewRepresentable {
        let isActive: Bool
        let level: Float?
        let color: Color
        let size: CGSize

        func makeNSView(context: Context) -> WaveformView {
            WaveformView(isActive: isActive, level: level, color: NSColor(color), size: size)
        }

        func updateNSView(_ view: WaveformView, context: Context) {
            view.update(isActive: isActive, level: level, color: NSColor(color))
        }
    }

    private final class WaveformView: NSView {
        private static let barCount = 5
        private static let barWidth: CGFloat = 1.8
        /// Organic resting heights (outer bars shortest, center bar tallest).
        private static let restFractions: [CGFloat] = [0.30, 0.55, 0.80, 0.50, 0.30]
        /// Staggered breathing curves per bar for natural peripheral motion.
        private static let keyframeSets: [[CGFloat]] = [
            [0.26, 0.72, 0.34, 0.58, 0.26],
            [0.42, 0.94, 0.38, 0.78, 0.42],
            [0.34, 0.86, 1.00, 0.44, 0.34],
            [0.52, 0.34, 0.92, 0.48, 0.52],
            [0.28, 0.66, 0.30, 0.74, 0.28],
        ]
        private static let durations: [CFTimeInterval] = [0.82, 0.66, 0.92, 0.72, 0.86]
        /// How much of the level each bar shows, so a voice peaks in the middle.
        private static let levelWeights: [CGFloat] = [0.55, 0.85, 1.0, 0.8, 0.6]

        private var bars: [CALayer] = []
        private var isActive: Bool
        private var level: Float?
        private var barColor: NSColor
        private let viewSize: CGSize
        /// Advances with every level, so neighboring bars never move in lockstep.
        private var phase: CGFloat = 0

        init(isActive: Bool, level: Float?, color: NSColor, size: CGSize) {
            self.isActive = isActive
            self.level = level
            self.barColor = color
            self.viewSize = size
            super.init(frame: CGRect(origin: .zero, size: size))
            wantsLayer = true
            buildBars()
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }

        private func buildBars() {
            let spacing = (viewSize.width - CGFloat(Self.barCount) * Self.barWidth) / CGFloat(Self.barCount - 1)
            for index in 0..<Self.barCount {
                let bar = CALayer()
                let x = CGFloat(index) * (Self.barWidth + spacing) + Self.barWidth / 2
                let restHeight = max(2, viewSize.height * Self.restFractions[index])
                bar.bounds = CGRect(x: 0, y: 0, width: Self.barWidth, height: restHeight)
                bar.position = CGPoint(x: x, y: viewSize.height / 2)
                bar.cornerRadius = Self.barWidth / 2
                bars.append(bar)
            }
        }

        func update(isActive: Bool, level: Float?, color: NSColor) {
            barColor = color
            applyBarColor()
            let modeChanged = self.isActive != isActive || (self.level == nil) != (level == nil)
            self.isActive = isActive
            self.level = level
            if modeChanged { syncAnimations() } else if level != nil { applyLevel() }
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            wantsLayer = true
            for bar in bars where bar.superlayer == nil {
                layer?.addSublayer(bar)
            }
            applyBarColor()
            syncAnimations()
        }

        private func applyBarColor() {
            effectiveAppearance.performAsCurrentDrawingAppearance {
                let cgColor = barColor.cgColor
                for bar in bars { bar.backgroundColor = cgColor }
            }
        }

        private func syncAnimations() {
            for bar in bars { bar.removeAllAnimations() }
            if level != nil { return applyLevel() }
            guard isActive,
                  window != nil,
                  !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            else { return }

            for (index, bar) in bars.enumerated() {
                let anim = CAKeyframeAnimation(keyPath: "bounds.size.height")
                anim.values = Self.keyframeSets[index].map { max(2, viewSize.height * $0) }
                anim.duration = Self.durations[index]
                anim.repeatCount = .infinity
                anim.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                anim.isRemovedOnCompletion = false
                bar.add(anim, forKey: "wave")
            }
        }

        private func applyLevel() {
            let level = isActive ? CGFloat(level ?? 0) : 0
            let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            phase += 0.9
            CATransaction.begin()
            CATransaction.setAnimationDuration(reduceMotion ? 0 : 0.09)
            CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(name: .easeOut))
            for (index, bar) in bars.enumerated() {
                let jitter = reduceMotion ? 1 : 0.78 + 0.22 * sin(phase + CGFloat(index) * 1.7)
                let height = viewSize.height * level * Self.levelWeights[index] * jitter
                bar.bounds.size.height = max(Self.barWidth, height)
            }
            CATransaction.commit()
        }
    }
}

/// A waveform that follows the microphone. Observes only the meter, so its 30 updates a second redraw nothing else.
struct LiveAudioWaveform: View {
    @ObservedObject var meter: AudioLevelMeter
    var color: Color = PinpointTheme.ember
    var width: CGFloat = 17
    var height: CGFloat = 12

    var body: some View {
        AudioWaveform(isActive: true, level: meter.level, color: color, width: width, height: height)
    }
}

// MARK: - Muted Pin Type Selector

/// Monochrome muted pill (`Bug · Polish · Idea`) shared by the quick composer and the review window.
struct TypeChip: View {
    let type: PinType
    let isSelected: Bool
    var onDarkSurface: Bool = false
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Circle()
                    .fill(isSelected ? type.dotColor : mutedDotColor)
                    .frame(width: 5.5, height: 5.5)
                Text(type.shortLabel)
                    .font(.system(size: 11.5, weight: isSelected ? .medium : .regular))
                    .foregroundStyle(labelColor)
            }
            .padding(.horizontal, 9)
            .frame(height: 24)
            .background(pillFill, in: .capsule)
            .overlay {
                Capsule().strokeBorder(pillBorder, lineWidth: 0.75)
            }
            .contentShape(.capsule)
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .accessibilityLabel(type.label)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private var mutedDotColor: Color {
        onDarkSurface ? .white.opacity(0.28) : .primary.opacity(0.22)
    }

    private var labelColor: Color {
        if onDarkSurface {
            return isSelected ? .white.opacity(0.95) : .white.opacity(isHovered ? 0.78 : 0.56)
        }
        return isSelected ? .primary : .secondary
    }

    private var pillFill: Color {
        if onDarkSurface {
            if isSelected { return .white.opacity(0.13) }
            return isHovered ? .white.opacity(0.07) : .white.opacity(0.03)
        }
        if isSelected { return PinpointTheme.mutedPillSelected }
        return isHovered ? PinpointTheme.surfaceHover : PinpointTheme.surface
    }

    private var pillBorder: Color {
        if onDarkSurface {
            return isSelected ? .white.opacity(0.16) : .white.opacity(0.06)
        }
        return isSelected ? PinpointTheme.hairlineFocused.opacity(0.6) : PinpointTheme.hairline
    }
}

// MARK: - Tactile Monochrome Button Styles

/// Instant pressed feedback and no dimming when the window isn't key (the floating HUD never is).
struct TactileButtonStyle: ButtonStyle {
    enum Prominence {
        /// Clean monochrome hero action (inverted ink/surface).
        case strong
        /// Subtle translucent neutral button with whisper hairline border.
        case quiet
        /// Transparent until hovered.
        case ghost
    }

    let prominence: Prominence
    let cornerRadius: CGFloat
    var fontSize: CGFloat = 12.5
    var onDarkSurface: Bool = false
    @Environment(\.isEnabled) private var isEnabled

    init(
        _ prominence: Prominence,
        cornerRadius: CGFloat = 8,
        fontSize: CGFloat = 12.5,
        onDarkSurface: Bool = false
    ) {
        self.prominence = prominence
        self.cornerRadius = cornerRadius
        self.fontSize = fontSize
        self.onDarkSurface = onDarkSurface
    }

    func makeBody(configuration: Configuration) -> some View {
        HoverReader { isHovered in
            configuration.label
                .font(.system(size: fontSize, weight: prominence == .strong ? .semibold : .medium))
                .foregroundStyle(foreground(isHovered: isHovered))
                .background {
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .fill(fill(isHovered: isHovered, isPressed: configuration.isPressed))
                }
                .overlay {
                    if let stroke = border(isHovered: isHovered) {
                        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                            .strokeBorder(stroke, lineWidth: 0.75)
                    }
                }
                .contentShape(.rect(cornerRadius: cornerRadius))
                .scaleEffect(configuration.isPressed ? 0.98 : 1)
                .opacity(isEnabled ? (configuration.isPressed ? 0.86 : 1) : 0.42)
                .animation(.easeOut(duration: 0.09), value: configuration.isPressed)
        }
    }

    private func foreground(isHovered: Bool) -> Color {
        switch prominence {
        case .strong:
            onDarkSurface ? Color(white: 0.08) : Color(nsColor: .windowBackgroundColor)
        case .quiet:
            onDarkSurface ? .white.opacity(isHovered ? 0.96 : 0.80) : .primary
        case .ghost:
            onDarkSurface ? .white.opacity(isHovered ? 0.94 : 0.64) : (isHovered ? .primary : .secondary)
        }
    }

    private func fill(isHovered: Bool, isPressed: Bool) -> Color {
        switch prominence {
        case .strong:
            if onDarkSurface {
                return .white.opacity(isPressed ? 0.84 : isHovered ? 0.98 : 0.92)
            }
            return .primary.opacity(isPressed ? 0.82 : isHovered ? 0.89 : 0.96)
        case .quiet:
            if onDarkSurface {
                return .white.opacity(isPressed ? 0.14 : isHovered ? 0.11 : 0.065)
            }
            return .primary.opacity(isPressed ? 0.12 : isHovered ? 0.085 : 0.05)
        case .ghost:
            if onDarkSurface {
                return .white.opacity(isPressed ? 0.12 : isHovered ? 0.085 : 0)
            }
            return .primary.opacity(isPressed ? 0.10 : isHovered ? 0.06 : 0)
        }
    }

    private func border(isHovered: Bool) -> Color? {
        switch prominence {
        case .strong, .ghost:
            nil
        case .quiet:
            onDarkSurface
                ? .white.opacity(isHovered ? 0.14 : 0.08)
                : .primary.opacity(isHovered ? 0.12 : 0.075)
        }
    }
}

struct IconButtonStyle: ButtonStyle {
    var size: CGFloat = 24

    func makeBody(configuration: Configuration) -> some View {
        HoverReader { isHovered in
            configuration.label
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(isHovered ? .primary : .secondary)
                .frame(width: size, height: size)
                .background(
                    .primary.opacity(configuration.isPressed ? 0.12 : isHovered ? 0.075 : 0),
                    in: .rect(cornerRadius: 6, style: .continuous)
                )
                .contentShape(.rect)
        }
    }
}

struct HoverReader<Content: View>: View {
    @ViewBuilder let content: (Bool) -> Content
    @State private var isHovered = false

    var body: some View {
        content(isHovered).onHover { isHovered = $0 }
    }
}

// MARK: - Window & Glass Primitives

/// Behind-window glass that stays vibrant in windows that never become active.
struct GlassBackground: NSViewRepresentable {
    var material: NSVisualEffectView.Material = .hudWindow
    /// Clips through `maskImage`, which the window shadow follows; a layer corner radius would leave square shadows.
    var cornerRadius: CGFloat = 0

    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = material
        view.blendingMode = .behindWindow
        view.state = cornerRadius > 0 ? .active : .followsWindowActiveState
        if cornerRadius > 0 {
            let radius = cornerRadius
            let side = radius * 2 + 1
            let mask = NSImage(size: NSSize(width: side, height: side), flipped: false) { rect in
                NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
                return true
            }
            mask.capInsets = NSEdgeInsets(top: radius, left: radius, bottom: radius, right: radius)
            mask.resizingMode = .stretch
            view.maskImage = mask
        }
        return view
    }

    func updateNSView(_ view: NSVisualEffectView, context: Context) {}
}

/// Edit shortcuts for windows shown while no Edit menu is active, as in a menubar-only app. Without them ⌘V does
/// nothing in the API key field or the pin composer.
@MainActor
enum EditingShortcuts {
    static func perform(_ event: NSEvent, in window: NSWindow) -> Bool {
        let flags = event.modifierFlags.intersection([.command, .shift, .option, .control])
        let action: Selector? = switch (flags, event.charactersIgnoringModifiers?.lowercased()) {
        case (.command, "x"): #selector(NSText.cut(_:))
        case (.command, "c"): #selector(NSText.copy(_:))
        case (.command, "v"): #selector(NSText.paste(_:))
        case (.command, "a"): #selector(NSText.selectAll(_:))
        case (.command, "z"): Selector(("undo:"))
        case ([.command, .shift], "z"): Selector(("redo:"))
        case (.command, "w"): window.styleMask.contains(.closable) ? #selector(NSWindow.performClose(_:)) : nil
        default: nil
        }
        guard let action else { return false }
        return NSApp.sendAction(action, to: nil, from: window)
    }
}

final class EditableWindow: NSWindow {
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        super.performKeyEquivalent(with: event) || EditingShortcuts.perform(event, in: self)
    }
}
