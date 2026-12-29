import AVFoundation
import CoreMedia
import CoreVideo
import Foundation

/// Synthesizes a valid H.264 MP4 in memory for video playback and UI fixture tests without checking a binary fixture
/// into Git. Inserts an ISO BMFF `free` padding atom between `mdat` and the trailing `moov` atom so `moov` lies past
/// `ChatVideoAsset.chunkSize` (1 MiB) and decoding must issue multi-chunk range reads.
enum SyntheticChatVideo {
    /// Minimum byte offset for the trailing `moov` atom (> 1 MiB) so decoding must read past the first chunk.
    static let minimumMoovOffset = 1_150_000

    private static let lock = NSLock()
    private nonisolated(unsafe) static var cached: Data?
    private nonisolated(unsafe) static var cachedAudioVideo: Data?

    static func makeData() throws -> Data {
        lock.lock()
        if let cached {
            lock.unlock()
            return cached
        }
        lock.unlock()

        let data = try synthesize(includeAudio: false)

        lock.lock()
        if let existing = cached {
            lock.unlock()
            return existing
        }
        cached = data
        lock.unlock()
        return data
    }

    /// Synthesizes an H.264 + AAC MP4 so tests can rewrite the video track to `vp09` while keeping a playable audio
    /// track (reproducing `AVPlayerItem.status == .readyToPlay` with an undecodable video track).
    static func makeAudioVideoData() throws -> Data {
        lock.lock()
        if let cachedAudioVideo {
            lock.unlock()
            return cachedAudioVideo
        }
        lock.unlock()

        let data = try synthesize(includeAudio: true)

        lock.lock()
        if let existing = cachedAudioVideo {
            lock.unlock()
            return existing
        }
        cachedAudioVideo = data
        lock.unlock()
        return data
    }

    private static func synthesize(includeAudio: Bool) throws -> Data {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("comma-synthetic-chat-video-\(UUID().uuidString).mp4")
        defer { try? FileManager.default.removeItem(at: url) }

        let width = 320
        let height = 180
        let fps: Int32 = 30
        let frameCount = 30

        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        // Keep `mdat` before `moov` so inserting a `free` box before `moov` leaves all `stco`/`co64` offsets intact.
        writer.shouldOptimizeForNetworkUse = false
        let settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
        ]
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        input.expectsMediaDataInRealTime = false

