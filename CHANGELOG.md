# 更新日志 (Changelog)

本项目所有正式版本均在 [GitHub Releases](https://github.com/steamwood/video-downloader/releases) 保留完整便携压缩包与 Git Tag。

> **如何升级与回滚到旧版本？**
> - **仅主启动器快速回滚**：通过 `[U] -> [6]` 在线升级主启动器时，旧版会自动备份为同目录的 `downloader.ps1.bak`，可在 `[U] -> [7]` 还原（**注意**：`U -> 6 / 7` 仅覆盖或还原 `downloader.ps1`，不会同步更新/回滚宿主、WPF 窗口与浏览器扩展）。
> - **完整升级或回滚（`v1.6.x → v1.7.0` 推荐且必需方式）**：
>   - **Windows**：先退出当前任务与 WPF 窗口，从 [Releases 页面](https://github.com/steamwood/video-downloader/releases) 下载对应版本的 `yt-dlp-video-downloader-*.zip` **解压到新目录或整包替换程序文件**（保留你的 `launcher.json`、`yt-dlp.conf`、Cookie 与下载目录），按 **`B -> 1`** 重新编译并注册原生宿主，然后在浏览器中重载扩展。
>   - **Linux（Debian / Ubuntu）**：所有历史 `.deb` 均保留在 Releases 页面；安装新版执行 `sudo apt install ./video-downloader_1.7.0_all.deb`，降级回旧版执行 `sudo apt install --allow-downgrades ./video-downloader_1.6.3_all.deb`（个人配置 `~/.config/video-downloader/`、用户级独立内核与已下载视频均保留不受影响）。

---

## [v1.7.0] - 2026-12-29
- **架构模块化与零新增运行时保持**：
  - 将 Windows 主启动器、WPF 伴侣窗口、Chrome/Firefox 扩展共享源码与 Linux 核心逻辑拆分为清晰可维护的模块化源码，通过 `scripts/build.py` 确定性生成单文件 `downloader.ps1` / `gui_downloader.ps1` 与双端扩展（保留既有 PowerShell 5.1 兼容性、BAT 入口、单文件自更新边界及零新增运行时依赖）。
  - 统一 `.gitattributes` 跨平台换行契约，保证 Windows 检出与原生 Linux `git archive` 均严格通过 `scripts/build.py --check`。
- **更改下载目录安全迁移（VDJ2 核验日志与跨平台安全边界）**：
  - 修改下载目录（`[D]` 或 `[S] → [4]`）默认 `[1]` 仅更改保存位置（原文件不动）；`[2]` 预览固定快照并经用户显式输入 `y` 后按整组（视频/字幕/弹幕/原链快捷方式）迁移，`[3]` 支持手动选单个无原链旧文件，`[0]` 取消；未知或无关文件始终留在原处，冲突时整组统一 `(migrated_N)` 改名（Linux 同步更新 `.desktop` 的 `Name=`）绝不覆盖。
  - **Windows**：清源阶段整组目标句柄以 `FILE_SHARE_READ` 锁定（拒绝外部写入与移动/删除），并完成全族身份与完整 SHA-256 核验后才清理已核验原件；目标被改写或存在未清暂存时拒绝切换目录并如实报错。
  - **Linux**：因 POSIX 无法阻止同 UID 外部写入，采用显式确认的**安全复制保留原件**策略——仅清理已核验 `.part` 别名并复核全部目标完整 SHA-256，保留原目录文件供核对后自行整理，绝不虚报 `cleaned`。
- **WPF 队列 / 原始流保护与 Linux B 站鉴权回退修复**：
  - 修复 WPF 直压失败受 `RecoveryFiles` 保护的原始流在队列「重试 → 移出等待」期间被误删或被同名重试覆盖的问题（重试分配独立临时工作目录，清理旧目录仅移除未受保护的临时 cookie 与日志）。
  - 修复队列启动失败卡死、停止空对象与旧态残留等边界问题；修复 Linux `vd_media.parse_bili_nav_json` 在空响应/HTML/坏 JSON 回退时缺少 `inspect_cookie_auth` 的 `NameError`。
- **极简 UI 收尾整理（对齐 19 条界面原则）**：
  - 去除正常状态的彩色小标签（版本号、平台、多 P、待加入、队列摘要改为简明普通文本，仅异常/告警上色）；去除虚假在线绿点与未验活的「已登录」文案（WPF、Chrome/Firefox 扩展弹窗与 Linux Tk 均如实显示 Cookie 检测/同步状态；普通网页有任意 Cookie 不再判定登录，检测中不再提前宣称未登录）。
  - WinForms 批量工作台「单独选轨」改为**同窗口内嵌视图**，同时移除工作台内嵌 `MessageBox` 弹窗（Linux Tk 同步去嵌套警告弹窗），消除弹窗套弹窗；保留单行可选与明确按钮，不将破坏性动作绑整行。
  - 统一 WPF（12/13/14）与扩展弹窗（12/13/14）3 级字号，移除扩展主按钮悬停蓝色光晕，WPF 图标改用矢量路径；队列改用按任务 ID 原地复用控件以保持行身份、滚动位置与焦点，进度条严格反映真实 `0–100%`（去除 2% 虚显与无总时长假进度），探测条改用占位隐藏减少窗口跳动。

## [v1.6.3] - 2026-12-28
- **修复 Linux 中文视频标题被替换为 `_` 的问题（如 B 站视频变成 `_ [BV...].mp4`）**：
  - 将 `linux/yt-dlp.conf` 与默认配置中的 `--restrict-filenames`（该参数会移除全部非 ASCII/中日韩字符）替换为 `--windows-filenames` + `--trim-filenames 200`，完整保留中文/Unicode 标题并兼顾跨平台合法文件名。
  - 老用户升级后启动时自动迁移 `~/.config/video-downloader/yt-dlp.conf` 中的旧 `--restrict-filenames` 行（完整保留其他自定义配置）。
- **修复 Linux 桌面系统代理未自动生效与 YouTube `list=RD...` 无限混音电台链接问题**：
  - 升级 Linux `get_system_proxy()`：按「环境变量 → GNOME/XFCE `gsettings` (`org.gnome.system.proxy`) → KDE `kreadconfig6/5` (`kioslaverc`)」自动探测桌面系统代理，并显式透传给 `yt-dlp --proxy` 与 `curl -x`；同时扩展海外站网络重置/超时失败提示（含 YouTube、Pornhub 等）。
  - Windows 与 Linux 快捷模式 `[1]/[3]/[4]/[6]` 自动识别 YouTube 混音电台链接（`watch?v=...&list=RD...`），自动附加 `--no-playlist` 仅下载当前视频（需下载整张列表仍可选 `[2]` 可视化工作台）。
- **新增通用功能：更改下载目录时同步迁移之前已下载的文件（Windows + Linux 双端）**：
  - 在主界面 `[D]` 与 `[S] -> [4]` 修改下载目录时，若原目录存在已下载文件，自动统计数量与总大小并询问是否同步迁移（默认 `Y`）。
  - 支持跨盘/跨分区安全移动（先复制到目标临时文件 → 校验大小一致 → 原子落盘 → 再删源文件）、递归合并平台子目录、同名冲突绝不覆盖（自动加 `(migrated_N)` 后缀）、目标目录嵌套在原目录内安全防死循环，以及程序/系统/主目录/配置目录防误搬保护。

## [v1.6.2] - 2026-12-28
- **修复 Debian/Ubuntu 已装 `apt` 版 `yt-dlp` 时内核更新失败问题（无损独立可更新内核架构）**：
  - **独立内核固定优先，不被 `/usr/bin/yt-dlp` 抢占**：在 `linux/vd_common.py` 中统一 `BIN_DIR`（`~/.local/share/video-downloader/bin/yt-dlp`）固定路径解析，CLI、GUI（`--gui-job`）与 `native_host.py`（含 `ping` 返回 `ytdlpPath`/`ytdlpManaged`）共用同一入口；即便系统已通过 `apt` 安装 `/usr/bin/yt-dlp` 且 `/usr/bin` 在 `PATH` 中排在前面，下载器仍固定优先调用应用专有独立内核，绝不调用 `yt-dlp -U` 触发 apt 禁止自更新错误。
  - **官方上游资产 + `SHA2-256SUMS` 校验 + 原子替换 + 失败回滚**：`install_or_update_ytdlp` 锁定同一 Release Tag 下载官方 `SHA2-256SUMS` 清单，按架构依次尝试 `yt-dlp_linux`/`yt-dlp_linux_aarch64` 并支持回退官方通用独立脚本 `yt-dlp`（兼容 `/tmp` 挂载 `noexec` 或旧 glibc 环境），强制通过 SHA-256 哈希校验与 `--version` 试运行后才以 `os.replace` 原子替换；网络中断、校验不匹配或试运行失败均自动清理临时文件并完整保留原有独立内核。
  - **自动识别系统 `apt` 版并部署独立内核**：启动自检（及浏览器伴侣 `--gui-job` 首次任务）检测到当前仅存在通过 `dpkg`/`apt` 管理的 `yt-dlp` 且开启自动更新时，自动无损部署用户目录独立内核（不改动系统包、不需要 `sudo`）；关闭自动更新时尊重用户设置并在主界面/`--check`/`[U]` 菜单清晰标注当前来源。
  - **可选且受保护的 `apt` 版移除向导（默认无需移除）**：仅当检测到系统已装 `apt` 版 `yt-dlp` 时，在 `[U] 更新管理` 中提供 `[4]` 可选项——强制先部署独立内核，再执行无 `sudo` 只读模拟 `apt-get -s remove yt-dlp` 检查反依赖；若存在任何其他依赖包将直接阻止移除，绝不使用 `autoremove`、绝不绕过 `dpkg` 删除系统文件、绝不静默调用 `sudo`；无 `sudo` 权限用户直接给出温和提示并继续使用独立内核。
- **Linux / Windows 全套同步打包与降级渠道**：
  - 同步生成 `yt-dlp-video-downloader-v1.6.2.zip`、`video-downloader_1.6.2_all.deb`、双端扩展（版本号 `1.6.2`，保持正式扩展 ID 不变）与 `SHA256SUMS.txt`；Linux 支持通过 `sudo apt install --allow-downgrades ./video-downloader_1.6.1_all.deb` 无损降级回 `v1.6.1`。

## [v1.6.1] - 2026-12-27
- **Windows 字幕压制安全与输出保护**：
  - 全链路硬压/软封、后台边下边压流水线与超长视频双路拼接统一改为同目录临时文件输出 → `ffprobe` 视频流完整性校验 → 不覆盖原子落盘；同名成片冲突时停止覆盖并保留原片，多 P 场景下仅跳过冲突分 P 而不中断其余分 P。
  - 修复直压回退机制：MP4 无损重封失败时自动升级为 MKV 无损重封（兼容 VP9/AV1/Opus），仍失败则将原始流逐一移出 `%TEMP%` 至目标目录；目标目录不可写时保留状态为失败并在关闭窗口时保全未落盘原始流。
  - 硬件编码器失败回退改为单任务隔离，单条素材回退 CPU `libx264` 不再永久污染后续队列任务的 GPU 硬件加速缓存。
- **浏览器伴侣单实例队列与宿主生命周期加固**：
  - 统一使用 `Local\SteamwoodVideoDownloaderSingleInstance` Mutex 保护实例注册与窗口关闭流程，杜绝自动倒计时关闭临界点吞任务；新增进程启动时间严格校验防止 PID 复用误判，修复快捷启动与倒计时复点同链重载行为；B 站 BV 号判重改为大小写敏感（`-cin`）。
  - 扩展 `background.js` / `popup.js` 透传标签页 `cookieStoreId`（`storeId`），实现 Firefox 多账户容器与默认区 Cookie 隔离；YouTube 自动同步严格限定于 `youtube.com` 域。
- **兼容性、选轨语义与安全加固**：
  - 恢复 `aria2c` 严格 TLS 证书校验（`--check-certificate=true`），并在 Windows CLI 新增 `aria2c` 异常退出自动剥离参数回退 yt-dlp 原生 10M 分块续传。
  - 修复 PowerShell 5.1 与 PowerShell 7 剪贴板多行 Cookie 导入（`K -> 3`）及自定义选 P 范围边界/溢出校验；统一混流视频叠加显式独立音轨的合并语义，补齐混流纯音频提取（`-x`）与批量选轨弹窗 `BitrateText`。
  - 全平台统一 `--print-to-file` 空值安全模板（`after_move:[%(filepath|null)j,%(webpage_url|null)j]`）、系统 `socks=` 代理识别与 `--all-proxy` 参数注入防护、`curl.exe` 协议白名单（`-q --proto`）、快捷键 `O`/`C` 含空格路径加引号、`Invoke-ExeFirstLine` 超时保护与注册表卸载归属安全保护。
- **Linux `.deb` 同步更新至 `video-downloader_1.6.1_all.deb`**：
  - 同步上述空值输出模板、代理参数安全检查、扩展 `storeId` 隔离与权限/进程组隔离加固；提供通过旧版 `.deb` 执行 `apt install --allow-downgrades` 的完整回滚渠道。
- **说明与已知边界**：
  - **全套同步升级提醒**：从 `v1.6.0` 升级至 `v1.6.1` 请替换完整程序包（不要仅覆盖 `downloader.ps1`），Windows 在主界面执行 `B -> 1` 重编并注册宿主后重载双端浏览器扩展。
  - **字幕翻译口径说明**：终端工作台及未触发 HTTP 429 时的 YouTube 字幕默认拉取 YouTube 平台自带自动翻译（`&tlang=`），其口语/俚语逐词生硬属平台侧限制；仅 Windows 伴侣窗口遇 HTTP 429 时启用本地连句备用译制（来源标注与可选强制连句/自定义 LLM 意译已排入后续版本规划）。
  - **实测范围**：本版已完成 Windows 11（PowerShell 5.1/7、RTX 5080 NVENC/CPU、Chrome/Firefox 隔离与本机亲测）全面回归验证；Linux `.deb` 已通过构建与校验（实机安装与真实登录账号/自然 429 限流如遇异常可按上述回滚渠道随时退回 `v1.6.0`）。

## [v1.6.0] - 2026-12-26
- **新增全浏览器 Manifest V3 伴侣插件（`chrome-extension/` 适配 Chrome / Edge / Brave / Chromium，`firefox-extension/` 适配 Firefox）**：
  - **零悬浮窗、纯原生图标融入**：移除突兀文字标签，为 **YouTube**（36×36 细线圆标）与 **B 站**（覆盖普通投稿页、列表页及带「一起看」的新版番剧/影视播放器 `.player-left-components .toolbar > .toolbar-left`，自动采样相邻图标色彩、基线与 28/36 px 尺寸）量身定制原生风格图标；同时提供亮/暗自适应弹窗与全站右键菜单，并具备完整的扩展热刷新容错防红标机制。
  - **零延迟原生 C# Native Messaging 宿主（`native_host.cs` -> 本地自动编译 `native_host.exe`）**：彻底省去每次点击拉起 PowerShell + 现场编译的 1.2 秒开销，**窗口已开时追加任务/切页/置顶低至 ~77–80 ms（提速 16 倍）**；支持免管理员一键注册 Chrome / Edge / Brave / Chromium 与 Firefox（自动生成专属 `allowed_extensions` 清单）。
  - **当前站点登录态 Cookie 自动同步回写**：触发下载时自动提取当前站点有效登录 Cookie 并原子更新到主目录（`bilibili_cookies.txt` / `youtube_cookies.txt`），未登录或游客页面绝不覆盖已有会员 Cookie。
- **新增谷歌 Material Design 3 极简独立下载窗口（Windows `gui_downloader.ps1` / Linux `--gui-job`）**：
  - **亮/暗主题自动联动 + 单实例独立队列**：自动同步当前网页与系统深浅色并支持顶栏一键切换；单实例架构——同链接自动置顶，下载/压制中点新视频绝不打断原任务，自动展示「下载与处理队列」支持排队、逐项急停、移除与重试；全部完成后 3 秒倒计时自动关闭（传统命令行启动器完全不变）。
  - **对称音视频选择与多 P 分级降级**：显式支持「仅下载纯视频（无声）」「仅下载音频 MP3」及双空防呆校验；多 P 选集下若 P2 原生最高分辨率低于 P1 所选画质，自动按清晰度上限级联降级而不报 `Requested format is not available`。
  - **GPU 一步直压 + 默认主中副英（或日）+ 实时压制进度条**：硬压删原片模式自动跳过中间 MP4 封装，直接拉取原始视频轨 + 原始音轨 + 字幕单次 GPU 硬件压制出成片；双语字幕默认精准选择**主中副英（或原声/官方日语）**；FFmpeg 压制全程显示实时百分比进度条、已压制/总时长、编码器、倍速与剩余时间。
  - **YouTube 字幕 `HTTP 429` 自动破壁（上下文连句翻译）**：B 站零耗时直取探测内嵌字幕；YouTube 直连签名 URL 且跳过 `m3u8_native` 列表；若机翻主字幕触发 `HTTP 429`，自动拉取原声底轨（双语模式直接复用副字幕），对无标点 ASR 碎片按语境停顿合并成完整短句后 4 线程并发译制，并同步锁定中英/中日双语时间轴（实测 40 分钟全集仅 ~5 秒完成、零 429）。
  - **B 站 PCDN 抗断流与 `aria2c` 进度修复**：修复 `aria2c` `\r` 刷新导致进度条停在 `0%` 的问题；增加 `--check-certificate=false`、低速重连阈值与 `aria2c` 失败自动回退原生 OpenSSL 续传机制。
- **Linux `.deb` 同步升级至 `video-downloader_1.6.0_all.deb`**：内置 `chrome-extension/` 与 `firefox-extension/`，自动安装 Chrome / Chromium / Edge / Brave / Firefox 系统级 Native Messaging 清单，新增 Linux `[B] 浏览器插件` 管理菜单及 `--gui-job` 亮/暗极简窗口。

## [v1.5.0] - 2026-12-25
- **重构双语字幕为「统一时间轴标准双语 ASS」零重叠工作流**：
  - 摒弃旧版双独立 Layer + 固定行距方案，改用 $O((N+M)\log(N+M))$ 时间轴扫描线算法，先对单轨去重消重叠，再将主/副两轨动态融合为单一 `Layer 0` 时间轴的标准 ASS v4+ 双语文件（同框内用 `{\rSubSecondary}` 切换副语言样式，并自动合并短间隙防闪烁）。
  - 无论中/英文换行 2 行、3 行还是 4 行，均由 `libass` 在同一布局框内自动向上推排，**从原理上彻底杜绝双语重叠**；同时兼容硬压、超长视频双路分段切分与 MKV 软封装/外挂 `.ass`。
- **秒开主界面 + 后台无感异步更新/验活引擎**：
  - 启动时不再阻塞等待联网检查更新与 B 站验活，**秒开直接进入粘贴链接界面**；同时在后台轻量 Runspace 线程中静默并行完成 `yt-dlp` / `Deno` / `FFmpeg` / `aria2c` / 启动器版本检测与 B 站账号验活（总流量 < 5 KB，下载视频期间完全零干扰、不锁文件）。
  - 仅在用户主动预约更新或上次后台已发现 `yt-dlp` 新版时才在下次启动前安全升级。
- **新增 `aria2c` 周期更新检测与预约管理**：纳入每月后台静默检测（`[U] 更新管理` 支持 `[4]` 预约下次启动更新或一键安装、`[5]` 一次性手动检测 Deno / FFmpeg / aria2c 全部组件）。
- **新增全链路「纯视频模式（无音频）」（v1.5.0 热修）**：单视频快捷菜单 `[6]`、批量快捷菜单 `[6]`、单视频工作台「仅选纯视频(无声)」、批量工作台预设与逐条选轨弹窗全线支持；DASH 站直下纯视频轨省流量，混合流站点自动无损剥离音轨（`ffmpeg -c:v copy -an`），并兼容无声原片直接压制字幕。
- **深度审计与稳定性修复（v1.5.0 热修）**：升级为语义版本号比较（`Test-RemoteVersionNewer`，避免本地新版误报旧版为更新）、修复批量工作台仅勾 1 个视频时 `SubEnabled` 的 PowerShell 5.1 单元素 `.Count` 解包隐患、修复多 P 纯视频模式回退规则与无声原片字幕压制参数；**彻底修复全新 Windows 电脑首次部署 100% 后报“校验未通过”的致命缺陷**（将临时文件名 `yt-dlp.exe.new` 改为可执行 `_tmp_yt-dlp.exe`，全面改用 `Invoke-ExeFirstLine` 消除 PowerShell 5.1 管道 `Select-Object -First 1` 导致的 `ExitCode=-1`，并让 `curl.exe` 自动跟随 Windows 系统代理）。
- **新增 Linux 完整版与 Debian `.deb` 安装包（`video-downloader_1.5.0_all.deb`）**：纯 Python 3 零第三方依赖，支持 Debian / Ubuntu / Mint / Kali（x86_64 & ARM64 `Architecture: all`），具备秒开后台异步检测、纯视频无声模式、按站点智能分流、零重叠双语 ASS 合并、NVIDIA NVENC / Intel-AMD VAAPI 硬件加速、Tkinter 图形工作台 + SSH 终端双模及 `.desktop` 原链快捷方式。

## [v1.4.2] - 2026-12-25
- **按站点智能下载引擎分流（解决 YouTube 走 `aria2c` 触发反爬限速变慢问题）**：实测发现 Google `googlevideo.com` CDN 会对 `aria2c` 的并发 `HTTP Range:` 请求触发每连接 ~50 KiB/s 硬限速（实测慢至 `187–454 KiB/s`），而同节点下 `yt-dlp` 原生 + `10M` 分块可稳跑 **`20–25 MiB/s`**。现已改为自动智能分流：
  - **YouTube**：自动走 `yt-dlp` 原生引擎 + `--http-chunk-size 10M`（规避 `aria2c` 反爬限速，拉满带宽）；
  - **Bilibili**：自动走 `aria2c` 4 线程加速（实测稳跑 25 MiB/s，防风控）；
  - **其它直链站（Douyin / X / Vimeo 等）**：自动走 `aria2c` 8 线程加速（双路并发池降为 4 线程，SOCKS 代理自动回退原生 10M）。

## [v1.4.1] - 2026-12-25
- **修复启用字幕压制时跳过压制且未生成 `.url` 原链的严重 Bug**：修复 PowerShell 5.1 对单元素数组自动解包导致 `Read-DownloadedEntries` 单条结果 `.Count` 为 `$null` 的缺陷，覆盖单视频工作台与批量工作台双链路，确保下载完成后可靠触发字幕压制并生成同名 `.url` 网页快捷方式。
- **全量排查同类单元素解包隐患**：同步加固 `Get-AvailableSubtitleTracks`（单条字幕视频）、`Get-AvailableEncoders`（纯 CPU 无独显电脑）、`Parse-RangeExpression`（单集范围输入）与单扩展名弹幕过滤处的 `@(...)` 数组包装，并新增文件未定位时的显式警告与 `.url` 兜底写入。

## [v1.4.0] - 2026-12-25
- **集成 `aria2c` 多线程下载加速引擎**：默认针对 `http/https` 直链流启用官方 `aria2c` 8 线程分段并发下载（YouTube 等海外直链实测稳定提速至 10+ MiB/s，彻底告别单连接波动）；B 站及双路并发下载池内自动降为 4 线程防风控；检测到 SOCKS 代理时自动无缝回退，避免不兼容报错。
- **全局 10M HTTP 分块防限速**：所有原生 `yt-dlp` 下载自动启用 `--http-chunk-size 10M`，缓解 YouTube 对长连接单范围请求的渐进式限速。
- **开箱自动部署与管理**：首次运行自动随核心组件一并拉取约 2.4 MB 官方 `aria2c.exe`；旧版老用户升级后启动也会静默自动补齐；在 `[S] 归档与加速` 可随时一键开关，在 `[U] 更新管理` 可一键安装或更新。
- **进度条与急停全链路打通**：实时解析 `aria2c` `\r` 动态输出，单任务与双路并发池均呈现统一彩色中文进度条（含实时连接数 `(8连)` 与均速完成态）；修复中英文混排显示宽度计算，彻底消除进度条右侧残影/多余竖线；急停清理同步覆盖 `.aria2` 断点控制文件（选 `n` 可完整保留以便续传）。

## [v1.3.2] - 2026-12-25
- **版本号展示**：在启动器窗口标题、主界面顶栏与 `[U] 更新管理` 中清晰展示当前启动器版本号。
- **启动器在线自更新与一键回滚**：在 `[U] 更新管理` 中新增 `[5]` 在线拉取 GitHub 最新版启动器（先做 PowerShell AST 语法校验再替换，自动留存 `downloader.ps1.bak`）及 `[6]` 一键回滚旧版。
- **版本日志**：新增 `CHANGELOG.md` 集中记录各版本变更与回滚指引。

## [v1.3.1] - 2026-12-25
- **修复 YouTube 慢速分片误选**：全局启用 `-S res,fps,proto:https`，并在可视化工作台与单条选轨列表中同分辨率强制优先排列 `https` 直链流，为 `m3u8` 轨道标注 `[HLS分片·较慢]`，避免被 YouTube 虚高峰值码率误导选入 400+ 分片慢速源。
- **全局 8 线程分片并发**：默认开启 `--concurrent-fragments 8`（双路并发池内自动降为单路 4 线程防风控），显著提升 HLS 分片站下载速度。
- **细节修复**：修复批量工作台单条选轨弹窗的原始编码与协议悬停提示。

## [v1.3.0] - 2026-12-25
- **全链路「急停 + 安全取消」**：在链接解析、单视频下载、多 P、批量队列、双路并发下载池、后台边下边压流水线、超长视频双路分段硬压等任意阶段，随时按 **`Esc`** 或 **`Ctrl+C`** 即可毫秒级急停并返回主界面（不关闭窗口）。
- **零僵尸进程终止**：通过 `taskkill /F /T` 完整终止关联子进程树，瞬间释放网络带宽、GPU 与磁盘锁。
- **智能善后与断点可选**：压制急停自动清理损坏半成品并保留原片与 `.url` 原链；下载急停精准扫描本次会话半成品（`.part`/`.ytdl`/未合并临时流），支持一键清理或选 `n` 保留断点续传。

## [v1.2.0] - 2026-12-25
- **全局按平台自动建立子目录归档（默认开启）**：自动按来源平台分目录存放（`Bilibili` / `YouTube` / `Douyin` / `X_Twitter` / `TikTok` / `Niconico` / `Vimeo` 等）。
- **双保险附带原始视频地址**：每个下载/压制视频旁自动生成无 BOM 同名 `.url` 网页快捷方式（双击直达原视频网页）；同时将原链接永久嵌入 MP4/MKV 自身元数据（含双路分段拼接后完整继承）。
- **新增 `[S] 归档与原链` 菜单**：主界面随时一键开关分目录与 `.url` 快捷方式。

## [v1.1.0] - 2026-12-25
- **批量可视化工作台全面升级**：支持在 Tab 1 双击或点击按钮**逐条精准挑选具体视频轨与音轨**；Tab 2 拆分为独立的分辨率上限、视频编码偏好、音频编码偏好、封装格式与可编辑 `-f` 规则面板。
- **双路并发与单路进度条重构**：引入 `yt-dlp` 原生 `postprocess:` 模板与单调分阶段进度映射（视频 → 音轨 → 合并 → 写封面 → 进程退出变绿 100%），并改用行内清除重绘消除残影堆叠。

## [v1.0.0] - 2026-12-25
- 首个公开便携版发布：零配置自动部署（`yt-dlp` / `Deno` / `FFmpeg`）、一体化可视化下载工作台（画质/编码/多 P/双语字幕压制）、账号 Cookie 验活与 Firefox 直读、全硬件自动适配（NVIDIA 双/单 NVENC、Intel QSV、AMD AMF、CPU 兜底）、高 DPI/小屏自适应、超长视频双路分段压制与批量边下边压流水线、首次启动新手引导与 `[H]` 帮助体检中心。
