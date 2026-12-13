import AVFoundation

enum ExportResolution: String, CaseIterable, Identifiable {
    case p2160 = "4K", p1080 = "1080p", p720 = "720p"
    /// The recording's own pixel size (capped at 4K).
    case original = "Original"
    var id: String { rawValue }
    var shortSide: CGFloat {
        switch self {
        case .p2160: return 2160
        case .p1080: return 1080
        case .p720: return 720
        case .original: return 2160
        }
    }
    /// Target video bitrate at 60 fps.
    var bitrate: Int {
        switch self {
        case .p2160: return 45_000_000
        case .p1080: return 14_000_000
        case .p720: return 7_000_000
        case .original: return 30_000_000
        }
    }
}

extension ExportResolution {
    func shortSide(for project: Project) -> CGFloat {
        self == .original ? min(max(project.sourceShortSide, 360), 2160) : shortSide
    }
}

final class Exporter {
    private var cancelled = false
    private var reader: AVAssetReader?
    private let lock = NSLock()

    func cancel() {
        lock.lock(); cancelled = true; lock.unlock()
        if let reader { Self.stopReading(reader) }
    }

    /// AVFoundation crashes if a reader that already failed or finished is cancelled.
    private static func stopReading(_ reader: AVAssetReader) {
        if reader.status == .reading { reader.cancelReading() }
    }

