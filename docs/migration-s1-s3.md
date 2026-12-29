# 目录迁移 S1–S3 交接 · 暂停在只读预览

工作树 `<isolated-worktree>`，分支 `refactor/v17-phase0`。起点 e30dc84。阶段状态 HOLD。执行入口刻意关闭，禁止把这个中间版本发给用户或接回旧移动函数。没有进入 Phase 1。

## 提交与当前用户行为

| 提交 | 结果 |
|---|---|
| 1564757 | S1 先加共享合成用例。旧版设置子集 8 项，Python 失败 6 项，PS 5.1 与 7 各失败 7 项。Windows 额外接受了普通文件作为目录。历史风险见 [旧基线](phase0/migration.md) |
| d857dd7 | S2 默认回车、1 和非交互仅更改保存位置。0、空路径和无效回答不落配置。不再调用递归搬移，删除旧移动路径。包安装脚本同步修改预期。重放历史提交时读取同期 Python 测试 |
| a108288 | S3 新增只读计划、文件族和冲突命名。2 展示清单并返回，既不保存新目录，也不创建它 |
| aaa32c3 | 首次含链接矩阵两种 PS 均 39/40，硬链接原链被误收。修复后各 40/40，Python 40/40 |
| 6358e09 | 增加入口、源根链接、编码查询键检查。最终三组各 42/42 |

D 和 S → 4 共用入口。一次只做一个选择。原目录不可预览时仍可改到有效的新目录。预览不代表已经授权移动。当前没有“确认后搬移”的路径，也没有非交互搬移开关。真正的确认及执行由 S4 添加。

## 识别与拒绝规则

* 同一目录内仅接受符合默认标题加 [ID] 模式、唯一、非空且配有可核对原链的媒体。支持已经有 (migrated_N) 的名称。通过实际域名及地址中的 ID 比对 B 站 /video/BV…、av… 和 YouTube watch、youtu.be、shorts、live。ID 区分大小写。原链只读受限长度的文本，Windows 要求两行 InternetShortcut，Linux 要求下载器生成的六行 Type=Link、Name、URL 和 Icon，拒绝附加指令。
* 无原链、自定义模板、番剧或短链无法核对、其他站点、同名多主体、ID 不匹配、未完成分片等默认留在原处。旧产物无可靠归属清单，现有规则只能给出候选。不会发送网络请求补齐信息。语言字幕支持 srt、ass、vtt 和两字母开头的语言标记（如 zh-Hans）。其他附件不自动纳入。
* 检查同址、目标为上级、保护根、父路径链接、目录联接与成员硬链接。源中的链接不跟随，目标子路径包含链接时拒绝。嵌套目标不进入扫描。Windows 限本地路径，拒绝 UNC、短名别名和含 .. 的路径。Linux 不接受含 .. 的目录。输入真实完整路径。冲突比较保守地忽略大小写并规范化 Unicode，已分配计划内的名字也占位。任何成员冲突，全组统一追加同一编号，路径太长则整组跳过或拒绝预览。
* 计划不读取媒体内容。临时快照只观察文件状态，尚无并发安全保证。不能把路径检查当作防竞态措施。显示时只列相对路径、目标和统计，不打印原链内容。

## S4 接口和验收顺序

1. PowerShell 入口 `New-DownloadMigrationPlan` 生成 SourceRoot、TargetRoot、Families、Skipped。Families 和 Files 是只读集合，各文件带 Source、Target、Bytes、ModifiedUtcTicks。Python `plan_download_migration` 返回 NamedTuple 和 tuple，记录相对路径、大小、mtime_ns、设备及 inode。PS 对象字段本身仍可写，S4 需将决策内容绑定到确认快照并验证。不要用旧根和新根再次调用扫描器。现有测试在计划返回后加入文件，核对已确定清单未扩大。
2. 预览后显式确认，取消不改配置。执行仅接受已确认的计划。逐项重验目录边界、文件身份、目标路径和容量。Windows 需核对卷和文件 ID。Linux 需覆盖 bind mount、符号链接及目录替换。发生变化就跳过或停止，不能无提示改名。禁止以 os.replace 覆盖现有目标。
3. 复制到目标卷独占临时文件，校验内容，按不覆盖语义提交。整组成功前保留全部源数据。Linux 如需同步 .desktop 内部 Name，只对本次确认的目标副本生成新内容并校验，保留 URL。记录部分提交、清理失败和取消的恢复清单，确保重启可核对。不得删除不属于本任务的目录或文件。
4. S5 在原生系统验证跨卷、只读、空间不足、目标抢占、最后时刻链接置换、源变化、删除失败、终止恢复、取消、重试、配置与降级。真实 Debian / Ubuntu 和 Windows 通过后另行审阅，才考虑之后的重构阶段。

## 重放与证据

在隔离工作树根执行。测试仅使用临时合成文件。--links 需要可创建 NTFS 目录联接和硬链接，Linux 对应符号链接和硬链接。没有权限时去掉该参数会少 6 项，不能将简化结果作为完整通过。开发测试用本机 Python 3.14。菜单使用指定本地工具目录中的 5 个独立可执行文件，禁止使用日常安装目录。

```powershell
python -I -B -X utf8 tests/migration/check.py python --links
python -I -B -X utf8 tests/migration/check.py powershell --links
python -I -B -X utf8 tests/migration/check.py pwsh --links
python -I -B -X utf8 tests/migration/menu.py
python -I -B -X utf8 tests/migration/menu.py --tools '..\release-35ace42\VD-Trial-35ace42'
```

本机证据在 `tests/phase0/artifacts/S123-20261229-101246/`，Git 忽略原始日志。对应产品提交 6358e09。实际 Windows BAT 跑 S → 4 预览、D 取消和 D 回车，文件对不变。Python main 同一路径，模拟输入、依赖、后台维护和剪贴板。PS 5.1、7 各跑三脚本 12 条路由与快捷参数检查。旧 8bb263a 和当前 6358e09 的 Python 规则各 26 项通过，前者包含旧断言，后者验证非交互不移动，未重复计数。

Python 在 Windows 上导入 Linux 代码，用空 fcntl 占位，链接为 NTFS 目录联接和硬链接。尚未进行 Linux 原生权限、符号链接、挂载、Tk/SSH、包安装或降级验收。未重复无关 GPU、浏览器、网络和媒体性能测试。

## 回滚

当前工作树无迁移执行，未搬移用户数据。若需回退代码，优先从 e30dc84 创建单独对照工作树。需保留本分支历史时，先核对干净状态和本批提交，再按逆序逐个 git revert，包括最后的文档提交。回到 e30dc84 会恢复有数据风险的旧操作，禁止以此作为用户迁移修复版本。不要对用户目录执行反向移动或重置配置。
