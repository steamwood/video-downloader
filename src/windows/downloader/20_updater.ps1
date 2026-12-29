# ============================================================================
# 4. Component Version, First-Run Bootstrap & Update Engine
# ============================================================================
function Invoke-ExeFirstLine([string]$exePath, [string[]]$exeArgs, [int]$timeoutMs = 30000) {
    # Use ProcessStartInfo + WaitForExit(timeoutMs) so probing never hangs indefinitely and never triggers PS 5.1 pipe-kill.
    for ($attempt = 0; $attempt -lt 2; $attempt++) {
        $p = $null
        try {
            $psi = [System.Diagnostics.ProcessStartInfo]::new()
            $psi.FileName               = $exePath
            $psi.Arguments              = Format-WinArgList $exeArgs
            $psi.UseShellExecute        = $false
            $psi.CreateNoWindow         = $true
            $psi.RedirectStandardOutput = $true
            $psi.RedirectStandardError  = $true
            $psi.StandardOutputEncoding = [System.Text.UTF8Encoding]::new($false)
            $psi.StandardErrorEncoding  = [System.Text.UTF8Encoding]::new($false)

            $p = [System.Diagnostics.Process]::Start($psi)
            $outTask = $p.StandardOutput.ReadToEndAsync()
            $errTask = $p.StandardError.ReadToEndAsync()
            if (-not $p.WaitForExit($timeoutMs)) {
                Stop-ProcessTree $p
                if ($attempt -eq 0) { Start-Sleep -Milliseconds 250; continue }
                return [PSCustomObject]@{ ExitCode = -2; FirstLine = ''; ErrorText = "Timeout after ${timeoutMs}ms" }
            }
            $null = $outTask.Wait(2000)
            $null = $errTask.Wait(2000)
            $rawOut = if ($outTask.IsCompleted) { [string]$outTask.Result } else { '' }
            $ec = $p.ExitCode
            $first = ''
            foreach ($ln in ($rawOut -split "`r?`n")) {
                if (-not [string]::IsNullOrWhiteSpace($ln)) {
                    $first = $ln.Trim()
                    break
                }
            }
            # csc and ffprobe can legitimately succeed without output.
            if ($ec -eq 0) {
                return [PSCustomObject]@{ ExitCode = 0; FirstLine = $first; ErrorText = '' }
            }
            if ($attempt -eq 0) { Start-Sleep -Milliseconds 350; continue }
            return [PSCustomObject]@{ ExitCode = $ec; FirstLine = $first; ErrorText = "ExitCode=$ec" }
        } catch {
            if ($attempt -eq 0) { Start-Sleep -Milliseconds 350; continue }
            return [PSCustomObject]@{ ExitCode = -1; FirstLine = ''; ErrorText = $_.Exception.Message }
        } finally {
            if ($p) { try { $p.Dispose() } catch {} }
        }
    }
    return [PSCustomObject]@{ ExitCode = -1; FirstLine = ''; ErrorText = 'Unknown' }
}

function Get-LocalYtDlpVersion {
    if (-not (Test-Path -LiteralPath $YtDlpExe)) { return '' }
    $r = Invoke-ExeFirstLine $YtDlpExe @('--version')
    return $r.FirstLine
}

function Get-LocalDenoVersion {
    if (-not (Test-Path -LiteralPath $DenoExe)) { return '' }
    $r = Invoke-ExeFirstLine $DenoExe @('--version')
    if ($r.FirstLine -match 'deno\s+([^\s]+)') { return $Matches[1].Trim() }
    return ''
}

function Get-LocalFfmpegVersion {
    if (-not (Test-Path -LiteralPath $FfmpegExe)) { return '' }
    $r = Invoke-ExeFirstLine $FfmpegExe @('-version')
    if ($r.FirstLine -match '-(\d{8})\b') { return $Matches[1] }
    return ''
}

function Get-LocalAria2Version {
    if (-not (Test-Path -LiteralPath $Aria2Exe)) { return '' }
    $r = Invoke-ExeFirstLine $Aria2Exe @('--version')
    if ($r.FirstLine -match 'aria2\s+version\s+([^\s]+)') { return $Matches[1].Trim() }
    return ''
}

function Expand-PortableZip([string]$zipPath, [string]$destDir) {
    if (Test-Path -LiteralPath $destDir) { Remove-Item -LiteralPath $destDir -Recurse -Force -ErrorAction SilentlyContinue }
    New-Item -ItemType Directory -Path $destDir -Force | Out-Null
    if (Get-Command 'tar.exe' -ErrorAction SilentlyContinue) {
        & tar.exe -xf $zipPath -C $destDir
        if ($LASTEXITCODE -eq 0) { return $true }
    }
    try {
        Add-Type -AssemblyName System.IO.Compression.FileSystem
        [System.IO.Compression.ZipFile]::ExtractToDirectory($zipPath, $destDir)
        return $true
    } catch { return $false }
}

