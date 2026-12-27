import Foundation

let fm = FileManager.default
let root = NSTemporaryDirectory() + "tcc-regression-\(UUID().uuidString)"
try fm.createDirectory(atPath: root, withIntermediateDirectories: true)
defer { try? fm.removeItem(atPath: root) }

func check(_ condition: @autoclosure () -> Bool, _ message: String) {
    guard condition() else { fatalError(message) }
    print("PASS \(message)")
}

func fixture(_ path: String, id: String, descriptions: [String: String] = [:]) throws {
    try fm.createDirectory(atPath: path + "/Contents/MacOS", withIntermediateDirectories: true)
    var plist = descriptions
    plist["CFBundleIdentifier"] = id
    plist["CFBundleExecutable"] = "helper"
    let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
    try data.write(to: URL(fileURLWithPath: path + "/Contents/Info.plist"))
    try Data("#!/bin/sh\nexit 0\n".utf8).write(to: URL(fileURLWithPath: path + "/Contents/MacOS/helper"))
    try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: path + "/Contents/MacOS/helper")
}

let helper = root + "/home/.codex/computer-use/Renamed Helper.app"
try fixture(helper, id: ComputerUse.legacyID)
check(ComputerUse.identifier(at: helper) == ComputerUse.legacyID, "helper identified without relying on its filename")
check(Set(AutoGrant.systemServices(forBundle: helper)) == Set(ComputerUse.requiredServices),
      "helper without usage descriptions still needs both system permissions")
check(AutoGrant.services(forBundle: helper).isEmpty, "dedicated profile adds no unrelated user permissions")
check(ComputerUse.authorize(path: helper).failure == .unsigned,
      "unsigned helper rejected without requesting administrator access")

let host = root + "/ChatGPT.app"
try fixture(host, id: "com.openai.codex")
check(ComputerUse.identifier(at: host) == nil, "host app cannot be mistaken for the actual helper")
check(AutoGrant.systemServices(forBundle: host).isEmpty, "host app receives no Computer Use preset")
let rejected = ComputerUse.authorize(path: host)
check(rejected.failure == .notFound, "invalid authorization target rejected before touching a database")

let audio = root + "/Audio.app"
try fixture(audio, id: "test.audio", descriptions: ["NSAudioCaptureUsageDescription": "Audio"])
check(AutoGrant.systemServices(forBundle: audio) == ["kTCCServiceScreenCapture"],
      "existing system audio permission detection preserved")
check(AutoGrant.services(forBundle: audio) == ["kTCCServiceAudioCapture"],
      "existing user audio permission detection preserved")

let found = ComputerUse.discover(home: root + "/home", environment: [:], runningPaths: [], registeredPaths: [])
check(found == [helper], "stopped helper discovered under the default home")
let custom = root + "/custom/computer-use/ChatGPT Computer Use.app"
try fixture(custom, id: ComputerUse.legacyID)
let customFound = ComputerUse.discover(home: root + "/empty", environment: ["CODEX_HOME": root + "/custom"],
                                      runningPaths: [], registeredPaths: [])
check(customFound == [custom], "custom CODEX_HOME is supported without a running app")
let deduplicated = ComputerUse.discover(home: root + "/home", environment: [:],
                                       runningPaths: [helper, helper], registeredPaths: [helper])
check(deduplicated == [helper], "running, registered and on-disk discoveries are deduplicated")

let sky = root + "/home/.codex/skydive/Skydive.app"
try fixture(sky, id: ComputerUse.skydiveID, descriptions: ["NSScreenCaptureUsageDescription": "View apps"])
let both = ComputerUse.discover(home: root + "/home", environment: [:], runningPaths: [helper],
                                registeredPaths: [host, helper, sky])
check(both == [sky, helper], "Skydive and the legacy helper are independent even when both are installed")
let customSky = root + "/custom/skydive/Renamed.app"
try fixture(customSky, id: ComputerUse.skydiveID)
check(ComputerUse.discover(home: root + "/home", environment: ["CODEX_HOME": root + "/custom"],
                           runningPaths: [], registeredPaths: [sky]) == [customSky, custom],
      "custom home takes priority over other installed copies")
check(ComputerUse.discover(home: root + "/home", environment: [:], runningPaths: [helper, customSky, sky],
                           registeredPaths: []) == [customSky, helper], "running copy takes priority for each ID")
