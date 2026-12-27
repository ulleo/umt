import DiskArbitration
import Foundation
import IOKit

/// Reads IORegistry properties only. Keep this independent of the mount/authorization inventory.
enum ExternalDriveQuery {
    enum Failure: Error { case unreadable }

    static func scan(deadline: DispatchTime) throws -> [ExternalDrive] {
        guard let matching = IOServiceMatching("IOMedia") else { throw Failure.unreadable }
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator) == KERN_SUCCESS else {
            throw Failure.unreadable
        }
        defer { IOObjectRelease(iterator) }
        let volumes = DriveVolumes()
        var drives: [ExternalDrive] = []
        while let media = RegistryEntry(IOIteratorNext(iterator)) {
            guard DispatchTime.now() < deadline else { throw Failure.unreadable }
            guard let (provider, bus) = externalStorage(of: media),
                  let id = media.id, let bsd = media.property("BSD Name") as? String,
                  let bytes = media.property("Size") as? Int64, bytes > 0 else { continue }

            let characteristics = provider.property("Device Characteristics") as? [String: Any]
            let medium = characteristics?["Medium Type"] as? String
            let nvme = provider.property("NVMe SMART Capable") as? Bool == true
            let solidState: Bool? = medium == "Solid State" || nvme ? true : medium == "Rotational" ? false : nil
            let product = (characteristics?["Product Name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            var connection = bus
            let usb = bus == "USB" ? usbConnection(provider, label: &connection) : nil
            let members = volumes?.volumes(on: media.object, deadline: deadline)
            drives.append(ExternalDrive(id: id, device: bsd, product: product.isEmpty ? bsd : product,
                                        size: bytes, solidState: solidState, connection: connection, usb: usb,
                                        volumes: members, spaceByDevice: volumes?.spaceByDevice(for: members) ?? [:]))
        }
        guard IOIteratorIsValid(iterator) != 0 else { throw Failure.unreadable }
        return drives.sorted { $0.device.localizedStandardCompare($1.device) == .orderedAscending }
    }

    static func isExternal(bus: String, location: String?) -> Bool {
        location == "External" && !bus.isEmpty && !["Virtual Interface", "Disk Image", "File", "Virtual"].contains(bus)
    }

    private static func externalStorage(of media: RegistryEntry) -> (RegistryEntry, String)? {
        guard media.property("Whole") as? Bool == true,
              let driver = media.parent, driver.conforms("IOBlockStorageDriver"),
              let provider = driver.parent, provider.conforms("IOBlockStorageDevice"),
              let transport = provider.property("Protocol Characteristics") as? [String: Any],
              let bus = transport["Physical Interconnect"] as? String,
              isExternal(bus: bus, location: transport["Physical Interconnect Location"] as? String) else { return nil }
        return (provider, bus)
    }

    private static func media(id: UInt64) -> RegistryEntry? {
        guard let match = IORegistryEntryIDMatching(id),
              let media = RegistryEntry(IOServiceGetMatchingService(kIOMainPortDefault, match)),
              media.conforms("IOMedia"), media.id == id else { return nil }
        return media
    }

    static func isConnected(id: UInt64) -> Bool { media(id: id) != nil }

    private static func externalMedia(_ drive: ExternalDrive) -> RegistryEntry? {
        guard let media = media(id: drive.id), externalStorage(of: media) != nil,
              media.property("BSD Name") as? String == drive.device else { return nil }
        return media
    }

    static func currentVolumes(on drive: ExternalDrive, deadline: DispatchTime) -> [DriveVolume]? {
        guard let media = externalMedia(drive) else { return nil }
        return DriveVolumes()?.volumes(on: media.object, deadline: deadline)
    }

    // Disk Arbitration resolves BSD names. Check its result against the original
    // attachment on both sides of the unmount, even if diskN has been reused.
    static func wholeDisk(_ drive: ExternalDrive, session: DASession) -> DADisk? {
        guard let media = externalMedia(drive) else { return nil }
        return disk(media, device: drive.device, session: session)
    }

    static func volumeDisk(_ volume: DriveVolume, session: DASession) -> DADisk? {
        guard let id = volume.mediaID, let media = media(id: id),
              media.property("BSD Name") as? String == volume.device else { return nil }
        return disk(media, device: volume.device, session: session)
    }

    private static func disk(_ media: RegistryEntry, device: String, session: DASession) -> DADisk? {
        guard let disk = DADiskCreateFromIOMedia(nil, session, media.object),
              let bsd = DADiskGetBSDName(disk), String(cString: bsd) == device,
              let current = RegistryEntry(DADiskCopyIOMedia(disk)),
              IOObjectIsEqualTo(media.object, current.object) != 0 else { return nil }
        return disk
    }

    static func health(id: UInt64, deadline: DispatchTime) -> DriveHealth {
        guard let media = media(id: id) else { return DriveHealth() }
        return DriveHealth.read(media: media.object, deadline: deadline)
    }

    private static func usbConnection(_ provider: RegistryEntry, label: inout String) -> USBStorageConnection? {
        var ancestor = provider.parent
        var uas = false
        while let node = ancestor, !node.conforms("IOUSBHostDevice") {
            if node.conforms("IOUSBMassStorageUASDriver") { uas = true }
            ancestor = node.parent
        }
        guard let bridge = ancestor, let id = bridge.id else { return nil }
        label = bridge.usbLink ?? label
        if uas { label += " · UASP" }
        let vendor = bridge.text("USB Vendor Name")
        let product = bridge.text("USB Product Name")
        let title = [vendor, product].filter { !$0.isEmpty }.joined(separator: " ")
        let name = title.isEmpty ? "USB 存储设备" : title
        if let port = bridge.parent, let hub = port.parent, let device = hub.parent,
           device.conforms("IOUSBHostDevice"), let hubID = device.id,
           let enclosure = USBStorageConnection.enclosureName(vendor: vendor, product: product,
                                                              hubVendor: device.text("USB Vendor Name"),
                                                              hubName: device.text("USB Product Name")) {
            return USBStorageConnection(bridgeID: id, name: enclosure, hubID: hubID,
                                        port: port.number, ports: hub.hubPorts, enclosureLink: device.usbLink)
        }
        return USBStorageConnection(bridgeID: id, name: name, hubID: nil, port: nil, ports: nil,
                                    enclosureLink: bridge.usbLink)
    }
}

/// Takes ownership of one reference from an iterator, parent lookup, or matching service.
private final class RegistryEntry {
    let object: io_object_t
    init?(_ object: io_object_t) {
        guard object != IO_OBJECT_NULL else { return nil }
        self.object = object
    }
    deinit { IOObjectRelease(object) }

