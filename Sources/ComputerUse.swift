// Computer Use 的权限属于独立 helper，不属于 ChatGPT / Codex 主应用。
import Foundation
import AppKit

enum ComputerUse {
    static let legacyID = "com.openai.sky.CUAService"
    static let skydiveID = "com.openai.sky.dive"
    static let identifiers = [skydiveID, legacyID]
    static let requiredServices = ["kTCCServiceAccessibility", "kTCCServiceScreenCapture"]

    struct Status {
        var path: String?
        var client: String?
        var readable = false
        var granted: Set<String> = []
        var ready: Bool { client != nil && readable && Set(requiredServices).isSubset(of: granted) }
    }

    enum Failure: String {
        case notFound = "cuNotFound"
        case unsigned = "cuUnsigned"
        case signature = "cuSignatureFailed"
        case write = "cuWriteFailed"
        case verification = "cuVerifyFailed"
    }

    struct AuthorizationResult {
        var status: Status
        var failure: Failure?
        var detail = ""
        var succeeded: Bool { failure == nil && status.ready }
    }

    static func identifier(at path: String) -> String? {
        guard let info = AutoGrant.plist(path + "/Contents/Info.plist") else { return nil }
        return identifier(at: path, info: info)
    }

    static func identifier(at path: String, info: [String: Any]) -> String? {
        guard let id = info["CFBundleIdentifier"] as? String, identifiers.contains(id),
              let executable = info["CFBundleExecutable"] as? String,
              !executable.isEmpty, !executable.contains("/"),
              FileManager.default.isExecutableFile(atPath: path + "/Contents/MacOS/" + executable)
        else { return nil }
        return id
    }

    static func settingsURL(for service: String) -> URL? {
        let pane: String
        switch service {
        case "kTCCServiceScreenCapture": pane = "Privacy_ScreenCapture"
        case "kTCCServiceAccessibility": pane = "Privacy_Accessibility"
        default: return nil
        }
        return URL(string: "x-apple.systempreferences:com.apple.preference.security?" + pane)
    }

    /// 不依赖应用正在运行，也不依赖易变的应用名称；兼容自定义 CODEX_HOME。
    static func discover(
        home: String = NSHomeDirectory(),
        environment: [String: String] = ProcessInfo.processInfo.environment,
        runningPaths: [String] = NSWorkspace.shared.runningApplications.compactMap { $0.bundleURL?.path },
        registeredPaths: [String] = identifiers.compactMap {
            NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0)?.path
        }
    ) -> [String] {
        var candidates = runningPaths

        var dirs: [String] = []
        if let customHome = environment["CODEX_HOME"], !customHome.isEmpty {
            let base = (customHome as NSString).expandingTildeInPath
            dirs += [base + "/skydive", base + "/computer-use"]
        }
        dirs += [home + "/.codex/skydive", home + "/.codex/computer-use", "/Applications", home + "/Applications"]
        for dir in dirs {
            for name in (try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? [] where name.hasSuffix(".app") {
                candidates.append(dir + "/" + name)
            }
        }
        // 保留每个客户端的首个副本。运行中和 CODEX_HOME 下的副本优先于旧注册路径。
        var paths: [String: String] = [:]
        for path in candidates + registeredPaths {
            guard path.hasSuffix(".app"), let id = identifier(at: path), paths[id] == nil else { continue }
            paths[id] = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        }
        return identifiers.compactMap { paths[$0] }
    }

    static func status(path: String?, databasePath: String = TCCDB.system.path) -> Status {
        guard let path, let bundleID = identifier(at: path) else { return Status(path: nil) }
        var status = Status(path: path, client: bundleID)
        let query = "SELECT service FROM access WHERE client='\(bundleID)' AND client_type=0 "
            + "AND indirect_object_identifier='UNUSED' AND auth_value=2;"
        let result = Sh.run("/usr/bin/sqlite3", ["-readonly", databasePath, query])
        status.readable = result.status == 0
        if status.readable {
            status.granted = Set(result.out.split(separator: "\n").map(String.init)).intersection(requiredServices)
        }
        return status
    }

    /// 只补电脑操作必需的两项系统权限，不附带通讯录、日历或完全磁盘访问。
    static func authorize(path: String) -> AuthorizationResult {
        guard let bundleID = identifier(at: path) else {
            return AuthorizationResult(status: Status(path: nil), failure: .notFound)
        }
        let info = TCCCore.inspect(path: path)
        guard hasValidSignature(path: path, info: info, identifier: bundleID) else {
            return AuthorizationResult(status: status(path: path), failure: .unsigned)
        }
        let (blob, note) = TCCCore.makeCsreq(dr: info.dr)
        guard let blob, blob.prefix(4) == Data([0xfa, 0xde, 0x0c, 0x00]) else {
            return AuthorizationResult(status: status(path: path), failure: .signature, detail: note)
        }
        let temporary = NSTemporaryDirectory() + "tcc-computer-use-\(UUID().uuidString).bin"
        defer { try? FileManager.default.removeItem(atPath: temporary) }
        do {
            try blob.write(to: URL(fileURLWithPath: temporary), options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: temporary)
        } catch {
            return AuthorizationResult(status: status(path: path), failure: .signature,
                                       detail: error.localizedDescription)
        }
        let sql = "BEGIN IMMEDIATE;\n" + requiredServices.map {
            TCCCore.grantSQL(service: $0, client: bundleID, clientType: 0, csreqPath: temporary)
        }.joined(separator: "\n") + "\nCOMMIT;"
        let result = TCCCore.apply(sql: sql, db: .system, needAdmin: true)
        guard result.status == 0 else {
            return AuthorizationResult(status: status(path: path), failure: .write, detail: result.combined)
        }
        _ = TCCCore.restartTCCD(needAdmin: false)
        let after = status(path: path)
        guard after.ready,
              verifiedServices(client: bundleID, services: requiredServices, csreq: blob) == Set(requiredServices) else {
            return AuthorizationResult(status: after, failure: .verification)
        }
        return AuthorizationResult(status: after)
    }

    static func hasValidSignature(path: String, info: AppInfo, identifier: String) -> Bool {
        info.bundleID == identifier && info.hasDR
            && Sh.run("/usr/bin/codesign", ["--verify", "--strict", path]).status == 0
    }

    static func verifiedServices(client: String, services: [String], csreq: Data,
                                 databasePath: String = TCCDB.system.path) -> Set<String> {
        guard identifiers.contains(client) else { return [] }
        let hex = csreq.map { String(format: "%02X", $0) }.joined()
        let result = Sh.run("/usr/bin/sqlite3", ["-readonly", databasePath,
            "SELECT service FROM access WHERE client='\(client)' AND client_type=0 "
            + "AND indirect_object_identifier='UNUSED' AND auth_value=2 AND hex(csreq)='\(hex)';"])
        guard result.status == 0 else { return [] }
        return Set(result.out.split(separator: "\n").map(String.init)).intersection(services)
    }
}
