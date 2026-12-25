@preconcurrency import AVFoundation
import CoreMedia
import Foundation
import VideoToolbox

/// Why a video could not be made smaller, in words for the person.
enum ShrinkError: LocalizedError, Equatable {
    case cantOpen
    case noPicture
    case locked
    case diskFull
    case failed(String)

    var errorDescription: String? {
        switch self {
        case .cantOpen: return "This kind of video can't be opened here. MP4 and MOV work."
        case .noPicture: return "There is no picture in this file, only sound."
        case .locked: return "This video is copy-protected, so it can't be changed."
        case .diskFull: return "Your Mac is out of space. Free some up and try again."
        case .failed(let why): return "It stopped part-way: \(why)"
        }
    }
}

/// Makes a video smaller on this Mac with Apple's own video chip. Nothing is uploaded, no helper app
/// runs, and nothing stays in memory afterwards. The original file is only ever read.
enum ShrinkEngine {
    /// Everything the plan needs to know about a file.
    static func inspect(_ url: URL) async throws -> ShrinkSource {
        let asset = AVURLAsset(url: url)
        let tracks: [AVAssetTrack]
        let duration: CMTime
        let playable: Bool
        let protected: Bool
        do {
            (tracks, duration, playable, protected) = try await asset.load(.tracks, .duration, .isReadable, .hasProtectedContent)
        } catch { throw ShrinkError.cantOpen }
        if protected { throw ShrinkError.locked }
        guard let video = tracks.first(where: { $0.mediaType == .video }) else {
            throw tracks.contains { $0.mediaType == .audio } ? ShrinkError.noPicture : ShrinkError.cantOpen
        }
        guard playable else { throw ShrinkError.cantOpen }
        let (size, transform, fps, rate) = try await video.load(.naturalSize, .preferredTransform, .nominalFrameRate, .estimatedDataRate)
        let upright = CGRect(origin: .zero, size: size).applying(transform)
        let bytes = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value ?? 0
        guard upright.width > 0, upright.height > 0, duration.seconds.isFinite, duration.seconds > 0 else { throw ShrinkError.cantOpen }
        return ShrinkSource(width: upright.width, height: upright.height, fps: Double(fps), seconds: duration.seconds,
                            videoBitrate: Double(rate), hasAudio: await !soundTracks(tracks).isEmpty, bytes: bytes)
    }

    /// Writes the smaller copy to `output` (which must not exist). Cancelling the task stops it and
    /// removes the half-made file. `progress` runs from 0 to 1.
    static func shrink(_ url: URL, to output: URL, plan: ShrinkPlan, flip: Bool,
                       progress: @escaping @Sendable (Double) -> Void) async throws {
        let asset = AVURLAsset(url: url)
        let (tracks, duration) = try await asset.load(.tracks, .duration)
        guard let video = tracks.first(where: { $0.mediaType == .video }) else { throw ShrinkError.noPicture }
        let (natural, preferred) = try await video.load(.naturalSize, .preferredTransform)
        let size = CGSize(width: plan.width, height: plan.height)

        // Picture: upright, scaled, mirrored if asked. iPhone HDR is turned into normal colours here;
        // skipping that step is what makes shrunk iPhone videos look grey and washed out.
        let layer = AVMutableVideoCompositionLayerInstruction(assetTrack: video)
        layer.setTransform(ShrinkGeometry.transform(natural: natural, preferred: preferred, output: size, flip: flip), at: .zero)
        let instruction = AVMutableVideoCompositionInstruction()
        instruction.timeRange = CMTimeRange(start: .zero, duration: duration)
        instruction.layerInstructions = [layer]
        let composition = AVMutableVideoComposition()
        composition.instructions = [instruction]
        composition.renderSize = size
        composition.frameDuration = CMTime(value: 1000, timescale: CMTimeScale((plan.fps * 1000).rounded()))
        composition.colorPrimaries = AVVideoColorPrimaries_ITU_R_709_2
        composition.colorTransferFunction = AVVideoTransferFunction_ITU_R_709_2
        composition.colorYCbCrMatrix = AVVideoYCbCrMatrix_ITU_R_709_2

        let reader = try AVAssetReader(asset: asset)
        let pictures = AVAssetReaderVideoCompositionOutput(videoTracks: [video], videoSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        ])
        pictures.videoComposition = composition
        pictures.alwaysCopiesSampleData = false
        guard reader.canAdd(pictures) else { throw ShrinkError.cantOpen }
        reader.add(pictures)

