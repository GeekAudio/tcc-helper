// TCCAuto.swift —— 自动授权：不靠人肉选，从系统里「反推」谁需要什么权限
//
// 两条线索：
//   ① App 的 Info.plist 里已经声明了自己要什么权限
//      （NSMicrophoneUsageDescription → 麦克风，NSAudioCaptureUsageDescription → 系统音频采集 …）
//   ② 真正申请权限的往往是**后台组件**，不一定是主 App
//      （例：Loopback 的麦克风/系统音频其实属于包内的 Audio Routing Kit (ARK).app）
//      ⇒ 扫 launchd 注册的每个 job，把它解析回所属的 .app，再看那个 .app 的 Info.plist

import Foundation
import AppKit
import Darwin

struct AutoPermissions {
    var allowed: Set<String> = []
    var standardModifiedAt: [String: Int64] = [:]
    var requirements: [String: String] = [:]
    var signatures: [String: PermissionSignature] = [:]

    mutating func checkSignatures(using check: PermissionSignatureCheck) {
        for (service, requirement) in requirements where allowed.contains(service) {
            signatures[service] = check.check(requirement)
        }
    }

    func needsRefresh(_ service: String, updatedAt: Int64) -> Bool {
        // Installer timestamps may be preserved or rounded to the same second.
        switch signatures[service] {
        case .matches: return false
        case .mismatch: return true
        default: break
        }
        guard let modifiedAt = standardModifiedAt[service], modifiedAt > 0 else { return false }
        return modifiedAt < updatedAt
    }
}

struct AutoTarget: Identifiable {
    var id: String { path }
    var path: String
    var bundleID: String
    var hasDR: Bool
    var dr: String
    var drImplicit: String = ""
    var services: [String]          // 由 Info.plist 推导（用户库）
    var systemServices: [String] = []  // 由 Info.plist 推导（系统库）
    var source: String              // 从哪儿发现的
    var updatedAt: Int64 = 0
    var existing = AutoPermissions()
    var systemExisting = AutoPermissions()
    var selected: Bool = true
    // 录屏声明单独提示用户在系统设置确认，不加入批量写入队列。
    var settingsServices: [String] = []

    var displayName: String { ((path as NSString).lastPathComponent as NSString).deletingPathExtension }
    func declaredServices(in db: TCCDB) -> [String] { db == .system ? systemServices : services }

    func permissions(in db: TCCDB) -> AutoPermissions { db == .system ? systemExisting : existing }

    var pendingSettings: [String] {
        settingsServices.filter {
            !systemExisting.allowed.contains($0) || systemExisting.signatures[$0] == .mismatch
        }
    }

    func pendingServices(in db: TCCDB) -> [String] {
        let grants = permissions(in: db)
        return declaredServices(in: db).filter {
            !grants.allowed.contains($0) || grants.needsRefresh($0, updatedAt: updatedAt)
        }
    }

    var pendingCount: Int { pendingServices(in: .user).count + pendingServices(in: .system).count }

    func requirementForGrant(in db: TCCDB) -> String {
        hasDR ? dr : drImplicit
    }
}

enum AutoGrant {

