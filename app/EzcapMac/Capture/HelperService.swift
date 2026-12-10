import AppKit
import EzcapKit
import Foundation
import Observation
import ServiceManagement
import os

private let log = Logger(subsystem: "com.alex0com.ezcap-mac", category: "helper")

/// The root helper that captures the card with libusb (ezcap-uvc).
///
/// Preferred: a background helper registered once with SMAppService. launchd
/// starts it when the app connects, so there's no password prompt. Until
/// it's approved in System Settings, the app can start a one-off helper with
/// an administrator prompt instead.
@MainActor
@Observable
final class HelperService {
    static let plistName = "com.alex0com.ezcap-mac.helper.plist"

    enum State: Equatable {
        case enabled, needsApproval, notRegistered, unavailable

        var label: String {
            switch self {
            case .enabled: "Installed. Raw capture starts without a password."
            case .needsApproval: "Waiting for approval in System Settings › General › Login Items & Extensions."
            case .notRegistered: "Not installed. Raw capture asks for an administrator password each time."
            case .unavailable: "Not available in this copy of the app."
            }
        }
    }

    private(set) var state: State = .notRegistered
    var lastError: String?

    private var service: SMAppService { SMAppService.daemon(plistName: Self.plistName) }

    func refresh() {
        state = switch service.status {
        case .enabled: .enabled
        case .requiresApproval: .needsApproval
        case .notRegistered: .notRegistered
        case .notFound: .unavailable
        @unknown default: .unavailable
        }
    }

    func install() {
        do {
            try service.register()
            lastError = nil
        } catch {
            lastError = error.localizedDescription
            log.error("Registering the helper failed: \(error.localizedDescription, privacy: .public)")
        }
        refresh()
        if state == .needsApproval { SMAppService.openSystemSettingsLoginItems() }
    }

    func uninstall() {
        do {
            try service.unregister()
            lastError = nil
        } catch {
            lastError = error.localizedDescription
        }
        refresh()
    }

    func openSettings() { SMAppService.openSystemSettingsLoginItems() }

    /// The helper next to the app's executable.
    nonisolated static var helperPath: String? {
        guard let path = Bundle.main.executableURL?.deletingLastPathComponent().appendingPathComponent("ezcap-uvc").path,
            FileManager.default.isExecutableFile(atPath: path)
        else { return nil }
        return path
    }

    /// Make sure some helper is listening, starting a one-off one with an
    /// administrator prompt if the background helper isn't installed.
    /// Returns an error message, or nil when a helper should be reachable.
    func ensureRunning() -> String? {
        refresh()
        if state == .enabled { return nil }  // launchd starts it on connect
        if let fd = RawClient.connect(path: EzcapRaw.socketPath) {
            close(fd)  // a one-off helper is already up; it ignores this empty connection
            return nil
        }
        guard let helper = Self.helperPath else { return "The ezcap-uvc helper is missing from the app." }
        func quoted(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }
        let shell = "\(quoted(helper)) serve \(quoted(EzcapRaw.socketPath)) --idle 20 --owner \(getuid())"
            + " >/dev/null 2>>/tmp/ezcap-uvc.log &"
        let escaped = shell.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = ["-e", "do shell script \"\(escaped)\" with administrator privileges"]
        let errors = Pipe()
        process.standardError = errors
        do {
            try process.run()
            process.waitUntilExit()
        } catch {
            return "Couldn't ask for the administrator password: \(error.localizedDescription)"
        }
        guard process.terminationStatus == 0 else {
            let text = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            return text.contains("-128") ? "Cancelled." : "The helper wasn't started. \(text)"
        }
        return nil
    }
}
