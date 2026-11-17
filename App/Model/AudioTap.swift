import AudioToolbox
import CoreAudio
import Darwin
import GreedifyKit
import os

/// Listens to the bundled librespot's output through a Core Audio process tap (macOS 14.2+), for the live analyser.
/// It only listens: librespot plays as before, and nothing changes when the tap is gone. The first tap asks for
/// "System Audio Recording" permission; without it the tap hears silence.
///
/// Not main-actor: the IO block runs on Core Audio's real-time thread and only writes to `ring`.
final class AudioTap: @unchecked Sendable {
    let ring = SampleRing(capacity: Spectrum.fftSize)
    private(set) var sampleRate = 44_100.0

    /// Reused on every callback: the real-time thread mustn't allocate.
    private let mono = UnsafeMutableBufferPointer<Float>.allocate(capacity: 8192)
    /// librespot's pid: a restarted librespot is a new process, and the old tap hears nothing.
    private(set) var tappedPID: pid_t = 0
    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var deviceID = AudioObjectID(kAudioObjectUnknown)
    private var procID: AudioDeviceIOProcID?
    private let queue = DispatchQueue(label: "com.alperen.greedify.audiotap", qos: .userInteractive)
    static let log = Logger(subsystem: "com.alperen.greedify", category: "audiotap")

    deinit { stop(); mono.deallocate() }

    var isRunning: Bool { procID != nil }

    /// The tapped librespot has exited (a restart): tap the new one.
    var lostItsProcess: Bool { isRunning && kill(tappedPID, 0) != 0 }

    private let control = DispatchQueue(label: "com.alperen.greedify.audiotap.control")

    /// Starts or stops the tap, one request at a time; true while it runs. A tap whose librespot has exited is
    /// replaced by one on the new librespot.
    func ensure(_ wanted: Bool) async -> Bool {
        await withCheckedContinuation { done in
            control.async {
                guard wanted else { self.stop(); done.resume(returning: false); return }
                if self.lostItsProcess { self.stop() }
                done.resume(returning: self.start())
            }
        }
    }

    /// Taps librespot if it has opened its audio output yet; false (and nothing held) otherwise.
    private func start() -> Bool {
        guard !isRunning else { return true }
        guard let (process, pid) = Self.librespotProcess() else { return false }
        do {
            try create(process: process)
            tappedPID = pid
            return true
        } catch {
            ErrorLog.shared.record("can't listen to the speaker for the analyser: \(error)", category: "audiotap")
            stop()
            return false
        }
    }

    private func stop() {
        if let procID {
            AudioDeviceStop(deviceID, procID)
            AudioDeviceDestroyIOProcID(deviceID, procID)
        }
        procID = nil
        if deviceID != kAudioObjectUnknown { AudioHardwareDestroyAggregateDevice(deviceID) }
        deviceID = AudioObjectID(kAudioObjectUnknown)
        if tapID != kAudioObjectUnknown { AudioHardwareDestroyProcessTap(tapID) }
        tapID = AudioObjectID(kAudioObjectUnknown)
        ring.clear()
    }

    private struct Failure: Error, CustomStringConvertible {
        let step: String, status: OSStatus
        var description: String { "\(step) failed (\(status))" }
    }

    private static func check(_ status: OSStatus, _ step: String) throws {
        if status != noErr { throw Failure(step: step, status: status) }
    }

    private func create(process: AudioObjectID) throws {
        let description = CATapDescription(stereoMixdownOfProcesses: [process])
        description.uuid = UUID()
        description.muteBehavior = .unmuted
        description.isPrivate = true
        try Self.check(AudioHardwareCreateProcessTap(description, &tapID), "creating the tap")

        var format = AudioStreamBasicDescription()
        try Self.read(tapID, kAudioTapPropertyFormat, into: &format, "reading the tap's format")
        sampleRate = format.mSampleRate > 0 ? format.mSampleRate : 44_100

        // The tap is heard through a private aggregate device of its own; no output device is needed for that.
        let device: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Greedify Analyser",
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceTapListKey: [[kAudioSubTapUIDKey: description.uuid.uuidString]],
        ]
        try Self.check(AudioHardwareCreateAggregateDevice(device as CFDictionary, &deviceID), "creating the device")

        let ring = ring
        let channels = Int(max(1, format.mChannelsPerFrame))
        let interleaved = format.mFormatFlags & kAudioFormatFlagIsNonInterleaved == 0
        let isFloat = format.mFormatFlags & kAudioFormatFlagIsFloat != 0
        nonisolated(unsafe) let mono = mono // only the IO thread touches it
        let block: AudioDeviceIOBlock = { @Sendable _, input, _, _, _ in
            guard isFloat else { return }
            let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
            guard let first = buffers.first, let data = first.mData else { return }
            if interleaved {
                let frames = min(Int(first.mDataByteSize) / (4 * channels), mono.count)
                let samples = data.assumingMemoryBound(to: Float.self)
                for f in 0..<frames {
                    var sum: Float = 0
                    for c in 0..<channels { sum += samples[f * channels + c] }
                    mono[f] = sum / Float(channels)
                }
                ring.write(UnsafeBufferPointer(rebasing: mono[0..<frames]))
            } else {
                let frames = min(Int(first.mDataByteSize) / 4, mono.count)
                for f in 0..<frames { mono[f] = 0 }
                for buffer in buffers {
                    guard let d = buffer.mData else { continue }
                    let samples = d.assumingMemoryBound(to: Float.self)
                    for f in 0..<frames { mono[f] += samples[f] / Float(buffers.count) }
                }
                ring.write(UnsafeBufferPointer(rebasing: mono[0..<frames]))
            }
        }
        try Self.check(AudioDeviceCreateIOProcIDWithBlock(&procID, deviceID, queue, block), "adding the reader")
        try Self.check(AudioDeviceStart(deviceID, procID), "starting the device")
        Self.log.info("listening to librespot (process object \(process), \(self.sampleRate) Hz, \(channels) ch)")
    }

    /// The audio process object of the librespot inside this app, found by its executable's path: it's the
    /// launcher's child, so its pid changes with every restart.
    private static func librespotProcess() -> (AudioObjectID, pid_t)? {
        let system = AudioObjectID(kAudioObjectSystemObject)
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyProcessObjectList,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr, size > 0 else { return nil }
        var objects = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(system, &address, 0, nil, &size, &objects) == noErr else { return nil }
        let bundled = Bundle.main.bundlePath + "/"
        for object in objects {
            var pid: pid_t = 0
            guard (try? read(object, kAudioProcessPropertyPID, into: &pid, "")) != nil, pid > 0 else { continue }
            var path = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
            guard proc_pidpath(pid, &path, UInt32(path.count)) > 0 else { continue }
            let executable = String(cString: path)
            if executable.hasPrefix(bundled) && executable.hasSuffix("/librespot") { return (object, pid) }
        }
        return nil
    }

    private static func read<T>(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector, into value: inout T,
                                _ step: String) throws {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var size = UInt32(MemoryLayout<T>.size)
        try check(AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value), step)
    }
}
