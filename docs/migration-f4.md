# S4b-2 第一段 · 暂存意图和跨进程核验

起点 [F1、F2、F3、F5](migration-f1235.md) 的 4fa9a365c43a1fdce9d5aae3261be1b8cad58bbc。分支 `refactor/v17-phase0`。受测代码 55c26977af78044e87b821eeadfb4a2f03a45e9a，下一笔仅增加本文。**HOLD，未接入真实迁移、最终落名、整族恢复或清源。**

## 本批提交

| 提交 | 改动 |
|---|---|
| 76b9610 | 在原有 18 项日志测试上增加意图刷盘失败、暂存抢占、意图损坏和同组源变化。旧版修改意图叶名未触发拒绝，因记录里没有这个字段 |
| 7f2a129 | VDJ2 绑定计划叶名，认证回读后独占创建，补充只读 inspect、目录句柄核验与 Windows 暂存路径长度检查 |
| 8016a29 | 真实子进程退出、第二进程只读核对、第三方同名文件与重新批准的重试 |
| 0540849、77672a9 | Linux 私有目录和 Windows 当前用户 DPAPI 保存每任务随机密钥，重启后按 ID 核验 |
| 55c2697 | 恢复凭据或记录异常时明确提示保留文件、人工核对，补充原生权限测试 |

## 接口与责任

只给后续执行器使用。菜单仍只允许预览和修改保存位置。调用方预先提供两个独立、属于当前用户且不在源和目标树内的私有目录，分别用于日志及恢复凭据。调用方保管任务编号，不要把密钥、目录清单或原链内容写入普通日志。没有新增第三方运行时。

| 阶段 | Windows PowerShell | Linux Python |
|---|---|---|
| 明确确认后完成缺失目录准备 | `$ready = Initialize-MigrationDirectories $approved` | `ready = prepare_migration_directories(approved)` |
| 建立新任务 | `$id = Invoke-MigrationTask $logs $vault begin -Ticket $ready` | `task = migration_task(logs, vault, "begin", ticket=ready)` |
| 仅暂存指定成员 | `Invoke-MigrationTask $logs $vault stage -Task $id -Ticket $ready -Group 0 -Index 0` | `migration_task(logs, vault, "stage", task=task, ticket=ready, group=0, index=0)` |
| 重启后只读核对 | `Invoke-MigrationTask $logs $vault inspect -Task $id -Group 0 -Index 0` | `migration_task(logs, vault, "inspect", task=task, group=0, index=0)` |

* VDJ2 的 begin 绑定任务 ID、日志目录身份与准备后的完整确认快照。intent 绑定 begin 的认证标签、组与成员下标和单次生成的 .vd-<32 位小写十六进制>.part 叶名。目标父目录身份和相对目标来自已认证快照。先独占发布意图、刷盘并认证回读，才将该名称传给 CreateNew 或 O_CREAT | O_EXCL。不得重新取名重试。
* 复制成功、回读和身份核对通过后才写 stage。回执绑定 intent 的认证标签、同一个叶名、文件 ID、大小及内容 SHA-256。每条日志独占提交，既有内容不覆盖。不支持可靠独占时拒绝，未引入先检查再普通覆盖改名的回退。
* Windows 每任务随机 32 字节密钥由系统 DPAPI CurrentUser 保护，附加绑定任务与两条目录身份链。Linux 在独立私有目录用 0600 文件保存随机密钥，检查当前用户所有权、权限、链接、目录描述符及独占提交。Linux 密钥没有另做静态加密，私有目录是信任前提。同一用户权限下的恶意进程、整套凭据与日志被删除或回滚、用户配置文件丢失不在保护承诺内。VDJ1 没有此绑定，拒绝自动升级或认领旧记录。
* inspect 先认证 begin，按原清单核对指定成员，不重新扫描源，不从未认证路径认领文件。只有 ID、长度和内容一致且目录、同组源、最终名仍符合约束，才报告 verified。它只证明该成员在核验时可信，不推断其他成员已完成。重启读取不返回可执行凭据，stage 仍需提供原批准快照。
* 缺回执时只报告 manual 及计划路径。该处可能从未创建、已被删除、是复制中断的副本或已由别人占用。凭据缺失、认证失败、内容或目录身份不符均拒绝。保留源、.part、.tmp 和日志，人工核对任务、原文件和现有副本。不要仅凭路径清理。若仍需复制，重新预览和确认，另建新任务，旧任务不重用同一成员意图。不得把恢复记录作为清理授权。

