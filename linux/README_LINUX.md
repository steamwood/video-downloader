# 视频下载器 Linux 版（Debian / Ubuntu `.deb` 安装包指南）

本目录提供与 Windows `v1.6.0` 核心功能对齐的 **Linux 完整版**（纯 Python 3 零第三方 pip 依赖，跨架构 `Architecture: all`，支持 x86_64 与 ARM64 / 树莓派），并附带标准 Debian `.deb` 安装包构建器（自动注册 **Chrome / Chromium / Edge / Brave / Firefox** Native Messaging 本地宿主并内置双端浏览器插件）。

---

## 一、一键安装（Debian 11/12/13 · Ubuntu 20.04/22.04/24.04 · Mint · Kali）

从 [GitHub Releases](https://github.com/steamwood/video-downloader/releases/latest) 下载 `video-downloader_1.6.0_all.deb` 后执行：

```bash
sudo apt update
sudo apt install ./video-downloader_1.6.0_all.deb
```

> 使用 `sudo apt install ./xxx.deb`（而非裸 `dpkg -i`）会自动安装所需依赖（`python3`、`ffmpeg`、`curl`）以及推荐组件（`aria2` 多线程引擎、`python3-tk` 图形工作台、`fonts-noto-cjk` 中文字体、`xdg-utils`）。

### 可选剪贴板自动识别工具
- **X11 桌面**：`sudo apt install xclip`
- **Wayland 桌面**：`sudo apt install wl-clipboard`

---

## 二、启动与常用命令

- **图形菜单**：安装后自动在系统应用菜单注册 **「视频下载器」**（带 256×256 图标）。
- **终端启动**：
  ```bash
  video-downloader                       # 打开交互式主界面（秒开 + 后台异步更新/验活）
  video-downloader "https://youtu.be/..." # 直接传入链接进入下载模式选择
  video-downloader --check               # 查看本机 GPU 加速（NVENC/VAAPI）、字体与组件诊断
  video-downloader --version             # 查看版本
  ```
- **首次运行**：会自动从 GitHub 官方源下载最新版 `yt-dlp` 到 `~/.local/share/video-downloader/bin/yt-dlp`（彻底避开 Debian/Ubuntu 仓库里陈旧的 `yt-dlp` 导致解析失败的问题）。

---

## 三、核心特性一览

| 功能 | 说明 |
| --- | --- |
| **秒开 + 后台异步更新/验活** | 零等待启动，后台守护线程静默检查 `yt-dlp` / `Deno` / `aria2c` / 启动器更新及 B 站登录态 |
| **全链路纯视频模式（无音频）** | 快捷菜单 `[6]`、批量 `[6]`、工作台「一键纯视频(无声)」；DASH 站直下纯视频轨，混合流自动无损 `ffmpeg -c:v copy -an` 剥离音轨 |
| **按站点智能引擎分流** | YouTube 自动走 `yt-dlp` 原生 `10M` 分块规避 `aria2c` 限速；B 站自动 `aria2c` 4 线程；其它直链站 8 线程；SOCKS 代理自动回退 |
| **统一时间轴零重叠双语字幕** | $O((N+M)\log(N+M))$ 扫描线算法融合为单一 `Layer 0` 标准 ASS v4+，多行换行绝不重叠，自动匹配 Linux 中文字体 |
| **Linux 硬件 GPU 自动加速** | 自动探测 NVIDIA `NVENC`、Intel/AMD `VAAPI` (`/dev/dri/renderD128`)，不可用时无缝回退 CPU `libx264` |
| **图形工作台 + SSH 终端双模** | 桌面环境自动弹出 Tkinter 可视化工作台；无桌面的 SSH 服务器自动降级为完整终端交互选轨 |
| **急停与原链留存** | 随时 `Esc` / `Ctrl+C` 整进程组毫秒级急停 + 清理半成品；自动按平台分子目录并生成 `.desktop` 网页原链快捷方式 + MP4/MKV 元数据 |
| **Chrome / Chromium / Edge / Brave / Firefox 伴侣插件（`v1.6.0`）** | `.deb` 安装时已自动写入 Chrome / Chromium / Edge / Brave 与 Firefox (`/usr/lib/mozilla/native-messaging-hosts/`) 宿主清单（也可在主界面按 `[B]` 一键写入用户级清单）；Chromium 系加载 `/usr/share/video-downloader/chrome-extension`，Firefox 载入 `/usr/share/video-downloader/firefox-extension/manifest.json` 即可在视频页一键唤起亮暗联动极简窗口并自动同步登录态 Cookie（权限 `600`） |

---

## 四、目录规范与卸载

- 配置文件与 Cookie：`~/.config/video-downloader/`（导入的 Cookie 自动设 `chmod 600` 保护隐私）
- 自动管理的最新二进制：`~/.local/share/video-downloader/bin/`
- 默认下载目录：`~/Videos/VideoDownloader/`（可在主界面按 `[D]` 修改）
- **卸载软件包**（不会删除你的下载视频与个人配置）：
  ```bash
  sudo apt remove video-downloader
  ```

---

## 五、自行重新构建 `.deb` 包

在仓库根目录执行（不依赖 `dpkg-deb`，Linux 与 Windows 均可一键构建并自动校验 MD5/权限/换行符）：

```bash
python3 linux/build_deb.py
```
