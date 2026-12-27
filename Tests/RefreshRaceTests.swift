import Foundation
import Combine

private func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
    guard condition() else { fatalError(message) }
}
private func waitUntil(_ message: String, _ condition: () -> Bool) {
    let deadline = Date().addingTimeInterval(3)
    while !condition() && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
    expect(condition(), message)
}

private final class ControlledQuery {
    private let directory: URL
    private let lock = NSLock()
    private var pending: [(DiskInfo, DispatchSemaphore)] = []
    init(directory: URL) { self.directory = directory }
    var requests: [DiskInfo] {
        lock.lock(); defer { lock.unlock() }
        return pending.map { $0.0 }
    }
    func query(_ disk: DiskInfo) -> DiskInfo {
        let gate = DispatchSemaphore(value: 0)
        lock.lock(); pending.append((disk, gate)); lock.unlock()
        expect(gate.wait(timeout: .now() + 4) == .success, "test must release the volume query")
        var result = disk
        result.volumeName = "Confirmed Volume"
        result.device = "disk99s1"
        result.currentMount = directory.path + "/Actual Location"
        result.isMounted = true
        result.fileSystemType = "NTFS"
        // Query results must not be allowed to redefine the configured target.
        result.mountPoint = directory.path + "/Not A Configured Target"
        return result
    }
    func release(_ index: Int) {
        lock.lock(); let gate = pending[index].1; lock.unlock()
        gate.signal()
    }
}