    /// Info.plist 键 → TCC 服务。顺序无所谓，后面会按系统真实服务清单过滤。
    ///
    /// ★ macOS 15 起「系统音频录制」并入了「屏幕录制」权限（kTCCServiceScreenCapture，
    ///   存在**系统库**），而 kTCCServiceAudioCapture 仍留在用户库给旧 API 用。
    ///   同一个 App 往往两条都要：用户库那条给 CoreAudio 的旧接口，系统库那条给新接口。
    ///   这里只映射用户库那条，系统库由 systemServices 单独处理。
    static let usageMap: [(key: String, service: String)] = [
        ("NSMicrophoneUsageDescription",              "kTCCServiceMicrophone"),
        ("NSCameraUsageDescription",                  "kTCCServiceCamera"),
        ("NSAudioCaptureUsageDescription",            "kTCCServiceAudioCapture"),
        ("NSAppleEventsUsageDescription",             "kTCCServiceAppleEvents"),
        ("NSBluetoothAlwaysUsageDescription",         "kTCCServiceBluetoothAlways"),
        ("NSBluetoothPeripheralUsageDescription",     "kTCCServiceBluetoothPeripheral"),
        ("NSContactsUsageDescription",                "kTCCServiceContactsFull"),
        ("NSCalendarsUsageDescription",               "kTCCServiceCalendar"),
        ("NSCalendarsFullAccessUsageDescription",     "kTCCServiceCalendar"),
        ("NSRemindersUsageDescription",               "kTCCServiceReminders"),
        ("NSRemindersFullAccessUsageDescription",     "kTCCServiceReminders"),
        ("NSPhotoLibraryUsageDescription",            "kTCCServicePhotos"),
        ("NSPhotoLibraryAddUsageDescription",         "kTCCServicePhotosAdd"),
        ("NSAppleMusicUsageDescription",              "kTCCServiceMediaLibrary"),
        ("NSDesktopFolderUsageDescription",           "kTCCServiceSystemPolicyDesktopFolder"),
        ("NSDocumentsFolderUsageDescription",         "kTCCServiceSystemPolicyDocumentsFolder"),
        ("NSDownloadsFolderUsageDescription",         "kTCCServiceSystemPolicyDownloadsFolder"),
        ("NSRemovableVolumesUsageDescription",        "kTCCServiceSystemPolicyRemovableVolumes"),
        ("NSNetworkVolumesUsageDescription",          "kTCCServiceSystemPolicyNetworkVolumes"),
        ("NSFileProviderDomainUsageDescription",      "kTCCServiceFileProviderDomain"),
        ("NSFileProviderPresenceUsageDescription",    "kTCCServiceFileProviderPresence"),
        ("NSFocusStatusUsageDescription",             "kTCCServiceFocusStatus"),
        ("NSMotionUsageDescription",                  "kTCCServiceMotion"),
        ("NSLocationUsageDescription",                "kTCCServiceLocation"),
        ("NSLocationWhenInUseUsageDescription",       "kTCCServiceLocation"),
        ("NSSpeechRecognitionUsageDescription",       "kTCCServiceSpeechRecognition"),
        ("NSUserTrackingUsageDescription",            "kTCCServiceUserTracking"),
        ("NSSystemAdministrationUsageDescription",    "kTCCServiceSystemPolicySysAdminFiles"),
        ("NSAccessorySetupKitSupports",               "kTCCServiceAccessorySetup"),
    ]

    /// Info.plist 键 → **系统库**里的服务。
    ///
    /// ★ 这是旧版本最大的漏：macOS 15 起「系统音频录制」改走 ScreenCaptureKit，
    ///   权限落在**系统库**的 `kTCCServiceScreenCapture`（和屏幕录制共用一条）；
    ///   用户库那条 `kTCCServiceAudioCapture` 只服务旧 CoreAudio 接口。
    ///   只写用户库 ⇒ 新接口仍然没权限，表现就是「明明授权了却用不了」。
    ///   写系统库需要管理员密码，所以放在第二趟单独跑，一次提权批量写完。
    static let systemUsageMap: [(key: String, service: String)] = [
        ("NSAudioCaptureUsageDescription", "kTCCServiceScreenCapture"),
    ]

    // MARK: plist 读取

    static func plist(_ path: String) -> [String: Any]? {
        guard let d = FileManager.default.contents(atPath: path) else { return nil }
        return (try? PropertyListSerialization.propertyList(from: d, options: [], format: nil)) as? [String: Any]
    }

    // MARK: 从 Info.plist 推导服务

    static func bundleID(of bundle: String) -> String? {
        plist(bundle + "/Contents/Info.plist")?["CFBundleIdentifier"] as? String
    }

