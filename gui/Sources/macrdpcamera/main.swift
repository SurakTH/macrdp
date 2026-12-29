// macrdp Camera — a CoreMediaIO Camera **system extension** (macOS 12.3+) that
// presents a virtual camera ("macrdp Camera") selectable in Photo Booth / Zoom /
// FaceTime / Teams. This is camera-redirection **Phase 3** — the payoff phase that
// surfaces the redirected webcam (decoded to CVPixelBuffers by Phases 1+2) as a
// real macOS capture device.
//
// The device exposes a **source** stream (apps consume) and a **sink** stream (a
// producer feeds). macrdp's Rust process is the CMIO client: it enqueues the decoded
// webcam frames onto the sink (CMIOStreamCopyBufferQueue + CMSimpleQueueEnqueue), and
// the device's consume loop forwards each sink buffer onto the source. A static test
// pattern (a white stripe sweeping down a gray field) plays until a producer feeds
// real frames, then stands down. See ~/.claude/plans/camera-redirection-phase3.md.
//
// - 3a: device bring-up (source + test pattern) — the signing/activation spike.
// - 3b: the sink stream + consume loop + macrdp's Rust CMIO producer.
// - 3c: the frames are NV12 `420v` (matching VideoToolbox decode output — advertised
//   on both streams so CMIO passes them through with no transcode). Producer
//   authentication on the sink is NOT implemented — see the security note on
//   `authorizedToStartStream`; CMIO exposes no trustworthy client identity here
//   (`signingID` is literally "unknown"), so this matches Apple's sample + SinkCam.
//
// Structure mirrors Apple's "Creating a camera extension with Core Media I/O"
// sample (WWDC22 s10022) + Halle/SinkCam: a Provider owns one Device, the Device
// owns the stream(s) and the frame timer, and each stream has a StreamSource
// delegate. Built as a plain SwiftPM executable (no Xcode); packaging assembles the
// `.systemextension` bundle around it. The executable's entry point hands the
// provider to CMIOExtensionProvider.startService and runs the CFRunLoop.

import CoreMediaIO
import CoreVideo
import Foundation
import IOKit.audio
import os.log

private let kFrameRate = 30
private let kWidth: Int32 = 1280
private let kHeight: Int32 = 720
// The virtual camera's pixel format. NV12 video-range (`420v`) — matches
// VideoToolbox's decode output, so macrdp's producer feeds the sink zero-copy and
// the extension forwards to the source with NO conversion. CMIO does not transcode,
// so the advertised stream format MUST equal the format of the buffers sent.
private let kPixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
private let logger = OSLog(
    subsystem: Bundle.main.bundleIdentifier ?? "io.github.surakth.macrdp.controller.camera",
    category: "extension")


// MARK: - Provider (one virtual device)

final class MacrdpCameraProviderSource: NSObject, CMIOExtensionProviderSource {
    private(set) var provider: CMIOExtensionProvider!
    private var deviceSource: MacrdpCameraDeviceSource!

    init(clientQueue: DispatchQueue?) {
        super.init()
        provider = CMIOExtensionProvider(source: self, clientQueue: clientQueue)
        deviceSource = MacrdpCameraDeviceSource(localizedName: "macrdp Camera")
        do {
            try provider.addDevice(deviceSource.device)
        } catch {
            os_log(.error, log: logger, "failed to add device: %{public}@", error.localizedDescription)
            fatalError("failed to add device: \(error.localizedDescription)")
        }
        os_log(.info, log: logger, "macrdp Camera provider started")
    }

    // A client (a capturing app) connected/disconnected. Phase 3c validates the
    // sink client here; the source direction accepts everyone.
    func connect(to client: CMIOExtensionClient) throws {
        os_log(
            .default, log: logger, "connect: signingID=%{public}@ pid=%d",
            client.signingID ?? "nil", client.pid)
    }
    func disconnect(from client: CMIOExtensionClient) {
        os_log(
            .default, log: logger, "disconnect: signingID=%{public}@ pid=%d",
            client.signingID ?? "nil", client.pid)
        deviceSource.handleClientDisconnected(client)
    }

    var availableProperties: Set<CMIOExtensionProperty> {
        [.providerManufacturer]
    }

    func providerProperties(forProperties properties: Set<CMIOExtensionProperty>) throws
        -> CMIOExtensionProviderProperties
    {
        let props = CMIOExtensionProviderProperties(dictionary: [:])
        if properties.contains(.providerManufacturer) {
            props.manufacturer = "macrdp"
        }
        return props
    }

