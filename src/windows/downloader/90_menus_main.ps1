function Show-StorageSettings($state) {
    while ($true) {
        Write-Host ""
        Write-Host "================ 归档目录、原链与下载加速设置 ================" -ForegroundColor Cyan
        Write-Host "  下载根目录   : $($state.DownloadDir)" -ForegroundColor White
        Write-Host "  按平台分目录 : $(if ($state.SiteSubfolder) { '已开启（自动归档至 Bilibili / YouTube / Douyin / X_Twitter 等）' } else { '已关闭（全部直接存入根目录）' })" -ForegroundColor $(if ($state.SiteSubfolder) { 'Green' } else { 'Gray' })
        Write-Host "  附带原链快捷 : $(if ($state.SaveUrlShortcut) { '已开启（视频旁生成同名 .url 网页快捷方式，双击直达原视频）' } else { '已关闭（仅保留视频内置元数据）' })" -ForegroundColor $(if ($state.SaveUrlShortcut) { 'Green' } else { 'Gray' })
        Write-Host "  内置视频标签 : 始终开启（原始链接自动写入 MP4/MKV 元数据，压制字幕后也保留）" -ForegroundColor DarkCyan
        $aStat = if (-not $script:Aria2LocalVer) { '未安装（按 [U] -> [4] 可一键安装，当前用 10M 分块）' } elseif ($state.UseAria2) { "已开启（YouTube 自动走原生 10M 防限速；B站 4 线程 / 其它直链站 8 线程；SOCKS 代理自动回退）" } else { '已关闭（全部使用 yt-dlp 原生 10M 分块下载）' }
        Write-Host "  多线程加速   : $aStat" -ForegroundColor $(if ($script:Aria2LocalVer -and $state.UseAria2) { 'Green' } else { 'Gray' })
        Write-Host "--------------------------------------------------------------" -ForegroundColor DarkGray
        Write-Host "  [1] $(if ($state.SiteSubfolder) { '关闭' } else { '开启' }) 按平台自动建立子目录保存"
        Write-Host "  [2] $(if ($state.SaveUrlShortcut) { '关闭' } else { '开启' }) 视频旁生成同名 .url 网页快捷方式"
        Write-Host "  [3] $(if ($state.UseAria2) { '关闭' } else { '开启' }) aria2c 多线程下载加速引擎（默认开启）"
        Write-Host "  [4] 更改下载根目录"
        Write-Host "  [0] 返回主界面"
        Write-Host ""

        switch ((Read-Host "请选择操作 [0-4]").Trim()) {
            '1' {
                $state.SiteSubfolder = -not $state.SiteSubfolder; Save-LauncherState $state
                Write-Host "按平台自动分子目录：$(if ($state.SiteSubfolder) { '已开启' } else { '已关闭' })" -ForegroundColor Green
            }
            '2' {
                $state.SaveUrlShortcut = -not $state.SaveUrlShortcut; Save-LauncherState $state
                Write-Host "同名 .url 网页快捷方式：$(if ($state.SaveUrlShortcut) { '已开启' } else { '已关闭' })" -ForegroundColor Green
            }
            '3' {
                $state.UseAria2 = -not $state.UseAria2; Save-LauncherState $state
                Write-Host "aria2c 多线程下载加速：$(if ($state.UseAria2) { '已开启' } else { '已关闭' })" -ForegroundColor Green
                if ($state.UseAria2 -and -not $script:Aria2LocalVer) {
                    [void](Invoke-Aria2InstallUpdate -state $state -BannerLabel '加速引擎')
                }
            }
            '4' {
                $newDir = (Read-Host "输入新的下载根目录（留空取消）").Trim().Trim('"')
                if (-not [string]::IsNullOrWhiteSpace($newDir)) {
                    [void](Set-DownloadDirectoryWithMigration -state $state -newDirRaw $newDir -Interactive $true)
                }
            }
            '0' { return }
            ''  { return }
            default { Write-Host "无效选项。" -ForegroundColor Red }
        }
    }
}

