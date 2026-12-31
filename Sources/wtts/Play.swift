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

/// How long the sound may stand still before a new queue takes over: once it moved, and while a queue starts (a Bluetooth device needs a while to wake; twice as long after each start in vain, as a slow start is thrown away when its time is over).
let standstillS = 1.0, startS = 3.0
/// No sound for this long: give up. A switch to a headset that does not come up in time kept macOS from starting any sound for 18 s.
let giveUpS = 40.0

/// Tells whoever started the player; nobody listening any more is no reason to stop (`write` of a `FileHandle` would abort).
func say(_ line: String) { try? FileHandle.standardError.write(contentsOf: Data(line.utf8)) }

func secondsNow() -> Double { Double(DispatchTime.now().uptimeNanoseconds) / 1e9 }

/// Plays a sound to its end, whatever the output device does. When the device changes, a queue can stand still for ever, fail to start, or say that it is over too early:
/// then a new queue goes on from the last position. Audio calls can block meanwhile, so each queue has its own thread and `watch` makes none itself.
final class Player: @unchecked Sendable {
    private let sound: WavSound, frames: Int, rate: Double
    private let onQueue: @Sendable (AudioQueueRef, Int) -> Void
    private let lock = NSLock()
    // all below under `lock`
    private var queue: AudioQueueRef?, attempt = 0, dead = false, patienceS = startS
    private var heard = 0            // frames played
    private var attemptAt = secondsNow(), movedAt = secondsNow(), attemptMoved = false
    private let beganAt = secondsNow()
    private var sounded = false

    /// `onQueue` sees each queue once it runs, with its number (a test makes one stand still).
    init(_ sound: WavSound, onQueue: @escaping @Sendable (AudioQueueRef, Int) -> Void = { _, _ in }) {
        self.sound = sound; self.onQueue = onQueue
        frames = sound.samples.count / Int(sound.format.mBytesPerFrame); rate = sound.format.mSampleRate
    }

    private func locked<T>(_ body: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return body() }

    var current: AudioQueueRef? { locked { queue } }

    /// A new queue from the last position on; the one before is silenced and let go.
    private func go() {
        let (old, n, from) = locked { () -> (AudioQueueRef?, Int, Int) in
            let old = queue
            if attempt > 0 { patienceS = attemptMoved ? startS : dead ? patienceS : patienceS * 2 }
            queue = nil; attempt += 1; dead = false; attemptMoved = false; attemptAt = secondsNow()
            return (old, attempt, heard)
        }
        if let old {
            nonisolated(unsafe) let old = old
            Thread.detachNewThread { AudioQueueSetParameter(old, kAudioQueueParam_Volume, 0) }   // its own thread disposes of it, which may be in a call on it now
        }
        Thread.detachNewThread { self.play(n, from: from) }
    }

    private func play(_ n: Int, from: Int) {
        let rest = WavSound(format: sound.format, samples: Data(sound.samples.dropFirst(from * Int(sound.format.mBytesPerFrame))))
        var made: AudioQueueRef?
        do {
            let q = try soundQueue(rest)
            made = q
            if from > 0 { AudioQueueSetParameter(q, kAudioQueueParam_Volume, 0) }   // a start in the middle of a wave is a click
            try check("AudioQueueStart", AudioQueueStart(q, nil))
            let mine = locked { () -> Bool in if attempt == n { queue = q }; return attempt == n }
            guard mine else { AudioQueueDispose(q, true); return }
            if from > 0 {
                AudioQueueSetParameter(q, kAudioQueueParam_VolumeRampTime, fadeOutS)
                AudioQueueSetParameter(q, kAudioQueueParam_Volume, 1)
            }
            onQueue(q, n)
            follow(q, n, from: from)
            locked { if queue == q { queue = nil } }
            AudioQueueDispose(q, true)
        } catch {
            say("\(error.localizedDescription)\n")
            if let made { AudioQueueDispose(made, true) }
            locked { if attempt == n { dead = true } }
        }
    }

