import Foundation
import Security
import ServiceManagement

private let agentLabel = Constants.bundleIdentifier + ".login"
private let previousLabel = "com.local.simplentfs.login"

private func agentFileExists(_ file: URL) -> Bool? {
    var info = stat()
    if lstat(file.path, &info) == 0 { return info.st_mode & S_IFMT == S_IFREG ? true : nil }
    return errno == ENOENT ? false : nil
}

private func agentLoaded(_ service: String, command: CommandExecuting) -> Bool? {
    let result = command("/bin/launchctl", ["print", service], 5)
    guard result.processExited, result.outputComplete else { return nil }
    switch result.outcome {
    case .exited(0): return true
    case .exited(113): return false // launchctl could not find this service.
    default: return nil
    }
}

extension LoginTask {
    static var system: LoginTask {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let name = agentLabel + ".plist"
        let plist = home.appendingPathComponent("Library/LaunchAgents/" + name)
        let item = loginItem(plist: plist,
            template: Bundle.main.bundleURL.appendingPathComponent("Contents/Library/LaunchAgents/" + name),
            executable: Bundle.main.executableURL,
            command: { CommandRunner().run(executable: $0, arguments: $1, timeout: $2) })
        return LoginTask(directory: home.appendingPathComponent(Constants.configDirName),
                         item: item, session: currentSession)
    }

    static func loginItem(plist: URL, template: URL, executable: URL?, command: @escaping CommandExecuting) -> LoginItem {
        // The previous agent may still be loaded after its plist has been moved.
        let previous = plist.deletingLastPathComponent().appendingPathComponent(previousLabel + ".plist")
        let hasPreviousAgent = { () -> Bool? in
            guard let exists = agentFileExists(previous) else { return nil }
            if exists { return true }
            return agentLoaded("gui/\(getuid())/" + previousLabel, command: command)
        }
        // Keep managing an existing umt user agent after an upgrade. SMAppService can reject
        // local ad hoc builds because it cannot match the process to a signed app bundle.
        if #available(macOS 13.0, *), agentFileExists(plist) == false,
           !isAdHocSigned(executable) {
            return AppLoginItem(service: .agent(plistName: template.lastPathComponent), hasPreviousAgent: hasPreviousAgent)
        }
        return LegacyLoginItem(plist: plist, template: template, executable: executable, command: command,
                               hasPreviousAgent: hasPreviousAgent)
    }

    private static func isAdHocSigned(_ executable: URL?) -> Bool {
        var code: SecStaticCode?
        var info: CFDictionary?
        guard let executable,
              SecStaticCodeCreateWithPath(executable as CFURL, [], &code) == errSecSuccess, let code,
              SecCodeCopySigningInformation(code, [], &info) == errSecSuccess,
              let flags = (info as? [String: Any])?[kSecCodeInfoFlags as String] as? NSNumber else { return false }
        return SecCodeSignatureFlags(rawValue: flags.uint32Value).contains(.adhoc)
    }

    private static func currentSession() -> String? {
        // Security session IDs distinguish graphical logins but may repeat after reboot.
        var id: SecuritySessionId = 0
        var attributes: SessionAttributeBits = []
        var boot = [CChar](repeating: 0, count: 64)
        var size = boot.count
        guard SessionGetInfo(callerSecuritySession, &id, &attributes) == errSecSuccess,
              attributes.contains(.sessionHasGraphicAccess),
              sysctlbyname("kern.bootsessionuuid", &boot, &size, nil, 0) == 0,
              let uuid = UUID(uuidString: String(cString: boot)) else { return nil }
        return "\(uuid.uuidString)-\(id)"
    }
}

@available(macOS 13.0, *)
private struct AppLoginItem: LoginItem {
    let service: SMAppService
    let hasPreviousAgent: () -> Bool?

    var status: LoginItemStatus {
        switch service.status {
        case .enabled: return .enabled
        case .requiresApproval: return .requiresApproval
        case .notRegistered: return .notRegistered
        case .notFound: return .notFound
        @unknown default: return .unconfirmed
        }
    }

    func register() throws { try service.register() }
    func unregister() throws { try service.unregister() }
}

struct LegacyLoginItem: LoginItem {
    let plist: URL
    let template: URL
    let executable: URL?
    let command: CommandExecuting
    let hasPreviousAgent: () -> Bool?
    private var domain: String { "gui/\(getuid())" }
    private var service: String { domain + "/" + agentLabel }

