#!/usr/bin/env python3
"""Test first-install plans against saved hardware images, never USB."""
from __future__ import annotations

import hashlib
import json
import os
import shutil
import subprocess
import tempfile
from pathlib import Path

WORK = Path(__file__).resolve().parent
ROOT = Path(os.environ.get("E05_LAB_ROOT", WORK.parents[2]))
HELPER = Path(os.environ.get("E05_TEST_INSTALLER", str(WORK / "e05-install-rescue")))
CASES: list[dict] = []


def main() -> None:
    factory_path = Path(os.environ.get("E05_TEST_FACTORY", str(ROOT / "outputs/E05-firmware-backup/factory-sample/flash.bin")))
    factory = factory_path.read_bytes()
    r2 = (WORK / "resources/r2-boot-8k.bin").read_bytes()
    assert len(factory) == 0x1000000
    with tempfile.TemporaryDirectory(prefix="test-first-install-", dir=WORK) as directory:
        scratch = Path(directory)
        resources = scratch / "resources"
        resources.mkdir()
        for name in ("factory-boot-8k.bin", "r2-boot-8k.bin"):
            shutil.copyfile(WORK / "resources" / name, resources / name)
        environment = os.environ.copy()
        environment["E05_RESOURCE_DIR"] = str(resources)

        def plan(name: str, image: bytes, allowed: bool, token: str) -> bytes | None:
            path = scratch / f"{name}.bin"
            output = scratch / f"{name}.expected.bin"
            path.write_bytes(image)
            p = subprocess.run([
                str(HELPER), "--plan-install", str(path), hashlib.sha256(image).hexdigest(),
                str(output), "E05-PLAN-NO-USB",
            ], capture_output=True, text=True, env=environment)
            text = p.stdout + p.stderr
            assert (p.returncode == 0) == allowed, (name, p.returncode, text)
            assert token in text, (name, token, text)
            assert "RAM_UPLOAD" not in text and "BOOT_SECTOR_COMMIT" not in text, text
            if allowed:
                assert "usb_commands=0 erase_attempted=0 program_attempted=0" in text, text
                data = output.read_bytes()
                assert data[:8192] == r2
                assert data[8192:] == image[8192:], name
                assert data[0x1013:0x1200] == image[0x1013:0x1200], name
                assert data[0x1300:8192] == image[0x1300:8192], name
            else:
                assert not output.exists(), name
                data = None
            CASES.append({"case": name, "passed": True})
            return data

        if snapshot := os.environ.get("E05_TEST_CAPTURE"):
            captured = Path(snapshot).read_bytes()
            assert captured[:8192] == factory[:8192] and captured[-4096:] != factory[-4096:]
            replay = plan("code-19-factory-capture", captured, True, "already_installed=no")
            assert replay is not None and replay[8192:] == captured[8192:]
            assert plan("code-19-idempotent", replay, True, "already_installed=yes") == replay
        first = plan("verified-factory", factory, True, "already_installed=no")
        assert first is not None
        assert first[0x1200:0x1287] == factory[0xF8C:0x1013]
        assert [offset for offset in range(0, len(factory), 4096)
                if factory[offset:offset + 4096] != first[offset:offset + 4096]] == [0, 4096]
        repeated = plan("already-installed", first, True, "already_installed=yes")
        assert repeated == first
        for offset in [0x2000, 0x111F80, 0x200000, 0x900000, 0xFFEFFF, 0x800000]:
            sample = bytearray(factory)
            sample[offset] ^= 0xA5
            plan(f"preserve-live-data-{offset:x}", bytes(sample), True, "already_installed=no")
        dynamic_key_region = bytearray(factory)
        for offset in (0xFFFF40, 0xFFFF41, 0xFFFF46, 0xFFFF47):
            dynamic_key_region[offset] ^= 0xA5
        dynamic = plan(
            "different-runtime-key-region", bytes(dynamic_key_region), True, "already_installed=no"
        )
        assert dynamic is not None
        assert dynamic[0xFFF000:0xFFF000 + 4096] == dynamic_key_region[0xFFF000:0xFFF000 + 4096]
        for name, offset, token in [
            ("unknown-factory-boot", 0, "UNKNOWN_BOOT_VERSION_NO_BOOT_WRITE"),
            ("changed-factory-config", 0xF8C, "UNKNOWN_BOOT_VERSION_NO_BOOT_WRITE"),
            ("changed-otp-blob", 0x1013, "UNKNOWN_BOOT_VERSION_NO_BOOT_WRITE"),
            ("nonempty-config-page", 0x1200, "UNKNOWN_BOOT_VERSION_NO_BOOT_WRITE"),
            ("damaged-factory-descriptor", 0xF8C + 33, "UNKNOWN_BOOT_VERSION_NO_BOOT_WRITE"),
        ]:
            sample = bytearray(factory)
            sample[offset] ^= 1
            plan(name, bytes(sample), False, token)
        plan("short-backup", factory[:8192], False, "BACKUP_HASH_OR_SIZE_INVALID")
        plan("long-backup", factory + b"\0", False, "BACKUP_HASH_OR_SIZE_INVALID")
        sample = bytearray(first)
        sample[32] ^= 1
        plan("damaged-R2", bytes(sample), False, "UNKNOWN_BOOT_VERSION_NO_BOOT_WRITE")
        ref = resources / "factory-boot-8k.bin"
        raw = ref.read_bytes()
        ref.write_bytes(bytes([raw[0] ^ 1]) + raw[1:])
        plan("tampered-factory-reference", factory, False, "FACTORY_BOOT_REFERENCE_INVALID")
        ref.write_bytes(raw)

        for arguments in [
            ["--flash-image", "arbitrary.bin", "0" * 64, "E05-R2-APP-ONLY"],
            ["--install-r2-once", "WRONG-ACK"],
        ]:
            p = subprocess.run([str(HELPER)] + arguments, env=environment, capture_output=True, text=True)
            assert p.returncode != 0 and "FIXED_FIRST_INSTALL_ACK_REQUIRED" in p.stdout
            CASES.append({"case": "first-install-only-cli:" + arguments[0], "passed": True})
    print(f"FIRST_INSTALL_TESTS_PASSED cases={len(CASES)}; fixed_boot; live_app_data_OTP_preserved; unknown_versions_rejected; no USB access")
    (WORK / "first-install-test-results.json").write_text(json.dumps(CASES, indent=2) + "\n")


if __name__ == "__main__":
    main()