    func setProviderProperties(_ providerProperties: CMIOExtensionProviderProperties) throws {}
}

// MARK: - Device (owns the stream + the frame timer)

final class MacrdpCameraDeviceSource: NSObject, CMIOExtensionDeviceSource {
    private(set) var device: CMIOExtensionDevice!
    private var _streamSource: MacrdpCameraStreamSource!
    private var _streamSink: MacrdpCameraStreamSink!
    private var _streamingCounter: UInt32 = 0
    private var _sinkCounter: UInt32 = 0
    private var _sinkGeneration: UInt64 = 0
    // Protected by _stateLock: true while a producer is feeding real webcam frames
    // into the sink, during which the test-pattern timer is suspended.
    private var _sinkActive = false
    private var _timer: DispatchSourceTimer?
    private var _timerSuspended = false
    private let _stateLock = NSLock()
    private let _timerQueue = DispatchQueue(
        label: "io.github.surakth.macrdp.camera.timer", qos: .userInteractive)
    private var _videoDescription: CMFormatDescription!
    private var _bufferPool: CVPixelBufferPool!
    private var _bufferAuxAttributes: NSDictionary!
    private var _stripeRow: UInt32 = 0

    func handleClientDisconnected(_ client: CMIOExtensionClient) {
        _streamSink.handleClientDisconnected(client)
    }

    init(localizedName: String) {
        super.init()
        // Fork-specific STABLE device + stream UUIDs so S' MacRDP Camera never
        // collides with upstream clintcan/macrdp and apps remember the camera
        // consistently across launches.
        let deviceID = UUID(uuidString: "9A4E2C1D-7B3F-4E8A-9C12-5D6E7F8A9B0C")!
        let sourceStreamID = UUID(uuidString: "9A4E2C1D-7B3F-4E8A-9C12-5D6E7F8A9B01")!
        let sinkStreamID = UUID(uuidString: "9A4E2C1D-7B3F-4E8A-9C12-5D6E7F8A9B02")!
        device = CMIOExtensionDevice(
            localizedName: localizedName, deviceID: deviceID, legacyDeviceID: nil, source: self)

        let dims = CMVideoDimensions(width: kWidth, height: kHeight)
        let descStatus = CMVideoFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            codecType: kPixelFormat,
            width: dims.width, height: dims.height,
            extensions: nil, formatDescriptionOut: &_videoDescription)
        guard descStatus == noErr, let videoDescription = _videoDescription else {
            os_log(.fault, log: logger, "CMVideoFormatDescriptionCreate failed: %d", descStatus)
            fatalError("CMVideoFormatDescriptionCreate failed: \(descStatus)")
        }

        let pixelBufferAttributes: NSDictionary = [
            kCVPixelBufferWidthKey: dims.width,
            kCVPixelBufferHeightKey: dims.height,
            kCVPixelBufferPixelFormatTypeKey: videoDescription.mediaSubType,
            kCVPixelBufferIOSurfacePropertiesKey: [String: Any]() as NSDictionary,
        ]
        let poolStatus = CVPixelBufferPoolCreate(
            kCFAllocatorDefault, nil, pixelBufferAttributes, &_bufferPool)
        guard poolStatus == kCVReturnSuccess, _bufferPool != nil else {
            os_log(.fault, log: logger, "CVPixelBufferPoolCreate failed: %d", poolStatus)
            fatalError("CVPixelBufferPoolCreate failed: \(poolStatus)")
        }

        let videoStreamFormat = CMIOExtensionStreamFormat(
            formatDescription: videoDescription,
            maxFrameDuration: CMTime(value: 1, timescale: Int32(kFrameRate)),
            minFrameDuration: CMTime(value: 1, timescale: Int32(kFrameRate)),
            validFrameDurations: nil)
        _bufferAuxAttributes = [kCVPixelBufferPoolAllocationThresholdKey: 5]

