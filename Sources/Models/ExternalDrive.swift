import Foundation

struct DriveSpace: Equatable {
    let used: Int64
    let total: Int64

    var fraction: Double { Double(used) / Double(total) }
    var percent: String {
        let rounded = Int((fraction * 100).rounded())
        if rounded == 0 && used > 0 { return "<1%" }
        if rounded == 100 && used < total { return ">99%" }
        return "\(rounded)%"
    }
    var usedText: String {
        used == 0 ? "0 B" : ByteCountFormatter.string(fromByteCount: used, countStyle: .decimal)
    }
}

/// An IOMedia registry ID lasts for one attachment. A BSD name can be reused after removal.
struct ExternalDrive: Identifiable, Equatable {
    let id: UInt64
    let device: String
    let product: String
    let size: Int64
    let solidState: Bool?
    let connection: String
    var usb: USBStorageConnection?
    var volumes: [DriveVolume]?
    var spaceByDevice: [String: DriveSpace] = [:]
    var health: DriveHealth?
    enum MountState {
        case mounted, unmounted, unknown
    }

    // A hidden system volume is still part of the physical drive.
    var mountState: MountState {
        guard let volumes, !volumes.isEmpty else { return .unknown }
        if volumes.contains(where: { $0.mounted == true }) { return .mounted }
        return volumes.allSatisfy { $0.mounted == false } ? .unmounted : .unknown
    }

    var name: String { health?.model ?? product }
    var capacity: String { ByteCountFormatter.string(fromByteCount: size, countStyle: .decimal) }
    var status: DriveHealth.Status {
        if let count = health?.pendingSectors, count > 0 { return .warning }
        return health?.status ?? .unknown
    }

    // Whole-drive operations and identity checks must include even the system
    // volumes that do not belong in the user-facing list.
    var visibleVolumes: [DriveVolume]? { volumes?.filter { !$0.isHidden } }
    var mountCandidates: [DriveVolume] { visibleVolumes?.filter { $0.mounted == false } ?? [] }

    var usage: DriveSpace? {
        guard size > 0, let volumes = visibleVolumes, !volumes.isEmpty else { return nil }
        var used: Int64 = 0
        var remaining = size
        var containers = [Substring: DriveSpace]()
        for volume in volumes {
            guard volume.mounted == true, let space = spaceByDevice[volume.device] else { return nil }
            // APFS siblings (diskNs1, diskNs2, ...) share the synthesized disk's space.
            // Inconsistent cached samples cannot establish a single container reading.
            if volume.format == .apfs {
                let unit = volume.device.dropFirst("disk".count).prefix(while: \.isNumber)
                guard !unit.isEmpty else { return nil }
                if let previous = containers[unit] {
                    guard previous == space else { return nil }
                    continue
                }
                containers[unit] = space
            }
            guard space.total > 0, space.total <= remaining, (0...space.total).contains(space.used) else { return nil }
            remaining -= space.total
            used += space.used
        }
        return DriveSpace(used: used, total: size)
    }

    var volumeSummary: String {
        guard let volumes = visibleVolumes, !volumes.isEmpty else { return device }
        if volumes.count == 1 { return volumes[0].fileSystem ?? volumes[0].name }
        return "\(volumes.count) 个卷"
    }
}

struct USBStorageConnection: Equatable {
    let bridgeID: UInt64
    let name: String
    let hubID: UInt64?
    let port: Int?
    // Only reported USB ports. A vacant port says nothing about a physical bay.
    let ports: [Int: Bool]?
    var enclosureLink: String?

    static func enclosureName(vendor: String, product: String, hubVendor: String, hubName: String) -> String? {
        // A shared generic USB hub (even with identical disks) is not enclosure evidence.
        let tokens = hubName.lowercased().split(whereSeparator: { !$0.isLetter })
        if tokens.contains(where: { ["tdas", "das", "raid", "硬盘柜"].contains($0) }) {
            if hubVendor.isEmpty || hubName.lowercased().hasPrefix(hubVendor.lowercased()) { return hubName }
            return hubVendor + " " + hubName
        }
        // This enclosure exposes an ordinary "4-Port USB 3.0 Hub" and separate TDAS bridges.
        guard vendor.lowercased() == "terramaster", hubVendor.lowercased() == "terramaster",
              product.lowercased() == "tdas" else { return nil }
        return vendor + " " + product
    }
}

