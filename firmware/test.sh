#!/bin/bash
# Offline C and Python checks, without an SDK, user profile or USB access.
set -euo pipefail
cd "$(dirname "$0")"
tmp="$(mktemp -d "${TMPDIR:-/tmp}/e05-host.XXXXXXXX")"
trap 'rm -rf "$tmp"' EXIT
flags=(-std=c99 -g -O1 -Wall -Wextra -Werror -fsanitize=address,undefined -fno-sanitize-recover=all)
"${CC:-cc}" "${flags[@]}" ../outputs/E05-manual-recovery-R2/test_recovery.c -o "$tmp/rescue"
"$tmp/rescue"
for group in protocol runtime; do
    "${CC:-cc}" "${flags[@]}" -Wno-unused-parameter -Isrc -Itests/stubs "tests/${group}_test.c" src/e05_protocol.c -o "$tmp/$group"
    "$tmp/$group"
done
python3 -E -B font.py
python3 -E -B -m unittest discover -s tests -p 'test_*.py' -v
