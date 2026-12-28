import Foundation
import UserNotifications

struct LoginNotice: Codable {
    let id: UUID
    let message: String

    init?(report: LoginMountReport) {
        guard !report.issues.isEmpty else { return nil }
        id = UUID()
        var lines = [String]()
        var reported = Set<String>()
        for issue in report.issues {
            guard let uuid = issue.uuid else {
                lines.append(issue.message)
                continue
            }
            if reported.insert(uuid).inserted,
               let prior = report.operations.first(where: { $0.actual.uuid == uuid && $0.operation.success }) {
                lines.append("\(uuid)：挂载后已核实位置 \(prior.actual.currentMount)")
            }
            lines.append("\(uuid)：\(issue.message)")
        }
        message = (lines + ["请检查挂载配置，刷新卷状态后手动处理。"]).joined(separator: "\n")
    }
}

protocol LoginNotifications {
    var status: UNAuthorizationStatus { get async }
    func requestAuthorization() async throws -> Bool
    func submit(_ message: String) async throws
}

extension LoginNotifications {
    func canSubmit(requestIfNeeded: Bool = false) async -> Bool {
        var authorization = await status
        if requestIfNeeded, authorization == .notDetermined {
            _ = try? await requestAuthorization()
            authorization = await status
        }
        return authorization == .authorized || authorization == .provisional
    }
}

struct SystemLoginNotifications: LoginNotifications {
    private var center: UNUserNotificationCenter? {
        guard Bundle.main.bundleURL.pathExtension == "app",
              Bundle.main.bundleIdentifier == Constants.bundleIdentifier else { return nil }
        return .current()
    }

    var status: UNAuthorizationStatus {
        get async { await center?.notificationSettings().authorizationStatus ?? .denied }
    }

    func requestAuthorization() async throws -> Bool {
        guard let center = center else { return false }
        return try await center.requestAuthorization(options: [.alert])
    }

    func submit(_ message: String) async throws {
        let content = UNMutableNotificationContent()
        content.title = "登录后自动挂载异常"
        content.body = message
        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        guard let center = center else { throw CocoaError(.featureUnsupported) }
        try await center.add(request)
    }
}
