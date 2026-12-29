# 视频下载器 Linux 版（Debian / Ubuntu `.deb` 安装包指南）

本目录提供 **Linux 启动器及浏览器伴侣**（纯 Python 3 零第三方 pip 依赖，跨架构 `Architecture: all`，支持 x86_64 与 ARM64 / 树莓派），并附带标准 Debian `.deb` 安装包构建器（自动注册 **Chrome / Chromium / Edge / Brave / Firefox** Native Messaging 本地宿主并内置双端浏览器插件）。

---

## 一、一键安装（Debian 11/12/13 · Ubuntu 20.04/22.04/24.04 · Mint · Kali）

从 [GitHub Releases](https://github.com/steamwood/video-downloader/releases/latest) 下载 `video-downloader_1.7.0_all.deb` 后执行：

```bash
sudo apt update
sudo apt install ./video-downloader_1.7.0_all.deb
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
- **首次运行与独立可更新内核（与系统 `apt` 版 `yt-dlp` 无损共存）**：
  - 即使系统已通过 `apt` 安装 `/usr/bin/yt-dlp`（通常版本滞后且禁止 `-U` 自更新），本程序也会从 GitHub 官方源拉取带 **`SHA2-256SUMS` 校验**的独立最新版 `yt-dlp` 并原子替换到 `~/.local/share/video-downloader/bin/yt-dlp`（支持试运行失败自动回退官方独立脚本、网络或哈希校验失败自动回滚保留旧版，全程无需 `sudo`）。
  - CLI、GUI（`--gui-job`）与浏览器宿主（`native_host.py`）固定优先调用独立内核，不会被 `PATH` 中的 `/usr/bin/yt-dlp` 抢占。
  - 一般**无需卸载**系统 `apt` 版 `yt-dlp`；如确有需要，可在主界面 `[U] 更新管理 -> [4]` 先执行只读模拟 `apt-get -s remove yt-dlp` 检查反依赖（存在其他依赖包时自动阻止，不使用 `autoremove`，不静默 `sudo`），确认无影响后再由用户手动授权移除。

---

### 从源码运行本分支

在仓库根目录运行 `python3 linux/video_downloader.py --check`。请保留 `linux/vd_common.py` 与两个入口脚本的相对位置。首次使用浏览器伴侣前先运行终端版完成依赖初始化，再按 `B → 1` 注册用户清单。若源码来自不保留执行权限的压缩包，先执行 `chmod +x linux/native_host.py`。扩展在仓库根目录的 `chrome-extension/` 与 `firefox-extension/`。

- 浏览器入口需要 Tk 和有效的 DISPLAY（含 XWayland）。不同链接分别开窗，重复的交互请求会尝试聚焦最近一个相同视频窗口（可选 xdotool）。Linux 极简窗口提供四种快捷模式，多 P 和字幕请用终端菜单 2。SSH 无桌面可用终端选轨。
- 带 URL 的命令仍需选模式。成功或主动选 0 返回 0，下载失败或批量部分失败返回 1，非法链接或模式返回 2，中断返回 130。批量不会在第一项下载失败时立即结束。
- 无声版会给标题加 `[VideoOnly]`。默认文件名因此分开，手写模板请保留 `%(title)s`。输出文件名若仍然相同，处理前请改目录。新字幕成片遇到同名文件会停止并保留原片。
- 关闭自动更新会停用后台版本检查。安装缺失的核心组件、手动更新和使用已存凭证的 B 站登录验证是独立操作。
- 浏览器临时任务与 Cookie 使用 `$XDG_RUNTIME_DIR/video-downloader-ipc/`，未定义时放在配置目录下。长效 Cookie 和代理配置仍是本地明文。停用不需要的扩展，分享文件前留意原链中的查询参数。

## 三、核心特性一览

| 功能 | 说明 |
| --- | --- |
| **秒开 + 后台异步更新/验活** | 零等待启动，启用自动更新后，后台守护线程静默检查 `yt-dlp` / `Deno` / `aria2c` / 启动器更新及 B 站登录态 |
| **全链路纯视频模式（无音频）** | 快捷菜单 `[6]`、批量 `[6]`、工作台「一键纯视频(无声)」；DASH 站直下纯视频轨，混合流自动无损 `ffmpeg -c:v copy -an` 剥离音轨 |
| **按站点智能引擎分流** | YouTube 自动走 `yt-dlp` 原生 `10M` 分块规避 `aria2c` 限速；B 站自动 `aria2c` 4 线程；其它直链站 8 线程；SOCKS 代理自动回退 |
| **统一时间轴零重叠双语字幕** | $O((N+M)\log(N+M))$ 扫描线算法融合为单一 `Layer 0` 标准 ASS v4+，多行换行绝不重叠，自动匹配 Linux 中文字体 |
| **Linux 硬件 GPU 自动加速** | 自动探测 NVIDIA `NVENC`、Intel/AMD `VAAPI` (`/dev/dri/renderD128`)，不可用时无缝回退 CPU `libx264` |
| **图形工作台 + SSH 终端双模** | 桌面环境自动弹出 Tkinter 可视化工作台；无桌面的 SSH 服务器自动降级为完整终端交互选轨 |
| **急停与原链留存** | 随时 `Esc` / `Ctrl+C` 尝试停止下载进程组。交互终端可核对清单后清理，默认保留分片；自动按平台分子目录并生成 `.desktop` 网页原链快捷方式 + MP4/MKV 元数据 |
| **Chrome / Chromium / Edge / Brave / Firefox 伴侣插件（`v1.6.0`）** | `.deb` 安装时已自动写入 Chrome / Chromium / Edge / Brave 与 Firefox (`/usr/lib/mozilla/native-messaging-hosts/`) 宿主清单（也可在主界面按 `[B]` 一键写入用户级清单）；Chromium 系加载 `/usr/share/video-downloader/chrome-extension`，Firefox 载入 `/usr/share/video-downloader/firefox-extension/manifest.json` 即可在视频页一键唤起亮暗联动极简窗口并自动同步登录态 Cookie（权限 `600`） |

---

## 四、目录规范与卸载

- 配置文件与 Cookie：`~/.config/video-downloader/`（导入的 Cookie 自动设 `chmod 600` 保护隐私）
- 自动管理的最新二进制：`~/.local/share/video-downloader/bin/`
- 默认下载目录为 `~/Videos/VideoDownloader/`。按 `[D]` 或 `[S] → [4]` 修改：默认 `[1]` 只改保存位置（原文件留在原处）；`[2]` 预览并输入 `y` 安全复制历史下载到新目录（校验通过后保留原目录文件，请核对无误后自行整理原目录，未知文件不参与）；`[3]` 手动选单个无原链旧文件；`[0]` 取消。
- **卸载软件包**（不会删除你的下载视频与个人配置）：
  ```bash
  sudo apt remove video-downloader
  ```
- **回滚降级到上一版本**（所有历史 `.deb` 均保留在 Releases 页面，个人配置 `~/.config/video-downloader/`、`chmod 600` Cookie、用户目录独立内核 `~/.local/share/video-downloader/bin/yt-dlp` 与已下载视频均不受影响）：
  ```bash
  sudo apt install --allow-downgrades ./video-downloader_1.6.3_all.deb
  ```
  > 若曾通过源码运行并执行过用户级 `B → 1`，请检查 `~/.config/*/NativeMessagingHosts/com.steamwood.videodownloader.json` 与 `~/.mozilla/native-messaging-hosts/com.steamwood.videodownloader.json` 是否覆盖了系统级清单。

---

## 五、自行重新构建 `.deb` 包

在仓库根目录执行（不依赖 `dpkg-deb`，Linux 与 Windows 均可一键构建并自动校验 MD5/权限/换行符）：

```bash
python3 linux/build_deb.py
```


设置 `SOURCE_DATE_EPOCH` 可在相同构建环境中固定包时间戳。构建器只包含明确列出的扩展资源，增加资源时请同步更新 `extension_files`。测试命令见仓库根目录的 `AUDIT.md`。