@main
struct RefreshRaceTests {
    @MainActor
    static func main() throws {
        let fm = FileManager.default
        let directory = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: directory) }
        let config = directory.appendingPathComponent("volumes.conf")
        let uuid = "12345678-1234-1234-1234-123456789ABC"
        let home = fm.homeDirectoryForCurrentUser
        let oldTarget = home.appendingPathComponent("Mounted/Old").path
        let newTarget = home.appendingPathComponent("Mounted/New").path
        try "\(uuid):\(oldTarget)\n".write(to: config, atomically: true, encoding: .utf8)
        let query = ControlledQuery(directory: directory)
        let manager = DiskManager(configURL: config, queryDisk: query.query)
        var completed = 0
        var publications: [[DiskInfo]] = []
        let observation = manager.$disks.sink { publications.append($0) }
        defer { observation.cancel() }
        manager.loadConfig { completed += 1 }
        waitUntil("old query must begin") { query.requests.count == 1 }
        expect(manager.updateMountPoint(uuid: uuid, newMountPoint: newTarget).success, "target edit must save during a pending query")
        manager.loadConfig { completed += 1 }
        query.release(0)
        waitUntil("configuration edit must trigger a fresh query") { query.requests.count == 2 }
        expect(manager.isLoading && completed == 0, "old result must not release either refresh waiter")
        expect(publications.flatMap { $0 }.allSatisfy { $0.mountPoint != oldTarget }, "obsolete target must never be republished")
        query.release(1)
        waitUntil("both requests must complete against the latest configuration") { completed == 2 }
        expect(!manager.isLoading, "latest publication must finish loading")
        expect(manager.disks.first?.mountPoint == newTarget, "latest configured target must survive stale query")
        expect(manager.disks.first?.currentMount == directory.path + "/Actual Location", "actual mount must remain separate from configured target")
        print("PASS: editing during refresh rejects old results and completes all waiters with the latest configuration")
        manager.loadConfig { completed += 1 }
        waitUntil("query before deletion must begin") { query.requests.count == 3 }
        expect(manager.deleteDisk(uuid: uuid), "deleting a volume during its query must succeed")
        let publicationAfterDeletion = publications.count
        expect(manager.disks.isEmpty, "deletion must immediately remove the visible volume")
        query.release(2)
        waitUntil("deleted configuration must finish refresh") { completed == 3 }
        expect(manager.disks.isEmpty, "old query must not restore the deleted volume")
        expect(publications.dropFirst(publicationAfterDeletion).allSatisfy { $0.isEmpty }, "deleted volume must never briefly reappear")
        print("PASS: deleting during refresh never republishes the removed volume")
        expect(manager.addDisk(uuid: uuid, mountPoint: newTarget).success, "first added configuration must save")
        waitUntil("query for first added volume must start") { query.requests.count == 4 }
        let secondUUID = "22345678-1234-1234-1234-123456789ABC"
        expect(manager.addDisk(uuid: secondUUID, mountPoint: "~/Mounted/Second").success, "second configuration must save during the first query")
        manager.loadConfig { completed += 1 }
        query.release(3)
        waitUntil("newly added configuration must receive its own query") { query.requests.count == 6 }
        expect(completed == 3 && manager.isLoading, "adding during a query must keep waiters pending until the latest configuration is queried")
        query.release(4)
        query.release(5)
        waitUntil("latest two-volume configuration must finish") { completed == 4 }
        expect(manager.addedUUIDs == Set([uuid, secondUUID]), "old query must not remove newly added configuration")
        expect(manager.disks.allSatisfy { $0.volumeName == "Confirmed Volume" }, "both added volumes must have queried information")
        print("PASS: adding during refresh publishes both queried configurations")
        let knownVolumes = manager.disks
        try Data([0xff, 0xfe]).write(to: config)
        manager.loadConfig { completed += 1 }
        waitUntil("failed refresh must release its waiter") { completed == 5 }
        expect(manager.refreshError != nil && manager.disks == knownVolumes, "read failure must preserve the latest known volumes and expose its error")
        try "\(uuid):\(newTarget)\n".write(to: config, atomically: true, encoding: .utf8)
        manager.loadConfig { completed += 1 }
        waitUntil("retry query must start") { query.requests.count == 7 }
        query.release(6)
        waitUntil("successful retry must finish") { completed == 6 }
        expect(manager.refreshError == nil && manager.disks.count == 1 && !manager.isLoading, "retry must clear the error and publish the recovered configuration")
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        expect(completed == 6, "every waiter must complete exactly once across invalidation and recovery")
        print("PASS: refresh recovers after read failure and completes every waiter exactly once")

        func attached(_ id: UInt64) -> ExternalInventory {
            let volume = DriveVolume(device: "disk99s1", uuid: uuid, name: "Data", kind: "ntfs", mounted: true)
            return ExternalInventory([ExternalDrive(id: id, device: "disk99", product: "Disk", size: 1000,
                                                    solidState: nil, connection: "USB", volumes: [volume])])
        }
        manager.reconcileConnections(attached(1))
        manager.loadConfig { completed += 1 }
        waitUntil("refresh should begin before removal") { query.requests.count == 8 }
        manager.reconcileConnections(ExternalInventory([]))
        manager.reconcileConnections(attached(2))
        query.release(7)
        waitUntil("stale refresh must complete") { completed == 7 }
        expect(manager.disks[0].queryState == .connectionChanged, "a pre-removal query cannot restore eligibility after reconnect")
        manager.loadConfig { completed += 1 }
        waitUntil("a fresh request should verify the new attachment") { query.requests.count == 9 }
        manager.reconcileConnections(ExternalInventory([]))
        query.release(8)
        waitUntil("second removal must finish without reusing the old result") { completed == 8 }
        expect(!manager.disks[0].canUnmount, "a second removal while still unconfirmed invalidates the query")
        let earlier = DispatchTime.now()
        manager.reconcileConnections(attached(3))
        manager.loadConfig { completed += 1 }
        waitUntil("a subsequent query should start") { query.requests.count == 10 }
        query.release(9)
        waitUntil("fresh request must complete") { completed == 9 }
        expect(manager.disks[0].canUnmount, "a fresh volume query restores eligibility")
        let accepted = manager.reconcileConnections(ExternalInventory([]), scanStarted: earlier)
        expect(accepted == attached(3) && manager.disks[0].canUnmount, "a late scan from another window must not detach the new drive")
        print("PASS: disconnect invalidates the in-flight result without initiating another query")

        let firstLoad = DiskManager(configURL: config, queryDisk: query.query)
        firstLoad.loadConfig { completed += 1 }
        waitUntil("first refresh must start") { query.requests.count == 11 }
        let unreadable = ExternalDrive(id: 8, device: "disk98", product: "Other", size: 1000,
                                       solidState: nil, connection: "USB")
        let partial = ExternalInventory(attached(4).drives + [unreadable])
        firstLoad.reconcileConnections(partial)
        firstLoad.reconcileConnections(ExternalInventory([unreadable]))
        query.release(10)
        waitUntil("first refresh must finish") { completed == 10 }
        expect(!firstLoad.disks[0].canUnmount, "removal before the first publication invalidates the pending result")
        firstLoad.reconcileConnections(partial)
        firstLoad.loadConfig { completed += 1 }
        waitUntil("refresh after reconnect must start") { query.requests.count == 12 }
        query.release(11)
        waitUntil("volume query may independently confirm the connected drive") { completed == 11 }
        expect(firstLoad.disks[0].canUnmount, "a confirmed volume remains operable while connected")
        firstLoad.reconcileConnections(ExternalInventory([unreadable]))
        expect(!firstLoad.disks[0].canUnmount, "a different unreadable drive must not hide a physical removal")
        print("PASS: initial queries cannot restore a removed drive even with other incomplete volume lists")

        let offlineQuery = ControlledQuery(directory: directory)
        let reconnect = DiskManager(configURL: config, queryDisk: { disk in
            _ = offlineQuery.query(disk)
            throw VolumeQueryFailure.offline
        })
        reconnect.loadConfig { completed += 1 }
        waitUntil("initial offline query must start") { offlineQuery.requests.count == 1 }
        reconnect.reconcileConnections(attached(5))
        offlineQuery.release(0)
        waitUntil("overlapping offline query must finish") { completed == 12 }
        expect(reconnect.disks[0].queryState == .connectionChanged, "a late offline result cannot override a new attachment")
        reconnect.loadConfig { completed += 1 }
        waitUntil("a new independent refresh should begin") { offlineQuery.requests.count == 2 }
        offlineQuery.release(1)
        waitUntil("fresh offline query must finish") { completed == 13 }
        reconnect.reconcileConnections(attached(5))
        expect(reconnect.disks[0].queryState == .offline, "a repeated snapshot cannot undo a later offline query")
        reconnect.reconcileConnections(ExternalInventory([]))
        reconnect.reconcileConnections(partial)
        expect(reconnect.disks[0].queryState == .offline, "incomplete ownership must not suggest reconnection")
        reconnect.reconcileConnections(attached(4))
        expect(reconnect.disks[0].queryState == .connectionChanged, "the first unique ownership confirms reconnection")
        print("PASS: reconnect invalidates stale offline results only after unique ownership is established")

        let lateFirstScan = DiskManager(configURL: config, queryDisk: { disk in
            _ = offlineQuery.query(disk)
            throw VolumeQueryFailure.offline
        })
        let earlierScan = DispatchTime.now()
        lateFirstScan.loadConfig()
        waitUntil("newer offline query began") { offlineQuery.requests.count == 3 }
        lateFirstScan.reconcileConnections(attached(5), scanStarted: earlierScan)
        offlineQuery.release(2)
        waitUntil("newer offline query completed") { !lateFirstScan.isLoading }
        expect(lateFirstScan.disks[0].queryState == .offline, "an earlier scan cannot establish reconnection")
        expect(lateFirstScan.latestScan?.inventory.drives.first?.mountState == .unknown,
               "late first sighting must not keep a stale mount")

        let events = ControlledQuery(directory: directory)
        let active = DiskManager(configURL: config, queryDisk: events.query)
        func mountSnapshot(_ mounted: Bool, _ path: String? = nil) -> ExternalInventory {
            var drive = attached(1).drives[0]
            drive.volumes = [DriveVolume(device: "disk99s1", uuid: uuid, name: "Data", kind: "ntfs", mounted: mounted,
                                         mount: path.map { DriveMount(path: $0, writable: true) })]
            return ExternalInventory([drive])
        }
        active.reconcileConnections(mountSnapshot(true))
        active.loadConfig()
        waitUntil("initial mounted query") { events.requests.count == 1 }
        events.release(0)
        waitUntil("initial mounted state") { !active.isLoading }
        expect(active.disks[0].canUnmount, "initial mounted disk")
        active.reconcileConnections(mountSnapshot(false))
        expect(!active.disks[0].canUnmount && !active.disks[0].canMount, "external unmount invalidates old actions")
        active.loadConfig()
        waitUntil("overlap mount change") { events.requests.count == 2 }
        active.reconcileConnections(mountSnapshot(true))
        active.reconcileConnections(mountSnapshot(false))
        var lostList = attached(1).drives[0]
        lostList.volumes = nil
        active.reconcileConnections(ExternalInventory([lostList]))
        events.release(1)
        waitUntil("old query finished") { !active.isLoading }
        expect(!active.disks[0].canUnmount, "an older query cannot undo a new unmount")
        active.reconcileConnections(mountSnapshot(true))
        active.loadConfig()
        waitUntil("independent query") { events.requests.count == 3 }
        events.release(2)
        waitUntil("restored mounted disk") { !active.isLoading }
        expect(active.disks[0].canUnmount, "independent recheck restores actions")
        active.reconcileConnections(mountSnapshot(true, "/Volumes/New"))
        expect(!active.disks[0].canUnmount && events.requests.count == 3, "a new location invalidates without any retries")
        print("PASS: same-attachment mount changes invalidate stale volume actions without new commands")

        var remaining = attached(1).drives[0]
        remaining.volumes = [DriveVolume(device: "disk99s2", uuid: UUID().uuidString, name: "Other",
                                         kind: "hfs", mounted: false)]
        active.loadConfig()
        waitUntil("query while the old member is present") { events.requests.count == 4 }
        active.reconcileConnections(mountSnapshot(false))
        active.reconcileConnections(ExternalInventory([remaining]))
        events.release(3)
        waitUntil("query after one member disappeared") { !active.isLoading }
        expect(!active.disks[0].canUnmount, "another member must not erase the unmount observation")
        active.reconcileConnections(mountSnapshot(true))
        active.loadConfig()
        waitUntil("independent query after return") { events.requests.count == 5 }
        events.release(4)
        waitUntil("confirmed mount after return") { !active.isLoading }
        expect(active.disks[0].canUnmount, "fresh query can restore the volume")
        let startedBeforeQuery = DispatchTime.now()
        active.loadConfig()
        waitUntil("newer query is still pending") { events.requests.count == 6 }
        active.reconcileConnections(ExternalInventory([remaining]), scanStarted: startedBeforeQuery)
        expect(!active.disks[0].canUnmount, "a pending query cannot keep the disappeared member operable")
        events.release(5)
        waitUntil("independent verification after an earlier scan") { !active.isLoading }
        expect(active.disks[0].canUnmount, "the later query can still confirm the volume")
        active.reconcileConnections(ExternalInventory([remaining]))
        expect(!active.disks[0].canUnmount, "a disappeared member must lose actions on the same drive")
        print("PASS: disappearance of a single member invalidates both current and pending observations")
    }
}
