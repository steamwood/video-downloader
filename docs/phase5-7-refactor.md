# Phase 5–7 下载流程、媒体参数与字幕/转码模块收口

起点 `9b98da22db280721301750cd14c3c48a700b9ab7`（Phase 1–4 干净基线），分支 `refactor/v17-phase0`。本轮在零新增运行时依赖、不改已验收 VDJ2 迁移模块、不改默认字幕翻译算法与 429 ASR 句级兜底逻辑、保留极简 UI（`8bb263a`）及全部多P/番剧/B站 PCDN TLS 回退/原链/字幕弹幕/纯视频音频/不覆盖成片契约的前提下，完成 Phase 5–7 结构收口与隔离回归验证。

---

## 本轮提交

| 阶段 | 提交 | 内容 |
|---|---|---|
| Phase 5 | `2af203d` | 新增 `src/windows/shared/15_download_policy.ps1`（`New-YtDlpCoreArgs`），将 CLI `New-YtDlpContext` 与 WPF `Build-YtDlpBaseArgs` 重复的 yt-dlp 传输参数、手动/系统代理校验、按站 aria2c 分流（YouTube 强制原生 10M 分块、B 站 4 线程、其他 8 线程、`--check-certificate=true`、SOCKS/异常代理及 PCDN `forceNative` 安全回退）收口为唯一实现；并将 `Get-VideoDimensions` 抽至 `src/windows/shared/20_process_media.ps1` 供 CLI/WPF 共用 |
| Phase 6 | `4490e5a` | 将 Windows 三个超大混合文件按职责拆分：`60_download_engine.ps1` → `60_download_runner.ps1`（771 行）+ `62_subtitle_burn.ps1`（374 行）；`65_burn_pipeline.ps1` → `64_burn_pipeline.ps1`（411 行）+ `66_studio_download.ps1`（360 行）+ `68_batch_studio.ps1`（1086 行）；`30_probe_queue.ps1` → `30_draft_probe.ps1`（245 行）+ `34_queue_download.ps1`（509 行）+ `38_subtitles_burn.ps1`（508 行，完整保留 YouTube 429 ASR 句级双语兜底与直压救援）。同步 `scripts/build.py` 清单，根脚本 171 / 83 个顶层函数 0 重名 |
| Phase 7 | `d223175` | 从 `linux/video_downloader.py`（2703 行 → 2109 行，相对原 4577 行累计剥离 54%）抽离 2 个纯标准库执行模块：`linux/vd_download.py`（429 行：取消守卫、进程组清理、yt-dlp 上下文路由、带进度执行、断点清理、JSON 探测、`.desktop` 快捷方式）与 `linux/vd_transcode.py`（279 行：GPU/CPU 编码器探测、轨道探测、无损剥离音轨、字幕拉取与软/硬双语字幕压制），采用极简 `_h()` 宿主绑定桥保证所有既有单测 `patch` 透明兼容；同步更新 `linux/build_deb.py` 与 `tests/phase0/package_probe.py` 打包清单 |
| 回归测试 | `218530c` | 新增跨端隔离测试 `tests/test_phase5_7_flows.py`，覆盖 Windows 共享下载策略/PCDN `forceNative`/SOCKS 回退/批量格式规则/软硬双语字幕压制与不覆盖原片保护/YouTube 429 ASR 句级双语兜底触发，以及 Linux `vd_download` + `vd_transcode` 路由/临时 Cookie 清理/无损去音轨/软封 MKV 双语不覆盖校验 |
| 文档 | 本文档提交 | 记录 Phase 5–7 模块边界、实测数据、未验证项、回滚与 Phase 8 交接边界 |

---

## 模块边界（收口后总览）

### Windows（`src/windows/` → `scripts/build.py` 生成独立 `downloader.ps1` / `gui_downloader.ps1`）
- `src/windows/shared/`：`10_network_paths.ps1`、`15_download_policy.ps1`、`20_process_media.ps1`、`30_subtitles_ass.ps1`
- `src/windows/downloader/`：`00_env_state` → `10_utils` → `20_updater` → `30_cookies` → `40_formats` → `50_winforms_ui` → `60_download_runner` → `62_subtitle_burn` → `64_burn_pipeline` → `66_studio_download` → `68_batch_studio` → `70_menus_tools` → `80_migration`（VDJ2 未改动）→ `90_menus_main`
- `src/windows/gui/`：`00_header_env` → `05_gui_helpers` → `10_xaml_ui` → `20_theme_tracks` → `30_draft_probe` → `34_queue_download` → `38_subtitles_burn` → `40_ipc_loop_events`

### Linux（7 个纯标准库辅助模块 + 入口 `video_downloader.py`）
- `vd_common.py`（172 行）、`vd_console.py`（107 行）、`vd_media.py`（307 行）、`vd_subtitles.py`（204 行）、`vd_migration.py`（1435 行，VDJ2 未改动）、`vd_download.py`（429 行）、`vd_transcode.py`（279 行）、`video_downloader.py`（2109 行）。
- DEB 打包产出 40 个文件，全部 7 个 `vd_*.py` 均写入 `/usr/share/video-downloader/` 并经 LF 与 `DEBIAN/md5sums` 逐一校验。

