import CoreMediaIO
import CoreVideo
import Foundation
import Observation
import SystemExtensions
import os

private let log = Logger(subsystem: "com.alex0com.ezcap-mac", category: "camera")

/// Installs the "ezcap401 (raw)" camera extension.
@MainActor
@Observable
final class CameraInstaller: NSObject, OSSystemExtensionRequestDelegate {
    static let extensionID = "com.alex0com.ezcap-mac.camera"

    enum State: Equatable {
        case unknown, installing, needsApproval, installed, failed(String)

        var label: String {
            switch self {
            case .unknown: "Not installed yet (or not checked)."
            case .installing: "Installing…"
            case .needsApproval: "Approve it in System Settings › General › Login Items & Extensions › Camera Extensions."
            case .installed: "Installed. Apps list it as “ezcap401 (raw)”."
            case .failed(let message): "Couldn't install: \(message)"
            }
        }
    }

    var state: State = .unknown

    /// Whether the camera shows up as a capture device.
    var isAvailable: Bool { CameraFeeder.findDevice() != nil }

    func install() {
        guard Bundle.main.bundlePath.hasPrefix("/Applications/") else {
            state = .failed("Move ezcap-mac to the Applications folder first; macOS only installs camera "
                + "extensions from there.")
            return
        }
        state = .installing
        let request = OSSystemExtensionRequest.activationRequest(forExtensionWithIdentifier: Self.extensionID,
                                                                 queue: .main)
        request.delegate = self
        OSSystemExtensionManager.shared.submitRequest(request)
    }

    func uninstall() {
        let request = OSSystemExtensionRequest.deactivationRequest(forExtensionWithIdentifier: Self.extensionID,
                                                                   queue: .main)
        request.delegate = self
        OSSystemExtensionManager.shared.submitRequest(request)
    }

    nonisolated func request(_ request: OSSystemExtensionRequest,
                             actionForReplacingExtension existing: OSSystemExtensionProperties,
                             withExtension ext: OSSystemExtensionProperties) -> OSSystemExtensionRequest.ReplacementAction {
        .replace
    }

    nonisolated func requestNeedsUserApproval(_ request: OSSystemExtensionRequest) {
        Task { @MainActor in self.state = .needsApproval }
    }

    nonisolated func request(_ request: OSSystemExtensionRequest,
                             didFinishWithResult result: OSSystemExtensionRequest.Result) {
        Task { @MainActor in self.state = result == .completed ? .installed : .needsApproval }
    }

    nonisolated func request(_ request: OSSystemExtensionRequest, didFailWithError error: Error) {
        log.error("Camera extension request failed: \(error.localizedDescription, privacy: .public)")
        Task { @MainActor in self.state = .failed(error.localizedDescription) }
    }
}

/// Pushes frames into the camera extension's sink stream (CoreMediaIO).
final class CameraFeeder: @unchecked Sendable {
    static let cameraName = "ezcap401 (raw)"

    private let lock = NSLock()
    private var device: CMIOObjectID = 0
    private var sinkStream: CMIOStreamID = 0
    private var queue: CMSimpleQueue?
    private var formatDescription: CMFormatDescription?

    var isConnected: Bool {
        lock.lock()
        defer { lock.unlock() }
        return queue != nil
    }

