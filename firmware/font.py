#!/usr/bin/env python3
"""Check the subset used by the watch face, or regenerate it with --generate."""
import os
import re
import subprocess
import sys
from pathlib import Path

root = Path(__file__).resolve().parent
src = root / 'src'
glyphs = sorted(set(re.findall(r'[\u3400-\u9fff]', (src / 'e05_ui.c').read_text())))
font = src / 'e05_font_18.c'
if sys.argv[1:] == ['--generate']:
    tool = os.environ.get('E05_FONT_CONV')
    if not tool or not os.environ.get('E05_FONT'):
        raise SystemExit('请用 E05_FONT_CONV 指定 lv_font_conv.js，用 E05_FONT 指定可用的字体文件。')
    subprocess.run(['node', str(tool), '--size', '18', '--bpp', '4', '--format', 'lvgl', '--no-compress',
                    '--no-prefilter', '--font', os.environ['E05_FONT'],
                    '--range', '0x20-0x7e', '--symbols', ''.join(glyphs), '--lv-include', 'lvgl.h', '--output', str(font)], check=True)
    font.write_text(re.sub(r'^ \* Opts: .*$', ' * Chinese UI glyph subset for the E05 development example.', font.read_text(), flags=re.M).rstrip()+'\n')
covered = {int(code, 16) for code in re.findall(r'/\* U\+([A-Fa-f0-9]+) ', font.read_text())}
missing = ''.join(c for c in glyphs if ord(c) not in covered)
if missing:
    raise SystemExit(f'中文字库缺少 {missing}，请运行 python3 font.py --generate。')
print(f'首页和诊断页面使用的 {len(glyphs)} 个汉字均已入字库。')
