import Foundation

private func waitUntil(_ ready: () -> Bool) {
    let deadline = Date().addingTimeInterval(5)
    while !ready() {
        precondition(Date() < deadline, "timed out waiting for a simulated operation")
        RunLoop.main.run(until: Date().addingTimeInterval(0.01))
    }
}

private func expectFailure(_ outcome: DriveEjection.Outcome?) {
    guard case .failed(let reason)? = outcome, !reason.isEmpty else { fatalError("expected an explanation") }
}

@main
struct DriveEjectionTests {
    @MainActor
    static func main() throws {
        let files = FileManager.default
        let directory = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try files.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: directory) }
        let config = directory.appendingPathComponent(Constants.configFileName)
        let first = UUID().uuidString, second = UUID().uuidString, other = UUID().uuidString
        let devices = [first: "disk20s1", second: "disk32s1", other: "disk21s1"]
        let contents = [first, second, other].map { "\($0):~/Mounted/\($0)\n" }.joined()
        try contents.write(to: config, atomically: true, encoding: .utf8)
        var queryFailure: VolumeQueryFailure?
        var unmountedIDs = Set<String>()
        let manager = DiskManager(configURL: config, queryDisk: { disk in
            if disk.uuid == second, let queryFailure { throw queryFailure }
            var actual = disk
            actual.device = devices[disk.uuid]!
            actual.isMounted = !unmountedIDs.contains(disk.uuid)
            actual.currentMount = actual.isMounted ? actual.mountPoint : ""
            return actual
        }, executeOperation: { _, _ in (false, "simulated refusal") },
           executeCommand: { _, _, _ in fatalError("unexpected system command") })
        func refresh() {
            var done = false
            manager.loadConfig { done = true }
            waitUntil { done }
        }
        @MainActor func expectRejected(_ drive: ExternalDrive) {
            let forbidden = DriveEjection { _, _, _ in fatalError("a conflicting request reached the drive") }
            var rejection: DriveEjection.Outcome?
            manager.eject(drive, using: forbidden) { rejection = $0 }
            waitUntil { rejection != nil }
            guard case .rejected(let reason)? = rejection, !reason.isEmpty else { fatalError("expected rejection") }
        }
        queryFailure = .timedOut
        refresh()
        precondition(manager.disks[1].isTimeout && manager.disks[1].device.isEmpty)
        let unidentified = DriveVolume(device: "disk32s1", uuid: nil, name: "B", kind: "apfs", mounted: true)
        expectRejected(ExternalDrive(id: 70, device: "disk20", product: "Portable", size: 1000,
            solidState: nil, connection: "USB", volumes: [unidentified]))
        queryFailure = nil
        refresh()
        let original = manager.disks
        precondition(original.count == 3 && original.allSatisfy(\.canUnmount))
        let unmanaged = ExternalDrive(id: 80, device: "disk80", product: "Portable", size: 1000,
            solidState: nil, connection: "USB", volumes: [
                DriveVolume(device: "disk80s1", uuid: UUID().uuidString, name: "Data", kind: "hfs", mounted: false)
            ], health: DriveHealth(status: .normal, temperature: 29, model: "Drive model"))
        var mounted = unmanaged
        mounted.volumes = [DriveVolume(device: "disk80s1", uuid: unmanaged.volumes![0].uuid,
                                       name: "Data", kind: "hfs", mounted: true)]
        var uncertain = unmanaged
        uncertain.volumes = [DriveVolume(device: "disk80s1", uuid: nil, name: "Data", kind: "hfs", mounted: nil)]
        var empty = unmanaged
        empty.volumes = []
        var unreadable = unmanaged
        unreadable.volumes = nil
        var mixed = unmanaged
        mixed.volumes?.append(DriveVolume(device: "disk80s2", uuid: nil, name: "Aux", kind: "apfs",
                                           mounted: true, isHidden: true))
        precondition(mixed.mountState == .mounted && mixed.visibleVolumes == unmanaged.volumes)
        for drive in [unmanaged, uncertain, empty, unreadable] {
            precondition(drive.mountState == (drive == unmanaged ? .unmounted : .unknown))
            expectRejected(drive)
        }
        var partialState = unmanaged
        partialState.volumes?.append(contentsOf: uncertain.volumes!)
        precondition(partialState.mountState == .unknown)
        var result: DriveEjection.Outcome?
        var report = unmanaged
        report.health = nil
        let sibling = ExternalDrive(id: 81, device: "disk81", product: "Portable", size: 1000,
                                    solidState: nil, connection: "USB", volumes: mounted.volumes)
        var connected = [report, sibling]
        var probes = [UInt64]()
        for _ in 0..<2 {
            // Each launch starts from a fresh manager, without an eject in that process.
            let fresh = DiskManager(configURL: config)
            let window = ExternalDriveStore(scan: { _ in connected }, read: { id, _ in
                probes.append(id)
                return DriveHealth(status: .normal, temperature: 30)
            })
            window.manager = fresh
            window.setBrowsing(true)
            waitUntil { !window.isLoading }
            precondition(window.inventory.drives.map(\.mountState) == [.unmounted, .mounted])
            window.refresh(manual: true)
            waitUntil { !window.isLoading }
            precondition(window.inventory.drives.map(\.mountState) == [.unmounted, .mounted])
            fresh.eject(report, using: DriveEjection { _, _, _ in fatalError("unmounted target") }) { result = $0 }
            guard case .rejected? = result else { fatalError("unmounted drive still accepts Eject") }
        }
        precondition(probes == Array(repeating: sibling.id, count: 4))
        let secondWindow = ExternalDriveStore(scan: { _ in connected }, read: { _, _ in .init() })
        secondWindow.manager = manager
        connected = [mounted]
        secondWindow.refresh()
        waitUntil { !secondWindow.isLoading }
        precondition(secondWindow.inventory.drives[0].mountState == .mounted)
        let previousScan = DispatchTime.now()
        result = nil
        manager.eject(mounted, using: DriveEjection { _, _, _ in .success }) { result = $0 }
        waitUntil { result != nil }
        precondition(result == .ejected && manager.disks == original)
        let late = manager.reconcileConnections(ExternalInventory([mounted]), scanStarted: previousScan)
        precondition(late.drives.first?.mountState != .mounted)
        expectRejected(mounted)
        let otherWindow = ExternalDriveStore(scan: { _ in connected }, read: { _, _ in .init() })
        otherWindow.manager = manager
        for snapshot in [report, unreadable, mounted, report, mounted] {
            connected = [snapshot]
            otherWindow.refresh(manual: true)
            waitUntil { !otherWindow.isLoading }
            precondition(otherWindow.inventory.drives.first?.mountState == snapshot.mountState)
            precondition(secondWindow.inventory.drives.first?.mountState == snapshot.mountState)
        }
        print("PASS: cold starts, refresh and every window follow observed mounts, never an eject receipt")

        let target = ExternalDrive(id: 70, device: "disk20", product: "Portable", size: 1000,
            solidState: nil, connection: "USB", volumes: [
                DriveVolume(device: "disk20s1", uuid: first, name: "A", kind: "hfs", mounted: true),
                DriveVolume(device: "disk32s1", uuid: second, name: "System", kind: "apfs", mounted: true, isHidden: true)
            ])
        precondition(DriveEjection.canUnmount(target, current: target.volumes))
        precondition(!DriveEjection.canUnmount(target, current: nil))
        precondition(!DriveEjection.canUnmount(target, current: []))
        precondition(!DriveEjection.canUnmount(target, current: target.volumes! + [unidentified]))
        precondition(!DriveEjection.canUnmount(mixed, current: mounted.volumes))
        precondition(target.visibleVolumes?.map(\.name) == ["A"] && target.volumeSummary == "HFS+")
        precondition(ExternalInventory([target]).owner(of: second)?.id == target.id)
        for reply in [DriveEjection.Reply.busy, .changed, .timedOut, .failed, .notMounted] {
            var attempts = 0
            let failure = DriveEjection { drive, step, _ in
                precondition(drive == target && step == .unmount)
                attempts += 1
                return reply
            }
            let outcome = failure.run(target, deadline: .now() + 5)
            if reply == .timedOut { precondition(outcome == .timedOut) }
            else { expectFailure(outcome) }
            precondition(attempts == 1, "never retry or eject after an unsuccessful whole-drive unmount")
        }

        var connectedID = target.id
        var ejected = false
        let replaced = DriveEjection { drive, step, _ in
            guard drive.id == connectedID else { return .changed }
            if step == .unmount { connectedID += 1 }
            else { ejected = true }
            return .success
        }
        expectFailure(replaced.run(target, deadline: .now() + 5))
        precondition(!ejected, "the same BSD name now points at another attachment")

        let missing = DiskManager(configURL: directory.appendingPathComponent("missing"))
        var loaded = false
        missing.loadConfig { loaded = true }
        waitUntil { loaded }
        precondition(missing.refreshError != nil && missing.disks.isEmpty)
        let forbidden = DriveEjection { _, _, _ in fatalError("unknown configuration was treated as empty") }
        result = nil
        missing.eject(target, using: forbidden) { result = $0 }
        guard case .rejected? = result else { fatalError("configuration failure must block ejection") }

        let stalled = DispatchSemaphore(value: 0), resume = DispatchSemaphore(value: 0)
        let returned = DispatchSemaphore(value: 0)
        var completions = 0
        manager.reconcileConnections(ExternalInventory([mounted]))
        let slow = DriveEjection(timeout: 0.15) { _, step, _ in
            precondition(step == .unmount, "a late result must never advance to eject")
            stalled.signal()
            precondition(resume.wait(timeout: .now() + 5) == .success)
            returned.signal()
            return .success
        }
        result = nil
        manager.eject(mounted, using: slow) { completions += 1; result = $0 }
        waitUntil { stalled.wait(timeout: .now()) == .success }
        waitUntil { result != nil }
        precondition(result == .timedOut && manager.ejectingDriveID == nil)
        expectRejected(mounted)
        resume.signal()
        waitUntil { returned.wait(timeout: .now()) == .success }
        var scanFailed = true
        let store = ExternalDriveStore(scan: { _ in
            if scanFailed { throw ExternalDriveQuery.Failure.unreadable }
            return [mounted]
        }, read: { _, _ in fatalError("not browsing") })
        store.manager = manager
        store.refresh(manual: true)
        waitUntil { !store.isLoading }
        expectRejected(mounted)
        scanFailed = false
        for incomplete in [unreadable, empty, uncertain] {
            manager.reconcileConnections(ExternalInventory([incomplete]))
            manager.didRefreshExternalDrives(ExternalInventory([incomplete]), scanStarted: .now())
            manager.reconcileConnections(ExternalInventory([mounted]))
            expectRejected(mounted)
        }
        store.refresh()
        waitUntil { !store.isLoading }
        expectRejected(mounted)
        store.refresh(manual: true)
        waitUntil { !store.isLoading }
        result = nil
        manager.eject(mounted, using: DriveEjection { _, _, _ in .success }) { result = $0 }
        waitUntil { result != nil }
        precondition(result == .ejected && manager.disks == original && completions == 1)

        let timedOut = DriveEjection { _, _, _ in .timedOut }
        let concurrent = DiskManager(configURL: config, queryDisk: { $0 })
        var neighbor = ExternalDrive(id: 480, device: "disk480", product: "Neighbor", size: 1000,
                                 solidState: nil, connection: "USB", volumes: [
                                    DriveVolume(device: "disk480s1", uuid: nil, name: "Other", kind: "hfs", mounted: true)
                                 ])
        concurrent.reconcileConnections(ExternalInventory([mounted, neighbor]))
        let beforeTimeout = DispatchTime.now()
        result = nil
        concurrent.eject(mounted, using: timedOut) { result = $0 }
        waitUntil { result != nil }
        precondition(result == .timedOut)
        neighbor.volumes = [DriveVolume(device: "disk480s1", uuid: nil, name: "Other", kind: "hfs", mounted: false)]
        let overlapping = concurrent.reconcileConnections(ExternalInventory([mounted, neighbor]), scanStarted: beforeTimeout)
        precondition(overlapping.drives.map(\.mountState) == [.unknown, .unmounted],
                     "timeout must only discard stale state of the affected drive")
        manager.reconcileConnections(ExternalInventory([target]))
        var stale = target
        stale.volumes = []
        expectRejected(stale)
        result = nil
        manager.eject(target, using: timedOut) { result = $0 }
        var deferred = false
        manager.loadConfig { deferred = true }
        waitUntil { result != nil && deferred }
        precondition(result == .timedOut && manager.disks.prefix(2).allSatisfy { $0.isTimeout && !$0.isStateConfirmed })
        expectRejected(target)
        var reopened = false
        manager.loadConfig(recheckStopped: false) { reopened = true }
        waitUntil { reopened }
        precondition(manager.disks.prefix(2).allSatisfy(\.isTimeout))
        manager.reconcileConnections(ExternalInventory([stale]))
        manager.didRefreshExternalDrives(ExternalInventory([stale]), scanStarted: .now())
        expectRejected(stale)
        manager.reconcileConnections(ExternalInventory([target]))
        expectRejected(target)
        queryFailure = .malformed("未能核实上次超时的卷")
        refresh()
        precondition(manager.disks[1].requiresManualRefresh && !manager.disks[1].isTimeout)
        precondition(manager.disks[0].canUnmount)
        queryFailure = nil
        reopened = false
        manager.loadConfig(recheckStopped: false) { reopened = true }
        waitUntil { reopened }
        precondition(manager.disks[1].requiresManualRefresh)
        precondition(manager.disks[0].canUnmount, "a sibling's unresolved timeout cannot undo a verified volume")
        expectRejected(target)

        let ready = DriveVolume(device: "disk20s1", uuid: first, name: "A", kind: "hfs", mounted: false, mediaID: 42)
        var partialRecovery = target
        partialRecovery.volumes = [ready, target.volumes![1]]
        unmountedIDs = [first]
        queryFailure = .malformed("第二个卷仍然未能核实")
        manager.reconcileConnections(ExternalInventory([partialRecovery]))
        refresh()
        precondition(manager.disks[0].canMount && manager.disks[1].requiresManualRefresh)
        expectRejected(partialRecovery)
        let retry = DefaultVolumeMount(inspect: { _, _ in partialRecovery.volumes }, request: { selected, _ in
            precondition(selected == ready)
            return .timedOut
        })
        var mountOutcome: DefaultVolumeMount.Outcome?
        manager.mountDefault(partialRecovery, volume: ready, using: retry) { mountOutcome = $0 }
        waitUntil { mountOutcome != nil }
        precondition(mountOutcome == .timedOut, "an independently verified volume can mount while its sibling is stopped")
        precondition(manager.disks.prefix(2).allSatisfy(\.requiresManualRefresh))
        unmountedIDs = []
        manager.reconcileConnections(ExternalInventory([target]))
        refresh()
        precondition(manager.disks[0].canUnmount && manager.disks[1].requiresManualRefresh)
        expectRejected(target)
        queryFailure = nil
        refresh()
        precondition(manager.disks == original)
        print("PASS: an unreadable configuration stops ejection and a timeout requires independent verification")

        let claim = try VolumeClaim(uuid: second, directory: directory)
        precondition(claim != nil)
        expectRejected(target)
        claim?.release()
        // Exercise current but incomplete membership independently of stale
        // window rejection and of the configured-volume lock above.
        var incomplete = target
        incomplete.volumes = nil
        manager.reconcileConnections(ExternalInventory([incomplete]))
        expectRejected(incomplete)
        incomplete.volumes = [unidentified]
        manager.reconcileConnections(ExternalInventory([incomplete]))
        expectRejected(incomplete)
        manager.reconcileConnections(ExternalInventory([target]))
        for failure in [VolumeQueryFailure.timedOut, .failed("暂时无法读取卷状态")] {
            queryFailure = failure
            refresh()
            precondition(!manager.disks[1].isStateConfirmed && manager.disks[1].isTimeout == (failure == .timedOut))
            expectRejected(target)
        }
        queryFailure = nil
        refresh()
        precondition(manager.disks == original)

        // A newly attached, unmanaged drive reused the old drive's BSD names.
        manager.reconcileConnections(ExternalInventory([]))
        refresh()
        let replacement = DriveVolume(device: "disk20s1", uuid: UUID().uuidString, name: "New", kind: "hfs", mounted: true)
        let oldLock = try VolumeClaim(uuid: first, directory: directory)
        precondition(oldLock != nil)
        for (index, volumes) in [[replacement], []].enumerated() {
            let reused = ExternalDrive(id: 71 + UInt64(index), device: "disk20", product: "New", size: 1000,
                solidState: nil, connection: "USB", volumes: volumes)
            manager.reconcileConnections(ExternalInventory([reused]))
            if volumes.isEmpty {
                expectRejected(reused)
                continue
            }
            result = nil
            manager.eject(reused, using: DriveEjection { _, _, _ in .success }) { result = $0 }
            waitUntil { result != nil }
            precondition(result == .ejected && manager.disks[0].queryState == .connectionChanged)
            precondition(manager.disks.dropFirst() == original.dropFirst())
            expectRejected(reused)
        }
        oldLock?.release()
        manager.reconcileConnections(ExternalInventory([target]))
        refresh()
        precondition(manager.disks == original)
        print("PASS: missing inventory and timeouts stop ejection, reused BSD names do not claim unrelated volumes")

        manager.performOperation(uuid: other, operation: .unmount)
        precondition(manager.operatingUUIDs.contains(other))
        expectRejected(target)
        waitUntil { manager.operatingUUIDs.isEmpty }
        manager.performBatch(operation: .mount)
        precondition(manager.isBatchOperating)
        expectRejected(target)
        waitUntil { !manager.isBatchOperating }

        let started = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        var steps = 0
        let partial = DriveEjection { drive, step, _ in
            precondition(drive == target && !Thread.isMainThread)
            steps += 1
            if step == .unmount { precondition(steps == 1); return .success }
            precondition(steps == 2)
            started.signal()
            precondition(release.wait(timeout: .now() + 5) == .success)
            return .busy
        }
        result = nil
        manager.eject(target, using: partial) { result = $0 }
        waitUntil { started.wait(timeout: .now()) == .success }
        precondition(manager.ejectingDriveID == target.id && result == nil)
        for uuid in [first, second, other] {
            let lock = try VolumeClaim(uuid: uuid, directory: directory)
            precondition((lock != nil) == (uuid == other), "hold only the target drive's volume locks through eject")
            lock?.release()
        }
        expectRejected(target)
        var single: VolumeOperationResult?, batch: BatchOperationResult?
        manager.performOperation(uuid: other, operation: .unmount) { single = $0 }
        manager.performBatch(operation: .unmount) { batch = $0 }
        precondition(single?.success == false && batch?.rejectionReason != nil)
        release.signal()
        waitUntil { result != nil }
        expectFailure(result)
        precondition(steps == 2 && manager.ejectingDriveID == nil)
        precondition(manager.disks.prefix(2).allSatisfy { !$0.isStateConfirmed } && manager.disks[2] == original[2])

        refresh()
        expectRejected(target)
        manager.reconcileConnections(ExternalInventory([target]))
        result = nil
        manager.eject(target, using: DriveEjection { _, _, _ in .success }) { result = $0 }
        waitUntil { result != nil }
        precondition(result == .ejected && manager.ejectingDriveID == nil)
        precondition(manager.disks.prefix(2).allSatisfy { !$0.isStateConfirmed } && manager.disks[2] == original[2])
        let saved = try String(contentsOf: config, encoding: .utf8)
        precondition(saved == contents)
        print("PASS: whole-drive operations coordinate volume locks, preserve configuration and invalidate affected mounts")

        var current = target
        current.volumes = target.volumes!.map {
            DriveVolume(device: $0.device, uuid: $0.uuid, name: $0.name, kind: $0.kind, mounted: false, isHidden: $0.isHidden)
        }
        unmountedIDs = [first, second]
        var others: [ExternalDrive] = []
        let window = ExternalDriveStore(scan: { _ in [current] + others }, read: { _, _ in fatalError("not browsing") })
        window.manager = manager
        window.refresh(manual: true)
        waitUntil { !window.isLoading && !manager.isLoading }
        precondition(window.inventory.drives.first?.mountState == .unmounted)
        precondition(manager.disks.prefix(2).allSatisfy { $0.canMount && !$0.canUnmount })
        expectRejected(current)
        unmountedIDs = [first, second, other]
        others = [ExternalDrive(id: 94, device: "disk21", product: "Sibling", size: 1000,
                                solidState: nil, connection: "USB", volumes: [
                                    DriveVolume(device: "disk21s1", uuid: other, name: "Other", kind: "hfs", mounted: false)
                                ])]
        window.refresh(manual: true)
        waitUntil { !window.isLoading && !manager.isLoading }
        precondition(manager.disks.allSatisfy { $0.canMount && !$0.canUnmount })
        current.volumes = []
        window.refresh()
        waitUntil { !window.isLoading }
        refresh()
        precondition(manager.disks.prefix(2).allSatisfy { $0.canMount && !$0.canUnmount })
        print("PASS: the fresh volume query determines mount eligibility even after an eject")
        unmountedIDs = []
        current = target
        window.refresh(manual: true)
        waitUntil { !window.isLoading && !manager.isLoading }
        precondition(window.inventory.drives.first?.mountState == .mounted && manager.disks == original)
        result = nil
        manager.eject(target, using: DriveEjection { _, _, _ in .success }) { result = $0 }
        waitUntil { result != nil }
        precondition(result == .ejected)
        let reconnected = ExternalDrive(id: 97, device: target.device, product: target.product, size: target.size,
                                        solidState: nil, connection: "USB", volumes: target.volumes)
        current = reconnected
        window.refresh()
        waitUntil { !window.isLoading }
        precondition(manager.disks[0].queryState == .connectionChanged)
        window.refresh(manual: true)
        waitUntil { !window.isLoading && !manager.isLoading }
        precondition(manager.disks == original)
        result = nil
        manager.eject(reconnected, using: DriveEjection { _, _, _ in .success }) { result = $0 }
        waitUntil { result != nil }
        precondition(result == .ejected)
        print("PASS: manual external refresh rechecks configured volumes after remount and reconnect, including hidden volumes")
    }
}
