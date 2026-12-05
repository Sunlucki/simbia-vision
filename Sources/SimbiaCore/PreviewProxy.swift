import AVFoundation
import CoreMedia
import Foundation

/// A quick copy of a clip for the app's preview. Generated footage (Seedance, MAGI-2) has a key frame every ten
/// seconds: to show one frame the player decodes up to 250 before it, so a drag along the timeline got a new picture
/// only a few times a second. The copy is the same pictures at the same times and the same size, with a key frame
/// every 6 frames and no reordering — any frame is at most 5 decodes away. Only the preview's picture reads it: the
/// sound, the export, stills, colour matching and every measurement keep reading the original.
public enum PreviewProxy {
    /// Every this many frames a key frame.
    static let keyInterval = 6
    /// A clip needs a copy when its key frames are farther apart than this many frames.
    static let sparse = 15

    /// ~/Library/Caches/Simbia Vision/Preview
    public static let folder: URL = AppData.caches.appending(path: "Preview", directoryHint: .isDirectory)

    /// Where a file's copy lives: named by its path, size and date, so a changed file gets a new one.
    public static func url(for source: URL) -> URL {
        let file = source.resolvingSymlinksInPath()
        let attributes = try? FileManager.default.attributesOfItem(atPath: file.path)
        let stamp = (attributes?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let size = (attributes?[.size] as? NSNumber)?.int64Value ?? 0
        var hash: UInt64 = 14_695_981_039_346_656_037                           // FNV-1a: the same on every launch
        for byte in "\(file.path)|\(size)|\(Int64(stamp * 1000))|g\(keyInterval)s".utf8 { hash = (hash ^ UInt64(byte)) &* 1_099_511_628_211 }
        let name = file.deletingPathExtension().lastPathComponent.prefix(40)
        return folder.appending(path: "\(name)-\(String(hash, radix: 16)).mov")
    }

    /// Off (the preview plays the files themselves): `defaults write <bundle id> previewCopiesOff -bool YES`, or
    /// SIMBIA_NO_PREVIEW_COPIES in the environment.
    public static let off = UserDefaults.standard.bool(forKey: "previewCopiesOff") || ProcessInfo.processInfo.environment["SIMBIA_NO_PREVIEW_COPIES"] != nil

    /// The copy, when it has been made.
    public static func ready(for source: URL) -> URL? {
        guard !off else { return nil }
        let copy = url(for: source)
        return FileManager.default.fileExists(atPath: copy.path) ? copy : nil
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var tidied = false

    /// Marks these files' copies as used today and, once per launch, removes the copies no edit has used for 30 days
    /// (a project's clips take about as much again as copies: 0.6 GB for a four-minute edit).
    public static func keep(_ sources: [URL]) {
        let files = FileManager.default, now = Date()
        for source in sources {
            if let copy = ready(for: source) { try? files.setAttributes([.modificationDate: now], ofItemAtPath: copy.path) }
        }
        guard lock.withLock({ let first = !tidied; tidied = true; return first }) else { return }
        let old = now.addingTimeInterval(-30 * 86_400)
        for copy in (try? files.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [] {
            guard let used = (try? copy.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate, used < old else { continue }
            try? files.removeItem(at: copy)
        }
    }
    /// What a file is to the copies: its key frames far apart (the reason for a copy), close together, or not a file
    /// to copy — `plain` (says nothing about its colours: shown the same either way) or `fixed` (HDR, alpha: the edit
    /// then plays every file as it is).
    enum Verdict { case sparse, dense, plain, fixed }
    nonisolated(unsafe) private static var verdicts: [String: Verdict] = [:]

    private static func verdict(_ source: URL) async -> Verdict {
        let key = url(for: source).lastPathComponent
        if let known = lock.withLock({ verdicts[key] }) { return known }
        let verdict = await measure(source)
        lock.withLock { verdicts[key] = verdict }
        return verdict
    }

    /// The files of an edit to make copies of. One file with far-apart key frames is the reason; then every file that
    /// can have a copy gets one: the player shows a file that says nothing about its colours as its numbers are, and
    /// one tagged BT.709 converted — unless both come as copies (all tagged alike), a tagged file among copies came
    /// out lighter than among the files themselves (mean luma +3 of 255).
    public static func plan(_ sources: [URL]) async -> [URL] {
        guard !off else { return [] }
        var kinds: [(URL, Verdict)] = []
        for source in sources { kinds.append((source, await verdict(source))) }
        guard kinds.contains(where: { $0.1 == .sparse }), !kinds.contains(where: { $0.1 == .fixed }) else { return [] }
        return kinds.filter { $0.1 == .sparse || $0.1 == .dense }.map(\.0)
    }

    /// Whether the preview may play this edit's copies: all of them are made (see `plan`). Known only once `plan` has
    /// looked at the files — until then, and whenever one is missing, the files themselves are played.
    public static func usable(_ sources: [URL]) -> Bool {
        guard !off else { return false }
        var some = false
        for source in sources {
            switch lock.withLock({ verdicts[url(for: source).lastPathComponent] }) {
            case .sparse, .dense: if ready(for: source) == nil { return false }; some = true
            case .plain: continue
            case .fixed, nil: return false
            }
        }
        return some
    }

    private static func measure(_ source: URL) async -> Verdict {
        guard !Project.stillTypes.contains(source.pathExtension.lowercased()) else { return .plain }
        let asset = AVURLAsset(url: source)
        guard let track = try? await asset.loadTracks(withMediaType: .video).first,
              let description = try? await track.load(.formatDescriptions).first else { return .plain }
        let codec = CMFormatDescriptionGetMediaSubType(description)
        if await Project.isHDR(track) { return .fixed }
        if let alpha = CMFormatDescriptionGetExtension(description, extensionKey: kCMFormatDescriptionExtension_ContainsAlphaChannel) as? Bool, alpha { return .fixed }
        guard codec == kCMVideoCodecType_H264 || codec == kCMVideoCodecType_HEVC else { return tagged(description) ? .fixed : .plain }
        guard let reader = try? AVAssetReader(asset: asset) else { return .dense }
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)        // the samples as they are in the file
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { return .dense }
        reader.add(output)
        guard reader.startReading() else { return .dense }
        var sinceKey = 0, widest = 0
        while let sample = output.copyNextSampleBuffer() {
            guard CMSampleBufferGetNumSamples(sample) > 0 else { continue }
            let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[CFString: Any]]
            let notSync = attachments?.first?[kCMSampleAttachmentKey_NotSync] as? Bool ?? false
            if notSync { sinceKey += 1; widest = max(widest, sinceKey) } else { sinceKey = 0 }
            if widest > sparse { reader.cancelReading(); return .sparse }
        }
        return .dense
    }

    private static func tagged(_ description: CMFormatDescription) -> Bool {
        [kCMFormatDescriptionExtension_ColorPrimaries, kCMFormatDescriptionExtension_TransferFunction, kCMFormatDescriptionExtension_YCbCrMatrix]
            .contains { CMFormatDescriptionGetExtension(description, extensionKey: $0) != nil }
    }

    /// Makes the copy (nothing when it is there already). The frames keep their own times; the size and the turn are the
    /// file's. Written beside its place and moved in when whole, so a half-made one is never read.
    @discardableResult public static func make(_ source: URL) async throws -> URL {
        do { return try await write(source) }
        catch {
            // not tried again for this file while the app runs (unless it was only cancelled)
            if !(error is CancellationError) { let key = url(for: source).lastPathComponent; lock.withLock { verdicts[key] = .fixed } }
            throw error
        }
    }

    private static func write(_ source: URL) async throws -> URL {
        let target = url(for: source)
        if FileManager.default.fileExists(atPath: target.path) { return target }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let asset = AVURLAsset(url: source, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        guard let track = try await asset.loadTracks(withMediaType: .video).first else {
            throw NSError(domain: "Simbia", code: 30, userInfo: [NSLocalizedDescriptionKey: "preview copy: no picture in \(source.lastPathComponent)"])
        }
        let size = try await track.load(.naturalSize)
        let transform = try await track.load(.preferredTransform)
        let range = try await track.load(.timeRange)

        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
        ])
        output.alwaysCopiesSampleData = false
        reader.add(output)

        let scratch = folder.appending(path: ".\(UUID().uuidString).mov")
        let writer = try AVAssetWriter(outputURL: scratch, fileType: .mov)
        let settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: Int(size.width.rounded()), AVVideoHeightKey: Int(size.height.rounded()),
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: max(4_000_000, Int(size.width * size.height * 12)),     // ≈11 Mbit/s at 720p
                AVVideoMaxKeyFrameIntervalKey: keyInterval,
                AVVideoAllowFrameReorderingKey: false,
                AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
            ] as [String: Any],
            // The player shows an untagged file's numbers as they are. The encoder tags whatever it writes (as BT.709
            // when told nothing), and the player then converts from that: tagged BT.709 the copy came out lighter in
            // the preview (mean luma +7 of 255); tagged with the sRGB curve it is shown as the file is (measured on 13
            // frames of 17 clips, one of them a tagged 10-bit HEVC: the same mean luma, 42–53 dB).
            AVVideoColorPropertiesKey: [AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                                        AVVideoTransferFunctionKey: AVVideoTransferFunction_IEC_sRGB,
                                        AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2],
        ]
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        input.transform = transform
        input.expectsMediaDataInRealTime = false
        input.mediaTimeScale = try await track.load(.naturalTimeScale)
        writer.add(input)
        guard reader.startReading(), writer.startWriting() else {
            throw reader.error ?? writer.error ?? NSError(domain: "Simbia", code: 31, userInfo: [NSLocalizedDescriptionKey: "preview copy: cannot start"])
        }
        writer.startSession(atSourceTime: range.start)

