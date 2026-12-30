# Mac 救援刷机助手

[返回首页](../README.zh-CN.md) · [固件开发](development.md)

## 安装

在 Apple Silicon Mac 上打开 [1.2.5 发布页](../../../releases/tag/v1.2.5)，下载 DMG 或 ZIP，按发布页的 SHA-256 校验清单核对文件。打开 DMG 或解压 ZIP，将应用拖入「应用程序」后运行。DMG 无密码。应用使用临时签名，未经 Apple 公证。

刷写工具需要管理员权限。只在本机 Terminal 的系统提示下输入 Mac 登录密码。使用助手无需手动导入封装配置，也无需安装其他版本。兼容范围以实际设备校验为准。

## 首次安装 R2

首次安装会写入启动区。断电、拔线或硬件故障可能导致设备无法启动，届时可能需要硬件下载器。

1. 开机，用 USB 数据线直连 Mac，只连接一台徽章。看到正常应用 `3654:4b55` 后，在「救援工具」中选择「安装 R2」。
2. **原厂界面还亮着时，反复短按下方按钮保持亮屏**，每次松开再按，等待第一次 Terminal 授权时也要继续。
3. **切换时一黑屏就停止按键。** 保持插线，以助手识别到 ROM `4c4a:2942` 为准。已经在 ROM 的设备，全程松开两个按钮。
4. 等待两遍完整读取一致、设备校验、写入和整片读回。期间不要拔线、按键或让 Mac 休眠。已安装相同 R2 时会跳过写入。
5. 正常重启后确认原界面可操作。USB 保持连接，长按下键约 12 秒后松开，等待 ROM 枚举，再选择「检查 R2」。检查完成会请求重启。

## 日常更新

已安装 R2 时，进入 ROM 后选择「固件更新」，使用经过核验的 16 MiB R2 完整镜像。恢复时请选同一台设备、曾经正常启动过的备份。最近一次备份可能包含故障应用。遇到可能已擦写、读回不完整或设备反复断开时，先保持供电并核对日志，避免连续重试。

本机的操作记录和备份在 `~/Library/Application Support/E05 Rescue Assistant/operations/`。其中可能包含用户数据，禁止作为源码或发布附件上传。

## 从源码构建

在仓库根目录执行下列命令。构建过程不打开徽章、不要求管理员权限。

```sh
python3 -E work/e05/mac-assistant/build_app.py
python3 -E work/e05/mac-assistant/test_release.py outputs/E05-Mac-Flasher-1.2.5
```

构建脚本会在 [助手源码目录](../work/e05/mac-assistant/) 重新生成三个 Objective-C 工具源文件，执行保护逻辑自检和 Swift 单元测试，然后生成应用、DMG、ZIP、源码包及校验清单。输出目录为 `outputs/E05-Mac-Flasher-1.2.5/`。打包使用明确的资源清单，不会复制封装配置目录。

| 代码 | 作用 |
| --- | --- |
| [main.swift](../work/e05/mac-assistant/main.swift)、[AssistantSupport.swift](../work/e05/mac-assistant/AssistantSupport.swift) | 界面、设备状态、授权流程、进度及备份 |
| [prepare_rom_helper.py](../work/e05/mac-assistant/prepare_rom_helper.py) | 模式切换与设备身份检查 |
| [prepare_boot_helper.py](../work/e05/mac-assistant/prepare_boot_helper.py) | 限定首次安装与校验 |
| [prepare_flash_helper.py](../work/e05/mac-assistant/prepare_flash_helper.py) | 应用区合并、差异比较、写入及读回 |
| [R2](../outputs/E05-manual-recovery-R2/) | 启动判断源码、链接脚本和主机策略测试 |

修改底层工具时维护生成器和对应模板。单独编译 R2 源码无法得到完整启动区。助手使用固定的两份启动资源。附加样本测试仅适用于已准备本机实验资料的开发者，常规构建请保持 `E05_LAB_ROOT` 未设置。
