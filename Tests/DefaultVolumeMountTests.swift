import Foundation

private func waitUntil(_ ready: () -> Bool) {
    let deadline = Date().addingTimeInterval(5)
    while !ready() {
        precondition(Date() < deadline, "timed out waiting for the simulated mount")
        RunLoop.main.run(until: Date().addingTimeInterval(0.01))
    }
}

@main
struct DefaultVolumeMountTests {
    @MainActor
    static func main() throws {
        let files = FileManager.default
        let directory = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try files.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: directory) }
        let config = directory.appendingPathComponent(Constants.configFileName)
        let uuid = UUID().uuidString
        let location = DriveMount(path: directory.appendingPathComponent("Data 1").path, writable: false)
        func data(_ mediaID: UInt64?, mounted: Bool? = false, mount: DriveMount? = nil) -> DriveVolume {
            DriveVolume(device: "disk42s1", uuid: uuid, name: "Data", kind: "ntfs",
                        mounted: mounted, mount: mount, mediaID: mediaID)
        }
        let target = data(700)
        let mounted = data(700, mounted: true, mount: location)
        let sibling = DriveVolume(device: "disk42s2", uuid: UUID().uuidString, name: "Data", kind: "hfs",
                                  mounted: false, mediaID: 701)
        let hidden = DriveVolume(device: "disk42s3", uuid: nil, name: "EFI", kind: "msdos",
                                 mounted: false, isHidden: true, mediaID: 702)
        let drive = ExternalDrive(id: 70, device: "disk42", product: "Portable", size: 1000,
                                  solidState: nil, connection: "USB", volumes: [sibling, target, hidden])
        precondition(drive.mountCandidates == [sibling, target])
        var partial = drive
        partial.volumes = [sibling, mounted, hidden]
        precondition(partial.mountState == .mounted && partial.mountCandidates == [sibling])
        var uncertain = drive
        uncertain.volumes = [hidden, data(700, mounted: nil)]
        precondition(uncertain.mountCandidates.isEmpty)

        // The same BSD name and UUID can be reused by a different IOMedia object.
        func checkFailure(before: DriveVolume, after: DriveVolume? = nil, reply: DiskRequest.Reply = .success,
                          requests: Int) {
            var count = 0
            let operation = DefaultVolumeMount(inspect: { _, _ in
                if count == 0 { return [sibling, before, hidden] }
                return after.map { [sibling, $0, hidden] }
            }, request: { selected, _ in
                precondition(selected == target)
                count += 1
                return reply
            })
            let result = operation.run(drive, volume: target, deadline: .now() + 5)
            switch result {
            case .failed(let reason), .rejected(let reason): precondition(!reason.isEmpty && reply != .timedOut)
            case .timedOut: precondition(reply == .timedOut)
            case .mounted: fatalError("mount was not verified")
            }
            precondition(count == requests)
        }
        for before in [data(900), data(700, mounted: nil), mounted] {
            checkFailure(before: before, requests: 0)
        }
        let invalid = DriveMount(path: "/", writable: true)
        for after in [nil, target, data(900, mounted: true, mount: location), data(700, mounted: true),
                      data(700, mounted: true, mount: invalid)] {
            checkFailure(before: target, after: after, requests: 1)
        }
        for reply in [DiskRequest.Reply.busy, .changed, .failed, .timedOut] {
            checkFailure(before: target, after: mounted, reply: reply, requests: 1)
        }
        print("PASS: only a confirmed path on the selected media can establish a successful system mount")

        var current = target
        var queryTimedOut = false
        var offline = false
        let manager = DiskManager(configURL: config, queryDisk: { disk in
            precondition(disk.uuid == uuid)
            if queryTimedOut { throw VolumeQueryFailure.timedOut }
            if offline { throw VolumeQueryFailure.offline }
            var result = disk
            result.device = current.device
            result.isMounted = current.mounted == true
            result.currentMount = current.mount?.path ?? ""
            return result
        }, executeCommand: { _, _, _ in fatalError("unexpected system command") })
        func refresh() {
            var done = false
            manager.loadConfig { done = true }
            waitUntil { done }
        }
        @MainActor func expectRejected(_ volume: DriveVolume, on requested: ExternalDrive) {
            let forbidden = DefaultVolumeMount(inspect: { _, _ in fatalError("unexpected inspection") },
                                                request: { _, _ in fatalError("unexpected mount") })
            var result: DefaultVolumeMount.Outcome?
            manager.mountDefault(requested, volume: volume, using: forbidden) { result = $0 }
            guard case .rejected(let reason)? = result, !reason.isEmpty else { fatalError("expected rejection") }
        }
        try Data().write(to: config)
        refresh()
        expectRejected(target, on: drive)
        manager.reconcileConnections(ExternalInventory([uncertain]))
        expectRejected(data(700, mounted: nil), on: uncertain)
        expectRejected(target, on: drive)
        uncertain.volumes = [data(nil)]
        manager.reconcileConnections(ExternalInventory([uncertain]))
        expectRejected(data(nil), on: uncertain)
        manager.reconcileConnections(ExternalInventory([drive]))
        expectRejected(hidden, on: drive)
        let operation = DefaultVolumeMount(inspect: { requested, _ in
            precondition(requested.id == drive.id && !Thread.isMainThread)
            return [sibling, current, hidden]
        }, request: { selected, _ in
            precondition(selected == target && current == target)
            current = mounted
            return .success
        })
        var outcome: DefaultVolumeMount.Outcome?
        manager.mountDefault(drive, volume: target, using: operation) { outcome = $0 }
        waitUntil { outcome != nil && !manager.isLoading }
        precondition(outcome == .mounted(location) && manager.disks.isEmpty)
        let unchanged = try Data(contentsOf: config)
        precondition(unchanged.isEmpty)
        expectRejected(target, on: drive)
        print("PASS: a read-only system mount selects one same-named volume without adding a configuration")

        current = target
        let contents = "\(uuid):~/umt-test-\(uuid)\n"
        try contents.write(to: config, atomically: true, encoding: .utf8)
        var unnamed = drive
        let unknownID = DriveVolume(device: "disk99s1", uuid: nil, name: "Data", kind: "ntfs",
                                    mounted: false, mediaID: 899)
        unnamed.volumes = [unknownID]
        manager.reconcileConnections(ExternalInventory([unnamed]))
        offline = true
        refresh()
        precondition(manager.disks.first?.queryState == .offline)
        expectRejected(unknownID, on: unnamed)
        offline = false
        manager.reconcileConnections(ExternalInventory([drive]))
        queryTimedOut = true
        refresh()
        precondition(manager.disks.first?.requiresManualRefresh == true)
        expectRejected(target, on: drive)
        queryTimedOut = false
        refresh()
        precondition(manager.disks.first?.canMount == true)
        let existing = try VolumeClaim(uuid: uuid, directory: directory)
        precondition(existing != nil)
        expectRejected(target, on: drive)
        existing?.release()
        let oldScan = DispatchTime.now()
        outcome = nil
        manager.mountDefault(drive, volume: target, using: operation) { outcome = $0 }
        precondition(manager.mountingDevice == target.device && manager.isOperating)
        let competing = try VolumeClaim(uuid: uuid, directory: directory)
        precondition(competing == nil)
        expectRejected(sibling, on: drive)
        waitUntil { outcome != nil && !manager.isLoading }
        precondition(outcome == .mounted(location) && !manager.isOperating && manager.mountingDevice == nil)
        let late = manager.reconcileConnections(ExternalInventory([drive]), scanStarted: oldScan)
        precondition(late.drives.count == 1 && late.drives[0].volumes == nil)
        precondition(manager.disks[0].canUnmount && manager.disks[0].currentMount == location.path)
        let saved = try String(contentsOf: config, encoding: .utf8)
        precondition(saved == contents)
        print("PASS: configured mounts hold the volume claim, reject reentry and refresh without changing the target")

        current = target
        refresh()
        manager.reconcileConnections(ExternalInventory([drive]))
        let timeout = DefaultVolumeMount(inspect: { _, _ in drive.volumes }, request: { _, _ in .timedOut })
        outcome = nil
        manager.mountDefault(drive, volume: target, using: timeout) { outcome = $0 }
        var refreshed = false
        manager.loadConfig { refreshed = true }
        waitUntil { outcome != nil && refreshed }
        precondition(outcome == .timedOut && manager.disks[0].requiresManualRefresh)
        manager.reconcileConnections(ExternalInventory([drive]))
        expectRejected(target, on: drive)
        print("PASS: a fresh physical inventory cannot clear a configured volume's mount timeout")

        for during in [true, false] {
            try Data().write(to: config)
            var queries = 0
            let adding = DiskManager(configURL: config, queryDisk: { disk in
                queries += 1
                var actual = disk
                actual.device = target.device
                actual.isMounted = false
                return actual
            })
            adding.reconcileConnections(ExternalInventory([drive]))
            outcome = nil
            adding.mountDefault(drive, volume: target, using: timeout) { outcome = $0 }
            // Completion is on the main thread, so saving synchronously simulates another open sheet.
            if !during { waitUntil { outcome != nil } }
            precondition(adding.addDisk(uuid: uuid, mountPoint: "~/umt-test-\(uuid)").success)
            waitUntil { outcome != nil && !adding.isLoading }
            precondition(queries == 0 && adding.disks.first?.requiresManualRefresh == true,
                         "saving a configuration must never automatically query a timed-out volume")
            adding.loadConfig()
            waitUntil { !adding.isLoading }
            precondition(queries == 1 && adding.disks.first?.canMount == true)
        }
        print("PASS: saving an open form during or after a timeout requires an independent recheck")

        let other = UUID().uuidString
        try "\(other):~/umt-test-other\n".write(to: config, atomically: true, encoding: .utf8)
        var calls = [String]()
        let lock = NSLock()
        let reopened = DiskManager(configURL: config, executeCommand: { _, args, _ in
            lock.lock()
            defer { lock.unlock() }
            calls.append(args.first == "list" ? "list" : args.last!)
            return CommandResult(outcome: .exited(1), stderr: Data("not found".utf8))
        })
        reopened.reconcileConnections(ExternalInventory([drive]))
        outcome = nil
        reopened.mountDefault(drive, volume: target, using: timeout) { outcome = $0 }
        reopened.loadConfig(recheckStopped: false)
        waitUntil { outcome != nil && !reopened.isLoading }
        precondition(calls == [other], "the fallback inventory would probe an unconfigured stalled drive")
        try contents.write(to: config, atomically: true, encoding: .utf8)
        reopened.loadConfig(recheckStopped: false)
        waitUntil { !reopened.isLoading }
        precondition(calls == [other] && reopened.disks.first?.requiresManualRefresh == true,
                     "a new window must respect a timeout for a newly discovered configuration")
        reopened.loadConfig()
        waitUntil { !reopened.isLoading }
        precondition(calls == [other, uuid, "list"], "a separate manual recheck may inspect the volume")
        print("PASS: automatic discovery cannot revisit a stalled external volume through fallback or a new UUID entry")

        calls.removeAll()
        var duringLookup: ((String) -> Void)?
        let neighbor = UUID().uuidString
        let changedConfig = DiskManager(configURL: config, executeCommand: { path, args, _ in
            let request = path == "/bin/df" ? "df" : (args.first == "list" ? "list" : args.last!)
            DispatchQueue.main.sync {
                calls.append(request)
                duringLookup?(request)
            }
            func reply(_ fields: [String: Any]) -> CommandResult {
                CommandResult(outcome: .exited(0), stdout: try! PropertyListSerialization.data(
                    fromPropertyList: fields, format: .xml, options: 0))
            }
            if request == "list" {
                return reply(["AllDisks": ["disk55s1"]])
            }
            if request == neighbor {
                return reply(["DeviceIdentifier": "disk55s1", "VolumeUUID": neighbor, "FilesystemType": "hfs"])
            }
            if request == "disk55s1" {
                return reply(["DeviceIdentifier": request, "VolumeUUID": other, "FilesystemType": "hfs",
                              "MountPoint": location.path])
            }
            return CommandResult(outcome: request == uuid ? .timedOut : .exited(1), stderr: Data("lookup failed".utf8))
        })
        changedConfig.reconcileConnections(ExternalInventory([drive]))
        changedConfig.loadConfig()
        waitUntil { !changedConfig.isLoading }
        precondition(changedConfig.deleteDisk(uuid: uuid))
        precondition(changedConfig.addDisk(uuid: other, mountPoint: "~/umt-test-other").success)
        waitUntil { !changedConfig.isLoading }
        precondition(calls == [uuid, other], "a fallback would revisit the still-connected volume after removal")
        var unidentified = drive
        unidentified.volumes = [unknownID]
        changedConfig.reconcileConnections(ExternalInventory([unidentified]))
        changedConfig.loadConfig(recheckStopped: false)
        waitUntil { !changedConfig.isLoading }
        precondition(calls == [uuid, other, other], "a missing UUID does not prove the stopped volume was removed")
        changedConfig.reconcileConnections(ExternalInventory([]))
        changedConfig.loadConfig(recheckStopped: false)
        waitUntil { !changedConfig.isLoading }
        let sequence = [other, "list", "disk55s1", "df"]
        precondition(calls.suffix(4) == sequence, "a fresh empty inventory permits fallback")
        for (index, step) in sequence.dropLast().enumerated() {
            calls.removeAll()
            changedConfig.reconcileConnections(ExternalInventory([]))
            duringLookup = { if $0 == step { changedConfig.reconcileConnections(ExternalInventory([drive])) } }
            changedConfig.loadConfig(recheckStopped: false)
            waitUntil { !changedConfig.isLoading }
            duringLookup = nil
            precondition(calls == Array(sequence.prefix(index + 1)) &&
                         changedConfig.disks.first?.queryFailureMessage == "lookup failed",
                         "a returning volume must block the next command during fallback")
        }
        changedConfig.reconcileConnections(ExternalInventory([]))
        duringLookup = { if $0 == "list" { changedConfig.reconcileConnections(ExternalInventory([drive])) } }
        precondition(changedConfig.addDisk(uuid: neighbor, mountPoint: "~/umt-test-neighbor").success)
        waitUntil { !changedConfig.isLoading }
        duringLookup = nil
        precondition(changedConfig.disks.last?.canMount == true,
                     "an interrupted inventory does not invalidate an independent successful lookup")
        calls.removeAll()
        try contents.write(to: config, atomically: true, encoding: .utf8)
        changedConfig.loadConfig(recheckStopped: false)
        waitUntil { !changedConfig.isLoading }
        precondition(calls.isEmpty && changedConfig.disks.first?.isTimeout == true,
                     "an externally restored configuration must retain the query timeout")
        print("PASS: removing a configuration cannot bypass a volume query timeout through fallback or reload")
    }
}
