import CoreMediaIO
import CoreVideo
import Foundation
import IOKit.audio
import VideoToolbox
import os

private let log = Logger(subsystem: "com.alex0com.ezcap-mac.camera", category: "camera")

/// The name apps show. ezcap-mac finds the device by this name.
let cameraName = "ezcap401 (raw)"
/// Fixed so the camera keeps its identity (apps remember the chosen camera).
let deviceUUID = UUID(uuidString: "6E5C2A0B-4D1F-4C7E-9B3A-1F0E2D4C5B6A")!

/// The virtual camera. ezcap-mac captures the card through its helper and
/// pushes each frame into a sink stream; the device converts it to the size
/// and pixel format each app chose and sends it on the source stream.
final class CameraDeviceSource: NSObject, CMIOExtensionDeviceSource {
    private(set) var device: CMIOExtensionDevice!
    private var source: CameraStreamSource!
    private var sink: CameraSinkSource!

    private let queue = DispatchQueue(label: "camera", qos: .userInteractive)
    private var streamingClients = 0
    private var sinkClient: CMIOExtensionClient?
    private var sinkRunning = false
    private var lastFrameTime: UInt64 = 0
    private var lastSentTime: UInt64 = 0
    private var idleTimer: DispatchSourceTimer?
    private var transfer: VTPixelTransferSession?
    private var pool: CVPixelBufferPool?
    private var poolFormat: (width: Int32, height: Int32, pixelFormat: OSType)?

    /// What apps can choose: common sizes, 4:2:0 and BGRA, up to 144 fps.
    static let sizes: [(Int32, Int32)] = [(1920, 1080), (2560, 1440), (3840, 2160), (1280, 720)]
    static let pixelFormats: [OSType] = [kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, kCVPixelFormatType_32BGRA]
    static let rates: [Int32] = [144, 120, 60, 30]

    init(localizedName: String) {
        super.init()
        device = CMIOExtensionDevice(localizedName: localizedName, deviceID: deviceUUID, legacyDeviceID: nil,
                                     source: self)

        var formats: [CMIOExtensionStreamFormat] = []
        for pixelFormat in Self.pixelFormats {
            for (w, h) in Self.sizes {
                formats.append(Self.streamFormat(width: w, height: h, pixelFormat: pixelFormat))
            }
        }
        let sinkFormats = Self.sizes.map { Self.streamFormat(width: $0.0, height: $0.1, pixelFormat: kCVPixelFormatType_32BGRA) }
        source = CameraStreamSource(localizedName: "ezcap401.video", streamID: UUID(), formats: formats, device: self)
        sink = CameraSinkSource(localizedName: "ezcap401.sink", streamID: UUID(), formats: sinkFormats, device: self)
        do {
            try device.addStream(source.stream)
            try device.addStream(sink.stream)
        } catch {
            log.error("Couldn't add streams: \(error.localizedDescription, privacy: .public)")
        }
    }

    static func streamFormat(width: Int32, height: Int32, pixelFormat: OSType) -> CMIOExtensionStreamFormat {
        var description: CMFormatDescription?
        CMVideoFormatDescriptionCreate(allocator: kCFAllocatorDefault, codecType: pixelFormat, width: width,
                                       height: height, extensions: nil, formatDescriptionOut: &description)
        let durations = rates.map { CMTime(value: 1, timescale: $0) }
        return CMIOExtensionStreamFormat(formatDescription: description!, maxFrameDuration: durations.last!,
                                         minFrameDuration: durations.first!, validFrameDurations: durations)
    }

    var availableProperties: Set<CMIOExtensionProperty> { [.deviceTransportType, .deviceModel] }

    func deviceProperties(forProperties properties: Set<CMIOExtensionProperty>) throws -> CMIOExtensionDeviceProperties {
        let result = CMIOExtensionDeviceProperties(dictionary: [:])
        if properties.contains(.deviceTransportType) { result.transportType = kIOAudioDeviceTransportTypeVirtual }
        if properties.contains(.deviceModel) { result.model = "ezcap401 raw capture" }
        return result
    }

