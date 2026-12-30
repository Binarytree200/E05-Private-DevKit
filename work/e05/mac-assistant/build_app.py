#!/usr/bin/env python3
"""Build, validate, sign, and package the native E05 macOS rescue assistant."""

from __future__ import annotations

import hashlib
import json
import os
import plistlib
import shutil
import subprocess
import zipfile
from pathlib import Path


WORK = Path(__file__).resolve().parent
ROOT = WORK.parents[2]
VERSION = "1.2.5"
BUILD = "9"
MAC_TARGET = "arm64-apple-macos13.0"
OUTPUT = ROOT / f"outputs/E05-Mac-Flasher-{VERSION}"
APP = OUTPUT / "E05 救援刷机助手.app"
DMG = OUTPUT / f"E05-Rescue-Assistant-{VERSION}-arm64.dmg"
ZIP = OUTPUT / f"E05-Rescue-Assistant-{VERSION}-arm64.zip"
SOURCE_ZIP = OUTPUT / f"E05-Rescue-Assistant-{VERSION}-source.zip"
RESOURCES = WORK / "resources"
TOOLS = ("e05-safe-flash", "e05-install-rescue", "e05-enter-rom", "E05-operate")
BOOT_FILES = ("r2-boot-8k.bin", "factory-boot-8k.bin")


def run(*args: str | Path, env: dict[str, str] | None = None) -> None:
    printable = " ".join(str(arg) for arg in args)
    print(f"+ {printable}")
    subprocess.run([str(arg) for arg in args], cwd=ROOT, env=env, check=True)


def digest(path: Path) -> str:
    value = hashlib.sha256()
    with path.open("rb") as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b""):
            value.update(chunk)
    return value.hexdigest()


