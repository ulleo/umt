import Foundation

@main
struct ExternalDriveTests {
    static func drive(_ id: UInt64, hub: UInt64? = nil, port: Int? = nil, ports: [Int: Bool]? = nil,
                      bridge: UInt64? = nil, health: DriveHealth? = nil) -> ExternalDrive {
        ExternalDrive(id: id, device: "disk\(id)", product: "Example", size: 1_000_000_000_000,
                      solidState: nil, connection: "USB",
                      usb: .init(bridgeID: bridge ?? id + 100, name: "DAS", hubID: hub, port: port, ports: ports),
                      health: health)
    }

    @MainActor
    static func main() async throws {
        precondition(!ExternalDriveQuery.isExternal(bus: "USB", location: "Internal"))
        precondition(!ExternalDriveQuery.isExternal(bus: "Virtual Interface", location: "External"))
        precondition(!ExternalDriveQuery.isExternal(bus: "PCI-Express", location: nil))
        precondition(ExternalDriveQuery.isExternal(bus: "PCI-Express", location: "External"))
        precondition(USBStorageConnection.enclosureName(vendor: "TerraMaster", product: "TDAS",
                                                         hubVendor: "TerraMaster", hubName: "4-Port USB 3.0 Hub") == "TerraMaster TDAS")
        precondition(USBStorageConnection.enclosureName(vendor: "Orico", product: "Portable SSD",
                                                          hubVendor: "Orico", hubName: "USB 3.0 Hub") == nil)
        precondition(USBStorageConnection.enclosureName(vendor: "ORICO", product: "USB SATA Enclosure",
                                                          hubVendor: "ORICO", hubName: "4-Port USB 3.0 Hub") == nil)
        precondition(USBStorageConnection.enclosureName(vendor: "Bridge", product: "SATA",
                                                         hubVendor: "ORICO", hubName: "8-Bay RAID") == "ORICO 8-Bay RAID")
        precondition(USBStorageConnection.enclosureName(vendor: "TerraMaster", product: "TDAS",
                                                          hubVendor: "Other", hubName: "USB 3.0 Hub") == nil)

        let map = [1: false, 2: true, 3: true, 4: false]
        let first = drive(1, hub: 40, port: 2, ports: map, health: DriveHealth(status: .normal, temperature: 38))
        let second = drive(2, hub: 40, port: 3, ports: map,
                           health: DriveHealth(status: .normal, temperature: 31, pendingSectors: 2))
        let third = drive(3, hub: 50)
        let inventory = ExternalInventory([third, second, first, drive(4)])
        precondition(inventory.drives.count == 4 && inventory.direct.map(\.id) == [4])
        precondition(inventory.enclosures.map(\.id) == [40, 50], "same name, different enclosures")
        precondition(inventory.location(of: first) == "DAS · USB 端口 2 · disk1")
        precondition(inventory.location(of: third) == "DAS · disk3")
        precondition(inventory.location(of: drive(4)) == "直连 · disk4")
        let cabinet = inventory.enclosures[0]
        precondition(cabinet.slots == [nil, first, second, nil])
        let summary = cabinet.summary
        precondition(summary.highestTemperature == 38 && summary.warnings == 1 && summary.unknown == 0)
        let unmounted = cabinet.drives.map { drive -> ExternalDrive in
            var copy = drive
            copy.volumes = [DriveVolume(device: drive.device, uuid: nil, name: "", kind: "hfs", mounted: false)]
            return copy
        }
        let inactive = DriveEnclosure(id: cabinet.id, name: cabinet.name, drives: unmounted).summary
        precondition(inactive.highestTemperature == nil && inactive.warnings == 0 && inactive.unknown == 0)
        precondition(inactive.unmounted == cabinet.drives.count)
        precondition(inventory.enclosures[1].slots == [third] && inventory.enclosures[1].summary.unknown == 1)
        let shared = ExternalInventory([drive(5, bridge: 88), drive(6, bridge: 88)])
        precondition(shared.enclosures.count == 1 && shared.enclosures[0].portCount == nil)
        for uncertain in [[first], [first, drive(7, hub: 40, port: 2, ports: map)],
                          [first, drive(8, hub: 40, port: 3, ports: [2: true, 3: true])]] {
            let group = ExternalInventory(uncertain).enclosures[0]
            precondition(group.portCount == nil && group.slots.count == uncertain.count)
        }
        let large = ExternalInventory([8, 8, 6].enumerated().flatMap { index, total in
            let map = Dictionary(uniqueKeysWithValues: (1...total).map { ($0, $0 % 2 == 0) })
            return (1...total).filter { $0 % 2 == 0 }.map {
                drive(UInt64(10 * index + $0), hub: UInt64(90 + index), port: $0, ports: map)
            }
        })
        precondition(large.enclosures.map { $0.slots.count } == [8, 8, 6])
        precondition(large.drives.count == 11)
        let uuid = UUID().uuidString
        var source = first
        source.volumes = [DriveVolume(device: "disk1s1", uuid: uuid, name: "Data", kind: "hfs", mounted: true)]
        var other = second
        precondition(ExternalInventory([source, other]).owner(of: uuid) == nil, "incomplete volume list")
        other.volumes = []
        precondition(ExternalInventory([source, other]).owner(of: uuid)?.id == first.id)
        source.volumes?[0].mount = DriveMount(path: "/Volumes/Data", writable: true)
        let inventoryWithVolume = ExternalInventory([source, other])
        var mounted = DiskInfo(uuid: uuid, volumeName: "Data", mountPoint: "~/Data", device: "disk1s1",
                               currentMount: "/Users/test/Data", isMounted: true, isVolumeWritable: true)
        precondition(inventoryWithVolume.needsVolumeRefresh(mounted, configured: [mounted]))
        mounted.currentMount = "/Volumes/Data"
        precondition(!inventoryWithVolume.needsVolumeRefresh(mounted, configured: [mounted]))
        var offline = mounted
        offline.queryState = .offline
        var ordinary = mounted
        ordinary.queryState = .unconfirmed(reason: VolumeQueryFailure.offline.message)
        precondition(DriveAttachments.Changes(added: [uuid]).checking(ordinary) == ordinary)
        ordinary.queryState = .unconfirmed(reason: VolumeQueryState.connectionChanged.failureMessage!)
        precondition(ordinary.queryState != .connectionChanged)
        precondition(inventoryWithVolume.needsVolumeRefresh(offline, configured: [offline]),
                     "visiting a reconnected volume must clear stale offline information")
        precondition(!inventoryWithVolume.contradicts(mounted))
        mounted.isVolumeWritable = false
        precondition(inventoryWithVolume.needsVolumeRefresh(mounted, configured: [mounted]))
        precondition(inventoryWithVolume.contradicts(mounted))
        var changed = source
        changed.volumes = [DriveVolume(device: "disk1s2", uuid: uuid, name: "Data", kind: "hfs", mounted: true)]
        precondition(ExternalInventory([changed]).contradicts(mounted))
        changed.volumes = [DriveVolume(device: mounted.device, uuid: UUID().uuidString, name: "New", kind: "hfs", mounted: true)]
        precondition(ExternalInventory([changed]).contradicts(mounted))
        changed.volumes = [DriveVolume(device: mounted.device, uuid: nil, name: "Data", kind: "hfs", mounted: false)]
        precondition(ExternalInventory([changed]).contradicts(mounted))
        mounted.fileSystemType = "HFS+"
        changed.volumes = [DriveVolume(device: mounted.device, uuid: uuid, name: "Data", kind: "ntfs", mounted: true)]
        precondition(ExternalInventory([changed]).contradicts(mounted))
        changed.volumes = [DriveVolume(device: mounted.device, uuid: uuid, name: "Data", kind: "hfs", mounted: nil)]
        precondition(ExternalInventory([changed]).contradicts(mounted))
        let previous = DiskInfo(uuid: uuid, volumeName: "Data", mountPoint: "~/Data", device: "disk9s1",
                                currentMount: "", isMounted: false)
        var stopped = DiskInfo(uuid: UUID().uuidString, volumeName: "A", mountPoint: "~/A", device: "disk7s1",
                               currentMount: "", isMounted: false, isTimeout: true)
        precondition(inventoryWithVolume.needsVolumeRefresh(previous, configured: [previous]))
        precondition(!inventoryWithVolume.needsVolumeRefresh(previous, configured: [previous, stopped]))
        stopped.isTimeout = false
        stopped.markCommandStillRunning()
        precondition(!inventoryWithVolume.needsVolumeRefresh(previous, configured: [previous, stopped]))
        var clone = second
        clone.volumes = [DriveVolume(device: "disk2s1", uuid: uuid, name: "Data", kind: "hfs", mounted: true)]
        precondition(ExternalInventory([source, clone]).owner(of: uuid) == nil)
        var duplicate = source
        duplicate.volumes?.append(DriveVolume(device: "disk1s2", uuid: uuid, name: "System", kind: "hfs",
                                              mounted: false, isHidden: true))
        precondition(ExternalInventory([duplicate]).owner(of: uuid) == nil, "hidden duplicates count on the same drive")
        precondition(ExternalInventory([duplicate, clone]).owner(of: uuid) == nil, "a third copy cannot restore ownership")

        let removed = ExternalInventory([other])
        var attachments = DriveAttachments()
        let connected = attachments.update(inventoryWithVolume)
        precondition(connected.added == [uuid] && connected.removed.isEmpty)
        let replay = attachments.update(inventoryWithVolume)
        precondition(replay.checking(offline) == offline)
        let detachedChanges = attachments.update(removed)
        precondition(detachedChanges.removed == [uuid])
        precondition(attachments.update(removed).removed.isEmpty)
        let returned = attachments.update(inventoryWithVolume)
        precondition(returned.checking(offline).queryState == .connectionChanged)
        var detail = DriveNavigation()
        detail.select(.volume(uuid))
        detail.open(.drive(first.id))
        detail.update(drives: [other.id], volumes: [uuid], preferredVolume: uuid)
        precondition(detail.page == .volume(uuid) && !detail.canGoBack)
        let display = detachedChanges.checking(mounted)
        precondition(!display.isStateConfirmed && !display.canUnmount && !display.canMount && !display.needsRemount)
        precondition(mounted.isStateConfirmed && mounted.canUnmount, "the original snapshot stays intact")
        precondition(detachedChanges.checking(display).queryState == .connectionChanged)
        precondition(detachedChanges.checking(mounted).queryState == .connectionChanged)
        precondition(detachedChanges.checking(offline) == offline)
        precondition(connected.checking(offline).queryState != offline.queryState)
        precondition(connected.checking(mounted) == mounted)
        precondition(removed.needsVolumeRefresh(display, configured: [display]))
        precondition(!removed.needsVolumeRefresh(mounted, configured: [mounted]))
        var stillAttached = source
        stillAttached.volumes = []
        let incomplete = ExternalInventory([drive(42)])
        let detached = detachedChanges.checking(mounted)
        precondition(detached.queryState == .connectionChanged && !detached.canUnmount)
        precondition(!incomplete.needsVolumeRefresh(detached, configured: [detached]))
        var membership = DriveAttachments()
        _ = membership.update(inventoryWithVolume)
        var unreadable = stillAttached
        unreadable.volumes = nil
        precondition(membership.update(ExternalInventory([unreadable])).checking(mounted) == mounted)
        precondition(!membership.update(ExternalInventory([stillAttached])).checking(mounted).canUnmount)
        for unclear in [ExternalInventory([drive(42), source]), ExternalInventory([source, clone])] {
            precondition(!unclear.needsVolumeRefresh(mounted, configured: [mounted]))
            var observation = DriveAttachments()
            _ = observation.update(inventoryWithVolume)
            precondition(observation.update(unclear).checking(mounted) == mounted)
        }
        precondition(detachedChanges.checking(stopped) == stopped)
        precondition(!removed.needsVolumeRefresh(display, configured: [display, stopped]))
        testUsage()
        testNavigation()
        try await testRefresh()
        print("ExternalDriveTests passed")
    }

