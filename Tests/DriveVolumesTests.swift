import DiskArbitration
import Foundation

@main
struct DriveVolumesTests {
    static func main() {
        let uuid = "12345678-1234-1234-1234-123456789ABC"
        var description: [CFString: Any] = [
            kDADiskDescriptionMediaBSDNameKey: "disk50",
            kDADiskDescriptionMediaWholeKey: true,
            kDADiskDescriptionMediaLeafKey: true,
            kDADiskDescriptionVolumeMountableKey: true,
            kDADiskDescriptionMediaUUIDKey: CFUUIDCreate(nil)!,
            kDADiskDescriptionVolumeUUIDKey: CFUUIDCreateFromString(nil, uuid as CFString)!,
            kDADiskDescriptionVolumeNameKey: "Archive",
            kDADiskDescriptionVolumeKindKey: "ntfs"
        ]
        var properties: [String: Any] = ["Leaf": true, "BSD Name": "disk50"]
        var reads = 0
        func read(apfs: Bool = false, mounts: [String: DriveMount]? = [:]) -> DriveVolume? {
            try! DriveVolumes.volume(apfs: apfs, mounts: mounts, deadline: .distantFuture,
                                     property: { properties[$0] }, read: { reads += 1; return description })
        }
        func expectIncomplete(_ raw: [CFString: Any]?, apfs: Bool = false, deadline: DispatchTime = .distantFuture) {
            do {
                _ = try DriveVolumes.volume(apfs: apfs, mounts: [:], deadline: deadline,
                                            property: { properties[$0] }, read: { reads += 1; return raw })
                fatalError("An unreadable candidate must invalidate the inventory")
            } catch {}
        }

        expectIncomplete(description, deadline: .now())
        precondition(reads == 0, "Never start a Disk Arbitration request past the deadline")
        expectIncomplete(nil)
        expectIncomplete([:])
        properties["BSD Name"] = "disk51"
        expectIncomplete(description)
        properties["BSD Name"] = "disk50"
        description[kDADiskDescriptionMediaLeafKey] = false
        expectIncomplete(description)
        description[kDADiskDescriptionMediaLeafKey] = true
        let mount = DriveMount(path: "/Volumes/Archive", writable: false)
        let archive = read(mounts: ["/dev/disk50": mount])
        precondition(archive == DriveVolume(device: "disk50", uuid: uuid, name: "Archive",
                                           kind: "ntfs", mounted: true, mount: mount),
                     "A whole medium can hold a volume. A macFUSE mount need not have a DA path.")
        precondition(archive?.format == .ntfs && archive?.fileSystem == "NTFS")
        testMountTable { read(mounts: $0)! }
        testMountedFolders(archive!)
        precondition(read(mounts: ["/dev/disk50s1": mount])?.mounted == false)
        precondition(read(mounts: nil)!.mounted == nil)
        description[kDADiskDescriptionVolumePathKey] = URL(string: "file:///Volumes/Archive")!
        precondition(read()!.mounted == nil, "Conflicting mount state must remain unconfirmed")
        description[kDADiskDescriptionVolumePathKey] = nil
        description[kDADiskDescriptionMediaWholeKey] = false
        properties["BSD Name"] = "disk50s1"
        description[kDADiskDescriptionMediaBSDNameKey] = "disk50s1"
        description[kDADiskDescriptionVolumeNameKey] = ""
        description[kDADiskDescriptionVolumeUUIDKey] = nil
        description[kDADiskDescriptionVolumeKindKey] = "exfat"
        precondition(read() == DriveVolume(device: "disk50s1", uuid: nil, name: "未命名卷",
                                           kind: "exfat", mounted: false),
                     "A partition UUID cannot substitute for a missing volume UUID")
        description[kDADiskDescriptionVolumeUUIDKey] = "malformed"
        precondition(read()!.uuid == nil)
        description[kDADiskDescriptionVolumeMountableKey] = false
        precondition(read() == nil, "A successful probe can report an unformatted partition")
        properties["Content"] = "C12A7328-F81F-11D2-BA4B-00A0C93EC93B"
        precondition(read() == nil, "An unformatted EFI partition is not a volume")
        description[kDADiskDescriptionVolumeMountableKey] = true
        description[kDADiskDescriptionVolumeUUIDKey] = nil
        description[kDADiskDescriptionVolumeKindKey] = "msdos"
        expectIncomplete(nil)
        precondition(read() == DriveVolume(device: "disk50s1", uuid: nil, name: "未命名卷",
                                           kind: "msdos", mounted: false, isHidden: true))
        description[kDADiskDescriptionVolumeUUIDKey] = CFUUIDCreateFromString(nil, uuid as CFString)!
        for content in ["EFI", "Apple_Boot", "426F6F74-0000-11AA-AA11-00306543ECAC", "DE94BBA4-06D1-4D40-A16A-BFD50179D6AC"] {
            properties["Content"] = content
            let hidden = read(mounts: ["/dev/disk50s1": mount])
            precondition(hidden?.isHidden == true && hidden?.uuid == uuid && hidden?.mount == mount,
                         "Keep the identity and mount of system partitions for whole-drive ejection")
        }
        reads = 0
        for content in ["7C3457EF-0000-11AA-AA11-00306543ECAC", "EF57347C-0000-11AA-AA11-00306543ECAC"] {
            properties["Content"] = content
            precondition(read() == nil)
        }
        properties["Content"] = nil
        properties["Leaf"] = false
        precondition(read() == nil, "Skip partition tables and containers")
        precondition(reads == 0, "Skipped media must not depend on Disk Arbitration")
        properties["Leaf"] = true
        description[kDADiskDescriptionVolumeKindKey] = "apfs"
        properties["BSD Name"] = "disk51s1"
        description[kDADiskDescriptionMediaBSDNameKey] = "disk51s1"
        for role in ["PreBoot", "VM", "Update", "Recovery", "System"] {
            properties["Role"] = [role]
            let hidden = read(apfs: true)
            precondition(hidden?.isHidden == true && hidden?.uuid == uuid)
        }
        expectIncomplete(nil, apfs: true)
        precondition(read() == nil, "An APFS snapshot is not a volume node")
        description[kDADiskDescriptionVolumeNameKey] = "Recovery"
        properties["Role"] = ["Data"]
        let first = read(apfs: true)
        properties["Role"] = nil
        properties["BSD Name"] = "disk51s2"
        description[kDADiskDescriptionMediaBSDNameKey] = "disk51s2"
        let second = read(apfs: true)
        precondition(first?.isHidden == false && second?.isHidden == false, "A volume's name does not set its role")
        precondition([first, second].compactMap { $0?.id } == ["disk51s1", "disk51s2"],
                     "Keep distinct volumes despite equal names and cloned UUIDs")
        print("DriveVolumesTests passed")
    }

