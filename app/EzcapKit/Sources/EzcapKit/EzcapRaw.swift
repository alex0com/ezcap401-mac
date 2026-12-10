import Foundation

/// The wire format of `ezcap-uvc`, the helper that reads the ezcap401's video
/// with libusb instead of macOS's UVC driver (ezcap-uvc.c).
public enum EzcapRaw {
    /// The background helper's socket, made by launchd.
    public static let daemonSocketPath = "/var/run/com.alex0com.ezcap-mac.helper.sock"
    /// The socket of a helper started with an administrator prompt.
    public static let socketPath = "/tmp/ezcap-uvc.sock"
    public static let sharedMemoryName = "/ezcap-uvc-frames"
    public static let sharedMemorySlots = 3
    public static let sharedMemorySlotBytes = 24_887_296
    public static let headerSize = 32

    /// The request that starts capture; with `sharedMemory` frames stay in
    /// the helper's shared memory and only headers come over the socket.
    /// A rate the card doesn't list adds EXACT, so the helper asks for it as is.
    public static func startRequest(_ mode: Mode, frameRate: Double, sharedMemory: Bool = true) -> String {
        "START \(mode.formatIndex) \(mode.frameIndex) \(String(format: "%.3f", frameRate))"
            + (sharedMemory ? " SHM" : "") + (mode.isUnlisted(frameRate) ? " EXACT" : "") + "\n"
    }

    /// A vendor command for the helper to send while it owns the card.
    public static func commandRequest(_ packet: [UInt8]) -> String {
        "AT " + packet.map { String(format: "%02x", $0) }.joined() + "\n"
    }

    /// One frame size of one of the card's video formats.
    public struct Mode: Hashable, Sendable, Identifiable {
        public var id: String { "\(formatIndex)-\(frameIndex)" }
        public var sizeLabel: String { "\(width)×\(height)" }
        public let formatIndex: Int
        /// NV12, YUY2, MJPG, RGB24 or P010.
        public let formatName: String
        public let frameIndex: Int
        public let width: Int
        public let height: Int
        /// As the card lists them, highest first.
        public let frameRates: [Double]
        /// Rates the card accepts without listing them, tested on this
        /// firmware: requested rate → frames per second it actually sends.
        public var unlistedRates: [Double: Double] = [:]

        public init(formatIndex: Int, formatName: String, frameIndex: Int, width: Int, height: Int,
                    frameRates: [Double], unlistedRates: [Double: Double] = [:]) {
            self.formatIndex = formatIndex
            self.formatName = formatName
            self.frameIndex = frameIndex
            self.width = width
            self.height = height
            self.frameRates = frameRates
            self.unlistedRates = unlistedRates
        }

        /// Listed and unlisted rates, highest first.
        public var allRates: [Double] { (frameRates + unlistedRates.keys).sorted(by: >) }

        public func isUnlisted(_ rate: Double) -> Bool { !frameRates.contains(rate) && unlistedRates[rate] != nil }

        /// Frames per second the card sends when asked for `rate`.
        public func deliveredRate(_ rate: Double) -> Double { unlistedRates[rate] ?? rate }

        /// Bytes per second over USB at `frameRate`, for uncompressed formats.
        /// At what the card actually sends for `frameRate`.
        public func bytesPerSecond(at frameRate: Double) -> Double? {
            let bytesPerPixel: Double? = switch formatName {
            case "NV12": 1.5
            case "YUY2": 2
            case "RGB24", "P010": 3
            default: nil
            }
            return bytesPerPixel.map { Double(width * height) * $0 * deliveredRate(frameRate) }
        }
    }

    /// Parses `ezcap-uvc list --plain`: one line per frame size,
    /// `<format index> <name> <frame index> <width> <height> <fps> [<fps> ...]`.
    public static func parseModes(_ text: String) -> [Mode] {
        text.split(separator: "\n").compactMap { line in
            let f = line.split(separator: " ")
            guard f.count >= 6, let format = Int(f[0]), let frame = Int(f[2]),
                let width = Int(f[3]), let height = Int(f[4])
            else { return nil }
            let rates = f[5...].compactMap { Double($0) }
            guard rates.count == f.count - 5 else { return nil }
            return Mode(formatIndex: format, formatName: String(f[1]), frameIndex: frame,
                        width: width, height: height, frameRates: rates)
        }
    }

    /// The pixel layouts the app can draw.
    public enum PixelFormat: Sendable {
        /// Y plane, then interleaved Cb Cr at half size.
        case nv12
        /// Y0 Cb Y1 Cr.
        case yuy2
        /// B G R per pixel, bottom row first (like a Windows bitmap).
        case bgr24
        /// As NV12 with 16-bit samples, the top 10 bits used.
        case p010

        public init?(fourCC: String) {
            switch fourCC {
            case "NV12": self = .nv12
            case "YUY2": self = .yuy2
            case "BGR3": self = .bgr24
            case "P010": self = .p010
            default: return nil
            }
        }

        public func frameBytes(width: Int, height: Int) -> Int {
            switch self {
            case .nv12: width * height * 3 / 2
            case .yuy2: width * height * 2
            case .bgr24, .p010: width * height * 3
            }
        }
    }

    /// The helper's answer to a vendor command: a 32-byte header "UVCX" with
    /// the result (reply length, or negative on error) at offset 4 and the
    /// size at offset 16, followed by `size` reply bytes.
    public struct CommandReplyHeader: Equatable, Sendable {
        public let result: Int32
        public let size: Int

        public init?(_ b: [UInt8]) {
            guard b.count >= EzcapRaw.headerSize, String(decoding: b[0..<4], as: UTF8.self) == "UVCX" else { return nil }
            result = Int32(bitPattern: Ezcap.readLE32(b, 4))
            size = Int(Ezcap.readLE32(b, 16))
        }
    }

    /// The 32-byte header the helper sends for each frame.
    public struct FrameHeader: Equatable, Sendable {
        /// True when the frame is in shared-memory slot `sequence % 3`;
        /// otherwise `size` bytes of frame follow the header on the socket.
        public let inSharedMemory: Bool
        public let width: Int
        public let height: Int
        public let fourCC: String
        public let size: Int
        /// When the frame's last byte arrived, in nanoseconds of
        /// CLOCK_UPTIME_RAW (the clock behind CACurrentMediaTime).
        public let timestampNanos: UInt64
        public let sequence: UInt32

        public init?(_ b: [UInt8]) {
            guard b.count >= EzcapRaw.headerSize else { return nil }
            let magic = String(decoding: b[0..<4], as: UTF8.self)
            guard magic == "UVCS" || magic == "UVCF" else { return nil }
            func u32(_ i: Int) -> UInt32 {
                UInt32(b[i]) | UInt32(b[i + 1]) << 8 | UInt32(b[i + 2]) << 16 | UInt32(b[i + 3]) << 24
            }
            inSharedMemory = magic == "UVCS"
            width = Int(u32(4))
            height = Int(u32(8))
            fourCC = String(decoding: b[12..<16], as: UTF8.self)
            size = Int(u32(16))
            timestampNanos = UInt64(u32(20)) | UInt64(u32(24)) << 32
            sequence = u32(28)
        }

        public var slotOffset: Int {
            Int(sequence % UInt32(EzcapRaw.sharedMemorySlots)) * EzcapRaw.sharedMemorySlotBytes
        }
    }
}
