# Phase 8 队列 / 单实例 IPC 收口、跨平台换行契约与试用候选验收交接

起点 `d3739e5970a59f052c2d5b6eb053afd068357995`（Phase 5–7 干净基线），分支 `refactor/v17-phase0`。本轮在零新增运行时依赖、不改已验收 VDJ2 安全迁移、不改底层下载/字幕翻译算法、保留极简 UI（`8bb263a`）与用户 19 条界面原则的前提下，完成：
1. 修复原生 Linux `git archive` 下 `scripts/build.py --check` 报 `gui_downloader.ps1` LF/CRLF 漂移问题；
2. 复现并最小改动修复 Phase 8 队列状态机与单实例 IPC 的 4 项真实缺陷；
3. 验证旧公开 `v1.6.3`（`659632c`）单文件 `U → 6` / `U → 7` 隔离升级重启与回滚，明确混装边界；
4. 在独立目录产出 **试用候选包（非正式新版本）** 与固定提交源码 ZIP，交 Astra 独立最终关键风险复核。

---

## 本轮提交

| 提交 | 内容 |
|---|---|
| `2b30b0b` | 新增 `.gitattributes` 并归一化 Git 对象：根独立入口 `/downloader.ps1`、`/gui_downloader.ps1`、`/native_host.ps1`、`/启动下载器.bat`、`/native_host.cmd` 以 `-text` 精确存储 UTF-8 BOM + CRLF 原字节；`src/**`、`scripts/**`、`linux/**`、`tests/**`、`docs/**`、两套扩展等源码统一 `text eol=lf`；`*.png`/`*.ico` 标 `binary`。不放宽 `scripts/build.py --check`，Windows 检出与 `git -c core.autocrlf=false archive` 均严格零漂移通过 |
| `31dff4b` | Phase 8 最小修复（`src/windows/gui/34_queue_download.ps1`、`40_ipc_loop_events.ps1` + 重新生成 `gui_downloader.ps1`）及 `tests/test_phase8_queue_ipc.py`：<br>① **P8-A**：`Start-TaskDownloadProcess` 捕获启动异常后补调用 `Pump-TaskQueue; return`，防止单个任务启动异常卡死后续排队任务；<br>② **P8-B**：新增 `Reset-TaskForRetry`，使 `Retry-TaskById` 与 `RetryBtn` 完整重置残留 `PriHit429`/`PriAutoTranslated`/`PriSrtPath`/`SecSrtPath`/`Sub*`/`BurnQueue`/`BurnCurrent`/`BurnOutPath`/`ForceCpuFallback`/`Stage`/`Detail`，并在 `Enqueue-CurrentDraft`、`Retry*`、`Receive-IncomingInboxJob`、`Add_Closing` 恢复路径统一停止 `CloseTimer` 防止 3 秒倒计时误杀新任务或重试任务；<br>③ **P8-C**：`Poll-InboxFiles` 改为按含高精度 `UtcNow.Ticks` 前缀的文件名 `Name` 排序（替代 ~15ms 粒度的 NTFS `CreationTimeUtc`）保证突发写入严格 FIFO；快速模式（`mode != 'window'`）命中当前待确认草稿同一 `canonicalKey` 时停止草稿探测并清除 `HasPendingDraft`，消除同片既在草稿又在队列的重复态；<br>④ **P8-D**：`Stop-TaskById` 与 `Add_Closing` 对 `BurnCurrent.IsDirectRaw` 补空安全判空；`Add_Closing` 删除 `vd_gui_instance.json` 增加 `processStartUtc` 核验防止 PID 复用误删；`Remove-WaitingTaskById` 移除排队项时同步清理其隔离 `WorkDir`（含复制的 `session_cookie.txt`） |
| `ad385c7` | 新增 `tests/test_phase8_upgrade_rollback.py`：在隔离旧公开 `v1.6.3`（`659632c`）目录实测真实旧版 `U → 6`（仅更新 `downloader.ps1`）、混装目录内真实 `启动下载器.bat` 重启与环回下载、以及 `U → 7`（仅回滚 `downloader.ps1`）后再次真实 `启动下载器.bat` 重启 |
| 本文档提交 | 记录 Phase 8 验收数据、混装说明、未验证项、独立试用候选包与回滚步骤 |

---

## 旧公开 v1.6.3（`659632c`）升级、混装与回滚说明

- **已实测（`tests/test_phase8_upgrade_rollback.py`）**：
  - 旧公开 `v1.6.3` 的 `U → 6` **只替换 `downloader.ps1`**（保留原文件到 `downloader.ps1.bak`），不改 `gui_downloader.ps1`、`native_host.*`、`启动下载器.bat` 或浏览器扩展；更新后该旧目录内的 `启动下载器.bat` 可正常启动主菜单并完成环回下载。
  - `U → 7` **只将 `downloader.ps1` 还原为 `downloader.ps1.bak`**（字节级完全回到 `659632c`），还原后旧版 `启动下载器.bat` 可正常启动。
- **混装边界（不重写旧升级器，文档明确）**：
  - 通过旧 `U → 6` 单文件升级仅获得新的命令行/WinForms `downloader.ps1`（含安全迁移、模块化构建产物）；旧目录中的 `gui_downloader.ps1`、`native_host.*` 与两套浏览器扩展仍停留在旧版 `v1.6.3`，**无法自动获得 Phase 8 WPF 队列修复与极简扩展文案**。
  - 如需完整试用整套候选（含 Phase 8 WPF 队列、极简 UI、最新宿主与双端扩展），**必须将 Windows 完整试用候选 ZIP 解压至全新独立目录使用，不要与旧目录文件手工混装**；Linux 请通过独立 `.deb` 候选包在隔离环境安装/升降级。

