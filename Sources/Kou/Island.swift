import AppKit
import KouCore
import SwiftUI

@MainActor final class IslandModel: ObservableObject {
    enum Mode { case idle, recording, transcribing, message, done }
    @Published var progress: CGFloat = 0
    @Published var contentVisible = false
    /// Controls TimelineView scheduling so hidden panels burn 0% CPU.
    /// Defaults to true so offscreen demo renderers animate without toggling it.
    @Published var isVisible = true
    @Published var mode: Mode = .message
    @Published var text = ""
    @Published var levels = Array(repeating: CGFloat(0), count: 26)
    @Published var elapsed = "0.0s"
    @Published var nearLimit = false
    var doneStart = Date()
    @Published var notchWidth: CGFloat = 160
    @Published var notchHeight: CGFloat = 28
}

struct NotchShape: Shape {
    var progress: CGFloat
    let closedWidth: CGFloat
    let closedHeight: CGFloat
    var animatableData: CGFloat { get { progress } set { progress = newValue } }

    func path(in rect: CGRect) -> Path {
        let p = max(0, (progress - 0.12) / 0.88)
        let width = closedWidth + (304 - closedWidth) * p
        let height = closedHeight + 40 * p
        let top = 6 + 13 * p
        let bottom = 14 + 10 * p
        let left = (rect.width - width) / 2
        let right = (rect.width + width) / 2
        var path = Path()
        path.move(to: CGPoint(x: left, y: 0))
        path.addQuadCurve(to: CGPoint(x: left + top, y: top), control: CGPoint(x: left + top, y: 0))
        path.addLine(to: CGPoint(x: left + top, y: height - bottom))
        path.addQuadCurve(to: CGPoint(x: left + top + bottom, y: height), control: CGPoint(x: left + top, y: height))
        path.addLine(to: CGPoint(x: right - top - bottom, y: height))
        path.addQuadCurve(to: CGPoint(x: right - top, y: height - bottom), control: CGPoint(x: right - top, y: height))
        path.addLine(to: CGPoint(x: right - top, y: top))
        path.addQuadCurve(to: CGPoint(x: right, y: 0), control: CGPoint(x: right - top, y: 0))
        path.closeSubpath()
        return path
    }
}

private let accent = Color(red: 211 / 255, green: 198 / 255, blue: 170 / 255)
private let warningAccent = Color(red: 245 / 255, green: 166 / 255, blue: 92 / 255)

private func clamp01(_ value: Double) -> Double { min(1, max(0, value)) }

/// Position of a spring released from 0 toward 1 after `t` seconds.
private func spring(_ t: Double, response: Double, damping: Double) -> Double {
    let w0 = 2 * Double.pi / response
    guard damping < 1 else { return 1 - exp(-w0 * t) * (1 + w0 * t) }
    let wd = w0 * (1 - damping * damping).squareRoot()
    return 1 - exp(-damping * w0 * t) * (cos(wd * t) + damping * w0 / wd * sin(wd * t))
}

/// The thin arc that rotates while Kou transcribes.
private struct SpinRing: View {
    let active: Bool

    var body: some View {
        TimelineView(.animation(paused: !active)) { context in
            let degrees = (context.date.timeIntervalSinceReferenceDate * 300).truncatingRemainder(dividingBy: 360)
            ZStack {
                Circle().stroke(accent.opacity(0.28), lineWidth: 2)
                Circle().trim(from: 0, to: 95 / 360)
                    .stroke(accent, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                    .rotationEffect(.degrees(degrees))
            }
            .frame(width: 11.2, height: 11.2)
        }
    }
}

/// Completion: the spinning arc slows and closes into a ring, one thin ring
/// ripples outward and fades, and the check mark springs in.
private struct DoneIcon: View {
    let start: Date
    let active: Bool

