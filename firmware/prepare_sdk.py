#!/usr/bin/env python3
"""Assemble only the pinned SDK inputs and E05 sources in a fresh build tree."""
import argparse
import hashlib
import os
from pathlib import Path
import shutil
import subprocess

HERE = Path(__file__).resolve().parent
BOARD = HERE / 'board'


def prepare(source: Path, dest: Path):
    sdk = source / 'SDK' if (source / 'SDK').is_dir() else source
    if any(dest.iterdir()):
        raise SystemExit('需要空的 SDK 构建目录')
    for line in (BOARD / 'sdk.sha256').read_text().splitlines():
        digest, name = line.split('  ', 1)
        relative = Path(name).relative_to('SDK')
        if '..' in relative.parts or relative.is_absolute():
            raise SystemExit(f'无效路径 {name}')
        src = sdk / relative
        if not src.is_file() or src.is_symlink():
            raise SystemExit(f'SDK 缺少普通文件 {name}')
        data = src.read_bytes()
        if hashlib.sha256(data).hexdigest() != digest:
            raise SystemExit(f'SDK 内容不匹配 {name}，请检查版本和换行符')
        out = dest / name
        out.parent.mkdir(parents=True, exist_ok=True)
        out.write_bytes(data)
        if os.access(src, os.X_OK):
            out.chmod(0o755)

    # Keep git apply outside the parent repository, including in a checkout.
    env = {**os.environ, 'GIT_CEILING_DIRECTORIES': str(dest.parent)}
    for options in (['--check'], []):
        subprocess.run(['git', 'apply', '--whitespace=nowarn', *options, BOARD / 'e05.patch'],
                       cwd=dest, env=env, check=True)
    app = dest / 'SDK/apps/e05'
    app.mkdir()
    for file in sorted((HERE / 'src').iterdir()):
        if file.suffix in ('.c', '.inc', '.h') and file.is_file() and not file.is_symlink():
            shutil.copyfile(file, app / file.name)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('source', type=Path)
    parser.add_argument('dest', type=Path)
    args = parser.parse_args()
    prepare(args.source.resolve(), args.dest.resolve())