    private func launchctl(_ arguments: [String]) -> CommandResult {
        command("/bin/launchctl", arguments, 5)
    }

    var status: LoginItemStatus {
        guard let exists = agentFileExists(plist),
              let loaded = agentLoaded(service, command: command) else { return .unconfirmed }
        // A loaded service without a persistent agent cannot confirm the next login.
        guard exists else { return loaded ? .unconfirmed : .notRegistered }
        guard matchingAgent() != nil else { return .unconfirmed }
        return loaded ? .enabled : .notLoaded
    }

    private func userAgent() throws -> [String: Any] {
        guard let executable = executable,
              var properties = try PropertyListSerialization.propertyList(from: Data(contentsOf: template),
                                                                          format: nil) as? [String: Any]
        else { throw CocoaError(.fileReadCorruptFile) }
        properties.removeValue(forKey: "BundleProgram")
        properties["Program"] = executable.path
        return properties
    }

    private func matchingAgent(_ expected: Data? = nil) -> stat? {
        let fd = open(plist.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        var info = stat()
        let limit = expected?.count ?? 16 * 1024
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
              info.st_uid == getuid(), info.st_mode & 0o022 == 0, RestrictedOperation.safeACL(fd),
              let data = try? file.read(upToCount: limit + 1), data.count <= limit else { return nil }
        if let expected { return data == expected ? info : nil }

        // Upgrades can change the bundle location. All other launch settings must still match.
        guard let properties = try? PropertyListSerialization.propertyList(from: data, format: nil) as? NSDictionary,
              let program = properties["Program"] as? String,
              program == executable?.path || (program.hasPrefix("/") && program.hasSuffix("/umt.app/Contents/MacOS/umt")),
              var agent = try? userAgent() else { return nil }
        agent["Program"] = program
        return properties.isEqual(to: agent) ? info : nil
    }

    // launchctl can take seconds. Never recursively delete a replacement at this path.
    private func removeUnchangedAgent(_ original: stat) throws {
        var current = stat()
        guard lstat(plist.path, &current) == 0, current.st_mode & S_IFMT == S_IFREG,
              current.st_dev == original.st_dev, current.st_ino == original.st_ino,
              current.st_ctimespec.tv_sec == original.st_ctimespec.tv_sec,
              current.st_ctimespec.tv_nsec == original.st_ctimespec.tv_nsec,
              unlink(plist.path) == 0 else { throw LoginItemError.unconfirmed }
    }

    func register() throws {
        let data = try PropertyListSerialization.data(fromPropertyList: userAgent(), format: .xml, options: 0)
        try FileManager.default.createDirectory(at: plist.deletingLastPathComponent(), withIntermediateDirectories: true)
        // A previous uncertain bootstrap can leave our exact plist behind with the switch off.
        guard let existed = agentFileExists(plist) else { throw LoginItemError.unconfirmed }
        if !existed { try data.write(to: plist, options: [.withoutOverwriting]) }
        guard let original = matchingAgent(data) else { throw LoginItemError.unconfirmed }
        let result = launchctl(["bootstrap", domain, plist.path])
        if !result.success {
            guard result.processExited, let loaded = agentLoaded(service, command: command) else {
                throw LoginItemError.unconfirmed
            }
            if loaded { throw LoginItemError.retained }
            if !existed { try removeUnchangedAgent(original) }
            throw failure(result)
        }
    }

    func unregister() throws {
        var original = stat()
        guard lstat(plist.path, &original) == 0, original.st_mode & S_IFMT == S_IFREG else {
            throw LoginItemError.unconfirmed
        }
        switch status {
        case .enabled:
            let result = launchctl(["bootout", service])
            if !result.success { throw failure(result) }
            guard let loaded = agentLoaded(service, command: command) else { throw LoginItemError.unconfirmed }
            if loaded { throw LoginItemError.retained }
        case .notLoaded: break
        case .notRegistered: return
        default: throw LoginItemError.unconfirmed
        }
        try removeUnchangedAgent(original)
    }

    private func failure(_ result: CommandResult) -> Error {
        NSError(domain: agentLabel, code: 1, userInfo: [NSLocalizedDescriptionKey: result.message])
    }
}
