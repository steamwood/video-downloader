# ============================================================================
# 8. Download Execution Engine (Protected Cookie Copy + Unified Studio Runner)
# ============================================================================
function New-YtDlpContext([string]$site, $state, [string]$workerSuffix = '', [string]$url = '', [object]$overrideSiteSubfolder = $null, [int]$aria2Connections = 0) {
    $effectiveDir = Get-EffectiveDownloadDir -site $site -state $state -url $url -overrideSiteSubfolder $overrideSiteSubfolder
    $argsList = [System.Collections.Generic.List[string]]::new()
    $argsList.Add('--encoding');           $argsList.Add('utf-8')
    $argsList.Add('--ffmpeg-location');    $argsList.Add($BaseDir)
    $argsList.Add('--embed-metadata')
    $argsList.Add('--concurrent-fragments'); $argsList.Add('8')
    $argsList.Add('--http-chunk-size');    $argsList.Add('10M')
    $argsList.Add('--socket-timeout');     $argsList.Add('15')
    $argsList.Add('--retries');            $argsList.Add('6')
    $argsList.Add('--fragment-retries');   $argsList.Add('6')
    $argsList.Add('-S');                   $argsList.Add('res,fps,proto:https')
    $argsList.Add('-P');                   $argsList.Add($effectiveDir)

    $manualProxy = if (-not [string]::IsNullOrWhiteSpace($state.Proxy)) { $state.Proxy.Trim() } else { '' }
    if ($manualProxy) { $argsList.Add('--proxy'); $argsList.Add($manualProxy) }

    $aria2Active = $false; $aria2Conn = 0; $aria2Note = 'yt-dlp 原生 10M 分块'
    if ($site -eq 'YouTube') {
        # Google googlevideo.com throttles parallel HTTP Range headers from aria2c down to ~50 KiB/s/conn;
        # yt-dlp native + 10M chunking consistently sustains 20-25 MiB/s on the same edge.
        $aria2Note = 'yt-dlp 原生 10M 分块（YouTube 自动规避 aria2c 限速）'
    } elseif ($state.UseAria2 -and (Test-Path -LiteralPath $Aria2Exe)) {
        $sysProxy = if (-not $manualProxy) { Get-SystemProxyAddress } else { '' }
        $effProxy = if ($manualProxy) { $manualProxy } else { $sysProxy }
        if ($effProxy -match '(?i)^socks') {
            $aria2Note = 'yt-dlp 原生 10M 分块（SOCKS 代理自动回退）'
        } elseif ($effProxy -and $effProxy -match '[\s\x00-\x1f\x7f"''`]') {
            $aria2Note = 'yt-dlp 原生 10M 分块（代理格式不兼容 aria2c，自动回退）'
        } else {
            $aria2Conn = if ($aria2Connections -gt 0) { $aria2Connections } elseif ($site -eq 'Bilibili') { 4 } else { 8 }
            $aria2Opts = "-x $aria2Conn -s $aria2Conn -k 1M --min-split-size=1M --file-allocation=none --check-certificate=true --connect-timeout=10 --timeout=15 --lowest-speed-limit=80K --max-tries=5 --retry-wait=1 --console-log-level=warn --summary-interval=0 --show-console-readout=true --human-readable=true --enable-color=false"
            if (-not $manualProxy -and $sysProxy) {
                $aria2Opts += " --all-proxy=$sysProxy"
            }
            $argsList.Add('--downloader');      $argsList.Add('http:aria2c')
            $argsList.Add('--downloader');      $argsList.Add('https:aria2c')
            $argsList.Add('--downloader-args'); $argsList.Add("aria2c:$aria2Opts")
            $aria2Active = $true
            $aria2Note   = "aria2c 多线程加速 ($aria2Conn 线程) + 10M 分块"
        }
    }

    $tempCookie = $null; $cookieLabel = '无'
    if ($state.CookieMode -eq 'browser') {
        $argsList.Add('--cookies-from-browser'); $argsList.Add($state.CookieBrowser)
        $cookieLabel = "浏览器直读 ($($state.CookieBrowser))"
    } else {
        $srcCookie = Resolve-CookieFile $site
        if ($srcCookie) {
            $sfx = if ([string]::IsNullOrEmpty($workerSuffix)) { '' } else { "_$workerSuffix" }
            $tempCookie = Join-Path $BaseDir ("_runtime_cookies_{0}{1}.txt" -f $PID, $sfx)
            Copy-Item -LiteralPath $srcCookie -Destination $tempCookie -Force
            $argsList.Add('--cookies'); $argsList.Add($tempCookie)
            $cookieLabel = Split-Path -Leaf $srcCookie
        }
    }
    return [PSCustomObject]@{
        BaseArgs             = $argsList
        TempCookie           = $tempCookie
        CookieLabel          = $cookieLabel
        EffectiveDownloadDir = $effectiveDir
        Aria2Active          = $aria2Active
        Aria2Connections     = $aria2Conn
        Aria2Note            = $aria2Note
    }
}

function Dispose-YtDlpContext($ctx) {
    if ($ctx -and $ctx.TempCookie -and (Test-Path -LiteralPath $ctx.TempCookie)) { Remove-Item -LiteralPath $ctx.TempCookie -Force -ErrorAction SilentlyContinue }
}

function Show-DownloadFailureHint([string]$site, $state) {
    if ($site -eq 'YouTube' -and [string]::IsNullOrWhiteSpace($state.Proxy)) {
        Write-Host "提示：下载 YouTube 若遇网络超时，可按 P 配置本地代理（如 http://127.0.0.1:7890）。" -ForegroundColor Yellow
    } elseif ($site -eq 'Bilibili' -and $script:BiliAccount -and $script:BiliAccount.IsLogin -eq $false) {
        Write-Host "提示：B 站当前未登录或 Cookie 已失效，请按 K 重新导入或开启 Firefox 直读。" -ForegroundColor Yellow
    }
}

function Stop-ProcessTree($proc) {
    if ($null -eq $proc) { return }
    try {
        if (-not $proc.HasExited) {
            & taskkill.exe /F /T /PID $proc.Id 2>$null | Out-Null
            if (-not $proc.HasExited) { try { $proc.Kill() } catch {} }
            try { [void]$proc.WaitForExit(1500) } catch {}
        }
    } catch {}
}

$script:CancelCaptureDepth = 0
function Enter-CancelCapture {
    if ([Console]::IsInputRedirected) { return }
    try {
        if ($script:CancelCaptureDepth -le 0) {
            $script:PrevTreatCtrlC = [Console]::TreatControlCAsInput
            [Console]::TreatControlCAsInput = $true
            while ([Console]::KeyAvailable) { [void][Console]::ReadKey($true) }
            $script:CancelCaptureDepth = 1
        } else {
            $script:CancelCaptureDepth++
        }
    } catch {}
}

function Exit-CancelCapture {
    if ([Console]::IsInputRedirected) { return }
    try {
        if ($script:CancelCaptureDepth -gt 0) { $script:CancelCaptureDepth-- }
        if ($script:CancelCaptureDepth -eq 0) {
            [Console]::TreatControlCAsInput = $script:PrevTreatCtrlC
        }
    } catch {}
}

function Test-CancelKeyPressed {
    if ($script:CancelRequested) { return $true }
    if ([Console]::IsInputRedirected) { return $false }
    try {
        while ([Console]::KeyAvailable) {
            $k = [Console]::ReadKey($true)
            $isCtrlC = (($k.Key -eq [ConsoleKey]::C) -and (($k.Modifiers -band [ConsoleModifiers]::Control) -ne 0)) -or ($k.KeyChar -eq [char]3)
            if ($k.Key -eq [ConsoleKey]::Escape -or $isCtrlC) {
                $script:CancelRequested = $true
                return $true
            }
        }
    } catch {}
    return $false
}

function New-LogCursor {
    return [PSCustomObject]@{ Offset = 0L; Pending = ''; Decoder = [System.Text.UTF8Encoding]::new($false).GetDecoder() }
}

