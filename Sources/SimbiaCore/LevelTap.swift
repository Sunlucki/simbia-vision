import AVFoundation
import MediaToolbox

/// The preview's sound levels — gain, fades and their arcs, ducking — put on every sample of a sound track by our own
/// code as the player plays it (an audio processing tap), by the very curve the export's volume ramps follow
/// (`Volume.level`). The player's own volume ramps changed the level a buffer at a time, which clicked where a fade
/// starts or ends; the export reads the same ramps sample by sample and never did. A change made while it plays
/// (`retarget`) glides over 20 ms instead of jumping.
public final class LevelTap: @unchecked Sendable {
    /// One track's levels: its clips (in time order, not overlapping) with the length each plays and its ducking.
    public struct Levels: @unchecked Sendable {
        let clips: [(clip: AudioClip, span: Double, dip: [Float]?)]
        let panLaw: Double

        /// The level at `t` on the edit's clock; `k` is where the last look ended (a buffer goes forward). Between clips
        /// the one before holds its last level, before the first the first holds its first — as the ramps did.
        func value(at t: Double, from k: inout Int) -> Float {
            guard !clips.isEmpty else { return 1 }
            if k >= clips.count || clips[k].clip.start > t { k = 0 }
            while k + 1 < clips.count, clips[k + 1].clip.start <= t { k += 1 }
            let c = clips[k]
            return Volume.level(c.clip, span: c.span, dip: c.dip, panLaw: panLaw, at: min(max(t - c.clip.start, 0), c.span))
        }
    }

    /// The tap for the track's mix parameters — handed over once (`takeProcessor`): it keeps this object alive for as
    /// long as the player uses it, so this one must not keep it in turn.
    private var processor: MTAudioProcessingTap?
    public func takeProcessor() -> MTAudioProcessingTap? { defer { processor = nil }; return processor }
    public private(set) var levels: Levels
    private var gliding: Levels?
    private var glide = 1.0
    private var generation = 0
    private let lock = NSLock()
    // the render thread's own
    private var rate = 48_000.0, channels = 2, interleaved = false
    private let late: Bool
    private var told = Double.nan, toldFrames = 0
    // for the sound watchdog: when (uptime) the player last asked this tap for a buffer, and last gave it one with a time
    private var asked = 0.0, timed = 0.0, untimed = 0
    private var lastStart = Double.nan, lastGain: Float = 0, peakIn: Float = 0, peakOut: Float = 0
    private var loudIn = 0.0, loudOut = 0.0

    /// For the log: the edit time the last buffer was taken to start at, the level it got, and the loudest sample in and
    /// out since the last look.
    public func heard() -> (time: Double, gain: Float, peakIn: Float, peakOut: Float) {
        lock.withLock { defer { peakIn = 0; peakOut = 0 }; return (lastStart, lastGain, peakIn, peakOut) }
    }

    /// Whether a clip of this track sounds at `t` on the edit (a level above nothing).
    public func sounds(at t: Double) -> Bool {
        let now = lock.withLock { levels }
        guard now.clips.contains(where: { $0.clip.start <= t && t < $0.clip.start + $0.span }) else { return false }
        var k = 0
        return now.value(at: t, from: &k) > 0.0005
    }

    /// Seconds since the player last asked this tap for sound, since it last gave a buffer with a time, and how many
    /// buffers in a row came without one (those stay silent).
    public func health() -> (asked: Double, timed: Double, untimed: Int) {
        let now = ProcessInfo.processInfo.systemUptime
        return lock.withLock { (now - asked, now - timed, untimed) }
    }
    /// Seconds since this track last had a sample above nothing coming in, and going out.
    public func lastLoud() -> (into: Double, out: Double) {
        let now = ProcessInfo.processInfo.systemUptime
        return lock.withLock { (now - loudIn, now - loudOut) }
    }
    /// For `simbia playtap`: what the tap let through (the left channel), with the edit time of its first sample.
    public var record = false
    private var recorded: [(start: Double, samples: [Float])] = []
    public func takeRecorded() -> [(start: Double, samples: [Float])] { lock.withLock { defer { recorded = [] }; return recorded } }
    public var sampleRate: Double { rate }