        let writer = try AVAssetWriter(outputURL: output, fileType: .mp4)
        writer.shouldOptimizeForNetworkUse = true // starts playing before it has fully downloaded
        var squeeze: [String: Any] = [
            AVVideoAverageBitRateKey: plan.videoBitrate,
            AVVideoMaxKeyFrameIntervalDurationKey: 5,
            AVVideoExpectedSourceFrameRateKey: Int(plan.fps.rounded()),
            AVVideoProfileLevelKey: plan.hevc ? kVTProfileLevel_HEVC_Main_AutoLevel as String : AVVideoProfileLevelH264HighAutoLevel,
            // WhatsApp on Android can refuse H.264 with out-of-order pictures, so only HEVC uses them.
            AVVideoAllowFrameReorderingKey: plan.hevc
        ]
        if !plan.hevc { squeeze[AVVideoH264EntropyModeKey] = AVVideoH264EntropyModeCABAC }
        let pictureInput = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: plan.hevc ? AVVideoCodecType.hevc : AVVideoCodecType.h264,
            AVVideoWidthKey: plan.width,
            AVVideoHeightKey: plan.height,
            AVVideoColorPropertiesKey: [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2
            ],
            AVVideoCompressionPropertiesKey: squeeze
        ])
        pictureInput.expectsMediaDataInRealTime = false
        guard writer.canAdd(pictureInput) else { throw ShrinkError.failed("this Mac can't make a \(plan.width)×\(plan.height) video.") }
        writer.add(pictureInput)

        var pairs: [(AVAssetWriterInput, AVAssetReaderOutput)] = [(pictureInput, pictures)]
        let sound = await soundTracks(tracks)
        if !sound.isEmpty {
            let channels = await channelCount(sound)
            let out = AVAssetReaderAudioMixOutput(audioTracks: sound, audioSettings: [
                AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 44_100, AVNumberOfChannelsKey: channels,
                AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false,
                AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsNonInterleaved: false
            ])
            out.alwaysCopiesSampleData = false
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 44_100, AVNumberOfChannelsKey: channels,
                AVEncoderBitRateKey: channels == 1 ? min(plan.audioBitrate, 64_000) : plan.audioBitrate
            ])
            input.expectsMediaDataInRealTime = false
            guard reader.canAdd(out), writer.canAdd(input) else { throw ShrinkError.failed("its sound can't be read.") }
            reader.add(out)
            writer.add(input)
            pairs.append((input, out))
        }

        guard writer.startWriting() else { throw explain(writer.error) }
        guard reader.startReading() else { writer.cancelWriting(); throw explain(reader.error) }
        writer.startSession(atSourceTime: .zero)

        // Stopping only raises a flag. `cancelReading()` while another thread is inside
        // `copyNextSampleBuffer()` crashes in Apple's code (seen 16 Dec 2026), so the reader is
        // closed further down, once both pumps have let go of it.
        let stop = StopFlag()
        let total = max(duration.seconds, 0.001)
        await withTaskCancellationHandler {
            await withTaskGroup(of: Void.self) { group in
                for (i, pair) in pairs.enumerated() {
                    let pump = Pump(input: pair.0, output: pair.1, stop: stop, queue: DispatchQueue(label: "frequency.shrink.\(i)", qos: .userInitiated))
                    group.addTask {
                        await pump.run { time in
                            if i == 0 { progress(min(1, max(0, time / total))) }
                        }
                    }
                }
            }
        } onCancel: { stop.raise() }

        if Task.isCancelled {
            reader.cancelReading()
            writer.cancelWriting()
            try? FileManager.default.removeItem(at: output)
            throw CancellationError()
        }
        guard reader.status == .completed, writer.status == .writing else {
            let error = reader.status == .failed ? reader.error : writer.error
            reader.cancelReading()
            writer.cancelWriting()
            try? FileManager.default.removeItem(at: output)
            throw explain(error)
        }
        await writer.finishWriting()
        guard writer.status == .completed else {
            try? FileManager.default.removeItem(at: output)
            throw explain(writer.error)
        }
        // Fail-closed container scrub: remove any metadata boxes AVFoundation wrote on its own
        // (udta, meta, uuid, free-form © atoms) and macOS extended attributes before the file
        // can be moved into Downloads or replace a message.
        do {
            guard let written = try? Data(contentsOf: output) else { throw CleanForensics.Failure.damaged("couldn't read the new video") }
            let clean = try CleanForensics.sanitize(written, kind: .mp4)
            try clean.write(to: output, options: .atomic)
            guard let saved = try? Data(contentsOf: output) else { throw CleanForensics.Failure.damaged("couldn't read the new video") }
            try CleanForensics.verify(saved, kind: .mp4)
            CleanForensics.stripExtendedAttributes(output)
        } catch {
            try? FileManager.default.removeItem(at: output)
            throw ShrinkError.failed("the clean copy could not be verified: \(error.localizedDescription)")
        }
        progress(1)
    }

    /// The sound you actually hear. An iPhone also stores a second "spatial" copy that is switched
    /// off, and that other devices can't play; a screen recording can have two that both count.
    private static func soundTracks(_ tracks: [AVAssetTrack]) async -> [AVAssetTrack] {
        var out: [AVAssetTrack] = []
        for t in tracks where t.mediaType == .audio {
            guard let (on, decodable) = try? await t.load(.isEnabled, .isDecodable), on, decodable else { continue }
            out.append(t)
        }
        return out
    }

    private static func channelCount(_ tracks: [AVAssetTrack]) async -> Int {
        var most = 1
        for t in tracks {
            for d in (try? await t.load(.formatDescriptions)) ?? [] {
                most = max(most, Int(CMAudioFormatDescriptionGetStreamBasicDescription(d)?.pointee.mChannelsPerFrame ?? 1))
            }
        }
        return min(2, most)
    }

    private static func explain(_ error: Error?) -> ShrinkError {
        guard let e = error as NSError? else { return .failed("no reason was given.") }
        let under = e.userInfo[NSUnderlyingErrorKey] as? NSError
        if e.code == AVError.diskFull.rawValue || under?.code == Int(ENOSPC) { return .diskFull }
        if e.code == AVError.contentIsProtected.rawValue { return .locked }
        if e.code == AVError.fileFormatNotRecognized.rawValue || e.code == AVError.decoderNotFound.rawValue { return .cantOpen }
        return .failed("\(e.localizedDescription) (\(e.code))")
    }

    private final class StopFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var raised = false
        func raise() { lock.withLock { raised = true } }
        var isRaised: Bool { lock.withLock { raised } }
    }

    /// Moves one track from the reader to the writer, only as fast as the writer takes it, so a
    /// two-hour film needs no more memory than a ten-second clip.
    private final class Pump: @unchecked Sendable {
        let input: AVAssetWriterInput
        let output: AVAssetReaderOutput
        let stop: StopFlag
        let queue: DispatchQueue
        private var finished = false

        init(input: AVAssetWriterInput, output: AVAssetReaderOutput, stop: StopFlag, queue: DispatchQueue) {
            self.input = input; self.output = output; self.stop = stop; self.queue = queue
        }

        func run(_ tick: @escaping @Sendable (Double) -> Void) async {
            await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                input.requestMediaDataWhenReady(on: queue) { [self] in
                    guard !finished else { return }
                    while input.isReadyForMoreMediaData {
                        let more: Bool = autoreleasepool {
                            guard !stop.isRaised, let sample = output.copyNextSampleBuffer() else { return false }
                            tick(CMSampleBufferGetPresentationTimeStamp(sample).seconds)
                            return input.append(sample)
                        }
                        if !more {
                            finished = true
                            input.markAsFinished()
                            done.resume()
                            return
                        }
                    }
                }
            }
        }
    }
}