struct DriveEnclosure: Identifiable, Equatable {
    let id: UInt64
    let name: String
    let drives: [ExternalDrive]
    let portCount: Int?

    init(id: UInt64, name: String, drives: [ExternalDrive]) {
        self.id = id
        self.name = name
        self.drives = drives.sorted { ($0.usb?.port ?? 0, $0.device) < ($1.usb?.port ?? 0, $1.device) }
        // Don't invent gaps when a topology is incomplete, changing, or shared by several LUNs.
        let numbers = drives.compactMap { $0.usb?.port }
        if let ports = drives.first?.usb?.ports, (1...32).contains(ports.count),
           drives.allSatisfy({ $0.usb?.ports == ports && $0.usb?.hubID == id }),
           Set(ports.keys) == Set(1...ports.count), Set(numbers).count == drives.count,
           Set(numbers) == Set(ports.filter(\.value).keys) {
            portCount = ports.count
        } else {
            portCount = nil
        }
    }

    struct Summary {
        let highestTemperature: Int?
        let warnings: Int
        let unknown: Int
        let unmounted: Int
    }

    var summary: Summary {
        let active = drives.filter { $0.mountState != .unmounted }
        return Summary(highestTemperature: active.compactMap { $0.health?.temperature }.max(),
                       warnings: active.filter { $0.status == .warning }.count,
                       unknown: active.filter { $0.status == .unknown }.count,
                       unmounted: drives.count - active.count)
    }

    var slots: [ExternalDrive?] {
        guard let count = portCount else { return drives.map(Optional.some) }
        return (1...count).map { number in drives.first { $0.usb?.port == number } }
    }
}

struct ExternalInventory: Equatable {
    let drives: [ExternalDrive]
    let enclosures: [DriveEnclosure]
    let direct: [ExternalDrive]
    let hasCompleteVolumes: Bool
    private let ownerIndices: [String: Int]

    init(_ drives: [ExternalDrive]) {
        self.drives = drives
        hasCompleteVolumes = drives.allSatisfy { $0.volumes != nil }
        var owners = [String: Int]()
        if hasCompleteVolumes {
            var seen = Set<String>()
            for (index, drive) in drives.enumerated() {
                for volume in drive.volumes ?? [] {
                    guard let uuid = volume.uuid else { continue }
                    // Every occurrence after the first keeps the UUID ambiguous, even on the same drive.
                    owners[uuid] = seen.insert(uuid).inserted ? index : nil
                }
            }
        }
        ownerIndices = owners
        let groups = Dictionary(grouping: drives) { drive in drive.usb.map { $0.hubID ?? $0.bridgeID } }
        // Multiple physical media on one USB bridge can be grouped even without a port map.
        enclosures = groups.compactMap { id, members in
            guard let id = id, let usb = members.first?.usb, usb.hubID != nil || members.count > 1 else { return nil }
            return DriveEnclosure(id: id, name: usb.name, drives: members)
        }.sorted { $0.id < $1.id }
        let grouped = Set(enclosures.flatMap { $0.drives.map(\.id) })
        direct = drives.filter { !grouped.contains($0.id) }
    }

    func enclosure(of drive: ExternalDrive) -> DriveEnclosure? {
        enclosures.first { $0.drives.contains(where: { $0.id == drive.id }) }
    }

    func hasDuplicateName(_ group: DriveEnclosure) -> Bool {
        enclosures.contains { $0.id != group.id && $0.name == group.name }
    }

    func location(of drive: ExternalDrive) -> String {
        guard let group = enclosure(of: drive) else { return "直连 · " + drive.device }
        let port = group.portCount == nil ? nil : drive.usb?.port
        var parts = [group.name]
        if let port = port { parts.append("USB 端口 \(port)") }
        if hasDuplicateName(group) || port == nil { parts.append(drive.device) }
        return parts.joined(separator: " · ")
    }

