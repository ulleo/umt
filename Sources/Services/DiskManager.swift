import Foundation
import os.log

// MARK: - Logger

private let logger = Logger(subsystem: Constants.bundleIdentifier, category: "DiskManager")

private extension DiskInfo {
    mutating func markDriveTimeout() {
        queryState = .unconfirmed(reason: "操作超时，请稍后刷新核实卷状态")
        isTimeout = true
    }

    mutating func recordFailure(_ failure: VolumeQueryFailure) {
        queryState = failure == .offline ? .offline : .unconfirmed(reason: failure.message)
        isTimeout = failure == .timedOut
    }
}

private struct OperationExecution {
    var success: Bool
    var message: String
    var commandOutcome: CommandOutcome? = nil
    var authorizationDenied = false
    var skipped = false
    var processExited = true
}

// MARK: - Disk Manager

class DiskManager: ObservableObject {
    @Published private(set) var disks: [DiskInfo] = []
    private var attachments = DriveAttachments()
    @Published private(set) var latestScan: (started: DispatchTime, inventory: ExternalInventory)?
    private var refreshStarted = DispatchTime.now()
    private var manualRecheck: DispatchTime?
    // A removed configuration can return in this process. Retain the stop reason,
    // never the deleted target, device or last mount as evidence for the new entry.
    private struct StoppedQuery {
        let time = DispatchTime.now()
        let state: VolumeQueryState
        let isTimeout: Bool

        func apply(to disk: inout DiskInfo) {
            disk.queryState = state
            disk.isTimeout = isTimeout
        }
    }
    private var stoppedQueries: [String: StoppedQuery] = [:]
    // In-flight queries must not outlive evidence of a changed mount, even if
    // the next scan of that device is incomplete. Never use this to enable an action.
    private var invalidatedDrives: [UInt64: DispatchTime] = [:]
    private var removedDuringOperation: [String: DispatchTime] = [:]
    private var volumeScans: [UInt64: (started: DispatchTime, drive: ExternalDrive)] = [:]
    // Retain only negative evidence against older scans, never as a source of current actions.
    private var confirmedQueries: [String: (started: DispatchTime, disk: DiskInfo)] = [:]

    func hasConflictingScan(for disk: DiskInfo, since start: DispatchTime) -> Bool {
        guard disk.isStateConfirmed, !disk.requiresManualRefresh else { return false }
        if let removed = removedDuringOperation[disk.uuid], removed > start { return true }
        let newer = volumeScans.values.compactMap { $0.started > start ? $0.drive : nil }
        return !newer.isEmpty && ExternalInventory(newer).contradicts(disk)
    }

    // Keep the physical inventory and neighboring volumes. A newer volume query can
    // invalidate a stale mount in every window, but cannot establish drive membership.
    private func removingStaleMounts(from inventory: ExternalInventory, newer: [DiskInfo]) -> ExternalInventory {
        let conflicts = newer.filter { $0.queryState == .offline || inventory.contradicts($0) }
        guard !conflicts.isEmpty else { return inventory }
        return ExternalInventory(inventory.drives.map { drive in
            var updated = drive
            updated.volumes = drive.volumes?.map { volume in
                // An offline volume retains its last known BSD name, which may have been reused.
                guard conflicts.contains(where: {
                    $0.uuid == volume.uuid || ($0.isStateConfirmed && $0.device == volume.device)
                }) else { return volume }
                return DriveVolume(device: volume.device, uuid: volume.uuid, name: volume.name, kind: volume.kind,
                                   mounted: nil, isHidden: volume.isHidden, mediaID: volume.mediaID)
            }
            return updated
        })
    }

    private func recordQueries(_ observations: [DiskInfo], started: DispatchTime) {
        for disk in observations where disk.isStateConfirmed || disk.queryState == .offline {
            confirmedQueries[disk.uuid] = (started, disk)
        }
        guard let scan = latestScan, scan.started < started else { return }
        let updated = removingStaleMounts(from: scan.inventory, newer: observations)
        if updated != scan.inventory { latestScan = (scan.started, updated) }
    }

    private var changesDuringRefresh = DriveAttachments.Changes()
    private let fileLock = NSLock()
    private var refreshCompletions: [() -> Void] = []
    // Main-thread revision: a successful configuration write invalidates in-flight queries.
    private var configurationRevision = 0
    private var refreshDeferred = false
    // Only the refresh overlapping an operation can reuse its capacity or inherit a timeout.
    private var pendingRefreshResults: [String: DiskInfo] = [:]
    private var overlappingOperations: [String: (requested: DiskInfo, completedRevision: Int)] = [:]
    private var isVerifyingBatch = false
    @Published private(set) var isBatchOperating = false
    @Published private(set) var ejectingDriveID: UInt64?
    @Published private(set) var mountingDevice: String?
    private var timedOutDriveRequests: [UInt64: (time: DispatchTime, members: Set<String>)] = [:]
    var isOperating: Bool { ejectingDriveID != nil || mountingDevice != nil || isBatchOperating || !operatingUUIDs.isEmpty }
    @Published private(set) var batchResult: BatchOperationResult?
    @Published private(set) var operatingUUIDs: Set<String> = []
    @Published private(set) var operationResults: [String: VolumeOperationResult] = [:]
    @Published private(set) var authorizationFailures: [String: String] = [:]
    private let executeOperation: ((VolumeOperation, DiskInfo) -> (success: Bool, message: String))?
    @Published private(set) var isLoading = false
    @Published private(set) var refreshError: String?
    private let configURL: URL?
    private let queryDisk: ((DiskInfo) throws -> DiskInfo)?
    private let executeCommand: CommandExecuting
    private let isExecutable: (String) -> Bool
    private let operationVerificationTimeout: TimeInterval
    
    var addedUUIDs: Set<String> {
        Set(disks.map { $0.uuid })
    }
    
    private lazy var configPath: String = {
        if let configURL = self.configURL { return configURL.path }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let configDir = "\(home)/\(Constants.configDirName)"
        let configPath = "\(configDir)/\(Constants.configFileName)"
        
        do {
            if !FileManager.default.fileExists(atPath: configDir) {
                try FileManager.default.createDirectory(atPath: configDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                logger.info("创建配置目录：\(configDir)")
            }
            
            if !FileManager.default.fileExists(atPath: configPath) {
                let defaultContent = """
                # umt 配置文件
                # 格式：UUID:挂载点路径
                # 使用 diskutil info /dev/diskXsY | grep "Volume UUID" 获取 UUID
                
                """
                try defaultContent.write(toFile: configPath, atomically: true, encoding: .utf8)
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: configPath)
                logger.info("创建配置文件并设置权限 600：\(configPath)")
            } else {
                if let attrs = try? FileManager.default.attributesOfItem(atPath: configPath),
                   let perms = attrs[.posixPermissions] as? Int,
                   perms & 0o077 != 0 {
                    logger.warning("配置文件权限不安全（当前：\(String(perms, radix: 8))），建议设为 600")
                }
            }
        } catch {
            logger.error("配置文件初始化失败：\(error.localizedDescription)")
        }
        
        return configPath
    }()
    
