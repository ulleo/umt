import Combine
import DiskArbitration
import Foundation

/// Window-only discovery. Neither login mounts nor the privileged helper request health data.
@MainActor
final class ExternalDriveStore: ObservableObject {
    @Published private(set) var inventory = ExternalInventory([])
    @Published private(set) var isLoading = false
    @Published private(set) var error: String?
    @Published private(set) var healthDelayed = false
    private var observations: AnyCancellable?
    private var publishingScan = false
    weak var manager: DiskManager? {
        didSet {
            // A newer physical scan in another window invalidates our rows too.
            observations = manager?.$latestScan.sink { [weak self] scan in
                guard let self, let scan, !self.publishingScan,
                      self.scanned || self.scanRunning || self.failedScan != nil else { return }
                if let failed = self.failedScan, failed >= scan.started { return }
                self.accept(scan.inventory.drives, cached: self.inventory.drives)
            }
        }
    }

    /// An initial or failed scan is not evidence that all drives were removed.
    private var scanned = false
    private var failedScan: DispatchTime?
    var snapshot: ExternalInventory? { scanned && error == nil ? inventory : nil }

    private var session: DASession?
    private var debounce: Task<Void, Never>?
    private var browsing = false
    private var pending = false
    private var pendingManual = false
    private var scanRunning = false
    private var scanTimedOut = false
    private var timedOutIDs = Set<UInt64>()
    private var inFlight: UUID?
    private let scan: (DispatchTime) throws -> [ExternalDrive]
    private let read: (UInt64, DispatchTime) -> DriveHealth
    private let timeout: TimeInterval
    private static let healthSlot = DispatchSemaphore(value: 1)

    init(scan: @escaping (DispatchTime) throws -> [ExternalDrive] = ExternalDriveQuery.scan,
         read: @escaping (UInt64, DispatchTime) -> DriveHealth = ExternalDriveQuery.health,
         timeout: TimeInterval = DriveHealth.readTimeout) {
        self.scan = scan
        self.read = read
        self.timeout = timeout
    }

    func start() {
        guard session == nil else { return }
        refresh()
        guard let session = DASessionCreate(nil) else { return }
        self.session = session
        let context = Unmanaged.passUnretained(self).toOpaque()
        let changed: DADiskAppearedCallback = { _, context in
            guard let context = context else { return }
            Unmanaged<ExternalDriveStore>.fromOpaque(context).takeUnretainedValue().changed()
        }
        DARegisterDiskAppearedCallback(session, nil, changed, context)
        DARegisterDiskDisappearedCallback(session, nil, changed, context)
        let watch = [kDADiskDescriptionVolumePathKey] as CFArray
        DARegisterDiskDescriptionChangedCallback(session, nil, watch, { _, _, context in
            guard let context = context else { return }
            Unmanaged<ExternalDriveStore>.fromOpaque(context).takeUnretainedValue().changed()
        }, context)
        DASessionSetDispatchQueue(session, .main)
    }

    deinit {
        if let session = session { DASessionSetDispatchQueue(session, nil) }
    }

