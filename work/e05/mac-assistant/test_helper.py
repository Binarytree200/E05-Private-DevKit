#!/usr/bin/env python3
"""Exercise the real helper's image gate. Never opens USB or requests root."""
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
HELPER = Path(os.environ.get("E05_TEST_FLASHER", WORK / "e05-safe-flash"))
RESULTS: list[dict] = []


def invoke(resources: Path, image: Path, expected: str, success: bool,
           sha: str | None = None, acknowledgment: str = "E05-R2-APP-ONLY") -> None:
    environment = os.environ.copy()
    environment["E05_RESOURCE_DIR"] = str(resources)
    digest = sha or hashlib.sha256(image.read_bytes()).hexdigest()
    run = subprocess.run([
        str(HELPER), "--validate-image", str(image), digest, acknowledgment
    ], env=environment, capture_output=True, text=True)
    output = run.stdout + run.stderr
    assert (run.returncode == 0) == success, (image.name, run.returncode, output)
    assert expected in output, (image.name, expected, output)
    assert "OUTPUT_DIR=" not in output and "RAM_UPLOAD" not in output, output
    RESULTS.append({"case": image.name + ":" + expected, "passed": True})


def plan(resources: Path, name: str, before: bytes, image: bytes, expected_error: str | None = None,
         wrong_sha: bool = False) -> bytes | None:
    scratch = resources.parent
    live = scratch / "current.bin"
    target = scratch / "selected.bin"
    output = scratch / f"{name}.expected.bin"
    live.write_bytes(before)
    target.write_bytes(image)
    run = subprocess.run([
        str(HELPER), "--plan-application", str(live),
        "0" * 64 if wrong_sha else hashlib.sha256(before).hexdigest(),
        str(target), hashlib.sha256(image).hexdigest(), str(output), "E05-PLAN-NO-USB",
    ], env={**os.environ, "E05_RESOURCE_DIR": str(resources)}, capture_output=True, text=True)
    text = run.stdout + run.stderr
    assert "OUTPUT_DIR=" not in text and "RAM_UPLOAD" not in text, text
    if expected_error:
        assert run.returncode != 0 and expected_error in text and not output.exists(), (name, text)
        result = None
    else:
        assert run.returncode == 0 and "OFFLINE_APPLICATION_PLAN_PASSED" in text, (name, text)
        assert "usb_commands=0 erase_attempted=0 program_attempted=0" in text, text
        result = output.read_bytes()
        # Only the CRC-covered payload may change, even in its last partial sector.
        assert result[:0x2000] == before[:0x2000], name
        assert result[0x2000:0x111F40] == image[0x2000:0x111F40], name
        assert result[0x111F40:] == before[0x111F40:], name
        assert result[-4096:] == before[-4096:], name
        changed = [i for i in range(0, len(before), 4096) if before[i:i+4096] != result[i:i+4096]]
        assert f"sectors={len(changed)} " in text, text
        if 0x2000 in changed:
            assert "last=0x2000 " in text, text
    RESULTS.append({"case": name, "passed": True})
    return result


