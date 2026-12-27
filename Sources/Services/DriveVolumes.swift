import DiskArbitration
import Foundation
import IOKit

struct DriveMount: Equatable {
    let path: String
    let writable: Bool
}

extension DriveSpace {
    init?(_ entry: statfs) {
        let blockSize = UInt64(entry.f_bsize)
        guard blockSize > 0, entry.f_blocks > 0, entry.f_bfree <= entry.f_blocks,
              entry.f_blocks <= UInt64(Int64.max) / blockSize else { return nil }
        self.init(used: Int64((entry.f_blocks - entry.f_bfree) * blockSize),
                  total: Int64(entry.f_blocks * blockSize))
    }
}

/// A directory the user saw on a mounted volume. Never substitute a configured target.
struct MountedFolder {
    let device: String
    let path: String
    let driveID: UInt64
    let mediaID: UInt64

    init?(_ disk: DiskInfo, drive: ExternalDrive?) {
        guard disk.isStateConfirmed, disk.hasConfirmedInformation, disk.isMounted, !disk.isTimeout,
              let drive, let volume = drive.volumes?.first(where: { $0.uuid == disk.uuid && $0.device == disk.device })
        else { return nil }
        self.init(volume: volume, path: disk.currentMount, driveID: drive.id)
    }

    init?(_ volume: DriveVolume, driveID: UInt64) {
        guard volume.mounted == true, let mount = volume.mount else { return nil }
        self.init(volume: volume, path: mount.path, driveID: driveID)
    }

    private init?(volume: DriveVolume, path: String, driveID: UInt64) {
        guard let mediaID = volume.mediaID, !volume.device.isEmpty,
              path.hasPrefix("/"), path != "/", !path.utf8.contains(0) else { return nil }
        self.mediaID = mediaID
        self.device = volume.device
        self.path = path
        self.driveID = driveID
    }

    // Check the kernel's cached mount table only on click, without walking the volume.
    func isCurrent(mounts: [String: DriveMount]? = DriveVolumes.mountSources()?.mounts,
                   connected: (UInt64) -> Bool = ExternalDriveQuery.isConnected) -> Bool {
        guard let current = mounts?["/dev/" + device], current.path.utf8.elementsEqual(path.utf8) else { return false }
        return connected(driveID) && (mediaID == driveID || connected(mediaID))
    }
}

struct DriveVolume: Identifiable, Equatable {
    let device: String
    let uuid: String?
    let name: String
    let kind: String?
    var format: VolumeFileSystem? { kind.flatMap(VolumeFileSystem.init(name:)) }
    var fileSystem: String? { format?.displayName ?? kind }
    let mounted: Bool?
    var mount: DriveMount?
    // System volumes still participate in whole-drive ejection and UUID checks.
    var isHidden = false
    var mediaID: UInt64?
    var id: String { device }
}

/// One background inventory pass. Never open a volume to read its name, identity or mount state.
struct DriveVolumes {
    private let session: DASession
    private let table: MountTable?

    init?() {
        guard let session = DASessionCreate(nil) else { return nil }
        self.session = session
        table = Self.mountSources()
    }

    func spaceByDevice(for volumes: [DriveVolume]?) -> [String: DriveSpace] {
        guard let table, let volumes else { return [:] }
        var result = [String: DriveSpace]()
        for volume in volumes where volume.mounted == true && !volume.isHidden {
            result[volume.device] = table.space[volume.device]
        }
        return result
    }

