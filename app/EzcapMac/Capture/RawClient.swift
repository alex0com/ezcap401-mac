import CoreMedia
import EzcapKit
import Foundation
import Metal
import os

private let log = Logger(subsystem: "com.alex0com.ezcap-mac", category: "raw")

/// A raw capture session with the ezcap-uvc helper.
///
/// Frames stay in the helper's shared memory, wrapped here as one Metal
/// buffer, so nothing is copied; only 32-byte headers come over the socket.
/// While the session runs the helper owns the card, and card commands go
/// through it too (`transact`), so this is also the card's transport.
final class RawClient: EzcapTransport, @unchecked Sendable {
    struct Frame {
        let buffer: MTLBuffer
        let offset: Int
        let format: EzcapRaw.PixelFormat
        let width: Int
        let height: Int
        let size: Int
        let sequence: UInt32
        /// When the frame's last byte arrived over USB (host clock).
        let timestamp: CMTime
    }

    private let device: MTLDevice
    private let onFrame: (Frame) -> Void
    private let onEnd: (String?) -> Void
    private let lock = NSLock()
    private let writeLock = NSLock()
    private var fd: Int32 = -1
    private var stopped = false
    private var pendingReply: ((Result<[UInt8], Error>) -> Void)?

    init(device: MTLDevice, onFrame: @escaping (Frame) -> Void, onEnd: @escaping (String?) -> Void) {
        self.device = device
        self.onFrame = onFrame
        self.onEnd = onEnd
    }

    /// Connect to a helper socket; nil if nothing is listening.
    static func connect(path: String) -> Int32? {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let capacity = MemoryLayout.size(ofValue: addr.sun_path)
        withUnsafeMutablePointer(to: &addr.sun_path) {
            $0.withMemoryRebound(to: CChar.self, capacity: capacity) { _ = strncpy($0, path, capacity - 1) }
        }
        let result = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        if result != 0 { close(fd); return nil }
        return fd
    }

    func start(_ mode: EzcapRaw.Mode, frameRate: Double) {
        let thread = Thread { [self] in run(mode, frameRate: frameRate) }
        thread.qualityOfService = .userInteractive
        thread.name = "raw capture"
        thread.start()
    }

    /// Disconnecting tells the helper to stop and hand the card back.
    func stop() {
        lock.lock()
        stopped = true
        if fd >= 0 { Darwin.shutdown(fd, SHUT_RDWR) }
        let pending = pendingReply
        pendingReply = nil
        lock.unlock()
        pending?(.failure(EzcapError("Raw capture stopped.")))
    }

    private var isStopped: Bool {
        lock.lock()
        defer { lock.unlock() }
        return stopped
    }

    // MARK: - Card commands through the helper

    func transact(_ packet: [UInt8]) throws -> [UInt8] {
        let semaphore = DispatchSemaphore(value: 0)
        var result: Result<[UInt8], Error> = .failure(EzcapError("The helper didn't answer."))
        lock.lock()
        let socket = fd
        guard socket >= 0, !stopped, pendingReply == nil else {
            lock.unlock()
            throw EzcapError("Raw capture isn't running.")
        }
        pendingReply = { result = $0; semaphore.signal() }
        lock.unlock()

        let line = Array(EzcapRaw.commandRequest(packet).utf8)
        writeLock.lock()
        let written = write(socket, line, line.count)
        writeLock.unlock()
        if written != line.count {
            lock.lock()
            pendingReply = nil
            lock.unlock()
            throw EzcapError("Couldn't send the command to the helper.")
        }
        if semaphore.wait(timeout: .now() + 3) == .timedOut {
            lock.lock()
            pendingReply = nil
            lock.unlock()
            throw EzcapError("The helper didn't answer within 3 s.")
        }
        return try result.get()
    }

    // MARK: - Session