    static func testUsage() {
        var disk = drive(1)
        let first = DriveVolume(device: "disk1s1", uuid: nil, name: "Data", kind: "hfs", mounted: true)
        let second = DriveVolume(device: "disk1s2", uuid: nil, name: "Backup", kind: "ntfs", mounted: true)
        let hidden = DriveVolume(device: "disk1s3", uuid: nil, name: "EFI", kind: "msdos", mounted: true, isHidden: true)
        let sample = DriveSpace(used: disk.size / 5, total: disk.size / 3)
        disk.spaceByDevice = [first.device: sample, hidden.device: sample]
        disk.volumes = [first]
        precondition(disk.usage == DriveSpace(used: sample.used, total: disk.size))
        precondition(disk.usage?.percent == "20%")
        let empty = DriveSpace(used: 0, total: disk.size)
        precondition(empty.percent == "0%" && empty.usedText == "0 B")
        precondition(DriveSpace(used: disk.size, total: disk.size).percent == "100%")
        precondition(DriveSpace(used: 1, total: disk.size).percent == "<1%")
        precondition(DriveSpace(used: disk.size - 1, total: disk.size).percent == ">99%")
        disk.volumes = [first, second, hidden]
        precondition(disk.usage == nil, "Do not show partial usage when a visible volume lacks a reading")
        disk.spaceByDevice[second.device] = sample
        precondition(disk.usage?.used == 2 * sample.used, "Count both partitions and exclude the hidden volume")
        disk.spaceByDevice[second.device] = empty
        precondition(disk.usage == nil, "Even an empty partition must fit on this drive")
        disk.spaceByDevice[second.device] = sample
        for state: Bool? in [false, nil] {
            disk.volumes = [first, DriveVolume(device: second.device, uuid: nil, name: "Backup", kind: "ntfs", mounted: state)]
            precondition(disk.usage == nil, "An old sample cannot confirm a missing mount")
        }
        disk.volumes = [hidden]
        precondition(disk.usage == nil)
        disk.volumes = nil
        precondition(disk.usage == nil, "Invalidating the inventory also invalidates usage")

        let devices = ["disk20s1", "disk20s2", "disk21s1"]
        disk.volumes = devices.map { DriveVolume(device: $0, uuid: nil, name: $0, kind: "apfs", mounted: true) }
        disk.spaceByDevice = Dictionary(uniqueKeysWithValues: devices.map { ($0, sample) })
        precondition(disk.usage?.used == 2 * sample.used, "Count shared APFS space once per container")
        disk.spaceByDevice["disk20s2"] = DriveSpace(used: sample.used + 1, total: sample.total)
        precondition(disk.usage == nil, "Conflicting readings cannot establish shared usage")
    }

