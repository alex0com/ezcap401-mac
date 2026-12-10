@preconcurrency import AVFoundation
import EzcapKit
import Foundation
import Observation

/// The live preview: where frames come from, the stats, and the camera feed.
@MainActor
@Observable
final class CaptureModel {
    enum Source: Equatable {
        case off
        /// Through macOS (what other apps get).
        case mac(MacFormat)
        /// Through the helper, at the card's full rate.
        case raw(EzcapRaw.Mode, Double)

        var label: String {
            switch self {
            case .off: "Off"
            case .mac(let f): "macOS · \(f.label)"
            case .raw(let m, let rate): "Raw · \(m.formatName) \(m.sizeLabel) at \(MacFormat.rateLabel(rate)) fps"
            }
        }
    }

    struct Measurement: Identifiable {
        let id = UUID()
        let label: String
        let fps: Double
        let megabytesPerSecond: Double
        let expectedFPS: Double
    }

    let pipeline: VideoPipeline?
    let helper = HelperService()
    let camera = CameraInstaller()
    private let feeder = CameraFeeder()

    private(set) var source: Source = .off
    var status = ""
    var stats = VideoPipeline.Stats()
    var fps = 0.0
    var megabytesPerSecond = 0.0
    var measurements: [Measurement] = []
    var measuring: String?

    /// Send the preview to the "ezcap401 (raw)" camera.
    var feedCamera = UserDefaults.standard.bool(forKey: "feedCamera") {
        didSet {
            UserDefaults.standard.set(feedCamera, forKey: "feedCamera")
            updateCameraFeed()
        }
    }

    private var raw: RawClient?
    private var rawToken: UUID?
    private var mac: MacCapture?
    private var statsTimer: Timer?
    private var lastStats: (time: TimeInterval, frames: Int, bytes: Int)?

    init() {
        pipeline = try? VideoPipeline()
        if pipeline == nil { status = "Metal isn't available, so there's no preview." }
        helper.refresh()
        statsTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.updateStats() }
        }
    }

    // MARK: - Sources

    func startRaw(_ mode: EzcapRaw.Mode, rate: Double) {
        guard let pipeline else { return }
        stop()
        if let error = helper.ensureRunning() {
            status = "Raw capture: \(error)"
            return
        }
        source = .raw(mode, rate)
        status = "Starting raw capture… the card is taken from macOS for a moment."
        pipeline.resetStats()
        let token = UUID()
        let client = RawClient(device: pipeline.device, onFrame: { frame in pipeline.process(frame) },
                               onEnd: { [weak self] message in
                                   Task { @MainActor in self?.rawEnded(token, message) }
                               })
        raw = client
        rawToken = token
        CardService.shared.setRelay(client)
        client.start(mode, frameRate: rate)
        updateCameraFeed()
    }

    func startMac(_ format: MacFormat? = nil, input: EzcapInputSignal?) {
        guard let pipeline else { return }
        stop()
        guard let device = MacCapture.cardDevice() else {
            status = "macOS doesn't see the card right now. If raw capture just stopped, wait a few seconds."
            return
        }
        guard let chosen = format ?? MacFormat.automatic(for: device, input: input) else {
            status = "The card offers no formats."
            return
        }
        pipeline.resetStats()
        let capture = MacCapture { frame, time in pipeline.process(frame, timestamp: time) }
        mac = capture
        source = .mac(chosen)
        status = ""
        capture.start(device: device, format: chosen) { [weak self] error in
            guard let error else { return }
            Task { @MainActor in self?.status = "macOS capture failed: \(error.localizedDescription)" }
        }
        updateCameraFeed()
    }

    func stop() {
        raw?.stop()
        raw = nil
        rawToken = nil
        CardService.shared.setRelay(nil)
        mac?.stop()
        mac = nil
        source = .off
        updateCameraFeed()
    }

    private func rawEnded(_ token: UUID, _ message: String?) {
        guard token == rawToken else { return }
        raw = nil
        rawToken = nil
        CardService.shared.setRelay(nil)
        source = .off
        if let message { status = message }
        updateCameraFeed()
    }

    var macFormats: [MacFormat] {
        MacCapture.cardDevice().map(MacFormat.all) ?? []
    }

    // MARK: - Virtual camera

    private func updateCameraFeed() {
        guard let pipeline else { return }
        if feedCamera, source != .off, feeder.connect() {
            let feeder = self.feeder
            pipeline.onOutput = { buffer, time in feeder.send(buffer, time: time) }
        } else {
            pipeline.onOutput = nil
            feeder.disconnect()
        }
    }

    // MARK: - Stats

    private func updateStats() {
        guard let pipeline else { return }
        let s = pipeline.stats
        stats = s
        let now = ProcessInfo.processInfo.systemUptime
        if let last = lastStats, now > last.time {
            fps = Double(s.frames - last.frames) / (now - last.time)
            megabytesPerSecond = Double(s.bytes - last.bytes) / (now - last.time) / 1e6
        }
        lastStats = (now, s.frames, s.bytes)
        if source == .off { fps = 0; megabytesPerSecond = 0 }
        if case .raw = source, s.frames > 0, status.hasPrefix("Starting") { status = "" }
    }

    // MARK: - Speed test

    /// Capture `mode` through the helper for `seconds` and report what
    /// actually arrives. Stops the preview while it runs.
    func measure(_ mode: EzcapRaw.Mode, rate: Double, seconds: Double = 5) async {
        guard let pipeline else { return }
        stop()
        if let error = helper.ensureRunning() {
            status = "Speed test: \(error)"
            return
        }
        let label = "\(mode.formatName) \(mode.sizeLabel) at \(MacFormat.rateLabel(rate)) fps"
        measuring = label
        defer { measuring = nil }
        final class Counter: @unchecked Sendable {
            let lock = NSLock()
            var frames = 0, bytes = 0, first: Double?
            var ended: String?
        }
        let counter = Counter()
        let client = RawClient(device: pipeline.device, onFrame: { frame in
            counter.lock.lock()
            if counter.first == nil { counter.first = CACurrentMediaTime() }
            counter.frames += 1
            counter.bytes += frame.size
            counter.lock.unlock()
        }, onEnd: { message in
            counter.lock.lock()
            counter.ended = message
            counter.lock.unlock()
        })
        client.start(mode, frameRate: rate)
        // Allow up to 10 s for the card to switch to the mode, then skip the
        // first second (the card settles), then count.
        var started = false
        for _ in 0..<100 {
            try? await Task.sleep(for: .milliseconds(100))
            counter.lock.lock()
            started = counter.first != nil
            let ended = counter.ended
            counter.lock.unlock()
            if started || ended != nil { break }
        }
        guard started else {
            client.stop()
            counter.lock.lock()
            status = "Speed test: \(counter.ended ?? "no video arrived. Is the HDMI source on?")"
            counter.lock.unlock()
            return
        }
        try? await Task.sleep(for: .seconds(1))
        counter.lock.lock()
        let startFrames = counter.frames, startBytes = counter.bytes
        counter.lock.unlock()
        let t0 = CACurrentMediaTime()
        try? await Task.sleep(for: .seconds(seconds))
        counter.lock.lock()
        let frames = counter.frames - startFrames, bytes = counter.bytes - startBytes
        counter.lock.unlock()
        let elapsed = CACurrentMediaTime() - t0
        client.stop()
        measurements.insert(Measurement(label: label, fps: Double(frames) / elapsed,
                                        megabytesPerSecond: Double(bytes) / elapsed / 1e6,
                                        expectedFPS: mode.deliveredRate(rate)), at: 0)
    }
}