    func setDeviceProperties(_ deviceProperties: CMIOExtensionDeviceProperties) throws {}

    // MARK: - Apps watching the camera

    func startStreaming() {
        queue.async { [self] in
            streamingClients += 1
            guard idleTimer == nil else { return }
            // Without frames from ezcap-mac, send a black frame once a second
            // so apps show the camera instead of an error.
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now(), repeating: 1)
            timer.setEventHandler { [weak self] in self?.sendPlaceholderIfIdle() }
            timer.resume()
            idleTimer = timer
        }
    }

    func stopStreaming() {
        queue.async { [self] in
            streamingClients = max(0, streamingClients - 1)
            if streamingClients == 0 {
                idleTimer?.cancel()
                idleTimer = nil
            }
        }
    }

    // MARK: - Frames from ezcap-mac

    func startSink(client: CMIOExtensionClient) {
        queue.async { [self] in
            sinkClient = client
            sinkRunning = true
            consume()
        }
    }

    func stopSink() {
        queue.async { [self] in
            sinkRunning = false
            sinkClient = nil
        }
    }

    private func consume() {
        guard sinkRunning, let client = sinkClient else { return }
        sink.stream.consumeSampleBuffer(from: client) { [weak self] buffer, sequence, _, _, _ in
            guard let self else { return }
            self.queue.async {
                if let buffer {
                    self.forward(buffer)
                    let now = mach_continuous_time_ns()
                    self.sink.stream.notifyScheduledOutputChanged(
                        CMIOExtensionScheduledOutput(sequenceNumber: sequence, hostTimeInNanoseconds: now))
                    self.consume()
                } else {
                    // Nothing queued yet: ask again shortly.
                    self.queue.asyncAfter(deadline: .now() + .milliseconds(2)) { self.consume() }
                }
            }
        }
    }

    private func forward(_ buffer: CMSampleBuffer) {
        lastFrameTime = mach_continuous_time_ns()
        guard streamingClients > 0, let image = CMSampleBufferGetImageBuffer(buffer) else { return }
        // Don't send faster than the app asked for.
        let interval = UInt64(source.frameDuration.seconds * 1e9 * 0.9)
        guard lastFrameTime - lastSentTime >= interval else { return }
        lastSentTime = lastFrameTime
        send(image, presentationTime: CMSampleBufferGetPresentationTimeStamp(buffer))
    }

    private func sendPlaceholderIfIdle() {
        guard streamingClients > 0, mach_continuous_time_ns() - lastFrameTime > 1_000_000_000,
            let output = outputBuffer()
        else { return }
        CVPixelBufferLockBaseAddress(output, [])
        for plane in 0..<max(1, CVPixelBufferGetPlaneCount(output)) {
            let isPlanar = CVPixelBufferIsPlanar(output)
            let base = isPlanar ? CVPixelBufferGetBaseAddressOfPlane(output, plane) : CVPixelBufferGetBaseAddress(output)
            let rows = isPlanar ? CVPixelBufferGetHeightOfPlane(output, plane) : CVPixelBufferGetHeight(output)
            let stride = isPlanar ? CVPixelBufferGetBytesPerRowOfPlane(output, plane) : CVPixelBufferGetBytesPerRow(output)
            // Black: Y 16 / CbCr 128 for video-range 4:2:0, zero for BGRA.
            let value: Int32 = CVPixelBufferGetPixelFormatType(output) == kCVPixelFormatType_32BGRA ? 0 : (plane == 0 ? 16 : 128)
            if let base { memset(base, value, rows * stride) }
        }
        CVPixelBufferUnlockBaseAddress(output, [])
        sendBuffer(output, presentationTime: CMClockGetTime(CMClockGetHostTimeClock()))
    }

    /// Convert to the app's chosen size and pixel format, then send.
    private func send(_ image: CVPixelBuffer, presentationTime: CMTime) {
        guard let output = outputBuffer() else { return }
        if transfer == nil {
            VTPixelTransferSessionCreate(allocator: kCFAllocatorDefault, pixelTransferSessionOut: &transfer)
            if let transfer {
                VTSessionSetProperty(transfer, key: kVTPixelTransferPropertyKey_ScalingMode,
                                     value: kVTScalingMode_Letterbox)
            }
        }
        guard let transfer, VTPixelTransferSessionTransferImage(transfer, from: image, to: output) == noErr else {
            return
        }
        sendBuffer(output, presentationTime: presentationTime)
    }

    private func sendBuffer(_ output: CVPixelBuffer, presentationTime: CMTime) {
        var format: CMFormatDescription?
        CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: output,
                                                     formatDescriptionOut: &format)
        guard let format else { return }
        var timing = CMSampleTimingInfo(duration: source.frameDuration, presentationTimeStamp: presentationTime,
                                        decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        CMSampleBufferCreateReadyWithImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: output,
                                                 formatDescription: format, sampleTiming: &timing,
                                                 sampleBufferOut: &sample)
        guard let sample else { return }
        source.stream.send(sample, discontinuity: [], hostTimeInNanoseconds: UInt64(presentationTime.seconds * 1e9))
    }

    /// A buffer in the format the watching app chose.
    private func outputBuffer() -> CVPixelBuffer? {
        let format = source.activeFormat
        let dims = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
        let pixelFormat = CMFormatDescriptionGetMediaSubType(format.formatDescription)
        if pool == nil || poolFormat?.width != dims.width || poolFormat?.height != dims.height
            || poolFormat?.pixelFormat != pixelFormat
        {
            let attributes: [String: Any] = [
                kCVPixelBufferWidthKey as String: dims.width,
                kCVPixelBufferHeightKey as String: dims.height,
                kCVPixelBufferPixelFormatTypeKey as String: pixelFormat,
                kCVPixelBufferIOSurfacePropertiesKey as String: [:],
            ]
            pool = nil
            CVPixelBufferPoolCreate(kCFAllocatorDefault, nil, attributes as CFDictionary, &pool)
            poolFormat = (dims.width, dims.height, pixelFormat)
        }
        guard let pool else { return nil }
        var buffer: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &buffer)
        return buffer
    }
}

