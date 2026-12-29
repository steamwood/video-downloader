#Requires -Version 5.1
$ErrorActionPreference = 'Continue'

# ============================================================================
# 1. Environment & Portable Paths
# ============================================================================
if (-not [Console]::IsOutputRedirected) {
    try { & chcp.com 65001 > $null 2>&1 } catch {}
    try { $Host.UI.RawUI.WindowTitle = 'yt-dlp 视频下载器 v1.6.3 (B站 / YouTube / 全站)' } catch {}
}
[Console]::InputEncoding  = [System.Text.UTF8Encoding]::new($false)
[Console]::OutputEncoding = [System.Text.UTF8Encoding]::new($false)
$OutputEncoding           = [System.Text.UTF8Encoding]::new($false)

$AppVersion         = 'v1.6.3'
$AppRepo            = 'steamwood/video-downloader'
$BaseDir            = Split-Path -Parent $MyInvocation.MyCommand.Path
$YtDlpExe           = Join-Path $BaseDir 'yt-dlp.exe'
$DenoExe            = Join-Path $BaseDir 'deno.exe'
$FfmpegExe          = Join-Path $BaseDir 'ffmpeg.exe'
$FfprobeExe         = Join-Path $BaseDir 'ffprobe.exe'
$Aria2Exe           = Join-Path $BaseDir 'aria2c.exe'
$IconFile           = Join-Path $BaseDir 'app.ico'
$ConfFile           = Join-Path $BaseDir 'yt-dlp.conf'
$StateFile          = Join-Path $BaseDir 'launcher.json'
$DefaultDownloadDir = Join-Path $BaseDir 'Downloads'
$NativeHostName            = 'com.steamwood.videodownloader'
$ChromeExtId               = 'bpkddlfdkddbleehclcfmonjdpjlfokp'
$FirefoxExtId              = 'video-downloader@steamwood.dev'
$NativeManifestFile        = Join-Path $BaseDir 'native_host_manifest.json'
$NativeManifestFirefoxFile = Join-Path $BaseDir 'native_host_manifest_firefox.json'
$NativeHostCmd             = Join-Path $BaseDir 'native_host.cmd'
$NativeHostExe             = Join-Path $BaseDir 'native_host.exe'
$NativeHostCs              = Join-Path $BaseDir 'native_host.cs'
$GuiDownloaderPs1          = Join-Path $BaseDir 'gui_downloader.ps1'
$ChromeExtDir              = Join-Path $BaseDir 'chrome-extension'
$FirefoxExtDir             = Join-Path $BaseDir 'firefox-extension'

# Prepend BaseDir to PATH so portable ffmpeg/ffprobe/deno/aria2c always resolve cleanly
$env:PATH = "$BaseDir;$env:PATH"
$env:PYTHONUNBUFFERED = '1'

$script:VersionStatus     = ''
$script:YtDlpLocalVer     = ''
$script:DenoLocalVer      = ''
$script:FfmpegLocalVer    = ''
$script:Aria2LocalVer     = ''
$script:BiliAccount       = $null
$script:YtCookieStatus    = $null
$script:AvailableEncoders = $null
$script:LastBarLen        = 0
$script:IsFirstRunSession = (-not (Test-Path -LiteralPath $StateFile))
$script:CancelRequested   = $false
$script:RunSeq            = 0
$script:PrevTreatCtrlC    = $false
$script:BgMaintJob        = $null

function Clear-OrphanedTempFiles {
    # Remove leftover runtime cookie copies, subtitle work folders & parallel download folders from previously killed sessions
    foreach ($item in (Get-ChildItem -LiteralPath $BaseDir -Force -ErrorAction SilentlyContinue | Where-Object { $_.Name -match '^(_runtime_cookies_|_sub_work_|_dl_work_|_dl_rec_|_run_work_)(\d+)(_[A-Za-z0-9]+)?(\.txt)?$' })) {
        $ownerPid = [int]$Matches[2]
        if ($ownerPid -eq $PID) { continue }
        $alive = Get-Process -Id $ownerPid -ErrorAction SilentlyContinue
        if (-not $alive) {
            Remove-Item -LiteralPath $item.FullName -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
}

# ============================================================================
# 2. Persistent State Management (launcher.json)
# ============================================================================
function Load-LauncherState {
    $hasExisting = (Test-Path -LiteralPath $StateFile)
    $state = [PSCustomObject]@{
        Proxy                  = ''
        DownloadDir            = $DefaultDownloadDir
        AutoUpdate             = $true
        CookieMode             = 'file'      # 'file' | 'browser'
        CookieBrowser          = 'firefox'   # 'firefox' | 'chrome' | 'edge' | 'brave'
        PreferredEncoder       = ''          # '' (auto best) | 'hevc_nvenc_dual' | 'hevc_nvenc' | 'h264_nvenc' | 'libx264' | ...
        SiteSubfolder          = $true       # Auto-organize downloads into platform subfolders (Bilibili / YouTube / ...)
        SaveUrlShortcut        = $true       # Save matching .url web shortcut alongside every downloaded/burned media file
        UseAria2                 = $true       # Enable aria2c multi-connection acceleration for HTTP/HTTPS streams
        GuideShown               = $hasExisting
        YtDlpAvailableVersion    = ''
        DenoLastCheck            = ''
        DenoAvailableVersion     = ''
        DenoPendingUpdate        = $false
        FfmpegLastCheck          = ''
        FfmpegAvailableVersion   = ''
        FfmpegPendingUpdate      = $false
        Aria2LastCheck           = ''
        Aria2AvailableVersion    = ''
        Aria2PendingUpdate       = $false
        LauncherLastCheck        = ''
        LauncherAvailableVersion = ''
    }
    if ($hasExisting) {
        try {
            $loaded = Get-Content -LiteralPath $StateFile -Raw -Encoding UTF8 | ConvertFrom-Json
            foreach ($prop in @('Proxy', 'DownloadDir', 'CookieMode', 'CookieBrowser', 'PreferredEncoder', 'YtDlpAvailableVersion', 'DenoLastCheck', 'DenoAvailableVersion', 'FfmpegLastCheck', 'FfmpegAvailableVersion', 'Aria2LastCheck', 'Aria2AvailableVersion', 'LauncherLastCheck', 'LauncherAvailableVersion')) {
                if ($null -ne $loaded.$prop -and ($prop -ne 'DownloadDir' -or -not [string]::IsNullOrWhiteSpace([string]$loaded.$prop))) {
                    $state.$prop = [string]$loaded.$prop
                }
            }
            foreach ($prop in @('AutoUpdate', 'SiteSubfolder', 'SaveUrlShortcut', 'UseAria2', 'GuideShown', 'DenoPendingUpdate', 'FfmpegPendingUpdate', 'Aria2PendingUpdate')) {
                if ($null -ne $loaded.$prop) { $state.$prop = [bool]$loaded.$prop }
            }
        } catch {}
    }
    if ($state.CookieMode -notin @('file', 'browser')) { $state.CookieMode = 'file' }
    if ([string]::IsNullOrWhiteSpace($state.CookieBrowser)) { $state.CookieBrowser = 'firefox' }
    return $state
}

function Save-LauncherState($state) {
    $state | ConvertTo-Json -Depth 3 | Set-Content -LiteralPath $StateFile -Encoding UTF8
}

# ============================================================================
# Shared Windows Helpers: Network, URL Detection, Paths, Cookies & Shortcuts
# ============================================================================
function Get-SystemProxyAddress {
    try {
        $reg = Get-ItemProperty -Path 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Internet Settings' -ErrorAction SilentlyContinue
        if ($reg -and $reg.ProxyEnable -eq 1 -and -not [string]::IsNullOrWhiteSpace([string]$reg.ProxyServer)) {
            $srv = ([string]$reg.ProxyServer).Trim()
            $cand = ''
            if ($srv -match '(?i)(?:^|;)https?=([^;\s]+)') { $cand = "http://$($Matches[1])" }
            elseif ($srv -match '(?i)(?:^|;)socks(?:5h?|4a?)?=([^;\s]+)') { $cand = "socks5://$($Matches[1])" }
            elseif ($srv -notmatch '[;=]' -and $srv -notmatch '^[a-zA-Z]+://') { $cand = "http://$srv" }
            elseif ($srv -notmatch '[;=]') { $cand = $srv }
            $uri = $null
            if ($cand -and $cand -notmatch '[\s\x00-\x1f\x7f"''`]' -and $cand -match '(?i)^(?:https?|socks[45]h?)://' -and
                [Uri]::TryCreate($cand, [UriKind]::Absolute, [ref]$uri) -and $uri.Host) {
                return $cand
            }
        }
    } catch {}
    return ''
}

function Test-WebUrl([string]$url) {
    $uri = $null
    return ($url -match '^https?://' -and $url -notmatch '[\s\x00-\x1f\x7f\\"]' -and
        [Uri]::TryCreate($url, [UriKind]::Absolute, [ref]$uri) -and $uri.Host -and
        -not $uri.UserInfo -and $uri.Port -ne 0)
}

function Detect-Site {
    param([Alias('u')][string]$url)
    if (-not (Test-WebUrl $url)) { return '通用站点' }
    $domain = ([Uri]$url).Host.TrimEnd('.')
    if ($domain -match '(^|\.)(bilibili\.com|b23\.tv|bili2233\.cn)$') { return 'Bilibili' }
    if ($domain -match '(^|\.)(youtube\.com|youtu\.be)$') { return 'YouTube' }
    if ($domain -match '(^|\.)(douyin\.com|iesdouyin\.com)$') { return 'Douyin' }
    if ($domain -match '(^|\.)(twitter\.com|x\.com)$') { return 'X/Twitter' }
    return '通用站点'
}

function Get-EffectiveDownloadDir {
    param(
        [string]$site,
        [Alias('cfg')]$state,
        [Alias('u')][string]$url = '',
        [object]$overrideSiteSubfolder = $null
    )
    $useSub = if ($null -ne $overrideSiteSubfolder) { [bool]$overrideSiteSubfolder } elseif ($state -and $null -ne $state.SiteSubfolder) { [bool]$state.SiteSubfolder } else { $true }
    $baseOut = if ($state -and -not [string]::IsNullOrWhiteSpace($state.DownloadDir)) { $state.DownloadDir } else { $DefaultDownloadDir }
    $dir = if ($useSub) { Join-Path $baseOut (Get-SiteFolderName $site $url) } else { $baseOut }
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    return $dir
}

function Resolve-CookieFile([string]$site) {
    if ($site -eq 'Bilibili') {
        $p = Join-Path $BaseDir 'bilibili_cookies.txt'
        if (Test-Path -LiteralPath $p) { return $p }
    } elseif ($site -eq 'YouTube') {
        $p = Join-Path $BaseDir 'youtube_cookies.txt'
        if (Test-Path -LiteralPath $p) { return $p }
    }
    $common = Join-Path $BaseDir 'cookies.txt'
    if (Test-Path -LiteralPath $common) { return $common }
    return $null
}

function Write-UrlShortcutForMedia {
    param(
        [string]$mediaPath,
        [string]$sourceUrl,
        [Alias('cfg')]$state
    )
    if ($state -and $null -ne $state.SaveUrlShortcut -and -not [bool]$state.SaveUrlShortcut) { return }
    if ([string]::IsNullOrWhiteSpace($mediaPath) -or -not (Test-WebUrl $sourceUrl)) { return }
    if (-not (Test-Path -LiteralPath $mediaPath)) { return }
    try {
        $dir = Split-Path -Parent $mediaPath
        $base = [System.IO.Path]::GetFileNameWithoutExtension($mediaPath)
        $urlFile = Join-Path $dir "$base.url"
        # Windows .url INI shortcuts must NOT have a UTF-8 BOM or Explorer fails to parse [InternetShortcut]
        $content = "[InternetShortcut]`r`nURL=$($sourceUrl.Trim())`r`n"
        [System.IO.File]::WriteAllText($urlFile, $content, [System.Text.UTF8Encoding]::new($false))
    } catch {}
}

function Read-DownloadedEntries([string]$recordFile, [string]$fallbackUrl = '') {
    $list = [System.Collections.Generic.List[object]]::new()
    if ([string]::IsNullOrWhiteSpace($recordFile) -or -not (Test-Path -LiteralPath $recordFile)) { return @() }
    foreach ($line in (Get-Content -LiteralPath $recordFile -Encoding UTF8 -ErrorAction SilentlyContinue)) {
        if ([string]::IsNullOrWhiteSpace($line)) { continue }
        $fp = $line.Trim(); $su = $fallbackUrl
        $sepIdx = $line.IndexOf('@@URL@@')
        if ($line.StartsWith('[')) {
            try {
                $pair = ConvertFrom-Json -InputObject $line -ErrorAction Stop
                if ($pair.Count -ne 2) { continue }
                $fp = [string]$pair[0]
                if (Test-WebUrl $pair[1]) { $su = [string]$pair[1] }
            } catch { continue }
        } elseif ($sepIdx -ge 0) {
            $fp = $line.Substring(0, $sepIdx).Trim()
            $uCand = $line.Substring($sepIdx + 7).Trim()
            if (-not [string]::IsNullOrWhiteSpace($uCand) -and $uCand -ne 'NA') { $su = $uCand }
        }
        if (-not [string]::IsNullOrWhiteSpace($fp) -and (Test-Path -LiteralPath $fp)) {
            $list.Add([PSCustomObject]@{ FilePath = $fp; SourceUrl = $su })
        }
    }
    return @($list)
}

# ============================================================================
# Shared Windows Helpers: Unified yt-dlp Transport, Proxy & Smart Aria2 Policy
# ============================================================================
function New-YtDlpCoreArgs {
    param(
        [string]$site,
        [string]$effectiveDir,
        $cfg,
        [int]$aria2Connections = 0,
        [bool]$forceNative = $false
    )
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

    $manualProxy = if ($cfg -and -not [string]::IsNullOrWhiteSpace([string]$cfg.Proxy)) { ([string]$cfg.Proxy).Trim() } else { '' }
    if ($manualProxy) { $argsList.Add('--proxy'); $argsList.Add($manualProxy) }

    $aria2Active = $false
    $aria2Conn   = 0
    $fallbackKey = 'native'
    if ($forceNative) {
        $fallbackKey = 'force_native'
    } elseif ($site -eq 'YouTube') {
        # Google googlevideo.com throttles parallel HTTP Range headers from aria2c;
        # yt-dlp native + 10M chunking sustains full edge throughput.
        $fallbackKey = 'youtube'
    } elseif ($cfg -and $cfg.UseAria2 -and (Test-Path -LiteralPath $Aria2Exe)) {
        $sysProxy = if (-not $manualProxy) { Get-SystemProxyAddress } else { '' }
        $effProxy = if ($manualProxy) { $manualProxy } else { $sysProxy }
        if ($effProxy -match '(?i)^socks') {
            $fallbackKey = 'socks'
        } elseif ($effProxy -and $effProxy -match '[\s\x00-\x1f\x7f"''`]') {
            $fallbackKey = 'bad_proxy'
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
            $fallbackKey = 'aria2'
        }
    }

    return [PSCustomObject]@{
        BaseArgs         = $argsList
        Aria2Active      = $aria2Active
        Aria2Connections = $aria2Conn
        FallbackKey      = $fallbackKey
    }
}

# ============================================================================
# Shared Windows Helpers: Formatting, Process Control & Media Validation
# ============================================================================
function Format-Duration($seconds) {
    if ($null -eq $seconds -or [double]$seconds -le 0) { return '' }
    $ts = [TimeSpan]::FromSeconds([int][Math]::Round([double]$seconds))
    if ($ts.TotalHours -ge 1) { return ('{0:D2}:{1:D2}:{2:D2}' -f [int]$ts.TotalHours, $ts.Minutes, $ts.Seconds) }
    return ('{0:D2}:{1:D2}' -f $ts.Minutes, $ts.Seconds)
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

function Stop-ProcessTree($proc) {
    if ($null -eq $proc) { return }
    try {
        if (-not $proc.HasExited) {
            $psi = [System.Diagnostics.ProcessStartInfo]::new('taskkill.exe', "/F /T /PID $($proc.Id)")
            $psi.UseShellExecute = $false
            $psi.CreateNoWindow = $true
            $tk = [System.Diagnostics.Process]::Start($psi)
            if ($tk) { $tk.WaitForExit(4000) | Out-Null }
            if (-not $proc.HasExited) { try { $proc.Kill() } catch {} }
            try { [void]$proc.WaitForExit(1500) } catch {}
        }
    } catch {}
}

function Read-SharedTextTail([string]$path, [int]$maxBytes = 16384) {
    if ([string]::IsNullOrWhiteSpace($path) -or -not (Test-Path -LiteralPath $path)) { return '' }
    try {
        $fs = [System.IO.File]::Open($path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, ([System.IO.FileShare]::ReadWrite -bor [System.IO.FileShare]::Delete))
        try {
            $len = $fs.Length
            if ($len -le 0) { return '' }
            $start = [Math]::Max(0L, $len - [long]$maxBytes)
            $fs.Position = $start
            $buf = New-Object byte[] ($len - $start)
            $read = $fs.Read($buf, 0, $buf.Length)
            if ($read -le 0) { return '' }
            return ([System.Text.UTF8Encoding]::new($false)).GetString($buf, 0, $read)
        } finally { $fs.Dispose() }
    } catch { return '' }
}

function Get-AudioCodecName([string]$videoPath) {
    $r = Invoke-ExeFirstLine $FfprobeExe @('-v', 'error', '-select_streams', 'a:0', '-show_entries', 'stream=codec_name', '-of', 'csv=p=0', $videoPath)
    return $r.FirstLine.ToLowerInvariant()
}

function Get-VideoDimensions([string]$videoPath) {
    $r = Invoke-ExeFirstLine $FfprobeExe @('-v', 'error', '-select_streams', 'v:0', '-show_entries', 'stream=width,height', '-of', 'csv=p=0:s=x', $videoPath)
    if ($r.FirstLine -match '^(\d+)x(\d+)$') { return [PSCustomObject]@{ Width = [int]$Matches[1]; Height = [int]$Matches[2] } }
    return [PSCustomObject]@{ Width = 1920; Height = 1080 }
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

# ============================================================================
# Shared Windows Helpers: Unified Sweep-Line Zero-Overlap Bilingual ASS Engine
# ============================================================================
function Convert-SrtTimeToMs([string]$t) {
    if ($t -match '^(\d+):(\d{2}):(\d{2})[,\.](\d{1,3})$') {
        $ms = $Matches[4].PadRight(3, '0')
        return ([int]$Matches[1] * 3600000L) + ([int]$Matches[2] * 60000L) + ([int]$Matches[3] * 1000L) + [int]$ms
    }
    return 0L
}

function Format-AssTime([long]$ms) {
    if ($ms -lt 0) { $ms = 0 }
    $cs = [int][Math]::Round($ms / 10.0)
    $h  = [int][Math]::Floor($cs / 360000); $cs = $cs % 360000
    $m  = [int][Math]::Floor($cs / 6000);   $cs = $cs % 6000
    $s  = [int][Math]::Floor($cs / 100);    $c  = $cs % 100
    return ('{0}:{1:D2}:{2:D2}.{3:D2}' -f $h, $m, $s, $c)
}

function Parse-SrtFile([string]$srtPath) {
    $raw = [System.IO.File]::ReadAllText($srtPath, [System.Text.UTF8Encoding]::new($false))
    $raw = $raw.TrimStart([char]0xFEFF) -replace "`r`n", "`n" -replace "`r", "`n"
    $rawCues = [System.Collections.Generic.List[object]]::new()

    foreach ($blk in ($raw -split "\n\n+")) {
        $lines = @($blk -split "`n" | ForEach-Object { $_.Trim() } | Where-Object { $_ -ne '' })
        if ($lines.Count -lt 2) { continue }
        $timeIdx = -1
        for ($i = 0; $i -lt [Math]::Min(2, $lines.Count); $i++) {
            if ($lines[$i] -match '(\d+:\d{2}:\d{2}[,\.]\d{1,3})\s*-->\s*(\d+:\d{2}:\d{2}[,\.]\d{1,3})') { $timeIdx = $i; break }
        }
        if ($timeIdx -lt 0 -or $timeIdx + 1 -ge $lines.Count) { continue }
        $startMs = Convert-SrtTimeToMs $Matches[1]
        $endMs   = Convert-SrtTimeToMs $Matches[2]
        if ($endMs -le $startMs) { continue }

        $textLines = [System.Collections.Generic.List[string]]::new()
        for ($j = $timeIdx + 1; $j -lt $lines.Count; $j++) {
            $clean = (($lines[$j] -replace '<[^>]+>', '') -replace '\\h', ' ' -replace '&amp;', '&' -replace '&lt;', '<' -replace '&gt;', '>' -replace '&quot;', '"' -replace '&#39;', "'" -replace '&nbsp;', ' ').Trim()
            if ($clean -ne '') { $textLines.Add($clean) }
        }
        if ($textLines.Count -gt 0) { $rawCues.Add([PSCustomObject]@{ StartMs = $startMs; EndMs = $endMs; Lines = $textLines }) }
    }

    # Deduplicate YouTube rolling auto-caption overlap lines and micro-glitches
    $cleaned = [System.Collections.Generic.List[object]]::new()
    foreach ($cue in $rawCues) {
        $curLines = [System.Collections.Generic.List[string]]::new($cue.Lines)
        if ($cleaned.Count -gt 0) {
            $prev = $cleaned[$cleaned.Count - 1]
            if (($curLines -join "`n") -eq ($prev.Lines -join "`n") -and ($cue.StartMs - $prev.EndMs) -le 150) {
                if ($cue.EndMs -gt $prev.EndMs) { $prev.EndMs = $cue.EndMs }
                continue
            }
            if (($cue.EndMs - $cue.StartMs) -lt 45 -and $curLines.Count -eq 1 -and $prev.Lines.Contains($curLines[0])) { continue }
            if ($curLines.Count -ge 2 -and $prev.Lines.Count -ge 1 -and $curLines[0] -eq $prev.Lines[$prev.Lines.Count - 1] -and ($cue.StartMs - $prev.EndMs) -le 180) {
                $curLines.RemoveAt(0)
            }
        }
        if ($curLines.Count -gt 0) { $cleaned.Add([PSCustomObject]@{ StartMs = $cue.StartMs; EndMs = $cue.EndMs; Lines = $curLines }) }
    }
    return @($cleaned)
}

function Normalize-SubtitleTrackCues(
    [object[]]$cues,
    [bool]$doSlice = $false,
    [long]$winStartMs = 0L,
    [long]$winEndMs = [long]::MaxValue,
    [long]$shiftMs = 0L
) {
    $sliced = [System.Collections.Generic.List[object]]::new()
    foreach ($c in $cues) {
        if ($null -eq $c -or $null -eq $c.Lines -or $c.Lines.Count -eq 0) { continue }
        $s = [long]$c.StartMs; $e = [long]$c.EndMs
        if ($doSlice) {
            $s = [Math]::Max($s, $winStartMs)
            $e = [Math]::Min($e, $winEndMs)
            if (($e - $s) -lt 20L) { continue }
            $s = [Math]::Max(0L, $s + $shiftMs)
            $e = [Math]::Max($s + 20L, $e + $shiftMs)
        }
        if ($e -le $s) { continue }
        $sliced.Add([PSCustomObject]@{ StartMs = $s; EndMs = $e; Lines = [System.Collections.Generic.List[string]]::new($c.Lines) })
    }
    if ($sliced.Count -eq 0) { return @() }

    $ordered = @($sliced | Sort-Object StartMs, EndMs)
    $norm = [System.Collections.Generic.List[object]]::new()
    foreach ($c in $ordered) {
        $txtKey = ($c.Lines -join "`n")
        if ($norm.Count -gt 0) {
            $prev = $norm[$norm.Count - 1]
            if ($c.StartMs -lt $prev.EndMs) {
                if ($txtKey -eq ($prev.Lines -join "`n")) {
                    if ($c.EndMs -gt $prev.EndMs) { $prev.EndMs = $c.EndMs }
                    continue
                }
                if (($c.StartMs - $prev.StartMs) -ge 40L) {
                    $prev.EndMs = $c.StartMs
                    if (($prev.EndMs - $prev.StartMs) -lt 40L) { $norm.RemoveAt($norm.Count - 1) }
                } else {
                    foreach ($ln in $c.Lines) {
                        if (-not $prev.Lines.Contains($ln)) { $prev.Lines.Add($ln) }
                    }
                    if ($c.EndMs -gt $prev.EndMs) { $prev.EndMs = $c.EndMs }
                    continue
                }
            }
        }
        $norm.Add($c)
    }
    return @($norm)
}

function Build-MergedAssFile(
    [string]$primarySrt,
    [string]$secondarySrt,
    [string]$outAssPath,
    [int]$videoW,
    [int]$videoH,
    [double]$fontScale = 1.0,
    [double]$clipStartSec = -1.0,
    [double]$clipEndSec = -1.0,
    [double]$shiftSec = 0.0
) {
    if ($videoH -gt $videoW) {
        $playX = 1080; $playY = [int][Math]::Round(1080.0 * $videoH / [Math]::Max(1, $videoW))
        $priSize = [int][Math]::Round(50 * $fontScale); $secSize = [int][Math]::Round(36 * $fontScale)
        $marginLR = 54; $baseMarginV = 88
    } else {
        $playY = 1080; $playX = [int][Math]::Round(1080.0 * $videoW / [Math]::Max(1, $videoH))
        $priSize = [int][Math]::Round(54 * $fontScale); $secSize = [int][Math]::Round(38 * $fontScale)
        $marginLR = 48; $baseMarginV = 34
    }

    $hasDual    = (-not [string]::IsNullOrWhiteSpace($secondarySrt) -and (Test-Path -LiteralPath $secondarySrt))
    $doSlice    = ($clipStartSec -ge 0.0 -or $clipEndSec -gt 0.0 -or $shiftSec -ne 0.0)
    $winStartMs = if ($clipStartSec -ge 0.0) { [long][Math]::Round($clipStartSec * 1000.0) } else { 0L }
    $winEndMs   = if ($clipEndSec -gt 0.0)   { [long][Math]::Round($clipEndSec * 1000.0) }   else { [long]::MaxValue }
    $shiftMs    = [long][Math]::Round($shiftSec * 1000.0)

    $sb = [System.Text.StringBuilder]::new()
    [void]$sb.AppendLine('[Script Info]')
    [void]$sb.AppendLine('ScriptType: v4.00+')
    [void]$sb.AppendLine("PlayResX: $playX")
    [void]$sb.AppendLine("PlayResY: $playY")
    [void]$sb.AppendLine('WrapStyle: 0')
    [void]$sb.AppendLine('ScaledBorderAndShadow: yes')
    [void]$sb.AppendLine('Collisions: Normal')
    [void]$sb.AppendLine('')
    [void]$sb.AppendLine('[V4+ Styles]')
    [void]$sb.AppendLine('Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV, Encoding')
    [void]$sb.AppendLine("Style: SubPrimary,Microsoft YaHei,$priSize,&H00FFFFFF,&H000000FF,&H00000000,&H80000000,-1,0,0,0,100,100,0,0,1,2.8,1.4,2,$marginLR,$marginLR,$baseMarginV,1")
    [void]$sb.AppendLine("Style: SubSecondary,Microsoft YaHei,$secSize,&H007AE8FF,&H000000FF,&H00000000,&H80000000,0,0,0,0,100,100,0,0,1,2.2,1.2,2,$marginLR,$marginLR,$baseMarginV,1")
    [void]$sb.AppendLine('')
    [void]$sb.AppendLine('[Events]')
    [void]$sb.AppendLine('Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text')

    $priRaw  = @(Parse-SrtFile $primarySrt)
    $priNorm = @(Normalize-SubtitleTrackCues -cues $priRaw -doSlice $doSlice -winStartMs $winStartMs -winEndMs $winEndMs -shiftMs $shiftMs)
    $secNorm = if ($hasDual) {
        $secRaw = @(Parse-SrtFile $secondarySrt)
        @(Normalize-SubtitleTrackCues -cues $secRaw -doSlice $doSlice -winStartMs $winStartMs -winEndMs $winEndMs -shiftMs $shiftMs)
    } else { @() }

    if ($secNorm.Count -eq 0) {
        foreach ($c in $priNorm) {
            $txt = ($c.Lines -join '\N').Replace('{', '\{').Replace('}', '\}')
            [void]$sb.AppendLine("Dialogue: 0,$(Format-AssTime $c.StartMs),$(Format-AssTime $c.EndMs),SubPrimary,,0,0,0,,$txt")
        }
        [System.IO.File]::WriteAllText($outAssPath, $sb.ToString(), [System.Text.UTF8Encoding]::new($true))
        return
    }

    # O((N+M) log(N+M)) timeline sweep-line: merge both languages into ONE unified non-overlapping Layer-0 layout box
    # using standard ASS v4+ {\rSubSecondary} tag so multi-line wrapping can NEVER overlap!
    $events = [System.Collections.Generic.List[object]]::new()
    foreach ($c in $priNorm) {
        $events.Add([PSCustomObject]@{ Time = $c.StartMs; Delta = 1;  Track = 1; Cue = $c })
        $events.Add([PSCustomObject]@{ Time = $c.EndMs;   Delta = -1; Track = 1; Cue = $c })
    }
    foreach ($c in $secNorm) {
        $events.Add([PSCustomObject]@{ Time = $c.StartMs; Delta = 1;  Track = 2; Cue = $c })
        $events.Add([PSCustomObject]@{ Time = $c.EndMs;   Delta = -1; Track = 2; Cue = $c })
    }
    $sortedEv = @($events | Sort-Object Time, Delta)

    $curPri = $null; $curSec = $null
    $merged = [System.Collections.Generic.List[object]]::new()
    $idx = 0; $evCnt = $sortedEv.Count
    while ($idx -lt $evCnt) {
        $t = $sortedEv[$idx].Time
        while ($idx -lt $evCnt -and $sortedEv[$idx].Time -eq $t) {
            $ev = $sortedEv[$idx]
            if ($ev.Track -eq 1) {
                if ($ev.Delta -eq -1) { if ([object]::ReferenceEquals($curPri, $ev.Cue)) { $curPri = $null } }
                else                  { $curPri = $ev.Cue }
            } else {
                if ($ev.Delta -eq -1) { if ([object]::ReferenceEquals($curSec, $ev.Cue)) { $curSec = $null } }
                else                  { $curSec = $ev.Cue }
            }
            $idx++
        }
        if ($idx -ge $evCnt) { break }
        $tNext = $sortedEv[$idx].Time
        if (($tNext - $t) -lt 40L -or ($null -eq $curPri -and $null -eq $curSec)) { continue }

        if ($null -ne $curPri -and $null -ne $curSec) {
            $pTxt = ($curPri.Lines -join '\N').Replace('{', '\{').Replace('}', '\}')
            $sTxt = ($curSec.Lines -join '\N').Replace('{', '\{').Replace('}', '\}')
            $style = 'SubPrimary'
            $aText = "$pTxt\N{\rSubSecondary}$sTxt"
        } elseif ($null -ne $curPri) {
            $style = 'SubPrimary'
            $aText = ($curPri.Lines -join '\N').Replace('{', '\{').Replace('}', '\}')
        } else {
            $style = 'SubSecondary'
            $aText = ($curSec.Lines -join '\N').Replace('{', '\{').Replace('}', '\}')
        }

        if ($merged.Count -gt 0) {
            $prevM = $merged[$merged.Count - 1]
            if ($prevM.Style -eq $style -and $prevM.Text -eq $aText -and ($t - $prevM.EndMs) -le 60L) {
                $prevM.EndMs = $tNext
                continue
            }
        }
        $merged.Add([PSCustomObject]@{ StartMs = $t; EndMs = $tNext; Style = $style; Text = $aText })
    }

    foreach ($m in $merged) {
        [void]$sb.AppendLine("Dialogue: 0,$(Format-AssTime $m.StartMs),$(Format-AssTime $m.EndMs),$($m.Style),,0,0,0,,$($m.Text)")
    }
    [System.IO.File]::WriteAllText($outAssPath, $sb.ToString(), [System.Text.UTF8Encoding]::new($true))
}

# ============================================================================
# 3. Utility & Formatting Helpers
# ============================================================================
function New-CurlArgs($state, [string[]]$extraArgs) {
    $argsList = [System.Collections.Generic.List[string]]::new()
    $argsList.Add('-q')
    $argsList.Add('--proto');       $argsList.Add('=https')
    $argsList.Add('--proto-redir'); $argsList.Add('=https')
    $effProxy = if ($state -and -not [string]::IsNullOrWhiteSpace($state.Proxy)) { $state.Proxy.Trim() } else { Get-SystemProxyAddress }
    if (-not [string]::IsNullOrWhiteSpace($effProxy)) {
        $argsList.Add('-x')
        $argsList.Add($effProxy)
    }
    if ($extraArgs) { $argsList.AddRange($extraArgs) }
    return $argsList
}

function Extract-Urls([string]$text) {
    $res = [PSCustomObject]@{ Urls = @(); RawCount = 0; DuplicateCount = 0 }
    if ([string]::IsNullOrWhiteSpace($text)) { return $res }
    # Negative lookahead splits even glued-together pastes like "https://a...https://b..."
    $ms = [regex]::Matches($text, 'https?://(?:(?!https?://)[^\s"''<>])+')
    $seen = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    $list = [System.Collections.Generic.List[string]]::new()
    foreach ($m in $ms) {
        $u = $m.Value.TrimEnd(')', ']', '}', ',', '.', ';', '。', '！', '，', '；')
        if (-not (Test-WebUrl $u)) { continue }
        $res.RawCount++
        if ($seen.Add($u)) { $list.Add($u) } else { $res.DuplicateCount++ }
    }
    $res.Urls = @($list)
    return $res
}

function Get-SiteFolderName([string]$site, [string]$url = '') {
    switch ($site) {
        'Bilibili'  { return 'Bilibili' }
        'YouTube'   { return 'YouTube' }
        'Douyin'    { return 'Douyin' }
        'X/Twitter' { return 'X_Twitter' }
    }
    if (-not [string]::IsNullOrWhiteSpace($url)) {
        try {
            $h = ([System.Uri]::new($url)).Host.ToLowerInvariant()
            if ($h -match '(^|\.)tiktok\.com$')       { return 'TikTok' }
            if ($h -match '(^|\.)nicovideo\.jp$')     { return 'Niconico' }
            if ($h -match '(^|\.)vimeo\.com$')        { return 'Vimeo' }
            if ($h -match '(^|\.)twitch\.tv$')        { return 'Twitch' }
            if ($h -match '(^|\.)instagram\.com$')    { return 'Instagram' }
            if ($h -match '(^|\.)weibo\.com$')        { return 'Weibo' }
            if ($h -match '(^|\.)xiaohongshu\.com$' -or $h -match '(^|\.)xhslink\.com$') { return 'Xiaohongshu' }
            if ($h -match '(^|\.)facebook\.com$' -or $h -match '(^|\.)fb\.watch$')       { return 'Facebook' }
            if ($h -match '(^|\.)acfun\.cn$')         { return 'AcFun' }
            if ($h -match '(^|\.)iqiyi\.com$')        { return 'iQIYI' }
            if ($h -match '(^|\.)v\.qq\.com$')         { return 'TencentVideo' }
            $cleanHost = ($h -replace '^(www\.|m\.)', '') -replace '[^a-zA-Z0-9\.\-_]', '_'
            if ($cleanHost.Trim('.') -and $cleanHost -notmatch '^(con|prn|aux|nul|com[1-9]|lpt[1-9])(\.|$)') { return $cleanHost }
        } catch {}
    }
    return '其他站点'
}

function Write-UrlShortcutsFromRecord([string]$recordFile, [string]$fallbackUrl, $state) {
    foreach ($entry in @(Read-DownloadedEntries $recordFile $fallbackUrl)) {
        Write-UrlShortcutForMedia -mediaPath $entry.FilePath -sourceUrl $entry.SourceUrl -state $state
    }
}

# Avoid stripping audio from an existing full download with the default title template.
$VideoOnlyTitle = [string[]]@('--replace-in-metadata', 'title', '\Z', ' [VideoOnly]')

function Strip-AudioTrackIfPresent([string]$mediaPath) {
    if (-not $mediaPath -or -not (Test-Path -LiteralPath $mediaPath -PathType Leaf)) { return $false }
    if (-not (Test-Path -LiteralPath $FfprobeExe) -or -not (Test-Path -LiteralPath $FfmpegExe)) { return $false }
    $probeArgs = @('-v','error','-show_entries','stream=codec_type','-of','csv=p=0','-select_streams')
    $audio = Invoke-ExeFirstLine $FfprobeExe ($probeArgs + @('a:0',$mediaPath))
    if ($audio.ExitCode -ne 0) { return $false }
    if (-not $audio.FirstLine) {
        $video = Invoke-ExeFirstLine $FfprobeExe ($probeArgs + @('V:0',$mediaPath))
        return ($video.ExitCode -eq 0 -and $video.FirstLine -eq 'video')
    }
    $dir = Split-Path -Parent $mediaPath
    $ext = [System.IO.Path]::GetExtension($mediaPath)
    $tmpOut = Join-Path $dir ("_noaud_{0}_{1}{2}" -f $PID, [Guid]::NewGuid().ToString('N').Substring(0, 6), $ext)
    Write-Host "  [纯视频处理] 检测到原流含音轨，正在无损剥离音轨..." -ForegroundColor DarkCyan
    $ffArgs = @('-hide_banner', '-loglevel', 'error', '-y', '-i', $mediaPath, '-map', '0:v:0', '-c:v', 'copy', '-an', '-map_metadata', '0')
    if ($ext -ieq '.mp4') { $ffArgs += @('-movflags', '+faststart') }
    $ffArgs += $tmpOut
    & $FfmpegExe @ffArgs 2>$null | Out-Null
    if ($LASTEXITCODE -eq 0 -and (Test-Path -LiteralPath $tmpOut) -and (Get-Item -LiteralPath $tmpOut).Length -gt 0) {
        try {
            $video = Invoke-ExeFirstLine $FfprobeExe ($probeArgs + @('V:0',$tmpOut))
            if ($video.ExitCode -ne 0 -or $video.FirstLine -ne 'video') { return $false }
            [IO.File]::Replace($tmpOut, $mediaPath, [NullString]::Value)
            Write-Host "  [纯视频完成] 已无损剥离音轨（仅保留视频画面）。" -ForegroundColor Green
            return $true
        } catch { return $false }
        finally { Remove-Item -LiteralPath $tmpOut -Force -ErrorAction SilentlyContinue }
    }
    Remove-Item -LiteralPath $tmpOut -Force -ErrorAction SilentlyContinue
    return $false
}

function Strip-AudioTracksFromRecord([string]$recordFile, [string]$fallbackUrl = '') {
    $entries = @(Read-DownloadedEntries $recordFile $fallbackUrl)
    $ok = ($entries.Count -gt 0)
    foreach ($entry in $entries) {
        if (-not (Strip-AudioTrackIfPresent $entry.FilePath)) { $ok = $false }
    }
    if (-not $ok) { Write-Host '[失败] 无法校验或去除音轨，请检查 FFmpeg 和输出目录。' -ForegroundColor Red }
    return $ok
}

function Test-RemoteVersionNewer([string]$remoteVer, [string]$localVer) {
    if ([string]::IsNullOrWhiteSpace($remoteVer) -or [string]::IsNullOrWhiteSpace($localVer)) { return $false }
    $r = $remoteVer.Trim().TrimStart('v', 'V')
    $l = $localVer.Trim().TrimStart('v', 'V')
    if ($r -eq $l) { return $false }
    $rp = @($r -split '[^0-9]+' | Where-Object { $_ -ne '' } | ForEach-Object { [long]$_ })
    $lp = @($l -split '[^0-9]+' | Where-Object { $_ -ne '' } | ForEach-Object { [long]$_ })
    if ($rp.Count -gt 0 -and $lp.Count -gt 0) {
        $max = [Math]::Max($rp.Count, $lp.Count)
        for ($i = 0; $i -lt $max; $i++) {
            $rv = if ($i -lt $rp.Count) { $rp[$i] } else { 0L }
            $lv = if ($i -lt $lp.Count) { $lp[$i] } else { 0L }
            if ($rv -gt $lv) { return $true }
            if ($rv -lt $lv) { return $false }
        }
        return $false
    }
    return ($r -ne $l)
}

function Get-FfmpegMetadataArgs([string]$sourceUrl, [int]$metaInputIndex = 0) {
    $mArgs = [System.Collections.Generic.List[string]]::new()
    $mArgs.Add('-map_metadata'); $mArgs.Add("$metaInputIndex")
    if (-not [string]::IsNullOrWhiteSpace($sourceUrl)) {
        $u = $sourceUrl.Trim()
        $mArgs.Add('-metadata'); $mArgs.Add("comment=$u")
        $mArgs.Add('-metadata'); $mArgs.Add("purl=$u")
    }
    return $mArgs.ToArray()
}

function Format-FileSize($bytes) {
    if ($null -eq $bytes -or $bytes -le 0) { return '未知' }
    if ($bytes -ge 1GB) { return ('{0:N2} GB' -f ($bytes / 1GB)) }
    if ($bytes -ge 1MB) { return ('{0:N1} MB' -f ($bytes / 1MB)) }
    if ($bytes -ge 1KB) { return ('{0:N0} KB' -f ($bytes / 1KB)) }
    return "$bytes B"
}

function Format-CompactDate([string]$yyyymmdd) {
    if ($yyyymmdd -match '^(\d{4})(\d{2})(\d{2})$') { return "$($Matches[1])-$($Matches[2])-$($Matches[3])" }
    return $yyyymmdd
}

function Test-CheckIntervalDue([string]$lastCheckIso, [int]$intervalDays) {
    if ([string]::IsNullOrWhiteSpace($lastCheckIso)) { return $true }
    try { return (([DateTimeOffset]::Now - [DateTimeOffset]::Parse($lastCheckIso)).TotalDays -ge $intervalDays) }
    catch { return $true }
}

function Parse-RangeExpression([string]$expr, [int]$maxIndex) {
    $set = [System.Collections.Generic.HashSet[int]]::new()
    if ([string]::IsNullOrWhiteSpace($expr)) { return @() }
    $normalized = $expr -replace '[，、;\s]+', ',' -replace '[~～—–]', '-'
    foreach ($part in ($normalized -split ',')) {
        $p = $part.Trim()
        if ($p -match '^(\d+)-(\d+)$') {
            $a = [int]$Matches[1]; $b = [int]$Matches[2]
            if ($a -gt $b) { $tmp = $a; $a = $b; $b = $tmp }
            for ($k = [Math]::Max(1, $a); $k -le [Math]::Min($maxIndex, $b); $k++) { [void]$set.Add($k) }
        } elseif ($p -match '^(\d+)$') {
            $n = [int]$Matches[1]
            if ($n -ge 1 -and $n -le $maxIndex) { [void]$set.Add($n) }
        }
    }
    return @($set | Sort-Object)
}

function Format-CompactIndexSpec([int[]]$indices) {
    if (-not $indices -or $indices.Count -eq 0) { return '' }
    $sorted = @($indices | Sort-Object -Unique)
    $parts = [System.Collections.Generic.List[string]]::new()
    $start = $sorted[0]; $prev = $sorted[0]
    for ($i = 1; $i -lt $sorted.Count; $i++) {
        if ($sorted[$i] -eq ($prev + 1)) { $prev = $sorted[$i] }
        else {
            $parts.Add($(if ($start -eq $prev) { "$start" } else { "$start-$prev" }))
            $start = $sorted[$i]; $prev = $sorted[$i]
        }
    }
    $parts.Add($(if ($start -eq $prev) { "$start" } else { "$start-$prev" }))
    return ($parts -join ',')
}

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

# ============================================================================
# 5. Account & Cookie Verification / Browser Direct-Read / Quick Import
# ============================================================================
function Inspect-CookieFileAuth([string]$filePath, [string[]]$keyNames) {
    if (-not $filePath -or -not (Test-Path -LiteralPath $filePath)) {
        return [PSCustomObject]@{ Exists = $false; HasAuth = $false; ValidAuth = $false; NearestExpiry = $null }
    }
    $now = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
    $hasAuth = $false; $validAuth = $false; $minExp = [long]::MaxValue
    foreach ($line in (Get-Content -LiteralPath $filePath -ErrorAction SilentlyContinue)) {
        $cleanLine = if ($line -and $line.StartsWith('#HttpOnly_')) { $line.Substring(10) } else { $line }
        if ([string]::IsNullOrWhiteSpace($cleanLine) -or $cleanLine.StartsWith('#')) { continue }
        $cols = $cleanLine -split "`t"
        if ($cols.Count -lt 7) { continue }
        if ($cols[5] -in $keyNames) {
            $hasAuth = $true
            $exp = 0L
            [void][long]::TryParse($cols[4], [ref]$exp)
            if ($exp -eq 0 -or $exp -gt $now) {
                $validAuth = $true
                if ($exp -gt 0 -and $exp -lt $minExp) { $minExp = $exp }
            }
        }
    }
    $expStr = if ($minExp -lt [long]::MaxValue) { [DateTimeOffset]::FromUnixTimeSeconds($minExp).ToLocalTime().ToString('yyyy-MM-dd') } else { '' }
    return [PSCustomObject]@{ Exists = $true; HasAuth = $hasAuth; ValidAuth = $validAuth; NearestExpiry = $expStr }
}

function ConvertTo-BilibiliAccountFromNavJson([string]$rawJson, [string]$cookieFile) {
    $leaf = Split-Path -Leaf $cookieFile
    if (-not [string]::IsNullOrWhiteSpace($rawJson)) {
        try {
            $j = $rawJson | ConvertFrom-Json
            if ($j.code -eq 0 -and $j.data.isLogin -eq $true) {
                $uname = [string]$j.data.uname
                $isVip = ($j.data.vipStatus -eq 1)
                $vipLabel = if ($isVip) {
                    if ($j.data.vipType -eq 2) { '年度大会员 · 可下4K/高码率' } else { '大会员 · 可下4K/高码率' }
                } else { '普通账号 · 最高1080P' }
                return [PSCustomObject]@{
                    Mode     = 'file'
                    IsLogin  = $true
                    IsVip    = $isVip
                    Uname    = $uname
                    Summary  = "已登录 [$uname] ($vipLabel)  [$leaf]"
                    Color    = 'Green'
                    ShortTag = "已登录: $uname ($vipLabel)"
                }
            }
            return [PSCustomObject]@{
                Mode     = 'file'
                IsLogin  = $false
                IsVip    = $false
                Summary  = "Cookie 已失效或未登录！($leaf) — 将被限制低画质，请按 K 重新导入"
                Color    = 'Red'
                ShortTag = 'Cookie已失效!'
            }
        } catch {}
    }

    $meta = Inspect-CookieFileAuth $cookieFile @('SESSDATA')
    if ($meta.ValidAuth) {
        return [PSCustomObject]@{
            Mode     = 'file'
            IsLogin  = $true
            IsVip    = $false
            Summary  = "已加载 $leaf（联网验活超时，本地 SESSDATA 有效$(if ($meta.NearestExpiry) { "至 $($meta.NearestExpiry)" })）"
            Color    = 'Yellow'
            ShortTag = "已加载 $leaf"
        }
    }
    return [PSCustomObject]@{
        Mode     = 'file'
        IsLogin  = $false
        IsVip    = $false
        Summary  = "$leaf 缺少有效 SESSDATA（未登录或已过期，请按 K 更新）"
        Color    = 'Red'
        ShortTag = 'Cookie无效!'
    }
}

function Get-FastLocalBilibiliStatus($state) {
    if ($state.CookieMode -eq 'browser') {
        $browser = $state.CookieBrowser
        return [PSCustomObject]@{
            Mode     = 'browser'
            IsLogin  = $null
            IsVip    = $false
            Summary  = "实时直读浏览器 ($browser) — 下载时自动读取当前登录态"
            Color    = 'Cyan'
            ShortTag = "浏览器直读 ($browser)"
        }
    }
    $cookieFile = Resolve-CookieFile 'Bilibili'
    if (-not $cookieFile) {
        return [PSCustomObject]@{
            Mode     = 'file'
            IsLogin  = $false
            IsVip    = $false
            Summary  = "未配置 Cookie（未登录常限 480P/720P，按 K 一键导入或切换浏览器直读）"
            Color    = 'DarkYellow'
            ShortTag = '未登录'
        }
    }
    $leaf = Split-Path -Leaf $cookieFile
    $meta = Inspect-CookieFileAuth $cookieFile @('SESSDATA')
    if ($meta.ValidAuth) {
        return [PSCustomObject]@{
            Mode     = 'file'
            IsLogin  = $true
            IsVip    = $false
            Summary  = "已加载 $leaf（本地有效$(if ($meta.NearestExpiry) { "至 $($meta.NearestExpiry)" })，后台验活中...）"
            Color    = 'DarkCyan'
            ShortTag = "已加载 $leaf"
        }
    }
    return [PSCustomObject]@{
        Mode     = 'file'
        IsLogin  = $false
        IsVip    = $false
        Summary  = "$leaf 缺少有效 SESSDATA（未登录或已过期，请按 K 更新）"
        Color    = 'Red'
        ShortTag = 'Cookie无效!'
    }
}

function Test-BilibiliLoginStatus($state) {
    if ($state.CookieMode -eq 'browser') { return (Get-FastLocalBilibiliStatus $state) }
    $cookieFile = Resolve-CookieFile 'Bilibili'
    if (-not $cookieFile) { return (Get-FastLocalBilibiliStatus $state) }
    $cArgs = New-CurlArgs $state @('-s', '--max-time', '5', '-b', $cookieFile, '-A', 'Mozilla/5.0 (Windows NT 10.0; Win64; x64)', 'https://api.bilibili.com/x/web-interface/nav')
    $raw = (& curl.exe @cArgs 2>$null) -join ''
    return (ConvertTo-BilibiliAccountFromNavJson -rawJson $raw -cookieFile $cookieFile)
}

function Test-YouTubeCookieStatus($state) {
    if ($state.CookieMode -eq 'browser') {
        return [PSCustomObject]@{
            Summary = "实时直读浏览器 ($($state.CookieBrowser))"
            Color   = 'Cyan'
        }
    }
    $cookieFile = Resolve-CookieFile 'YouTube'
    if (-not $cookieFile) {
        return [PSCustomObject]@{
            Summary = "未配置（多数公开视频免登录可下；需登录视频按 K 导入）"
            Color   = 'Gray'
        }
    }
    $leaf = Split-Path -Leaf $cookieFile
    $meta = Inspect-CookieFileAuth $cookieFile @('SAPISID', '__Secure-3PAPISID', 'LOGIN_INFO', 'SID')
    if ($meta.ValidAuth) {
        $expNote = if ($meta.NearestExpiry) { "有效至 $($meta.NearestExpiry)" } else { '含有效登录态' }
        return [PSCustomObject]@{ Summary = "已加载 $leaf（$expNote）"; Color = 'Green' }
    }
    if ($meta.HasAuth) {
        return [PSCustomObject]@{ Summary = "$leaf 登录 Cookie 已过期，请按 K 重新导入"; Color = 'Red' }
    }
    return [PSCustomObject]@{ Summary = "$leaf 未含 YouTube 登录态（按 K 导入 youtube_cookies.txt）"; Color = 'DarkYellow' }
}

function Refresh-AccountStatuses($state) {
    $script:BiliAccount    = Test-BilibiliLoginStatus $state
    $script:YtCookieStatus = Test-YouTubeCookieStatus $state
}

function Test-BrowserCookieReadable([string]$browserName) {
    Write-Host "`n正在实测读取 $browserName 浏览器 Cookie..." -ForegroundColor Cyan
    $out = (& $YtDlpExe --cookies-from-browser $browserName --no-playlist --simulate --no-warnings --print '%(id)s' 'https://www.bilibili.com/video/BV1kjyYYjE3i/' 2>&1) | Out-String
    if ($LASTEXITCODE -eq 0) {
        return [PSCustomObject]@{ Ok = $true; Message = "实测通过！可以直接实时读取 $browserName 浏览器中的登录态。" }
    }
    $reason = if ($out -match 'Could not copy.*cookie database') {
        "$browserName 正在运行并锁定了 Cookie 数据库（且 Windows 版 Chrome/Edge 启用了 App-Bound 加密，外部程序通常无法解密）。"
    } elseif ($out -match 'DPAPI|decrypt') {
        "Windows 版 $browserName 启用了 App-Bound Encryption 加密保护，拒绝外部程序直接解密 Cookie。"
    } else {
        ($out -split "`r?`n" | Where-Object { $_ -match 'ERROR:' } | Select-Object -First 1)
    }
    return [PSCustomObject]@{ Ok = $false; Message = $reason }
}

function Import-CookieContent([string]$rawText, [string]$sourceLabel, $state) {
    if ([string]::IsNullOrWhiteSpace($rawText)) {
        Write-Host "[失败] $sourceLabel 内容为空。" -ForegroundColor Red
        return $false
    }
    $lines = @(
        $rawText -split "`r?`n" | ForEach-Object {
            if ($_ -and $_.StartsWith('#HttpOnly_')) { $_.Substring(10) } else { $_ }
        } | Where-Object { $_ -and -not $_.StartsWith('#') -and ($_ -split "`t").Count -ge 7 }
    )
    if ($lines.Count -eq 0) {
        Write-Host "[失败] $sourceLabel 不是有效的 Netscape cookies.txt 格式（请使用 Get cookies.txt LOCALLY 插件导出/复制）。" -ForegroundColor Red
        return $false
    }

    $hasBili = $false; $hasYt = $false
    foreach ($l in $lines) {
        $dom = ($l -split "`t")[0].ToLowerInvariant()
        if ($dom -like '*bilibili.com*') { $hasBili = $true }
        if ($dom -like '*youtube.com*' -or $dom -like '*google.com*') { $hasYt = $true }
    }

    $targetName = if ($hasBili -and -not $hasYt) { 'bilibili_cookies.txt' }
        elseif ($hasYt -and -not $hasBili)       { 'youtube_cookies.txt' }
        else                                     { 'cookies.txt' }

    $targetPath = Join-Path $BaseDir $targetName
    $tmpPath = Join-Path $BaseDir ("_tmp_ck_{0}_{1}.tmp" -f $PID, [Guid]::NewGuid().ToString('N').Substring(0, 8))
    try {
        [System.IO.File]::WriteAllText($tmpPath, $rawText.Trim() + "`r`n", [System.Text.UTF8Encoding]::new($false))
        if (Test-Path -LiteralPath $targetPath) {
            [System.IO.File]::Replace($tmpPath, $targetPath, [NullString]::Value)
        } else {
            [System.IO.File]::Move($tmpPath, $targetPath)
        }
    } finally {
        Remove-Item -LiteralPath $tmpPath -Force -ErrorAction SilentlyContinue
    }
    $state.CookieMode = 'file'
    Save-LauncherState $state
    Write-Host "[已导入] 已保存到 $targetName（共 $($lines.Count) 条 Cookie），正在验证登录状态..." -ForegroundColor Green
    Refresh-AccountStatuses $state
    Write-Host "  B站账号 : $($script:BiliAccount.Summary)" -ForegroundColor $script:BiliAccount.Color
    Write-Host "  YouTube : $($script:YtCookieStatus.Summary)" -ForegroundColor $script:YtCookieStatus.Color
    return $true
}

function Import-LatestCookieFromDownloads($state) {
    $dlFolder = Join-Path $env:USERPROFILE 'Downloads'
    if (-not (Test-Path -LiteralPath $dlFolder)) {
        Write-Host "[提示] 未找到系统下载目录: $dlFolder" -ForegroundColor Yellow
        return
    }
    $candidates = @(
        Get-ChildItem -Path $dlFolder -Filter '*cookie*.txt' -File -ErrorAction SilentlyContinue |
        Sort-Object LastWriteTime -Descending | Select-Object -First 8
    )
    if ($candidates.Count -eq 0) {
        Write-Host "`n[提示] 在 $dlFolder 中未找到名称含 cookie 的 .txt 文件。" -ForegroundColor Yellow
        Write-Host "请先在浏览器点 Get cookies.txt LOCALLY 插件的 Export 导出后再试。" -ForegroundColor Gray
        return
    }

    Write-Host "`n在系统「下载」目录找到以下最新 Cookie 文件：" -ForegroundColor Cyan
    for ($i = 0; $i -lt $candidates.Count; $i++) {
        $f = $candidates[$i]
        Write-Host ("  [{0}] {1}  ({2:yyyy-MM-dd HH:mm})" -f ($i + 1), $f.Name, $f.LastWriteTime)
    }
    $pick = (Read-Host "输入编号导入（直接回车导入最新第 [1] 个，输入 0 取消）").Trim()
    if ($pick -eq '0') { return }
    if ([string]::IsNullOrEmpty($pick)) { $pick = '1' }
    $idx = 0
    if (-not [int]::TryParse($pick, [ref]$idx) -or $idx -lt 1 -or $idx -gt $candidates.Count) {
        Write-Host "无效编号。" -ForegroundColor Red
        return
    }
    $chosen = $candidates[$idx - 1]
    $raw = [System.IO.File]::ReadAllText($chosen.FullName, [System.Text.UTF8Encoding]::new($false))
    Import-CookieContent -rawText $raw -sourceLabel $chosen.Name -state $state | Out-Null
}

function Show-CookieManager($state) {
    Sync-BackgroundMaintenance -state $state -WaitMs 1500
    while ($true) {
        Sync-BackgroundMaintenance -state $state -WaitMs 0
        Write-Host ""
        Write-Host "================ 账号与 Cookie 管理 ================" -ForegroundColor Cyan
        $modeLabel = if ($state.CookieMode -eq 'browser') { "实时直读浏览器 ($($state.CookieBrowser))" } else { '本地 Cookie 文件' }
        Write-Host "  当前模式 : $modeLabel" -ForegroundColor White
        Write-Host "  B站状态  : $($script:BiliAccount.Summary)" -ForegroundColor $script:BiliAccount.Color
        Write-Host "  YouTube  : $($script:YtCookieStatus.Summary)" -ForegroundColor $script:YtCookieStatus.Color
        Write-Host "----------------------------------------------------" -ForegroundColor DarkGray
        Write-Host "  [1] 立即刷新并联网验证 B 站 / YouTube 登录状态"
        Write-Host "  [2] 一键从系统「下载」目录导入最新 Cookie（Chrome/Edge 推荐）" -ForegroundColor Green
        Write-Host "  [3] 一键从剪贴板导入 Cookie（插件点 Copy 后按此项）" -ForegroundColor Green
        Write-Host "  [4] 开启「浏览器实时直读」（推荐 Firefox；自动读取当前登录网页）" -ForegroundColor Cyan
        Write-Host "  [5] 切回「本地 Cookie 文件」模式"
        Write-Host "  [6] 查看导出 Cookie 简明步骤"
        Write-Host "  [0] 返回主界面"
        Write-Host ""

        $sel = (Read-Host "请选择操作 [0-6]").Trim()
        switch ($sel) {
            '1' {
                Write-Host "`n正在验证账号状态..." -ForegroundColor Cyan
                Refresh-AccountStatuses $state
                Write-Host "  B站状态 : $($script:BiliAccount.Summary)" -ForegroundColor $script:BiliAccount.Color
                Write-Host "  YouTube : $($script:YtCookieStatus.Summary)" -ForegroundColor $script:YtCookieStatus.Color
            }
            '2' { Import-LatestCookieFromDownloads $state }
            '3' {
                if ([Console]::IsInputRedirected) {
                    Write-Host "[提示] 当前为非交互重定向输入，已跳过系统剪贴板读取。" -ForegroundColor Yellow
                    continue
                }
                $clip = ''
                try { $clip = Get-Clipboard -Raw -ErrorAction SilentlyContinue } catch {}
                Import-CookieContent -rawText $clip -sourceLabel '剪贴板' -state $state | Out-Null
            }
            '4' {
                Write-Host "`n请选择要直读的浏览器（Windows 下 Firefox 支持开着网页直接读取；Chrome/Edge 可能受系统加密限制）：" -ForegroundColor Yellow
                Write-Host "  [1] firefox（强烈推荐，开着浏览器即可实时同步登录态）"
                Write-Host "  [2] chrome"
                Write-Host "  [3] edge"
                Write-Host "  [4] brave"
                $bSel = (Read-Host "选择浏览器 [默认 1]").Trim()
                $browser = switch ($bSel) {
                    ''  { 'firefox' }
                    '1' { 'firefox' }
                    '2' { 'chrome' }
                    '3' { 'edge' }
                    '4' { 'brave' }
                    default { $null }
                }
                if (-not $browser) { Write-Host "无效选项。" -ForegroundColor Red; continue }
                $check = Test-BrowserCookieReadable $browser
                if ($check.Ok) {
                    $state.CookieMode = 'browser'
                    $state.CookieBrowser = $browser
                    Save-LauncherState $state
                    Refresh-AccountStatuses $state
                    Write-Host "[成功] $($check.Message)" -ForegroundColor Green
                } else {
                    Write-Host "[不可用] $($check.Message)" -ForegroundColor Red
                    Write-Host "建议：改用 Firefox 实时直读，或在 Chrome/Edge 用插件导出后按本菜单 [2]/[3] 一键导入。" -ForegroundColor Yellow
                }
            }
            '5' {
                $state.CookieMode = 'file'
                Save-LauncherState $state
                Refresh-AccountStatuses $state
                Write-Host "[已切换] 已切回本地 Cookie 文件模式。" -ForegroundColor Green
            }
            '6' {
                Write-Host "`n--- 获取 Cookie 极简步骤 ---" -ForegroundColor Cyan
                Write-Host "1. 方案 A（全自动）：在 Firefox 浏览器登录 B 站 / YouTube，在本菜单选 [4] 开启 Firefox 直读。"
                Write-Host "2. 方案 B（Chrome/Edge）：安装开源扩展「Get cookies.txt LOCALLY」："
                Write-Host "   - 打开已登录的 B 站网页，点插件上方单独的「Copy」或「Export」（切勿点 Export All Cookies）。"
                Write-Host "   - 回到本菜单按 [3]（剪贴板导入）或 [2]（下载目录导入），即可自动识别并验活。"
                Write-Host "   - YouTube 建议在无痕窗口登录后访问 https://www.youtube.com/robots.txt 导出并立刻关窗。"
            }
            '0' { return }
            ''  { return }
            default { Write-Host "无效选项。" -ForegroundColor Red }
        }
    }
}

# ============================================================================
# 6. Media Format Translation & Parser
# ============================================================================
function Get-VideoCodecInfo([string]$vcodec) {
    if ([string]::IsNullOrWhiteSpace($vcodec) -or $vcodec -eq 'none') { return @{ Family = 'none'; Short = '无视频'; Desc = '纯音频' } }
    if ($vcodec -eq 'unknown') { return @{ Family = 'unknown'; Short = '未知'; Desc = '编码待确认' } }
    $v = $vcodec.ToLowerInvariant()
    if ($v -like 'avc1*' -or $v -like 'h264*')                              { return @{ Family = 'H264'; Short = 'H.264'; Desc = 'H.264 (兼容性最好，全设备/剪辑软件通吃)' } }
    if ($v -like 'hev1*' -or $v -like 'hvc1*' -or $v -like 'hevc*' -or $v -like 'h265*') { return @{ Family = 'H265'; Short = 'H.265'; Desc = 'H.265 (画质高、体积省一半，主流播放器支持)' } }
    if ($v -like 'av01*' -or $v -like 'av1*')                               { return @{ Family = 'AV1';  Short = 'AV1';   Desc = 'AV1 (最新编码、压缩率最高，适合新设备观看)' } }
    if ($v -like 'vp9*'  -or $v -like 'vp09*')                              { return @{ Family = 'VP9';  Short = 'VP9';   Desc = 'VP9 (YouTube常用高清编码，兼容性良好)' } }
    if ($v -like 'vp8*')                                                    { return @{ Family = 'VP8';  Short = 'VP8';   Desc = 'VP8 (旧版网页视频编码)' } }
    return @{ Family = $vcodec; Short = $vcodec; Desc = "$vcodec (其他视频编码)" }
}

function Get-AudioCodecInfo([string]$acodec, [string]$ext) {
    if ([string]::IsNullOrWhiteSpace($acodec) -or $acodec -eq 'none') { return @{ Short = '无音频'; Desc = '纯视频流' } }
    if ($acodec -eq 'unknown') { return @{ Short = '未知'; Desc = '编码待确认' } }
    $a = $acodec.ToLowerInvariant()
    if ($a -like 'flac*')                              { return @{ Short = 'FLAC';   Desc = 'FLAC 无损音质 (收藏首选)' } }
    if ($a -like 'ec-3*' -or $a -like 'ac-3*' -or $a -like 'eac3*') { return @{ Short = 'Dolby';  Desc = '杜比全景声 / 多声道环绕音' } }
    if ($a -like 'opus*')                              { return @{ Short = 'Opus';   Desc = 'Opus 高效高音质 (YouTube 推荐音轨)' } }
    if ($a -like 'mp4a.40.2*')                         { return @{ Short = 'AAC-LC'; Desc = 'AAC 标准音质 (MP4 最兼容)' } }
    if ($a -like 'mp4a.40.5*')                         { return @{ Short = 'HE-AAC'; Desc = 'HE-AAC 低码率省流量音质' } }
    if ($a -like 'mp4a*' -or $a -like 'aac*')          { return @{ Short = 'AAC';    Desc = 'AAC 音频 (通用兼容)' } }
    return @{ Short = $acodec; Desc = "$acodec ($ext)" }
}

function Get-ResolutionLabel($width, $height) {
    if (-not $width -or -not $height) { return @{ Rank = 0; Label = '未知分辨率'; Detail = '未知' } }
    $w = [int]$width; $h = [int]$height
    $shortSide = [Math]::Min($w, $h)
    $longSide  = [Math]::Max($w, $h)
    $orient = if ($h -gt $w) { ' 竖屏' } elseif (($w / [double]$h) -ge 2.05) { ' 超宽屏' } else { '' }

    if     ($shortSide -ge 4300 -or $longSide -ge 7600) { $rank = 4320; $tier = '8K 超高清' }
    elseif ($shortSide -ge 2100 -or $longSide -ge 3800) { $rank = 2160; $tier = '4K 超清' }
    elseif ($shortSide -ge 1400 -or $longSide -ge 2500) { $rank = 1440; $tier = '2K 高清' }
    elseif ($shortSide -ge 1050 -or $longSide -ge 1900) { $rank = 1080; $tier = '1080P 全高清' }
    elseif ($shortSide -ge 700  -or $longSide -ge 1260) { $rank = 720;  $tier = '720P 高清' }
    elseif ($shortSide -ge 460  -or $longSide -ge 840)  { $rank = 480;  $tier = '480P 清晰' }
    elseif ($shortSide -ge 340  -or $longSide -ge 620)  { $rank = 360;  $tier = '360P 流畅' }
    else                                                { $rank = $shortSide; $tier = "${shortSide}P" }

    return @{ Rank = $rank; Label = "${tier}${orient}"; Detail = "${w}x${h}" }
}

function Parse-MediaFormats($infoJson) {
    $videoItems = [System.Collections.Generic.List[object]]::new()
    $audioItems = [System.Collections.Generic.List[object]]::new()

    foreach ($f in $infoJson.formats) {
        $ext    = [string]$f.ext
        $vcodec = if ($f.vcodec) { [string]$f.vcodec } else { 'unknown' }
        $acodec = if ($f.acodec) { [string]$f.acodec } else { 'unknown' }
        # yt-dlp direct links can omit both codecs. Only 'none' rules out a stream.
        if ($ext -in @('mhtml','jpg','jpeg','png','webp','gif','vtt','srt')) { continue }
        if ($vcodec -eq 'unknown' -and $ext -in @('mp3','m4a','aac','flac','opus','ogg','wav','weba')) { $vcodec = 'none' }
        if ($vcodec -eq 'none' -and $acodec -eq 'none') { continue }

        $sizeBytes = if ($f.filesize) { [double]$f.filesize } elseif ($f.filesize_approx) { [double]$f.filesize_approx } else { 0 }
        $vbr = if ($f.vbr) { [double]$f.vbr } elseif ($f.tbr -and $acodec -eq 'none') { [double]$f.tbr } else { 0 }
        $abr = if ($f.abr) { [double]$f.abr } elseif ($f.tbr -and $vcodec -eq 'none') { [double]$f.tbr } else { 0 }
        $tbr = if ($f.tbr) { [double]$f.tbr } else { $vbr + $abr }
        $fps = if ($f.fps) { [int][Math]::Round([double]$f.fps) } else { 0 }
        $proto = if ($f.protocol) { ([string]$f.protocol).ToLowerInvariant() } else { '' }
        $isHls = ($proto -like 'm3u8*')

        if ($vcodec -ne 'none') {
            $res = Get-ResolutionLabel $f.width $f.height
            $vc  = Get-VideoCodecInfo $vcodec
            $hasAudio = ($acodec -ne 'none')
            $desc = if ($acodec -eq 'unknown') { "$($vc.Desc) [音轨待确认]" } elseif ($hasAudio) { "$($vc.Desc) [已含音频]" } else { $vc.Desc }
            if ($isHls) { $desc = "$desc [HLS分片·较慢]" }
            $videoItems.Add([PSCustomObject]@{
                FormatId     = [string]$f.format_id
                Ext          = $ext
                Protocol     = $proto
                IsHls        = $isHls
                QualityRank  = $res.Rank
                ResLabel     = $res.Label
                ResDetail    = $res.Detail
                Fps          = $fps
                CodecFamily  = $vc.Family
                CodecShort   = $vc.Short
                CodecRaw     = $vcodec
                CodecDesc    = $desc
                BitrateKbps  = [int][Math]::Round($tbr)
                BitrateText  = if ($tbr -gt 0) { "$([int][Math]::Round($tbr))k" } else { '-' }
                SizeBytes    = $sizeBytes
                SizeText     = if ($isHls -and $sizeBytes -gt 0) { "约 $(Format-FileSize $sizeBytes)" } else { Format-FileSize $sizeBytes }
                HasAudio     = $hasAudio
                TierTag      = ''
                DynamicRange = if ($f.dynamic_range -and $f.dynamic_range -ne 'SDR') { [string]$f.dynamic_range } else { '' }
            })
        } elseif ($acodec -ne 'none') {
            $ac = Get-AudioCodecInfo $acodec $ext
            $aDesc = if ($isHls) { "$($ac.Desc) [HLS分片·较慢]" } else { $ac.Desc }
            $aBrVal = [int][Math]::Round($(if ($abr -gt 0) { $abr } else { $tbr }))
            $audioItems.Add([PSCustomObject]@{
                FormatId    = [string]$f.format_id
                Ext         = $ext
                Protocol    = $proto
                IsHls       = $isHls
                CodecShort  = $ac.Short
                CodecRaw    = $acodec
                CodecDesc   = $aDesc
                BitrateKbps = $aBrVal
                BitrateText = if ($aBrVal -gt 0) { "${aBrVal}k" } else { '-' }
                SizeBytes   = $sizeBytes
                SizeText    = Format-FileSize $sizeBytes
                Lang        = if ($f.language) { [string]$f.language } else { '' }
            })
        }
    }

    # With muxed-only formats an empty audio grid would silently select video-only.
    if (-not $audioItems.Count) {
        $mux = $videoItems | Where-Object HasAudio | Sort-Object QualityRank,BitrateKbps -Descending | Select-Object -First 1
        if ($mux) {
            $audioItems.Add([PSCustomObject]@{
                FormatId = $mux.FormatId; Ext = $mux.Ext; IsHls = $mux.IsHls
                CodecShort = '内嵌'; CodecDesc = '保留视频内嵌音轨（如有）'; CodecRaw = 'embedded'
                BitrateKbps = 0; BitrateText = '-'; SizeBytes = 0; SizeText = '-'; Lang = ''
            })
        }
    }

    # Only compare non-HLS direct streams when assigning [高码率] badge (YouTube m3u8 reports inflated peak bandwidth!)
    foreach ($g in ($videoItems | Where-Object { -not $_.IsHls } | Group-Object { "$($_.QualityRank)|$($_.CodecFamily)" })) {
        if ($g.Count -ge 2) {
            $sorted = $g.Group | Sort-Object BitrateKbps -Descending
            if ($sorted[1].BitrateKbps -gt 0 -and ($sorted[0].BitrateKbps / $sorted[1].BitrateKbps) -ge 1.35) {
                $sorted[0].TierTag = '高码率'
            }
        }
    }
    foreach ($v in $videoItems) {
        $tags = [System.Collections.Generic.List[string]]::new()
        if ($v.TierTag)      { $tags.Add($v.TierTag) }
        if ($v.DynamicRange) { $tags.Add($v.DynamicRange) }
        if ($v.Fps -ge 50)   { $tags.Add("$($v.Fps)帧") }
        $tagStr = if ($tags.Count -gt 0) { " [$($tags -join '/')]" } else { '' }
        $v | Add-Member -NotePropertyName 'DisplayQuality' -NotePropertyValue "$($v.ResLabel)$tagStr ($($v.ResDetail)$(if ($v.Fps) { " $($v.Fps)fps" }))" -Force
    }

    $codecRank = @{ 'H264' = 3; 'H265' = 2; 'VP9' = 2; 'AV1' = 1 }
    # Prefer direct HTTPS streams over segmented HLS (m3u8) at the same resolution so downloads run at full line speed
    $sortedVideos = @($videoItems | Sort-Object `
        @{ Expression = { $_.QualityRank }; Descending = $true }, `
        @{ Expression = { if ($_.IsHls) { 0 } else { 1 } }; Descending = $true }, `
        @{ Expression = { if ($_.TierTag) { 1 } else { 0 } }; Descending = $true }, `
        @{ Expression = { $_.BitrateKbps }; Descending = $true }, `
        @{ Expression = { if ($codecRank.ContainsKey($_.CodecFamily)) { $codecRank[$_.CodecFamily] } else { 0 } }; Descending = $true })

    $sortedAudios = @($audioItems | Sort-Object `
        @{ Expression = { if ($_.IsHls) { 0 } else { 1 } }; Descending = $true }, `
        @{ Expression = { if ($_.CodecShort -eq 'FLAC') { 3 } elseif ($_.CodecShort -eq 'Dolby') { 2 } else { 1 } }; Descending = $true }, `
        @{ Expression = { $_.BitrateKbps }; Descending = $true }, `
        @{ Expression = { $_.SizeBytes }; Descending = $true })

    return [PSCustomObject]@{
        Title          = [string]$infoJson.title
        Uploader       = [string]$infoJson.uploader
        Duration       = Format-Duration $infoJson.duration
        MaxQualityRank = if ($sortedVideos.Count -gt 0) { $sortedVideos[0].QualityRank } else { 0 }
        Videos         = $sortedVideos
        Audios         = $sortedAudios
    }
}

# ============================================================================
# 7. Shared WinForms UI Helpers & Visual Pickers
# ============================================================================
$script:DpiScale = 1.0

function Initialize-WinForms {
    Add-Type -AssemblyName System.Windows.Forms
    Add-Type -AssemblyName System.Drawing
    [System.Windows.Forms.Application]::EnableVisualStyles()
    try {
        if (-not ([System.Management.Automation.PSTypeName]'Win32DpiHelper').Type) {
            Add-Type -TypeDefinition 'using System.Runtime.InteropServices; public static class Win32DpiHelper { [DllImport("user32.dll")] public static extern bool SetProcessDPIAware(); }'
        }
        [void][Win32DpiHelper]::SetProcessDPIAware()
    } catch {}
    try {
        $g = [System.Drawing.Graphics]::FromHwnd([IntPtr]::Zero)
        $script:DpiScale = [Math]::Max(1.0, ($g.DpiX / 96.0))
        $g.Dispose()
    } catch {
        $script:DpiScale = 1.0
    }
}

function Scale-Px([int]$px) {
    return [int][Math]::Round($px * $script:DpiScale)
}

function New-StyledForm([string]$title, [int]$width, [int]$height, [int]$minW, [int]$minH) {
    $wa = [System.Windows.Forms.Screen]::PrimaryScreen.WorkingArea
    $w  = [Math]::Min((Scale-Px $width),  [int]([Math]::Floor($wa.Width  * 0.92)))
    $h  = [Math]::Min((Scale-Px $height), [int]([Math]::Floor($wa.Height * 0.90)))
    $mw = [Math]::Min((Scale-Px $minW),   $w)
    $mh = [Math]::Min((Scale-Px $minH),   $h)

    $form = New-Object System.Windows.Forms.Form
    $form.Text = $title
    $form.Size = New-Object System.Drawing.Size($w, $h)
    $form.MinimumSize = New-Object System.Drawing.Size($mw, $mh)
    $form.StartPosition = 'CenterScreen'
    $form.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9.5)
    $form.BackColor = [System.Drawing.Color]::FromArgb(248, 249, 251)
    if (Test-Path -LiteralPath $IconFile) {
        try { $form.Icon = New-Object System.Drawing.Icon($IconFile) } catch {}
    }
    $form.TopMost = $true
    $form.Add_Shown({ $form.TopMost = $false; $form.Activate() })
    return $form
}

function New-StyledGrid($columnsSpec) {
    $grid = New-Object System.Windows.Forms.DataGridView
    $grid.Dock = 'Fill'
    $grid.AllowUserToAddRows = $false
    $grid.AllowUserToDeleteRows = $false
    $grid.AllowUserToResizeRows = $false
    $grid.RowHeadersVisible = $false
    $grid.SelectionMode = 'FullRowSelect'
    $grid.MultiSelect = $false
    $grid.BackgroundColor = [System.Drawing.Color]::White
    $grid.BorderStyle = 'FixedSingle'
    $grid.GridColor = [System.Drawing.Color]::FromArgb(230, 234, 240)
    $grid.AlternatingRowsDefaultCellStyle.BackColor = [System.Drawing.Color]::FromArgb(247, 250, 253)
    $grid.DefaultCellStyle.SelectionBackColor = [System.Drawing.Color]::FromArgb(214, 234, 255)
    $grid.DefaultCellStyle.SelectionForeColor = [System.Drawing.Color]::FromArgb(20, 35, 55)
    $grid.DefaultCellStyle.Padding = New-Object System.Windows.Forms.Padding((Scale-Px 4), (Scale-Px 2), (Scale-Px 4), (Scale-Px 2))
    $grid.RowTemplate.Height = Scale-Px 30
    $grid.ColumnHeadersHeight = Scale-Px 34
    $grid.ColumnHeadersHeightSizeMode = 'DisableResizing'
    $grid.EnableHeadersVisualStyles = $false
    $grid.ColumnHeadersDefaultCellStyle.BackColor = [System.Drawing.Color]::FromArgb(236, 242, 248)
    $grid.ColumnHeadersDefaultCellStyle.ForeColor = [System.Drawing.Color]::FromArgb(30, 45, 65)
    $grid.ColumnHeadersDefaultCellStyle.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9.5, [System.Drawing.FontStyle]::Bold)
    $grid.AutoSizeColumnsMode = 'Fill'

    $colChk = New-Object System.Windows.Forms.DataGridViewCheckBoxColumn
    $colChk.HeaderText = '选'
    $colChk.AutoSizeMode = 'None'
    $colChk.Width = Scale-Px 42
    $colChk.MinimumWidth = Scale-Px 38
    $colChk.Resizable = 'False'
    $colChk.ReadOnly = $false
    [void]$grid.Columns.Add($colChk)

    foreach ($def in $columnsSpec) {
        $c = New-Object System.Windows.Forms.DataGridViewTextBoxColumn
        $c.Name = $def.Name; $c.HeaderText = $def.Header
        $c.ReadOnly = $true; $c.SortMode = 'NotSortable'
        if ($def.Fit) {
            $c.AutoSizeMode = 'AllCells'
            $c.MinimumWidth = Scale-Px $(if ($def.MinW) { $def.MinW } else { 64 })
        } else {
            $c.AutoSizeMode = 'Fill'
            $c.FillWeight = $def.Weight
        }
        [void]$grid.Columns.Add($c)
    }
    return $grid
}

function Bind-GridCheckboxToggle($grid, [scriptblock]$onChanged) {
    $grid.Add_CellClick({
        param($sender, $e)
        if ($e.RowIndex -lt 0 -or $e.ColumnIndex -eq 0) { return }
        $cell = $sender.Rows[$e.RowIndex].Cells[0]
        $cell.Value = -not ([bool]$cell.Value)
        $sender.EndEdit() | Out-Null
        & $onChanged
    }.GetNewClosure())
    $grid.Add_CurrentCellDirtyStateChanged({
        param($sender, $e)
        if ($sender.IsCurrentCellDirty) {
            $sender.CommitEdit([System.Windows.Forms.DataGridViewDataErrorContexts]::Commit) | Out-Null
            & $onChanged
        }
    }.GetNewClosure())
}

# ============================================================================
# 7B. Subtitle Parser, Bilingual ASS Builder & Unified Download Studio GUI
# ============================================================================
function Get-SubtitleLangLabel([string]$code, [string]$rawName) {
    $map = @{
        'zh-hans' = '简体中文'; 'zh-cn' = '简体中文'; 'zh' = '简体中文'; 'ai-zh' = '中文 (AI)'
        'zh-hant' = '繁体中文'; 'zh-tw' = '繁体中文 (台湾)'; 'zh-hk' = '繁体中文 (香港)'
        'en' = '英语'; 'en-us' = '英语 (美式)'; 'en-gb' = '英语 (英式)'; 'en-orig' = '英语 (原声)'; 'ai-en' = '英语 (AI)'
        'ja' = '日语'; 'ja-jp' = '日语'; 'ai-ja' = '日语 (AI)'
        'ko' = '韩语'; 'ko-kr' = '韩语'; 'ai-ko' = '韩语 (AI)'
        'fr' = '法语'; 'ai-fr' = '法语 (AI)'
        'de' = '德语'; 'ai-de' = '德语 (AI)'
        'es' = '西班牙语'; 'ai-es' = '西班牙语 (AI)'
        'ru' = '俄语'; 'ai-ru' = '俄语 (AI)'
        'pt' = '葡萄牙语'; 'ai-pt' = '葡萄牙语 (AI)'
        'it' = '意大利语'; 'ai-it' = '意大利语 (AI)'
        'ar' = '阿拉伯语'; 'ai-ar' = '阿拉伯语 (AI)'
        'th' = '泰语'; 'ai-th' = '泰语 (AI)'
        'id' = '印尼语'; 'ai-id' = '印尼语 (AI)'
        'vi' = '越南语'; 'ai-vi' = '越南语 (AI)'
    }
    $lc = $code.ToLowerInvariant()
    if ($map.ContainsKey($lc)) { return $map[$lc] }
    if (-not [string]::IsNullOrWhiteSpace($rawName)) { return $rawName }
    return $code
}

function Get-SubtitleLangPriority([string]$code, [string]$source) {
    $lc = $code.ToLowerInvariant()
    $base = if     ($lc -in @('zh-hans', 'zh-cn', 'zh'))                           { 10 }
            elseif ($lc -like 'zh-hans*' -or $lc -like 'zh-cn*')                   { 12 }
            elseif ($lc -eq 'ai-zh')                                               { 16 }
            elseif ($lc -in @('zh-hant', 'zh-tw', 'zh-hk') -or $lc -like 'zh*')    { 20 }
            elseif ($lc -in @('en', 'en-orig', 'en-us', 'en-gb'))                  { 30 }
            elseif ($lc -like 'en*')                                               { 33 }
            elseif ($lc -eq 'ai-en')                                               { 36 }
            elseif ($lc -in @('ja', 'ja-jp') -or $lc -like 'ja*')                  { 40 }
            elseif ($lc -eq 'ai-ja')                                               { 46 }
            elseif ($lc -in @('ko', 'ko-kr') -or $lc -like 'ko*')                  { 50 }
            elseif ($lc -eq 'ai-ko')                                               { 56 }
            elseif ($lc -match '^(ai-)?(fr|de|es|ru|pt|it)\b')                     { 70 }
            else                                                                   { 100 }
    if ($source -eq 'auto') { $base += 500 }
    return $base
}

function Get-AvailableSubtitleTracks($infoJson) {
    $tracks = [System.Collections.Generic.List[object]]::new()
    foreach ($pair in @(@{ Dict = $infoJson.subtitles; Source = 'official'; Tag = '官方/人工' }, @{ Dict = $infoJson.automatic_captions; Source = 'auto'; Tag = '自动/机翻' })) {
        if (-not $pair.Dict) { continue }
        foreach ($prop in $pair.Dict.PSObject.Properties) {
            $code = [string]$prop.Name
            if ($code -ieq 'danmaku' -or $code -ieq 'live_chat') { continue }
            $fmts = @($prop.Value)
            $exts = @($fmts | ForEach-Object { [string]$_.ext } | Where-Object { $_ })
            if ($exts.Count -gt 0 -and @($exts | Where-Object { $_ -notin @('xml', 'live_chat') }).Count -eq 0) { continue }
            $rawName = ''
            foreach ($f in $fmts) { if ($f.name) { $rawName = [string]$f.name; break } }
            $label = Get-SubtitleLangLabel $code $rawName
            $tag   = if ($pair.Source -eq 'official' -and $code -like 'ai-*') { '平台AI' } else { $pair.Tag }
            $prio  = Get-SubtitleLangPriority $code $pair.Source
            $tracks.Add([PSCustomObject]@{
                Code        = $code
                Source      = $pair.Source
                SourceTag   = $tag
                LangLabel   = $label
                Priority    = $prio
                DisplayText = "$label [$tag] ($code)"
            })
        }
    }
    return @($tracks | Sort-Object Priority, Code)
}

function Test-HasDualNvenc {
    return (@(Get-AvailableEncoders | Where-Object { $_.Id -eq 'hevc_nvenc_dual' }).Count -gt 0)
}

function Test-SupportsDualSegmentBurn($encObj) {
    if ($null -eq $encObj) { return $false }
    return ((Test-HasDualNvenc) -and ($encObj.Id -in @('hevc_nvenc_dual', 'h264_nvenc')))
}

function Get-AvailableEncoders {
    if ($null -ne $script:AvailableEncoders) { return $script:AvailableEncoders }
    $list = [System.Collections.Generic.List[object]]::new()

    if (Test-Path -LiteralPath $FfmpegExe) {
        $probeBase = @('-hide_banner', '-loglevel', 'error', '-f', 'lavfi', '-i', 'color=c=black:s=256x256:d=0.1', '-frames:v', '2')

        # 1. NVIDIA NVENC (probe Dual-NVENC HEVC -> Single-NVENC HEVC -> H.264 NVENC)
        $hasNvenc = $false; $hasDualHevc = $false
        & $FfmpegExe @($probeBase + @('-c:v','hevc_nvenc','-preset','p2','-split_encode_mode','forced','-rc','vbr','-cq','23','-b:v','0','-pix_fmt','yuv420p','-f','null','-')) 2>$null | Out-Null
        if ($LASTEXITCODE -eq 0) {
            $hasNvenc = $true; $hasDualHevc = $true
            $list.Add([PSCustomObject]@{ Id = 'hevc_nvenc_dual'; IsGpu = $true; Label = '极速双芯 GPU：NVIDIA HEVC 双引擎（H.265，最快且省体积）'; Short = '双NVENC' })
        }
        if (-not $hasDualHevc) {
            & $FfmpegExe @($probeBase + @('-c:v','hevc_nvenc','-preset','p2','-rc','vbr','-cq','23','-b:v','0','-pix_fmt','yuv420p','-f','null','-')) 2>$null | Out-Null
            if ($LASTEXITCODE -eq 0) {
                $hasNvenc = $true
                $list.Add([PSCustomObject]@{ Id = 'hevc_nvenc'; IsGpu = $true; Label = '省空间 GPU：NVIDIA HEVC (H.265 高画质小体积)'; Short = 'NVENC' })
            }
        }
        & $FfmpegExe @($probeBase + @('-c:v','h264_nvenc','-preset','p2','-rc','vbr','-cq','21','-b:v','0','-pix_fmt','yuv420p','-f','null','-')) 2>$null | Out-Null
        if ($LASTEXITCODE -eq 0) {
            $hasNvenc = $true
            $list.Add([PSCustomObject]@{ Id = 'h264_nvenc'; IsGpu = $true; Label = '高兼容 GPU：NVIDIA H.264 极速档（全设备/老剪辑软件通吃）'; Short = 'NVENC' })
        }

        # 2. Intel QSV / AMD AMF (probe if no NVIDIA discrete GPU present)
        if (-not $hasNvenc) {
            & $FfmpegExe @($probeBase + @('-c:v','hevc_qsv','-global_quality','23','-pix_fmt','nv12','-f','null','-')) 2>$null | Out-Null
            if ($LASTEXITCODE -eq 0) {
                $list.Add([PSCustomObject]@{ Id = 'hevc_qsv'; IsGpu = $true; Label = 'GPU 加速：Intel QSV HEVC 核显编码 (H.265 省体积)'; Short = 'QSV' })
            }
            & $FfmpegExe @($probeBase + @('-c:v','h264_qsv','-global_quality','21','-pix_fmt','nv12','-f','null','-')) 2>$null | Out-Null
            if ($LASTEXITCODE -eq 0) {
                $list.Add([PSCustomObject]@{ Id = 'h264_qsv'; IsGpu = $true; Label = 'GPU 加速：Intel QSV H.264 核显编码 (高兼容)'; Short = 'QSV' })
            }
            & $FfmpegExe @($probeBase + @('-c:v','hevc_amf','-quality','balanced','-rc','cqp','-qp_i','23','-qp_p','23','-pix_fmt','yuv420p','-f','null','-')) 2>$null | Out-Null
            if ($LASTEXITCODE -eq 0) {
                $list.Add([PSCustomObject]@{ Id = 'hevc_amf'; IsGpu = $true; Label = 'GPU 加速：AMD AMF HEVC (H.265 省体积)'; Short = 'AMF' })
            }
            & $FfmpegExe @($probeBase + @('-c:v','h264_amf','-quality','balanced','-rc','cqp','-qp_i','21','-qp_p','21','-pix_fmt','yuv420p','-f','null','-')) 2>$null | Out-Null
            if ($LASTEXITCODE -eq 0) {
                $list.Add([PSCustomObject]@{ Id = 'h264_amf'; IsGpu = $true; Label = 'GPU 加速：AMD AMF H.264 (高兼容)'; Short = 'AMF' })
            }
        }
    }

    $list.Add([PSCustomObject]@{ Id = 'libx264'; IsGpu = $false; Label = 'CPU 软件压制（libx264，全电脑通用/最稳兜底）'; Short = 'CPU' })
    $script:AvailableEncoders = @($list)
    return $script:AvailableEncoders
}

function Get-EncoderFfmpegArgs([string]$encoderId, [int]$qualityTier, [switch]$SingleEngineWorker) {
    switch ($encoderId) {
        'hevc_nvenc_dual' {
            $cq = @(23, 19, 27)[$qualityTier]
            $splitMode = if ($SingleEngineWorker) { 'disabled' } else { 'forced' }
            if ($qualityTier -eq 1) {
                return @('-c:v', 'hevc_nvenc', '-preset', 'p5', '-tune', 'hq', '-split_encode_mode', $splitMode, '-rc', 'vbr', '-cq', "$cq", '-b:v', '0', '-tag:v', 'hvc1', '-pix_fmt', 'yuv420p')
            }
            return @('-c:v', 'hevc_nvenc', '-preset', 'p2', '-split_encode_mode', $splitMode, '-rc', 'vbr', '-cq', "$cq", '-b:v', '0', '-tag:v', 'hvc1', '-pix_fmt', 'yuv420p')
        }
        'hevc_nvenc' {
            $cq = @(23, 19, 27)[$qualityTier]
            if ($qualityTier -eq 1) {
                return @('-c:v', 'hevc_nvenc', '-preset', 'p5', '-tune', 'hq', '-rc', 'vbr', '-cq', "$cq", '-b:v', '0', '-tag:v', 'hvc1', '-pix_fmt', 'yuv420p')
            }
            return @('-c:v', 'hevc_nvenc', '-preset', 'p2', '-rc', 'vbr', '-cq', "$cq", '-b:v', '0', '-tag:v', 'hvc1', '-pix_fmt', 'yuv420p')
        }
        'h264_nvenc' {
            $cq = @(21, 17, 25)[$qualityTier]
            if ($qualityTier -eq 1) {
                return @('-c:v', 'h264_nvenc', '-preset', 'p5', '-tune', 'hq', '-rc', 'vbr', '-cq', "$cq", '-b:v', '0', '-pix_fmt', 'yuv420p')
            }
            return @('-c:v', 'h264_nvenc', '-preset', 'p2', '-rc', 'vbr', '-cq', "$cq", '-b:v', '0', '-pix_fmt', 'yuv420p')
        }
        'hevc_qsv' {
            $q = @(23, 19, 27)[$qualityTier]
            return @('-c:v', 'hevc_qsv', '-preset', 'medium', '-global_quality', "$q", '-tag:v', 'hvc1', '-pix_fmt', 'nv12')
        }
        'h264_qsv' {
            $q = @(21, 17, 25)[$qualityTier]
            return @('-c:v', 'h264_qsv', '-preset', 'medium', '-global_quality', "$q", '-pix_fmt', 'nv12')
        }
        'hevc_amf' {
            $q = @(23, 19, 27)[$qualityTier]; $qual = @('balanced', 'quality', 'speed')[$qualityTier]
            return @('-c:v', 'hevc_amf', '-quality', $qual, '-rc', 'cqp', '-qp_i', "$q", '-qp_p', "$q", '-tag:v', 'hvc1', '-pix_fmt', 'yuv420p')
        }
        'h264_amf' {
            $q = @(21, 17, 25)[$qualityTier]; $qual = @('balanced', 'quality', 'speed')[$qualityTier]
            return @('-c:v', 'h264_amf', '-quality', $qual, '-rc', 'cqp', '-qp_i', "$q", '-qp_p', "$q", '-pix_fmt', 'yuv420p')
        }
        default {
            $crf = @(19, 16, 23)[$qualityTier]; $preset = @('fast', 'medium', 'veryfast')[$qualityTier]
            return @('-c:v', 'libx264', '-preset', $preset, '-crf', "$crf", '-pix_fmt', 'yuv420p')
        }
    }
}

function Show-DownloadStudioGui($parsed, $tracks, $entries, [string]$playlistTitle, [string]$site, $state) {
    Initialize-WinForms
    $encoders  = @(Get-AvailableEncoders)
    $isMultiP  = ($entries -and $entries.Count -gt 1)
    $epTotal   = if ($isMultiP) { $entries.Count } else { 1 }
    $hasSubs   = ($tracks -and $tracks.Count -gt 0)
    $offCnt    = @($tracks | Where-Object { $_.Source -eq 'official' }).Count
    $autoCnt   = @($tracks | Where-Object { $_.Source -eq 'auto' }).Count

    $form = New-StyledForm "下载工作台 - $site" 1180 820 960 680

    $root = New-Object System.Windows.Forms.TableLayoutPanel
    $root.Dock = 'Fill'; $root.Padding = New-Object System.Windows.Forms.Padding((Scale-Px 14), (Scale-Px 12), (Scale-Px 14), (Scale-Px 12))
    $root.ColumnCount = 1; $root.RowCount = 3
    [void]$root.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 100)))
    [void]$root.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::AutoSize)))
    [void]$root.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Percent, 100)))
    [void]$root.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::AutoSize)))
    $form.Controls.Add($root)

    # ---- Top Header Banner ----
    $hdr = New-Object System.Windows.Forms.FlowLayoutPanel
    $hdr.Dock = 'Fill'; $hdr.FlowDirection = 'TopDown'; $hdr.AutoSize = $true; $hdr.Margin = New-Object System.Windows.Forms.Padding(0, 0, 0, (Scale-Px 8))

    $lblTitle = New-Object System.Windows.Forms.Label
    $lblTitle.AutoSize = $true; $lblTitle.MaximumSize = New-Object System.Drawing.Size(($form.ClientSize.Width - (Scale-Px 48)), 0)
    $lblTitle.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 10.5, [System.Drawing.FontStyle]::Bold)
    $lblTitle.ForeColor = [System.Drawing.Color]::FromArgb(25, 35, 50)
    $displayTitle = if ($isMultiP -and -not [string]::IsNullOrWhiteSpace($playlistTitle)) { $playlistTitle } else { $parsed.Title }
    $meta = @()
    if ($isMultiP)        { $meta += "共 $epTotal P / 集" }
    if ($parsed.Uploader) { $meta += "作者: $($parsed.Uploader)" }
    if ($parsed.Duration) { $meta += "时长: $($parsed.Duration)" }
    $lblTitle.Text = "$displayTitle$(if ($meta.Count -gt 0) { "   ($($meta -join ' | '))" })"
    $hdr.Controls.Add($lblTitle)

    if ($site -eq 'Bilibili' -and $script:BiliAccount) {
        $lblAuth = New-Object System.Windows.Forms.Label
        $lblAuth.AutoSize = $true; $lblAuth.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 8.8)
        $extraNote = ''
        if ($parsed.MaxQualityRank -gt 0 -and $parsed.MaxQualityRank -le 720) {
            $extraNote = if ($script:BiliAccount.IsLogin -eq $true) { '  |  原片最高 720P' }
                         else { '  |  未登录（最高 720P，返回按 K 登录）' }
        }
        $lblAuth.Text = "B站账号：$($script:BiliAccount.ShortTag)$extraNote"
        $lblAuth.ForeColor = if ($script:BiliAccount.IsLogin -eq $false) { [System.Drawing.Color]::FromArgb(190, 40, 40) } else { [System.Drawing.Color]::FromArgb(85, 95, 110) }
        $hdr.Controls.Add($lblAuth)
    }
    $root.Controls.Add($hdr, 0, 0)

    # ---- Center 3-Tab Studio ----
    $tabs = New-Object System.Windows.Forms.TabControl
    $tabs.Dock = 'Fill'
    $tabs.Padding = New-Object System.Drawing.Point((Scale-Px 14), (Scale-Px 6))
    $tabs.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9.5)

    $tabFmt = New-Object System.Windows.Forms.TabPage
    $tabFmt.Text = "1. 画质 ($($parsed.Videos.Count) 视频 / $($parsed.Audios.Count) 音频)"
    $tabFmt.BackColor = [System.Drawing.Color]::FromArgb(248, 249, 251)

    $tabSub = New-Object System.Windows.Forms.TabPage
    $tabSub.Text = if ($hasSubs) { "2. 字幕 ($($tracks.Count))" } else { "2. 字幕 (无)" }
    $tabSub.BackColor = [System.Drawing.Color]::FromArgb(248, 249, 251)

    $tabEp = New-Object System.Windows.Forms.TabPage
    $tabEp.Text = if ($isMultiP) { "3. 选集 ($epTotal 集)" } else { "3. 选集" }
    $tabEp.BackColor = [System.Drawing.Color]::FromArgb(248, 249, 251)

    [void]$tabs.TabPages.Add($tabFmt)
    [void]$tabs.TabPages.Add($tabSub)
    [void]$tabs.TabPages.Add($tabEp)
    $root.Controls.Add($tabs, 0, 1)

    # ================= TAB 1: 画质与格式 =================
    $fmtLayout = New-Object System.Windows.Forms.TableLayoutPanel
    $fmtLayout.Dock = 'Fill'; $fmtLayout.Padding = New-Object System.Windows.Forms.Padding((Scale-Px 10), (Scale-Px 8), (Scale-Px 10), (Scale-Px 8))
    $fmtLayout.ColumnCount = 1; $fmtLayout.RowCount = 3
    [void]$fmtLayout.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 100)))
    foreach ($rs in @(@('Percent', 57), @('Percent', 43), @('AutoSize', 0))) {
        [void]$fmtLayout.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::$($rs[0]), $rs[1])))
    }
    $tabFmt.Controls.Add($fmtLayout)

    $grpVideo = New-Object System.Windows.Forms.GroupBox
    $grpVideo.Text = "视频"
    $grpVideo.Dock = 'Fill'; $grpVideo.Padding = New-Object System.Windows.Forms.Padding((Scale-Px 8), (Scale-Px 6), (Scale-Px 8), (Scale-Px 8))
    $grpVideo.ForeColor = [System.Drawing.Color]::FromArgb(30, 60, 110)

    $gridVideo = New-StyledGrid @(
        @{ Name = 'Quality'; Header = '画质'; Weight = 48 },
        @{ Name = 'Codec';   Header = '编码'; Weight = 52 },
        @{ Name = 'Size';    Header = '大小'; Fit = $true; MinW = 86 },
        @{ Name = 'Bitrate'; Header = '码率'; Fit = $true; MinW = 72 },
        @{ Name = 'Id';      Header = 'ID';   Fit = $true; MinW = 72 }
    )
    $defV = 0
    for ($i = 0; $i -lt $parsed.Videos.Count; $i++) { if ($parsed.Videos[$i].CodecFamily -eq 'H264') { $defV = $i; break } }
    for ($i = 0; $i -lt $parsed.Videos.Count; $i++) {
        $v = $parsed.Videos[$i]
        $br = if ($v.BitrateKbps -gt 0) { "$($v.BitrateKbps)k" } else { '-' }
        $ri = $gridVideo.Rows.Add(($i -eq $defV), $v.DisplayQuality, $v.CodecDesc, $v.SizeText, $br, $v.FormatId)
        $gridVideo.Rows[$ri].Tag = $v
        $gridVideo.Rows[$ri].Cells['Codec'].ToolTipText = "编码: $($v.CodecRaw) | 格式: $($v.Ext)"
    }
    $grpVideo.Controls.Add($gridVideo)
    $fmtLayout.Controls.Add($grpVideo, 0, 0)

    $grpAudio = New-Object System.Windows.Forms.GroupBox
    $grpAudio.Text = "音频"
    $grpAudio.Dock = 'Fill'; $grpAudio.Padding = New-Object System.Windows.Forms.Padding(8, 6, 8, 8)
    $grpAudio.ForeColor = [System.Drawing.Color]::FromArgb(30, 60, 110)

    $gridAudio = New-StyledGrid @(
        @{ Name = 'Codec';   Header = '音轨'; Weight = 100 },
        @{ Name = 'Ext';     Header = '格式'; Fit = $true; MinW = 64 },
        @{ Name = 'Size';    Header = '大小'; Fit = $true; MinW = 86 },
        @{ Name = 'Bitrate'; Header = '码率'; Fit = $true; MinW = 72 },
        @{ Name = 'Id';      Header = 'ID';   Fit = $true; MinW = 72 }
    )
    for ($i = 0; $i -lt $parsed.Audios.Count; $i++) {
        $a = $parsed.Audios[$i]
        $lbl = "$(if ($i -eq 0) { '[最高] ' })$($a.CodecDesc)$(if ($a.Lang) { " ($($a.Lang))" })"
        $br = if ($a.BitrateKbps -gt 0) { "$($a.BitrateKbps)k" } else { '-' }
        $ri = $gridAudio.Rows.Add(($i -eq 0), $lbl, $a.Ext, $a.SizeText, $br, $a.FormatId)
        $gridAudio.Rows[$ri].Tag = $a
        $gridAudio.Rows[$ri].Cells['Codec'].ToolTipText = "编码: $($a.CodecRaw) | 格式: $($a.Ext)"
    }
    $grpAudio.Controls.Add($gridAudio)
    $fmtLayout.Controls.Add($grpAudio, 0, 1)

    $fmtTools = New-Object System.Windows.Forms.FlowLayoutPanel; $fmtTools.Dock = 'Fill'; $fmtTools.AutoSize = $true; $fmtTools.Margin = New-Object System.Windows.Forms.Padding(0, (Scale-Px 6), 0, (Scale-Px 2))
    $bPad = New-Object System.Windows.Forms.Padding((Scale-Px 8), (Scale-Px 3), (Scale-Px 8), (Scale-Px 3))
    $btnH264  = New-Object System.Windows.Forms.Button; $btnH264.Text = '最佳 H.264'; $btnH264.AutoSize = $true; $btnH264.Padding = $bPad
    $btnH265  = New-Object System.Windows.Forms.Button; $btnH265.Text = '最佳 H.265/AV1'; $btnH265.AutoSize = $true; $btnH265.Padding = $bPad
    $btnVidOnly = New-Object System.Windows.Forms.Button; $btnVidOnly.Text = '只要画面'; $btnVidOnly.AutoSize = $true; $btnVidOnly.Padding = $bPad
    $btnAudio = New-Object System.Windows.Forms.Button; $btnAudio.Text = '只要声音'; $btnAudio.AutoSize = $true; $btnAudio.Padding = $bPad
    $btnClear = New-Object System.Windows.Forms.Button; $btnClear.Text = '清空'; $btnClear.AutoSize = $true; $btnClear.Padding = $bPad
    $chkAudioMp3 = New-Object System.Windows.Forms.CheckBox; $chkAudioMp3.Text = '只要声音时转 MP3'; $chkAudioMp3.AutoSize = $true; $chkAudioMp3.Margin = New-Object System.Windows.Forms.Padding((Scale-Px 14), (Scale-Px 6), 0, 0)
    $fmtTools.Controls.AddRange(@($btnH264, $btnH265, $btnVidOnly, $btnAudio, $btnClear, $chkAudioMp3))
    $fmtLayout.Controls.Add($fmtTools, 0, 2)

    # ================= TAB 2: 字幕 =================
    $tabSub.AutoScroll = $true
    $subLayout = New-Object System.Windows.Forms.TableLayoutPanel
    $subLayout.Dock = 'Top'; $subLayout.AutoSize = $true; $subLayout.Padding = New-Object System.Windows.Forms.Padding((Scale-Px 16), (Scale-Px 14), (Scale-Px 16), (Scale-Px 14))
    $subLayout.ColumnCount = 1; $subLayout.RowCount = 4
    [void]$subLayout.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 100)))
    for ($i = 0; $i -lt 4; $i++) {
        [void]$subLayout.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::AutoSize)))
    }
    $tabSub.Controls.Add($subLayout)

    $chkSubEnable = New-Object System.Windows.Forms.CheckBox
    $chkSubEnable.AutoSize = $true
    $chkSubEnable.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 10, [System.Drawing.FontStyle]::Bold)
    $chkSubEnable.ForeColor = if ($hasSubs) { [System.Drawing.Color]::FromArgb(20, 95, 180) } else { [System.Drawing.Color]::Gray }
    $chkSubEnable.Text = if ($hasSubs) { "加字幕（共 $($tracks.Count) 条：官方 $offCnt，自动 $autoCnt）" } else { "没有可用字幕" }
    $chkSubEnable.Enabled = $hasSubs
    $chkSubEnable.Margin = New-Object System.Windows.Forms.Padding(0, 0, 0, (Scale-Px 10))
    $subLayout.Controls.Add($chkSubEnable, 0, 0)

    $subQuickBar = New-Object System.Windows.Forms.FlowLayoutPanel; $subQuickBar.Dock = 'Fill'; $subQuickBar.AutoSize = $true; $subQuickBar.Margin = New-Object System.Windows.Forms.Padding(0, 0, 0, (Scale-Px 12))
    $lblSubQ = New-Object System.Windows.Forms.Label; $lblSubQ.Text = '快捷:'; $lblSubQ.AutoSize = $true; $lblSubQ.Margin = New-Object System.Windows.Forms.Padding(0, (Scale-Px 6), (Scale-Px 8), 0)
    $btnZhEn   = New-Object System.Windows.Forms.Button; $btnZhEn.Text = '中英双语'; $btnZhEn.AutoSize = $true; $btnZhEn.Padding = New-Object System.Windows.Forms.Padding((Scale-Px 8), (Scale-Px 3), (Scale-Px 8), (Scale-Px 3)); $btnZhEn.Enabled = $hasSubs
    $btnZhJa   = New-Object System.Windows.Forms.Button; $btnZhJa.Text = '中日双语'; $btnZhJa.AutoSize = $true; $btnZhJa.Padding = New-Object System.Windows.Forms.Padding((Scale-Px 8), (Scale-Px 3), (Scale-Px 8), (Scale-Px 3)); $btnZhJa.Enabled = $hasSubs
    $btnZhOnly = New-Object System.Windows.Forms.Button; $btnZhOnly.Text = '只加中文'; $btnZhOnly.AutoSize = $true; $btnZhOnly.Padding = New-Object System.Windows.Forms.Padding((Scale-Px 8), (Scale-Px 3), (Scale-Px 8), (Scale-Px 3)); $btnZhOnly.Enabled = $hasSubs
    $btnSubOff = New-Object System.Windows.Forms.Button; $btnSubOff.Text = '关闭'; $btnSubOff.AutoSize = $true; $btnSubOff.Padding = New-Object System.Windows.Forms.Padding((Scale-Px 8), (Scale-Px 3), (Scale-Px 8), (Scale-Px 3)); $btnSubOff.Enabled = $hasSubs
    $subQuickBar.Controls.AddRange(@($lblSubQ, $btnZhEn, $btnZhJa, $btnZhOnly, $btnSubOff))
    $lblSubNotice = New-Object System.Windows.Forms.Label; $lblSubNotice.AutoSize = $true; $lblSubNotice.Visible = $false
    $lblSubNotice.ForeColor = [System.Drawing.Color]::FromArgb(190, 40, 40); $lblSubNotice.Margin = New-Object System.Windows.Forms.Padding((Scale-Px 10), (Scale-Px 6), 0, 0)
    $subQuickBar.Controls.Add($lblSubNotice)
    $subLayout.Controls.Add($subQuickBar, 0, 1)

    $grpSub = New-Object System.Windows.Forms.GroupBox
    $grpSub.Text = '字幕设置'
    $grpSub.Dock = 'Fill'; $grpSub.AutoSize = $true; $grpSub.Padding = New-Object System.Windows.Forms.Padding((Scale-Px 14), (Scale-Px 10), (Scale-Px 14), (Scale-Px 12))
    $grpSub.ForeColor = [System.Drawing.Color]::FromArgb(30, 60, 110)

    $subTbl = New-Object System.Windows.Forms.TableLayoutPanel
    $subTbl.Dock = 'Fill'; $subTbl.AutoSize = $true; $subTbl.ColumnCount = 2; $subTbl.RowCount = 6
    [void]$subTbl.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::AutoSize)))
    [void]$subTbl.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 100)))
    for ($i = 0; $i -lt 6; $i++) { [void]$subTbl.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::AutoSize))) }

    function Add-SubRow($rowIdx, [string]$lblText, $ctrl) {
        $l = New-Object System.Windows.Forms.Label
        $l.Text = $lblText; $l.AutoSize = $true; $l.Anchor = 'Left'
        $l.Margin = New-Object System.Windows.Forms.Padding(0, (Scale-Px 8), (Scale-Px 14), (Scale-Px 8))
        $l.ForeColor = [System.Drawing.Color]::FromArgb(35, 45, 60)
        $ctrl.Dock = 'Fill'; $ctrl.Margin = New-Object System.Windows.Forms.Padding((Scale-Px 4), (Scale-Px 6), (Scale-Px 4), (Scale-Px 6))
        $subTbl.Controls.Add($l, 0, $rowIdx); $subTbl.Controls.Add($ctrl, 1, $rowIdx)
    }

    $cmbPri = New-Object System.Windows.Forms.ComboBox; $cmbPri.DropDownStyle = 'DropDownList'
    $cmbSec = New-Object System.Windows.Forms.ComboBox; $cmbSec.DropDownStyle = 'DropDownList'
    [void]$cmbSec.Items.Add('不加副字幕')
    if ($hasSubs) {
        foreach ($t in $tracks) { [void]$cmbPri.Items.Add($t.DisplayText); [void]$cmbSec.Items.Add($t.DisplayText) }
        # Default bilingual selection: Primary = Chinese, Secondary = English (or Japanese)
        $defPriIdx = -1; $bestPriSc = 9999
        for ($i = 0; $i -lt $tracks.Count; $i++) {
            $lc = ([string]$tracks[$i].Code).ToLowerInvariant(); $src = [string]$tracks[$i].Source
            if ($lc -notmatch '^(ai-)?zh($|-)') { continue }
            $sc = if ($src -ne 'auto') {
                if ($lc -in @('zh-hans','zh-cn','zh')) { 10 } elseif ($lc -like 'zh-hans*' -or $lc -like 'zh-cn*') { 12 } elseif ($lc -like 'ai-zh*') { 16 } else { 20 }
            } else {
                if ($lc -in @('zh-hans','zh-cn','zh')) { 30 } elseif ($lc -like 'zh-hans*' -or $lc -like 'zh-cn*') { 32 } else { 38 }
            }
            if ($sc -lt $bestPriSc) { $bestPriSc = $sc; $defPriIdx = $i }
        }
        if ($defPriIdx -lt 0) { $defPriIdx = 0 }
        $cmbPri.SelectedIndex = $defPriIdx

        $defSecCombo = 0; $bestSecSc = 9999
        $priLc = ([string]$tracks[$defPriIdx].Code).ToLowerInvariant()
        $priIsZh = ($priLc -match '^(ai-)?zh($|-)')
        for ($k = 0; $k -lt $tracks.Count; $k++) {
            if ($k -eq $defPriIdx) { continue }
            $lc = ([string]$tracks[$k].Code).ToLowerInvariant(); $src = [string]$tracks[$k].Source
            $isEn = ($lc -match '^(ai-)?en($|-)'); $isJa = ($lc -match '^(ai-)?(ja|jpn)($|-)')
            $sc = 9999
            if ($priIsZh) {
                if ($isEn)     { $sc = if ($src -ne 'auto') { if ($lc -in @('en','en-orig','en-us','en-gb')) { 10 } else { 14 } } elseif ($lc -eq 'en-orig') { 30 } elseif ($lc -in @('en','en-us','en-gb')) { 50 } else { 54 } }
                elseif ($isJa) { $sc = if ($src -ne 'auto') { if ($lc -in @('ja','ja-orig','ja-jp')) { 18 } else { 22 } } elseif ($lc -eq 'ja-orig') { 32 } elseif ($lc -in @('ja','ja-jp')) { 60 } else { 64 } }
            } elseif ($priLc -match '^(ai-)?en($|-)' -and $isJa) {
                $sc = if ($src -ne 'auto') { 10 } elseif ($lc -eq 'ja-orig') { 20 } else { 30 }
            } elseif ($priLc -match '^(ai-)?(ja|jpn)($|-)' -and $isEn) {
                $sc = if ($src -ne 'auto') { 10 } elseif ($lc -eq 'en-orig') { 20 } else { 30 }
            }
            if ($sc -lt $bestSecSc) { $bestSecSc = $sc; $defSecCombo = $k + 1 }
        }
        $cmbSec.SelectedIndex = $defSecCombo
    } else {
        [void]$cmbPri.Items.Add('无字幕')
        $cmbPri.SelectedIndex = 0
        $cmbSec.SelectedIndex = 0
    }

    $cmbBurnMode = New-Object System.Windows.Forms.ComboBox; $cmbBurnMode.DropDownStyle = 'DropDownList'
    $cmbBurnMode.Items.AddRange(@(
        '压进画面 MP4（直接显示）',
        '封装进 MKV（可开关）'
    ))
    $cmbBurnMode.SelectedIndex = 0

    $cmbFontSize = New-Object System.Windows.Forms.ComboBox; $cmbFontSize.DropDownStyle = 'DropDownList'
    $cmbFontSize.Items.AddRange(@('小', '标准', '大'))
    $cmbFontSize.SelectedIndex = 1

    $cmbCrf = New-Object System.Windows.Forms.ComboBox; $cmbCrf.DropDownStyle = 'DropDownList'
    $cmbCrf.Items.AddRange(@('均衡', '高画质', '省空间'))
    $cmbCrf.SelectedIndex = 0

    $cmbHwAccel = New-Object System.Windows.Forms.ComboBox; $cmbHwAccel.DropDownStyle = 'DropDownList'
    $defEncIdx = 0
    for ($i = 0; $i -lt $encoders.Count; $i++) {
        [void]$cmbHwAccel.Items.Add($encoders[$i].Label)
        if ($state -and $state.PreferredEncoder -and $encoders[$i].Id -eq $state.PreferredEncoder) { $defEncIdx = $i }
    }
    $cmbHwAccel.SelectedIndex = $defEncIdx

    Add-SubRow 0 '主字幕:' $cmbPri
    Add-SubRow 1 '副字幕:' $cmbSec
    Add-SubRow 2 '方式:' $cmbBurnMode
    Add-SubRow 3 '字号:' $cmbFontSize
    Add-SubRow 4 '画质:' $cmbCrf
    Add-SubRow 5 '编码器:' $cmbHwAccel
    $grpSub.Controls.Add($subTbl)
    $subLayout.Controls.Add($grpSub, 0, 2)

    $subChkPanel = New-Object System.Windows.Forms.FlowLayoutPanel; $subChkPanel.Dock = 'Fill'; $subChkPanel.AutoSize = $true; $subChkPanel.Margin = New-Object System.Windows.Forms.Padding(0, (Scale-Px 10), 0, (Scale-Px 6))
    $chkDelRaw   = New-Object System.Windows.Forms.CheckBox; $chkDelRaw.Text = '压完删原片'; $chkDelRaw.AutoSize = $true; $chkDelRaw.Checked = $true; $chkDelRaw.Margin = New-Object System.Windows.Forms.Padding((Scale-Px 4), (Scale-Px 3), (Scale-Px 18), (Scale-Px 3))
    $chkKeepAss  = New-Object System.Windows.Forms.CheckBox; $chkKeepAss.Text = '保留 .ass'; $chkKeepAss.AutoSize = $true; $chkKeepAss.Margin = New-Object System.Windows.Forms.Padding(0, (Scale-Px 3), (Scale-Px 18), (Scale-Px 3))
    $chkExtraSub = New-Object System.Windows.Forms.CheckBox; $chkExtraSub.Text = '同时下弹幕/全部字幕'; $chkExtraSub.AutoSize = $true; $chkExtraSub.Margin = New-Object System.Windows.Forms.Padding(0, (Scale-Px 3), 0, (Scale-Px 3))
    $subChkPanel.Controls.AddRange(@($chkDelRaw, $chkKeepAss, $chkExtraSub))
    $subLayout.Controls.Add($subChkPanel, 0, 3)

    # ================= TAB 3: 选集 =================
    $gridEp = $null
    $chkSubfolder = New-Object System.Windows.Forms.CheckBox
    $chkSubfolder.Text = '按合集建文件夹'
    $chkSubfolder.AutoSize = $true; $chkSubfolder.Checked = $true

    if ($isMultiP) {
        $epLayout = New-Object System.Windows.Forms.TableLayoutPanel
        $epLayout.Dock = 'Fill'; $epLayout.Padding = New-Object System.Windows.Forms.Padding(10, 8, 10, 8)
        $epLayout.ColumnCount = 1; $epLayout.RowCount = 3
        [void]$epLayout.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 100)))
        [void]$epLayout.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::AutoSize)))
        [void]$epLayout.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Percent, 100)))
        [void]$epLayout.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::AutoSize)))
        $tabEp.Controls.Add($epLayout)

        $epBar = New-Object System.Windows.Forms.FlowLayoutPanel; $epBar.Dock = 'Fill'; $epBar.AutoSize = $true; $epBar.Margin = New-Object System.Windows.Forms.Padding(0, 0, 0, (Scale-Px 6))
        $lblR = New-Object System.Windows.Forms.Label; $lblR.Text = '范围:'; $lblR.AutoSize = $true; $lblR.Margin = New-Object System.Windows.Forms.Padding(0, (Scale-Px 6), (Scale-Px 4), 0)
        $txtRange = New-Object System.Windows.Forms.TextBox; $txtRange.Width = Scale-Px 155; $txtRange.Margin = New-Object System.Windows.Forms.Padding(0, (Scale-Px 3), (Scale-Px 4), 0)
        $btnRange = New-Object System.Windows.Forms.Button; $btnRange.Text = '应用 (1-5,8)'; $btnRange.AutoSize = $true; $btnRange.Padding = $bPad
        $btnEpAll  = New-Object System.Windows.Forms.Button; $btnEpAll.Text = '全选'; $btnEpAll.AutoSize = $true; $btnEpAll.Padding = $bPad
        $btnEpNone = New-Object System.Windows.Forms.Button; $btnEpNone.Text = '全不选'; $btnEpNone.AutoSize = $true; $btnEpNone.Padding = $bPad
        $btnEpInv  = New-Object System.Windows.Forms.Button; $btnEpInv.Text = '反选'; $btnEpInv.AutoSize = $true; $btnEpInv.Padding = $bPad
        $lblFind = New-Object System.Windows.Forms.Label; $lblFind.Text = '  搜索:'; $lblFind.AutoSize = $true; $lblFind.Margin = New-Object System.Windows.Forms.Padding((Scale-Px 6), (Scale-Px 6), (Scale-Px 4), 0)
        $txtFind = New-Object System.Windows.Forms.TextBox; $txtFind.Width = Scale-Px 170; $txtFind.Margin = New-Object System.Windows.Forms.Padding(0, (Scale-Px 3), 0, 0)
        $epBar.Controls.AddRange(@($lblR, $txtRange, $btnRange, $btnEpAll, $btnEpNone, $btnEpInv, $lblFind, $txtFind))
        $lblEpNotice = New-Object System.Windows.Forms.Label; $lblEpNotice.AutoSize = $true; $lblEpNotice.Visible = $false
        $lblEpNotice.ForeColor = [System.Drawing.Color]::FromArgb(190, 40, 40); $lblEpNotice.Margin = New-Object System.Windows.Forms.Padding((Scale-Px 8), (Scale-Px 6), 0, 0)
        $epBar.Controls.Add($lblEpNotice)
        $epLayout.Controls.Add($epBar, 0, 0)

        $gridEp = New-StyledGrid @(
            @{ Name = 'PNum';     Header = '集数'; Fit = $true; MinW = 66 },
            @{ Name = 'EpTitle';  Header = '标题'; Weight = 100 },
            @{ Name = 'Duration'; Header = '时长'; Fit = $true; MinW = 76 }
        )
        for ($i = 0; $i -lt $epTotal; $i++) {
            $ep = $entries[$i]
            $idxNum = if ($ep.playlist_index) { [int]$ep.playlist_index } else { $i + 1 }
            $epTitle = if ($ep.title) { [string]$ep.title } else { "第 $idxNum 集" }
            $dur = if ($ep.duration) { Format-Duration $ep.duration } else { '-' }
            $ri = $gridEp.Rows.Add($true, "P$idxNum", $epTitle, $dur)
            $gridEp.Rows[$ri].Tag = $idxNum
        }
        $epLayout.Controls.Add($gridEp, 0, 1)

        $epOpt = New-Object System.Windows.Forms.FlowLayoutPanel; $epOpt.Dock = 'Fill'; $epOpt.AutoSize = $true; $epOpt.Margin = New-Object System.Windows.Forms.Padding(0, 6, 0, 0)
        $epOpt.Controls.Add($chkSubfolder)
        $epLayout.Controls.Add($epOpt, 0, 2)
    } else {
        $lblSingle = New-Object System.Windows.Forms.Label
        $lblSingle.Dock = 'Fill'; $lblSingle.TextAlign = 'MiddleCenter'
        $lblSingle.ForeColor = [System.Drawing.Color]::FromArgb(100, 110, 125)
        $lblSingle.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 10)
        $lblSingle.Text = "单集视频，无需选集。"
        $tabEp.Controls.Add($lblSingle)
    }

    # ---- Shared Bottom Action Bar ----
    $bottomBar = New-Object System.Windows.Forms.TableLayoutPanel
    $bottomBar.Dock = 'Fill'; $bottomBar.AutoSize = $true; $bottomBar.ColumnCount = 2; $bottomBar.Margin = New-Object System.Windows.Forms.Padding(0, (Scale-Px 10), 0, 0)
    [void]$bottomBar.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 100)))
    [void]$bottomBar.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::AutoSize)))

    $lblSummary = New-Object System.Windows.Forms.Label
    $lblSummary.Dock = 'Fill'; $lblSummary.TextAlign = 'MiddleLeft'
    $lblSummary.ForeColor = [System.Drawing.Color]::FromArgb(30, 60, 110)
    $lblSummary.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9.2, [System.Drawing.FontStyle]::Bold)

    $rightBtns = New-Object System.Windows.Forms.FlowLayoutPanel; $rightBtns.Dock = 'Fill'; $rightBtns.FlowDirection = 'RightToLeft'; $rightBtns.WrapContents = $false; $rightBtns.AutoSize = $true
    $btnCancel = New-Object System.Windows.Forms.Button; $btnCancel.Text = '取消'; $btnCancel.Size = New-Object System.Drawing.Size((Scale-Px 92), (Scale-Px 40)); $btnCancel.DialogResult = 'Cancel'
    $btnOk = New-Object System.Windows.Forms.Button; $btnOk.Text = '开始下载'; $btnOk.Size = New-Object System.Drawing.Size((Scale-Px 220), (Scale-Px 40))
    $btnOk.BackColor = [System.Drawing.Color]::FromArgb(25, 118, 210); $btnOk.ForeColor = [System.Drawing.Color]::White; $btnOk.FlatStyle = 'Flat'
    $btnOk.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9.8, [System.Drawing.FontStyle]::Bold)
    $rightBtns.Controls.AddRange(@($btnCancel, $btnOk))

    $bottomBar.Controls.Add($lblSummary, 0, 0); $bottomBar.Controls.Add($rightBtns, 1, 0)
    $root.Controls.Add($bottomBar, 0, 2)

    # ---- Reactive State Sync ----
    $refreshAll = {
        $vc = 0; $ac = 0
        foreach ($r in $gridVideo.Rows) {
            if ([bool]$r.Cells[0].Value) { $vc++; $r.DefaultCellStyle.BackColor = [System.Drawing.Color]::FromArgb(232, 245, 233) }
            else { $r.DefaultCellStyle.BackColor = [System.Drawing.Color]::Empty }
        }
        foreach ($r in $gridAudio.Rows) {
            if ([bool]$r.Cells[0].Value) { $ac++; $r.DefaultCellStyle.BackColor = [System.Drawing.Color]::FromArgb(232, 245, 233) }
            else { $r.DefaultCellStyle.BackColor = [System.Drawing.Color]::Empty }
        }
        $epCnt = 1
        if ($isMultiP -and $gridEp) {
            $epCnt = 0
            foreach ($r in $gridEp.Rows) {
                if ([bool]$r.Cells[0].Value) { $epCnt++; $r.DefaultCellStyle.BackColor = [System.Drawing.Color]::FromArgb(232, 245, 233) }
                else { $r.DefaultCellStyle.BackColor = [System.Drawing.Color]::Empty }
            }
        }

        $subOn = ($hasSubs -and $chkSubEnable.Checked)
        $grpSub.Enabled = $subOn
        $chkDelRaw.Enabled = $subOn
        $chkKeepAss.Enabled = $subOn
        $cmbCrf.Enabled = ($subOn -and $cmbBurnMode.SelectedIndex -eq 0)
        $cmbHwAccel.Enabled = ($subOn -and $cmbBurnMode.SelectedIndex -eq 0)

        $fmtPart = if ($vc -gt 0 -and $ac -gt 0) { "$vc 视频 + $ac 音频" }
            elseif ($vc -gt 0) { "$vc 个画面(无声)" }
            elseif ($ac -gt 0) { "$ac 个声音" }
            else { "未选" }

        $subPart = '不加字幕'
        if ($subOn -and $vc -gt 0) {
            $pTr = $tracks[$cmbPri.SelectedIndex]
            $sTr = if ($cmbSec.SelectedIndex -gt 0) { $tracks[$cmbSec.SelectedIndex - 1] } else { $null }
            if ($sTr -and $sTr.Code -eq $pTr.Code -and $sTr.Source -eq $pTr.Source) { $sTr = $null }
            $selEnc   = $encoders[$cmbHwAccel.SelectedIndex]
            $modeWord = if ($cmbBurnMode.SelectedIndex -eq 0) { "MP4·$($selEnc.Short)" } else { 'MKV' }
            $subPart = if ($sTr) { "双语($($pTr.LangLabel)+$($sTr.LangLabel)) $modeWord" } else { "字幕($($pTr.LangLabel)) $modeWord" }
        } elseif ($subOn -and $vc -eq 0) {
            $subPart = '纯音频不加字幕'
        }

        $epPart = if ($isMultiP) { "$epCnt/$epTotal 集" } else { '单集' }
        $lblSummary.Text = "$epPart  |  $fmtPart  |  $subPart"

        $canRun = (($vc -gt 0 -or $ac -gt 0) -and $epCnt -gt 0)
        $btnOk.Enabled = $canRun
        $btnOk.Text = if (-not $canRun) { '请先勾选' }
            elseif ($isMultiP) { "开始下载 ($epCnt 集)" }
            else { '开始下载' }
    }.GetNewClosure()

    Bind-GridCheckboxToggle $gridVideo $refreshAll
    Bind-GridCheckboxToggle $gridAudio $refreshAll
    if ($isMultiP -and $gridEp) { Bind-GridCheckboxToggle $gridEp $refreshAll }

    $btnH264.Add_Click({
        $picked = $false
        foreach ($r in $gridVideo.Rows) { $m = (-not $picked -and $r.Tag.CodecFamily -eq 'H264'); $r.Cells[0].Value = $m; if ($m) { $picked = $true } }
        if (-not $picked -and $gridVideo.Rows.Count -gt 0) { $gridVideo.Rows[0].Cells[0].Value = $true }
        for ($i = 0; $i -lt $gridAudio.Rows.Count; $i++) { $gridAudio.Rows[$i].Cells[0].Value = ($i -eq 0) }
        & $refreshAll
    })
    $btnH265.Add_Click({
        $picked = $false
        foreach ($r in $gridVideo.Rows) { $m = (-not $picked -and ($r.Tag.CodecFamily -in @('H265', 'AV1'))); $r.Cells[0].Value = $m; if ($m) { $picked = $true } }
        if (-not $picked -and $gridVideo.Rows.Count -gt 0) { $gridVideo.Rows[0].Cells[0].Value = $true }
        for ($i = 0; $i -lt $gridAudio.Rows.Count; $i++) { $gridAudio.Rows[$i].Cells[0].Value = ($i -eq 0) }
        & $refreshAll
    })
    $btnVidOnly.Add_Click({
        $anyV = $false
        foreach ($r in $gridVideo.Rows) { if ([bool]$r.Cells[0].Value) { $anyV = $true; break } }
        if (-not $anyV -and $gridVideo.Rows.Count -gt 0) { $gridVideo.Rows[0].Cells[0].Value = $true }
        foreach ($r in $gridAudio.Rows) { $r.Cells[0].Value = $false }
        & $refreshAll
    })
    $btnAudio.Add_Click({
        foreach ($r in $gridVideo.Rows) { $r.Cells[0].Value = $false }
        for ($i = 0; $i -lt $gridAudio.Rows.Count; $i++) { $gridAudio.Rows[$i].Cells[0].Value = ($i -eq 0) }
        & $refreshAll
    })
    $btnClear.Add_Click({
        foreach ($r in $gridVideo.Rows) { $r.Cells[0].Value = $false }
        foreach ($r in $gridAudio.Rows) { $r.Cells[0].Value = $false }
        & $refreshAll
    })

    $findSubIdx = {
        param([string]$pattern)
        for ($i = 0; $i -lt $tracks.Count; $i++) { if ($tracks[$i].Code -match $pattern) { return $i } }
        return -1
    }.GetNewClosure()

    $btnZhEn.Add_Click({
        $zi = & $findSubIdx '(?i)^(zh-hans|zh-cn|zh|ai-zh)'
        if ($zi -lt 0) { $zi = & $findSubIdx '(?i)^zh' }
        $ei = & $findSubIdx '(?i)^(en|ai-en)'
        if ($zi -ge 0) { $cmbPri.SelectedIndex = $zi }
        if ($ei -ge 0) { $lblSubNotice.Visible = $false; $cmbSec.SelectedIndex = $ei + 1; $chkSubEnable.Checked = $true; & $refreshAll }
        else { $lblSubNotice.Text = '当前视频未检测到英文字幕'; $lblSubNotice.Visible = $true }
    })
    $btnZhJa.Add_Click({
        $zi = & $findSubIdx '(?i)^(zh-hans|zh-cn|zh|ai-zh)'
        if ($zi -lt 0) { $zi = & $findSubIdx '(?i)^zh' }
        $ji = & $findSubIdx '(?i)^(ja|ai-ja)'
        if ($zi -ge 0) { $cmbPri.SelectedIndex = $zi }
        if ($ji -ge 0) { $lblSubNotice.Visible = $false; $cmbSec.SelectedIndex = $ji + 1; $chkSubEnable.Checked = $true; & $refreshAll }
        else { $lblSubNotice.Text = '当前视频未检测到日文字幕'; $lblSubNotice.Visible = $true }
    })
    $btnZhOnly.Add_Click({
        $zi = & $findSubIdx '(?i)^(zh-hans|zh-cn|zh|ai-zh)'
        if ($zi -lt 0) { $zi = & $findSubIdx '(?i)^zh' }
        if ($zi -ge 0) { $lblSubNotice.Visible = $false; $cmbPri.SelectedIndex = $zi; $cmbSec.SelectedIndex = 0; $chkSubEnable.Checked = $true; & $refreshAll }
        else { $lblSubNotice.Text = '当前视频未检测到中文字幕'; $lblSubNotice.Visible = $true }
    })
    $btnSubOff.Add_Click({ $lblSubNotice.Visible = $false; $chkSubEnable.Checked = $false; & $refreshAll })
    $chkSubEnable.Add_CheckedChanged($refreshAll)
    $cmbPri.Add_SelectedIndexChanged($refreshAll)
    $cmbSec.Add_SelectedIndexChanged($refreshAll)
    $cmbBurnMode.Add_SelectedIndexChanged($refreshAll)
    $cmbHwAccel.Add_SelectedIndexChanged($refreshAll)

    if ($isMultiP -and $gridEp) {
        $btnEpAll.Add_Click({ $lblEpNotice.Visible = $false; foreach ($r in $gridEp.Rows) { if ($r.Visible) { $r.Cells[0].Value = $true } }; & $refreshAll })
        $btnEpNone.Add_Click({ $lblEpNotice.Visible = $false; foreach ($r in $gridEp.Rows) { if ($r.Visible) { $r.Cells[0].Value = $false } }; & $refreshAll })
        $btnEpInv.Add_Click({ $lblEpNotice.Visible = $false; foreach ($r in $gridEp.Rows) { if ($r.Visible) { $r.Cells[0].Value = -not ([bool]$r.Cells[0].Value) } }; & $refreshAll })
        $btnRange.Add_Click({
            $picked = @(Parse-RangeExpression $txtRange.Text $epTotal)
            if ($picked.Count -eq 0) {
                $lblEpNotice.Text = "请输入有效范围（1~$epTotal，如 1-5,8）"
                $lblEpNotice.Visible = $true
                return
            }
            $lblEpNotice.Visible = $false
            $set = [System.Collections.Generic.HashSet[int]]::new([int[]]$picked)
            foreach ($r in $gridEp.Rows) { $r.Cells[0].Value = $set.Contains([int]$r.Tag) }
            & $refreshAll
        })
        $txtFind.Add_TextChanged({
            $kw = $txtFind.Text.Trim()
            foreach ($r in $gridEp.Rows) {
                $r.Visible = ([string]::IsNullOrEmpty($kw) -or
                    ([string]$r.Cells['EpTitle'].Value).IndexOf($kw, [System.StringComparison]::OrdinalIgnoreCase) -ge 0 -or
                    ([string]$r.Cells['PNum'].Value).IndexOf($kw, [System.StringComparison]::OrdinalIgnoreCase) -ge 0)
            }
        })
        # Start on Episode Selection tab when given a multi-P playlist
        $tabs.SelectedTab = $tabEp
    }

    $btnOk.Add_Click({ $form.DialogResult = 'OK'; $form.Close() })
    & $refreshAll

    if ($form.ShowDialog() -ne 'OK') { $form.Dispose(); return $null }

    $priTrack = if ($hasSubs -and $chkSubEnable.Checked) { $tracks[$cmbPri.SelectedIndex] } else { $null }
    $secTrack = if ($priTrack -and $cmbSec.SelectedIndex -gt 0) { $tracks[$cmbSec.SelectedIndex - 1] } else { $null }
    if ($secTrack -and $secTrack.Code -eq $priTrack.Code -and $secTrack.Source -eq $priTrack.Source) { $secTrack = $null }

    $selectedEps = if ($isMultiP -and $gridEp) {
        @($gridEp.Rows | Where-Object { [bool]$_.Cells[0].Value } | ForEach-Object { [int]$_.Tag })
    } else { @() }

    $chosenEncoder = $encoders[$cmbHwAccel.SelectedIndex]
    if ($state -and $state.PreferredEncoder -ne $chosenEncoder.Id) {
        $state.PreferredEncoder = $chosenEncoder.Id
        Save-LauncherState $state
    }

    $result = [PSCustomObject]@{
        Videos        = @($gridVideo.Rows | Where-Object { [bool]$_.Cells[0].Value } | ForEach-Object { $_.Tag })
        Audios        = @($gridAudio.Rows | Where-Object { [bool]$_.Cells[0].Value } | ForEach-Object { $_.Tag })
        AudioMp3      = $chkAudioMp3.Checked
        IsMultiP      = $isMultiP
        EpIndices     = $selectedEps
        EpTotal       = $epTotal
        UseSubfolder  = $chkSubfolder.Checked
        SubEnabled    = ($null -ne $priTrack)
        PrimarySub    = $priTrack
        SecondarySub  = $secTrack
        HardBurn      = ($cmbBurnMode.SelectedIndex -eq 0)
        FontScale     = @(0.85, 1.0, 1.2)[$cmbFontSize.SelectedIndex]
        QualityTier   = $cmbCrf.SelectedIndex
        EncoderObj    = $chosenEncoder
        DeleteRaw     = $chkDelRaw.Checked
        KeepAss       = $chkKeepAss.Checked
        WriteExtraSub = $chkExtraSub.Checked
    }
    $form.Dispose()
    return $result
}

# ============================================================================
# 8. Download Execution Engine (Protected Cookie Copy + Unified Studio Runner)
# ============================================================================
function New-YtDlpContext([string]$site, $state, [string]$workerSuffix = '', [string]$url = '', [object]$overrideSiteSubfolder = $null, [int]$aria2Connections = 0) {
    $effectiveDir = Get-EffectiveDownloadDir -site $site -state $state -url $url -overrideSiteSubfolder $overrideSiteSubfolder
    $core = New-YtDlpCoreArgs -site $site -effectiveDir $effectiveDir -cfg $state -aria2Connections $aria2Connections -forceNative $false
    $argsList    = $core.BaseArgs
    $aria2Active = $core.Aria2Active
    $aria2Conn   = $core.Aria2Connections
    $aria2Note   = switch ($core.FallbackKey) {
        'youtube'   { 'yt-dlp 原生 10M 分块（YouTube 自动规避 aria2c 限速）' }
        'socks'     { 'yt-dlp 原生 10M 分块（SOCKS 代理自动回退）' }
        'bad_proxy' { 'yt-dlp 原生 10M 分块（代理格式不兼容 aria2c，自动回退）' }
        'aria2'     { "aria2c 多线程加速 ($aria2Conn 线程) + 10M 分块" }
        default     { 'yt-dlp 原生 10M 分块' }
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

function Start-ManagedProcess([string]$exePath, [string[]]$argList, [string]$workDir, [string]$stdoutFile, [string]$stderrFile) {
    $proc = Start-Process -FilePath $exePath -ArgumentList (Format-WinArgList $argList) -WorkingDirectory $workDir -NoNewWindow -PassThru -RedirectStandardOutput $stdoutFile -RedirectStandardError $stderrFile
    # Cache native OS handle immediately so ExitCode stays reliably readable in PowerShell 5.1
    try { $null = $proc.Handle } catch {}
    return $proc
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

# ============================================================================
# 8B. Background Burn Pipeline (Download-While-Burning + Dual-NVENC + Long-Tail Rescue)
#     & 2-Way Parallel Pure Download Pool
# ============================================================================
function New-BurnPipeline($choice, [int]$longThresholdSec = 1800, $State = $null) {
    $encObj   = if ($choice.EncoderObj) { $choice.EncoderObj } else { @(Get-AvailableEncoders)[0] }
    $maxSlots = if ($choice.HardBurn -and (Test-SupportsDualSegmentBurn $encObj)) { 2 } else { 1 }
    return [PSCustomObject]@{
        Choice           = $choice
        State            = $State
        EncoderObj       = $encObj
        MaxSlots         = $maxSlots
        LongThresholdSec = $longThresholdSec
        ActiveJobs       = [System.Collections.Generic.List[object]]::new()
        CompletedCount   = 0
        FailedCount      = 0
        FailedLabels     = [System.Collections.Generic.List[string]]::new()
        NextJobId        = 0
    }
}

function Poll-BurnPipeline($pipe, [switch]$BreakLineBeforeLog) {
    $reaped = $false
    $stillActive = [System.Collections.Generic.List[object]]::new()
    foreach ($job in $pipe.ActiveJobs) {
        if (-not $job.Proc.HasExited) {
            $stillActive.Add($job)
            continue
        }
        $reaped = $true
        if ($BreakLineBeforeLog) { Clear-InlineProgressLine; $BreakLineBeforeLog = $false }

        $ok = ($job.Proc.ExitCode -eq 0 -and (Test-ValidVideoOutput $job.TempOutput))
        if ($ok) {
            try { [IO.File]::Move($job.TempOutput, $job.OutFile) } catch { $ok = $false }
        }
        if ($ok) {
            if ($pipe.Choice.KeepAss -and (Test-Path -LiteralPath $job.AssPath)) {
                Copy-Item -LiteralPath $job.AssPath -Destination (Join-Path $job.OutDir "$($job.OutBase) [$($job.Tag)].ass") -Force
            }
            Write-UrlShortcutForMedia -mediaPath $job.OutFile -sourceUrl $job.SourceUrl -state $pipe.State
            if ($pipe.Choice.DeleteRaw -and ($job.VideoPath -ne $job.OutFile)) {
                Remove-Item -LiteralPath $job.VideoPath -Force -ErrorAction SilentlyContinue
            } elseif (-not $pipe.Choice.DeleteRaw) {
                Write-UrlShortcutForMedia -mediaPath $job.VideoPath -sourceUrl $job.SourceUrl -state $pipe.State
            }
            $pipe.CompletedCount++
            Write-Host "[后台成片完成] $($job.Label) -> $($job.OutFile)" -ForegroundColor Green
        } else {
            Remove-Item -LiteralPath $job.TempOutput -Force -ErrorAction SilentlyContinue
            Write-Host "[后台回退] $($job.Label) 后台并行压制未通过，转为 CPU 稳健重压..." -ForegroundColor Yellow
            $fallbackChoice = $pipe.Choice.PSObject.Copy()
            $fallbackChoice.EncoderObj = [PSCustomObject]@{ Id = 'libx264'; IsGpu = $false; Label = 'CPU 软件压制 (libx264)'; Short = 'CPU' }
            $fbOk = Invoke-BurnSubtitleOnVideo -videoPath $job.VideoPath -priSrt $job.PriSrt -secSrt $job.SecSrt -choice $fallbackChoice -workDir $job.SlotDir -SplitDecision 'no' -SourceUrl $job.SourceUrl -State $pipe.State
            if ($fbOk) { $pipe.CompletedCount++ }
            else       { $pipe.FailedCount++; $pipe.FailedLabels.Add($job.FailKey) }
        }
        if (Test-Path -LiteralPath $job.SlotDir) { Remove-Item -LiteralPath $job.SlotDir -Recurse -Force -ErrorAction SilentlyContinue }
    }
    $pipe.ActiveJobs = $stillActive
    return $reaped
}

function Show-BurnPipelineProgress($pipe, [string]$barLabel, [string]$origTitle, [ref]$lastTickRef) {
    if ($pipe.ActiveJobs.Count -eq 0) { return }
    $doneSum = 0.0; $totSum = 0.0; $spdSum = 0.0
    foreach ($j in $pipe.ActiveJobs) {
        $r = Read-FfmpegProgressFile $j.ProgPath
        $d = [Math]::Max(1.0, $j.TotalSec)
        $totSum  += $d
        $doneSum += if ($j.Proc.HasExited -or $r.IsEnd) { $d } else { [Math]::Min($d, $r.OutTimeSec) }
        if (-not $j.Proc.HasExited) { $spdSum += $r.SpeedNum }
    }
    $pct = [Math]::Min(99.9, ($doneSum / [Math]::Max(1.0, $totSum)) * 100.0)
    $spdDisp = if ($spdSum -gt 0.05) { ('合计 {0:F1}x' -f $spdSum) } else { '编码中' }
    $etaText = if ($spdSum -gt 0.05 -and $totSum -gt $doneSum) { "剩余 $(Format-Duration (($totSum - $doneSum) / $spdSum))" } else { '剩余 --:--' }
    $detail  = "并发 $($pipe.ActiveJobs.Count)/$($pipe.MaxSlots) 路 | $spdDisp | $etaText"
    if (-not [Console]::IsOutputRedirected) {
        Write-InlineProgressBar -label $barLabel -percent $pct -detailText $detail
        $now = [DateTime]::UtcNow
        if (($now - $lastTickRef.Value).TotalMilliseconds -ge 250) {
            $lastTickRef.Value = $now
            Set-TerminalProgressState 1 ([int][Math]::Round($pct)) ("[{0:F1}% {1}] {2}" -f $pct, $barLabel, $origTitle)
        }
    }
}

function Wait-BurnPipelineSlot($pipe) {
    [void](Poll-BurnPipeline $pipe)
    if ($pipe.ActiveJobs.Count -lt $pipe.MaxSlots) { return }

    $origTitle = 'yt-dlp 视频下载器 (B站 / YouTube / 全站)'
    try { $origTitle = $Host.UI.RawUI.WindowTitle } catch {}
    $lastTick = [DateTime]::MinValue
    $barShown = $false
    Write-Host "[背压控流] 后台 $($pipe.MaxSlots) 路压制槽位已满，等待任一成片释放槽位与磁盘空间（按 Esc/Ctrl+C 可急停）..." -ForegroundColor DarkCyan
    Enter-CancelCapture
    try {
        while ($pipe.ActiveJobs.Count -ge $pipe.MaxSlots) {
            if (Test-CancelKeyPressed) {
                if ($barShown) { Clear-InlineProgressLine; $barShown = $false }
                Write-Host "[已急停] 正在立即终止全部后台压制进程（无字幕原片已保留）..." -ForegroundColor Yellow
                Stop-BurnPipeline -pipe $pipe -PreserveRaw
                return
            }
            Show-BurnPipelineProgress -pipe $pipe -barLabel '并行压制' -origTitle $origTitle -lastTickRef ([ref]$lastTick)
            $barShown = $true
            Start-Sleep -Milliseconds 100
            if (Poll-BurnPipeline $pipe -BreakLineBeforeLog) { $barShown = $false }
        }
        if ($barShown) { Clear-InlineProgressLine }
    } finally {
        Exit-CancelCapture
        Set-TerminalProgressState 0 0 $origTitle
    }
}

function Submit-BurnPipelineJob(
    $pipe,
    [string]$videoPath,
    [string]$priSrt,
    [string]$secSrt,
    [string]$itemLabel,
    [string]$failKey,
    [int]$remainingAfterThis,
    [string]$SourceUrl = ''
) {
    [void](Poll-BurnPipeline $pipe)
    $totalSec = Get-VideoDurationSeconds $videoPath
    $isLongTail = ($remainingAfterThis -eq 0 -and $pipe.Choice.HardBurn -and (Test-SupportsDualSegmentBurn $pipe.EncoderObj) -and $totalSec -ge $pipe.LongThresholdSec)

    # Smart Coexistence Arbitration:
    # - When queue is busy (remaining > 0 or another slot active): assign whole video to 1 dedicated NVENC slot (zero split overhead).
    # - Long-Tail Rescue: if this is the LAST item, >= 30 min, and GPU has no other active burn slot -> automatically engage 2-segment split!
    if ($isLongTail -and $pipe.ActiveJobs.Count -eq 0) {
        $thrMin = [Math]::Max(1, [int][Math]::Round($pipe.LongThresholdSec / 60.0))
        Write-Host "[智能调度·长尾救援] 最后一项「$itemLabel」时长 $(Format-Duration $totalSec) ≥ $thrMin 分钟且 GPU 双核空闲，自动切换双路分段并行压制！" -ForegroundColor Yellow
        $slotDir = Join-Path $BaseDir ("_sub_work_{0}_s{1}" -f $PID, $pipe.NextJobId)
        $pipe.NextJobId++
        New-Item -ItemType Directory -Path $slotDir -Force | Out-Null
        try {
            $ok = Invoke-BurnSubtitleOnVideo -videoPath $videoPath -priSrt $priSrt -secSrt $secSrt -choice $pipe.Choice -workDir $slotDir -SplitDecision 'yes' -LongThresholdSec $pipe.LongThresholdSec -SourceUrl $SourceUrl -State $pipe.State
            if ($ok) { $pipe.CompletedCount++ } else { $pipe.FailedCount++; $pipe.FailedLabels.Add($failKey) }
        } finally {
            if (Test-Path -LiteralPath $slotDir) { Remove-Item -LiteralPath $slotDir -Recurse -Force -ErrorAction SilentlyContinue }
        }
        return
    }

    Wait-BurnPipelineSlot $pipe
    if ($script:CancelRequested) { return }

    # Re-check Long-Tail Rescue in case waiting emptied all other active slots
    if ($isLongTail -and $pipe.ActiveJobs.Count -eq 0) {
        Write-Host "[智能调度·长尾救援] 其余后台任务已全部结束，最后一项超长视频「$itemLabel」自动启用双路分段并行压制！" -ForegroundColor Yellow
        $slotDir = Join-Path $BaseDir ("_sub_work_{0}_s{1}" -f $PID, $pipe.NextJobId)
        $pipe.NextJobId++
        New-Item -ItemType Directory -Path $slotDir -Force | Out-Null
        try {
            $ok = Invoke-BurnSubtitleOnVideo -videoPath $videoPath -priSrt $priSrt -secSrt $secSrt -choice $pipe.Choice -workDir $slotDir -SplitDecision 'yes' -LongThresholdSec $pipe.LongThresholdSec -SourceUrl $SourceUrl -State $pipe.State
            if ($ok) { $pipe.CompletedCount++ } else { $pipe.FailedCount++; $pipe.FailedLabels.Add($failKey) }
        } finally {
            if (Test-Path -LiteralPath $slotDir) { Remove-Item -LiteralPath $slotDir -Recurse -Force -ErrorAction SilentlyContinue }
        }
        return
    }

    $slotDir = Join-Path $BaseDir ("_sub_work_{0}_s{1}" -f $PID, $pipe.NextJobId)
    $pipe.NextJobId++
    New-Item -ItemType Directory -Path $slotDir -Force | Out-Null

    # Copy SRTs into isolated slot dir so fallback remains intact even if caller cleans up its own workDir
    $slotPri = Join-Path $slotDir 'pri.srt'
    Copy-Item -LiteralPath $priSrt -Destination $slotPri -Force
    $slotSec = $null
    if (-not [string]::IsNullOrWhiteSpace($secSrt) -and (Test-Path -LiteralPath $secSrt)) {
        $slotSec = Join-Path $slotDir 'sec.srt'
        Copy-Item -LiteralPath $secSrt -Destination $slotSec -Force
    }

    $dims    = Get-VideoDimensions $videoPath
    $assPath = Join-Path $slotDir 'merged.ass'
    Build-MergedAssFile -primarySrt $slotPri -secondarySrt $slotSec -outAssPath $assPath -videoW $dims.Width -videoH $dims.Height -fontScale $pipe.Choice.FontScale

    $outDir  = Split-Path -Parent $videoPath
    $outBase = [System.IO.Path]::GetFileNameWithoutExtension($videoPath)
    $tag     = if ($slotSec) { '双语字幕' } else { '字幕' }
    $outExt  = if ($pipe.Choice.HardBurn) { '.mp4' } else { '.mkv' }
    $outFile = Join-Path $outDir "$outBase [$tag]$outExt"
    if (Test-Path -LiteralPath $outFile) {
        Write-Host "[失败] 已存在同名字幕成片，请先改名或移走：$outFile" -ForegroundColor Red
        $pipe.FailedCount++
        $pipe.FailedLabels.Add($failKey)
        Remove-Item -LiteralPath $slotDir -Recurse -Force -ErrorAction SilentlyContinue
        return
    }
    $tempOutput = Join-Path $outDir ("_tmp_burn_{0}{1}" -f [guid]::NewGuid().ToString('N'), $outExt)
    $progPath = Join-Path $slotDir 'prog.txt'
    $metaArgs = Get-FfmpegMetadataArgs -sourceUrl $SourceUrl -metaInputIndex 0

    if ($pipe.Choice.HardBurn) {
        $audInfo = Get-AudioArgsForVideo $videoPath
        $singleW = ($pipe.MaxSlots -gt 1)
        $vArgs   = Get-EncoderFfmpegArgs $pipe.EncoderObj.Id $pipe.Choice.QualityTier -SingleEngineWorker:$singleW
        $preIn   = if ($pipe.EncoderObj.IsGpu) { @('-hwaccel', 'auto') } else { @() }
        $ffArgs  = @('-nostdin', '-hide_banner', '-loglevel', 'error', '-nostats', '-progress', 'prog.txt', '-y') + $preIn + @('-i', $videoPath, '-map', '0:v:0', '-map', '0:a?', '-vf', 'ass=merged.ass') + $vArgs + $audInfo.Args + $metaArgs + @('-movflags', '+faststart', $tempOutput)
    } else {
        $ffArgs  = @('-nostdin', '-hide_banner', '-loglevel', 'error', '-nostats', '-progress', 'prog.txt', '-y', '-i', $videoPath, '-i', 'merged.ass', '-map', '0:v:0', '-map', '0:a?', '-map', '1:0') + $metaArgs + @('-c', 'copy', '-disposition:s:0', 'default', $tempOutput)
    }

    $proc = Start-ManagedProcess $FfmpegExe $ffArgs $slotDir (Join-Path $slotDir 'ff_out.log') (Join-Path $slotDir 'ff_err.log')
    $pipe.ActiveJobs.Add([PSCustomObject]@{
        Label     = $itemLabel
        FailKey   = $failKey
        SourceUrl = $SourceUrl
        VideoPath = $videoPath
        OutFile   = $outFile
        TempOutput = $tempOutput
        OutDir    = $outDir
        OutBase   = $outBase
        Tag       = $tag
        AssPath   = $assPath
        PriSrt    = $slotPri
        SecSrt    = $slotSec
        SlotDir   = $slotDir
        ProgPath  = $progPath
        TotalSec  = $totalSec
        Proc      = $proc
    })
    $nextHint = if ($remainingAfterThis -gt 0) { '，继续下载下一项...' } else { '，正在等待后台收尾...' }
    $longNote = if ($totalSec -ge $pipe.LongThresholdSec -and $remainingAfterThis -gt 0) { ' [超长片整片并行·免切分]' } else { '' }
    Write-Host "[后台压制启动] $itemLabel$longNote（并发 $($pipe.ActiveJobs.Count)/$($pipe.MaxSlots) 路，$($pipe.EncoderObj.Short)）$nextHint" -ForegroundColor Cyan
}

function Complete-BurnPipeline($pipe) {
    if ($null -eq $pipe) { return }
    [void](Poll-BurnPipeline $pipe)
    if ($pipe.ActiveJobs.Count -eq 0) { return }

    Write-Host "`n所有视频已下载完成，正在等待剩余 $($pipe.ActiveJobs.Count) 路后台压制收尾（按 Esc/Ctrl+C 可急停）..." -ForegroundColor Cyan
    $origTitle = 'yt-dlp 视频下载器 (B站 / YouTube / 全站)'
    try { $origTitle = $Host.UI.RawUI.WindowTitle } catch {}
    $lastTick = [DateTime]::MinValue
    $barShown = $false
    Enter-CancelCapture
    try {
        while ($pipe.ActiveJobs.Count -gt 0) {
            if (Test-CancelKeyPressed) {
                if ($barShown) { Clear-InlineProgressLine; $barShown = $false }
                Write-Host "[已急停] 正在立即终止剩余后台压制进程（无字幕原片已保留）..." -ForegroundColor Yellow
                Stop-BurnPipeline -pipe $pipe -PreserveRaw
                return
            }
            Show-BurnPipelineProgress -pipe $pipe -barLabel '后台收尾' -origTitle $origTitle -lastTickRef ([ref]$lastTick)
            $barShown = $true
            Start-Sleep -Milliseconds 100
            if (Poll-BurnPipeline $pipe -BreakLineBeforeLog) { $barShown = $false }
        }
        if ($barShown) { Clear-InlineProgressLine }
    } finally {
        Exit-CancelCapture
        Set-TerminalProgressState 0 0 $origTitle
    }
}

function Stop-BurnPipeline($pipe, [switch]$PreserveRaw) {
    if ($null -eq $pipe) { return }
    foreach ($j in $pipe.ActiveJobs) {
        Stop-ProcessTree $j.Proc
        if ($j.TempOutput) { Remove-Item -LiteralPath $j.TempOutput -Force -ErrorAction SilentlyContinue }
        if ($PreserveRaw) {
            Write-UrlShortcutForMedia -mediaPath $j.VideoPath -sourceUrl $j.SourceUrl -state $pipe.State
        }
        if ($j.SlotDir -and (Test-Path -LiteralPath $j.SlotDir)) { Remove-Item -LiteralPath $j.SlotDir -Recurse -Force -ErrorAction SilentlyContinue }
    }
    $pipe.ActiveJobs.Clear()
}

function Invoke-ParallelDownloadPool([object[]]$tasks, $state, [int]$maxWorkers = 2, [bool]$stopOnError = $false) {
    $dlRoot = Join-Path $BaseDir ("_dl_work_{0}" -f $PID)
    if (Test-Path -LiteralPath $dlRoot) { Remove-Item -LiteralPath $dlRoot -Recurse -Force -ErrorAction SilentlyContinue }
    New-Item -ItemType Directory -Path $dlRoot -Force | Out-Null

    $origTitle = 'yt-dlp 视频下载器 (B站 / YouTube / 全站)'
    try { $origTitle = $Host.UI.RawUI.WindowTitle } catch {}

    $active      = [System.Collections.Generic.List[object]]::new()
    $okCount     = 0
    $failKeys    = [System.Collections.Generic.List[string]]::new()
    $touchedDirs = [System.Collections.Generic.List[string]]::new()
    $nextIdx     = 0
    $total       = $tasks.Count
    $halted      = $false
    $canceled    = $false
    $barShown    = $false
    $lastTick    = [DateTime]::MinValue

    Write-Host "`n已启动双路并发下载（最多 $maxWorkers 并发，每路限 4 线程分片防风控，共 $total 项 | 按 Esc/Ctrl+C 急停）..." -ForegroundColor Cyan
    Enter-CancelCapture
    try {
        while (($nextIdx -lt $total -and -not $halted) -or $active.Count -gt 0) {
            if (Test-CancelKeyPressed) {
                if ($barShown) { Clear-InlineProgressLine; $barShown = $false }
                Write-Host "[已急停] 收到急停指令，正在立即终止全部并发下载进程..." -ForegroundColor Yellow
                $canceled = $true; $halted = $true
                foreach ($w in $active) {
                    Stop-ProcessTree $w.Proc
                    Dispose-YtDlpContext $w.Ctx
                }
                $active.Clear()
                break
            }

            while ($active.Count -lt $maxWorkers -and $nextIdx -lt $total -and -not $halted) {
                $t = $tasks[$nextIdx]
                $wId = $nextIdx
                $nextIdx++
                $ovSub = if ($null -ne $t.PSObject.Properties['SiteSubfolder']) { $t.SiteSubfolder } else { $null }
                $wCtx = New-YtDlpContext -site $t.Site -state $state -workerSuffix "w$wId" -url $t.Url -overrideSiteSubfolder $ovSub -aria2Connections 4
                $touchedDirs.Add($wCtx.EffectiveDownloadDir)
                $wOut = Join-Path $dlRoot "w_${wId}_out.log"
                $wErr = Join-Path $dlRoot "w_${wId}_err.log"
                $wRec = Join-Path $dlRoot "w_${wId}_rec.txt"

                $argsList = [System.Collections.Generic.List[string]]::new()
                $argsList.AddRange([string[]]@(
                    '--newline', '--color', 'never', '--progress-delta', '0.25',
                    '--progress-template', 'download:@@PROG@@|%(progress._percent_str)s|%(progress.status)s|%(progress._speed_str)s|%(info.vcodec)s|%(info.acodec)s',
                    '--progress-template', 'postprocess:@@POST@@|%(progress.postprocessor)s|%(progress.status)s',
                    '--print-to-file', 'after_move:[%(filepath|null)j,%(webpage_url|null)j]', $wRec
                ))
                $argsList.AddRange($wCtx.BaseArgs)
                # Override BaseArgs's -N 8 down to 4 per worker (2 workers x 4 = 8 total) to prevent site rate-limiting
                $argsList.AddRange([string[]]@('--concurrent-fragments', '4'))
                if ($t.ExtraArgs) { $argsList.AddRange([string[]]$t.ExtraArgs) }
                if ($t.IsVideoOnly) { $argsList.AddRange($VideoOnlyTitle) }
                $argsList.Add($t.Url)

                $proc = Start-ManagedProcess $YtDlpExe $argsList.ToArray() $dlRoot $wOut $wErr
                $active.Add([PSCustomObject]@{ Task = $t; Ctx = $wCtx; Proc = $proc; OutLog = $wOut; ErrLog = $wErr; RecFile = $wRec; MaxPct = 0.0; SawVideo = $false })
                if ($barShown) { Clear-InlineProgressLine; $barShown = $false }
                Write-Host "[开始下载] $($t.Label)" -ForegroundColor DarkCyan
            }

            $still = [System.Collections.Generic.List[object]]::new()
            $pctSum = 0.0; $progTags = [System.Collections.Generic.List[string]]::new()
            foreach ($w in $active) {
                if ($w.Proc.HasExited) {
                    if ($barShown) { Clear-InlineProgressLine; $barShown = $false }
                    $ok = ($w.Proc.ExitCode -eq 0)
                    Dispose-YtDlpContext $w.Ctx
                    if ($ok -and $w.Task.IsVideoOnly) {
                        $ok = Strip-AudioTracksFromRecord -recordFile $w.RecFile -fallbackUrl $w.Task.Url
                    }
                    if ($ok) {
                        Write-UrlShortcutsFromRecord -recordFile $w.RecFile -fallbackUrl $w.Task.Url -state $state
                        $okCount++
                        Write-Host "[下载完成] $($w.Task.Label)" -ForegroundColor Green
                    } else {
                        $failKeys.Add($w.Task.FailKey)
                        Write-Host "[下载失败] $($w.Task.Label)" -ForegroundColor Red
                        $errTail = (Read-SharedTextTail $w.ErrLog 1024).Trim()
                        if ($errTail) {
                            $errLine = ($errTail -split "`r?`n" | Where-Object { $_ -match '^ERROR:' } | Select-Object -Last 1)
                            if ($errLine) { Write-Host "  $errLine" -ForegroundColor Red }
                        }
                        Show-DownloadFailureHint $w.Task.Site $state
                        if ($stopOnError) { $halted = $true }
                    }
                } else {
                    $still.Add($w)
                    $pr = Read-YtDlpProgressFile $w.OutLog $w.SawVideo
                    if ($pr.SawVideo) { $w.SawVideo = $true }
                    if ($pr.Percent -gt $w.MaxPct) { $w.MaxPct = $pr.Percent }
                    $pctSum += $w.MaxPct
                    $progTags.Add("$($w.Task.ShortTag) $($pr.StageText)")
                }
            }
            $active = $still

            if ($active.Count -gt 0 -and -not [Console]::IsOutputRedirected) {
                $doneTotal  = $okCount + $failKeys.Count
                $overallPct = [Math]::Min(99.5, (($doneTotal * 100.0) + $pctSum) / [Math]::Max(1, $total))
                $detail = "完成 $doneTotal/$total | " + ($progTags -join '  +  ') + ' | Esc急停'
                Write-InlineProgressBar -label '双路下载' -percent $overallPct -detailText $detail
                $barShown = $true
                $now = [DateTime]::UtcNow
                if (($now - $lastTick).TotalMilliseconds -ge 250) {
                    $lastTick = $now
                    Set-TerminalProgressState 1 ([int][Math]::Round($overallPct)) ("[{0:F1}% 双路下载] {1}" -f $overallPct, $origTitle)
                }
            }
            if ($active.Count -gt 0) { Start-Sleep -Milliseconds 100 }
        }
        if ($barShown) { Clear-InlineProgressLine; $barShown = $false }
        if (-not $canceled) {
            $finalDetail = "完成 $okCount/$total$(if ($failKeys.Count -gt 0) { " (失败 $($failKeys.Count))" }) | 全部结束"
            Write-InlineProgressBar -label '双路下载' -percent 100.0 -detailText $finalDetail -Completed
        }
    } finally {
        Exit-CancelCapture
        foreach ($w in $active) {
            Stop-ProcessTree $w.Proc
            Dispose-YtDlpContext $w.Ctx
        }
        Set-TerminalProgressState 0 0 $origTitle
        if (Test-Path -LiteralPath $dlRoot) { Remove-Item -LiteralPath $dlRoot -Recurse -Force -ErrorAction SilentlyContinue }
    }
    return [PSCustomObject]@{ OkCount = $okCount; FailedKeys = @($failKeys); Canceled = $canceled; TouchedDirs = @($touchedDirs) }
}

function Invoke-StudioDownload([string]$url, [string]$site, $state, $ctx) {
    Write-Host "`n正在解析视频画质、分 P 与字幕信息，请稍候（按 Esc/Ctrl+C 可取消）..." -ForegroundColor Cyan

    # Single-call probe for single videos (gets formats + subtitles + multi-P status in one round-trip!)
    $flatInfo = Fetch-YtDlpJson $ctx @('--yes-playlist', '--flat-playlist', '--write-subs', '--write-auto-subs') $url
    if ($script:CancelRequested) { return $null }
    if (-not $flatInfo) {
        Write-Host "[失败] 无法解析视频信息，请检查网络、代理或链接。" -ForegroundColor Red
        return $false
    }

    $entries = if ($flatInfo.entries) { @($flatInfo.entries) } else { @() }
    $isMultiP = ($entries.Count -gt 1)
    $playlistTitle = if ($isMultiP -and $flatInfo.title) { [string]$flatInfo.title } else { '' }

    $detailInfo = $flatInfo
    if ($isMultiP -or (-not $flatInfo.formats)) {
        Write-Host "检测到多 P / 合集（共 $($entries.Count) 集），正在读取第 1 集的画质与字幕详情（按 Esc/Ctrl+C 可取消）..." -ForegroundColor DarkCyan
        $detailInfo = Fetch-YtDlpJson $ctx @('--yes-playlist', '-I', '1', '--write-subs', '--write-auto-subs') $url
        if ($script:CancelRequested) { return $null }
        if (-not $detailInfo) {
            Write-Host "[失败] 无法读取剧集画质与字幕信息。" -ForegroundColor Red
            return $false
        }
        if (-not $detailInfo.formats -and $detailInfo.entries -and $detailInfo.entries.Count -gt 0) { $detailInfo = $detailInfo.entries[0] }
    }

    $parsed = Parse-MediaFormats $detailInfo
    $tracks = @(Get-AvailableSubtitleTracks $detailInfo)
    if ($parsed.Videos.Count -eq 0 -and $parsed.Audios.Count -eq 0) {
        Write-Host "[提示] 未解析到独立流，将使用默认最佳画质直接下载。" -ForegroundColor Yellow
        $recFile = Join-Path $BaseDir ("_dl_rec_{0}.txt" -f $PID)
        try {
            $dl = [System.Collections.Generic.List[string]]::new()
            $dl.AddRange($ctx.BaseArgs)
            $dl.AddRange([string[]]@('--print-to-file', 'after_move:[%(filepath|null)j,%(webpage_url|null)j]', $recFile, $url))
            $ok = ((Invoke-YtDlpWithProgress -ytArgs $dl.ToArray() -barLabel '下载') -eq 0)
            if ($ok) { Write-UrlShortcutsFromRecord -recordFile $recFile -fallbackUrl $url -state $state }
            return $ok
        } finally {
            if (Test-Path -LiteralPath $recFile) { Remove-Item -LiteralPath $recFile -Force -ErrorAction SilentlyContinue }
        }
    }

    Write-Host "解析完成（$($parsed.Videos.Count) 视频轨 / $($parsed.Audios.Count) 音轨 / $($tracks.Count) 条字幕$(if ($isMultiP) { " / 共 $($entries.Count) P" })），已弹出可视化工作台..." -ForegroundColor Green
    $choice = Show-DownloadStudioGui -parsed $parsed -tracks $tracks -entries $entries -playlistTitle $playlistTitle -site $site -state $state
    if ($null -eq $choice) { Write-Host "已取消下载。" -ForegroundColor Yellow; return $null }

    # Build format job queue
    $jobs = [System.Collections.Generic.List[object]]::new()
    if ($choice.Videos.Count -gt 0) {
        $pa = if ($choice.Audios.Count -gt 0) { $choice.Audios[0] } else { $null }
        foreach ($v in $choice.Videos) {
            $isVidOnly = ($null -eq $pa -or ($pa.CodecRaw -eq 'embedded' -and -not $v.HasAudio))
            $hasExplicitAud = ($null -ne $pa -and $pa.CodecRaw -ne 'embedded')
            $baseSpec = if ($isVidOnly) { $v.FormatId } elseif ($hasExplicitAud) { "$($v.FormatId)+$($pa.FormatId)" } else { $v.FormatId }
            # On multi-P videos, append resolution-capped fallback matching video-only vs video+audio intent
            $capH = [int]$v.QualityRank
            $spec = if ($choice.IsMultiP) {
                if ($isVidOnly) {
                    if ($capH -gt 0) { "$baseSpec/bv*[height<=$capH][acodec=none]/bv*[height<=$capH]/bv*[acodec=none]/bv*" } else { "$baseSpec/bv*[acodec=none]/bv*" }
                } else {
                    if ($capH -gt 0) { "$baseSpec/$($v.FormatId)+ba/bv*[height<=$capH]+ba/b[height<=$capH]/bv*+ba/b" } else { "$baseSpec/bv*+ba/b" }
                }
            } else { $baseSpec }
            $lbl  = "$($v.DisplayQuality) [$($v.CodecShort)]$(if ($hasExplicitAud) { " + $($pa.CodecShort)" } elseif ($isVidOnly) { ' [纯视频·无音频]' })"
            $jobs.Add([PSCustomObject]@{ FormatSpec = $spec; ReplaceEmbeddedAudio = ($hasExplicitAud -and $v.HasAudio); Label = $lbl; IsAudioOnly = $false; IsVideoOnly = $isVidOnly })
        }
        for ($i = 1; $i -lt $choice.Audios.Count; $i++) {
            $a = $choice.Audios[$i]
            $spec = if ($choice.IsMultiP) { "$($a.FormatId)/ba/b" } else { $a.FormatId }
            $jobs.Add([PSCustomObject]@{ FormatSpec = $spec; Label = "纯音频: $($a.CodecShort) ($($a.BitrateKbps)k)"; IsAudioOnly = $true; IsVideoOnly = $false; NeedsAudioExtract = ($a.CodecRaw -eq 'embedded') })
        }
    } else {
        foreach ($a in $choice.Audios) {
            $spec = if ($choice.IsMultiP) { "$($a.FormatId)/ba/b" } else { $a.FormatId }
            $jobs.Add([PSCustomObject]@{ FormatSpec = $spec; Label = "纯音频: $($a.CodecShort) ($($a.BitrateKbps)k)"; IsAudioOnly = $true; IsVideoOnly = $false; NeedsAudioExtract = ($a.CodecRaw -eq 'embedded') })
        }
    }

    $pad       = if ($choice.EpTotal -ge 100) { '03d' } else { '02d' }
    $multiFmt  = ($jobs.Count -gt 1)
    $allOk     = $true
    $burnSubs  = ($choice.SubEnabled -and $choice.Videos.Count -gt 0)
    $isMultiEpSelected = ($choice.IsMultiP -and $choice.EpIndices.Count -gt 1)

    # ---- Auto-Prompt for Multi-P Pure Download Parallel Pool ----
    if ($isMultiEpSelected -and -not $burnSubs -and $jobs.Count -eq 1) {
        Write-Host "`n[多 P 下载加速] 检测到已选择 $($choice.EpIndices.Count) 个分 P：" -ForegroundColor Yellow
        Write-Host "  启用「双路并发下载」（同时下载 2 个分 P，每路自动限制 4 线程分片防风控）。" -ForegroundColor Gray
        if (Read-YesNoPrompt '是否启用「多 P 双路并发下载」加速？' $true) {
            $job = $jobs[0]
            $poolTasks = [System.Collections.Generic.List[object]]::new()
            foreach ($epIdx in $choice.EpIndices) {
                $extra = [System.Collections.Generic.List[string]]::new()
                $extra.AddRange([string[]]@('--yes-playlist', '-I', "$epIdx", '-f', $job.FormatSpec))
                Add-SelectedAudioMapping $extra $job
                if ($choice.WriteExtraSub) { $extra.AddRange([string[]]@('--write-subs', '--all-subs')) }
                if ($job.IsAudioOnly -and $choice.AudioMp3) { $extra.AddRange([string[]]@('-x', '--audio-format', 'mp3', '--audio-quality', '0')) }
                elseif ($job.IsAudioOnly -and $job.NeedsAudioExtract) { $extra.Add('-x') }
                if ($choice.UseSubfolder) { $extra.AddRange([string[]]@('-o', "%(playlist_title)s/P%(playlist_index)$pad - %(title)s [%(id)s].%(ext)s")) }
                $poolTasks.Add([PSCustomObject]@{
                    Label       = "P$epIdx ($($job.Label))"
                    ShortTag    = "P$epIdx"
                    FailKey     = "P$epIdx"
                    Site        = $site
                    Url         = $url
                    IsVideoOnly = [bool]$job.IsVideoOnly
                    ExtraArgs   = $extra.ToArray()
                })
            }
            $poolRes = Invoke-ParallelDownloadPool -tasks $poolTasks.ToArray() -state $state -maxWorkers 2 -stopOnError $false
            if ($poolRes.Canceled -or $script:CancelRequested) { return $null }
            return ($poolRes.FailedKeys.Count -eq 0)
        }
    }

    # ---- Auto-Prompt for Single Long Video (>= 30 min) Hard-Burn OR Multi-P Subtitle Burn Pipeline ----
    $singleSplitDecision = 'ask'
    $useBurnPipe = $false
    $burnPipe    = $null

    if ($isMultiEpSelected -and $burnSubs) {
        Write-Host "`n[多 P 压制加速] 检测到已选择 $($choice.EpIndices.Count) 个分 P 且启用字幕压制：" -ForegroundColor Yellow
        Write-Host "  - 边下边压流水线：下载下一集的同时，后台持续压制已完成的分 P" -ForegroundColor Gray
        Write-Host "  - 智能并行与长尾救援：双 NVENC 并发 2 路；若存在超长分 P（≥30 分钟）自动优化调度并在尾集切分双打" -ForegroundColor Gray
        $useBurnPipe = Read-YesNoPrompt '是否启用「多 P 边下边压 + 智能并行压制」？' $true
        if ($useBurnPipe) { $burnPipe = New-BurnPipeline -choice $choice -State $state }
    } elseif (-not $isMultiEpSelected -and $burnSubs -and $choice.HardBurn) {
        $estDur = if ($detailInfo.duration) { [double]$detailInfo.duration } else { 0.0 }
        if ($estDur -ge 1800 -and (Test-SupportsDualSegmentBurn $choice.EncoderObj)) {
            Write-Host "`n[超长视频加速] 检测到本视频时长 $(Format-Duration $estDur)（≥ 30 分钟），且当前显卡支持双 NVENC 硬件并行：" -ForegroundColor Yellow
            Write-Host "  下载完成后自动无损切分 2 段同时硬压字幕再无损拼接（同编码器零画质跳变，H.264 提速最高 1.9x / HEVC 提速约 1.3x）。" -ForegroundColor Gray
            $singleSplitDecision = if (Read-YesNoPrompt '是否启用「超长视频双路分段并行压制」？' $true) { 'yes' } else { 'no' }
        }
    }

    # Determine episode batches: per-episode when burning subtitles on multi-P, or single compact range otherwise
    $epBatches = if ($choice.IsMultiP -and $burnSubs) {
        @($choice.EpIndices | ForEach-Object {
            $eDur = 0.0
            if ($_ -ge 1 -and $_ -le $entries.Count -and $entries[$_ - 1].duration) { $eDur = [double]$entries[$_ - 1].duration }
            [PSCustomObject]@{ Spec = "$_"; Label = "P$_"; Duration = $eDur }
        })
    } elseif ($choice.IsMultiP) {
        $compact = Format-CompactIndexSpec $choice.EpIndices
        @([PSCustomObject]@{ Spec = $compact; Label = "分 P ($compact)"; Duration = 0.0 })
    } else {
        @([PSCustomObject]@{ Spec = ''; Label = '单 P'; Duration = 0.0 })
    }

    # LPT (Longest-Job-First) Smart Ordering for Multi-P Burn Pipeline when durations vary & a >= 30 min episode exists
    if ($useBurnPipe -and $epBatches.Count -gt 2) {
        $knownDurs = @($epBatches | Where-Object { $_.Duration -gt 0 } | ForEach-Object { $_.Duration })
        if ($knownDurs.Count -eq $epBatches.Count) {
            $maxD = ($knownDurs | Measure-Object -Maximum).Maximum
            $minD = ($knownDurs | Measure-Object -Minimum).Minimum
            if ($maxD -ge 1800 -and $minD -gt 0 -and ($maxD / $minD) -ge 2.0) {
                $epBatches = @($epBatches | Sort-Object Duration -Descending)
                Write-Host "[智能调度·长片优先] 检测到多 P 中含超长集（最长 $(Format-Duration $maxD)），已按时长从长到短优先调度（成片仍保留原 P 序号）！" -ForegroundColor DarkCyan
            }
        }
    }

    $videoJobsCount = @($jobs | Where-Object { -not $_.IsAudioOnly }).Count
    $totalBurnOps   = $epBatches.Count * $videoJobsCount
    $doneBurnOps    = 0

    $workDir = Join-Path $BaseDir ("_sub_work_{0}" -f $PID)
    try {
        foreach ($ep in $epBatches) {
            if ($script:CancelRequested) { break }
            if ($burnPipe) { [void](Poll-BurnPipeline $burnPipe) }
            $priSrt = $null; $secSrt = $null
            if ($burnSubs) {
                if (Test-Path -LiteralPath $workDir) { Remove-Item -LiteralPath $workDir -Recurse -Force -ErrorAction SilentlyContinue }
                New-Item -ItemType Directory -Path $workDir -Force | Out-Null
                Write-Host "`n[$($ep.Label)] 正在下载所选字幕..." -ForegroundColor Cyan
                Write-Host "  主字幕 : $($choice.PrimarySub.DisplayText)" -ForegroundColor White
                $priSrt = Invoke-SubtitleTrackFetch $ctx $choice.PrimarySub $workDir 'sub1' $url $ep.Spec
                if ($choice.SecondarySub) {
                    Write-Host "  副字幕 : $($choice.SecondarySub.DisplayText)" -ForegroundColor White
                    $secSrt = Invoke-SubtitleTrackFetch $ctx $choice.SecondarySub $workDir 'sub2' $url $ep.Spec
                }
                if (-not $priSrt) {
                    Write-Host "[警告] $($ep.Label) 未获取到主字幕，将仅下载视频原片。" -ForegroundColor Yellow
                }
            }

            for ($j = 0; $j -lt $jobs.Count; $j++) {
                if ($script:CancelRequested) { break }
                $job = $jobs[$j]
                Write-Host "`n[$($ep.Label) | 任务 $($j + 1)/$($jobs.Count)] $($job.Label)  (按 Esc/Ctrl+C 可急停取消)" -ForegroundColor Cyan
                Write-Host "------------------------------------------------------------" -ForegroundColor DarkGray

                $dl = [System.Collections.Generic.List[string]]::new()
                $dl.AddRange($ctx.BaseArgs)
                if ($choice.IsMultiP) { $dl.AddRange([string[]]@('--yes-playlist', '-I', $ep.Spec)) }
                else                  { $dl.Add('--no-playlist') }

                $dl.AddRange([string[]]@('-f', $job.FormatSpec))
                Add-SelectedAudioMapping $dl $job
                if ($choice.WriteExtraSub -and $j -eq 0) { $dl.AddRange([string[]]@('--write-subs', '--all-subs')) }
                if ($job.IsAudioOnly -and $choice.AudioMp3) { $dl.AddRange([string[]]@('-x', '--audio-format', 'mp3', '--audio-quality', '0')) }
                elseif ($job.IsAudioOnly -and $job.NeedsAudioExtract) { $dl.Add('-x') }

                if ($choice.IsMultiP -and $choice.UseSubfolder) {
                    $tpl = if ($multiFmt) { "%(playlist_title)s/P%(playlist_index)$pad - %(title)s [%(id)s-%(format_id)s].%(ext)s" }
                           else           { "%(playlist_title)s/P%(playlist_index)$pad - %(title)s [%(id)s].%(ext)s" }
                    $dl.AddRange([string[]]@('-o', $tpl))
                } elseif ($multiFmt) {
                    $dl.AddRange([string[]]@('-o', '%(title)s [%(id)s-%(format_id)s].%(ext)s'))
                }

                $willBurn   = ($burnSubs -and -not $job.IsAudioOnly -and $priSrt)
                if (-not (Test-Path -LiteralPath $workDir)) { New-Item -ItemType Directory -Path $workDir -Force | Out-Null }
                $pathRecord = Join-Path $workDir "downloaded_path_$j.txt"
                if (Test-Path -LiteralPath $pathRecord) { Remove-Item -LiteralPath $pathRecord -Force -ErrorAction SilentlyContinue }
                if ($job.IsVideoOnly) { $dl.AddRange($VideoOnlyTitle) }
                $dl.AddRange([string[]]@('--print-to-file', 'after_move:[%(filepath|null)j,%(webpage_url|null)j]', $pathRecord))

                $dl.Add($url)
                $dlExit = Invoke-YtDlpWithProgress -ytArgs $dl.ToArray() -barLabel '下载'
                Write-Host "------------------------------------------------------------" -ForegroundColor DarkGray

                if ($dlExit -eq -99 -or $script:CancelRequested) { break }
                if ($dlExit -ne 0) {
                    $allOk = $false
                    if (-not $job.IsAudioOnly) { $doneBurnOps++ }
                    continue
                }
                if ($job.IsVideoOnly -and -not (Strip-AudioTracksFromRecord $pathRecord $url)) {
                    $allOk = $false
                    $doneBurnOps++
                    continue
                }
                if ($willBurn) {
                    $entriesDl = @(Read-DownloadedEntries $pathRecord $url)
                    $lastEnt   = if ($entriesDl.Count -gt 0) { $entriesDl[$entriesDl.Count - 1] } else { $null }
                    if ($lastEnt) {
                        $doneBurnOps++
                        $remAfter = [Math]::Max(0, $totalBurnOps - $doneBurnOps)
                        if ($burnPipe) {
                            Submit-BurnPipelineJob -pipe $burnPipe -videoPath $lastEnt.FilePath -priSrt $priSrt -secSrt $secSrt -itemLabel "$($ep.Label) · $($job.Label)" -failKey "$($ep.Label)" -remainingAfterThis $remAfter -SourceUrl $lastEnt.SourceUrl
                            if ($script:CancelRequested) { break }
                        } else {
                            if (-not (Invoke-BurnSubtitleOnVideo -videoPath $lastEnt.FilePath -priSrt $priSrt -secSrt $secSrt -choice $choice -workDir $workDir -SplitDecision $singleSplitDecision -SourceUrl $lastEnt.SourceUrl -State $state)) {
                                if ($script:CancelRequested) { break }
                                $allOk = $false
                            }
                        }
                    } else {
                        Write-Host "[警告] 未定位到已下载的视频文件，已跳过字幕压制。" -ForegroundColor Yellow
                        Write-UrlShortcutsFromRecord -recordFile $pathRecord -fallbackUrl $url -state $state
                    }
                } else {
                    Write-UrlShortcutsFromRecord -recordFile $pathRecord -fallbackUrl $url -state $state
                }
            }
            if ($script:CancelRequested) { break }
        }
        if ($burnPipe -and -not $script:CancelRequested) {
            Complete-BurnPipeline $burnPipe
            if ($burnPipe.FailedCount -gt 0) { $allOk = $false }
        }
    } finally {
        if ($burnPipe) { Stop-BurnPipeline -pipe $burnPipe -PreserveRaw:$script:CancelRequested }
        if (Test-Path -LiteralPath $workDir) { Remove-Item -LiteralPath $workDir -Recurse -Force -ErrorAction SilentlyContinue }
    }
    if ($script:CancelRequested) { return $null }
    return $allOk
}

function Invoke-Download([string]$url, $state) {
    Sync-BackgroundMaintenance -state $state -WaitMs 0
    $script:CancelRequested = $false
    $sessionStart = [DateTime]::Now
    $site = Detect-Site $url
    if (-not (Test-Path -LiteralPath $state.DownloadDir)) { New-Item -ItemType Directory -Path $state.DownloadDir -Force | Out-Null }

    $ctx = New-YtDlpContext -site $site -state $state -url $url
    $shouldPause = $false
    try {
        Write-Host ""
        Write-Host "目标站点 : $site" -ForegroundColor Green
        Write-Host "保存位置 : $($ctx.EffectiveDownloadDir)" -ForegroundColor Gray
        Write-Host "解析链接 : $url" -ForegroundColor White
        $authHint = if ($site -eq 'Bilibili' -and $script:BiliAccount) { " ($($script:BiliAccount.ShortTag))" } else { '' }
        Write-Host "凭据来源 : $($ctx.CookieLabel)$authHint" -ForegroundColor DarkGreen
        Write-Host "下载引擎 : $($ctx.Aria2Note)" -ForegroundColor $(if ($ctx.Aria2Active) { 'DarkCyan' } else { 'Gray' })
        Write-Host ""
        Write-Host "请选择下载模式（直接回车默认 [1]）：" -ForegroundColor Yellow
        Write-Host "  [1] 极速下载：最佳画质 MP4（自动合并音视频 + 封面/元数据）"
        Write-Host "  [2] 可视化下载工作台（一站式：选画质/编码 + 多P选集 + 单语/双语字幕压制）" -ForegroundColor Cyan
        Write-Host "  [3] 省空间：最高 1080P MP4"
        Write-Host "  [4] 仅提取音频：MP3 最高音质"
        Write-Host "  [5] 仅下载当前单 P / 单集（不下载合集/列表）"
        Write-Host "  [6] 仅下载纯视频（无音频，最高画质画面）"
        Write-Host "  [0] 取消返回"
        Write-Host ""

        $mode = (Read-Host "模式编号 [默认 1]").Trim()
        if ([string]::IsNullOrEmpty($mode)) { $mode = '1' }
        if ($mode -eq '0') { return }

        $result = $null
        if ($mode -eq '2') {
            $result = Invoke-StudioDownload -url $url -site $site -state $state -ctx $ctx
        } else {
            $recFile = Join-Path $BaseDir ("_dl_rec_{0}.txt" -f $PID)
            if (Test-Path -LiteralPath $recFile) { Remove-Item -LiteralPath $recFile -Force -ErrorAction SilentlyContinue }
            try {
                $dl = [System.Collections.Generic.List[string]]::new()
                $dl.AddRange($ctx.BaseArgs)
                if ($mode -in @('1','3','4','6') -and $url -match '(?i)youtube\.com/watch\?(?:[^#]*&)?v=[A-Za-z0-9_-]+' -and $url -match '(?i)[?&]list=RD') {
                    Write-Host "[提示] 检测到 YouTube 自动混音电台链接 (list=RD...)，已自动仅下载当前单视频（如需整张列表请选 [2] 可视化工作台）。" -ForegroundColor DarkCyan
                    $dl.Add('--no-playlist')
                }
                switch ($mode) {
                    '1' { }
                    '3' { $dl.AddRange([string[]]@('-f', 'bv*[height<=1080]+ba/b[height<=1080]/bv*+ba/b')) }
                    '4' { $dl.AddRange([string[]]@('-x', '--audio-format', 'mp3', '--audio-quality', '0')) }
                    '5' { $dl.Add('--no-playlist') }
                    '6' { $dl.AddRange($VideoOnlyTitle); $dl.AddRange([string[]]@('-f', 'bv*[acodec=none]/bv*')) }
                    default { Write-Host "无效选项，已取消。" -ForegroundColor Red; return }
                }
                $dl.AddRange([string[]]@('--print-to-file', 'after_move:[%(filepath|null)j,%(webpage_url|null)j]', $recFile, $url))
                Write-Host "`n开始下载（过程中随时按 Esc 或 Ctrl+C 可立即急停并取消）..." -ForegroundColor Cyan
                Write-Host "------------------------------------------------------------" -ForegroundColor DarkGray
                $dlExit = Invoke-YtDlpWithProgress -ytArgs $dl.ToArray() -barLabel '下载'
                Write-Host "------------------------------------------------------------" -ForegroundColor DarkGray
                $result = if ($dlExit -eq -99 -or $script:CancelRequested) { $null } else { ($dlExit -eq 0) }
                if ($result -eq $true) {
                    if ($mode -eq '6') { $result = Strip-AudioTracksFromRecord -recordFile $recFile -fallbackUrl $url }
                    Write-UrlShortcutsFromRecord -recordFile $recFile -fallbackUrl $url -state $state
                }
            } finally {
                if (Test-Path -LiteralPath $recFile) { Remove-Item -LiteralPath $recFile -Force -ErrorAction SilentlyContinue }
            }
        }

        if ($script:CancelRequested) {
            Clear-PartialDownloadFiles -dirs @($ctx.EffectiveDownloadDir) -sinceTime $sessionStart
            Write-Host "[已取消] 当前任务已急停取消，已安全返回主界面。" -ForegroundColor Yellow
        } elseif ($result -eq $true) {
            Write-Host "[完成] 已保存到: $($ctx.EffectiveDownloadDir)" -ForegroundColor Green
        } elseif ($result -eq $false) {
            Write-Host "[失败] 下载未成功完成。" -ForegroundColor Red
            Show-DownloadFailureHint $site $state
        }
        $shouldPause = $true
    } finally {
        Dispose-YtDlpContext $ctx
    }
    if ($shouldPause) {
        Write-Host ""
        Read-Host "按回车键继续"
    }
}

function Find-BestTrackByLangGroup($tracks, [string]$langGroup) {
    if (-not $tracks -or $tracks.Count -eq 0 -or [string]::IsNullOrEmpty($langGroup)) { return $null }
    $patterns = switch ($langGroup) {
        'zh-hans' { @('(?i)^(zh-hans|zh-cn|zh)$', '(?i)^zh-hans', '(?i)^ai-zh$', '(?i)^zh') }
        'zh-hant' { @('(?i)^(zh-hant|zh-tw|zh-hk)', '(?i)^zh') }
        'en'      { @('(?i)^(en|en-orig|en-us|en-gb)$', '(?i)^en', '(?i)^ai-en$') }
        'ja'      { @('(?i)^(ja|ja-jp)$', '(?i)^ja', '(?i)^ai-ja$') }
        'ko'      { @('(?i)^(ko|ko-kr)$', '(?i)^ko', '(?i)^ai-ko$') }
        default   { @() }
    }
    foreach ($pat in $patterns) {
        $hit = $tracks | Where-Object { $_.Code -match $pat } | Select-Object -First 1
        if ($hit) { return $hit }
    }
    return $null
}

# yt-dlp otherwise discards the selected audio when the video already has one.
function Add-SelectedAudioMapping($target, $selection) {
    if ($selection.ReplaceEmbeddedAudio) {
        $target.AddRange([string[]]@('--audio-multistreams', '--postprocessor-args', 'Merger+ffmpeg_o:-map -0:a?'))
    }
}

function Build-BatchFormatSpec([int]$resIdx, [int]$vCodecIdx, [int]$aCodecIdx) {
    # $resIdx: 0=不限, 1=4K(2160), 2=2K(1440), 3=1080P, 4=720P, 5=仅纯音频
    # $vCodecIdx: 0=最佳, 1=H.264, 2=H.265, 3=AV1, 4=VP9
    # $aCodecIdx: 0=最佳, 1=AAC/M4A, 2=Opus, 3=FLAC无损, 4=不要音频(纯视频)
    $aFilter = switch ($aCodecIdx) {
        1 { 'ba[acodec^=mp4a]/ba[ext=m4a]/ba' }
        2 { 'ba[acodec^=opus]/ba' }
        3 { 'ba[acodec^=flac]/ba[ext=flac]/ba' }
        4 { '' }
        default { 'ba' }
    }
    if ($resIdx -eq 5) {
        return $(if ($aFilter) { $aFilter } else { 'ba/b' })
    }

    $hCap = switch ($resIdx) {
        1 { '[height<=2160]' }
        2 { '[height<=1440]' }
        3 { '[height<=1080]' }
        4 { '[height<=720]' }
        default { '' }
    }
    $vCandidates = @(switch ($vCodecIdx) {
        1 { @("bv*$hCap[vcodec^=avc1]", "bv*$hCap[vcodec^=h264]", "bv*$hCap") }
        2 { @("bv*$hCap[vcodec^=hev1]", "bv*$hCap[vcodec^=hvc1]", "bv*$hCap[vcodec^=hevc]", "bv*$hCap") }
        3 { @("bv*$hCap[vcodec^=av01]", "bv*$hCap[vcodec^=av1]", "bv*$hCap") }
        4 { @("bv*$hCap[vcodec^=vp9]",  "bv*$hCap[vcodec^=vp09]", "bv*$hCap") }
        default { @("bv*$hCap") }
    })

    if ($aCodecIdx -eq 4) {
        $seenV = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
        $uniqV = [System.Collections.Generic.List[string]]::new()
        foreach ($x in $vCandidates) {
            $noAud = "${x}[acodec=none]"
            if ($seenV.Add($noAud)) { $uniqV.Add($noAud) }
        }
        foreach ($x in (@($vCandidates) + @('bv*[acodec=none]', 'bv*'))) { if ($seenV.Add($x)) { $uniqV.Add($x) } }
        return ($uniqV -join '/')
    }

    $aPrimary = switch ($aCodecIdx) {
        1 { 'ba[acodec^=mp4a]' }
        2 { 'ba[acodec^=opus]' }
        3 { 'ba[acodec^=flac]' }
        default { 'ba' }
    }
    $seenF = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    $parts = [System.Collections.Generic.List[string]]::new()
    foreach ($vc in $vCandidates) {
        if ($seenF.Add("$vc+$aPrimary")) { $parts.Add("$vc+$aPrimary") }
        if ($aPrimary -ne 'ba' -and $seenF.Add("$vc+ba")) { $parts.Add("$vc+ba") }
    }
    if ($hCap -and $seenF.Add("b$hCap")) { $parts.Add("b$hCap") }
    if ($seenF.Add('bv*+ba')) { $parts.Add('bv*+ba') }
    if ($seenF.Add('b'))      { $parts.Add('b') }
    return ($parts -join '/')
}

function New-TrackPickerView([scriptblock]$onApply, [scriptblock]$onCancel, [string]$applyText = '应用到此链接', [string]$cancelText = '返回列表') {
    $panel = New-Object System.Windows.Forms.TableLayoutPanel
    $panel.Dock = 'Fill'
    $panel.BackColor = [System.Drawing.Color]::FromArgb(248, 249, 251)
    $panel.ColumnCount = 1; $panel.RowCount = 4
    [void]$panel.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 100)))
    [void]$panel.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::AutoSize)))
    [void]$panel.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Percent, 100)))
    [void]$panel.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::AutoSize)))
    [void]$panel.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::AutoSize)))

    $bPad = New-Object System.Windows.Forms.Padding((Scale-Px 8), (Scale-Px 3), (Scale-Px 8), (Scale-Px 3))

    # Top bar inside embedded view
    $topRow = New-Object System.Windows.Forms.TableLayoutPanel
    $topRow.Dock = 'Fill'; $topRow.AutoSize = $true; $topRow.ColumnCount = 2; $topRow.Margin = New-Object System.Windows.Forms.Padding(0, 0, 0, (Scale-Px 8))
    [void]$topRow.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::AutoSize)))
    [void]$topRow.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 100)))

    $btnBack = New-Object System.Windows.Forms.Button; $btnBack.Text = '返回列表'; $btnBack.AutoSize = $true; $btnBack.Padding = $bPad
    $btnBack.Margin = New-Object System.Windows.Forms.Padding(0, (Scale-Px 2), (Scale-Px 12), 0)

    $hdr = New-Object System.Windows.Forms.FlowLayoutPanel; $hdr.Dock = 'Fill'; $hdr.FlowDirection = 'TopDown'; $hdr.AutoSize = $true
    $lblT = New-Object System.Windows.Forms.Label; $lblT.AutoSize = $true
    $lblT.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 10, [System.Drawing.FontStyle]::Bold); $lblT.ForeColor = [System.Drawing.Color]::FromArgb(25, 35, 50)
    $lblU = New-Object System.Windows.Forms.Label; $lblU.AutoSize = $true; $lblU.ForeColor = [System.Drawing.Color]::FromArgb(95, 105, 120); $lblU.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 8.8)
    $hdr.Controls.AddRange(@($lblT, $lblU))
    $topRow.Controls.Add($btnBack, 0, 0); $topRow.Controls.Add($hdr, 1, 0)
    $panel.Controls.Add($topRow, 0, 0)

    # Center Video + Audio Split Panel
    $split = New-Object System.Windows.Forms.TableLayoutPanel
    $split.Dock = 'Fill'; $split.ColumnCount = 1; $split.RowCount = 2
    [void]$split.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 100)))
    [void]$split.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Percent, 58)))
    [void]$split.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Percent, 42)))

    $grpV = New-Object System.Windows.Forms.GroupBox
    $grpV.Text = '视频 (0)'
    $grpV.Dock = 'Fill'; $grpV.Padding = New-Object System.Windows.Forms.Padding((Scale-Px 8), (Scale-Px 6), (Scale-Px 8), (Scale-Px 8)); $grpV.ForeColor = [System.Drawing.Color]::FromArgb(30, 60, 110)

    $gridV = New-StyledGrid @(
        @{ Name = 'Qual';  Header = '画质'; Weight = 32 },
        @{ Name = 'Codec'; Header = '编码'; Weight = 36 },
        @{ Name = 'Size';  Header = '大小'; Fit = $true; MinW = 86 },
        @{ Name = 'Rate';  Header = '码率'; Fit = $true; MinW = 68 },
        @{ Name = 'Fid';   Header = 'ID';   Fit = $true; MinW = 64 }
    )
    $grpV.Controls.Add($gridV)

    $grpA = New-Object System.Windows.Forms.GroupBox
    $grpA.Text = '音频 (0)'
    $grpA.Dock = 'Fill'; $grpA.Padding = New-Object System.Windows.Forms.Padding((Scale-Px 8), (Scale-Px 6), (Scale-Px 8), (Scale-Px 8)); $grpA.ForeColor = [System.Drawing.Color]::FromArgb(30, 60, 110)

    $gridA = New-StyledGrid @(
        @{ Name = 'Desc'; Header = '音轨'; Weight = 60 },
        @{ Name = 'Ext';  Header = '格式'; Fit = $true; MinW = 58 },
        @{ Name = 'Size'; Header = '大小'; Fit = $true; MinW = 86 },
        @{ Name = 'Rate'; Header = '码率'; Fit = $true; MinW = 68 },
        @{ Name = 'Fid';  Header = 'ID';   Fit = $true; MinW = 64 }
    )
    $grpA.Controls.Add($gridA)

    $split.Controls.Add($grpV, 0, 0); $split.Controls.Add($grpA, 0, 1)
    $panel.Controls.Add($split, 0, 1)

    # Quick Buttons Bar
    $qBar = New-Object System.Windows.Forms.FlowLayoutPanel; $qBar.Dock = 'Fill'; $qBar.AutoSize = $true; $qBar.Margin = New-Object System.Windows.Forms.Padding(0, (Scale-Px 6), 0, (Scale-Px 4))
    $btnBestH264 = New-Object System.Windows.Forms.Button; $btnBestH264.Text = '最佳 H.264'; $btnBestH264.AutoSize = $true; $btnBestH264.Padding = $bPad
    $btnBestH265 = New-Object System.Windows.Forms.Button; $btnBestH265.Text = '最佳 H.265/AV1'; $btnBestH265.AutoSize = $true; $btnBestH265.Padding = $bPad
    $btnOnlyVid  = New-Object System.Windows.Forms.Button; $btnOnlyVid.Text  = '只要画面'; $btnOnlyVid.AutoSize = $true; $btnOnlyVid.Padding = $bPad
    $btnOnlyAud  = New-Object System.Windows.Forms.Button; $btnOnlyAud.Text  = '只要声音'; $btnOnlyAud.AutoSize = $true; $btnOnlyAud.Padding = $bPad
    $chkMp3      = New-Object System.Windows.Forms.CheckBox; $chkMp3.Text = '转 MP3'; $chkMp3.AutoSize = $true; $chkMp3.Margin = New-Object System.Windows.Forms.Padding((Scale-Px 10), (Scale-Px 6), 0, 0)
    $qBar.Controls.AddRange(@($btnBestH264, $btnBestH265, $btnOnlyVid, $btnOnlyAud, $chkMp3))
    $panel.Controls.Add($qBar, 0, 2)

    # Bottom Bar
    $bot = New-Object System.Windows.Forms.TableLayoutPanel; $bot.Dock = 'Fill'; $bot.AutoSize = $true; $bot.ColumnCount = 2; $bot.Margin = New-Object System.Windows.Forms.Padding(0, (Scale-Px 6), 0, 0)
    [void]$bot.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 100)))
    [void]$bot.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::AutoSize)))
    $lblPick = New-Object System.Windows.Forms.Label; $lblPick.Dock = 'Fill'; $lblPick.TextAlign = 'MiddleLeft'; $lblPick.ForeColor = [System.Drawing.Color]::FromArgb(30, 60, 110); $lblPick.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9.2, [System.Drawing.FontStyle]::Bold)
    $rBtns = New-Object System.Windows.Forms.FlowLayoutPanel; $rBtns.Dock = 'Fill'; $rBtns.FlowDirection = 'RightToLeft'; $rBtns.WrapContents = $false; $rBtns.AutoSize = $true
    $btnCan = New-Object System.Windows.Forms.Button; $btnCan.Text = $cancelText; $btnCan.Size = New-Object System.Drawing.Size((Scale-Px 96), (Scale-Px 38))
    $btnApp = New-Object System.Windows.Forms.Button; $btnApp.Text = $applyText; $btnApp.Size = New-Object System.Drawing.Size((Scale-Px 148), (Scale-Px 38))
    $btnApp.BackColor = [System.Drawing.Color]::FromArgb(25, 118, 210); $btnApp.ForeColor = [System.Drawing.Color]::White; $btnApp.FlatStyle = 'Flat'; $btnApp.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9.5, [System.Drawing.FontStyle]::Bold)
    $rBtns.Controls.AddRange(@($btnCan, $btnApp))
    $bot.Controls.Add($lblPick, 0, 0); $bot.Controls.Add($rBtns, 1, 0)
    $panel.Controls.Add($bot, 0, 3)

    # Single-selection sync per grid (clicking a row selects only that row)
    $syncPick = {
        $selV = $null; $selA = $null
        foreach ($r in $gridV.Rows) {
            if ([bool]$r.Cells[0].Value) { $selV = $r.Tag; $r.DefaultCellStyle.BackColor = [System.Drawing.Color]::FromArgb(232, 245, 233) }
            else { $r.DefaultCellStyle.BackColor = [System.Drawing.Color]::Empty }
        }
        foreach ($r in $gridA.Rows) {
            if ([bool]$r.Cells[0].Value) { $selA = $r.Tag; $r.DefaultCellStyle.BackColor = [System.Drawing.Color]::FromArgb(232, 245, 233) }
            else { $r.DefaultCellStyle.BackColor = [System.Drawing.Color]::Empty }
        }
        $chkMp3.Enabled = ($null -eq $selV -and $null -ne $selA)
        if ($selV -and $selA -and -not $selV.HasAudio) {
            $lblPick.Text = "已选: $($selV.DisplayQuality) [$($selV.CodecShort)] + $($selA.CodecShort)  (ID: $($selV.FormatId)+$($selA.FormatId))"
        } elseif ($selV) {
            $lblPick.Text = "已选: $($selV.DisplayQuality) [$($selV.CodecShort)]$(if (-not $selV.HasAudio) { ' [无音轨]' })  (ID: $($selV.FormatId))"
        } elseif ($selA) {
            $lblPick.Text = "已选纯音频: $($selA.CodecShort) ($($selA.BitrateText))$(if ($chkMp3.Checked) { ' -> MP3' })  (ID: $($selA.FormatId))"
        } else {
            $lblPick.Text = '请至少勾选 1 条视频源或音频源'
        }
        $btnApp.Enabled = ($null -ne $selV -or $null -ne $selA)
    }.GetNewClosure()

    $bindSingleSelect = {
        param($g)
        $g.Add_CellClick({
            param($s, $e)
            if ($e.RowIndex -lt 0) { return }
            $target = $s.Rows[$e.RowIndex]
            $newVal = if ($e.ColumnIndex -eq 0) { [bool]$target.Cells[0].Value } else { -not ([bool]$target.Cells[0].Value) }
            foreach ($r in $s.Rows) { $r.Cells[0].Value = $false }
            $target.Cells[0].Value = $newVal
            $s.EndEdit() | Out-Null
            & $syncPick
        }.GetNewClosure())
        $g.Add_CurrentCellDirtyStateChanged({
            param($s, $e)
            if ($s.IsCurrentCellDirty) {
                $idx = $s.CurrentCell.RowIndex
                $s.CommitEdit([System.Windows.Forms.DataGridViewDataErrorContexts]::Commit) | Out-Null
                $v = [bool]$s.Rows[$idx].Cells[0].Value
                if ($v) {
                    for ($k = 0; $k -lt $s.Rows.Count; $k++) { if ($k -ne $idx) { $s.Rows[$k].Cells[0].Value = $false } }
                }
                & $syncPick
            }
        }.GetNewClosure())
    }
    & $bindSingleSelect $gridV
    & $bindSingleSelect $gridA

    $btnBestH264.Add_Click({
        $hit = $false
        foreach ($r in $gridV.Rows) { $m = (-not $hit -and $r.Tag.CodecFamily -eq 'H264'); $r.Cells[0].Value = $m; if ($m) { $hit = $true } }
        if (-not $hit -and $gridV.Rows.Count -gt 0) { $gridV.Rows[0].Cells[0].Value = $true }
        for ($i = 0; $i -lt $gridA.Rows.Count; $i++) { $gridA.Rows[$i].Cells[0].Value = ($i -eq 0) }
        & $syncPick
    }.GetNewClosure())
    $btnBestH265.Add_Click({
        $hit = $false
        foreach ($r in $gridV.Rows) { $m = (-not $hit -and $r.Tag.CodecFamily -in @('H265', 'AV1')); $r.Cells[0].Value = $m; if ($m) { $hit = $true } }
        if (-not $hit -and $gridV.Rows.Count -gt 0) { $gridV.Rows[0].Cells[0].Value = $true }
        for ($i = 0; $i -lt $gridA.Rows.Count; $i++) { $gridA.Rows[$i].Cells[0].Value = ($i -eq 0) }
        & $syncPick
    }.GetNewClosure())
    $btnOnlyVid.Add_Click({
        $anyV = $false
        foreach ($r in $gridV.Rows) { if ([bool]$r.Cells[0].Value) { $anyV = $true; break } }
        if (-not $anyV -and $gridV.Rows.Count -gt 0) { $gridV.Rows[0].Cells[0].Value = $true }
        foreach ($r in $gridA.Rows) { $r.Cells[0].Value = $false }
        & $syncPick
    }.GetNewClosure())
    $btnOnlyAud.Add_Click({
        foreach ($r in $gridV.Rows) { $r.Cells[0].Value = $false }
        for ($i = 0; $i -lt $gridA.Rows.Count; $i++) { $gridA.Rows[$i].Cells[0].Value = ($i -eq 0) }
        & $syncPick
    }.GetNewClosure())
    $chkMp3.Add_CheckedChanged($syncPick)

    $buildSelection = {
        $vPick = ($gridV.Rows | Where-Object { [bool]$_.Cells[0].Value } | Select-Object -First 1)
        $aPick = ($gridA.Rows | Where-Object { [bool]$_.Cells[0].Value } | Select-Object -First 1)
        $vObj  = if ($vPick) { $vPick.Tag } else { $null }
        $aObj  = if ($aPick) { $aPick.Tag } else { $null }
        if ($null -eq $vObj -and $null -eq $aObj) { return $null }

        $spec = ''; $sum = ''; $isAudOnly = $false; $isVidOnly = $false
        if ($vObj -and $aObj -and $aObj.CodecRaw -ne 'embedded') {
            $spec = "$($vObj.FormatId)+$($aObj.FormatId)"
            $sum  = "[手动] $($vObj.DisplayQuality) [$($vObj.CodecShort)] + $($aObj.CodecShort) ($spec)"
        } elseif ($vObj) {
            $spec = $vObj.FormatId
            $isVidOnly = ($null -eq $aObj -or ($aObj.CodecRaw -eq 'embedded' -and -not $vObj.HasAudio))
            $sum  = "[手动$(if ($isVidOnly) { '纯视频' })] $($vObj.DisplayQuality) [$($vObj.CodecShort)] ($spec)"
        } elseif ($aObj) {
            $spec = $aObj.FormatId
            $isAudOnly = $true
            $sum  = "[手动纯音] $($aObj.CodecShort) ($($aObj.BitrateText))$(if ($chkMp3.Checked) { ' -> MP3' }) ($spec)"
        }
        return [PSCustomObject]@{
            FormatSpec           = $spec
            ReplaceEmbeddedAudio = ($vObj -and $vObj.HasAudio -and $aObj -and $aObj.CodecRaw -ne 'embedded')
            Summary              = $sum
            IsAudioOnly          = $isAudOnly
            IsVideoOnly          = $isVidOnly
            AudioMp3             = ($isAudOnly -and $chkMp3.Checked)
            NeedsAudioExtract    = ($isAudOnly -and $aObj -and $aObj.CodecRaw -eq 'embedded')
        }
    }.GetNewClosure()

    $loadData = {
        param($parsed, [string]$site, [string]$url, $existingTrack)
        $meta = @(); if ($parsed.Uploader) { $meta += "作者: $($parsed.Uploader)" }; if ($parsed.Duration) { $meta += "时长: $($parsed.Duration)" }
        $lblT.Text = "[$site] $($parsed.Title)$(if ($meta.Count -gt 0) { "   ($($meta -join ' | '))" })"
        $lblU.Text = $url
        $grpV.Text = "视频 ($($parsed.Videos.Count))"
        $grpA.Text = "音频 ($($parsed.Audios.Count))"
        $gridV.Rows.Clear()
        $gridA.Rows.Clear()

        $wantVId = ''; $wantAId = ''
        $hasExisting = ($null -ne $existingTrack -and -not [string]::IsNullOrWhiteSpace([string]$existingTrack.FormatSpec))
        if ($hasExisting) {
            $sp = ([string]$existingTrack.FormatSpec).Split('+')
            if ($existingTrack.IsAudioOnly) { $wantAId = $sp[0] }
            elseif ($sp.Count -ge 2) { $wantVId = $sp[0]; $wantAId = $sp[1] }
            else { $wantVId = $sp[0] }
        }
        for ($i = 0; $i -lt $parsed.Videos.Count; $i++) {
            $v = $parsed.Videos[$i]
            $sel = if ($hasExisting) { ($v.FormatId -eq $wantVId) } else { ($i -eq 0) }
            $ri = $gridV.Rows.Add($sel, $v.DisplayQuality, $v.CodecDesc, $v.SizeText, $v.BitrateText, $v.FormatId)
            $gridV.Rows[$ri].Tag = $v
            $gridV.Rows[$ri].Cells['Codec'].ToolTipText = "编码: $($v.CodecRaw) | 协议: $($v.Protocol) | 格式: $($v.Ext)"
        }
        for ($i = 0; $i -lt $parsed.Audios.Count; $i++) {
            $a = $parsed.Audios[$i]
            $sel = if ($hasExisting) { ($a.FormatId -eq $wantAId) } else { ($i -eq 0) }
            $tagA = if ($i -eq 0) { "[最高] $($a.CodecDesc)" } else { $a.CodecDesc }
            $ri = $gridA.Rows.Add($sel, $tagA, $a.Ext, $a.SizeText, $a.BitrateText, $a.FormatId)
            $gridA.Rows[$ri].Tag = $a
            $gridA.Rows[$ri].Cells['Desc'].ToolTipText = "编码: $($a.CodecRaw) | 协议: $($a.Protocol)"
        }
        $chkMp3.Checked = [bool]($hasExisting -and $existingTrack.AudioMp3)
        & $syncPick
    }.GetNewClosure()

    $btnBack.Add_Click({ & $onCancel }.GetNewClosure())
    $btnCan.Add_Click({ & $onCancel }.GetNewClosure())
    $btnApp.Add_Click({
        $picked = & $buildSelection
        if ($picked) { & $onApply $picked }
    }.GetNewClosure())

    return [PSCustomObject]@{
        Panel    = $panel
        GridV    = $gridV
        GridA    = $gridA
        BtnBack  = $btnBack
        BtnApply = $btnApp
        BtnCancel = $btnCan
        Load     = $loadData
    }
}

function Show-TrackPickerDialog($parsed, [string]$site, [string]$url) {
    Initialize-WinForms
    $form = New-StyledForm "选视频和音频 - $site" 1100 720 880 580
    $form.Padding = New-Object System.Windows.Forms.Padding((Scale-Px 14), (Scale-Px 12), (Scale-Px 14), (Scale-Px 12))
    $chosen = [ref]$null
    $view = New-TrackPickerView -applyText '确定' -cancelText '取消' `
        -onApply  { param($p); $chosen.Value = $p; $form.DialogResult = 'OK'; $form.Close() }.GetNewClosure() `
        -onCancel { $form.DialogResult = 'Cancel'; $form.Close() }.GetNewClosure()
    $view.BtnBack.Visible = $false
    $form.Controls.Add($view.Panel)
    & $view.Load $parsed $site $url $null
    $ok = ($form.ShowDialog() -eq 'OK')
    $form.Dispose()
    if ($ok) { return $chosen.Value }
    return $null
}

function Show-BatchStudioGui([string[]]$urls, $state) {
    Initialize-WinForms
    $encoders = @(Get-AvailableEncoders)
    $total    = $urls.Count

    $form = New-StyledForm "批量下载 ($total 个链接)" 1180 820 960 680

    $root = New-Object System.Windows.Forms.TableLayoutPanel
    $root.Dock = 'Fill'; $root.Padding = New-Object System.Windows.Forms.Padding((Scale-Px 14), (Scale-Px 12), (Scale-Px 14), (Scale-Px 12))
    $root.ColumnCount = 1; $root.RowCount = 3
    [void]$root.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 100)))
    [void]$root.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::AutoSize)))
    [void]$root.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Percent, 100)))
    [void]$root.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::AutoSize)))
    $form.Controls.Add($root)

    # Header
    $hdr = New-Object System.Windows.Forms.FlowLayoutPanel
    $hdr.Dock = 'Fill'; $hdr.FlowDirection = 'TopDown'; $hdr.AutoSize = $true; $hdr.Margin = New-Object System.Windows.Forms.Padding(0, 0, 0, (Scale-Px 8))
    $lblTitle = New-Object System.Windows.Forms.Label; $lblTitle.AutoSize = $true
    $lblTitle.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 10.5, [System.Drawing.FontStyle]::Bold)
    $lblTitle.ForeColor = [System.Drawing.Color]::FromArgb(25, 35, 50)
    $lblTitle.Text = "批量下载 · 共 $total 个链接"
    $lblSubHdr = New-Object System.Windows.Forms.Label; $lblSubHdr.AutoSize = $true
    $lblSubHdr.ForeColor = if ($script:BiliAccount -and $script:BiliAccount.IsLogin -eq $false) { [System.Drawing.Color]::FromArgb(190, 40, 40) } else { [System.Drawing.Color]::FromArgb(85, 95, 110) }
    $lblSubHdr.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 8.8)
    $lblSubHdr.Text = "保存到：$($state.DownloadDir)   |   B站：$(if ($script:BiliAccount) { $script:BiliAccount.ShortTag } else { '未核验' })"
    $hdr.Controls.AddRange(@($lblTitle, $lblSubHdr))
    $root.Controls.Add($hdr, 0, 0)

    # Center Host Panel (switches cleanly between 3-Tab Studio and In-Window Track Picker — zero popup-on-popup!)
    $centerHost = New-Object System.Windows.Forms.Panel
    $centerHost.Dock = 'Fill'
    $root.Controls.Add($centerHost, 0, 1)

    # 3-Tab Studio
    $tabs = New-Object System.Windows.Forms.TabControl
    $tabs.Dock = 'Fill'; $tabs.Padding = New-Object System.Drawing.Point((Scale-Px 14), (Scale-Px 6))
    $tabs.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9.5)

    $tabUrls = New-Object System.Windows.Forms.TabPage; $tabUrls.Text = "1. 链接列表 ($total)"; $tabUrls.BackColor = [System.Drawing.Color]::FromArgb(248, 249, 251)
    $tabQual = New-Object System.Windows.Forms.TabPage; $tabQual.Text = "2. 画质规则";           $tabQual.BackColor = [System.Drawing.Color]::FromArgb(248, 249, 251); $tabQual.AutoScroll = $true
    $tabSub  = New-Object System.Windows.Forms.TabPage; $tabSub.Text  = "3. 字幕";               $tabSub.BackColor  = [System.Drawing.Color]::FromArgb(248, 249, 251); $tabSub.AutoScroll  = $true
    [void]$tabs.TabPages.AddRange(@($tabUrls, $tabQual, $tabSub))
    $centerHost.Controls.Add($tabs)

    $bPad = New-Object System.Windows.Forms.Padding((Scale-Px 8), (Scale-Px 3), (Scale-Px 8), (Scale-Px 3))

    # ================= TAB 1: 链接列表 =================
    $uLayout = New-Object System.Windows.Forms.TableLayoutPanel
    $uLayout.Dock = 'Fill'; $uLayout.Padding = New-Object System.Windows.Forms.Padding((Scale-Px 10), (Scale-Px 8), (Scale-Px 10), (Scale-Px 8))
    $uLayout.ColumnCount = 1; $uLayout.RowCount = 3
    [void]$uLayout.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 100)))
    [void]$uLayout.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::AutoSize)))
    [void]$uLayout.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Percent, 100)))
    [void]$uLayout.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::AutoSize)))
    $tabUrls.Controls.Add($uLayout)

    $uBar = New-Object System.Windows.Forms.FlowLayoutPanel; $uBar.Dock = 'Fill'; $uBar.AutoSize = $true; $uBar.Margin = New-Object System.Windows.Forms.Padding(0, 0, 0, (Scale-Px 6))
    $btnUAll  = New-Object System.Windows.Forms.Button; $btnUAll.Text = '全选'; $btnUAll.AutoSize = $true; $btnUAll.Padding = $bPad
    $btnUNone = New-Object System.Windows.Forms.Button; $btnUNone.Text = '全不选'; $btnUNone.AutoSize = $true; $btnUNone.Padding = $bPad
    $btnUInv  = New-Object System.Windows.Forms.Button; $btnUInv.Text = '反选'; $btnUInv.AutoSize = $true; $btnUInv.Padding = $bPad
    $btnPickTrack = New-Object System.Windows.Forms.Button; $btnPickTrack.Text = '单独选轨'; $btnPickTrack.AutoSize = $true; $btnPickTrack.Padding = $bPad
    $btnPickTrack.BackColor = [System.Drawing.Color]::FromArgb(230, 242, 255); $btnPickTrack.ForeColor = [System.Drawing.Color]::FromArgb(15, 75, 160); $btnPickTrack.FlatStyle = 'Flat'
    $btnResetTrack = New-Object System.Windows.Forms.Button; $btnResetTrack.Text = '恢复默认'; $btnResetTrack.AutoSize = $true; $btnResetTrack.Padding = $bPad
    $btnProbeTitles = New-Object System.Windows.Forms.Button; $btnProbeTitles.Text = '获取标题'; $btnProbeTitles.AutoSize = $true; $btnProbeTitles.Padding = $bPad
    $lblBatchNotice = New-Object System.Windows.Forms.Label; $lblBatchNotice.AutoSize = $true; $lblBatchNotice.Visible = $false
    $lblBatchNotice.ForeColor = [System.Drawing.Color]::FromArgb(190, 40, 40); $lblBatchNotice.Margin = New-Object System.Windows.Forms.Padding((Scale-Px 8), (Scale-Px 6), 0, 0)
    $uBar.Controls.AddRange(@($btnUAll, $btnUNone, $btnUInv, $btnPickTrack, $btnResetTrack, $btnProbeTitles, $lblBatchNotice))
    $uLayout.Controls.Add($uBar, 0, 0)

    $gridUrls = New-StyledGrid @(
        @{ Name = 'Idx';   Header = '#';    Fit = $true; MinW = 54 },
        @{ Name = 'Site';  Header = '平台'; Fit = $true; MinW = 78 },
        @{ Name = 'Url';   Header = '链接'; Weight = 42 },
        @{ Name = 'Title'; Header = '标题'; Weight = 28 },
        @{ Name = 'Track'; Header = '轨道'; Weight = 30 }
    )
    for ($i = 0; $i -lt $total; $i++) {
        $u = $urls[$i]
        $s = Detect-Site $u
        $ri = $gridUrls.Rows.Add($true, "#$($i + 1)", $s, $u, '未获取', '默认规则（双击可单选）')
        $gridUrls.Rows[$ri].Tag = [PSCustomObject]@{ Url = $u; Site = $s; Parsed = $null; CustomTrack = $null }
    }
    $uLayout.Controls.Add($gridUrls, 0, 1)

    $uOpt = New-Object System.Windows.Forms.FlowLayoutPanel; $uOpt.Dock = 'Fill'; $uOpt.AutoSize = $true; $uOpt.Margin = New-Object System.Windows.Forms.Padding(0, (Scale-Px 6), 0, 0)
    $chkNoPlaylist = New-Object System.Windows.Forms.CheckBox; $chkNoPlaylist.Text = '多P链接只下当前集'; $chkNoPlaylist.AutoSize = $true; $chkNoPlaylist.Checked = $true
    $uOpt.Controls.Add($chkNoPlaylist)
    $uLayout.Controls.Add($uOpt, 0, 2)

    # ================= TAB 2: 画质规则 =================
    $qLayout = New-Object System.Windows.Forms.TableLayoutPanel
    $qLayout.Dock = 'Top'; $qLayout.AutoSize = $true; $qLayout.Padding = New-Object System.Windows.Forms.Padding((Scale-Px 16), (Scale-Px 12), (Scale-Px 16), (Scale-Px 12))
    $qLayout.ColumnCount = 1; $qLayout.RowCount = 3
    [void]$qLayout.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 100)))
    for ($i = 0; $i -lt 3; $i++) { [void]$qLayout.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::AutoSize))) }
    $tabQual.Controls.Add($qLayout)

    $qQuick = New-Object System.Windows.Forms.FlowLayoutPanel; $qQuick.Dock = 'Fill'; $qQuick.AutoSize = $true; $qQuick.Margin = New-Object System.Windows.Forms.Padding(0, 0, 0, (Scale-Px 10))
    $lblQQ = New-Object System.Windows.Forms.Label; $lblQQ.Text = '快捷:'; $lblQQ.AutoSize = $true; $lblQQ.Margin = New-Object System.Windows.Forms.Padding(0, (Scale-Px 6), (Scale-Px 8), 0)
    $btnPreBest  = New-Object System.Windows.Forms.Button; $btnPreBest.Text  = '最高 MP4'; $btnPreBest.AutoSize = $true; $btnPreBest.Padding = $bPad
    $btnPreH264  = New-Object System.Windows.Forms.Button; $btnPreH264.Text  = 'H.264 + AAC'; $btnPreH264.AutoSize = $true; $btnPreH264.Padding = $bPad
    $btnPreH265  = New-Object System.Windows.Forms.Button; $btnPreH265.Text  = 'H.265'; $btnPreH265.AutoSize = $true; $btnPreH265.Padding = $bPad
    $btnPre1080  = New-Object System.Windows.Forms.Button; $btnPre1080.Text  = '最高 1080P'; $btnPre1080.AutoSize = $true; $btnPre1080.Padding = $bPad
    $btnPreVid   = New-Object System.Windows.Forms.Button; $btnPreVid.Text   = '只要画面'; $btnPreVid.AutoSize = $true; $btnPreVid.Padding = $bPad
    $btnPreAudio = New-Object System.Windows.Forms.Button; $btnPreAudio.Text = '只要声音 MP3'; $btnPreAudio.AutoSize = $true; $btnPreAudio.Padding = $bPad
    $qQuick.Controls.AddRange(@($lblQQ, $btnPreBest, $btnPreH264, $btnPreH265, $btnPre1080, $btnPreVid, $btnPreAudio))
    $qLayout.Controls.Add($qQuick, 0, 0)

    $grpQual = New-Object System.Windows.Forms.GroupBox
    $grpQual.Text = '统一规则'
    $grpQual.Dock = 'Fill'; $grpQual.AutoSize = $true; $grpQual.Padding = New-Object System.Windows.Forms.Padding((Scale-Px 14), (Scale-Px 10), (Scale-Px 14), (Scale-Px 12))
    $grpQual.ForeColor = [System.Drawing.Color]::FromArgb(30, 60, 110)

    $qTbl = New-Object System.Windows.Forms.TableLayoutPanel
    $qTbl.Dock = 'Fill'; $qTbl.AutoSize = $true; $qTbl.ColumnCount = 2; $qTbl.RowCount = 6
    [void]$qTbl.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::AutoSize)))
    [void]$qTbl.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 100)))
    for ($i = 0; $i -lt 6; $i++) { [void]$qTbl.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::AutoSize))) }

    function Add-BatchQualRow($rowIdx, [string]$lblText, $ctrl) {
        $l = New-Object System.Windows.Forms.Label; $l.Text = $lblText; $l.AutoSize = $true; $l.Anchor = 'Left'
        $l.Margin = New-Object System.Windows.Forms.Padding(0, (Scale-Px 8), (Scale-Px 14), (Scale-Px 8)); $l.ForeColor = [System.Drawing.Color]::FromArgb(35, 45, 60)
        $ctrl.Dock = 'Fill'; $ctrl.Margin = New-Object System.Windows.Forms.Padding((Scale-Px 4), (Scale-Px 5), (Scale-Px 4), (Scale-Px 5))
        $qTbl.Controls.Add($l, 0, $rowIdx); $qTbl.Controls.Add($ctrl, 1, $rowIdx)
    }

    $cmbRes = New-Object System.Windows.Forms.ComboBox; $cmbRes.DropDownStyle = 'DropDownList'
    $cmbRes.Items.AddRange(@('不限最高', '最高 4K', '最高 2K', '最高 1080P', '最高 720P', '不要画面（只要声音）'))
    $cmbRes.SelectedIndex = 0

    $cmbVCodec = New-Object System.Windows.Forms.ComboBox; $cmbVCodec.DropDownStyle = 'DropDownList'
    $cmbVCodec.Items.AddRange(@('自动', '优先 H.264', '优先 H.265', '优先 AV1', '优先 VP9'))
    $cmbVCodec.SelectedIndex = 0

    $cmbACodec = New-Object System.Windows.Forms.ComboBox; $cmbACodec.DropDownStyle = 'DropDownList'
    $cmbACodec.Items.AddRange(@('自动最高', '优先 AAC', '优先 Opus', '优先 FLAC', '不要声音（只要画面）'))
    $cmbACodec.SelectedIndex = 0

    $cmbContainer = New-Object System.Windows.Forms.ComboBox; $cmbContainer.DropDownStyle = 'DropDownList'
    $cmbContainer.Items.AddRange(@('MP4', 'MKV', '原格式'))
    $cmbContainer.SelectedIndex = 0

    $chkCustomFmt = New-Object System.Windows.Forms.CheckBox; $chkCustomFmt.Text = '手写 yt-dlp -f 规则'; $chkCustomFmt.AutoSize = $true; $chkCustomFmt.ForeColor = [System.Drawing.Color]::FromArgb(35, 45, 60)
    $txtCustomFmt = New-Object System.Windows.Forms.TextBox; $txtCustomFmt.Font = New-Object System.Drawing.Font('Consolas', 9.5); $txtCustomFmt.ReadOnly = $true

    Add-BatchQualRow 0 '分辨率上限:' $cmbRes
    Add-BatchQualRow 1 '视频编码:'   $cmbVCodec
    Add-BatchQualRow 2 '音频编码:'   $cmbACodec
    Add-BatchQualRow 3 '输出格式:'   $cmbContainer
    Add-BatchQualRow 4 '自定义:'     $chkCustomFmt
    Add-BatchQualRow 5 '-f 规则:'    $txtCustomFmt
    $grpQual.Controls.Add($qTbl)
    $qLayout.Controls.Add($grpQual, 0, 1)

    $qOpt = New-Object System.Windows.Forms.FlowLayoutPanel; $qOpt.Dock = 'Fill'; $qOpt.FlowDirection = 'TopDown'; $qOpt.AutoSize = $true; $qOpt.Margin = New-Object System.Windows.Forms.Padding((Scale-Px 4), (Scale-Px 10), 0, 0)
    $chkBatchMp3   = New-Object System.Windows.Forms.CheckBox; $chkBatchMp3.Text   = '只要声音时转 MP3'; $chkBatchMp3.AutoSize = $true; $chkBatchMp3.Checked = $true; $chkBatchMp3.Margin = New-Object System.Windows.Forms.Padding(0, (Scale-Px 3), 0, (Scale-Px 5))
    $chkSkipErr    = New-Object System.Windows.Forms.CheckBox; $chkSkipErr.Text    = '出错跳过继续'; $chkSkipErr.AutoSize = $true; $chkSkipErr.Checked = $true; $chkSkipErr.Margin = New-Object System.Windows.Forms.Padding(0, (Scale-Px 3), 0, (Scale-Px 5))
    $chkSiteFolder = New-Object System.Windows.Forms.CheckBox; $chkSiteFolder.Text = '按平台建文件夹'; $chkSiteFolder.AutoSize = $true; $chkSiteFolder.Checked = [bool]$state.SiteSubfolder; $chkSiteFolder.Margin = New-Object System.Windows.Forms.Padding(0, (Scale-Px 3), 0, (Scale-Px 5))
    $qOpt.Controls.AddRange(@($chkBatchMp3, $chkSkipErr, $chkSiteFolder))
    $qLayout.Controls.Add($qOpt, 0, 2)

    # ================= TAB 3: 字幕 =================
    $sLayout = New-Object System.Windows.Forms.TableLayoutPanel
    $sLayout.Dock = 'Top'; $sLayout.AutoSize = $true; $sLayout.Padding = New-Object System.Windows.Forms.Padding((Scale-Px 16), (Scale-Px 14), (Scale-Px 16), (Scale-Px 14))
    $sLayout.ColumnCount = 1; $sLayout.RowCount = 4
    [void]$sLayout.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 100)))
    for ($i = 0; $i -lt 4; $i++) { [void]$sLayout.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::AutoSize))) }
    $tabSub.Controls.Add($sLayout)

    $chkSubEnable = New-Object System.Windows.Forms.CheckBox; $chkSubEnable.AutoSize = $true
    $chkSubEnable.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 10, [System.Drawing.FontStyle]::Bold)
    $chkSubEnable.ForeColor = [System.Drawing.Color]::FromArgb(20, 95, 180)
    $chkSubEnable.Text = '批量加字幕'
    $chkSubEnable.Margin = New-Object System.Windows.Forms.Padding(0, 0, 0, (Scale-Px 10))
    $sLayout.Controls.Add($chkSubEnable, 0, 0)

    $sQuick = New-Object System.Windows.Forms.FlowLayoutPanel; $sQuick.Dock = 'Fill'; $sQuick.AutoSize = $true; $sQuick.Margin = New-Object System.Windows.Forms.Padding(0, 0, 0, (Scale-Px 12))
    $lblSQ = New-Object System.Windows.Forms.Label; $lblSQ.Text = '快捷:'; $lblSQ.AutoSize = $true; $lblSQ.Margin = New-Object System.Windows.Forms.Padding(0, (Scale-Px 6), (Scale-Px 8), 0)
    $btnBZhEn   = New-Object System.Windows.Forms.Button; $btnBZhEn.Text = '中英双语'; $btnBZhEn.AutoSize = $true; $btnBZhEn.Padding = $bPad
    $btnBZhJa   = New-Object System.Windows.Forms.Button; $btnBZhJa.Text = '中日双语'; $btnBZhJa.AutoSize = $true; $btnBZhJa.Padding = $bPad
    $btnBZhOnly = New-Object System.Windows.Forms.Button; $btnBZhOnly.Text = '只加中文'; $btnBZhOnly.AutoSize = $true; $btnBZhOnly.Padding = $bPad
    $btnBSubOff = New-Object System.Windows.Forms.Button; $btnBSubOff.Text = '关闭'; $btnBSubOff.AutoSize = $true; $btnBSubOff.Padding = $bPad
    $sQuick.Controls.AddRange(@($lblSQ, $btnBZhEn, $btnBZhJa, $btnBZhOnly, $btnBSubOff))
    $sLayout.Controls.Add($sQuick, 0, 1)

    $grpBSub = New-Object System.Windows.Forms.GroupBox
    $grpBSub.Text = '字幕设置'
    $grpBSub.Dock = 'Fill'; $grpBSub.AutoSize = $true; $grpBSub.Padding = New-Object System.Windows.Forms.Padding((Scale-Px 14), (Scale-Px 10), (Scale-Px 14), (Scale-Px 12))
    $grpBSub.ForeColor = [System.Drawing.Color]::FromArgb(30, 60, 110)

    $bSubTbl = New-Object System.Windows.Forms.TableLayoutPanel
    $bSubTbl.Dock = 'Fill'; $bSubTbl.AutoSize = $true; $bSubTbl.ColumnCount = 2; $bSubTbl.RowCount = 6
    [void]$bSubTbl.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::AutoSize)))
    [void]$bSubTbl.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 100)))
    for ($i = 0; $i -lt 6; $i++) { [void]$bSubTbl.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::AutoSize))) }

    function Add-BatchSubRow($rowIdx, [string]$lblText, $ctrl) {
        $l = New-Object System.Windows.Forms.Label; $l.Text = $lblText; $l.AutoSize = $true; $l.Anchor = 'Left'
        $l.Margin = New-Object System.Windows.Forms.Padding(0, (Scale-Px 8), (Scale-Px 14), (Scale-Px 8)); $l.ForeColor = [System.Drawing.Color]::FromArgb(35, 45, 60)
        $ctrl.Dock = 'Fill'; $ctrl.Margin = New-Object System.Windows.Forms.Padding((Scale-Px 4), (Scale-Px 6), (Scale-Px 4), (Scale-Px 6))
        $bSubTbl.Controls.Add($l, 0, $rowIdx); $bSubTbl.Controls.Add($ctrl, 1, $rowIdx)
    }

    $langCodes  = @('zh-hans', 'en', 'ja', 'ko', 'zh-hant')
    $langLabels = @('简体中文', '英语', '日语', '韩语', '繁体中文')

    $cmbBPri = New-Object System.Windows.Forms.ComboBox; $cmbBPri.DropDownStyle = 'DropDownList'; $cmbBPri.Items.AddRange($langLabels); $cmbBPri.SelectedIndex = 0
    $cmbBSec = New-Object System.Windows.Forms.ComboBox; $cmbBSec.DropDownStyle = 'DropDownList'; [void]$cmbBSec.Items.Add('不加副字幕'); $cmbBSec.Items.AddRange($langLabels); $cmbBSec.SelectedIndex = 0

    $cmbBBurn = New-Object System.Windows.Forms.ComboBox; $cmbBBurn.DropDownStyle = 'DropDownList'
    $cmbBBurn.Items.AddRange(@('压进画面 MP4（直接显示）', '封装进 MKV（可开关）'))
    $cmbBBurn.SelectedIndex = 0

    $cmbBFont = New-Object System.Windows.Forms.ComboBox; $cmbBFont.DropDownStyle = 'DropDownList'; $cmbBFont.Items.AddRange(@('小', '标准', '大')); $cmbBFont.SelectedIndex = 1
    $cmbBCrf  = New-Object System.Windows.Forms.ComboBox; $cmbBCrf.DropDownStyle  = 'DropDownList'; $cmbBCrf.Items.AddRange(@('均衡', '高画质', '省空间')); $cmbBCrf.SelectedIndex = 0

    $cmbBHw = New-Object System.Windows.Forms.ComboBox; $cmbBHw.DropDownStyle = 'DropDownList'
    $defEncIdx = 0
    for ($i = 0; $i -lt $encoders.Count; $i++) {
        [void]$cmbBHw.Items.Add($encoders[$i].Label)
        if ($state -and $state.PreferredEncoder -and $encoders[$i].Id -eq $state.PreferredEncoder) { $defEncIdx = $i }
    }
    $cmbBHw.SelectedIndex = $defEncIdx

    Add-BatchSubRow 0 '主字幕:' $cmbBPri
    Add-BatchSubRow 1 '副字幕:' $cmbBSec
    Add-BatchSubRow 2 '方式:'   $cmbBBurn
    Add-BatchSubRow 3 '字号:'   $cmbBFont
    Add-BatchSubRow 4 '画质:'   $cmbBCrf
    Add-BatchSubRow 5 '编码器:' $cmbBHw
    $grpBSub.Controls.Add($bSubTbl)
    $sLayout.Controls.Add($grpBSub, 0, 2)

    $bChkPanel = New-Object System.Windows.Forms.FlowLayoutPanel; $bChkPanel.Dock = 'Fill'; $bChkPanel.AutoSize = $true; $bChkPanel.Margin = New-Object System.Windows.Forms.Padding(0, (Scale-Px 10), 0, (Scale-Px 6))
    $chkBDelRaw   = New-Object System.Windows.Forms.CheckBox; $chkBDelRaw.Text = '压完删原片'; $chkBDelRaw.AutoSize = $true; $chkBDelRaw.Checked = $true; $chkBDelRaw.Margin = New-Object System.Windows.Forms.Padding((Scale-Px 4), (Scale-Px 3), (Scale-Px 18), (Scale-Px 3))
    $chkBKeepAss  = New-Object System.Windows.Forms.CheckBox; $chkBKeepAss.Text = '保留 .ass'; $chkBKeepAss.AutoSize = $true; $chkBKeepAss.Margin = New-Object System.Windows.Forms.Padding(0, (Scale-Px 3), (Scale-Px 18), (Scale-Px 3))
    $chkBExtraSub = New-Object System.Windows.Forms.CheckBox; $chkBExtraSub.Text = '同时下弹幕/全部字幕'; $chkBExtraSub.AutoSize = $true; $chkBExtraSub.Margin = New-Object System.Windows.Forms.Padding(0, (Scale-Px 3), 0, (Scale-Px 3))
    $bChkPanel.Controls.AddRange(@($chkBDelRaw, $chkBKeepAss, $chkBExtraSub))
    $sLayout.Controls.Add($bChkPanel, 0, 3)

    # ---- Bottom Shared Action Bar ----
    $bottomBar = New-Object System.Windows.Forms.TableLayoutPanel
    $bottomBar.Dock = 'Fill'; $bottomBar.AutoSize = $true; $bottomBar.ColumnCount = 2; $bottomBar.Margin = New-Object System.Windows.Forms.Padding(0, (Scale-Px 10), 0, 0)
    [void]$bottomBar.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 100)))
    [void]$bottomBar.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::AutoSize)))

    $lblSummary = New-Object System.Windows.Forms.Label; $lblSummary.Dock = 'Fill'; $lblSummary.TextAlign = 'MiddleLeft'
    $lblSummary.ForeColor = [System.Drawing.Color]::FromArgb(30, 60, 110); $lblSummary.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9.2, [System.Drawing.FontStyle]::Bold)

    $rightBtns = New-Object System.Windows.Forms.FlowLayoutPanel; $rightBtns.Dock = 'Fill'; $rightBtns.FlowDirection = 'RightToLeft'; $rightBtns.WrapContents = $false; $rightBtns.AutoSize = $true
    $btnCancel = New-Object System.Windows.Forms.Button; $btnCancel.Text = '取消'; $btnCancel.Size = New-Object System.Drawing.Size((Scale-Px 92), (Scale-Px 40)); $btnCancel.DialogResult = 'Cancel'
    $btnOk = New-Object System.Windows.Forms.Button; $btnOk.Text = '开始批量下载'; $btnOk.Size = New-Object System.Drawing.Size((Scale-Px 230), (Scale-Px 40))
    $btnOk.BackColor = [System.Drawing.Color]::FromArgb(25, 118, 210); $btnOk.ForeColor = [System.Drawing.Color]::White; $btnOk.FlatStyle = 'Flat'
    $btnOk.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9.8, [System.Drawing.FontStyle]::Bold)
    $rightBtns.Controls.AddRange(@($btnCancel, $btnOk))
    $bottomBar.Controls.Add($lblSummary, 0, 0); $bottomBar.Controls.Add($rightBtns, 1, 0)
    $root.Controls.Add($bottomBar, 0, 2)

    $shortLangNames = @('简体中文', '英语', '日语', '韩语', '繁体中文')
    $resShortNames  = @('不限最高', '≤4K', '≤2K', '≤1080P', '≤720P', '纯音频')
    $vcShortNames   = @('自动编码', 'H.264', 'H.265', 'AV1', 'VP9')
    $acShortNames   = @('最高音质', 'AAC', 'Opus', 'FLAC', '无音频')

    $refreshBatch = {
        $cnt = 0; $customCnt = 0
        foreach ($r in $gridUrls.Rows) {
            $isChk = [bool]$r.Cells[0].Value
            if ($isChk) {
                $cnt++
                if ($r.Tag.CustomTrack) {
                    $customCnt++
                    $r.DefaultCellStyle.BackColor = [System.Drawing.Color]::FromArgb(225, 240, 255)
                } else {
                    $r.DefaultCellStyle.BackColor = [System.Drawing.Color]::FromArgb(232, 245, 233)
                }
            } else {
                $r.DefaultCellStyle.BackColor = [System.Drawing.Color]::Empty
            }
        }
        $isAudioOnly = ($cmbRes.SelectedIndex -eq 5)
        if ($isAudioOnly -and $cmbACodec.SelectedIndex -eq 4) { $cmbACodec.SelectedIndex = 0 }
        $isVideoOnly = (-not $isAudioOnly -and $cmbACodec.SelectedIndex -eq 4)
        $cmbVCodec.Enabled    = (-not $isAudioOnly) -and (-not $chkCustomFmt.Checked)
        $cmbRes.Enabled       = (-not $chkCustomFmt.Checked)
        $cmbACodec.Enabled    = (-not $chkCustomFmt.Checked)
        $cmbContainer.Enabled = (-not $isAudioOnly)
        $chkBatchMp3.Enabled  = $isAudioOnly
        $txtCustomFmt.ReadOnly = (-not $chkCustomFmt.Checked)
        if (-not $chkCustomFmt.Checked) {
            $txtCustomFmt.Text = Build-BatchFormatSpec $cmbRes.SelectedIndex $cmbVCodec.SelectedIndex $cmbACodec.SelectedIndex
        }

        $subOn = ($chkSubEnable.Checked -and -not $isAudioOnly)
        $grpBSub.Enabled    = $chkSubEnable.Checked
        $chkBDelRaw.Enabled = $chkSubEnable.Checked
        $chkBKeepAss.Enabled = $chkSubEnable.Checked
        $cmbBCrf.Enabled    = ($chkSubEnable.Checked -and $cmbBBurn.SelectedIndex -eq 0)
        $cmbBHw.Enabled     = ($chkSubEnable.Checked -and $cmbBBurn.SelectedIndex -eq 0)

        $qWord = if ($chkCustomFmt.Checked) { '自定义 -f 规则' }
                 elseif ($isAudioOnly)      { "纯音频($($acShortNames[$cmbACodec.SelectedIndex]))$(if ($chkBatchMp3.Checked) { '->MP3' })" }
                 elseif ($isVideoOnly)      { "纯视频无声($($resShortNames[$cmbRes.SelectedIndex])/$($vcShortNames[$cmbVCodec.SelectedIndex]))" }
                 else                       { "$($resShortNames[$cmbRes.SelectedIndex])/$($vcShortNames[$cmbVCodec.SelectedIndex])+$($acShortNames[$cmbACodec.SelectedIndex])" }
        if ($customCnt -gt 0) { $qWord = "$qWord (含 $customCnt 项手动选轨)" }

        $subWord = '不加字幕'
        if ($subOn) {
            $pName = $shortLangNames[$cmbBPri.SelectedIndex]
            $sName = if ($cmbBSec.SelectedIndex -gt 0 -and ($cmbBSec.SelectedIndex - 1) -ne $cmbBPri.SelectedIndex) { $shortLangNames[$cmbBSec.SelectedIndex - 1] } else { '' }
            $enc   = $encoders[$cmbBHw.SelectedIndex]
            $mw    = if ($cmbBBurn.SelectedIndex -eq 0) { "MP4·$($enc.Short)" } else { 'MKV' }
            $subWord = if ($sName) { "双语($pName+$sName) $mw" } else { "字幕($pName) $mw" }
        } elseif ($chkSubEnable.Checked -and $isAudioOnly) {
            $subWord = '纯音频不加字幕'
        }

        $lblSummary.Text = "已选 $cnt/$total 项  |  $qWord  |  $subWord"
        $btnOk.Enabled = ($cnt -gt 0)
        $btnOk.Text = if ($cnt -gt 0) { "开始下载 ($cnt 项)" } else { '请至少选 1 个' }
    }.GetNewClosure()

    # Embedded In-Window Track Picker (replaces nested modal dialog)
    $activePickerRow = [ref]$null
    $pickerViewRef = [ref]$null
    $closePickerView = {
        $activePickerRow.Value = $null
        if ($pickerViewRef.Value) { $pickerViewRef.Value.Panel.Visible = $false }
        $tabs.Visible = $true
        $bottomBar.Visible = $true
    }.GetNewClosure()

    $pickerView = New-TrackPickerView -applyText '应用到此链接' -cancelText '取消返回' `
        -onApply {
            param($picked)
            $row = $activePickerRow.Value
            if ($row -and $picked) {
                $row.Tag.CustomTrack = $picked
                $row.Cells['Track'].Value = $picked.Summary
                $row.Cells[0].Value = $true
                & $refreshBatch
            }
            & $closePickerView
        }.GetNewClosure() `
        -onCancel { & $closePickerView }.GetNewClosure()
    $pickerViewRef.Value = $pickerView
    $pickerView.Panel.Visible = $false
    $centerHost.Controls.Add($pickerView.Panel)

    $form.KeyPreview = $true
    $form.Add_KeyDown({
        param($s, $e)
        if ($e.KeyCode -eq [System.Windows.Forms.Keys]::Escape -and $pickerView.Panel.Visible) {
            & $closePickerView
            $e.Handled = $true
            $e.SuppressKeyPress = $true
        }
    }.GetNewClosure())

    $openTrackPickerForRow = {
        param($row)
        if ($null -eq $row) { return }
        $lblBatchNotice.Visible = $false
        $item = $row.Tag
        if ($null -eq $item.Parsed) {
            $oldTitle = $row.Cells['Title'].Value
            $row.Cells['Title'].Value = '正在解析可用视频/音轨...'
            $btnPickTrack.Enabled = $false
            [System.Windows.Forms.Application]::DoEvents()
            $tmpCtx = New-YtDlpContext -site $item.Site -state $state
            try {
                $info = Fetch-YtDlpJson $tmpCtx @('--no-playlist', '--playlist-items', '1') $item.Url
                if ($info) {
                    if (-not $info.formats -and $info.entries -and $info.entries.Count -gt 0) { $info = $info.entries[0] }
                    $item.Parsed = Parse-MediaFormats $info
                    $row.Cells['Title'].Value = if ($item.Parsed.Title) { $item.Parsed.Title } else { $oldTitle }
                } else {
                    $row.Cells['Title'].Value = '解析失败（可重试）'
                }
            } finally {
                Dispose-YtDlpContext $tmpCtx
                $btnPickTrack.Enabled = $true
            }
        }
        if ($null -eq $item.Parsed -or ($item.Parsed.Videos.Count -eq 0 -and $item.Parsed.Audios.Count -eq 0)) {
            $lblBatchNotice.Text = "未能解析该链接轨道，请检查网络、代理或 Cookie 后重试"
            $lblBatchNotice.Visible = $true
            return
        }
        $activePickerRow.Value = $row
        & $pickerView.Load $item.Parsed $item.Site $item.Url $item.CustomTrack
        $tabs.Visible = $false
        $bottomBar.Visible = $false
        $pickerView.Panel.Visible = $true
        $pickerView.Panel.BringToFront()
    }.GetNewClosure()

    # In Batch URL grid: single-click selects row safely; checkbox toggles inclusion; double-click or explicit button opens in-window track picker!
    $gridUrls.Add_CurrentCellDirtyStateChanged({
        param($sender, $e)
        if ($sender.IsCurrentCellDirty) {
            $sender.CommitEdit([System.Windows.Forms.DataGridViewDataErrorContexts]::Commit) | Out-Null
            & $refreshBatch
        }
    }.GetNewClosure())
    $gridUrls.Add_CellDoubleClick({
        param($sender, $e)
        if ($e.RowIndex -lt 0 -or $e.ColumnIndex -eq 0) { return }
        & $openTrackPickerForRow $sender.Rows[$e.RowIndex]
    }.GetNewClosure())

    $btnPickTrack.Add_Click({
        $r = if ($gridUrls.SelectedRows.Count -gt 0) { $gridUrls.SelectedRows[0] } elseif ($gridUrls.CurrentRow) { $gridUrls.CurrentRow } else { $null }
        if ($null -eq $r) {
            $lblBatchNotice.Text = '请先选中列表中的某一行链接'
            $lblBatchNotice.Visible = $true
            return
        }
        & $openTrackPickerForRow $r
    })
    $btnResetTrack.Add_Click({
        $r = if ($gridUrls.SelectedRows.Count -gt 0) { $gridUrls.SelectedRows[0] } elseif ($gridUrls.CurrentRow) { $gridUrls.CurrentRow } else { $null }
        if ($null -ne $r) {
            $r.Tag.CustomTrack = $null
            $r.Cells['Track'].Value = '默认规则（双击可单选）'
            & $refreshBatch
        }
    })
    $btnUAll.Add_Click({ foreach ($r in $gridUrls.Rows) { $r.Cells[0].Value = $true }; & $refreshBatch })
    $btnUNone.Add_Click({ foreach ($r in $gridUrls.Rows) { $r.Cells[0].Value = $false }; & $refreshBatch })
    $btnUInv.Add_Click({ foreach ($r in $gridUrls.Rows) { $r.Cells[0].Value = -not ([bool]$r.Cells[0].Value) }; & $refreshBatch })

    $btnProbeTitles.Add_Click({
        $btnProbeTitles.Enabled = $false; $btnProbeTitles.Text = '正在解析标题...'
        foreach ($r in $gridUrls.Rows) {
            $item = $r.Tag
            $r.Cells['Title'].Value = '解析中...'
            [System.Windows.Forms.Application]::DoEvents()
            $tmpCtx = New-YtDlpContext -site $item.Site -state $state
            try {
                $pArgs = [System.Collections.Generic.List[string]]::new()
                $pArgs.AddRange($tmpCtx.BaseArgs)
                $pArgs.AddRange([string[]]@('--no-playlist', '--flat-playlist', '--no-warnings', '--print', '%(title)s', $item.Url))
                $t = (Invoke-ExeFirstLine $YtDlpExe $pArgs.ToArray() 15000).FirstLine
                $r.Cells['Title'].Value = if (-not [string]::IsNullOrWhiteSpace($t)) { $t.Trim() } else { '无法解析（下载时再试）' }
            } finally { Dispose-YtDlpContext $tmpCtx }
            [System.Windows.Forms.Application]::DoEvents()
        }
        $btnProbeTitles.Text = '标题解析完成'; $btnProbeTitles.Enabled = $true
    })

    $btnPreBest.Add_Click({  $chkCustomFmt.Checked = $false; $cmbRes.SelectedIndex = 0; $cmbVCodec.SelectedIndex = 0; $cmbACodec.SelectedIndex = 0; $cmbContainer.SelectedIndex = 0; & $refreshBatch })
    $btnPreH264.Add_Click({  $chkCustomFmt.Checked = $false; $cmbRes.SelectedIndex = 0; $cmbVCodec.SelectedIndex = 1; $cmbACodec.SelectedIndex = 1; $cmbContainer.SelectedIndex = 0; & $refreshBatch })
    $btnPreH265.Add_Click({  $chkCustomFmt.Checked = $false; $cmbRes.SelectedIndex = 0; $cmbVCodec.SelectedIndex = 2; $cmbACodec.SelectedIndex = 0; $cmbContainer.SelectedIndex = 0; & $refreshBatch })
    $btnPre1080.Add_Click({  $chkCustomFmt.Checked = $false; $cmbRes.SelectedIndex = 3; $cmbVCodec.SelectedIndex = 0; $cmbACodec.SelectedIndex = 0; $cmbContainer.SelectedIndex = 0; & $refreshBatch })
    $btnPreVid.Add_Click({   $chkCustomFmt.Checked = $false; $cmbRes.SelectedIndex = 0; $cmbVCodec.SelectedIndex = 0; $cmbACodec.SelectedIndex = 4; $cmbContainer.SelectedIndex = 0; & $refreshBatch })
    $btnPreAudio.Add_Click({ $chkCustomFmt.Checked = $false; $cmbRes.SelectedIndex = 5; $cmbACodec.SelectedIndex = 0; $chkBatchMp3.Checked = $true; & $refreshBatch })

    $btnBZhEn.Add_Click({ $cmbBPri.SelectedIndex = 0; $cmbBSec.SelectedIndex = 2; $chkSubEnable.Checked = $true; & $refreshBatch })
    $btnBZhJa.Add_Click({ $cmbBPri.SelectedIndex = 0; $cmbBSec.SelectedIndex = 3; $chkSubEnable.Checked = $true; & $refreshBatch })
    $btnBZhOnly.Add_Click({ $cmbBPri.SelectedIndex = 0; $cmbBSec.SelectedIndex = 0; $chkSubEnable.Checked = $true; & $refreshBatch })
    $btnBSubOff.Add_Click({ $chkSubEnable.Checked = $false; & $refreshBatch })

    $cmbRes.Add_SelectedIndexChanged($refreshBatch)
    $cmbVCodec.Add_SelectedIndexChanged($refreshBatch)
    $cmbACodec.Add_SelectedIndexChanged($refreshBatch)
    $cmbContainer.Add_SelectedIndexChanged($refreshBatch)
    $chkCustomFmt.Add_CheckedChanged($refreshBatch)
    $chkBatchMp3.Add_CheckedChanged($refreshBatch)
    $chkSubEnable.Add_CheckedChanged($refreshBatch)
    $cmbBPri.Add_SelectedIndexChanged($refreshBatch)
    $cmbBSec.Add_SelectedIndexChanged($refreshBatch)
    $cmbBBurn.Add_SelectedIndexChanged($refreshBatch)
    $cmbBHw.Add_SelectedIndexChanged($refreshBatch)
    $btnOk.Add_Click({ $form.DialogResult = 'OK'; $form.Close() })

    & $refreshBatch
    if ($form.ShowDialog() -ne 'OK') { $form.Dispose(); return $null }

    $chosenEnc = $encoders[$cmbBHw.SelectedIndex]
    if ($state -and $state.PreferredEncoder -ne $chosenEnc.Id) {
        $state.PreferredEncoder = $chosenEnc.Id
        Save-LauncherState $state
    }

    $priLang = $langCodes[$cmbBPri.SelectedIndex]
    $secLang = if ($cmbBSec.SelectedIndex -gt 0 -and ($cmbBSec.SelectedIndex - 1) -ne $cmbBPri.SelectedIndex) { $langCodes[$cmbBSec.SelectedIndex - 1] } else { '' }
    $mergeFmt = @('mp4', 'mkv', '')[$cmbContainer.SelectedIndex]
    $uniFmt   = if ($chkCustomFmt.Checked -and -not [string]::IsNullOrWhiteSpace($txtCustomFmt.Text)) { $txtCustomFmt.Text.Trim() }
                else { Build-BatchFormatSpec $cmbRes.SelectedIndex $cmbVCodec.SelectedIndex $cmbACodec.SelectedIndex }
    $uniAudioOnly = ($cmbRes.SelectedIndex -eq 5 -and -not $chkCustomFmt.Checked)
    $uniVideoOnly = (-not $uniAudioOnly -and $cmbACodec.SelectedIndex -eq 4 -and -not $chkCustomFmt.Checked)

    $selectedItems = [System.Collections.Generic.List[object]]::new()
    foreach ($r in $gridUrls.Rows) {
        if (-not [bool]$r.Cells[0].Value) { continue }
        $it = $r.Tag
        $ct = $it.CustomTrack
        $selectedItems.Add([PSCustomObject]@{
            Url         = $it.Url
            Site        = $it.Site
            FormatSpec  = if ($ct) { $ct.FormatSpec }  else { $uniFmt }
            IsAudioOnly = if ($ct) { $ct.IsAudioOnly } else { $uniAudioOnly }
            IsVideoOnly = if ($ct) { [bool]$ct.IsVideoOnly } else { $uniVideoOnly }
            AudioMp3          = if ($ct) { $ct.AudioMp3 }    else { ($uniAudioOnly -and $chkBatchMp3.Checked) }
            NeedsAudioExtract = if ($ct) { [bool]$ct.NeedsAudioExtract } else { $false }
            ReplaceEmbeddedAudio = ($ct -and $ct.ReplaceEmbeddedAudio)
            TrackLabel        = if ($ct) { $ct.Summary }     else { '' }
        })
    }

    $res = [PSCustomObject]@{
        SelectedItems = @($selectedItems)
        SelectedUrls  = @($selectedItems | ForEach-Object { $_.Url })
        MergeFormat   = $mergeFmt
        NoPlaylist    = $chkNoPlaylist.Checked
        SkipOnError   = $chkSkipErr.Checked
        SiteSubfolder = $chkSiteFolder.Checked
        SubEnabled    = ($chkSubEnable.Checked -and @($selectedItems | Where-Object { -not $_.IsAudioOnly }).Count -gt 0)
        PrimaryLang   = $priLang
        SecondaryLang = $secLang
        HardBurn      = ($cmbBBurn.SelectedIndex -eq 0)
        FontScale     = @(0.85, 1.0, 1.2)[$cmbBFont.SelectedIndex]
        QualityTier   = $cmbBCrf.SelectedIndex
        EncoderObj    = $chosenEnc
        DeleteRaw     = $chkBDelRaw.Checked
        KeepAss       = $chkBKeepAss.Checked
        WriteExtraSub = $chkBExtraSub.Checked
    }
    $form.Dispose()
    return $res
}

function Invoke-BatchDownload([string[]]$urls, $state, [int]$duplicateCount = 0) {
    Sync-BackgroundMaintenance -state $state -WaitMs 0
    $script:CancelRequested = $false
    $sessionStart = [DateTime]::Now
    Write-Host ""
    Write-Host "============================================================" -ForegroundColor Cyan
    Write-Host "  检测到批量下载：共 $($urls.Count) 个独立视频链接$(if ($duplicateCount -gt 0) { "（已自动去除 $duplicateCount 条重复）" })" -ForegroundColor Cyan
    Write-Host "============================================================" -ForegroundColor Cyan
    for ($i = 0; $i -lt $urls.Count; $i++) {
        $s = Detect-Site $urls[$i]
        Write-Host ("  [{0}] [{1}] {2}" -f ($i + 1), $s, $urls[$i]) -ForegroundColor White
    }
    Write-Host ""
    Write-Host "请选择批量下载模式（直接回车默认 [1]）：" -ForegroundColor Yellow
    Write-Host "  [1] 批量极速下载：全部按最佳画质 MP4 依次下载"
    Write-Host "  [2] 批量可视化工作台（支持统一音视频编码策略 + 逐条手动挑选具体视频/音轨 + 双语字幕压制）" -ForegroundColor Cyan
    Write-Host "  [3] 逐个打开完整单视频工作台（每个链接独立选画质、多 P 选集与字幕）" -ForegroundColor Cyan
    Write-Host "  [4] 批量省空间：全部按最高 1080P MP4 下载"
    Write-Host "  [5] 批量仅提取音频：全部转为 MP3 最高音质"
    Write-Host "  [6] 批量仅下载纯视频：全部无音频，仅保留最高画质画面"
    Write-Host "  [0] 取消返回"
    Write-Host ""

    $mode = (Read-Host "模式编号 [默认 1]").Trim()
    if ([string]::IsNullOrEmpty($mode)) { $mode = '1' }
    if ($mode -eq '0') { return }

    if ($mode -eq '3') {
        for ($i = 0; $i -lt $urls.Count; $i++) {
            $script:CancelRequested = $false
            $u = $urls[$i]; $s = Detect-Site $u
            Write-Host "`n================ [逐个工作台 $($i + 1)/$($urls.Count)] [$s] ================" -ForegroundColor Cyan
            Write-Host "链接: $u" -ForegroundColor White
            $ctx = New-YtDlpContext -site $s -state $state -url $u
            try {
                $r = Invoke-StudioDownload -url $u -site $s -state $state -ctx $ctx
                if ($script:CancelRequested) {
                    Clear-PartialDownloadFiles -dirs @($ctx.EffectiveDownloadDir) -sinceTime $sessionStart
                    Write-Host "[已急停] 已终止第 $($i + 1) 个任务。" -ForegroundColor Yellow
                    if (($i + 1) -lt $urls.Count -and -not (Read-YesNoPrompt '是否继续处理下一个链接？（选 n 返回主界面）' $false)) { break }
                } elseif ($r -eq $true) { Write-Host "[完成] 第 $($i + 1) 个链接处理完成。" -ForegroundColor Green }
                elseif ($r -eq $false) { Write-Host "[失败] 第 $($i + 1) 个链接处理失败。" -ForegroundColor Red; Show-DownloadFailureHint $s $state }
            } finally { Dispose-YtDlpContext $ctx }
        }
        Write-Host ""
        Read-Host "处理结束，按回车键返回主界面"
        return
    }

    $cfg = $null
    if ($mode -eq '2') {
        $cfg = Show-BatchStudioGui -urls $urls -state $state
        if ($null -eq $cfg -or $cfg.SelectedItems.Count -eq 0) {
            Write-Host "已取消批量下载。" -ForegroundColor Yellow
            Start-Sleep -Milliseconds 700
            return
        }
    } elseif ($mode -in @('1', '4', '5', '6')) {
        $resIdx = switch ($mode) { '1' { 0 } '4' { 3 } '5' { 5 } '6' { 0 } }
        $audIdx = if ($mode -eq '6') { 4 } else { 0 }
        $fSpec  = Build-BatchFormatSpec $resIdx 0 $audIdx
        $isAud  = ($mode -eq '5')
        $isVid  = ($mode -eq '6')
        $items  = @($urls | ForEach-Object {
            [PSCustomObject]@{ Url = $_; Site = (Detect-Site $_); FormatSpec = $fSpec; IsAudioOnly = $isAud; IsVideoOnly = $isVid; AudioMp3 = $isAud; TrackLabel = '' }
        })
        $cfg = [PSCustomObject]@{
            SelectedItems = $items
            SelectedUrls  = $urls
            MergeFormat   = 'mp4'
            NoPlaylist    = $true
            SkipOnError   = $true
            SiteSubfolder = [bool]$state.SiteSubfolder
            SubEnabled    = $false
            PrimaryLang   = ''
            SecondaryLang = ''
            HardBurn      = $true
            FontScale     = 1.0
            QualityTier   = 0
            EncoderObj    = @(Get-AvailableEncoders)[0]
            DeleteRaw     = $true
            KeepAss       = $false
            WriteExtraSub = $false
        }
    } else {
        Write-Host "无效选项，已取消。" -ForegroundColor Red
        Start-Sleep -Milliseconds 700
        return
    }

    if (-not (Test-Path -LiteralPath $state.DownloadDir)) { New-Item -ItemType Directory -Path $state.DownloadDir -Force | Out-Null }

    $okCount = 0; $failList = [System.Collections.Generic.List[string]]::new()

    # ---- Auto-Prompt for Batch Pure Download Parallel Pool (when SubEnabled is OFF) ----
    if ($cfg.SelectedItems.Count -gt 1 -and -not $cfg.SubEnabled) {
        Write-Host "`n[批量下载加速] 检测到批量任务共 $($cfg.SelectedItems.Count) 个独立视频：" -ForegroundColor Yellow
        Write-Host "  启用「双路并发下载」（同时下载 2 个视频，每路自动限制 4 线程分片防站点风控）。" -ForegroundColor Gray
        if (Read-YesNoPrompt '是否启用「批量双路并发下载」加速？' $true) {
            $poolTasks = [System.Collections.Generic.List[object]]::new()
            for ($i = 0; $i -lt $cfg.SelectedItems.Count; $i++) {
                $it = $cfg.SelectedItems[$i]
                $u = $it.Url; $s = $it.Site
                $extra = [System.Collections.Generic.List[string]]::new()
                if ($cfg.NoPlaylist) { $extra.Add('--no-playlist') }
                if (-not [string]::IsNullOrWhiteSpace($it.FormatSpec)) { $extra.AddRange([string[]]@('-f', $it.FormatSpec)) }
                Add-SelectedAudioMapping $extra $it
                if ($it.IsAudioOnly -and $it.AudioMp3) {
                    $extra.AddRange([string[]]@('-x', '--audio-format', 'mp3', '--audio-quality', '0'))
                } elseif ($it.IsAudioOnly -and $it.NeedsAudioExtract) {
                    $extra.Add('-x')
                } elseif (-not $it.IsAudioOnly -and -not [string]::IsNullOrWhiteSpace($cfg.MergeFormat)) {
                    $extra.AddRange([string[]]@('--merge-output-format', $cfg.MergeFormat))
                }
                if ($cfg.WriteExtraSub) { $extra.AddRange([string[]]@('--write-subs', '--all-subs')) }
                $poolTasks.Add([PSCustomObject]@{
                    Label         = "批量 $($i + 1)/$($cfg.SelectedItems.Count) [$s]$(if ($it.TrackLabel) { " $($it.TrackLabel)" })"
                    ShortTag      = "#$($i + 1)"
                    FailKey       = $u
                    Site          = $s
                    Url           = $u
                    SiteSubfolder = $cfg.SiteSubfolder
                    IsVideoOnly   = [bool]$it.IsVideoOnly
                    ExtraArgs     = $extra.ToArray()
                })
            }
            $poolRes = Invoke-ParallelDownloadPool -tasks $poolTasks.ToArray() -state $state -maxWorkers 2 -stopOnError (-not $cfg.SkipOnError)
            $okCount = $poolRes.OkCount
            foreach ($fk in $poolRes.FailedKeys) { $failList.Add($fk) }

            if ($poolRes.Canceled -or $script:CancelRequested) {
                Clear-PartialDownloadFiles -dirs $poolRes.TouchedDirs -sinceTime $sessionStart
                Write-Host "`n============================================================" -ForegroundColor Yellow
                Write-Host "  批量下载已急停取消：已完成 $okCount / $($cfg.SelectedItems.Count)（已完成的成片不受影响）" -ForegroundColor Yellow
                Write-Host "  保存目录：$($state.DownloadDir)" -ForegroundColor Gray
                Write-Host "============================================================" -ForegroundColor Yellow
            } else {
                Write-Host "`n============================================================" -ForegroundColor Cyan
                Write-Host "  批量下载结束：成功 $okCount / $($cfg.SelectedItems.Count)，失败 $($failList.Count)" -ForegroundColor $(if ($failList.Count -eq 0) { 'Green' } else { 'Yellow' })
                Write-Host "  保存目录：$($state.DownloadDir)" -ForegroundColor Gray
                if ($failList.Count -gt 0) {
                    Write-Host "  失败链接：" -ForegroundColor Red
                    foreach ($fu in $failList) { Write-Host "    - $fu" -ForegroundColor Red }
                }
                Write-Host "============================================================" -ForegroundColor Cyan
            }
            Write-Host ""
            Read-Host "按回车键继续"
            return
        }
    }

    # ---- Auto-Prompt for Batch Burn Pipeline (when SubEnabled is ON) ----
    $burnPipe = $null
    if ($cfg.SelectedItems.Count -gt 1 -and $cfg.SubEnabled) {
        Write-Host "`n[批量压制加速] 检测到批量任务共 $($cfg.SelectedItems.Count) 个视频且启用字幕压制：" -ForegroundColor Yellow
        Write-Host "  - 边下边压流水线：下载下一个视频的同时，后台并行压制已完成视频" -ForegroundColor Gray
        Write-Host "  - 批量+超长智能仲裁：队列繁忙时整片并发（免切分/零接缝），若最后一条超过 30 分钟且 GPU 有空闲则自动长尾分段双打" -ForegroundColor Gray
        if (Read-YesNoPrompt '是否启用「批量边下边压 + 智能并行压制」？' $true) {
            $burnPipe = New-BurnPipeline -choice $cfg -State $state
        }
    }

    $workDir     = Join-Path $BaseDir ("_sub_work_{0}" -f $PID)
    $touchedDirs = [System.Collections.Generic.List[string]]::new()

    try {
        for ($i = 0; $i -lt $cfg.SelectedItems.Count; $i++) {
            if ($script:CancelRequested) { break }
            if ($burnPipe) { [void](Poll-BurnPipeline $burnPipe) }
            $it = $cfg.SelectedItems[$i]
            $u = $it.Url; $s = $it.Site
            Write-Host "`n================ [批量 $($i + 1)/$($cfg.SelectedItems.Count)] [$s] (Esc/Ctrl+C急停) ================" -ForegroundColor Cyan
            Write-Host "链接: $u" -ForegroundColor White
            if ($it.TrackLabel) { Write-Host "轨道: $($it.TrackLabel)" -ForegroundColor DarkCyan }

            $ctx = New-YtDlpContext -site $s -state $state -url $u -overrideSiteSubfolder $cfg.SiteSubfolder
            $touchedDirs.Add($ctx.EffectiveDownloadDir)
            try {
                $priSrt = $null; $secSrt = $null
                $doSubHere = ($cfg.SubEnabled -and -not $it.IsAudioOnly)
                if ($doSubHere) {
                    if (Test-Path -LiteralPath $workDir) { Remove-Item -LiteralPath $workDir -Recurse -Force -ErrorAction SilentlyContinue }
                    New-Item -ItemType Directory -Path $workDir -Force | Out-Null
                    Write-Host "正在探测该视频可用字幕..." -ForegroundColor DarkCyan
                    $subInfo = Fetch-YtDlpJson $ctx @('--no-playlist', '--playlist-items', '1', '--write-subs', '--write-auto-subs') $u
                    if ($script:CancelRequested) { break }
                    if ($subInfo) {
                        if (-not $subInfo.formats -and $subInfo.entries -and $subInfo.entries.Count -gt 0) { $subInfo = $subInfo.entries[0] }
                        $avail = @(Get-AvailableSubtitleTracks $subInfo)
                        $pTrack = Find-BestTrackByLangGroup $avail $cfg.PrimaryLang
                        $sTrack = if ($cfg.SecondaryLang) { Find-BestTrackByLangGroup $avail $cfg.SecondaryLang } else { $null }
                        if ($sTrack -and $pTrack -and $sTrack.Code -eq $pTrack.Code -and $sTrack.Source -eq $pTrack.Source) { $sTrack = $null }
                        if ($pTrack) {
                            Write-Host "  匹配主字幕: $($pTrack.DisplayText)" -ForegroundColor White
                            $priSrt = Invoke-SubtitleTrackFetch $ctx $pTrack $workDir 'sub1' $u
                            if ($sTrack) {
                                Write-Host "  匹配副字幕: $($sTrack.DisplayText)" -ForegroundColor White
                                $secSrt = Invoke-SubtitleTrackFetch $ctx $sTrack $workDir 'sub2' $u
                            }
                        } else {
                            Write-Host "[提示] 该视频未检测到匹配的字幕，将仅下载原视频并继续。" -ForegroundColor Yellow
                        }
                    }
                }

                $dl = [System.Collections.Generic.List[string]]::new()
                $dl.AddRange($ctx.BaseArgs)
                if ($cfg.NoPlaylist) { $dl.Add('--no-playlist') }

                if (-not [string]::IsNullOrWhiteSpace($it.FormatSpec)) { $dl.AddRange([string[]]@('-f', $it.FormatSpec)) }
                Add-SelectedAudioMapping $dl $it
                if ($it.IsAudioOnly -and $it.AudioMp3) {
                    $dl.AddRange([string[]]@('-x', '--audio-format', 'mp3', '--audio-quality', '0'))
                } elseif ($it.IsAudioOnly -and $it.NeedsAudioExtract) {
                    $dl.Add('-x')
                } elseif (-not $it.IsAudioOnly -and -not [string]::IsNullOrWhiteSpace($cfg.MergeFormat)) {
                    $dl.AddRange([string[]]@('--merge-output-format', $cfg.MergeFormat))
                }

                if ($cfg.WriteExtraSub) { $dl.AddRange([string[]]@('--write-subs', '--all-subs')) }

                if (-not (Test-Path -LiteralPath $workDir)) { New-Item -ItemType Directory -Path $workDir -Force | Out-Null }
                $pathRecord = Join-Path $workDir "batch_path_$i.txt"
                if (Test-Path -LiteralPath $pathRecord) { Remove-Item -LiteralPath $pathRecord -Force -ErrorAction SilentlyContinue }
                if ($it.IsVideoOnly) { $dl.AddRange($VideoOnlyTitle) }
                $dl.AddRange([string[]]@('--print-to-file', 'after_move:[%(filepath|null)j,%(webpage_url|null)j]', $pathRecord))

                $dl.Add($u)
                Write-Host "------------------------------------------------------------" -ForegroundColor DarkGray
                $rc = Invoke-YtDlpWithProgress -ytArgs $dl.ToArray() -barLabel ("批量$($i + 1)/$($cfg.SelectedItems.Count)")
                Write-Host "------------------------------------------------------------" -ForegroundColor DarkGray

                if ($rc -eq -99 -or $script:CancelRequested) { break }
                $itemOk = ($rc -eq 0)
                $submittedToPipe = $false
                if ($itemOk -and $it.IsVideoOnly) {
                    $itemOk = Strip-AudioTracksFromRecord $pathRecord $u
                }
                if ($itemOk) {
                    if ($doSubHere -and $priSrt) {
                        $ents    = @(Read-DownloadedEntries $pathRecord $u)
                        $lastEnt = if ($ents.Count -gt 0) { $ents[$ents.Count - 1] } else { $null }
                        if ($lastEnt) {
                            if ($burnPipe) {
                                $remAfter = $cfg.SelectedItems.Count - 1 - $i
                                Submit-BurnPipelineJob -pipe $burnPipe -videoPath $lastEnt.FilePath -priSrt $priSrt -secSrt $secSrt -itemLabel "批量 $($i + 1)/$($cfg.SelectedItems.Count) [$s]" -failKey $u -remainingAfterThis $remAfter -SourceUrl $lastEnt.SourceUrl
                                $submittedToPipe = $true
                                if ($script:CancelRequested) { break }
                            } else {
                                $itemOk = Invoke-BurnSubtitleOnVideo -videoPath $lastEnt.FilePath -priSrt $priSrt -secSrt $secSrt -choice $cfg -workDir $workDir -SourceUrl $lastEnt.SourceUrl -State $state
                                if ($script:CancelRequested) { break }
                            }
                        } else {
                            Write-Host "[警告] 未定位到已下载的视频文件，已跳过字幕压制。" -ForegroundColor Yellow
                            Write-UrlShortcutsFromRecord -recordFile $pathRecord -fallbackUrl $u -state $state
                        }
                    } else {
                        Write-UrlShortcutsFromRecord -recordFile $pathRecord -fallbackUrl $u -state $state
                    }
                }

                if (-not $submittedToPipe) {
                    if ($itemOk) { $okCount++ }
                    else {
                        $failList.Add($u)
                        Show-DownloadFailureHint $s $state
                        if (-not $cfg.SkipOnError) { break }
                    }
                }
            } finally {
                Dispose-YtDlpContext $ctx
            }
        }
        if ($burnPipe) {
            if (-not $script:CancelRequested) { Complete-BurnPipeline $burnPipe }
            $okCount += $burnPipe.CompletedCount
            foreach ($fl in $burnPipe.FailedLabels) { $failList.Add($fl) }
        }
    } finally {
        if ($burnPipe) { Stop-BurnPipeline -pipe $burnPipe -PreserveRaw:$script:CancelRequested }
        if (Test-Path -LiteralPath $workDir) { Remove-Item -LiteralPath $workDir -Recurse -Force -ErrorAction SilentlyContinue }
    }

    if ($script:CancelRequested) {
        Clear-PartialDownloadFiles -dirs $touchedDirs.ToArray() -sinceTime $sessionStart
        Write-Host "`n============================================================" -ForegroundColor Yellow
        Write-Host "  批量任务已急停取消：已完成 $okCount / $($cfg.SelectedItems.Count)（已完成成片均已保留）" -ForegroundColor Yellow
        Write-Host "  保存目录：$($state.DownloadDir)" -ForegroundColor Gray
        Write-Host "============================================================" -ForegroundColor Yellow
    } else {
        Write-Host "`n============================================================" -ForegroundColor Cyan
        Write-Host "  批量下载结束：成功 $okCount / $($cfg.SelectedItems.Count)，失败 $($failList.Count)" -ForegroundColor $(if ($failList.Count -eq 0) { 'Green' } else { 'Yellow' })
        Write-Host "  保存目录：$($state.DownloadDir)" -ForegroundColor Gray
        if ($failList.Count -gt 0) {
            Write-Host "  失败链接：" -ForegroundColor Red
            foreach ($fu in $failList) { Write-Host "    - $fu" -ForegroundColor Red }
        }
        Write-Host "============================================================" -ForegroundColor Cyan
    }
    Write-Host ""
    Read-Host "按回车键继续"
}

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

function Get-CheckedDownloadPath([string]$path) {
    # Reject ambiguous Windows aliases before GetFullPath can erase them.
    if (!$path -or $path -match '^[\\/]{2}|^[A-Za-z]:(?![\\/])|[\x00-\x1f*?"<>|]' -or
        ($path -replace '^[A-Za-z]:','').Contains(':')) { throw '请使用本地文件夹的完整路径。' }
    foreach ($segment in ($path -split '[\\/]')) {
        if ($segment -eq '.') { continue }
        # The generated alias must fit in eight characters including '~' and all digits.
        $short = $segment -match '^[^. ]+~[0-9]+(?:\.[^. ]{1,3})?$' -and $segment.Split('.')[0].Length -le 8
        if ($short -or $segment -match '[. ]$|^(con|prn|aux|nul|com[1-9]|lpt[1-9])(\.|$)') {
            throw '路径中有歧义，请使用完整目录名。'
        }
    }
    $dir = [IO.DirectoryInfo]::new([IO.Path]::GetFullPath($path))
    for ($part = $dir; $null -ne $part; $part = $part.Parent) {
        try { $attrs = [IO.File]::GetAttributes($part.FullName) }
        catch [IO.FileNotFoundException] { continue }
        catch [IO.DirectoryNotFoundException] { continue }
        if ($attrs -band [IO.FileAttributes]::ReparsePoint) {
            throw '请选择实际文件夹，不能使用文件、链接或目录联接。'
        }
        if (!($attrs -band [IO.FileAttributes]::Directory)) {
            throw [IO.IOException]::new('请选择实际文件夹，不能使用文件。')
        }
    }
    if (!$dir.Parent) { throw '请选择驱动器中的子文件夹。' }
    return $dir.FullName.TrimEnd('\')
}

function Test-IsProtectedMigrateDir([string]$dirPath) {
    $full = $dirPath.TrimEnd('\')
    foreach ($protected in @($BaseDir, $env:USERPROFILE, [Environment]::GetFolderPath('Desktop'),
            [Environment]::GetFolderPath('MyDocuments'), $env:TEMP)) {
        if ($protected -and $full -ieq $protected.TrimEnd('\')) { return $true }
    }
    foreach ($protected in @($env:SystemRoot, $env:ProgramFiles, ${env:ProgramFiles(x86)}, $env:ProgramData)) {
        if (!$protected) { continue }
        $prefix = $protected.TrimEnd('\')
        if ($full -ieq $prefix -or $full.StartsWith("$prefix\",[StringComparison]::OrdinalIgnoreCase)) { return $true }
    }
    return $false
}

function Test-MigrationShortcut([IO.FileInfo]$link, [string]$outputBase) {
    # Read only the small two-line .url written by this launcher. Never execute it.
    if ($link.Length -gt 16384) { return $false }
    try {
        $stream = $link.OpenRead()
        try {
            $buffer = [byte[]]::new(16385)
            $n = $stream.Read($buffer,0,$buffer.Length)
            if ($n -ne $link.Length) { return $false }
            $body = [Text.UTF8Encoding]::new($false,$true).GetString($buffer,0,$n)
        } finally { $stream.Dispose() }
        if ($body -cnotmatch '\A\[InternetShortcut\]\r?\nURL=([^\r\n]+)\r?\n?\z') { return $false }
        $url = $Matches[1]
        if (!(Test-WebUrl $url)) { return $false }
        $uri = [Uri]$url
        $path = $uri.AbsolutePath.TrimEnd('/')
        $domain = $uri.Host.TrimEnd('.').ToLowerInvariant()
        # Do not let Uri canonicalize a different path into a supported item route.
        if ($url.Split([char[]]'?#')[0] -match '%|/\.\.?(/|$)' -or $uri.Query.Contains(';')) { return $false }
        $params = ($uri.Query -replace '^\?','').Split('&')
        if (@($params | Where-Object { $_.Split('=')[0].Contains('%') }).Count) { return $false }
        $itemId = ''
        $pagePattern = ''
        if ($domain -cmatch '^(?:[a-z0-9-]+\.)*bilibili\.com$') {
            if ($path -cmatch '^/bangumi/play/((?:ep|ss)[0-9]+)$') { $itemId = $Matches[1] }
            elseif ($path -cmatch '^/video/(BV[A-Za-z0-9]+|av[0-9]+)$') {
                $itemId = $Matches[1]
                $pages = @($params | Where-Object { $_ -cmatch '^p(=|$)' })
                if ($pages.Count) {
                    if ($pages.Count -ne 1 -or $pages[0] -cnotmatch '^p=([1-9][0-9]*)$') { return $false }
                    $pagePattern = '(?:_p' + $Matches[1] + ')?'
                }
            }
        } elseif ((Detect-Site $url) -eq 'YouTube') {
            if ($domain -match '(^|\.)youtu\.be$') {
                if ($path -cmatch '^/([A-Za-z0-9_-]+)$') { $itemId = $Matches[1] }
            } elseif ($uri.AbsolutePath -ceq '/watch') {
                $keys = @($params | Where-Object { $_ -cmatch '^v(=|$)' })
                if ($keys.Count -eq 1 -and $keys[0] -cmatch '^v=([A-Za-z0-9_-]+)$') { $itemId = $Matches[1] }
            } elseif ($path -cmatch '^/(?:shorts|live)/([A-Za-z0-9_-]+)$') { $itemId = $Matches[1] }
        } else {
            $routes = @(
                '(?:douyin\.com|iesdouyin\.com)/(?:share/)?(?:video|note)/([0-9]+)'
                '(?:x\.com|twitter\.com)/(?:[A-Za-z0-9_]+|i/web)/status/([0-9]+)(?:/video/[1-9][0-9]*)?'
                'tiktok\.com/@[A-Za-z0-9_.-]+/video/([0-9]+)'
                'vimeo\.com/(?:video/)?([0-9]+)'
                'nicovideo\.jp/watch/((?:sm|so|nm)?[0-9]+)'
                'twitch\.tv/videos/([0-9]+)'
                'instagram\.com/(?:reel|p|tv)/([A-Za-z0-9_-]+)'
                'weibo\.com/[0-9]+/([A-Za-z0-9]+)'
                'xiaohongshu\.com/(?:explore|discovery/item)/([A-Za-z0-9]+)'
                'facebook\.com/[A-Za-z0-9_.-]+/videos/([0-9]+)'
                'acfun\.cn/v/(ac[0-9]+)'
                'iqiyi\.com/(v_[A-Za-z0-9]+)\.html'
                'v\.qq\.com/x/(?:cover/[A-Za-z0-9]+|page)/([A-Za-z0-9]+)\.html'
            )
            foreach ($route in $routes) {
                if ("$domain$path" -cmatch ('^(?:[a-z0-9-]+\.)*' + $route + '$')) {
                    $itemId = $Matches[1]
                    break
                }
            }
        }
        if (!$itemId) { return $false }
        $fmt = '[0-9][A-Za-z0-9_-]*(?:\+[0-9][A-Za-z0-9_-]*)*'
        $tail = ' \[' + [regex]::Escape($itemId) + $pagePattern + '(?:(?:-|\] \[)' + $fmt + ')?\](?: \[(?:字幕|双语字幕|VideoOnly)\])?\z'
        return $outputBase -cmatch $tail
    } catch { return $false }
    return $false
}

function Get-MigrationCandidates([IO.FileInfo[]]$files, [string]$selected) {
    $media = '^\.(mp4|mkv|webm|mov|flv|m4v|mp3|m4a|aac|flac|opus|ogg|wav)$'
    $sub = '^(?:(?:\.[a-z]{2,3}(?:-[a-z0-9]{2,8})*)?\.(srt|ass|vtt)|\.(?:danmaku\.)?xml)$'
    $groups = @{}
    if ($selected) {
        if ([IO.Path]::GetExtension($selected) -notmatch $media -or
            !($files | Where-Object { $_.Name.Equals($selected,[StringComparison]::OrdinalIgnoreCase) })) { return }
        $chosen = [IO.Path]::GetFileNameWithoutExtension($selected)
    }
    foreach ($file in $files) {
        if ($selected) {
            if (!$file.Name.StartsWith("$chosen.",[StringComparison]::OrdinalIgnoreCase)) { continue }
            $suffix = $file.Name.Substring($chosen.Length)
            $base = $file.Name.Substring(0,$chosen.Length) -creplace ' \(migrated_[1-9][0-9]*\)$',''
        } else {
            if ($file.Name -cnotmatch '^(.+ \[[A-Za-z0-9_+.-]+\](?: \[(?:字幕|双语字幕)\])?)(?: \(migrated_[1-9][0-9]*\))?(\..+)$') { continue }
            $base = $Matches[1]; $suffix = $Matches[2]
        }
        if ($suffix -match '\.xml$' -and $base -cnotmatch ' \[(?:BV[A-Za-z0-9]+|(?:av|ss|ep)[0-9]+)(?:_p[0-9]+)?(?:-|\])') { continue }
        if ($suffix -notmatch $media -and $suffix -notmatch $sub -and
            $suffix -notmatch '^(\.desktop|\.url)$|\.(part|aria2|ytdl)$') { continue }
        $stem = $file.Name.Substring(0,$file.Name.Length - $suffix.Length)
        $key = $stem.Normalize().ToUpperInvariant()
        if (!$groups.ContainsKey($key)) {
            $groups[$key] = [PSCustomObject]@{
                Stem=$stem; Base=$base; MediaCount=0; Valid=$true; Members=@{}
            }
        }
        $group = $groups[$key]
        try {
            if ($group.Stem -cne $stem -or $group.Members.ContainsKey($suffix) -or
                ($file.Attributes -band [IO.FileAttributes]::ReparsePoint) -or !$file.Length -or
                (Get-Item -LiteralPath $file.FullName -Force -ErrorAction Stop).LinkType) {
                $group.Valid = $false
            }
        } catch { $group.Valid = $false }
        if ($suffix -match $media) { $group.MediaCount++ }
        elseif ($suffix -cne '.url' -and $suffix -notmatch $sub) { $group.Valid = $false }
        $group.Members[$suffix] = $file
    }
    $keys = [string[]]@($groups.Keys)
    [Array]::Sort($keys,[StringComparer]::Ordinal)
    foreach ($key in $keys) {
        $group = $groups[$key]
        if (!$group.Valid -or $group.MediaCount -ne 1) { continue }
        if ($selected) {
            if ($group.Members.ContainsKey('.url')) { continue }
        } elseif (!$group.Members.ContainsKey('.url') -or
            !(Test-MigrationShortcut $group.Members['.url'] $group.Base)) { continue }
        if ($group.Members.ContainsKey('.xml')) {
            # Plain XML can be a personal document. Never parse external entities.
            try {
                $stream = $group.Members['.xml'].OpenRead()
                try {
                    $buffer = [byte[]]::new(4096)
                    $n = $stream.Read($buffer,0,$buffer.Length)
                    $header = [Text.Encoding]::UTF8.GetString($buffer,0,$n).TrimStart([char]0xfeff)
                } finally { $stream.Dispose() }
                if ($header -cnotmatch '^\s*(?:<\?xml[^>]*>\s*)?<i>\s*(?:<chatserver>chat\.bilibili\.com</chatserver>|<d p=")') {
                    $group.Members.Remove('.xml')
                }
            } catch { continue }
        }
        $group
    }
}

function New-DownloadMigrationPlan([string]$oldDir, [string]$newDir, [string]$SelectedMedia) {
    $ErrorActionPreference = 'Stop'
    $oldRoot = Get-CheckedDownloadPath $oldDir
    $newRoot = Get-CheckedDownloadPath $newDir
    if (![IO.Directory]::Exists($oldRoot) -or $oldRoot -ieq $newRoot -or
        $oldRoot.StartsWith("$newRoot\",[StringComparison]::OrdinalIgnoreCase) -or
        (Test-IsProtectedMigrateDir $oldRoot) -or (Test-IsProtectedMigrateDir $newRoot)) {
        throw '无法预览，请检查原目录和目标目录。'
    }
    $manual = $PSBoundParameters.ContainsKey('SelectedMedia')
    $selected = ''
    $families = [Collections.Generic.List[object]]::new()
    if ($manual) {
        # Only compare against names found by the usual safe walk. Never open the input directly.
        $pick = $SelectedMedia.Replace('/','\')
        if ($pick.StartsWith("$oldRoot\",[StringComparison]::OrdinalIgnoreCase)) {
            $pick = $pick.Substring($oldRoot.Length+1)
        }
        if (!$pick -or $pick -match '^\\|[:*?"<>|\x00-\x1F]|(^|\\)\.|\\$') {
            return [PSCustomObject]@{SourceRoot=$oldRoot; TargetRoot=$newRoot; Families=$families.AsReadOnly(); Skipped=0}
        }
        $selected = [IO.Path]::GetFileName($pick)
        $chosenParent = [IO.Path]::GetDirectoryName($pick)
    }
    $pending = [Collections.Generic.Stack[IO.DirectoryInfo]]::new()
    $pending.Push([IO.DirectoryInfo]::new($oldRoot))
    $skipped = 0
    while ($pending.Count) {
        $folder = $pending.Pop()
        $rel = $folder.FullName.Substring($oldRoot.Length).TrimStart('\')
        try {
            # Recheck before enumerating. An invalid child must not prevent unrelated families.
            [void](Get-CheckedDownloadPath $folder.FullName)
            $subdirs = $folder.GetDirectories()
            $files = $folder.GetFiles()
        } catch {
            if (!$rel) { throw }
            $skipped++; continue
        }
        # A blocked child is local to that subtree. Reparse points still reject the plan.
        try {
            $target = Get-CheckedDownloadPath ([IO.Path]::Combine($newRoot,$rel))
            $occupied = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
            if ([IO.Directory]::Exists($target)) {
                foreach ($existing in ([IO.DirectoryInfo]::new($target)).GetFileSystemInfos()) {
                    [void]$occupied.Add($existing.Name.Normalize())
                }
            }
        } catch [IO.IOException],[UnauthorizedAccessException] {
            if (!$rel) { throw }
            $skipped++; continue
        }
        foreach ($subdir in $subdirs) {
            if ($manual) {
                $child = [IO.Path]::Combine($rel,$subdir.Name)
                if (!("$chosenParent\").StartsWith("$child\",[StringComparison]::OrdinalIgnoreCase)) { continue }
            }
            if (($subdir.Attributes -band [IO.FileAttributes]::ReparsePoint) -or
                $subdir.FullName -ieq $newRoot -or $subdir.Name.StartsWith('.') -or
                (Test-IsProtectedMigrateDir $subdir.FullName)) { $skipped++; continue }
            $pending.Push($subdir)
        }
        if ($manual -and !$rel.Equals($chosenParent,[StringComparison]::OrdinalIgnoreCase)) { continue }
        $skipped += $files.Count
        foreach ($group in (Get-MigrationCandidates $files $selected)) {
            $suffixes = [string[]]@($group.Members.Keys)
            [Array]::Sort($suffixes,[StringComparer]::Ordinal)
            for ($idx = 0; $idx -lt 10000; $idx++) {
                $name = if ($idx) { "$($group.Base) (migrated_$idx)" } else { $group.Stem }
                $conflict = $false
                $tooLong = $false
                foreach ($suffix in $suffixes) {
                    $leaf = $name + $suffix
                    if ($leaf.Length -gt 255 -or [IO.Path]::Combine($target,$leaf).Length -ge 260) { $tooLong = $true; break }
                    if ($occupied.Contains($leaf.Normalize())) { $conflict = $true; break }
                }
                if ($tooLong) { break }
                if ($conflict) { continue }
                $items = foreach ($suffix in $suffixes) {
                    $file = $group.Members[$suffix]
                    [void]$occupied.Add(($name + $suffix).Normalize())
                    [PSCustomObject]@{
                        Source=[IO.Path]::Combine($rel,$file.Name)
                        Target=[IO.Path]::Combine($rel,$name + $suffix)
                        Bytes=$file.Length
                        ModifiedUtcTicks=$file.LastWriteTimeUtc.Ticks
                    }
                }
                $families.Add([PSCustomObject]@{Files=[Array]::AsReadOnly([object[]]$items)})
                $skipped -= $items.Count
                break
            }
        }
    }
    # S4 must revalidate this snapshot, never expand it by rescanning the source.
    return [PSCustomObject]@{
        SourceRoot=$oldRoot; TargetRoot=$newRoot; Families=$families.AsReadOnly(); Skipped=$skipped
    }
}

# S4a only. The settings menu must stay on the read-only S3 path.
function Initialize-MigrationHandles {
    if ('VdMigrationIO' -as [type]) { return }
    Add-Type -TypeDefinition @'
using System;
using System.IO;
using System.ComponentModel;
using System.Runtime.InteropServices;
using Microsoft.Win32.SafeHandles;

public sealed class VdMigrationSnapshot {
    public readonly string Json;
    public readonly bool Approved;
    public VdMigrationSnapshot(string json) { Json = json; }
    private VdMigrationSnapshot(string json, bool approved) { Json = json; Approved = approved; }
    public VdMigrationSnapshot Confirm() { return new VdMigrationSnapshot(Json, true); }
}

public static class VdMigrationIO {
    [DllImport("kernel32.dll", CharSet=CharSet.Unicode, SetLastError=true)]
    private static extern bool CreateDirectoryW(string name, IntPtr security);
    public static void CreateSingleDirectory(string path) {
        if (!CreateDirectoryW(path, IntPtr.Zero)) throw new Win32Exception(Marshal.GetLastWin32Error());
    }
    [DllImport("kernel32.dll", CharSet=CharSet.Unicode, SetLastError=true)]
    private static extern bool MoveFileExW(string from, string to, uint flags);
    public static void PublishJournal(string from, string to) {
        // MOVEFILE_WRITE_THROUGH, without MOVEFILE_REPLACE_EXISTING or cross-volume fallback.
        if (!MoveFileExW(from, to, 8)) throw new Win32Exception(Marshal.GetLastWin32Error());
    }
    [DllImport("kernel32.dll", CharSet=CharSet.Unicode, SetLastError=true)]
    private static extern bool CreateHardLinkW(string name, string existing, IntPtr security);
    public static void Link(string from, string to) {
        if (!CreateHardLinkW(to, from, IntPtr.Zero)) throw new Win32Exception(Marshal.GetLastWin32Error());
    }
    public static bool SameTag(string expected, string actual) {
        if (expected.Length != 64 || actual.Length != 64) return false;
        int diff = 0;
        for (int i = 0; i < 64; i++) diff |= expected[i] ^ actual[i];
        return diff == 0;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct Info {
        public uint Attributes;
        public System.Runtime.InteropServices.ComTypes.FILETIME Created, Accessed, Modified;
        public uint Volume, SizeHigh, SizeLow, Links, IndexHigh, IndexLow;
    }
    [DllImport("kernel32.dll", CharSet=CharSet.Unicode, SetLastError=true)]
    private static extern SafeFileHandle CreateFileW(string name, uint access, uint share,
        IntPtr security, uint disposition, uint flags, IntPtr template);
    [DllImport("kernel32.dll", SetLastError=true)]
    private static extern bool GetFileInformationByHandle(SafeFileHandle h, out Info info);
    [DllImport("kernel32.dll", SetLastError=true)]
    private static extern bool ReadFile(SafeFileHandle h, byte[] buf, uint toRead, out uint read, IntPtr overlapped);
    [DllImport("kernel32.dll", SetLastError=true)]
    private static extern bool SetFilePointerEx(SafeFileHandle h, long dist, out long newPos, uint method);
    [DllImport("kernel32.dll", SetLastError=true)]
    private static extern bool SetFileInformationByHandle(SafeFileHandle h, int infoClass, ref byte deleteFile, uint size);

    // OPEN_EXISTING | OPEN_REPARSE_POINT. No delete sharing. Deny writers on source/target files.
    public static SafeFileHandle Open(string path, bool directory) {
        var h = CreateFileW(path, directory ? 0x80u : 0x80000000u, directory ? 3u : 1u,
            IntPtr.Zero, 3, directory ? 0x02200000u : 0x00200000u, IntPtr.Zero);
        if (h.IsInvalid) throw new Win32Exception(Marshal.GetLastWin32Error());
        return h;
    }
    public static string Sha256KeepOpen(SafeFileHandle h, long expectedSize) {
        long pos;
        if (!SetFilePointerEx(h, 0, out pos, 0)) throw new Win32Exception(Marshal.GetLastWin32Error());
        using (var sha = System.Security.Cryptography.SHA256.Create()) {
            var buf = new byte[1048576];
            long total = 0;
            uint got;
            while (true) {
                if (!ReadFile(h, buf, (uint)buf.Length, out got, IntPtr.Zero))
                    throw new Win32Exception(Marshal.GetLastWin32Error());
                if (got == 0) break;
                sha.TransformBlock(buf, 0, (int)got, null, 0);
                total += got;
            }
            sha.TransformFinalBlock(buf, 0, 0);
            if (total != expectedSize) throw new IOException("Migration digest length mismatch");
            return BitConverter.ToString(sha.Hash).Replace("-", "").ToLowerInvariant();
        }
    }
    public static void UnlinkVerified(string path, string expectedId, long size, long ticks, uint links, string expectedDigest) {
        // Exclusive DELETE | GENERIC_READ handle with OPEN_REPARSE_POINT -> verify identity (+ optional SHA256) -> FileDispositionInfo(1).
        var h = CreateFileW(path, 0x80010000u, 0u, IntPtr.Zero, 3, 0x00200000u, IntPtr.Zero);
        if (h.IsInvalid) throw new Win32Exception(Marshal.GetLastWin32Error());
        using (h) {
            if (!String.Equals(Id(h, false, size, ticks, links), expectedId, StringComparison.Ordinal))
                throw new IOException("Unlink identity mismatch");
            if (!String.IsNullOrEmpty(expectedDigest)) {
                using (var sha = System.Security.Cryptography.SHA256.Create()) {
                    var buf = new byte[1048576];
                    long total = 0;
                    uint got;
                    while (true) {
                        if (!ReadFile(h, buf, (uint)buf.Length, out got, IntPtr.Zero))
                            throw new Win32Exception(Marshal.GetLastWin32Error());
                        if (got == 0) break;
                        sha.TransformBlock(buf, 0, (int)got, null, 0);
                        total += got;
                    }
                    sha.TransformFinalBlock(buf, 0, 0);
                    string actual = BitConverter.ToString(sha.Hash).Replace("-", "").ToLowerInvariant();
                    if (total != size || !String.Equals(actual, expectedDigest, StringComparison.Ordinal))
                        throw new IOException("Unlink digest mismatch");
                }
            }
            byte del = 1;
            if (!SetFileInformationByHandle(h, 4, ref del, 1))
                throw new Win32Exception(Marshal.GetLastWin32Error());
        }
    }
    public static string Id(SafeFileHandle h, bool directory, long size, long ticks) {
        return Id(h, directory, size, ticks, 1);
    }
    public static string Id(SafeFileHandle h, bool directory, long size, long ticks, uint links) {
        Info i;
        if (!GetFileInformationByHandle(h, out i)) throw new Win32Exception(Marshal.GetLastWin32Error());
        if ((i.Attributes & 0x400) != 0 || ((i.Attributes & 16) != 0) != directory ||
            (i.IndexLow == 0 && i.IndexHigh == 0)) throw new IOException("Invalid migration handle");
        if (!directory) {
            long written = ((long)i.Modified.dwHighDateTime << 32) | (uint)i.Modified.dwLowDateTime;
            if (i.Links != links || (((long)i.SizeHigh << 32) | i.SizeLow) != size ||
                (ticks != 0 && DateTime.FromFileTimeUtc(written).Ticks != ticks))
                throw new IOException("Migration file changed");
        }
        return String.Format("{0:X8}:{1:X8}{2:X8}", i.Volume, i.IndexHigh, i.IndexLow);
    }
}
'@
}

function Get-MigrationDirectoryChain([string]$path, $pins, [switch]$Anchor) {
    # A protected parent may anchor a checked descendant, but is never the migration target.
    $dir = [IO.DirectoryInfo]::new($path)
    if (!$Anchor -or $dir.Parent) { [void](Get-CheckedDownloadPath $path) }
    if (!$Anchor -and (Test-IsProtectedMigrateDir $dir.FullName)) { throw '迁移目录不可用。' }
    $paths = [Collections.Generic.Stack[string]]::new()
    for ($part = $dir; $part; $part = $part.Parent) { $paths.Push($part.FullName) }
    $ids = foreach ($name in $paths) {
        $handle = [VdMigrationIO]::Open($name,$true)
        $pins.Add($handle)
        [VdMigrationIO]::Id($handle,$true,0,0)
    }
    return ($ids -join '/')
}

function Assert-MigrationTargetsFree($family, [string[]]$PublishedLeaves) {
    $exempt = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    if ($PublishedLeaves) {
        foreach ($l in $PublishedLeaves) { if ($l) { [void]$exempt.Add($l) } }
    }
    $names = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($entry in ([IO.DirectoryInfo]::new($family.Directory)).GetFileSystemInfos()) {
        if ($exempt.Contains($entry.Name)) { continue }
        [void]$names.Add($entry.Name.Normalize())
    }
    foreach ($file in $family.Files) {
        if (!$names.Add([IO.Path]::GetFileName($file.Target).Normalize())) { throw '目标已被占用。' }
    }
}

function Open-MigrationFamily($plan, $family, $pins, $sources, [switch]$AllowMissing, [string[]]$PublishedLeaves) {
    $rel = [IO.Path]::GetDirectoryName($family.Files[0].Source)
    foreach ($item in $family.Files) {
        foreach ($path in @($item.Source,$item.Target)) {
            if (!$path -or [IO.Path]::IsPathRooted($path) -or $path -match '[:/]|(^|\\)\.{1,2}(\\|$)|\\$' -or
                [IO.Path]::GetDirectoryName($path) -cne $rel) { throw '计划路径无效。' }
        }
    }
    $src = [IO.Path]::Combine($plan.SourceRoot,$rel)
    $dst = [IO.Path]::Combine($plan.TargetRoot,$rel)
    $srcChain = Get-MigrationDirectoryChain $src $pins
    $anchor = [IO.DirectoryInfo]::new((Get-CheckedDownloadPath $dst))
    if (Test-IsProtectedMigrateDir $anchor.FullName) { throw '迁移目录不可用。' }
    $missing = [Collections.Generic.Stack[string]]::new()
    while ($AllowMissing -and $anchor.Parent) {
        try { [void][IO.File]::GetAttributes($anchor.FullName); break }
        catch [IO.FileNotFoundException],[IO.DirectoryNotFoundException] {
            $missing.Push($anchor.Name)
            $anchor = $anchor.Parent
        }
    }
    $dstChain = Get-MigrationDirectoryChain $anchor.FullName $pins -Anchor:($missing.Count -gt 0)
    if (!$missing.Count -and $srcChain.Split('/')[-1] -eq $dstChain.Split('/')[-1]) { throw '迁移目录相同。' }
    $files = foreach ($item in $family.Files) {
        $h = [VdMigrationIO]::Open([IO.Path]::Combine($plan.SourceRoot,$item.Source),$false)
        $pins.Add($h)
        $sources.Add($h)
        $id = [VdMigrationIO]::Id($h,$false,$item.Bytes,$item.ModifiedUtcTicks)
        [PSCustomObject]@{Source=$item.Source; Target=$item.Target; Bytes=$item.Bytes
            ModifiedUtcTicks=$item.ModifiedUtcTicks; Id=$id}
    }
    $opened = [PSCustomObject]@{SourceChain=$srcChain; TargetChain=$dstChain; Directory=$dst
        Missing=$missing.ToArray(); Files=@($files)}
    if (!$missing.Count) { Assert-MigrationTargetsFree $opened $PublishedLeaves }
    return $opened
}

function New-MigrationSnapshot($plan) {
    # Call before displaying the confirmation. Display the immutable JSON copy, never the live plan.
    $ErrorActionPreference = 'Stop'
    Initialize-MigrationHandles
    $old = Get-CheckedDownloadPath $plan.SourceRoot
    $new = Get-CheckedDownloadPath $plan.TargetRoot
    if ($old -cne $plan.SourceRoot -or $new -cne $plan.TargetRoot -or $old -ieq $new -or
        $old.StartsWith("$new\",[StringComparison]::OrdinalIgnoreCase) -or
        (Test-IsProtectedMigrateDir $old) -or (Test-IsProtectedMigrateDir $new)) { throw '迁移根目录无效。' }
    $groups = foreach ($family in $plan.Families) {
        $pins = [Collections.Generic.List[IDisposable]]::new()
        try { Open-MigrationFamily $plan $family $pins ([Collections.Generic.List[object]]::new()) -AllowMissing }
        finally { foreach ($h in $pins) { $h.Dispose() } }
    }
    $copy = [PSCustomObject]@{SourceRoot=$old; TargetRoot=$new; Families=@($groups); Skipped=$plan.Skipped}
    return [VdMigrationSnapshot]::new(($copy | ConvertTo-Json -Depth 8 -Compress))
}

function Confirm-MigrationSnapshot($snapshot, [switch]$Approve) {
    if ($Approve -and $snapshot -is [VdMigrationSnapshot]) { return $snapshot.Confirm() }
}

function Initialize-MigrationDirectories($ticket) {
    # Execution only, before journal begin. Reopen the frozen members, never rescan the source.
    $ErrorActionPreference = 'Stop'
    if ($ticket -isnot [VdMigrationSnapshot] -or !$ticket.Approved) { throw '未确认迁移。' }
    $plan = $ticket.Json | ConvertFrom-Json
    if (!$plan.Families.Count -or !$ticket.Json.Equals((New-MigrationSnapshot $plan).Json)) {
        throw '确认后目录或文件已变化。'
    }
    $created = @{}
    $pins = [Collections.Generic.List[IDisposable]]::new()
    try {
        foreach ($family in $plan.Families) {
            if (!$family.Missing.Count) { continue }
            $anchor = [IO.DirectoryInfo]::new($family.Directory)
            foreach ($leaf in $family.Missing) { $anchor = $anchor.Parent }
            $parent = $anchor.FullName
            $chain = Get-MigrationDirectoryChain $parent $pins -Anchor
            if ($chain -cne $family.TargetChain) { throw '目标父目录已变化。' }
            foreach ($leaf in $family.Missing) {
                $parent = [IO.Path]::Combine($parent,$leaf)
                if (!$created.ContainsKey($parent)) {
                    # Create one component only. Never adopt an existing directory or junction.
                    [VdMigrationIO]::CreateSingleDirectory($parent)
                    $handle = [VdMigrationIO]::Open($parent,$true)
                    $pins.Add($handle)
                    $created[$parent] = [VdMigrationIO]::Id($handle,$true,0,0)
                }
                $chain += '/' + $created[$parent]
            }
            $family.TargetChain = $chain
            $family.Missing = @()
        }
        $ready = New-MigrationSnapshot $plan
        if (!$ready.Json.Equals(($plan | ConvertTo-Json -Depth 8 -Compress))) { throw '创建目录时文件或路径已变化。' }
        return $ready.Confirm()
    } finally {
        foreach ($h in $pins) { $h.Dispose() }
    }
}

function New-MigrationStageName { return '.vd-' + [Guid]::NewGuid().ToString('N') + '.part' }
function Sync-MigrationStage($handle) { $handle.Flush($true) }

function Copy-MigrationBytes($source, $stage, [long]$size) {
    $hash = [Security.Cryptography.SHA256]::Create()
    try {
        $buffer = [byte[]]::new(1048576)
        while (($n = $source.Read($buffer,0,$buffer.Length)) -gt 0) {
            [void]$hash.TransformBlock($buffer,0,$n,$null,0)
            $stage.Write($buffer,0,$n)
        }
        [void]$hash.TransformFinalBlock($buffer,0,0)
        $digest = [BitConverter]::ToString($hash.Hash)
        Sync-MigrationStage $stage
        $stage.Position = 0
        $hash.Initialize()
        if ($stage.Length -ne $size -or [BitConverter]::ToString($hash.ComputeHash($stage)) -cne $digest) {
            throw '暂存文件校验失败。'
        }
        return $digest.Replace('-','').ToLowerInvariant()
    } finally { $hash.Dispose() }
}

function New-MigrationStage($ticket, [int]$familyIndex, [int]$fileIndex, [string]$StageLeaf) {
    $ErrorActionPreference = 'Stop'
    if ($ticket -isnot [VdMigrationSnapshot] -or !$ticket.Approved -or $familyIndex -lt 0 -or $fileIndex -lt 0) {
        throw '没有确认此文件。'
    }
    $plan = $ticket.Json | ConvertFrom-Json
    if ($familyIndex -ge $plan.Families.Count) { throw '无此文件组。' }
    $family = $plan.Families[$familyIndex]
    if ($family.Missing.Count) { throw '尚未准备确认的目标目录。' }
    if ($fileIndex -ge $family.Files.Count) { throw '无此文件。' }
    $pins = [Collections.Generic.List[IDisposable]]::new()
    $sources = [Collections.Generic.List[object]]::new()
    try {
        $current = Open-MigrationFamily $plan $family $pins $sources
        if ($current.SourceChain -cne $family.SourceChain -or $current.TargetChain -cne $family.TargetChain) {
            throw '目录已变化。'
        }
        for ($i = 0; $i -lt $sources.Count; $i++) {
            if ($current.Files[$i].Id -cne $family.Files[$i].Id) { throw '源文件已变化。' }
        }
        $item = $family.Files[$fileIndex]
        $drive = [IO.DriveInfo]::new([IO.Path]::GetPathRoot($current.Directory))
        if ($drive.AvailableFreeSpace -lt $item.Bytes) { throw '暂存空间不足。' }
        $source = [IO.FileStream]::new($sources[$fileIndex],[IO.FileAccess]::Read)
        $pins.Add($source)
        if (!$PSBoundParameters.ContainsKey('StageLeaf')) { $StageLeaf = New-MigrationStageName }
        if ($StageLeaf -cnotmatch '\A\.vd-[0-9a-f]{32}\.part\z') { throw '无效的暂存名。' }
        $path = [IO.Path]::Combine($current.Directory,$StageLeaf)
        if ($path.Length -ge 260) { throw '暂存路径过长。' }
        # Never delete by name on error. S4b needs a journal and a fresh no-replace commit.
        $stage = [IO.FileStream]::new($path,[IO.FileMode]::CreateNew,[IO.FileAccess]::ReadWrite,[IO.FileShare]::None)
        $pins.Add($stage)
        $digest = Copy-MigrationBytes $source $stage $item.Bytes
        $stageId = [VdMigrationIO]::Id($stage.SafeFileHandle,$false,$item.Bytes,0)
        Assert-MigrationTargetsFree $current
        for ($i = 0; $i -lt $sources.Count; $i++) {
            $f = $family.Files[$i]
            if ([VdMigrationIO]::Id($sources[$i],$false,$f.Bytes,$f.ModifiedUtcTicks) -cne $f.Id) {
                throw '复制时源文件已变化。'
            }
        }
        return [PSCustomObject]@{Path=$path; Size=$item.Bytes; Sha256=$digest; Id=$stageId}
    } finally {
        for ($i = $pins.Count-1; $i -ge 0; $i--) { $pins[$i].Dispose() }
    }
}

# Immutable authenticated records, never instructions to remove or publish user data.
function Get-MigrationJournalTag([byte[]]$key, [string]$body) {
    $mac = [Security.Cryptography.HMACSHA256]::new($key)
    try { return [BitConverter]::ToString($mac.ComputeHash([Text.Encoding]::UTF8.GetBytes($body))).Replace('-','').ToLowerInvariant() }
    finally { $mac.Dispose() }
}

function Sync-MigrationJournal($stream) { $stream.Flush($true) }

function Write-MigrationJournalRecord($path, $key, [string]$body) {
    $tag = Get-MigrationJournalTag $key $body
    $data = [Text.Encoding]::UTF8.GetBytes($tag + [char]10 + $body)
    $temp = [IO.Path]::Combine([IO.Path]::GetDirectoryName($path),('.vd-' + [guid]::NewGuid().ToString('N') + '.tmp'))
    $stream = [IO.FileStream]::new($temp,[IO.FileMode]::CreateNew,[IO.FileAccess]::Write,[IO.FileShare]::None)
    try {
        $stream.Write($data,0,$data.Length)
        Sync-MigrationJournal $stream
    } finally { $stream.Dispose() }
    # Failed writes may leave a temp. Never remove by name or replace a prior record.
    [VdMigrationIO]::PublishJournal($temp,$path)
    if (!$body.Equals((Read-MigrationJournalRecord $path $key $data.Length))) { throw '迁移日志回读不匹配。' }
}

function Read-MigrationJournalRecord($path, $key, [long]$limit) {
    $h = [VdMigrationIO]::Open($path,$false)
    try {
        $stream = [IO.FileStream]::new($h,[IO.FileAccess]::Read)
        try {
            if ($stream.Length -le 65 -or $stream.Length -gt $limit) { throw '迁移日志长度无效。' }
            [void][VdMigrationIO]::Id($h,$false,$stream.Length,0)
            $reader = [IO.StreamReader]::new($stream,[Text.UTF8Encoding]::new($false,$true),$false)
            try { $raw = $reader.ReadToEnd() } finally { $reader.Dispose() }
        } finally { $stream.Dispose() }
    } finally { $h.Dispose() }
    if ($raw.Length -le 65 -or $raw[64] -ne [char]10) { throw '迁移日志格式错误。' }
    $body = $raw.Substring(65)
    $expected = Get-MigrationJournalTag $key $body
    if (![VdMigrationIO]::SameTag($expected,$raw.Substring(0,64))) { throw '迁移日志认证失败。' }
    return $body
}

function New-MigrationFinalLink([string]$from, [string]$to) {
    # Both paths share a pinned directory. CreateHardLinkW fails if the destination exists.
    [VdMigrationIO]::Link($from,$to)
}

function Remove-MigrationVerifiedFile([string]$path, [string]$expectedId, [long]$size, [long]$ticks, [uint32]$links, [string]$expectedDigest = '') {
    [VdMigrationIO]::UnlinkVerified($path, $expectedId, $size, $ticks, $links, $expectedDigest)
}

function Get-AuthenticatedCommittedMember([string]$folder, [string]$task, [byte[]]$key, [string]$beginTag, [int]$group, [int]$idx) {
    $stem = "$task.$group.$idx"
    $iHdr = "VDJ2|$stem|intent|$beginTag" + [char]10
    $iBody = Read-MigrationJournalRecord ([IO.Path]::Combine($folder,"$stem.intent")) $key 1024
    if (!$iBody.StartsWith($iHdr,[StringComparison]::Ordinal)) { throw '成员意图不匹配。' }
    $leaf = $iBody.Substring($iHdr.Length)
    if ($leaf -cnotmatch '\A\.vd-[0-9a-f]{32}\.part\z') { throw '成员暂存名无效。' }
    $sPfx = "VDJ2|$stem|stage|" + (Get-MigrationJournalTag $key $iBody) + [char]10
    $sBody = Read-MigrationJournalRecord ([IO.Path]::Combine($folder,"$stem.stage")) $key 1024
    if (!$sBody.StartsWith($sPfx + "$leaf|",[StringComparison]::Ordinal)) { throw '成员暂存回执不匹配。' }
    $cExp = "VDJ2|$stem|commit|" + (Get-MigrationJournalTag $key $sBody)
    if (!$cExp.Equals((Read-MigrationJournalRecord ([IO.Path]::Combine($folder,"$stem.commit")) $key 1024))) {
        throw '成员提交意图不匹配。'
    }
    $payload = $sBody.Substring($sPfx.Length)
    $dExp = "VDJ2|$stem|committed|" + (Get-MigrationJournalTag $key $cExp) + [char]10 + $payload
    $dBody = Read-MigrationJournalRecord ([IO.Path]::Combine($folder,"$stem.committed")) $key 1024
    if (!$dExp.Equals($dBody)) { throw '成员提交回执不匹配。' }
    $parts = $payload.Split('|')
    if ($parts.Count -ne 4) { throw '成员提交回执格式无效。' }
    return [PSCustomObject]@{
        Leaf=$leaf; Id=$parts[1]; Size=[long]$parts[2]; Digest=$parts[3]
        CommittedTag=(Get-MigrationJournalTag $key $dBody)
    }
}

function Get-FileSha256FromHandle($handle) {
    $stream = [IO.FileStream]::new($handle,[IO.FileAccess]::Read)
    try {
        $hash = [Security.Cryptography.SHA256]::Create()
        try { return [BitConverter]::ToString($hash.ComputeHash($stream)).Replace('-','').ToLowerInvariant() }
        finally { $hash.Dispose() }
    } finally { $stream.Dispose() }
}

function Get-AuthenticatedSiblingTargets([string]$folder, [string]$task, [byte[]]$key, [string]$beginTag,
        $family, [int]$group, [int]$excludeIndex, $entries, $pins) {
    $exempt = [Collections.Generic.List[string]]::new()
    $destEntries = [IO.Directory]::GetFileSystemEntries($family.Directory)
    for ($sib = 0; $sib -lt $family.Files.Count; $sib++) {
        if ($sib -eq $excludeIndex) { continue }
        $sStem = "$task.$group.$sib"
        $cPath = [IO.Path]::Combine($folder,"$sStem.commit")
        $dPath = [IO.Path]::Combine($folder,"$sStem.committed")
        $hasC = ($entries -contains $cPath)
        $hasD = ($entries -contains $dPath)
        if ($hasD -and !$hasC) { throw '兄弟成员提交记录异常。' }
        if (!$hasC) { continue }
        $iHdr = "VDJ2|$sStem|intent|$beginTag" + [char]10
        $iBody = Read-MigrationJournalRecord ([IO.Path]::Combine($folder,"$sStem.intent")) $key 1024
        if (!$iBody.StartsWith($iHdr,[StringComparison]::Ordinal)) { throw '兄弟成员意图不匹配。' }
        $sLeaf = $iBody.Substring($iHdr.Length)
        if ($sLeaf -cnotmatch '\A\.vd-[0-9a-f]{32}\.part\z') { throw '兄弟成员暂存名无效。' }
        $sPfx = "VDJ2|$sStem|stage|" + (Get-MigrationJournalTag $key $iBody) + [char]10
        $sBody = Read-MigrationJournalRecord ([IO.Path]::Combine($folder,"$sStem.stage")) $key 1024
        if (!$sBody.StartsWith($sPfx + "$sLeaf|",[StringComparison]::Ordinal)) { throw '兄弟成员暂存回执不匹配。' }
        $cExp = "VDJ2|$sStem|commit|" + (Get-MigrationJournalTag $key $sBody)
        if (!$cExp.Equals((Read-MigrationJournalRecord $cPath $key 1024))) { throw '兄弟成员提交意图不匹配。' }
        $parts = $sBody.Substring($sPfx.Length).Split('|')
        if ($parts.Count -ne 4) { throw '兄弟成员暂存回执格式无效。' }
        $expId = $parts[1]; $expBytes = [long]$parts[2]; $expDigest = $parts[3]
        $tLeaf = [IO.Path]::GetFileName($family.Files[$sib].Target)
        $tPath = [IO.Path]::Combine($family.Directory,$tLeaf)
        if ($destEntries -cnotcontains $tPath) {
            if ($hasD) { throw '已提交的兄弟成员目标缺失。' }
            continue
        }
        $sPath = [IO.Path]::Combine($family.Directory,$sLeaf)
        $sh = [VdMigrationIO]::Open($sPath,$false); $pins.Add($sh)
        $th = [VdMigrationIO]::Open($tPath,$false); $pins.Add($th)
        if ([VdMigrationIO]::Id($sh,$false,$expBytes,0,2) -cne $expId -or
            [VdMigrationIO]::Id($th,$false,$expBytes,0,2) -cne $expId) {
            throw '兄弟成员目标身份不匹配。'
        }
        $sStream = [IO.FileStream]::new($sh,[IO.FileAccess]::Read); $pins.Add($sStream)
        $sHash = [Security.Cryptography.SHA256]::Create()
        try { $sDigest = [BitConverter]::ToString($sHash.ComputeHash($sStream)).Replace('-','').ToLowerInvariant() }
        finally { $sHash.Dispose() }
        if ($sDigest -cne $expDigest) { throw '兄弟成员内容不匹配。' }
        if ($hasD) {
            $dExp = "VDJ2|$sStem|committed|" + (Get-MigrationJournalTag $key $cExp) +
                [char]10 + $sBody.Substring($sPfx.Length)
            if (!$dExp.Equals((Read-MigrationJournalRecord $dPath $key 1024))) { throw '兄弟成员提交回执不匹配。' }
        }
        $exempt.Add($tLeaf)
    }
    return [string[]]$exempt.ToArray()
}

function Invoke-MigrationJournal([string]$directory, [string]$task, [byte[]]$key, $ticket,
        [string]$action, [int]$group, [int]$index) {
    $ErrorActionPreference = 'Stop'
    if ($ticket -isnot [VdMigrationSnapshot] -or !$ticket.Approved -or $key.Length -ne 32 -or
        $task -cnotmatch '\A[0-9a-f]{32}\z' -or
        $action -cnotin 'begin','stage','check','inspect','commit','commit-family','inspect-family','cleanup-family' -or
        $group -lt 0 -or $index -lt 0) { throw '迁移日志参数无效。' }
    $folder = Get-CheckedDownloadPath $directory
    $plan = $ticket.Json | ConvertFrom-Json
    foreach ($root in @($plan.SourceRoot,$plan.TargetRoot)) {
        if ($folder -ieq $root -or $folder.StartsWith("$root\",[StringComparison]::OrdinalIgnoreCase)) {
            throw '请使用独立日志目录。'
        }
    }
    $pins = [Collections.Generic.List[IDisposable]]::new()
    try {
        $chain = Get-MigrationDirectoryChain $folder $pins
        $folderId = $chain.Split('/')[-1]
        foreach ($f in $plan.Families) {
            if ($f.Missing.Count) { throw '请在开始日志前准备确认的目标目录。' }
            if ($folderId -in $f.SourceChain.Split('/')[-1],$f.TargetChain.Split('/')[-1]) {
                throw '日志目录与迁移目录重合。'
            }
        }
        $begin = "VDJ2|$task|begin|$chain" + [char]10 + $ticket.Json
        if ([Text.Encoding]::UTF8.GetByteCount($begin) + 65 -gt 8MB) { throw '迁移快照过大。' }
        $start = [IO.Path]::Combine($folder,"$task.begin")
        if ($action -ceq 'begin') { Write-MigrationJournalRecord $start $key $begin; return }
        if (!$begin.Equals((Read-MigrationJournalRecord $start $key 8MB))) { throw '迁移快照不匹配。' }
        if ($group -ge $plan.Families.Count) { throw '不在确认范围。' }
        $beginTag = Get-MigrationJournalTag $key $begin
        $family = $plan.Families[$group]
        if ($action -ceq 'commit-family') {
            $famPath = [IO.Path]::Combine($folder,"$task.$group.family")
            $entriesNow = [IO.Directory]::GetFileSystemEntries($folder)
            if ($entriesNow -contains $famPath) { throw '整组已提交，请先核对。' }
            for ($i = 0; $i -lt $family.Files.Count; $i++) {
                $iPath = [IO.Path]::Combine($folder,"$task.$group.$i.intent")
                $sPath = [IO.Path]::Combine($folder,"$task.$group.$i.stage")
                if ($entriesNow -notcontains $iPath -and $entriesNow -notcontains $sPath) {
                    [void](Invoke-MigrationJournal $directory $task $key $ticket 'stage' $group $i)
                } else {
                    $st = Invoke-MigrationJournal $directory $task $key $ticket 'inspect' $group $i
                    if ($st.Status -cne 'verified') {
                        throw "成员 $i 状态为 $($st.Status)，停止整组提交并保留原文件。"
                    }
                }
            }
            $cTags = [Collections.Generic.List[string]]::new()
            for ($i = 0; $i -lt $family.Files.Count; $i++) {
                $res = Invoke-MigrationJournal $directory $task $key $ticket 'commit' $group $i
                if ($res.Status -cne 'committed') { throw '成员提交未完成。' }
                $rec = Read-MigrationJournalRecord ([IO.Path]::Combine($folder,"$task.$group.$i.committed")) $key 1024
                $cTags.Add((Get-MigrationJournalTag $key $rec))
            }
            $famBody = "VDJ2|$task.$group|family|" + ($cTags -join '|')
            Write-MigrationJournalRecord $famPath $key $famBody
            $mRows = for ($i = 0; $i -lt $family.Files.Count; $i++) {
                [PSCustomObject]@{Index=$i; Path=[IO.Path]::Combine($plan.TargetRoot,$family.Files[$i].Target); Status='committed'}
            }
            return [PSCustomObject]@{Status='committed'; Group=$group; Members=@($mRows)}
        }
        if ($action -ceq 'cleanup-family') {
            $entriesNow = [IO.Directory]::GetFileSystemEntries($folder)
            $famPath = [IO.Path]::Combine($folder,"$task.$group.family")
            $clnPath = [IO.Path]::Combine($folder,"$task.$group.cleanup")
            $donePath = [IO.Path]::Combine($folder,"$task.$group.cleaned")
            if ($entriesNow -notcontains $famPath) { throw '整组尚未完成提交核验，禁止清理原文件。' }
            if ($entriesNow -contains $clnPath -or $entriesNow -contains $donePath) { throw '已有清理记录，请先核对状态。' }
            $metas = for ($i = 0; $i -lt $family.Files.Count; $i++) {
                Get-AuthenticatedCommittedMember $folder $task $key $beginTag $group $i
            }
            $famExp = "VDJ2|$task.$group|family|" + (($metas | ForEach-Object { $_.CommittedTag }) -join '|')
            $famRec = Read-MigrationJournalRecord $famPath $key 4096
            if (!$famExp.Equals($famRec)) { throw '整组提交回执不匹配，禁止清理原文件。' }
            $rel = [IO.Path]::GetDirectoryName($family.Files[0].Source)
            $srcDir = [IO.Path]::Combine($plan.SourceRoot,$rel)
            $dstDir = [IO.Path]::Combine($plan.TargetRoot,$rel)
            $srcChain = Get-MigrationDirectoryChain $srcDir $pins
            $dstChain = Get-MigrationDirectoryChain $dstDir $pins
            if ($srcChain -cne $family.SourceChain -or $dstChain -cne $family.TargetChain) {
                throw '迁移目录已变化，停止清理并保留原文件。'
            }
            # Full pre-cleanup verification of EVERY target, .part alias, and source (file handles closed after check).
            for ($i = 0; $i -lt $family.Files.Count; $i++) {
                $m = $metas[$i]; $f = $family.Files[$i]
                $tPath = [IO.Path]::Combine($dstDir,[IO.Path]::GetFileName($f.Target))
                $pPath = [IO.Path]::Combine($dstDir,$m.Leaf)
                $sPath = [IO.Path]::Combine($plan.SourceRoot,$f.Source)
                $th = [VdMigrationIO]::Open($tPath,$false)
                try {
                    if ([VdMigrationIO]::Id($th,$false,$m.Size,0,2) -cne $m.Id) { throw '目标文件身份不匹配。' }
                    if ((Get-FileSha256FromHandle $th) -cne $m.Digest) { throw '目标文件内容不匹配。' }
                } finally { $th.Dispose() }
                $ph = [VdMigrationIO]::Open($pPath,$false)
                try {
                    if ([VdMigrationIO]::Id($ph,$false,$m.Size,0,2) -cne $m.Id) { throw '暂存别名身份不匹配。' }
                } finally { $ph.Dispose() }
                $sh = [VdMigrationIO]::Open($sPath,$false)
                try {
                    if ([VdMigrationIO]::Id($sh,$false,$f.Bytes,$f.ModifiedUtcTicks,1) -cne $f.Id) { throw '源文件身份不匹配。' }
                    if ((Get-FileSha256FromHandle $sh) -cne $m.Digest) { throw '源文件内容不匹配。' }
                } finally { $sh.Dispose() }
            }
            $clnBody = "VDJ2|$task.$group|cleanup|" + (Get-MigrationJournalTag $key $famRec)
            Write-MigrationJournalRecord $clnPath $key $clnBody

            $retainedParts = [Collections.Generic.List[string]]::new()
            $retainedSources = [Collections.Generic.List[string]]::new()
            $verifiedTargets = @(for ($i = 0; $i -lt $family.Files.Count; $i++) {
                [IO.Path]::Combine($dstDir,[IO.Path]::GetFileName($family.Files[$i].Target))
            })
            # Phase A: unlink verified .part hard-link aliases first (sources stay 100% untouched).
            for ($i = 0; $i -lt $family.Files.Count; $i++) {
                $m = $metas[$i]
                $pPath = [IO.Path]::Combine($dstDir,$m.Leaf)
                try { Remove-MigrationVerifiedFile $pPath $m.Id $m.Size 0 2 }
                catch { $retainedParts.Add($pPath) }
            }
            if ($retainedParts.Count -gt 0) {
                for ($i = 0; $i -lt $family.Files.Count; $i++) {
                    $retainedSources.Add([IO.Path]::Combine($plan.SourceRoot,$family.Files[$i].Source))
                }
                return [PSCustomObject]@{
                    Status='cleanup_incomplete'; Group=$group
                    RetainedParts=@($retainedParts); RetainedSources=@($retainedSources)
                    VerifiedTargets=$verifiedTargets
                    Message='目标文件已写入，部分暂存别名未能清理；已保留全部原文件，请人工核对。'
                }
            }
            # Phase B..D: pin ALL target handles with FILE_SHARE_READ (denying write & delete/rename)
            # across full digest re-verification, source unlinks, final checks, and .cleaned receipt!
            $lockedTargets = [Collections.Generic.List[IDisposable]]::new()
            try {
                # Phase B: lock & re-verify ALL targets intact at nlink==1 (ID + full SHA-256) before touching ANY source!
                for ($i = 0; $i -lt $family.Files.Count; $i++) {
                    $m = $metas[$i]; $tPath = $verifiedTargets[$i]
                    $th = [VdMigrationIO]::Open($tPath,$false)
                    $lockedTargets.Add($th)
                    if ([VdMigrationIO]::Id($th,$false,$m.Size,0,1) -cne $m.Id) { throw '目标文件复核失败，目标已不可信，已保留全部原文件。' }
                    if ([VdMigrationIO]::Sha256KeepOpen($th,$m.Size) -cne $m.Digest) { throw '目标文件内容校验失败，目标已不可信，已保留全部原文件。' }
                }
                # Phase C: unlink verified sources one-by-one while holding all target no-write/no-delete locks.
                for ($i = 0; $i -lt $family.Files.Count; $i++) {
                    $m = $metas[$i]; $f = $family.Files[$i]
                    $sPath = [IO.Path]::Combine($plan.SourceRoot,$f.Source)
                    if ([VdMigrationIO]::Id($lockedTargets[$i],$false,$m.Size,0,1) -cne $m.Id) { throw '目标文件状态异常，停止清理。' }
                    try {
                        Remove-MigrationVerifiedFile $sPath $f.Id $f.Bytes $f.ModifiedUtcTicks 1 $m.Digest
                    } catch { $retainedSources.Add($sPath) }
                }
                if ($retainedSources.Count -gt 0) {
                    return [PSCustomObject]@{
                        Status='cleanup_incomplete'; Group=$group
                        RetainedParts=@(); RetainedSources=@($retainedSources)
                        VerifiedTargets=$verifiedTargets
                        Message='目标文件已安全写入并校验通过，部分原文件未能自动清理，请人工核对处理。'
                    }
                }
                # Phase D: confirm all pinned targets remain intact and no source/.part remains before writing .cleaned.
                $destAfter = [IO.Directory]::GetFileSystemEntries($dstDir)
                $srcAfter = [IO.Directory]::GetFileSystemEntries($srcDir)
                for ($i = 0; $i -lt $family.Files.Count; $i++) {
                    $m = $metas[$i]; $f = $family.Files[$i]
                    $pPath = [IO.Path]::Combine($dstDir,$m.Leaf)
                    $sPath = [IO.Path]::Combine($plan.SourceRoot,$f.Source)
                    if ($destAfter -contains $pPath -or $srcAfter -contains $sPath) { throw '清理后仍有残留文件，请人工核对。' }
                    if ([VdMigrationIO]::Id($lockedTargets[$i],$false,$m.Size,0,1) -cne $m.Id) { throw '目标文件复核失败。' }
                }
                $doneBody = "VDJ2|$task.$group|cleaned|" + (Get-MigrationJournalTag $key $clnBody)
                Write-MigrationJournalRecord $donePath $key $doneBody
            } finally {
                foreach ($lh in $lockedTargets) { try { $lh.Dispose() } catch {} }
            }
            return [PSCustomObject]@{
                Status='cleaned'; Group=$group
                RetainedParts=@(); RetainedSources=@(); VerifiedTargets=$verifiedTargets
            }
        }
        if ($action -ceq 'inspect-family') {
            $entriesNow = [IO.Directory]::GetFileSystemEntries($folder)
            $famPath = [IO.Path]::Combine($folder,"$task.$group.family")
            $clnPath = [IO.Path]::Combine($folder,"$task.$group.cleanup")
            $donePath = [IO.Path]::Combine($folder,"$task.$group.cleaned")
            if ($entriesNow -contains $donePath -and $entriesNow -notcontains $clnPath) { throw '清理回执缺少清理意图。' }
            if ($entriesNow -contains $clnPath) {
                if ($entriesNow -notcontains $famPath) { throw '清理记录缺少整组提交回执。' }
                $metas = for ($i = 0; $i -lt $family.Files.Count; $i++) {
                    Get-AuthenticatedCommittedMember $folder $task $key $beginTag $group $i
                }
                $famExp = "VDJ2|$task.$group|family|" + (($metas | ForEach-Object { $_.CommittedTag }) -join '|')
                $famRec = Read-MigrationJournalRecord $famPath $key 4096
                if (!$famExp.Equals($famRec)) { throw '整组提交回执不匹配。' }
                $clnExp = "VDJ2|$task.$group|cleanup|" + (Get-MigrationJournalTag $key $famRec)
                $clnRec = Read-MigrationJournalRecord $clnPath $key 1024
                if (!$clnExp.Equals($clnRec)) { throw '清理意图不匹配。' }
                $hasDone = ($entriesNow -contains $donePath)
                if ($hasDone) {
                    $doneExp = "VDJ2|$task.$group|cleaned|" + (Get-MigrationJournalTag $key $clnRec)
                    if (!$doneExp.Equals((Read-MigrationJournalRecord $donePath $key 1024))) { throw '清理完成回执不匹配。' }
                }
                $rel = [IO.Path]::GetDirectoryName($family.Files[0].Source)
                $srcDir = [IO.Path]::Combine($plan.SourceRoot,$rel)
                $dstDir = [IO.Path]::Combine($plan.TargetRoot,$rel)
                if ((Get-MigrationDirectoryChain $srcDir $pins) -cne $family.SourceChain -or
                    (Get-MigrationDirectoryChain $dstDir $pins) -cne $family.TargetChain) { throw '迁移目录已变化。' }
                $destEntries = [IO.Directory]::GetFileSystemEntries($dstDir)
                $srcEntries = [IO.Directory]::GetFileSystemEntries($srcDir)
                $retainedParts = [Collections.Generic.List[string]]::new()
                $retainedSources = [Collections.Generic.List[string]]::new()
                $mRows = [Collections.Generic.List[object]]::new()
                for ($i = 0; $i -lt $family.Files.Count; $i++) {
                    $m = $metas[$i]; $f = $family.Files[$i]
                    $tPath = [IO.Path]::Combine($dstDir,[IO.Path]::GetFileName($f.Target))
                    $pPath = [IO.Path]::Combine($dstDir,$m.Leaf)
                    $sPath = [IO.Path]::Combine($plan.SourceRoot,$f.Source)
                    $partExists = ($destEntries -ccontains $pPath)
                    $srcExists = ($srcEntries -ccontains $sPath)
                    $expLinks = if ($partExists) { 2 } else { 1 }
                    $th = [VdMigrationIO]::Open($tPath,$false)
                    try {
                        if ([VdMigrationIO]::Id($th,$false,$m.Size,0,$expLinks) -cne $m.Id) { throw '目标文件身份不匹配。' }
                        if ((Get-FileSha256FromHandle $th) -cne $m.Digest) { throw '目标文件内容不匹配。' }
                    } finally { $th.Dispose() }
                    if ($partExists) {
                        $ph = [VdMigrationIO]::Open($pPath,$false)
                        try { if ([VdMigrationIO]::Id($ph,$false,$m.Size,0,2) -cne $m.Id) { throw '暂存别名身份不匹配。' } }
                        finally { $ph.Dispose() }
                        $retainedParts.Add($pPath)
                    }
                    if ($srcExists) {
                        # Source may remain because it was locked or swapped by the user; never touch it, just record for review.
                        try {
                            $sh = [VdMigrationIO]::Open($sPath,$false)
                            try { [void]([VdMigrationIO]::Id($sh,$false,$f.Bytes,$f.ModifiedUtcTicks,1)) }
                            finally { $sh.Dispose() }
                        } catch {
                            if ($hasDone) { throw '源文件身份不匹配。' }
                        }
                        $retainedSources.Add($sPath)
                    }
                    $mSt = if (!$partExists -and !$srcExists) { 'cleaned' } else { 'cleanup_incomplete' }
                    $mRows.Add([PSCustomObject]@{Index=$i; Source=$f.Source; Target=$f.Target; Status=$mSt; Path=$tPath})
                }
                if ($hasDone) {
                    if ($retainedParts.Count -gt 0 -or $retainedSources.Count -gt 0) { throw '清理完成回执与残留文件不匹配。' }
                    return [PSCustomObject]@{Status='cleaned'; Group=$group; Members=@($mRows); RetainedParts=@(); RetainedSources=@()}
                }
                return [PSCustomObject]@{
                    Status='cleanup_incomplete'; Group=$group; Members=@($mRows)
                    RetainedParts=@($retainedParts); RetainedSources=@($retainedSources)
                    Message='目标文件已安全写入，清理尚未完成，请人工核对残留文件。'
                }
            }
            $mRows = [Collections.Generic.List[object]]::new()
            $cTags = [Collections.Generic.List[string]]::new()
            for ($i = 0; $i -lt $family.Files.Count; $i++) {
                $m = $family.Files[$i]
                $iPath = [IO.Path]::Combine($folder,"$task.$group.$i.intent")
                if ($entriesNow -notcontains $iPath) {
                    foreach ($ext in '.stage','.commit','.committed') {
                        if ($entriesNow -contains [IO.Path]::Combine($folder,"$task.$group.$i$ext")) { throw '成员日志残缺。' }
                    }
                    $mRows.Add([PSCustomObject]@{Index=$i; Source=$m.Source; Target=$m.Target
                        Status='unstarted'; Path=[IO.Path]::Combine($plan.TargetRoot,$m.Target)})
                    continue
                }
                $res = Invoke-MigrationJournal $directory $task $key $ticket 'inspect' $group $i
                $row = [PSCustomObject]@{Index=$i; Source=$m.Source; Target=$m.Target
                    Status=$res.Status; Path=$res.Path; Message=$res.Message}
                $mRows.Add($row)
                if ($res.Status -ceq 'committed') {
                    $rec = Read-MigrationJournalRecord ([IO.Path]::Combine($folder,"$task.$group.$i.committed")) $key 1024
                    $cTags.Add((Get-MigrationJournalTag $key $rec))
                }
            }
            $statuses = @($mRows | ForEach-Object { $_.Status })
            $allComm = (@($statuses | Where-Object { $_ -cne 'committed' }).Count -eq 0)
            $famStatus = if ($entriesNow -contains $famPath) {
                if (!$allComm) { throw '整组回执与成员状态不匹配。' }
                $expFam = "VDJ2|$task.$group|family|" + ($cTags -join '|')
                if (!$expFam.Equals((Read-MigrationJournalRecord $famPath $key 4096))) { throw '整组提交回执不匹配。' }
                'committed'
            } elseif ($allComm -or (@($statuses | Where-Object { $_ -cin 'committed','linked','pending' }).Count -gt 0)) {
                'partial'
            } elseif (@($statuses | Where-Object { $_ -cne 'verified' }).Count -eq 0) {
                'staged'
            } elseif (@($statuses | Where-Object { $_ -cne 'unstarted' }).Count -eq 0) {
                'unstarted'
            } else {
                'manual'
            }
            return [PSCustomObject]@{Status=$famStatus; Group=$group; Members=@($mRows)}
        }
        if ($index -ge $family.Files.Count) {
            throw '不在确认范围。'
        }
        $item = $family.Files[$index]
        $stem = "$task.$group.$index"
        $header = "VDJ2|$stem|intent|$beginTag" + [char]10
        $stageHeader = "VDJ2|$stem|stage|"
        $pending = [IO.Path]::Combine($folder,"$stem.intent")
        $record = [IO.Path]::Combine($folder,"$stem.stage")
        if ($action -ceq 'stage') {
            foreach ($entry in @($pending,$record)) {
                if ([IO.File]::Exists($entry) -or [IO.Directory]::Exists($entry)) { throw '已有暂存记录或未完成的意图。' }
            }
            $leaf = New-MigrationStageName
            if ($leaf -cnotmatch '\A\.vd-[0-9a-f]{32}\.part\z') { throw '无效的暂存名。' }
            if ([IO.Path]::Combine($family.Directory,$leaf).Length -ge 260) { throw '暂存路径过长。' }
            $intent = $header + $leaf
            Write-MigrationJournalRecord $pending $key $intent
            $result = New-MigrationStage $ticket $group $index -StageLeaf $leaf
            if (![IO.Path]::GetFileName($result.Path).Equals($leaf)) { throw '暂存文件与计划不符。' }
            $prefix = $stageHeader + (Get-MigrationJournalTag $key $intent) + [char]10
            Write-MigrationJournalRecord $record $key ($prefix + "$leaf|$($result.Id)|$($result.Size)|$($result.Sha256)")
            return $result
        }
        $intent = Read-MigrationJournalRecord $pending $key 1024
        if (!$intent.StartsWith($header,[StringComparison]::Ordinal)) { throw '迁移意图不匹配。' }
        $leaf = $intent.Substring($header.Length)
        $prefix = $stageHeader + (Get-MigrationJournalTag $key $intent) + [char]10
        if ($leaf -cnotmatch '\A\.vd-[0-9a-f]{32}\.part\z') { throw '无效的暂存名。' }
        $commitPath = [IO.Path]::Combine($folder,"$stem.commit")
        $receiptPath = [IO.Path]::Combine($folder,"$stem.committed")
        $entries = [IO.Directory]::GetFileSystemEntries($folder)
        $publishing = $entries -contains $commitPath
        $done = $entries -contains $receiptPath
        if (($done -and !$publishing) -or ($publishing -and $action -cne 'inspect')) {
            throw '已有提交记录，请先核对。'
        }
        $targetLeaf = [IO.Path]::GetFileName($item.Target)
        $allowed = [Collections.Generic.List[string]]::new()
        if ($publishing) { $allowed.Add($targetLeaf) }
        $sibLeaves = Get-AuthenticatedSiblingTargets $folder $task $key $beginTag $family $group $index $entries $pins
        foreach ($sl in $sibLeaves) { $allowed.Add($sl) }
        $sources = [Collections.Generic.List[object]]::new()
        $current = Open-MigrationFamily $plan $family $pins $sources -PublishedLeaves $allowed.ToArray()
        if ($current.SourceChain -cne $family.SourceChain -or $current.TargetChain -cne $family.TargetChain) {
            throw '目录已变化。'
        }
        for ($i = 0; $i -lt $sources.Count; $i++) {
            if ($current.Files[$i].Id -cne $family.Files[$i].Id) { throw '源文件已变化。' }
        }
        $path = [IO.Path]::Combine($current.Directory,$leaf)
        try { $body = Read-MigrationJournalRecord $record $key 1024 }
        catch {
            $fault = $_.Exception.GetBaseException()
            if ($publishing -or $action -cne 'inspect' -or $fault -isnot [ComponentModel.Win32Exception] -or
                $fault.NativeErrorCode -ne 2) { throw }
            return [PSCustomObject]@{Status='manual'; Path=$path
                Message='缺少已认证回执。保留原文件和暂存文件，人工核对后重新确认并新建任务。'}
        }
        if (!$body.StartsWith($prefix + "$leaf|",[StringComparison]::Ordinal)) { throw '暂存记录不匹配。' }
        $h = [VdMigrationIO]::Open($path,$false)
        $pins.Add($h)
        $targetPath = [IO.Path]::Combine($current.Directory,$targetLeaf)
        $linked = $publishing -and ([IO.Directory]::GetFileSystemEntries($current.Directory) -ccontains $targetPath)
        $links = if ($linked) { 2 } else { 1 }
        $id = [VdMigrationIO]::Id($h,$false,$item.Bytes,0,$links)
        if (!$body.StartsWith($prefix + "$leaf|$id|$($item.Bytes)|",[StringComparison]::Ordinal)) {
            throw '暂存身份不匹配。'
        }
        $stream = [IO.FileStream]::new($h,[IO.FileAccess]::Read)
        $pins.Add($stream)
        $hash = [Security.Cryptography.SHA256]::Create()
        try { $digest = [BitConverter]::ToString($hash.ComputeHash($stream)).Replace('-','').ToLowerInvariant() }
        finally { $hash.Dispose() }
        if (!$body.Equals($prefix + "$leaf|$id|$($item.Bytes)|$digest")) { throw '暂存身份或内容不匹配。' }
        if ($action -ceq 'check') {
            return [PSCustomObject]@{Path=$path; Size=$item.Bytes; Sha256=$digest; Id=$id}
        }
        # The authenticated stage binds the intent, task, exact member and approved parent chains.
        $commitBody = "VDJ2|$stem|commit|" + (Get-MigrationJournalTag $key $body)
        $receipt = "VDJ2|$stem|committed|" + (Get-MigrationJournalTag $key $commitBody) +
            [char]10 + "$leaf|$id|$($item.Bytes)|$digest"
        if ($publishing -and !$commitBody.Equals((Read-MigrationJournalRecord $commitPath $key 1024))) {
            throw '提交意图不匹配。'
        }
        if ($done -and (!$linked -or !$receipt.Equals((Read-MigrationJournalRecord $receiptPath $key 1024)))) {
            throw '提交回执或最终文件不匹配。'
        }
        $sourceStream = [IO.FileStream]::new($sources[$index],[IO.FileAccess]::Read)
        $pins.Add($sourceStream)
        $hash = [Security.Cryptography.SHA256]::Create()
        try { $sourceDigest = [BitConverter]::ToString($hash.ComputeHash($sourceStream)).Replace('-','').ToLowerInvariant() }
        finally { $hash.Dispose() }
        if ($sourceDigest -cne $digest) { throw '源文件内容已变化。' }
        if ($action -ceq 'commit') {
            Write-MigrationJournalRecord $commitPath $key $commitBody
            New-MigrationFinalLink $path $targetPath
        } elseif (!$publishing) {
            return [PSCustomObject]@{Status='verified'; Path=$path}
        } elseif (!$linked) {
            return [PSCustomObject]@{Status='pending'; Path=$targetPath}
        }
        # Stage remains pinned against writes and deletion until after receipt readback.
        $final = [VdMigrationIO]::Open($targetPath,$false)
        $pins.Add($final)
        if ([VdMigrationIO]::Id($h,$false,$item.Bytes,0,2) -cne $id -or
            [VdMigrationIO]::Id($final,$false,$item.Bytes,0,2) -cne $id) { throw '最终文件身份不匹配。' }
        if ($action -ceq 'commit') {
            Write-MigrationJournalRecord $receiptPath $key $receipt
            $done = $true
        }
        $status = if ($done) { 'committed' } else { 'linked' }
        return [PSCustomObject]@{Status=$status; Path=$targetPath}
    } finally {
        for ($i = $pins.Count-1; $i -ge 0; $i--) { $pins[$i].Dispose() }
    }
}

function Invoke-MigrationTask([string]$directory, [string]$vault, [string]$action,
        [string]$task, $ticket, [int]$group=0, [int]$index=0) {
    # Only inspect can reconstruct a snapshot. A task ID alone never authorizes staging or publication.
    $ErrorActionPreference = 'Stop'
    Initialize-MigrationHandles
    Add-Type -AssemblyName System.Security
    if ($action -cnotin 'begin','stage','inspect','commit','commit-family','inspect-family','cleanup-family') { throw '不支持此迁移操作。' }
    $logs = Get-CheckedDownloadPath $directory
    $store = Get-CheckedDownloadPath $vault
    if ($logs.StartsWith("$store\",[StringComparison]::OrdinalIgnoreCase) -or
        $store.StartsWith("$logs\",[StringComparison]::OrdinalIgnoreCase)) { throw '恢复目录必须与日志目录分开。' }
    if ($action -cnotin 'inspect','inspect-family') {
        if ($ticket -isnot [VdMigrationSnapshot] -or !$ticket.Approved) { throw '未确认迁移。' }
        $plan = $ticket.Json | ConvertFrom-Json
        foreach ($root in @($plan.SourceRoot,$plan.TargetRoot)) {
            if ($store -ieq $root -or $store.StartsWith("$root\",[StringComparison]::OrdinalIgnoreCase)) {
                throw '请使用独立的恢复目录。'
            }
        }
    }
    $key = $saved = $null
    $pins = [Collections.Generic.List[IDisposable]]::new()
    try {
        $chain = Get-MigrationDirectoryChain $logs $pins
        $privateChain = Get-MigrationDirectoryChain $store $pins
        if ($chain.Split('/')[-1] -eq $privateChain.Split('/')[-1]) { throw '请使用独立的恢复目录。' }
        if ($action -ceq 'begin') { $task = [guid]::NewGuid().ToString('N') }
        if ($task -cnotmatch '\A[0-9a-f]{32}\z') { throw '缺少有效的任务编号。' }
        $scope = [Security.Cryptography.DataProtectionScope]::CurrentUser
        $entropy = [Text.Encoding]::UTF8.GetBytes("VDJ2|$task|$chain|$privateChain")
        $path = [IO.Path]::Combine($store,"$task.key")
        if ($action -ceq 'begin') {
            $key = [byte[]]::new(32)
            $rng = [Security.Cryptography.RandomNumberGenerator]::Create()
            try { $rng.GetBytes($key) } finally { $rng.Dispose() }
            $protected = [Security.Cryptography.ProtectedData]::Protect($key,$entropy,$scope)
            Invoke-MigrationJournal $logs $task $key $ticket begin $group $index
            $tmp = [IO.Path]::Combine($store,('.vd-' + [guid]::NewGuid().ToString('N') + '.tmp'))
            $stream = [IO.FileStream]::new($tmp,[IO.FileMode]::CreateNew,[IO.FileAccess]::Write,[IO.FileShare]::None)
            try { $stream.Write($protected,0,$protected.Length); $stream.Flush($true) }
            finally { $stream.Dispose() }
            [VdMigrationIO]::PublishJournal($tmp,$path)
        }
        $h = [VdMigrationIO]::Open($path,$false)
        $pins.Add($h)
        $reader = [IO.FileStream]::new($h,[IO.FileAccess]::Read)
        $pins.Add($reader)
        if ($reader.Length -le 0 -or $reader.Length -gt 4096) { throw '恢复凭据长度异常。' }
        [void][VdMigrationIO]::Id($h,$false,$reader.Length,0)
        $data = [byte[]]::new($reader.Length)
        if ($reader.Read($data,0,$data.Length) -ne $data.Length) { throw '恢复凭据读取不完整。' }
        $saved = [Security.Cryptography.ProtectedData]::Unprotect($data,$entropy,$scope)
        if ($saved.Length -ne 32) { throw '恢复凭据异常。请保留文件并人工核对。' }
        if ($action -ceq 'begin') {
            if (![Collections.StructuralComparisons]::StructuralEqualityComparer.Equals($key,$saved)) {
                throw '恢复凭据回读不匹配。'
            }
            return $task
        }
        if ($action -cin 'inspect','inspect-family') {
            $begin = Read-MigrationJournalRecord ([IO.Path]::Combine($logs,"$task.begin")) $saved 8MB
            $header = "VDJ2|$task|begin|$chain" + [char]10
            if (!$begin.StartsWith($header,[StringComparison]::Ordinal)) { throw '任务或日志目录不匹配。' }
            $ticket = [VdMigrationSnapshot]::new($begin.Substring($header.Length)).Confirm()
        }
        return Invoke-MigrationJournal $logs $task $saved $ticket $action $group $index
    } catch {
        if ($action -cnotin 'inspect','inspect-family') { throw }
        throw [IO.InvalidDataException]::new('无法核实暂存记录。保留原文件和所有副本，人工核对后重新确认并新建任务。',$_.Exception)
    } finally {
        foreach ($secret in @($key,$saved)) {
            if ($null -ne $secret) { [Array]::Clear($secret,0,$secret.Length) }
        }
        for ($i = $pins.Count-1; $i -ge 0; $i--) { $pins[$i].Dispose() }
    }
}

function Get-MigrationPrivateDirs {
    $root = if (-not [string]::IsNullOrWhiteSpace($env:LOCALAPPDATA)) {
        [IO.Path]::Combine($env:LOCALAPPDATA, 'VideoDownloader', 'migration')
    } else {
        [IO.Path]::Combine([IO.Path]::GetTempPath(), 'VideoDownloader', 'migration')
    }
    $logs = [IO.Path]::Combine($root, 'logs')
    $vault = [IO.Path]::Combine($root, 'vault')
    [void][IO.Directory]::CreateDirectory($logs)
    [void][IO.Directory]::CreateDirectory($vault)
    return [PSCustomObject]@{ Logs = $logs; Vault = $vault }
}

function Show-DownloadMigrationPreview($plan, [bool]$AskConfirm = $false) {
    [long]$total = 0
    foreach ($family in $plan.Families) { foreach ($item in $family.Files) { $total += $item.Bytes } }
    Write-Host "$($plan.SourceRoot) → $($plan.TargetRoot)"
    Write-Host "可迁移 $($plan.Families.Count) 组，共 $(Format-FileSize $total)，跳过 $($plan.Skipped) 项。"
    foreach ($family in $plan.Families) {
        foreach ($item in $family.Files) { Write-Host "  $($item.Source) → $($item.Target)" }
    }
    if (!$AskConfirm -or !$plan.Families.Count) {
        [void](Read-Host $(if (!$plan.Families.Count) { '没有可迁移的文件，按回车返回' } else { '仅预览，未移动文件或更改目录。按回车返回' }))
        return $false
    }
    $confirm = Read-Host '输入 y 确认迁移以上文件并更改保存位置，直接回车取消'
    return ($null -ne $confirm -and $confirm.Trim() -ieq 'y')
}

function Invoke-ConfirmedDownloadMigration($approvedSnapshot) {
    $mutex = [Threading.Mutex]::new($false, 'Local\SteamwoodVideoDownloaderMigration')
    $locked = $false
    try {
        try { $locked = $mutex.WaitOne(0) } catch [Threading.AbandonedMutexException] { $locked = $true }
        if (!$locked) { throw '已有另一个迁移任务正在运行，请稍后再试。' }
        $ready = Initialize-MigrationDirectories $approvedSnapshot
        $plan = $ready.Json | ConvertFrom-Json
        $dirs = Get-MigrationPrivateDirs
        $taskId = Invoke-MigrationTask $dirs.Logs $dirs.Vault 'begin' -Ticket $ready
        $cleaned = 0; $incomplete = 0; $failed = 0
        $retainedParts = [Collections.Generic.List[string]]::new()
        $retainedSources = [Collections.Generic.List[string]]::new()
        $errors = [Collections.Generic.List[string]]::new()
        for ($g = 0; $g -lt $plan.Families.Count; $g++) {
            try {
                $pub = Invoke-MigrationTask $dirs.Logs $dirs.Vault 'commit-family' -Task $taskId -Ticket $ready -Group $g
                if ($pub.Status -cne 'committed') { throw '整组提交未完成。' }
            } catch {
                $failed++
                $errors.Add("第 $($g + 1) 组提交失败：$($_.Exception.Message)")
                continue
            }
            try {
                $cln = Invoke-MigrationTask $dirs.Logs $dirs.Vault 'cleanup-family' -Task $taskId -Ticket $ready -Group $g
                if ($cln.Status -ceq 'cleaned') {
                    $cleaned++
                } else {
                    if ($cln.RetainedParts.Count -gt 0) {
                        $failed++
                        $errors.Add("第 $($g + 1) 组暂存文件未清理完，目标文件未完成复核。请保留原件和暂存文件，核对新目录。")
                    } else {
                        $incomplete++
                    }
                    foreach ($p in $cln.RetainedParts) { $retainedParts.Add($p) }
                    foreach ($s in $cln.RetainedSources) { $retainedSources.Add($s) }
                }
            } catch {
                $failed++
                $errors.Add("第 $($g + 1) 组目标核验或清理失败：$($_.Exception.Message)")
            }
        }
        return [PSCustomObject]@{
            TaskId=$taskId; Total=$plan.Families.Count; Cleaned=$cleaned; Incomplete=$incomplete; Failed=$failed
            RetainedParts=@($retainedParts); RetainedSources=@($retainedSources); Errors=@($errors)
        }
    } finally {
        if ($locked) { try { $mutex.ReleaseMutex() } catch {} }
        $mutex.Dispose()
    }
}

function Set-DownloadDirectoryWithMigration($state, [string]$newDirRaw, [bool]$Interactive = $true) {
    $ErrorActionPreference = 'Stop'
    $nd = $newDirRaw.Trim().Trim('"')
    if ([string]::IsNullOrWhiteSpace($nd)) { return $false }
    try {
        $newFull = Get-CheckedDownloadPath $nd
        $oldFull = [IO.Path]::GetFullPath($state.DownloadDir).TrimEnd('\')
        if ($newFull -ieq $oldFull -or (Test-IsProtectedMigrateDir $newFull)) {
            Write-Host '请选择其他下载文件夹。' -ForegroundColor Yellow
            return $false
        }
        if ($Interactive) {
            $answer = Read-Host '[1] 只改保存位置（默认）  [2] 预览并迁移历史下载  [3] 选单个无原链文件迁移  [0] 取消'
            if ($null -ne $answer -and $answer.Trim() -in @('2','3')) {
                if ($answer.Trim() -eq '3') {
                    $pick = Read-Host '粘贴原目录里的视频或音频路径（回车取消）'
                    if ([string]::IsNullOrWhiteSpace($pick)) { return $false }
                    $plan = New-DownloadMigrationPlan $state.DownloadDir $newFull -SelectedMedia $pick.Trim().Trim('"')
                } else { $plan = New-DownloadMigrationPlan $state.DownloadDir $newFull }
                if (!$plan.Families.Count) {
                    [void](Show-DownloadMigrationPreview $plan $false)
                    return $false
                }
                $snap = New-MigrationSnapshot $plan
                $frozenPlan = $snap.Json | ConvertFrom-Json
                if (!(Show-DownloadMigrationPreview $frozenPlan $true)) { return $false }
                $approved = Confirm-MigrationSnapshot $snap -Approve
                $run = Invoke-ConfirmedDownloadMigration $approved
                if ($run.Failed -gt 0) {
                    Write-Host "迁移未全部完成（成功 $($run.Cleaned + $run.Incomplete)/$($run.Total) 组，失败 $($run.Failed) 组）。" -ForegroundColor Yellow
                    Write-Host "任务编号：$($run.TaskId)；未完成组的原文件已保留，未更改保存位置，请先人工核对。" -ForegroundColor Yellow
                    foreach ($e in $run.Errors) { Write-Host "  - $e" -ForegroundColor Yellow }
                    return $false
                }
                $saved = $state.PSObject.Copy()
                $saved.DownloadDir = $newFull
                Save-LauncherState $saved
                $state.DownloadDir = $newFull
                if ($run.Incomplete -gt 0) {
                    Write-Host "已改为 $newFull，全部 $($run.Total) 组已写入目标，但有 $($run.Incomplete) 组原文件或临时文件未自动清理（任务 $($run.TaskId)），请人工核对：" -ForegroundColor Yellow
                    foreach ($p in ($run.RetainedParts + $run.RetainedSources)) { Write-Host "  - $p" -ForegroundColor Yellow }
                    foreach ($e in $run.Errors) { Write-Host "  - $e" -ForegroundColor Yellow }
                } else {
                    Write-Host "已迁移 $($run.Cleaned) 组并改为 $newFull，其余无关文件留在原处。" -ForegroundColor Green
                }
                return $true
            }
            if ($null -eq $answer -or $answer.Trim() -notin @('','1')) { return $false }
        }
        [void][IO.Directory]::CreateDirectory($newFull)
        $saved = $state.PSObject.Copy()
        $saved.DownloadDir = $newFull
        Save-LauncherState $saved
        $state.DownloadDir = $newFull
        Write-Host "已改为 $newFull，原文件留在原处。" -ForegroundColor Green
        return $true
    } catch {
        Write-Host "未更改下载目录：$($_.Exception.Message)" -ForegroundColor Yellow
        return $false
    }
}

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
