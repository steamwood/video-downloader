# ============================================================================
# 9. Interactive Menus & Main Loop
# ============================================================================
function Invoke-LauncherSelfUpdate($state) {
    Write-Host "`n正在检查启动器最新版本（当前: $AppVersion）..." -ForegroundColor Cyan
    $cArgs = New-CurlArgs $state @('-sI', '-L', '--max-time', '8', '-o', 'NUL', '-w', '%{url_effective}', "https://github.com/$AppRepo/releases/latest")
    $effUrl = (& curl.exe @cArgs 2>$null) -join ''
    if ($effUrl -notmatch '/releases/tag/([^/\s]+)$') {
        Write-Host "[提示] 无法连接 GitHub 检查启动器更新（网络受限可按 P 配置代理）。" -ForegroundColor Yellow
        return
    }
    $remoteTag = $Matches[1].Trim()
    $state.LauncherLastCheck = [DateTimeOffset]::Now.ToString('o')
    if (-not (Test-RemoteVersionNewer $remoteTag $AppVersion)) {
        $state.LauncherAvailableVersion = ''; Save-LauncherState $state
        Write-Host "[最新] 启动器已是最新版本 ($AppVersion)。" -ForegroundColor Green
        return
    }
    $state.LauncherAvailableVersion = $remoteTag; Save-LauncherState $state
    Write-Host "[发现新版启动器] $AppVersion -> $remoteTag" -ForegroundColor Yellow
    if (-not (Read-YesNoPrompt "是否立即在线更新启动器至 $remoteTag？（旧版将自动备份为 downloader.ps1.bak）" $true)) { return }

    $tmpPs  = Join-Path $BaseDir 'downloader.ps1.new'
    $bakPs  = Join-Path $BaseDir 'downloader.ps1.bak'
    $curPs  = Join-Path $BaseDir 'downloader.ps1'
    $rawUrl = "https://raw.githubusercontent.com/$AppRepo/$remoteTag/downloader.ps1"
    if (-not (Invoke-GitHubDownload $state $rawUrl $tmpPs 10)) {
        if (Test-Path -LiteralPath $tmpPs) { Remove-Item -LiteralPath $tmpPs -Force -ErrorAction SilentlyContinue }
        Write-Host "[失败] 下载新版启动器失败，请检查网络或代理。" -ForegroundColor Red
        return
    }
    # Validate syntax with PowerShell 5.1 AST before touching the live script!
    $t = $null; $e = $null
    [void][System.Management.Automation.Language.Parser]::ParseFile($tmpPs, [ref]$t, [ref]$e)
    if ($e.Count -gt 0 -or (Get-Item -LiteralPath $tmpPs).Length -lt 50000) {
        Remove-Item -LiteralPath $tmpPs -Force -ErrorAction SilentlyContinue
        Write-Host "[失败] 下载的文件完整性或语法校验未通过，已中止升级。" -ForegroundColor Red
        return
    }
    try {
        Copy-Item -LiteralPath $curPs -Destination $bakPs -Force
        Move-Item -LiteralPath $tmpPs -Destination $curPs -Force
        $state.LauncherAvailableVersion = ''
        $state.LauncherLastCheck = [DateTimeOffset]::Now.ToString('o')
        Save-LauncherState $state
        Write-Host "[完成] 启动器已升级至 $remoteTag（旧版已备份至 downloader.ps1.bak）！" -ForegroundColor Green
        Write-Host "请关闭并重新打开启动器以生效。" -ForegroundColor Yellow
    } catch {
        Write-Host "[失败] 替换脚本失败: $_" -ForegroundColor Red
        if (Test-Path -LiteralPath $tmpPs) { Remove-Item -LiteralPath $tmpPs -Force -ErrorAction SilentlyContinue }
    }
}