    var body: some View {
        TimelineView(.animation(paused: !active)) { context in
            let t = max(0, context.date.timeIntervalSince(start))
            let close = 0.26
            ZStack {
                if t < close {
                    let p = t / close
                    let angle = start.timeIntervalSinceReferenceDate * 300 + 300 * (t - 0.4 * t * t / close)
                    Circle().stroke(accent.opacity(0.28 * (1 - p)), lineWidth: 2)
                    Circle().trim(from: 0, to: (95 + 265 * (1 - (1 - p) * (1 - p))) / 360)
                        .stroke(accent, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                        .rotationEffect(.degrees(angle.truncatingRemainder(dividingBy: 360)))
                } else {
                    Circle().stroke(accent.opacity(1 - clamp01((t - close) / 0.14)), lineWidth: 2)
                }
                if t >= close {
                    let ripple = clamp01((t - close) / 0.5)
                    let eased = 1 - pow(1 - ripple, 3)
                    Circle().stroke(accent.opacity(0.55 * (1 - eased)), lineWidth: 1.2 * (1 - 0.6 * eased))
                        .frame(width: 11.2 + 16 * eased, height: 11.2 + 16 * eased)
                }
                if t >= 0.28 {
                    let elapsed = t - 0.28
                    Text("✓")
                        .foregroundStyle(accent)
                        .scaleEffect(0.6 + 0.4 * spring(elapsed, response: 0.30, damping: 0.55))
                        .opacity(clamp01(elapsed / 0.10))
                }
            }
            .frame(width: 11.2, height: 11.2)
        }
    }
}

/// Blur, fade, and scale together, so content materializes instead of cutting in.
private struct Materialize: ViewModifier {
    let amount: CGFloat
    func body(content: Content) -> some View {
        content.blur(radius: 6 * amount).opacity(1 - amount).scaleEffect(1 - 0.06 * amount)
    }
}

private extension AnyTransition {
    static var materialize: AnyTransition {
        .modifier(active: Materialize(amount: 1), identity: Materialize(amount: 0))
    }
}

private let islandFont = NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)

/// A label whose old text dissolves while the new text materializes. The row
/// keeps a measured width, so the icon beside it slides instead of jumping.
private struct MorphLabel: View {
    let text: String
    var insertionDelay = 0.0

    var body: some View {
        let width = ceil((text as NSString).size(withAttributes: [.font: islandFont]).width)
        ZStack(alignment: .leading) {
            Text(text).lineLimit(1).fixedSize()
                .id(text)
                .transition(.asymmetric(
                    insertion: .materialize.animation(.easeOut(duration: 0.24).delay(insertionDelay)),
                    removal: .materialize.animation(.easeIn(duration: 0.12))))
        }
        .frame(width: width, alignment: .leading)
        .animation(.spring(response: 0.36, dampingFraction: 0.86), value: width)
    }
}

/// Live input level. The newest reading sits in the middle and older readings
/// move outward on both sides.
private struct Waveform: View {
    let levels: [CGFloat]

    var body: some View {
        let half = 13
        HStack(alignment: .center, spacing: 4) {
            ForEach(0..<(half * 2), id: \.self) { index in
                let distance = index < half ? half - 1 - index : index - half
                let level = levels[levels.count - 1 - min(distance, levels.count - 1)]
                Capsule().fill(accent.opacity(0.2 + 0.8 * level))
                    .frame(width: 3, height: 4 + level * 20)
            }
        }
    }
}

struct IslandView: View {
    @ObservedObject var model: IslandModel

    /// Transcribing and done share one row, so the arc closes in place.
    private enum Group { case idle, recording, progress, message }
    private var group: Group {
        switch model.mode {
        case .idle: return .idle
        case .recording: return .recording
        case .transcribing, .done: return .progress
        case .message: return .message
        }
    }

    var body: some View {
        ZStack(alignment: .top) {
            NotchShape(progress: model.progress, closedWidth: model.notchWidth,
                       closedHeight: model.notchHeight).fill(.black)
            ZStack {
                switch group {
                case .idle:
                    EmptyView()
                case .recording:
                    HStack(spacing: 12) {
                        Waveform(levels: model.levels)
                        Text(model.elapsed)
                            .monospacedDigit()
                            .foregroundStyle(model.nearLimit ? warningAccent : accent)
                    }
                    .transition(.materialize)
                case .progress:
                    HStack(spacing: 8) {
                        if model.mode == .done {
                            DoneIcon(start: model.doneStart, active: model.isVisible)
                        } else {
                            SpinRing(active: model.isVisible)
                        }
                        MorphLabel(text: model.mode == .done ? model.text : L("转写中", "Transcribing"),
                                   insertionDelay: model.mode == .done ? 0.12 : 0)
                    }
                    .transition(.materialize)
                case .message:
                    HStack(spacing: 8) {
                        if model.text.hasPrefix("✓") {
                            Text("✓")
                            MorphLabel(text: model.text.dropFirst().trimmingCharacters(in: .whitespaces))
                        } else {
                            Circle().fill(accent).frame(width: 7, height: 7)
                            MorphLabel(text: model.text)
                        }
                    }
                    .transition(.materialize)
                }
            }
            .font(Font(islandFont))
            .foregroundStyle(accent)
            .frame(height: 40)
            .padding(.top, model.notchHeight)
            .modifier(Materialize(amount: model.contentVisible ? 0 : 1))
        }
        .frame(width: 344, height: model.notchHeight + 54, alignment: .top)
        .accessibilityLabel(model.mode == .recording ? L("录音中 \(model.elapsed)", "Recording \(model.elapsed)") : model.text)
    }
}

final class IslandPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

@MainActor final class IslandController {
    let model = IslandModel()
    var onDoneCue: (() -> Void)?
    private var panel: IslandPanel?
    private var currentScreenFrame: NSRect = .zero
    private var tick: Timer?
    private var dismiss: DispatchWorkItem?
    private var reveal: DispatchWorkItem?
    private var sequence = 0

