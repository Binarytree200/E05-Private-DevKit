# E05 固件开发

[返回首页](../README.zh-CN.md) · [Mac 刷机助手](assistant.md)

开发示例基于独立的 E05 DevKit D0.1，包含表盘、诊断页、按键、校时和 BLE 数据收发。启动稳定性、按键电平实际组合、触屏、音频和电源行为仍需逐项确认。本仓库没有可直接上机的应用发行版。

## 保护范围

下列区间为物理 Flash 偏移，含起点、不含终点。

| 范围 | 大小和规则 |
| --- | --- |
| `[0x000000, 0x002000)` | 前 8 KiB 是 R2 救援入口。常规升级和恢复须逐字节保留，禁止擦除、填零或写入资源 |
| `[0x002000, 0x002100)` | 256 字节应用头。由封装器维护，其所在扇区最后提交 |
| `[0x002100, 0x111F40)` | 应用载荷上限为 1,113,664 字节 |
| `[0x111F40, 0x112000)` | 应用末扇区尾部的 192 字节来自当前设备，按原值保留 |
| `[0x112000, 0x1000000)` | 保留其余设备数据和配置 |

ELF 入口为 CPU 地址 `0x0C000100`。不要给 ELF 或应用段手动补 8 KiB。设备更新以两次读取一致的本机备份为基础，最多比较 272 个 4 KiB 扇区。只有通过独立验证的首次安装器可以改动启动区。禁止跨设备整片复制。

## 修改与主机测试

1. 编辑 [e05_ui.c](../firmware/src/e05_ui.c) 的表盘文字、颜色或布局。[e05_runtime.c](../firmware/src/e05_runtime.c) 负责按键去抖、页面切换和时间更新，[e05_protocol.c](../firmware/src/e05_protocol.c) 处理蓝牙应用层消息。
2. 新增汉字时，用 `E05_FONT_CONV` 和 `E05_FONT` 指定本机的 lv_font_conv.js 和有权使用的字体，执行 `python3 firmware/font.py --generate`。已有字符无需重新生成。
3. 运行 `./firmware/test.sh`。测试覆盖 R2 策略、按钮、计时、帧解析、镜像保护范围和充电配置检查，使用合成数据，无需徽章。
4. 新增 C 文件时更新 [板级补丁](../firmware/board/e05.patch) 中 `SDK/build/Makefile.mk` 的源文件清单，并补充相关的主机测试。

## 交叉编译

在仓库根目录操作。需要 Bash、Git、Clang、Python 3.10+、支持 Linux amd64 的 Docker 和合法取得的杰理 Linux pi32v2 工具链。本工程从指定 SDK 版本复制必需的构建输入，并按 [SHA-256 清单](../firmware/board/sdk.sha256) 校验 2,387 个文件。工具链目录下应有 `pi32v2/bin/clang` 和同级的 `common/`。

```sh
export E05_SDK="$HOME/e05-deps/e_badge_707_sdk_200"
export E05_TOOLCHAIN="$HOME/e05-deps/toolchain"
export E05_BUILD_IMAGE="e05-build:bookworm"
mkdir -p "$HOME/e05-deps"
git -c core.autocrlf=false clone --no-checkout https://github.com/GizClaw/e_badge_707_sdk_200.git "$E05_SDK"
git -C "$E05_SDK" -c core.autocrlf=false checkout --detach d0167685d032d745d88fe50233302edd46941622
docker build --platform linux/amd64 -t "$E05_BUILD_IMAGE" - < firmware/Dockerfile
./firmware/build.sh
```

准备 Docker 镜像和 SDK 需要网络。实际编译使用本地镜像、只读工具链、独立构建目录和禁网容器，不运行 SDK 下载脚本。已有 SDK 和镜像时，设置上述三个变量即可直接运行构建脚本。

成功后记录终端最后输出的 `E05_RUN`。在其 `build-artifacts/` 中检查 `build-result.json` 及 `compiled-verification.json`。前者记录 ELF 映射与应用大小，后者检查入口、LCD、GATT 以及充电参数和事件注册。不要把 `application.raw.bin` 当成可刷写文件。

## 离线封装

需要生成候选镜像时，先构建 Mac 助手，准备从目标徽章读取并核验过的 16 MiB R2 基线镜像。确认 `--profile` 指定的设备配置与这台徽章匹配。将下方两条路径替换为本次编译目录和基线镜像的实际路径。

```sh
export E05_RUN="/path/to/firmware/.build/run.XXXXXXXX"
export E05_REFERENCE="/path/to/verified-r2-reference.bin"
python3 -E firmware/package.py "$E05_RUN" \
  --reference "$E05_REFERENCE" \
  --profile ./Private
```

封装器从同一份 ELF 复查应用与报告，核验助手和 R2 资源，在本地生成候选并调用助手离线预检。预检通过后，输出位于该次构建的 `build-artifacts/`，同时生成 `image-report.json`。文件包含本机资料，留在被忽略的构建目录内。离线预检无法代替设备兼容性检查和上机验收。

## 供电与验收

板级补丁启用片内充电、欠压检测和下键复位保护。编译配置为 4.20 V 上限、20 mA 涓流、200 mA 恒流、20 mA 终止电流，关闭自动复充。以上为软件配置，电芯规格及实测值仍待确认。不同批次须分别核实电芯、充电拓扑和允许电流。

在确认电芯要求与硬件保护前，勿直接试刷开发示例。实机验收应覆盖独立供电测试、充电电流和温升、满充截止、低电保护、连续运行、短按切页、BLE 连接、长按下键进入 ROM 及应用回退。黑屏或反复重启时先排查供电，不要连续写入。

## 本次离线验证记录

采用该 SDK 基线和杰理 Linux 工具链在 amd64 容器中编译。应用段为 806,208 字节。ELF 入口、LCD 表、GATT 属性、充电配置及事件注册检查通过。Mac 助手对临时生成的 16 MiB 候选镜像离线预检通过，前 8 KiB 和从 `0x111F40` 开始的尾部与本机基线逐字节一致。

上游 SDK 构建报告了 1 条指针类型警告及 52 条函数栈占用警告。实机测试前还要复核任务栈余量。验证没有连接徽章，没有擦写 Flash，也没有发布包含设备数据的候选镜像。