        _streamSource = MacrdpCameraStreamSource(
            localizedName: "macrdp Camera.Video",
            streamID: sourceStreamID,
            streamFormat: videoStreamFormat,
            device: device)
        _streamSink = MacrdpCameraStreamSink(
            localizedName: "macrdp Camera.Video.Sink",
            streamID: sinkStreamID,
            streamFormat: videoStreamFormat,
            device: device)
        do {
            try device.addStream(_streamSource.stream)
            try device.addStream(_streamSink.stream)
        } catch {
            fatalError("failed to add stream: \(error.localizedDescription)")
        }
    }

    var availableProperties: Set<CMIOExtensionProperty> {
        [.deviceTransportType, .deviceModel]
    }

    func deviceProperties(forProperties properties: Set<CMIOExtensionProperty>) throws
        -> CMIOExtensionDeviceProperties
    {
        let props = CMIOExtensionDeviceProperties(dictionary: [:])
        if properties.contains(.deviceTransportType) {
            props.transportType = kIOAudioDeviceTransportTypeVirtual
        }
        if properties.contains(.deviceModel) {
            props.model = "macrdp Camera"
        }
        return props
    }

    func setDeviceProperties(_ deviceProperties: CMIOExtensionDeviceProperties) throws {}

    // A source-stream consumer started. Ref-count so overlapping consumers share
    // one timer; start the test-pattern generator on the first (suspended if a
    // live sink producer is already active).
    func startStreaming() {
        guard _bufferPool != nil else { return }
        var createdTimer = false
        _stateLock.lock()
        _streamingCounter += 1
        if _timer == nil {
            let timer = DispatchSource.makeTimerSource(queue: _timerQueue)
            timer.schedule(
                deadline: .now(), repeating: 1.0 / Double(kFrameRate), leeway: .milliseconds(2))
            timer.setEventHandler { [weak self] in self?.emitTestFrame() }
            _timer = timer
            if _sinkActive {
                _timerSuspended = true
            } else {
                _timerSuspended = false
                timer.resume()
            }
            createdTimer = true
        }
        _stateLock.unlock()
        if createdTimer {
            os_log(.info, log: logger, "streaming started (test pattern)")
        }
    }

    func stopStreaming() {
        var timerToCancel: DispatchSourceTimer?
        var wasSuspended = false
        var stopped = false
        _stateLock.lock()
        if _streamingCounter > 1 {
            _streamingCounter -= 1
        } else {
            _streamingCounter = 0
            timerToCancel = _timer
            wasSuspended = _timerSuspended
            _timer = nil
            _timerSuspended = false
            stopped = true
        }
        _stateLock.unlock()
        if let timerToCancel {
            // A suspended DispatchSourceTimer must be resumed before cancelling.
            if wasSuspended { timerToCancel.resume() }
            timerToCancel.cancel()
        }
        if stopped {
            os_log(.info, log: logger, "streaming stopped")
        }
    }

    private func setSinkActive(_ active: Bool) {
        _stateLock.lock()
        if _sinkActive != active {
            _sinkActive = active
            if active {
                if let timer = _timer, !_timerSuspended {
                    timer.suspend()
                    _timerSuspended = true
                }
            } else {
                if let timer = _timer, _timerSuspended, _streamingCounter > 0 {
                    _timerSuspended = false
                    timer.resume()
                }
            }
        }
        _stateLock.unlock()
    }

    // MARK: sink (producer → source) — Phase 3b

    // A producer (macrdp.app) started feeding the sink. Ref-count concurrent
    // producers and kick off the consume loop on the first.
    func startStreamingFromSink(_ client: CMIOExtensionClient) {
        var startGeneration: UInt64?
        _stateLock.lock()
        _sinkCounter += 1
        if _sinkCounter == 1 {
            _sinkGeneration &+= 1
            startGeneration = _sinkGeneration
        }
        _stateLock.unlock()
        if let generation = startGeneration {
            consumeBuffer(client, generation: generation, consecutiveErrors: 0)
            os_log(.info, log: logger, "sink producer connected — forwarding real frames")
        }
    }

    func stopStreamingFromSink() {
        var disconnected = false
        _stateLock.lock()
        if _sinkCounter > 1 {
            _sinkCounter -= 1
        } else {
            _sinkCounter = 0
            _sinkGeneration &+= 1
            disconnected = true
        }
        _stateLock.unlock()
        if disconnected {
            setSinkActive(false)
            os_log(.info, log: logger, "sink producer disconnected — back to test pattern")
        }
    }

    /// Force-reset the single-producer sink counter when the active producer
    /// stops or disconnects so a repeated `startStream()` before disconnect
    /// can never leave `_sinkCounter > 0` and wedge future producers.
    func resetStreamingFromSink() {
        var wasActive = false
        _stateLock.lock()
        if _sinkCounter > 0 {
            _sinkCounter = 0
            _sinkGeneration &+= 1
            wasActive = true
        }
        _stateLock.unlock()
        if wasActive {
            setSinkActive(false)
            os_log(.info, log: logger, "sink producer disconnected — back to test pattern")
        }
    }

    // Pull one buffer the producer enqueued to the sink and re-send it on the
    // source stream apps consume; re-arm asynchronously for the next. Bounded
    // backoff on errors avoids tight CPU spins or unbounded recursion when a
    // producer disconnects abruptly.
    private func consumeBuffer(
        _ client: CMIOExtensionClient,
        generation: UInt64,
        consecutiveErrors: Int
    ) {
        _stateLock.lock()
        let active = _sinkCounter >= 1 && _sinkGeneration == generation
        _stateLock.unlock()
        guard active else { return }

        _streamSink.stream.consumeSampleBuffer(from: client) {
            [weak self] sbuf, seq, _, _, err in
            guard let self = self else { return }
            self._stateLock.lock()
            let stillActive = self._sinkCounter >= 1 && self._sinkGeneration == generation
            let hasConsumers = self._streamingCounter > 0
            self._stateLock.unlock()
            guard stillActive else { return }

            if let sbuf = sbuf {
                self.setSinkActive(true)
                let now = CMClockGetTime(CMClockGetHostTimeClock())
                let hostNs = UInt64(now.seconds * Double(NSEC_PER_SEC))
                if hasConsumers {
                    self._streamSource.stream.send(
                        sbuf, discontinuity: [], hostTimeInNanoseconds: hostNs)
                }
                // Tell the sink the buffer was consumed (releases the producer's slot).
                self._streamSink.stream.notifyScheduledOutputChanged(
                    CMIOExtensionScheduledOutput(
                        sequenceNumber: seq, hostTimeInNanoseconds: hostNs))
                // Re-arm asynchronously on `_timerQueue` so synchronous CMIO
                // callbacks on a ready queue can never recurse unboundedly.
                self._timerQueue.async { [weak self] in
                    self?.consumeBuffer(client, generation: generation, consecutiveErrors: 0)
                }
                return
            }

            if let err = err {
                os_log(.debug, log: logger, "sink consume callback error: %{public}@", err.localizedDescription)
            }
            // Keep polling with capped backoff while the sink stream remains
            // active so startup latency (before the first client IDR arrives) or
            // temporary network/webcam pauses never wedge the virtual camera.
            let nextErrors = min(consecutiveErrors + 1, 100)
            if nextErrors == 5 {
                self.setSinkActive(false)
                os_log(.info, log: logger, "sink idle — falling back to test pattern while waiting for frames")
            }
            let delayMs: Int
            if nextErrors < 5 {
                delayMs = 50
            } else if nextErrors < 15 {
                delayMs = 200
            } else {
                delayMs = 500
            }
            self._timerQueue.asyncAfter(deadline: .now() + .milliseconds(delayMs)) { [weak self] in
                self?.consumeBuffer(client, generation: generation, consecutiveErrors: nextErrors)
            }
        }
    }

    // Draw one test-pattern frame (gray field, a white stripe sweeping down) and
    // send it on the source stream — only while NO producer is feeding the sink
    // (once macrdp pushes real webcam frames, `_sinkActive` suspends this timer).
    private func emitTestFrame() {
        _stateLock.lock()
        let skip = _sinkActive || _streamingCounter == 0
        _stateLock.unlock()
        if skip { return }
        var pixelBuffer: CVPixelBuffer?
        let err = CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(
            kCFAllocatorDefault, _bufferPool,
            _bufferAuxAttributes as CFDictionary?, &pixelBuffer)
        guard err == kCVReturnSuccess, let pb = pixelBuffer else { return }

        // NV12 (`420v`): plane 0 = luma (Y), plane 1 = interleaved CbCr. Gray field
        // + a white stripe sweeping down; neutral chroma (0x80) → grayscale.
        CVPixelBufferLockBaseAddress(pb, [])
        if let yBase = CVPixelBufferGetBaseAddressOfPlane(pb, 0) {
            let yStride = CVPixelBufferGetBytesPerRowOfPlane(pb, 0)
            let yW = CVPixelBufferGetWidthOfPlane(pb, 0)
            let yH = CVPixelBufferGetHeightOfPlane(pb, 0)
            memset(yBase, 0x7D, yStride * yH)  // mid gray (video-range luma)
            let stripe = Int(_stripeRow) % yH
            for r in 0..<min(24, yH - stripe) {
                // Only yW bytes wide — the stride may be padded past the visible width.
                memset(yBase.advanced(by: (stripe + r) * yStride), 0xEB, yW)  // ~white
            }
        }
        if let cBase = CVPixelBufferGetBaseAddressOfPlane(pb, 1) {
            let cStride = CVPixelBufferGetBytesPerRowOfPlane(pb, 1)
            let cH = CVPixelBufferGetHeightOfPlane(pb, 1)
            memset(cBase, 0x80, cStride * cH)  // neutral chroma → grayscale
        }
        CVPixelBufferUnlockBaseAddress(pb, [])
        _stripeRow = (_stripeRow + 4) % UInt32(kHeight)

        var sbuf: CMSampleBuffer?
        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: Int32(kFrameRate)),
            presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()),
            decodeTimeStamp: .invalid)
        var fmt: CMFormatDescription?
        guard
            CMVideoFormatDescriptionCreateForImageBuffer(
                allocator: kCFAllocatorDefault, imageBuffer: pb, formatDescriptionOut: &fmt) == noErr,
            let formatDesc = fmt,
            CMSampleBufferCreateForImageBuffer(
                allocator: kCFAllocatorDefault, imageBuffer: pb, dataReady: true,
                makeDataReadyCallback: nil, refcon: nil, formatDescription: formatDesc,
                sampleTiming: &timing, sampleBufferOut: &sbuf) == noErr,
            let sampleBuffer = sbuf
        else { return }

        _streamSource.stream.send(
            sampleBuffer, discontinuity: [],
            hostTimeInNanoseconds: UInt64(timing.presentationTimeStamp.seconds * Double(NSEC_PER_SEC)))
    }
}

