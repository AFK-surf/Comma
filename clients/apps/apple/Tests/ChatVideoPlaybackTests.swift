import AVFoundation
import Darwin
import os
import UIKit
import XCTest
@testable import Comma

/// Minimal local HTTP/1.1 byte-range server for testing direct signed-URL `AVURLAsset` streaming (including
/// extensionless GCS-style URLs returning `application/octet-stream` + `Content-Disposition: attachment`).
private final class LoopbackRangeServer: @unchecked Sendable {
    private let listenFD: Int32
    private let queue = DispatchQueue(label: "comma.test.loopback-range", attributes: .concurrent)
    private let lock = NSLock()
    private let body: Data
    private let statusOverride: Int?
    private var stopped = false
    private(set) var requestCount = 0
    private(set) var bytesSent = 0
    let port: UInt16

    init(body: Data, statusOverride: Int? = nil) throws {
        self.body = body
        self.statusOverride = statusOverride
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(.EIO) }
        var yes: Int32 = 1
        Darwin.setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        addr.sin_port = 0
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0, Darwin.listen(fd, 16) == 0 else {
            Darwin.close(fd)
            throw POSIXError(.EADDRINUSE)
        }
        var actual = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &actual) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.getsockname(fd, $0, &len)
            }
        }
        self.listenFD = fd
        self.port = UInt16(bigEndian: actual.sin_port)
        queue.async { [weak self] in self?.acceptLoop() }
    }

    var signedURL: String { "http://127.0.0.1:\(port)/blobs/signed-no-ext?X-Goog-Signature=test" }

    func stop() {
        lock.withLock { stopped = true }
        Darwin.shutdown(listenFD, SHUT_RDWR)
        Darwin.close(listenFD)
    }

    deinit { stop() }

    private func acceptLoop() {
        while true {
            var clientAddr = sockaddr_in()
            var len = socklen_t(MemoryLayout<sockaddr_in>.size)
            let clientFD = withUnsafeMutablePointer(to: &clientAddr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.accept(listenFD, $0, &len)
                }
            }
            if clientFD < 0 {
                if lock.withLock({ stopped }) { return }
                continue
            }
            queue.async { [weak self] in self?.handle(clientFD) }
        }
    }

    private func handle(_ fd: Int32) {
        defer { Darwin.close(fd) }
        var noSigPipe: Int32 = 1
        Darwin.setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        var buffer = [UInt8](repeating: 0, count: 4096)
        let n = Darwin.read(fd, &buffer, buffer.count)
        guard n > 0 else { return }
        let req = String(decoding: buffer[0..<n], as: UTF8.self)
        let isHead = req.hasPrefix("HEAD ")
        var rangeHeader: String?
        for line in req.split(separator: "\r\n") {
            if line.lowercased().hasPrefix("range:") {
                rangeHeader = line.dropFirst("range:".count).trimmingCharacters(in: .whitespaces)
                break
            }
        }
        if let statusOverride {
            lock.withLock { requestCount += 1 }
            let hdr = "HTTP/1.1 \(statusOverride) Error\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
            sendAll(fd, Data(hdr.utf8))
            return
        }
        let total = body.count
        var start = 0
        var end = max(0, total - 1)
        var statusLine = "HTTP/1.1 200 OK"
        var extra = ""
        if let rangeHeader, rangeHeader.hasPrefix("bytes=") {
            let parts = rangeHeader.dropFirst("bytes=".count).split(separator: "-", omittingEmptySubsequences: false)
            if let s = parts.first.flatMap({ Int($0) }) {
                start = max(0, min(s, total))
                if parts.count > 1, let e = Int(parts[1]) {
                    end = min(e, total - 1)
                }
                statusLine = "HTTP/1.1 206 Partial Content"
                extra = "Content-Range: bytes \(start)-\(end)/\(total)\r\n"
            }
        }
        let payload = start <= end && start < total ? body.subdata(in: start..<(end + 1)) : Data()
        lock.withLock {
            requestCount += 1
            bytesSent += isHead ? 0 : payload.count
        }
        let header = "\(statusLine)\r\nContent-Type: application/octet-stream\r\nContent-Disposition: attachment; filename=\"clip.mp4\"\r\nAccept-Ranges: bytes\r\n\(extra)Content-Length: \(payload.count)\r\nConnection: close\r\n\r\n"
        sendAll(fd, Data(header.utf8))
        if !isHead { sendAll(fd, payload) }
    }

    private func sendAll(_ fd: Int32, _ data: Data) {
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var sent = 0
            while sent < data.count {
                let wrote = Darwin.write(fd, base.advanced(by: sent), data.count - sent)
                if wrote <= 0 { break }
                sent += wrote
            }
        }
    }
}

/// The native decoder and player use actual video bytes through direct signed URLs and Core range fallback.
@MainActor final class ChatVideoPlaybackTests: XCTestCase {
    private func item(id: String = "video-message") throws -> ChatMediaItem {
        try XCTUnwrap(ChatMediaItem(messageID: id, position: 1,
                                   attachment: ChatAttachment(blockType: "file", index: 1, fileName: "clip.mp4", title: nil,
                                                              mimeType: "video/mp4", size: nil, workspacePath: nil,
                                                              width: nil, height: nil, blob: nil, agentID: nil),
                                   group: "g", conversation: "c"))
    }