---

## 本机全量实测结果（隔离环境，Windows 11 build 26300 / Python 3.14.3 / PS 5.1 / Node v24.15.0）

未触碰 本机日常安装目录、主仓库目录、原极简树 `8bb263a`、真实浏览器配置/注册表、Cookie 或真实下载目录。

| 验证项目 | 结果 | 关键数据 / 证据 |
|---|---|---|
| `scripts/build.py --check`（工作树 + 模拟原生 Linux `git -c core.autocrlf=false archive`） | **PASS** | `downloader.ps1` 467,632 B (`4aea7ac65036`，BOM+CRLF blob)、`gui_downloader.ps1` 236,082 B (`fcd182a1959e`，BOM+CRLF blob)、双扩展各 10 文件同步 |
| `tests/test_phase8_queue_ipc.py` | **2/2 OK** | ① P8-A..P8-E 状态机单元测试（修复前已复现 P8-A 队列卡死，修复后全过）；② 真实现编 `native_host.exe` + 独立 WPF `gui_downloader.ps1` 环回多任务：启动 → 同链重复点击 `focused`（同 PID）→ 第二条 `video_only` 经 `vd_gui_inbox` 排队 → 双成片与无 BOM `.url` 完好 → 3 秒自动关闭清理 `vd_gui_instance.json` 与 `vd_gui_job_*.json` → 关闭后重新唤起保留原成片哈希不覆盖 |
| `tests/test_phase8_upgrade_rollback.py` | **1/1 OK** | 隔离旧 `659632c` 目录：`U → 6` 仅改 `downloader.ps1` → 真实 BAT 重启 + 环回下载 → `U → 7` 仅回滚 `downloader.ps1` → 真实 BAT 重启 |
| `tests/test_phase5_7_flows.py` | **3/3 OK** | Windows 策略/PCDN `forceNative`/SOCKS/批量规则/软硬双语压制/不覆盖/YouTube 429 ASR 兜底触发；Linux 上下文/去音轨/软封双语不覆盖 |
| `tests/phase0/replay.py --ref HEAD --tools ... --desktop --runs 3` | **PASS** | 证据 `tests/phase0/artifacts/20261229-174808-592761/`：Windows ZIP 模型 390,606 B、Linux `.deb` 223,536 B（40 文件）、`linux_rules.py` 26/26、扩展 6/6 + 5/5、`windows_rules.ps1` + `tests/windows.ps1`、`native_host.{exe,ps1}`、BAT 启动中位 `1748 ms` + 环回 `mode 1/6`、WinForms & WPF 暗/亮色渲染 |
| `tests/phase0/updater.ps1 -Candidate HEAD` | **PASS** | `U → 6`（truncated/syntax/valid）+ `U → 7` rollback |
| 8 套仓内迁移测试 (`check --links` + 7 套) — Python / PS 5.1 | **175/175 + 175/175** | 含真实子进程退出 71–76 |
| `tests/migration/menu.py`（Python + 真实 BAT `--tools`） | **PASS** | 默认只改路径、取消、`[2]/[3] → y` 迁移与清源 |
| 独立验收包 `regression-handoff/run_all.ps1` | **PASS** | Python 4/4 + 8/8；PS 5.1 5/5 + 9/9 |

### 未验证项与环境限制（如实记录）
1. **PowerShell 7 (`pwsh`)**：本机未安装，未复跑（按要求不安装）。
2. **原生 Linux（Debian 12/13、Ubuntu 24.04）**：当前最终提交尚未在原生 Linux 实机运行 `scripts/build.py --check`、`replay.py --ref HEAD`（含 `dpkg-deb -R` 解包验证 7 个 `vd_*.py`、`test_media.py`、`test_hosts.py`）、`test_phase5_7_flows.py` 及原生 POSIX 175/175 + `menu.py`（已用 `git -c core.autocrlf=false archive` 离线验证 `.gitattributes` 与 `build.py --check` 零漂移）。
3. **品牌浏览器实机 Native Messaging 联调**：本机未安装 Chrome for Testing；测试隔离 `--user-data-dir` 启动已装品牌 Chrome Stable 与 Edge Stable 时，`--load-extension` 被浏览器策略屏蔽，且为保护日常 本机日常安装目录 注册，**未修改任何 HKCU Native Messaging 注册表或真实浏览器资料**。扩展规则与双端宿主协议已分别由 `tests/extensions.test.js`（6/6）、`tests/phase0/extensions.test.js`（5/5）和真实 `native_host.exe` ↔ WPF 进程环回测试覆盖。
4. **真实在线站点下载与字幕翻译质量**：本轮全程离线/本地环回，**不宣称真实 B 站/YouTube 在线下载通过**；字幕翻译质量另案处理，未改动算法。

---

## 回滚步骤

保持干净工作树，按逆序 `git revert`（本文档提交 → `ad385c7` → `31dff4b` → `2b30b0b`）即可无损回到 Phase 5–7 基线 `d3739e5`。独立试用候选包与源码 ZIP 均位于工作树之外，删除对应独立输出目录即可清理。