    init() {
        model.isVisible = false
        model.mode = .idle
    }

    /// Resolves the display where the user is currently working:
    /// frontmost app's active window screen -> mouse pointer screen -> main -> first.
    private static func activeScreen() -> NSScreen? {
        let screens = NSScreen.screens
        guard !screens.isEmpty else { return nil }
        if screens.count == 1 { return screens[0] }

        if let point = focusedWindowCenter(primaryHeight: screens[0].frame.maxY),
           let screen = screens.first(where: { $0.frame.contains(point) }) {
            return screen
        }
        let mouse = NSEvent.mouseLocation
        if let screen = screens.first(where: { NSMouseInRect(mouse, $0.frame, false) }) {
            return screen
        }
        return NSScreen.main ?? screens[0]
    }

    /// Returns the center of the frontmost app's frontmost on-screen window in Cocoa global screen coordinates.
    private static func focusedWindowCenter(primaryHeight: CGFloat) -> NSPoint? {
        guard let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier,
              let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return nil
        }
        let entries: [WindowBoundsEntry] = list.compactMap { info in
            guard let ownerPID = (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
                  let layer = (info[kCGWindowLayer as String] as? NSNumber)?.intValue,
                  let boundsDict = info[kCGWindowBounds as String] as? [String: Any],
                  let rect = CGRect(dictionaryRepresentation: boundsDict as CFDictionary) else {
                return nil
            }
            let alpha = (info[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1.0
            return WindowBoundsEntry(
                ownerPID: ownerPID,
                layer: layer,
                alpha: alpha,
                x: Double(rect.origin.x),
                y: Double(rect.origin.y),
                width: Double(rect.size.width),
                height: Double(rect.size.height)
            )
        }
        guard let center = ActiveWindowLocator.focusedWindowCenter(
            targetPID: pid,
            primaryHeight: Double(primaryHeight),
            windows: entries
        ) else {
            return nil
        }
        return NSPoint(x: center.x, y: center.y)
    }

    private func geometry(for screen: NSScreen) -> (notchWidth: CGFloat, notchHeight: CGFloat, rect: NSRect) {
        let notchWidth: CGFloat
        let notchHeight: CGFloat
        if let left = screen.auxiliaryTopLeftArea, let right = screen.auxiliaryTopRightArea,
           screen.safeAreaInsets.top > 0 {
            notchWidth = max(1, right.minX - left.maxX - 6)
            notchHeight = screen.safeAreaInsets.top
        } else {
            notchWidth = 160
            notchHeight = max(24, screen.frame.maxY - screen.visibleFrame.maxY)
        }
        let height = notchHeight + 54
        let rect = NSRect(x: screen.frame.midX - 172, y: screen.frame.maxY - height, width: 344, height: height)
        return (notchWidth, notchHeight, rect)
    }

    private func ensurePanelOnActiveScreen() {
        guard let screen = Self.activeScreen() else { return }
        let geom = geometry(for: screen)
        if let existing = panel {
            if currentScreenFrame != screen.frame {
                currentScreenFrame = screen.frame
                model.notchWidth = geom.notchWidth
                model.notchHeight = geom.notchHeight
                existing.setFrame(geom.rect, display: true)
            }
            return
        }
        currentScreenFrame = screen.frame
        model.notchWidth = geom.notchWidth
        model.notchHeight = geom.notchHeight
        let window = IslandPanel(contentRect: geom.rect, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.ignoresMouseEvents = true
        window.hidesOnDeactivate = false
        window.canHide = false
        window.isExcludedFromWindowsMenu = true
        window.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.screenSaverWindow)))
        window.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        window.contentView = NSHostingView(rootView: IslandView(model: model))
        window.isReleasedWhenClosed = false
        panel = window
    }

