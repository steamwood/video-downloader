# 目录迁移 F1、F2、F3、F5 验收与交接

独立工作树 `<isolated-worktree>`，分支 `refactor/v17-phase0`，起点 `3c57b183f4623ffdaf72cff6c72017996ce978e2`。受测代码与测试提交 `4c2e8802d08a2b1ac2877b85c7f810687bff629e`。后续一笔提交只加本文。**HOLD，尚不可发布。F4 保留为预期失败。** 没有接入最终迁移、覆盖、清源或崩溃恢复。

## 用户入口

D 和 S → 4 仍共用改目录入口。回车或 1 仅更改保存位置，0 取消，2 预览自动识别的文件族。新增 3 单独预览无原链媒体，粘贴原目录下一个视频或音频的完整或相对路径，回车取消。界面没有新增窗口。两种预览都只显示源和目标的对应关系，返回后丢弃清单，不创建目标或写配置。

* 3 只在原目录的安全遍历中比对明确指定的媒体名，限定到该目录与该文件族。可用自定义标题。没有隐式全选，不直接打开输入的任意路径。多主体、链接、未完成分片、已有或异常原链、通配或目录外路径都不能用它绕过检查。若无法核实归属，2 仍跳过该文件。未引入历史归属数据库。
* 测试在真实 Windows BAT 隔离副本和 Python main 模拟输入中检查了默认预览两组、手选一组、取消与回车。核对完整映射、源树和保存位置。早期 BAT 测试把回显输入混入清单，已改成只逐行核对源和目标映射。

## 变更与约束

| 提交 | 内容 |
|---|---|
| 14996ad | 两端共用产物、反例和冲突用例 |
| 4989d44 | F1、F2 校验规范站点路径、媒体 ID 和同名附件 |
| ec2bb1d | F5 收紧 8.3 识别范围，隔离异常子目录 |
| d6046c3 | F3 空目录、父目录替换、共享目录与确认后竞争用例 |
| 2347475、2e2bde2 | F3 Python 与 Windows 的冻结和确认后建目录 |
| 4c2e880 | F1 无原链文件明确选择与用户入口回归 |

**F1、F2**　Windows 的 Test-MigrationShortcut、Get-MigrationCandidates 和 Python 的 _migration_link_id、_migration_candidates 识别 [字幕]、[双语字幕]、[VideoOnly]、实际模板 [id-format_id] 及独立 [format_id]。支持数字开头的格式号及其组合。B 站 BV、av 分 P 的 _pN 必须与唯一有效 p 参数一致，兼容原有不带 _pN 的裸 ID，支持 ep、ss 番剧路径。另覆盖 YouTube、抖音、X/Twitter、TikTok、Vimeo、Niconico、Twitch、Instagram 等可直接核对 ID 的规范路径。未验证的短链、通用网址或任意格式号不做猜测，不联网。清单只是候选，原链文本本身无法证明作者或下载历史。

同组支持二至三字母语言码及地区后缀的 SRT、ASS、VTT。B 站命名的 .danmaku.xml 可以随组，普通 .xml 还需前 4096 字节出现可识别的弹幕头。未解析外部实体。冲突沿用统一 (migrated_N)，普通文档、未匹配的 XML 和备份不随迁。

**F5**　Windows 仍拒绝能放进 8.3 的短名形状，包括 PROGRA~1 和多位数字别名。对形似短别名的字面短名仍采取保守拒绝。合集2025~2026、season~10 正常规划。源中非法或无法枚举的子目录、目标被普通文件阻挡的分支跳过，其他合格组保留。受保护根、目标联接和符号链接仍拒绝。

**F3**　菜单保持只读预览。执行底层的顺序为冻结 → 明确批准 → 准备目录 → 日志 begin → 暂存。不得在显示后重新扫描扩张清单。

| Windows | Python |
|---|---|
| New-MigrationSnapshot | migration_snapshot |
| Confirm-MigrationSnapshot -Approve | confirm_migration_snapshot(..., approve=True) |
| Initialize-MigrationDirectories | prepare_migration_directories |
| Invoke-MigrationJournal | migration_journal |

冻结最近已存在的父目录身份和缺失的相对分量。准备函数只接受已批准的快照，重验原清单中的源和目录，拒绝把别人抢建的目录当作本次结果。Windows 通过目录链句柄、CreateDirectoryW 逐层独占创建，Linux 代码使用目录描述符、mkdir、禁止跟随链接和身份复核。一次准备可复用本次新建的公共父目录。后续只能使用准备成功返回的新凭据。缺目录的快照不能直接开始日志。失败可能留下已建空目录，当前不会按名字删除，也未实现建目录中断的持久恢复。快照增加了缺失路径信息，旧测试日志不能充当新凭据。

