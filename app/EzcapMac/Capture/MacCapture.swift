@preconcurrency import AVFoundation
import CoreMedia
import EzcapKit

/// One of the formats macOS offers for the card, at one frame rate.
struct MacFormat: Hashable, Identifiable {
    let format: AVCaptureDevice.Format
    let width: Int
    let height: Int
    let frameRate: Double
    let subtype: FourCharCode
    /// False when macOS decodes it from MJPEG behind the scenes.
    let isNative: Bool

    var id: String { "\(width)x\(height)@\(frameRate)/\(subtype)/\(isNative)" }

    var label: String {
        let kind = isNative ? (subtype == kCVPixelFormatType_422YpCbCr8_yuvs ? "YUY2" : "NV12") : "MJPEG (decoded)"
        return "\(width)×\(height) at \(Self.rateLabel(frameRate)) fps · \(kind)"
    }

    static func rateLabel(_ rate: Double) -> String {
        rate.rounded() == rate ? "\(Int(rate))" : String(format: "%.2f", rate)
    }

    /// Every format and rate the card offers through macOS.
    static func all(for device: AVCaptureDevice) -> [MacFormat] {
        device.formats.flatMap { format -> [MacFormat] in
            let dims = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
            let subtype = CMFormatDescriptionGetMediaSubType(format.formatDescription)
            let extensions = CMFormatDescriptionGetExtensions(format.formatDescription) as? [String: Any]
            let native = extensions?["com.apple.cmio.format_extension.decompressed_from_format_type"] == nil
            let rates = Set(format.videoSupportedFrameRateRanges.map(\.maxFrameRate)).sorted(by: >)
            return rates.map {
                MacFormat(format: format, width: Int(dims.width), height: Int(dims.height), frameRate: $0,
                          subtype: subtype, isNative: native)
            }
        }
        .sorted {
            if $0.width * $0.height != $1.width * $1.height { return $0.width * $0.height > $1.width * $1.height }
            if $0.frameRate != $1.frameRate { return $0.frameRate > $1.frameRate }
            return $0.isNative && !$1.isNative
        }
    }

    /// The format matching the HDMI input: its size, at the lowest rate that
    /// keeps up. Uncompressed first; MJPEG only when nothing else keeps up.
    static func automatic(for device: AVCaptureDevice, input: EzcapInputSignal?) -> MacFormat? {
        let formats = all(for: device)
        guard let input else { return formats.first { $0.isNative } }
        let sameSize = formats.filter { $0.width == input.width && $0.height == input.height }
        let keepsUp = sameSize.filter { $0.frameRate >= input.refresh - 0.05 }
        return keepsUp.filter(\.isNative).min { $0.frameRate < $1.frameRate }
            ?? keepsUp.min { $0.frameRate < $1.frameRate }
            ?? sameSize.max { $0.frameRate < $1.frameRate }
            ?? formats.first { $0.isNative }
    }

    var frameDuration: CMTime? {
        format.videoSupportedFrameRateRanges.first { abs($0.maxFrameRate - frameRate) < 0.005 }?.minFrameDuration
    }
}

/// Capture through macOS (AVFoundation): what every other app sees.
final class MacCapture: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    let session = AVCaptureSession()
    private let sessionQueue = DispatchQueue(label: "ezcap-mac.avf")
    private let frameQueue = DispatchQueue(label: "ezcap-mac.avf.frames", qos: .userInteractive)
    private let onFrame: (CVPixelBuffer, CMTime) -> Void

    init(onFrame: @escaping (CVPixelBuffer, CMTime) -> Void) {
        self.onFrame = onFrame
    }

    /// The card as AVFoundation sees it.
    static func cardDevice() -> AVCaptureDevice? {
        AVCaptureDevice.DiscoverySession(deviceTypes: [.external], mediaType: .video, position: .unspecified)
            .devices.first { IOKitTransport.locationID(fromCaptureID: $0.uniqueID) != nil }
    }

    func start(device: AVCaptureDevice, format: MacFormat, completion: @escaping (Error?) -> Void) {
        sessionQueue.async { [self] in
            do {
                // Hold the configuration lock until running, or startRunning()
                // replaces the format with the session preset's.
                try device.lockForConfiguration()
                defer { device.unlockForConfiguration() }
                session.beginConfiguration()
                session.inputs.forEach(session.removeInput)
                session.outputs.forEach(session.removeOutput)
                let input = try AVCaptureDeviceInput(device: device)
                guard session.canAddInput(input) else { throw EzcapError("macOS won't capture from the card.") }
                session.addInput(input)
                device.activeFormat = format.format
                if let duration = format.frameDuration {
                    device.activeVideoMinFrameDuration = duration
                    device.activeVideoMaxFrameDuration = duration
                }
                let output = AVCaptureVideoDataOutput()
                output.alwaysDiscardsLateVideoFrames = true
                let pixelFormat = format.isNative ? format.subtype : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
                output.videoSettings = [
                    kCVPixelBufferPixelFormatTypeKey as String: pixelFormat,
                    kCVPixelBufferMetalCompatibilityKey as String: true,
                ]
                output.setSampleBufferDelegate(self, queue: frameQueue)
                guard session.canAddOutput(output) else { throw EzcapError("macOS can't capture \(format.label).") }
                session.addOutput(output)
                session.commitConfiguration()
                if !session.isRunning { session.startRunning() }
                completion(nil)
            } catch {
                session.commitConfiguration()
                completion(error)
            }
        }
    }

    func stop() {
        sessionQueue.sync {
            if session.isRunning { session.stopRunning() }
        }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        guard let image = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        onFrame(image, CMSampleBufferGetPresentationTimeStamp(sampleBuffer))
    }
}