function Read-LogDelta([string]$path, $cursor, [switch]$FlushTail) {
    $lines = [System.Collections.Generic.List[string]]::new()
    if (Test-Path -LiteralPath $path) {
        $fs = $null
        try {
            $fs = [System.IO.FileStream]::new($path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
            if ($fs.Length -gt $cursor.Offset) {
                [void]$fs.Seek($cursor.Offset, [System.IO.SeekOrigin]::Begin)
                $toRead = [int][Math]::Min(131072L, ($fs.Length - $cursor.Offset))
                $buf = New-Object byte[] $toRead
                $n = $fs.Read($buf, 0, $toRead)
                if ($n -gt 0) {
                    $cursor.Offset += $n
                    $cc = $cursor.Decoder.GetCharCount($buf, 0, $n, [bool]$FlushTail)
                    $chars = New-Object char[] $cc
                    [void]$cursor.Decoder.GetChars($buf, 0, $n, $chars, 0, [bool]$FlushTail)
                    $chunk = $cursor.Pending + ([string]::new($chars))
                    $parts = $chunk -split "`r`n|`r|`n"
                    if ($chunk.EndsWith("`n") -or $chunk.EndsWith("`r") -or $FlushTail) {
                        $cursor.Pending = ''
                        foreach ($p in $parts) { if ($p.Length -gt 0) { $lines.Add($p) } }
                    } else {
                        $cursor.Pending = $parts[$parts.Count - 1]
                        for ($i = 0; $i -lt ($parts.Count - 1); $i++) { if ($parts[$i].Length -gt 0) { $lines.Add($parts[$i]) } }
                    }
                }
            }
        } catch {}
        finally { if ($fs) { $fs.Dispose() } }
    }
    if ($FlushTail -and $cursor.Pending.Length -gt 0) {
        $lines.Add($cursor.Pending)
        $cursor.Pending = ''
    }
    return $lines
}

function Clear-PartialDownloadFiles([string[]]$dirs, [DateTime]$sinceTime) {
    $cutoff = $sinceTime.AddSeconds(-3)
    $found  = [System.Collections.Generic.List[System.IO.FileInfo]]::new()
    $seenDirs = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)

    foreach ($d in $dirs) {
        if ([string]::IsNullOrWhiteSpace($d) -or -not (Test-Path -LiteralPath $d)) { continue }
        if (-not $seenDirs.Add($d)) { continue }
        foreach ($f in (Get-ChildItem -LiteralPath $d -File -ErrorAction SilentlyContinue)) {
            if ($f.LastWriteTime -lt $cutoff) { continue }
            $n = $f.Name
            if ($n -match '(?i)(\.part(-Frag\d+)?|\.aria2|\.ytdl|\.temp\.[a-z0-9]+|\.f\d+\.(mp4|m4a|webm|mkv|mp3|opus|ts))$') {
                $found.Add($f)
            }
        }
    }
    if ($found.Count -eq 0) { return }

    $totalBytes = 0L
    foreach ($f in $found) { $totalBytes += $f.Length }
    Write-Host "`n检测到 $($found.Count) 个未完成的下载半成品残留（共 $(Format-FileSize $totalBytes)）：" -ForegroundColor Yellow
    foreach ($f in $found) { Write-Host "  - $($f.FullName) ($(Format-FileSize $f.Length))" -ForegroundColor Gray }
    $doClean = -not [Console]::IsInputRedirected -and (Read-YesNoPrompt '确认清单中的文件均属于本任务并删除？（默认保留断点）' $false)
    if ($doClean) {
        foreach ($f in $found) { Remove-Item -LiteralPath $f.FullName -Force -ErrorAction SilentlyContinue }
        Write-Host "[已清理] 已删除 $($found.Count) 个未完成半成品文件。" -ForegroundColor Green
    } else {
        Write-Host "[已保留] 已保留断点文件，下次粘贴相同链接将自动续传。" -ForegroundColor DarkCyan
    }
}

function Fetch-YtDlpJson($ctx, [string[]]$extraArgs, [string]$url) {
    if ($script:CancelRequested) { return $null }
    $jArgs = [System.Collections.Generic.List[string]]::new()
    $jArgs.AddRange($ctx.BaseArgs)
    if ($extraArgs) { $jArgs.AddRange($extraArgs) }
    $jArgs.Add('-J')
    $jArgs.Add($url)

    $script:RunSeq++
    $runDir = Join-Path $BaseDir ("_run_work_{0}_j{1}" -f $PID, $script:RunSeq)
    New-Item -ItemType Directory -Path $runDir -Force | Out-Null
    $outFile = Join-Path $runDir 'json_out.txt'
    $errFile = Join-Path $runDir 'json_err.txt'

    $proc = $null
    Enter-CancelCapture
    try {
        $proc = Start-ManagedProcess $YtDlpExe $jArgs.ToArray() $runDir $outFile $errFile
        while (-not $proc.HasExited) {
            if (Test-CancelKeyPressed) {
                Stop-ProcessTree $proc
                Write-Host "`n[已急停] 已取消链接解析。" -ForegroundColor Yellow
                return $null
            }
            Start-Sleep -Milliseconds 100
        }
        if ($proc.ExitCode -ne 0 -or -not (Test-Path -LiteralPath $outFile)) { return $null }
        $raw = [System.IO.File]::ReadAllText($outFile, [System.Text.UTF8Encoding]::new($false))
        if ([string]::IsNullOrWhiteSpace($raw)) { return $null }
        try { return ($raw | ConvertFrom-Json) } catch { return $null }
    } finally {
        Exit-CancelCapture
        if ($proc -and -not $proc.HasExited) { Stop-ProcessTree $proc }
        if (Test-Path -LiteralPath $runDir) { Remove-Item -LiteralPath $runDir -Recurse -Force -ErrorAction SilentlyContinue }
    }
}

function Invoke-SubtitleTrackFetch($ctx, $track, [string]$workDir, [string]$prefix, [string]$url, [string]$playlistItem = '') {
    $dl = [System.Collections.Generic.List[string]]::new()
    $dl.AddRange($ctx.BaseArgs)
    if (-not [string]::IsNullOrEmpty($playlistItem)) {
        $dl.AddRange([string[]]@('--yes-playlist', '-I', $playlistItem))
    } else {
        $dl.Add('--no-playlist')
    }
    $dl.AddRange([string[]]@('--skip-download', '--no-embed-thumbnail', '--no-write-thumbnail'))
    $prefix += '_' + [guid]::NewGuid().ToString('N')
    if ($track.Source -eq 'official') { $dl.Add('--write-subs') } else { $dl.Add('--write-auto-subs') }
    $dl.AddRange([string[]]@('--sub-langs', $track.Code, '--convert-subs', 'srt', '-P', "home:$workDir", '-P', "subtitle:$workDir", '-o', "$prefix.%(ext)s", $url))
    & $YtDlpExe @dl 2>&1 | ForEach-Object {
        $l = if ($_ -is [System.Management.Automation.ErrorRecord]) { $_.Exception.Message } else { [string]$_ }
        if ($l -match '^ERROR:')          { Write-Host $l -ForegroundColor Red }
        elseif ($l -match '^WARNING:')    { Write-Host $l -ForegroundColor Yellow }
        elseif ($l -match 'Downloading subtitles:|Writing video subtitles') { Write-Host $l -ForegroundColor DarkGray }
    }
    if ($LASTEXITCODE -ne 0) { return $null }
    $found = Get-ChildItem -LiteralPath $workDir -Filter "$prefix*.srt" -File -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($found) { return $found.FullName }
    return $null
}

function Get-VideoDurationSeconds([string]$videoPath) {
    $r = Invoke-ExeFirstLine $FfprobeExe @('-v', 'error', '-show_entries', 'format=duration', '-of', 'csv=p=0', $videoPath)
    $val = 0.0
    if ([double]::TryParse($r.FirstLine, [System.Globalization.NumberStyles]::Float, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$val) -and $val -gt 0) {
        return $val
    }
    return 0.0
}

function Set-TerminalProgressState([int]$stateCode, [int]$percent, [string]$titleText = '') {
    if ([Console]::IsOutputRedirected) { return }
    if ($env:WT_SESSION) {
        $p = [Math]::Max(0, [Math]::Min(100, $percent))
        [Console]::Write("$([char]27)]9;4;$stateCode;$p$([char]7)")
    }
    if (-not [string]::IsNullOrEmpty($titleText)) {
        try { $Host.UI.RawUI.WindowTitle = $titleText } catch {}
    }
}

function Get-ConsoleDisplayWidth([string]$text) {
    if ([string]::IsNullOrEmpty($text)) { return 0 }
    $w = 0
    foreach ($ch in $text.ToCharArray()) {
        $c = [int]$ch
        if ($c -ge 0x1100 -and (
            $c -le 0x115F -or $c -eq 0x2329 -or $c -eq 0x232A -or
            ($c -ge 0x2E80 -and $c -le 0xA4CF -and $c -ne 0x303F) -or
            ($c -ge 0xAC00 -and $c -le 0xD7A3) -or
            ($c -ge 0xF900 -and $c -le 0xFAFF) -or
            ($c -ge 0xFE10 -and $c -le 0xFE6F) -or
            ($c -ge 0xFF00 -and $c -le 0xFF60) -or
            ($c -ge 0xFFE0 -and $c -le 0xFFE6)
        )) { $w += 2 } else { $w += 1 }
    }
    return $w
}

function Limit-ConsoleDisplayText([string]$text, [int]$maxCols) {
    if ([string]::IsNullOrEmpty($text) -or $maxCols -le 0) { return '' }
    if ((Get-ConsoleDisplayWidth $text) -le $maxCols) { return $text }
    $sb = [System.Text.StringBuilder]::new()
    $w = 0
    $limit = [Math]::Max(1, $maxCols - 3)
    foreach ($ch in $text.ToCharArray()) {
        $c = [int]$ch
        $cw = if ($c -ge 0x1100 -and (
            $c -le 0x115F -or $c -eq 0x2329 -or $c -eq 0x232A -or
            ($c -ge 0x2E80 -and $c -le 0xA4CF -and $c -ne 0x303F) -or
            ($c -ge 0xAC00 -and $c -le 0xD7A3) -or
            ($c -ge 0xF900 -and $c -le 0xFAFF) -or
            ($c -ge 0xFE10 -and $c -le 0xFE6F) -or
            ($c -ge 0xFF00 -and $c -le 0xFF60) -or
            ($c -ge 0xFFE0 -and $c -le 0xFFE6)
        )) { 2 } else { 1 }
        if (($w + $cw) -gt $limit) { break }
        [void]$sb.Append($ch)
        $w += $cw
    }
    if ($maxCols -ge 4) { [void]$sb.Append('...') }
    return $sb.ToString()
}

