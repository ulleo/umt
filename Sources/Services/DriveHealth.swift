import Foundation
import IOKit
import IOKit.storage.ata

struct DriveHealth: Equatable {
    enum Status: Equatable { case unknown, normal, warning }

    var status: Status = .unknown
    var temperature: Int?
    var hours: Int?
    var powerCycles: Int?
    var reallocatedSectors: Int?
    var pendingSectors: Int?
    var offlineUncorrectableSectors: Int?
    var interfaceCRCErrors: Int?
    var bytesRead: Int64?
    var bytesWritten: Int64?
    var model: String?
    var firmware: String?
    var rpm: Int?

    static let readTimeout: TimeInterval = 5

    /// Called on the discovery worker with a borrowed whole external IOMedia.
    /// Follow only its provider chain. Never enable SMART or start a self-test.
    static func read(media: io_service_t, deadline: DispatchTime = .now() + readTimeout) -> DriveHealth {
        guard IOObjectRetain(media) == KERN_SUCCESS else { return DriveHealth() }
        var entry = media
        defer { IOObjectRelease(entry) }
        while DispatchTime.now() < deadline {
            var parent: io_registry_entry_t = 0
            guard IORegistryEntryGetParentEntry(entry, kIOServicePlane, &parent) == KERN_SUCCESS else { break }
            IOObjectRelease(entry)
            entry = parent
            func supports(_ key: String) -> Bool {
                IORegistryEntryCreateCFProperty(entry, key as CFString, nil, 0)?.takeRetainedValue() as? Bool == true
            }
            // UUIDs from NVMeSMARTLibExternal.h and ATASMARTLib.h. The SDK's
            // CFUUIDGetConstantUUIDWithBytes macros aren't imported into Swift.
            if supports(kIOPropertyNVMeSMARTCapableKey) {
                return read(entry, deadline: deadline, client: "AA0FA6F9-C2D6-457F-B10B-59A13253292F",
                            interface: "CCD1DB19-FD9A-4DAF-BF95-12454B230AB6", using: readNVMe)
            }
            if supports(kIOPropertySMARTCapableKey) {
                return read(entry, deadline: deadline, client: "24514B7A-2804-11D6-8A02-003065704866",
                            interface: "08ABE21C-20D4-11D6-8DF6-0003935A76B2", using: readATA)
            }
        }
        return DriveHealth()
    }

    private static func read<Interface>(_ service: io_service_t, deadline: DispatchTime, client: String, interface: String,
                                        using readHealth: (UnsafeMutableRawPointer, Interface, DispatchTime) -> DriveHealth) -> DriveHealth {
        let pluginID = CFUUIDCreateFromString(nil, "C244E858-109C-11D4-91D4-0050E4C6426F" as CFString)
        let clientID = CFUUIDCreateFromString(nil, client as CFString)
        let interfaceID = CFUUIDCreateFromString(nil, interface as CFString)
        var plugin: UnsafeMutablePointer<UnsafeMutablePointer<IOCFPlugInInterface>?>?
        var score: Int32 = 0
        guard DispatchTime.now() < deadline,
              IOCreatePlugInInterfaceForService(service, clientID, pluginID, &plugin, &score) == KERN_SUCCESS,
              let plugin else { return DriveHealth() }
        defer { IODestroyPlugInInterface(plugin) }
        var handle: UnsafeMutableRawPointer?
        guard DispatchTime.now() < deadline,
              plugin.pointee?.pointee.QueryInterface?(plugin, CFUUIDGetUUIDBytes(interfaceID), &handle) == 0,
              let handle, let api = handle.assumingMemoryBound(to: UnsafeMutablePointer<Interface>?.self).pointee
        else { return DriveHealth() }
        return readHealth(handle, api.pointee, deadline)
    }

    private static func readATA(_ handle: UnsafeMutableRawPointer, _ api: IOATASMARTInterface, deadline: DispatchTime) -> DriveHealth {
        defer { _ = api.Release?(handle) }
        var health = DriveHealth()
        var identify = [UInt8](repeating: 0, count: 512)
        var length: UInt32 = 0
        let identified = read(before: deadline, api.GetATAIdentifyData?(handle, &identify, 512, &length))
        guard !disconnected(identified) else { return health }
        if identified == kIOReturnSuccess, length == 512 {
            health.applyATAIdentify(identify)
        }
        var exceeded: DarwinBoolean = false
        let result = read(before: deadline, api.SMARTReturnStatus?(handle, &exceeded))
        guard !disconnected(result) else { return health }
        if result == kIOReturnSuccess {
            health.status = exceeded.boolValue ? .warning : .normal
        }
        var data = ATASMARTData()
        if read(before: deadline, api.SMARTReadData?(handle, &data)) == kIOReturnSuccess {
            health.applyATAAttributes(withUnsafeBytes(of: data) { Array($0) })
        }
        return health
    }

    // A synchronous driver call cannot be interrupted. Stop before issuing the
    // next command and discard any result that arrived after the scan deadline.
    static func read(before deadline: DispatchTime, _ command: @autoclosure () -> IOReturn?) -> IOReturn {
        guard DispatchTime.now() < deadline else { return kIOReturnTimeout }
        let result = command() ?? kIOReturnUnsupported
        return DispatchTime.now() < deadline ? result : kIOReturnTimeout
    }

