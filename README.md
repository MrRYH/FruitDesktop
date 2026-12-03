<div align="center">

# 🍎 果实桌面 FruitDesktop

**把 macOS 上装好的应用，变成一棵 3D 果树上的果实。**

[![Release](https://img.shields.io/github/v/release/MrRYH/FruitDesktop?label=版本)](https://github.com/MrRYH/FruitDesktop/releases)
[![License](https://img.shields.io/badge/license-MIT--like-blue.svg)](LICENSE)
[![macOS](https://img.shields.io/badge/macOS-12.0%2B-lightgrey.svg)](https://www.apple.com/macos/)
[![Swift](https://img.shields.io/badge/Swift-5.0-orange.svg)](https://swift.org/)

[下载安装](#-下载安装) · [界面预览](#-界面预览) · [功能特性](#-功能特性) · [使用说明](#-使用说明) · [从源码构建](#-从源码构建)

</div>

---

## 这是什么

普通 macOS 桌面给你一个 Dock 和一堆文件夹。**果实桌面给你一棵树。**

每个已安装的应用会自动长成树上的一个果实，用的是它自己的真实图标。你伸手点它，它就启动；桌面上的文件掉到树下的草地上，日历事件挂在枝头，信息未读数直接长在果实上。

没有写死的应用列表，也没有预制的截图——**果实桌面在你自己的机器上扫描你自己的应用**，所以每个人看到的树都不一样。

<div align="center">

![果实桌面完整界面](docs/desktop.jpg)

*完整的 macOS 桌面替换：原生菜单栏与时钟、应用果实树、桌面文件、自绘程序坞*

</div>

---

## 界面预览

<div align="center">

![果实桌面动图](docs/preview.gif)

*树会自己缓缓转动，拖动可旋转视角，滚轮缩放，单击果实启动应用*

</div>

<table>
<tr>
<td width="50%" align="center"><img src="docs/tree.jpg" alt="应用果实树"></td>
<td width="50%" align="center"><img src="docs/wallpaper.jpg" alt="系统壁纸同步"></td>
</tr>
<tr>
<td align="center"><b>每个果实是真实应用图标</b><br>扫描 /Applications 得出</td>
<td align="center"><b>背景跟随系统壁纸</b><br>与 macOS 桌面保持一致</td>
</tr>
</table>

---

## 功能特性

<div align="center">

| | |
|:---:|:---|
| 🌳 **真实应用扫描** | 运行时扫描 `/Applications`、`/System/Applications`、`~/Applications`，读取真实图标与 Bundle ID |
| 🍎 **果实即应用** | 树上的每个果实就是那个应用，点击直接通过 LaunchServices 启动 |
| 🖼️ **桌面文件上树** | 桌面上的图片和文件同步显示为树下的地面元素，可拖动摆放 |
| 🕐 **日历事件挂枝头** | 未来一周的真实日程显示在对应位置 |
| 💬 **消息长在果子上** | 短信与 iMessage 的未读数直接显示在果实角标上 |
| 🎨 **跟随系统壁纸** | 背景透出 macOS 当前桌面壁纸，支持填充/居中/拉伸 |
| 🚀 **程序坞自绘** | 底部程序坞与应用保持一致，也能切换成系统程序坞 |
| 🖱️ **3D 交互** | 拖动旋转、滚轮缩放、单击启动、快捷键微操 |
| 🔒 **权限分级** | 不授权也能用，对应数据源留空而不是报错 |

</div>

---

## 下载安装

最新版本：**`0.0.1-beta`**

前往 **[Releases 页面](https://github.com/MrRYH/FruitDesktop/releases)** 下载 `FruitDesktop-0.0.1-beta-macOS-universal.zip`（通用二进制，Apple Silicon 与 Intel 都支持）。

<details>
<summary><b>展开详细安装步骤</b></summary>

1. 下载并解压 `FruitDesktop-0.0.1-beta-macOS-universal.zip`
2. 把 `FruitDesktop.app` 拖进 `/Applications`
3. **首次启动需要绕过 Gatekeeper**（本版本为 ad-hoc 签名，未做 Apple 公证）：
   - 方式一：右键点击应用 → 选择「打开」
   - 方式二：在终端执行
     ```bash
     xattr -dr com.apple.quarantine /Applications/FruitDesktop.app
     ```
4. 按提示授予权限（桌面 / 图片 / 日历 / 提醒事项 / 信息）。**不授权也能正常启动**，只是对应数据源会留空。
5. 启动后树会缓缓自转，拖动可换视角，滚轮缩放，单击果实启动应用。

> 退出请按 **⌘Q**，退出时会恢复系统菜单栏与 Dock。

</details>

---

## 使用说明

### 基本操作

| 操作 | 效果 |
|:---|:---|
| 拖动画面 | 旋转树的视角 |
| 滚轮 | 缩放远近 |
| 单击果实 | 启动对应应用 |
| 拖动地面文件 | 在桌面重新摆放 |
| ⌘1 / ⌘2 | 切换桌面图标 / 壁纸显示 |

### 权限说明

| 权限 | 用途 | 不授权的后果 |
|:---|:---|:---|
| 桌面文件夹 | 读取桌面文件与图片 | 树下不显示地面文件 |
| 图片 | 读取系统壁纸 | 背景退回纯色 |
| 日历 | 未来一周日程 | 不显示日程挂件 |
| 提醒事项 | 未完成待办 | 不显示待办 |
| 信息 | 短信 / iMessage | 果实上不显示未读角标 |

### 兼容性与已知限制

- 需要 **macOS 12.0 或更高版本**
- 当前为 ad-hoc 签名、**未公证**，首次打开需按上面第 3 步处理
- Beta 阶段，界面与功能仍会持续调整
- 关闭应用请用 **⌘Q**，直接删窗口会残留桌面覆盖层

---

## 从源码构建

### 环境要求

- macOS 12.0+
- Xcode 27.2 或兼容的 Xcode Command Line Tools
- 无需任何第三方依赖

### 编译运行

```bash
git clone https://github.com/MrRYH/FruitDesktop.git
cd FruitDesktop

./build.sh --test          # Release 编译 + 签名校验 + GUI 自测
open build/FruitDesktop.app
```

### 常用命令

```bash
./build.sh                  # Release 编译（通用二进制 arm64 + x86_64）
./build.sh --install        # 顺便安装到 ~/Applications
./build.sh --test           # 编译并跑 GUI 自测
./build.sh --archive        # 生成 .xcarchive 用于正式分发
./build.sh --swiftc         # 不用 Xcode，直接用 swiftc 编译
./build.sh --messages       # 探测系统真实消息源
```

### 录制 README 用的动图

```bash
./docs/shoot.sh             # 生成 docs/ 下的静态图与 GIF
```

---

## 项目结构

```
FruitDesktop/
├── main.swift              # 主程序：窗口、注入、系统同步
├── MessageHub.swift        # 信息 / 通知 / 日历 / 提醒事项采集
├── DesktopSync.swift       # 桌面文件与壁纸同步
├── MenuBarSync.swift       # 菜单栏状态同步
├── web/index.html          # 3D 场景渲染（Canvas + WebKit）
├── build.sh                # 构建脚本
└── docs/                   # README 素材与录制脚本
```

技术栈：**Swift + AppKit + WKWebView**。3D 树由 Canvas 手写渲染，没有用任何 3D 引擎。

---

## 参与贡献

欢迎提 Issue 和 PR。开发前请先读 [LICENSE](LICENSE)。

---

## 许可协议

个人使用与修改被允许。修改后的分发版本需保留署名并以相同协议提供源码。**禁止商业用途。**

详见 [LICENSE](LICENSE)。