    /// Rewrites `avc1` to `vp09` inside a valid synthetic MP4 to reproduce the VP9-in-MP4 container that AVFoundation
    /// cannot decode on Apple platforms (`AVError -11869` / `OSStatus -12430`).
    private func makeVP9InMP4Data(includeAudio: Bool = false) throws -> Data {
        var bytes = includeAudio ? try SyntheticChatVideo.makeAudioVideoData() : try SyntheticChatVideo.makeData()
        let avc1 = Data("avc1".utf8)
        let vp09 = Data("vp09".utf8)
        guard let range = bytes.range(of: avc1) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        bytes.replaceSubrange(range, with: vp09)
        return bytes
    }

    func testVideoCoverAndPlaybackReadBoundedRangesFromTheMessage() async throws {
        let harness = try StoreHarness()
        await harness.start()
        let bytes = try SyntheticChatVideo.makeData()
        let maximum = ChatVideoAsset.chunkSize
        XCTAssertGreaterThan(bytes.count, maximum, "Synthetic video must exceed 1 MiB to exercise multi-chunk reads")
        harness.core.on("files.readRange") { params in
            let offset = (params["offset"] as? NSNumber)?.intValue ?? 0
            let length = (params["length"] as? NSNumber)?.intValue ?? 0
            XCTAssertGreaterThan(length, 0)
            XCTAssertLessThanOrEqual(length, maximum)
            let source = params["source"] as? [String: Any]
            XCTAssertEqual(source?["source"] as? String, "attachment")
            XCTAssertEqual(source?["message"] as? String, "video-message")
            XCTAssertEqual(source?["index"] as? Int, 1)
            let start = min(bytes.count, offset), end = min(bytes.count, offset + length)
            return ["bytes": CoreBytes.json(bytes.subdata(in: start..<end)), "type": "video/mp4", "size": bytes.count]
        }
        let gallery = ChatMediaGallery()
        let media = try item()
        XCTAssertTrue(media.isVideo)
        let cover = try await gallery.image(media, full: false, store: harness.store)
        XCTAssertGreaterThan(try XCTUnwrap(cover.cgImage?.width), 0)
        XCTAssertLessThanOrEqual(try XCTUnwrap(cover.cgImage?.width), 640)

        let resource = try gallery.video(media, store: harness.store)
        let player = AVPlayer(playerItem: AVPlayerItem(asset: resource.asset))
        player.isMuted = true
        let played = expectation(description: "The native player advances past its cover frame")
        let observer = player.addBoundaryTimeObserver(forTimes: [NSValue(time: CMTime(seconds: 0.25, preferredTimescale: 600))],
                                                     queue: .main) { played.fulfill() }
        defer { player.pause(); player.removeTimeObserver(observer); player.replaceCurrentItem(with: nil); resource.close() }
        player.play()
        await fulfillment(of: [played], timeout: 10)
        XCTAssertGreaterThan(player.currentTime().seconds, 0.2)
        let rangeCalls = harness.core.calls("files.readRange")
        XCTAssertGreaterThanOrEqual(rangeCalls.count, 2, "Video playback must issue multiple bounded range reads")
        let readPastFirstChunk = rangeCalls.contains { params in
            let offset = (params["offset"] as? NSNumber)?.intValue ?? 0
            let length = (params["length"] as? NSNumber)?.intValue ?? 0
            return offset >= maximum && offset < bytes.count && length > 0
        }
        XCTAssertTrue(readPastFirstChunk, "Video decoding must read ranges past the first 1 MiB chunk")
        XCTAssertTrue(harness.core.calls("files.read").isEmpty, "Video never uses the whole-file image read")

        player.pause()
        resource.close()
        do { _ = try await resource.cover(maxPixel: 640); XCTFail("Closed playback cannot read again") }
        catch is CancellationError {}
    }

    func testDirectSignedURLStreamsCoverAndPlaybackWithoutRangeBridgeCalls() async throws {
        let harness = try StoreHarness()
        await harness.start()
        let bytes = try SyntheticChatVideo.makeData()
        let server = try LoopbackRangeServer(body: bytes)
        defer { server.stop() }
        harness.core.on("files.link") { _ in ["url": server.signedURL] }

        let gallery = ChatMediaGallery()
        let media = try item(id: "direct-video")
        let cover = try await gallery.image(media, full: false, store: harness.store)
        XCTAssertGreaterThan(try XCTUnwrap(cover.cgImage?.width), 0)
        XCTAssertTrue(harness.core.calls("files.readRange").isEmpty, "Direct signed URL must bypass JS bridge range reads")
        XCTAssertGreaterThan(server.requestCount, 0)

        let resource = try await gallery.prepareVideo(media, store: harness.store)
        XCTAssertTrue(resource.isDirectURL)
        let player = AVPlayer(playerItem: AVPlayerItem(asset: resource.asset))
        player.isMuted = true
        let played = expectation(description: "Direct signed URL playback advances past cover frame")
        let observer = player.addBoundaryTimeObserver(forTimes: [NSValue(time: CMTime(seconds: 0.25, preferredTimescale: 600))],
                                                     queue: .main) { played.fulfill() }
        defer { player.pause(); player.removeTimeObserver(observer); player.replaceCurrentItem(with: nil); resource.close() }
        player.play()
        await fulfillment(of: [played], timeout: 10)
        XCTAssertGreaterThan(player.currentTime().seconds, 0.2)
        XCTAssertTrue(harness.core.calls("files.readRange").isEmpty, "Direct signed URL playback must never invoke files.readRange")
    }

