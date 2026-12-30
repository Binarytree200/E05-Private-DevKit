import Foundation

@main
enum SupportTests {
    static func main() throws {
        var checks = 0
        func check(_ condition: @autoclosure () -> Bool, _ message: String) throws {
            checks += 1
            if !condition() { throw NSError(domain: message, code: 1) }
        }
        let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        let fm = FileManager.default
        let scratch = root.appendingPathComponent("work/e05/mac-assistant/test-support-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: scratch) }

        let prefix = try Data(contentsOf: root.appendingPathComponent("work/e05/mac-assistant/resources/r2-boot-8k.bin"))
        var image = Data(repeating: 0, count: AssistantSupport.imageSize)
        image.replaceSubrange(0..<8192, with: prefix)
        let valid = scratch.appendingPathComponent("20260101-good", isDirectory: true)
        try fm.createDirectory(at: valid, withIntermediateDirectories: true)
        let backup = valid.appendingPathComponent("before.bin")
        try image.write(to: backup)
        let hash = try AssistantSupport.sha256(backup)

        func record(_ directory: URL, verified: Bool, hash: String) throws {
            let data = try JSONSerialization.data(withJSONObject: [
                "before_backup_twice_verified": verified, "before_sha256": hash,
            ])
            try data.write(to: directory.appendingPathComponent("manifest.json"))
        }
        try check(AssistantSupport.latestVerifiedBackup(in: scratch) == nil, "unverified backup offered")
        try record(valid, verified: true, hash: hash)
        try check(AssistantSupport.latestVerifiedBackup(in: scratch) == backup, "verified backup unavailable")

        let newer = scratch.appendingPathComponent("20260102-incomplete", isDirectory: true)
        try fm.createDirectory(at: newer, withIntermediateDirectories: true)
        let incomplete = newer.appendingPathComponent("before.bin")
        try image.prefix(1024).write(to: incomplete)
        try record(newer, verified: true, hash: try AssistantSupport.sha256(incomplete))
        try check(AssistantSupport.latestVerifiedBackup(in: scratch) == backup, "partial backup displaced valid backup")
        try image.write(to: incomplete)
        try record(newer, verified: false, hash: hash)
        try check(AssistantSupport.latestVerifiedBackup(in: scratch) == backup, "single-read backup offered")
        try record(newer, verified: true, hash: hash)
        image[0x5000] ^= 1
        try image.write(to: incomplete)
        try check(AssistantSupport.latestVerifiedBackup(in: scratch) == backup, "modified backup offered")
        image[0] ^= 1
        try image.write(to: incomplete)
        try record(newer, verified: true, hash: try AssistantSupport.sha256(incomplete))
        try check(AssistantSupport.latestVerifiedBackup(in: scratch) == backup, "wrong R2 backup offered")
        image[0] ^= 1
        try image.write(to: incomplete)
        try record(newer, verified: true, hash: try AssistantSupport.sha256(incomplete))
        try check(AssistantSupport.latestVerifiedBackup(in: scratch) == incomplete, "latest verified backup not selected")

        let first = AssistantSupport.progress(in: "PREBACKUP_PROGRESS bytes=8388608 total=16777216\n", manifest: nil)
        try check(first?.0 == 13.5 && first?.1.contains("50%") == true, "read progress inaccurate")
        let sector = AssistantSupport.progress(in: "PREFLIGHT_PASSED sectors=20\nRESTORE_PROGRESS sectors=10 total=20\n",
                                               manifest: ["planned_sector_count": 20, "sectors_verified": 10])
        try check(sector?.0 == 61.5, "write progress inaccurate")
        let rescue = AssistantSupport.progress(in: "RESCUE_VERIFIED; Flash writes=0\nFINISHED result=0\n", manifest: nil)
        try check(rescue?.1.contains("R2") == true, "rescue success misclassified")
        let noOp = AssistantSupport.progress(in: "APPLICATION_ALREADY_MATCHES_SELECTED_IMAGE\n", manifest: nil)
        try check(noOp?.1.contains("无需写入") == true, "no-op incorrectly reported as write")
        let firstInstall = scratch.appendingPathComponent("20260103-first-install", isDirectory: true)
        try fm.createDirectory(at: firstInstall, withIntermediateDirectories: true)
        let after = firstInstall.appendingPathComponent("after.bin")
        try image.write(to: after)
        let afterHash = try AssistantSupport.sha256(after)
        var installRecord: [String: Any] = [
            "operation": "install-rescue", "complete": false,
            "flash_install_verified": true, "full_readback_matches_expected": true,
            "after_sha256": afterHash,
        ]
        func saveInstallRecord() throws {
            try JSONSerialization.data(withJSONObject: installRecord).write(
                to: firstInstall.appendingPathComponent("manifest.json")
            )
        }
        try saveInstallRecord()
        try check(AssistantSupport.latestVerifiedBackup(in: scratch) == incomplete, "incomplete installation offered")
        installRecord["complete"] = true
        installRecord["full_readback_matches_expected"] = false
        try saveInstallRecord()
        try check(AssistantSupport.latestVerifiedBackup(in: scratch) == incomplete, "unchecked installation offered")
        installRecord["full_readback_matches_expected"] = true
        installRecord["after_sha256"] = String(repeating: "0", count: 64)
        try saveInstallRecord()
        try check(AssistantSupport.latestVerifiedBackup(in: scratch) == incomplete, "corrupted installation image offered")
        installRecord["after_sha256"] = afterHash
        try saveInstallRecord()
        try check(AssistantSupport.latestVerifiedBackup(in: scratch) == after, "verified original app after first install missing")
        let bootProgress = AssistantSupport.progress(
            in: "BOOT_PREFLIGHT_PASSED sectors=2\nBOOT_INSTALL_PROGRESS sectors=1 total=2\n",
            manifest: ["operation": "install-rescue", "sectors_verified": 1, "planned_sector_count": 2]
        )
        try check(bootProgress?.0 == 61.5 && bootProgress?.1.contains("救援启动区") == true,
                  "boot install mislabeled as application write")
        let installedProgress = AssistantSupport.progress(in: "R2_ALREADY_INSTALLED\n", manifest: nil)
        try check(installedProgress?.1.contains("跳过") == true, "installed R2 mislabeled as new write")

        let interrupted = scratch.appendingPathComponent("interrupted", isDirectory: true)
        try fm.createDirectory(at: interrupted, withIntermediateDirectories: true)
        func simulate(_ fields: [String: Any], in filename: String = "manifest.json") throws {
            try JSONSerialization.data(withJSONObject: fields).write(to: interrupted.appendingPathComponent(filename))
        }
        func outcome() -> AssistantSupport.OperationResult { AssistantSupport.operationResult(in: interrupted) }
        try check(outcome().title == "操作状态未知", "missing records claimed safe")
        try simulate(["authorization_cancelled": true], in: "status.json")
        try check(outcome().title == "已取消授权", "cancelled authorization mislabeled")
        try simulate(["authorization_cancelled": false, "launcher_exit_code": 1], in: "status.json")
        try check(outcome().title == "操作状态未知", "failure falsely labelled as authorization cancellation")
        let legacyLog = interrupted.appendingPathComponent("live.log")
        try "UNIT_KEY_REGION_MISMATCH_NO_BOOT_WRITE\n".write(to: legacyLog, atomically: true, encoding: .utf8)
        try simulate(["operation": "install-rescue", "phase": "waiting-for-rom", "exit_code": 19,
                      "erase_commands_attempted": 0, "flash_program_commands_attempted": 0])
        try check(outcome().title.contains("旧版") && outcome().guidance.contains("4 KiB"),
                  "legacy tail mismatch not explained")
        try simulate(["operation": "install-rescue", "phase": "waiting-for-rom", "exit_code": 19,
                      "erase_commands_attempted": 1, "flash_program_commands_attempted": 0])
        try check(outcome().guidance.contains("保持供电"), "legacy marker masked actual write attempt")
        try fm.removeItem(at: legacyLog)
        try simulate(["operation": "install-rescue", "phase": "preflight-rejected", "exit_code": 19,
                      "erase_commands_attempted": 0, "flash_program_commands_attempted": 0,
                      "preflight_error": "UNKNOWN_BOOT_VERSION_NO_BOOT_WRITE"])
        try check(outcome().title.contains("启动区") && !outcome().title.contains("旧版"),
                  "incompatible boot must not prompt retry")
        try simulate(["phase": "preflight-rejected", "exit_code": 19, "verify_only": false,
                      "erase_commands_attempted": 0, "flash_program_commands_attempted": 0,
                      "preflight_error": "RESCUE_BOOT_MISMATCH_NO_WRITE"])
        try check(outcome().guidance.contains("R2"), "application update on non-R2 needs clear guidance")
        try simulate(["phase": "preflight-complete", "complete": false, "verify_only": false])
        try check(outcome().title == "未记录擦写", "preflight misreported as a confirmed write")
        try Data("{\"stage\":\"before-erase\"}\n".utf8).write(to: interrupted.appendingPathComponent("sector-journal.jsonl"))
        try check(outcome().title.contains("可能已擦写") && outcome().guidance.contains("恢复应用"), "durable journal ignored")
        try simulate(["operation": "install-rescue", "phase": "erasing-boot-sector", "erase_commands_attempted": 0])
        try check(outcome().guidance.contains("保持供电"), "interrupted first install offered an application retry")
        try simulate(["phase": "full-readback", "verify_only": false, "complete": false])
        try check(outcome().title == "整片读回尚未确认", "partial readback claimed success")
        try simulate(["phase": "restore-verified", "complete": true])
        try check(outcome().title == "读回校验通过" && outcome().guidance.contains("确认界面"), "readback claimed boot acceptance")
        try simulate(["no_flash_write_required": true, "complete": true])
        try check(outcome().title.contains("跳过写入"), "unnecessary write claimed")
        try check(AssistantSupport.recordedBackupHash(for: backup) == hash, "restore omitted original backup hash")
        try Data([0]).write(to: backup)
        let changedHash = try AssistantSupport.sha256(backup)
        try check(AssistantSupport.recordedBackupHash(for: backup) != changedHash, "restore trusted post-selection edits")

        for argument in ["普通路径 with spaces", "'\"\\ $HOME `false` $(false)\n下一行", ""] {
            let process = Process()
            let pipe = Pipe()
            process.executableURL = URL(fileURLWithPath: "/bin/zsh")
            process.arguments = ["-c", "printf '%s' " + AssistantSupport.shellQuote(argument)]
            process.standardOutput = pipe
            try process.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            try check(process.terminationStatus == 0 && String(data: data, encoding: .utf8) == argument,
                      "shell quoting changed or evaluated an argument")
        }

        try check(AssistantSupport.operationCommandName == "operation.command", "operation command name changed")
        let supportRoot = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()
        let dispatcher = supportRoot.appendingPathComponent("E05-operate")
        try check(fm.isExecutableFile(atPath: dispatcher.path), "operation dispatcher is not executable")
        try check(AssistantSupport.commandLaunchExecutable(root: root) == URL(fileURLWithPath: "/usr/bin/open"),
                  "Terminal command launch executable missing")

        let launchID = UUID().uuidString
        let operation = scratch.appendingPathComponent("operation with '\\\" spaces", isDirectory: true)
        let operationResources = operation.appendingPathComponent("resources with '\\\" spaces", isDirectory: true)
        try fm.createDirectory(at: operationResources, withIntermediateDirectories: true)
        let shell = AssistantSupport.operationShellScript(
            operationDirectory: operation,
            resourceDirectory: operationResources,
            registryID: 4301199292,
            arguments: ["--enter-rom-once"],
            launchID: launchID
        )
        let shellFile = operation.appendingPathComponent(AssistantSupport.operationCommandName)
        try shell.write(to: shellFile, atomically: true, encoding: .utf8)
        let syntax = Process()
        syntax.executableURL = URL(fileURLWithPath: "/bin/zsh")
        syntax.arguments = ["-n", shellFile.path]
        try syntax.run()
        syntax.waitUntilExit()
        try check(syntax.terminationStatus == 0, "operation shell syntax invalid")
        try check(shell.contains("E05_OPERATION_STARTED"), "operation start marker missing")
        try check(shell.contains("terminal_launch"), "Terminal completion provenance missing")
        try check(shell.contains(AssistantSupport.shellQuote(launchID)), "launch ID not safely embedded")
        try check(shell.contains(AssistantSupport.shellQuote(operationResources.appendingPathComponent("E05-operate").path)),
                  "dispatcher path not safely embedded")
        try check(!shell.contains("--install-r2-once"), "test operation contains an unintended installer argument")
        try check(shell.contains("/usr/bin/sudo -k"), "interactive sudo credential reset missing")
        try check(!shell.contains("</dev/null"), "operation command discards its interactive TTY")
        try check(shell.contains("Sorry, try again.") && shell.contains("authorization_cancelled"), "sudo cancellation provenance missing")
        try check(!shell.contains("CANCELLED=true\n          fi\n          /usr/bin/printf"), "all helper failures classified as cancellation")
        print("SUPPORT_TESTS_PASSED checks=\(checks); backup_integrity, progress, shell_quoting, terminal_command, launch_id; no USB access")
    }
}