## 结果与重放

原封不动运行独立验收包，基线 Python、PS 5.1 共 9 项守卫通过、17 项目标失败，PS 7 另有 5 项守卫通过、9 项目标失败。下表是最终结果，外部目标列只统计本轮 F1、F2、F3、F5。F5 仅 Windows。

| 本机环境 | 独立守卫 | 本轮外部目标 | F4 | S1–S3 含链接 | 产物与手选 | 目录 | S4a | S4b-1 |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| Python 3.14.3 在 Windows 跑 Linux 逻辑 | 4/4 | 7/7 | 0/1 | 42/42 | 50/50 | 8/8 | 13/13 | 18/18 |
| Windows PowerShell 5.1.26100.10248 | 5/5 | 8/8 | 0/1 | 42/42 | 50/50 | 8/8 | 13/13 | 18/18 |
| PowerShell 7.6.9 | 5/5 | 8/8 | 0/1 | 42/42 | 50/50 | 8/8 | 13/13 | 18/18 |

仓内五组各引擎 131 项通过。另有 Phase 0 Python 规则 26/26。NTFS 联接最初在沙箱内被拒，随后用获准的隔离临时目录重跑含链接矩阵。部分批次在打印完逐套结果后终端未退出，已结束这些会话，复核各套日志并独立重跑最后的 Phase 0 规则，退出码 0。本机原始日志在 Git 忽略的 `tests/phase0/artifacts/F1235-3c57b18/`，外部包结果用 before、final，入口用 *-menu-extra.txt。

在工作树根目录执行。独立包最后一行退出码应为 1，只有三条 F4_intent_records_planned_stage_leaf 失败才符合本检查点。不得对修复版加 -ExpectTargetFail。

```powershell
$env:VD_SOURCE = $PWD.Path
python -I -B -X utf8 tests/phase0/linux_rules.py
foreach ($engine in 'python','powershell','pwsh') {
    python -I -B -X utf8 tests/migration/check.py $engine --links
    foreach ($suite in 'outputs','parents','staging','journal') {
        python -I -B -X utf8 "tests/migration/$suite.py" $engine
    }
}
python -I -B -X utf8 tests/migration/menu.py
python -I -B -X utf8 tests/migration/menu.py --tools '..\release-35ace42\VD-Trial-35ace42'
powershell.exe -NoProfile -ExecutionPolicy Bypass -File '..\refactor-v17-gemini-review\regression-handoff\run_all.ps1' -SourceDir "$($PWD.Path)"
```

原生 Linux 在隔离普通用户环境从新提交源码根执行。外部包另在手边时将最后命令指向它。Windows 适配运行没有验证原生目录描述符、挂载、权限或 renameat2。

```sh
export VD_SOURCE="$PWD"
python3 -I -B -X utf8 tests/phase0/linux_rules.py
python3 -I -B -X utf8 tests/migration/check.py python --links
for suite in outputs parents staging journal; do
    python3 -I -B -X utf8 "tests/migration/$suite.py" python || exit 1
done
python3 -I -B -X utf8 tests/migration/menu.py
python3 -I -B -X utf8 ../refactor-v17-gemini-review/regression-handoff/test_f1_f5_python.py --source "$PWD" --suite all
```

据调度交接，Debian 13、内核 6.18.64、Python 3.12.16 的普通用户结果只覆盖旧 3c57b18。旧 Phase 0 6/6、S1–S3 42/42、S4a 13/13、S4b-1 18/18、模拟菜单和 DEB/host ping 通过，原有 51 项中通过 38、跳过 13。本轮未在原生 Linux 运行。Debian 12、Ubuntu 24.04、跨卷、真实断电、Tk、SSH 和真实在线下载均未验收。

## 停止点

下一轮单独处理 F4，先在意图中绑定实际尝试的暂存叶名，再验证中断、竞争、可信身份与恢复。名称不构成归属证明。未认证的 .part 必须保留。后续最终提交不能回退为检查后普通覆盖改名，缺少可靠独占语义就拒绝。整族未全部提交和验证前不得清源。若需回退本轮，先核对工作树，再从本文档开始按逆序 revert 至 3c57b18 的内容。不要反向操作任何用户目录。
