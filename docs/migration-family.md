# 目录迁移整族闭环、安全清理与菜单接线

起点 `fcd9f111ce46251acc523be605a26dd070c843c2`，分支 `refactor/v17-phase0`。沿用已验证的 VDJ2 协议、DPAPI/POSIX 私有凭据存储与零新增运行时约束，将目录迁移从单成员落盘收口至**整族多成员提交、部分失败恢复、整族核验后安全清源与交互菜单显式确认执行**。**待原生 Linux 补验与最终验收后，再调度 Phase 1–4。**

---

## 本批提交

| 提交 | 内容 |
|---|---|
| `e4ce3f8` | 整族多成员顺序提交（`commit-family`）、认证兄弟成员校验、整族只读恢复核对（`inspect-family`）、整族提交回执 `TASK.<g>.family`，以及 Linux 冲突改名 `.desktop` 内部 `Name=` 同步（保持 `URL=` 与 6 行严格格式） |
| `4df5cdc` | 整族提交后的安全清理（`cleanup-family`：`TASK.<g>.cleanup` → 校验移除 `.part` 硬链别名 → 全员 `nlink==1` 目标复核 → 校验删源 → `TASK.<g>.cleaned`），Windows 句柄级 `VdMigrationIO.UnlinkVerified`（`FileDispositionInfo`），Linux `dir_fd` 校验解链，以及 13 项真实子进程崩溃/阻断双端测试 `tests/migration/family.{py,ps1}` |
| `da58049` | Windows `Set-DownloadDirectoryWithMigration` 与 Linux `change_download_dir` 显式确认接线（互斥锁、私有日志与凭据目录、预览冻结后输入 `y` 才执行、默认回车仅改路径、取消不建目录不改配置），以及 `tests/migration/menu.py` 端到端 `[2]`/`[3]` 执行验证 |
| 本文档提交 | 记录整族闭环契约、本机实测/未验清单、重放与回滚步骤 |

---

## 整族契约与安全红线

1. **严格多步状态机（不宣称多步为整族原子）**：
   - `unstarted` → `manual`（暂存缺回执）→ `staged`（全员 `.stage` 就绪）→ `partial`（部分成员 `committed`/`linked`/`pending`）→ `committed`（全员 `.committed` 且已写 `TASK.<g>.family`）→ `cleanup_incomplete`（已写 `TASK.<g>.cleanup` 但部分 `.part` 或源未清完）→ `cleaned`（全员目标 `nlink==1` 完整且 `.part` 与源均确认移除，已写 `TASK.<g>.cleaned`）。
   - 多成员依次发布属于可追踪、可核验的多步状态机，不是文件系统级单次原子事务。
2. **禁止不安全回退与凭名删除**：
   - 继续使用目标目录内独占硬链（Windows `CreateHardLinkW`、Linux `/proc/self/fd` `linkat`），**不引入 check-then-rename 回退，不直接逐个移源**；不支持硬链或目标被抢占时 fail-closed 停止，保留全部源与现场。
   - **绝不凭暂存文件名删除无可靠文件 ID 的 `.part`**；中断遗留或无法证实归属的文件一律保留并提示人工核对。
3. **整族提交前绝不清源**：
   - `cleanup-family` 强制核验 `TASK.<g>.family` 与全员 `.intent` → `.stage` → `.commit` → `.committed` 链，并在删除任何文件前复核全员目标、`.part` 别名与源文件的身份和 SHA-256。
   - 先解链已核验的 `.part` 别名（`nlink == 2`）；若任一 `.part` 解链失败则立即返回 `cleanup_incomplete`，**一个源文件都不删**。
   - 全部 `.part` 移除后再次复核全员目标均处于 `nlink == 1` 且 SHA-256 匹配，才逐个校验身份与摘要后删除源；若某源因占用/权限删除失败，绝不回删目标，返回 `cleanup_incomplete` 并列明残留路径交人工处理。
4. **Linux `.desktop` 冲突改名**：
   - 冲突追加 `(migrated_N)` 时，暂存阶段按源内容严格校验 6 行 `Type=Link` 与合法 `URL=`，确定性生成 `Name=<新主名>` 的副本并按派生摘要全程核验，二轮迁移可继续被 S3 识别。
5. **菜单交互保持极简与保守**：
   - `D` 与 `S → 4` 默认回车或 `1` 仅改保存位置，原文件不动；`0` 或非法输入取消；`2`（自动识别）和 `3`（单选无原链文件）先冻结快照再展示清单，**必须显式输入 `y` 才创建目录并执行迁移**，直接回车即取消不改磁盘和配置。
   - 仅当全部计划组均安全提交目标（`failed == 0`）时才原子更新 `launcher.json` 的 `DownloadDir`；若任一组提交失败则保持原 `DownloadDir`、输出任务编号与保留清单提示人工核对。

---

## 本机实测结果（全部在隔离临时目录执行）

本机环境：Windows 11，Python 3.14.3，Windows PowerShell 5.1.26100.10248，Node.js。未触碰日常 本机日常安装目录、真实下载目录、个人配置或 Cookie。