def main() -> None:
    fixture = ROOT / "outputs/E05-R2-crash-test/restore-current-app.reference.bin"
    if not fixture.exists():
        raise SystemExit("Hardware reference fixture is required; it is not distributed in the source archive.")
    with tempfile.TemporaryDirectory(prefix="test-helper-", dir=WORK) as directory:
        scratch = Path(directory)
        resources = scratch / "resources"
        resources.mkdir()
        shutil.copyfile(WORK / "resources/r2-boot-8k.bin", resources / "r2-boot-8k.bin")
        image = fixture.read_bytes()
        assert len(image) == 0x1000000
        oem = (ROOT / "outputs/E05-OEM-Voice/E05-OEM-App-R2.bin").read_bytes()
        assert len(oem) == len(image) and oem[0x2000:0x111F40] != image[0x2000:0x111F40]
        if capture := os.environ.get("E05_TEST_CAPTURE"):
            # Reproduce the exact factory -> R2 -> application update sequence.
            installer = Path(os.environ.get("E05_TEST_INSTALLER", WORK / "e05-install-rescue"))
            captured = Path(capture).read_bytes()
            first = scratch / "installed.bin"
            subprocess.run([str(installer), "--plan-install", capture, hashlib.sha256(captured).hexdigest(),
                            str(first), "E05-PLAN-NO-USB"], check=True,
                           env={**os.environ, "E05_RESOURCE_DIR": str(WORK / "resources")})
            current = first.read_bytes()
            assert current[8192:] == captured[8192:] and current[-4096:] != oem[-4096:]
            plan(resources, "factory-before-install", captured, image, "RESCUE_BOOT_MISMATCH_NO_WRITE")
            assert plan(resources, "no-op-oem-after-install", current, oem) == current
            updated = plan(resources, "code-19-update", current, image)
            assert updated and updated != current
            assert plan(resources, "code-19-restore", updated, oem) == current
        # Include the end of the last app sector and the actual changed offsets.
        dynamic = bytearray(image)
        for off in (0x111F40, 0x111FFF, 0x112000, 0x200000, 0xFFF000, 0xFFFF40, 0xFFFF41, 0xFFFF46, 0xFFFF47):
            dynamic[off] ^= 0xA5
        assert plan(resources, "ignore-outside-candidate", image, dynamic) == image
        assert plan(resources, "retain-outside-live", dynamic, image) == dynamic
        plan(resources, "different-live-application", dynamic, oem)
        plan(resources, "bad-before-hash", dynamic, image, "BACKUP_HASH_OR_SIZE_INVALID", wrong_sha=True)
        plan(resources, "short-before", dynamic[:-1], image, "BACKUP_HASH_OR_SIZE_INVALID")
        broken = bytearray(dynamic)
        broken[0x1234] ^= 1
        plan(resources, "damaged-rescue", broken, image, "RESCUE_BOOT_MISMATCH_NO_WRITE")
        broken = bytearray(dynamic)
        broken[0x2000] ^= 1
        plan(resources, "damaged-candidate", dynamic, broken, "APP_HEADER_CRC_INVALID")
        assert plan(resources, "repair-damaged-live-app", broken, dynamic) == dynamic
        modified_source = scratch / "different-runtime-key-region.bin"
        modified_source.write_bytes(dynamic)
        invoke(resources, modified_source, "IMAGE_PREFLIGHT_PASSED", True)
        valid = scratch / "valid-reference.bin"
        valid.write_bytes(image)
        invoke(resources, valid, "IMAGE_PREFLIGHT_PASSED", True)
        invoke(resources, valid, "SELECTED_IMAGE_RESCUE_BOOT_MISMATCH", False, sha="0" * 64)
        invoke(resources, valid, "EXPLICIT_APP_ONLY_ACK_REQUIRED", False, acknowledgment="other")
        for name, offset, token in [
            ("changed-boot.bin", 0, "SELECTED_IMAGE_RESCUE_BOOT_MISMATCH"),
            ("changed-key.bin", 0xFFF000, "IMAGE_PREFLIGHT_PASSED"),
            ("changed-header.bin", 0x2000, "APP_HEADER_CRC_INVALID"),
            ("changed-parent.bin", 0x2060, "APP_PARENT_CRC_INVALID"),
            ("changed-app-data.bin", 0x21100, "APP_DATA_CRC_INVALID"),
            ("outside-application.bin", 0x200000, "IMAGE_PREFLIGHT_PASSED"),
        ]:
            changed = bytearray(image)
            changed[offset] ^= 1
            candidate = scratch / name
            candidate.write_bytes(changed)
            invoke(resources, candidate, token, name in {"changed-key.bin", "outside-application.bin"})
        for size in [0, 8192, 0x1000000 - 1, 0x1000000 + 1]:
            candidate = scratch / f"invalid-size-{size}.bin"
            candidate.write_bytes(image[:size] + (b"\0" if size > len(image) else b""))
            invoke(resources, candidate, "SELECTED_IMAGE_RESCUE_BOOT_MISMATCH", False)
        changed = bytearray(image)
        changed[0x1201] ^= 1
        candidate = scratch / "changed-embedded-chipkey-crc.bin"
        candidate.write_bytes(changed)
        invoke(resources, candidate, "SELECTED_IMAGE_RESCUE_BOOT_MISMATCH", False)
        for name in ["r2-boot-8k.bin"]:
            target = resources / name
            original = target.read_bytes()
            target.write_bytes(bytes([original[0] ^ 1]) + original[1:])
            invoke(resources, valid, "BUNDLED_RESCUE_BOOT_INVALID", False)
            target.write_bytes(original)
    print(f"HELPER_IMAGE_TESTS_PASSED cases={len(RESULTS)}; all tests offline; no USB access")
    (WORK / "helper-test-results.json").write_text(json.dumps(RESULTS, indent=2) + "\n")


if __name__ == "__main__":
    main()
