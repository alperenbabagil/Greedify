import Foundation
import Testing
@testable import GreedifyKit

/// The live analyser: librespot's audio → FFT → Winamp-style bands → bars that fall and peaks that hang.
struct SpectrumTests {
    static let rate = 44_100.0

    func sine(_ hz: Double, amplitude: Float = 1, count: Int = Spectrum.fftSize) -> [Float] {
        (0..<count).map { amplitude * Float(sin(2 * .pi * hz * Double($0) / Self.rate)) }
    }

    func loudest(_ levels: [Double]) -> Int { levels.indices.max { levels[$0] < levels[$1] }! }

    // MARK: Bands

    @Test func aLowToneLightsALowBandAndAHighToneAHighOne() {
        let spectrum = Spectrum()
        let low = spectrum.bands(sine(100), sampleRate: Self.rate, count: 19)
        let high = spectrum.bands(sine(8_000), sampleRate: Self.rate, count: 19)
        #expect(low.count == 19 && high.count == 19)
        #expect(loudest(low) <= 3)
        #expect(loudest(high) >= 14)
    }

    @Test func aFullScaleToneFillsItsBand() {
        let levels = Spectrum().bands(sine(1_000), sampleRate: Self.rate, count: 19)
        #expect(levels.max()! > 0.9)
        #expect(levels.allSatisfy { (0...1).contains($0) })
    }

    @Test func aQuieterToneIsLower() {
        let spectrum = Spectrum()
        let loud = spectrum.bands(sine(1_000), sampleRate: Self.rate, count: 19).max()!
        let quiet = spectrum.bands(sine(1_000, amplitude: 0.01), sampleRate: Self.rate, count: 19).max()!
        #expect(quiet < loud - 0.3)
        #expect(quiet > 0)
    }

    @Test func silenceIsEmpty() {
        let levels = Spectrum().bands([Float](repeating: 0, count: Spectrum.fftSize), sampleRate: Self.rate, count: 7)
        #expect(levels == [Double](repeating: 0, count: 7))
    }

    @Test func tooFewSamplesIsEmpty() {
        #expect(Spectrum().bands([0.5, 0.5], sampleRate: Self.rate, count: 5) == [0, 0, 0, 0, 0])
    }

    /// The menu bar's few bars cover the same range as the window's 19.
    @Test func fewerBarsCoverTheSameRange() {
        let spectrum = Spectrum()
        #expect(loudest(spectrum.bands(sine(80), sampleRate: Self.rate, count: 6)) == 0)
        #expect(loudest(spectrum.bands(sine(12_000), sampleRate: Self.rate, count: 6)) == 5)
    }

    // MARK: Ring

    @Test func theRingKeepsTheNewestSamplesInOrder() {
        let ring = SampleRing(capacity: 4)
        [1, 2, 3].map(Float.init).withUnsafeBufferPointer { ring.write($0) }
        [4, 5, 6].map(Float.init).withUnsafeBufferPointer { ring.write($0) }
        #expect(ring.latest() == [3, 4, 5, 6])
    }

    @Test func aFreshRingIsSilent() {
        #expect(SampleRing(capacity: 3).latest() == [0, 0, 0])
    }

    @Test func clearingTheRingSilencesIt() {
        let ring = SampleRing(capacity: 2)
        [1, 2].map(Float.init).withUnsafeBufferPointer { ring.write($0) }
        ring.clear()
        #expect(ring.latest() == [0, 0])
    }

    // MARK: Meter

    @Test func barsRiseAtOnce() {
        var meter = SpectrumMeter(count: 2)
        meter.update(toward: [0.8, 0.3], seconds: 1 / 30)
        #expect(meter.levels == [0.8, 0.3])
    }

    @Test func barsFallGradually() {
        var meter = SpectrumMeter(count: 1)
        meter.update(toward: [1], seconds: 1 / 30)
        meter.update(toward: [0], seconds: 1 / 30)
        #expect(meter.levels[0] < 1 && meter.levels[0] > 0.8)
        for _ in 0..<60 { meter.update(toward: [0], seconds: 1 / 30) }
        #expect(meter.levels[0] == 0)
    }

    @Test func aPeakHangsThenFalls() {
        var meter = SpectrumMeter(count: 1)
        meter.update(toward: [0.9], seconds: 1 / 30)
        meter.update(toward: [0], seconds: 0.2)
        #expect(meter.peaks[0] == 0.9) // still hanging while the bar falls
        #expect(meter.levels[0] < 0.9)
        for _ in 0..<90 { meter.update(toward: [0], seconds: 1 / 30) }
        #expect(meter.peaks[0] == 0)
    }

    @Test func aPeakNeverSitsUnderItsBar() {
        var meter = SpectrumMeter(count: 1)
        meter.update(toward: [0.4], seconds: 1 / 30)
        meter.update(toward: [0.7], seconds: 1 / 30)
        #expect(meter.peaks[0] == 0.7)
    }

    @Test func aMeterSettlesOnceEverythingHasFallen() {
        var meter = SpectrumMeter(count: 3)
        #expect(meter.isSettled)
        meter.update(toward: [0.5, 0, 0], seconds: 1 / 30)
        #expect(!meter.isSettled)
        for _ in 0..<120 { meter.update(toward: [0, 0, 0], seconds: 1 / 30) }
        #expect(meter.isSettled)
    }

    /// A long gap (the window was hidden) doesn't leave bars hanging or jump them below zero.
    @Test func aLongGapDropsEverything() {
        var meter = SpectrumMeter(count: 1)
        meter.update(toward: [1], seconds: 1 / 30)
        meter.update(toward: [0], seconds: 10)
        #expect(meter.levels == [0] && meter.peaks == [0])
    }
}
