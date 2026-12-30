<p align="center">
  <img src="docs/assets/e05-rescue-assistant.png" width="96" height="96" alt="E05 Rescue Assistant icon">
</p>

<h1 align="center">E05 Rescue Assistant</h1>

<p align="center">
  <strong>English</strong> · <a href="README.zh-CN.md" lang="zh-Hans">简体中文</a>
</p>

<p align="center">
  E05 Smart Badge · macOS flashing utility and firmware development kit
</p>

<p align="center">
  <strong><a href="../../releases/download/v1.2.5/E05-Rescue-Assistant-1.2.5-arm64.dmg">Download version 1.2.5 for Mac (DMG)</a></strong>
  &nbsp; · &nbsp; <a href="../../releases/download/v1.2.5/E05-Rescue-Assistant-1.2.5-arm64.zip">App ZIP</a>
  &nbsp; · &nbsp; <a href="../../releases/download/v1.2.5/SHA256SUMS">SHA-256 checksums</a>
  &nbsp; · &nbsp; <a href="../../releases/tag/v1.2.5">Release notes</a>
  &nbsp; · &nbsp; <a href="#license">License</a>
</p>

Connect an E05 badge to your Mac over USB to install R2 manual recovery, update the application firmware, or restore a local backup. R2 checks the buttons before the main application starts. If the application freezes at startup or keeps restarting, you can still try to enter ROM recovery mode as long as the boot region is intact and power is stable.