---

## 本机实测结果（Windows 11 build 26300 / Python 3.14.3 / PS 5.1 / Node v24.15.0，全隔离目录）

未触碰 本机日常安装目录、主仓库目录、原极简树 `8bb263a` 或任何真实用户配置/Cookie/下载目录。

| 验证项目 | 结果 | 关键数据 / 证据 |
|---|---|---|
| `scripts/build.py --check` | **PASS** | `downloader.ps1` 467,632 B (`4aea7ac65036`)、`gui_downloader.ps1` 233,918 B (`4d0962608488`)、双扩展各 10 文件同步 |
| `tests/test_phase5_7_flows.py` | **3/3 OK** | Windows 策略/PCDN `forceNative`/SOCKS 回退/批量规则/软 MKV + 硬 MP4 双语压制/不覆盖守卫/429 ASR 兜底触发；Linux 上下文/Cookie 清理/去音轨/软封双语不覆盖 |
| `tests/phase0/replay.py --ref HEAD --tools ... --desktop --runs 3` | **PASS** | 证据目录 `tests/phase0/artifacts/20261229-171420-574329/`： |
| ├ `package_probe.measure()` | **PASS** | `downloader.ps1` 467,632 B (`4aea7ac65036...`)；Windows ZIP 模型 390,397 B (`1187d40b3853...`)；Linux `.deb` 223,536 B（40 文件含 7 个 `vd_*.py`，`15db9a6531c4...`） |
| ├ `tests/phase0/linux_rules.py` | **26/26 OK** | |
| ├ `tests/extensions.test.js` + `tests/phase0/extensions.test.js` | **6/6 + 5/5 PASS** | 双扩展共享文件一致性、最小 UI 守卫与 Cookie 边界 |
| ├ `windows_rules.ps1` + `tests/windows.ps1` + `native_host.{exe,ps1}` | **PASS** | PS 5.1 全过；`csc.exe` 现编宿主帧校验全过 |
| ├ 真实 `启动下载器.bat` 计时 + 环回下载 (`mode 1` / `mode 6`) | **PASS** | 3 次冷启动到 `[Q]`：`[2704, 1796, 1794] ms`（中位 `1796 ms`）；成片轨道与无 BOM `.url` 匹配，原片未动 |
| └ 真实桌面渲染 (`forms.ps1` + WPF dark/light `-PreviewMode`) | **PASS** | `wpf-dark.png` (861×974, 2254ms) / `wpf-light.png` (861×814, 1829ms) / WinForms `single` & `batch` (1770×1230, scale=1.5)，已复检视觉零回退 |
| `tests/phase0/updater.ps1 -Candidate HEAD` | **PASS** | `U → 6`（truncated/syntax/valid）+ `U → 7` 回滚全过 |
| 8 套仓内迁移测试 (`check --links` + 7 套) — Python / PS 5.1 | **175/175 + 175/175** | 含真实子进程退出 71–76 |
| `tests/migration/menu.py`（Python + 真实 Windows BAT `--tools`） | **PASS** | 预览、取消、默认只改路径、`[2]/[3] → y` 迁移与清源全过 |
| 独立验收包 `regression-handoff/run_all.ps1` | **PASS** | Python 4/4 + 8/8；PS 5.1 5/5 + 9/9 |

### 未验证项（如实记录）
- **PowerShell 7 (`pwsh`)**：本机未安装，未在本轮复跑。
- **原生 Linux（Debian 12/13 / Ubuntu 24.04）**：尚未在原生 Linux 实机运行 `scripts/build.py --check`、`tests/phase0/replay.py --ref HEAD`（含 `dpkg-deb -R` 解包校验全部 7 个 `vd_*.py`、`test_media.py` 硬压字幕与 `test_hosts.py`）、`tests/test_phase5_7_flows.py` 及原生 POSIX 175/175 + `menu.py`。
- **真实在线站点下载与浏览器端到端交互**：B 站真实 PCDN 切换、YouTube 真实 429 频控触发与 `native_host.exe --translate-srt` 在线翻译、浏览器真实加载扩展及鼠标/键盘/滚轮交互待最终试用候选阶段验证。

---

## 回滚与 Phase 8 交接

- **回滚**：在干净工作树按逆序 `git revert`（本文档提交 → `218530c` → `d223175` → `4490e5a` → `2af203d`）即可无损退回 Phase 1–4 干净基线 `9b98da2`。
- **Phase 8 交接起点**：
  - Windows 队列与 IPC 边界已清晰隔离在 `src/windows/gui/34_queue_download.ps1`（`New-DownloadTask`、`Enqueue-*`、`Start-TaskDownloadProcess`、`Pump-TaskQueue`、`Stop/Remove/Retry/Open-TaskById`）与 `src/windows/gui/40_ipc_loop_events.ps1`（收件箱、DispatcherTimer、关闭临界保护）。
  - 后续 Phase 8 可直接聚焦队列状态机健壮性、关闭临界与最终试用候选验收，无需再改动底层下载策略、迁移或跨端打包结构。
