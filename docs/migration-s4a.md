# 目录迁移 S4a · 仅确认与暂存

从 [S1–S3](migration-s1-s3.md) 的 fe9b091 继续，分支 `refactor/v17-phase0`。**HOLD，禁止发布**。D 和 S → 4 仍只更改路径或预览。新增函数没有接入菜单，不创建目标目录，不生成最终文件，不移动或删除源文件，不写配置。没有启动 S4b 或 Phase 1。

## 接口与使用边界

只接收本进程内 S3 生成的计划。将计划做成快照后再展示给用户，展示与确认必须用同一份快照。不要在展示后重新生成或从外部载入计划。当前测试直接调用底层接口，未增加确认界面。

| 顺序 | Windows PowerShell | Linux Python |
|---|---|---|
| 1. 单次扫描，冻结待确认内容 | New-DownloadMigrationPlan → New-MigrationSnapshot，展示快照 Json 解析出的副本 | plan_download_migration → migration_snapshot，展示 snapshot.plan |
| 2. 收到明确同意 | Confirm-MigrationSnapshot -Approve | confirm_migration_snapshot(..., approve=True) |
| 3. 按组、成员的零基索引暂存一份 | New-MigrationStage，返回 Path、Size、Sha256、Id | stage_migration_file，返回 path、size、sha256、device、inode |

默认或取消没有执行凭据。快照只记录元数据和身份，不对预览中的媒体做全量内容哈希。Windows 在生成确认快照时首次取得文件 ID，先前的 S3 菜单预览不能代替确认。只支持目标父目录已存在的情形。按组检查源身份、单一硬链接、大小、修改时间和全部目标名，复核磁盘可用空间。单文件空间检查不预留空间。目标目录允许重新查冲突，源目录不重新扫描扩展清单。

Windows 延迟使用内置 Add-Type 和 Win32 句柄，固定目录链与源文件，比较卷号和文件索引。Python 比较设备与 inode，Linux 分支按目录描述符逐层打开，使用 O_NOFOLLOW。暂存名为随机 .vd-<32位十六进制>.part。通过 CreateNew / O_CREAT | O_EXCL 创建，分块复制并算 SHA-256，刷盘后从同一打开的暂存文件回读校验长度及摘要。返回前复核文件族及目标占用。失败抛错，绝不按路径清理，可能留下部分或完整暂存副本。回执只说明校验时的状态，句柄关闭后仍可发生竞争。

## 回放和结果

4f2382b 先交测试，基线 Python、PS 5.1 分别因缺少 migration_snapshot、Sync-MigrationStage 停止。b0c56a6 加 Python，9ea1421 加 Windows，ba23fda 加真实随机名、回执复核、默认拒绝和具体失败原因。工作树根运行以下命令，所有输入为一次性合成目录。

```powershell
python -I -B -X utf8 tests/migration/staging.py python
python -I -B -X utf8 tests/migration/staging.py powershell
python -I -B -X utf8 tests/migration/staging.py pwsh
```

本机 Windows，Python 3.14.3 运行 Linux 代码、Windows PowerShell 5.1.26100.10248、PowerShell 7.6.9 各 13/13，零失败。PS 只从实际脚本 AST 取函数。Python 在 Windows 用空 fcntl 占位，未执行原生 Linux 目录描述符分支。本机忽略日志 `tests/phase0/artifacts/S4a-20261229-102440/` 记录产品 HEAD 9ea1421，测试为随后的 ba23fda 内容。

覆盖真实随机暂存和身份回读、冻结后增加文件、取消、未确认、负索引、同大小同时间换源、同组字幕变化、替换目标父目录、同组目标被占、暂存名抢占、刷盘前最终名抢占、等长数据损坏、模拟刷盘失败。核对源文件、竞争文件、暂存内容与回执。故障由测试替换命名或刷盘函数注入，未模拟真实断电或真实满盘。没有复跑 BAT、全套 S1–S3、联网、跨卷或图形界面测试。

## 下一道门槛

* S4b 先把任务、确认范围、目录与暂存身份纳入持久日志。补齐缺失目录的受控创建与冲突处理、取消和中断恢复。当前失败路径不会返回成功回执，不可只凭 .part 名字认领或清理。
* 逐项复核源和暂存身份、内容及最终路径，以原子不覆盖操作提交。检查后再普通改名不能保证不覆盖。Linux .desktop 本批按字节复制，冲突改名时 Name 与 URL 的处理另测。整族提交并持久核对前保留全部源。跨卷源清理、部分成功、重试和配置写入另行验收。
* S5 原生 Debian / Ubuntu、Windows 实测链接、挂载和路径最后一刻置换、权限、跨卷、空间不足、断电恢复及真实入口。通过门槛前维持只读预览。
* 本批回滚只涉及代码。核对干净状态后按逆序 revert 本说明、ba23fda、9ea1421、b0c56a6、4f2382b 回到 fe9b091 对应内容。无需对用户文件或配置执行任何回滚。