| Task | Start here |
| --- | --- |
| Set up a badge running factory firmware | [Install the Mac app](#install-the-mac-app), then [install R2](#install-r2-for-the-first-time) |
| Update or restore a badge that already has R2 | [Manual recovery and application updates](#manual-recovery-and-application-updates) |
| Diagnose a charging icon, a black screen, or a dropped USB connection | [Troubleshooting](#troubleshooting) |
| Develop a badge application or build the Mac app | [Development and testing](#development-and-testing) |

## Install the Mac app

You need an **Apple silicon Mac running macOS 13 or later**. The assistant targets E05 badges with a BR35 / AC707N chip and 16 MiB of flash storage. Compatibility with other hardware revisions remains unverified.

1. Download the DMG or the app ZIP using the links at the top of this page. Both contain the same version of the app.
2. Verify the checksum, open the DMG or extract the ZIP, then drag **E05 救援刷机助手** into Applications. The app uses an ad hoc signature and has not been notarized by Apple.
3. Open the app. Connect one badge directly to your Mac with a USB data cable. While the factory screen is on, repeatedly tap the lower physical button to keep the screen awake and prevent a disconnect.

The DMG has no password. When Terminal prompts you during a device operation, enter **your Mac administrator password**. Routine flashing requires no manual key import. The steps below include the Chinese labels shown in the app.

<details>
<summary>Verify your download</summary>

In Terminal, run the line that matches your download. Compare the full result with the entry for that file in the [SHA-256 checksums](../../releases/download/v1.2.5/SHA256SUMS). If the values differ, stop and download the file again.

```sh
shasum -a 256 "$HOME/Downloads/E05-Rescue-Assistant-1.2.5-arm64.dmg"
shasum -a 256 "$HOME/Downloads/E05-Rescue-Assistant-1.2.5-arm64.zip"
```

</details>

## Install R2 for the first time

> [!WARNING]
> The first installation rewrites the first 8 KiB of flash. Losing power or disconnecting the cable during a write can leave the badge unable to boot. Recovery may require a hardware programmer. Check the battery level and power supply before you start.

The assistant includes the R2 boot files and keeps the original application in place. You do not need a separate firmware image. If the app already shows **USB · ROM 已连接** (ROM connected), leave both buttons released and go directly to **救援工具** (Recovery Tools) → **安装 R2…** (Install R2).

If the badge starts in normal factory mode, follow these steps.

1. **Keep tapping the lower button.** When you see **E05 已连接** (E05 connected), choose **救援工具** → **安装 R2…** → **备份并安装 R2** (Back up and install R2). Release the button after each tap. Keep tapping through the first Terminal password prompt as long as the display is on.
2. **Stop pressing as soon as the screen goes black.** Keep USB connected and wait for **USB · ROM 已连接** or **ROM 身份已确认** (ROM identity confirmed). If Terminal prompts you again, enter your password without touching the badge.
3. **Wait for backup and verification.** The assistant reads the entire flash twice. It writes only if both reads match and the boot version is supported. It skips the write if the same R2 is already installed. Keep the Mac awake, the cable connected, and both buttons released until the full readback check finishes.
4. **Test recovery.** Confirm that the badge boots and responds normally. Follow the next section to enter ROM mode, then choose **救援工具** → **检查 R2** (Check R2).

## Manual recovery and application updates

With R2 installed, connect the badge directly over USB. While the assistant is idle, **hold the lower button for about 12 seconds, then release it**. Wait for **USB · ROM 已连接** before proceeding. A black screen alone does not confirm ROM mode.

| Task | In the app | What to check |
| --- | --- | --- |
| Check R2 | **救援工具** → **检查 R2** | This read-only check requests a normal restart when it finishes. Enter ROM mode again before flashing. |
| Update the application | **固件更新** (Firmware Update) → select an image → **开始更新** (Start Update) | Use a verified **16 MiB full R2 image**. Confirm the filename and SHA-256 before writing. |
| Restore the application | **救援工具** → **恢复原应用** (Restore Original App) or **恢复最近备份** (Restore Latest Backup) | Prefer a version known to boot on this badge. The latest backup may contain the application that caused the boot loop. |

Updates and restores write only changed application sectors. They preserve R2, device settings, and all data outside the application region. After the full readback matches, check that the badge stays on, responds to button presses, and can enter manual recovery again.

## Troubleshooting

| Symptom | What to do |
| --- | --- |
| Only a charging icon appears, or USB disconnects after a few seconds | Check the data cable and direct USB connection. Keep the factory screen awake. The USB ID in normal mode is `3654:4b55`. |
| The screen is black and the USB mode is unclear | Check for ROM ID `4c4a:2942` in the assistant. If the badge is undetected and the battery level is unknown, stop flashing and check power first. |
| ROM switch unconfirmed, error 21 | Review the operation in **备份记录** (Backup History). Retry the [first installation](#install-r2-for-the-first-time) only after the switch has ended, the log confirms no erase or write, and the device is still in normal mode. |
| A write may have started, or the readback is incomplete | Keep power and USB connected. Save the backup and logs, then check whether ROM mode is still available. Avoid repeated writes and do not rerun scripts from earlier operations. |

## Development and testing

The [DevKit example](firmware/src/) includes a Chinese watch face, diagnostics, button handling, time synchronization, and Bluetooth Low Energy (BLE) communication. It has passed cross-compilation and offline image checks. **Hardware validation is still pending. The release includes no application image to flash.** Charging current, temperature rise, boot stability, and BLE connectivity still need physical testing. See the [offline verification report](docs/development.md#本次离线验证记录) for SDK build warnings.

**Preserve the first 8 KiB for R2.** A full image must retain the original bytes in `[0x0000, 0x2000)`. Never zero or erase that region during an application update. The application header starts at `0x2000` and the payload at `0x2100`. Preserve the last 192 bytes of the final application sector as well. See the [flash layout](docs/development.md#保护范围).

Install Xcode Command Line Tools and Python 3.10 or later on an Apple silicon Mac. Run these commands from the repository root. Neither command requires a connected badge.

```sh
# Test R2, button handling, the protocol, charging configuration, and image boundaries
./firmware/test.sh

# Build and verify the Mac app in outputs/E05-Mac-Flasher-1.2.5/
python3 -E work/e05/mac-assistant/build_app.py
```

The detailed guides are in Chinese. The source links below open the corresponding implementation.

| Task | Guides and source code |
| --- | --- |
| Change the watch face, buttons, or protocol | [Firmware guide](docs/development.md) · [Display](firmware/src/e05_ui.c) · [Buttons and timekeeping](firmware/src/e05_runtime.c) · [Protocol](firmware/src/e05_protocol.c) |
| Cross-compile and package firmware offline | [SDK and pi32v2 setup](docs/development.md#交叉编译) · [Board patch](firmware/board/e05.patch) · [Packaging](docs/development.md#离线封装) |
| Maintain the Mac app and recovery code | [Build and test guide](docs/assistant.md#从源码构建) · [Mac app](work/e05/mac-assistant/) · [R2 boot code](outputs/E05-manual-recovery-R2/) |

## Local backups and logs

The assistant stores backups and operation logs on the current Mac. Choose **备份记录** (Backup History) → **打开文件夹** (Open Folder) to view them in Finder.

```text
~/Library/Application Support/E05 Rescue Assistant/operations/
```

When reporting an issue, include the assistant version, USB mode, error code, and relevant log excerpts. Remove device identifiers and personal paths before sharing. Keep full logs and device images on your Mac.

## License

Unless separately licensed, the original code in this repository is licensed under the [PolyForm Noncommercial License 1.0.0](LICENSE). You may use, modify, and distribute this code for noncommercial purposes. Commercial uses outside the scope of the license require separate permission.

When distributing the covered software or a modified version, give recipients the full license or its [official URL](https://polyformproject.org/licenses/noncommercial/1.0.0). Include all lines beginning with `Required Notice:` that the licensor supplied with the software.

This license does not cover the vendor loader, boot images, factory LCD data, font glyphs, device-specific configuration, or third-party SDK material. Use and distribution of those materials are subject to their respective terms.