// MARK: - Stream source (the .source stream apps select)

final class MacrdpCameraStreamSource: NSObject, CMIOExtensionStreamSource {
    private(set) var stream: CMIOExtensionStream!
    let device: CMIOExtensionDevice
    private let _streamFormat: CMIOExtensionStreamFormat
    private var _activeFormatIndex = 0

    init(
        localizedName: String, streamID: UUID, streamFormat: CMIOExtensionStreamFormat,
        device: CMIOExtensionDevice
    ) {
        self.device = device
        self._streamFormat = streamFormat
        super.init()
        stream = CMIOExtensionStream(
            localizedName: localizedName, streamID: streamID, direction: .source,
            clockType: .hostTime, source: self)
    }

    var formats: [CMIOExtensionStreamFormat] { [_streamFormat] }

    var availableProperties: Set<CMIOExtensionProperty> {
        [.streamActiveFormatIndex, .streamFrameDuration]
    }

    func streamProperties(forProperties properties: Set<CMIOExtensionProperty>) throws
        -> CMIOExtensionStreamProperties
    {
        let props = CMIOExtensionStreamProperties(dictionary: [:])
        if properties.contains(.streamActiveFormatIndex) {
            props.activeFormatIndex = _activeFormatIndex
        }
        if properties.contains(.streamFrameDuration) {
            props.frameDuration = CMTime(value: 1, timescale: Int32(kFrameRate))
        }
        return props
    }

