# Phase 0 重放指南

从独立 worktree 根目录执行。当前目录的测试程序会用 `git archive` 白名单解出指定的本地可信提交，仅运行临时副本，忽略产品工作树里所有未提交修改。默认 `--ref HEAD`。测试代码则以当前磁盘版本为准，先检查 `git status -sb`。保存用例的版本是 tests/phase0/cases.json 里的 baseline。参阅 [产品与 UI 约束](baseline.md)、[迁移风险](migration.md) 和 [实测记录](results.md)。

## Windows

开发测试需要 Python、Node 和原生 Windows PowerShell 5.1，宿主编译用现有 Framework64 v4 csc.exe。PS7 可选，仅作第二套回归。未给用户包增加依赖。

```powershell
python -I -B -X utf8 tests/phase0/replay.py --ref 8bb263a
```

上述命令跑配置、媒体、快捷模式、站点与扩展契约，检查两种宿主和包结构。完整本地验收使用已经备好的工具目录，按白名单仅复制 yt-dlp、ffmpeg、ffprobe、aria2c、deno 的 exe，不拷贝目录本身或其中的配置。使用隔离副本，不要指向日常安装。真实窗口测试只在有可交互桌面时加 --desktop。

```powershell
python -I -B -X utf8 tests/phase0/replay.py --ref 8bb263a --tools '..\release-35ace42\VD-Trial-35ace42' --desktop --runs 20
```

公开版更新菜单另跑。该脚本从本地 Git 读取 659632c 和候选的根脚本，模拟远端标签、传输和确认，实测旧版菜单的解析、替换、备份与回滚。候选内容须与公开版不同。没有连接 GitHub 或改写任何实际安装。

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File tests/phase0/updater.ps1 -Candidate 8bb263a
pwsh.exe -NoProfile -File tests/phase0/updater.ps1 -Candidate 8bb263a
```

后续对照将 --ref 换成候选提交。首次接入新模块时同步审阅 package_probe.py 的白名单和测试导入位置，尤其是有意拆分的文件。Windows 自更新脚本仍须从根目录独立加载。避免在已安装的目录内运行测试。不得将未知来源的 Git 快照作为测试代码执行。

* 入口测试用新 TEMP、HOME、APPDATA、XDG、下载目录和组件 PATH。合成 launcher.json 关闭自动更新并标记各组件近期已检查。临时 yt-dlp.conf 追加隔离选项。BAT 输入重定向，避免读剪贴板。服务器只对回环地址上的单一合成视频提供服务。单测中注入下载器返回失败以取得完整参数，没有发起对应站点请求。
* 两个宿主先校验 ping.baseDir 与图形脚本存在，再测试无效消息和后续 ping。不注册浏览器，不投递有效任务。WPF 只在 PreviewMode 和 ScreenshotOut 下运行，跳过实例登记和关闭互斥量路径，收件箱根在独立 TEMP。不能去掉 ScreenshotOut 做真实投递。后续生命周期验收须另用专属 Mutex、Inbox、宿主 ID、测试注册项和独立浏览器配置。
* WinForms 直接从真实脚本的 AST 加载函数，输入合成格式和 CPU 选项，通过进程内计时器触发默认按钮，只截取被测控件。WPF 用内置示例数据，截图中登录态、视频、进度与队列均为演示。
* 启动测量从创建 cmd 进程到观察到菜单最后一行的 [Q]，随后发送 q。记录样本、中位数和最近秩 P95。重定向下不能依赖 Read-Host 及时显示提示，故仅计菜单输出耗时。比较时使用相同主机、组件和样本量。WPF 日志含截图等待与关闭，不作为首次可操作时间。菜单提示变动需同步审查时间采样标志。

## Linux

在独立 Debian / Ubuntu 开发环境从相同提交重放，使用已具备 Node、Python、FFmpeg 等测试工具的环境。原测试中部分依赖缺失会 skip，须保留完整日志与跳过清单。开发测试建议 Python 3.10+，最低运行时 3.8 的验证另做，旧测试存在多行带括号的 with 语法。

```sh
python3 -I -B -X utf8 tests/phase0/replay.py --ref 8bb263a
```

Linux 分支另外调用现有 unittest discover。默认不转发真实 DISPLAY、DBus 和个人浏览器环境，不能由此宣称验证了 Tk。Tk、SSH、包安装和升级测试分别在专用环境做。不要在日常主机直接运行 tests/linux_e2e_deb.sh，其中会安装、移除软件包和创建用户。容器升级脚本当前仅针对特定版本。

## 证据与交接

每次生成 tests/phase0/artifacts/时间戳/replay.log，桌面测试另存四张 PNG。该目录在 Git 中忽略，截图含变化的临时路径，分享前去除个人路径。不要将日志或截图加入下载器安装包。生成物只在临时目录或内存中，结束自动清理。真实线上行为、安装或硬件测试需单独记录，不得由 PASS selected checks 推断。

风险复现按 [独立说明](migration.md) 单跑。复现旧问题成功不等于产品安全。