function Get-BrowserNativeHostRegPaths {
    return @(
        @{ Name = 'Chrome';   Kind = 'chromium'; Path = "HKCU:\Software\Google\Chrome\NativeMessagingHosts\$NativeHostName" }
        @{ Name = 'Edge';     Kind = 'chromium'; Path = "HKCU:\Software\Microsoft\Edge\NativeMessagingHosts\$NativeHostName" }
        @{ Name = 'Brave';    Kind = 'chromium'; Path = "HKCU:\Software\BraveSoftware\Brave-Browser\NativeMessagingHosts\$NativeHostName" }
        @{ Name = 'Chromium'; Kind = 'chromium'; Path = "HKCU:\Software\Chromium\NativeMessagingHosts\$NativeHostName" }
        @{ Name = 'Firefox';  Kind = 'firefox';  Path = "HKCU:\Software\Mozilla\NativeMessagingHosts\$NativeHostName" }
    )
}

function Ensure-CompiledNativeHost {
    $csc = Join-Path $env:SystemRoot 'Microsoft.NET\Framework64\v4.0.30319\csc.exe'
    $needBuild = (-not (Test-Path -LiteralPath $NativeHostExe))
    if (-not $needBuild -and (Test-Path -LiteralPath $NativeHostCs)) {
        try {
            if ((Get-Item -LiteralPath $NativeHostCs).LastWriteTimeUtc -gt (Get-Item -LiteralPath $NativeHostExe).LastWriteTimeUtc) {
                $needBuild = $true
            }
        } catch {}
    }
    if ($needBuild -and (Test-Path -LiteralPath $csc) -and (Test-Path -LiteralPath $NativeHostCs)) {
        $r = Invoke-ExeFirstLine $csc @('/nologo','/optimize+','/target:exe','/r:System.Web.Extensions.dll',"/out:$NativeHostExe",$NativeHostCs) 20000
        if ($r.ExitCode -eq 0 -and (Test-Path -LiteralPath $NativeHostExe)) { return $NativeHostExe }
    }
    if (Test-Path -LiteralPath $NativeHostExe) { return $NativeHostExe }
    return $NativeHostCmd
}

function Get-BrowserNativeHostStatus {
    $manifestOk = $false
    if (Test-Path -LiteralPath $NativeManifestFile) {
        try {
            $m = Get-Content -LiteralPath $NativeManifestFile -Raw -Encoding UTF8 | ConvertFrom-Json
            if (($m.path -ieq $NativeHostExe -and (Test-Path -LiteralPath $NativeHostExe)) -or ($m.path -ieq $NativeHostCmd -and (Test-Path -LiteralPath $NativeHostCmd))) { $manifestOk = $true }
        } catch {}
    }
    $ffManifestOk = $false
    if (Test-Path -LiteralPath $NativeManifestFirefoxFile) {
        try {
            $mf = Get-Content -LiteralPath $NativeManifestFirefoxFile -Raw -Encoding UTF8 | ConvertFrom-Json
            if (($mf.path -ieq $NativeHostExe -and (Test-Path -LiteralPath $NativeHostExe)) -or ($mf.path -ieq $NativeHostCmd -and (Test-Path -LiteralPath $NativeHostCmd))) { $ffManifestOk = $true }
        } catch {}
    }
    $regOk = $false; $ffRegOk = $false
    foreach ($entry in (Get-BrowserNativeHostRegPaths)) {
        if (Test-Path -LiteralPath $entry.Path) {
            try {
                $val = (Get-ItemProperty -LiteralPath $entry.Path -Name '(default)' -ErrorAction SilentlyContinue).'(default)'
                if ($entry.Kind -eq 'firefox') {
                    if ($val -ieq $NativeManifestFirefoxFile) { $ffRegOk = $true }
                } else {
                    if ($val -ieq $NativeManifestFile) { $regOk = $true }
                }
            } catch {}
        }
    }
    return [PSCustomObject]@{
        Ready           = ($manifestOk -and $regOk -and ((Test-Path -LiteralPath $NativeHostExe) -or (Test-Path -LiteralPath $NativeHostCmd)) -and (Test-Path -LiteralPath $GuiDownloaderPs1))
        FirefoxReady    = ($ffManifestOk -and $ffRegOk)
        ManifestOk      = $manifestOk
        RegistryOk      = $regOk
        ExtensionDir    = (Test-Path -LiteralPath $ChromeExtDir)
        FirefoxExtDirOk = (Test-Path -LiteralPath $FirefoxExtDir)
    }
}

