# S 轨道，迁移安全复现

以下为历史基线。旧问题脚本仅在隔离的 `e30dc84` 快照中运行。开发分支已移除旧的移动入口，见 [S1–S3 交接与新断言](../migration-s1-s3.md)。

这两个脚本只在新建的临时目录中创建合成文件，退出自动清理。独立手动执行，不放入永久通过门槛。输出 REPRODUCED 表示问题存在，修复时应将相关断言反转，替换为安全回归。

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File tests/phase0/repro_migration.ps1
python -B -X utf8 tests/phase0/repro_migration.py
```

Windows 运行 downloader.ps1 的 Set-DownloadDirectoryWithMigration，Linux 运行 video_downloader.py 的 change_download_dir。模拟确认时按回车，同时在旧目录添加一个文件。两个入口预览有 3 项，实际移动 4 项。personal.doc 和预览后新增的文件都被带走。原目标 clip.mp4 未变，但 clip (migrated_1).mp4 没有同名 .url 或 .desktop。旧 tests/test_linux_titles_proxy_migrate.py 第 90–118 行把分离命名作为正确预期。另有非交互默认迁移行为，需要独立覆盖。

Python 复现还在 _unique_dest_path 返回前注入一个同名竞争文件，随后实际 _move_file_safe 使用 os.replace 将它覆盖。这是确定性故障注入，未进行真实并发或跨卷试验。Windows 上运行 Linux 代码并不验证 POSIX 文件系统语义。

## Phase 1 前建议独立处理

1. S1 冻结旧行为样本，新增期望安全行为用例。在目标提交前将 Linux 旧测试中冲突命名和非交互意图分开处理。保留中文、嵌套目标、防覆盖和目录保护断言。
2. S2 仅修改保存位置为默认选项。取消不落配置。非交互迁移必须显式授权。预览、确认、执行复用同一计划，新文件不得加入。检查受保护根、同一目录、链接和路径别名。
3. S3 识别可靠归属的媒体及同名原链、语言字幕。未知和歧义默认留在原处，任何成员冲突整组同后缀，保留相对目录。补齐仅原链冲突、仅字幕冲突、长名、大小写测试。
4. S4 提交目标时强制不覆盖，测试检查后竞争、源文件变化、跨卷、磁盘满、权限、占用和取消。整组校验和提交前保留源数据。中断、源删除失败要能核对和恢复，禁止无提示覆盖或丢失。
5. S5 实机双端失败恢复、重试、配置和降级回归。单独审核行为变更后才合入后续基线，不把旧问题的复现成功标作通过安全验收。