check(ComputerUse.settingsURL(for: "kTCCServiceScreenCapture")?.query == "Privacy_ScreenCapture"
      && ComputerUse.settingsURL(for: "kTCCServiceAccessibility")?.query == "Privacy_Accessibility"
      && ComputerUse.settingsURL(for: "kTCCServiceMicrophone") == nil, "only the two matching settings panes are offered")
let screen = root + "/Screen.app"
try fixture(screen, id: "org.example.screen", descriptions: ["NSScreenCaptureUsageDescription": "View"])
check(AutoGrant.settingsServices(forBundle: screen, system: []) == ["kTCCServiceScreenCapture"],
      "a screen recording declaration alone is visible for review")
check(AutoGrant.settingsServices(forBundle: screen, system: ["kTCCServiceScreenCapture"]).isEmpty,
      "overlapping audio and screen declarations are not duplicated")
check(AutoGrant.systemServices(forBundle: sky) == ComputerUse.requiredServices &&
      AutoGrant.settingsServices(forBundle: sky, system: ComputerUse.requiredServices).isEmpty,
      "Skydive participates in one-click system authorization with no settings review")
check(ComputerUse.authorize(path: sky).failure == .unsigned,
      "Skydive reaches the same signature checks as the legacy helper")
var skyTarget = AutoTarget(path: sky, bundleID: ComputerUse.skydiveID, hasDR: false, dr: "",
                           services: [], systemServices: ComputerUse.requiredServices, source: "fixture")
skyTarget.systemExisting.allowed = ["kTCCServiceAccessibility"]
check(skyTarget.pendingServices(in: .system) == ["kTCCServiceScreenCapture"] && skyTarget.pendingCount == 1,
      "one-click authorization includes Skydive's missing Screen Recording permission")
skyTarget.systemExisting.allowed.insert("kTCCServiceScreenCapture")
check(skyTarget.pendingCount == 0, "a second scan skips up-to-date Skydive permissions")

let db = root + "/permissions.db"
let setup = Sh.run("/usr/bin/sqlite3", [db, "CREATE TABLE access(service TEXT, client TEXT, client_type INTEGER, "
    + "auth_value INTEGER, indirect_object_identifier TEXT); "
    + "INSERT INTO access VALUES('kTCCServiceAccessibility','\(ComputerUse.legacyID)',0,2,'UNUSED'); "
    + "INSERT INTO access VALUES('kTCCServiceScreenCapture','com.openai.codex',0,2,'UNUSED');"])
check(setup.status == 0, "test database created")
let missing = ComputerUse.status(path: helper, databasePath: db)
check(missing.readable && !missing.ready && missing.granted == ["kTCCServiceAccessibility"],
      "host permission does not satisfy a missing helper permission")
_ = Sh.run("/usr/bin/sqlite3", [db,
    "INSERT INTO access VALUES('kTCCServiceScreenCapture','\(ComputerUse.legacyID)',0,0,'UNUSED');"])
check(!ComputerUse.status(path: helper, databasePath: db).ready, "denied permission is not reported as ready")
_ = Sh.run("/usr/bin/sqlite3", [db, "UPDATE access SET auth_value=2 WHERE client='\(ComputerUse.legacyID)';"])
check(ComputerUse.status(path: helper, databasePath: db).ready, "both helper permissions report ready")
check(!ComputerUse.status(path: helper, databasePath: root + "/absent.db").readable,
      "unreadable database is distinct from ready")
check(!fm.fileExists(atPath: root + "/absent.db"), "status inspection never creates a missing database")

let skySetup = Sh.run("/usr/bin/sqlite3", [db, """
INSERT INTO access VALUES('kTCCServiceAccessibility','com.openai.sky.dive',0,2,'UNUSED');
INSERT INTO access VALUES('kTCCServiceScreenCapture','com.openai.sky.dive',1,2,'UNUSED');
INSERT INTO access VALUES('kTCCServiceScreenCapture','com.openai.sky.dive',0,2,'another.target');
INSERT INTO access VALUES('kTCCServiceScreenCapture','com.openai.sky.dive',0,0,'UNUSED');
"""])
let skyStatus = ComputerUse.status(path: sky, databasePath: db)
check(skySetup.status == 0 && skyStatus.client == ComputerUse.skydiveID && !skyStatus.ready
      && skyStatus.granted == ["kTCCServiceAccessibility"] && ComputerUse.status(path: helper, databasePath: db).ready,
      "legacy, host, path and directed records never satisfy Skydive Screen Recording")
