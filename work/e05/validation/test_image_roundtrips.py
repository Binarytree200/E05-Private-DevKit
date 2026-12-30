#!/usr/bin/env python3
"""Plan application updates and restores using the packaged helpers, offline."""
from __future__ import annotations

import hashlib
import os
import subprocess
import sys
import tempfile
from pathlib import Path


def sha256(path: Path) -> str:
    return hashlib.sha256(path.read_bytes()).hexdigest()


def main() -> None:
    if not __debug__ or os.geteuid() == 0:
        raise SystemExit("Run as a regular user with Python assertions enabled.")
    root = Path(os.environ["E05_LAB_ROOT"]).resolve() / "outputs"
    release = Path(sys.argv[1]).resolve()
    resources = release / "E05 救援刷机助手.app/Contents/Resources"
    capture = Path(os.environ["E05_TEST_CAPTURE"]).resolve()
    before = capture.read_bytes()
    boot = (resources / "r2-boot-8k.bin").read_bytes()
    oem = root / "E05-OEM-Voice/E05-OEM-App-R2.bin"
    products = sorted([*root.glob("E05-*/build-artifacts/*-R2.bin"),
                       *root.glob("E05-OEM-Voice/**/*-R2.bin")])
    assert oem in products and len(products) >= 7, "Missing lab images"
    with tempfile.TemporaryDirectory(prefix="E05-isolated-") as temp:
        work = Path(temp)
        env = {"PATH": "/bin:/usr/bin", "HOME": temp, "E05_RESOURCE_DIR": str(resources)}

        def plan(helper: str, *arguments: str | Path) -> str:
            p = subprocess.run([resources / helper, *arguments, "E05-PLAN-NO-USB"],
                               env=env, capture_output=True, text=True)
            assert p.returncode == 0, (p.stdout, p.stderr)
            assert "usb_commands=0 erase_attempted=0 program_attempted=0" in p.stdout
            return p.stdout

        installed = work / "installed.bin"
        plan("e05-install-rescue", "--plan-install", capture, sha256(capture), installed)
        assert installed.read_bytes() == boot + before[8192:]
        for image in products:
            update, restore = work / "update.bin", work / "restore.bin"
            output = plan("e05-safe-flash", "--plan-application", installed, sha256(installed),
                          image, sha256(image), update)
            expected = boot + image.read_bytes()[8192:0x111F40] + before[0x111F40:]
            assert update.read_bytes() == expected, image.name
            plan("e05-safe-flash", "--plan-application", update, sha256(update), oem, sha256(oem), restore)
            assert restore.read_bytes() == installed.read_bytes(), image.name
            print(image.name, output.strip().splitlines()[-1])
            update.unlink()
            restore.unlink()
    print(f"IMAGE_ROUNDTRIPS_PASSED cases={len(products)}; packaged helpers; no USB access")


if __name__ == "__main__":
    main()