    private static func testMountTable(read: ([String: DriveMount]) -> DriveVolume) {
        var entry = statfs()
        withUnsafeMutableBytes(of: &entry.f_mntfromname) { $0.copyBytes(from: "/dev/disk50".utf8) }
        withUnsafeMutableBytes(of: &entry.f_mntonname) { $0.copyBytes(from: "/Volumes/Archive".utf8) }
        entry.f_flags = UInt32(MNT_RDONLY)
        entry.f_bsize = 4096
        entry.f_blocks = 100
        entry.f_bfree = 75
        entry.f_bavail = 60
        var table = DriveVolumes.MountTable()
        table.record(entry)
        let archive = read(table.mounts)
        precondition(archive.mount == DriveMount(path: "/Volumes/Archive", writable: false))
        precondition(table.space == ["disk50": DriveSpace(used: 102_400, total: 409_600)],
                     "Reserved free blocks are not used space")
        let drive = ExternalDrive(id: 42, device: "disk50", product: "Archive", size: 409_600,
                                  solidState: nil, connection: "USB", volumes: [archive], spaceByDevice: table.space)
        entry.f_bfree = 70
        table.record(entry)
        precondition(table.space["disk50"]?.used == 122_880)
        precondition(DriveEjection.canUnmount(drive, current: [read(table.mounts)]),
                     "A change in usage must not invalidate the confirmed mount")

        entry.f_bfree = 101
        table.record(entry)
        precondition(table.space.isEmpty && read(table.mounts) == archive,
                     "Invalid usage must not erase the mount or keep an earlier sample")
        entry.f_bfree = 0
        entry.f_blocks = UInt64(Int64.max) / 4096 + 1
        precondition(DriveSpace(entry) == nil)
        entry.f_blocks = 0
        precondition(DriveSpace(entry) == nil)
        entry.f_blocks = 100
        entry.f_bsize = 0
        precondition(DriveSpace(entry) == nil)
    }