    func volumes(on media: io_service_t, deadline: DispatchTime) -> [DriveVolume]? {
        // A filesystem can occupy the whole medium. A synthesized APFS volume can
        // have a completely different BSD unit, so follow the service tree.
        var volumes: [String: DriveVolume] = [:]
        guard DispatchTime.now() < deadline else { return nil }
        var iterator: io_iterator_t = 0
        guard IORegistryEntryCreateIterator(media, kIOServicePlane, IOOptionBits(kIORegistryIterateRecursively),
                                            &iterator) == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(iterator) }
        do {
            if let whole = try volume(media, deadline: deadline) { volumes[whole.device] = whole }
            while true {
                guard DispatchTime.now() < deadline else { return nil }
                let child = IOIteratorNext(iterator)
                guard child != IO_OBJECT_NULL else { break }
                defer { IOObjectRelease(child) }
                if IOObjectConformsTo(child, "IOMedia") != 0, let volume = try volume(child, deadline: deadline) {
                    volumes[volume.device] = volume
                }
            }
        } catch {
            // Even one unreadable candidate could be a duplicate of a previously seen UUID.
            return nil
        }
        guard IOIteratorIsValid(iterator) != 0, DispatchTime.now() < deadline else { return nil }
        return volumes.values.sorted { $0.device.localizedStandardCompare($1.device) == .orderedAscending }
    }

    private func volume(_ media: io_service_t, deadline: DispatchTime) throws -> DriveVolume? {
        let apfs = IOObjectConformsTo(media, "AppleAPFSVolume") != 0
        guard IOObjectConformsTo(media, "AppleAPFSSnapshot") == 0,
              apfs || IOObjectConformsTo(media, "AppleAPFSMedia") == 0 else { return nil }
        var result = try Self.volume(apfs: apfs, mounts: table?.mounts, deadline: deadline, property: { key in
            IORegistryEntryCreateCFProperty(media, key as CFString, nil, 0)?.takeRetainedValue()
        }, read: {
            guard DispatchTime.now() < deadline, let disk = DADiskCreateFromIOMedia(nil, session, media),
                  DispatchTime.now() < deadline, let description = DADiskCopyDescription(disk) as? [CFString: Any],
                  DispatchTime.now() < deadline else { return nil }
            // Disk Arbitration resolves by BSD name. Reject a replacement after unplugging.
            let current = DADiskCopyIOMedia(disk)
            guard current != IO_OBJECT_NULL else { return nil }
            defer { IOObjectRelease(current) }
            return IOObjectIsEqualTo(media, current) != 0 ? description : nil
        })
        if result != nil {
            var id: UInt64 = 0
            guard IORegistryEntryGetRegistryEntryID(media, &id) == KERN_SUCCESS else { throw Failure.incomplete }
            result?.mediaID = id
        }
        return result
    }

    private enum Failure: Error { case incomplete }

    static func volume(apfs: Bool, mounts: [String: DriveMount]?, deadline: DispatchTime, property: (String) -> Any?,
                       read: () -> [CFString: Any]?) throws -> DriveVolume? {
        guard let leaf = property("Leaf") as? Bool else { throw Failure.incomplete }
        guard leaf else { return nil }
        var isHidden = false
        switch (property("Content") as? String)?.uppercased() {
        case "7C3457EF-0000-11AA-AA11-00306543ECAC", "EF57347C-0000-11AA-AA11-00306543ECAC": // APFS store/container
            return nil
        case "EFI", "C12A7328-F81F-11D2-BA4B-00A0C93EC93B", // EFI system partition
             "APPLE_BOOT", "426F6F74-0000-11AA-AA11-00306543ECAC", // Apple boot/recovery
             "DE94BBA4-06D1-4D40-A16A-BFD50179D6AC": // Windows recovery
            isHidden = true
        default: break
        }
        if apfs, let role = property("Role") {
            guard let roles = role as? [String] else { throw Failure.incomplete }
            if roles.contains(where: { !["data", "user", "backup", "none"].contains($0.lowercased()) }) {
                isHidden = true
            }
        }
        guard let device = property("BSD Name") as? String, !device.isEmpty,
              DispatchTime.now() < deadline, let description = read(), DispatchTime.now() < deadline,
              description[kDADiskDescriptionMediaBSDNameKey] as? String == device,
              description[kDADiskDescriptionMediaLeafKey] as? Bool == true,
              let mountable = description[kDADiskDescriptionVolumeMountableKey] as? Bool else { throw Failure.incomplete }
        guard mountable, description[kDADiskDescriptionVolumeNetworkKey] as? Bool != true,
              description[kDADiskDescriptionDeviceInternalKey] as? Bool != true else { return nil }
        let kind = description[kDADiskDescriptionVolumeKindKey] as? String
        let name = description[kDADiskDescriptionVolumeNameKey] as? String ?? ""
        let path = description[kDADiskDescriptionVolumePathKey]
        let mounted = mounts.flatMap { sources -> Bool? in
            // macFUSE can publish a source before Disk Arbitration has a path.
            if sources["/dev/" + device] != nil { return true }
            return path == nil ? false : nil
        }
        var uuid: String?
        if let value = description[kDADiskDescriptionVolumeUUIDKey],
           CFGetTypeID(value as CFTypeRef) == CFUUIDGetTypeID() {
            uuid = CFUUIDCreateString(nil, (value as! CFUUID)) as String
        }
        let volume = DriveVolume(device: device, uuid: uuid, name: name.isEmpty ? "未命名卷" : name,
                                 kind: kind, mounted: mounted, mount: mounts?["/dev/" + device], isHidden: isHidden)
        return volume.format == .apfs && !apfs ? nil : volume
    }

    // Usage can change between confirmation and ejection. Keep it out of DriveMount equality.
    struct MountTable {
        var mounts = [String: DriveMount]()
        var space = [String: DriveSpace]()

        mutating func record(_ entry: statfs) {
            let source = withUnsafeBytes(of: entry.f_mntfromname) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
            guard source.hasPrefix("/dev/disk") else { return }
            let path = withUnsafeBytes(of: entry.f_mntonname) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
            mounts[source] = DriveMount(path: path, writable: entry.f_flags & UInt32(MNT_RDONLY) == 0)
            space[String(source.dropFirst("/dev/".count))] = DriveSpace(entry)
        }
    }

    fileprivate static func mountSources() -> MountTable? {
        var buffer: UnsafeMutablePointer<statfs>?
        let count = getmntinfo_r_np(&buffer, MNT_NOWAIT)
        guard let buffer = buffer, count > 0 else { return nil }
        defer { free(buffer) }
        var result = MountTable()
        for entry in UnsafeBufferPointer(start: buffer, count: Int(count)) {
            result.record(entry)
        }
        return result
    }
}