    private static func disconnected(_ result: IOReturn) -> Bool {
        result == kIOReturnTimeout || result == kIOReturnOffline || result == kIOReturnNoDevice
    }

    private static func readNVMe(_ handle: UnsafeMutableRawPointer, _ api: IONVMeSMARTInterface, deadline: DispatchTime) -> DriveHealth {
        defer { _ = api.Release?(handle) }
        var data = NVMeSMARTData()
        let result = read(before: deadline, api.SMARTReadData?(handle, &data))
        guard !disconnected(result) else { return DriveHealth() }
        var health = result == kIOReturnSuccess ? nvme(data) : DriveHealth()
        var controller = NVMeIdentifyControllerStruct()
        if read(before: deadline, api.GetIdentifyData?(handle, &controller, 0)) == kIOReturnSuccess {
            health.model = withUnsafeBytes(of: controller.MODEL_NUMBER) { text(Array($0)) }
            health.firmware = withUnsafeBytes(of: controller.FW_REVISION) { text(Array($0)) }
        }
        return health
    }
}

extension DriveHealth {
    private static func text(_ bytes: [UInt8]) -> String? {
        let value = bytes.prefix { $0 != 0 }
        guard value.allSatisfy({ (32...126).contains($0) }) else { return nil }
        let string = String(decoding: value, as: UTF8.self).trimmingCharacters(in: .whitespaces)
        return string.isEmpty ? nil : string
    }

    mutating func applyATAIdentify(_ bytes: [UInt8]) {
        guard bytes.count == 512,
              bytes[510] != kChecksumValidCookie || bytes.reduce(0, &+) == 0 else { return }
        // ATA strings place the first character in the high byte of each word.
        func string(word: Int, length: Int) -> String? {
            Self.text((0..<length).map { bytes[2 * word + ($0 ^ 1)] })
        }
        model = string(word: kATAIdentifyModelNumber, length: kSizeOfATAModelString)
        firmware = string(word: kATAIdentifyFirmwareRevision, length: kSizeOfATARevisionString)
        // IDENTIFY word 217 reserves 0, 1 (non-rotating), 2...1024 and 0xffff.
        let rate = Int(bytes[434]) | Int(bytes[435]) << 8
        if (1025...65534).contains(rate) { rpm = rate }
    }

    mutating func applyATAAttributes(_ bytes: [UInt8]) {
        guard bytes.count == 512, bytes.reduce(0, &+) == 0 else { return }
        // Conventional ATA vendor table: two revision bytes and 30 12-byte
        // records. Only use raw values, never normalized health scores.
        for index in stride(from: 2, to: 362, by: 12) {
            let raw = bytes[(index + 5)..<(index + 11)]
            guard !raw.allSatisfy({ $0 == 255 }) else { continue }
            let count = raw.reversed().reduce(0) { ($0 << 8) | Int($1) }
            switch bytes[index] {
            case 5 where rpm != nil:
                // Some devices pack unrelated values above the low 16 bits.
                if UInt16(exactly: count) != nil { reallocatedSectors = count }
            case 9:
                // Some drives pack vendor-specific timing into the upper bytes.
                let value = count & 0x00ff_ffff
                if value < 1_000_000 { hours = value }
            case 12:
                powerCycles = count
            case 190, 194:
                let celsius = Int(bytes[index + 5])
                if (1...120).contains(celsius), bytes[index] == 194 || (rpm != nil && temperature == nil) {
                    temperature = celsius
                }
            case 197 where rpm != nil:
                // SSDs can assign unrelated meanings to this vendor attribute.
                pendingSectors = count
            case 198 where rpm != nil:
                offlineUncorrectableSectors = count
            case 199 where rpm != nil:
                interfaceCRCErrors = count
            // ATA 241 and 242 have no consistent unit across vendors.
            default: break
            }
        }
    }

    static func nvme(_ data: NVMeSMARTData) -> DriveHealth {
        guard withUnsafeBytes(of: data, { bytes in
            !bytes.allSatisfy { $0 == 0 } && !bytes.allSatisfy { $0 == 255 }
        }) else { return DriveHealth() }
        func counter(_ words: (UInt64, UInt64)) -> Int? {
            words.1 == 0 ? Int(exactly: UInt64(littleEndian: words.0)) : nil
        }
        func byteCount(_ words: (UInt64, UInt64)) -> Int64? {
            // NVMe reports thousands of 512-byte units, rounded up. Zero means unreported.
            guard let units = counter(words), units > 0 else { return nil }
            let (bytes, overflow) = Int64(units).multipliedReportingOverflow(by: 512_000)
            return overflow ? nil : bytes
        }
        let celsius = Int(UInt16(littleEndian: data.TEMPERATURE)) - 273
        return DriveHealth(status: data.CRITICAL_WARNING == 0 ? .normal : .warning,
                           temperature: (-40...120).contains(celsius) ? celsius : nil,
                           hours: counter(data.POWER_ON_HOURS), powerCycles: counter(data.POWER_CYCLES),
                           bytesRead: byteCount(data.DATA_UNITS_READ), bytesWritten: byteCount(data.DATA_UNITS_WRITTEN))
    }
}
