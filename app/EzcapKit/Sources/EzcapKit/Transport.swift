import Foundation
import IOKit
import IOKit.usb

/// Carries one AT packet to the card and returns its raw reply.
///
/// `IOKitTransport` talks to the card through macOS. While the ezcap-uvc
/// helper owns the card (raw capture), macOS can't reach it, and the app uses
/// a transport that relays packets through the helper instead.
public protocol EzcapTransport: AnyObject, Sendable {
    func transact(_ packet: [UInt8]) throws -> [UInt8]
}

/// The card through macOS: UVC class requests to its extension unit over
/// endpoint 0 with `DeviceRequestTO`. Needs no driver or entitlement and
/// works while macOS is streaming video from the card.
///
/// Every call blocks (a command can take up to about a second); use it off
/// the main thread.
public final class IOKitTransport: EzcapTransport, @unchecked Sendable {
    public typealias DeviceInterface = UnsafeMutablePointer<UnsafeMutablePointer<IOUSBDeviceInterface320>?>

    private let service: io_service_t
    private let device: DeviceInterface
    /// Every instance shares the card's one command mailbox.
    private static let lock = NSLock()
    private var opened = false
    private let videoControlInterface: UInt16
    private let unitID: UInt16

    /// The USB location ID, which AVFoundation puts in the top 32 bits of a
    /// UVC device's `uniqueID`.
    public let locationID: UInt32
    /// The raw configuration descriptor (formats, interfaces).
    public let configurationDescriptor: [UInt8]

