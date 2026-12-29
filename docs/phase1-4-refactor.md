# Phase 1–4 主体模块化与多端源码收口

起点 `13aacd07a285f255d5ca6f1900f0294812e34904`（原生 Debian 13 迁移闭环验收通过基线），分支 `refactor/v17-phase0`。本轮在零新增运行时依赖、保留已验收 VDJ2 迁移逻辑、保留既有极简 UI（`8bb263a`）与全部下载/字幕/原链/浏览器功能的前提下，完成 Phase 1–4 全部结构拆分与构建一致性校验。

---

## 本轮提交

| 阶段 | 提交 | 内容 |
|---|---|---|
| Phase 1 | `03e7b4d` | 将 `downloader.ps1`（11 个模块）与 `gui_downloader.ps1`（5 个模块）按职责拆入 `src/windows/`（其中 VDJ2 迁移整体保留在 `src/windows/downloader/80_migration.ps1`），新增零依赖 `scripts/build.py`（含 `--check` 漂移校验）；首轮产出与 `13aacd0` 根脚本 0 字节差异 |
| Phase 2 | `154876c` | 将 18 个纯/可安全统一的双端共享辅助函数收口至 `src/windows/shared/`（`10_network_paths.ps1`、`20_process_media.ps1`、`30_subtitles_ass.ps1`），保留 CLI/WPF 有意差异的 10 个同名函数不强行合并（如 `Get-SiteFolderName`、`Invoke-ExeFirstLine`、`Strip-AudioTrackIfPresent`、`Parse-MediaFormats` 等）；参数别名 `[Alias('cfg')]/[Alias('u')]` 兼容既有命名调用 |
| Phase 3 | `f321256` | 将 `linux/video_downloader.py`（4577 行 → 2703 行）拆出 4 个纯标准库模块：`vd_console.py`、`vd_media.py`、`vd_subtitles.py`、`vd_migration.py`（已验收 VDJ2 迁移整体保留，仅加极简 `_h()` 宿主绑定桥以兼容既有单测 patch），在 `video_downloader.py` 重导出符号；同步更新 `linux/build_deb.py` 与 `tests/phase0/package_probe.py` 打包清单 |
| Phase 4 | `5ca7433` | 将 `chrome-extension/` 与 `firefox-extension/` 9 个完全一致的资产收口至 `src/extension/shared/`，拆分 `manifest.base.json` + `manifest.{chrome,firefox}.json`，扩展 `scripts/build.py` 确定性生成两套扩展并纳入 `--check` 跨平台防漂移校验 |
| 文档 | 本文档提交 | 记录模块边界、19 条界面原则验收、本机实测/未验清单、打包产物散列、重放与回滚步骤 |

---

## 模块边界与构建契约

### 1. Windows（`src/windows/` → 根目录独立 `.ps1`）
- **单文件交付契约不变**：`启动下载器.bat`、GitHub 单文件自更新（`U → 6`）、一键回滚（`U → 7`）、`tests/windows.ps1` 与所有 AST 抽函数测试均继续消费根目录独立 `downloader.ps1`（UTF-8 BOM + CRLF，≥50,000 字节）与 `gui_downloader.ps1`（UTF-8 BOM + CRLF）。
- **源码分层**（全部保存为 UTF-8 BOM + LF，确保中文 Windows 下 PS 5.1 可直接 `Parser::ParseFile` 校验每个单文件）：
  - `src/windows/shared/`：`10_network_paths.ps1`（代理/URL/站点/目录/Cookie/快捷方式/记录）、`20_process_media.ps1`（时长/参数转义/进程树终止/共享读尾/音轨探测/成片校验）、`30_subtitles_ass.ps1`（SRT 解析、时间轴规范化、零重叠双语 ASS 扫描线合并）
  - `src/windows/downloader/`：`00_env_state.ps1` → `10_utils.ps1` → `20_updater.ps1` → `30_cookies.ps1` → `40_formats.ps1` → `50_winforms_ui.ps1` → `60_download_engine.ps1` → `65_burn_pipeline.ps1` → `70_menus_tools.ps1` → `80_migration.ps1`（VDJ2 完整保留）→ `90_menus_main.ps1`
  - `src/windows/gui/`：`00_header_env.ps1` → `05_gui_helpers.ps1` → `10_xaml_ui.ps1` → `20_theme_tracks.ps1` → `30_probe_queue.ps1` → `40_ipc_loop_events.ps1`

