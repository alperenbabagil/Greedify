import AppKit
import GreedifyKit
import QuartzCore
import SwiftUI

/// The live analyser's bars: plain layers moved by a display link (30 fps; 20 in the menu bar), so SwiftUI never re-evaluates
/// anything while a song plays (the CPU lessons in CLAUDE.md). Each bar is a clipping layer over a full-height
/// ramp, so it shows the theme's colour rows the way Winamp colours them; a peak cap hangs above it.
/// The link pauses while the window is hidden and goes with the view.
final class SpectrumBarsView: NSView {
    /// The newest levels for `count` bars (`LiveSpectrum.bands`).
    var levels: (Int) -> [Double] = { [Double](repeating: 0, count: $0) }
    /// Top to bottom. Empty draws in the menu bar's text colour.
    var colors: [ThemeColor] = [] { didSet { applyColors() } }
    var count = 19 { didSet { if count != oldValue { rebuild() } } }
    var spacing: CGFloat = 1 { didSet { needsLayout = true } }
    /// Frames per second; the menu bar's bars run slower, as macOS redraws the menu bar for every frame.
    var frameRate: Float = 30 { didSet { if frameRate != oldValue { viewDidMoveToWindow() } } }
    /// Room left above the bars for the peak caps; 0 draws none.
    var peakRoom: CGFloat = 3 { didSet { rebuild() } }

    private var meter = SpectrumMeter(count: 0)
    private var clips: [CALayer] = []
    private var ramps: [CAGradientLayer] = []
    private var caps: [CALayer] = []
    private var link: CADisplayLink?
    private var lastTick: CFTimeInterval = 0
    private var occlusion: NSObjectProtocol?

    override init(frame: NSRect) {
        super.init(frame: frame)
        layer = CALayer()
        wantsLayer = true // layer-hosting: AppKit never draws into it
        rebuild()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        link?.invalidate()
        link = nil
        if let occlusion { NotificationCenter.default.removeObserver(occlusion) }
        occlusion = nil
        guard let window else { return }
        let link = displayLink(target: self, selector: #selector(tick))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: min(20, frameRate), maximum: frameRate, preferred: frameRate)
        link.add(to: .main, forMode: .common)
        self.link = link
        occlusion = NotificationCenter.default.addObserver(
            forName: NSWindow.didChangeOcclusionStateNotification, object: window, queue: .main
        ) { [weak self] _ in MainActor.assumeIsolated { self?.followVisibility() } }
        followVisibility()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColors()
    }

    override func layout() {
        super.layout()
        draw()
    }

    private func followVisibility() {
        let visible = window?.occlusionState.contains(.visible) ?? false
        link?.isPaused = !visible
        lastTick = 0
    }

    @objc private func tick(_ link: CADisplayLink) {
        let now = link.timestamp
        let seconds = lastTick == 0 ? link.duration : min(now - lastTick, 1)
        lastTick = now
        meter.update(toward: levels(count), seconds: seconds)
        draw()
    }

    private func rebuild() {
        clips.forEach { $0.removeFromSuperlayer() }
        caps.forEach { $0.removeFromSuperlayer() }
        clips = []; ramps = []; caps = []
        meter = SpectrumMeter(count: count)
        for _ in 0..<count {
            let clip = CALayer(), ramp = CAGradientLayer()
            clip.masksToBounds = true
            clip.anchorPoint = .zero
            ramp.anchorPoint = .zero
            clip.addSublayer(ramp)
            layer?.addSublayer(clip)
            clips.append(clip); ramps.append(ramp)
            if peakRoom > 0 {
                let cap = CALayer()
                cap.anchorPoint = .zero
                layer?.addSublayer(cap)
                caps.append(cap)
            }
        }
        disableActions()
        applyColors()
        needsLayout = true
    }

    /// No implicit animations: every frame sets the final positions.
    private func disableActions() {
        let none: [String: any CAAction] = ["bounds": NSNull(), "position": NSNull(), "frame": NSNull(),
                                            "backgroundColor": NSNull(), "colors": NSNull(), "locations": NSNull(),
                                            "hidden": NSNull(), "contents": NSNull()]
        for l in clips + ramps + caps { l.actions = none }
    }

    private func applyColors() {
        var cgColors: [CGColor] = []
        effectiveAppearance.performAsCurrentDrawingAppearance {
            cgColors = colors.isEmpty ? [NSColor.labelColor.cgColor] : colors.map {
                CGColor(srgbRed: $0.r, green: $0.g, blue: $0.b, alpha: $0.a)
            }
        }
        // Hard stops: each colour is one equal row, the first at the top (a layer's y runs upward).
        let rows = cgColors.count
        let stops = (0..<rows).reversed().flatMap { [$0, $0] }.map { cgColors[$0] }
        let locations = (0..<rows).flatMap { i in [i, i + 1] }.map { NSNumber(value: Double($0) / Double(rows)) }
        let peak = cgColors[0].copy(alpha: cgColors[0].alpha * 0.75)
        for ramp in ramps {
            ramp.colors = stops
            ramp.locations = locations
            ramp.startPoint = CGPoint(x: 0.5, y: 0)
            ramp.endPoint = CGPoint(x: 0.5, y: 1)
        }
        for cap in caps { cap.backgroundColor = peak }
    }

    private func draw() {
        guard count > 0 else { return }
        let scale = window?.backingScaleFactor ?? 2
        let full = max(0, bounds.height - peakRoom)
        let width = (bounds.width - spacing * CGFloat(count - 1)) / CGFloat(count)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for i in 0..<count {
            let x = (CGFloat(i) * (width + spacing) * scale).rounded() / scale
            let height = (full * meter.levels[i] * scale).rounded() / scale
            clips[i].frame = CGRect(x: x, y: 0, width: width, height: height)
            ramps[i].frame = CGRect(x: 0, y: 0, width: width, height: full)
            if i < caps.count {
                let y = (full * meter.peaks[i] * scale).rounded() / scale + (meter.peaks[i] > 0 ? 2 : 0)
                caps[i].frame = CGRect(x: x, y: y, width: width, height: 1)
                caps[i].isHidden = meter.peaks[i] <= 0
            }
        }
        CATransaction.commit()
    }
}

/// The live bars in SwiftUI. Built once; later updates only pass a changed colour ramp or count through.
struct LiveSpectrumBars: NSViewRepresentable {
    @Environment(AppModel.self) private var model
    let colors: [ThemeColor]
    var count = 19
    var peakRoom: CGFloat = 3

    func makeNSView(context: Context) -> SpectrumBarsView {
        let view = SpectrumBarsView(frame: .zero)
        let spectrum = model.spectrum
        view.levels = { [weak spectrum] in spectrum?.bands(count: $0) ?? [] }
        update(view)
        return view
    }

    func updateNSView(_ view: SpectrumBarsView, context: Context) { update(view) }

    private func update(_ view: SpectrumBarsView) {
        if view.count != count { view.count = count }
        if view.peakRoom != peakRoom { view.peakRoom = peakRoom }
        if view.colors != colors { view.colors = colors }
    }
}
