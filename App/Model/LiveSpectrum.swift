import Foundation
import GreedifyKit
import Observation

/// The live analyser's sound: taps librespot while a Winamp skin is on and the Mac speaker plays (`wanted`),
/// otherwise nothing runs. `isLive` swaps the still analyser for the moving one, and the menu bar's icon for bars.
@MainActor @Observable
final class LiveSpectrum {
    /// The tap is running.
    private(set) var isLive = false
    var wanted = false {
        didSet { if wanted != oldValue { follow() } }
    }

    @ObservationIgnored private let tap = AudioTap()
    @ObservationIgnored private let spectrum = Spectrum()
    @ObservationIgnored private var watcher: Task<Void, Never>?

    /// `count` levels from the newest samples; read by the bars once a frame.
    func bands(count: Int) -> [Double] {
        spectrum.bands(tap.ring.latest(), sampleRate: tap.sampleRate, count: count)
    }

    private func follow() {
        watcher?.cancel()
        let tap = tap, wanted = wanted
        // librespot opens its output only once it plays, and a restarted librespot is a new process: look again
        // every 2 s while wanted.
        watcher = Task { [weak self] in
            repeat {
                let running = await tap.ensure(wanted)
                guard let self, !Task.isCancelled else { return }
                if self.isLive != running { self.isLive = running }
                guard wanted else { return }
                try? await Task.sleep(for: .seconds(2))
            } while !Task.isCancelled
        }
    }
}