    func setStreamProperties(_ streamProperties: CMIOExtensionStreamProperties) throws {
        if let idx = streamProperties.activeFormatIndex {
            _activeFormatIndex = idx
        }
    }

    func authorizedToStartStream(for client: CMIOExtensionClient) -> Bool { true }

    func startStream() throws {
        guard let deviceSource = device.source as? MacrdpCameraDeviceSource else {
            fatalError("unexpected device source type")
        }
        deviceSource.startStreaming()
    }

    func stopStream() throws {
        guard let deviceSource = device.source as? MacrdpCameraDeviceSource else {
            fatalError("unexpected device source type")
        }
        deviceSource.stopStreaming()
    }
}

// MARK: - Stream sink (the .sink stream the producer feeds)

final class MacrdpCameraStreamSink: NSObject, CMIOExtensionStreamSource {
    private(set) var stream: CMIOExtensionStream!
    let device: CMIOExtensionDevice
    private let _streamFormat: CMIOExtensionStreamFormat
    private let _clientLock = NSLock()
    private var _client: CMIOExtensionClient?

    init(
        localizedName: String, streamID: UUID, streamFormat: CMIOExtensionStreamFormat,
        device: CMIOExtensionDevice
    ) {
        self.device = device
        self._streamFormat = streamFormat
        super.init()
        stream = CMIOExtensionStream(
            localizedName: localizedName, streamID: streamID, direction: .sink,
            clockType: .hostTime, source: self)
    }

    var formats: [CMIOExtensionStreamFormat] { [_streamFormat] }