    /// Notes how far queue `n` is until it ends or another took over.
    private func follow(_ q: AudioQueueRef, _ n: Int, from: Int) {
        let started = secondsNow()
        var ran = false, timed = false
        while locked({ attempt == n }) {
            var time = AudioTimeStamp(), running: UInt32 = 0, size = UInt32(MemoryLayout<UInt32>.size)
            let known = AudioQueueGetCurrentTime(q, nil, &time, nil) == noErr && time.mFlags.contains(.sampleTimeValid)
            let asked = AudioQueueGetProperty(q, kAudioQueueProperty_IsRunning, &running, &size) == noErr
            let now = secondsNow()
            if known, time.mSampleTime > 0 { timed = true }
            // a new device can make the clock jump: never further than the time that has passed
            let at = known ? min(from + Int(max(0, min(time.mSampleTime, (now - started) * rate))), frames) : from
            locked {
                guard attempt == n, at > heard else { return }
                if !sounded { sounded = true; say("playing\n") }
                heard = at; movedAt = now; attemptMoved = true
            }
            if asked, running == 1 { ran = true }
            if asked, running == 0, ran || timed {   // one that never ran may be waiting for a device that wakes: `run` decides
                // over; not heard to its end: it was cut off (a queue that never told its time is judged by the clock)
                let left = Double(frames - locked { heard }) / rate
                if timed ? left < 0.3 : ran && now - started > left - 0.3 { _exit(0) }
                return locked { if attempt == n { dead = true } }
            }
            usleep(20_000)
        }
    }

    /// Plays; returns only when nothing sounds any more for `giveUpS`. Says on stderr `playing` at the first sound, and `late N` when the sound is N ms behind because it stood still or could not start.
    func run() {
        go()
        var told = 0.0
        while true {
            usleep(50_000)
            let now = secondsNow()
            let (still, since, patience, isDead, moved, done, late) = locked {
                (now - movedAt, now - attemptAt, patienceS, dead, attemptMoved, heard >= frames, now - beganAt - Double(heard) / rate)
            }
            if done, still > standstillS { _exit(0) }   // all of it was played, the queue only does not say so
            if done { continue }
            if late > told + 0.25 {
                told = late
                say("late \(Int(late * 1000))\n")
            }
            if still > giveUpS { return }
            if isDead ? since > 0.5 : moved ? still > standstillS : since > patience { go() }
        }
    }
}

/// Plays the WAV file `file` and exits: 0 at its end, `stoppedExitCode` after a fade when told to stop (SIGTERM, SIGINT).
/// Takes little CPU, and the memory of the sound.
func playAndExit(_ file: Data, onQueue: @escaping @Sendable (AudioQueueRef, Int) -> Void = { _, _ in }) throws -> Never {
    guard let sound = parseWav(file) else { throw AudioError(call: "reading a WAV file (16-bit or 32-bit float) from stdin", status: kAudioFileUnsupportedFileTypeError) }
    if sound.samples.isEmpty { exit(0) }
    signal(SIGPIPE, SIG_IGN)   // see `say`
    let player = Player(sound, onQueue: onQueue)
    let signals = DispatchQueue(label: "signals"), fades = DispatchQueue(label: "fades")   // not the main queue: this may run on another thread, which must not serve it
    var stops: [DispatchSourceSignal] = []
    for sig in [SIGTERM, SIGINT] {
        let source = DispatchSource.makeSignalSource(signal: sig, queue: signals)
        source.setEventHandler {
            // twice the fade: the device still holds a few ms that were mixed before it. The fade itself may block while the device changes; the end does not wait for it.
            signals.asyncAfter(deadline: .now() + Double(fadeOutS) * 2) { _exit(stoppedExitCode) }
            fades.async { if let queue = player.current { fadeOut(queue) } }
        }
        source.resume()
        signal(sig, SIG_IGN)   // only now: a signal before this ends the player at once, still silent; ignored earlier, one that came before the source watches would be lost
        stops.append(source)
    }
    withExtendedLifetime(stops) { player.run() }
    throw AudioError(call: "playing (no sound for \(Int(giveUpS)) s)", status: kAudioHardwareNotRunningError)
}