    /// Whether any ezcap401 is connected.
    public static var isConnected: Bool {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, matching())
        defer { IOObjectRelease(service) }
        return service != 0
    }

    private static func matching() -> NSMutableDictionary {
        let match = IOServiceMatching("IOUSBHostDevice") as NSMutableDictionary
        match["idVendor"] = Ezcap.vendorID
        match["idProduct"] = Ezcap.productID
        return match
    }

    /// Find the card, optionally at a given USB location.
    public init(locationID wanted: UInt32? = nil) throws {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, Self.matching(), &iterator) == KERN_SUCCESS else {
            throw EzcapError("Couldn't search for USB devices.")
        }
        defer { IOObjectRelease(iterator) }
        var found: (io_service_t, UInt32)?
        while case let next = IOIteratorNext(iterator), next != 0 {
            let location = (IORegistryEntryCreateCFProperty(next, "locationID" as CFString, kCFAllocatorDefault, 0)?
                .takeRetainedValue() as? NSNumber)?.uint32Value ?? 0
            if found == nil, wanted == nil || wanted == location {
                found = (next, location)
            } else {
                IOObjectRelease(next)
            }
        }
        guard let (service, location) = found else {
            throw EzcapError("No ezcap401 (32ED:0401) found. Plug it straight into the Mac.")
        }
        self.service = service
        locationID = location
        do {
            device = try Self.deviceInterface(service)
        } catch {
            IOObjectRelease(service)
            throw error
        }
        do {
            configurationDescriptor = try Self.configuration(device)
            (videoControlInterface, unitID) = try Self.findExtensionUnit(configurationDescriptor)
        } catch {
            _ = device.pointee?.pointee.Release(device)
            IOObjectRelease(service)
            throw error
        }
    }

    deinit {
        if opened { _ = device.pointee?.pointee.USBDeviceClose(device) }
        _ = device.pointee?.pointee.Release(device)
        IOObjectRelease(service)
    }

    /// Where the card is on USB and how fast its link is, from the I/O
    /// registry. Works while another process owns the card.
    public struct RegistryInfo: Sendable, Equatable {
        public var linkSpeed: Int?
        public var behindHub: Bool
        public var locationID: UInt32
    }

    public static func registryInfo() -> RegistryInfo? {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, matching())
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }
        func number(_ key: String) -> NSNumber? {
            IORegistryEntryCreateCFProperty(service, key as CFString, kCFAllocatorDefault, 0)?
                .takeRetainedValue() as? NSNumber
        }
        var parent: io_registry_entry_t = 0
        var behindHub = false
        if IORegistryEntryGetParentEntry(service, "IOUSB", &parent) == KERN_SUCCESS {
            behindHub = IOObjectConformsTo(parent, "IOUSBHostDevice") != 0
            IOObjectRelease(parent)
        }
        return RegistryInfo(linkSpeed: number("UsbLinkSpeed")?.intValue, behindHub: behindHub,
                            locationID: number("locationID")?.uint32Value ?? 0)
    }

    /// The location ID in an AVFoundation UVC `uniqueID` such as
    /// "0x220000032ed0401", if it belongs to an ezcap401.
    public static func locationID(fromCaptureID id: String) -> UInt32? {
        guard id.hasPrefix("0x"), let value = UInt64(id.dropFirst(2), radix: 16),
            value & 0xFFFF_FFFF == UInt64(Ezcap.vendorID << 16 | Ezcap.productID)
        else { return nil }
        return UInt32(value >> 32)
    }

    /// The link speed macOS negotiated, in bit/s.
    public var linkSpeed: Int? {
        (IORegistryEntryCreateCFProperty(service, "UsbLinkSpeed" as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue() as? NSNumber)?.intValue
    }

    /// Whether anything sits between the card and the Mac's USB controller.
    public var isBehindHub: Bool {
        var parent: io_registry_entry_t = 0
        // In the IOUSB plane a directly connected device's parent is the controller.
        guard IORegistryEntryGetParentEntry(service, "IOUSB", &parent) == KERN_SUCCESS else { return false }
        defer { IOObjectRelease(parent) }
        return IOObjectConformsTo(parent, "IOUSBHostDevice") != 0
    }

    public func transact(_ packet: [UInt8]) throws -> [UInt8] {
        Self.lock.lock()
        defer { Self.lock.unlock() }
        // A reply left over from an interrupted command would be read as ours.
        if let stale = try? readLength(), stale > 0 { _ = try? read(Ezcap.dataSelector, count: stale) }

        try write(Ezcap.lengthSelector, Ezcap.le16(packet.count))
        try write(Ezcap.dataSelector, packet)
        var length = 0
        for _ in 0..<100 where length == 0 {  // up to about 1 s
            Thread.sleep(forTimeInterval: 0.01)
            length = try readLength()
        }
        guard length > 0 else { throw EzcapError("The card didn't reply.") }
        return try read(Ezcap.dataSelector, count: min(length, 1024))
    }

    private func readLength() throws -> Int {
        let b = try read(Ezcap.lengthSelector, count: 2)
        return b.count == 2 ? Int(b[0]) | Int(b[1]) << 8 : 0
    }

    private func read(_ selector: UInt8, count: Int) throws -> [UInt8] {
        var buffer = [UInt8](repeating: 0, count: count)
        let done = try request(type: 0xA1, request: 0x81, selector: selector, buffer: &buffer)  // GET_CUR
        return Array(buffer.prefix(done))
    }

    private func write(_ selector: UInt8, _ bytes: [UInt8]) throws {
        var buffer = bytes
        _ = try request(type: 0x21, request: 0x01, selector: selector, buffer: &buffer)  // SET_CUR
    }

    /// A UVC class request to the extension unit on the VideoControl interface.
    private func request(type: UInt8, request: UInt8, selector: UInt8, buffer: inout [UInt8]) throws -> Int {
        try buffer.withUnsafeMutableBytes { raw in
            var r = IOUSBDevRequestTO(
                bmRequestType: type, bRequest: request, wValue: UInt16(selector) << 8,
                wIndex: unitID << 8 | videoControlInterface, wLength: UInt16(raw.count),
                pData: raw.baseAddress, wLenDone: 0, noDataTimeout: 1000, completionTimeout: 2000)
            guard let dev = device.pointee?.pointee else { throw EzcapError("Lost the card's USB interface.") }
            var rc = dev.DeviceRequestTO(device, &r)
            if rc == kIOReturnNotOpen, !opened, dev.USBDeviceOpen(device) == kIOReturnSuccess {
                opened = true
                rc = dev.DeviceRequestTO(device, &r)
            }
            guard rc == kIOReturnSuccess else {
                throw EzcapError(String(format: "USB request to the card failed (0x%08x).", rc))
            }
            return Int(r.wLenDone)
        }
    }

    // MARK: - Setup

    private static func deviceInterface(_ service: io_service_t) throws -> DeviceInterface {
        // kIOUSBDeviceUserClientTypeID, kIOCFPlugInInterfaceID, kIOUSBDeviceInterfaceID320;
        // the C macros are not imported into Swift.
        let userClientType = CFUUIDGetConstantUUIDWithBytes(nil,
            0x9D, 0xC7, 0xB7, 0x80, 0x9E, 0xC0, 0x11, 0xD4, 0xA5, 0x4F, 0x00, 0x0A, 0x27, 0x05, 0x28, 0x61)
        let plugInInterface = CFUUIDGetConstantUUIDWithBytes(nil,
            0xC2, 0x44, 0xE8, 0x58, 0x10, 0x9C, 0x11, 0xD4, 0x91, 0xD4, 0x00, 0x50, 0xE4, 0xC6, 0x42, 0x6F)
        let deviceInterface320 = CFUUIDGetConstantUUIDWithBytes(nil,
            0x01, 0xA2, 0xD0, 0xE9, 0x42, 0xF6, 0x4A, 0x87, 0x8B, 0x8B, 0x77, 0x05, 0x7C, 0x8C, 0xE0, 0xCE)

        var plugIn: UnsafeMutablePointer<UnsafeMutablePointer<IOCFPlugInInterface>?>?
        var score: Int32 = 0
        let kr = IOCreatePlugInInterfaceForService(service, userClientType, plugInInterface, &plugIn, &score)
        guard kr == KERN_SUCCESS, let plugIn, let plugInFunctions = plugIn.pointee?.pointee else {
            throw EzcapError(String(format: "Couldn't open the card's USB interface (0x%08x). "
                + "Another program may have taken it over.", kr))
        }
        defer { _ = plugInFunctions.Release(plugIn) }

        var device: DeviceInterface?
        let hr = withUnsafeMutablePointer(to: &device) {
            $0.withMemoryRebound(to: LPVOID?.self, capacity: 1) {
                plugInFunctions.QueryInterface(plugIn, CFUUIDGetUUIDBytes(deviceInterface320), $0)
            }
        }
        guard hr == S_OK, let device else {
            throw EzcapError(String(format: "Couldn't get the card's USB device interface (0x%08x).", hr))
        }
        return device
    }

    private static func configuration(_ device: DeviceInterface) throws -> [UInt8] {
        var config: IOUSBConfigurationDescriptorPtr?
        guard let dev = device.pointee?.pointee,
            dev.GetConfigurationDescriptorPtr(device, 0, &config) == kIOReturnSuccess, let config
        else { throw EzcapError("Couldn't read the card's USB configuration.") }
        let total = Int(UInt16(littleEndian: config.pointee.wTotalLength))
        let p = UnsafeRawPointer(config).assumingMemoryBound(to: UInt8.self)
        return Array(UnsafeBufferPointer(start: p, count: total))
    }

    /// The VideoControl interface number and the Realtek extension unit's ID.
    static func findExtensionUnit(_ d: [UInt8]) throws -> (UInt16, UInt16) {
        var i = 0, interface = -1, isVideoControl = false
        while i + 2 <= d.count {
            let length = Int(d[i]), type = d[i + 1]
            guard length >= 2, i + length <= d.count else { break }
            if type == 0x04, length >= 9 {  // INTERFACE
                interface = Int(d[i + 2])
                isVideoControl = d[i + 5] == 0x0E && d[i + 6] == 0x01
            } else if type == 0x24, isVideoControl, length >= 24, d[i + 2] == 0x06,  // VC_EXTENSION_UNIT
                Array(d[i + 4..<i + 20]) == Ezcap.extensionUnitGUID
            {
                return (UInt16(interface), UInt16(d[i + 3]))
            }
            i += length
        }
        throw EzcapError("The card has no Realtek control unit {961073c7-49f7-44f2-ab42-e940405940c2}.")
    }
}