function Write-InlineProgressBar([string]$label, [double]$percent, [string]$detailText, [switch]$Completed) {
    $pct = [Math]::Max(0.0, [Math]::Min(100.0, $percent))
    if ([Console]::IsOutputRedirected) {
        Write-Host ("[{0}] {1,5:F1}% | {2}" -f $label, $pct, $detailText)
        return
    }
    $winW = 100
    try { $winW = [Math]::Max(40, [Console]::WindowWidth) } catch {}
    $barLen = if ($winW -ge 96) { 20 } elseif ($winW -ge 76) { 14 } else { 10 }
    $filled = [int][Math]::Round(($pct / 100.0) * $barLen)
    $filled = [Math]::Max(0, [Math]::Min($barLen, $filled))
    $empty  = $barLen - $filled

    $barFilled = [string]::new([char]0x2588, $filled)
    $barEmpty  = [string]::new([char]0x2591, $empty)
    $pctStr    = ('{0,5:F1}%' -f $pct)

    $prefixCols    = (Get-ConsoleDisplayWidth "[$label] ") + $barLen + 3 + $pctStr.Length + 3
    $maxDetailCols = [Math]::Max(8, ($winW - 1) - $prefixCols)
    $detailOut     = Limit-ConsoleDisplayText $detailText $maxDetailCols
    $curCols       = $prefixCols + (Get-ConsoleDisplayWidth $detailOut)

    $origColor = [Console]::ForegroundColor
    try {
        [Console]::Write("`r")
        [Console]::ForegroundColor = [ConsoleColor]::Cyan
        [Console]::Write("[$label] ")
        [Console]::ForegroundColor = [ConsoleColor]::DarkGray
        [Console]::Write('[')
        [Console]::ForegroundColor = if ($Completed -or $pct -ge 100.0) { [ConsoleColor]::Green } else { [ConsoleColor]::Cyan }
        [Console]::Write($barFilled)
        [Console]::ForegroundColor = [ConsoleColor]::DarkGray
        [Console]::Write($barEmpty)
        [Console]::Write('] ')
        [Console]::ForegroundColor = [ConsoleColor]::White
        [Console]::Write($pctStr)
        [Console]::ForegroundColor = [ConsoleColor]::Gray
        [Console]::Write(" | $detailOut")
        if ($env:WT_SESSION) {
            [Console]::Write("$([char]27)[K")
        } else {
            if ($script:LastBarLen -gt $curCols) {
                $padCnt = [Math]::Min(($winW - 1) - $curCols, $script:LastBarLen - $curCols)
                if ($padCnt -gt 0) {
                    [Console]::Write((' ' * $padCnt) + ("`b" * $padCnt))
                }
            }
        }
        $script:LastBarLen = $curCols
        if ($Completed) { $script:LastBarLen = 0; [Console]::WriteLine() }
    } finally {
        [Console]::ForegroundColor = $origColor
    }
}

function Clear-InlineProgressLine {
    if ([Console]::IsOutputRedirected) { return }
    if ($env:WT_SESSION) {
        [Console]::Write("`r$([char]27)[K")
    } else {
        $winW = 100
        try { $winW = [Math]::Max(40, [Console]::WindowWidth) } catch {}
        $w = [Math]::Min($winW - 1, [Math]::Max(1, $script:LastBarLen + 2))
        [Console]::Write("`r" + (' ' * $w) + "`r")
    }
    $script:LastBarLen = 0
}