function Register-BrowserNativeHost {
    if (-not (Test-Path -LiteralPath $GuiDownloaderPs1) -or (-not (Test-Path -LiteralPath $NativeHostCmd) -and -not (Test-Path -LiteralPath $NativeHostCs))) {
        Write-Host "[失败] 当前目录缺少 native_host.cs / native_host.cmd 或 gui_downloader.ps1，无法注册浏览器关联。" -ForegroundColor Red
        return $false
    }
    $hostTarget = Ensure-CompiledNativeHost
    $utf8NoBomLoc = [System.Text.UTF8Encoding]::new($false)

    $manifestObj = [ordered]@{
        name            = $NativeHostName
        description     = 'Video Downloader Companion Native Messaging Host'
        path            = $hostTarget
        type            = 'stdio'
        allowed_origins = @("chrome-extension://$ChromeExtId/")
    }
    [System.IO.File]::WriteAllText($NativeManifestFile, ($manifestObj | ConvertTo-Json -Depth 4) + "`r`n", $utf8NoBomLoc)

    $ffManifestObj = [ordered]@{
        name               = $NativeHostName
        description        = 'Video Downloader Companion Native Messaging Host (Firefox)'
        path               = $hostTarget
        type               = 'stdio'
        allowed_extensions = @($FirefoxExtId)
    }
    [System.IO.File]::WriteAllText($NativeManifestFirefoxFile, ($ffManifestObj | ConvertTo-Json -Depth 4) + "`r`n", $utf8NoBomLoc)

    foreach ($entry in (Get-BrowserNativeHostRegPaths)) {
        if (-not (Test-Path -LiteralPath $entry.Path)) {
            New-Item -Path $entry.Path -Force | Out-Null
        }
        $targetJson = if ($entry.Kind -eq 'firefox') { $NativeManifestFirefoxFile } else { $NativeManifestFile }
        Set-ItemProperty -LiteralPath $entry.Path -Name '(default)' -Value $targetJson
    }
    return $true
}

function Unregister-BrowserNativeHost {
    foreach ($entry in (Get-BrowserNativeHostRegPaths)) {
        if (Test-Path -LiteralPath $entry.Path) {
            # Another portable copy may have registered since this one.
            $expected = if ($entry.Kind -eq 'firefox') { $NativeManifestFirefoxFile } else { $NativeManifestFile }
            $shouldRemoveKey = $false
            $shouldDeleteVal = $false
            $key = Get-Item -LiteralPath $entry.Path
            try {
                if ($key.GetValue('') -ieq $expected) {
                    if ($key.SubKeyCount -eq 0 -and $key.ValueCount -eq 1) {
                        $shouldRemoveKey = $true
                    } else {
                        $shouldDeleteVal = $true
                    }
                }
            } finally {
                if ($key) { $key.Dispose() }
            }
            if ($shouldRemoveKey) {
                Remove-Item -LiteralPath $entry.Path -Force -ErrorAction Stop
            } elseif ($shouldDeleteVal) {
                # PS 5.1 Remove-ItemProperty does not resolve the unnamed value.
                $writable = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey($entry.Path.Substring(6), $true)
                if ($writable) {
                    try {
                        if ($writable.GetValue('') -ieq $expected) { $writable.DeleteValue('', $false) }
                    } finally { $writable.Dispose() }
                }
            }
        }
    }
    foreach ($mf in @($NativeManifestFile, $NativeManifestFirefoxFile)) {
        if (Test-Path -LiteralPath $mf) {
            Remove-Item -LiteralPath $mf -Force -ErrorAction SilentlyContinue
        }
    }
}