## 结果

独立回归包未修改，run_all.ps1 指向实际工作树，无预期失败开关，退出码 0。F4 在三套均由红转绿。仓内每个引擎各 143 项，独立测试另计。

| 环境 | 外部守卫 | 外部目标含 F4 | S1–S3 含链接 | 产物 | 目录 | 暂存 | 日志 | 跨进程 |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| Windows 上 Python 3.14.3 | 4/4 | 8/8 | 42/42 | 50/50 | 8/8 | 13/13 | 22/22 | 8/8 |
| Windows PowerShell 5.1.26100.10248 | 5/5 | 9/9 | 42/42 | 50/50 | 8/8 | 13/13 | 22/22 | 8/8 |
| PowerShell 7.6.9 | 5/5 | 9/9 | 42/42 | 50/50 | 8/8 | 13/13 | 22/22 | 8/8 |

另有 Phase 0 Python 规则 26/26，隔离真实 Windows BAT 和模拟输入的 Python main 通过 S → 4 自动预览、D 手选预览、取消及路径默认值。Windows 含链接测试用合成 NTFS 联接及硬链接。日志保存在本机 Git 忽略的 `tests/phase0/artifacts/F4-4fa9a36/`。一批测试在各套成功且输出 suites_exit=0 后终端仍未退出，已关闭该会话。测试记录按逐套结果统计。

恢复测试由真实进程刷盘后以 73 退出。后续进程仅持有任务 ID 和测试目录，禁止重新调用扫描器。核验完整回执、同族两个已暂存成员和未暂存成员、损坏密钥或意图、同内容换文件、同组源变化、复制到新目录的日志和缺回执。再把陌生文件放在计划路径，核对拒绝重复暂存和新任务保留该文件。两套 Windows 使用真实 DPAPI 保护一次性随机密钥。Windows 跑 Linux Python 时使用 fcntl 占位，确认生产权限检查会拒绝非 POSIX 系统后，仅在临时测试子进程替换所有者和权限检查。尚未在原生系统验证本提交。

## 重放

从源码根运行，外部验收包保持独立。旧版验证结果不能替代本次原生补验。

```powershell
foreach ($e in 'python','powershell','pwsh') {
    python -I -B -X utf8 tests/migration/check.py $e --links
    foreach ($suite in 'outputs','parents','staging','journal','recovery') {
        python -I -B -X utf8 "tests/migration/$suite.py" $e
    }
}
python -I -B -X utf8 tests/migration/menu.py
python -I -B -X utf8 tests/migration/menu.py --tools '..\release-35ace42\VD-Trial-35ace42'
powershell.exe -NoProfile -ExecutionPolicy Bypass -File '..\refactor-v17-gemini-review\regression-handoff\run_all.ps1' -SourceDir "$($PWD.Path)"
```

原生 Debian / Ubuntu 使用隔离普通用户、Python 3.10+、私有临时目录和支持链接、目录 fsync、renameat2 的本地文件系统。将独立 Python 脚本放在解压后的源码目录旁。原生恢复测试还会将合成目录改为 0755、密钥文件改为 0644，各验证一次拒绝再恢复私有权限。

```sh
set -e
export VD_SOURCE="$PWD"
python3 -I -B -X utf8 tests/phase0/linux_rules.py
python3 -I -B -X utf8 tests/migration/check.py python --links
for suite in outputs parents staging journal recovery; do
    python3 -I -B -X utf8 "tests/migration/$suite.py" python
done
python3 -I -B -X utf8 tests/migration/menu.py
python3 -I -B -X utf8 ../test_f1_f5_python.py --source "$PWD" --suite all
```

## 后续边界

F6 保留认证和内容回读，没有实测依据更改同卷复制策略。F7 在 Linux 两处末尾核验使用已固定的目录描述符且复核父目录。F8 继续拒绝不支持可靠不覆盖的日志提交。F9 在 Windows 写意图前和实际暂存前核对暂存路径长度，未实测关闭长路径支持的系统。F10 的 .desktop 内部 Name 和 URL 留到最终命名阶段。未做整族最终不覆盖提交、目录或密钥写入中途的完整恢复、跨卷清源、真实断电、Tk、SSH、安装或发布。后续应先补原生结果，再做整族状态与逐成员最终位置核验。整族未完成验证前保留全部源数据。

若需回退本批，核对干净状态后依次 revert 本说明、55c2697、77672a9、0540849、8016a29、7f2a129、76b9610。保留已存在的记录和副本，不对个人目录做反向操作。
