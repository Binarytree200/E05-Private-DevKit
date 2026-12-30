#!/usr/bin/env python3
"""Verify a single build offline and create a local R2 application image for testing."""
import argparse
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile

from package_application import BOOT_SHA, DATA, N, SIZE, START, build, sha

HERE = Path(__file__).resolve().parent
RELEASE = HERE.parent / 'outputs/E05-Mac-Flasher-1.2.5'


def verified_app(run: Path, scratch: Path) -> bytes:
    out = run / 'build-artifacts'
    elf = run / 'SDK/cpu/br35/tools/sdk.elf'
    for tool, target in [('elf_inspect.py', scratch),
                         ('verify_compiled.py', scratch / 'compiled-verification.json')]:
        subprocess.run([sys.executable, '-E', HERE / tool, elf, target],
                       check=True, stdout=subprocess.DEVNULL)
    for name in ('build-result.json', 'compiled-verification.json', 'application.raw.bin'):
        if (out / name).read_bytes() != (scratch / name).read_bytes():
            raise SystemExit(f'本次产物与 ELF 复核不一致，停止封装。请重新构建 {name}')
    app = (scratch / 'application.raw.bin').read_bytes()
    if not 0 < len(app) <= N:
        raise SystemExit('应用大小超出允许范围')
    return app


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('run', type=Path, help='build.sh 输出的 E05_RUN 目录')
    parser.add_argument('--reference', required=True, type=Path, help='本机已核验的 16 MiB R2 基线')
    parser.add_argument('--profile', required=True, type=Path, help='本地授权的开发配置目录')
    parser.add_argument('--resources', type=Path,
                        default=RELEASE / 'E05 救援刷机助手.app/Contents/Resources')
    args = parser.parse_args()
    run = args.run.resolve()
    out = run / 'build-artifacts'
    resources = args.resources.resolve()
    helper = resources / 'e05-safe-flash'
    release = json.loads((RELEASE / 'release-sha256.json').read_text())
    if (sha(helper.read_bytes()) != release['helper_sha256'] or
            sha((resources / 'r2-boot-8k.bin').read_bytes()) != BOOT_SHA):
        raise SystemExit('助手校验工具或 R2 启动区与 1.2.5 构建记录不一致')
    if args.reference.stat().st_size != SIZE:
        raise SystemExit('基线应为 16 MiB')
    base = args.reference.read_bytes()
    if sha(base[:START]) != BOOT_SHA:
        raise SystemExit('基线的前 8 KiB 与 R2 不一致')
    with tempfile.TemporaryDirectory(dir=out) as temp:
        scratch = Path(temp)
        app = verified_app(run, scratch)
        try:
            key = int((args.profile / 'chipkey.private.txt').read_text().strip(), 16)
        except (OSError, ValueError):
            raise SystemExit('请确认本地已配置授权的开发资料') from None
        image, sectors = build(base, app, key)
        digest = sha(image)
        name = f'E05-app-{digest[:12]}-R2.bin'
        candidate = scratch / name
        candidate.touch(mode=0o600)
        candidate.write_bytes(image)
        check = subprocess.run([helper, '--validate-image', candidate, digest, 'E05-R2-APP-ONLY'],
                               env={'PATH': '/usr/bin:/bin', 'HOME': temp,
                                    'E05_RESOURCE_DIR': str(resources)},
                               capture_output=True, text=True)
        if check.returncode or 'IMAGE_PREFLIGHT_PASSED' not in check.stdout:
            raise SystemExit(f'助手离线预检失败，未发布本次候选。退出码 {check.returncode}')
        report = dict(image=name, bytes=len(image), sha256=digest,
                      app_bytes=len(app), app_sha256=sha(app), r2_sha256=BOOT_SHA,
                      identical_prefix_bytes=START, identical_suffix_from=hex(DATA + N),
                      changed_sector_count=len(sectors), assistant_preflight='IMAGE_PREFLIGHT_PASSED',
                      hardware_tested=False)
        record = scratch / 'image-report.json'
        record.write_text(json.dumps(report, indent=2) + '\n')
        if (out / name).resolve() == args.reference.resolve():
            raise SystemExit('输出与基线重名，停止封装')
        candidate.replace(out / name)
        record.replace(out / record.name)
        print('IMAGE_PREFLIGHT_PASSED', out / name, digest)


if __name__ == '__main__':
    os.umask(0o077)
    main()