    /// 安装器可能保留构建时的修改时间，因此也检查文件状态时间。
    /// 资源签名可识别只更新签名资源的安装包。
    static func bundleUpdatedAt(_ path: String, executable: String?) -> Int64 {
        var files = [path + "/Contents/Info.plist", path + "/Contents/_CodeSignature/CodeResources"]
        if let executable, !executable.isEmpty, !executable.contains("/") {
            files.append(path + "/Contents/MacOS/" + executable)
        }
        return files.reduce(0) { latest, file in
            var attributes = stat()
            guard stat(file, &attributes) == 0 else { return latest }
            return max(latest, Int64(attributes.st_mtimespec.tv_sec),
                       Int64(attributes.st_ctimespec.tv_sec), Int64(attributes.st_birthtimespec.tv_sec))
        }
    }

    /// 惰性补签名信息。
    /// ★ 扫描时**不能**对每个 App 都跑 codesign —— 每次是一个子进程，几十个就是十几秒
    ///   （实测：36 个 App 串行要 17–21 秒）。所以扫描阶段不碰它，只在真要写入/展示时补，
    ///   而且补的时候**并行**跑。
    static func enrich(_ t: inout AutoTarget) {
        let info = TCCCore.inspect(path: t.path)
        t.hasDR = info.hasDR
        t.dr = info.dr
        t.drImplicit = info.drImplicit
    }

    /// 并行补齐一批目标的签名信息（串行的话每个 codesign 约 0.5s，几十个就很明显）
    static func enrichAll(_ targets: [AutoTarget]) -> [AutoTarget] {
        var out = targets
        let idx = out.indices.filter { out[$0].dr.isEmpty && out[$0].drImplicit.isEmpty }
        guard !idx.isEmpty else { return out }
        let paths = idx.map { out[$0].path }      // 先取出不可变副本，避免并发读数组
        var requirements = [(explicit: String, implicit: String)](repeating: ("", ""), count: idx.count)
        let lock = NSLock()
        DispatchQueue.concurrentPerform(iterations: idx.count) { k in
            let info = TCCCore.inspect(path: paths[k])
            lock.lock()
            requirements[k] = (info.dr, info.drImplicit)
            lock.unlock()
        }
        for (k, i) in idx.enumerated() {
            let requirement = requirements[k]
            out[i].hasDR = !requirement.explicit.isEmpty
            out[i].dr = requirement.explicit
            out[i].drImplicit = requirement.implicit
        }
        return out
    }

    static func services(forBundle bundle: String) -> [String] {
        guard let info = plist(bundle + "/Contents/Info.plist") else { return [] }
        return services(info: info)
    }

    private static func services(info: [String: Any]) -> [String] {
        let known = Set(ServiceCatalog.systemServices())
        var out: [String] = []
        for (key, service) in usageMap {
            guard info[key] != nil else { continue }
            // 只保留系统 tccd 真认识的服务名，避免写进去也是无效条目
            guard known.isEmpty || known.contains(service) else { continue }
            if !out.contains(service) { out.append(service) }
        }
        return out
    }

    /// 同一个 App 需要在**系统库**里补的服务
    static func systemServices(forBundle bundle: String) -> [String] {
        guard let info = plist(bundle + "/Contents/Info.plist") else { return [] }
        return systemServices(info: info, helperID: ComputerUse.identifier(at: bundle, info: info))
    }

    private static func systemServices(info: [String: Any], helperID: String?) -> [String] {
        if helperID != nil { return ComputerUse.requiredServices }
        let known = Set(ServiceCatalog.systemServices())
        var out: [String] = []
        for (key, service) in systemUsageMap {
            guard info[key] != nil else { continue }
            guard known.isEmpty || known.contains(service) else { continue }
            if !out.contains(service) { out.append(service) }
        }
        return out
    }

    static func settingsServices(forBundle bundle: String, system: [String]) -> [String] {
        guard let info = plist(bundle + "/Contents/Info.plist") else { return [] }
        return settingsServices(info: info, system: system)
    }