_ = Sh.run("/usr/bin/sqlite3", [db, "UPDATE access SET auth_value=2 WHERE client='com.openai.sky.dive';"])
check(ComputerUse.status(path: sky, databasePath: db).ready, "Skydive refresh reads its own updated status")
check(!ComputerUse.status(path: host, databasePath: db).readable, "unknown app cannot inherit a helper status")

let signatureSetup = Sh.run("/usr/bin/sqlite3", [db, """
ALTER TABLE access ADD COLUMN csreq BLOB;
UPDATE access SET csreq=X'AA';
UPDATE access SET csreq=X'BB' WHERE client='com.openai.sky.dive' AND service='kTCCServiceScreenCapture'
    AND client_type=0 AND indirect_object_identifier='UNUSED';
"""])
check(signatureSetup.status == 0 && ComputerUse.verifiedServices(client: ComputerUse.skydiveID,
    services: ComputerUse.requiredServices, csreq: Data([0xaa]), databasePath: db) == ["kTCCServiceAccessibility"],
    "authorization readback rejects a stale signature despite matching path or directed records")
check(ComputerUse.verifiedServices(client: ComputerUse.skydiveID,
    services: ComputerUse.requiredServices, csreq: Data([0xbb]), databasePath: db) == ["kTCCServiceScreenCapture"],
    "authorization readback recognizes the signed Skydive recording grant")

// 用临时库运行与提权完全相同的写入脚本，验证事务失败不会被重启命令掩盖。
let backup = root + "/backup's file.db"
let restartMarker = root + "/restarted"
func runWrite(_ sql: String, backupPath: String) -> ProcResult {
    let script = TCCCore.privilegedWriteScript(sql: sql, databasePath: db,
        backupPath: backupPath, restartCommand: "/usr/bin/touch " + TCCCore.shellQuote(restartMarker))
    return Sh.run("/bin/sh", [], stdin: Data(script.utf8))
}
let failure = runWrite("BEGIN; UPDATE access SET auth_value=0; INVALID SQL; COMMIT;", backupPath: backup)
check(failure.status != 0, "SQL failure propagates as a failure")
check(!fm.fileExists(atPath: restartMarker), "restart never masks a failed write")
check(ComputerUse.status(path: helper, databasePath: db).ready, "failed transaction leaves original permissions intact")
check(fm.fileExists(atPath: backup), "database was backed up before attempting to write")
check(Sh.run("/usr/bin/sqlite3", [backup, "PRAGMA integrity_check;"]).out.trimmingCharacters(in: .whitespacesAndNewlines) == "ok",
      "backup is a valid SQLite snapshot")
let backupFailure = runWrite("DELETE FROM access;", backupPath: root + "/missing/directory/backup.db")
check(backupFailure.status != 0 && ComputerUse.status(path: helper, databasePath: db).ready,
      "backup failure stops authorization before any write")
let success = runWrite("BEGIN; UPDATE access SET auth_value=0; COMMIT;", backupPath: root + "/second.db")
check(success.status == 0 && fm.fileExists(atPath: restartMarker), "successful write reaches the restart step")
check(!ComputerUse.status(path: helper, databasePath: db).ready, "successful write changes the test database")