    var availableProperties: Set<CMIOExtensionProperty> {
        [
            .streamActiveFormatIndex, .streamFrameDuration,
            .streamSinkBufferQueueSize, .streamSinkBuffersRequiredForStartup,
            .streamSinkBufferUnderrunCount, .streamSinkEndOfData,
        ]
    }

    func streamProperties(forProperties properties: Set<CMIOExtensionProperty>) throws
        -> CMIOExtensionStreamProperties
    {
        let props = CMIOExtensionStreamProperties(dictionary: [:])
        if properties.contains(.streamActiveFormatIndex) {
            props.activeFormatIndex = 0
        }
        if properties.contains(.streamFrameDuration) {
            props.frameDuration = CMTime(value: 1, timescale: Int32(kFrameRate))
        }
        if properties.contains(.streamSinkBufferQueueSize) {
            props.sinkBufferQueueSize = 3
        }
        if properties.contains(.streamSinkBuffersRequiredForStartup) {
            props.sinkBuffersRequiredForStartup = 1
        }
        return props
    }

    func setStreamProperties(_ streamProperties: CMIOExtensionStreamProperties) throws {}

    // The sink is an open injection target — any local process aware of it could push
    // video into "macrdp Camera". Accept only macrdp.app's producer, and capture it
    // for the device's consume loop. This is the correct per-stream choke point (vs
    // `connect(to:)`, which is device-wide and would also gate source consumers).
    // Capture the producer client — the device's consume loop pulls from it.
    //
    // SECURITY NOTE (documented limitation, matching Apple's sample + SinkCam, which
    // both leave this an unconditional `return true`): the CMIO sink is an open
    // injection target — any local process aware of it can feed this virtual camera.
    // Two producer-identity checks were implemented and REMOVED because neither
    // works from inside a CMIO extension on this macOS:
    //   * `CMIOExtensionClient.signingID` returns the literal string "unknown" for
    //     every client (verified live) — not the code-signing identifier — so an
    //     equality check rejects the legitimate producer as readily as an attacker.
    //   * `SecCodeCheckValidity` (pid → SecCode, Team-ID-pinned requirement) can't
    //     evaluate an external process's signature inside the extension's sandbox.
    // Rejecting here silently breaks the feed: `authorizedToStartStream` returning
    // false means `startStream()` never runs, so the consume loop never starts and
    // the producer's frames pile up until the sink queue drops them — with
    // `CMIODeviceStartStream` still returning success to the producer.
    // Revisit if CMIO ever exposes a trustworthy client identity (e.g. an audit token).
    func authorizedToStartStream(for client: CMIOExtensionClient) -> Bool {
        os_log(
            .default, log: logger, "sink authorizedToStartStream: signingID=%{public}@ pid=%d",
            client.signingID ?? "nil", client.pid)
        _clientLock.lock()
        defer { _clientLock.unlock() }
        // Only allow one active sink producer at a time so a second client
        // cannot overwrite `_client` and desynchronize the consume loop.
        if let existing = _client, existing.clientID != client.clientID {
            os_log(.default, log: logger, "sink rejecting concurrent second producer pid=%d", client.pid)
            return false
        }
        _client = client
        return true
    }


    func startStream() throws {
        _clientLock.lock()
        let client = _client
        _clientLock.unlock()
        os_log(
            .default, log: logger, "sink startStream called (client=%{public}@)",
            client == nil ? "nil" : "set")
        guard let deviceSource = device.source as? MacrdpCameraDeviceSource,
            let client = client
        else { return }
        deviceSource.startStreamingFromSink(client)
    }

    func stopStream() throws {
        _clientLock.lock()
        _client = nil
        _clientLock.unlock()
        guard let deviceSource = device.source as? MacrdpCameraDeviceSource else { return }
        deviceSource.resetStreamingFromSink()
    }

    func handleClientDisconnected(_ client: CMIOExtensionClient) {
        _clientLock.lock()
        let wasOwner = (_client?.clientID == client.clientID)
        if wasOwner {
            _client = nil
        }
        _clientLock.unlock()
        if wasOwner {
            os_log(
                .default, log: logger,
                "sink cleared disconnected producer pid=%d", client.pid)
            if let deviceSource = device.source as? MacrdpCameraDeviceSource {
                deviceSource.resetStreamingFromSink()
            }
        }
    }
}

// MARK: - Entry point

let providerSource = MacrdpCameraProviderSource(clientQueue: nil)
CMIOExtensionProvider.startService(provider: providerSource.provider)
CFRunLoopRun()
