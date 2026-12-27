# video-downloader 工程审计与复测指南

审阅范围为 [steamwood/video-downloader 的 main 快照](https://github.com/steamwood/video-downloader/commit/9276f1ed97ba4a1f40020c97862fbd53cb691ef9)，版本标识 v1.6.0，基线 `9276f1ed97ba4a1f40020c97862fbd53cb691ef9`。GitHub 接口、本地克隆和交付前的远程查询一致。全部改动在本地分支 `audit/local-fixes`，另有只读用途的 detached 基线工作树。没有推送、发布、合并或删除远程内容。未修改版本号。

**审阅结论**　优先核对同名成片、取消行为和 Cookie 同步范围。本地测试已覆盖 Linux 下载、桌面任务和安装包，以及 Windows 的独立函数与消息协议。发布前仍需 Windows 桌面和允许安装扩展的浏览器验证。

## 入口、依赖与数据流

基线跟踪 38 个文件，无项目测试目录和自动化测试工作流。现有目录按交付平台拆分，保留批处理文件、清单、扩展 ID、原有配置文件名和命令行入口。

| 入口 | 实际职责与依赖 |
| --- | --- |
| `启动下载器.bat` → `downloader.ps1` | Windows PowerShell 5.1 STA，终端菜单、WinForms 工作台、组件部署、任务池、字幕和后处理。以程序目录下的 launcher.json、yt-dlp.conf 和工具为主 |
| Chromium / Firefox 伴侣 | MV3 的 content.js、popup.js、右键菜单 → background.js → com.steamwood.videodownloader。两份脚本独立随包分发，共用同一批测试 |
| Windows 浏览器宿主 | B 菜单编译注册 C# 宿主，cmd 可调编译器或回退 PowerShell。宿主把任务交给 gui_downloader.ps1 的 WPF 队列。C# 另有字幕翻译入口 |
| Linux | `linux/video_downloader.py` 提供菜单、带链接模式、Tk 工作台或终端选轨。`linux/native_host.py` 用 `--gui-job` 启动极简 Tk 窗口。共享 vd_common.py 统一站点、文件权限和 IPC 目录处理 |
| Debian 包 | `linux/build_deb.py` 用 Python 标准库生成 all 架构包和五份宿主清单。依赖 Python ≥3.8、FFmpeg、curl、CA 证书，Tk 用于图形界面，aria2 和 Deno 按功能启用。yt-dlp 自身支持的运行环境取决于所用版本 |

未拆分两份大型 PowerShell 脚本，避免改变部署和入口。Windows、Linux 各自保留平台相关的进程和界面逻辑。一次小型共享模块替代 Linux 两处相互偏离的整串 URL 匹配。

## 按影响排序的发现与处理

严重程度按数据丢失、凭证暴露、任务中断及恢复成本评估。静态发现与实际复现分列，未对真实站点做攻击性测试。

| 级别 | 证据和影响 | 本分支处理 |
| --- | --- | --- |
| 高 | 直接链接先选 1 再选 6，1.5 秒自制片的原文件从视频加音频变成仅视频。yt-dlp 复用原路径，后处理原地去音轨 | 各平台纯视频请求给标题追加 `[VideoOnly]`，默认模板分开命名。Linux 回归检查原片字节不变并独立探测两份输出。自定义模板限制见下文 |
| 高 | Linux 宿主根据公共临时目录实例文件中的 PID 对不同链接发送进程组终止信号。代码审查确认，未向无关进程发信号 | 改为不同任务独立开窗，最近同一视频的交互请求尝试聚焦。用户私有目录、文件锁、进程参数检查。模拟任务确认没有 killpg，真实急停仅操作受测任务 |
| 高 | Linux 非交互清理删除夹具目录内的无关 `.part`。Windows WPF 取消时按时间递归清理，重定向终端默认同意 | 无人确认时保留分片，交互清理限制在当前目录、列全路径、默认否。WPF 取消保留下载分片 |
| 高 | Linux 解析无效 `--gui-job` 也删除指定文件。站点字段参与目录拼接，临时 Cookie 路径可由作业指定。Windows 窗口关闭会删除传入的任务路径 | 从网址重新识别站点，收窄可消费的会话文件和可清理任务文件范围。Linux 站点子目录检查软链接，快捷方式原子替换。Windows 收件箱只处理宿主格式文件 |
| 高 | 两种扩展都按整串文本识别网站，查询参数就能触发错站判断。YouTube 分支还读取整个 google.com 域。宿主采信消息站点 | 按主机名及子域边界分类，拒绝含登录信息、控制字符等异常链接。YouTube 只查询 youtube.com 域，屏蔽非法 Netscape 字段及脚本合成点击。访客回归使用模拟 Cookie |
| 高 | Linux 复制权限 0644 的 Cookie 后临时副本仍是 0644。桌面任务结束流程未回收全部会话文件。三条 aria2 参数构造路径关闭证书检查 | Cookie 和状态文件从创建起使用 0600，IPC 目录 0700，失败及退出时清理。Windows 会话文件在正常关闭或派发失败时回收。aria2 开启证书校验，菜单不显示代理地址。Linux 组件下载限制 HTTPS 重定向并隔离更新临时文件 |
| 中 | 0.7 秒自制片去音轨后不足 4096 字节，旧逻辑丢弃有效结果并报告成功 | 去掉体积下限，Linux 用 ffprobe 校验视频及音轨后替换，失败保留原片并上报。Windows 检查成功退出和非空文件，两个函数均有实际 FFmpeg 测试 |
| 中 | Linux 无效参数退出 0，解析时只读 stdout、stderr 满时可阻塞，Windows GUI 的同步 ReadToEnd 发生在超时判断前 | 带 URL 的命令区分成功、失败、用法错误及中断。同步排空两个输出流或合流处理。测试包含 1 MB stderr、超时、404、部分失败与取消后重试 |
| 中 | Linux 直链格式的编码字段为 null，工作台删掉全部选项。多集共用字幕目录，失败可复用上集 SRT。结果记录用固定分隔符 | 区分未知和明确缺失的轨道，保留内嵌音轨选项。字幕按请求隔离、校验并传播错误，同名字幕成片停止覆盖。新记录采用 JSON，仍可读旧记录 |
| 中 | Linux Tk 后台线程直接注册回调，实际下载结束后窗口可能不关闭，临时凭证留存。源代码宿主无可执行位，注册菜单显示的扩展目录错误 | Tk 主线程消费队列，所有关闭入口协调停止与清理。缺少桌面时明确返回错误。修正权限、源码路径与诊断显示 |
| 中 | 旧包构建器递归包含扩展目录中任意文件。关闭 Linux 自动更新仍检查若干组件 | 明确列出两套扩展所需资源，缺失时报错。支持 SOURCE_DATE_EPOCH。关闭更新后跳过后台版本请求，已有系统核心不会因过旧自动替换 |
| 低 | Linux 每次媒体探测启动三个 ffprobe 进程 | 单次 JSON 查询获取宽高、时长和音频信息。另在写入后做必要的输出校验 |

## 复现环境和结果

Debian 13 x86_64，Python 3.12.14、yt-dlp 2026.12.12、FFmpeg / ffprobe 7.1.5、aria2 1.37.0、Node 24.22.3、Mono 6.12、PowerShell 7.4.19、dpkg-deb 1.22.22、Ruff 0.17.8。测试工具安装在临时环境，未修改系统软件包或真实用户配置。

媒体均由 FFmpeg 的 color、testsrc2 和 anullsrc 生成，仅有测试画面和静音音轨。字幕由测试代码写入，模拟凭证无实际账号。临时 HOME、临时下载目录、回环 HTTP、专用 Xvfb 显示。未下载受保护音乐，未测试绕过访问限制。

### 复测命令

在仓库根目录、已装上述工具的 Linux 环境执行。无虚拟显示时省略 VD_TEST_DISPLAY，Tk 用例会跳过。缺工具时检查 unittest 的 skip 输出。不要将 VD_TEST_DISPLAY 指向正在工作的真实桌面。

```bash
Xvfb :88 -nolisten tcp -screen 0 1024x768x24 &
VD_TEST_DISPLAY=:88 python3 -Werror::ResourceWarning -m unittest discover -s tests -v
for file in chrome-extension/*.js firefox-extension/*.js; do node --check "$file"; done
node --test tests/extensions.test.js
pwsh -NoProfile -File tests/windows.ps1
ruff check --select E4,E7,E9,F linux tests
python3 -m compileall -q linux tests
git -c core.whitespace=cr-at-eol diff --check 9276f1ed97ba4a1f40020c97862fbd53cb691ef9
```

使用独立基线工作树比较关键用例。旧版测试预期会失败。基线测试使用临时目录，不在旧版运行新增的模拟宿主多实例用例。

```bash
git worktree add --detach ../baseline 9276f1ed97ba4a1f40020c97862fbd53cb691ef9
VD_SOURCE="$PWD/../baseline" PYTHONPATH=tests python3 -m unittest -v \
  test_media.Media.test_short_video_only test_media.Media.test_video_only_keeps_previous_download \
  test_media.Media.test_studio_headless test_boundaries.Boundaries.test_noninteractive_cleanup
VD_SOURCE="$PWD/../baseline" node --test tests/extensions.test.js
VD_SOURCE="$PWD/../baseline" python3 tests/probe_benchmark.py
python3 tests/probe_benchmark.py
```

| 验证 | 结果 |
| --- | --- |
| Python unittest | 32 项通过，无跳过。涵盖 CLI 菜单、批量去重、失败退出码、MP3、无声、选轨、CPU 硬压与 MKV 软字幕、受控取消、配置、IPC、Tk、宿主及打包。详见 final.log |
| Chromium 和 Firefox 脚本 | JS 语法检查通过，Node VM 模拟浏览器 API 的 6 项测试基线均失败，修复后全部通过 |
| Windows 相关 | Mono 编译 C#，对 C# 进程和 PowerShell 备用宿主发送二进制 ping、非法链接及后续 ping。两项包含在上面的 32 项中。另用 PowerShell 解析三个脚本，抽取独立函数验证站点、路径、短片及超时，三份均通过 |
| Debian 包 | 构建器自检、dpkg-deb 解包、权限及五份清单、维护脚本语法、解包入口版本与宿主 ping 通过。未执行系统安装或卸载 |
| 静态检查 | Python 编译、Ruff 指定规则、Git 空白检查通过。未对全部风格规则清零，仍有旧式类型注解、宽泛异常处理等可维护性问题 |

媒体探测每版预热一次后各计时 9 次，返回值均为 `(96, 64, 0.7, 'aac')`。基线调用 ffprobe 27 次，中位 459.95 ms。本分支调用 9 次，中位 156.56 ms。此数据只反映当前机器的单次探测，不能推算外网下载速度。原始样本在 probes.log。

```bash
export SOURCE_DATE_EPOCH=1798293186
python3 linux/build_deb.py --out /tmp/vd-review.deb
python3 linux/build_deb.py --out /tmp/vd-review2.deb
cmp /tmp/vd-review.deb /tmp/vd-review2.deb
dpkg-deb --info /tmp/vd-review.deb
dpkg-deb -c /tmp/vd-review.deb
```

同环境两次构建逐字节相同。SHA-256 为 `a2a561c977ca718646c51280b2545e3bf28f68f641251f367b940be8b5598c53`。仅用于本次复测，没有发布安装包。

## 仍需注意的风险与未验证范围

1. **文件名冲突**。纯视频会改变标题元数据和默认文件名。自定义模板若不含完整标题、截断后缀或固定文件名，仍可能复用已有路径。并发写同名文件、共享目录内的链接替换竞争也未完全消除。请使用独立目录或含完整标题的模板。
2. **凭证和信任边界**。扩展仍有 cookies 与广泛主机权限。通用站点匹配 Cookie、已有的 Google 凭证、明文代理、含令牌的原链、崩溃残留、命令行参数以及同一用户下的其他进程均需注意。旧凭证不会自动擦除。Windows 继承本地目录 ACL。安装和配置目录应仅允许可信用户写入。自动更新仍缺少独立签名或固定摘要验证。
3. **平台联调**。实际 Chromium 156 尝试加载时被管理员策略拒绝，截图见 chromium-policy.png。未修改策略。未实测 Firefox、Chrome、Edge、Brave 浏览器与宿主完整联动，未在真实账号上验证登录。Linux 虚拟桌面的真实宿主到 Tk、yt-dlp、FFmpeg 链路已单独验证。
4. **Windows 和硬件**。未在 Windows 10/11 实测批处理、PowerShell 5.1、注册表注册、WPF / WinForms、Win32 焦点及并发队列。Windows 后处理的部分异常仍可能只有提示。未验证 GPU、ARM、其他发行版、纯 Wayland、真实平台播放列表、在线更新、翻译服务和限流场景。Linux 极简窗口采用独立窗口策略，重复聚焦依赖 xdotool 和桌面环境。
5. **建议发布前复测**。在 Windows 临时目录用 B 菜单重新编译注册，在允许扩展的隔离浏览器中用自制素材验证同一视频重复点击、第二任务入队、取消和关闭清理。在支持的硬件上迭代 GPU 回退，并为下载组件补齐可信来源校验。本分支不包含远程操作。
