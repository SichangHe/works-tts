import AudioToolbox
import Foundation

/// Playing a sound that can be stopped without a click: a sound cut at full level is a jump in the wave, which the speaker answers with a bang.
/// `ffplay` and `afplay` end at once on a signal and cannot be told to fade.

let fadeOutS: Float32 = 0.02
/// What a stopped player exits with, as `ffplay` does.
let stoppedExitCode: Int32 = 123

struct WavSound { var format: AudioStreamBasicDescription; var samples: Data }

/// The sound in the WAV file `file`, 16-bit or 32-bit float samples (what wtts writes); nil for anything else. A `data` chunk said to be longer than the file (a stream's) ends with the file.
func parseWav(_ file: Data) -> WavSound? {
    let b = [UInt8](file)
    func le(_ at: Int, _ n: Int) -> Int { (0..<n).reduce(0) { $0 | Int(b[at + $1]) << (8 * $1) } }
    guard b.count >= 12, b[0..<4].elementsEqual("RIFF".utf8), b[8..<12].elementsEqual("WAVE".utf8) else { return nil }
    var at = 12, format: AudioStreamBasicDescription?
    while at + 8 <= b.count {
        let id = b[at..<at + 4], size = le(at + 4, 4), body = at + 8
        if id.elementsEqual("fmt ".utf8), size >= 16, body + 16 <= b.count {
            let channels = le(body + 2, 2), bits = le(body + 14, 2)
            // the kind of an "extensible" format is the start of its sub-format
            let kind = le(body, 2) == 0xFFFE && size >= 26 && body + 26 <= b.count ? le(body + 24, 2) : le(body, 2)
            guard channels > 0, (kind, bits) == (1, 16) || (kind, bits) == (3, 32) else { return nil }
            let frame = UInt32(channels * bits / 8)
            format = AudioStreamBasicDescription(mSampleRate: Double(le(body + 4, 4)), mFormatID: kAudioFormatLinearPCM,
                mFormatFlags: (kind == 3 ? kLinearPCMFormatFlagIsFloat : kLinearPCMFormatFlagIsSignedInteger) | kLinearPCMFormatFlagIsPacked, mBytesPerPacket: frame, mFramesPerPacket: 1,
                mBytesPerFrame: frame, mChannelsPerFrame: UInt32(channels), mBitsPerChannel: UInt32(bits), mReserved: 0)
        } else if id.elementsEqual("data".utf8), let format {
            let whole = min(size, b.count - body) / Int(format.mBytesPerFrame) * Int(format.mBytesPerFrame)
            return WavSound(format: format, samples: Data(b[body..<body + whole]))
        }
        at = body + size + size % 2
    }
    return nil
}

/// A failed audio call and its status.
struct AudioError: Error, LocalizedError {
    let call: String, status: OSStatus
    var errorDescription: String? { "\(call) failed with \(status)" }
}
func check(_ call: String, _ status: OSStatus) throws { if status != noErr { throw AudioError(call: call, status: status) } }

/// A queue holding all of `sound`, not yet started. It follows the Mac's output device and ends by itself after the last sample.
/// `prepare` sees it before the sound is in it (a test that renders without a device must say so by then, or it hears silence).
func soundQueue(_ sound: WavSound, prepare: (AudioQueueRef) throws -> Void = { _ in }) throws -> AudioQueueRef {
    var format = sound.format, made: AudioQueueRef?, buffer: AudioQueueBufferRef?
    try check("AudioQueueNewOutput", AudioQueueNewOutput(&format, { _, queue, _ in AudioQueueStop(queue, false) }, nil, nil, nil, 0, &made))
    let queue = made!
    try prepare(queue)
    try check("AudioQueueAllocateBuffer", AudioQueueAllocateBuffer(queue, UInt32(sound.samples.count), &buffer))
    sound.samples.withUnsafeBytes { buffer!.pointee.mAudioData.copyMemory(from: $0.baseAddress!, byteCount: $0.count) }
    buffer!.pointee.mAudioDataByteSize = UInt32(sound.samples.count)
    try check("AudioQueueEnqueueBuffer", AudioQueueEnqueueBuffer(queue, buffer!, 0, nil))
    return queue
}

/// Takes `queue` down to silence within `fadeOutS`.
func fadeOut(_ queue: AudioQueueRef) {
    AudioQueueSetParameter(queue, kAudioQueueParam_VolumeRampTime, fadeOutS)
    AudioQueueSetParameter(queue, kAudioQueueParam_Volume, 0)
}

/// Plays the WAV file `file` and exits: 0 at its end, `stoppedExitCode` after a fade when told to stop (SIGTERM, SIGINT).
/// Prints `playing` on stderr once it runs. Takes little CPU, and the memory of the sound.
func playAndExit(_ file: Data) throws -> Never {
    guard let sound = parseWav(file) else { throw AudioError(call: "reading a WAV file (16-bit or 32-bit float) from stdin", status: kAudioFileUnsupportedFileTypeError) }
    if sound.samples.isEmpty { exit(0) }
    nonisolated(unsafe) let queue = try soundQueue(sound)
    let signals = DispatchQueue(label: "signals")   // not the main queue: this may run on another thread, which must not serve it
    var stops: [DispatchSourceSignal] = []
    for sig in [SIGTERM, SIGINT] {
        let source = DispatchSource.makeSignalSource(signal: sig, queue: signals)
        source.setEventHandler {
            fadeOut(queue)
            // twice the fade: the device still holds a few ms that were mixed before it
            signals.asyncAfter(deadline: .now() + Double(fadeOutS) * 2) { _exit(stoppedExitCode) }
        }
        source.resume()
        signal(sig, SIG_IGN)   // only now: a signal before this ends the player at once, still silent; ignored earlier, one that came before the source watches would be lost
        stops.append(source)
    }
    try check("AudioQueueAddPropertyListener", AudioQueueAddPropertyListener(queue, kAudioQueueProperty_IsRunning, { _, queue, _ in
        var running: UInt32 = 1, size = UInt32(MemoryLayout<UInt32>.size)
        if AudioQueueGetProperty(queue, kAudioQueueProperty_IsRunning, &running, &size) == noErr, running == 0 { _exit(0) }
    }, nil))
    try check("AudioQueueStart", AudioQueueStart(queue, nil))
    FileHandle.standardError.write(Data("playing\n".utf8))
    while true { withExtendedLifetime(stops) { _ = sleep(1000) } }
}