    private func run(_ mode: EzcapRaw.Mode, frameRate: Double) {
        // The background helper's socket first, then a one-off helper's. A
        // one-off helper may still be starting after the password prompt.
        var socketFD: Int32?
        for _ in 0..<100 where !isStopped {
            socketFD = Self.connect(path: EzcapRaw.daemonSocketPath) ?? Self.connect(path: EzcapRaw.socketPath)
            if socketFD != nil { break }
            Thread.sleep(forTimeInterval: 0.1)
        }
        guard let socketFD else {
            onEnd(isStopped ? nil : "Couldn't reach the capture helper.")
            return
        }
        lock.lock()
        fd = socketFD
        let cancelled = stopped
        lock.unlock()
        defer {
            lock.lock()
            fd = -1
            lock.unlock()
            close(socketFD)
        }
        if cancelled { onEnd(nil); return }

        let request = Array(EzcapRaw.startRequest(mode, frameRate: frameRate).utf8)
        writeLock.lock()
        let written = write(socketFD, request, request.count)
        writeLock.unlock()
        guard written == request.count else {
            onEnd("Couldn't talk to the capture helper.")
            return
        }
        log.info("Requested \(mode.formatName, privacy: .public) \(mode.width)x\(mode.height) @ \(frameRate)")

        var shared: MTLBuffer?
        var staging: MTLBuffer?
        var header = [UInt8](repeating: 0, count: EzcapRaw.headerSize)
        while !isStopped {
            guard readFully(socketFD, &header, header.count) else { break }
            if let reply = EzcapRaw.CommandReplyHeader(header) {
                var data = [UInt8](repeating: 0, count: reply.size)
                if reply.size > 0, !readFully(socketFD, &data, reply.size) { break }
                lock.lock()
                let pending = pendingReply
                pendingReply = nil
                lock.unlock()
                pending?(reply.result > 0 ? .success(data)
                         : .failure(EzcapError("The helper couldn't reach the card (\(reply.result)).")))
                continue
            }
            guard let h = EzcapRaw.FrameHeader(header) else { break }
            guard let format = EzcapRaw.PixelFormat(fourCC: h.fourCC) else {
                onEnd("The app can't show \(h.fourCC) frames.")
                return
            }
            let buffer: MTLBuffer
            let offset: Int
            if h.inSharedMemory {
                if shared == nil { shared = mapSharedMemory() }
                guard let shared else { onEnd("Couldn't map the helper's shared memory."); return }
                buffer = shared
                offset = h.slotOffset
            } else {
                if staging == nil || staging!.length < h.size {
                    staging = device.makeBuffer(length: h.size, options: .storageModeShared)
                }
                guard let staging, readFully(socketFD, staging.contents(), h.size) else { break }
                buffer = staging
                offset = 0
            }
            guard h.size >= format.frameBytes(width: h.width, height: h.height) else { continue }
            // Show only the newest frame: if more headers are waiting, this one
            // is late (and its shared-memory slot will be reused soon).
            var waiting: Int32 = 0
            if h.inSharedMemory, ioctl(socketFD, Self.fionread, &waiting) == 0, waiting >= EzcapRaw.headerSize {
                continue
            }
            onFrame(Frame(buffer: buffer, offset: offset, format: format, width: h.width, height: h.height,
                          size: h.size, sequence: h.sequence,
                          timestamp: CMTime(value: CMTimeValue(h.timestampNanos), timescale: 1_000_000_000)))
        }
        let pending: ((Result<[UInt8], Error>) -> Void)?
        lock.lock()
        pending = pendingReply
        pendingReply = nil
        lock.unlock()
        pending?(.failure(EzcapError("Raw capture ended.")))
        onEnd(isStopped ? nil : "The helper stopped sending video. Its log is in /Library/Logs/ezcap-mac-helper.log "
            + "or /tmp/ezcap-uvc.log.")
    }

    /// FIONREAD, _IOR('f', 127, int): a C macro Swift doesn't import.
    private static let fionread: UInt = 0x4004_667F

    private func readFully(_ fd: Int32, _ buffer: UnsafeMutableRawPointer, _ count: Int) -> Bool {
        var done = 0
        while done < count {
            let n = read(fd, buffer + done, count - done)
            if n > 0 { done += n } else if n < 0, errno == EINTR { continue } else { return false }
        }
        return true
    }

    private func readFully(_ fd: Int32, _ bytes: inout [UInt8], _ count: Int) -> Bool {
        bytes.withUnsafeMutableBytes { readFully(fd, $0.baseAddress!, count) }
    }

    /// The helper's frame ring as one Metal buffer, without copying.
    private func mapSharedMemory() -> MTLBuffer? {
        // shm_open is variadic, so Swift can't call it directly; without
        // O_CREAT the mode argument isn't read, so the two-argument form is safe.
        typealias ShmOpen = @convention(c) (UnsafePointer<CChar>, Int32) -> Int32
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "shm_open") else { return nil }
        let shmOpen = unsafeBitCast(symbol, to: ShmOpen.self)
        let fd = shmOpen(EzcapRaw.sharedMemoryName, O_RDWR)
        guard fd >= 0 else {
            log.error("shm_open failed: \(String(cString: strerror(errno)), privacy: .public)")
            return nil
        }
        defer { close(fd) }
        let length = EzcapRaw.sharedMemorySlots * EzcapRaw.sharedMemorySlotBytes
        guard let base = mmap(nil, length, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0), base != MAP_FAILED
        else { return nil }
        return device.makeBuffer(bytesNoCopy: base, length: length, options: .storageModeShared) { pointer, length in
            munmap(pointer, length)
        }
    }
}