    func testDirectSignedURLFailureFallsBackToCoreRangeReads() async throws {
        let harness = try StoreHarness()
        await harness.start()
        let bytes = try SyntheticChatVideo.makeData()
        let brokenServer = try LoopbackRangeServer(body: Data(), statusOverride: 403)
        defer { brokenServer.stop() }
        harness.core.on("files.link") { _ in ["url": brokenServer.signedURL] }
        harness.core.on("files.readRange") { params in
            let offset = (params["offset"] as? NSNumber)?.intValue ?? 0
            let length = (params["length"] as? NSNumber)?.intValue ?? 0
            let start = min(bytes.count, offset), end = min(bytes.count, offset + length)
            return ["bytes": CoreBytes.json(bytes.subdata(in: start..<end)), "type": "video/mp4", "size": bytes.count]
        }

        let gallery = ChatMediaGallery()
        let media = try item(id: "fallback-video")
        let cover = try await gallery.image(media, full: false, store: harness.store)
        XCTAssertGreaterThan(try XCTUnwrap(cover.cgImage?.width), 0)
        XCTAssertFalse(harness.core.calls("files.readRange").isEmpty, "Expired/refused signed URL must fall back to Core range reads")
    }

    func testUnsupportedVP9VideoIsDetectedAndNegativeCached() async throws {
        let harness = try StoreHarness()
        await harness.start()
        let vp9Bytes = try makeVP9InMP4Data()
        let server = try LoopbackRangeServer(body: vp9Bytes)
        defer { server.stop() }
        harness.core.on("files.link") { _ in ["url": server.signedURL] }

        let gallery = ChatMediaGallery()
        let media = try item(id: "vp9-video")
        do {
            _ = try await gallery.image(media, full: false, store: harness.store)
            XCTFail("VP9-in-MP4 must fail on AVFoundation")
        } catch let error as CoreError {
            XCTAssertEqual(error.code, "unsupported_video_format")
        }
        XCTAssertTrue(gallery.isUnsupportedVideo(media))
        let linksAfterFirst = harness.core.calls("files.link").count
        let requestsAfterFirst = server.requestCount

        // Second load hits negative cache immediately: zero network requests, zero range reads.
        do {
            _ = try await gallery.image(media, full: false, store: harness.store)
            XCTFail("Negative-cached unsupported video must fail immediately")
        } catch let error as CoreError {
            XCTAssertEqual(error.code, "unsupported_video_format")
        }
        XCTAssertEqual(harness.core.calls("files.link").count, linksAfterFirst)
        XCTAssertEqual(server.requestCount, requestsAfterFirst)
        XCTAssertTrue(harness.core.calls("files.readRange").isEmpty, "Permanent format error must not re-fetch via API proxy")

        gallery.clearUnsupportedVideo(media)
        XCTAssertFalse(gallery.isUnsupportedVideo(media))
    }

    func testChatMediaPageDoesNotDuplicateCoverLoadForVideo() async throws {
        let harness = try StoreHarness()
        await harness.start()
        let gallery = ChatMediaGallery()
        let media = try item(id: "page-video")
        let page = ChatMediaPage(item: media, index: 0, initial: nil, gallery: gallery, store: harness.store)
        page.loadViewIfNeeded()
        page.beginAppearanceTransition(true, animated: false)
        // Before viewDidAppear, opening a video page must NOT start a separate cover extraction load.
        XCTAssertTrue(harness.core.calls("files.link").isEmpty)
        XCTAssertTrue(harness.core.calls("files.readRange").isEmpty)
        page.cancelLoad()
    }

