# 构建、测试与本地自签

面向从源码构建或验证 Keyline 的开发者。当前版本为 **1.6.2（build 12512）**，`Packaging/Info.plist` 与仓库根目录的 `VERSION` 保持一致。

## 环境要求

- Apple silicon Mac，macOS 14.2 或更新版本。
- 带 macOS SDK 的 Xcode / Swift 工具链，SwiftPM 5.9 或更新版本。
- `python3`、`zsh`，以及 macOS 自带的 `codesign`、`plutil`、`sips`、`iconutil`、`zip` 等工具。

以下命令均在仓库根目录执行。

## 离线与公开链接

仓库不依赖第三方 Swift 包，`swift test`、`swift build` 与离线自测不需要联网。检查更新以及下载可选组件（BlackHole 2ch、Hammerspoon）需要网络；可选组件不随 Keyline 分发。

公开文档中的链接：

- 官方下载页：<https://software.liruidi.top/>
- BlackHole 2ch：<https://github.com/ExistentialAudio/BlackHole>
- Hammerspoon：<https://github.com/Hammerspoon/hammerspoon/releases>

## 可公开验证与实体环境项

- 可公开验证：`swift test`、`swift build -c release`，以及离线窗口与布局、方案编解码、键盘核心、身份迁移和鼠标模块 Lua 行为检查。这些检查使用隔离目录、临时偏好或内存输入，不需要管理员权限，不会改动系统助手、真实用户配置或请求系统权限。鼠标 Lua 测试需要本机已安装 Hammerspoon（`LuaSkin`）；缺少时测试入口会明确跳过，不能当作已通过。
- 需要本地授权环境与实体设备：带内置按键助手与安装器的完整 App 构建和签名、需要管理员确认的助手安装、更新或卸载、辅助功能/输入监控/蓝牙/麦克风授权，以及 G9N9N 配对、按键、音频与鼠标实体操作。公开测试建议不要要求普通测试者执行这些系统级变更。

## 运行测试

```sh
swift test
swift build -c release
```

## 本地自签身份

本地构建使用名为 `KeylineLocalSigning` 的自签身份（名称精确、无空格），用于签名 App、内置按键助手与特权安装器。

首次使用前，在「钥匙串访问」的证书助理中创建身份：

- 钥匙串位置：`~/Library/Application Support/Keyline/LocalSigning`
- Keychain Name 与 Certificate Name：`KeylineLocalSigning`
- 身份类型：Self Signed Root；证书类型：Code Signing；有效期：3650 days
- 无需导入外部私钥或导出 p12。

`Scripts/keyline-local-signing.sh create` 会检查现有身份并打印上述引导，缺少身份时以非零状态退出。脚本支持 `KeylineLocalSigning.keychain-db` 和 `KeylineLocalSigning.keychain` 两种后缀；两者同时存在时优先 `.keychain-db`。`Scripts/keyline-local-signing.sh delete` 会删除这两个默认钥匙串及遗留的临时材料。

钥匙串密码仅通过 `security unlock-keychain` 在当前终端交互输入，不落盘：脚本不接收、不保存、不传递密码，不支持通过命令行参数、环境变量、stdin 或文件提供密码。构建结束、失败或签名授权取消后，会自动重新锁定专用钥匙串并恢复先前的钥匙串搜索列表。

常用诊断命令：

```sh
zsh Scripts/keyline-local-signing.sh status
zsh Scripts/keyline-local-signing.sh fingerprint
zsh Scripts/keyline-local-signing.sh delete
```

## 构建与打包

构建本地 App：

```sh
zsh Scripts/keyline-local-signing.sh create
KEYLINE_OUTPUT_APP="$PWD/dist/Keyline.app" zsh Scripts/build-keyline-app-cn.sh
```

构建脚本依次显示 `[1/4] 解锁专用钥匙串`、`[2/4] 构建并签名`、`[3/4] 校验签名与版本`、`[4/4] 构建成功`；失败时显示 `构建失败：<原因>`，取消时显示 `已取消，未生成新版本`，并以非零状态退出。

打包已签名的 App：

```sh
zsh Scripts/package-plan1-candidate-cn.sh "$PWD/dist/Keyline.app" [输出目录]
```

默认输出到 `dist/Keyline-package`，生成 `Keyline.zip` 与 `candidate-release.txt`；成功显示 `打包成功`，失败显示 `打包失败：<原因>`。英文入口 `Scripts/build-keyline-app.sh` 与 `Scripts/package-plan1-candidate.sh` 可直接调用；鼠标模块可用 `zsh Scripts/package-pointer-module.sh` 打包。

本地自签产物仅用于本机开发验证，未经 Apple 公证，不应作为公开发行包；首次打开时按 Gatekeeper 提示选择「仍要打开」。正式公开发行必须使用 Apple Developer ID 签名并完成 Apple 公证，不能以 ad-hoc 或本地自签替代。

## 版本与许可

- 版本号：`Packaging/Info.plist` 的 `CFBundleShortVersionString`（`1.6.2`）与 `VERSION` 一致；`CFBundleVersion` 为 `12512`。
- 项目许可：GNU General Public License v3.0（GPL-3.0-only），版权归 `Keyline contributors`，见 [LICENSE](../LICENSE)。
- 第三方组件与商标：见 [THIRD_PARTY_NOTICES.md](../THIRD_PARTY_NOTICES.md)。