    private static func settingsServices(info: [String: Any], system: [String]) -> [String] {
        guard !system.contains("kTCCServiceScreenCapture"),
              let usage = info["NSScreenCaptureUsageDescription"] as? String,
              !usage.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return [] }
        return ["kTCCServiceScreenCapture"]
    }

    // MARK: 路径 → 所属 .app

    /// 从可执行文件路径往上找到所属的 .app（ARK 那种「.driver 里套 .app」也能命中）
    static func enclosingApp(of path: String) -> String? {
        var p = path
        for _ in 0..<14 {
            if p.hasSuffix(".app") { return p }
            let parent = (p as NSString).deletingLastPathComponent
            if parent == p || parent == "/" || parent.isEmpty { return nil }
            p = parent
        }
        return nil
    }

    /// 在一个 .app 内部找子组件（Loopback 那种 helper 就在这里）
    static func nestedApps(in bundle: String) -> [String] {
        let subdirs = ["Contents/Library/LoginItems", "Contents/Library/LaunchServices",
                       "Contents/XPCServices", "Contents/PlugIns", "Contents/Helpers",
                       "Contents/Resources", "Contents/MacOS"]
        var out: [String] = []
        for sub in subdirs {
            let dir = bundle + "/" + sub
            guard let names = try? FileManager.default.contentsOfDirectory(atPath: dir) else { continue }
            for n in names where n.hasSuffix(".app") {
                let p = dir + "/" + n
                if !out.contains(p) { out.append(p) }
            }
            // Resources 下常见的再深一层
            for n in names {
                let d2 = dir + "/" + n
                var isDir: ObjCBool = false
                guard FileManager.default.fileExists(atPath: d2, isDirectory: &isDir), isDir.boolValue else { continue }
                guard let inner = try? FileManager.default.contentsOfDirectory(atPath: d2) else { continue }
                for m in inner where m.hasSuffix(".app") {
                    let p = d2 + "/" + m
                    if !out.contains(p) { out.append(p) }
                }
            }
        }
        return out
    }

    // MARK: 候选来源

    /// 会被当作「可执行包」收集的扩展名。
    /// ★ 只认 .app 会漏掉 AudioServerPlugIn —— 典型例子是 SoundSource 的
    ///   `/Library/Audio/Plug-Ins/HAL/ARK.driver`，它的真正申请者
    ///   `Audio Routing Kit (ARK).app`（com.rogueamoeba.arkaudiod）藏在
    ///   `ARK.driver/Contents/Resources/` 里。只扫 .app 的话整个驱动被跳过，
    ///   用户就会看到「ARK 需要授权」的弹窗却没人处理。
    static let bundleSuffixes = [".app", ".driver", ".xpc", ".appex", ".plugin", ".kext"]

    static func appsUnder(_ root: String, depth: Int = 2) -> [String] {
        var out: [String] = []
        func walk(_ dir: String, _ d: Int) {
            guard d >= 0, let names = try? FileManager.default.contentsOfDirectory(atPath: dir) else { return }
            for n in names {
                let p = dir + "/" + n
                if bundleSuffixes.contains(where: { n.hasSuffix($0) }) { out.append(p); continue }
                var isDir: ObjCBool = false
                if FileManager.default.fileExists(atPath: p, isDirectory: &isDir), isDir.boolValue {
                    walk(p, d - 1)
                }
            }
        }
        walk(root, depth)
        return out
    }

    /// launchd 注册的后台组件 —— 自动授权最关键的一路
    static func launchdPrograms() -> [String] {
        let dirs = ["/Library/LaunchAgents", "/Library/LaunchDaemons",
                    NSHomeDirectory() + "/Library/LaunchAgents"]
        var out: [String] = []
        for d in dirs {
            guard let files = try? FileManager.default.contentsOfDirectory(atPath: d) else { continue }
            for f in files where f.hasSuffix(".plist") {
                guard let dict = plist(d + "/" + f) else { continue }
                if let prog = dict["Program"] as? String {
                    out.append(prog)
                } else if let args = dict["ProgramArguments"] as? [String], let first = args.first {
                    out.append(first)
                }
            }
        }
        return out
    }

    /// 后台组件常住的目录（音频驱动、特权 helper…）
    static let helperDirs = [
        "/Library/Audio/Plug-Ins/HAL",
        "/Library/Audio/Plug-Ins/Components",
        "/Library/PrivilegedHelperTools",
        "/Library/Internet Plug-Ins",
    ]

    // MARK: 扫描

    static func scan(roots: [String] = ["/Applications"],
                     includeLaunchd: Bool = true,
                     includeRunning: Bool = true,
                     includeHelpers: Bool = true) -> [AutoTarget] {

        var candidates: [(path: String, source: String)] = []
        func add(_ p: String, _ s: String) {
            guard !candidates.contains(where: { $0.path == p }) else { return }
            candidates.append((p, s))
        }

        for r in roots {
            for a in appsUnder(r) { add(a, "目录 \(r)") }
        }

        if includeHelpers {
            for path in ComputerUse.discover(runningPaths: []) { add(path, "Computer Use") }
            for d in helperDirs {
                for a in appsUnder(d, depth: 3) { add(a, "组件目录 \(d)") }
            }
        }

        if includeLaunchd {
            for prog in launchdPrograms() {
                if let app = enclosingApp(of: prog) { add(app, "launchd 后台组件") }
            }
        }

        if includeRunning {
            for a in NSWorkspace.shared.runningApplications {
                if let u = a.bundleURL?.path, u.hasSuffix(".app") { add(u, "运行中") }
            }
        }

        // 主 App + 其内部子组件
        var targetsByBundleID: [String: AutoTarget] = [:]
        var seen = Set<String>()
        func consider(_ bundle: String, _ source: String) {
            guard !seen.contains(bundle) else { return }
            seen.insert(bundle)
            guard let info = plist(bundle + "/Contents/Info.plist"),
                  let bid = info["CFBundleIdentifier"] as? String, !bid.isEmpty else { return }
            let helperID = ComputerUse.identifier(at: bundle, info: info)
            let svc = helperID == ComputerUse.skydiveID ? [] : services(info: info)
            let sysSvc = systemServices(info: info, helperID: helperID)
            let settings = settingsServices(info: info, system: sysSvc)
            guard !svc.isEmpty || !sysSvc.isEmpty || !settings.isEmpty else { return }
            let updatedAt = bundleUpdatedAt(bundle, executable: info["CFBundleExecutable"] as? String)
            // 同一 Bundle ID 共用权限条目。存在多个副本时以较新的安装为准。
            if let existing = targetsByBundleID[bid], existing.updatedAt >= updatedAt { return }
            // 签名信息先留空，真要写入时再用 enrich() 补
            // （扫描阶段对每个 App 跑 codesign 会让 36 个 App 花掉 17–21 秒）
            targetsByBundleID[bid] = AutoTarget(path: bundle, bundleID: bid,
                                               hasDR: false, dr: "",
                                               services: svc, systemServices: sysSvc,
                                               source: source, updatedAt: updatedAt, settingsServices: settings)
        }

        for c in candidates {
            consider(c.path, c.source)
            for nested in nestedApps(in: c.path) {
                consider(nested, "包内子组件（属于 \((c.path as NSString).lastPathComponent)）")
            }
        }
        let existingUser = existingGrants(databasePath: TCCDB.user.path)
        let existingSystem = existingGrants(databasePath: TCCDB.system.path)
        let targets = targetsByBundleID.values.map { target in
            var target = target
            target.existing = existingUser[target.bundleID] ?? AutoPermissions()
            target.systemExisting = existingSystem[target.bundleID] ?? AutoPermissions()
            let check = PermissionSignatureCheck(path: target.path)
            target.existing.checkSignatures(using: check)
            target.systemExisting.checkSignatures(using: check)
            return target
        }
        return targets.sorted { $0.bundleID < $1.bundleID }
    }

    /// 记录允许状态和通用条目的日期。独立的自动化接收方不参与日期比较。
    static func existingGrants(databasePath: String) -> [String: AutoPermissions] {
        let sql = """
            SELECT client, service, MAX(CASE WHEN auth_value=2 THEN 1 ELSE 0 END),
                COALESCE(MAX(CASE WHEN indirect_object_identifier='UNUSED' THEN last_modified END), 0),
                MAX(CASE WHEN indirect_object_identifier='UNUSED' AND auth_value=2 THEN hex(csreq) END)
            FROM access WHERE client_type=0 GROUP BY client, service;
            """
        let r = Sh.run("/usr/bin/sqlite3", ["-readonly", "-separator", "|", databasePath, sql])
        guard r.status == 0 else { return [:] }
        var out: [String: AutoPermissions] = [:]
        for line in r.out.split(separator: "\n") {
            let f = line.split(separator: "|", maxSplits: 4, omittingEmptySubsequences: false).map(String.init)
            guard f.count == 5, let timestamp = Int64(f[3]) else { continue }
            out[f[0], default: AutoPermissions()].standardModifiedAt[f[1]] = timestamp
            if !f[4].isEmpty { out[f[0], default: AutoPermissions()].requirements[f[1]] = f[4] }
            if f[2] == "1" {
                out[f[0], default: AutoPermissions()].allowed.insert(f[1])
            }
        }
        return out
    }

    // MARK: 批量授权

    struct BatchResult {
        var granted = 0
        var failed = 0
        var log: [String] = []
    }

    static func permissionSQL(for target: AutoTarget, service: String, db: TCCDB, csreqPath: String?) -> String {
        if target.permissions(in: db).needsRefresh(service, updatedAt: target.updatedAt) {
            return TCCCore.revokeThenGrantSQL(service: service, client: target.bundleID,
                                             clientType: 0, csreqPath: csreqPath)
        }
        if let csreqPath {
            return TCCCore.grantSQL(service: service, client: target.bundleID, clientType: 0, csreqPath: csreqPath)
        }
        return TCCCore.grantSQLNoCsreq(service: service, client: target.bundleID, clientType: 0)
    }

    /// 一次事务写完所有条目，只备份一次、只重启一次 tccd
    static func applyBatch(_ items: [AutoTarget], db: TCCDB, needAdmin: Bool = false) -> BatchResult {
        var res = BatchResult()
        var sql = "BEGIN IMMEDIATE;\n"
        var tmps: [String] = []
        var computerUseWrites: [(target: AutoTarget, services: [String], csreq: Data)] = []
        var ordinaryWrites: [(target: AutoTarget, services: [String])] = []
        defer { for path in tmps { try? FileManager.default.removeItem(atPath: path) } }

        for var t in items {
            let svcList = t.pendingServices(in: db)
            guard !svcList.isEmpty else { continue }
            if t.dr.isEmpty && t.drImplicit.isEmpty { enrich(&t) }
            var csreqPath: String? = nil
            let isComputerUse = db == .system && ComputerUse.identifiers.contains(t.bundleID)
            if isComputerUse {
                let signature = TCCCore.inspect(path: t.path)
                guard ComputerUse.identifier(at: t.path) == t.bundleID,
                      ComputerUse.hasValidSignature(path: t.path, info: signature, identifier: t.bundleID) else {
                    res.failed += svcList.count
                    res.log.append("✗ \(t.displayName)：缺少有效的应用签名")
                    continue
                }
                t.dr = signature.dr
                t.hasDR = true
            }
            let requirement = t.requirementForGrant(in: db)
            if requirement.isEmpty && svcList.contains(where: { t.permissions(in: db).requirements[$0] != nil }) {
                res.failed += svcList.count
                res.log.append("✗ \(t.displayName)：无法核对当前签名，保留原绑定。")
                continue
            }
            if !requirement.isEmpty {
                let (blob, note) = TCCCore.makeCsreq(dr: requirement)
                guard let blob, blob.starts(with: [0xfa, 0xde, 0x0c, 0x00]) else {
                    res.failed += svcList.count
                    res.log.append("✗ \(t.displayName)：\(note)")
                    continue
                }
                let path = NSTemporaryDirectory() + "tccauto-\(UUID().uuidString).bin"
                do {
                    try blob.write(to: URL(fileURLWithPath: path), options: .atomic)
                    csreqPath = path
                    tmps.append(path)
                    if isComputerUse {
                        computerUseWrites.append((t, svcList, blob))
                    }
                } catch {
                    res.failed += svcList.count
                    res.log.append("✗ \(t.displayName)：\(error.localizedDescription)")
                    continue
                }
            }
            if !isComputerUse { ordinaryWrites.append((t, svcList)) }
            for s in svcList {
                sql += permissionSQL(for: t, service: s, db: db, csreqPath: csreqPath) + "\n"
                res.granted += 1
                let action = t.permissions(in: db).needsRefresh(s, updatedAt: t.updatedAt) ? "重授" : "补齐"
                res.log.append("+ \(action) \(t.displayName)  [\(t.bundleID)]  \(s)"
                               + (csreqPath != nil ? "" : "   (csreq 留空)"))
            }
        }
        sql += "COMMIT;\n"

        if res.granted == 0 {
            if res.failed == 0 { res.log.append("没有需要写入的条目") }
            return res
        }

        // ★ 系统库是 root:wheel，用户态 cp 必然失败 —— 备份放进提权脚本里做
        if db == .system {
            res.log.append("备份在提权脚本内完成")
        } else if let bk = TCCCore.backup(db) {
            res.log.append("已备份 → \(bk)")
        } else {
            res.log.append("⚠️ 备份失败（可能缺完全磁盘访问权限）")
        }

        let r = TCCCore.apply(sql: sql, db: db, needAdmin: needAdmin)
        if r.status != 0 {
            res.failed += res.granted
            res.granted = 0
            res.log.append("✗ 写入失败：\(r.combined)")
            return res
        }
        // 提权脚本里已经 kickstart 过一次；这里再以**用户身份**补一次。
        // 原因：用户域里 kickstart 是实测有效的路径（pid 438 → 3275），
        // 而 root 在提权脚本里操作 gui/<uid> 域没实测过，双保险。
        _ = TCCCore.restartTCCD(needAdmin: false)
        if !ordinaryWrites.isEmpty {
            let records = existingGrants(databasePath: db.path)
            for write in ordinaryWrites {
                var grants = records[write.target.bundleID] ?? AutoPermissions()
                grants.checkSignatures(using: PermissionSignatureCheck(path: write.target.path))
                let signed = !write.target.requirementForGrant(in: db).isEmpty
                let failed = write.services.filter {
                    !grants.allowed.contains($0) || (signed && grants.signatures[$0] != .matches)
                }
                if !failed.isEmpty {
                    res.granted -= failed.count
                    res.failed += failed.count
                    res.log.append("✗ \(write.target.displayName)：授权或签名回读异常 \(failed.joined(separator: ", "))")
                }
            }
        }
        for write in computerUseWrites {
            let verified = ComputerUse.verifiedServices(client: write.target.bundleID,
                                                        services: write.services, csreq: write.csreq)
            let unverified = write.services.filter { !verified.contains($0) }
            if !unverified.isEmpty {
                res.granted -= unverified.count
                res.failed += unverified.count
                res.log.append("✗ \(write.target.displayName)：未能回读确认 \(unverified.joined(separator: ", "))")
            }
        }
        res.log.append("✓ 共写入 \(res.granted) 条")
        return res
    }
}