    func show(_ mode: IslandModel.Mode, text: String = "") {
        sequence += 1
        dismiss?.cancel(); reveal?.cancel()
        ensurePanelOnActiveScreen()
        model.isVisible = true
        // Cross-fade between states; the completion animation continues the arc in place.
        if !model.contentVisible { model.mode = mode; model.text = text }
        else { withAnimation(.easeOut(duration: 0.22)) { model.mode = mode; model.text = text } }
        panel?.orderFrontRegardless()
        withAnimation(.spring(response: 0.42, dampingFraction: 0.80)) { model.progress = 1 }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            withAnimation(.easeOut(duration: 0.30)) { self.model.contentVisible = true }
        }
        reveal = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12, execute: work)
    }

    private static func formatElapsed(_ seconds: Double) -> String {
        let clamped = max(0, seconds)
        if clamped < 60 { return String(format: "%.1fs", clamped) }
        let whole = Int(clamped)
        return String(format: "%d:%02d", whole / 60, whole % 60)
    }

    func recording() {
        tick?.invalidate()
        model.levels = Array(repeating: 0, count: 26)
        model.elapsed = Self.formatElapsed(0)
        model.nearLimit = false
        let start = ProcessInfo.processInfo.systemUptime
        show(.recording)
        // Elapsed text updates at 10 Hz; audio levels stream directly via pushLevel(_:) with zero disk I/O.
        tick = Timer.scheduledTimer(withTimeInterval: 0.10, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.model.mode == .recording else { return }
                let dt = ProcessInfo.processInfo.systemUptime - start
                let nextText = Self.formatElapsed(dt)
                if self.model.elapsed != nextText { self.model.elapsed = nextText }
                let warn = dt >= 105.0
                if self.model.nearLimit != warn { self.model.nearLimit = warn }
            }
        }
    }

    func pushLevel(_ raw: Double) {
        guard model.mode == .recording else { return }
        let previous = model.levels.last ?? 0
        let current = CGFloat(raw.isFinite ? min(1, max(0, raw)) : 0)
        model.levels.removeFirst()
        model.levels.append(previous + (current - previous) * 0.65)
    }

    func transcribing() {
        tick?.invalidate(); tick = nil
        model.nearLimit = false
        show(.transcribing)
    }

    func message(_ text: String, duration: TimeInterval = 2.0) {
        tick?.invalidate(); tick = nil
        model.nearLimit = false
        if text.hasPrefix("✓") {
            onDoneCue?()
            if panel?.isVisible == true, model.progress == 1, model.contentVisible {
                model.doneStart = Date()
                show(.done, text: text.dropFirst().trimmingCharacters(in: .whitespaces))
                let work = DispatchWorkItem { [weak self] in self?.hide() }
                dismiss = work
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.92, execute: work)
                return
            }
        }
        show(.message, text: text)
        let work = DispatchWorkItem { [weak self] in self?.hide() }
        dismiss = work
        DispatchQueue.main.asyncAfter(deadline: .now() + duration, execute: work)
    }

    func hide(immediately: Bool = false) {
        sequence += 1
        let token = sequence
        tick?.invalidate(); tick = nil
        dismiss?.cancel(); reveal?.cancel()
        if immediately {
            model.contentVisible = false
            model.progress = 0
            model.isVisible = false
            model.mode = .idle
            panel?.orderOut(nil)
            return
        }
        withAnimation(.easeOut(duration: 0.12)) { model.contentVisible = false }
        withAnimation(.spring(response: 0.38, dampingFraction: 1)) { model.progress = 0 }
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.sequence == token else { return }
            self.model.isVisible = false
            self.model.mode = .idle
            self.panel?.orderOut(nil)
        }
        dismiss = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.30, execute: work)
    }

    func rebuild() {
        let visible = panel?.isVisible == true
        panel?.orderOut(nil); panel?.close(); panel = nil
        currentScreenFrame = .zero
        if visible {
            ensurePanelOnActiveScreen()
            panel?.orderFrontRegardless()
        }
    }
}