    private func changed() {
        debounce?.cancel()
        debounce = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: 350_000_000) } catch { return }
            self?.refresh()
        }
    }

    func setBrowsing(_ visible: Bool) {
        browsing = visible
        if visible { refresh() }
    }

    private func accept(_ drives: [ExternalDrive], cached: [ExternalDrive]) {
        scanned = true
        // A newer shared success restores event handling. scanRunning still
        // prevents overlap while an older timed-out worker is returning.
        scanTimedOut = false
        failedScan = nil
        error = nil
        timedOutIDs.formIntersection(drives.map(\.id))
        healthDelayed = !timedOutIDs.isEmpty
        var current = drives
        for index in current.indices {
            let drive = current[index]
            current[index].health = drive.mountState == .unmounted ? nil : cached.first { $0.id == drive.id }?.health
        }
        inventory = ExternalInventory(current)
    }

    private func scanFailed(_ message: String, started: DispatchTime) {
        // A failure in this window must not erase a newer shared observation.
        if let newest = manager?.latestScan, newest.started > started {
            accept(newest.inventory.drives, cached: inventory.drives)
        } else {
            failedScan = started
            error = message
            inventory = ExternalInventory([])
        }
        finish()
    }

    func refresh(manual: Bool = false) {
        if isLoading {
            pending = true
            pendingManual = pendingManual || manual
            return
        }
        // A synchronous system call can outlive the UI deadline. Don't stack work behind it.
        guard !scanRunning, !scanTimedOut || manual else { return }
        isLoading = true
        scanRunning = true
        scanTimedOut = false
        let token = UUID()
        inFlight = token
        let started = DispatchTime.now()
        let deadline = started + timeout
        let cached = manual ? [] : inventory.drives
        if manual { timedOutIDs.removeAll() }
        DispatchQueue.main.asyncAfter(deadline: deadline) { [weak self] in
            guard let self = self, self.inFlight == token else { return }
            self.inFlight = nil
            self.scanTimedOut = true
            self.scanFailed("外置硬盘查询超时，请稍后刷新。", started: started)
        }
        DispatchQueue.global(qos: .utility).async { [weak self, scan] in
            let result = Result { try scan(deadline) }
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.scanRunning = false
                guard self.inFlight == token, DispatchTime.now() < deadline else { return }
                self.inFlight = nil
                guard case .success(let scannedDrives) = result else {
                    self.scanFailed("无法读取外置硬盘信息，请刷新重试。", started: started)
                    return
                }
                // The manager publishes synchronously. Other windows consume that update,
                // while this window applies the returned snapshot once with its own cache policy.
                self.publishingScan = true
                let drives = self.manager?.reconcileConnections(ExternalInventory(scannedDrives),
                                                                 scanStarted: started).drives ?? scannedDrives
                self.publishingScan = false
                self.accept(drives, cached: cached)
                if manual { self.manager?.didRefreshExternalDrives(self.inventory, scanStarted: started) }
                if self.browsing && !self.pending {
                    self.readNext()
                } else {
                    self.finish()
                }
            }
        }
    }

    private func readNext() {
        guard browsing, !pending, let drive = inventory.drives.first(where: {
            $0.health == nil && !timedOutIDs.contains($0.id) && $0.mountState != .unmounted
        }) else {
            finish()
            return
        }
        // The SDK call is synchronous. A timeout doesn't stop the driver, so never queue
        // another probe behind it, including from another window.
        guard Self.healthSlot.wait(timeout: .now()) == .success else {
            healthDelayed = true
            finish()
            return
        }
        let slot = Self.healthSlot
        let token = UUID()
        inFlight = token
        let deadline = DispatchTime.now() + timeout
        DispatchQueue.global(qos: .utility).async { [weak self, read] in
            let result = read(drive.id, deadline)
            slot.signal()
            DispatchQueue.main.async {
                guard let self = self, self.inFlight == token, DispatchTime.now() < deadline else { return }
                self.inFlight = nil
                var drives = self.inventory.drives
                if let index = drives.firstIndex(where: { $0.id == drive.id && $0.mountState != .unmounted }) {
                    drives[index].health = result
                    self.inventory = ExternalInventory(drives)
                }
                self.readNext()
            }
        }
        DispatchQueue.main.asyncAfter(deadline: deadline) { [weak self] in
            guard let self = self, self.inFlight == token else { return }
            self.inFlight = nil
            if self.inventory.drives.contains(where: { $0.id == drive.id }) {
                self.timedOutIDs.insert(drive.id)
                self.healthDelayed = true
            }
            self.finish()
        }
    }

    private func finish() {
        isLoading = false
        if pending {
            let manual = pendingManual
            pending = false
            pendingManual = false
            refresh(manual: manual)
        }
    }
}