    private var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return cancelled }

    /// Renders the project to an MP4. `progress` is called with 0...1 on an arbitrary queue.
    func export(ref: ProjectRef, to url: URL, resolution: ExportResolution, fps: Int32,
                progress: @escaping (Double) -> Void) async throws {
        // Keep macOS from throttling (App Nap) or sleeping while a long export runs in the
        // background. Without this a 10+ minute export could crawl once the window lost focus.
        let activity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiated, .idleSystemSleepDisabled, .suddenTerminationDisabled],
            reason: "Exporting a Framecast video")
        defer { ProcessInfo.processInfo.endActivity(activity) }
        do {
            try await run(ref: ref, to: url, resolution: resolution, fps: fps, progress: progress)
        } catch {
            // Never leave a broken, half-written file behind.
            Self.removePartialFiles(for: url)
            throw ExportError.describe(error)
        }
    }

    /// Removes the output and the writer's hidden temporary copies ("<name>.sb-XXXX"), which a
    /// failed export used to leave behind, sometimes hundreds of megabytes each.
    static func removePartialFiles(for url: URL) {
        let fm = FileManager.default
        try? fm.removeItem(at: url)
        let folder = url.deletingLastPathComponent()
        let prefix = url.lastPathComponent + ".sb-"
        for name in (try? fm.contentsOfDirectory(atPath: folder.path)) ?? [] where name.hasPrefix(prefix) {
            try? fm.removeItem(at: folder.appendingPathComponent(name))
        }
    }

    private func run(ref: ProjectRef, to url: URL, resolution: ExportResolution, fps: Int32,
                     progress: @escaping (Double) -> Void) async throws {
        var project = ref.project
        // Never export raw microphone audio just because clean-up hasn't finished yet.
        // If it can't be made at all, the original recording is used.
        await VoiceCleanup.shared.ensure(ref)
        if isCancelled { throw CancellationError() }
        let built = try await CompositionBuilder.build(ref)
        if project.sourceSize == nil { project.sourceSize = built.sourceSize }
        let size = project.canvasSize(shortSide: resolution.shortSide(for: project))
        let range = CMTimeRange(start: .zero, duration: built.duration)

        let bitrate = Self.bitrate(size: size, resolution: resolution, fps: fps)

        // Screen recordings usually compress far below the target bitrate, so only refuse
        // when the disk is practically full. Running out part-way is handled cleanly below,
        // and the editor warns beforehand when space looks tight.
        try? FileManager.default.removeItem(at: url)
        if let free = Self.freeSpace(at: url.deletingLastPathComponent()), free < Self.minimumFreeSpace {
            throw ExportError.diskFull(free: free)
        }

        let reader = try AVAssetReader(asset: built.composition)
        reader.timeRange = range
        self.reader = reader
        if isCancelled { throw CancellationError() }

        let videoTracks = built.composition.tracks(withMediaType: .video)
        let videoOut = AVAssetReaderVideoCompositionOutput(videoTracks: videoTracks, videoSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
        ])
        videoOut.videoComposition = CompositionBuilder.videoComposition(built, project: project, folder: ref.folder, renderSize: size, fps: fps)
        videoOut.alwaysCopiesSampleData = false
        reader.add(videoOut)

        let audioTracks = built.composition.tracks(withMediaType: .audio)
        var audioOut: AVAssetReaderAudioMixOutput?
        if !audioTracks.isEmpty {
            let out = AVAssetReaderAudioMixOutput(audioTracks: audioTracks, audioSettings: [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVSampleRateKey: 48_000,
                AVNumberOfChannelsKey: 2,
            ])
            out.audioMix = CompositionBuilder.audioMix(built, audio: project.audio, clips: project.audioClips ?? [])
            out.alwaysCopiesSampleData = false
            out.audioTimePitchAlgorithm = .timeDomain     // keeps voices natural in sped-up clips
            reader.add(out)
            audioOut = out
        }

        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        // Off on purpose. "Optimise for network use" rewrites the finished file to move its index
        // to the front, and on current macOS that leaves a hidden full-size copy next to the
        // export ("<name>.mp4.sb-XXXX") — every export silently took twice its size on disk.
        // Upload sites (YouTube, Loom, Slack…) don't need it; only self-hosted progressive
        // playback starts a little later.
        writer.shouldOptimizeForNetworkUse = false
        let videoIn = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: Int(size.width),
            AVVideoHeightKey: Int(size.height),
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: bitrate,
                AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
                AVVideoExpectedSourceFrameRateKey: Int(fps),
                AVVideoMaxKeyFrameIntervalKey: Int(fps) * 2,
            ],
            AVVideoColorPropertiesKey: [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: ColorMode.transfer,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2,
            ],
        ])
        videoIn.expectsMediaDataInRealTime = false
        writer.add(videoIn)
        var audioIn: AVAssetWriterInput?
        if audioOut != nil {
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: 48_000,
                AVNumberOfChannelsKey: 2,
                AVEncoderBitRateKey: 192_000,
            ])
            input.expectsMediaDataInRealTime = false
            writer.add(input)
            audioIn = input
        }

        guard reader.startReading() else { throw reader.error ?? ExportError.failed }
        guard writer.startWriting() else { throw writer.error ?? ExportError.failed }
        writer.startSession(atSourceTime: range.start)

        let total = max(range.duration.seconds, 0.01)
        final class Last: @unchecked Sendable { var value = -1.0 }   // only touched on the video queue
        let last = Last()
        let video = Pump(label: "framecast.export.video")
        let audio = Pump(label: "framecast.export.audio")
        // If the writer or reader fails part-way (disk full, unreadable media), an input can stop
        // asking for data and its pump would wait forever. Watch for that and stop both pumps.
        let watchdog = Task.detached { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 250_000_000)
                let userCancelled = self?.isCancelled ?? true
                if writer.status == .failed || reader.status == .failed || reader.status == .cancelled || userCancelled {
                    // Only a person's Cancel stops the reader; after a failure, stopping the pumps
                    // is enough (cancelling a reader that just failed can crash AVFoundation).
                    if userCancelled { Exporter.stopReading(reader) }
                    video.stop(); audio.stop()
                    return
                }
            }
        }
        async let videoDone: Void = video.run(from: videoOut, to: videoIn, reader: reader, writer: writer,
                                              cancelled: { [weak self] in self?.isCancelled ?? true }) { pts in
            let p = min(max((pts.seconds - range.start.seconds) / total, 0), 1)
            // About 500 updates for the whole export, instead of one per frame.
            if p - last.value >= 0.002 { last.value = p; progress(p) }
        }
        if let audioOut, let audioIn {
            async let audioDone: Void = audio.run(from: audioOut, to: audioIn, reader: reader, writer: writer,
                                                  cancelled: { [weak self] in self?.isCancelled ?? true }) { _ in }
            _ = await (videoDone, audioDone)
        } else {
            await videoDone
        }
        watchdog.cancel()

        if isCancelled || reader.status == .cancelled && writer.status != .failed {
            writer.cancelWriting()
            throw CancellationError()
        }
        if writer.status == .failed {
            throw writer.error ?? ExportError.failed
        }
        if reader.status == .failed {
            writer.cancelWriting()
            throw reader.error ?? ExportError.failed
        }
        writer.endSession(atSourceTime: range.end)
        await writer.finishWriting()
        if writer.status != .completed { throw writer.error ?? ExportError.failed }
        progress(1)
    }

    static let minimumFreeSpace: Int64 = 100_000_000

    /// Target video bitrate, scaled to the real frame size (matters for Original and odd shapes).
    static func bitrate(size: CGSize, resolution: ExportResolution, fps: Int32) -> Int {
        let reference = resolution.shortSide * resolution.shortSide * 16 / 9
        let scaled = Int(Double(resolution.bitrate) * Double(size.width * size.height / reference))
        let full = min(max(scaled, 4_000_000), 60_000_000)
        return fps > 30 ? full : full * 2 / 3
    }

    /// The most an export is likely to need. Usually much less: still screens compress well.
    static func worstCaseSize(project: Project, resolution: ExportResolution, fps: Int32) -> Int64 {
        let size = project.canvasSize(shortSide: resolution.shortSide(for: project))
        let rate = bitrate(size: size, resolution: resolution, fps: fps) + 192_000
        return Int64(Double(rate) / 8 * project.timeMap.duration * 1.1)
    }

    static func freeSpace(at folder: URL) -> Int64? {
        let values = try? folder.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey])
        if let important = values?.volumeAvailableCapacityForImportantUsage, important > 0 { return important }
        return values?.volumeAvailableCapacity.map(Int64.init)
    }
}