### 2. Linux（`linux/vd_*.py` + DEB 清单）
- `vd_common.py`（172 行）：CLI 与 `native_host.py` 共享 XDG/站点/受管 `yt-dlp` 边界
- `vd_console.py`（107 行）：ANSI 色彩、CJK 宽度截断、进度条、确认提示
- `vd_media.py`（307 行）：纯解析/格式化（版本比较、体积/时长、URL 提取、目录映射、选集范围、SHA-256、apt 模拟输出、B站 nav、格式与字幕轨）
- `vd_subtitles.py`（204 行）：SRT 解析、CJK 字体探测、零重叠双语 ASS 构建
- `vd_migration.py`（1435 行）：已验收 VDJ2 迁移状态机原样保留，经 `bind_host(sys.modules[__name__])` 透传 `video_downloader` 的测试 patch 与目录常量
- `video_downloader.py`（2703 行）：配置/状态、更新与 Cookie 维护、yt-dlp/FFmpeg 运行器、Tk/TUI 工作台与主循环，完整重导出上述模块符号
- `build_deb.py` 与 `tests/phase0/package_probe.py` 同步打包并校验全部 4 个新 `.py` 模块（`/usr/share/video-downloader/vd_*.py`，LF、MD5 逐项核对）

### 3. 浏览器扩展（`src/extension/` → `chrome-extension/` & `firefox-extension/`）
- `src/extension/shared/` 唯一维护 9 个共享文件（`background.js`、`content.js`、`content.css`、`popup.html`、`popup.js`、`popup.css`、`icons/icon{16,48,128}.png`）
- `manifest.base.json` + `manifest.chrome.json`（保留固定公钥 ID `bpkddlfdkddbleehclcfmonjdpjlfokp`）+ `manifest.firefox.json`（保留 Gecko ID `video-downloader@steamwood.dev`），版本统一为 `1.6.3`
- `python scripts/build.py --check` 同时校验 Windows 根脚本精确字节（BOM+CRLF）与两套扩展文件清单、无 BOM 文本内容及 PNG 原字节

---

## 19 条界面原则验收记录（不改极简基线、逐项核对）

本轮为结构模块化重构，**未对现有极简 UI（`8bb263a`）增加任何装饰、弹窗、文案或视觉改版**。已基于本机 Windows 11（build 26300、150% DPI `scale=1.5`）实际渲染截屏复核（证据目录 `tests/phase0/artifacts/20261229-164425-451063/`：`single.png` 1770×1230、`batch.png` 1770×1230、`wpf-dark.png` 861×974、`wpf-light.png` 861×814；**均为离线模拟数据 / `-PreviewMode` 渲染截图，非真实在线交互验收**）：

- **符合项（未引入回退）**：
  - 无每行彩色左边框；无多余鸡汤解释文案；按钮为大白话明确动作（`开始下载`、`加入队列`、`取消`、`暂不加入`、`停止`、`移除`、`只要画面`、`只要声音`、`清空`）；
  - WinForms 列表支持整行点击（`FullRowSelect` + `Bind-GridCheckboxToggle`）；WPF 队列卡片与模式瓦片复用统一样式组件；
  - 无光晕与渐变（纯平 `SolidColorBrush`）；无 Emoji 充当图标（使用 `app.ico` / 矢量 SVG / 字体符号）；
  - WPF 配备 7px 极简圆角滚动条（`Style TargetType="ScrollBar"`）；字号克制（主体 12–14.5px）；无编造数据（仅 `-PreviewMode` 测试模式显式标注 `示例视频标题（预览模式）`）；
  - 浏览器扩展页已无左下角 snackbar 小弹窗，仅保留网页原生按钮、右键与极简 Popup。
- **不适用项**：骨架屏（当前极简窗体与扩展未引入骨架屏，按基线不凭空添加）。
- **既有基线（`8bb263a` 遗留、本轮保持原样未擅动，列为后续独立 UI 精简候选项）**：
  1. WPF 顶部栏存在 `v1.6.3`、`Bilibili`、以及带绿点的 `● 已登录`（该状态反映真实本地 Cookie 同步结果，非假在线，但形式上属于正常态顶部小标签与圆点，后续可按需精简为仅异常态显示）；队列预览中存在 `待加入` / `处理中 1 · 排队 1` 小标签。
  2. WinForms 批量页保留原有 `单独选轨...` 二级选轨窗口（沿用既有批量单选功能，若要严格消除弹窗套弹窗需单独做内嵌面板设计）。

---

## 本机实测结果（隔离合成环境）

本机环境：Windows 11（build 26300，AMD64），Python 3.14.3，Windows PowerShell 5.1.26100.10248，Node.js v24.15.0。未触碰 本机日常安装目录、主仓库目录、`ux-minimal (8bb263a)` 或任何真实用户配置/Cookie/下载目录。