    init(configURL: URL? = nil, queryDisk: ((DiskInfo) throws -> DiskInfo)? = nil,
         executeOperation: ((VolumeOperation, DiskInfo) -> (success: Bool, message: String))? = nil,
         executeCommand: CommandExecuting? = nil, operationVerificationTimeout: TimeInterval = VolumeOperation.verificationTimeout,
         isExecutable: @escaping (String) -> Bool = { access($0, X_OK) == 0 }) {
        self.configURL = configURL
        self.queryDisk = queryDisk
        self.executeOperation = executeOperation
        self.executeCommand = executeCommand ?? { CommandRunner().run(executable: $0, arguments: $1, timeout: $2) }
        self.isExecutable = isExecutable
        self.operationVerificationTimeout = max(0, operationVerificationTimeout)
    }
    
    // MARK: - Validation
    
    static func isValidUUID(_ uuid: String) -> Bool {
        let pattern = "^[A-F0-9]{8}-[A-F0-9]{4}-[A-F0-9]{4}-[A-F0-9]{4}-[A-F0-9]{12}$"
        return uuid.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
    }
    
    func validateMountPoint(_ path: String) -> (valid: Bool, message: String) {
        do {
            _ = try MountPolicy.targetForSaving(path)
            return (true, "")
        } catch {
            return (false, error.localizedDescription)
        }
    }
    
    /// Invalidate the shared state used for single and batch eligibility without
    /// touching the configuration or asking a disconnected volume for its status.
    @MainActor @discardableResult
    func reconcileConnections(_ inventory: ExternalInventory, scanStarted: DispatchTime = .now()) -> ExternalInventory {
        // Windows scan independently. A late result must not detach a drive that
        // another window has already identified and verified.
        if let latestScan, latestScan.started > scanStarted { return latestScan.inventory }
        invalidatedDrives = invalidatedDrives.filter { $0.value > scanStarted }
        let inventory = ExternalInventory(inventory.drives.map { drive in
            guard invalidatedDrives[drive.id] != nil else { return drive }
            var stale = drive
            stale.volumes = nil
            return stale
        })
        let currentIDs = Set(inventory.drives.map(\.id))
        volumeScans = volumeScans.filter { currentIDs.contains($0.key) }
        for drive in inventory.drives where drive.volumes?.isEmpty == false {
            volumeScans[drive.id] = (scanStarted, drive)
        }
        // Don't consume a removal from an older scan. A subsequent independent
        // sweep must still be able to invalidate a volume that remains absent.
        let newerQueries = confirmedQueries.filter { $0.value.started > scanStarted }
        let pending = isLoading && refreshStarted > scanStarted ? addedUUIDs : []
        let changes = attachments.update(inventory, preserving: pending.union(newerQueries.keys))
        if isLoading, scanStarted >= refreshStarted { changesDuringRefresh.include(changes) }
        for uuid in changes.removed.intersection(operatingUUIDs) {
            removedDuringOperation[uuid] = scanStarted
        }
        let checked = disks.map { disk in
            if newerQueries[disk.uuid] != nil { return disk }
            var checked = changes.checking(disk)
            if !operatingUUIDs.contains(disk.uuid), inventory.contradicts(checked) {
                checked.queryState = .connectionChanged
            }
            return checked
        }
        if checked != disks { disks = checked }
        let current = removingStaleMounts(from: inventory, newer: newerQueries.values.map(\.disk))
        latestScan = (scanStarted, current)
        return current
    }

    // MARK: - Config Operations
    