let regrantDB = root + "/regrant.db"
let regrantClient = "com.example.target'quoted"
let quotedClient = regrantClient.replacingOccurrences(of: "'", with: "''")
let regrantSetup = Sh.run("/usr/bin/sqlite3", [regrantDB, """
CREATE TABLE access (
  service TEXT, client TEXT, client_type INTEGER, auth_value INTEGER, auth_reason INTEGER,
  auth_version INTEGER, csreq BLOB, policy_id INTEGER,
  indirect_object_identifier_type INTEGER, indirect_object_identifier TEXT,
  flags INTEGER, last_modified INTEGER,
  PRIMARY KEY(service, client, client_type, indirect_object_identifier)
);
INSERT INTO access VALUES('kTCCServiceAppleEvents','\(quotedClient)',0,0,4,1,X'AA',NULL,NULL,'UNUSED',0,1);
INSERT INTO access VALUES('kTCCServiceAppleEvents','\(quotedClient)',0,0,4,1,X'BB',NULL,1,'com.example.destination',0,1);
INSERT INTO access VALUES('kTCCServiceCamera','\(quotedClient)',0,0,4,1,X'CC',NULL,0,'UNUSED',0,1);
CREATE TABLE regrant_events (action TEXT, client TEXT, service TEXT);
CREATE TRIGGER record_revoke AFTER DELETE ON access BEGIN
  INSERT INTO regrant_events VALUES('DELETE', OLD.client, OLD.service);
END;
CREATE TRIGGER record_grant AFTER INSERT ON access BEGIN
  INSERT INTO regrant_events VALUES('INSERT', NEW.client, NEW.service);
END;
"""])
check(regrantSetup.status == 0, "regrant fixture created")
let csreqFixture = root + "/regrant.csreq"
try Data([0xDE, 0xAD]).write(to: URL(fileURLWithPath: csreqFixture))
let regrantSQL = "PRAGMA recursive_triggers=OFF;\nBEGIN IMMEDIATE;\n"
    + TCCCore.revokeThenGrantSQL(service: "kTCCServiceAppleEvents", client: regrantClient,
                                 clientType: 0, csreqPath: csreqFixture)
    + "\nCOMMIT;"
let regrant = Sh.run("/usr/bin/sqlite3", ["-bail", regrantDB, regrantSQL])
check(regrant.status == 0, "revoke-then-grant SQL completes in one transaction")
let regrantEvents = Sh.run("/usr/bin/sqlite3", [regrantDB,
    "SELECT action FROM regrant_events WHERE client='\(quotedClient)' ORDER BY rowid;"])
check(regrantEvents.out.split(separator: "\n") == ["DELETE", "INSERT"],
      "regrant explicitly deletes the standard row with NULL type before inserting")
let standardGrant = Sh.run("/usr/bin/sqlite3", [regrantDB,
    "SELECT auth_value || ':' || hex(csreq) FROM access WHERE service='kTCCServiceAppleEvents' "
    + "AND client='\(quotedClient)' AND indirect_object_identifier_type=0 "
    + "AND indirect_object_identifier='UNUSED';"])
check(standardGrant.out.trimmingCharacters(in: .whitespacesAndNewlines) == "2:DEAD",
      "regrant replaces the standard row with current authorization and csreq")
let targetedGrant = Sh.run("/usr/bin/sqlite3", [regrantDB,
    "SELECT auth_value || ':' || hex(csreq) FROM access WHERE service='kTCCServiceAppleEvents' "
    + "AND client='\(quotedClient)' AND indirect_object_identifier_type=1 "
    + "AND indirect_object_identifier='com.example.destination';"])
check(targetedGrant.out.trimmingCharacters(in: .whitespacesAndNewlines) == "0:BB",
      "regrant leaves AppleEvents target-specific rows untouched")
let otherService = Sh.run("/usr/bin/sqlite3", [regrantDB,
    "SELECT auth_value || ':' || hex(csreq) FROM access WHERE service='kTCCServiceCamera' "
    + "AND client='\(quotedClient)' AND indirect_object_identifier_type=0;"])
check(otherService.out.trimmingCharacters(in: .whitespacesAndNewlines) == "0:CC",
      "regrant leaves other service rows untouched")
let microphone = "kTCCServiceMicrophone"
let camera = "kTCCServiceCamera"
let appleEvents = "kTCCServiceAppleEvents"
let accessibility = "kTCCServiceAccessibility"
let audioCapture = "kTCCServiceAudioCapture"
let updatedAt = AutoGrant.bundleUpdatedAt(audio, executable: "helper")
check(updatedAt > 0, "automatic grant reads the app installation timestamp")
check(AutoGrant.bundleUpdatedAt(root + "/absent.app", executable: "helper") == 0,
      "missing app files do not make a permission stale")