function Test-BrowserNativeHostPing {
    $p = $null; $outMs = $null
    $hostTarget = Ensure-CompiledNativeHost
    if (-not (Test-Path -LiteralPath $hostTarget)) {
        return [PSCustomObject]@{ Ok = $false; Detail = '缺少 native_host.exe / native_host.cmd' }
    }
    try {
        $psi = [System.Diagnostics.ProcessStartInfo]::new()
        if ($hostTarget -eq $NativeHostCmd) {
            $psi.FileName = Join-Path $env:SystemRoot 'System32\cmd.exe'
            $psi.Arguments = '/d /s /c ""' + $hostTarget + '""'
        } else {
            $psi.FileName = $hostTarget
        }
        $psi.UseShellExecute = $false
        $psi.CreateNoWindow = $true
        $psi.RedirectStandardInput = $true
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true
        $p = [System.Diagnostics.Process]::Start($psi)
        $utf8 = [System.Text.UTF8Encoding]::new($false)
        $reqBytes = $utf8.GetBytes('{"action":"ping"}')
        $lenBytes = [System.BitConverter]::GetBytes([uint32]$reqBytes.Length)
        $p.StandardInput.BaseStream.Write($lenBytes, 0, 4)
        $p.StandardInput.BaseStream.Write($reqBytes, 0, $reqBytes.Length)
        $p.StandardInput.BaseStream.Flush()
        $p.StandardInput.Close()

        $outMs = [System.IO.MemoryStream]::new()
        $copy = $p.StandardOutput.BaseStream.CopyToAsync($outMs)
        $errors = $p.StandardError.ReadToEndAsync()
        if (-not $p.WaitForExit(8000) -or -not $copy.Wait(1000)) {
            Stop-ProcessTree $p
            return [PSCustomObject]@{ Ok = $false; Detail = '宿主自检超时' }
        }
        $raw = $outMs.ToArray()
        if ($raw.Length -lt 4) { return [PSCustomObject]@{ Ok = $false; Detail = '宿主无响应' } }
        $rLen = [System.BitConverter]::ToUInt32($raw, 0)
        if ($raw.Length -ne (4 + $rLen)) { return [PSCustomObject]@{ Ok = $false; Detail = "协议帧异常（期望 $($rLen + 4) 字节，实际 $($raw.Length) 字节）" } }
        $resp = $utf8.GetString($raw, 4, [int]$rLen) | ConvertFrom-Json
        if ($resp.ok -eq $true) {
            return [PSCustomObject]@{ Ok = $true; Detail = "通道正常 · 版本 $($resp.version) · 极简窗口$(if ($resp.guiReady) { '就绪' } else { '缺失' })" }
        }
        return [PSCustomObject]@{ Ok = $false; Detail = [string]$resp.error }
    } catch {
        return [PSCustomObject]@{ Ok = $false; Detail = $_.Exception.Message }
    } finally {
        if ($p) { $p.Dispose() }
        if ($outMs) { $outMs.Dispose() }
    }
}