    func owner(of uuid: String) -> ExternalDrive? {
        ownerIndices[uuid].map { drives[$0] }
    }

    // Conflicting observations invalidate actions. Only a volume query can enable them.
    func contradicts(_ disk: DiskInfo) -> Bool {
        guard disk.isStateConfirmed, !disk.requiresManualRefresh else { return false }
        let volumes = drives.flatMap { $0.volumes ?? [] }
        let matches = volumes.filter { $0.device == disk.device || $0.uuid == disk.uuid }
        guard let volume = matches.first else { return false }
        return matches.count != 1 || !matchesMount(disk, volume)
    }

    private func matchesMount(_ disk: DiskInfo, _ volume: DriveVolume) -> Bool {
        guard volume.uuid == disk.uuid, volume.device == disk.device, volume.mounted == disk.isMounted else { return false }
        if let kind = disk.fileSystemType.flatMap(VolumeFileSystem.init(name:)),
           let observed = volume.format, kind != observed { return false }
        guard disk.isMounted, let mount = volume.mount else { return true }
        return disk.currentMount.utf8.elementsEqual(mount.path.utf8) &&
            (disk.isVolumeWritable == nil || disk.isVolumeWritable == mount.writable)
    }

    /// loadConfig scans all configured volumes. Don't turn a navigation click into
    /// a retry of a stopped command or a timed-out volume, even on a different drive.
    func needsVolumeRefresh(_ disk: DiskInfo, configured: [DiskInfo]) -> Bool {
        guard hasCompleteVolumes, !configured.contains(where: \.requiresManualRefresh) else { return false }
        if disk.queryState == .connectionChanged { return true }
        guard let volume = owner(of: disk.uuid)?.volumes?.first(where: { $0.uuid == disk.uuid }) else { return false }
        return !disk.isStateConfirmed || !matchesMount(disk, volume) || (disk.isMounted && volume.mount == nil)
    }
}

/// Observations only invalidate old results. They never grant access or establish
/// ownership for navigation. The first volume query may still be in flight.
struct DriveAttachments {
    struct Changes {
        var added = Set<String>()
        var removed = Set<String>()

        mutating func include(_ next: Changes) {
            removed.formUnion(next.removed)
            added.subtract(next.removed)
            added.formUnion(next.added)
        }

        func checking(_ disk: DiskInfo) -> DiskInfo {
            let detached = disk.isStateConfirmed && removed.contains(disk.uuid)
            let reconnected = disk.queryState == .offline && added.contains(disk.uuid)
            guard detached || reconnected else { return disk }
            var changed = disk
            changed.queryState = .connectionChanged
            return changed
        }
    }

    private var observed: [UInt64: Set<String>] = [:]
    private var identified: [String: UInt64] = [:]

    mutating func update(_ inventory: ExternalInventory, preserving newer: Set<String> = []) -> Changes {
        let attached = Set(inventory.drives.map(\.id))
        var changes = Changes()
        for id in observed.keys.filter({ !attached.contains($0) }) {
            guard let volumes = observed.removeValue(forKey: id) else { continue }
            changes.removed.formUnion(volumes)
            let retained = volumes.intersection(newer)
            if !retained.isEmpty { observed[id] = retained }
        }
        identified = identified.filter { attached.contains($0.value) }
        for drive in inventory.drives {
            // A readable list can lose one member without detaching the disk.
            // A failed enumeration (nil) carries no such evidence.
            if let volumes = drive.volumes {
                let ids = Set(volumes.compactMap(\.uuid))
                let previous = observed[drive.id] ?? []
                let missing = previous.subtracting(ids)
                changes.removed.formUnion(missing)
                for uuid in missing where identified[uuid] == drive.id { identified.removeValue(forKey: uuid) }
                observed[drive.id] = ids.union(previous.intersection(newer))
                // Only the first unambiguous observation is evidence of a new
                // connection. Replaying a snapshot cannot undo a later query.
                for uuid in ids where identified[uuid] != drive.id && inventory.owner(of: uuid)?.id == drive.id {
                    identified[uuid] = drive.id
                    changes.added.insert(uuid)
                }
            }
        }
        return changes
    }
}