| 验证项目 | Windows Python 3.14.3（Linux 逻辑适配） | Windows PowerShell 5.1 | 备注 |
|---|---:|---:|---|
| S1–S3 含链接 (`check.py --links`) | 42/42 | 42/42 | 含合成 NTFS 联接与硬链 |
| 产物与手选 (`outputs.py`) | 50/50 | 50/50 | F1/F2 全覆盖 |
| 缺失目标目录 (`parents.py`) | 8/8 | 8/8 | F3 全覆盖 |
| 暂存 (`staging.py`) | 13/13 | 13/13 | S4a |
| 认证日志 (`journal.py`) | 22/22 | 22/22 | VDJ2 |
| 跨进程恢复 (`recovery.py`) | 8/8 | 8/8 | 含真实子进程退出 73 |
| 单成员落盘 (`publish.py`) | 19/19 | 19/19 | 含真实子进程退出 71/72 |
| **整族与清理 (`family.py`)** | **13/13** | **13/13** | 含真实子进程退出 74/75/76、冲突 `.desktop` `Name=` 与二轮识别、部分失败拒清源、锁文件/损坏目标阻断 |
| **仓内迁移总计** | **175/175** | **175/175** | |
| 菜单预览/取消 + `[2]`/`[3]` 显式 `y` 执行 (`menu.py`) | PASS | PASS（真实 Windows BAT） | 冲突改名、`.desktop` `Name=` 同步、安全清理、无关/未选文件留原处 |
| 独立验收包 `regression-handoff/run_all.ps1` | 守卫 4/4 + 目标 8/8 | 守卫 5/5 + 目标 9/9 | 无预期失败开关，退出码 0 |
| Phase 0 Python 规则 (`linux_rules.py`) | 26/26 | — | |
| 既有脚本与扩展 (`tests/windows.ps1` / `extensions.test.js`) | — | 3/3 + 6/6 | |
| 隔离 Windows 跨卷（`C:` `4260C068` → `E:` `7C5CDDD9`） | — | PASS | `commit-family` + `cleanup-family` + `inspect-family == cleaned`，无关文件留原卷 |

### 未验证项（如实记录，待补测）
- **PowerShell 7 (`pwsh`)**：本机未安装 `pwsh.exe`，未在本轮复跑 PS 7。
- **原生 Linux（Debian 12/13、Ubuntu 24.04）**：尚未在原生 POSIX 环境实测 `family.py` 与 `menu.py` 端到端执行（包括真实 `linkat`、`renameat2`、`0700`/`0600` 私有目录检查、`fcntl.flock` 与跨挂载点卷）。
- **物理断电、关闭 Windows 长路径 (`LongPathsEnabled=0`) 实机、真实 Tk/SSH 桌面交互、DEB 打包安装升级、真实在线下载与发布**均未在本轮验证。

---

## 重放命令

### Windows（源码根执行）
```powershell
$env:VD_SOURCE = $PWD.Path
python -I -B -X utf8 tests/phase0/linux_rules.py
foreach ($e in 'python','powershell') {
    python -I -B -X utf8 tests/migration/check.py $e --links
    foreach ($s in 'outputs','parents','staging','journal','recovery','publish','family') {
        python -I -B -X utf8 "tests/migration/$s.py" $e
    }
}
python -I -B -X utf8 tests/migration/menu.py
python -I -B -X utf8 tests/migration/menu.py --tools '..\release-35ace42\VD-Trial-35ace42'
powershell.exe -NoProfile -ExecutionPolicy Bypass -File '..\refactor-v17-gemini-review\regression-handoff\run_all.ps1' -SourceDir "$($PWD.Path)"
powershell.exe -NoProfile -ExecutionPolicy Bypass -File tests/windows.ps1
node tests/extensions.test.js
```

### 原生 Linux（隔离普通用户，源码根执行）
```sh
set -e
export VD_SOURCE="$PWD"
python3 -I -B -X utf8 tests/phase0/linux_rules.py
python3 -I -B -X utf8 tests/migration/check.py python --links
for s in outputs parents staging journal recovery publish family; do
    python3 -I -B -X utf8 "tests/migration/$s.py" python
done
python3 -I -B -X utf8 tests/migration/menu.py
python3 -I -B -X utf8 ../refactor-v17-gemini-review/regression-handoff/test_f1_f5_python.py --source "$PWD" --suite all
```

---

## 回滚与剩余事项

- **回滚**：核对干净工作树后，按逆序逐个执行 `git revert`（本文档提交 → `da58049` → `4df5cdc` → `e4ce3f8`）即可回到 `fcd9f11`（只读预览 + 单成员落盘原语状态）。不得对用户目录执行反向移动。
- **剩余事项**：
  1. 原生 Debian 13 / Ubuntu 24.04 实机重放 `family.py`、`menu.py` 与既有 162 项及 DEB 打包校验。
  2. Astra 关键复核本批提交后，再按 Phase 1–4 推进结构拆分与模块整理。