        let queue = DispatchQueue(label: "simbia.preview-copy", qos: .utility)
        nonisolated(unsafe) let reading = output, writing = input
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            writing.requestMediaDataWhenReady(on: queue) {
                while writing.isReadyForMoreMediaData {
                    if Task.isCancelled { reader.cancelReading() }
                    guard let sample = reading.copyNextSampleBuffer() else {
                        writing.markAsFinished()
                        done.resume()
                        return
                    }
                    // only the frames of the picture's own stretch: a file can hold one before its first (cut off by its
                    // edit list) — the player never shows it, and the copy must not either
                    let at = CMSampleBufferGetPresentationTimeStamp(sample)
                    guard at.isValid, at >= range.start, at < range.end else { continue }
                    // the decoder's own guess at the colours off the frame, so the encoder converts nothing: the numbers
                    // go into the copy as they are
                    if let picture = CMSampleBufferGetImageBuffer(sample) {
                        for key in [kCVImageBufferColorPrimariesKey, kCVImageBufferTransferFunctionKey, kCVImageBufferYCbCrMatrixKey, kCVImageBufferCGColorSpaceKey] {
                            CVBufferRemoveAttachment(picture, key)
                        }
                    }
                    if !writing.append(sample) { reader.cancelReading() }
                }
            }
        }
        guard reader.status == .completed, !Task.isCancelled else {
            writer.cancelWriting()
            try? FileManager.default.removeItem(at: scratch)
            throw reader.error ?? writer.error ?? CancellationError()
        }
        writer.endSession(atSourceTime: range.end)             // the last frame keeps its length
        await writer.finishWriting()
        guard writer.status == .completed else {
            try? FileManager.default.removeItem(at: scratch)
            throw writer.error ?? NSError(domain: "Simbia", code: 32, userInfo: [NSLocalizedDescriptionKey: "preview copy: not written"])
        }
        if FileManager.default.fileExists(atPath: target.path) { try? FileManager.default.removeItem(at: scratch) }
        else { try FileManager.default.moveItem(at: scratch, to: target) }
        return target
    }
}

extension Project {
    /// The files whose picture the preview plays (shots and overlay videos), each once.
    public func previewSources(projectURL: URL?) -> [URL] {
        var seen = Set<String>(), out: [URL] = []
        for shot in shots + layers where !Self.stillTypes.contains((shot.src as NSString).pathExtension.lowercased()) {
            let url = Self.resolve(shot.src, relativeTo: projectURL)
            if seen.insert(url.path).inserted { out.append(url) }
        }
        return out
    }
}
