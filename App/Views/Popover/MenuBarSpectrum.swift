import AppKit
import GreedifyKit

/// What the menu-bar bars' placement depends on: whether they show, and the label (its width moves the slot).
struct MenuBarSpectrumPlacement: Equatable {
    let bars: Bool
    let label: MenuBarLabel
}

/// The live analyser in the menu bar: a few bars in the icon's place, while a Winamp skin plays on the Mac.
/// MenuBarExtra offers no status-item view, so the bars are a subview of its status button, laid over the label
/// image's empty slot (`MenuBarLabelImage.slot`). Layers, like the window's bars: an image redrawn per frame would
/// go through SwiftUI and the status item every time.
@MainActor
final class MenuBarSpectrum {
    static let shared = MenuBarSpectrum()
    static let count = 5

    private var view: SpectrumBarsView?

    func show(_ on: Bool, spectrum: LiveSpectrum) {
        guard on else {
            view?.removeFromSuperview()
            view = nil
            return
        }
        // After the status button has taken the new label image and resized.
        DispatchQueue.main.async { [weak self, weak spectrum] in
            guard let self, let spectrum else { return }
            self.place(spectrum)
        }
    }

    private func place(_ spectrum: LiveSpectrum) {
        guard let button = Self.statusButton() else { return }
        let bars = view ?? {
            let v = SpectrumBarsView(frame: .zero)
            v.count = Self.count
            v.peakRoom = 0
            v.frameRate = 20 // ~1-2% CPU at 30 fps with the window closed: the menu bar redraws for every frame
            v.levels = { [weak spectrum] in spectrum?.bands(count: $0) ?? [] }
            return v
        }()
        view = bars
        if bars.superview !== button { button.addSubview(bars) }
        let image = button.cell?.imageRect(forBounds: button.bounds) ?? button.bounds
        let slot = MenuBarLabelImage.iconSize
        // The slot is the image's left end; centred vertically, so a flipped button changes nothing.
        let height = (slot.height * 0.8).rounded()
        bars.frame = NSRect(x: image.minX, y: (image.midY - height / 2).rounded(), width: slot.width, height: height)
    }

    /// This app's only status-bar button: MenuBarExtra's.
    private static func statusButton() -> NSStatusBarButton? {
        for window in NSApp.windows where window.className.contains("StatusBar") {
            if let button = find(in: window.contentView) { return button }
        }
        return nil
    }

    private static func find(in view: NSView?) -> NSStatusBarButton? {
        guard let view else { return nil }
        if let button = view as? NSStatusBarButton { return button }
        for sub in view.subviews { if let b = find(in: sub) { return b } }
        return nil
    }
}