function Invoke-YtDlpWithProgress([string[]]$ytArgs, [string]$barLabel = '下载', [bool]$AllowAria2Fallback = $true) {
    if ($script:CancelRequested) { return -99 }
    $usedAria2 = $false
    foreach ($a in $ytArgs) {
        if ($a -eq 'https:aria2c' -or $a -eq 'http:aria2c') { $usedAria2 = $true; break }
    }
    $runArgs = [System.Collections.Generic.List[string]]::new()
    $runArgs.AddRange([string[]]@(
        '--newline',
        '--color', 'never',
        '--progress-delta', '0.25',
        '--progress-template', 'download:@@PROG@@|%(progress._percent_str)s|%(progress._total_bytes_str,progress._total_bytes_estimate_str)s|%(progress._speed_str)s|%(progress._eta_str)s|%(info.vcodec)s|%(info.acodec)s'
    ))
    $runArgs.AddRange($ytArgs)

    $origTitle = 'yt-dlp 视频下载器 (B站 / YouTube / 全站)'
    try { $origTitle = $Host.UI.RawUI.WindowTitle } catch {}

    $script:RunSeq++
    $runDir  = Join-Path $BaseDir ("_run_work_{0}_y{1}" -f $PID, $script:RunSeq)
    New-Item -ItemType Directory -Path $runDir -Force | Out-Null
    $outLog  = Join-Path $runDir 'yt_out.log'
    $errLog  = Join-Path $runDir 'yt_err.log'
    $outCur  = New-LogCursor
    $errCur  = New-LogCursor

    $pState = @{
        BarActive      = $false
        IsAria2        = $false
        SawAria2Error  = $false
        StreamTag      = ''
        LastSize       = ''
        LastSpeed      = ''
        LastEta        = ''
        LastSpeedTime  = [DateTime]::MinValue
        LastTitleTick  = [DateTime]::MinValue
        LastRedirected = -25
    }
    $proc = $null

    $handleLine = {
        param([string]$line)
        if ([string]::IsNullOrWhiteSpace($line)) { return }
        if ($line.StartsWith('@@PROG@@|')) {
            $parts = $line -split '\|'
            if ($parts.Count -ge 5) {
                $pctRaw  = $parts[1].Trim().TrimEnd('%')
                $sizeStr = $parts[2].Trim()
                $spdStr  = $parts[3].Trim()
                $etaStr  = $parts[4].Trim()
                $vcStr   = if ($parts.Count -ge 6) { $parts[5].Trim().ToLowerInvariant() } else { '' }
                $acStr   = if ($parts.Count -ge 7) { $parts[6].Trim().ToLowerInvariant() } else { '' }

                $streamTag = $pState.StreamTag
                if ($vcStr -and $vcStr -notin @('none', 'na') -and ($acStr -in @('', 'none', 'na'))) { $streamTag = '·视频' }
                elseif ($acStr -and $acStr -notin @('none', 'na') -and ($vcStr -in @('', 'none', 'na'))) { $streamTag = '·音轨' }
                $pState.StreamTag = $streamTag
                $pState.IsAria2   = $false
                $curLabel = "$barLabel$streamTag"

                $pct = 0.0
                [void][double]::TryParse($pctRaw, [System.Globalization.NumberStyles]::Float, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$pct)
                $now = [DateTime]::UtcNow

                if ($spdStr -and $spdStr -notmatch '(?i)Unknown|NA') {
                    $pState.LastSpeed = $spdStr; $pState.LastSpeedTime = $now
                } elseif ($pState.LastSpeedTime -ne [DateTime]::MinValue -and ($now - $pState.LastSpeedTime).TotalSeconds -gt 3.0) {
                    $pState.LastSpeed = '缓冲中...'
                }
                if ($etaStr -and $etaStr -notmatch '(?i)Unknown|NA') {
                    $pState.LastEta = $etaStr
                } elseif ($pState.LastSpeedTime -ne [DateTime]::MinValue -and ($now - $pState.LastSpeedTime).TotalSeconds -gt 3.0) {
                    $pState.LastEta = '--:--'
                }

                $dispSize  = if ($sizeStr -and $sizeStr -notmatch '(?i)Unknown|NA') { $pState.LastSize = $sizeStr; $sizeStr } else { '计算中' }
                $dispSpeed = if ($pState.LastSpeed) { $pState.LastSpeed } else { '连接中...' }
                $dispEta   = if ($pct -ge 100.0) { '完成' } elseif ($pState.LastEta) { "剩余 $($pState.LastEta)" } else { '剩余 --:--' }
                $detail    = "$dispSize | $dispSpeed | $dispEta | Esc急停"

                if ([Console]::IsOutputRedirected) {
                    $bucket = [int]([Math]::Floor($pct / 25.0) * 25)
                    if ($bucket -gt $pState.LastRedirected -or $pct -ge 100.0) {
                        $pState.LastRedirected = $bucket
                        Write-InlineProgressBar -label $curLabel -percent $pct -detailText $detail
                    }
                } else {
                    $pState.BarActive = $true
                    Write-InlineProgressBar -label $curLabel -percent $pct -detailText $detail
                    if (($now - $pState.LastTitleTick).TotalMilliseconds -ge 200 -or $pct -ge 100.0) {
                        $pState.LastTitleTick = $now
                        Set-TerminalProgressState 1 ([int][Math]::Round($pct)) ("[{0:F1}%] {1}" -f $pct, $origTitle)
                    }
                }
            }
            return
        }

        if ($line -match '^\s*\[#[0-9a-fA-F]+\s+([0-9\.]+[A-Za-z]+)/([0-9\.]+[A-Za-z]+)(?:\((\d+)%\))?(?:\s+CN:(\d+))?(?:\s+DL:([0-9\.]+[A-Za-z]+))?(?:\s+ETA:([^\s\]]+))?') {
            $totalStr = $Matches[2]
            $pctStr   = $Matches[3]
            $cnStr    = $Matches[4]
            $dlStr    = $Matches[5]
            $etaStr   = $Matches[6]

            $pct = 0.0
            if ($pctStr) { [void][double]::TryParse($pctStr, [System.Globalization.NumberStyles]::Float, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$pct) }
            $now = [DateTime]::UtcNow
            $pState.IsAria2 = $true

            if ($dlStr -and $dlStr -ne '0B') {
                $pState.LastSpeed = "$dlStr/s"; $pState.LastSpeedTime = $now
            } elseif ($pState.LastSpeedTime -ne [DateTime]::MinValue -and ($now - $pState.LastSpeedTime).TotalSeconds -gt 3.0) {
                $pState.LastSpeed = '缓冲中...'
            }
            if ($etaStr) { $pState.LastEta = $etaStr }
            elseif ($pct -ge 95.0) { $pState.LastEta = '' }

            $curLabel  = "$barLabel$($pState.StreamTag)"
            $dispSize  = if ($totalStr -and $totalStr -ne '0B') { $pState.LastSize = $totalStr; $totalStr } else { '计算中' }
            $cnTag     = if ($cnStr -and ([int]$cnStr -gt 1)) { " ($($cnStr)连)" } else { '' }
            $dispSpeed = if ($pState.LastSpeed) { "$($pState.LastSpeed)$cnTag" } else { '连接中...' }
            $dispEta   = if ($pct -ge 100.0) { '完成' } elseif ($pState.LastEta) { "剩余 $($pState.LastEta)" } elseif ($pct -ge 95.0) { '即将完成' } else { '剩余 --:--' }
            $detail    = "$dispSize | $dispSpeed | $dispEta | Esc急停"

            if ([Console]::IsOutputRedirected) {
                $bucket = [int]([Math]::Floor($pct / 25.0) * 25)
                if ($bucket -gt $pState.LastRedirected -or $pct -ge 100.0) {
                    $pState.LastRedirected = $bucket
                    $pState.BarActive = $true
                    Write-InlineProgressBar -label $curLabel -percent $pct -detailText $detail
                }
            } else {
                $pState.BarActive = $true
                Write-InlineProgressBar -label $curLabel -percent $pct -detailText $detail
                if (($now - $pState.LastTitleTick).TotalMilliseconds -ge 200 -or $pct -ge 100.0) {
                    $pState.LastTitleTick = $now
                    Set-TerminalProgressState 1 ([int][Math]::Round($pct)) ("[{0:F1}%] {1}" -f $pct, $origTitle)
                }
            }
            return
        }

        if ($line -match '^\s*(\*\*\* Download Progress Summary|={10,}|-{10,}|FILE:|Download Results:|gid\s+\|stat\||Status Legend:|\(OK\):download completed\.)') {
            return
        }

        if ($line -match '^\[download\]\s+100%\s+of\s+(\S+)\s+in\s+(\S+)\s+at\s+(\S+)') {
            $curLabel = "$barLabel$($pState.StreamTag)"
            Write-InlineProgressBar -label $curLabel -percent 100.0 -detailText "$($Matches[1]) | 均速 $($Matches[3]) | 用时 $($Matches[2])" -Completed
            $pState.BarActive = $false; $pState.IsAria2 = $false
            $pState.LastSize = ''; $pState.LastSpeed = ''; $pState.LastEta = ''; $pState.LastSpeedTime = [DateTime]::MinValue; $pState.LastRedirected = -25
            return
        }

        if ($pState.BarActive) {
            if ($pState.IsAria2 -and $line -match '^\[(Merger|ExtractAudio|Fixup[^\]]*|EmbedThumbnail|Metadata|download)\]') {
                $curLabel = "$barLabel$($pState.StreamTag)"
                $sz = if ($pState.LastSize) { "$($pState.LastSize) | " } else { '' }
                Write-InlineProgressBar -label $curLabel -percent 100.0 -detailText "${sz}下载完成" -Completed
            } elseif (-not [Console]::IsOutputRedirected) {
                [Console]::WriteLine(); $script:LastBarLen = 0
            }
            $pState.BarActive = $false; $pState.IsAria2 = $false
            $pState.LastSize = ''; $pState.LastSpeed = ''; $pState.LastEta = ''; $pState.LastSpeedTime = [DateTime]::MinValue; $pState.LastRedirected = -25
        }

        if ($line -match '(?i)aria2c exited with code|aria2c.*(?:SSL|certificate|TLS|error)') {
            $pState.SawAria2Error = $true
        }
        if ($line -match '^\[download\] Destination:\s*(.+)$') {
            $destLow = $Matches[1].Trim().ToLowerInvariant()
            $pState.StreamTag = if ($destLow -match '\.(m4a|opus|mp3|flac|aac|wav|ogg)$') { '·音轨' } else { '·视频' }
            Write-Host $line -ForegroundColor DarkCyan
        } elseif ($line -match '^ERROR:')        { Write-Host $line -ForegroundColor Red }
        elseif ($line -match '^WARNING:')  { Write-Host $line -ForegroundColor Yellow }
        elseif ($line -match '^\[Merger\]|^\[ExtractAudio\]|^\[EmbedThumbnail\]|^\[Metadata\]') {
            Write-Host $line -ForegroundColor DarkCyan
        } else {
            Write-Host $line -ForegroundColor DarkGray
        }
    }

    Enter-CancelCapture
    try {
        $proc = Start-ManagedProcess $YtDlpExe $runArgs.ToArray() $runDir $outLog $errLog
        while ($true) {
            $exited = $proc.HasExited
            foreach ($l in (Read-LogDelta $outLog $outCur -FlushTail:$exited)) { & $handleLine $l }
            foreach ($l in (Read-LogDelta $errLog $errCur -FlushTail:$exited)) { & $handleLine $l }
            if ($exited) { break }

            if (Test-CancelKeyPressed) {
                if ($pState.BarActive) { Clear-InlineProgressLine; $pState.BarActive = $false }
                Write-Host "[已急停] 收到急停指令，正在立即终止下载进程..." -ForegroundColor Yellow
                Stop-ProcessTree $proc
                return -99
            }
            Start-Sleep -Milliseconds 100
        }
        $exitCode = $proc.ExitCode
        if ($pState.BarActive) {
            if ($exitCode -eq 0 -and $pState.IsAria2) {
                $curLabel = "$barLabel$($pState.StreamTag)"
                $sz = if ($pState.LastSize) { "$($pState.LastSize) | " } else { '' }
                Write-InlineProgressBar -label $curLabel -percent 100.0 -detailText "${sz}下载完成" -Completed
            } elseif (-not [Console]::IsOutputRedirected) {
                [Console]::WriteLine(); $script:LastBarLen = 0
            }
        }
        if ($exitCode -ne 0 -and $exitCode -ne -99 -and -not $script:CancelRequested -and $AllowAria2Fallback -and $usedAria2 -and $pState.SawAria2Error) {
            Write-Host "[自动抗错续传] 检测到 aria2c 异常退出，自动回退为 yt-dlp 原生 10M 分块续传..." -ForegroundColor Yellow
            $fbArgs = [System.Collections.Generic.List[string]]::new()
            for ($idx = 0; $idx -lt $ytArgs.Length; $idx++) {
                $cur = $ytArgs[$idx]
                if ($cur -eq '--downloader' -and ($idx + 1) -lt $ytArgs.Length -and $ytArgs[$idx + 1] -match '^(?:http|https):aria2c$') {
                    $idx++; continue
                }
                if ($cur -eq '--downloader-args' -and ($idx + 1) -lt $ytArgs.Length -and $ytArgs[$idx + 1] -like 'aria2c:*') {
                    $idx++; continue
                }
                $fbArgs.Add($cur)
            }
            return (Invoke-YtDlpWithProgress -ytArgs $fbArgs.ToArray() -barLabel $barLabel -AllowAria2Fallback $false)
        }
        return $exitCode
    } finally {
        Exit-CancelCapture
        if ($proc -and -not $proc.HasExited) { Stop-ProcessTree $proc }
        Set-TerminalProgressState 0 0 $origTitle
        if (Test-Path -LiteralPath $runDir) { Remove-Item -LiteralPath $runDir -Recurse -Force -ErrorAction SilentlyContinue }
    }
}

