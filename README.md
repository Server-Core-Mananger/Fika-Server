# Fika 服务端配置工具

一键配置 Fika 联机服务端环境的 PowerShell 工具，打包为单文件 exe，内嵌 Fika 服务端本体，支持安装与卸载。

- 工具版本：4.4.1
- 内嵌 Fika 服务端：2.4.2

## 功能

- 一键配置服务端：端口、后端地址、防火墙规则等
- 安装 / 卸载 Fika 服务端（随 exe 内嵌，无需联网下载）
- 配置检查、备份还原、常见故障修复

## 下载

在 [Releases](../../releases) 页面下载 `Fika-Server-Config-v4.4.1.exe`，下载后重命名为 `Fika服务端配置.exe` 即可使用。

## 相关仓库

- 客户端配置工具：https://github.com/OrangeArtc0915/Fika-Client

## 使用

1. 把 `Fika服务端配置.exe` 放到 SPT 根目录（与 `SPT_Runtime` 文件夹同一层）。
   放错位置时可在命令行运行 `Fika服务端配置.exe -SptPath "你的SPT目录"`。
2. 完全退出游戏和 SPT 启动器。
3. 双击运行，按菜单提示操作。

联机与端口说明见 [队友连接说明.md](队友连接说明.md)。

## 目录结构

```
Fika服务端配置.ps1                          主程序源码
build.ps1                                   构建脚本
队友连接说明.md                              联机与使用说明
BepInEx/plugins/Fika/                       内嵌 Fika 客户端（含 Headless）
SPT_Runtime/user/mods/fika-server/          内嵌 Fika 服务端
SPT_Runtime/SPT_Data/database/locales/web/  网页汉化文件
```

## 自行构建

需要 Windows PowerShell 5.1 和 ps2exe 模块：

```powershell
Install-Module ps2exe -Scope CurrentUser
.\build.ps1
```

默认以本仓库根目录作为 SptRoot，也可以指定已安装 Fika 服务端的 SPT 目录：

```powershell
.\build.ps1 -SptRoot "D:\EFT" -OutDir ".\out"
```

## 说明

仓库中的 `fika-server/assets/configs/fika.jsonc` 为通用占位配置（`backendIp` 为 `1.2.3.4`，`apiKey` 为空），不含任何真实服务器地址或密钥。部署后请按实际环境填写。