def main() -> None:
    required = [
        WORK / "prepare_flash_helper.py",
        WORK / "prepare_boot_helper.py",
        WORK / "prepare_rom_helper.py",
        WORK / "br35_payload.h",
        WORK / "main.swift",
        WORK / "AssistantSupport.swift",
        WORK / "make_icon.swift",
        WORK / "E05-operate",
        WORK / "test_release.py",
        *(RESOURCES / name for name in BOOT_FILES),
        ROOT / "outputs/E05-R2-crash-test/e05_restore.m",
        ROOT / "outputs/E05-USB-readonly-check/e05_rom_mode_probe.m",
    ]
    missing = [str(path) for path in required if not path.exists()]
    if missing:
        raise SystemExit("missing build inputs:\n" + "\n".join(missing))

    OUTPUT.mkdir(parents=True, exist_ok=True)
    if APP.exists():
        shutil.rmtree(APP)

    self_check_env = os.environ.copy()
    self_check_env["E05_RESOURCE_DIR"] = str(RESOURCES)
    for generator, source_file, executable in [
        ("prepare_flash_helper.py", "e05_safe_flash.m", "e05-safe-flash"),
        ("prepare_boot_helper.py", "e05_install_rescue.m", "e05-install-rescue"),
        ("prepare_rom_helper.py", "e05_enter_rom.m", "e05-enter-rom"),
    ]:
        run("python3", WORK / generator)
        run(
            "clang", "-target", MAC_TARGET, "-Wall", "-Wextra", "-fobjc-arc", "-O2", "-framework", "Foundation",
            "-framework", "IOKit", "-framework", "IOUSBHost",
            WORK / source_file, "-o", WORK / executable,
        )
        run(WORK / executable, "--self-check", env=self_check_env)
    generated_rom = (WORK / "e05_enter_rom.m").read_text()
    if "NORMAL_TARGET_MATCHED" not in generated_rom or "E05_TEMPLATE_SERIAL" in generated_rom:
        raise SystemExit("ROM helper regeneration failed: normal-device match is stale")
    run(
        "swiftc", "-swift-version", "5", "-O",
        WORK / "AssistantSupport.swift", WORK / "test_support.swift",
        "-o", WORK / "test-support",
    )
    run(WORK / "test-support", ROOT)
    if os.environ.get("E05_LAB_ROOT"):
        run("python3", WORK / "test_first_install.py")
        run("python3", WORK / "test_helper.py")

    run(
        "swiftc",
        "-target", MAC_TARGET,
        "-swift-version",
        "5",
        "-O",
        "-framework",
        "Cocoa",
        "-framework",
        "IOKit",
        WORK / "main.swift",
        WORK / "AssistantSupport.swift",
        "-o",
        WORK / "E05RescueAssistant",
    )

    icon_compiler = WORK / "make-icon"
    icon_png = WORK / "AppIcon-1024.png"
    run("swiftc", "-O", WORK / "make_icon.swift", "-o", icon_compiler)
    run(icon_compiler, icon_png)

    iconset = WORK / "AppIcon.iconset"
    if iconset.exists():
        shutil.rmtree(iconset)
    iconset.mkdir()
    for logical in (16, 32, 128, 256, 512):
        run("sips", "-z", str(logical), str(logical), icon_png, "--out", iconset / f"icon_{logical}x{logical}.png")
        retina = logical * 2
        run(
            "sips",
            "-z",
            str(retina),
            str(retina),
            icon_png,
            "--out",
            iconset / f"icon_{logical}x{logical}@2x.png",
        )
    icon_icns = WORK / "AppIcon.icns"
    fallback_icons = (RESOURCES / "AppIcon.icns",)
    fallback_bytes = next(
        (path.read_bytes() for path in fallback_icons if path.is_file() and path.stat().st_size > 100_000),
        None,
    )
    icon_result = subprocess.run(
        ["iconutil", "-c", "icns", str(iconset), "-o", str(icon_icns)],
        cwd=ROOT,
    )
    icon_is_valid = (
        icon_icns.is_file()
        and icon_icns.stat().st_size > 100_000
        and icon_icns.read_bytes()[:4] == b"icns"
    )
    if icon_result.returncode != 0 or not icon_is_valid:
        if fallback_bytes is None:
            raise SystemExit("iconutil failed and no verified AppIcon.icns fallback is available")
        icon_icns.write_bytes(fallback_bytes)
        icon_is_valid = icon_icns.read_bytes()[:4] == b"icns"
        print("+ iconutil failed; restored verified AppIcon.icns fallback")
    if not icon_is_valid:
        raise SystemExit("no valid AppIcon.icns remains after icon packaging")

    contents = APP / "Contents"
    macos = contents / "MacOS"
    app_resources = contents / "Resources"
    macos.mkdir(parents=True)
    app_resources.mkdir()

    shutil.copy2(WORK / "E05RescueAssistant", macos / "E05RescueAssistant")
    shutil.copy2(icon_icns, app_resources / "AppIcon.icns")
    for name in TOOLS:
        shutil.copy2(WORK / name, app_resources / name)
    for name in BOOT_FILES:
        shutil.copy2(RESOURCES / name, app_resources / name)

    for executable in (macos / "E05RescueAssistant", app_resources / "e05-safe-flash",
                       app_resources / "e05-install-rescue", app_resources / "e05-enter-rom",
                       app_resources / "E05-operate"):
        executable.chmod(0o755)

    manifest = {name: digest(app_resources / name) for name in TOOLS + BOOT_FILES}
    (app_resources / "resource-manifest.json").write_text(
        json.dumps(manifest, indent=2, sort_keys=True) + "\n"
    )

    info = {
        "CFBundleDevelopmentRegion": "zh_CN",
        "CFBundleDisplayName": "E05 救援刷机助手",
        "CFBundleExecutable": "E05RescueAssistant",
        "CFBundleIconFile": "AppIcon",
        "CFBundleIdentifier": "com.e05.rescue-assistant",
        "CFBundleInfoDictionaryVersion": "6.0",
        "CFBundleName": "E05 救援刷机助手",
        "CFBundlePackageType": "APPL",
        "CFBundleShortVersionString": VERSION,
        "CFBundleVersion": BUILD,
        "LSApplicationCategoryType": "public.app-category.utilities",
        "LSMinimumSystemVersion": "13.0",
        "NSHighResolutionCapable": True,
        "NSPrincipalClass": "NSApplication",
        "NSHumanReadableCopyright": "E05 R2 application-only flashing utility",
    }
    with (contents / "Info.plist").open("wb") as stream:
        plistlib.dump(info, stream, sort_keys=True)

    run("codesign", "--deep", "--force", "--sign", "-", APP)
    run("codesign", "--verify", "--deep", "--strict", "--verbose=2", APP)

    readme = OUTPUT / "说明.txt"
    readme.write_text(
        f"""E05 救援刷机助手 {VERSION}（构建 {BUILD}，Apple Silicon，macOS 13 及以上）

安装与授权
将 App 拖进“应用程序”，退出旧版后打开新版。安装映像没有密码。App 使用本机临时签名，尚未通过 Apple 公证。
无需导入密钥文件。每次设备操作会打开 Terminal，请按提示输入这台 Mac 的管理员密码。正常模式切换至 ROM 和首刷安装分两步授权。

本次修复
旧版曾把设备末尾 4 KiB 与历史样本逐字节比较。即便启动区和设备响应匹配，该区域的差异也可能引发错误 19。
新版直接保留徽章本次读取的数据。仍核对设备响应、Flash 型号、启动区和配置。遇到未知启动版本时会在擦写前停止。
“备份记录”可查看旧版拦截原因、擦写阶段和日志。不要重跑旧记录内的脚本。

首次安装 R2
1. 开机后用 USB 数据线直连 Mac。原厂界面亮着时，反复短按机身下方按钮保持亮屏，每次按一下就松开，不要长按。自动息屏可能导致 USB 断开。
2. 进入“救援工具”→“安装 R2…”→“备份并安装 R2”。第一次输入管理员密码时继续短按。切换时一黑屏就停手，保持 USB 连接，不再按键。等待助手确认 ROM，再按终端提示完成第二次授权。若已在 ROM，全程无需按键。
3. 仅接受已核验的原厂启动区或相同的 R2。完整读取 16 MiB，保存备份，再读整片逐字节核对。已有相同 R2 时跳过写入。
4. 首次安装会依次写入 0x1000 和 0x0000 两个启动扇区，保留原配置内容和前 8 KiB 之外的数据。保持供电，不拔线、不按键。
5. 整片读回校验通过后，助手请求正常重启。请确认原界面、滑动和按键正常。
6. 验证手动救援时，保持 USB 插着，长按下方按钮约 12 秒再松开，等助手显示 ROM。点击“检查 R2”核对后请求正常重启。

风险与兼容性
首次安装会改动前 8 KiB。若在擦写时断电或中断，可能需要硬件下载器。日志若提示可能已擦写，请保持供电和连接，保留备份及日志。
该版本完成离线验证，仍需用户实机验证。其他批次的 E05 适配情况未知。未安装 R2、主程序已损坏且无法枚举 ROM 时，助手无法建立首刷入口。

更新应用与恢复
已安装 R2 的设备进入 ROM 后，可在“固件更新”选择完整的 16 MiB R2 镜像，或在“救援工具”恢复备份。
候选镜像须通过启动区比对、结构和两级 CRC 检查。仅合并应用内容 0x2000 至 0x111F3F，实际只擦写有变化的 4 KiB 扇区，元数据扇区最后写入。
保留当前 R2、应用末扇区尾部 192 字节及其后的所有数据。写前整片读取两次，写后完整读回核对。
备份和日志在 ~/Library/Application Support/E05 Rescue Assistant/operations/，涉及设备和用户数据，请妥善保管。
""",
        encoding="utf-8",
    )

    # The signed app is made entirely of regular files. Preserve POSIX modes
    # and UTF-8 names without AppleDouble files for local extended attributes.
    with zipfile.ZipFile(ZIP, "w", compression=zipfile.ZIP_DEFLATED) as archive:
        for item in sorted(APP.rglob("*")):
            if item.is_symlink():
                raise SystemExit(f"unexpected link in app: {item}")
            archive.write(item, item.relative_to(OUTPUT))

    stage = OUTPUT / ".dmg-stage"
    if stage.exists():
        shutil.rmtree(stage)
    stage.mkdir()
    shutil.copytree(APP, stage / APP.name, symlinks=True)
    shutil.copy2(readme, stage / readme.name)
    (stage / "Applications").symlink_to("/Applications")
    if DMG.exists():
        DMG.unlink()
    run(
        "hdiutil",
        "create",
        "-volname",
        "E05 救援刷机助手",
        "-srcfolder",
        stage,
        "-ov",
        "-format",
        "UDZO",
        DMG,
    )
    shutil.rmtree(stage)

    package_sources(icon_icns)
    write_release(manifest)
    run("python3", WORK / "test_release.py", OUTPUT)
    print(f"BUILT {APP}")
    print(f"BUILT {ZIP}")
    print(f"BUILT {DMG}")