    func testConversationPaneSuppressesTransientReconnectToastUntilStale() async throws {
        let harness = try StoreHarness()
        await harness.start()
        defer { harness.store.suspend() }
        let router = try XCTUnwrap(harness.store.router.pane)
        await until { router.state.loaded }
        XCTAssertNil(router.error)

        // Brief reconnect on an already-loaded conversation stays silent (syncWarning != "stale"),
        // including across paused and idle connection transitions.
        harness.core.publish("chatView", matching: ["conversation": "router"], [
            "revision": 2,
            "state": [
                "conversation": ["id": "cnv_router", "kind": "user_chat", "title": "Router"],
                "messages": [],
                "pending": [],
                "status": "ready",
                "connection": "reconnecting",
                "errorKind": "network",
            ],
        ])
        await until { router.state.revision == 2 && router.state.connection == .reconnecting }
        XCTAssertNil(router.error, "Brief reconnect on a loaded conversation must not pop a failure toast")

        for (rev, conn) in [(3, "paused"), (4, "idle")] {
            harness.core.publish("chatView", matching: ["conversation": "router"], [
                "revision": rev,
                "state": [
                    "conversation": ["id": "cnv_router", "kind": "user_chat", "title": "Router"],
                    "messages": [],
                    "pending": [],
                    "status": "ready",
                    "connection": conn,
                    "errorKind": "network",
                ],
            ])
            await until { router.state.revision == rev }
            XCTAssertNil(router.error, "Transient network error while \(conn) before stale must remain silent")
        }

        // Once retries cross STALE_WARNING_BACKOFF_MS (syncWarning == "stale"), surface the quiet status pill
        // (`isSyncStale == true`) without popping a red failure toast (aligned with Web/Desktop).
        harness.core.publish("chatView", matching: ["conversation": "router"], [
            "revision": 5,
            "state": [
                "conversation": ["id": "cnv_router", "kind": "user_chat", "title": "Router"],
                "messages": [],
                "pending": [],
                "status": "ready",
                "connection": "reconnecting",
                "errorKind": "network",
                "syncWarning": "stale",
            ],
        ])
        await until { router.state.revision == 5 && router.isSyncStale }
        XCTAssertTrue(router.isSyncStale)
        XCTAssertNil(router.error, "Loaded conversation turning stale must show quiet status pill instead of error toast")

        // Recovery clears syncWarning and hides the quiet status pill.
        harness.core.publish("chatView", matching: ["conversation": "router"], [
            "revision": 6,
            "state": [
                "conversation": ["id": "cnv_router", "kind": "user_chat", "title": "Router"],
                "messages": [],
                "pending": [],
                "status": "ready",
                "connection": "live",
            ],
        ])
        await until { router.state.revision == 6 && !router.isSyncStale }
        XCTAssertFalse(router.isSyncStale)
        XCTAssertNil(router.error)

        // `suspect-empty` syncWarning surfaces a warning toast with Retry (`errorOrigin == .syncWarning`) and clears on healthy sync.
        harness.core.publish("chatView", matching: ["conversation": "router"], [
            "revision": 7,
            "state": [
                "conversation": ["id": "cnv_router", "kind": "user_chat", "title": "Router"],
                "messages": [],
                "pending": [],
                "status": "ready",
                "connection": "live",
                "syncWarning": "suspect-empty",
            ],
        ])
        await until { router.state.revision == 7 && router.errorOrigin == .syncWarning }
        XCTAssertEqual(router.errorOrigin, .syncWarning)
        XCTAssertNotNil(router.error)

        harness.core.publish("chatView", matching: ["conversation": "router"], [
            "revision": 8,
            "state": [
                "conversation": ["id": "cnv_router", "kind": "user_chat", "title": "Router"],
                "messages": [],
                "pending": [],
                "status": "ready",
                "connection": "live",
            ],
        ])
        await until { router.state.revision == 8 && router.error == nil }
        XCTAssertNil(router.error)
        XCTAssertNil(router.errorOrigin)

        // Initial load failure (conversation == nil) must still surface the error immediately even when not stale.
        harness.core.publish("chatView", matching: ["conversation": "router"], [
            "revision": 9,
            "state": [
                "messages": [],
                "pending": [],
                "status": "failed",
                "connection": "reconnecting",
                "errorKind": "network",
            ],
        ])
        await until { router.state.revision == 9 && router.error != nil }
        XCTAssertEqual(router.errorOrigin, .server)
        XCTAssertFalse(router.isSyncStale)
        XCTAssertNotNil(router.error, "Initial load failure without a loaded conversation must report immediately")
    }

    func testResourceLoaderTransientCoreErrorIsNotNegativeCachedAsUnsupported() async throws {
        // Direct classification check: AVError wrapping a CoreError from ResourceLoader must NEVER classify as unsupported.
        let wrappedNetwork = NSError(
            domain: AVFoundationErrorDomain,
            code: AVError.fileFailedToParse.rawValue,
            userInfo: [NSUnderlyingErrorKey: CoreError(code: "network", message: "Service unavailable", status: 503) as NSError]
        )
        XCTAssertFalse(ChatVideoAsset.isUnsupportedFormat(wrappedNetwork, fromDirectURL: false))
        let wrappedIncomplete = NSError(
            domain: AVFoundationErrorDomain,
            code: AVError.fileFormatNotRecognized.rawValue,
            userInfo: [NSUnderlyingErrorKey: CoreError(code: "incomplete_video", message: "Truncated") as NSError]
        )
        XCTAssertFalse(ChatVideoAsset.isUnsupportedFormat(wrappedIncomplete, fromDirectURL: false))

        // End-to-end check: ResourceLoader returning transient 503 CoreError does not enter unsupportedVideos negative cache.
        let harness = try StoreHarness()
        await harness.start()
        let failReads = OSAllocatedUnfairLock(initialState: true)
        let bytes = try SyntheticChatVideo.makeData()
        harness.core.on("files.readRange") { params in
            if failReads.withLock({ $0 }) {
                throw CoreError(code: "network", message: "Temporary 503", status: 503)
            }
            let offset = (params["offset"] as? NSNumber)?.intValue ?? 0
            let length = (params["length"] as? NSNumber)?.intValue ?? 0
            let start = min(bytes.count, offset), end = min(bytes.count, offset + length)
            return ["bytes": CoreBytes.json(bytes.subdata(in: start..<end)), "type": "video/mp4", "size": bytes.count]
        }

        let gallery = ChatMediaGallery()
        let media = try item(id: "transient-503-video")
        do {
            _ = try await gallery.image(media, full: false, store: harness.store)
            XCTFail("Transient 503 must throw")
        } catch {
            XCTAssertFalse(gallery.isUnsupportedVideo(media), "Transient ResourceLoader CoreError must not poison negative cache")
        }

        failReads.withLock { $0 = false }
        let cover = try await gallery.image(media, full: false, store: harness.store)
        XCTAssertGreaterThan(try XCTUnwrap(cover.cgImage?.width), 0, "Subsequent retry after 503 recovery must succeed")
    }