    /// `late`: the tap sits after the mix's effects. The player starts a track with a tap before them 0.3 s later
    /// (measured: space to moving picture 0.75 s against 0.4 s); the price is that a late tap is told the time of the
    /// buffer before, which `apply` makes up for.
    init(_ levels: Levels, late: Bool = false) {
        self.levels = levels
        self.late = late
        var callbacks = MTAudioProcessingTapCallbacks(
            version: kMTAudioProcessingTapCallbacksVersion_0,
            clientInfo: UnsafeMutableRawPointer(Unmanaged.passRetained(self).toOpaque()),
            init: { _, info, storage in storage.pointee = info },
            finalize: { tap in Unmanaged<LevelTap>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).release() },
            prepare: { tap, _, format in
                let me = Unmanaged<LevelTap>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).takeUnretainedValue()
                me.rate = format.pointee.mSampleRate
                me.channels = Int(format.pointee.mChannelsPerFrame)
                me.interleaved = format.pointee.mFormatFlags & kAudioFormatFlagIsNonInterleaved == 0
            },
            unprepare: nil,
            process: { tap, frames, _, buffers, framesOut, flagsOut in
                let me = Unmanaged<LevelTap>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).takeUnretainedValue()
                var range = CMTimeRange()
                guard MTAudioProcessingTapGetSourceAudio(tap, frames, buffers, flagsOut, &range, framesOut) == noErr else { return }
                me.apply(buffers, frames: Int(framesOut.pointee), reported: range.start)
            })
        var tap: MTAudioProcessingTap?
        if MTAudioProcessingTapCreate(kCFAllocatorDefault, &callbacks, late ? kMTAudioProcessingTapCreationFlag_PostEffects : kMTAudioProcessingTapCreationFlag_PreEffects, &tap) == noErr {
            processor = tap
        } else {
            Unmanaged.passUnretained(self).release()                 // the tap never took it
        }
    }

    /// New levels for the track while it plays (a level edit): they take over within 20 ms.
    public func retarget(_ new: Levels) {
        lock.withLock { gliding = levels; levels = new; glide = 0; generation += 1 }
    }

    private func apply(_ buffers: UnsafeMutablePointer<AudioBufferList>, frames n: Int, reported: CMTime) {
        let list = UnsafeMutableAudioBufferListPointer(buffers)
        // A buffer without a time (the first after a start or a seek: the player's silent preroll) stays silent. (A tap
        // after the mix's effects is told the buffer before's time; this one, before them, its own — measured.)
        let known = reported.isNumeric
        let uptime = ProcessInfo.processInfo.systemUptime
        lock.withLock { asked = uptime; if known { timed = uptime; untimed = 0 } else { untimed += 1 } }
        var start = reported.seconds
        guard known else {
            told = .nan
            for b in list { if let d = b.mData { memset(d, 0, Int(b.mDataByteSize)) } }
            return
        }
        if late {
            // told the buffer before's start: this one's is a buffer further — by the step between the last two when
            // they follow one another (any speed, either way), else by the last buffer's length
            let step = start - told
            let length = Double(toldFrames > 0 ? toldFrames : n) / rate
            let ahead = told.isNaN || abs(step) > length * 6 || step == 0 ? length : step
            told = start; toldFrames = n
            start += ahead
        }
        let (now, before, from, made) = lock.withLock { (levels, gliding, glide, generation) }
        var g = from
        let step = 1 / (0.02 * rate)
        var k = 0, kb = 0
        var gains = [Float](repeating: 0, count: n)
        for i in 0..<n {
            let t = start + Double(i) / rate
            var v = now.value(at: t, from: &k)
            if g < 1, let before {
                let w = before.value(at: t, from: &kb)
                v = w + (v - w) * Float(g)
                g = min(1, g + step)
            }
            gains[i] = v
        }
        if before != nil { lock.withLock { if generation == made { glide = g; if g >= 1 { gliding = nil } } } }
        var loudIn: Float = 0, loudOut: Float = 0
        if let d = list[0].mData?.assumingMemoryBound(to: Float.self) {
            let stride = interleaved ? channels : 1
            var i = 0
            while i < n { let v = abs(d[i * stride]); if v > loudIn { loudIn = v }; let w = v * gains[i]; if w > loudOut { loudOut = w }; i += 8 }
        }
        lock.withLock {
            lastStart = start; lastGain = gains.last ?? 0; peakIn = max(peakIn, loudIn); peakOut = max(peakOut, loudOut)
            if loudIn > 0.0005 { self.loudIn = uptime }
            if loudOut > 0.0005 { self.loudOut = uptime }
        }
        if interleaved {
            guard let d = list[0].mData?.assumingMemoryBound(to: Float.self) else { return }
            for i in 0..<n { for c in 0..<channels { d[i * channels + c] *= gains[i] } }
        } else {
            for b in list { guard let d = b.mData?.assumingMemoryBound(to: Float.self) else { continue }; for i in 0..<n { d[i] *= gains[i] } }
        }
        if record, let d = list[0].mData?.assumingMemoryBound(to: Float.self) {
            let step = interleaved ? channels : 1
            let left = (0..<n).map { d[$0 * step] }
            lock.withLock { recorded.append((start, left)) }
        }
    }
}