def package_sources(icon_icns: Path) -> None:
    source_root = "E05-rescue-assistant-source"
    source_files = [
        WORK / "build_app.py",
        WORK / "prepare_flash_helper.py",
        WORK / "prepare_boot_helper.py",
        WORK / "prepare_rom_helper.py",
        WORK / "e05_safe_flash.m",
        WORK / "e05_install_rescue.m",
        WORK / "e05_enter_rom.m",
        WORK / "main.swift",
        WORK / "AssistantSupport.swift",
        WORK / "test_support.swift",
        WORK / "test_helper.py",
        WORK / "test_first_install.py",
        WORK / "test_release.py",
        WORK.parent / "validation/test_storage_replay.py",
        WORK.parent / "validation/test_image_roundtrips.py",
        WORK / "make_icon.swift",
        WORK / "E05-operate",
        WORK / "br35_payload.h",
        *(RESOURCES / name for name in BOOT_FILES),
        icon_icns,
        ROOT / "outputs/E05-R2-crash-test/e05_restore.m",
        ROOT / "outputs/E05-USB-readonly-check/e05_rom_mode_probe.m",
    ]
    source_readme = f"""E05 救援刷机助手 {VERSION} 源码

在 Apple Silicon Mac 上安装 Xcode Command Line Tools 和 Python 3.10 或更高版本。
保持脚本可执行权限。解压后在源码顶层目录运行以下命令。

    python3 work/e05/mac-assistant/build_app.py

源码包内含固定原厂和 R2 启动区、图标与 SDK RAM 程序，不含私人响应文件、末扇区样本或整片备份。
构建默认执行离线安全检查、Swift 测试和发布包验证。无需 USB 和管理员授权。
如持有外部样本，可通过 E05_LAB_ROOT 指定含 outputs 目录的测试工作区，另用 E05_TEST_CAPTURE 指定出现错误 19 的完整原厂镜像。

以下两项附加测试需要该次实验资料。请只在本地运行，勿将备份或设备响应文件打入发布包。

    python3 work/e05/validation/test_image_roundtrips.py outputs/E05-Mac-Flasher-{VERSION}
    python3 work/e05/validation/test_storage_replay.py

第一项还需测试工作区的原应用及多份开发测试镜像。第二项还需设置 E05_TEST_RESPONSE 指向与备份对应的历史响应文件。
第二项用内存模拟存储设备，测试程序不链接 USB 框架。可额外设置 E05_TEST_FULL_APP 指向 经过授权的应用测试镜像，覆盖全部 272 个应用扇区。
"""
    with zipfile.ZipFile(SOURCE_ZIP, "w", compression=zipfile.ZIP_DEFLATED) as archive:
        for item in source_files:
            destination = RESOURCES / item.name if item == icon_icns else item
            archive.write(item, f"{source_root}/{destination.relative_to(ROOT)}")
        archive.writestr(f"{source_root}/源码说明.txt", source_readme)


def write_release(manifest: dict[str, str]) -> None:
    app_resources = APP / "Contents/Resources"
    release = {
        "version": VERSION,
        "build": BUILD,
        "architecture": "arm64",
        "app": str(APP.relative_to(ROOT)),
        "zip": {"path": str(ZIP.relative_to(ROOT)), "sha256": digest(ZIP)},
        "dmg": {"path": str(DMG.relative_to(ROOT)), "sha256": digest(DMG)},
        "source_zip": {
            "path": str(SOURCE_ZIP.relative_to(ROOT)),
            "sha256": digest(SOURCE_ZIP),
        },
        "app_executable_sha256": digest(APP / "Contents/MacOS/E05RescueAssistant"),
        "helper_sha256": manifest["e05-safe-flash"],
        "first_install_helper_sha256": manifest["e05-install-rescue"],
        "rom_switch_helper_sha256": manifest["e05-enter-rom"],
        "operation_dispatch_sha256": manifest["E05-operate"],
        "r2_boot_sha256": digest(app_resources / "r2-boot-8k.bin"),
    }
    (OUTPUT / "release-sha256.json").write_text(
        json.dumps(release, indent=2, sort_keys=True) + "\n"
    )


if __name__ == "__main__":
    main()
