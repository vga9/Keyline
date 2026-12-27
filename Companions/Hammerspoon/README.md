# Hammerspoon Pointer · 1.1

独立键盘→鼠标模块，可配合 Keyline 使用，也可独立使用、更新和移除。Keyline 负责管理配置与菜单栏启停。

## 安装与首次加载

1. 安装官方 Hammerspoon，并按系统要求授予辅助功能权限。
2. 解压独立包并执行 `Install.command`，或在 Keyline 设置中安装模块。安装和更新后模块默认停用。
3. 在 Keyline 设置中点击「准备鼠标模块」，按提示打开 Hammerspoon，再点击「启用转换」；独立使用时执行 `./keyline-pointer enable`。

如果 Hammerspoon 已在运行但尚未加载本模块，Keyline 会显示加载步骤和「复制加载命令」：打开 Hammerspoon 菜单中的 Console，粘贴并回车，再启用转换：

```lua
if KeylinePointer then if KeylinePointer.shutdown then KeylinePointer.shutdown() elseif KeylinePointer.stop then KeylinePointer.stop() end end
KeylinePointer = dofile(hs.configdir .. '/keyline-pointer/module.lua')
```

首次加载后无需再次打开控制台；重启 Hammerspoon 会自动加载模块。

## 使用

- Keyline 设置提供启停、两组固定输入、速度、应用排除、更新和移除；菜单栏菜单提供启停。
- 独立使用通过下方 CLI 完成，不要求 Keyline 运行。
- 查看 `inputs.json` 或执行 `./keyline-pointer inputs` 获取输入表：默认 F13–F20，也可选择 ⌃⌥⌘ 字母组。在 Keyline 主绑定页填写对应的普通键盘信号。
- 按住移动或滚动，松开停止；左右点击支持保持及配合方向拖动。普通未映射键保持原有行为。3 秒无事件会自动释放。
- 默认排除 Keyline 配置界面，可在设置中修改。

## 独立管理命令

在解压目录运行，路径有空格时加引号：

```sh
./keyline-pointer status
./keyline-pointer inputs
./keyline-pointer enable
./keyline-pointer disable
./keyline-pointer speed 600
./keyline-pointer signals hyper
./keyline-pointer signals functionKeys
./keyline-pointer exclude local.keyline.mac
./keyline-pointer exclude none
./keyline-pointer uninstall
```

自定义配置目录可加 `--config-dir "/你的配置目录"`。命令失败时以非零状态退出。

## 更新与移除

更新会保留速度、输入组与排除配置，更新后默认停用。

可通过 Keyline 的「移除模块…」、`Uninstall.command` 或 CLI 卸载。卸载会删除模块自有文件与加载片段，保留其他脚本、Hammerspoon、权限与 Keyline 方案；用户修改过的文件不会被删除。