let autoSetup = Sh.run("/usr/bin/sqlite3", [regrantDB, """
INSERT INTO access VALUES('\(microphone)','test.audio',0,2,4,1,X'AA',NULL,NULL,'UNUSED',0,\(updatedAt - 120));
INSERT INTO access VALUES('\(camera)','test.audio',0,2,4,1,X'BB',NULL,0,'UNUSED',0,\(updatedAt));
INSERT INTO access VALUES('\(appleEvents)','test.audio',0,2,4,1,X'CC',NULL,1,'com.example.destination',0,1);
INSERT INTO access VALUES('\(accessibility)','test.audio',0,0,4,1,X'DD',NULL,0,'UNUSED',0,\(updatedAt - 120));
"""])
check(autoSetup.status == 0, "automatic grant fixture covers stale, current, and recipient-specific rows")
let grants = AutoGrant.existingGrants(databasePath: regrantDB)["test.audio"]!
var autoTarget = AutoTarget(path: audio, bundleID: "test.audio", hasDR: false, dr: "",
                            drImplicit: "cdhash H\"a4b8bc85d59105269ddafc70d53f0c82ac9a6ded\"",
                            services: [microphone, camera, appleEvents, audioCapture],
                            systemServices: [accessibility], source: "fixture", updatedAt: updatedAt,
                            existing: grants, systemExisting: grants)
check(autoTarget.pendingServices(in: .user) == [microphone, audioCapture],
      "automatic pass selects only the stale and missing user permissions")
check(autoTarget.requirementForGrant(in: .user) == autoTarget.drImplicit,
      "renewing an ad-hoc app uses its current code requirement")
check(autoTarget.pendingServices(in: .system) == [accessibility]
      && autoTarget.systemExisting.needsRefresh(accessibility, updatedAt: updatedAt),
      "a stale denied permission is scheduled for revoke and grant in the system pass")
let autoSQL = autoTarget.pendingServices(in: .user).map {
    AutoGrant.permissionSQL(for: autoTarget, service: $0, db: .user, csreqPath: csreqFixture)
}.joined(separator: "\n")
check(autoSQL.components(separatedBy: "DELETE FROM access").count == 2,
      "automatic grant explicitly revokes only the stale permission")
let autoWrite = Sh.run("/usr/bin/sqlite3", ["-bail", regrantDB, "BEGIN IMMEDIATE;\n" + autoSQL + "\nCOMMIT;"])
check(autoWrite.status == 0, "automatic renewal and missing grants commit together")
let updatedGrants = AutoGrant.existingGrants(databasePath: regrantDB)["test.audio"]!
autoTarget.existing = updatedGrants
check(autoTarget.pendingServices(in: .user).isEmpty, "repeated scan leaves the renewed permissions alone")
check(updatedGrants.standardModifiedAt[camera] == updatedAt && updatedGrants.standardModifiedAt[appleEvents] == 0,
      "automatic renewal preserves current grants and specific Automation recipients")
// A valid permission may predate a reinstall. Equally, a different build
// may have the same timestamp as the old one.
let signedPath = "/usr/bin/true"
let (requirement, _) = TCCCore.makeCsreq(dr: "identifier \"com.apple.true\"")
let requirementHex = requirement!.map { String(format: "%02X", $0) }.joined()
let signatureCheck = PermissionSignatureCheck(path: signedPath)
check(signatureCheck.check(requirementHex) == .matches, "valid app satisfies the stored code requirement")
check(PermissionSignatureCheck(path: "/usr/bin/false").check(requirementHex) == .mismatch,
      "a different executable does not inherit an allowed result")
check(signatureCheck.check("") == .unbound && signatureCheck.check("a1") == .unverified,
      "absent and unreadable requirements are distinct")
let insertSignature = Sh.run("/usr/bin/sqlite3", [regrantDB,
    "INSERT INTO access VALUES('\(microphone)','test.signed',0,2,4,1,X'\(requirementHex)',NULL,NULL,'UNUSED',0,500);"])
check(insertSignature.status == 0, "signature fixture created")
var signedGrants = AutoGrant.existingGrants(databasePath: regrantDB)["test.signed"]!
signedGrants.checkSignatures(using: signatureCheck)
check(!signedGrants.needsRefresh(microphone, updatedAt: 501),
      "a newer file with a matching signature keeps its current grant")
signedGrants.checkSignatures(using: PermissionSignatureCheck(path: "/usr/bin/false"))
check(signedGrants.needsRefresh(microphone, updatedAt: 500),
      "same-second replacement is detected when the signature differs")
print("All TCC regression checks passed. No system permissions were changed.")
