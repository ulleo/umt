import DiskArbitration
import Foundation

/// A whole-drive request runs as the logged-in user. Neither step is forced.
struct DriveEjection {
    enum Step { case unmount, eject }
    typealias Reply = DiskRequest.Reply
    enum Outcome: Equatable {
        case ejected
        case timedOut
        case rejected(String)
        case failed(String)
    }

    private let request: (ExternalDrive, Step, DispatchTime) -> Reply
    private let timeout: TimeInterval

    init(timeout: TimeInterval = 30, request: @escaping (ExternalDrive, Step, DispatchTime) -> Reply = DriveEjection.send) {
        self.timeout = timeout
        self.request = request
    }

    @MainActor
    func start(_ drive: ExternalDrive, completion: @escaping @MainActor (Outcome) -> Void) {
        DiskRequest.start(timeout: timeout, timedOut: .timedOut, work: { run(drive, deadline: $0) },
                          completion: completion)
    }

    func run(_ drive: ExternalDrive, deadline: DispatchTime) -> Outcome {
        for step in [Step.unmount, .eject] {
            guard DispatchTime.now() < deadline else { return .timedOut }
            let reply = request(drive, step, deadline)
            guard DispatchTime.now() < deadline else { return .timedOut }
            switch reply {
            case .success: continue
            case .notMounted where step == .unmount: return .failed("未确认仍有已挂载的卷，已停止推出。")
            case .busy: return .failed("硬盘正被占用。请关闭正在使用它的文件或应用后重试。")
            case .changed: return .failed("硬盘或包含的卷已变化，请刷新后重试。")
            case .timedOut: return .timedOut
            case .failed, .notMounted:
                return .failed(step == .unmount ? "无法卸载这块硬盘上的所有卷，已停止推出。" : "系统未能推出硬盘，请刷新核实卷状态。")
            }
        }
        return .ejected
    }

    static func canUnmount(_ drive: ExternalDrive, current: [DriveVolume]?) -> Bool {
        drive.mountState == .mounted && drive.volumes == current
    }

    private static func send(_ drive: ExternalDrive, step: Step, deadline: DispatchTime) -> Reply {
        if step == .unmount, !canUnmount(drive, current: ExternalDriveQuery.currentVolumes(on: drive, deadline: deadline)) {
            return .changed
        }
        guard let session = DASessionCreate(nil),
              let disk = ExternalDriveQuery.wholeDisk(drive, session: session) else { return .changed }
        return DiskRequest.send(session, deadline: deadline) { callback, context in
            switch step {
            case .unmount: DADiskUnmount(disk, DADiskUnmountOptions(kDADiskUnmountOptionWhole), callback, context)
            case .eject: DADiskEject(disk, DADiskEjectOptions(kDADiskEjectOptionDefault), callback, context)
            }
        }
    }
}

enum DiskRequest {
    enum Reply { case success, notMounted, busy, changed, failed, timedOut }

    // A synchronous registry lookup may outlive the Disk Arbitration wait.
    // Both completions are serialized on main and share one deadline.
    @MainActor
    static func start<Outcome>(timeout: TimeInterval, timedOut: Outcome, work: @escaping (DispatchTime) -> Outcome,
                               completion: @escaping @MainActor (Outcome) -> Void) {
        let deadline = DispatchTime.now() + timeout
        var pending: (@MainActor (Outcome) -> Void)? = completion
        let finish: @MainActor (Outcome) -> Void = { outcome in
            let callback = pending
            pending = nil
            callback?(DispatchTime.now() < deadline ? outcome : timedOut)
        }
        DispatchQueue.main.asyncAfter(deadline: deadline) { finish(timedOut) }
        DispatchQueue.global(qos: .userInitiated).async {
            let outcome = work(deadline)
            DispatchQueue.main.async { finish(outcome) }
        }
    }

    // Unschedule before the callback context leaves scope, including on timeout.
    static func send(_ session: DASession, deadline: DispatchTime,
                     submit: (DADiskUnmountCallback, UnsafeMutableRawPointer) -> Void) -> Reply {
        guard let loop = CFRunLoopGetCurrent() else { return .failed }
        let mode = "com.ulleo.umt.disk-request" as CFString
        var reply: Reply?
        return withUnsafeMutablePointer(to: &reply) { context in
            DASessionScheduleWithRunLoop(session, loop, mode)
            defer { DASessionUnscheduleFromRunLoop(session, loop, mode) }
            guard DispatchTime.now() < deadline else { return .timedOut }
            let callback: DADiskUnmountCallback = { _, dissenter, pointer in
                guard let result = pointer?.assumingMemoryBound(to: Reply?.self) else { return }
                switch dissenter.map({ Int(DADissenterGetStatus($0)) }) {
                case nil: result.pointee = .success
                case kDAReturnNotMounted: result.pointee = .notMounted
                case kDAReturnBusy, kDAReturnExclusiveAccess: result.pointee = .busy
                case kDAReturnNotFound: result.pointee = .changed
                default: result.pointee = .failed
                }
            }
            submit(callback, context)
            while context.pointee == nil {
                let now = DispatchTime.now()
                guard now < deadline else { return .timedOut }
                let remaining = Double(deadline.uptimeNanoseconds - now.uptimeNanoseconds) / 1e9
                guard CFRunLoopRunInMode(CFRunLoopMode(mode), remaining, true) == .handledSource else { return .timedOut }
            }
            return context.pointee ?? .timedOut
        }
    }
}