function Invoke-FfmpegWithProgress([string[]]$ffArgs, [double]$totalSeconds, [string]$barLabel = '压制字幕') {
    if ($script:CancelRequested) { return -99 }
    $script:RunSeq++
    $cwd      = (Get-Location).ProviderPath
    $progName = "_ff_prog_{0}_{1}.txt" -f $PID, $script:RunSeq
    $progPath = Join-Path $cwd $progName
    $outLog   = Join-Path $cwd ("_ff_out_{0}_{1}.log" -f $PID, $script:RunSeq)
    $errLog   = Join-Path $cwd ("_ff_err_{0}_{1}.log" -f $PID, $script:RunSeq)

    $runArgs = [System.Collections.Generic.List[string]]::new()
    $runArgs.AddRange([string[]]@('-nostdin', '-hide_banner', '-loglevel', 'error', '-nostats', '-progress', $progName))
    $runArgs.AddRange($ffArgs)

    $origTitle = 'yt-dlp 视频下载器 (B站 / YouTube / 全站)'
    try { $origTitle = $Host.UI.RawUI.WindowTitle } catch {}

    $barActive = $false; $lastTick = [DateTime]::MinValue; $lastRedirected = -25
    $totalDisp = if ($totalSeconds -gt 0) { Format-Duration $totalSeconds } else { '--:--' }
    $proc      = $null

    Enter-CancelCapture
    try {
        $proc = Start-ManagedProcess $FfmpegExe $runArgs.ToArray() $cwd $outLog $errLog
        while (-not $proc.HasExited) {
            if (Test-CancelKeyPressed) {
                if ($barActive) { Clear-InlineProgressLine; $barActive = $false }
                Write-Host "[已急停] 收到急停指令，正在立即终止字幕压制进程（无字幕原片已完好保留）..." -ForegroundColor Yellow
                Stop-ProcessTree $proc
                return -99
            }
            $r = Read-FfmpegProgressFile $progPath
            $curSec = $r.OutTimeSec
            $pct = if ($r.IsEnd) { 100.0 } elseif ($totalSeconds -gt 0) { [Math]::Min(99.9, ($curSec / $totalSeconds) * 100.0) } else { 0.0 }
            $spdDisp = if ($r.SpeedNum -gt 0.01) { ('速度 {0:F1}x' -f $r.SpeedNum) } else { '编码中' }
            $etaText = if ($r.SpeedNum -gt 0.01 -and $totalSeconds -gt $curSec) { "剩余 $(Format-Duration (($totalSeconds - $curSec) / $r.SpeedNum))" } else { '剩余 --:--' }
            $curDisp = if ($curSec -gt 0.5) { Format-Duration $curSec } else { '00:00' }
            $detail  = "$curDisp/$totalDisp | $spdDisp | $etaText | Esc急停"

            $now = [DateTime]::UtcNow
            if ([Console]::IsOutputRedirected) {
                $bucket = [int]([Math]::Floor($pct / 25.0) * 25)
                if ($bucket -gt $lastRedirected) {
                    $lastRedirected = $bucket
                    Write-InlineProgressBar -label $barLabel -percent $pct -detailText $detail
                }
            } else {
                $barActive = $true
                Write-InlineProgressBar -label $barLabel -percent $pct -detailText $detail
                if (($now - $lastTick).TotalMilliseconds -ge 200) {
                    $lastTick = $now
                    Set-TerminalProgressState 1 ([int][Math]::Round($pct)) ("[{0:F1}% 压制] {1}" -f $pct, $origTitle)
                }
            }
            Start-Sleep -Milliseconds 100
        }
        $exitCode = $proc.ExitCode
        if ($exitCode -eq 0) {
            $r = Read-FfmpegProgressFile $progPath
            $spdDisp = if ($r.SpeedNum -gt 0.01) { ('速度 {0:F1}x' -f $r.SpeedNum) } else { '完成' }
            Write-InlineProgressBar -label $barLabel -percent 100.0 -detailText "$totalDisp/$totalDisp | $spdDisp | 完成" -Completed
            $barActive = $false
        } else {
            if ($barActive -and -not [Console]::IsOutputRedirected) { [Console]::WriteLine(); $barActive = $false }
            $errTxt = (Read-SharedTextTail $errLog 2048).Trim()
            if ($errTxt) { Write-Host $errTxt -ForegroundColor Red }
        }
        return $exitCode
    } finally {
        Exit-CancelCapture
        if ($proc -and -not $proc.HasExited) { Stop-ProcessTree $proc }
        Set-TerminalProgressState 0 0 $origTitle
        foreach ($tf in @($progPath, $outLog, $errLog)) {
            if (Test-Path -LiteralPath $tf) { Remove-Item -LiteralPath $tf -Force -ErrorAction SilentlyContinue }
        }
    }
}

function Format-WinArgList([string[]]$argArray) {
    $quoted = [System.Collections.Generic.List[string]]::new()
    foreach ($a in $argArray) {
        if ($null -eq $a -or $a.Length -eq 0) { $quoted.Add('""'); continue }
        if ($a -notmatch '[\s"]') { $quoted.Add($a); continue }
        $escaped = [regex]::Replace($a, '(\\*)"', '$1$1\"')
        $escaped = [regex]::Replace($escaped, '(\\+)$', '$1$1')
        $quoted.Add('"' + $escaped + '"')
    }
    return ($quoted -join ' ')
}

function Start-ManagedProcess([string]$exePath, [string[]]$argList, [string]$workDir, [string]$stdoutFile, [string]$stderrFile) {
    $proc = Start-Process -FilePath $exePath -ArgumentList (Format-WinArgList $argList) -WorkingDirectory $workDir -NoNewWindow -PassThru -RedirectStandardOutput $stdoutFile -RedirectStandardError $stderrFile
    # Cache native OS handle immediately so ExitCode stays reliably readable in PowerShell 5.1
    try { $null = $proc.Handle } catch {}
    return $proc
}

