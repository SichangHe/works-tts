import AudioToolbox
import Foundation

// `play-test render`: renders a loud tone through the player's own queue without a device, stopping it in the middle, and looks at the samples.
// `play-test`: plays the WAV on stdin, as `wtts --play` does.
// `play-test hang`: the same, but its first queue stands still after 0.5 s, as when the output device changes.
// `play-test cut`: the same, but its first queue ends after 0.5 s.
// `play-test mute`: the same, but its first queue ends as soon as it runs.

let rate = 24000.0, hz = 440.0, amp = 0.5
func tone(seconds: Double) -> WavSound {
    let pcm = (0..<Int(rate * seconds)).map { Int16(amp * 32767 * sin(2 * .pi * hz * Double($0) / rate)) }
    let format = AudioStreamBasicDescription(mSampleRate: rate, mFormatID: kAudioFormatLinearPCM,
        mFormatFlags: kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked, mBytesPerPacket: 2, mFramesPerPacket: 1,
        mBytesPerFrame: 2, mChannelsPerFrame: 1, mBitsPerChannel: 16, mReserved: 0)
    return WavSound(format: format, samples: pcm.withUnsafeBytes { Data($0) })
}

/// The samples heard when `stop` is called after `stopAt` samples, rendered 256 at a time.
func render(stopAt: Int, _ stop: (AudioQueueRef) -> Void) throws -> [Double] {
    var sound = tone(seconds: 1), layout = AudioChannelLayout(), time = AudioTimeStamp(), out: [Double] = []
    layout.mChannelLayoutTag = kAudioChannelLayoutTag_Mono
    let queue = try soundQueue(sound) { try check("AudioQueueSetOfflineRenderFormat", AudioQueueSetOfflineRenderFormat($0, &sound.format, &layout)) }, step: UInt32 = 256
    try check("AudioQueueStart", AudioQueueStart(queue, nil))
    var buffer: AudioQueueBufferRef?
    try check("AudioQueueAllocateBuffer", AudioQueueAllocateBuffer(queue, step * 2, &buffer))
    time.mFlags = .sampleTimeValid
    try check("AudioQueueOfflineRender", AudioQueueOfflineRender(queue, &time, buffer!, 0))
    var stopped = false
    while out.count < Int(rate * 0.8) {
        if !stopped, out.count >= stopAt { stopped = true; stop(queue) }
        try check("AudioQueueOfflineRender", AudioQueueOfflineRender(queue, &time, buffer!, step))
        let n = Int(buffer!.pointee.mAudioDataByteSize) / 2
        if n == 0 { break }
        let p = buffer!.pointee.mAudioData.assumingMemoryBound(to: Int16.self)
        out += (0..<n).map { Double(p[$0]) / 32767 }
        time.mSampleTime += Double(n)
    }
    AudioQueueDispose(queue, true)
    return out
}

if CommandLine.arguments.dropFirst().first == "render" {
    /// Largest step from one sample to the next: a tone's own is `amp * 2 pi hz / rate`, a hard cut's up to `amp`.
    func largestStep(_ s: [Double]) -> Double { zip(s, s.dropFirst()).map { abs($1 - $0) }.max() ?? 0 }
    let own = amp * 2 * .pi * hz / rate
    // several places in the wave, so that a cut cannot hide in a zero crossing
    var hardest = 0.0
    for stopAt in stride(from: 8000, to: 9000, by: 256) {
        let faded = try render(stopAt: stopAt, fadeOut)
        let quietFrom = (faded.lastIndex { abs($0) > 0.001 } ?? 0) + 1
        let lateMs = Double(quietFrom - stopAt) / rate * 1000, step = largestStep(faded)
        print(String(format: "stopped at %d: silent after %.1f ms, largest step %.4f (the tone's own %.4f)", stopAt, lateMs, step, own))
        guard faded.count > stopAt + 2000, step < own * 1.2, lateMs > 5, lateMs < 45 else { print("FAILED: not a fade"); exit(1) }
        hardest = max(hardest, largestStep(Array(faded.prefix(stopAt)) + [0]))
    }
    print(String(format: "the same places cut hard: largest step %.4f", hardest))
    guard hardest > own * 1.5 else { print("FAILED: the check does not see a hard cut"); exit(1) }
} else {
    let mode = CommandLine.arguments.dropFirst().first
    do {
        try playAndExit(FileHandle.standardInput.readDataToEndOfFile()) { queue, n in
            guard n == 1, let mode else { return }
            nonisolated(unsafe) let queue = queue
            Thread.detachNewThread { if mode != "mute" { usleep(500_000) }; if mode == "hang" { AudioQueuePause(queue) } else { AudioQueueStop(queue, true) } }
        }
    } catch { print("play-test: \(error.localizedDescription)"); exit(2) }
}