function Show-UpdateManager($state) {
    Sync-BackgroundMaintenance -state $state -WaitMs 1500
    while ($true) {
        Sync-BackgroundMaintenance -state $state -WaitMs 0
        $bakPs = Join-Path $BaseDir 'downloader.ps1.bak'
        $hasBak = Test-Path -LiteralPath $bakPs
        Write-Host ""
        Write-Host "================ 更新管理 ================" -ForegroundColor Cyan
        $lNote = if ($state.LauncherAvailableVersion -and $state.LauncherAvailableVersion -ne $AppVersion) { " [发现新版 $($state.LauncherAvailableVersion)]" } else { '' }
        Write-Host "  启动器 : $AppVersion$lNote  (GitHub: $AppRepo)" -ForegroundColor $(if ($lNote) { 'Yellow' } else { 'Cyan' })
        Write-Host "  yt-dlp : $($script:VersionStatus)" -ForegroundColor White
        $dTxt = if ($state.DenoPendingUpdate) { '已预约（下次启动自动更新）' } elseif ($state.DenoAvailableVersion) { "有新版 $($state.DenoAvailableVersion)（未预约）" } else { '已是最新（每周后台静默检测）' }
        $fTxt = if ($state.FfmpegPendingUpdate) { '已预约（下次启动自动更新）' } elseif ($state.FfmpegAvailableVersion) { "有新版 $(Format-CompactDate $state.FfmpegAvailableVersion)（未预约）" } else { '已是最新（每月后台静默检测）' }
        $aTxt = if (-not $script:Aria2LocalVer) { '未安装（按 [4] 可立即安装，约 2.4MB）' }
            elseif ($state.Aria2PendingUpdate) { "v$($script:Aria2LocalVer) - 已预约（下次启动自动更新）" }
            elseif ($state.Aria2AvailableVersion) { "v$($script:Aria2LocalVer) - 有新版 $($state.Aria2AvailableVersion)（未预约）" }
            elseif ($state.UseAria2) { "v$($script:Aria2LocalVer) - 已是最新（每月后台检测 · 智能多线程开）" }
            else { "v$($script:Aria2LocalVer) - 已是最新（每月后台检测 · 已在 [S] 中关闭）" }
        Write-Host "  Deno   : $($script:DenoLocalVer) - $dTxt" -ForegroundColor $(if ($state.DenoPendingUpdate -or $state.DenoAvailableVersion) { 'Yellow' } else { 'Gray' })
        Write-Host "  FFmpeg : $(Format-CompactDate $script:FfmpegLocalVer) - $fTxt" -ForegroundColor $(if ($state.FfmpegPendingUpdate -or $state.FfmpegAvailableVersion) { 'Yellow' } else { 'Gray' })
        Write-Host "  aria2c : $aTxt" -ForegroundColor $(if ($state.Aria2PendingUpdate -or $state.Aria2AvailableVersion) { 'Yellow' } elseif ($script:Aria2LocalVer -and $state.UseAria2) { 'Green' } else { 'Gray' })
        Write-Host "------------------------------------------" -ForegroundColor DarkGray
        Write-Host "  [1] 立即检查并更新 yt-dlp"
        Write-Host "  [2] $(if ($state.DenoPendingUpdate) { '取消预约' } else { '预约' }) Deno 在下次启动时自动更新"
        Write-Host "  [3] $(if ($state.FfmpegPendingUpdate) { '取消预约' } else { '预约' }) FFmpeg 在下次启动时自动更新"
        if ($script:Aria2LocalVer) {
            Write-Host "  [4] $(if ($state.Aria2PendingUpdate) { '取消预约' } else { '预约' }) aria2c 在下次启动时自动更新"
        } else {
            Write-Host "  [4] 立即安装 aria2c 多线程下载加速引擎（约 2.4MB）"
        }
        Write-Host "  [5] 立即检测 Deno / FFmpeg / aria2c 是否有新版（仅检测不下载）"
        Write-Host "  [6] 检查并在线更新启动器脚本本身（自动备份可回滚）" -ForegroundColor Green
        if ($hasBak) { Write-Host "  [7] 一键回滚启动器到更新前备份 (downloader.ps1.bak)" -ForegroundColor Yellow }
        Write-Host "  [0] 返回主界面"
        Write-Host ""

        switch ((Read-Host "请选择操作 [0-$(if ($hasBak) { '7' } else { '6' })]").Trim()) {
            '1' { Invoke-YtDlpUpdate -state $state }
            '2' {
                $state.DenoPendingUpdate = -not $state.DenoPendingUpdate; Save-LauncherState $state
                Write-Host $(if ($state.DenoPendingUpdate) { '[已预约] 下次启动将自动更新 Deno。' } else { '[已取消] 已取消 Deno 更新预约。' }) -ForegroundColor Green
            }
            '3' {
                $state.FfmpegPendingUpdate = -not $state.FfmpegPendingUpdate; Save-LauncherState $state
                Write-Host $(if ($state.FfmpegPendingUpdate) { '[已预约] 下次启动将自动更新 FFmpeg。' } else { '[已取消] 已取消 FFmpeg 更新预约。' }) -ForegroundColor Green
            }
            '4' {
                if (-not $script:Aria2LocalVer) {
                    [void](Invoke-Aria2InstallUpdate -state $state -BannerLabel '组件安装')
                } else {
                    $state.Aria2PendingUpdate = -not $state.Aria2PendingUpdate; Save-LauncherState $state
                    Write-Host $(if ($state.Aria2PendingUpdate) { '[已预约] 下次启动将自动更新 aria2c。' } else { '[已取消] 已取消 aria2c 更新预约。' }) -ForegroundColor Green
                }
            }
            '5' {
                Check-DenoUpdate -state $state -VerboseOutput
                Check-FfmpegUpdate -state $state -VerboseOutput
                Check-Aria2Update -state $state -VerboseOutput
            }
            '6' { Invoke-LauncherSelfUpdate -state $state }
            '7' {
                if (-not $hasBak) { Write-Host "未找到本地备份文件 downloader.ps1.bak。" -ForegroundColor Red }
                elseif (Read-YesNoPrompt '确认将启动器回滚为更新前的备份版本？' $true) {
                    $curPs = Join-Path $BaseDir 'downloader.ps1'
                    Copy-Item -LiteralPath $bakPs -Destination $curPs -Force
                    Write-Host "[已回滚] 已恢复至更新前版本，请重启启动器生效！" -ForegroundColor Green
                }
            }
            '0' { return }
            ''  { return }
            default { Write-Host "无效选项。" -ForegroundColor Red }
        }
    }
}