/// Moves samples from a reader output to a writer input until the source runs out, something
/// fails, or `stop()` is called. Resumes its caller exactly once.
private final class Pump: @unchecked Sendable {
    private let queue: DispatchQueue
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Never>?
    private var finished = false

    init(label: String) { queue = DispatchQueue(label: label) }

    func run(from output: AVAssetReaderOutput, to input: AVAssetWriterInput, reader: AVAssetReader, writer: AVAssetWriter,
             cancelled: @escaping () -> Bool, onSample: @escaping (CMTime) -> Void) async {
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            lock.lock()
            if finished { lock.unlock(); done.resume(); return }
            continuation = done
            lock.unlock()
            input.requestMediaDataWhenReady(on: queue) { [self] in
                while input.isReadyForMoreMediaData {
                    if isFinished { return }
                    // Each frame is a large buffer: release it right away instead of letting
                    // thousands pile up in an autorelease pool (that memory spilled into swap).
                    let appended: Bool = autoreleasepool {
                        guard !cancelled(), reader.status == .reading, writer.status == .writing,
                              let sample = output.copyNextSampleBuffer() else { return false }
                        onSample(CMSampleBufferGetPresentationTimeStamp(sample))
                        return input.append(sample)
                    }
                    if !appended {
                        finish(markInput: input)
                        return
                    }
                }
            }
        }
    }

    private var isFinished: Bool { lock.lock(); defer { lock.unlock() }; return finished }

    /// Stops from outside (the watchdog): resumes the waiting caller if it hasn't been yet.
    func stop() { finish(markInput: nil) }

    private func finish(markInput input: AVAssetWriterInput?) {
        lock.lock()
        guard !finished else { lock.unlock(); return }
        finished = true
        let done = continuation
        continuation = nil
        lock.unlock()
        input?.markAsFinished()
        done?.resume()
    }
}

enum ExportError: LocalizedError {
    case failed
    case diskFull(free: Int64)
    case other(String)

    var errorDescription: String? {
        switch self {
        case .failed:
            return "The export couldn't be completed. Try again, or choose a lower resolution."
        case let .diskFull(free):
            return "That disk is almost full (\(ByteCountFormatter.string(fromByteCount: free, countStyle: .file)) free). Free up some space or save to another drive."
        case let .other(message):
            return message
        }
    }

    /// Turns low-level AVFoundation / file errors into something a person can act on.
    static func describe(_ error: Error) -> Error {
        if error is CancellationError || error is ExportError { return error }
        let ns = error as NSError
        let underlying = ns.userInfo[NSUnderlyingErrorKey] as? NSError
        let outOfSpace = (ns.domain == AVFoundationErrorDomain && ns.code == AVError.diskFull.rawValue)
            || (ns.domain == NSCocoaErrorDomain && ns.code == NSFileWriteOutOfSpaceError)
            || (underlying?.domain == NSPOSIXErrorDomain && underlying?.code == Int(ENOSPC))
        if outOfSpace {
            return ExportError.other("The disk ran out of space while exporting. Free up some space or save to another drive, then try again.")
        }
        let detail = ns.localizedFailureReason ?? underlying?.localizedDescription
        return ExportError.other("The export couldn't be completed: \(ns.localizedDescription)\(detail.map { " (\($0))" } ?? "")")
    }
}