    var id: UInt64? {
        var value: UInt64 = 0
        return IORegistryEntryGetRegistryEntryID(object, &value) == KERN_SUCCESS ? value : nil
    }

    var parent: RegistryEntry? {
        var parent: io_registry_entry_t = 0
        guard IORegistryEntryGetParentEntry(object, kIOServicePlane, &parent) == KERN_SUCCESS else { return nil }
        return RegistryEntry(parent)
    }

    func conforms(_ name: String) -> Bool { IOObjectConformsTo(object, name) != 0 }

    func property(_ key: String) -> Any? {
        IORegistryEntryCreateCFProperty(object, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
    }

    func text(_ key: String) -> String {
        (property(key) as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    var usbLink: String? {
        guard let speed = property("USBSpeed") as? Int else { return nil }
        return [3: "USB 480 Mbps", 4: "USB 5 Gbps", 5: "USB 10 Gbps", 6: "USB 20 Gbps"][speed]
    }

    var number: Int? {
        guard let data = property("port") as? Data, data.count == 4 else { return nil }
        let n = data.reversed().reduce(0) { $0 << 8 | Int($1) }
        return (1...255).contains(n) ? n : nil
    }

    var hubPorts: [Int: Bool]? {
        var iterator: io_iterator_t = 0
        guard IORegistryEntryGetChildIterator(object, kIOServicePlane, &iterator) == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(iterator) }
        var result: [Int: Bool] = [:]
        while let child = RegistryEntry(IOIteratorNext(iterator)) {
            guard let port = child.number, result[port] == nil,
                  let status = child.property("port-status") as? Int else { return nil }
            // IOUSBHostFamilyDefinitions.h, kIOUSBHostPortStatusConnectedSpeedMask.
            result[port] = (status >> 8) & 7 != 0
        }
        return IOIteratorIsValid(iterator) != 0 ? result : nil
    }
}
