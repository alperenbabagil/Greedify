import Accelerate
import Foundation
import os

/// The live analyser's sound → bars: an FFT of librespot's latest samples, cut into log-spaced bands as Winamp's
/// analyser is (lows on the left). Used on the main actor, once per drawn frame; the samples come from `SampleRing`.
public final class Spectrum {
    public static let fftSize = 2048
    /// The bands span 60 Hz – 16 kHz.
    static let lowHz = 60.0, highHz = 16_000.0
    /// The loudness shown, in dB below full scale: anything quieter is an empty bar.
    static let rangeDB = 60.0
    /// Music has far less energy in the highs: they're lifted this much per octave above 1 kHz (cut below), so the
    /// right-hand bars move too.
    static let tiltDBPerOctave = 3.0

    private let log2n = vDSP_Length(log2(Double(fftSize)))
    private let setup: FFTSetup
    private let window: [Float]
    private var real = [Float](repeating: 0, count: fftSize / 2)
    private var imag = [Float](repeating: 0, count: fftSize / 2)
    private var magnitudes = [Float](repeating: 0, count: fftSize / 2)

    public init() {
        setup = vDSP_create_fftsetup(vDSP_Length(log2(Double(Self.fftSize))), FFTRadix(kFFTRadix2))!
        window = vDSP.window(ofType: Float.self, usingSequence: .hanningDenormalized, count: Self.fftSize, isHalfWindow: false)
    }

    deinit { vDSP_destroy_fftsetup(setup) }

    /// `count` levels, 0…1, from the newest `fftSize` samples (fewer is silence).
    public func bands(_ samples: [Float], sampleRate: Double, count: Int) -> [Double] {
        guard count > 0 else { return [] }
        guard samples.count >= Self.fftSize, sampleRate > 0 else { return [Double](repeating: 0, count: count) }
        let windowed = vDSP.multiply(samples.suffix(Self.fftSize), window)
        let n = Self.fftSize
        real.withUnsafeMutableBufferPointer { re in
            imag.withUnsafeMutableBufferPointer { im in
                var split = DSPSplitComplex(realp: re.baseAddress!, imagp: im.baseAddress!)
                windowed.withUnsafeBytes { raw in
                    vDSP_ctoz(raw.bindMemory(to: DSPComplex.self).baseAddress!, 2, &split, 1, vDSP_Length(n / 2))
                }
                vDSP_fft_zrip(setup, &split, 1, log2n, FFTDirection(FFT_FORWARD))
                im[0] = 0 // zrip packs the Nyquist bin there; the bands never reach it
                vDSP_zvabs(&split, 1, &magnitudes, 1, vDSP_Length(n / 2))
            }
        }
        // zrip doubles the DFT and the Hann window halves a tone: a full-scale sine peaks at n/2.
        let scale = Float(n / 2)
        let binHz = sampleRate / Double(n)
        let ratio = pow(Self.highHz / Self.lowHz, 1 / Double(count))
        return (0..<count).map { i in
            let lo = Self.lowHz * pow(ratio, Double(i)), hi = lo * ratio
            // Low bands are narrower than a bin: each takes at least its nearest one.
            let first = min(max(1, Int((lo / binHz).rounded())), n / 2 - 1)
            let last = min(max(first, Int((hi / binHz).rounded()) - 1), n / 2 - 1)
            let peak = magnitudes[first...last].max() ?? 0
            let db = 20 * log10(Double(max(peak / scale, 1e-9))) + Self.tiltDBPerOctave * log2(sqrt(lo * hi) / 1_000)
            return min(max((db + Self.rangeDB) / Self.rangeDB, 0), 1)
        }
    }
}

/// The newest mono samples, written by the audio tap's real-time thread and read on the main actor.
public final class SampleRing: Sendable {
    private struct Buffer { var samples: [Float]; var next = 0 }
    private let state: OSAllocatedUnfairLock<Buffer>
    public let capacity: Int

    public init(capacity: Int) {
        self.capacity = capacity
        state = OSAllocatedUnfairLock(initialState: Buffer(samples: [Float](repeating: 0, count: capacity)))
    }

    /// Never allocates: the array is filled in place.
    public func write(_ samples: UnsafeBufferPointer<Float>) {
        state.withLockUnchecked { b in // the pointer is only read inside
            for s in samples.suffix(capacity) {
                b.samples[b.next] = s
                b.next = (b.next + 1) % capacity
            }
        }
    }

    /// Oldest first.
    public func latest() -> [Float] {
        state.withLock { b in Array(b.samples[b.next...] + b.samples[..<b.next]) }
    }

    public func clear() {
        state.withLock { b in
            for i in b.samples.indices { b.samples[i] = 0 }
        }
    }
}

/// Winamp's bar motion: a bar jumps up to a louder level at once and falls steadily; its peak cap hangs a moment
/// above it, then drops faster and faster.
public struct SpectrumMeter: Sendable {
    /// Full heights per second.
    static let fallRate = 1.5
    static let peakHold = 0.4
    /// Full heights per second², once the hold is over.
    static let peakGravity = 3.0

    public private(set) var levels: [Double]
    public private(set) var peaks: [Double]
    private var holds: [Double]
    private var speeds: [Double]

    public init(count: Int) {
        levels = [Double](repeating: 0, count: count)
        peaks = levels
        holds = levels
        speeds = levels
    }

    /// Everything is down: nothing left to draw until the sound comes back.
    public var isSettled: Bool { levels.allSatisfy { $0 == 0 } && peaks.allSatisfy { $0 == 0 } }

    public mutating func update(toward targets: [Double], seconds: Double) {
        for i in levels.indices {
            let target = i < targets.count ? targets[i] : 0
            levels[i] = max(target, levels[i] - Self.fallRate * seconds, 0)
            if levels[i] >= peaks[i] {
                peaks[i] = levels[i]; holds[i] = Self.peakHold; speeds[i] = 0
                continue
            }
            let falling = max(0, seconds - holds[i])
            holds[i] = max(0, holds[i] - seconds)
            guard falling > 0 else { continue }
            speeds[i] += Self.peakGravity * falling
            peaks[i] = max(levels[i], peaks[i] - speeds[i] * falling)
        }
    }
}