    func loadConfig(recheckStopped: Bool = true, completion: (() -> Void)? = nil) {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { self.loadConfig(recheckStopped: recheckStopped, completion: completion) }
            return
        }
        if let completion = completion { refreshCompletions.append(completion) }
        guard !isLoading else {
            logger.debug("已有加载任务进行中，合并完成通知")
            return
        }
        manualRecheck = recheckStopped ? .now() : nil
        if !recheckStopped {
            // Opening another window or finishing an unrelated operation is
            // not a request to retry a potentially stalled volume.
            for disk in disks where disk.requiresManualRefresh {
                pendingRefreshResults[disk.uuid] = disk
            }
        }
        isLoading = true
        refreshError = nil
        beginRefresh()
    }

    /// All visible state and revision decisions belong to the main thread.
    private func beginRefresh() {
        guard mountingDevice == nil, ejectingDriveID == nil, operatingUUIDs.isEmpty && (!isBatchOperating || isVerifyingBatch) else {
            refreshDeferred = true
            return
        }
        refreshDeferred = false
        refreshStarted = .now()
        let revision = configurationRevision
        // A queued refresh can predate an external request's timeout. Even a
        // lookup for a different UUID could probe that drive via the fallback list.
        func shouldHold(_ time: DispatchTime) -> Bool {
            guard let manualRecheck else { return true }
            return manualRecheck <= time
        }
        let stopped = timedOutDriveRequests.filter { shouldHold($0.value.time) }
        let stoppedUUIDs = Set(stopped.values.flatMap(\.members))
        let held = stoppedQueries.filter { shouldHold($0.value.time) }
        func canEnumerate() -> Bool {
            guard let scan = self.latestScan else { return held.isEmpty }
            guard held.values.allSatisfy({ scan.started > $0.time }) else { return false }
            for drive in scan.inventory.drives {
                guard stopped[drive.id] == nil else { return false }
                if held.isEmpty { continue }
                guard let volumes = drive.volumes else { return false }
                for volume in volumes {
                    guard let uuid = volume.uuid, held[uuid] == nil else { return false }
                }
            }
            return true
        }
        let pendingAtStart = pendingRefreshResults
        DispatchQueue.global().async { [weak self] in
            guard let self = self else { return }
            
            self.fileLock.lock()
            defer { self.fileLock.unlock() }
            
            var pending = pendingAtStart
            var newDisks: [DiskInfo] = []
            var seenUUIDs: Set<String> = []

            let content: String
            do {
                content = try String(contentsOfFile: self.configPath, encoding: .utf8)
            } catch {
                logger.error("配置文件无法读取：\(error.localizedDescription)")
                self.finishRefresh(revision: revision, error: "无法读取挂载配置：\(error.localizedDescription)")
                return
            }

            let lines = content.components(separatedBy: "\n")
            for line in lines {
                if let entry = Self.configurationEntry(line) {
                    let uuid = entry.uuid
                    let mountPoint = entry.mountPoint

                    // An entry saved outside this window may not be in the previous disk list.
                    if pending[uuid] == nil, stoppedUUIDs.contains(uuid) || held[uuid] != nil {
                        var disk = DiskInfo(uuid: uuid, volumeName: "", mountPoint: mountPoint, device: "",
                                            currentMount: "", isMounted: false, hasConfirmedInformation: false)
                        if let stop = held[uuid] {
                            stop.apply(to: &disk)
                        } else {
                            disk.markDriveTimeout()
                        }
                        pending[uuid] = disk
                    }
                    // Even normalizing the configured directory can access a stalled mount.
                    if var stopped = pending[uuid], !stopped.isStateConfirmed {
                        guard seenUUIDs.insert(uuid).inserted else { continue }
                        // Expose the saved spelling without walking an unresponsive filesystem.
                        if !mountPoint.utf8.elementsEqual(stopped.mountPoint.utf8) {
                            stopped.mountPoint = mountPoint
                            let reason = (stopped.queryFailureMessage ?? "卷状态未确认") + "；已保存的目标挂载点尚未核实"
                            stopped.queryState = stopped.requiresManualRefresh ? .manualRefreshRequired(reason: reason)
                                : .unconfirmed(reason: reason)
                        }
                        newDisks.append(stopped)
                        continue
                    }

                    guard let normalizedMountPoint = try? MountPoint.normalize(mountPoint) else {
                        logger.warning("跳过无效的挂载点：\(mountPoint)")
                        continue
                    }
                    
                    guard seenUUIDs.insert(uuid).inserted else { continue }
                    let newDisk = DiskInfo(
                        uuid: uuid,
                        volumeName: "",
                        mountPoint: normalizedMountPoint,
                        device: "",
                        currentMount: "",
                        isMounted: false,
                        usage: nil,
                        queryState: .unconfirmed(reason: "尚未查询"),
                        hasConfirmedInformation: false
                    )
                    newDisks.append(newDisk)
                }
            }
            
            self.queryDiskInfo(disks: newDisks, revision: revision, pending: pending,
                               excluding: stoppedUUIDs.union(held.keys), canEnumerate: canEnumerate) { queriedDisks in
                self.finishRefresh(revision: revision, disks: queriedDisks)
            }
        }
    }
    
    // A later edit or operation on a different volume may restart the refresh again.
    // Keep observations taken since this volume's most recent operation completed.
    private func canKeepObservation(for uuid: String, revision: Int) -> Bool {
        !operatingUUIDs.contains(uuid) && revision >= (overlappingOperations[uuid]?.completedRevision ?? 0)
    }

    private func finishRefresh(revision: Int, disks: [DiskInfo]? = nil, error: String? = nil) {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { self.finishRefresh(revision: revision, disks: disks, error: error) }
            return
        }
        guard revision == configurationRevision else {
            // Timeouts were recorded separately. Never copy a stopped entry's
            // old device and mount into a configuration saved during this refresh.
            for disk in disks ?? [] where canKeepObservation(for: disk.uuid, revision: revision) {
                if disk.isStateConfirmed && disk.usage != nil && !changesDuringRefresh.removed.contains(disk.uuid) {
                    pendingRefreshResults[disk.uuid] = disk
                }
            }
            beginRefresh()
            return
        }
        if let disks = disks {
            self.disks = disks.map { observation in
                var disk = changesDuringRefresh.checking(observation)
                if hasConflictingScan(for: disk, since: refreshStarted) {
                    disk.queryState = .connectionChanged
                }
                guard !disk.isStateConfirmed else { return disk }
                let prior = self.disks.first(where: { $0.uuid == disk.uuid })
                // A failed manual lookup is not confirmation. Keep the new
                // diagnostic, even if there was never a readable first sample.
                if prior?.requiresManualRefresh == true || stoppedQueries[disk.uuid] != nil,
                   disk.queryState != .offline, !disk.requiresManualRefresh,
                   let reason = disk.queryFailureMessage {
                    disk.queryState = .manualRefreshRequired(reason: reason)
                }
                guard var previous = prior, previous.hasConfirmedInformation else { return disk }
                previous.mountPoint = disk.mountPoint
                previous.queryState = disk.queryState
                previous.isTimeout = disk.isTimeout
                return previous
            }
            let configured = addedUUIDs
            confirmedQueries = confirmedQueries.filter { configured.contains($0.key) }
            recordQueries(self.disks, started: refreshStarted)
        }
        if disks != nil {
            // A sibling's failed query must not put a verified volume back on hold.
            let verified = Set(self.disks.filter { $0.isStateConfirmed || $0.queryState == .offline }.map(\.uuid))
            for uuid in verified { stoppedQueries.removeValue(forKey: uuid) }
            timedOutDriveRequests = timedOutDriveRequests.compactMapValues { timeout in
                guard !timeout.members.isEmpty else { return timeout } // No UUID: require an external scan.
                let pending = timeout.members.subtracting(verified)
                return pending.isEmpty ? nil : (timeout.time, pending)
            }
        }
        for (uuid, operation) in overlappingOperations {
            guard let result = operationResults[uuid], result.success else { continue }
            let current = self.disks.first { $0.uuid == uuid }
            if let reason = result.operation.finalRefreshFailure(requested: operation.requested, current: current, error: error) {
                operationResults[uuid]?.verificationFailure = reason
            }
        }
        pendingRefreshResults.removeAll()
        changesDuringRefresh = DriveAttachments.Changes()
        overlappingOperations.removeAll()
        refreshError = error
        isLoading = false
        let completions = refreshCompletions
        refreshCompletions.removeAll()
        completions.forEach { $0() }
    }

    private func queryDiskInfo(disks: [DiskInfo], revision: Int? = nil, pending: [String: DiskInfo] = [:],
                               excluding stopped: Set<String> = [], canEnumerate: @escaping () -> Bool = { true },
                               previous: DiskInfo? = nil, deadline: TimeInterval? = nil,
                               completion: @escaping ([DiskInfo]) -> Void) {
        let group = DispatchGroup()
        let lock = NSLock()
        let verifying = revision == nil
        func makeQuery(forInventory: Bool) -> VolumeQuery {
            var query = VolumeQuery(deadline: deadline, execute: self.executeCommand)
            query.canStart = {
                guard let revision else { return true }
                return DispatchQueue.main.sync {
                    revision == self.configurationRevision && (!forInventory || canEnumerate())
                }
            }
            return query
        }
        let query = makeQuery(forInventory: false)
        var results: [String: Result<DiskInfo, VolumeQueryFailure>] = [:]
        var fallbacks: [VolumeQuery.InventoryFallback] = []
        func record(_ result: Result<DiskInfo, VolumeQueryFailure>, for disk: DiskInfo) {
            // A batch can reach this volume before the other refresh queries finish.
            // Stop queued work immediately, keeping the current configuration and last known details.
            if let revision = revision, case .failure(.timedOut) = result {
                DispatchQueue.main.async {
                    guard self.canKeepObservation(for: disk.uuid, revision: revision) else { return }
                    let stop = StoppedQuery(state: .unconfirmed(reason: VolumeQueryFailure.timedOut.message), isTimeout: true)
                    self.stoppedQueries[disk.uuid] = stop
                    guard let index = self.disks.firstIndex(where: { $0.uuid == disk.uuid }) else { return }
                    var stopped = self.disks[index]
                    stop.apply(to: &stopped)
                    self.pendingRefreshResults[disk.uuid] = stopped
                    self.disks[index] = stopped
                }
            }
            lock.lock()
            results[disk.uuid] = result
            lock.unlock()
        }
        func confirmed(_ observation: DiskInfo, for disk: DiskInfo) throws -> DiskInfo {
            var queried = observation
            if queried.isTimeout { throw VolumeQueryFailure.timedOut }
            guard queried.uuid.uppercased() == disk.uuid.uppercased() else {
                throw VolumeQueryFailure.malformed("卷 UUID 与请求不一致")
            }
            if verifying && !queried.hasSameIdentity(as: disk) {
                throw VolumeQueryFailure.failed("设备或文件系统已变化，无法核实原卷状态，请刷新后重试")
            }
            queried.uuid = disk.uuid
            queried.mountPoint = disk.mountPoint
            let remaining = deadline.map { $0 - ProcessInfo.processInfo.systemUptime } ?? 3
            guard remaining > 0 else { throw VolumeQueryFailure.timedOut }
            try queried.observeMountLocation(previous: previous, timeout: remaining)
            queried.queryState = .confirmed
            queried.hasConfirmedInformation = true
            return queried
        }
        for disk in disks {
            let recent = pending[disk.uuid]
            if recent?.isStateConfirmed == false { continue }
            let purpose: VolumeQuery.RefreshPurpose = verifying ? .verification :
                .display(recent: recent, allowInventory: false)
            group.enter()
            DispatchQueue.global().async {
                let result: Result<DiskInfo, VolumeQueryFailure>
                do {
                    let observation = try self.queryDisk?(disk) ?? query.refresh(disk, for: purpose)
                    result = .success(try confirmed(observation, for: disk))
                } catch let fallback as VolumeQuery.InventoryFallback {
                    lock.lock()
                    fallbacks.append(fallback)
                    lock.unlock()
                    result = .failure(fallback.failure)
                } catch let failure as VolumeQueryFailure {
                    result = .failure(failure)
                } catch {
                    result = .failure(.failed(error.localizedDescription))
                }
                record(result, for: disk)
                group.leave()
            }
        }
        group.notify(queue: .global()) {
            // An inventory walks every device. Wait for all direct lookups, including df,
            // and share at most one scan among the volumes whose UUID lookup failed.
            let timedOut = results.values.contains { if case .failure(.timedOut) = $0 { return true }; return false }
            if !fallbacks.isEmpty && !timedOut && pending.values.allSatisfy(\.isStateConfirmed) {
                let direct = results.values.compactMap { try? $0.get() }
                let inventory = makeQuery(forInventory: true).refreshFromInventory(fallbacks, confirmed: direct, excluding: stopped)
                for disk in direct {
                    if let observed = inventory[disk.uuid] { record(observed, for: disk) }
                }
                // Publish failures before resolving any recovered mount's potentially slow path.
                for item in fallbacks {
                    if case .failure(let failure)? = inventory[item.configured.uuid] {
                        record(.failure(failure), for: item.configured)
                    }
                }
                for item in fallbacks {
                    let disk = item.configured
                    guard case .success(let observed)? = inventory[disk.uuid] else { continue }
                    do {
                        record(.success(try confirmed(observed, for: disk)), for: disk)
                    } catch {
                        record(.failure(error as? VolumeQueryFailure ?? .failed(error.localizedDescription)), for: disk)
                    }
                }
            }
            let ordered = disks.map { disk in
                switch results[disk.uuid] {
                case .success(let queried): return queried
                case .failure(let failure):
                    var unknown = disk
                    unknown.recordFailure(failure)
                    return unknown
                case nil: return disk
                }
            }
            DispatchQueue.main.async { completion(ordered) }
        }
    }

    private enum OperationIneligibility {
        case missingConfiguration, unconfirmedState, alreadyMounted, notMounted

        func message(forBatch: Bool) -> String {
            switch self {
            case .missingConfiguration:
                return forBatch ? "挂载配置已删除" : "卷状态未确认，请刷新后重试"
            case .unconfirmedState:
                return "卷状态未确认，请刷新后重试"
            case .alreadyMounted:
                return forBatch ? "卷已挂载" : "卷已挂载，请使用重新挂载"
            case .notMounted:
                return "卷未挂载"
            }
        }
    }

    /// Both entry paths use the same volume eligibility; busy checks belong to the coordinator.
    private func operationIneligibility(_ disk: DiskInfo?, operation: VolumeOperation) -> OperationIneligibility? {
        guard let disk = disk else { return .missingConfiguration }
        guard disk.isStateConfirmed else { return .unconfirmedState }
        if operation == .mount && !disk.canMount { return .alreadyMounted }
        if operation != .mount && !disk.canUnmount { return .notMounted }
        return nil
    }

    private enum Admission {
        case accepted(VolumeClaim)
        case rejected(String)
    }

    private func admitManual(uuid: String) -> Admission {
        let directory = URL(fileURLWithPath: configPath).deletingLastPathComponent()
        do {
            guard let claim = try VolumeClaim(uuid: uuid, directory: directory) else {
                return .rejected("该卷正在操作中，请稍后重试")
            }
            try claim.recordManual()
            return .accepted(claim)
        } catch {
            return .rejected("无法协调卷操作：" + error.localizedDescription)
        }
    }

    @MainActor
    func didRefreshExternalDrives(_ inventory: ExternalInventory, scanStarted: DispatchTime) {
        for drive in inventory.drives {
            if let timeout = timedOutDriveRequests[drive.id], scanStarted > timeout.time,
               timeout.members.isDisjoint(with: addedUUIDs),
               let volumes = drive.volumes, !volumes.isEmpty, volumes.allSatisfy({ $0.mounted != nil }) {
                timedOutDriveRequests.removeValue(forKey: drive.id)
            }
        }
        // Only an explicit refresh may recheck a reconnected configured volume.
        // Respect the same stopped-command safeguards as opening its detail.
        guard !isOperating, !isLoading, disks.contains(where: { disk in
            guard disk.queryState == .connectionChanged || inventory.owner(of: disk.uuid) != nil else { return false }
            return inventory.needsVolumeRefresh(disk, configured: disks)
        }) else { return }
        loadConfig(recheckStopped: false)
    }

    private func driveRequestRejection(_ drive: ExternalDrive, mounting volume: DriveVolume? = nil) -> String? {
        guard !isOperating, !isLoading else { return "已有磁盘操作进行中，请稍后重试。" }
        guard refreshError == nil else { return "无法核对挂载配置，请重新读取配置后再试。" }
        // A whole-drive request needs every member. An independently checked
        // volume can be mounted while a different, identified sibling is stopped.
        if let timeout = timedOutDriveRequests[drive.id], !disks.contains(where: { disk in
            !timeout.members.isEmpty && !timeout.members.contains(disk.uuid) &&
                disk.uuid == volume?.uuid && disk.device == volume?.device && disk.canMount
        }) {
            let page = timeout.members.isDisjoint(with: addedUUIDs) ? "外置硬盘" : "我的卷"
            return "上次操作超时，请稍后在“\(page)”中刷新核实。"
        }
        if let latestScan {
            guard let latest = latestScan.inventory.drives.first(where: { $0.id == drive.id }),
                  latest.device == drive.device, latest.volumes == drive.volumes else {
                return "硬盘或包含的卷已变化，请刷新外置硬盘后再试。"
            }
        }
        return nil
    }

    // Even a failed attempt can change mounts. Invalidate all windows until a fresh scan.
    private func invalidateDrive(_ drive: ExternalDrive, affected: Set<String>, timedOut: Bool) {
        invalidatedDrives[drive.id] = .now()
        if let scan = latestScan, let index = scan.inventory.drives.firstIndex(where: { $0.id == drive.id }) {
            var observed = scan.inventory.drives
            observed[index].volumes = nil
            latestScan = (scan.started, ExternalInventory(observed))
        }
        if timedOut {
            let pending = timedOutDriveRequests[drive.id]?.members ?? []
            timedOutDriveRequests[drive.id] = (.now(), affected.union(pending))
        }
        for index in disks.indices where affected.contains(disks[index].uuid) {
            if timedOut {
                disks[index].markDriveTimeout()
                if refreshDeferred { pendingRefreshResults[disks[index].uuid] = disks[index] }
            } else {
                disks[index].queryState = .connectionChanged
            }
        }
    }

    private func hasAmbiguousConfiguration(_ volume: DriveVolume) -> Bool {
        guard volume.uuid == nil else { return false }
        return disks.contains { disk in
            disk.device == volume.device ||
                ((!volume.isHidden || volume.mounted != false) && (!disk.isStateConfirmed || disk.device.isEmpty))
        }
    }

    @MainActor
    func mountDefault(_ drive: ExternalDrive, volume: DriveVolume, using mount: DefaultVolumeMount = DefaultVolumeMount(),
                      completion: @escaping (DefaultVolumeMount.Outcome) -> Void) {
        if let reason = driveRequestRejection(drive, mounting: volume) {
            completion(.rejected(reason))
            return
        }
        guard let inventory = latestScan?.inventory, volume.mediaID != nil, drive.mountCandidates.contains(volume) else {
            completion(.rejected("未确认该卷仍可挂载，请刷新后重试。"))
            return
        }
        var claim: VolumeClaim?
        var affected = Set<String>()
        if let uuid = volume.uuid {
            if let configured = disks.first(where: { $0.uuid == uuid }) {
                guard inventory.owner(of: uuid)?.id == drive.id, !configured.requiresManualRefresh else {
                    completion(.rejected("无法确认该卷，请在“我的卷”中刷新核实。"))
                    return
                }
            }
            affected.insert(uuid)
            switch admitManual(uuid: uuid) {
            case .accepted(let acquired): claim = acquired
            case .rejected(let reason):
                completion(.rejected(reason))
                return
            }
        } else if hasAmbiguousConfiguration(volume) {
            completion(.rejected("缺少卷 UUID，无法核对“我的卷”中的操作状态。"))
            return
        }

        mountingDevice = volume.device
        mount.start(drive, volume: volume) { [self] outcome in
            invalidateDrive(drive, affected: affected, timedOut: outcome == .timedOut)
            claim?.finishManual()
            mountingDevice = nil
            if refreshDeferred { beginRefresh() }
            else if !affected.isDisjoint(with: addedUUIDs) && outcome != .timedOut { loadConfig(recheckStopped: false) }
            completion(outcome)
        }
    }

    @MainActor
    func eject(_ drive: ExternalDrive, using ejection: DriveEjection = DriveEjection(),
               completion: @escaping (DriveEjection.Outcome) -> Void) {
        guard drive.mountState == .mounted else {
            completion(.rejected("未确认硬盘上有已挂载的卷，请刷新后重试。"))
            return
        }
        if let reason = driveRequestRejection(drive) {
            completion(.rejected(reason))
            return
        }
        // A synthesized APFS volume can have a different BSD unit. Never infer
        // membership from a diskN prefix or a configured volume's last device.
        let volumes = drive.volumes ?? []
        let ambiguous = volumes.contains(where: hasAmbiguousConfiguration)
        guard disks.isEmpty || (drive.volumes != nil && !ambiguous) else {
            completion(.rejected("无法确认硬盘上的卷。请核实“我的卷”中的状态，再刷新外置硬盘。"))
            return
        }
        let ids = Set(volumes.compactMap(\.uuid))
        let targets = disks.filter { ids.contains($0.uuid) }
        guard targets.allSatisfy({ $0.isStateConfirmed && !$0.isTimeout }) else {
            completion(.rejected("这块硬盘上有卷的状态尚未确认，请稍后在“我的卷”中刷新核实。"))
            return
        }
        var claims: [VolumeClaim] = []
        do {
            let directory = URL(fileURLWithPath: configPath).deletingLastPathComponent()
            for disk in targets {
                guard let claim = try VolumeClaim(uuid: disk.uuid, directory: directory) else {
                    completion(.rejected("该硬盘上的卷正在操作中，请稍后重试。"))
                    return
                }
                claims.append(claim)
            }
            for claim in claims { try claim.recordManual() }
        } catch {
            completion(.rejected("无法协调卷操作：" + error.localizedDescription))
            return
        }

        ejectingDriveID = drive.id
        ejection.start(drive) { [self] outcome in
            invalidateDrive(drive, affected: ids, timedOut: outcome == .timedOut)
            for claim in claims { claim.finishManual() }
            ejectingDriveID = nil
            if refreshDeferred { beginRefresh() }
            completion(outcome)
        }
    }

    func performBatch(operation: VolumeOperation, completion: @escaping (BatchOperationResult) -> Void = { _ in }) {
        performBatch(operation: operation, onBusy: { _ in }, completion: completion)
    }

    func performBatch(operation: VolumeOperation, onBusy: @escaping (String) -> Void,
                      completion: @escaping (BatchOperationResult) -> Void) {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { self.performBatch(operation: operation, onBusy: onBusy, completion: completion) }
            return
        }
        guard !isOperating else {
            completion(BatchOperationResult(operation: operation, items: [], rejectionReason: "已有磁盘操作进行中，请稍后重试"))
            return
        }
        let targets = disks
        var results: [BatchVolumeResult] = []
        isBatchOperating = true
        batchResult = nil

        // Decide at the user's request, before an earlier batch step can let a busy volume become free.
        var admissions: [String: Admission] = [:]
        var rejections: [String] = []
        for target in targets where operationIneligibility(target, operation: operation) == nil {
            let admission = admitManual(uuid: target.uuid)
            admissions[target.uuid] = admission
            if case .rejected(let message) = admission {
                rejections.append((target.volumeName.isEmpty ? target.uuid : target.volumeName) + "：" + message)
            }
        }
        if !rejections.isEmpty { onBusy(rejections.joined(separator: "\n")) }

        func finish() {
            self.isVerifyingBatch = true
            self.loadConfig(recheckStopped: false) {
                let verifiedResults = results.map { item -> BatchVolumeResult in
                    guard item.status == .succeeded,
                          let reason = self.operationResults[item.uuid]?.verificationFailure else { return item }
                    return BatchVolumeResult(uuid: item.uuid, volumeName: item.volumeName, status: .failed,
                        message: reason, operationResult: item.operationResult)
                }
                let result = BatchOperationResult(operation: operation, items: verifiedResults, refreshError: self.refreshError)
                self.batchResult = result
                self.isVerifyingBatch = false
                self.isBatchOperating = false
                for case .accepted(let claim) in admissions.values { claim.finishManual() }
                completion(result)
            }
            // A configuration change or user refresh may already be waiting behind this batch.
            if self.refreshDeferred { self.beginRefresh() }
        }

        func next(_ startIndex: Int) {
            var index = startIndex
            while index < targets.count {
                let target = targets[index]
                let current = self.disks.first { $0.uuid == target.uuid }
                if let reason = self.operationIneligibility(current, operation: operation) {
                    results.append(BatchVolumeResult(uuid: target.uuid, volumeName: target.volumeName,
                        status: .skipped, message: reason.message(forBatch: true), operationResult: nil))
                    index += 1
                    continue
                }
                let nextIndex = index + 1
                if case .rejected(let message) = admissions[target.uuid] {
                    results.append(BatchVolumeResult(uuid: target.uuid, volumeName: target.volumeName,
                        status: .failed, message: message, operationResult: nil))
                    index += 1
                    continue
                }
                self.startOperation(uuid: target.uuid, operation: operation, batchStep: admissions[target.uuid]) { outcome in
                    results.append(BatchVolumeResult(uuid: target.uuid, volumeName: target.volumeName,
                        status: outcome.skipped ? .skipped : (outcome.success ? .succeeded : .failed), message: outcome.message, operationResult: outcome))
                    next(nextIndex)
                }
                return
            }
            finish()
        }
        next(0)
    }

    /// The operation remains busy until its actual volume state has been queried and published.
    func performOperation(uuid: String, operation: VolumeOperation,
                          completion: @escaping (VolumeOperationResult) -> Void = { _ in }) {
        startOperation(uuid: uuid, operation: operation, batchStep: nil, completion: completion)
    }

    private func startOperation(uuid: String, operation: VolumeOperation, batchStep: Admission?,
                                completion: @escaping (VolumeOperationResult) -> Void) {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { self.startOperation(uuid: uuid, operation: operation, batchStep: batchStep, completion: completion) }
            return
        }
        let uuid = Self.canonicalUUID(uuid)
        let disk = disks.first { $0.uuid == uuid }
        let rejection: String?
        if ejectingDriveID != nil { rejection = "正在推出硬盘，请稍后重试" }
        else if mountingDevice != nil { rejection = "正在挂载外置卷，请稍后重试" }
        else if isBatchOperating && batchStep == nil { rejection = "批量操作进行中，请稍后重试" }
        else if operatingUUIDs.contains(uuid) { rejection = "该卷正在操作中，请稍后重试" }
        else { rejection = operationIneligibility(disk, operation: operation)?.message(forBatch: false) }
        if let rejection = rejection {
            completion(VolumeOperationResult(operation: operation, commandSucceeded: false,
                commandMessage: rejection, queryState: disk?.queryState ?? .unconfirmed(reason: "未找到卷配置")))
            return
        }
        guard let disk = disk else { return }
        let claim: VolumeClaim
        switch batchStep ?? admitManual(uuid: uuid) {
        case .accepted(let acquired): claim = acquired
        case .rejected(let reason):
            completion(VolumeOperationResult(operation: operation, commandSucceeded: false,
                commandMessage: reason, queryState: disk.queryState))
            return
        }
        operatingUUIDs.insert(uuid)
        pendingRefreshResults.removeValue(forKey: uuid)
        overlappingOperations.removeValue(forKey: uuid)
        operationResults.removeValue(forKey: uuid)
        configurationRevision += 1
        DispatchQueue.global().async {
            var outcome: OperationExecution
            if operation == .remount {
                let unmounted = self.executeStep(.unmount, disk: disk, remounting: true)
                if unmounted.success {
                    let mounted = self.executeStep(.mount, disk: disk)
                    outcome = mounted
                    outcome.skipped = false // The first step already ran.
                    outcome.message = mounted.success ? "重新挂载成功" : "卸载命令返回成功，挂载失败。" + mounted.message
                } else {
                    outcome = unmounted
                    outcome.message = "卸载失败：" + unmounted.message
                }
            } else {
                outcome = self.executeStep(operation, disk: disk)
            }
            self.verifyOperationState(disk: disk, operation: operation, outcome: outcome) { observation, verificationFailure, started in
                var verified = observation
                if verified.requiresManualRefresh {
                    self.stoppedQueries[uuid] = StoppedQuery(state: verified.queryState, isTimeout: verified.isTimeout)
                }
                if let index = self.disks.firstIndex(where: { $0.uuid == uuid }) {
                    if verified.isStateConfirmed || verified.queryState == .offline,
                       self.disks[index].queryState == .connectionChanged {
                        verified.queryState = .connectionChanged
                    }
                    var updated = verified
                    if let stop = self.stoppedQueries[uuid], !self.disks[index].hasConfirmedInformation {
                        updated = self.disks[index]
                        stop.apply(to: &updated)
                    }
                    updated.mountPoint = self.disks[index].mountPoint
                    self.disks[index] = updated
                    if let started, updated.isStateConfirmed { self.recordQueries([updated], started: started) }
                    let stopped = updated.isTimeout || !outcome.processExited
                    let hasUsage = updated.isStateConfirmed && updated.usage != nil && !self.isBatchOperating
                    if (self.isLoading || self.isBatchOperating) && (stopped || hasUsage) {
                        self.pendingRefreshResults[uuid] = updated
                    }
                }
                let result = VolumeOperationResult(operation: operation, commandSucceeded: outcome.success,
                    commandMessage: outcome.message, queryState: verified.queryState, commandOutcome: outcome.commandOutcome,
                    authorizationDenied: outcome.authorizationDenied,
                    verificationFailure: verificationFailure, skipped: outcome.skipped, processExited: outcome.processExited)
                self.operationResults[uuid] = result
                self.configurationRevision += 1
                if self.isLoading || self.isBatchOperating {
                    self.overlappingOperations[uuid] = (disk, self.configurationRevision)
                }
                self.removedDuringOperation.removeValue(forKey: uuid)
                self.operatingUUIDs.remove(uuid)
                if batchStep == nil { claim.finishManual() }
                completion(result)
                if self.operatingUUIDs.isEmpty && self.refreshDeferred { self.beginRefresh() }
            }
        }
    }

    /// Drivers may return before the mount is visible. Poll state, never repeat the command.
    private func verifyOperationState(disk: DiskInfo, operation: VolumeOperation, outcome: OperationExecution,
                                      completion: @escaping (DiskInfo, String?, DispatchTime?) -> Void) {
        if !outcome.processExited || outcome.commandOutcome == .volumeQueryTimedOut {
            var unknown = disk
            if !outcome.processExited {
                unknown.markCommandStillRunning()
            } else {
                unknown.queryState = .unconfirmed(reason: VolumeQueryFailure.timedOut.message)
                unknown.isTimeout = true
            }
            DispatchQueue.main.async { [unknown] in completion(unknown, nil, nil) }
            return
        }
        let deadline = ProcessInfo.processInfo.systemUptime + operationVerificationTimeout
        // A zero interval requests one immediate observation without further polling.
        let queryDeadline = operationVerificationTimeout > 0 ? deadline : nil
        func expired(_ observed: DiskInfo, mismatch: VolumeOperation.VerificationFailure,
                     completion: (DiskInfo, String?) -> Void) {
            switch mismatch {
            case .mountState(let message):
                var unknown = observed
                let reason = "等待操作结果核实超时：" + message + "；请刷新确认最终状态"
                unknown.queryState = .unconfirmed(reason: reason)
                unknown.isTimeout = true
                completion(unknown, reason)
            case .writeAccess(let message):
                // The mount itself is confirmed and can still be unmounted.
                completion(observed, message)
            }
        }
        func poll(previous: DiskInfo? = nil) {
            let started = DispatchTime.now()
            // A scan can overtake this poll while we wait for info, capacity or the write flag.
            func publish(_ observed: DiskInfo, _ failure: String?) {
                guard self.hasConflictingScan(for: observed, since: started) else {
                    return completion(observed, failure, started)
                }
                var changed = disk
                changed.queryState = .connectionChanged
                completion(changed, nil, nil)
            }
            self.queryDiskInfo(disks: [disk], previous: previous, deadline: queryDeadline) { queried in
                let actual = queried[0]
                guard outcome.success, actual.isStateConfirmed else {
                    publish(actual, nil)
                    return
                }
                guard let mismatch = operation.verificationFailure(actual: actual, targetMountPoint: disk.mountPoint) else {
                    self.finishVerification(actual, started: started, deadline: queryDeadline, completion: publish)
                    return
                }
                let remaining = deadline - ProcessInfo.processInfo.systemUptime
                guard remaining > 0 else { return expired(actual, mismatch: mismatch, completion: publish) }
                let delay = min(VolumeOperation.verificationInterval, remaining)
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                    guard ProcessInfo.processInfo.systemUptime < deadline else {
                        return expired(actual, mismatch: mismatch, completion: publish)
                    }
                    poll(previous: actual)
                }
            }
        }
        poll()
    }

    // A batch or a pending refresh will collect usage once for all mounted volumes.
    // An injected query already owns the complete result and must never run a real df.
    private func finishVerification(_ disk: DiskInfo, started: DispatchTime, deadline: TimeInterval?,
                                    completion: @escaping (DiskInfo, String?) -> Void) {
        guard disk.isMounted, !isBatchOperating, !isLoading, queryDisk == nil,
              !hasConflictingScan(for: disk, since: started) else {
            completion(disk, nil)
            return
        }
        DispatchQueue.global().async {
            var result = disk
            do {
                result.usage = try VolumeQuery(deadline: deadline, execute: self.executeCommand).usage(at: disk.currentMount, device: disk.device)
            } catch {
                let failure = error as? VolumeQueryFailure ?? .failed(error.localizedDescription)
                result.recordFailure(failure)
            }
            DispatchQueue.main.async { [result] in completion(result, nil) }
        }
    }

    // Other processes can edit the configuration while a window is open or a batch is queued.
    // Match the refresh path's first valid record. Never fall through to a stale duplicate.
    private func currentConfiguration(for disk: DiskInfo, avoidingMount: String? = nil) throws -> String {
        let changed = MountPoint.Invalid(message: "挂载配置已变化或无法读取，请刷新后重试")
        guard let content = try? String(contentsOfFile: configPath, encoding: .utf8) else { throw changed }
        for line in content.components(separatedBy: "\n") {
            guard let entry = Self.configurationEntry(line), entry.uuid == disk.uuid,
                  let path = try? MountPoint.normalize(entry.mountPoint) else { continue }
            guard path.utf8.elementsEqual(disk.mountPoint.utf8) else { throw changed }
            if let mount = avoidingMount {
                try MountPoint.checkConfigurationFile(configPath, avoidingMount: mount)
            }
            return entry.mountPoint
        }
        throw changed
    }

    private func executeStep(_ operation: VolumeOperation, disk: DiskInfo, remounting: Bool = false) -> OperationExecution {
        do {
            if let executeOperation = executeOperation {
                _ = try currentConfiguration(for: disk, avoidingMount: remounting ? disk.currentMount : nil)
                let result = executeOperation(operation, disk)
                return OperationExecution(success: result.success, message: result.message)
            }
            let detail = try VolumeQuery(execute: executeCommand).details(identifier: disk.uuid)
            guard detail.device == disk.device, let fileSystem = VolumeFileSystem(name: detail.fileSystemType),
                  fileSystem == disk.fileSystemType.flatMap(VolumeFileSystem.init(name:)) else {
                return OperationExecution(success: false, message: "设备或文件系统已变化，请刷新后重试")
            }
            if remounting, let issue = MountAccess.mountAuthorizationIssue(disk, execute: executeCommand) {
                return OperationExecution(success: false, message: issue.rawValue, authorizationDenied: issue == .denied)
            }
            let configured = try currentConfiguration(for: disk, avoidingMount: remounting ? detail.currentMount : nil)
            if operation == .unmount {
                guard let current = detail.currentMount, LoginMountPoint.equivalent(current, disk.currentMount) else {
                    return OperationExecution(success: false, message: "实际挂载点已变化，请刷新后重试", skipped: true)
                }
            } else if detail.currentMount != nil {
                return OperationExecution(success: false, message: "卷已挂载，请刷新后重试", skipped: true)
            }
            if operation == .mount || remounting {
                guard isExecutable(fileSystem.mountExecutable) else {
                    let reason = fileSystem == .ntfs ? NTFSDriver.missing : "系统挂载程序不可用"
                    return OperationExecution(success: false, message: reason)
                }
                let path = try MountPoint.normalize(configured, requireExistingLinks: true, avoidingMount: detail.currentMount)
                guard path.utf8.elementsEqual(disk.mountPoint.utf8) else {
                    return OperationExecution(success: false, message: "目标挂载点已变化，请刷新后重试")
                }
                let mounts = detail.currentMount.map { [disk.device: $0] } ?? [:]
                try LoginMountPoint.checkDirectory(path, mounts: mounts, create: true)
            }
            let action: MountAccess.Action = remounting ? .remountUnmount : (operation == .mount ? .mount : .unmount)
            let result = MountAccess.request(action, disk: disk, execute: executeCommand)
            return operationExecution(result, command: MountPolicy.executable,
                successMessage: operation == .mount ? "挂载成功！" : "卸载成功！")
        } catch let failure as VolumeQueryFailure {
            return OperationExecution(success: false, message: failure.message,
                                      commandOutcome: failure == .timedOut ? .volumeQueryTimedOut : nil)
        } catch {
            return OperationExecution(success: false, message: error.localizedDescription)
        }
    }

    private func operationExecution(_ result: CommandResult, command: String, successMessage: String) -> OperationExecution {
        let message = result.success ? successMessage : result.operationFailureMessage
        let denied = PermissionConfiguration.isAuthorizationDenied(result)
        let diagnosticMessage = message
        DispatchQueue.main.async {
            if denied { self.authorizationFailures[command] = diagnosticMessage }
            else if result.success { self.authorizationFailures.removeValue(forKey: command) }
        }
        return OperationExecution(success: result.success, message: message, commandOutcome: result.outcome,
                                  authorizationDenied: denied, processExited: result.processExited)
    }

    func addDisk(uuid: String, mountPoint: String) -> (success: Bool, message: String) {
        guard Thread.isMainThread else {
            return DispatchQueue.main.sync { self.addDisk(uuid: uuid, mountPoint: mountPoint) }
        }
        let uuid = Self.canonicalUUID(uuid)
        guard Self.isValidUUID(uuid) else {
            return (false, "无效的 UUID 格式，请使用类似 E0719CA3-71B2-12E0-A9E0-12B4EA12B4C2 的格式")
        }
        
        let resolvedMountPoint: String
        do { resolvedMountPoint = try MountPolicy.targetForSaving(mountPoint) }
        catch { return (false, error.localizedDescription) }

        
        fileLock.lock()
        defer { fileLock.unlock() }
        
        guard var content = try? String(contentsOfFile: configPath, encoding: .utf8) else {
            return (false, "读取配置文件失败")
        }
        guard !content.components(separatedBy: "\n").contains(where: {
            Self.configurationEntry($0)?.uuid == uuid
        }) else { return (false, "该卷已存在挂载配置") }
        if !content.isEmpty && !content.hasSuffix("\n") { content += "\n" }
        content += "\(uuid):\(resolvedMountPoint)\n"
        
        do {
            try writeConfiguration(content)
            configurationRevision += 1
            var added = DiskInfo(uuid: uuid, volumeName: "", mountPoint: resolvedMountPoint,
                                 device: "", currentMount: "", isMounted: false,
                                 queryState: .unconfirmed(reason: "尚未查询"), hasConfirmedInformation: false)
            // Another window can save a previously opened sheet after a drive request timed out.
            if let stop = stoppedQueries[uuid] {
                stop.apply(to: &added)
            } else if timedOutDriveRequests.values.contains(where: { $0.members.contains(uuid) }) {
                added.markDriveTimeout()
            }
            if isLoading { pendingRefreshResults[uuid] = added.requiresManualRefresh ? added : nil }
            // The file can lose an entry before the window sees its removal.
            disks = disks.filter { $0.uuid != uuid } + [added]
            loadConfig(recheckStopped: false)
            logger.info("添加硬盘配置：\(uuid) -> \(resolvedMountPoint)")
            return (true, "")
        } catch {
            logger.error("添加硬盘配置失败：\(error.localizedDescription)")
            return (false, "写入配置文件失败")
        }
    }
    
    func updateMountPoint(uuid: String, newMountPoint: String) -> (success: Bool, message: String) {
        guard Thread.isMainThread else {
            return DispatchQueue.main.sync { self.updateMountPoint(uuid: uuid, newMountPoint: newMountPoint) }
        }
        let uuid = Self.canonicalUUID(uuid)
        let resolvedMountPoint: String
        do { resolvedMountPoint = try MountPolicy.targetForSaving(newMountPoint) }
        catch { return (false, error.localizedDescription) }

        
        fileLock.lock()
        defer { fileLock.unlock() }
        
        guard var content = try? String(contentsOfFile: configPath, encoding: .utf8) else {
            return (false, "读取配置文件失败")
        }
        var replaced = false
        var lines: [String] = []
        for line in content.components(separatedBy: "\n") {
            if Self.configurationEntry(line)?.uuid == uuid {
                if !replaced { lines.append("\(uuid):\(resolvedMountPoint)" + (line.hasSuffix("\r") ? "\r" : "")) }
                replaced = true
            } else { lines.append(line) }
        }
        guard replaced else { return (false, "未找到挂载配置，请刷新后重试") }
        content = lines.joined(separator: "\n")

        do {
            try writeConfiguration(content)
            configurationRevision += 1
            if let index = disks.firstIndex(where: { $0.uuid == uuid }) {
                disks[index].mountPoint = resolvedMountPoint
            }
            logger.info("更新挂载点：\(uuid) -> \(resolvedMountPoint)")
            return (true, "")
        } catch {
            logger.error("更新挂载点失败：\(error.localizedDescription)")
            return (false, "写入配置文件失败")
        }
    }
    
    func deleteDisk(uuid: String) -> Bool {
        guard Thread.isMainThread else {
            return DispatchQueue.main.sync { self.deleteDisk(uuid: uuid) }
        }
        let uuid = Self.canonicalUUID(uuid)
        fileLock.lock()
        defer { fileLock.unlock() }
        
        guard var content = try? String(contentsOfFile: configPath, encoding: .utf8) else { return false }
        let lines = content.components(separatedBy: "\n").filter { Self.configurationEntry($0)?.uuid != uuid }
        content = lines.joined(separator: "\n")

        do {
            try writeConfiguration(content)
            configurationRevision += 1
            pendingRefreshResults.removeValue(forKey: uuid)
            disks.removeAll { $0.uuid == uuid }
            logger.info("删除硬盘配置：\(uuid)")
            return true
        } catch {
            logger.error("删除硬盘配置失败：\(error.localizedDescription)")
            return false
        }
    }
    private static func canonicalUUID(_ uuid: String) -> String { uuid.uppercased() }

    /// UUID formatting is flexible; the target after the separator retains its actual path bytes.
    func permissionPolicy() throws -> MountPolicy {
        try MountPolicy(configuration: String(contentsOfFile: configPath, encoding: .utf8))
    }

    static func configurationEntry(_ rawLine: String) -> (uuid: String, mountPoint: String)? {
        let line = rawLine.hasSuffix("\r") ? String(rawLine.dropLast()) : rawLine
        guard !line.trimmingCharacters(in: .whitespaces).hasPrefix("#"),
              let separator = line.firstIndex(of: ":") else { return nil }
        let uuid = canonicalUUID(line[..<separator].trimmingCharacters(in: .whitespaces))
        guard isValidUUID(uuid) else { return nil }
        let path = line[line.index(after: separator)...].drop(while: { $0 == " " || $0 == "\t" })
        return (uuid, String(path))
    }

    /// Stage content and permissions before atomically replacing the existing configuration.
    /// A failed write or permission change therefore cannot partially commit a save.
    private func writeConfiguration(_ content: String) throws {
        let destination = URL(fileURLWithPath: configPath)
        let temporary = destination.deletingLastPathComponent().appendingPathComponent(".umt-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temporary) }
        try Data(content.utf8).write(to: temporary, options: .withoutOverwriting)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: temporary.path)
        guard rename(temporary.path, destination.path) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
    }

}