    private func waitUntil(timeout: Duration = .seconds(10), _ condition: @MainActor () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while !condition() {
            if ContinuousClock.now >= deadline { return false }
            try? await Task.sleep(for: .milliseconds(25))
        }
        return true
    }

    private func waitUntilAsync(timeout: Duration = .seconds(10), _ condition: @MainActor () async -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while await !condition() {
            if ContinuousClock.now >= deadline { return false }
            try? await Task.sleep(for: .milliseconds(25))
        }
        return true
    }

    func testChatMediaPageDetectsVP9VideoWithPlayableAudioTrack() async throws {
        let harness = try StoreHarness()
        await harness.start()
        let vp9WithAudio = try makeVP9InMP4Data(includeAudio: true)
        let server = try LoopbackRangeServer(body: vp9WithAudio)
        defer { server.stop() }
        harness.core.on("files.link") { _ in ["url": server.signedURL] }

        let gallery = ChatMediaGallery()
        let media = try item(id: "vp9-aac-video")
        let page = ChatMediaPage(item: media, index: 0, initial: nil, gallery: gallery, store: harness.store)
        page.loadViewIfNeeded()
        page.view.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        defer { page.cancelLoad() }

        page.beginAppearanceTransition(true, animated: false)
        page.endAppearanceTransition()

        let detected = await waitUntil { gallery.isUnsupportedVideo(media) }
        XCTAssertTrue(detected, "VP9 video with playable AAC audio must fail fast as unsupported")
        XCTAssertTrue(harness.core.calls("files.readRange").isEmpty, "Permanent codec failure must not fall back to API range reads")
    }

    func testChatMediaPageFallsBackToCoreRangeOnDirectURL403() async throws {
        let harness = try StoreHarness()
        await harness.start()
        let bytes = try SyntheticChatVideo.makeData()
        let brokenServer = try LoopbackRangeServer(body: Data(), statusOverride: 403)
        defer { brokenServer.stop() }
        harness.core.on("files.link") { _ in ["url": brokenServer.signedURL] }
        harness.core.on("files.readRange") { params in
            let offset = (params["offset"] as? NSNumber)?.intValue ?? 0
            let length = (params["length"] as? NSNumber)?.intValue ?? 0
            let start = min(bytes.count, offset), end = min(bytes.count, offset + length)
            return ["bytes": CoreBytes.json(bytes.subdata(in: start..<end)), "type": "video/mp4", "size": bytes.count]
        }

        let gallery = ChatMediaGallery()
        let media = try item(id: "page-403-fallback")
        let page = ChatMediaPage(item: media, index: 0, initial: nil, gallery: gallery, store: harness.store)
        page.loadViewIfNeeded()
        page.view.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        defer { page.cancelLoad() }

        page.beginAppearanceTransition(true, animated: false)
        page.endAppearanceTransition()

        let fellBack = await waitUntil { !harness.core.calls("files.readRange").isEmpty }
        XCTAssertTrue(fellBack, "HTTP 403 on signed URL must trigger Core range fallback")
        XCTAssertFalse(gallery.isUnsupportedVideo(media), "HTTP 403 on signed URL must not enter negative cache")
    }

    func testRetiredAccountCannotLoadAVideoCover() async throws {
        let harness = try StoreHarness()
        await harness.start()
        let resource = try ChatMediaGallery().video(item(), store: harness.store)
        defer { resource.close() }
        harness.store.boundary += 1
        do { _ = try await resource.cover(maxPixel: 640); XCTFail("A retired view cannot read under another account") }
        catch is CancellationError {}
        XCTAssertTrue(harness.core.calls("files.readRange").isEmpty)
    }

    func testVideoCoverDiskCacheHitsAcrossFreshGalleryAndPrunesOnSignOut() async throws {
        let tempRoot = FileManager.default.temporaryDirectory.appendingPathComponent("video-covers-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }
        let cache = VideoCoverCache(root: tempRoot)
        let harness = try StoreHarness(videoCovers: cache)
        await harness.start()
        let bytes = try SyntheticChatVideo.makeData()
        let server = try LoopbackRangeServer(body: bytes)
        defer { server.stop() }
        harness.core.on("files.link") { _ in ["url": server.signedURL] }

        let media = try item(id: "disk-cached-video")
        let firstGallery = ChatMediaGallery()
        let firstCover = try await firstGallery.image(media, full: false, store: harness.store)
        XCTAssertGreaterThan(try XCTUnwrap(firstCover.cgImage?.width), 0)
        let linksAfterFirst = harness.core.calls("files.link").count
        let requestsAfterFirst = server.requestCount
        let fileURL = cache.fileURL(accountID: "phone-user", cacheKey: media.cacheKey)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fileURL.path), "Extracted cover must persist on disk")

        // A brand-new gallery (simulating cold launch or NSCache eviction) hits disk with zero network calls.
        let secondGallery = ChatMediaGallery()
        let cachedCover = try await secondGallery.image(media, full: false, store: harness.store)
        XCTAssertGreaterThan(try XCTUnwrap(cachedCover.cgImage?.width), 0)
        XCTAssertEqual(harness.core.calls("files.link").count, linksAfterFirst, "Disk cache hit must skip files.link")
        XCTAssertEqual(server.requestCount, requestsAfterFirst, "Disk cache hit must skip object-storage requests")
        XCTAssertTrue(harness.core.calls("files.readRange").isEmpty)