        let pixelAttributes: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA),
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
        ]
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: pixelAttributes
        )
        precondition(writer.canAdd(input))
        writer.add(input)

        var audioInput: AVAssetWriterInput?
        if includeAudio {
            let audioSettings: [String: Any] = [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: 44_100,
                AVNumberOfChannelsKey: 1,
                AVEncoderBitRateKey: 64_000,
            ]
            let audio = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
            audio.expectsMediaDataInRealTime = false
            precondition(writer.canAdd(audio))
            writer.add(audio)
            audioInput = audio
        }

        guard writer.startWriting() else {
            throw writer.error ?? CocoaError(.fileWriteUnknown)
        }
        writer.startSession(atSourceTime: .zero)

        if let audioInput {
            let sampleBuffer = try makeSilentAudioSampleBuffer(sampleRate: 44_100, sampleCount: 44_100)
            while !audioInput.isReadyForMoreMediaData {
                if writer.status == .failed || writer.status == .cancelled {
                    throw writer.error ?? CocoaError(.fileWriteUnknown)
                }
                Thread.sleep(forTimeInterval: 0.002)
            }
            guard audioInput.append(sampleBuffer) else {
                throw writer.error ?? CocoaError(.fileWriteUnknown)
            }
            audioInput.markAsFinished()
        }

        let pool = adaptor.pixelBufferPool
        for frame in 0..<frameCount {
            while !input.isReadyForMoreMediaData {
                if writer.status == .failed || writer.status == .cancelled {
                    throw writer.error ?? CocoaError(.fileWriteUnknown)
                }
                Thread.sleep(forTimeInterval: 0.002)
            }
            var buffer: CVPixelBuffer?
            let status: CVReturn
            if let pool {
                status = CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &buffer)
            } else {
                status = CVPixelBufferCreate(
                    kCFAllocatorDefault,
                    width,
                    height,
                    kCVPixelFormatType_32BGRA,
                    nil,
                    &buffer
                )
            }
            guard status == kCVReturnSuccess, let pixelBuffer = buffer else {
                throw CocoaError(.fileWriteUnknown)
            }
            fill(pixelBuffer: pixelBuffer, frame: frame, total: frameCount)
            let time = CMTime(value: CMTimeValue(frame), timescale: fps)
            guard adaptor.append(pixelBuffer, withPresentationTime: time) else {
                throw writer.error ?? CocoaError(.fileWriteUnknown)
            }
        }

        input.markAsFinished()
        let semaphore = DispatchSemaphore(value: 0)
        writer.finishWriting { semaphore.signal() }
        semaphore.wait()
        if let error = writer.error {
            throw error
        }

        let raw = try Data(contentsOf: url)
        return try insertFreeAtomBeforeMoov(raw, minimumMoovOffset: minimumMoovOffset)
    }

    private static func makeSilentAudioSampleBuffer(sampleRate: Double, sampleCount: Int) throws -> CMSampleBuffer {
        var asbd = AudioStreamBasicDescription(
            mSampleRate: sampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked,
            mBytesPerPacket: 2,
            mFramesPerPacket: 1,
            mBytesPerFrame: 2,
            mChannelsPerFrame: 1,
            mBitsPerChannel: 16,
            mReserved: 0
        )
        var formatDesc: CMAudioFormatDescription?
        guard CMAudioFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            asbd: &asbd,
            layoutSize: 0,
            layout: nil,
            magicCookieSize: 0,
            magicCookie: nil,
            extensions: nil,
            formatDescriptionOut: &formatDesc
        ) == noErr, let formatDesc else {
            throw CocoaError(.fileWriteUnknown)
        }
        let byteCount = sampleCount * 2
        var blockBuffer: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: byteCount,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: byteCount,
            flags: 0,
            blockBufferOut: &blockBuffer
        ) == noErr, let blockBuffer else {
            throw CocoaError(.fileWriteUnknown)
        }
        _ = CMBlockBufferFillDataBytes(with: 0, blockBuffer: blockBuffer, offsetIntoDestination: 0, dataLength: byteCount)
        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: CMTimeScale(sampleRate)),
            presentationTimeStamp: .zero,
            decodeTimeStamp: .invalid
        )
        var sampleBuffer: CMSampleBuffer?
        guard CMSampleBufferCreate(
            allocator: kCFAllocatorDefault,
            dataBuffer: blockBuffer,
            dataReady: true,
            makeDataReadyCallback: nil,
            refcon: nil,
            formatDescription: formatDesc,
            sampleCount: sampleCount,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 0,
            sampleSizeArray: nil,
            sampleBufferOut: &sampleBuffer
        ) == noErr, let sampleBuffer else {
            throw CocoaError(.fileWriteUnknown)
        }
        return sampleBuffer
    }

    private static func insertFreeAtomBeforeMoov(_ data: Data, minimumMoovOffset: Int) throws -> Data {
        var cursor = 0
        var sawMdat = false
        var moovOffset: Int?
        while cursor + 8 <= data.count {
            let size32 = data.withUnsafeBytes { raw -> UInt32 in
                UInt32(bigEndian: raw.loadUnaligned(fromByteOffset: cursor, as: UInt32.self))
            }
            let type = data.subdata(in: (cursor + 4)..<(cursor + 8))
            let boxSize: Int
            if size32 == 1 {
                guard cursor + 16 <= data.count else { break }
                let size64 = data.withUnsafeBytes { raw -> UInt64 in
                    UInt64(bigEndian: raw.loadUnaligned(fromByteOffset: cursor + 8, as: UInt64.self))
                }
                boxSize = Int(size64)
            } else if size32 == 0 {
                boxSize = data.count - cursor
            } else {
                boxSize = Int(size32)
            }
            guard boxSize >= 8, cursor + boxSize <= data.count else { break }
            if type == Data("mdat".utf8) {
                sawMdat = true
            } else if type == Data("moov".utf8) {
                moovOffset = cursor
                break
            }
            cursor += boxSize
        }
        guard sawMdat, let moovOffset else {
            throw CocoaError(.fileReadCorruptFile)
        }
        guard moovOffset < minimumMoovOffset else { return data }
        let padSize = max(8, minimumMoovOffset - moovOffset)
        var freeAtom = Data(capacity: padSize)
        var sizeBE = UInt32(padSize).bigEndian
        freeAtom.append(Data(bytes: &sizeBE, count: 4))
        freeAtom.append(contentsOf: [0x66, 0x72, 0x65, 0x65]) // "free"
        if padSize > 8 {
            freeAtom.append(Data(count: padSize - 8))
        }
        var padded = Data(capacity: data.count + padSize)
        padded.append(data.prefix(moovOffset))
        padded.append(freeAtom)
        padded.append(data.suffix(from: moovOffset))
        return padded
    }

    private static func fill(pixelBuffer: CVPixelBuffer, frame: Int, total: Int) {
        CVPixelBufferLockBaseAddress(pixelBuffer, [])
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }
        guard let base = CVPixelBufferGetBaseAddress(pixelBuffer) else { return }
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        let r = UInt8((40 + frame * 6) & 0xFF)
        let g = UInt8((120 + (total - frame) * 4) & 0xFF)
        let b = UInt8((200 - frame * 4) & 0xFF)
        let ptr = base.assumingMemoryBound(to: UInt8.self)
        for y in 0..<height {
            let row = ptr + y * bytesPerRow
            for x in 0..<width {
                let offset = x * 4
                row[offset] = b
                row[offset + 1] = g
                row[offset + 2] = r
                row[offset + 3] = 255
            }
        }
    }
}