// Only the unprivileged app reads the editable configuration when preparing an approval.
extension MountPolicy {
    // Apply approval constraints to new writes. Keep older entries visible for repair.
    fileprivate static func targetForSaving(_ rawPath: String) throws -> String {
        let path = try MountPoint.normalize(rawPath)
        let home = try MountPoint.resolvedPath(FileManager.default.homeDirectoryForCurrentUser.path)
        try validateTarget(path, home: home)
        return path
    }

    private static func validateTarget(_ path: String, home: String) throws {
        guard path.utf8.starts(with: (home + "/").utf8) else {
            throw MountPoint.Invalid(message: "请选择用户主目录下的子目录，不能使用主目录本身。")
        }
        guard path.utf8.count < MAXPATHLEN else {
            throw MountPoint.Invalid(message: "目标挂载点路径过长，请缩短路径。")
        }
        guard !path.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
            throw MountPoint.Invalid(message: "目标挂载点不能包含控制字符。")
        }
    }

    init(configuration: String) throws {
        let home = try MountPoint.resolvedPath(FileManager.default.homeDirectoryForCurrentUser.path)
        var targets = [String: String]()
        for line in configuration.components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, !trimmed.hasPrefix("#") else { continue }
            guard let entry = DiskManager.configurationEntry(line), targets[entry.uuid] == nil else {
                throw MountPoint.Invalid(message: "配置格式错误或卷 UUID 重复，请检查挂载配置。")
            }
            let path = try MountPoint.normalize(entry.mountPoint, requireExistingLinks: true)
            try Self.validateTarget(path, home: home)
            guard !targets.values.contains(where: { LoginMountPoint.equivalent($0, path) }) else {
                throw MountPoint.Invalid(message: "目标挂载点须为主目录下互不重复的有效子目录。")
            }
            targets[entry.uuid] = path
        }
        guard !targets.isEmpty else { throw MountPoint.Invalid(message: "请先添加卷及目标挂载点。") }
        self.init(uid: getuid(), home: home, targets: targets)
    }
}