| 验证项目 | 结果 | 备注 |
|---|---|---|
| `scripts/build.py --check` + 漂移注入自检 | **PASS** | 注入 1 字节漂移准确返回码 1，重建后归零 |
| 全部 22 个 Windows `.ps1`（`src/windows` + 根脚本）PS 5.1 解析与零重名检查 | **PASS** | `downloader.ps1` 170 顶层函数、`gui_downloader.ps1` 81 顶层函数，0 重名 |
| `tests/phase0/replay.py --ref HEAD --tools ... --desktop --runs 3` | **PASS** | 含以下全部子项： |
| ├ `package_probe.measure()` 可复现打包校验 | **PASS** | `downloader.ps1` 466,435B (`8a2b039ee626...`)；Windows ZIP 模型 389,866B (`9af195fc6b3c...`)；Linux `.deb` 221,910B（38 文件含 4 个新 `vd_*.py`，`0b59e388769a...`） |
| ├ `tests/phase0/linux_rules.py` | **26/26 OK** | Windows 适配运行 Linux 规则、边界、apt/代理/目录单测 |
| ├ `tests/extensions.test.js` + `tests/phase0/extensions.test.js` | **6/6 + 5/5 PASS** | 双扩展共享文件一致性、最小 UI 守卫与 Cookie 边界 |
| ├ `tests/phase0/windows_rules.ps1` + `tests/windows.ps1` (PS 5.1) | **PASS** | 全部路由、配置兼容、纯视频剥离、音频映射、直压救援 |
| ├ `native_host.exe` (`csc.exe` 现编) & `native_host.ps1` | **PASS** | `baseDir` 匹配、非法载荷拒绝、帧同步恢复 |
| ├ 真实 `启动下载器.bat` 启动计时 + 环回下载 (`mode 1` / `mode 6`) | **PASS** | 3 次到主菜单 `[Q]`：`[2630, 1633, 1658] ms`（中位 `1658 ms`）；成片轨道与无 BOM `.url` 均一致 |
| └ 真实桌面渲染 (`forms.ps1` + WPF dark/light `-PreviewMode`) | **PASS** | `single.png`、`batch.png`、`wpf-dark.png`、`wpf-light.png` 生成并人工检视 |
| `tests/phase0/updater.ps1 -Candidate HEAD` | **PASS** | `U → 6`（truncated/syntax/valid）+ `U → 7` 回滚全过 |
| 8 套仓内迁移测试 (`check --links` + 7 套) — Python / PS 5.1 | **175/175 + 175/175** | 含真实子进程崩溃（71–76）与 NTFS 联接/硬链 |
| `tests/migration/menu.py`（Python + 真实 Windows BAT `--tools`） | **PASS** | 默认路径、预览取消、`[2]`/`[3]` + `y` 迁移及清源 |
| 独立验收包 `regression-handoff/run_all.ps1` | **PASS** | Python 守卫 4/4 + 目标 8/8；PS 5.1 守卫 5/5 + 目标 9/9 |

### 未验证项（如实记录，待补测）
- **PowerShell 7 (`pwsh`)**：本机未安装 `pwsh.exe`（按要求不安装），待后续统一补验。
- **原生 Linux（Debian 12/13、Ubuntu 24.04）**：尚未在原生 Linux 实机运行 `unittest discover`（含 `test_package.py` `dpkg-deb -R` 解包安装与 `/usr/share/video-downloader/video_downloader.py --version`、`test_media.py` 真实环回下载与字幕压制、`test_hosts.py`、真实 POSIX `linkat`/`flock`/`0700` 迁移 175/175 与 `scripts/build.py --check`）。
- **真实用户桌面交互验收**：本轮截屏为离线 `-PreviewMode` / fixture 静态渲染，未覆盖加载前后防跳动对比、真实鼠标/键盘/滚轮操作、浏览器真实加载扩展及在线站台下载。

---

## 重放与校验命令

### Windows（源码根执行）
```powershell
python -I -B -X utf8 scripts/build.py --check
python -I -B -X utf8 tests/phase0/replay.py --ref HEAD --tools '..\release-35ace42\VD-Trial-35ace42' --desktop --runs 3
powershell.exe -NoProfile -ExecutionPolicy Bypass -File tests/phase0/updater.ps1 -Candidate HEAD
foreach ($e in 'python','powershell') {
    python -I -B -X utf8 tests/migration/check.py $e --links
    foreach ($s in 'outputs','parents','staging','journal','recovery','publish','family') {
        python -I -B -X utf8 "tests/migration/$s.py" $e
    }
}
python -I -B -X utf8 tests/migration/menu.py --tools '..\release-35ace42\VD-Trial-35ace42'
powershell.exe -NoProfile -ExecutionPolicy Bypass -File '..\refactor-v17-gemini-review\regression-handoff\run_all.ps1' -SourceDir "$($PWD.Path)"
```

### 原生 Linux（隔离普通用户，源码根执行）
```sh
set -e
python3 -I -B -X utf8 scripts/build.py --check
python3 -I -B -X utf8 tests/phase0/replay.py --ref HEAD
python3 -I -B -X utf8 tests/migration/check.py python --links
for s in outputs parents staging journal recovery publish family; do
    python3 -I -B -X utf8 "tests/migration/$s.py" python
done
python3 -I -B -X utf8 tests/migration/menu.py
```

---

## 回滚步骤

保持干净工作树，按逆序执行 `git revert`（本文档提交 → `5ca7433` → `f321256` → `154876c` → `03e7b4d`）即可无损回到 `13aacd0`；四个阶段均独立成提交，也可按需单独回退任一阶段（例如仅回退 Phase 4 或 Phase 3）。