function Invoke-GitHubDownload($state, [string]$url, [string]$destPath, [int]$connectTimeout = 10) {
    if (Test-Path -LiteralPath $destPath) { Remove-Item -LiteralPath $destPath -Force -ErrorAction SilentlyContinue }
    if (Get-Command 'curl.exe' -ErrorAction SilentlyContinue) {
        $cArgs = New-CurlArgs $state @('-fL', '--retry', '2', '--connect-timeout', "$connectTimeout", '-#', '-o', $destPath, $url)
        & curl.exe @cArgs | Out-Host
        return ($LASTEXITCODE -eq 0 -and (Test-Path -LiteralPath $destPath))
    }
    # Fallback for older Windows 10 builds without built-in curl.exe
    try {
        [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
        $wc = New-Object System.Net.WebClient
        if (-not [string]::IsNullOrWhiteSpace($state.Proxy)) {
            $wc.Proxy = New-Object System.Net.WebProxy($state.Proxy)
        }
        Write-Host "  正在下载（兼容模式，请耐心等待）..." -ForegroundColor DarkCyan
        $wc.DownloadFile($url, $destPath)
        $wc.Dispose()
        return (Test-Path -LiteralPath $destPath)
    } catch { return $false }
}

function Install-YtDlpBinary($state, [string]$banner = '更新') {
    Write-Host "`n[$banner] 正在下载 yt-dlp 核心程序（约 23MB）..." -ForegroundColor Yellow
    # Temp filename MUST end with .exe so Windows/PowerShell can execute it for version verification!
    $tmpExe = Join-Path $BaseDir '_tmp_yt-dlp.exe'
    if (-not (Invoke-GitHubDownload $state 'https://github.com/yt-dlp/yt-dlp/releases/latest/download/yt-dlp.exe' $tmpExe)) {
        Remove-Item -LiteralPath $tmpExe -Force -ErrorAction SilentlyContinue
        Write-Host "[失败] yt-dlp 下载失败，请检查网络或代理设置。" -ForegroundColor Red
        return $false
    }
    $probe = Invoke-ExeFirstLine $tmpExe @('--version')
    $newVer = $probe.FirstLine
    if ($probe.ExitCode -eq 0 -and -not [string]::IsNullOrWhiteSpace($newVer)) {
        try {
            Move-Item -LiteralPath $tmpExe -Destination $YtDlpExe -Force
            $script:YtDlpLocalVer = $newVer
            $script:VersionStatus = "$newVer (已$banner)"
            $state.YtDlpAvailableVersion = ''
            Save-LauncherState $state
            Write-Host "[完成] yt-dlp $newVer 已就绪！" -ForegroundColor Green
            return $true
        } catch {
            Write-Host "[失败] 替换 yt-dlp.exe 失败: $_" -ForegroundColor Red
        }
    } else {
        Write-Host "[失败] 新下载的 yt-dlp.exe 校验未通过（$($probe.ErrorText)）。" -ForegroundColor Red
        Write-Host "  提示：若被杀毒软件拦截，请将目录 $BaseDir 加入白名单后重试。" -ForegroundColor Yellow
    }
    Remove-Item -LiteralPath $tmpExe -Force -ErrorAction SilentlyContinue
    return $false
}

function Invoke-YtDlpUpdate($state, [switch]$OnStartup) {
    $localVer = Get-LocalYtDlpVersion
    if ($OnStartup) { Write-Host "正在自动检查 yt-dlp 更新..." -ForegroundColor DarkCyan }
    else            { Write-Host "`n正在检查 yt-dlp 最新版本（当前: $localVer）..." -ForegroundColor Cyan }

    $cArgs = New-CurlArgs $state @('-sI', '-L', '--max-time', '6', '-o', 'NUL', '-w', '%{url_effective}', 'https://github.com/yt-dlp/yt-dlp/releases/latest')
    $effectiveUrl = (& curl.exe @cArgs 2>$null) -join ''
    if ($effectiveUrl -notmatch '/releases/tag/([^/\s]+)$') {
        $script:VersionStatus = "$localVer (检查超时，按 U 重试)"
        if (-not $OnStartup) { Write-Host "[提示] 无法连接 GitHub（若网络受限，可按 P 配置代理）。" -ForegroundColor Yellow }
        return
    }
    $remoteVer = $Matches[1].Trim()
    if (-not (Test-RemoteVersionNewer $remoteVer $localVer)) {
        $script:YtDlpLocalVer = $localVer
        $script:VersionStatus = "$localVer (最新)"
        if ($state.YtDlpAvailableVersion) { $state.YtDlpAvailableVersion = ''; Save-LauncherState $state }
        if (-not $OnStartup) { Write-Host "[最新] yt-dlp 已是最新版本 ($localVer)。" -ForegroundColor Green }
        return
    }

    Write-Host "[发现新版本] yt-dlp: $localVer -> $remoteVer" -ForegroundColor Yellow
    if (Install-YtDlpBinary $state '自动更新') {
        if ($OnStartup) { Start-Sleep -Milliseconds 1000 }
    } else {
        $script:VersionStatus = "$localVer (发现新版 $remoteVer，下载失败)"
    }
}

function Check-DenoUpdate($state, [switch]$VerboseOutput) {
    $script:DenoLocalVer = Get-LocalDenoVersion
    if (-not $script:DenoLocalVer) { return }
    if ($VerboseOutput) { Write-Host "正在检测 Deno 最新版本（当前: $($script:DenoLocalVer)）..." -ForegroundColor DarkCyan }

    $cArgs = New-CurlArgs $state @('-sI', '-L', '--max-time', '6', '-o', 'NUL', '-w', '%{url_effective}', 'https://github.com/denoland/deno/releases/latest')
    $effectiveUrl = (& curl.exe @cArgs 2>$null) -join ''
    if ($effectiveUrl -match '/releases/tag/v?([^/\s]+)$') {
        $remoteVer = $Matches[1].Trim()
        $state.DenoLastCheck = [DateTimeOffset]::Now.ToString('o')
        $state.DenoAvailableVersion = if (Test-RemoteVersionNewer $remoteVer $script:DenoLocalVer) { $remoteVer } else { '' }
        Save-LauncherState $state
        if ($VerboseOutput) {
            if ($state.DenoAvailableVersion) { Write-Host "[Deno] 发现新版本: $remoteVer（可在 [U] 中预约下次启动更新）。" -ForegroundColor Yellow }
            else                             { Write-Host "[Deno] 已是最新版本 ($($script:DenoLocalVer))。" -ForegroundColor Green }
        }
    } elseif ($VerboseOutput) { Write-Host "[Deno] 检测超时或网络不可达。" -ForegroundColor Yellow }
}

function Check-FfmpegUpdate($state, [switch]$VerboseOutput) {
    $script:FfmpegLocalVer = Get-LocalFfmpegVersion
    if (-not $script:FfmpegLocalVer) { return }
    if ($VerboseOutput) { Write-Host "正在检测 FFmpeg 最新构建（当前: $(Format-CompactDate $script:FfmpegLocalVer)）..." -ForegroundColor DarkCyan }

    $cArgs = New-CurlArgs $state @('-sI', '-L', '--max-time', '6', 'https://github.com/yt-dlp/FFmpeg-Builds/releases/download/latest/ffmpeg-master-latest-win64-gpl.zip')
    $headers = (& curl.exe @cArgs 2>$null) -join "`n"
    $matchesAll = [regex]::Matches($headers, '(?im)^last-modified:\s*(.+?)\s*$')
    if ($matchesAll.Count -gt 0) {
        try {
            $lastMod = $matchesAll[$matchesAll.Count - 1].Groups[1].Value.Trim()
            $remoteDate = [DateTimeOffset]::Parse($lastMod, [System.Globalization.CultureInfo]::InvariantCulture).ToUniversalTime().ToString('yyyyMMdd')
            $state.FfmpegLastCheck = [DateTimeOffset]::Now.ToString('o')
            $state.FfmpegAvailableVersion = if ($remoteDate -gt $script:FfmpegLocalVer) { $remoteDate } else { '' }
            Save-LauncherState $state
            if ($VerboseOutput) {
                if ($state.FfmpegAvailableVersion) { Write-Host "[FFmpeg] 发现新构建: $(Format-CompactDate $remoteDate)（可在 [U] 中预约下次启动更新）。" -ForegroundColor Yellow }
                else                               { Write-Host "[FFmpeg] 已是最新构建 ($(Format-CompactDate $script:FfmpegLocalVer))。" -ForegroundColor Green }
            }
        } catch {
            if ($VerboseOutput) { Write-Host "[FFmpeg] 解析远端日期失败。" -ForegroundColor Yellow }
        }
    } elseif ($VerboseOutput) { Write-Host "[FFmpeg] 检测超时或网络不可达。" -ForegroundColor Yellow }
}

function Check-Aria2Update($state, [switch]$VerboseOutput) {
    $script:Aria2LocalVer = Get-LocalAria2Version
    if (-not $script:Aria2LocalVer) {
        if ($VerboseOutput) { Write-Host "[aria2c] 尚未安装（可在 [U] -> [4] 安装）。" -ForegroundColor Yellow }
        return
    }
    if ($VerboseOutput) { Write-Host "正在检测 aria2c 最新版本（当前: $($script:Aria2LocalVer)）..." -ForegroundColor DarkCyan }

    $cArgs = New-CurlArgs $state @('-sI', '-L', '--max-time', '6', '-o', 'NUL', '-w', '%{url_effective}', 'https://github.com/aria2/aria2/releases/latest')
    $effectiveUrl = (& curl.exe @cArgs 2>$null) -join ''
    if ($effectiveUrl -match '/releases/tag/release-([0-9\.]+)$') {
        $remoteVer = $Matches[1].Trim()
        $state.Aria2LastCheck = [DateTimeOffset]::Now.ToString('o')
        $state.Aria2AvailableVersion = if (Test-RemoteVersionNewer $remoteVer $script:Aria2LocalVer) { $remoteVer } else { '' }
        Save-LauncherState $state
        if ($VerboseOutput) {
            if ($state.Aria2AvailableVersion) { Write-Host "[aria2c] 发现新版本: $remoteVer（可在 [U] 中预约下次启动更新）。" -ForegroundColor Yellow }
            else                              { Write-Host "[aria2c] 已是最新版本 ($($script:Aria2LocalVer))。" -ForegroundColor Green }
        }
    } elseif ($VerboseOutput) { Write-Host "[aria2c] 检测超时或网络不可达。" -ForegroundColor Yellow }
}

function Invoke-DenoInstallUpdate($state, [string]$BannerLabel = '预约更新') {
    Write-Host "`n[$BannerLabel] 正在下载并部署 Deno（约 42MB）..." -ForegroundColor Yellow
    $tmpZip = Join-Path $BaseDir '_tmp_deno.zip'
    $tmpDir = Join-Path $BaseDir '_tmp_deno'
    if (Test-Path -LiteralPath $tmpZip) { Remove-Item -LiteralPath $tmpZip -Force -ErrorAction SilentlyContinue }
    if (Test-Path -LiteralPath $tmpDir) { Remove-Item -LiteralPath $tmpDir -Recurse -Force -ErrorAction SilentlyContinue }

    if (-not (Invoke-GitHubDownload $state 'https://github.com/denoland/deno/releases/latest/download/deno-x86_64-pc-windows-msvc.zip' $tmpZip 8)) {
        if (Test-Path -LiteralPath $tmpZip) { Remove-Item -LiteralPath $tmpZip -Force -ErrorAction SilentlyContinue }
        Write-Host "[失败] Deno 下载失败（预约状态已保留，下次启动重试或在 [U] 取消）。" -ForegroundColor Red
        Start-Sleep -Milliseconds 1000
        return
    }
    [void](Expand-PortableZip $tmpZip $tmpDir)
    $newExe = Join-Path $tmpDir 'deno.exe'
    $ok = $false
    if (Test-Path -LiteralPath $newExe) {
        $probe = Invoke-ExeFirstLine $newExe @('--version')
        if ($probe.ExitCode -eq 0 -and $probe.FirstLine -match 'deno\s+([^\s]+)') {
            try {
                Move-Item -LiteralPath $newExe -Destination $DenoExe -Force
                $script:DenoLocalVer = $Matches[1].Trim()
                $state.DenoPendingUpdate = $false
                $state.DenoAvailableVersion = ''
                $state.DenoLastCheck = [DateTimeOffset]::Now.ToString('o')
                Save-LauncherState $state
                Write-Host "[完成] Deno 已部署/升级至 $($script:DenoLocalVer)！" -ForegroundColor Green
                $ok = $true
            } catch { Write-Host "[失败] 替换 deno.exe 失败: $_" -ForegroundColor Red }
        }
    }
    if (-not $ok) { Write-Host "[失败] Deno 校验未通过，已保留原状态。" -ForegroundColor Red }
    if (Test-Path -LiteralPath $tmpZip) { Remove-Item -LiteralPath $tmpZip -Force -ErrorAction SilentlyContinue }
    if (Test-Path -LiteralPath $tmpDir) { Remove-Item -LiteralPath $tmpDir -Recurse -Force -ErrorAction SilentlyContinue }
    Start-Sleep -Milliseconds 800
}

function Invoke-FfmpegInstallUpdate($state, [string]$BannerLabel = '预约更新') {
    Write-Host "`n[$BannerLabel] 正在下载并部署 FFmpeg（约 200MB，请稍候）..." -ForegroundColor Yellow
    $tmpZip = Join-Path $BaseDir '_tmp_ffmpeg.zip'
    $tmpDir = Join-Path $BaseDir '_tmp_ffmpeg'
    if (Test-Path -LiteralPath $tmpZip) { Remove-Item -LiteralPath $tmpZip -Force -ErrorAction SilentlyContinue }
    if (Test-Path -LiteralPath $tmpDir) { Remove-Item -LiteralPath $tmpDir -Recurse -Force -ErrorAction SilentlyContinue }

    if (-not (Invoke-GitHubDownload $state 'https://github.com/yt-dlp/FFmpeg-Builds/releases/download/latest/ffmpeg-master-latest-win64-gpl.zip' $tmpZip 10)) {
        if (Test-Path -LiteralPath $tmpZip) { Remove-Item -LiteralPath $tmpZip -Force -ErrorAction SilentlyContinue }
        Write-Host "[失败] FFmpeg 下载失败（预约状态已保留，下次启动重试或在 [U] 取消）。" -ForegroundColor Red
        Start-Sleep -Milliseconds 1000
        return
    }
    Write-Host "正在解压 FFmpeg..." -ForegroundColor DarkCyan
    [void](Expand-PortableZip $tmpZip $tmpDir)
    $newFfmpeg  = Get-ChildItem -LiteralPath $tmpDir -Recurse -Filter 'ffmpeg.exe'  -ErrorAction SilentlyContinue | Select-Object -First 1
    $newFfprobe = Get-ChildItem -LiteralPath $tmpDir -Recurse -Filter 'ffprobe.exe' -ErrorAction SilentlyContinue | Select-Object -First 1
    $ok = $false
    if ($newFfmpeg -and $newFfprobe) {
        $probe = Invoke-ExeFirstLine $newFfmpeg.FullName @('-version')
        if ($probe.ExitCode -eq 0 -and $probe.FirstLine) {
            try {
                Move-Item -LiteralPath $newFfmpeg.FullName  -Destination $FfmpegExe  -Force
                Move-Item -LiteralPath $newFfprobe.FullName -Destination $FfprobeExe -Force
                $script:FfmpegLocalVer = Get-LocalFfmpegVersion
                $state.FfmpegPendingUpdate = $false
                $state.FfmpegAvailableVersion = ''
                $state.FfmpegLastCheck = [DateTimeOffset]::Now.ToString('o')
                Save-LauncherState $state
                Write-Host "[完成] FFmpeg 已部署/升级至 $(Format-CompactDate $script:FfmpegLocalVer)！" -ForegroundColor Green
                $ok = $true
            } catch { Write-Host "[失败] 替换 FFmpeg 失败: $_" -ForegroundColor Red }
        }
    }
    if (-not $ok) { Write-Host "[失败] FFmpeg 校验未通过，已保留原状态。" -ForegroundColor Red }
    if (Test-Path -LiteralPath $tmpZip) { Remove-Item -LiteralPath $tmpZip -Force -ErrorAction SilentlyContinue }
    if (Test-Path -LiteralPath $tmpDir) { Remove-Item -LiteralPath $tmpDir -Recurse -Force -ErrorAction SilentlyContinue }
    Start-Sleep -Milliseconds 800
}

function Invoke-Aria2InstallUpdate($state, [string]$BannerLabel = '组件部署') {
    Write-Host "`n[$BannerLabel] 正在下载并部署 aria2c 多线程加速引擎（约 2.4MB）..." -ForegroundColor Yellow
    $ver = '1.37.0'
    if (Get-Command 'curl.exe' -ErrorAction SilentlyContinue) {
        $cArgs = New-CurlArgs $state @('-sI', '-L', '--max-time', '6', '-o', 'NUL', '-w', '%{url_effective}', 'https://github.com/aria2/aria2/releases/latest')
        $effUrl = (& curl.exe @cArgs 2>$null) -join ''
        if ($effUrl -match '/releases/tag/release-([0-9\.]+)$') { $ver = $Matches[1].Trim() }
    }
    $dlUrl  = "https://github.com/aria2/aria2/releases/download/release-$ver/aria2-$ver-win-64bit-build1.zip"
    $tmpZip = Join-Path $BaseDir '_tmp_aria2.zip'
    $tmpDir = Join-Path $BaseDir '_tmp_aria2'
    if (Test-Path -LiteralPath $tmpZip) { Remove-Item -LiteralPath $tmpZip -Force -ErrorAction SilentlyContinue }
    if (Test-Path -LiteralPath $tmpDir) { Remove-Item -LiteralPath $tmpDir -Recurse -Force -ErrorAction SilentlyContinue }

    if (-not (Invoke-GitHubDownload $state $dlUrl $tmpZip 10)) {
        if (Test-Path -LiteralPath $tmpZip) { Remove-Item -LiteralPath $tmpZip -Force -ErrorAction SilentlyContinue }
        Write-Host "[提示] aria2c 下载失败，将自动使用 yt-dlp 原生 10M 分块模式（稍后可在 [U] 中补充安装）。" -ForegroundColor Yellow
        return $false
    }
    [void](Expand-PortableZip $tmpZip $tmpDir)
    $newExe = Get-ChildItem -LiteralPath $tmpDir -Recurse -Filter 'aria2c.exe' -ErrorAction SilentlyContinue | Select-Object -First 1
    $ok = $false
    if ($newExe) {
        $probe = Invoke-ExeFirstLine $newExe.FullName @('--version')
        if ($probe.ExitCode -eq 0 -and $probe.FirstLine -match 'aria2\s+version\s+([^\s]+)') {
            try {
                Move-Item -LiteralPath $newExe.FullName -Destination $Aria2Exe -Force
                $script:Aria2LocalVer = $Matches[1].Trim()
                $state.Aria2PendingUpdate = $false
                $state.Aria2AvailableVersion = ''
                $state.Aria2LastCheck = [DateTimeOffset]::Now.ToString('o')
                Save-LauncherState $state
                Write-Host "[完成] aria2c $($script:Aria2LocalVer) 已就绪（已启用智能多线程加速）！" -ForegroundColor Green
                $ok = $true
            } catch { Write-Host "[失败] 替换 aria2c.exe 失败: $_" -ForegroundColor Red }
        }
    }
    if (-not $ok) { Write-Host "[失败] aria2c 校验未通过。" -ForegroundColor Red }
    if (Test-Path -LiteralPath $tmpZip) { Remove-Item -LiteralPath $tmpZip -Force -ErrorAction SilentlyContinue }
    if (Test-Path -LiteralPath $tmpDir) { Remove-Item -LiteralPath $tmpDir -Recurse -Force -ErrorAction SilentlyContinue }
    return $ok
}

function Initialize-MissingDependencies($state) {
    $needYtDlp  = -not (Test-Path -LiteralPath $YtDlpExe)
    $needDeno   = -not (Test-Path -LiteralPath $DenoExe)
    $needFfmpeg = (-not (Test-Path -LiteralPath $FfmpegExe)) -or (-not (Test-Path -LiteralPath $FfprobeExe))
    $needAria2  = -not (Test-Path -LiteralPath $Aria2Exe)
    if (-not ($needYtDlp -or $needDeno -or $needFfmpeg)) { return $false }

    if (-not [Console]::IsOutputRedirected) { try { Clear-Host } catch {} }
    Write-Host "============================================================" -ForegroundColor Cyan
    Write-Host "          首次运行自动部署 - 正在准备下载所需组件" -ForegroundColor Cyan
    Write-Host "============================================================" -ForegroundColor Cyan
    Write-Host "  只需首次联网下载一次，全部来自开源项目官方源，免费无广告：" -ForegroundColor Gray
    Write-Host "  程序目录 : $BaseDir" -ForegroundColor Gray
    Write-Host "  待下载项 :" -ForegroundColor Yellow
    if ($needYtDlp)  { Write-Host "    - yt-dlp.exe (视频下载核心，约 23 MB)" -ForegroundColor White }
    if ($needDeno)   { Write-Host "    - deno.exe   (YouTube 解析加速组件，约 42 MB)" -ForegroundColor White }
    if ($needFfmpeg) { Write-Host "    - FFmpeg     (高清音视频合并与字幕压制工具，约 200 MB)" -ForegroundColor White }
    if ($needAria2)  { Write-Host "    - aria2c.exe (多线程下载加速引擎，约 2.4 MB)" -ForegroundColor White }
    Write-Host "------------------------------------------------------------" -ForegroundColor DarkGray

    $sysProxy = Get-SystemProxyAddress
    if ([string]::IsNullOrWhiteSpace($state.Proxy)) {
        if ($sysProxy) {
            Write-Host "[已自动检测到系统代理]（直接回车即可自动使用）" -ForegroundColor Green
        } else {
            Write-Host "提示：组件托管在 GitHub，国内直连若较慢可输入代理地址（常见如 http://127.0.0.1:7890 或 7897 / 10809）。" -ForegroundColor Gray
        }
        $initProxy = (Read-Host "代理地址（直接回车使用$(if ($sysProxy) { '系统代理' } else { '直连/默认网络' })）").Trim()
        if (-not [string]::IsNullOrWhiteSpace($initProxy)) {
            $state.Proxy = $initProxy
            Save-LauncherState $state
        }
    }

    if ($needYtDlp) {
        while (-not (Install-YtDlpBinary $state '首次部署')) {
            Write-Host "`n[提示] 可能是 GitHub 暂时连接超时。" -ForegroundColor Yellow
            $retry = (Read-Host "输入新的代理地址立即重试（如 http://127.0.0.1:7890），输入 R 直接重试，或直接回车退出").Trim()
            if ([string]::IsNullOrWhiteSpace($retry)) { exit 1 }
            if ($retry -inotmatch '^(r|retry)$') {
                $state.Proxy = $retry
                Save-LauncherState $state
            }
        }
    }
    if ($needDeno)   { Invoke-DenoInstallUpdate   -state $state -BannerLabel '首次部署' }
    if ($needFfmpeg) { Invoke-FfmpegInstallUpdate -state $state -BannerLabel '首次部署' }
    if ($needAria2)  { [void](Invoke-Aria2InstallUpdate -state $state -BannerLabel '首次部署') }
    if (-not (Test-Path -LiteralPath $state.DownloadDir)) { New-Item -ItemType Directory -Path $state.DownloadDir -Force | Out-Null }

    Write-Host "`n自动部署完成！接下来进入极速上手引导..." -ForegroundColor Green
    Start-Sleep -Milliseconds 1000
    return $needYtDlp
}

function Get-ComponentStatusLine($state) {
    $denoPart = if (-not $script:DenoLocalVer) { 'Deno 未安装' }
        elseif ($state.DenoPendingUpdate)      { "Deno $($script:DenoLocalVer) [已预约下次启动更新]" }
        elseif ($state.DenoAvailableVersion)   { "Deno $($script:DenoLocalVer) [发现新版 $($state.DenoAvailableVersion)]" }
        else                                   { "Deno $($script:DenoLocalVer) (最新)" }

    $ffPart = if (-not $script:FfmpegLocalVer) { 'FFmpeg 未安装' }
        else {
            $d = Format-CompactDate $script:FfmpegLocalVer
            if ($state.FfmpegPendingUpdate)      { "FFmpeg $d [已预约下次启动更新]" }
            elseif ($state.FfmpegAvailableVersion) { "FFmpeg $d [发现新版 $(Format-CompactDate $state.FfmpegAvailableVersion)]" }
            else                                   { "FFmpeg $d (最新)" }
        }

    $ariaPart = if (-not $script:Aria2LocalVer) { 'aria2c 未安装' }
        elseif ($state.Aria2PendingUpdate)      { "aria2c $($script:Aria2LocalVer) [已预约下次启动更新]" }
        elseif ($state.Aria2AvailableVersion)   { "aria2c $($script:Aria2LocalVer) [发现新版 $($state.Aria2AvailableVersion)]" }
        elseif ($state.UseAria2)                { "aria2c $($script:Aria2LocalVer) (最新·智能开)" }
        else                                    { "aria2c $($script:Aria2LocalVer) (最新·已关)" }
    return "$denoPart  |  $ffPart  |  $ariaPart"
}

function Start-BackgroundMaintenance($state, [bool]$skipYtDlpCheck = $false) {
    Stop-BackgroundMaintenance
    if (-not (Get-Command 'curl.exe' -ErrorAction SilentlyContinue)) { return }

    $biliCookie = if ($state.CookieMode -eq 'file') { Resolve-CookieFile 'Bilibili' } else { $null }
    $effBgProxy = if (-not [string]::IsNullOrWhiteSpace($state.Proxy)) { $state.Proxy.Trim() } else { Get-SystemProxyAddress }
    $cfg = @{
        Proxy        = $effBgProxy
        AppRepo      = $AppRepo
        CheckYtDlp   = ([bool]$state.AutoUpdate -and -not $skipYtDlpCheck -and -not [string]::IsNullOrWhiteSpace($script:YtDlpLocalVer))
        CheckDeno    = ((-not [string]::IsNullOrWhiteSpace($script:DenoLocalVer)) -and (Test-CheckIntervalDue $state.DenoLastCheck 7))
        CheckFfmpeg  = ((-not [string]::IsNullOrWhiteSpace($script:FfmpegLocalVer)) -and (Test-CheckIntervalDue $state.FfmpegLastCheck 30))
        CheckAria2   = ((-not [string]::IsNullOrWhiteSpace($script:Aria2LocalVer)) -and (Test-CheckIntervalDue $state.Aria2LastCheck 30))
        CheckLaunch  = (Test-CheckIntervalDue $state.LauncherLastCheck 7)
        BiliCookie   = $biliCookie
    }
    if (-not ($cfg.CheckYtDlp -or $cfg.CheckDeno -or $cfg.CheckFfmpeg -or $cfg.CheckAria2 -or $cfg.CheckLaunch -or $cfg.BiliCookie)) {
        return
    }

    try {
        $ps = [System.Management.Automation.PowerShell]::Create()
        [void]$ps.AddScript({
            param($c)
            $res = @{
                YtDlpRemoteVer    = ''
                DenoRemoteVer     = ''
                FfmpegRemoteDate  = ''
                Aria2RemoteVer    = ''
                LauncherRemoteTag = ''
                BiliApiRaw        = ''
                BiliChecked       = $false
            }
            $proxyArgs = @('-q', '--proto', '=https', '--proto-redir', '=https')
            if (-not [string]::IsNullOrWhiteSpace($c.Proxy)) { $proxyArgs += @('-x', $c.Proxy) }

            if ($c.BiliCookie -and (Test-Path -LiteralPath $c.BiliCookie)) {
                $res.BiliChecked = $true
                $bArgs = $proxyArgs + @('-s', '--max-time', '5', '-b', $c.BiliCookie, '-A', 'Mozilla/5.0 (Windows NT 10.0; Win64; x64)', 'https://api.bilibili.com/x/web-interface/nav')
                $res.BiliApiRaw = (& curl.exe @bArgs 2>$null) -join ''
            }
            if ($c.CheckYtDlp) {
                $a = $proxyArgs + @('-sI', '-L', '--max-time', '5', '-o', 'NUL', '-w', '%{url_effective}', 'https://github.com/yt-dlp/yt-dlp/releases/latest')
                $u = (& curl.exe @a 2>$null) -join ''
                if ($u -match '/releases/tag/([^/\s]+)$') { $res.YtDlpRemoteVer = $Matches[1].Trim() }
            }
            if ($c.CheckDeno) {
                $a = $proxyArgs + @('-sI', '-L', '--max-time', '5', '-o', 'NUL', '-w', '%{url_effective}', 'https://github.com/denoland/deno/releases/latest')
                $u = (& curl.exe @a 2>$null) -join ''
                if ($u -match '/releases/tag/v?([^/\s]+)$') { $res.DenoRemoteVer = $Matches[1].Trim() }
            }
            if ($c.CheckFfmpeg) {
                $a = $proxyArgs + @('-sI', '-L', '--max-time', '5', 'https://github.com/yt-dlp/FFmpeg-Builds/releases/download/latest/ffmpeg-master-latest-win64-gpl.zip')
                $h = (& curl.exe @a 2>$null) -join "`n"
                $ms = [regex]::Matches($h, '(?im)^last-modified:\s*(.+?)\s*$')
                if ($ms.Count -gt 0) {
                    try {
                        $lm = $ms[$ms.Count - 1].Groups[1].Value.Trim()
                        $res.FfmpegRemoteDate = [DateTimeOffset]::Parse($lm, [System.Globalization.CultureInfo]::InvariantCulture).ToUniversalTime().ToString('yyyyMMdd')
                    } catch {}
                }
            }
            if ($c.CheckAria2) {
                $a = $proxyArgs + @('-sI', '-L', '--max-time', '5', '-o', 'NUL', '-w', '%{url_effective}', 'https://github.com/aria2/aria2/releases/latest')
                $u = (& curl.exe @a 2>$null) -join ''
                if ($u -match '/releases/tag/release-([0-9\.]+)$') { $res.Aria2RemoteVer = $Matches[1].Trim() }
            }
            if ($c.CheckLaunch) {
                $a = $proxyArgs + @('-sI', '-L', '--max-time', '5', '-o', 'NUL', '-w', '%{url_effective}', "https://github.com/$($c.AppRepo)/releases/latest")
                $u = (& curl.exe @a 2>$null) -join ''
                if ($u -match '/releases/tag/([^/\s]+)$') { $res.LauncherRemoteTag = $Matches[1].Trim() }
            }
            return $res
        }).AddArgument($cfg)
        $handle = $ps.BeginInvoke()
        $script:BgMaintJob = [PSCustomObject]@{ Ps = $ps; Handle = $handle; BiliCookie = $biliCookie; CheckedYtDlp = $cfg.CheckYtDlp }
    } catch {
        $script:BgMaintJob = $null
    }
}

function Stop-BackgroundMaintenance {
    if ($null -eq $script:BgMaintJob) { return }
    try {
        if (-not $script:BgMaintJob.Handle.IsCompleted) { $script:BgMaintJob.Ps.Stop() }
    } catch {}
    try { $script:BgMaintJob.Ps.Dispose() } catch {}
    $script:BgMaintJob = $null
}

function Sync-BackgroundMaintenance($state, [int]$WaitMs = 0) {
    if ($null -eq $script:BgMaintJob) { return }
    if ($WaitMs -gt 0 -and -not $script:BgMaintJob.Handle.IsCompleted) {
        try { [void]$script:BgMaintJob.Handle.AsyncWaitHandle.WaitOne($WaitMs) } catch {}
    }
    if (-not $script:BgMaintJob.Handle.IsCompleted) { return }

    $job = $script:BgMaintJob
    $script:BgMaintJob = $null
    $res = $null
    try {
        $out = $job.Ps.EndInvoke($job.Handle)
        if ($out -and $out.Count -gt 0) { $res = $out[0] }
    } catch {}
    finally { try { $job.Ps.Dispose() } catch {} }
    if ($null -eq $res) { return }

    $nowIso = [DateTimeOffset]::Now.ToString('o')
    $dirty  = $false

    if ($job.CheckedYtDlp) {
        if (-not [string]::IsNullOrWhiteSpace($res.YtDlpRemoteVer)) {
            if (-not (Test-RemoteVersionNewer $res.YtDlpRemoteVer $script:YtDlpLocalVer)) {
                $script:VersionStatus = "$($script:YtDlpLocalVer) (最新)"
                if ($state.YtDlpAvailableVersion) { $state.YtDlpAvailableVersion = ''; $dirty = $true }
            } else {
                $state.YtDlpAvailableVersion = $res.YtDlpRemoteVer; $dirty = $true
                $script:VersionStatus = "$($script:YtDlpLocalVer) [发现新版 $($res.YtDlpRemoteVer)，按 U 立即升级或下次启动自动升]"
            }
        } elseif ($script:VersionStatus -like '*后台检测中*') {
            $script:VersionStatus = "$($script:YtDlpLocalVer) (后台检测超时，按 U 重试)"
        }
    }
    if (-not [string]::IsNullOrWhiteSpace($res.DenoRemoteVer)) {
        $state.DenoLastCheck = $nowIso
        $state.DenoAvailableVersion = if (Test-RemoteVersionNewer $res.DenoRemoteVer $script:DenoLocalVer) { $res.DenoRemoteVer } else { '' }
        $dirty = $true
    }
    if (-not [string]::IsNullOrWhiteSpace($res.FfmpegRemoteDate)) {
        $state.FfmpegLastCheck = $nowIso
        $state.FfmpegAvailableVersion = if ($res.FfmpegRemoteDate -gt $script:FfmpegLocalVer) { $res.FfmpegRemoteDate } else { '' }
        $dirty = $true
    }
    if (-not [string]::IsNullOrWhiteSpace($res.Aria2RemoteVer)) {
        $state.Aria2LastCheck = $nowIso
        $state.Aria2AvailableVersion = if (Test-RemoteVersionNewer $res.Aria2RemoteVer $script:Aria2LocalVer) { $res.Aria2RemoteVer } else { '' }
        $dirty = $true
    }
    if (-not [string]::IsNullOrWhiteSpace($res.LauncherRemoteTag)) {
        $state.LauncherLastCheck = $nowIso
        $state.LauncherAvailableVersion = if (Test-RemoteVersionNewer $res.LauncherRemoteTag $AppVersion) { $res.LauncherRemoteTag } else { '' }
        $dirty = $true
    }
    if ($res.BiliChecked -and $state.CookieMode -eq 'file' -and $job.BiliCookie -and (Test-Path -LiteralPath $job.BiliCookie)) {
        $parsedBili = ConvertTo-BilibiliAccountFromNavJson -rawJson $res.BiliApiRaw -cookieFile $job.BiliCookie
        if ($parsedBili) { $script:BiliAccount = $parsedBili }
    }
    if ($dirty) { Save-LauncherState $state }
}