function Show-BrowserExtensionManager($state) {
    while ($true) {
        $st = Get-BrowserNativeHostStatus
        Write-Host ""
        Write-Host "================ 浏览器插件与极简窗口管理 ================" -ForegroundColor Cyan
        Write-Host "  通信通道 : Chrome / Edge / Brave / Chromium / Firefox Native Messaging（零后台常驻）" -ForegroundColor Gray
        Write-Host "  宿主标识 : $NativeHostName" -ForegroundColor Gray
        Write-Host "  关联状态 : $(if ($st.Ready -and $st.FirefoxReady) { '已关联 Chrome / Edge / Brave / Chromium / Firefox（即装即用）' } elseif ($st.Ready) { '已关联 Chromium 系（按 [1] 可同步补全 Firefox 关联）' } else { '尚未关联（请按 [1] 一键注册，无需管理员权限）' })" -ForegroundColor $(if ($st.Ready -and $st.FirefoxReady) { 'Green' } else { 'Yellow' })
        Write-Host "  Chromium : $ChromeExtDir $(if ($st.ExtensionDir) { '[就绪]' } else { '[缺失]' })" -ForegroundColor $(if ($st.ExtensionDir) { 'Gray' } else { 'Red' })
        Write-Host "  Firefox  : $FirefoxExtDir $(if ($st.FirefoxExtDirOk) { '[就绪]' } else { '[缺失]' })" -ForegroundColor $(if ($st.FirefoxExtDirOk) { 'Gray' } else { 'Red' })
        Write-Host "----------------------------------------------------------" -ForegroundColor DarkGray
        Write-Host "  三步上手：" -ForegroundColor White
        Write-Host "    1. 在下方输入 1 一键编译原生宿主并注册全浏览器关联（移动目录后重按一次即可）" -ForegroundColor Gray
        Write-Host "    2. Chrome/Edge/Chromium/Brave：扩展页开「开发者模式」-> 加载 chrome-extension 文件夹" -ForegroundColor Gray
        Write-Host "    3. Firefox：地址栏输入 about:debugging#/runtime/this-firefox -> 临时载入附加组件 -> 选 firefox-extension\manifest.json" -ForegroundColor Gray
        Write-Host "----------------------------------------------------------" -ForegroundColor DarkGray
        Write-Host "  [1] 一键注册 / 更新全浏览器关联（Chrome / Edge / Brave / Chromium / Firefox）" -ForegroundColor Green
        Write-Host "  [2] 打开 chrome-extension 文件夹（Chrome / Edge / Chromium / Brave）" -ForegroundColor Cyan
        Write-Host "  [3] 打开 firefox-extension 文件夹（Firefox 专用）" -ForegroundColor Cyan
        Write-Host "  [4] 预览谷歌 Material Design 3 极简下载窗口" -ForegroundColor White
        Write-Host "  [5] 自检 Native Messaging 本地通道连通性" -ForegroundColor White
        Write-Host "  [6] 取消全浏览器关联（清理注册表与本地清单）" -ForegroundColor DarkYellow
        Write-Host "  [0] 返回主界面" -ForegroundColor Gray
        $c = (Read-Host "请选择 [0-6]").Trim()
        switch ($c) {
            '1' {
                if (Register-BrowserNativeHost) {
                    Write-Host "[完成] 已为当前用户注册 Chrome / Edge / Brave / Chromium / Firefox 本地通信关联！" -ForegroundColor Green
                    Write-Host "       Chromium 清单: $NativeManifestFile" -ForegroundColor Gray
                    Write-Host "       Firefox  清单: $NativeManifestFirefoxFile" -ForegroundColor Gray
                }
                Start-Sleep -Milliseconds 1000
            }
            '2' {
                if (Test-Path -LiteralPath $ChromeExtDir) {
                    Start-Process explorer.exe -ArgumentList "`"$ChromeExtDir`""
                } else {
                    Write-Host "[提示] 未找到 $ChromeExtDir 文件夹。" -ForegroundColor Red
                    Start-Sleep -Milliseconds 900
                }
            }
            '3' {
                if (Test-Path -LiteralPath $FirefoxExtDir) {
                    Start-Process explorer.exe -ArgumentList "`"$FirefoxExtDir`""
                } else {
                    Write-Host "[提示] 未找到 $FirefoxExtDir 文件夹。" -ForegroundColor Red
                    Start-Sleep -Milliseconds 900
                }
            }
            '4' {
                if (Test-Path -LiteralPath $GuiDownloaderPs1) {
                    $psExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
                    $psi = [System.Diagnostics.ProcessStartInfo]::new($psExe, "-STA -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$GuiDownloaderPs1`" -PreviewMode")
                    $psi.WorkingDirectory = $BaseDir; $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true
                    [void][System.Diagnostics.Process]::Start($psi)
                    Write-Host "[已启动] 极简窗口已弹出（无黑框）。" -ForegroundColor Green
                } else {
                    Write-Host "[提示] 未找到 gui_downloader.ps1。" -ForegroundColor Red
                }
                Start-Sleep -Milliseconds 900
            }
            '5' {
                Write-Host "正在发送 Native Messaging 协议 ping..." -ForegroundColor Cyan
                $res = Test-BrowserNativeHostPing
                if ($res.Ok) { Write-Host "[通过] $($res.Detail)" -ForegroundColor Green }
                else         { Write-Host "[失败] $($res.Detail)" -ForegroundColor Red }
                Read-Host "按回车键继续"
            }
            '6' {
                Unregister-BrowserNativeHost
                Write-Host "[完成] 已移除指向当前目录的浏览器关联项。" -ForegroundColor Yellow
                Start-Sleep -Milliseconds 900
            }
            default { return }
        }
    }
}

function Show-Header($state) {
    Sync-BackgroundMaintenance -state $state -WaitMs 0
    if (-not [Console]::IsOutputRedirected) { try { Clear-Host } catch {} }
    Write-Host "============================================================" -ForegroundColor Cyan
    $launchTag = if ($state.LauncherAvailableVersion -and $state.LauncherAvailableVersion -ne $AppVersion) { "$AppVersion [新版 $($state.LauncherAvailableVersion)]" } else { $AppVersion }
    Write-Host "      yt-dlp 视频下载启动器 $launchTag (B站 / YouTube / 全站)" -ForegroundColor Cyan
    Write-Host "============================================================" -ForegroundColor Cyan
    $subTag = if ($state.SiteSubfolder) { '平台分目录:开' } else { '平台分目录:关' }
    $urlTag = if ($state.SaveUrlShortcut) { '.url原链:开' } else { '.url原链:关' }
    Write-Host "  下载目录 : $($state.DownloadDir)  [$subTag | $urlTag]" -ForegroundColor Gray
    Write-Host "  B站账号  : $($script:BiliAccount.Summary)" -ForegroundColor $script:BiliAccount.Color
    Write-Host "  YouTube  : $($script:YtCookieStatus.Summary)" -ForegroundColor $script:YtCookieStatus.Color
    $sysP = Get-SystemProxyAddress
    $proxyLine = if (-not [string]::IsNullOrWhiteSpace($state.Proxy)) { '已设置' } elseif ($sysP) { '自动跟随系统代理' } else { '跟随系统默认（下载 YouTube 可按 P 手动设置）' }
    Write-Host "  代理设置 : $proxyLine" -ForegroundColor $(if ($state.Proxy) { 'Yellow' } else { 'Gray' })
    $coreColor = if ($script:VersionStatus -like '*发现新版*') { 'Yellow' } else { 'Gray' }
    Write-Host "  核心版本 : yt-dlp $($script:VersionStatus)  |  自动更新: $(if ($state.AutoUpdate) { '后台已开' } else { '已关闭' })" -ForegroundColor $coreColor
    $compColor = if ($state.DenoPendingUpdate -or $state.FfmpegPendingUpdate -or $state.Aria2PendingUpdate -or $state.DenoAvailableVersion -or $state.FfmpegAvailableVersion -or $state.Aria2AvailableVersion) { 'Yellow' } else { 'Gray' }
    Write-Host "  配套组件 : $(Get-ComponentStatusLine $state)" -ForegroundColor $compColor
    Write-Host "------------------------------------------------------------" -ForegroundColor DarkGray
    Write-Host "  快捷命令 : [H] 新手指南  [B] 浏览器插件  [K] 账号与Cookie  [S] 归档与加速  [U] 更新管理" -ForegroundColor DarkCyan
    Write-Host "             [P] 代理  [O] 打开目录  [D] 更改目录  [L] 桌面图标  [A] 自动更新  [C] 配置  [Q] 退出" -ForegroundColor DarkCyan
    Write-Host "============================================================" -ForegroundColor Cyan
    Write-Host ""
}

# ============================================================================
# Startup Sequence (Instant Zero-Wait Boot + Non-Blocking Background Checks)
# ============================================================================
if (-not [Environment]::Is64BitOperatingSystem) {
    Write-Host "[错误] 检测到当前为 32 位 Windows 系统。本工具依赖的 yt-dlp / Deno / FFmpeg 仅支持 64 位 Windows。" -ForegroundColor Red
    if (-not [Console]::IsInputRedirected) { Read-Host "按回车键退出" }
    exit 1
}

Clear-OrphanedTempFiles
$state = Load-LauncherState
$justBootstrappedYtDlp = Initialize-MissingDependencies -state $state
$script:YtDlpLocalVer  = Get-LocalYtDlpVersion
$script:DenoLocalVer   = Get-LocalDenoVersion
$script:FfmpegLocalVer = Get-LocalFfmpegVersion
$script:Aria2LocalVer  = Get-LocalAria2Version

if (-not $justBootstrappedYtDlp -and -not $script:Aria2LocalVer -and $state.UseAria2) {
    [void](Invoke-Aria2InstallUpdate -state $state -BannerLabel '加速引擎')
}

# Only perform binary upgrades at startup if previously detected / explicitly scheduled by user
$skipBgYtDlp = $justBootstrappedYtDlp
if (-not $justBootstrappedYtDlp) {
    if ($state.AutoUpdate -and $state.YtDlpAvailableVersion -and $state.YtDlpAvailableVersion -ne $script:YtDlpLocalVer) {
        Write-Host "[自动更新] 正在升级上次后台发现的 yt-dlp 新版 ($($script:YtDlpLocalVer) -> $($state.YtDlpAvailableVersion))..." -ForegroundColor Yellow
        if (Install-YtDlpBinary $state '自动更新') { $skipBgYtDlp = $true }
        else { $script:VersionStatus = "$($script:YtDlpLocalVer) (发现新版 $($state.YtDlpAvailableVersion)，下载失败)" }
    } elseif ($state.AutoUpdate) {
        $script:VersionStatus = "$($script:YtDlpLocalVer) (后台静默检测中...)"
    } else {
        $script:VersionStatus = "$($script:YtDlpLocalVer) (自动更新已关)"
    }
}

if ($state.DenoPendingUpdate)   { Invoke-DenoInstallUpdate   -state $state }
if ($state.FfmpegPendingUpdate) { Invoke-FfmpegInstallUpdate -state $state }
if ($state.Aria2PendingUpdate)  { [void](Invoke-Aria2InstallUpdate -state $state -BannerLabel '预约更新') }

# Instant local cookie status (zero network blocking!) — live Bilibili verification runs in background
$script:BiliAccount    = Get-FastLocalBilibiliStatus $state
$script:YtCookieStatus = Test-YouTubeCookieStatus $state

if (-not $state.GuideShown -or $script:IsFirstRunSession) {
    Show-FirstRunWelcome $state
}

# Kick off non-blocking background thread for yt-dlp / Deno / FFmpeg / aria2c / launcher checks & Bilibili live verify
Start-BackgroundMaintenance -state $state -skipYtDlpCheck:$skipBgYtDlp

try {
    while ($true) {
        Show-Header $state

        $clipParsed = [PSCustomObject]@{ Urls = @(); RawCount = 0; DuplicateCount = 0 }
        if (-not [Console]::IsInputRedirected) {
            try { $clipParsed = Extract-Urls (Get-Clipboard -Raw -ErrorAction SilentlyContinue) } catch {}
        }

        if ($clipParsed.Urls.Count -eq 1) {
            Write-Host "检测到剪贴板链接 : $($clipParsed.Urls[0])" -ForegroundColor Green
            $userInput = (Read-Host "直接回车使用剪贴板链接，或粘贴新链接 / 输入快捷命令").Trim()
            if ([string]::IsNullOrWhiteSpace($userInput)) { $userInput = $clipParsed.Urls[0] }
        } elseif ($clipParsed.Urls.Count -gt 1) {
            Write-Host "检测到剪贴板包含 $($clipParsed.Urls.Count) 个不同链接（支持批量下载）" -ForegroundColor Green
            $userInput = (Read-Host "直接回车进入批量下载，或粘贴新链接 / 输入快捷命令").Trim()
            if ([string]::IsNullOrWhiteSpace($userInput)) { $userInput = ($clipParsed.Urls -join ' ') }
        } else {
            $userInput = Read-Host "请粘贴视频链接（支持分享文案、防重复粘贴及多链接批量粘贴），或输入快捷命令"
            if ($null -eq $userInput) { break }
            $userInput = $userInput.Trim()
        }

        if ([string]::IsNullOrWhiteSpace($userInput)) { continue }

        switch -Regex ($userInput) {
            '^[qQ]$' { break }
            '^[hH\?]$' { Show-BeginnerGuide -state $state; continue }
            '^[bB]$' { Show-BrowserExtensionManager -state $state; continue }
            '^[kK]$' { Show-CookieManager -state $state; continue }
            '^[sS]$' { Show-StorageSettings -state $state; continue }
            '^[uU]$' { Show-UpdateManager -state $state; continue }
            '^[oO]$' {
                if (-not (Test-Path -LiteralPath $state.DownloadDir)) { New-Item -ItemType Directory -Path $state.DownloadDir -Force | Out-Null }
                Start-Process explorer.exe -ArgumentList "`"$($state.DownloadDir)`""
                continue
            }
            '^[dD]$' {
                Write-Host "`n当前下载目录: $($state.DownloadDir)" -ForegroundColor Cyan
                $newDir = (Read-Host "输入新的下载目录（留空取消）").Trim().Trim('"')
                if (-not [string]::IsNullOrWhiteSpace($newDir)) {
                    [void](Set-DownloadDirectoryWithMigration -state $state -newDirRaw $newDir -Interactive $true)
                    Start-Sleep -Milliseconds 900
                }
                continue
            }
            '^[pP]$' {
                Write-Host "`n当前代理: $(if ($state.Proxy) { '已设置' } else { '跟随系统默认' })" -ForegroundColor Cyan
                Write-Host "示例: http://127.0.0.1:7890 或 socks5://127.0.0.1:10808（输入 clear 清除代理）" -ForegroundColor Gray
                $newProxy = (Read-Host "请输入代理地址（留空取消）").Trim()
                if ($newProxy -ieq 'clear' -or $newProxy -ieq 'off') {
                    $state.Proxy = ''; Save-LauncherState $state
                    Write-Host "已清除自定义代理，恢复跟随系统默认。" -ForegroundColor Green
                    Start-Sleep -Milliseconds 700
                } elseif (-not [string]::IsNullOrWhiteSpace($newProxy)) {
                    $state.Proxy = $newProxy; Save-LauncherState $state
                    Write-Host "已保存代理" -ForegroundColor Green
                    Start-Sleep -Milliseconds 700
                }
                continue
            }
            '^[aA]$' {
                $state.AutoUpdate = -not $state.AutoUpdate; Save-LauncherState $state
                Write-Host "`n启动自动更新：$(if ($state.AutoUpdate) { '已开启' } else { '已关闭' })" -ForegroundColor Green
                Start-Sleep -Milliseconds 700
                continue
            }
            '^[lL]$' {
                New-DesktopShortcut | Out-Null
                Start-Sleep -Milliseconds 900
                continue
            }
            '^[cC]$' { Start-Process notepad.exe -ArgumentList "`"$ConfFile`""; continue }
            default {
                $parsedInput = Extract-Urls $userInput
                if ($parsedInput.Urls.Count -eq 1) {
                    if ($parsedInput.DuplicateCount -gt 0) {
                        Write-Host "`n[去重] 检测到重复粘贴了 $($parsedInput.RawCount) 次相同链接，已自动合并为 1 条。" -ForegroundColor DarkYellow
                    }
                    Invoke-Download -url $parsedInput.Urls[0] -state $state
                } elseif ($parsedInput.Urls.Count -gt 1) {
                    Invoke-BatchDownload -urls $parsedInput.Urls -state $state -duplicateCount $parsedInput.DuplicateCount
                } else {
                    Write-Host "`n未识别到有效链接或快捷命令，请重新输入。" -ForegroundColor Red
                    Start-Sleep -Milliseconds 900
                }
            }
        }
        if ($userInput -match '^[qQ]$') { break }
    }
} finally {
    Stop-BackgroundMaintenance
}