    /// The camera's CoreMediaIO device, if the extension is running.
    static func findDevice() -> CMIOObjectID? {
        var address = CMIOObjectPropertyAddress(
            mSelector: CMIOObjectPropertySelector(kCMIOHardwarePropertyDevices),
            mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
            mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain))
        var size: UInt32 = 0
        guard CMIOObjectGetPropertyDataSize(CMIOObjectID(kCMIOObjectSystemObject), &address, 0, nil, &size) == 0
        else { return nil }
        var devices = [CMIOObjectID](repeating: 0, count: Int(size) / MemoryLayout<CMIOObjectID>.size)
        var used: UInt32 = 0
        guard CMIOObjectGetPropertyData(CMIOObjectID(kCMIOObjectSystemObject), &address, 0, nil, size, &used,
                                        &devices) == 0
        else { return nil }
        return devices.first { name(of: $0) == cameraName }
    }

    private static func name(of object: CMIOObjectID) -> String? {
        var address = CMIOObjectPropertyAddress(
            mSelector: CMIOObjectPropertySelector(kCMIOObjectPropertyName),
            mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
            mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain))
        var name: Unmanaged<CFString>?
        let size = UInt32(MemoryLayout<CFString?>.size)
        var used: UInt32 = 0
        guard CMIOObjectGetPropertyData(object, &address, 0, nil, size, &used, &name) == 0 else { return nil }
        return name?.takeRetainedValue() as String?
    }

    /// Start the extension's sink stream. False if the camera isn't installed.
    func connect() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if queue != nil { return true }
        guard let device = Self.findDevice() else { return false }
        var address = CMIOObjectPropertyAddress(
            mSelector: CMIOObjectPropertySelector(kCMIODevicePropertyStreams),
            mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
            mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain))
        var size: UInt32 = 0
        guard CMIOObjectGetPropertyDataSize(device, &address, 0, nil, &size) == 0 else { return false }
        var streams = [CMIOStreamID](repeating: 0, count: Int(size) / MemoryLayout<CMIOStreamID>.size)
        var used: UInt32 = 0
        guard CMIOObjectGetPropertyData(device, &address, 0, nil, size, &used, &streams) == 0, streams.count >= 2
        else { return false }
        // The sink is the stream data flows into: direction 1.
        let sink = streams.first { Self.direction(of: $0) == 1 } ?? streams[1]
        var queueRef: Unmanaged<CMSimpleQueue>?
        guard CMIOStreamCopyBufferQueue(sink, { _, _, _ in }, nil, &queueRef) == 0, let queueRef else {
            log.error("Couldn't get the camera's buffer queue")
            return false
        }
        guard CMIODeviceStartStream(device, sink) == 0 else {
            queueRef.release()
            log.error("Couldn't start the camera's sink stream")
            return false
        }
        self.device = device
        sinkStream = sink
        queue = queueRef.takeRetainedValue()
        log.info("Feeding the virtual camera")
        return true
    }

    func disconnect() {
        lock.lock()
        defer { lock.unlock() }
        guard queue != nil else { return }
        CMIODeviceStopStream(device, sinkStream)
        queue = nil
        formatDescription = nil
    }

    private static func direction(of stream: CMIOStreamID) -> UInt32? {
        var address = CMIOObjectPropertyAddress(
            mSelector: CMIOObjectPropertySelector(kCMIOStreamPropertyDirection),
            mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
            mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain))
        var value: UInt32 = 0
        var used: UInt32 = 0
        guard CMIOObjectGetPropertyData(stream, &address, 0, nil, 4, &used, &value) == 0 else { return nil }
        return value
    }

    /// Queue one frame for the camera; dropped if the camera is behind.
    func send(_ pixelBuffer: CVPixelBuffer, time: CMTime) {
        lock.lock()
        defer { lock.unlock() }
        guard let queue, CMSimpleQueueGetCount(queue) < CMSimpleQueueGetCapacity(queue) else { return }
        if formatDescription == nil
            || !CMVideoFormatDescriptionMatchesImageBuffer(formatDescription!, imageBuffer: pixelBuffer)
        {
            formatDescription = nil
            CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: pixelBuffer,
                                                         formatDescriptionOut: &formatDescription)
        }
        guard let formatDescription else { return }
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: time, decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        CMSampleBufferCreateReadyWithImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: pixelBuffer,
                                                 formatDescription: formatDescription, sampleTiming: &timing,
                                                 sampleBufferOut: &sample)
        guard let sample else { return }
        CMSimpleQueueEnqueue(queue, element: Unmanaged.passRetained(sample).toOpaque())
    }
}