    private static func testMountedFolders(_ source: DriveVolume) {
        var volume = source
        volume.mediaID = 43
        let actual = "/Volumes/归档: Work Files #1"
        let mount = DriveMount(path: actual, writable: false)
        let mounts = ["/dev/disk50": mount]
        var disk = DiskInfo(uuid: volume.uuid!, volumeName: "Archive", mountPoint: "~/Other",
                            device: volume.device, currentMount: actual, isMounted: true, isVolumeWritable: false)
        let drive = ExternalDrive(id: 42, device: "disk50", product: "Archive", size: 1000,
                                  solidState: nil, connection: "USB", volumes: [volume])
        precondition(MountedFolder(disk, drive: nil) == nil, "A BSD name and path alone can be reused")
        var different = disk
        different.device = "disk51"
        precondition(MountedFolder(different, drive: drive) == nil)
        different = disk
        different.uuid = UUID().uuidString
        precondition(MountedFolder(different, drive: drive) == nil)
        let folder = MountedFolder(disk, drive: drive)!
        precondition(folder.path == actual && folder.isCurrent(mounts: mounts, connected: { [42, 43].contains($0) }))
        precondition(!folder.isCurrent(mounts: mounts, connected: { $0 == 42 }),
                     "a replacement volume can reuse the same BSD name and mount on the same drive")
        precondition(!folder.isCurrent(mounts: mounts, connected: { _ in false }), "A replacement may reuse the same BSD name and path")
        precondition(!folder.isCurrent(mounts: nil) && !folder.isCurrent(mounts: [:]))
        precondition(!folder.isCurrent(mounts: ["/dev/disk51": mount]))
        precondition(!folder.isCurrent(mounts: ["/dev/disk50": DriveMount(path: "/Volumes/New", writable: true)]))

        for status in [VolumeQueryState.offline, .connectionChanged, .unconfirmed(reason: "timeout")] {
            disk.queryState = status
            precondition(MountedFolder(disk, drive: drive) == nil, "A historical path is not an active mount")
        }
        disk.queryState = .confirmed
        disk.isMounted = false
        precondition(MountedFolder(disk, drive: drive) == nil)
        disk.isMounted = true
        for path in ["", "-", "relative", "/"] {
            disk.currentMount = path
            precondition(MountedFolder(disk, drive: drive) == nil)
        }

        let unconfigured = DriveVolume(device: volume.device, uuid: nil, name: "Archive", kind: nil,
                                       mounted: true, mount: mount, mediaID: 43)
        let other = MountedFolder(unconfigured, driveID: 42)!
        precondition(other.path == actual && !other.isCurrent(mounts: mounts, connected: { $0 == 42 }))
        for state: Bool? in [false, nil] {
            let unknown = DriveVolume(device: volume.device, uuid: nil, name: "Archive", kind: nil,
                                      mounted: state, mount: mount, mediaID: 43)
            precondition(MountedFolder(unknown, driveID: 42) == nil)
        }
        print("PASS: Finder uses the current mount for configured and unconfigured volumes")
    }
}
