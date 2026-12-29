# S4b-2 单成员无覆盖落盘

起点 `cdd2f8f`，沿用 [F4 暂存恢复](migration-f4.md) 的目录、密钥与确认约束。测试契约 `1b15538`，Python `a02c41e`，Windows `1490bfc`，重启反例 `7903865`。本批仅供隔离验证，未开放菜单执行，不能用于清源。

## 调用和不变量

* 从原批准快照开始，先用 `migration_task` 或 `Invoke-MigrationTask` 完成 begin、stage。commit 需要同一批准快照、任务 ID、组和成员下标。inspect 只需独立日志及恢复目录、ID 和下标。它不返回执行权限，不重扫源目录，不自动重试或补写。
* VDJ2 沿用独占写入、刷盘、认证回读。新增 `<任务>.<组>.<下标>.commit` 绑定 stage 的认证标签。stage 经 intent 和 begin 绑定源、最终相对名、父目录、暂存叶名和身份。落盘后 `.committed` 绑定 commit 的认证标签及原暂存叶名、文件 ID、长度、SHA-256。既有记录不替换，重复提交拒绝。即使是有效签名的 stage 放到 commit 位置也拒绝。
* 核对同组源身份、大小与修改时间，并重读当前源及暂存件摘要。创建最终名只能使用确认时的目标名。Windows 固定目录链和文件句柄，禁止写入或删除共享，调用 CreateHardLinkW。Linux 用已核验的目录描述符和 /proc/self/fd 指向的文件描述符执行 linkat，随后 fsync 文件与目标目录。硬链接只发生在目标目录内部。缺少支持或目标被占时失败保留，不回退到覆盖式改名。
* 最终名和 .part 指向同一文件，必须恰好有两个链接。写入其中任何一处都会影响另一处。源是独立文件，始终保留。只允许核验一个成员，其他成员的目标仍要求空闲。Linux 对需要改名的 .desktop 暂时拒绝，内部 Name 与 URL 的处理待整族命名阶段核实。
* 结果仅说明检查时的状态。沿用 F4 的私有目录和同一用户信任前提，无法保证核验后路径或内容永不变化。后续操作必须重新验证。没有做物理断电持久性承诺。

| inspect 结果 | 已核实的情况 |
|---|---|
| manual | 缺少暂存回执，未进入提交 |
| verified | 暂存和当前源内容一致，没有提交意图 |
| pending | 意图有效，最终名未出现，只有原暂存名 |
| linked | 意图有效，两个名称对应同一文件，未见回执 |
| committed | 意图、回执、两个名称、目录、源和内容均通过单成员检查 |
| 拒绝 | 日志或文件不匹配、抢占、替换、多余链接等 |

所有结果均保留现场。pending 或 linked 只允许核对，不能推断任务完成。人工核对源、目标、暂存件和日志，若需重新尝试须重新预览确认，另建任务。禁止按名称删除或自动认领陌生文件。

## 本轮实测

Windows 上使用临时合成目录。每个引擎的 162 项由原有 42 项含链接检查、50 项产物、8 项目录、13 项暂存、22 项日志、8 项恢复和 19 项单成员落盘组成。独立脚本未改，无预期失败开关。

| 环境 | 仓内 | Gemini 守卫和目标 |
|---|---:|---:|
| Windows Python 3.14.3 适配 | 162/162 | 4 + 8 |
| Windows PowerShell 5.1.26100.10248 | 162/162 | 5 + 9 |
| PowerShell 7.6.9 | 162/162 | 5 + 9 |

* 首轮发现等大小、保留 mtime 的源内容变更被 commit 拒绝，但 inspect 仍返回 verified。已同步两端源摘要检查，未放松用例。
* publish.py 调用实际迁移任务函数。子进程在原子链接前以 71 退出，链接后、写回执前以 72 退出。新进程禁止调用扫描器，比较核验前后目录内容。另测未批准、重复提交、冲突后缀、预占、竞争抢占、模拟不支持、两次刷盘故障、源和暂存被改、相同内容不同 ID、目录被换、错误意图、损坏回执、第三链接、最终名消失和内容损坏。真实 NTFS 链接测试在沙箱外仅用一次性合成目录。故障注入没有模拟整机断电。
* Phase 0 Python 规则 26/26。隔离真实 BAT 和模拟输入与依赖的 Python main 通过 S → 4 预览、D 手选预览、取消和默认仅改路径，未执行菜单迁移。日志见本地忽略目录 `tests/phase0/artifacts/Publish-cdd2f8f/`。
* Windows Python 对私有目录权限使用测试替身，硬链接走 Windows 适配分支。调度方提供的 Debian 13 普通用户原生通过记录仅对应旧提交 `cdd2f8f`。本轮未实测原生 Linux、Debian 12 或 Ubuntu 24.04、跨卷、物理断电、真实 Tk 或 SSH。

## 重放与停止点

Windows 从工作树根目录按 [F4 重放命令](migration-f4.md#重放) 运行，并追加以下命令。

```powershell
foreach ($e in 'python','powershell','pwsh') {
    python -I -B -X utf8 tests/migration/publish.py $e
    if ($LASTEXITCODE) { throw "$e failed" }
}
```

原生 Linux 使用独立普通用户和私有临时目录，Python 3.10+，本地文件系统须支持硬链接、目录 fsync 和 renameat2，挂载正常的 procfs。优先验证真实 linkat 路径、权限和重启结果。预期 publish 19/19，再复跑旧守卫。独立脚本需另备，未放进仓库。

```sh
set -e
export VD_SOURCE="$PWD"
python3 -I -B -X utf8 tests/migration/publish.py python
python3 -I -B -X utf8 tests/migration/check.py python --links
for suite in outputs parents staging journal recovery; do
    python3 -I -B -X utf8 "tests/migration/$suite.py" python
done
python3 -I -B -X utf8 tests/phase0/linux_rules.py
python3 -I -B -X utf8 tests/migration/menu.py
python3 -I -B -X utf8 ../test_f1_f5_python.py --source "$PWD" --suite all
```

下一轮先复核原生证据，再独立设计整族多成员、已提交兄弟成员的识别和部分完成恢复。整族完整验收之前不允许清源。暂存别名处置、缺失目录创建、跨卷、源清理和界面接线均另行安排。若回退，先确认工作树干净，按本说明提交、7903865、1490bfc、a02c41e、1b15538 的顺序逐个 revert。保留既有日志与所有文件，旧版无法核验新增提交状态。