/// The stream apps read from.
final class CameraStreamSource: NSObject, CMIOExtensionStreamSource {
    private(set) var stream: CMIOExtensionStream!
    private weak var device: CameraDeviceSource?
    let formats: [CMIOExtensionStreamFormat]
    private var activeFormatIndex = 0
    private var _frameDuration = CMTime(value: 1, timescale: 60)
    private let lock = NSLock()

    init(localizedName: String, streamID: UUID, formats: [CMIOExtensionStreamFormat], device: CameraDeviceSource) {
        self.formats = formats
        self.device = device
        super.init()
        stream = CMIOExtensionStream(localizedName: localizedName, streamID: streamID, direction: .source,
                                     clockType: .hostTime, source: self)
    }

    var activeFormat: CMIOExtensionStreamFormat {
        lock.lock()
        defer { lock.unlock() }
        return formats[activeFormatIndex]
    }

    var frameDuration: CMTime {
        lock.lock()
        defer { lock.unlock() }
        return _frameDuration
    }

    var availableProperties: Set<CMIOExtensionProperty> { [.streamActiveFormatIndex, .streamFrameDuration] }

    func streamProperties(forProperties properties: Set<CMIOExtensionProperty>) throws -> CMIOExtensionStreamProperties {
        let result = CMIOExtensionStreamProperties(dictionary: [:])
        lock.lock()
        defer { lock.unlock() }
        if properties.contains(.streamActiveFormatIndex) { result.activeFormatIndex = activeFormatIndex }
        if properties.contains(.streamFrameDuration) { result.frameDuration = _frameDuration }
        return result
    }

