#!/usr/bin/env python3
"""Check the packaged Mac build and its offline entry points. No app launch or USB."""
import hashlib
import json
import os
import plistlib
import subprocess
import sys
import tempfile
import zipfile
from pathlib import Path


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def run(*args, env=None):
    p = subprocess.run(args, env=env, capture_output=True, text=True)
    if p.returncode:
        raise RuntimeError(f"{args[0]} failed ({p.returncode})\n{p.stdout}\n{p.stderr}")
    return p.stdout


def main():
    directory = Path(sys.argv[1]).resolve()
    release = json.loads((directory / "release-sha256.json").read_text())
    app = directory / Path(release["app"]).name
    resources = app / "Contents/Resources"
    exe = app / "Contents/MacOS/E05RescueAssistant"
    manifest = json.loads((resources / "resource-manifest.json").read_text())
    expected = {"e05-install-rescue", "e05-safe-flash", "e05-enter-rom", "E05-operate",
                "r2-boot-8k.bin", "factory-boot-8k.bin"}
    assert set(manifest) == expected, f"Unexpected or missing resources: {set(manifest) ^ expected}"
    assert {p.name for p in resources.iterdir()} == expected | {"AppIcon.icns", "resource-manifest.json"}
    assert all(digest(resources / name) == checksum for name, checksum in manifest.items())
    assert digest(exe) == release["app_executable_sha256"]
    info = plistlib.loads((app / "Contents/Info.plist").read_bytes())
    assert info["CFBundleShortVersionString"] == release["version"]
    assert info["CFBundleVersion"] == release["build"]
    assert run("lipo", "-archs", exe).strip() == "arm64"
    run("codesign", "--verify", "--deep", "--strict", app)
    packages = {}
    for kind in ("zip", "dmg", "source_zip"):
        package = directory / Path(release[kind]["path"]).name
        assert digest(package) == release[kind]["sha256"], kind
        packages[kind] = package
    run("hdiutil", "verify", packages["dmg"])
    encryption = plistlib.loads(subprocess.check_output(["hdiutil", "isencrypted", "-plist", packages["dmg"]]))
    assert encryption["encrypted"] is False
    for kind in ("zip", "source_zip"):
        with zipfile.ZipFile(packages[kind]) as archive:
            assert archive.testzip() is None
            if kind == "zip":
                assert {entry.filename for entry in archive.infolist() if not entry.is_dir()} == {
                    str(p.relative_to(directory)) for p in app.rglob("*") if p.is_file()
                }
            else:
                base = "E05-rescue-assistant-source/work/e05/"
                for name in ("validation/test_storage_replay.py", "validation/test_image_roundtrips.py",
                             "mac-assistant/E05-operate", "mac-assistant/resources/AppIcon.icns"):
                    assert base + name in archive.namelist(), name
                for name in ("r2-boot-8k.bin", "factory-boot-8k.bin"):
                    assert archive.read(base + "mac-assistant/resources/" + name) == (resources / name).read_bytes()
            for entry in archive.infolist():
                assert not (entry.flag_bits & 1)
                assert ".private" not in entry.filename and "key-region.bin" not in entry.filename
                if entry.filename.endswith(".bin"):
                    assert Path(entry.filename).name in expected, entry.filename
    with tempfile.TemporaryDirectory() as temp:
        root = Path(temp)
        run("ditto", "-x", "-k", packages["zip"], root)
        unpacked = root / app.name
        run("codesign", "--verify", "--deep", "--strict", unpacked)
        extracted = unpacked / "Contents/Resources"
        assert all(digest(extracted / name) == checksum for name, checksum in manifest.items())
        assert digest(unpacked / "Contents/MacOS/E05RescueAssistant") == digest(exe)
        assert os.access(extracted / "E05-operate", os.X_OK)
        clean = {"PATH": "/usr/bin:/bin", "HOME": str(root), "E05_RESOURCE_DIR": str(extracted)}
        for tool in ("e05-install-rescue", "e05-safe-flash", "e05-enter-rom"):
            assert run("lipo", "-archs", extracted / tool).strip() == "arm64"
            assert "SELF_CHECK_PASSED" in run(extracted / tool, "--self-check", env=clean)
    print("RELEASE_TESTS_PASSED signed_app_zip clean_resources arm64 unencrypted_dmg archive_hashes offline_guards")


if __name__ == "__main__":
    main()