    static func testNavigation() {
        var nav = DriveNavigation()
        nav.update(drives: [1,2], volumes: ["A"], preferredVolume: "A")
        nav.open(.drive(1))
        nav.back()
        precondition(nav.page == .volume("A") && !nav.canGoBack)
        nav.select(.overview)
        nav.open(.drive(2))
        nav.open(.volume("B"))
        precondition(nav.hasOverview && !nav.browsing)
        nav.back()
        precondition(nav.page == .drive(2))
        nav.back()
        precondition(nav.page == .overview && !nav.canGoBack)
        nav.open(.drive(2))
        nav.select(.volume("B"))
        precondition(nav.page == .volume("B") && !nav.canGoBack, "sidebar choices start a new path")
        precondition(nav.hasOverview, "switching via the sidebar must preserve the expanded enclosures")
        nav.select(.overview)
        nav.open(.drive(2))
        nav.open(.volume("B"))
        nav.open(.drive(2))
        nav.update(drives: [1], volumes: ["A", "B"], preferredVolume: "A")
        precondition(nav.page == .overview && !nav.canGoBack, "removal must not substitute another disk")
    }

    @MainActor
    static func waitForRefresh(_ store: ExternalDriveStore) async throws {
        for _ in 0..<600 where store.isLoading { try await Task.sleep(nanoseconds: 5_000_000) }
        precondition(!store.isLoading)
    }