    func setStreamProperties(_ streamProperties: CMIOExtensionStreamProperties) throws {
        lock.lock()
        defer { lock.unlock() }
        if let index = streamProperties.activeFormatIndex, formats.indices.contains(index) { activeFormatIndex = index }
        if let duration = streamProperties.frameDuration { _frameDuration = duration }
    }

    func authorizedToStartStream(for client: CMIOExtensionClient) -> Bool { true }

    func startStream() throws { device?.startStreaming() }

    func stopStream() throws { device?.stopStreaming() }
}

/// The stream ezcap-mac writes to.
final class CameraSinkSource: NSObject, CMIOExtensionStreamSource {
    private(set) var stream: CMIOExtensionStream!
    private weak var device: CameraDeviceSource?
    let formats: [CMIOExtensionStreamFormat]
    private var client: CMIOExtensionClient?

    init(localizedName: String, streamID: UUID, formats: [CMIOExtensionStreamFormat], device: CameraDeviceSource) {
        self.formats = formats
        self.device = device
        super.init()
        stream = CMIOExtensionStream(localizedName: localizedName, streamID: streamID, direction: .sink,
                                     clockType: .hostTime, source: self)
    }

    var availableProperties: Set<CMIOExtensionProperty> {
        [.streamActiveFormatIndex, .streamFrameDuration, .streamSinkBufferQueueSize,
         .streamSinkBuffersRequiredForStartup, .streamSinkBufferUnderrunCount, .streamSinkEndOfData]
    }

    func streamProperties(forProperties properties: Set<CMIOExtensionProperty>) throws -> CMIOExtensionStreamProperties {
        let result = CMIOExtensionStreamProperties(dictionary: [:])
        if properties.contains(.streamActiveFormatIndex) { result.activeFormatIndex = 0 }
        if properties.contains(.streamFrameDuration) { result.frameDuration = CMTime(value: 1, timescale: 144) }
        if properties.contains(.streamSinkBufferQueueSize) { result.sinkBufferQueueSize = 2 }
        if properties.contains(.streamSinkBuffersRequiredForStartup) { result.sinkBuffersRequiredForStartup = 1 }
        return result
    }

    func setStreamProperties(_ streamProperties: CMIOExtensionStreamProperties) throws {}

    func authorizedToStartStream(for client: CMIOExtensionClient) -> Bool {
        self.client = client
        return true
    }

    func startStream() throws {
        guard let client else { throw NSError(domain: "ezcap-mac.camera", code: 1) }
        device?.startSink(client: client)
    }

    func stopStream() throws { device?.stopSink() }
}

final class CameraProviderSource: NSObject, CMIOExtensionProviderSource {
    private(set) var provider: CMIOExtensionProvider!
    private var deviceSource: CameraDeviceSource!

    init(clientQueue: DispatchQueue?) {
        super.init()
        provider = CMIOExtensionProvider(source: self, clientQueue: clientQueue)
        deviceSource = CameraDeviceSource(localizedName: cameraName)
        do {
            try provider.addDevice(deviceSource.device)
        } catch {
            log.error("Couldn't add the camera: \(error.localizedDescription, privacy: .public)")
        }
    }

    func connect(to client: CMIOExtensionClient) throws {}

    func disconnect(from client: CMIOExtensionClient) {}

    var availableProperties: Set<CMIOExtensionProperty> { [.providerManufacturer] }

    func providerProperties(forProperties properties: Set<CMIOExtensionProperty>) throws -> CMIOExtensionProviderProperties {
        let result = CMIOExtensionProviderProperties(dictionary: [:])
        if properties.contains(.providerManufacturer) { result.manufacturer = "ezcap-mac" }
        return result
    }

    func setProviderProperties(_ providerProperties: CMIOExtensionProviderProperties) throws {}
}

private func mach_continuous_time_ns() -> UInt64 {
    var info = mach_timebase_info_data_t()
    mach_timebase_info(&info)
    return mach_continuous_time() * UInt64(info.numer) / UInt64(info.denom)
}