function New-DesktopShortcut([string]$targetFolder = '') {
    if ([string]::IsNullOrWhiteSpace($targetFolder)) {
        $targetFolder = [Environment]::GetFolderPath('Desktop')
    }
    if (-not (Test-Path -LiteralPath $targetFolder)) {
        Write-Host "[失败] 未找到目标目录: $targetFolder" -ForegroundColor Red
        return $false
    }
    $lnkPath = Join-Path $targetFolder '视频下载器.lnk'
    $scriptPath = Join-Path $BaseDir 'downloader.ps1'
    $psExe = Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe'
    try {
        $ws = New-Object -ComObject WScript.Shell
        $sc = $ws.CreateShortcut($lnkPath)
        $sc.TargetPath = $psExe
        $sc.Arguments = "-STA -NoProfile -ExecutionPolicy Bypass -File `"$scriptPath`""
        $sc.WorkingDirectory = $BaseDir
        $sc.Description = 'yt-dlp 视频下载器 (B站 / YouTube / 全站)'
        if (Test-Path -LiteralPath $IconFile) {
            $sc.IconLocation = "$IconFile,0"
        }
        $sc.Save()
        Write-Host "[完成] 已创建快捷方式: $lnkPath" -ForegroundColor Green
        return $true
    } catch {
        Write-Host "[失败] 创建快捷方式失败: $_" -ForegroundColor Red
        return $false
    }
}

function Show-DeviceDiagnostics($state) {
    Write-Host ""
    Write-Host "================ 本机硬件与环境适配诊断 ================" -ForegroundColor Cyan
    $osVer = [Environment]::OSVersion.VersionString
    $is64  = [Environment]::Is64BitOperatingSystem
    Write-Host "  操作系统 : $osVer ($(if ($is64) { '64位 · 正常' } else { '32位 · 不兼容!' }))" -ForegroundColor $(if ($is64) { 'Green' } else { 'Red' })
    Write-Host "  逻辑核心 : $([Environment]::ProcessorCount) 线程" -ForegroundColor White

    $encs = @(Get-AvailableEncoders)
    Write-Host "  字幕硬压 : 已自动适配以下加速引擎（排名越靠前越快）：" -ForegroundColor White
    for ($i = 0; $i -lt $encs.Count; $i++) {
        $tag = if ($i -eq 0) { '[默认首选]' } else { '[备选]' }
        Write-Host "    $tag $($encs[$i].Label)" -ForegroundColor $(if ($i -eq 0 -and $encs[$i].IsGpu) { 'Green' } else { 'Gray' })
    }
    if (Test-HasDualNvenc) {
        Write-Host "  双核并行 : 已解锁双 NVENC 硬件引擎（支持超长片双路分段 & 批量 2 路并行压制）" -ForegroundColor Green
    } else {
        Write-Host "  并行模式 : 批量/多 P 支持边下边压流水线与双路并发下载（自动适配本机算力）" -ForegroundColor DarkCyan
    }

    $sysProxy = Get-SystemProxyAddress
    $effProxyDiag = if (-not [string]::IsNullOrWhiteSpace($state.Proxy)) { $state.Proxy } else { $sysProxy }
    $proxyDisp = if ($state.Proxy) { '手动指定' } elseif ($sysProxy) { '自动跟随系统代理' } else { '直连（未检测到系统代理）' }
    Write-Host "  网络代理 : $proxyDisp" -ForegroundColor Gray
    $ariaDiag = if (-not $script:Aria2LocalVer) { 'aria2c 未安装（使用 yt-dlp 原生 10M 分块，可在 [U] 安装）' }
        elseif (-not $state.UseAria2)           { "aria2c $($script:Aria2LocalVer) 已关闭（可在 [S] 重新开启）" }
        elseif ($effProxyDiag -match '(?i)^socks') { "aria2c $($script:Aria2LocalVer)（当前 SOCKS 代理将自动回退原生 10M 分块）" }
        else                                    { "智能分流（YouTube 自动原生 10M 防限速 | B站 aria2c 4线程 | 其它直链站 8线程）" }
    Write-Host "  下载引擎 : $ariaDiag" -ForegroundColor $(if ($script:Aria2LocalVer -and $state.UseAria2) { 'Green' } else { 'Gray' })

    try {
        $rootDrive = [System.IO.Path]::GetPathRoot($state.DownloadDir)
        $di = [System.IO.DriveInfo]::new($rootDrive)
        $freeGb = [Math]::Round($di.AvailableFreeSpace / 1GB, 1)
        Write-Host "  保存位置 : $($state.DownloadDir)（所在盘可用空间 $freeGb GB）" -ForegroundColor $(if ($freeGb -lt 5) { 'Yellow' } else { 'Gray' })
    } catch {
        Write-Host "  保存位置 : $($state.DownloadDir)" -ForegroundColor Gray
    }
    Write-Host "========================================================" -ForegroundColor Cyan
}

function Show-FirstRunWelcome($state) {
    if (-not [Console]::IsOutputRedirected) { try { Clear-Host } catch {} }
    Write-Host "============================================================" -ForegroundColor Cyan
    Write-Host "         欢迎使用「视频下载」启动器 — 30 秒极速上手" -ForegroundColor Cyan
    Write-Host "============================================================" -ForegroundColor Cyan
    Write-Host ""
    Write-Host "  1. 最简用法（日常 90% 场景）：" -ForegroundColor Yellow
    Write-Host "     在浏览器复制视频链接 -> 回到本窗口直接按【回车】-> 再按【回车】即下最佳 MP4！" -ForegroundColor White
    Write-Host ""
    Write-Host "  2. 想选清晰度 / 挑多 P 选集 / 给外语视频加双语字幕？" -ForegroundColor Yellow
    Write-Host "     粘贴链接后选 [2] 可视化下载工作台，全中文鼠标点选，自动调用本机显卡加速压制！" -ForegroundColor White
    Write-Host ""
    Write-Host "  3. 一次下载很多视频？" -ForegroundColor Yellow
    Write-Host "     直接把多个链接一起粘贴进来，程序会自动去重并开启批量模式与并行加速！" -ForegroundColor White
    Write-Host ""
    Write-Host "  4. 下好的视频在哪？" -ForegroundColor Yellow
    Write-Host "     默认保存在：$($state.DownloadDir)" -ForegroundColor White
    Write-Host "     主界面随时按 [O] 一键打开文件夹，按 [D] 修改保存路径，按 [H] 随时重看本指南。" -ForegroundColor Gray
    Write-Host "------------------------------------------------------------" -ForegroundColor DarkGray

    $lnkDesktop = Join-Path ([Environment]::GetFolderPath('Desktop')) '视频下载器.lnk'
    if (-not (Test-Path -LiteralPath $lnkDesktop) -and -not [Console]::IsInputRedirected) {
        if (Read-YesNoPrompt '是否顺便在桌面创建带图标的「视频下载器」快捷方式？（以后直接双击桌面图标即可）' $true) {
            New-DesktopShortcut | Out-Null
        }
    }

    $state.GuideShown = $true
    Save-LauncherState $state
    if (-not [Console]::IsInputRedirected) {
        Write-Host ""
        Read-Host "准备好了！按回车键进入主界面"
    }
}

function Show-BeginnerGuide($state) {
    while ($true) {
        Write-Host ""
        Write-Host "================ 新手使用指南与功能向导 ================" -ForegroundColor Cyan
        Write-Host "  [1] 3 步快速下载视频（最基础用法）"
        Write-Host "  [2] 怎么选清晰度、下多 P 合集、压制单语/双语字幕"
        Write-Host "  [3] 一次下多个视频（批量）与超长视频加速说明"
        Write-Host "  [4] B 站只能下 720P？如何登录账号解锁 1080P60 / 4K / 大会员"
        Write-Host "  [5] YouTube 连不上或速度慢？代理怎么设置"
        Write-Host "  [6] 一键检测本机硬件适配状态（显卡加速 / 代理 / 磁盘空间）" -ForegroundColor Green
        Write-Host "  [7] Chrome / Edge 浏览器插件（网页内一键唤起极简窗口并同步 Cookie）" -ForegroundColor Cyan
        Write-Host "  [0] 返回主界面"
        Write-Host ""

        switch ((Read-Host "输入编号查看详细说明 [0-7]").Trim()) {
            '1' {
                Write-Host "`n--- [1] 3 步快速下载视频 ---" -ForegroundColor Yellow
                Write-Host "  第 1 步：在浏览器地址栏或手机分享中复制视频链接（带中文标题文案也没关系，会自动提取）。"
                Write-Host "  第 2 步：切回本窗口——如果剪贴板里已有链接，直接按【回车】即可（也可右键粘贴再回车）。"
                Write-Host "  第 3 步：直接再按一次【回车】（默认模式 [1]），自动下载最高画质 MP4 并合并声音与封面。"
                Write-Host "  完成后在主界面按 [O] 就能直接打开下载文件夹看到视频！" -ForegroundColor Green
            }
            '2' {
                Write-Host "`n--- [2] 选清晰度 / 下多 P / 加双语字幕 ---" -ForegroundColor Yellow
                Write-Host "  粘贴链接后输入 2 回车，会弹出「可视化下载工作台」窗口（包含 3 个标签页）："
                Write-Host "  • 标签 1 [画质与格式]：用中文写明了 4K/1080P/H.264/H.265/体积，鼠标勾选即可。"
                Write-Host "    小贴士：想剪辑或发微信/老电视看，点「一键选最佳 H.264」；想省空间点「一键选最佳 H.265/AV1」。"
                Write-Host "  • 标签 2 [字幕与双语压制]：勾选启用后可一键中英/中日双语，硬压入画面手机直接能看。"
                Write-Host "    硬件加速引擎已按你的电脑自动选好最快的（N卡/A卡/Intel核显/CPU 自动适配）。"
                Write-Host "  • 标签 3 [分 P / 合集选集]：如果是多集视频，可直接勾选或输入如 1-5,8 来指定集数。"
            }
            '3' {
                Write-Host "`n--- [3] 批量下载 & 超长视频自动加速 ---" -ForegroundColor Yellow
                Write-Host "  • 批量下载：一次复制多个视频链接（空格或换行隔开，甚至粘在一起都行）直接粘贴回车。"
                Write-Host "    如果不小心连按两次 Ctrl+V 粘重了，程序会自动帮你去重，不会重复下载！"
                Write-Host "  • 自动加速：遇到多 P、批量或超过 30 分钟的超长视频时，程序会自动询问是否开启并行加速："
                Write-Host "    - 压制字幕时自动开启「边下边压 + GPU 并行」流水线，下载和压制同时进行。"
                Write-Host "    - 双核 NVENC 显卡遇 ≥30 分钟超长片支持无损 2 段并行硬压再无缝拼接，大幅省时。"
            }
            '4' {
                Write-Host "`n--- [4] B 站解锁 1080P60 / 4K / 大会员画质 ---" -ForegroundColor Yellow
                Write-Host "  B 站不登录账号最高只给 480P/720P。主界面按 [K] 进入账号管理，任选一种方法："
                Write-Host "  • 方法 A（最省心，适合 Firefox 浏览器）："
                Write-Host "    在 Firefox 登录 B 站后，按 K -> 选 [4] 开启浏览器直读，以后不用手动导 Cookie。"
                Write-Host "  • 方法 B（适合 Chrome / Edge 浏览器）："
                Write-Host "    1) 安装开源插件「Get cookies.txt LOCALLY」（注意认准带 LOCALLY 字样）。"
                Write-Host "    2) 打开已登录的 B 站网页，点插件上方单独的「Copy」（不要点蓝色 Export All Cookies）。"
                Write-Host "    3) 回到本程序按 K -> 选 [3] 从剪贴板一键导入，看到绿色「已登录」即成功！"
            }
            '5' {
                Write-Host "`n--- [5] YouTube 连不上 / 代理设置 ---" -ForegroundColor Yellow
                Write-Host "  • 如果你平时开着代理软件（如 Clash / v2rayN 等）并打开了「系统代理」，直接就能用，无需设置。"
                Write-Host "  • 如果没开系统代理或提示超时：主界面按 [P]，输入代理软件里的本地端口即可："
                Write-Host "    常见示例：Clash 默认 http://127.0.0.1:7890 或 7897；v2rayN 默认 http://127.0.0.1:10809。"
                Write-Host "  • 以后想恢复直连，按 [P] 输入 clear 回车即可清除。"
            }
            '6' { Show-DeviceDiagnostics $state }
            '7' { Show-BrowserExtensionManager -state $state }
            '0' { return }
            ''  { return }
            default { Write-Host "无效选项，请输入 0 到 7 之间的数字。" -ForegroundColor Red }
        }
    }
}