function Read-SharedTextTail([string]$path, [int]$maxBytes = 8192) {
    if (-not (Test-Path -LiteralPath $path)) { return '' }
    $fs = $null; $sr = $null
    try {
        $fs = [System.IO.FileStream]::new($path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
        if ($fs.Length -gt $maxBytes) { [void]$fs.Seek(-$maxBytes, [System.IO.SeekOrigin]::End) }
        $sr = [System.IO.StreamReader]::new($fs, [System.Text.UTF8Encoding]::new($false))
        return $sr.ReadToEnd()
    } catch { return '' }
    finally {
        if ($sr) { $sr.Dispose() }
        if ($fs) { $fs.Dispose() }
    }
}

function Read-FfmpegProgressFile([string]$progPath) {
    $res = [PSCustomObject]@{ OutTimeSec = 0.0; SpeedNum = 0.0; IsEnd = $false }
    $txt = Read-SharedTextTail $progPath 4096
    if ([string]::IsNullOrEmpty($txt)) { return $res }
    foreach ($line in ($txt -split "`r?`n")) {
        if ($line -match '^out_time_us=(-?\d+)$') {
            $res.OutTimeSec = [Math]::Max(0.0, ([long]$Matches[1]) / 1000000.0)
        } elseif ($line -match '^speed=\s*([0-9\.]+)x') {
            $sv = 0.0
            if ([double]::TryParse($Matches[1], [System.Globalization.NumberStyles]::Float, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$sv)) {
                $res.SpeedNum = $sv
            }
        } elseif ($line -eq 'progress=end') {
            $res.IsEnd = $true
        }
    }
    return $res
}

function Read-YtDlpProgressFile([string]$logPath, [bool]$priorSawVideo = $false) {
    $res = [PSCustomObject]@{ Percent = 0.0; StageText = '解析中'; SawVideo = $priorSawVideo }
    $txt = Read-SharedTextTail $logPath 32768
    if ([string]::IsNullOrEmpty($txt)) { return $res }

    $destCount = 0; $sawVideo = $priorSawVideo
    $curStage  = 'init'; $curKind = ''; $streamPct = 0.0; $lastSpeed = ''

    foreach ($l in ($txt -split "`r`n|`r|`n")) {
        if ([string]::IsNullOrWhiteSpace($l)) { continue }
        if ($l -match '^\[download\] Destination:\s*(.+)$') {
            $destCount++
            $curStage  = 'download'
            $streamPct = 0.0
            $destName  = $Matches[1].Trim().ToLowerInvariant()
            if ($destName -match '\.(m4a|opus|mp3|flac|aac|wav|ogg)$') { $curKind = '音轨' }
            elseif ($destCount -eq 1) { $curKind = '视频'; $sawVideo = $true }
            else { $curKind = '音轨' }
        } elseif ($l -match '^\[download\].+(has already been downloaded|100%\s+of\s+)') {
            $curStage = 'stream_done'; $streamPct = 100.0
        } elseif ($l.StartsWith('@@PROG@@|')) {
            $parts = $l -split '\|'
            if ($parts.Count -ge 4) {
                $p = 0.0
                [void][double]::TryParse($parts[1].Trim().TrimEnd('%'), [System.Globalization.NumberStyles]::Float, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$p)
                $streamPct = [Math]::Max(0.0, [Math]::Min(100.0, $p))
                $st  = $parts[2].Trim().ToLowerInvariant()
                $spd = $parts[3].Trim()
                if ($spd -and $spd -notmatch '(?i)Unknown|NA') { $lastSpeed = $spd }
                if ($parts.Count -ge 6) {
                    $vc = $parts[4].Trim().ToLowerInvariant()
                    $ac = $parts[5].Trim().ToLowerInvariant()
                    if ($vc -and $vc -notin @('none', 'na') -and ($ac -in @('', 'none', 'na'))) {
                        $curKind = '视频'; $sawVideo = $true
                    } elseif ($ac -and $ac -notin @('none', 'na') -and ($vc -in @('', 'none', 'na'))) {
                        $curKind = '音轨'
                    }
                }
                $curStage = if ($st -eq 'finished' -or $streamPct -ge 100.0) { 'stream_done' } else { 'download' }
            }
        } elseif ($l -match '^\s*\[#[0-9a-fA-F]+\s+[0-9\.]+[A-Za-z]+/[0-9\.]+[A-Za-z]+(?:\((\d+)%\))?(?:\s+CN:\d+)?(?:\s+DL:([0-9\.]+[A-Za-z]+))?') {
            $p = 0.0
            if ($Matches[1]) { [void][double]::TryParse($Matches[1], [System.Globalization.NumberStyles]::Float, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$p) }
            $streamPct = [Math]::Max(0.0, [Math]::Min(100.0, $p))
            if ($Matches[2] -and $Matches[2] -ne '0B') { $lastSpeed = "$($Matches[2])/s" }
            $curStage = if ($streamPct -ge 100.0) { 'stream_done' } else { 'download' }
        } elseif ($l.StartsWith('@@POST@@|')) {
            $parts = $l -split '\|'
            $pp = if ($parts.Count -ge 2) { $parts[1].Trim() } else { '' }
            if ($pp -match '(?i)Metadata|Thumb|Chapter') { $curStage = 'meta' }
            else { $curStage = 'merge' }
            $lastSpeed = ''
        } elseif ($l -match '^\[(Merger|ExtractAudio|VideoRemuxer|Fixup[^\]]*)\]') {
            $curStage = 'merge'; $lastSpeed = ''
        } elseif ($l -match '^\[(Metadata|EmbedThumbnail|ModifyChapters)\]') {
            $curStage = 'meta'; $lastSpeed = ''
        }
    }

    switch ($curStage) {
        'meta' {
            $res.Percent   = 98.0
            $res.StageText = '写封面/元数据'
        }
        'merge' {
            $res.Percent   = 96.0
            $res.StageText = '合并封装中'
        }
        'stream_done' {
            if ($curKind -eq '视频' -and $destCount -le 1) {
                $res.Percent   = 86.0
                $res.StageText = '视频已完·待音轨'
            } else {
                $res.Percent   = 95.0
                $res.StageText = '准备合并'
            }
        }
        'download' {
            $spdTag = if ($lastSpeed) { "($lastSpeed)" } else { '' }
            if ($curKind -eq '视频') {
                $res.Percent   = $streamPct * 0.86
                $res.StageText = "视频 $([int][Math]::Round($streamPct))%$spdTag"
            } elseif ($curKind -eq '音轨' -and ($sawVideo -or $destCount -ge 2)) {
                $res.Percent   = 86.0 + ($streamPct * 0.09)
                $res.StageText = "音轨 $([int][Math]::Round($streamPct))%$spdTag"
            } else {
                $res.Percent   = $streamPct * 0.94
                $res.StageText = "$(if ($curKind) { $curKind } else { '下载' }) $([int][Math]::Round($streamPct))%$spdTag"
            }
        }
        default {
            $res.Percent   = 0.0
            $res.StageText = '解析/连接中'
        }
    }
    $res.Percent  = [Math]::Max(0.0, [Math]::Min(99.0, $res.Percent))
    $res.SawVideo = $sawVideo
    return $res
}

function Read-YesNoPrompt([string]$promptText, [bool]$defaultYes = $true) {
    $suffix = if ($defaultYes) { '[Y/n]' } else { '[y/N]' }
    $ans = ''
    try { $ans = (Read-Host "$promptText $suffix").Trim() } catch { return $defaultYes }
    if ([string]::IsNullOrWhiteSpace($ans)) { return $defaultYes }
    return ($ans -match '^(?i)(y|yes|1|是)$')
}

function Get-AudioArgsForVideo([string]$videoPath) {
    $audioCodec = Get-AudioCodecName $videoPath
    if ([string]::IsNullOrEmpty($audioCodec)) {
        return [PSCustomObject]@{ Args = @('-an'); Note = '纯视频无音轨' }
    }
    if ($audioCodec -in @('aac', 'mp3', 'ac3', 'eac3', 'opus')) {
        return [PSCustomObject]@{ Args = @('-c:a', 'copy'); Note = '音轨无损直拷' }
    }
    return [PSCustomObject]@{ Args = @('-c:a', 'aac', '-b:a', '192k'); Note = '音轨转 AAC 192k' }
}

function Invoke-SplitBurnOnVideo(
    [string]$videoPath,
    [string]$priSrt,
    [string]$secSrt,
    $choice,
    [string]$workDir,
    [double]$totalSec,
    [string]$outFile,
    [string]$outDir,
    [string]$outBase,
    [string]$tag,
    $encObj,
    [string[]]$audioArgs,
    [string]$audioNote,
    [string]$SourceUrl = '',
    $State = $null
) {
    if ($totalSec -lt 8.0) { return $false }
    $concatTmp = Join-Path $outDir ("_tmp_burn_{0}.mp4" -f [guid]::NewGuid().ToString('N'))
    $splitDir = Join-Path $workDir 'split_dual'
    if (Test-Path -LiteralPath $splitDir) { Remove-Item -LiteralPath $splitDir -Recurse -Force -ErrorAction SilentlyContinue }
    New-Item -ItemType Directory -Path $splitDir -Force | Out-Null

    $origTitle = 'yt-dlp 视频下载器 (B站 / YouTube / 全站)'
    try { $origTitle = $Host.UI.RawUI.WindowTitle } catch {}
    $procs = @()

    try {
        # 1. Locate exact video keyframe nearest midpoint
        $mid = $totalSec / 2.0
        $rStart = [Math]::Max(0.0, $mid - 20.0)
        $rEnd   = [Math]::Min($totalSec, $mid + 20.0)
        $inv    = [System.Globalization.CultureInfo]::InvariantCulture
        $ivSpec = ('{0:F2}%{1:F2}' -f $rStart, $rEnd).Replace(',', '.')
        $bestPts = $mid; $bestDist = [double]::MaxValue

        $kfLines = & $FfprobeExe -v error -read_intervals $ivSpec -select_streams v:0 -skip_frame nokey -show_entries frame=pts_time -of csv=p=0 $videoPath 2>$null
        foreach ($kl in $kfLines) {
            if ([string]::IsNullOrWhiteSpace($kl)) { continue }
            $tok = ($kl.Trim().Split(',')[0]).Trim()
            $val = 0.0
            if ([double]::TryParse($tok, [System.Globalization.NumberStyles]::Float, $inv, [ref]$val)) {
                if ($val -gt ($totalSec * 0.2) -and $val -lt ($totalSec * 0.8)) {
                    $dist = [Math]::Abs($val - $mid)
                    if ($dist -lt $bestDist) { $bestDist = $dist; $bestPts = $val }
                }
            }
        }
        $splitTimeStr = $bestPts.ToString('F3', $inv)

        Write-Host "正在无损切分超长视频为 2 段（切分关键帧: $(Format-Duration $bestPts)），准备双 NVENC 并行硬压..." -ForegroundColor Cyan
        $segListPath = Join-Path $splitDir 'seg_list.csv'
        $segPattern  = Join-Path $splitDir 'seg_%02d.mkv'
        & $FfmpegExe -hide_banner -loglevel error -y -i $videoPath -map '0:v:0' -map '0:a?' -c copy -f segment -segment_times $splitTimeStr -reset_timestamps 1 -segment_list $segListPath -segment_list_type csv $segPattern 2>$null | Out-Null
        if ($LASTEXITCODE -ne 0) { return $false }

        $segs = @(Get-ChildItem -LiteralPath $splitDir -Filter 'seg_*.mkv' -File -ErrorAction SilentlyContinue | Sort-Object Name)
        if ($segs.Count -ne 2 -or -not (Test-ValidVideoOutput $segs[0].FullName) -or -not (Test-ValidVideoOutput $segs[1].FullName)) { return $false }

        $d0 = Get-VideoDurationSeconds $segs[0].FullName
        $d1 = Get-VideoDurationSeconds $segs[1].FullName
        if ($d0 -lt 1.0 -or $d1 -lt 1.0) { return $false }

        # Determine exact Segment-1 start PTS relative to Segment-0 start from FFmpeg's segment_list CSV
        $splitActualSec = $d0
        if (Test-Path -LiteralPath $segListPath) {
            $csvLines = @(Get-Content -LiteralPath $segListPath -Encoding UTF8 | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
            if ($csvLines.Count -ge 2) {
                $p0f = $csvLines[0] -split ','
                $p1f = $csvLines[1] -split ','
                $s0 = 0.0; $s1 = 0.0
                if ($p0f.Count -ge 2 -and $p1f.Count -ge 2 -and
                    [double]::TryParse($p0f[1], [System.Globalization.NumberStyles]::Float, $inv, [ref]$s0) -and
                    [double]::TryParse($p1f[1], [System.Globalization.NumberStyles]::Float, $inv, [ref]$s1)) {
                    $delta = $s1 - $s0
                    if ($delta -gt 0.5 -and $delta -lt ($totalSec - 0.5)) { $splitActualSec = $delta }
                }
            }
        }

        # 2. Generate time-window-aligned ASS scripts for each segment (plus full ASS if KeepAss)
        $dims = Get-VideoDimensions $videoPath
        Build-MergedAssFile -primarySrt $priSrt -secondarySrt $secSrt -outAssPath (Join-Path $splitDir 'seg_00.ass') -videoW $dims.Width -videoH $dims.Height -fontScale $choice.FontScale -clipStartSec 0.0 -clipEndSec $splitActualSec -shiftSec 0.0
        Build-MergedAssFile -primarySrt $priSrt -secondarySrt $secSrt -outAssPath (Join-Path $splitDir 'seg_01.ass') -videoW $dims.Width -videoH $dims.Height -fontScale $choice.FontScale -clipStartSec $splitActualSec -clipEndSec -1.0 -shiftSec (-$splitActualSec)
        if ($choice.KeepAss) {
            Build-MergedAssFile -primarySrt $priSrt -secondarySrt $secSrt -outAssPath (Join-Path $splitDir 'merged.ass') -videoW $dims.Width -videoH $dims.Height -fontScale $choice.FontScale
        }

        # 3. Launch 2 parallel single-engine NVENC processes with identical codec/GOP parameters
        $vArgs = Get-EncoderFfmpegArgs $encObj.Id $choice.QualityTier -SingleEngineWorker
        $preIn = if ($encObj.IsGpu) { @('-hwaccel', 'auto') } else { @() }

        Write-Host "正在启动双 NVENC 并行分段压制（$($encObj.Short) × 2 路，每路独占 1 颗硬件引擎 + 独立字幕渲染，$audioNote）..." -ForegroundColor Cyan

        $prog0 = Join-Path $splitDir 'prog_00.txt'; $prog1 = Join-Path $splitDir 'prog_01.txt'
        $args0 = @('-nostdin', '-hide_banner', '-loglevel', 'error', '-nostats', '-progress', 'prog_00.txt', '-y') + $preIn + @('-i', $segs[0].Name, '-map', '0:v:0', '-map', '0:a?', '-vf', 'ass=seg_00.ass') + $vArgs + $audioArgs + @('out_00.mp4')
        $args1 = @('-nostdin', '-hide_banner', '-loglevel', 'error', '-nostats', '-progress', 'prog_01.txt', '-y') + $preIn + @('-i', $segs[1].Name, '-map', '0:v:0', '-map', '0:a?', '-vf', 'ass=seg_01.ass') + $vArgs + $audioArgs + @('out_01.mp4')

        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        Enter-CancelCapture
        $p0 = Start-ManagedProcess $FfmpegExe $args0 $splitDir (Join-Path $splitDir 'o0.log') (Join-Path $splitDir 'e0.log')
        $p1 = Start-ManagedProcess $FfmpegExe $args1 $splitDir (Join-Path $splitDir 'o1.log') (Join-Path $splitDir 'e1.log')
        $procs = @($p0, $p1)

        $sumDur = $d0 + $d1
        $totalDisp = Format-Duration $sumDur
        $lastRedirected = -25; $lastTick = [DateTime]::MinValue; $barActive = $false

        while (-not ($p0.HasExited -and $p1.HasExited)) {
            if (Test-CancelKeyPressed) {
                if ($barActive) { Clear-InlineProgressLine; $barActive = $false }
                Write-Host "[已急停] 收到急停指令，正在立即终止双路分段压制（无字幕原片已完好保留）..." -ForegroundColor Yellow
                Stop-ProcessTree $p0
                Stop-ProcessTree $p1
                return $false
            }
            $r0 = Read-FfmpegProgressFile $prog0
            $r1 = Read-FfmpegProgressFile $prog1
            $done0 = if ($p0.HasExited -or $r0.IsEnd) { $d0 } else { [Math]::Min($d0, $r0.OutTimeSec) }
            $done1 = if ($p1.HasExited -or $r1.IsEnd) { $d1 } else { [Math]::Min($d1, $r1.OutTimeSec) }
            $doneSum = $done0 + $done1
            $pct = [Math]::Min(99.9, ($doneSum / [Math]::Max(0.1, $sumDur)) * 100.0)

            $combSpd = 0.0
            if (-not $p0.HasExited) { $combSpd += $r0.SpeedNum }
            if (-not $p1.HasExited) { $combSpd += $r1.SpeedNum }
            if ($combSpd -le 0.05 -and $sw.Elapsed.TotalSeconds -gt 0.5) { $combSpd = $doneSum / $sw.Elapsed.TotalSeconds }
            $spdDisp = if ($combSpd -gt 0.05) { ('合计 {0:F1}x' -f $combSpd) } else { '双路编码中' }
            $etaText = if ($combSpd -gt 0.05 -and $sumDur -gt $doneSum) { "剩余 $(Format-Duration (($sumDur - $doneSum) / $combSpd))" } else { '剩余 --:--' }
            $doneDisp = if ($doneSum -gt 0.5) { Format-Duration $doneSum } else { '00:00' }
            $detail  = "$doneDisp/$totalDisp | $spdDisp | $etaText | Esc急停"

            $now = [DateTime]::UtcNow
            if ([Console]::IsOutputRedirected) {
                $bucket = [int]([Math]::Floor($pct / 25.0) * 25)
                if ($bucket -gt $lastRedirected) {
                    $lastRedirected = $bucket
                    Write-InlineProgressBar -label '双路分段' -percent $pct -detailText $detail
                }
            } else {
                $barActive = $true
                Write-InlineProgressBar -label '双路分段' -percent $pct -detailText $detail
                if (($now - $lastTick).TotalMilliseconds -ge 200) {
                    $lastTick = $now
                    Set-TerminalProgressState 1 ([int][Math]::Round($pct)) ("[{0:F1}% 双路分段] {1}" -f $pct, $origTitle)
                }
            }
            Start-Sleep -Milliseconds 100
        }
        $sw.Stop()

        $ok0 = ($p0.ExitCode -eq 0 -and (Test-Path -LiteralPath (Join-Path $splitDir 'out_00.mp4')))
        $ok1 = ($p1.ExitCode -eq 0 -and (Test-Path -LiteralPath (Join-Path $splitDir 'out_01.mp4')))
        if (-not ($ok0 -and $ok1)) {
            if ($barActive -and -not [Console]::IsOutputRedirected) { [Console]::WriteLine() }
            return $false
        }

        $avgSpd = if ($sw.Elapsed.TotalSeconds -gt 0.05) { $sumDur / $sw.Elapsed.TotalSeconds } else { 0.0 }
        Write-InlineProgressBar -label '双路分段' -percent 100.0 -detailText ("$totalDisp/$totalDisp | 均速 {0:F1}x | 正在无损拼接..." -f $avgSpd) -Completed
        $barActive = $false

        # 4. Lossless concat + inherit original video metadata & source URL (UTF-8 without BOM required by FFmpeg concat demuxer)
        $concatList = Join-Path $splitDir 'concat_list.txt'
        [System.IO.File]::WriteAllText($concatList, "file 'out_00.mp4'`nfile 'out_01.mp4'`n", [System.Text.UTF8Encoding]::new($false))
        $catMetaArgs = Get-FfmpegMetadataArgs -sourceUrl $SourceUrl -metaInputIndex 1
        Push-Location -LiteralPath $splitDir
        try {
            $catArgs = @('-hide_banner', '-loglevel', 'error', '-y', '-f', 'concat', '-safe', '0', '-i', 'concat_list.txt', '-i', $videoPath, '-map', '0:v:0', '-map', '0:a?') + $catMetaArgs + @('-c', 'copy', '-movflags', '+faststart', $concatTmp)
            & $FfmpegExe @catArgs 2>$null | Out-Null
            $catExit = $LASTEXITCODE
        } finally { Pop-Location }

        if ($catExit -ne 0 -or $script:CancelRequested -or -not (Test-ValidVideoOutput $concatTmp)) { return $false }
        try { [IO.File]::Move($concatTmp, $outFile) } catch { return $false }

        if ($choice.KeepAss -and (Test-Path -LiteralPath (Join-Path $splitDir 'merged.ass'))) {
            Copy-Item -LiteralPath (Join-Path $splitDir 'merged.ass') -Destination (Join-Path $outDir "$outBase [$tag].ass") -Force
        }
        Write-UrlShortcutForMedia -mediaPath $outFile -sourceUrl $SourceUrl -state $State
        if ($choice.DeleteRaw -and ($videoPath -ne $outFile)) {
            Remove-Item -LiteralPath $videoPath -Force -ErrorAction SilentlyContinue
        } elseif (-not $choice.DeleteRaw) {
            Write-UrlShortcutForMedia -mediaPath $videoPath -sourceUrl $SourceUrl -state $State
        }
        Write-Host ("[双路成片完成] {0}  (总耗时 {1:F1}s，等效 {2:F1}x)" -f $outFile, $sw.Elapsed.TotalSeconds, $avgSpd) -ForegroundColor Green
        return $true
    } finally {
        Exit-CancelCapture
        Remove-Item -LiteralPath $concatTmp -Force -ErrorAction SilentlyContinue
        foreach ($pr in $procs) { Stop-ProcessTree $pr }
        Set-TerminalProgressState 0 0 $origTitle
        if (Test-Path -LiteralPath $splitDir) { Remove-Item -LiteralPath $splitDir -Recurse -Force -ErrorAction SilentlyContinue }
    }
}

function Test-ValidVideoOutput([string]$path) {
    if ([string]::IsNullOrWhiteSpace($path) -or -not (Test-Path -LiteralPath $path)) { return $false }
    try {
        if ((Get-Item -LiteralPath $path -ErrorAction Stop).Length -le 0) { return $false }
    } catch { return $false }
    if (-not (Test-Path -LiteralPath $FfprobeExe)) { return $true }
    $r = Invoke-ExeFirstLine $FfprobeExe @('-v', 'error', '-select_streams', 'v:0', '-show_entries', 'stream=codec_type', '-of', 'csv=p=0', $path)
    return ($r.ExitCode -eq 0 -and $r.FirstLine.Trim().ToLowerInvariant() -eq 'video')
}

function Invoke-BurnSubtitleOnVideo(
    [string]$videoPath,
    [string]$priSrt,
    [string]$secSrt,
    $choice,
    [string]$workDir,
    [string]$SplitDecision = 'ask',
    [int]$LongThresholdSec = 1800,
    [string]$SourceUrl = '',
    $State = $null
) {
    $dims     = Get-VideoDimensions $videoPath
    $totalSec = Get-VideoDurationSeconds $videoPath
    $outDir   = Split-Path -Parent $videoPath
    $outBase  = [System.IO.Path]::GetFileNameWithoutExtension($videoPath)
    $tag      = if ($secSrt) { '双语字幕' } else { '字幕' }
    $outExt   = if ($choice.HardBurn) { '.mp4' } else { '.mkv' }
    $outFile  = Join-Path $outDir "$outBase [$tag]$outExt"
    if (Test-Path -LiteralPath $outFile) {
        Write-Host "[失败] 已存在同名字幕成片，请先改名或移走：$outFile" -ForegroundColor Red
        return $false
    }

    $encObj   = if ($choice.EncoderObj) { $choice.EncoderObj } else { @(Get-AvailableEncoders)[0] }
    $audInfo  = Get-AudioArgsForVideo $videoPath
    $audioArgs = $audInfo.Args
    $audioNote = $audInfo.Note

    # Auto-detect long videos (>= 30 min) on Dual-NVENC hardware for 2-segment parallel burn
    if ($choice.HardBurn -and (Test-SupportsDualSegmentBurn $encObj) -and $totalSec -ge $LongThresholdSec) {
        $useSplit = $false
        if ($SplitDecision -eq 'yes') {
            $useSplit = $true
        } elseif ($SplitDecision -eq 'ask') {
            $minLabel = [Math]::Max(1, [int][Math]::Round($LongThresholdSec / 60.0))
            Write-Host "`n[超长视频加速] 检测到视频时长 $(Format-Duration $totalSec)（≥ $minLabel 分钟），且当前显卡支持双 NVENC 硬件并行：" -ForegroundColor Yellow
            Write-Host "  自动无损切分 2 段同时硬压字幕再无损拼接（同编码器零画质跳变，H.264 提速最高 1.9x / HEVC 提速约 1.3x）。" -ForegroundColor Gray
            $useSplit = Read-YesNoPrompt '是否启用「超长视频双路分段并行压制」？' $true
        }
        if ($useSplit) {
            if (Invoke-SplitBurnOnVideo -videoPath $videoPath -priSrt $priSrt -secSrt $secSrt -choice $choice -workDir $workDir -totalSec $totalSec -outFile $outFile -outDir $outDir -outBase $outBase -tag $tag -encObj $encObj -audioArgs $audioArgs -audioNote $audioNote -SourceUrl $SourceUrl -State $State) {
                return $true
            }
            if ($script:CancelRequested) {
                Write-UrlShortcutForMedia -mediaPath $videoPath -sourceUrl $SourceUrl -state $State
                return $false
            }
            Write-Host "[提示] 分段并行压制未通过，自动回退为标准单路压制..." -ForegroundColor Yellow
        }
    }

    $assPath = Join-Path $workDir 'merged.ass'
    Build-MergedAssFile -primarySrt $priSrt -secondarySrt $secSrt -outAssPath $assPath -videoW $dims.Width -videoH $dims.Height -fontScale $choice.FontScale
    $metaArgs = Get-FfmpegMetadataArgs -sourceUrl $SourceUrl -metaInputIndex 0
    $tmpOut   = Join-Path $outDir ("_tmp_burn_{0}_{1}{2}" -f $PID, [Guid]::NewGuid().ToString('N').Substring(0, 6), $outExt)

    if ($choice.HardBurn) {
        Write-Host "正在使用 $($encObj.Label) 硬压字幕（$audioNote），请稍候..." -ForegroundColor Cyan
    } else {
        Write-Host "正在软封装双语字幕到 MKV（不重编码秒完成）..." -ForegroundColor Cyan
    }

    Push-Location -LiteralPath $workDir
    try {
        if ($choice.HardBurn) {
            # Build ordered fallback chain: Chosen Encoder -> H.264 same-vendor GPU (if HEVC fails) -> CPU libx264
            $chain = [System.Collections.Generic.List[object]]::new()
            $chain.Add($encObj)
            $fallbackH264Map = @{ 'hevc_nvenc_dual' = 'h264_nvenc'; 'hevc_nvenc' = 'h264_nvenc'; 'hevc_qsv' = 'h264_qsv'; 'hevc_amf' = 'h264_amf' }
            if ($fallbackH264Map.ContainsKey($encObj.Id)) {
                $fbId = $fallbackH264Map[$encObj.Id]
                $fbGpu = Get-AvailableEncoders | Where-Object { $_.Id -eq $fbId } | Select-Object -First 1
                if ($fbGpu) { $chain.Add($fbGpu) }
            }
            if ($encObj.Id -ne 'libx264') {
                $chain.Add([PSCustomObject]@{ Id = 'libx264'; IsGpu = $false; Label = 'CPU 软件压制 (libx264)'; Short = 'CPU' })
            }

            $ffExit = 1
            for ($k = 0; $k -lt $chain.Count; $k++) {
                $curEnc = $chain[$k]
                $curAud = if ($k -eq 0) { $audioArgs } else { @('-c:a', 'aac', '-b:a', '192k') }
                if ($k -gt 0) {
                    Remove-Item -LiteralPath $tmpOut -Force -ErrorAction SilentlyContinue
                    Write-Host "[提示] 上一编码器未通过，自动回退为 $($curEnc.Label) 继续压制..." -ForegroundColor Yellow
                }
                $vArgs  = Get-EncoderFfmpegArgs $curEnc.Id $choice.QualityTier
                $preIn  = if ($curEnc.IsGpu) { @('-hwaccel', 'auto') } else { @() }
                $ffArgs = @('-y') + $preIn + @('-i', $videoPath, '-map', '0:v:0', '-map', '0:a?', '-vf', 'ass=merged.ass') + $vArgs + $curAud + $metaArgs + @('-movflags', '+faststart', $tmpOut)
                $ffExit = Invoke-FfmpegWithProgress -ffArgs $ffArgs -totalSeconds $totalSec -barLabel "$($curEnc.Short)压制"
                if ($ffExit -eq -99 -or $script:CancelRequested) { break }
                if ($ffExit -eq 0 -and (Test-ValidVideoOutput $tmpOut)) { break }
                $ffExit = 1
            }
        } else {
            $mkvArgs = @('-hide_banner', '-loglevel', 'warning', '-y', '-i', $videoPath, '-i', 'merged.ass', '-map', '0:v:0', '-map', '0:a?', '-map', '1:0') + $metaArgs + @('-c', 'copy', '-disposition:s:0', 'default', $tmpOut)
            & $FfmpegExe @mkvArgs | Out-Host
            $ffExit = $LASTEXITCODE
        }
    } finally { Pop-Location }

    if ($ffExit -eq -99 -or $script:CancelRequested) {
        Remove-Item -LiteralPath $tmpOut -Force -ErrorAction SilentlyContinue
        Write-UrlShortcutForMedia -mediaPath $videoPath -sourceUrl $SourceUrl -state $State
        return $false
    }
    if ($ffExit -ne 0 -or -not (Test-ValidVideoOutput $tmpOut)) {
        Remove-Item -LiteralPath $tmpOut -Force -ErrorAction SilentlyContinue
        Write-UrlShortcutForMedia -mediaPath $videoPath -sourceUrl $SourceUrl -state $State
        Write-Host "[失败] FFmpeg 压制字幕失败（无字幕原片已保留: $videoPath）。" -ForegroundColor Red
        return $false
    }
    if (Test-Path -LiteralPath $outFile) {
        Remove-Item -LiteralPath $tmpOut -Force -ErrorAction SilentlyContinue
        Write-UrlShortcutForMedia -mediaPath $videoPath -sourceUrl $SourceUrl -state $State
        Write-Host "[失败] 已存在同名字幕成片，请先改名或移走：$outFile" -ForegroundColor Red
        return $false
    }
    try {
        [System.IO.File]::Move($tmpOut, $outFile)
    } catch {
        Remove-Item -LiteralPath $tmpOut -Force -ErrorAction SilentlyContinue
        Write-UrlShortcutForMedia -mediaPath $videoPath -sourceUrl $SourceUrl -state $State
        Write-Host "[失败] 写入字幕成片失败：$($_.Exception.Message)" -ForegroundColor Red
        return $false
    }
    if ($choice.KeepAss) { Copy-Item -LiteralPath $assPath -Destination (Join-Path $outDir "$outBase [$tag].ass") -Force }
    Write-UrlShortcutForMedia -mediaPath $outFile -sourceUrl $SourceUrl -state $State
    if ($choice.DeleteRaw -and ($videoPath -ne $outFile)) { Remove-Item -LiteralPath $videoPath -Force -ErrorAction SilentlyContinue }
    elseif (-not $choice.DeleteRaw) { Write-UrlShortcutForMedia -mediaPath $videoPath -sourceUrl $SourceUrl -state $State }
    Write-Host "[成片完成] $outFile" -ForegroundColor Green
    return $true
}

