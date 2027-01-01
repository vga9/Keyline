# Keyline

Keyline 是一款 macOS 遥控器输入工具，支持 Google Chromecast Voice Remote（G9N9N），将遥控器按键映射为键盘输入，并可按应用配置映射方案。也可以按需接入遥控器麦克风音频，或通过独立鼠标模块把遥控器用作鼠标。

- 适用设备：Google Chromecast Voice Remote（G9N9N）
- 系统要求：Apple silicon Mac，macOS 14.2 或更新版本
- 当前版本：**1.6.2（build 12512）**
- 官方下载页：<https://software.liruidi.top/>

## 功能特性

- 将遥控器按键映射为 macOS 快捷键，内置默认方案，并可按应用启用独立方案。
- 在设置页统一管理按键助手与辅助功能、输入监控、蓝牙权限。
- 可选遥控器音频：通过 BlackHole 2ch 将遥控器麦克风音频转发给目标应用。
- 可选鼠标控制：通过 Hammerspoon 使用遥控器控制鼠标移动与点击。
- 支持检查更新与应用内自愿捐赠。

## 安装与快速开始

1. 从官方下载页下载 `Keyline.zip`，解压后将 `Keyline.app` 拖入「应用程序」目录并打开；首次打开如系统提示，按系统设置指引允许。
2. 在 macOS「系统设置 → 蓝牙」中配对 G9N9N。
3. 按 Keyline 提示，在「系统设置 → 隐私与安全性」中允许辅助功能、输入监控和蓝牙权限。
4. 打开 Keyline「设置 → 权限与隐私 → 按键与连接」，在「按键助手」行点击「安装」，按系统提示输入管理员授权。
5. 切回要使用遥控器的应用，即可使用默认方案。

详细操作步骤见 [docs/FIRST-INSTALL.md](docs/FIRST-INSTALL.md)。

## 按键助手

在「设置 → 权限与隐私 → 按键与连接」的「按键助手」行点击「安装」，按系统提示输入管理员授权即可启用按键接管，无需打开终端。按钮会按状态显示「安装」「卸载」「修复」或「更新」；状态灯绿灯表示可用，黄灯表示需授权、未安装或需更新，红灯表示需修复。从旧版按键助手升级时，Keyline 会通过管理员授权的受保护更新流程安装新助手，并在新助手未能启动时自动回滚到原助手。

## 可选组件

以下组件均为可选，不随 Keyline 分发，需单独安装并遵循各自许可：

- **遥控器音频**：[BlackHole 2ch](https://github.com/ExistentialAudio/BlackHole)。在「设置 → 设备与音频 → 音频接入」按提示安装或检查驱动，点击「启用音频」，并在目标应用中将输入设备设为 BlackHole 2ch。
- **鼠标控制**：[Hammerspoon](https://github.com/Hammerspoon/hammerspoon/releases)。在「设置 → 设备与音频 → 鼠标控制」点击「安装 Hammerspoon」，按提示将 Hammerspoon 拖入「应用程序」并授予辅助功能权限，返回后点击「启用转换」。

第三方组件与商标信息见 [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md)。

## 更新

在「设置 → 通用」中点击「检查更新」可查看官方最新版本；发现新版本时会打开官方下载页。从旧版本升级时，请先退出旧版，再用新版 `Keyline.app` 替换「应用程序」中的旧版。可选组件请在各自应用中更新。核心按键映射可离线使用；检查更新和下载可选组件需要网络。

## 隐私

Keyline 的方案、偏好和日志均保存在本机。应用不会上传输入内容、按键记录或音频；仅在检查更新或用户主动安装可选组件时访问官方下载地址。诊断日志默认关闭，可在设置中按需开启。

## 捐赠支持

Keyline 是自由软件。如果它对你有所帮助，可在「设置 → 通用 → 支持开发者」查看微信收款码，或扫描下方二维码自愿捐赠支持项目。

![微信收款码](Resources/Donation/wechat-qr.png)

## 许可

Keyline 以 GNU General Public License v3.0（GPL-3.0-only）发布，版权归 Keyline contributors 所有，详见 [LICENSE](LICENSE)。

## 从源码构建

构建、测试与打包说明见 [docs/BUILDING.md](docs/BUILDING.md)。
