import Foundation
import CryptoKit

enum AssistantSupport {
    static let imageSize = 0x1000000
    static let bootSize = 8192
    static let bootSHA = "45d11c7a105e1e617e066b83326d7a6894d6f0ca9c8969864d429c1a850fb05a"

    static func sha256(_ url: URL) throws -> String {
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    static let operationCommandName = "operation.command"

    static func commandLaunchExecutable(root: URL) -> URL {
        // This helper makes the command-launch contract testable without
        // parsing source text. A .command is handed to Terminal by LaunchServices;
        // the App only verifies that `open` reported success.
        _ = root
        return URL(fileURLWithPath: "/usr/bin/open")
    }

    static func operationShellScript(
        operationDirectory: URL,
        resourceDirectory: URL,
        registryID: UInt64,
        arguments: [String],
        launchID: String
    ) -> String {
        let helper = resourceDirectory.appendingPathComponent("E05-operate").path
        let operation = operationDirectory.path
        let log = operationDirectory.appendingPathComponent("live.log").path
        let status = operationDirectory.appendingPathComponent("status.json").path
        let userID = String(getuid())
        let groupID = String(getgid())
        let command = [
            "/usr/bin/env",
            "SUDO_UID=\(userID)",
            "SUDO_GID=\(groupID)",
            "E05_RESOURCE_DIR=\(resourceDirectory.path)",
            "E05_OPERATION_DIR=\(operation)",
            "E05_USB_REGISTRY_ID=\(String(registryID))",
            helper,
        ] + arguments
        return """
        #!/bin/zsh
        set -u
        umask 077
        LAUNCH_ID=\(shellQuote(launchID))
        LOG=\(shellQuote(log))
        STATUS=\(shellQuote(status))
        write_status() {
          # A cancelled password and a helper failure can both exit 1. Keep the
          # original exit code and only report cancellation when sudo itself
          # printed its retry/cancellation marker into the durable log.
          CANCELLED=false
          if [ "$1" -ne 0 ]; then
            if grep -Fq "Sorry, try again." "$LOG" || grep -Fq "no valid sudoers sources" "$LOG"; then
              CANCELLED=true
            fi
          fi
          /usr/bin/printf '{"launcher_exit_code":%d,"terminal_launch":true,"authorization_cancelled":%s,"launch_id":"%s"}\n' "$1" "$CANCELLED" "$LAUNCH_ID" > "$STATUS"
          /bin/chmod 600 "$STATUS"
          print "E05_RESULT=$1"
          print '本次操作已结束，可以关闭此 Terminal 窗口；App 会自动读取结果。'
        }
        trap 'write_status 129; exit 129' HUP
        trap 'write_status 130; exit 130' INT
        trap 'write_status 143; exit 143' TERM
        : > "$LOG"
        /usr/bin/printf 'E05_OPERATION_STARTED launch_id=%s\\n' "$LAUNCH_ID" >> "$LOG"
        print "E05 OPERATION $LAUNCH_ID"
        /usr/bin/sudo -k
        /usr/bin/sudo \(command.map(shellQuote).joined(separator: " ")) >> "$LOG" 2>&1
        RESULT=$?
        write_status "$RESULT"
        exit "$RESULT"
        """
    }

    static func manifest(in directory: URL) -> [String: Any]? {
        record("manifest.json", in: directory)
    }

    static func record(_ filename: String, in directory: URL) -> [String: Any]? {
        guard let data = try? Data(contentsOf: directory.appendingPathComponent(filename)) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    struct OperationResult {
        let title: String
        let guidance: String
    }

    static func operationResult(in directory: URL) -> OperationResult {
        let m = manifest(in: directory) ?? [:]
        let operation = m["operation"] as? String
        if m["complete"] as? Bool == true {
            if operation == "enter-rom" {
                return OperationResult(title: "已确认 ROM", guidance: "已在该 USB 端口识别到救援模式。")
            }
            let title = m["no_flash_write_required"] as? Bool == true ? "内容一致，已跳过写入" : "读回校验通过"
            return OperationResult(title: title, guidance: "请在徽章上确认界面和操作正常。")
        }
        let phase = m["phase"] as? String ?? ""
        let journal = directory.appendingPathComponent("sector-journal.jsonl")
        let journalBytes = (try? journal.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
        let writePhase = ["erasing-sector", "programming-sector", "sector-verified",
                          "erasing-boot-sector", "programming-boot-sector", "boot-sector-verified", "full-readback"]
        if journalBytes > 0 || writePhase.contains(phase) ||
            (m["erase_commands_attempted"] as? Int ?? 0) > 0 || (m["flash_program_commands_attempted"] as? Int ?? 0) > 0 {
            let guidance: String
            if operation == "install-rescue" || phase.contains("boot") {
                guidance = "保持供电和 USB 连接。启动区可能已被修改，先确认 ROM 是否仍在线，保留本次备份和日志。"
            } else if m["verify_only"] as? Bool == false {
                guidance = "先确认助手已识别 ROM，再从救援工具选择已知能正常启动的镜像恢复应用。"
            } else {
                guidance = "保持供电和 USB 连接。写入范围待核对，请查看本次备份和扇区日志。"
            }
            let title = phase == "full-readback" ? "整片读回尚未确认" : "可能已擦写，校验未完成"
            return OperationResult(title: title, guidance: guidance)
        }
        if operation == "enter-rom" {
            return OperationResult(title: "切换 ROM 未确认", guidance: "请检查当前 USB 模式，本次切换过程不写入 Flash。")
        }
        if m["verify_only"] as? Bool == true {
            return OperationResult(title: "只读检查未完成", guidance: "查看 USB 连接状态和本次日志，再决定是否重新检查。")
        }
        // Require explicit zero counts. Never let a stale preflight message
        // override a journal, a write phase, or evidence of an attempted write.
        if m["erase_commands_attempted"] as? Int == 0, m["flash_program_commands_attempted"] as? Int == 0 {
            switch m["preflight_error"] as? String {
            case "UNKNOWN_BOOT_VERSION_NO_BOOT_WRITE":
                return OperationResult(title: "启动区版本不兼容", guidance: "前 8 KiB 与已验证的原厂版本及 R2 均不匹配。未擦写，请保留备份，勿强行安装。")
            case "RESCUE_BOOT_MISMATCH_NO_WRITE":
                return OperationResult(title: "未确认 R2 救援层", guidance: "应用更新要求已安装匹配的 R2。未擦写，请先到「救援工具」核对启动区版本。")
            case "DEVICE_CHIPKEY_MISMATCH_NO_FLASH_WRITE", "LIVE_AND_CANDIDATE_CHIPKEY_MISMATCH",
                 "EMBEDDED_CHIPKEY_CRC_INVALID_NO_BOOT_WRITE", "EMBEDDED_CHIPKEY_MISMATCH_NO_BOOT_WRITE":
                return OperationResult(title: "设备校验未通过", guidance: "设备响应或启动配置与支持的版本不一致。未擦写，请核对徽章和固件版本。")
            case .some:
                return OperationResult(title: "写入前检查未通过", guidance: "未擦写，请保留备份和日志，核对受保护区域。")
            case nil:
                if operation == "install-rescue", m["exit_code"] as? Int == 19,
                   let log = try? String(contentsOf: directory.appendingPathComponent("live.log"), encoding: .utf8),
                   log.contains("UNIT_KEY_REGION_MISMATCH_NO_BOOT_WRITE") {
                    return OperationResult(title: "旧版预检拦截，未擦写", guidance: "末尾 4 KiB 与旧版样本不同。新版会保留设备当前数据，可在「救援工具」重新检查并安装 R2。")
                }
            }
        }
        if record("status.json", in: directory)?["authorization_cancelled"] as? Bool == true && m.isEmpty {
            return OperationResult(title: "已取消授权", guidance: "本次没有启动设备操作。")
        }
        if !phase.isEmpty {
            return OperationResult(title: "未记录擦写", guidance: "保留本次记录，查看日志并核对设备状态。")
        }
        return OperationResult(title: "操作状态未知", guidance: "操作记录不完整，请先查看设备状态和本次日志。")
    }

    static func recordedBackupHash(for image: URL) -> String? {
        let directory = image.deletingLastPathComponent()
        guard let record = manifest(in: directory) else { return nil }
        switch image.lastPathComponent {
        case "before.bin":
            if directory.lastPathComponent == "known-good",
               record["application_restored_and_readback_verified"] as? Bool == true {
                return record["reference_sha256"] as? String
            }
            guard record["before_backup_twice_verified"] as? Bool == true else { return nil }
            return record["before_sha256"] as? String
        case "after.bin":
            guard record["operation"] as? String == "install-rescue",
                  record["complete"] as? Bool == true, record["flash_install_verified"] as? Bool == true,
                  record["full_readback_matches_expected"] as? Bool == true else { return nil }
            return record["after_sha256"] as? String
        default:
            return nil
        }
    }

    // Only offer a saved full image whose second live read matched it, whose
    // recorded hash still matches the file, and whose R2 prefix is intact.
    static func latestVerifiedBackup(in operations: URL) -> URL? {
        let fm = FileManager.default
        guard let directories = try? fm.contentsOfDirectory(
            at: operations, includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return nil }
        let sorted = directories.sorted {
            $0.lastPathComponent > $1.lastPathComponent
        }
        for directory in sorted {
            for name in ["before.bin", "after.bin"] {
                let image = directory.appendingPathComponent(name)
                guard let expected = recordedBackupHash(for: image),
                      let values = try? image.resourceValues(forKeys: [.fileSizeKey]),
                      values.fileSize == imageSize,
                      let handle = try? FileHandle(forReadingFrom: image) else { continue }
                let prefix = try? handle.read(upToCount: bootSize)
                try? handle.close()
                guard let prefix, prefix.count == bootSize,
                      SHA256.hash(data: prefix).map({ String(format: "%02x", $0) }).joined() == bootSHA,
                      (try? sha256(image)) == expected else { continue }
                return image
            }
        }
        return nil
    }

    static func progress(in text: String, manifest: [String: Any]?) -> (Double, String)? {
        let lines = text.split(separator: "\n").reversed()
        for raw in lines {
            let line = String(raw)
            if line.contains("MODE_SWITCH_VERIFIED") { return (100, "ROM 身份已确认") }
            if line.contains("R2_ALREADY_INSTALLED") { return (98, "相同 R2 已安装 · 跳过写入") }
            if line.contains("BOOT_INSTALL_VERIFIED") { return (98, "R2 完整读回校验通过 · 待实测救援入口") }
            if line.contains("RESCUE_VERIFIED") { return (98, "R2 救援层验证通过 · 请求重启") }
            if line.contains("APPLICATION_ALREADY_MATCHES_SELECTED_IMAGE") { return (98, "应用内容已一致 · 无需写入") }
            if line.contains("REQUEST_NORMAL_REBOOT_AFTER_VERIFIED") { return (98, "完整校验通过 · 请求重启") }
            for (token, base, width, title) in [
                ("READBACK_PROGRESS", 75.0, 23.0, "完整读回校验"),
                ("PREVERIFY_PROGRESS", 25.0, 23.0, "第二次读取并核对"),
                ("PREBACKUP_PROGRESS", 2.0, 23.0, "第一次完整备份"),
            ] {
                if line.contains(token), let range = line.range(of: "bytes=") {
                    let number = line[range.upperBound...].prefix(while: { $0.isNumber })
                    if let bytes = Double(number) {
                        let fraction = min(1, max(0, bytes / Double(imageSize)))
                        return (base + width * fraction, "\(title) · \(Int(fraction * 100))%")
                    }
                }
            }
            if line.contains("PREFLIGHT_PASSED") {
                let verified = (manifest?["sectors_verified"] as? NSNumber)?.doubleValue ?? 0
                let planned = (manifest?["planned_sector_count"] as? NSNumber)?.doubleValue ?? 0
                if planned > 0 {
                    let title = manifest?["operation"] as? String == "install-rescue" ? "安装救援启动区" : "写入应用区"
                    return (48 + 27 * min(1, verified / planned), "\(title) · \(Int(verified))/\(Int(planned)) 扇区已校验")
                }
                return (48, "准备写入应用区")
            }
            if line.contains("READY:") { return (1, "等待已选设备的 ROM 接口") }
        }
        return nil
    }
}
