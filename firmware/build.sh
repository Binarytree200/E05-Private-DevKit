#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
: "${E05_SDK:?请设置 E05_SDK，指向固定版本的原始 SDK}"
: "${E05_TOOLCHAIN:?请设置 E05_TOOLCHAIN，指向含 pi32v2 的工具链目录}"
: "${E05_BUILD_IMAGE:?请设置 E05_BUILD_IMAGE，指定本地 Linux amd64 构建镜像}"
tools="$(cd "$E05_TOOLCHAIN" && pwd -P)"
test -x "$tools/pi32v2/bin/clang" || { echo '未找到 BR35 clang' >&2; exit 1; }
mkdir -p .build
dir="$(mktemp -d "$(pwd -P)/.build/run.XXXXXXXX")"
echo "本次构建目录 $dir"
python3 -E prepare_sdk.py "$E05_SDK" "$dir"
python3 -E -B font.py
python3 -E -B tests/startup_test.py "$dir"
bash tests/charge_sdk.sh "$dir/SDK"
out="$dir/build-artifacts"
mkdir "$out"
# Isolate the SDK, with no device access, network or vendor post-download step.
docker run --rm --platform linux/amd64 --pull=never --network none --ulimit nofile=65536:65536 \
  -v "$tools:/opt/jieli:ro" -v "$dir/SDK:/sdk" -w /sdk "$E05_BUILD_IMAGE" \
  make -j"${E05_JOBS:-6}" 'LD=/opt/jieli/pi32v2/bin/ld --plugin /opt/jieli/pi32v2/bin/LLVMgold.so' \
  RUN_POST_SCRIPT=true POST_SCRIPT=/tmp/e05-unused-download.sh \
  > "$out/build.log" 2>&1 || { tail -40 "$out/build.log" >&2; exit 1; }
elf="$dir/SDK/cpu/br35/tools/sdk.elf"
python3 -E elf_inspect.py "$elf" "$out"
python3 -E verify_compiled.py "$elf" "$out/compiled-verification.json"
printf '构建通过，尚未封装。\nE05_RUN=%q\n' "$dir"