    @MainActor
    static func testRefresh() async throws {
        let manager = DiskManager()
        var shared = drive(99)
        shared.volumes = [DriveVolume(device: "disk99s1", uuid: nil, name: "Data", kind: "hfs", mounted: false)]
        let resumeFailure = DispatchSemaphore(value: 0)
        var attemptsToScan = 0
        let unreliable = ExternalDriveStore(scan: { _ in
            attemptsToScan += 1
            if attemptsToScan == 1 { return [] }
            if attemptsToScan == 3 { precondition(resumeFailure.wait(timeout: .now() + 3) == .success) }
            throw ExternalDriveQuery.Failure.unreadable
        }, timeout: 3)
        let working = ExternalDriveStore(scan: { _ in [shared] })
        unreliable.manager = manager
        working.manager = manager
        unreliable.refresh()
        try await waitForRefresh(unreliable)
        unreliable.refresh()
        try await waitForRefresh(unreliable)
        precondition(unreliable.error != nil && unreliable.snapshot == nil)
        working.refresh(manual: true)
        try await waitForRefresh(working)
        precondition(unreliable.snapshot?.drives == [shared], "a new scan in a second window supersedes a failure")
        unreliable.refresh()
        working.refresh(manual: true)
        try await waitForRefresh(working)
        resumeFailure.signal()
        try await waitForRefresh(unreliable)
        precondition(unreliable.snapshot?.drives == [shared] && attemptsToScan == 3,
                     "a late failure cannot erase the newer observation or initiate a retry")

        var localUpdates = 0, otherUpdates = 0
        let local = working.$inventory.dropFirst().sink { _ in localUpdates += 1 }
        let other = unreliable.$inventory.dropFirst().sink { _ in otherUpdates += 1 }
        shared.volumes = []
        working.refresh(manual: true)
        try await waitForRefresh(working)
        withExtendedLifetime((local, other)) {
            precondition(localUpdates == 1 && otherUpdates == 1, "one inventory update per window for a shared scan")
            precondition(working.snapshot?.drives == [shared] && unreliable.snapshot?.drives == [shared])
        }

        var reads = 0
        var attached = [drive(1)]
        attached[0].volumes = [DriveVolume(device: "disk1s1", uuid: nil, name: "Data", kind: "hfs", mounted: true)]
        attached[0].spaceByDevice["disk1s1"] = DriveSpace(used: 100, total: 400)
        let store = ExternalDriveStore(scan: { _ in attached }, read: { _, _ in
            reads += 1
            return DriveHealth(status: .normal)
        })
        precondition(store.snapshot == nil, "an unscanned window has no evidence of a removal")
        store.refresh()
        try await waitForRefresh(store)
        precondition(store.snapshot == store.inventory)
        precondition(store.inventory.direct.count == 1 && reads == 0)
        store.setBrowsing(true)
        try await waitForRefresh(store)
        precondition(reads == 1 && store.inventory.direct[0].status == .normal)
        precondition(store.inventory.direct[0].usage?.used == 100)
        attached[0].spaceByDevice["disk1s1"] = DriveSpace(used: 200, total: 400)
        store.refresh()
        try await waitForRefresh(store)
        precondition(reads == 1, "events must not keep waking a drive")
        precondition(store.inventory.direct[0].usage?.used == 200, "Only health data is cached across scans")
        attached[0].spaceByDevice = [:]
        store.refresh(manual: true)
        try await waitForRefresh(store)
        precondition(reads == 2 && store.inventory.direct[0].usage == nil)
        // Only the registry attachment, never the reused BSD name, identifies a drive.
        let replacement = ExternalDrive(id: 2, device: "disk1", product: "Replacement",
                                        size: 512_000_000_000, solidState: false, connection: "USB")
        attached = [replacement]
        store.refresh()
        try await waitForRefresh(store)
        precondition(reads == 3 && store.inventory.direct[0].id == 2)
        attached = []
        store.refresh()
        try await waitForRefresh(store)
        precondition(store.inventory.drives.isEmpty)

        var attempts = [UInt64]()
        var devices = [drive(1), drive(2)]
        let releaseRead = DispatchSemaphore(value: 0)
        let readFinished = DispatchSemaphore(value: 0)
        let delayed = ExternalDriveStore(scan: { _ in devices }, read: { id, _ in
            attempts.append(id)
            if attempts.count == 1 {
                precondition(releaseRead.wait(timeout: .now() + 5) == .success)
                readFinished.signal()
            }
            return DriveHealth(status: .normal)
        }, timeout: 0.3)
        func completeDelayedRead() async {
            releaseRead.signal()
            await withCheckedContinuation { continuation in
                DispatchQueue.global().async {
                    precondition(readFinished.wait(timeout: .now() + 5) == .success, "the simulated health read did not return")
                    continuation.resume()
                }
            }
        }
        let sharedManager = DiskManager()
        delayed.manager = sharedManager
        delayed.setBrowsing(true)
        try await waitForRefresh(delayed)
        precondition(delayed.healthDelayed)
        await completeDelayedRead()
        precondition(delayed.inventory.drives.allSatisfy { $0.health == nil }, "ignore late health reports")
        // A simulated device event can arrive after read() returns but before
        // the worker releases its slot. Wait for the sibling's actual result.
        let limit = DispatchTime.now() + 3
        repeat {
            precondition(DispatchTime.now() < limit, "the sibling never obtained a health reading")
            delayed.refresh()
            try await waitForRefresh(delayed)
        } while delayed.inventory.drives.last?.health == nil
        precondition(delayed.inventory.drives.first?.health == nil, "ignore the timed-out worker's result")
        precondition(attempts == [1, 2], "events skip the timed-out drive and allow other drives to be read")
        delayed.refresh(manual: true)
        try await waitForRefresh(delayed)
        precondition(attempts == [1, 2, 1, 2], "an explicit refresh can retry after the device responds")

        attempts.removeAll()
        delayed.refresh(manual: true)
        try await waitForRefresh(delayed)
        precondition(delayed.healthDelayed)
        await completeDelayedRead()
        delayed.setBrowsing(false)
        devices = [drive(2)]
        sharedManager.reconcileConnections(ExternalInventory(devices))
        precondition(!delayed.healthDelayed && delayed.inventory.drives == devices,
                     "a newer scan in another window must discard timeouts of removed devices")
        delayed.refresh()
        try await waitForRefresh(delayed)
        precondition(!delayed.healthDelayed && attempts == [1], "a removed device must not block unrelated volume refreshes")

        var scans = 0
        let releaseScan = DispatchSemaphore(value: 0)
        let stalled = ExternalDriveStore(scan: { _ in
            scans += 1
            if scans == 1 { _ = releaseScan.wait(timeout: .now() + 2) }
            return [drive(3)]
        }, timeout: 0.3)
        stalled.refresh()
        stalled.refresh()
        try await waitForRefresh(stalled)
        precondition(stalled.error != nil && stalled.snapshot == nil && stalled.inventory.drives.isEmpty)
        stalled.refresh(manual: true)
        releaseScan.signal()
        // An event never retries the timed-out scan. A manual refresh is
        // admitted only after its worker has finished, regardless of scheduling.
        let scanLimit = DispatchTime.now() + 3
        repeat {
            precondition(DispatchTime.now() < scanLimit, "the scan worker never became available")
            try await Task.sleep(nanoseconds: 5_000_000)
            stalled.refresh()
            precondition(!stalled.isLoading && stalled.inventory.drives.isEmpty,
                         "a blocked manual refresh must not carry over to the next device event")
            stalled.refresh(manual: true)
        } while !stalled.isLoading
        try await waitForRefresh(stalled)
        precondition(scans == 2 && stalled.error == nil && stalled.inventory.drives.count == 1)

        let resumeScan = DispatchSemaphore(value: 0)
        var attemptsAfterTimeout = 0
        let recovering = ExternalDriveStore(scan: { _ in
            attemptsAfterTimeout += 1
            if attemptsAfterTimeout == 1 { _ = resumeScan.wait(timeout: .now() + 4) }
            return []
        }, timeout: 0.3)
        recovering.manager = manager
        recovering.refresh()
        try await waitForRefresh(recovering)
        precondition(recovering.error != nil)
        working.refresh(manual: true)
        try await waitForRefresh(working)
        precondition(recovering.snapshot?.drives == [shared])
        recovering.refresh()
        precondition(!recovering.isLoading, "never start another scan while the timed-out worker is running")
        resumeScan.signal()
        let recoveryLimit = DispatchTime.now() + 3
        repeat {
            precondition(DispatchTime.now() < recoveryLimit, "a successful shared scan must restore device events")
            try await Task.sleep(nanoseconds: 5_000_000)
            recovering.refresh()
        } while !recovering.isLoading
        try await waitForRefresh(recovering)
        precondition(attemptsAfterTimeout == 2 && recovering.snapshot?.drives.isEmpty == true)
    }
}