        // Corrupt cached JPEG auto-heals by deleting the corrupt file and re-extracting cleanly.
        try Data("not-a-jpeg".utf8).write(to: fileURL, options: .atomic)
        let thirdGallery = ChatMediaGallery()
        let healedCover = try await thirdGallery.image(media, full: false, store: harness.store)
        XCTAssertGreaterThan(try XCTUnwrap(healedCover.cgImage?.width), 0)
        XCTAssertGreaterThan(server.requestCount, requestsAfterFirst, "Corrupt disk file must trigger clean re-extraction")

        // Signing out prunes the retired account's disk cache directory via `retainAccounts`.
        harness.core.publish("session", [
            "phase": "signed_out",
            "lifecycle": ["phase": "signed_out", "generation": 2, "authority": ["authorityInstanceId": "authority-1"]],
            "accounts": [],
        ])
        let pruned = await waitUntil { !FileManager.default.fileExists(atPath: fileURL.path) }
        XCTAssertTrue(pruned, "Signing out must delete the signed-out account's video covers from disk")
    }

    func testConcurrentVideoCoverRequestsDeduplicateToSingleExtraction() async throws {
        let harness = try StoreHarness()
        await harness.start()
        let bytes = try SyntheticChatVideo.makeData()
        let server = try LoopbackRangeServer(body: bytes)
        defer { server.stop() }
        harness.core.on("files.link") { _ in ["url": server.signedURL] }

        let gallery = ChatMediaGallery()
        let media = try item(id: "single-flight-video")
        async let first = gallery.image(media, full: false, store: harness.store)
        async let second = gallery.image(media, full: false, store: harness.store)
        let (img1, img2) = try await (first, second)
        XCTAssertGreaterThan(try XCTUnwrap(img1.cgImage?.width), 0)
        XCTAssertGreaterThan(try XCTUnwrap(img2.cgImage?.width), 0)
        XCTAssertEqual(harness.core.calls("files.link").count, 1, "Concurrent cover loads must share one extraction")
    }

    func testChatMediaPageBackfillsCoverIntoGalleryAndDiskCacheWhenOpenedWithoutThumbnail() async throws {
        let tempRoot = FileManager.default.temporaryDirectory.appendingPathComponent("video-backfill-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }
        let cache = VideoCoverCache(root: tempRoot)
        let harness = try StoreHarness(videoCovers: cache)
        await harness.start()
        let bytes = try SyntheticChatVideo.makeData()
        let server = try LoopbackRangeServer(body: bytes)
        defer { server.stop() }
        harness.core.on("files.link") { _ in ["url": server.signedURL] }

        let gallery = ChatMediaGallery()
        let media = try item(id: "backfill-video")
        let page = ChatMediaPage(item: media, index: 0, initial: nil, gallery: gallery, store: harness.store)
        page.loadViewIfNeeded()
        page.view.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        defer { page.cancelLoad() }

        page.beginAppearanceTransition(true, animated: false)
        page.endAppearanceTransition()

        let backfilled = await waitUntil {
            page.imageView.image != nil
                && gallery.cached(media, full: false) != nil
                && (gallery.coverVersions[media.cacheKey] ?? 0) > 0
        }
        XCTAssertTrue(backfilled, "Ready playback must backfill cover into page imageView and gallery")
        let persisted = await waitUntil {
            FileManager.default.fileExists(atPath: cache.fileURL(accountID: "phone-user", cacheKey: media.cacheKey).path)
        }
        XCTAssertTrue(persisted, "Backfilled cover must persist to account disk cache")
        XCTAssertEqual(harness.core.calls("files.link").count, 1, "Backfill must reuse the playback AVURLAsset without another files.link")
    }

    func testSuspectEmptyIsOverriddenByFatalErrorAndReReportsAfterRetryRead() async throws {
        let harness = try StoreHarness()
        await harness.start()
        defer { harness.store.suspend() }
        let router = try XCTUnwrap(harness.store.router.pane)
        let until: (@MainActor () -> Bool) async -> Void = { condition in
            let deadline = ContinuousClock.now + .seconds(5)
            while !condition() {
                if ContinuousClock.now >= deadline { break }
                try? await Task.sleep(for: .milliseconds(10))
            }
        }
        await until { router.state.loaded }

        // Initial loaded conversation hits `suspect-empty` warning.
        harness.core.publish("chatView", matching: ["conversation": "router"], [
            "revision": 10,
            "state": [
                "conversation": ["id": "cnv_router", "kind": "user_chat", "title": "Router"],
                "messages": [],
                "pending": [],
                "status": "ready",
                "connection": "live",
                "syncWarning": "suspect-empty",
            ],
        ])
        await until { router.state.revision == 10 && router.errorOrigin == .syncWarning }
        XCTAssertEqual(router.errorOrigin, .syncWarning)
        let firstWarningRevision = router.errorRevision

        // Explicit user Retry clears the toast and resets single-shot suppression so a persistent `suspect-empty` reports again.
        await router.retryRead()
        XCTAssertNil(router.error)
        XCTAssertNil(router.errorOrigin)
        XCTAssertFalse(harness.core.calls("chatView.refresh").isEmpty, "retryRead must invoke chatView.refresh")

        harness.core.publish("chatView", matching: ["conversation": "router"], [
            "revision": 11,
            "state": [
                "conversation": ["id": "cnv_router", "kind": "user_chat", "title": "Router"],
                "messages": [],
                "pending": [],
                "status": "ready",
                "connection": "live",
                "syncWarning": "suspect-empty",
            ],
        ])
        await until { router.state.revision == 11 && router.errorOrigin == .syncWarning }
        XCTAssertEqual(router.errorOrigin, .syncWarning)
        XCTAssertGreaterThan(router.errorRevision, firstWarningRevision, "Persistent suspect-empty after retryRead must re-report")

        // Fatal non-network error (401 unauthorized) while Core keeps `syncWarning == "suspect-empty"` must override `.syncWarning`.
        harness.core.publish("chatView", matching: ["conversation": "router"], [
            "revision": 12,
            "state": [
                "conversation": ["id": "cnv_router", "kind": "user_chat", "title": "Router"],
                "messages": [],
                "pending": [],
                "status": "ready",
                "connection": "offline",
                "errorKind": "unauthorized",
                "syncWarning": "suspect-empty",
            ],
        ])
        await until { router.state.revision == 12 && router.errorOrigin == .server }
        XCTAssertEqual(router.errorOrigin, .server, "Fatal unauthorized error must override active syncWarning toast")
        XCTAssertNotNil(router.error)
    }

    private func makeSolidImage(size: CGSize = CGSize(width: 64, height: 64), color: UIColor = .systemBlue) -> UIImage {
        let renderer = UIGraphicsImageRenderer(size: size)
        return renderer.image { ctx in
            color.setFill()
            ctx.fill(CGRect(origin: .zero, size: size))
        }
    }

    func testVideoCoverCacheRetainAccountsFenceAndGenerationGuard() async throws {
        let tempRoot = FileManager.default.temporaryDirectory.appendingPathComponent("video-fence-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }
        let cache = VideoCoverCache(root: tempRoot)
        let img = makeSolidImage()

        await cache.store(image: img, accountID: "acc-a", cacheKey: "k1")
        await cache.store(image: img, accountID: "acc-b", cacheKey: "k1")
        await cache.store(image: img, accountID: "acc-c", cacheKey: "k1")

        // Retain active + kept secondary accounts at generation 2; acc-c is purged.
        await cache.retainAccounts(["acc-a", "acc-b"], generation: 2)
        XCTAssertTrue(FileManager.default.fileExists(atPath: cache.fileURL(accountID: "acc-a", cacheKey: "k1").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: cache.fileURL(accountID: "acc-b", cacheKey: "k1").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: cache.accountDirectory(for: "acc-c").path))

        // Out-of-order lower-generation retainAccounts([]) must be ignored so active accounts are not wiped.
        await cache.retainAccounts([], generation: 1)
        let loadedA = await cache.load(accountID: "acc-a", cacheKey: "k1")
        let loadedB = await cache.load(accountID: "acc-b", cacheKey: "k1")
        XCTAssertNotNil(loadedA, "Lower-generation retainAccounts must not purge newer active account")
        XCTAssertNotNil(loadedB, "Lower-generation retainAccounts must not purge newer kept secondary account")

        // Delayed store/load for signed-out acc-c must be blocked by the in-actor allowlist fence.
        await cache.store(image: img, accountID: "acc-c", cacheKey: "late-key")
        XCTAssertFalse(FileManager.default.fileExists(atPath: cache.accountDirectory(for: "acc-c").path),
                       "Delayed write for signed-out account must not recreate its cache directory")
        let lateLoad = await cache.load(accountID: "acc-c", cacheKey: "late-key")
        XCTAssertNil(lateLoad)
    }

    func testVideoCoverCacheLRUEvictionByFileCountAndByteLimit() async throws {
        let fm = FileManager.default
        let tempRoot = fm.temporaryDirectory.appendingPathComponent("video-lru-files-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: tempRoot) }
        let fileCapped = VideoCoverCache(root: tempRoot, maxBytes: 10 * 1024 * 1024, maxFiles: 2)
        let img = makeSolidImage(size: CGSize(width: 96, height: 96), color: .systemTeal)

        await fileCapped.store(image: img, accountID: "acc-lru", cacheKey: "k1")
        await fileCapped.store(image: img, accountID: "acc-lru", cacheKey: "k2")
        let url1 = fileCapped.fileURL(accountID: "acc-lru", cacheKey: "k1")
        let url2 = fileCapped.fileURL(accountID: "acc-lru", cacheKey: "k2")
        let now = Date()
        try fm.setAttributes([.modificationDate: now.addingTimeInterval(-30)], ofItemAtPath: url1.path)
        try fm.setAttributes([.modificationDate: now.addingTimeInterval(-15)], ofItemAtPath: url2.path)

        // Reading k1 refreshes its mtime so k2 becomes the least-recently-used entry.
        let hit1 = await fileCapped.load(accountID: "acc-lru", cacheKey: "k1")
        XCTAssertNotNil(hit1)

        await fileCapped.store(image: img, accountID: "acc-lru", cacheKey: "k3")
        XCTAssertTrue(fm.fileExists(atPath: url1.path), "Recently read k1 must survive maxFiles LRU eviction")
        XCTAssertFalse(fm.fileExists(atPath: url2.path), "Least-recently-used k2 must be evicted once maxFiles is exceeded")
        XCTAssertTrue(fm.fileExists(atPath: fileCapped.fileURL(accountID: "acc-lru", cacheKey: "k3").path))

        // Byte-limit eviction: cap just above 1 JPEG's size so storing a second image evicts the older one.
        let oneSize = Int64(try Data(contentsOf: url1).count)
        let byteRoot = fm.temporaryDirectory.appendingPathComponent("video-lru-bytes-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: byteRoot) }
        let byteCapped = VideoCoverCache(root: byteRoot, maxBytes: oneSize + max(1, oneSize / 2), maxFiles: 10)
        await byteCapped.store(image: img, accountID: "acc-lru", cacheKey: "b1")
        let b1URL = byteCapped.fileURL(accountID: "acc-lru", cacheKey: "b1")
        try fm.setAttributes([.modificationDate: now.addingTimeInterval(-30)], ofItemAtPath: b1URL.path)
        await byteCapped.store(image: img, accountID: "acc-lru", cacheKey: "b2")
        XCTAssertFalse(fm.fileExists(atPath: b1URL.path), "Older entry must be evicted when totalBytes exceeds maxBytes")
        XCTAssertTrue(fm.fileExists(atPath: byteCapped.fileURL(accountID: "acc-lru", cacheKey: "b2").path))
    }

    func testSharedVideoCoverLoadHandlesPartialAndFullCancellation() async throws {
        actor LinkGate {
            private var arrived = 0
            private var cancelled = 0
            private var waiters: [UUID: CheckedContinuation<Void, any Error>] = [:]
            private var open = false

            func wait() async throws {
                arrived += 1
                if open { return }
                let id = UUID()
                try await withTaskCancellationHandler {
                    try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, any Error>) in
                        if open { cont.resume(); return }
                        if Task.isCancelled { cancelled += 1; cont.resume(throwing: CancellationError()); return }
                        waiters[id] = cont
                    }
                } onCancel: {
                    Task { await self.cancel(id) }
                }
            }

            private func cancel(_ id: UUID) {
                guard let cont = waiters.removeValue(forKey: id) else { return }
                cancelled += 1
                cont.resume(throwing: CancellationError())
            }

            func release() {
                open = true
                let pending = Array(waiters.values)
                waiters.removeAll()
                for cont in pending { cont.resume() }
            }

            func stats() -> (arrived: Int, cancelled: Int) { (arrived, cancelled) }
        }

        let harness = try StoreHarness()
        await harness.start()
        let bytes = try SyntheticChatVideo.makeData()
        let server = try LoopbackRangeServer(body: bytes)
        defer { server.stop() }
        let gallery = ChatMediaGallery()

        // 1. Partial cancellation: waiter 1 cancels while waiter 2 stays subscribed -> shared load completes once.
        let gate1 = LinkGate()
        harness.core.onAsync("files.link") { _ in
            try await gate1.wait()
            return ["url": server.signedURL]
        }
        let media1 = try item(id: "shared-partial-cancel")
        let waiter1 = Task { try await gallery.image(media1, full: false, store: harness.store) }
        let waiter2 = Task { try await gallery.image(media1, full: false, store: harness.store) }

        let arrived1 = await waitUntilAsync {
            guard gallery.inFlightWaiterCount(for: media1) == 2 else { return false }
            return await gate1.stats().arrived == 1
        }
        XCTAssertTrue(arrived1)
        waiter1.cancel()
        do {
            _ = try await waiter1.value
            XCTFail("Cancelled waiter 1 must throw CancellationError")
        } catch is CancellationError {}
        let statsBeforeRelease = await gate1.stats()
        XCTAssertEqual(statsBeforeRelease.cancelled, 0, "Cancelling one waiter must not cancel shared load while waiter 2 remains")
        await gate1.release()
        let cover2 = try await waiter2.value
        XCTAssertGreaterThan(try XCTUnwrap(cover2.cgImage?.width), 0)
        XCTAssertEqual(harness.core.calls("files.link").count, 1, "Partial cancel must complete in one shared files.link call")

        // 2. Full cancellation: all waiters cancel -> underlying shared task cancels and a fresh request still succeeds.
        let gate2 = LinkGate()
        harness.core.onAsync("files.link") { _ in
            try await gate2.wait()
            return ["url": server.signedURL]
        }
        let media2 = try item(id: "shared-full-cancel")
        let waiter3 = Task { try await gallery.image(media2, full: false, store: harness.store) }
        let waiter4 = Task { try await gallery.image(media2, full: false, store: harness.store) }

        let arrived2 = await waitUntilAsync {
            guard gallery.inFlightWaiterCount(for: media2) == 2 else { return false }
            return await gate2.stats().arrived == 1
        }
        XCTAssertTrue(arrived2)
        waiter3.cancel()
        waiter4.cancel()
        do { _ = try await waiter3.value; XCTFail("waiter 3 must throw CancellationError") } catch is CancellationError {}
        do { _ = try await waiter4.value; XCTFail("waiter 4 must throw CancellationError") } catch is CancellationError {}

        let underlyingCancelled = await waitUntilAsync { await gate2.stats().cancelled == 1 }
        XCTAssertTrue(underlyingCancelled, "Cancelling all waiters must cancel the shared underlying load task")

        await gate2.release()
        let cover5 = try await gallery.image(media2, full: false, store: harness.store)
        XCTAssertGreaterThan(try XCTUnwrap(cover5.cgImage?.width), 0, "Subsequent request after full cancellation must recover cleanly")
    }
}
