import EzcapKit
import Foundation

/// Runs every card command on one serial queue, so multi-command operations
/// (EDID transfers) never interleave, and picks the route to the card:
/// through macOS normally, through the capture helper while it owns the card.
final class CardService: @unchecked Sendable {
    static let shared = CardService()

    private let queue = DispatchQueue(label: "ezcap-mac.card", qos: .userInitiated)
    private let lock = NSLock()
    private var relay: EzcapTransport?
    private var direct: IOKitTransport?

    /// Route commands through the capture helper (nil: back to macOS).
    func setRelay(_ transport: EzcapTransport?) {
        lock.lock()
        relay = transport
        direct = nil
        lock.unlock()
    }

    var isRelayed: Bool {
        lock.lock()
        defer { lock.unlock() }
        return relay != nil
    }

    /// Run `work` on the card queue.
    func run<T: Sendable>(_ work: @escaping @Sendable (EzcapCard) throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                do {
                    let card = EzcapCard(transport: try self.transport())
                    continuation.resume(returning: try work(card))
                } catch {
                    self.lock.lock()
                    self.direct = nil  // the card may have gone; find it again next time
                    self.lock.unlock()
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    /// The configuration descriptor, read through macOS (not possible while
    /// the helper owns the card).
    func configurationDescriptor() async throws -> [UInt8] {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                do {
                    continuation.resume(returning: try IOKitTransport().configurationDescriptor)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private func transport() throws -> EzcapTransport {
        lock.lock()
        defer { lock.unlock() }
        if let relay { return relay }
        if let direct { return direct }
        let transport = try IOKitTransport()
        direct = transport
        return transport
    }
}
