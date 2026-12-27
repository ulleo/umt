import DiskArbitration
import Foundation

/// Mount only the selected volume, at the location chosen by macOS.
struct DefaultVolumeMount {
    enum Outcome: Equatable {
        case mounted(DriveMount)
        case timedOut
        case rejected(String)
        case failed(String)
    }

    private let timeout: TimeInterval
    private let inspect: (ExternalDrive, DispatchTime) -> [DriveVolume]?
    private let request: (DriveVolume, DispatchTime) -> DiskRequest.Reply

    init(timeout: TimeInterval = 30,
         inspect: @escaping (ExternalDrive, DispatchTime) -> [DriveVolume]? = ExternalDriveQuery.currentVolumes,
         request: @escaping (DriveVolume, DispatchTime) -> DiskRequest.Reply = DefaultVolumeMount.send) {
        self.timeout = timeout
        self.inspect = inspect
        self.request = request
    }

    @MainActor
    func start(_ drive: ExternalDrive, volume: DriveVolume, completion: @escaping @MainActor (Outcome) -> Void) {
        DiskRequest.start(timeout: timeout, timedOut: .timedOut, work: {
            run(drive, volume: volume, deadline: $0)
        }, completion: completion)
    }

    func run(_ drive: ExternalDrive, volume: DriveVolume, deadline: DispatchTime) -> Outcome {
        let changed = Outcome.failed("卷状态或连接已变化，请刷新后重试。")
        guard DispatchTime.now() < deadline else { return .timedOut }
        guard let id = volume.mediaID, drive.mountCandidates.contains(volume),
              inspect(drive, deadline)?.contains(volume) == true else { return changed }
        guard DispatchTime.now() < deadline else { return .timedOut }
        switch request(volume, deadline) {
        case .success: break
        case .timedOut: return .timedOut
        case .changed: return changed
        case .busy: return .failed("卷正被占用，请稍后刷新核实。")
        case .failed, .notMounted: return .failed("macOS 未能挂载该卷，请刷新核实。")
        }
        guard DispatchTime.now() < deadline else { return .timedOut }
        // A successful callback alone doesn't prove where or how the volume is mounted.
        let current = inspect(drive, deadline)?.first { $0.mediaID == id && $0.device == volume.device }
        guard DispatchTime.now() < deadline else { return .timedOut }
        guard let current, !current.isHidden, volume.uuid == nil || current.uuid == volume.uuid,
              MountedFolder(current, driveID: drive.id) != nil, let mount = current.mount else {
            return .failed("系统已返回，但未能核实该卷的挂载位置，请刷新查看。")
        }
        return .mounted(mount)
    }

    private static func send(_ volume: DriveVolume, deadline: DispatchTime) -> DiskRequest.Reply {
        guard let session = DASessionCreate(nil),
              let disk = ExternalDriveQuery.volumeDisk(volume, session: session) else { return .changed }
        return DiskRequest.send(session, deadline: deadline) { callback, context in
            DADiskMount(disk, nil, DADiskMountOptions(kDADiskMountOptionDefault), callback, context)
        }
    }
}
