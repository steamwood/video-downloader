#Requires -Version 5.1
<#
.SYNOPSIS
    Video Downloader Companion — Dedicated Minimalist Google Material Design 3 Window (WPF)
    - Single-instance with live IPC Inbox + Built-in Download & Subtitle Processing Queue:
        * Click same URL -> focus existing window
        * Click different URL while idle -> seamlessly swap in-place (zero flicker)
        * Click different URL while downloading/burning -> NEVER kills running download! Shows live
          Queue Card below while letting you configure & enqueue the new video cleanly!
    - Real-time Light & Dark Google Material Design 3 theme (follows webpage & Windows system theme + 1-click toggle)
    - Fixed aria2c \r progress parsing + Bilibili PCDN TLS immunity + automatic native OpenSSL fallback
    - 100% non-blocking async subtitle fetch & zero-overlap GPU bilingual burn (no 10s timeout!)
    - Symmetrical Video/Audio pickers with explicit Video-Only, Audio-Only & mutual-empty guardrails
#>
param(
    [string]$JobFile = '',
    [string]$Url = '',
    [string]$Mode = 'window',
    [string]$Title = '',
    [string]$ThemeOverride = '',
    [switch]$PreviewMode,
    [switch]$PreviewQueue,
    [string]$ScreenshotOut = '',
    [switch]$ExpandForScreenshot
)

$ErrorActionPreference = 'Continue'

Add-Type -AssemblyName PresentationFramework
Add-Type -AssemblyName PresentationCore
Add-Type -AssemblyName WindowsBase

$AppVersion         = 'v1.6.3'
$BaseDir            = Split-Path -Parent $MyInvocation.MyCommand.Path
$YtDlpExe           = Join-Path $BaseDir 'yt-dlp.exe'
$FfmpegExe          = Join-Path $BaseDir 'ffmpeg.exe'
$FfprobeExe         = Join-Path $BaseDir 'ffprobe.exe'
$Aria2Exe           = Join-Path $BaseDir 'aria2c.exe'
$NativeHostExe      = Join-Path $BaseDir 'native_host.exe'
$NativeHostCs       = Join-Path $BaseDir 'native_host.cs'
$IconFile           = Join-Path $BaseDir 'app.ico'
$StateFile          = Join-Path $BaseDir 'launcher.json'
$DefaultDownloadDir = Join-Path $BaseDir 'Downloads'
$InstanceFile       = Join-Path $env:TEMP 'vd_gui_instance.json'
$InboxDir           = Join-Path $env:TEMP 'vd_gui_inbox'

$env:PATH = "$BaseDir;$env:PATH"
$env:PYTHONUNBUFFERED = '1'
$utf8NoBom = [System.Text.UTF8Encoding]::new($false)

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
# 1. Shared Engine Helpers
# ============================================================================
function Load-LauncherConfig {
    $cfg = [PSCustomObject]@{
        Proxy            = ''
        DownloadDir      = $DefaultDownloadDir
        CookieMode       = 'file'
        CookieBrowser    = 'firefox'
        PreferredEncoder = ''
        SiteSubfolder    = $true
        SaveUrlShortcut  = $true
        UseAria2         = $true
    }
    if (Test-Path -LiteralPath $StateFile) {
        try {
            $loaded = Get-Content -LiteralPath $StateFile -Raw -Encoding UTF8 | ConvertFrom-Json
            foreach ($p in @('Proxy', 'DownloadDir', 'CookieMode', 'CookieBrowser', 'PreferredEncoder')) {
                if ($null -ne $loaded.$p -and ($p -ne 'DownloadDir' -or -not [string]::IsNullOrWhiteSpace([string]$loaded.$p))) {
                    $cfg.$p = [string]$loaded.$p
                }
            }
            foreach ($p in @('SiteSubfolder', 'SaveUrlShortcut', 'UseAria2')) {
                if ($null -ne $loaded.$p) { $cfg.$p = [bool]$loaded.$p }
            }
        } catch {}
    }
    if ($cfg.CookieMode -notin @('file', 'browser')) { $cfg.CookieMode = 'file' }
    if ([string]::IsNullOrWhiteSpace($cfg.CookieBrowser)) { $cfg.CookieBrowser = 'firefox' }
    return $cfg
}

function Test-WindowsDarkTheme {
    try {
        $v = (Get-ItemProperty -Path 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize' -Name 'AppsUseLightTheme' -ErrorAction SilentlyContinue).AppsUseLightTheme
        if ($null -ne $v -and [int]$v -eq 0) { return $true }
    } catch {}
    return $false
}

function Get-CanonicalVideoKey([string]$url) {
    $u = ([string]$url).Trim()
    if ($u -match '(?i)^https?://(?:[a-z0-9-]+\.)*bilibili\.com/video/(BV[0-9A-Za-z]+|av\d+)') {
        $vid = $Matches[1]
        $pNum = '1'
        if ($u -match '(?i)[?&]p=(\d+)') { $pNum = $Matches[1] }
        return "bili:$($vid):p$pNum"
    }
    if ($u -match '(?i)^https?://(?:[a-z0-9-]+\.)*bilibili\.com/bangumi/play/(ep\d+|ss\d+)') { return "bili:$($Matches[1].ToLowerInvariant())" }
    if ($u -match '(?i)^https?://(?:[a-z0-9-]+\.)*(?:youtube\.com/watch\?[^#]*[?&]v=|youtube\.com/watch\?v=|youtu\.be/|youtube\.com/shorts/)([A-Za-z0-9_-]{6,})') {
        return "yt:$($Matches[1])"
    }
    try {
        $uri = [System.Uri]::new($u)
        return "$($uri.Scheme.ToLowerInvariant())://$($uri.Authority.ToLowerInvariant())$($uri.AbsolutePath.TrimEnd('/'))$($uri.Query)"
    } catch { return $u.Split('#')[0].TrimEnd('/') }
}

function Get-SiteFolderName([string]$site, [string]$u = '') {
    switch ($site) {
        'Bilibili'  { return 'Bilibili' }
        'YouTube'   { return 'YouTube' }
        'Douyin'    { return 'Douyin' }
        'X/Twitter' { return 'X_Twitter' }
    }
    if (-not [string]::IsNullOrWhiteSpace($u)) {
        try {
            $h = ([System.Uri]::new($u)).Host.ToLowerInvariant()
            if ($h -match '(^|\.)tiktok\.com$')       { return 'TikTok' }
            if ($h -match '(^|\.)nicovideo\.jp$')     { return 'Niconico' }
            if ($h -match '(^|\.)vimeo\.com$')        { return 'Vimeo' }
            if ($h -match '(^|\.)twitch\.tv$')        { return 'Twitch' }
            if ($h -match '(^|\.)instagram\.com$')    { return 'Instagram' }
            if ($h -match '(^|\.)weibo\.com$')        { return 'Weibo' }
            if ($h -match '(^|\.)xiaohongshu\.com$' -or $h -match '(^|\.)xhslink\.com$') { return 'Xiaohongshu' }
            if ($h -match '(^|\.)facebook\.com$' -or $h -match '(^|\.)fb\.watch$')       { return 'Facebook' }
            if ($h -match '(^|\.)acfun\.cn$')         { return 'AcFun' }
            $cleanHost = ($h -replace '^(www\.|m\.)', '') -replace '[^a-zA-Z0-9\.\-_]', '_'
            if ($cleanHost.Trim('.') -and $cleanHost -notmatch '^(con|prn|aux|nul|com[1-9]|lpt[1-9])(\.|$)') { return $cleanHost }
        } catch {}
    }
    return '其他站点'
}

function Format-FileSize($bytes) {
    if ($null -eq $bytes -or $bytes -le 0) { return '未知大小' }
    $b = [double]$bytes
    if ($b -ge 1GB) { return ('{0:N2} GB' -f ($b / 1GB)) }
    if ($b -ge 1MB) { return ('{0:N1} MB' -f ($b / 1MB)) }
    if ($b -ge 1KB) { return ('{0:N0} KB' -f ($b / 1KB)) }
    return ('{0:N0} B' -f $b)
}

function Parse-HumanSizeToBytes([string]$s) {
    if ($s -match '^([0-9]+(?:\.[0-9]+)?)\s*(Ki?B|Mi?B|Gi?B|Ti?B|B)$') {
        $v = [double]$Matches[1]
        switch -Regex ($Matches[2]) {
            '^Ti?B$' { return $v * 1099511627776.0 }
            '^Gi?B$' { return $v * 1073741824.0 }
            '^Mi?B$' { return $v * 1048576.0 }
            '^Ki?B$' { return $v * 1024.0 }
            default  { return $v }
        }
    }
    return 0.0
}

function Invoke-ExeFirstLine([string]$exePath, [string[]]$exeArgs, [int]$timeoutMs = 15000) {
    if (-not (Test-Path -LiteralPath $exePath)) { return [PSCustomObject]@{ ExitCode = -1; FirstLine = '' } }
    $psi = [System.Diagnostics.ProcessStartInfo]::new()
    $psi.FileName = $exePath
    $psi.Arguments = Format-WinArgList $exeArgs
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.StandardOutputEncoding = $utf8NoBom
    $psi.StandardErrorEncoding = $utf8NoBom
    $p = $null
    try {
        $p = [System.Diagnostics.Process]::Start($psi)
        $outTask = $p.StandardOutput.ReadToEndAsync()
        $errTask = $p.StandardError.ReadToEndAsync()
        if (-not $p.WaitForExit($timeoutMs)) {
            try { $p.Kill() } catch {}
            return [PSCustomObject]@{ ExitCode = -1; FirstLine = '' }
        }
        if (-not [System.Threading.Tasks.Task]::WaitAll([System.Threading.Tasks.Task[]]@($outTask, $errTask), 1000)) {
            return [PSCustomObject]@{ ExitCode = -1; FirstLine = '' }
        }
        $outText = $outTask.Result
        $first = ''
        foreach ($ln in ($outText -split "`r?`n")) {
            $t = $ln.Trim()
            if ($t -ne '') { $first = $t; break }
        }
        return [PSCustomObject]@{ ExitCode = $p.ExitCode; FirstLine = $first }
    } catch {
        return [PSCustomObject]@{ ExitCode = -1; FirstLine = '' }
    } finally {
        if ($p) { $p.Dispose() }
    }
}

function Start-HiddenProcess([string]$exePath, [string[]]$argList, [string]$workDir, [string]$stdoutFile, [string]$stderrFile) {
    $cmdArgs = Format-WinArgList $argList
    $p = Start-Process -FilePath $exePath -ArgumentList $cmdArgs -WorkingDirectory $workDir -NoNewWindow -PassThru `
        -RedirectStandardOutput $stdoutFile -RedirectStandardError $stderrFile
    # CRITICAL (PS 5.1): Access .Handle immediately so .NET retains the Win32 handle and populates .ExitCode after exit!
    try { $null = $p.Handle } catch {}
    return $p
}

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
    $ffArgs = @('-hide_banner', '-loglevel', 'error', '-y', '-i', $mediaPath, '-map', '0:v:0', '-c:v', 'copy', '-an', '-map_metadata', '0')
    if ($ext -ieq '.mp4') { $ffArgs += @('-movflags', '+faststart') }
    $ffArgs += $tmpOut
    $r = Invoke-ExeFirstLine $FfmpegExe $ffArgs 120000
    if ($r.ExitCode -eq 0 -and (Test-Path -LiteralPath $tmpOut) -and (Get-Item -LiteralPath $tmpOut).Length -gt 0) {
        try {
            $video = Invoke-ExeFirstLine $FfprobeExe ($probeArgs + @('V:0',$tmpOut))
            if ($video.ExitCode -ne 0 -or $video.FirstLine -ne 'video') { return $false }
            [IO.File]::Replace($tmpOut, $mediaPath, [NullString]::Value)
            return $true
        } catch { return $false }
        finally { Remove-Item -LiteralPath $tmpOut -Force -ErrorAction SilentlyContinue }
    }
    Remove-Item -LiteralPath $tmpOut -Force -ErrorAction SilentlyContinue
    return $false
}

# ---- Format & Subtitle Parsers ----
function Get-VideoCodecShort([string]$vcodec) {
    if ($vcodec -eq 'unknown') { return '编码待确认' }
    $v = ([string]$vcodec).ToLowerInvariant()
    if ($v -like 'avc1*' -or $v -like 'h264*')                      { return 'H.264' }
    if ($v -like 'hev1*' -or $v -like 'hvc1*' -or $v -like 'hevc*') { return 'H.265' }
    if ($v -like 'av01*')                                           { return 'AV1' }
    if ($v -like 'vp09*' -or $v -like 'vp9*')                       { return 'VP9' }
    return $vcodec
}

function Get-AudioCodecShort([string]$acodec, [string]$ext) {
    if ($acodec -eq 'unknown') { return '编码待确认' }
    $a = ([string]$acodec).ToLowerInvariant()
    if ($a -like 'flac*')                        { return 'FLAC 无损' }
    if ($a -like 'ec-3*' -or $a -like 'ac-3*')   { return '杜比全景声' }
    if ($a -like 'mp4a*')                        { return 'AAC' }
    if ($a -like 'opus*')                        { return 'Opus' }
    if ($ext -eq 'mp3')                          { return 'MP3' }
    return $acodec
}

function Get-ResolutionLabel($w, $h) {
    $shortSide = if ($w -and $h) { [Math]::Min([int]$w, [int]$h) } elseif ($h) { [int]$h } else { 0 }
    if     ($shortSide -ge 4320) { return @{ Rank = 4320; Label = '8K' } }
    elseif ($shortSide -ge 2160) { return @{ Rank = 2160; Label = '4K' } }
    elseif ($shortSide -ge 1440) { return @{ Rank = 1440; Label = '2K' } }
    elseif ($shortSide -ge 1080) { return @{ Rank = 1080; Label = '1080P' } }
    elseif ($shortSide -ge 720)  { return @{ Rank = 720;  Label = '720P' } }
    elseif ($shortSide -ge 480)  { return @{ Rank = 480;  Label = '480P' } }
    elseif ($shortSide -gt 0)    { return @{ Rank = $shortSide; Label = "${shortSide}P" } }
    return @{ Rank = 0; Label = '标清' }
}

function Parse-MediaFormats($infoJson) {
    $videoItems = [System.Collections.Generic.List[object]]::new()
    $audioItems = [System.Collections.Generic.List[object]]::new()
    foreach ($f in $infoJson.formats) {
        $ext = [string]$f.ext
        $vc = if ($f.vcodec) { [string]$f.vcodec } else { 'unknown' }
        $ac = if ($f.acodec) { [string]$f.acodec } else { 'unknown' }
        # yt-dlp direct links can omit both codecs. Only 'none' rules out a stream.
        if ($ext -in @('mhtml','jpg','jpeg','png','webp','gif','vtt','srt')) { continue }
        if ($vc -eq 'unknown' -and $ext -in @('mp3','m4a','aac','flac','opus','ogg','wav','weba')) { $vc = 'none' }
        if ($vc -eq 'none' -and $ac -eq 'none') { continue }
        $sz = if ($f.filesize) { [double]$f.filesize } elseif ($f.filesize_approx) { [double]$f.filesize_approx } else { 0 }
        $tbr = if ($f.tbr) { [double]$f.tbr } elseif ($f.vbr) { [double]$f.vbr } elseif ($f.abr) { [double]$f.abr } else { 0 }
        $fps = if ($f.fps) { [int][Math]::Round([double]$f.fps) } else { 0 }
        $proto = if ($f.protocol) { ([string]$f.protocol).ToLowerInvariant() } else { '' }
        $isHls = ($proto -like 'm3u8*')

        if ($vc -ne 'none') {
            $res = Get-ResolutionLabel $f.width $f.height
            $cShort = Get-VideoCodecShort $vc
            $fpsTag = if ($fps -ge 50) { " ${fps}fps" } else { '' }
            $hlsTag = if ($isHls) { ' [HLS]' } else { '' }
            $szTag = if ($sz -gt 0) { " · $(Format-FileSize $sz)" } elseif ($tbr -gt 0) { " · $([int][Math]::Round($tbr))kbps" } else { '' }
            $videoItems.Add([PSCustomObject]@{
                FormatId    = [string]$f.format_id
                QualityRank = $res.Rank
                IsHls       = $isHls
                BitrateKbps = [int][Math]::Round($tbr)
                HasAudio    = ($ac -ne 'none')
                Label       = "$($res.Label)$fpsTag · $cShort$szTag$hlsTag"
            })
        } elseif ($ac -ne 'none') {
            $aShort = Get-AudioCodecShort $ac $ext
            $hlsTag = if ($isHls) { ' [HLS]' } else { '' }
            $brTag = if ($tbr -gt 0) { " $([int][Math]::Round($tbr))kbps" } else { '' }
            $audioItems.Add([PSCustomObject]@{
                FormatId    = [string]$f.format_id
                IsHls       = $isHls
                BitrateKbps = [int][Math]::Round($tbr)
                CodecShort  = $aShort
                Label       = "$aShort$brTag ($(if ($sz -gt 0) { Format-FileSize $sz } else { $ext }))$hlsTag"
            })
        }
    }
    $sortedVideos = @($videoItems | Sort-Object `
        @{ Expression = { $_.QualityRank }; Descending = $true }, `
        @{ Expression = { if ($_.IsHls) { 0 } else { 1 } }; Descending = $true }, `
        @{ Expression = { $_.BitrateKbps }; Descending = $true })
    $sortedAudios = @($audioItems | Sort-Object `
        @{ Expression = { if ($_.IsHls) { 0 } else { 1 } }; Descending = $true }, `
        @{ Expression = { $_.BitrateKbps }; Descending = $true })
    return [PSCustomObject]@{
        Title       = [string]$infoJson.title
        Uploader    = [string]$infoJson.uploader
        Duration    = Format-Duration $infoJson.duration
        DurationSec = if ($infoJson.duration) { [double]$infoJson.duration } else { 0.0 }
        Videos      = $sortedVideos
        Audios      = $sortedAudios
    }
}

function Get-SubtitleLangLabel([string]$code, [string]$rawName) {
    $map = @{
        'zh-hans'='简体中文'; 'zh-cn'='简体中文'; 'zh'='简体中文'; 'zh-orig'='中文(原声)'; 'ai-zh'='中文(AI)'
        'zh-hant'='繁体中文'; 'zh-tw'='繁体中文'; 'zh-hk'='繁体中文'
        'en'='英语'; 'en-us'='英语'; 'en-gb'='英语'; 'en-orig'='英语(原声)'; 'ai-en'='英语(AI)'
        'ja'='日语'; 'ja-jp'='日语'; 'ja-orig'='日语(原声)'; 'ai-ja'='日语(AI)'
        'ko'='韩语'; 'ko-kr'='韩语'; 'ko-orig'='韩语(原声)'; 'ai-ko'='韩语(AI)'
        'fr'='法语'; 'de'='德语'; 'es'='西班牙语'; 'ru'='俄语'
    }
    $lc = $code.ToLowerInvariant()
    if ($map.ContainsKey($lc)) { return $map[$lc] }
    if (-not [string]::IsNullOrWhiteSpace($rawName)) { return $rawName }
    return $code
}

function Get-SubtitleLangPriority([string]$code, [string]$source) {
    $lc = $code.ToLowerInvariant()
    if ($source -ne 'auto') {
        if     ($lc -in @('zh-hans','zh-cn','zh'))          { return 10 }
        elseif ($lc -like 'zh-hans*' -or $lc -like 'zh-cn*'){ return 12 }
        elseif ($lc -eq 'ai-zh' -or $lc -like 'ai-zh*')     { return 16 }
        elseif ($lc -like 'zh*')                            { return 20 }
        elseif ($lc -in @('en','en-orig','en-us','en-gb'))  { return 30 }
        elseif ($lc -like 'en*' -or $lc -like 'ai-en*')     { return 34 }
        elseif ($lc -in @('ja','ja-orig','ja-jp'))          { return 40 }
        elseif ($lc -like 'ja*' -or $lc -like 'ai-ja*')     { return 44 }
        elseif ($lc -like 'ko*' -or $lc -like 'ai-ko*')     { return 85 }
        return 100
    }
    # Auto captions: keep Chinese, English & Japanese near the top so users never hunt past 100 languages
    if     ($lc -in @('zh-hans','zh-cn','zh'))              { return 50 }
    elseif ($lc -like 'zh-hans*' -or $lc -like 'zh-cn*')    { return 52 }
    elseif ($lc -like 'zh*' -or $lc -like 'ai-zh*')         { return 56 }
    elseif ($lc -eq 'en-orig')                              { return 60 }
    elseif ($lc -in @('en','en-us','en-gb'))                { return 62 }
    elseif ($lc -like 'en*' -or $lc -like 'ai-en*')         { return 66 }
    elseif ($lc -eq 'ja-orig')                              { return 70 }
    elseif ($lc -in @('ja','ja-jp'))                        { return 72 }
    elseif ($lc -like 'ja*' -or $lc -like 'ai-ja*')         { return 76 }
    return 600
}

function Select-DefaultBilingualIndices([object[]]$tracks) {
    $res = @{ PriIdx = 0; SecComboIdx = 0 }
    if ($null -eq $tracks -or $tracks.Count -eq 0) { return $res }

    # 1. Pick Primary: ALWAYS prefer Chinese (Official Simplified -> AI-zh -> Official Traditional -> Auto Simplified -> Auto zh)
    $bestPriIdx = -1; $bestPriScore = 9999
    for ($i = 0; $i -lt $tracks.Count; $i++) {
        $lc  = ([string]$tracks[$i].Code).ToLowerInvariant()
        $src = [string]$tracks[$i].Source
        if ($lc -notmatch '^(ai-)?zh($|-)') { continue }
        $sc = if ($src -ne 'auto') {
            if     ($lc -in @('zh-hans','zh-cn','zh'))          { 10 }
            elseif ($lc -like 'zh-hans*' -or $lc -like 'zh-cn*'){ 12 }
            elseif ($lc -eq 'ai-zh' -or $lc -like 'ai-zh*')     { 16 }
            else                                                { 20 }
        } else {
            if     ($lc -in @('zh-hans','zh-cn','zh'))          { 30 }
            elseif ($lc -like 'zh-hans*' -or $lc -like 'zh-cn*'){ 32 }
            else                                                { 38 }
        }
        if ($sc -lt $bestPriScore) { $bestPriScore = $sc; $bestPriIdx = $i }
    }
    $priIdx = if ($bestPriIdx -ge 0) { $bestPriIdx } else { 0 }
    $res.PriIdx = $priIdx

    if ($tracks.Count -lt 2) { return $res }

    # 2. Pick Secondary: when Primary is Chinese -> prefer English (or Japanese if Japanese is official/original or English is absent!)
    $priCode = ([string]$tracks[$priIdx].Code).ToLowerInvariant()
    $priIsZh = ($priCode -match '^(ai-)?zh($|-)')
    $priIsEn = ($priCode -match '^(ai-)?en($|-)')
    $priIsJa = ($priCode -match '^(ai-)?(ja|jpn)($|-)')

    $bestSecIdx = -1; $bestSecScore = 9999
    for ($k = 0; $k -lt $tracks.Count; $k++) {
        if ($k -eq $priIdx) { continue }
        $lc  = ([string]$tracks[$k].Code).ToLowerInvariant()
        $src = [string]$tracks[$k].Source
        $isEn = ($lc -match '^(ai-)?en($|-)')
        $isJa = ($lc -match '^(ai-)?(ja|jpn)($|-)')

        $sc = 9999
        if ($priIsZh) {
            if ($isEn) {
                if ($src -ne 'auto') {
                    $sc = if ($lc -in @('en','en-orig','en-us','en-gb')) { 10 } else { 14 }
                } else {
                    $sc = if ($lc -eq 'en-orig') { 30 } elseif ($lc -in @('en','en-us','en-gb')) { 50 } else { 54 }
                }
            } elseif ($isJa) {
                if ($src -ne 'auto') {
                    $sc = if ($lc -in @('ja','ja-orig','ja-jp')) { 18 } else { 22 }
                } else {
                    $sc = if ($lc -eq 'ja-orig') { 32 } elseif ($lc -in @('ja','ja-jp')) { 60 } else { 64 }
                }
            }
        } elseif ($priIsEn) {
            if ($isJa) {
                $sc = if ($src -ne 'auto') { 10 } elseif ($lc -eq 'ja-orig') { 20 } else { 30 }
            }
        } elseif ($priIsJa) {
            if ($isEn) {
                $sc = if ($src -ne 'auto') { 10 } elseif ($lc -eq 'en-orig') { 20 } else { 30 }
            }
        } else {
            if ($isEn)     { $sc = if ($src -ne 'auto') { 10 } else { 30 } }
            elseif ($isJa) { $sc = if ($src -ne 'auto') { 20 } else { 40 } }
        }
        if ($sc -lt $bestSecScore) { $bestSecScore = $sc; $bestSecIdx = $k }
    }
    if ($bestSecIdx -ge 0) { $res.SecComboIdx = $bestSecIdx + 1 }
    return $res
}

function Get-WindowsSafeFileName([string]$name) {
    if ([string]::IsNullOrWhiteSpace($name)) { return 'video' }
    $s = $name.Trim()
    $s = $s -replace '\|', '｜' -replace ':', '：' -replace '\?', '？' -replace '\*', '＊' -replace '"', '＂' -replace '<', '＜' -replace '>', '＞' -replace '[/\\]', '_'
    $s = ($s -replace '[\x00-\x1F]', '').Trim(' ', '.')
    if ($s.Length -gt 140) { $s = $s.Substring(0, 140).Trim(' ', '.') }
    if ([string]::IsNullOrWhiteSpace($s)) { return 'video' }
    return $s
}

function Read-DirectBurnStreams([string]$recordFile, [string]$fallbackUrl, [string]$fallbackTitle) {
    if ([string]::IsNullOrWhiteSpace($recordFile) -or -not (Test-Path -LiteralPath $recordFile)) { return $null }
    $rawVid = ''; $rawAud = ''; $srcUrl = $fallbackUrl; $title = $fallbackTitle; $vidId = ''
    foreach ($line in (Get-Content -LiteralPath $recordFile -Encoding UTF8 -ErrorAction SilentlyContinue)) {
        if ([string]::IsNullOrWhiteSpace($line)) { continue }
        if ($line.StartsWith('[')) {
            try {
                $row = ConvertFrom-Json -InputObject $line -ErrorAction Stop
                if ($row.Count -ne 6) { continue }
                $fp, $vc, $ac, $u, $ti, $id = $row
            } catch { continue }
        } elseif ($line -match '^(.*?)@@VC@@(.*?)@@AC@@(.*?)@@URL@@(.*?)@@TITLE@@(.*?)@@ID@@(.*)$') {
            $fp = $Matches[1].Trim(); $vc = $Matches[2].Trim(); $ac = $Matches[3].Trim()
            $u  = $Matches[4].Trim(); $ti = $Matches[5].Trim(); $id = $Matches[6].Trim()
        } else { continue }
        if (-not (Test-Path -LiteralPath $fp)) { continue }
        if (-not [string]::IsNullOrWhiteSpace($u) -and $u -ne 'NA')   { $srcUrl = $u }
        if (-not [string]::IsNullOrWhiteSpace($ti) -and $ti -ne 'NA') { $title = $ti }
        if (-not [string]::IsNullOrWhiteSpace($id) -and $id -ne 'NA') { $vidId = $id }
        if (-not $vc -or $vc -eq 'NA') {
            $probe = Invoke-ExeFirstLine $FfprobeExe @('-v','error','-select_streams','V:0','-show_entries','stream=codec_type','-of','csv=p=0',$fp)
            if ($probe.FirstLine -eq 'video') { $vc = 'unknown' }
            elseif ($probe.ExitCode -eq 0) { $ac = 'unknown' }
        }
        if ($vc -and $vc -ne 'none' -and $vc -ne 'NA') {
            if ([string]::IsNullOrEmpty($rawVid)) { $rawVid = $fp }
        } elseif ($ac -and $ac -ne 'none' -and $ac -ne 'NA') {
            if ([string]::IsNullOrEmpty($rawAud)) { $rawAud = $fp }
        }
    }
    if ([string]::IsNullOrEmpty($rawVid)) { return $null }
    $safeT = Get-WindowsSafeFileName $title
    $finalBase = if (-not [string]::IsNullOrWhiteSpace($vidId)) { "$safeT [$vidId]" } else { $safeT }
    return [PSCustomObject]@{
        FilePath     = $rawVid
        RawAudioPath = $rawAud
        SourceUrl    = $srcUrl
        FinalBase    = $finalBase
        IsDirectRaw  = $true
    }
}

function Get-AvailableSubtitleTracks($infoJson) {
    $tracks = [System.Collections.Generic.List[object]]::new()
    foreach ($pair in @(@{ Dict = $infoJson.subtitles; Source = 'official'; Tag = '官方' }, @{ Dict = $infoJson.automatic_captions; Source = 'auto'; Tag = '自动' })) {
        if (-not $pair.Dict) { continue }
        foreach ($prop in $pair.Dict.PSObject.Properties) {
            $code = [string]$prop.Name
            if ($code -ieq 'danmaku' -or $code -ieq 'live_chat') { continue }
            $fmts = @($prop.Value)
            $exts = @($fmts | ForEach-Object { [string]$_.ext } | Where-Object { $_ })
            if ($exts.Count -gt 0 -and @($exts | Where-Object { $_ -notin @('xml', 'live_chat') }).Count -eq 0) { continue }
            $rawName = ''; $inlineData = ''; $directUrl = ''; $directExt = ''
            foreach ($f in $fmts) {
                if (-not $rawName -and $f.name) { $rawName = [string]$f.name }
                if (-not $inlineData -and $f.data -and ([string]$f.ext -in @('srt','vtt',''))) { $inlineData = [string]$f.data }
            }
            # Pick best direct URL (prefer srt -> vtt -> ttml -> srv3), skipping m3u8_native playlists!
            foreach ($prefExt in @('srt', 'vtt', 'ttml', 'srv3')) {
                foreach ($f in $fmts) {
                    $fProto = if ($f.protocol) { [string]$f.protocol } else { '' }
                    $fUrl   = if ($f.url) { [string]$f.url } else { '' }
                    if ([string]$f.ext -ieq $prefExt -and $fUrl -and $fProto -ne 'm3u8_native' -and $fUrl -notmatch '(?i)manifest\.googlevideo\.com|\.m3u8') {
                        $directUrl = $fUrl; $directExt = $prefExt; break
                    }
                }
                if ($directUrl) { break }
            }
            $label = Get-SubtitleLangLabel $code $rawName
            $tag   = if ($pair.Source -eq 'official' -and $code -like 'ai-*') { 'AI' } else { $pair.Tag }
            $prio  = Get-SubtitleLangPriority $code $pair.Source
            $tracks.Add([PSCustomObject]@{
                Code = $code; Source = $pair.Source; Priority = $prio
                DisplayText = "$label [$tag] ($code)"
                InlineData  = $inlineData
                DirectUrl   = $directUrl
                DirectExt   = $directExt
            })
        }
    }
    return @($tracks | Sort-Object Priority, Code)
}

function Select-BestEncoderArgs($cfg) {
    $pref = if ($cfg -and $cfg.PreferredEncoder) { $cfg.PreferredEncoder } else { '' }
    $probeBase = @('-hide_banner', '-loglevel', 'error', '-f', 'lavfi', '-i', 'color=c=black:s=256x256:d=0.1', '-frames:v', '2')
    $cpu = [PSCustomObject]@{ Id = 'libx264'; Label = 'CPU libx264'; Args = @('-c:v','libx264','-preset','fast','-crf','19','-pix_fmt','yuv420p') }
    if ($pref -eq 'libx264') { return $cpu }
    $map = @{
        'hevc_nvenc_dual' = @{ Label = '双芯 NVENC H.265'; Args = @('-c:v','hevc_nvenc','-preset','p2','-split_encode_mode','forced','-rc','vbr','-cq','23','-b:v','0','-tag:v','hvc1','-pix_fmt','yuv420p') }
        'hevc_nvenc'      = @{ Label = 'NVENC H.265';     Args = @('-c:v','hevc_nvenc','-preset','p2','-rc','vbr','-cq','23','-b:v','0','-tag:v','hvc1','-pix_fmt','yuv420p') }
        'h264_nvenc'      = @{ Label = 'NVENC H.264';     Args = @('-c:v','h264_nvenc','-preset','p2','-rc','vbr','-cq','21','-b:v','0','-pix_fmt','yuv420p') }
        'hevc_qsv'        = @{ Label = 'Intel QSV H.265'; Args = @('-c:v','hevc_qsv','-preset','medium','-global_quality','23','-tag:v','hvc1','-pix_fmt','nv12') }
        'h264_qsv'        = @{ Label = 'Intel QSV H.264'; Args = @('-c:v','h264_qsv','-preset','medium','-global_quality','21','-pix_fmt','nv12') }
        'hevc_amf'        = @{ Label = 'AMD AMF H.265';   Args = @('-c:v','hevc_amf','-quality','balanced','-rc','cqp','-qp_i','23','-qp_p','23','-tag:v','hvc1','-pix_fmt','yuv420p') }
        'h264_amf'        = @{ Label = 'AMD AMF H.264';   Args = @('-c:v','h264_amf','-quality','balanced','-rc','cqp','-qp_i','21','-qp_p','21','-pix_fmt','yuv420p') }
    }
    $order = @('hevc_nvenc_dual','hevc_nvenc','h264_nvenc','hevc_qsv','h264_qsv','hevc_amf','h264_amf')
    if ($pref -and $map.ContainsKey($pref)) { $order = @($pref) + @($order | Where-Object { $_ -ne $pref }) }
    foreach ($id in $order) {
        $entry = $map[$id]
        $r = Invoke-ExeFirstLine $FfmpegExe @($probeBase + $entry.Args + @('-f','null','-'))
        if ($r.ExitCode -eq 0) { return [PSCustomObject]@{ Id = $id; Label = $entry.Label; Args = $entry.Args } }
    }
    return $cpu
}

function Build-YtDlpBaseArgs($cfg, [string]$site, [string]$u, [string]$tempCookieFile, [bool]$cookieSynced, [string]$taskWorkDir, [bool]$forceNative = $false) {
    $effDir = Get-EffectiveDownloadDir -site $site -cfg $cfg -u $u
    $core = New-YtDlpCoreArgs -site $site -effectiveDir $effDir -cfg $cfg -aria2Connections 0 -forceNative $forceNative
    $argsList   = $core.BaseArgs
    $usedAria2  = $core.Aria2Active
    $engineNote = if ($usedAria2) { "多线程($($core.Aria2Connections))" } else { '普通下载' }

    $runtimeCk = ''
    if (-not [string]::IsNullOrWhiteSpace($tempCookieFile) -and (Test-Path -LiteralPath $tempCookieFile)) {
        $runtimeCk = Join-Path $taskWorkDir 'runtime_cookies.txt'
        Copy-Item -LiteralPath $tempCookieFile -Destination $runtimeCk -Force
        $argsList.Add('--cookies'); $argsList.Add($runtimeCk)
    } elseif ($cookieSynced -or $cfg.CookieMode -eq 'file') {
        $srcCk = Resolve-CookieFile $site
        if ($srcCk) {
            $runtimeCk = Join-Path $taskWorkDir 'runtime_cookies.txt'
            Copy-Item -LiteralPath $srcCk -Destination $runtimeCk -Force
            $argsList.Add('--cookies'); $argsList.Add($runtimeCk)
        }
    } elseif ($cfg.CookieMode -eq 'browser') {
        $argsList.Add('--cookies-from-browser'); $argsList.Add($cfg.CookieBrowser)
    }

    return [PSCustomObject]@{
        BaseArgs     = $argsList
        EffectiveDir = $effDir
        EngineNote   = $engineNote
        UsedAria2    = $usedAria2
        RuntimeCk    = $runtimeCk
    }
}

function Test-HostFile([string]$path, [string]$pattern) {
    if (-not $path -or [IO.Path]::GetFileName($path) -notmatch $pattern) { return $false }
    try {
        $item = Get-Item -LiteralPath $path -Force -ErrorAction Stop
        return (-not $item.PSIsContainer -and $item.DirectoryName -eq [IO.Path]::GetFullPath($env:TEMP).TrimEnd('\','/') -and
                -not ($item.Attributes -band [IO.FileAttributes]::ReparsePoint))
    } catch { return $false }
}

$sessionCookies = [System.Collections.Generic.HashSet[string]]::new()
$script:RecoveryFiles = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
function Normalize-IncomingJob($raw) {
    $u = if ($raw.url) { ([string]$raw.url).Trim() } else { '' }
    if (-not (Test-WebUrl $u)) { return $null }
    $site = Detect-Site $u
    $cookie = ''
    if (Test-HostFile $raw.tempCookieFile '^vd_cookie_[0-9a-f]{12}\.txt$') {
        $cookie = [string]$raw.tempCookieFile
        [void]$sessionCookies.Add($cookie)
    }
    $mode = if ($raw.mode -and ([string]$raw.mode) -in @('window','best_mp4','best_1080','video_only','audio_mp3')) { [string]$raw.mode } else { 'window' }
    $theme = if ($raw.theme -and ([string]$raw.theme) -in @('dark','light')) { [string]$raw.theme } else { 'system' }
    return [PSCustomObject]@{
        url            = $u
        canonicalKey   = Get-CanonicalVideoKey $u
        title          = if ($raw.title) { [string]$raw.title } else { $u }
        mode           = $mode
        theme          = $theme
        site           = $site
        cookieSynced   = if ($null -ne $raw.cookieSynced) { [bool]$raw.cookieSynced } else { $false }
        syncedFile     = if ($raw.syncedFile) { [string]$raw.syncedFile } else { '' }
        tempCookieFile = $cookie
    }
}

# ============================================================================
# 2. Load Initial Job Payload & Resolve Theme
# ============================================================================
$cfg = Load-LauncherConfig
$initRaw = [PSCustomObject]@{ url = $Url; title = $Title; mode = $Mode; theme = 'system' }

if (-not [string]::IsNullOrWhiteSpace($JobFile) -and (Test-Path -LiteralPath $JobFile)) {
    try { $initRaw = [System.IO.File]::ReadAllText($JobFile, $utf8NoBom) | ConvertFrom-Json } catch {}
}

if ($PreviewMode -and [string]::IsNullOrWhiteSpace([string]$initRaw.url)) {
    $initRaw = [PSCustomObject]@{
        url = 'https://www.bilibili.com/video/BV1xx411c7mD'
        title = '示例视频标题（预览模式）'
        mode = 'window'; site = 'Bilibili'; theme = 'system'; cookieSynced = $true; syncedFile = 'bilibili_cookies.txt'
    }
}

$initJob = Normalize-IncomingJob $initRaw
if ([string]::IsNullOrWhiteSpace($initJob.url)) { exit 0 }

$initIsDark = if ($ThemeOverride -eq 'dark') { $true }
              elseif ($ThemeOverride -eq 'light') { $false }
              elseif ($initJob.theme -eq 'dark') { $true }
              elseif ($initJob.theme -eq 'light') { $false }
              else { Test-WindowsDarkTheme }

$rootWorkDir = Join-Path $env:TEMP ("vd_gui_work_{0}_{1}" -f $PID, [Guid]::NewGuid().ToString('N').Substring(0, 8))
[void](New-Item -ItemType Directory -Path $rootWorkDir -Force)

# ============================================================================
# 3. Google Material Design 3 XAML UI (Dynamic Light/Dark + Integrated Queue Card)
# ============================================================================
$xamlText = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="视频下载器"
        Width="574"
        SizeToContent="Height"
        WindowStyle="None"
        AllowsTransparency="True"
        Background="Transparent"
        ResizeMode="NoResize"
        WindowStartupLocation="CenterScreen"
        SnapsToDevicePixels="True"
        UseLayoutRounding="True"
        TextOptions.TextFormattingMode="Display"
        TextOptions.TextRenderingMode="ClearType"
        FontFamily="Segoe UI, Microsoft YaHei UI, Microsoft YaHei">

  <Window.Resources>
    <SolidColorBrush x:Key="CardBg"            Color="#FFFFFF"/>
    <SolidColorBrush x:Key="CardBorder"        Color="#E0E3E7"/>
    <SolidColorBrush x:Key="SurfaceBg"         Color="#F8F9FA"/>
    <SolidColorBrush x:Key="SurfaceBorder"     Color="#ECEFF1"/>
    <SolidColorBrush x:Key="DividerBg"         Color="#E8EAED"/>
    <SolidColorBrush x:Key="TextPrimary"       Color="#1F1F1F"/>
    <SolidColorBrush x:Key="TextSecondary"     Color="#5F6368"/>
    <SolidColorBrush x:Key="TextMuted"         Color="#70757A"/>
    <SolidColorBrush x:Key="IconBtnHover"      Color="#F1F3F4"/>
    <SolidColorBrush x:Key="IconBtnPress"      Color="#E2E5E9"/>

    <SolidColorBrush x:Key="PrimaryBg"         Color="#1A73E8"/>
    <SolidColorBrush x:Key="PrimaryHover"      Color="#1557B0"/>
    <SolidColorBrush x:Key="PrimaryPress"      Color="#174EA6"/>
    <SolidColorBrush x:Key="PrimaryFg"         Color="#FFFFFF"/>
    <SolidColorBrush x:Key="PrimaryDisabledBg" Color="#D2E3FC"/>
    <SolidColorBrush x:Key="PrimaryDisabledFg" Color="#FFFFFF"/>

    <SolidColorBrush x:Key="TonalBg"           Color="#F1F3F4"/>
    <SolidColorBrush x:Key="TonalHover"        Color="#E4E7EB"/>
    <SolidColorBrush x:Key="TonalFg"           Color="#3C4043"/>

    <SolidColorBrush x:Key="LinkFg"            Color="#1A73E8"/>
    <SolidColorBrush x:Key="LinkHoverBg"       Color="#EEF3FD"/>

    <SolidColorBrush x:Key="ChipBlueBg"        Color="#E8F0FE"/>
    <SolidColorBrush x:Key="ChipBlueFg"        Color="#1A73E8"/>
    <SolidColorBrush x:Key="ChipNeutralBg"     Color="#F1F3F4"/>
    <SolidColorBrush x:Key="ChipNeutralFg"     Color="#444746"/>
    <SolidColorBrush x:Key="ChipOkBg"          Color="#E6F4EA"/>
    <SolidColorBrush x:Key="ChipOkFg"          Color="#137333"/>

    <SolidColorBrush x:Key="TileBg"            Color="#F8F9FA"/>
    <SolidColorBrush x:Key="TileBorder"        Color="#E0E3E7"/>
    <SolidColorBrush x:Key="TileHoverBg"       Color="#F1F5FE"/>
    <SolidColorBrush x:Key="TileHoverBorder"   Color="#A8C7FA"/>
    <SolidColorBrush x:Key="TileActiveBg"      Color="#E8F0FE"/>
    <SolidColorBrush x:Key="TileActiveBorder"  Color="#1A73E8"/>

    <SolidColorBrush x:Key="InputBg"           Color="#FFFFFF"/>
    <SolidColorBrush x:Key="InputBorder"       Color="#DADCE0"/>
    <SolidColorBrush x:Key="InputHoverBorder"  Color="#A8C7FA"/>
    <SolidColorBrush x:Key="InputFocusBorder"  Color="#1A73E8"/>
    <SolidColorBrush x:Key="InputDisabledBg"   Color="#F1F3F4"/>
    <SolidColorBrush x:Key="InputDisabledFg"   Color="#80868B"/>
    <SolidColorBrush x:Key="PopupBg"           Color="#FFFFFF"/>
    <SolidColorBrush x:Key="ItemHoverBg"       Color="#EEF3FD"/>
    <SolidColorBrush x:Key="ItemHoverFg"       Color="#0B57D0"/>
    <SolidColorBrush x:Key="ItemSelectBg"      Color="#E8F0FE"/>
    <SolidColorBrush x:Key="ItemSelectFg"      Color="#1A73E8"/>

    <SolidColorBrush x:Key="CheckBoxBg"        Color="#FFFFFF"/>
    <SolidColorBrush x:Key="CheckBoxBorder"    Color="#9AA0A6"/>

    <SolidColorBrush x:Key="DangerBg"          Color="#FCE8E6"/>
    <SolidColorBrush x:Key="DangerHover"       Color="#FAD2CF"/>
    <SolidColorBrush x:Key="DangerFg"          Color="#C5221F"/>

    <SolidColorBrush x:Key="WarnBannerBg"      Color="#FEF7E0"/>
    <SolidColorBrush x:Key="WarnBannerBorder"  Color="#F9AB00"/>
    <SolidColorBrush x:Key="WarnBannerFg"      Color="#B06000"/>

    <SolidColorBrush x:Key="ProgCardBg"        Color="#F0F4F9"/>
    <SolidColorBrush x:Key="ProgTrackBg"       Color="#D3E3FD"/>
    <SolidColorBrush x:Key="ProgFillBg"        Color="#1A73E8"/>
    <SolidColorBrush x:Key="ScrollThumbBg"     Color="#BDC1C6"/>
    <SolidColorBrush x:Key="ScrollThumbHover"  Color="#9AA0A6"/>

    <!-- Sleek 6px Material Design 3 ScrollBar (zero bright white Windows legacy bar!) -->
    <Style TargetType="ScrollBar">
      <Setter Property="Width" Value="7"/>
      <Setter Property="MinWidth" Value="7"/>
      <Setter Property="Background" Value="Transparent"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="ScrollBar">
            <Grid Background="Transparent" Margin="2,2,0,2">
              <Track x:Name="PART_Track" IsDirectionReversed="True">
                <Track.Thumb>
                  <Thumb Cursor="Hand">
                    <Thumb.Template>
                      <ControlTemplate TargetType="Thumb">
                        <Border x:Name="thumbBg" Background="{DynamicResource ScrollThumbBg}" CornerRadius="3" Opacity="0.7"/>
                        <ControlTemplate.Triggers>
                          <Trigger Property="IsMouseOver" Value="True">
                            <Setter TargetName="thumbBg" Property="Background" Value="{DynamicResource ScrollThumbHover}"/>
                            <Setter TargetName="thumbBg" Property="Opacity" Value="1.0"/>
                          </Trigger>
                        </ControlTemplate.Triggers>
                      </ControlTemplate>
                    </Thumb.Template>
                  </Thumb>
                </Track.Thumb>
              </Track>
            </Grid>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>

    <Style x:Key="IconBtn" TargetType="Button">
      <Setter Property="Width" Value="30"/>
      <Setter Property="Height" Value="30"/>
      <Setter Property="Background" Value="Transparent"/>
      <Setter Property="Foreground" Value="{DynamicResource TextSecondary}"/>
      <Setter Property="BorderThickness" Value="0"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="FontSize" Value="13"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="Button">
            <Border x:Name="bg" Background="{TemplateBinding Background}" CornerRadius="15">
              <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True">
                <Setter TargetName="bg" Property="Background" Value="{DynamicResource IconBtnHover}"/>
                <Setter Property="Foreground" Value="{DynamicResource TextPrimary}"/>
              </Trigger>
              <Trigger Property="IsPressed" Value="True">
                <Setter TargetName="bg" Property="Background" Value="{DynamicResource IconBtnPress}"/>
              </Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>

    <Style x:Key="PrimaryPillBtn" TargetType="Button">
      <Setter Property="Height" Value="38"/>
      <Setter Property="Padding" Value="22,0"/>
      <Setter Property="Background" Value="{DynamicResource PrimaryBg}"/>
      <Setter Property="Foreground" Value="{DynamicResource PrimaryFg}"/>
      <Setter Property="FontSize" Value="13"/>
      <Setter Property="FontWeight" Value="SemiBold"/>
      <Setter Property="BorderThickness" Value="0"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="Button">
            <Border x:Name="bg" Background="{TemplateBinding Background}" CornerRadius="19" Padding="{TemplateBinding Padding}">
              <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True">
                <Setter TargetName="bg" Property="Background" Value="{DynamicResource PrimaryHover}"/>
              </Trigger>
              <Trigger Property="IsPressed" Value="True">
                <Setter TargetName="bg" Property="Background" Value="{DynamicResource PrimaryPress}"/>
              </Trigger>
              <Trigger Property="IsEnabled" Value="False">
                <Setter TargetName="bg" Property="Background" Value="{DynamicResource PrimaryDisabledBg}"/>
                <Setter Property="Foreground" Value="{DynamicResource PrimaryDisabledFg}"/>
                <Setter Property="Cursor" Value="Arrow"/>
              </Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>

    <Style x:Key="TonalPillBtn" TargetType="Button">
      <Setter Property="Height" Value="36"/>
      <Setter Property="Padding" Value="16,0"/>
      <Setter Property="Background" Value="{DynamicResource TonalBg}"/>
      <Setter Property="Foreground" Value="{DynamicResource TonalFg}"/>
      <Setter Property="FontSize" Value="13"/>
      <Setter Property="FontWeight" Value="SemiBold"/>
      <Setter Property="BorderThickness" Value="0"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="Button">
            <Border x:Name="bg" Background="{TemplateBinding Background}" CornerRadius="18" Padding="{TemplateBinding Padding}">
              <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True">
                <Setter TargetName="bg" Property="Background" Value="{DynamicResource TonalHover}"/>
              </Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>

    <Style x:Key="DangerPillBtn" TargetType="Button">
      <Setter Property="Height" Value="38"/>
      <Setter Property="Padding" Value="20,0"/>
      <Setter Property="Background" Value="{DynamicResource DangerBg}"/>
      <Setter Property="Foreground" Value="{DynamicResource DangerFg}"/>
      <Setter Property="FontSize" Value="13"/>
      <Setter Property="FontWeight" Value="SemiBold"/>
      <Setter Property="BorderThickness" Value="0"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="Button">
            <Border x:Name="bg" Background="{TemplateBinding Background}" CornerRadius="19" Padding="{TemplateBinding Padding}">
              <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True">
                <Setter TargetName="bg" Property="Background" Value="{DynamicResource DangerHover}"/>
              </Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>

    <Style x:Key="TextLinkBtn" TargetType="Button">
      <Setter Property="Background" Value="Transparent"/>
      <Setter Property="Foreground" Value="{DynamicResource LinkFg}"/>
      <Setter Property="FontSize" Value="12"/>
      <Setter Property="FontWeight" Value="Medium"/>
      <Setter Property="BorderThickness" Value="0"/>
      <Setter Property="Padding" Value="6,4"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="Button">
            <Border x:Name="bg" Background="{TemplateBinding Background}" CornerRadius="8" Padding="{TemplateBinding Padding}">
              <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True">
                <Setter TargetName="bg" Property="Background" Value="{DynamicResource LinkHoverBg}"/>
              </Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>

    <Style x:Key="MiniActionBtn" TargetType="Button">
      <Setter Property="Height" Value="26"/>
      <Setter Property="Padding" Value="10,0"/>
      <Setter Property="Background" Value="{DynamicResource TonalBg}"/>
      <Setter Property="Foreground" Value="{DynamicResource TonalFg}"/>
      <Setter Property="FontSize" Value="12"/>
      <Setter Property="FontWeight" Value="SemiBold"/>
      <Setter Property="BorderThickness" Value="0"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="Button">
            <Border x:Name="bg" Background="{TemplateBinding Background}" CornerRadius="13" Padding="{TemplateBinding Padding}">
              <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True">
                <Setter TargetName="bg" Property="Background" Value="{DynamicResource TonalHover}"/>
              </Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>

    <Style x:Key="MiniDangerBtn" TargetType="Button">
      <Setter Property="Height" Value="26"/>
      <Setter Property="Padding" Value="10,0"/>
      <Setter Property="Background" Value="{DynamicResource DangerBg}"/>
      <Setter Property="Foreground" Value="{DynamicResource DangerFg}"/>
      <Setter Property="FontSize" Value="12"/>
      <Setter Property="FontWeight" Value="SemiBold"/>
      <Setter Property="BorderThickness" Value="0"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="Button">
            <Border x:Name="bg" Background="{TemplateBinding Background}" CornerRadius="13" Padding="{TemplateBinding Padding}">
              <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True">
                <Setter TargetName="bg" Property="Background" Value="{DynamicResource DangerHover}"/>
              </Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>

    <Style x:Key="ModeTile" TargetType="RadioButton">
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Margin" Value="0,0,7,0"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="RadioButton">
            <Border x:Name="card" Background="{DynamicResource TileBg}" BorderBrush="{DynamicResource TileBorder}" BorderThickness="1.2" CornerRadius="12" Padding="8,9">
              <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True">
                <Setter TargetName="card" Property="Background" Value="{DynamicResource TileHoverBg}"/>
                <Setter TargetName="card" Property="BorderBrush" Value="{DynamicResource TileHoverBorder}"/>
              </Trigger>
              <Trigger Property="IsChecked" Value="True">
                <Setter TargetName="card" Property="Background" Value="{DynamicResource TileActiveBg}"/>
                <Setter TargetName="card" Property="BorderBrush" Value="{DynamicResource TileActiveBorder}"/>
                <Setter TargetName="card" Property="BorderThickness" Value="1.5"/>
              </Trigger>
              <Trigger Property="IsEnabled" Value="False">
                <Setter TargetName="card" Property="Opacity" Value="0.55"/>
              </Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>

    <Style TargetType="ComboBoxItem">
      <Setter Property="Padding" Value="10,7"/>
      <Setter Property="FontSize" Value="12"/>
      <Setter Property="Foreground" Value="{DynamicResource TextPrimary}"/>
      <Setter Property="Background" Value="Transparent"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="ComboBoxItem">
            <Border x:Name="itemBg" Background="{TemplateBinding Background}" CornerRadius="6" Margin="3,1" Padding="{TemplateBinding Padding}">
              <ContentPresenter VerticalAlignment="Center"/>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsHighlighted" Value="True">
                <Setter TargetName="itemBg" Property="Background" Value="{DynamicResource ItemHoverBg}"/>
                <Setter Property="Foreground" Value="{DynamicResource ItemHoverFg}"/>
              </Trigger>
              <Trigger Property="IsSelected" Value="True">
                <Setter TargetName="itemBg" Property="Background" Value="{DynamicResource ItemSelectBg}"/>
                <Setter Property="Foreground" Value="{DynamicResource ItemSelectFg}"/>
                <Setter Property="FontWeight" Value="SemiBold"/>
              </Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>

    <Style TargetType="ComboBox">
      <Setter Property="Height" Value="34"/>
      <Setter Property="FontSize" Value="12"/>
      <Setter Property="Foreground" Value="{DynamicResource TextPrimary}"/>
      <Setter Property="Background" Value="{DynamicResource InputBg}"/>
      <Setter Property="BorderBrush" Value="{DynamicResource InputBorder}"/>
      <Setter Property="BorderThickness" Value="1"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="ComboBox">
            <Grid>
              <ToggleButton x:Name="ToggleButton" Focusable="False" ClickMode="Press"
                            IsChecked="{Binding IsDropDownOpen, Mode=TwoWay, RelativeSource={RelativeSource TemplatedParent}}">
                <ToggleButton.Template>
                  <ControlTemplate TargetType="ToggleButton">
                    <Border x:Name="cbBorder" Background="{DynamicResource InputBg}" BorderBrush="{DynamicResource InputBorder}" BorderThickness="1" CornerRadius="9">
                      <Grid>
                        <Grid.ColumnDefinitions>
                          <ColumnDefinition Width="*"/>
                          <ColumnDefinition Width="26"/>
                        </Grid.ColumnDefinitions>
                        <Path Grid.Column="1" Width="9" Height="6" Data="M 1,1 L 4.5,4.5 L 8,1"
                              Stroke="{DynamicResource TextSecondary}" StrokeThickness="1.4"
                              StrokeStartLineCap="Round" StrokeEndLineCap="Round"
                              HorizontalAlignment="Center" VerticalAlignment="Center"/>
                      </Grid>
                    </Border>
                    <ControlTemplate.Triggers>
                      <Trigger Property="IsMouseOver" Value="True">
                        <Setter TargetName="cbBorder" Property="BorderBrush" Value="{DynamicResource InputHoverBorder}"/>
                      </Trigger>
                      <Trigger Property="IsChecked" Value="True">
                        <Setter TargetName="cbBorder" Property="BorderBrush" Value="{DynamicResource InputFocusBorder}"/>
                        <Setter TargetName="cbBorder" Property="BorderThickness" Value="1.4"/>
                      </Trigger>
                      <Trigger Property="IsEnabled" Value="False">
                        <Setter TargetName="cbBorder" Property="Background" Value="{DynamicResource InputDisabledBg}"/>
                      </Trigger>
                    </ControlTemplate.Triggers>
                  </ControlTemplate>
                </ToggleButton.Template>
              </ToggleButton>
              <ContentPresenter x:Name="ContentSite" IsHitTestVisible="False"
                                Content="{TemplateBinding SelectionBoxItem}"
                                ContentTemplate="{TemplateBinding SelectionBoxItemTemplate}"
                                Margin="10,0,26,0" VerticalAlignment="Center" HorizontalAlignment="Left"/>
              <Popup x:Name="Popup" Placement="Bottom" IsOpen="{TemplateBinding IsDropDownOpen}"
                     AllowsTransparency="True" Focusable="False" PopupAnimation="Slide">
                <Border Margin="0,4,0,6" MinWidth="{TemplateBinding ActualWidth}" MaxHeight="230"
                        Background="{DynamicResource PopupBg}" BorderBrush="{DynamicResource InputBorder}" BorderThickness="1" CornerRadius="10" Padding="2,4">
                  <Border.Effect>
                    <DropShadowEffect BlurRadius="14" ShadowDepth="3" Opacity="0.22" Color="#000000"/>
                  </Border.Effect>
                  <ScrollViewer VerticalScrollBarVisibility="Auto">
                    <StackPanel IsItemsHost="True"/>
                  </ScrollViewer>
                </Border>
              </Popup>
            </Grid>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>

    <Style TargetType="TextBox">
      <Setter Property="Height" Value="34"/>
      <Setter Property="FontSize" Value="12"/>
      <Setter Property="Foreground" Value="{DynamicResource TextPrimary}"/>
      <Setter Property="Background" Value="{DynamicResource InputBg}"/>
      <Setter Property="BorderBrush" Value="{DynamicResource InputBorder}"/>
      <Setter Property="CaretBrush" Value="{DynamicResource TextPrimary}"/>
      <Setter Property="BorderThickness" Value="1"/>
      <Setter Property="VerticalContentAlignment" Value="Center"/>
      <Setter Property="Padding" Value="10,0"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="TextBox">
            <Border x:Name="tbBorder" Background="{TemplateBinding Background}" BorderBrush="{TemplateBinding BorderBrush}"
                    BorderThickness="{TemplateBinding BorderThickness}" CornerRadius="9">
              <ScrollViewer x:Name="PART_ContentHost" Margin="{TemplateBinding Padding}" VerticalAlignment="Center"/>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsFocused" Value="True">
                <Setter TargetName="tbBorder" Property="BorderBrush" Value="{DynamicResource InputFocusBorder}"/>
                <Setter TargetName="tbBorder" Property="BorderThickness" Value="1.4"/>
              </Trigger>
              <Trigger Property="IsEnabled" Value="False">
                <Setter TargetName="tbBorder" Property="Background" Value="{DynamicResource InputDisabledBg}"/>
                <Setter Property="Foreground" Value="{DynamicResource InputDisabledFg}"/>
              </Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>

    <Style TargetType="CheckBox">
      <Setter Property="FontSize" Value="12"/>
      <Setter Property="Foreground" Value="{DynamicResource TextPrimary}"/>
      <Setter Property="VerticalContentAlignment" Value="Center"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="CheckBox">
            <StackPanel Orientation="Horizontal" VerticalAlignment="Center">
              <Border x:Name="chkBox" Width="17" Height="17" CornerRadius="4.5"
                      Background="{DynamicResource CheckBoxBg}" BorderBrush="{DynamicResource CheckBoxBorder}" BorderThickness="1.5" Margin="0,0,7,0">
                <Path x:Name="chkMark" Width="10" Height="8" Data="M 1,4 L 3.8,6.8 L 9,1.2"
                      Stroke="{DynamicResource PrimaryFg}" StrokeThickness="1.8"
                      StrokeStartLineCap="Round" StrokeEndLineCap="Round"
                      HorizontalAlignment="Center" VerticalAlignment="Center" Visibility="Collapsed"/>
              </Border>
              <ContentPresenter VerticalAlignment="Center"/>
            </StackPanel>
            <ControlTemplate.Triggers>
              <Trigger Property="IsChecked" Value="True">
                <Setter TargetName="chkBox" Property="Background" Value="{DynamicResource PrimaryBg}"/>
                <Setter TargetName="chkBox" Property="BorderBrush" Value="{DynamicResource PrimaryBg}"/>
                <Setter TargetName="chkMark" Property="Visibility" Value="Visible"/>
              </Trigger>
              <Trigger Property="IsMouseOver" Value="True">
                <Setter TargetName="chkBox" Property="BorderBrush" Value="{DynamicResource PrimaryBg}"/>
              </Trigger>
              <Trigger Property="IsEnabled" Value="False">
                <Setter TargetName="chkBox" Property="Opacity" Value="0.4"/>
                <Setter Property="Foreground" Value="{DynamicResource TextMuted}"/>
              </Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
  </Window.Resources>

  <!-- Outer Elevated Material 3 Card -->
  <Border x:Name="OuterCard" Margin="16" Background="{DynamicResource CardBg}" CornerRadius="20" BorderBrush="{DynamicResource CardBorder}" BorderThickness="1">
    <Border.Effect>
      <DropShadowEffect x:Name="CardShadow" BlurRadius="24" ShadowDepth="5" Direction="270" Opacity="0.18" Color="#000000"/>
    </Border.Effect>

    <StackPanel>
      <!-- 1. Draggable Top App Bar -->
      <Grid x:Name="TopBar" Background="Transparent" Margin="18,14,12,8">
        <Grid.ColumnDefinitions>
          <ColumnDefinition Width="Auto"/>
          <ColumnDefinition Width="*"/>
          <ColumnDefinition Width="Auto"/>
        </Grid.ColumnDefinitions>

        <StackPanel Grid.Column="0" Orientation="Horizontal" VerticalAlignment="Center">
          <Image x:Name="AppIconImg" Width="20" Height="20" Margin="0,0,8,0" RenderOptions.BitmapScalingMode="HighQuality"/>
          <TextBlock Text="视频下载器" FontSize="14" FontWeight="SemiBold" Foreground="{DynamicResource TextPrimary}" VerticalAlignment="Center"/>
          <TextBlock x:Name="VerBadge" Text="v1.6.3" FontSize="12" Foreground="{DynamicResource TextMuted}" Margin="8,1,0,0" VerticalAlignment="Center"/>
        </StackPanel>

        <StackPanel Grid.Column="1" Orientation="Horizontal" HorizontalAlignment="Right" VerticalAlignment="Center" Margin="0,0,8,0">
          <Border x:Name="SiteChip" Background="Transparent" Padding="0">
            <TextBlock x:Name="SiteChipText" Text="Bilibili" FontSize="12" Foreground="{DynamicResource TextSecondary}" VerticalAlignment="Center"/>
          </Border>
          <Border x:Name="CookieChip" Background="Transparent" Padding="0" Margin="6,0,0,0" Visibility="Collapsed">
            <StackPanel Orientation="Horizontal" VerticalAlignment="Center">
              <TextBlock Text="·" FontSize="12" Foreground="{DynamicResource TextMuted}" Margin="0,0,6,0" VerticalAlignment="Center"/>
              <TextBlock x:Name="CookieChipText" Text="" FontSize="12" Foreground="{DynamicResource TextSecondary}" VerticalAlignment="Center"/>
            </StackPanel>
          </Border>
        </StackPanel>

        <StackPanel Grid.Column="2" Orientation="Horizontal" VerticalAlignment="Center">
          <Button x:Name="ThemeBtn" Style="{StaticResource IconBtn}" ToolTip="切换深浅色">
            <Path x:Name="ThemeIconPath" Width="14" Height="14" Stretch="Uniform"
                  Stroke="{Binding Foreground, RelativeSource={RelativeSource AncestorType=Button}}"
                  StrokeThickness="1.5" StrokeStartLineCap="Round" StrokeEndLineCap="Round" Fill="Transparent"/>
          </Button>
          <Button x:Name="MinBtn" Style="{StaticResource IconBtn}" ToolTip="最小化">
            <Path Width="11" Height="11" Data="M 1,6 L 10,6"
                  Stroke="{Binding Foreground, RelativeSource={RelativeSource AncestorType=Button}}"
                  StrokeThickness="1.5" StrokeStartLineCap="Round" StrokeEndLineCap="Round"/>
          </Button>
          <Button x:Name="CloseBtn" Style="{StaticResource IconBtn}" ToolTip="关闭">
            <Path Width="11" Height="11" Data="M 2,2 L 9,9 M 9,2 L 2,9"
                  Stroke="{Binding Foreground, RelativeSource={RelativeSource AncestorType=Button}}"
                  StrokeThickness="1.5" StrokeStartLineCap="Round" StrokeEndLineCap="Round"/>
          </Button>
        </StackPanel>
      </Grid>

      <!-- 2. Draft Video Config Panel (shown for single video or while adding another video into running queue) -->
      <StackPanel x:Name="DraftPanel">
        <Border Background="{DynamicResource SurfaceBg}" BorderBrush="{DynamicResource SurfaceBorder}" BorderThickness="1" CornerRadius="14" Margin="18,2,18,11" Padding="14,12">
          <StackPanel>
            <Grid>
              <Grid.ColumnDefinitions>
                <ColumnDefinition Width="*"/>
                <ColumnDefinition Width="Auto"/>
              </Grid.ColumnDefinitions>
              <TextBlock x:Name="VideoTitleText" Grid.Column="0"
                         Text="读取中..."
                         FontSize="14" FontWeight="SemiBold" Foreground="{DynamicResource TextPrimary}"
                         TextWrapping="Wrap" MaxHeight="44" TextTrimming="CharacterEllipsis"/>
              <Border x:Name="NewJobTag" Grid.Column="1" Visibility="Collapsed" Background="Transparent"
                      Padding="0" Margin="8,2,0,0" VerticalAlignment="Top">
                <TextBlock Text="待加入" FontSize="12" Foreground="{DynamicResource TextSecondary}"/>
              </Border>
            </Grid>
            <TextBlock x:Name="VideoMetaText"
                       Text="解析中，可直接点开始"
                       FontSize="12" Foreground="{DynamicResource TextSecondary}" Margin="0,5,0,0" TextTrimming="CharacterEllipsis"/>
            <StackPanel Orientation="Horizontal" Margin="0,5,0,0">
              <TextBlock Text="保存到：" FontSize="12" Foreground="{DynamicResource TextMuted}"/>
              <TextBlock x:Name="DestDirText" Text="" FontSize="12" Foreground="{DynamicResource TextSecondary}" TextTrimming="CharacterEllipsis" MaxWidth="420"/>
            </StackPanel>
            <ProgressBar x:Name="ProbeBar" IsIndeterminate="True" Height="3" Margin="0,9,0,0"
                         Foreground="{DynamicResource ProgFillBg}" Background="{DynamicResource ProgTrackBg}" BorderThickness="0"/>
          </StackPanel>
        </Border>

        <!-- Mode Segmented Tiles -->
        <UniformGrid x:Name="ModeGrid" Columns="4" Margin="18,0,11,9">
          <RadioButton x:Name="ModeBestMp4" GroupName="DlMode" Style="{StaticResource ModeTile}" IsChecked="True">
            <StackPanel HorizontalAlignment="Center">
              <TextBlock Text="最高画质" FontSize="13" FontWeight="SemiBold" Foreground="{DynamicResource TextPrimary}" HorizontalAlignment="Center"/>
              <TextBlock Text="MP4" FontSize="12" Foreground="{DynamicResource TextSecondary}" HorizontalAlignment="Center" Margin="0,2,0,0"/>
            </StackPanel>
          </RadioButton>
          <RadioButton x:Name="Mode1080" GroupName="DlMode" Style="{StaticResource ModeTile}">
            <StackPanel HorizontalAlignment="Center">
              <TextBlock Text="最高 1080P" FontSize="13" FontWeight="SemiBold" Foreground="{DynamicResource TextPrimary}" HorizontalAlignment="Center"/>
              <TextBlock Text="省空间" FontSize="12" Foreground="{DynamicResource TextSecondary}" HorizontalAlignment="Center" Margin="0,2,0,0"/>
            </StackPanel>
          </RadioButton>
          <RadioButton x:Name="ModeVideoOnly" GroupName="DlMode" Style="{StaticResource ModeTile}">
            <StackPanel HorizontalAlignment="Center">
              <TextBlock Text="只要画面" FontSize="13" FontWeight="SemiBold" Foreground="{DynamicResource TextPrimary}" HorizontalAlignment="Center"/>
              <TextBlock Text="无声" FontSize="12" Foreground="{DynamicResource TextSecondary}" HorizontalAlignment="Center" Margin="0,2,0,0"/>
            </StackPanel>
          </RadioButton>
          <RadioButton x:Name="ModeAudioMp3" GroupName="DlMode" Style="{StaticResource ModeTile}">
            <StackPanel HorizontalAlignment="Center">
              <TextBlock Text="只要声音" FontSize="13" FontWeight="SemiBold" Foreground="{DynamicResource TextPrimary}" HorizontalAlignment="Center"/>
              <TextBlock Text="MP3" FontSize="12" Foreground="{DynamicResource TextSecondary}" HorizontalAlignment="Center" Margin="0,2,0,0"/>
            </StackPanel>
          </RadioButton>
        </UniformGrid>

        <!-- Expandable Advanced Drawer Toggle -->
        <Grid x:Name="AdvToggleRow" Margin="14,0,18,8">
          <Grid.ColumnDefinitions>
            <ColumnDefinition Width="Auto"/>
            <ColumnDefinition Width="*"/>
          </Grid.ColumnDefinitions>
          <Button x:Name="AdvToggleBtn" Grid.Column="0" Style="{StaticResource TextLinkBtn}"
                  Content="更多选项（画质 / 选集 / 字幕）" HorizontalAlignment="Left"/>
          <Border x:Name="MultiPChip" Grid.Column="1" Background="Transparent" Padding="4,2"
                  HorizontalAlignment="Right" VerticalAlignment="Center" Visibility="Collapsed" Cursor="Hand" ToolTip="展开选集">
            <TextBlock x:Name="MultiPChipText" Text="多P" FontSize="12" Foreground="{DynamicResource TextSecondary}"/>
          </Border>
        </Grid>

        <!-- Collapsible Advanced Drawer -->
        <Border x:Name="AdvDrawer" Visibility="Collapsed" Background="{DynamicResource SurfaceBg}" BorderBrush="{DynamicResource SurfaceBorder}" BorderThickness="1"
                CornerRadius="14" Margin="18,0,18,11" Padding="14,12">
          <StackPanel>
            <Grid>
              <Grid.ColumnDefinitions>
                <ColumnDefinition Width="*"/>
                <ColumnDefinition Width="10"/>
                <ColumnDefinition Width="*"/>
              </Grid.ColumnDefinitions>
              <StackPanel Grid.Column="0">
                <TextBlock Text="画面" FontSize="12" FontWeight="SemiBold" Foreground="{DynamicResource TextSecondary}" Margin="0,0,0,5"/>
                <ComboBox x:Name="VideoCombo"/>
              </StackPanel>
              <StackPanel Grid.Column="2">
                <TextBlock Text="声音" FontSize="12" FontWeight="SemiBold" Foreground="{DynamicResource TextSecondary}" Margin="0,0,0,5"/>
                <ComboBox x:Name="AudioCombo"/>
              </StackPanel>
            </Grid>

            <Border x:Name="TrackWarnBanner" Visibility="Collapsed" Background="{DynamicResource WarnBannerBg}"
                    BorderBrush="{DynamicResource WarnBannerBorder}" BorderThickness="1" CornerRadius="9" Padding="10,7" Margin="0,9,0,0">
              <TextBlock x:Name="TrackWarnText" Text="画面和声音至少选一个。"
                         FontSize="12" FontWeight="Medium" Foreground="{DynamicResource WarnBannerFg}" TextWrapping="Wrap"/>
            </Border>

            <StackPanel x:Name="MultiPPanel" Visibility="Collapsed" Margin="0,10,0,0">
              <Border Height="1" Background="{DynamicResource DividerBg}" Margin="0,0,0,10"/>
              <Grid>
                <Grid.ColumnDefinitions>
                  <ColumnDefinition Width="175"/>
                  <ColumnDefinition Width="10"/>
                  <ColumnDefinition Width="*"/>
                </Grid.ColumnDefinitions>
                <StackPanel Grid.Column="0">
                  <TextBlock x:Name="MultiPLabel" Text="选集" FontSize="12" FontWeight="SemiBold" Foreground="{DynamicResource TextSecondary}" Margin="0,0,0,5"/>
                  <ComboBox x:Name="MultiPModeCombo">
                    <ComboBoxItem Content="只下当前集" IsSelected="True"/>
                    <ComboBoxItem Content="全部下载"/>
                    <ComboBoxItem Content="自选集数"/>
                  </ComboBox>
                </StackPanel>
                <StackPanel Grid.Column="2">
                  <TextBlock Text="集数（如 1-5,8）" FontSize="12" FontWeight="SemiBold" Foreground="{DynamicResource TextSecondary}" Margin="0,0,0,5"/>
                  <TextBox x:Name="MultiPRangeBox" IsEnabled="False" Text="1"/>
                </StackPanel>
              </Grid>
            </StackPanel>

            <Border Height="1" Background="{DynamicResource DividerBg}" Margin="0,11,0,10"/>
            <StackPanel>
              <StackPanel Orientation="Horizontal" VerticalAlignment="Center">
                <CheckBox x:Name="SubEnableCheck" Content="加字幕"/>
                <TextBlock x:Name="SubStatusHint" Text="解析中..." FontSize="12" Foreground="{DynamicResource TextMuted}" VerticalAlignment="Center" Margin="6,0,0,0"/>
              </StackPanel>

              <StackPanel x:Name="SubOptionsPanel" Visibility="Collapsed" Margin="0,9,0,0">
                <Grid>
                  <Grid.ColumnDefinitions>
                    <ColumnDefinition Width="*"/>
                    <ColumnDefinition Width="10"/>
                    <ColumnDefinition Width="*"/>
                  </Grid.ColumnDefinitions>
                  <StackPanel Grid.Column="0">
                    <TextBlock Text="主字幕" FontSize="12" Foreground="{DynamicResource TextSecondary}" Margin="0,0,0,4"/>
                    <ComboBox x:Name="SubPriCombo"/>
                  </StackPanel>
                  <StackPanel Grid.Column="2">
                    <TextBlock Text="副字幕" FontSize="12" Foreground="{DynamicResource TextSecondary}" Margin="0,0,0,4"/>
                    <ComboBox x:Name="SubSecCombo"/>
                  </StackPanel>
                </Grid>

                <Grid Margin="0,9,0,0">
                  <Grid.ColumnDefinitions>
                    <ColumnDefinition Width="*"/>
                    <ColumnDefinition Width="Auto"/>
                  </Grid.ColumnDefinitions>
                  <ComboBox x:Name="SubMethodCombo" Grid.Column="0" Margin="0,0,10,0">
                    <ComboBoxItem Content="压进画面 MP4" IsSelected="True"/>
                    <ComboBoxItem Content="封装进 MKV（可开关）"/>
                  </ComboBox>
                  <StackPanel Grid.Column="1" Orientation="Horizontal" VerticalAlignment="Center">
                    <CheckBox x:Name="SubDelRawCheck" Content="删原片" IsChecked="True" Margin="0,0,10,0"/>
                    <CheckBox x:Name="SubKeepAssCheck" Content="留 .ass"/>
                  </StackPanel>
                </Grid>
              </StackPanel>
            </StackPanel>
          </StackPanel>
        </Border>
      </StackPanel>

      <!-- 3. Single-Task Live Progress Card (shown when exactly 1 task is active & no pending draft) -->
      <Border x:Name="ProgressCard" Visibility="Collapsed" Background="{DynamicResource ProgCardBg}" CornerRadius="14" Margin="18,0,18,12" Padding="14,12">
        <StackPanel>
          <Grid>
            <Grid.ColumnDefinitions>
              <ColumnDefinition Width="*"/>
              <ColumnDefinition Width="Auto"/>
            </Grid.ColumnDefinitions>
            <TextBlock x:Name="ProgStageText" Grid.Column="0" Text="准备中..." FontSize="13" FontWeight="SemiBold" Foreground="{DynamicResource TextPrimary}" TextTrimming="CharacterEllipsis"/>
            <TextBlock x:Name="ProgPctText" Grid.Column="1" Text="0.0%" FontSize="13" FontWeight="Bold" Foreground="{DynamicResource LinkFg}" Margin="8,0,0,0"/>
          </Grid>

          <Grid x:Name="ProgTrack" Height="7" Margin="0,9,0,8">
            <Border Background="{DynamicResource ProgTrackBg}" CornerRadius="3.5"/>
            <Border x:Name="ProgFill" Background="{DynamicResource ProgFillBg}" CornerRadius="3.5" HorizontalAlignment="Left" Width="0"/>
          </Grid>

          <TextBlock x:Name="ProgDetailText" Text="连接中..." FontSize="12" Foreground="{DynamicResource TextSecondary}" TextTrimming="CharacterEllipsis"/>
        </StackPanel>
      </Border>

      <!-- 4. Independent Download & Processing Queue Card (auto-shown when multi-tasking or adding while active!) -->
      <Border x:Name="QueueCard" Visibility="Collapsed" Background="{DynamicResource ProgCardBg}" BorderBrush="{DynamicResource SurfaceBorder}" BorderThickness="1"
              CornerRadius="14" Margin="18,0,18,12" Padding="13,11">
        <StackPanel>
          <Grid Margin="0,0,0,8">
            <Grid.ColumnDefinitions>
              <ColumnDefinition Width="Auto"/>
              <ColumnDefinition Width="*"/>
              <ColumnDefinition Width="Auto"/>
            </Grid.ColumnDefinitions>
            <TextBlock Grid.Column="0" Text="下载队列" FontSize="13" FontWeight="SemiBold" Foreground="{DynamicResource TextPrimary}" VerticalAlignment="Center"/>
            <TextBlock x:Name="QueueSummaryText" Grid.Column="1" Text="处理中 1" FontSize="12" Foreground="{DynamicResource TextSecondary}" Margin="8,0,0,0" VerticalAlignment="Center"/>
            <Button x:Name="ClearDoneQueueBtn" Grid.Column="2" Style="{StaticResource TextLinkBtn}" Content="清空已完成" FontSize="12" Padding="6,2" Visibility="Collapsed"/>
          </Grid>

          <ScrollViewer x:Name="QueueScrollViewer" MaxHeight="185" VerticalScrollBarVisibility="Auto">
            <StackPanel x:Name="QueueItemsHost"/>
          </ScrollViewer>
        </StackPanel>
      </Border>

      <!-- 5. Completion / Result Banner -->
      <Border x:Name="ResultCard" Visibility="Collapsed" Background="{DynamicResource SurfaceBg}" BorderBrush="{DynamicResource SurfaceBorder}" BorderThickness="1" CornerRadius="14" Margin="18,0,18,12" Padding="14,12">
        <StackPanel>
          <StackPanel Orientation="Horizontal" VerticalAlignment="Center">
            <Border x:Name="ResultIconBg" Width="20" Height="20" CornerRadius="10" Background="{DynamicResource TonalBg}" Margin="0,0,9,0">
              <Path x:Name="ResultIconPath" Width="10" Height="10" Stretch="Uniform" Data="M 1,5 L 4,8 L 9,2"
                    Stroke="{DynamicResource TextPrimary}" StrokeThickness="1.8"
                    StrokeStartLineCap="Round" StrokeEndLineCap="Round"
                    HorizontalAlignment="Center" VerticalAlignment="Center"/>
            </Border>
            <TextBlock x:Name="ResultTitleText" Text="下载完成" FontSize="14" FontWeight="SemiBold" Foreground="{DynamicResource TextPrimary}" VerticalAlignment="Center"/>
          </StackPanel>
          <TextBlock x:Name="ResultDetailText" Text="" FontSize="12" Foreground="{DynamicResource TextSecondary}" Margin="29,5,0,0" TextWrapping="Wrap"/>
          <StackPanel x:Name="AutoCloseRow" Orientation="Horizontal" Margin="29,7,0,0" Visibility="Collapsed">
            <TextBlock x:Name="CountdownText" Text="3 秒后自动关闭" FontSize="12" Foreground="{DynamicResource TextSecondary}" VerticalAlignment="Center"/>
            <Button x:Name="StayOpenBtn" Style="{StaticResource TextLinkBtn}" Content="不关闭" Margin="8,0,0,0" Padding="6,2"/>
          </StackPanel>
        </StackPanel>
      </Border>

      <!-- 6. Footer Action Bar -->
      <Grid Margin="18,2,18,16">
        <Grid.ColumnDefinitions>
          <ColumnDefinition Width="*"/>
          <ColumnDefinition Width="Auto"/>
        </Grid.ColumnDefinitions>

        <CheckBox x:Name="AutoCloseCheck" Grid.Column="0" Content="下完自动关闭" IsChecked="True" VerticalAlignment="Center"/>

        <StackPanel x:Name="IdleActions" Grid.Column="1" Orientation="Horizontal">
          <Button x:Name="CancelIdleBtn" Style="{StaticResource TonalPillBtn}" Content="取消" Margin="0,0,8,0"/>
          <Button x:Name="StartBtn" Style="{StaticResource PrimaryPillBtn}" Content="开始下载"/>
        </StackPanel>

        <StackPanel x:Name="RunActions" Grid.Column="1" Orientation="Horizontal" Visibility="Collapsed">
          <Button x:Name="StopBtn" Style="{StaticResource DangerPillBtn}" Content="停止"/>
        </StackPanel>

        <StackPanel x:Name="DoneActions" Grid.Column="1" Orientation="Horizontal" Visibility="Collapsed">
          <Button x:Name="RetryBtn" Style="{StaticResource TonalPillBtn}" Content="重试" Margin="0,0,8,0" Visibility="Collapsed"/>
          <Button x:Name="OpenFolderBtn" Style="{StaticResource TonalPillBtn}" Content="打开文件夹" Margin="0,0,8,0"/>
          <Button x:Name="FinishCloseBtn" Style="{StaticResource PrimaryPillBtn}" Content="关闭"/>
        </StackPanel>
      </Grid>
    </StackPanel>
  </Border>
</Window>
'@

$reader = [System.Xml.XmlNodeReader]::new([xml]$xamlText)
$window = [System.Windows.Markup.XamlReader]::Load($reader)

$script:App = @{
    Win             = $window
    Hwnd            = 0L
    Cfg             = $cfg
    RootWorkDir     = $rootWorkDir
    JobFile         = $JobFile
    IsDark          = $initIsDark
    UserLockedTheme = (-not [string]::IsNullOrWhiteSpace($ThemeOverride))
    ThemeSource     = if ($initJob.theme -in @('dark','light')) { $initJob.theme } else { 'system' }
    LastOsThemeTick = [DateTime]::UtcNow
    SyncingUi       = $false
    AdvExpanded     = $false

    # Draft (currently displayed in top config form) — pre-seeded with $initJob so SourceInitialized never writes an empty key!
    DraftJob        = $initJob
    DraftWorkDir    = ''
    HasPendingDraft = $true  # also reserve quick jobs until ContentRendered enqueues them
    AutoClosing     = $false
    Parsed          = $null
    SubTracks       = @()
    SubHintBase     = '解析中...'
    MultiPCount     = 1
    ProbeProc       = $null
    ProbeOut        = ''
    ProbeErr        = ''
    FlatProc        = $null
    FlatOut         = ''
    FlatErr         = ''

    # Independent Task Queue & Active Runner
    Tasks           = [System.Collections.Generic.List[object]]::new()
    ActiveTask      = $null
    ActiveProc      = $null
    TaskSeq         = 0
    LastSavedFile   = ''
    LastSavedDir    = ''
    LastResultOk    = $true
    CountdownSec    = 3
    PollTimer       = $null
    CloseTimer      = $null
    QueueUiDirty    = $false
    LastQueueRedraw = [DateTime]::MinValue
    QueueRowMap     = @{}
    CachedEncoder   = $null
}

$ctrlNames = @(
    'OuterCard','CardShadow','TopBar','AppIconImg','VerBadge','SiteChip','SiteChipText','CookieChip','CookieChipText','ThemeBtn','ThemeIconPath','MinBtn','CloseBtn',
    'DraftPanel','VideoTitleText','NewJobTag','VideoMetaText','DestDirText','ProbeBar',
    'ModeGrid','ModeBestMp4','Mode1080','ModeVideoOnly','ModeAudioMp3',
    'AdvToggleRow','AdvToggleBtn','MultiPChip','MultiPChipText','AdvDrawer',
    'VideoCombo','AudioCombo','TrackWarnBanner','TrackWarnText','MultiPPanel','MultiPLabel','MultiPModeCombo','MultiPRangeBox',
    'SubEnableCheck','SubStatusHint','SubOptionsPanel','SubPriCombo','SubSecCombo','SubMethodCombo','SubDelRawCheck','SubKeepAssCheck',
    'ProgressCard','ProgStageText','ProgPctText','ProgTrack','ProgFill','ProgDetailText',
    'QueueCard','QueueSummaryText','ClearDoneQueueBtn','QueueScrollViewer','QueueItemsHost',
    'ResultCard','ResultIconBg','ResultIconPath','ResultTitleText','ResultDetailText','AutoCloseRow','CountdownText','StayOpenBtn',
    'AutoCloseCheck','IdleActions','CancelIdleBtn','StartBtn','RunActions','StopBtn','DoneActions','RetryBtn','OpenFolderBtn','FinishCloseBtn'
)
foreach ($cn in $ctrlNames) { $script:App[$cn] = $window.FindName($cn) }

# ============================================================================
# 4. Single-Instance State Sync & Theme Engine
# ============================================================================
$script:ProcessStartUtcTicks = try { (Get-Process -Id $PID).StartTime.ToUniversalTime().Ticks } catch { 0L }

function Invoke-WithInstanceMutex([scriptblock]$action) {
    $mutex = [System.Threading.Mutex]::new($false, 'Local\SteamwoodVideoDownloaderSingleInstance')
    $locked = $false
    try {
        try { $locked = $mutex.WaitOne(2500) } catch [System.Threading.AbandonedMutexException] { $locked = $true }
        if (-not $locked) { return }
        & $action
    } finally {
        if ($locked) { try { $mutex.ReleaseMutex() } catch {} }
        $mutex.Dispose()
    }
}

function Update-InstanceRegistryFile {
    if (-not [string]::IsNullOrWhiteSpace($ScreenshotOut)) { return }
    Invoke-WithInstanceMutex {
        $tmpI = $null
        try {
            $known = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
            if ($script:App.HasPendingDraft -and $script:App.DraftJob -and $script:App.DraftJob.canonicalKey) {
                [void]$known.Add($script:App.DraftJob.canonicalKey)
            }
            $isBusy = $false
            foreach ($t in $script:App.Tasks) {
                if ($t.Status -in @('waiting','downloading','sub_pri','sub_sec','sub_src','sub_trans','burning')) {
                    $isBusy = $true
                    if ($t.CanonicalKey) { [void]$known.Add($t.CanonicalKey) }
                }
            }
            # When all tasks finished (idle/countdown), clear canonicalKey so re-clicking the same video cancels countdown & reloads!
            $primaryKey = if ($script:App.HasPendingDraft -and $script:App.DraftJob) {
                $script:App.DraftJob.canonicalKey
            } elseif ($isBusy -and $script:App.ActiveTask) {
                $script:App.ActiveTask.CanonicalKey
            } else { '' }
            $instObj = @{
                pid             = $PID
                processStartUtc = $script:ProcessStartUtcTicks
                baseDir         = $BaseDir
                hwnd            = $script:App.Hwnd
                url             = if ($script:App.HasPendingDraft -and $script:App.DraftJob) { $script:App.DraftJob.url } elseif ($isBusy -and $script:App.ActiveTask) { $script:App.ActiveTask.Url } else { '' }
                canonicalKey    = $primaryKey
                knownKeys       = @($known)
                isBusy          = $isBusy
                updatedAt       = (Get-Date).ToString('o')
            }
            $tmpI = "$InstanceFile.$PID.tmp"
            [System.IO.File]::WriteAllText($tmpI, ($instObj | ConvertTo-Json -Compress), $utf8NoBom)
            if (Test-Path -LiteralPath $InstanceFile) {
                [IO.File]::Replace($tmpI, $InstanceFile, [NullString]::Value)
            } else {
                [IO.File]::Move($tmpI, $InstanceFile)
            }
        } catch {} finally {
            if ($tmpI) { Remove-Item -LiteralPath $tmpI -Force -ErrorAction SilentlyContinue }
        }
    }
}

function Apply-AppTheme([bool]$dark) {
    $script:App.IsDark = $dark
    $bc = [System.Windows.Media.BrushConverter]::new()
    $palette = if ($dark) {
        @{
            CardBg            = '#1E1F20'; CardBorder        = '#3C4043'
            SurfaceBg         = '#28292A'; SurfaceBorder     = '#35373A'
            DividerBg         = '#3C4043'
            TextPrimary       = '#E3E3E3'; TextSecondary     = '#C4C7C5'; TextMuted = '#9AA0A6'
            IconBtnHover      = '#303134'; IconBtnPress      = '#3C4043'
            PrimaryBg         = '#8AB4F8'; PrimaryHover      = '#AECBFA'; PrimaryPress = '#669DF6'
            PrimaryFg         = '#062E6F'; PrimaryDisabledBg = '#3C4043'; PrimaryDisabledFg = '#80868B'
            TonalBg           = '#303134'; TonalHover        = '#3C4043'; TonalFg = '#E3E3E3'
            LinkFg            = '#8AB4F8'; LinkHoverBg       = '#23354D'
            ChipBlueBg        = '#1F3A5F'; ChipBlueFg        = '#A8C7FA'
            ChipNeutralBg     = '#303134'; ChipNeutralFg     = '#C4C7C5'
            ChipOkBg          = '#1A3525'; ChipOkFg          = '#81C995'
            TileBg            = '#28292A'; TileBorder        = '#3C4043'
            TileHoverBg       = '#2A3444'; TileHoverBorder   = '#669DF6'
            TileActiveBg      = '#1E3557'; TileActiveBorder  = '#8AB4F8'
            InputBg           = '#1E1F20'; InputBorder       = '#494C50'
            InputHoverBorder  = '#8AB4F8'; InputFocusBorder  = '#8AB4F8'
            InputDisabledBg   = '#242527'; InputDisabledFg   = '#75797E'
            PopupBg           = '#28292A'
            ItemHoverBg       = '#2A3950'; ItemHoverFg       = '#D2E3FC'
            ItemSelectBg      = '#1F3A5F'; ItemSelectFg      = '#A8C7FA'
            CheckBoxBg        = '#1E1F20'; CheckBoxBorder    = '#8E918F'
            DangerBg          = '#3E1F1E'; DangerHover       = '#542928'; DangerFg = '#F28B82'
            WarnBannerBg      = '#3A2E14'; WarnBannerBorder  = '#8A6719'; WarnBannerFg = '#FDD663'
            ProgCardBg        = '#252A33'; ProgTrackBg       = '#344156'; ProgFillBg = '#8AB4F8'
            ScrollThumbBg     = '#5F6368'; ScrollThumbHover  = '#80868B'
        }
    } else {
        @{
            CardBg            = '#FFFFFF'; CardBorder        = '#E0E3E7'
            SurfaceBg         = '#F8F9FA'; SurfaceBorder     = '#ECEFF1'
            DividerBg         = '#E8EAED'
            TextPrimary       = '#1F1F1F'; TextSecondary     = '#5F6368'; TextMuted = '#70757A'
            IconBtnHover      = '#F1F3F4'; IconBtnPress      = '#E2E5E9'
            PrimaryBg         = '#1A73E8'; PrimaryHover      = '#1557B0'; PrimaryPress = '#174EA6'
            PrimaryFg         = '#FFFFFF'; PrimaryDisabledBg = '#D2E3FC'; PrimaryDisabledFg = '#FFFFFF'
            TonalBg           = '#F1F3F4'; TonalHover        = '#E4E7EB'; TonalFg = '#3C4043'
            LinkFg            = '#1A73E8'; LinkHoverBg       = '#EEF3FD'
            ChipBlueBg        = '#E8F0FE'; ChipBlueFg        = '#1A73E8'
            ChipNeutralBg     = '#F1F3F4'; ChipNeutralFg     = '#444746'
            ChipOkBg          = '#E6F4EA'; ChipOkFg          = '#137333'
            TileBg            = '#F8F9FA'; TileBorder        = '#E0E3E7'
            TileHoverBg       = '#F1F5FE'; TileHoverBorder   = '#A8C7FA'
            TileActiveBg      = '#E8F0FE'; TileActiveBorder  = '#1A73E8'
            InputBg           = '#FFFFFF'; InputBorder       = '#DADCE0'
            InputHoverBorder  = '#A8C7FA'; InputFocusBorder  = '#1A73E8'
            InputDisabledBg   = '#F1F3F4'; InputDisabledFg   = '#80868B'
            PopupBg           = '#FFFFFF'
            ItemHoverBg       = '#EEF3FD'; ItemHoverFg       = '#0B57D0'
            ItemSelectBg      = '#E8F0FE'; ItemSelectFg      = '#1A73E8'
            CheckBoxBg        = '#FFFFFF'; CheckBoxBorder    = '#9AA0A6'
            DangerBg          = '#FCE8E6'; DangerHover       = '#FAD2CF'; DangerFg = '#C5221F'
            WarnBannerBg      = '#FEF7E0'; WarnBannerBorder  = '#F9AB00'; WarnBannerFg = '#B06000'
            ProgCardBg        = '#F0F4F9'; ProgTrackBg       = '#D3E3FD'; ProgFillBg = '#1A73E8'
            ScrollThumbBg     = '#BDC1C6'; ScrollThumbHover  = '#9AA0A6'
        }
    }
    foreach ($k in $palette.Keys) { $script:App.Win.Resources[$k] = $bc.ConvertFromString($palette[$k]) }
    if ($script:App.ThemeIconPath) {
        # Sun icon (when dark -> switch to light) vs Moon crescent (when light -> switch to dark)
        $geo = if ($dark) {
            'M 12,8 A 4,4 0 1 0 12,16 A 4,4 0 1 0 12,8 M 12,2 L 12,4 M 12,20 L 12,22 M 4.9,4.9 L 6.3,6.3 M 17.7,17.7 L 19.1,19.1 M 2,12 L 4,12 M 20,12 L 22,12 M 4.9,19.1 L 6.3,17.7 M 17.7,6.3 L 19.1,4.9'
        } else {
            'M 20,14.5 A 8,8 0 1 1 9.5,4 A 6.5,6.5 0 0 0 20,14.5 Z'
        }
        try { $script:App.ThemeIconPath.Data = [System.Windows.Media.Geometry]::Parse($geo) } catch {}
    }
    $script:App.ThemeBtn.ToolTip = if ($dark) { '切浅色' } else { '切深色' }
    $script:App.CardShadow.Opacity = if ($dark) { 0.48 } else { 0.16 }
    Update-CookieChipVisual
    if ($script:App.ResultCard.Visibility -eq 'Visible') {
        $ok = $script:App.LastResultOk
        $script:App.ResultCard.Background      = $script:App.Win.Resources[$(if ($ok) { 'SurfaceBg' } else { 'DangerBg' })]
        $script:App.ResultCard.BorderBrush     = $script:App.Win.Resources[$(if ($ok) { 'SurfaceBorder' } else { 'DangerBg' })]
        $script:App.ResultIconBg.Background    = $script:App.Win.Resources[$(if ($ok) { 'TonalBg' } else { 'DangerFg' })]
        if ($script:App.ResultIconPath) {
            $script:App.ResultIconPath.Stroke  = $script:App.Win.Resources[$(if ($ok) { 'TextPrimary' } else { 'PrimaryFg' })]
        }
        $script:App.ResultTitleText.Foreground = $script:App.Win.Resources[$(if ($ok) { 'TextPrimary' } else { 'DangerFg' })]
        $script:App.CountdownText.Foreground   = $script:App.Win.Resources['TextSecondary']
    }
    $script:App.QueueUiDirty = $true
}

function Update-CookieChipVisual {
    $j = $script:App.DraftJob
    if (-not $j) { $script:App.CookieChip.Visibility = 'Collapsed'; return }
    $hasLocal = [bool](Resolve-CookieFile $j.site)
    # Synced or local Cookie does NOT prove verified login: show honest plain text without green badge or dot.
    if ($j.cookieSynced) {
        $script:App.CookieChip.Visibility     = 'Visible'
        $script:App.CookieChipText.Foreground = $script:App.Win.Resources['TextSecondary']
        $script:App.CookieChipText.Text       = if ($j.syncedFile -eq 'session') { '已带当前页 Cookie' } else { '已同步 Cookie（未验活）' }
    } elseif ($hasLocal) {
        $script:App.CookieChip.Visibility     = 'Visible'
        $script:App.CookieChipText.Foreground = $script:App.Win.Resources['TextSecondary']
        $script:App.CookieChipText.Text       = '本地 Cookie（未验活）'
    } else {
        $script:App.CookieChip.Visibility     = 'Collapsed'
    }
}

# Load app icon
if (Test-Path -LiteralPath $IconFile) {
    try {
        $bmp = [System.Windows.Media.Imaging.BitmapImage]::new()
        $bmp.BeginInit(); $bmp.UriSource = [System.Uri]::new($IconFile)
        $bmp.CacheOption = [System.Windows.Media.Imaging.BitmapCacheOption]::OnLoad; $bmp.EndInit()
        $script:App.AppIconImg.Source = $bmp; $window.Icon = $bmp
    } catch {}
}
$script:App.VerBadge.Text = $AppVersion
Apply-AppTheme $initIsDark

# ============================================================================
# 5. Track / Mode Reconciler & UI Layout Switcher
# ============================================================================
function Has-RunningOrWaitingTasks {
    foreach ($t in $script:App.Tasks) {
        if ($t.Status -in @('waiting','downloading','sub_pri','sub_sec','sub_src','sub_trans','burning')) { return $true }
    }
    return $false
}

function Sync-SelectionState([string]$trigger = 'combo') {
    if ($script:App.SyncingUi) { return }
    $script:App.SyncingUi = $true
    try {
        if ($trigger -eq 'mode') {
            if ($script:App.ModeVideoOnly.IsChecked) {
                if ($script:App.VideoCombo.SelectedIndex -eq 1) { $script:App.VideoCombo.SelectedIndex = 0 }
                $script:App.AudioCombo.SelectedIndex = 1
            } elseif ($script:App.ModeAudioMp3.IsChecked) {
                $script:App.VideoCombo.SelectedIndex = 1
                if ($script:App.AudioCombo.SelectedIndex -eq 1) { $script:App.AudioCombo.SelectedIndex = 0 }
            } else {
                if ($script:App.VideoCombo.SelectedIndex -eq 1) { $script:App.VideoCombo.SelectedIndex = 0 }
                if ($script:App.AudioCombo.SelectedIndex -eq 1) { $script:App.AudioCombo.SelectedIndex = 0 }
            }
        }

        $noVid = ($script:App.VideoCombo.SelectedIndex -eq 1)
        $noAud = ($script:App.AudioCombo.SelectedIndex -eq 1)
        $busyQ = Has-RunningOrWaitingTasks

        if ($noVid -and $noAud) {
            $script:App.TrackWarnBanner.Visibility = 'Visible'
            $script:App.StartBtn.IsEnabled = $false
            $script:App.StartBtn.Content = '请先选择'
            $script:App.SubEnableCheck.IsChecked = $false
            $script:App.SubEnableCheck.IsEnabled = $false
            $script:App.SubStatusHint.Text = '画面和声音至少选一个'
            return
        }

        $script:App.TrackWarnBanner.Visibility = 'Collapsed'
        $script:App.StartBtn.IsEnabled = $true

        if ($noVid) {
            if ($trigger -eq 'combo') { $script:App.ModeAudioMp3.IsChecked = $true }
            $script:App.StartBtn.Content = if ($busyQ) { '加入队列' } else { '下载声音' }
            $script:App.SubEnableCheck.IsChecked = $false
            $script:App.SubEnableCheck.IsEnabled = $false
            $script:App.SubStatusHint.Text = '纯音频不用字幕'
        } elseif ($noAud) {
            if ($trigger -eq 'combo') { $script:App.ModeVideoOnly.IsChecked = $true }
            $script:App.StartBtn.Content = if ($busyQ) { '加入队列' } else { '下载画面' }
            $script:App.SubEnableCheck.IsEnabled = ($script:App.SubTracks.Count -gt 0 -or $PreviewMode)
            $script:App.SubStatusHint.Text = $script:App.SubHintBase
        } else {
            if ($trigger -eq 'combo' -and ($script:App.ModeVideoOnly.IsChecked -or $script:App.ModeAudioMp3.IsChecked)) {
                $script:App.ModeBestMp4.IsChecked = $true
            }
            $script:App.StartBtn.Content = if ($busyQ) { '加入队列' } else { '开始下载' }
            $script:App.SubEnableCheck.IsEnabled = ($script:App.SubTracks.Count -gt 0 -or $PreviewMode)
            $script:App.SubStatusHint.Text = $script:App.SubHintBase
        }
    } finally {
        $script:App.SyncingUi = $false
    }
}

function Set-SingleProgressBarPercent([double]$pct) {
    if ($pct -lt 0) { $pct = 0 }
    if ($pct -gt 100) { $pct = 100 }
    $trackW = $script:App.ProgTrack.ActualWidth
    if ($trackW -le 10) { $trackW = 475.0 }
    $script:App.ProgFill.Width = [Math]::Round($trackW * ($pct / 100.0), 1)
    $script:App.ProgPctText.Text = ('{0:N1}%' -f $pct)
}

function Sync-ActiveProgressUi($task, [bool]$flushQueueNow = $false) {
    if ($null -eq $task) { return }
    if ($script:App.ProgressCard.Visibility -eq 'Visible') {
        $script:App.ProgStageText.Text  = [string]$task.Stage
        $script:App.ProgDetailText.Text = [string]$task.Detail
        Set-SingleProgressBarPercent ([double]$task.Pct)
    }
    $script:App.QueueUiDirty = $true
    if ($flushQueueNow) {
        Render-QueuePanel
        try {
            [System.Windows.Threading.Dispatcher]::CurrentDispatcher.Invoke(
                [Action]{},
                [System.Windows.Threading.DispatcherPriority]::Background
            )
        } catch {}
    }
}

function Parse-FfmpegProgressTail([string]$tail) {
    $res = @{ HasTime = $false; OutSec = 0.0; Frame = 0L; Fps = ''; Speed = ''; SpeedNum = 0.0; State = '' }
    if ([string]::IsNullOrWhiteSpace($tail)) { return $res }
    foreach ($rawLn in ($tail -split "`r`n|`r|`n")) {
        $ln = $rawLn.Trim()
        if ($ln -eq '') { continue }
        if ($ln -match '^out_time_us=(-?\d+)$') {
            $us = 0L
            if ([long]::TryParse($Matches[1], [ref]$us) -and $us -ge 0) {
                $res.HasTime = $true; $res.OutSec = $us / 1000000.0
            }
        } elseif ($ln -match '^out_time_ms=(-?\d+)$') {
            $ms = 0L
            if ([long]::TryParse($Matches[1], [ref]$ms) -and $ms -ge 0) {
                $res.HasTime = $true; $res.OutSec = $ms / 1000000.0
            }
        } elseif ($ln -match '^out_time=(\d+):(\d{2}):(\d{2}(?:\.\d+)?)$') {
            $secVal = 0.0
            if ([double]::TryParse($Matches[3], [System.Globalization.NumberStyles]::Float, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$secVal)) {
                $res.HasTime = $true
                $res.OutSec = ([int]$Matches[1] * 3600.0) + ([int]$Matches[2] * 60.0) + $secVal
            }
        } elseif ($ln -match '^frame=\s*(\d+)$') {
            $fr = 0L; if ([long]::TryParse($Matches[1], [ref]$fr)) { $res.Frame = $fr }
        } elseif ($ln -match '^fps=\s*([0-9.]+)$') {
            $res.Fps = $Matches[1]
        } elseif ($ln -match '^speed=\s*(\S+)$') {
            $sp = $Matches[1]
            if ($sp -ne 'N/A') {
                $res.Speed = $sp
                if ($sp -match '^([0-9.]+)x$') {
                    $sv = 0.0
                    if ([double]::TryParse($Matches[1], [System.Globalization.NumberStyles]::Float, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$sv)) {
                        $res.SpeedNum = $sv
                    }
                }
            }
        } elseif ($ln -match '^progress=(\S+)$') {
            $res.State = $Matches[1]
        }
    }
    return $res
}

function Render-QueuePanel {
    $tasks = $script:App.Tasks
    $busyQ = Has-RunningOrWaitingTasks
    $showQueue = ($tasks.Count -ge 2) -or ($script:App.HasPendingDraft -and $tasks.Count -ge 1)

    if (-not $script:App.ContainsKey('QueueRowMap') -or $null -eq $script:App.QueueRowMap) {
        $script:App.QueueRowMap = @{}
    }
    if (-not $showQueue) {
        $script:App.QueueCard.Visibility = 'Collapsed'
        return
    }
    $script:App.QueueCard.Visibility = 'Visible'

    $runCnt = 0; $waitCnt = 0; $doneCnt = 0; $errCnt = 0
    foreach ($t in $tasks) {
        if ($t.Status -in @('downloading','sub_pri','sub_sec','sub_src','sub_trans','burning')) { $runCnt++ }
        elseif ($t.Status -eq 'waiting') { $waitCnt++ }
        elseif ($t.Status -eq 'done')    { $doneCnt++ }
        else                             { $errCnt++ }
    }
    $parts = [System.Collections.Generic.List[string]]::new()
    if ($runCnt -gt 0)  { $parts.Add("处理中 $runCnt") }
    if ($waitCnt -gt 0) { $parts.Add("排队 $waitCnt") }
    if ($doneCnt -gt 0) { $parts.Add("完成 $doneCnt") }
    if ($errCnt -gt 0)  { $parts.Add("异常 $errCnt") }
    $res = $script:App.Win.Resources
    $script:App.QueueSummaryText.Text = if ($parts.Count -gt 0) { $parts -join ' · ' } else { '队列空闲' }
    $script:App.QueueSummaryText.Foreground = if ($errCnt -gt 0 -and $res.Contains('DangerFg')) { $res['DangerFg'] } else { $res['TextSecondary'] }
    $script:App.ClearDoneQueueBtn.Visibility = if ($doneCnt -gt 0 -or $errCnt -gt 0) { 'Visible' } else { 'Collapsed' }

    $sv = if ($script:App.ContainsKey('QueueScrollViewer')) { $script:App.QueueScrollViewer } else { $null }
    $savedOffset = if ($sv) { $sv.VerticalOffset } else { 0.0 }

    $hostPanel = $script:App.QueueItemsHost
    $rowMap = $script:App.QueueRowMap
    $activeIds = [System.Collections.Generic.HashSet[int]]::new()
    foreach ($t in $tasks) { [void]$activeIds.Add([int]$t.Id) }

    # Remove controls ONLY for tasks no longer in $tasks (preserves row identity, focus & scroll for remaining rows)
    foreach ($staleId in @($rowMap.Keys)) {
        if (-not $activeIds.Contains([int]$staleId)) {
            $oldEntry = $rowMap[$staleId]
            if ($oldEntry -and $oldEntry.Row) { [void]$hostPanel.Children.Remove($oldEntry.Row) }
            $rowMap.Remove($staleId)
        }
    }

    $warnBrush = if ($res.Contains('WarnBannerFg')) { $res['WarnBannerFg'] } else { $res['DangerFg'] }
    $idx = 0
    foreach ($t in $tasks) {
        $tid = [int]$t.Id
        $isActive = ($t.Status -in @('downloading','sub_pri','sub_sec','sub_src','sub_trans','burning'))
        $btnKind = if ($isActive) { 'stop' } elseif ($t.Status -eq 'waiting') { 'remove' } elseif ($t.Status -eq 'done') { 'open' } else { 'retry' }

        $entry = $rowMap[$tid]
        if ($null -eq $entry) {
            $rowBorder = [System.Windows.Controls.Border]::new()
            $rowBorder.BorderThickness = [System.Windows.Thickness]::new(1)
            $rowBorder.CornerRadius = [System.Windows.CornerRadius]::new(10)
            $rowBorder.Padding = [System.Windows.Thickness]::new(10, 8, 10, 8)
            $rowBorder.Margin = [System.Windows.Thickness]::new(0, 0, 0, 6)

            $sp = [System.Windows.Controls.StackPanel]::new()
            $topGrid = [System.Windows.Controls.Grid]::new()
            [void]$topGrid.ColumnDefinitions.Add([System.Windows.Controls.ColumnDefinition]::new())
            $cAuto = [System.Windows.Controls.ColumnDefinition]::new(); $cAuto.Width = [System.Windows.GridLength]::Auto
            [void]$topGrid.ColumnDefinitions.Add($cAuto)

            $titleTb = [System.Windows.Controls.TextBlock]::new()
            $titleTb.FontSize = 13
            $titleTb.FontWeight = 'SemiBold'
            $titleTb.TextTrimming = 'CharacterEllipsis'
            $titleTb.VerticalAlignment = 'Center'
            [System.Windows.Controls.Grid]::SetColumn($titleTb, 0)
            [void]$topGrid.Children.Add($titleTb)

            # Explicit button only (never bind destructive Stop/Remove to whole row!)
            $btn = [System.Windows.Controls.Button]::new()
            $btn.Margin = [System.Windows.Thickness]::new(8, 0, 0, 0)
            $btn.Tag = $tid
            $btn.Add_Click({
                param($s, $e)
                $idNow = [int]$s.Tag
                $rm = if ($script:App.ContainsKey('QueueRowMap')) { $script:App.QueueRowMap[$idNow] } else { $null }
                $k = if ($rm) { [string]$rm.BtnKind } else { '' }
                switch ($k) {
                    'stop'   { Stop-TaskById $idNow }
                    'remove' { Remove-WaitingTaskById $idNow }
                    'open'   { Open-TaskFolderById $idNow }
                    'retry'  { Retry-TaskById $idNow }
                }
            })
            [System.Windows.Controls.Grid]::SetColumn($btn, 1)
            [void]$topGrid.Children.Add($btn)
            [void]$sp.Children.Add($topGrid)

            $subTb = [System.Windows.Controls.TextBlock]::new()
            $subTb.FontSize = 12
            $subTb.Margin = [System.Windows.Thickness]::new(0, 3, 0, 0)
            $subTb.TextTrimming = 'CharacterEllipsis'
            [void]$sp.Children.Add($subTb)

            $barGrid = [System.Windows.Controls.Grid]::new()
            $barGrid.Height = 4
            $barGrid.Margin = [System.Windows.Thickness]::new(0, 6, 0, 0)
            $bgBar = [System.Windows.Controls.Border]::new()
            $bgBar.CornerRadius = [System.Windows.CornerRadius]::new(2)
            $fgBar = [System.Windows.Controls.Border]::new()
            $fgBar.CornerRadius = [System.Windows.CornerRadius]::new(2)
            $fgBar.HorizontalAlignment = 'Left'
            $fgBar.Width = 0
            [void]$barGrid.Children.Add($bgBar)
            [void]$barGrid.Children.Add($fgBar)
            [void]$sp.Children.Add($barGrid)

            $rowBorder.Child = $sp
            $entry = @{
                Row = $rowBorder; TitleTb = $titleTb; SubTb = $subTb
                Btn = $btn; BtnKind = ''
                BarGrid = $barGrid; BgBar = $bgBar; FgBar = $fgBar
            }
            $rowMap[$tid] = $entry
            if ($idx -lt $hostPanel.Children.Count) {
                $hostPanel.Children.Insert($idx, $rowBorder)
            } else {
                [void]$hostPanel.Children.Add($rowBorder)
            }
        } else {
            # Keep order synced without destroying control identity
            $curPos = $hostPanel.Children.IndexOf($entry.Row)
            if ($curPos -ne $idx) {
                if ($curPos -ge 0) { $hostPanel.Children.RemoveAt($curPos) }
                if ($idx -lt $hostPanel.Children.Count) { $hostPanel.Children.Insert($idx, $entry.Row) }
                else { [void]$hostPanel.Children.Add($entry.Row) }
            }
        }

        # Theme & content update in-place
        $entry.Row.Background  = $res['CardBg']
        $entry.Row.BorderBrush = $res['SurfaceBorder']
        $entry.TitleTb.Text = "[$($t.Site)] $($t.Title)"
        $entry.TitleTb.Foreground = $res['TextPrimary']

        if ($entry.BtnKind -ne $btnKind) {
            $entry.BtnKind = $btnKind
            switch ($btnKind) {
                'stop'   { $entry.Btn.Style = $res['MiniDangerBtn']; $entry.Btn.Content = '停止' }
                'remove' { $entry.Btn.Style = $res['MiniActionBtn']; $entry.Btn.Content = '移除' }
                'open'   { $entry.Btn.Style = $res['MiniActionBtn']; $entry.Btn.Content = '打开目录' }
                default  { $entry.Btn.Style = $res['MiniActionBtn']; $entry.Btn.Content = '重试' }
            }
        } else {
            # Refresh style reference in case theme toggled
            $entry.Btn.Style = if ($btnKind -eq 'stop') { $res['MiniDangerBtn'] } else { $res['MiniActionBtn'] }
        }

        $subText = switch ($t.Status) {
            'waiting'     { "排队中 · $($t.ModeSummary)" }
            'downloading' { "$($t.Stage) · $($t.Pct.ToString('N1'))% · $($t.Detail)" }
            'sub_pri'     { "$($t.Stage) · $($t.Detail)" }
            'sub_sec'     { "$($t.Stage) · $($t.Detail)" }
            'sub_src'     { "$($t.Stage) · $($t.Detail)" }
            'sub_trans'   { "$($t.Stage) · $($t.Pct.ToString('N1'))% · $($t.Detail)" }
            'burning'     { "$($t.Stage) · $($t.Pct.ToString('N1'))% · $($t.Detail)" }
            'done'        { if ($t.SubWarning) { "已完成（$($t.SubWarning)）" } else { "已完成 · $($t.ModeSummary)" } }
            'cancelled'   { '已停止' }
            default       { "失败：$($t.ErrorMsg)" }
        }
        $entry.SubTb.Text = $subText
        $entry.SubTb.Foreground = if ($t.Status -in @('error','cancelled')) {
            $res['DangerFg']
        } elseif ($t.Status -eq 'done' -and -not [string]::IsNullOrWhiteSpace($t.SubWarning)) {
            $warnBrush
        } else {
            $res['TextSecondary']
        }

        if ($isActive) {
            $entry.BarGrid.Visibility = 'Visible'
            $entry.BgBar.Background = $res['ProgTrackBg']
            $entry.FgBar.Background = $res['ProgFillBg']
            # True 0-100 progress (never fabricate a 2% minimum bar!)
            $pctClamped = [Math]::Max(0.0, [Math]::Min(100.0, [double]$t.Pct))
            $trackW = if ($entry.BarGrid.ActualWidth -gt 10) { $entry.BarGrid.ActualWidth } else { 465.0 }
            $entry.FgBar.Width = [Math]::Round($trackW * ($pctClamped / 100.0), 1)
        } else {
            $entry.BarGrid.Visibility = 'Collapsed'
        }
        $idx++
    }

    if ($sv -and $savedOffset -gt 0 -and [Math]::Abs($sv.VerticalOffset - $savedOffset) -gt 0.5) {
        $sv.ScrollToVerticalOffset($savedOffset)
    }
    $script:App.QueueUiDirty = $false
    $script:App.LastQueueRedraw = [DateTime]::UtcNow
}

function Refresh-LayoutVisibility {
    $busyQ = Has-RunningOrWaitingTasks
    $singleActive = (-not $script:App.HasPendingDraft -and $script:App.Tasks.Count -eq 1 -and $script:App.ActiveTask)
    $allDone = (-not $script:App.HasPendingDraft -and -not $busyQ -and $script:App.Tasks.Count -gt 0)

    if ($script:App.HasPendingDraft) {
        $script:App.DraftPanel.Visibility = 'Visible'
        $script:App.ModeGrid.IsEnabled = $true
        $script:App.AdvDrawer.IsEnabled = $true
        $script:App.NewJobTag.Visibility = if ($busyQ) { 'Visible' } else { 'Collapsed' }
        $script:App.CancelIdleBtn.Content = if ($busyQ) { '暂不加入' } else { '取消' }
        $script:App.ProgressCard.Visibility = 'Collapsed'
        $script:App.ResultCard.Visibility = 'Collapsed'
        $script:App.IdleActions.Visibility = 'Visible'
        $script:App.RunActions.Visibility = 'Collapsed'
        $script:App.DoneActions.Visibility = 'Collapsed'
        Sync-SelectionState 'refresh'
    } elseif ($singleActive) {
        $script:App.DraftPanel.Visibility = 'Visible'
        $script:App.ModeGrid.IsEnabled = $false
        $script:App.AdvDrawer.IsEnabled = $false
        $script:App.NewJobTag.Visibility = 'Collapsed'
        $script:App.ProgressCard.Visibility = 'Visible'
        $script:App.ResultCard.Visibility = 'Collapsed'
        $script:App.IdleActions.Visibility = 'Collapsed'
        $script:App.RunActions.Visibility = 'Visible'
        $script:App.DoneActions.Visibility = 'Collapsed'
    } elseif ($busyQ) {
        # Multiple tasks running, no pending draft
        $script:App.DraftPanel.Visibility = 'Collapsed'
        $script:App.ProgressCard.Visibility = 'Collapsed'
        $script:App.ResultCard.Visibility = 'Collapsed'
        $script:App.IdleActions.Visibility = 'Collapsed'
        $script:App.RunActions.Visibility = 'Visible'
        $script:App.DoneActions.Visibility = 'Collapsed'
    } elseif ($allDone) {
        $script:App.DraftPanel.Visibility = if ($script:App.Tasks.Count -eq 1) { 'Visible' } else { 'Collapsed' }
        $script:App.ModeGrid.IsEnabled = $false
        $script:App.AdvDrawer.IsEnabled = $false
        $script:App.ProgressCard.Visibility = 'Collapsed'
        $script:App.ResultCard.Visibility = 'Visible'
        $script:App.IdleActions.Visibility = 'Collapsed'
        $script:App.RunActions.Visibility = 'Collapsed'
        $script:App.DoneActions.Visibility = 'Visible'
    }
    Render-QueuePanel
    Update-InstanceRegistryFile
}

function Show-CompletionSummary {
    $doneList = @($script:App.Tasks | Where-Object { $_.Status -eq 'done' })
    $errList  = @($script:App.Tasks | Where-Object { $_.Status -in @('error','cancelled') })
    $ok = ($errList.Count -eq 0 -and $doneList.Count -gt 0)
    $script:App.LastResultOk = $ok

    $script:App.ResultCard.Background      = $script:App.Win.Resources[$(if ($ok) { 'SurfaceBg' } else { 'DangerBg' })]
    $script:App.ResultCard.BorderBrush     = $script:App.Win.Resources[$(if ($ok) { 'SurfaceBorder' } else { 'DangerBg' })]
    $script:App.ResultIconBg.Background    = $script:App.Win.Resources[$(if ($ok) { 'TonalBg' } else { 'DangerFg' })]
    if ($script:App.ResultIconPath) {
        $script:App.ResultIconPath.Stroke  = $script:App.Win.Resources[$(if ($ok) { 'TextPrimary' } else { 'PrimaryFg' })]
        try {
            $script:App.ResultIconPath.Data = [System.Windows.Media.Geometry]::Parse($(if ($ok) { 'M 1,5 L 4,8 L 9,2' } else { 'M 5,1 L 5,6 M 5,8.5 L 5,9' }))
        } catch {}
    }
    $script:App.ResultTitleText.Foreground = $script:App.Win.Resources[$(if ($ok) { 'TextPrimary' } else { 'DangerFg' })]
    $script:App.CountdownText.Foreground   = $script:App.Win.Resources['TextSecondary']
    $script:App.RetryBtn.Visibility        = if ($errList.Count -gt 0) { 'Visible' } else { 'Collapsed' }
    $script:App.OpenFolderBtn.Visibility   = if ($doneList.Count -gt 0) { 'Visible' } else { 'Collapsed' }

    if ($ok) {
        $warnTasks = @($doneList | Where-Object { -not [string]::IsNullOrWhiteSpace($_.SubWarning) })
        if ($doneList.Count -eq 1) {
            $t = $doneList[0]
            $leaf = if ($t.LastSavedFile) { Split-Path -Leaf $t.LastSavedFile } else { $t.EffDir }
            $burnedSub = ($t.LastSavedFile -match '\[.*字幕\]')
            $script:App.ResultTitleText.Text = if ($t.SubWarning -and $burnedSub) { '已完成（仅单语字幕）' } elseif ($t.SubWarning) { '视频已下完（未压字幕）' } else { '下载完成' }
            $script:App.ResultDetailText.Text = if ($t.SubWarning) {
                "文件：$leaf`n说明：$($t.SubWarning)"
            } elseif ($t.PriAutoTranslated) {
                "文件：$leaf`n主字幕已自动翻译"
            } else {
                "文件：$leaf"
            }
        } else {
            $script:App.ResultTitleText.Text = "全部完成（共 $($doneList.Count) 项）"
            $script:App.ResultDetailText.Text = if ($warnTasks.Count -gt 0) { "完成 $($doneList.Count) 项（$($warnTasks.Count) 项未拉到字幕）" } else { "已保存到下载目录" }
        }
    } else {
        $lastErr = $errList[$errList.Count - 1]
        $script:App.ResultTitleText.Text = if ($lastErr.Status -eq 'cancelled') { '已停止' } else { '下载失败' }
        $script:App.ResultDetailText.Text = if ($lastErr.ErrorMsg) { $lastErr.ErrorMsg } else { '可点击重试' }
    }

    if ($script:App.CloseTimer) { $script:App.CloseTimer.Stop() }
    $hasSubWarn = (@($doneList | Where-Object { -not [string]::IsNullOrWhiteSpace($_.SubWarning) }).Count -gt 0)
    if ($ok -and -not $hasSubWarn -and $script:App.AutoCloseCheck.IsChecked -and -not $script:App.HasPendingDraft -and -not $PreviewMode) {
        $script:App.CountdownSec = 3
        $script:App.CountdownText.Text = '3 秒后自动关闭'
        $script:App.AutoCloseRow.Visibility = 'Visible'
        $script:App.CloseTimer = [System.Windows.Threading.DispatcherTimer]::new()
        $script:App.CloseTimer.Interval = [TimeSpan]::FromSeconds(1)
        $script:App.CloseTimer.Add_Tick({
            $script:App.CountdownSec--
            if ($script:App.CountdownSec -le 0) {
                $script:App.CloseTimer.Stop()
                $script:App.AutoClosing = $true
                $script:App.Win.Close()
            } else {
                $script:App.CountdownText.Text = "$($script:App.CountdownSec) 秒后自动关闭"
            }
        })
        $script:App.CloseTimer.Start()
    } else {
        $script:App.AutoCloseRow.Visibility = 'Collapsed'
    }
    Refresh-LayoutVisibility
}

# ============================================================================
# 6. Draft Loader & Background Metadata Probe (With --write-subs --write-auto-subs!)
# ============================================================================
function Stop-DraftProbe {
    if ($script:App.ProbeProc) { Stop-ProcessTree $script:App.ProbeProc; $script:App.ProbeProc = $null }
    if ($script:App.FlatProc)  { Stop-ProcessTree $script:App.FlatProc;  $script:App.FlatProc  = $null }
}

function Load-DraftJob($j) {
    if ($script:App.CloseTimer) { $script:App.CloseTimer.Stop() }
    Stop-DraftProbe

    $script:App.DraftJob        = $j
    $script:App.HasPendingDraft = $true
    $script:App.Parsed          = $null
    $script:App.SubTracks       = @()
    $script:App.MultiPCount     = 1
    $script:App.SubHintBase     = '解析中...'

    $dDir = Join-Path $script:App.RootWorkDir ("draft_{0}" -f [Guid]::NewGuid().ToString('N').Substring(0, 6))
    [void](New-Item -ItemType Directory -Path $dDir -Force)
    $script:App.DraftWorkDir = $dDir
    $script:App.ProbeOut = Join-Path $dDir 'probe.json'
    $script:App.ProbeErr = Join-Path $dDir 'probe.err'
    $script:App.FlatOut  = Join-Path $dDir 'flat.json'
    $script:App.FlatErr  = Join-Path $dDir 'flat.err'

    $effDir = Get-EffectiveDownloadDir -site $j.site -cfg $script:App.Cfg -u $j.url
    $script:App.SiteChipText.Text   = $j.site
    $script:App.VideoTitleText.Text = $j.title
    $script:App.VideoMetaText.Text  = '解析中，可直接点开始'
    $script:App.DestDirText.Text    = $effDir
    $script:App.ProbeBar.Visibility = 'Visible'
    $script:App.ProbeBar.IsIndeterminate = $true
    $script:App.MultiPChip.Visibility  = 'Collapsed'
    $script:App.MultiPPanel.Visibility = 'Collapsed'
    $script:App.MultiPModeCombo.SelectedIndex = 0
    $script:App.MultiPRangeBox.Text = '1'
    $script:App.MultiPRangeBox.IsEnabled = $false
    Update-CookieChipVisual

    $script:App.SyncingUi = $true
    try {
        $script:App.VideoCombo.Items.Clear()
        [void]$script:App.VideoCombo.Items.Add('自动最高')
        [void]$script:App.VideoCombo.Items.Add('不要画面')
        $script:App.VideoCombo.SelectedIndex = 0

        $script:App.AudioCombo.Items.Clear()
        [void]$script:App.AudioCombo.Items.Add('自动最高')
        [void]$script:App.AudioCombo.Items.Add('不要声音')
        $script:App.AudioCombo.SelectedIndex = 0

        $script:App.SubPriCombo.Items.Clear()
        [void]$script:App.SubPriCombo.Items.Add('无字幕')
        $script:App.SubPriCombo.SelectedIndex = 0
        $script:App.SubSecCombo.Items.Clear()
        [void]$script:App.SubSecCombo.Items.Add('不加副字幕')
        $script:App.SubSecCombo.SelectedIndex = 0
        $script:App.SubEnableCheck.IsChecked = $false
        $script:App.SubOptionsPanel.Visibility = 'Collapsed'

        switch ($j.mode) {
            'best_1080'  { $script:App.Mode1080.IsChecked      = $true }
            'video_only' { $script:App.ModeVideoOnly.IsChecked = $true }
            'audio_mp3'  { $script:App.ModeAudioMp3.IsChecked  = $true }
            default      { $script:App.ModeBestMp4.IsChecked   = $true }
        }
    } finally {
        $script:App.SyncingUi = $false
    }
    Sync-SelectionState 'mode'
    Refresh-LayoutVisibility
    Start-DraftProbe
}

function Start-DraftProbe {
    $j = $script:App.DraftJob
    if (-not $j) { return }
    if ($PreviewMode) {
        $script:App.ProbeBar.IsIndeterminate = $false
        $script:App.ProbeBar.Visibility = 'Hidden'
        $script:App.VideoMetaText.Text = '示例频道 · 12:34 · 最高 4K · 3 条字幕'
        $script:App.SyncingUi = $true
        $script:App.VideoCombo.Items.Clear()
        [void]$script:App.VideoCombo.Items.Add('自动最高')
        [void]$script:App.VideoCombo.Items.Add('不要画面')
        [void]$script:App.VideoCombo.Items.Add('4K 60fps · H.265 · 184.2 MB')
        [void]$script:App.VideoCombo.Items.Add('1080P 60fps · H.264 · 72.5 MB')
        $script:App.VideoCombo.SelectedIndex = 0
        $script:App.AudioCombo.Items.Clear()
        [void]$script:App.AudioCombo.Items.Add('自动最高')
        [void]$script:App.AudioCombo.Items.Add('不要声音')
        [void]$script:App.AudioCombo.Items.Add('FLAC 无损 920kbps (42.1 MB)')
        $script:App.AudioCombo.SelectedIndex = 0
        $script:App.SyncingUi = $false

        $script:App.MultiPCount = 5
        $script:App.MultiPChip.Visibility = 'Visible'
        $script:App.MultiPChipText.Text = '多P · 共 5 集'
        $script:App.MultiPPanel.Visibility = 'Visible'
        $script:App.MultiPLabel.Text = '选集（共 5 集）'
        $script:App.SubHintBase = '共 3 条'
        $script:App.SubStatusHint.Text = $script:App.SubHintBase
        $script:App.SubPriCombo.Items.Clear()
        [void]$script:App.SubPriCombo.Items.Add('简体中文 [官方] (zh-Hans)')
        [void]$script:App.SubPriCombo.Items.Add('英语 [官方] (en)')
        $script:App.SubPriCombo.SelectedIndex = 0
        $script:App.SubSecCombo.Items.Clear()
        [void]$script:App.SubSecCombo.Items.Add('不加副字幕')
        [void]$script:App.SubSecCombo.Items.Add('英语 [官方] (en)')
        $script:App.SubSecCombo.SelectedIndex = 1
        Sync-SelectionState 'combo'
        return
    }
    if (-not (Test-Path -LiteralPath $YtDlpExe)) {
        $script:App.ProbeBar.IsIndeterminate = $false
        $script:App.ProbeBar.Visibility = 'Hidden'
        $script:App.VideoMetaText.Text = '缺少 yt-dlp.exe，请先打开主程序'
        return
    }

    $ctx = Build-YtDlpBaseArgs -cfg $script:App.Cfg -site $j.site -u $j.url `
        -tempCookieFile $j.tempCookieFile -cookieSynced $j.cookieSynced -taskWorkDir $script:App.DraftWorkDir

    $probeArgs = [System.Collections.Generic.List[string]]::new()
    $probeArgs.Add('--encoding'); $probeArgs.Add('utf-8')
    $probeArgs.Add('--no-warnings'); $probeArgs.Add('--no-playlist')
    $probeArgs.Add('--write-subs'); $probeArgs.Add('--write-auto-subs')
    $probeArgs.Add('--dump-single-json')
    if (-not [string]::IsNullOrWhiteSpace($script:App.Cfg.Proxy)) {
        $probeArgs.Add('--proxy'); $probeArgs.Add($script:App.Cfg.Proxy.Trim())
    }
    if ($ctx.RuntimeCk -and (Test-Path -LiteralPath $ctx.RuntimeCk)) {
        $probeArgs.Add('--cookies'); $probeArgs.Add($ctx.RuntimeCk)
    } elseif ($script:App.Cfg.CookieMode -eq 'browser') {
        $probeArgs.Add('--cookies-from-browser'); $probeArgs.Add($script:App.Cfg.CookieBrowser)
    }
    $probeArgs.Add($j.url)

    try {
        $script:App.ProbeProc = Start-HiddenProcess -exePath $YtDlpExe -argList $probeArgs.ToArray() `
            -workDir $BaseDir -stdoutFile $script:App.ProbeOut -stderrFile $script:App.ProbeErr
    } catch {}

    if ($j.url -match '(?i)(bilibili\.com/video/|bilibili\.com/bangumi/|list=)') {
        $flatArgs = [System.Collections.Generic.List[string]]::new()
        $flatArgs.Add('--encoding'); $flatArgs.Add('utf-8')
        $flatArgs.Add('--no-warnings'); $flatArgs.Add('--flat-playlist'); $flatArgs.Add('--dump-single-json')
        if (-not [string]::IsNullOrWhiteSpace($script:App.Cfg.Proxy)) { $flatArgs.Add('--proxy'); $flatArgs.Add($script:App.Cfg.Proxy.Trim()) }
        if ($ctx.RuntimeCk -and (Test-Path -LiteralPath $ctx.RuntimeCk)) { $flatArgs.Add('--cookies'); $flatArgs.Add($ctx.RuntimeCk) }
        $flatArgs.Add($j.url)
        try {
            $script:App.FlatProc = Start-HiddenProcess -exePath $YtDlpExe -argList $flatArgs.ToArray() `
                -workDir $BaseDir -stdoutFile $script:App.FlatOut -stderrFile $script:App.FlatErr
        } catch {}
    }
}

function Apply-DraftProbeResults {
    $script:App.ProbeBar.IsIndeterminate = $false
    $script:App.ProbeBar.Visibility = 'Hidden'
    if (-not (Test-Path -LiteralPath $script:App.ProbeOut)) {
        $script:App.VideoMetaText.Text = '可直接点开始下载'
        $script:App.SubHintBase = '无字幕'
        $script:App.SubStatusHint.Text = $script:App.SubHintBase
        return
    }
    try {
        $raw = [System.IO.File]::ReadAllText($script:App.ProbeOut, $utf8NoBom)
        if ([string]::IsNullOrWhiteSpace($raw)) { return }
        $json = $raw | ConvertFrom-Json
        $parsed = Parse-MediaFormats $json
        $tracks = @(Get-AvailableSubtitleTracks $json)
        $script:App.Parsed    = $parsed
        $script:App.SubTracks = $tracks

        if (-not [string]::IsNullOrWhiteSpace($parsed.Title)) {
            $script:App.VideoTitleText.Text = $parsed.Title
            if ($script:App.DraftJob) { $script:App.DraftJob.title = $parsed.Title }
        }
        $metaParts = [System.Collections.Generic.List[string]]::new()
        if ($parsed.Uploader) { $metaParts.Add($parsed.Uploader) }
        if ($parsed.Duration) { $metaParts.Add($parsed.Duration) }
        if ($parsed.Videos.Count -gt 0) { $metaParts.Add("最高 $($parsed.Videos[0].Label.Split('·')[0].Trim())") }
        if ($tracks.Count -gt 0) { $metaParts.Add("$($tracks.Count) 条字幕") }
        if ($metaParts.Count -gt 0) { $script:App.VideoMetaText.Text = ($metaParts -join ' · ') }

        $prevVidIdx = $script:App.VideoCombo.SelectedIndex
        $prevAudIdx = $script:App.AudioCombo.SelectedIndex
        $script:App.SyncingUi = $true
        try {
            $script:App.VideoCombo.Items.Clear()
            [void]$script:App.VideoCombo.Items.Add('自动最高')
            [void]$script:App.VideoCombo.Items.Add('不要画面')
            foreach ($v in $parsed.Videos) { [void]$script:App.VideoCombo.Items.Add($v.Label) }
            $script:App.VideoCombo.SelectedIndex = if ($prevVidIdx -eq 1) { 1 } else { 0 }

            $script:App.AudioCombo.Items.Clear()
            [void]$script:App.AudioCombo.Items.Add('自动最高')
            [void]$script:App.AudioCombo.Items.Add('不要声音')
            foreach ($a in $parsed.Audios) { [void]$script:App.AudioCombo.Items.Add($a.Label) }
            $script:App.AudioCombo.SelectedIndex = if ($prevAudIdx -eq 1) { 1 } else { 0 }
        } finally {
            $script:App.SyncingUi = $false
        }

        if ($tracks.Count -gt 0) {
            $script:App.SubHintBase = "共 $($tracks.Count) 条"
            $subSel = Select-DefaultBilingualIndices $tracks
            $script:App.SubPriCombo.Items.Clear()
            foreach ($t in $tracks) { [void]$script:App.SubPriCombo.Items.Add($t.DisplayText) }
            $script:App.SubPriCombo.SelectedIndex = $subSel.PriIdx

            $script:App.SubSecCombo.Items.Clear()
            [void]$script:App.SubSecCombo.Items.Add('不加副字幕')
            foreach ($t in $tracks) { [void]$script:App.SubSecCombo.Items.Add($t.DisplayText) }
            $script:App.SubSecCombo.SelectedIndex = $subSel.SecComboIdx
        } else {
            $script:App.SubHintBase = '无字幕'
            $script:App.SubEnableCheck.IsChecked = $false
        }
        Sync-SelectionState 'combo'
    } catch {
        $script:App.VideoMetaText.Text = '可直接点开始下载'
    }
}

function Apply-DraftFlatResult {
    if (-not (Test-Path -LiteralPath $script:App.FlatOut)) { return }
    try {
        $raw = [System.IO.File]::ReadAllText($script:App.FlatOut, $utf8NoBom)
        if ([string]::IsNullOrWhiteSpace($raw)) { return }
        $j = $raw | ConvertFrom-Json
        $entries = @($j.entries)
        if ($entries.Count -gt 1) {
            $script:App.MultiPCount = $entries.Count
            $script:App.MultiPChip.Visibility = 'Visible'
            $script:App.MultiPChipText.Text = "多P · 共 $($entries.Count) 集"
            $script:App.MultiPPanel.Visibility = 'Visible'
            $script:App.MultiPLabel.Text = "选集（共 $($entries.Count) 集）"
            $script:App.MultiPRangeBox.Text = "1-$($entries.Count)"
        }
    } catch {}
}

# ============================================================================
# 7. Task Factory, Queue Runner & 100% Non-Blocking Subtitle + Burn Pipeline
# ============================================================================
function Get-SelectedMode {
    if ($script:App.Mode1080.IsChecked)      { return 'best_1080' }
    if ($script:App.ModeVideoOnly.IsChecked) { return 'video_only' }
    if ($script:App.ModeAudioMp3.IsChecked)  { return 'audio_mp3' }
    return 'best_mp4'
}

function New-DownloadTask($jobObj, $planObj) {
    $script:App.TaskSeq++
    $tid = $script:App.TaskSeq
    $tDir = Join-Path $script:App.RootWorkDir ("task_$tid")
    [void](New-Item -ItemType Directory -Path $tDir -Force)
    $subDir = Join-Path $tDir 'subs'
    [void](New-Item -ItemType Directory -Path $subDir -Force)

    # Preserve tempCookieFile in task directory so draft switches never delete it
    $taskCk = ''
    if ($jobObj.tempCookieFile -and (Test-Path -LiteralPath $jobObj.tempCookieFile)) {
        $taskCk = Join-Path $tDir 'session_cookie.txt'
        Copy-Item -LiteralPath $jobObj.tempCookieFile -Destination $taskCk -Force
    }

    $modeLabel = if ($planObj.IsAudioOnly) { '只要声音 MP3' }
                 elseif ($planObj.IsVideoOnly) { '只要画面' }
                 elseif ($planObj.SelMode -eq 'best_1080') { '最高 1080P' }
                 else { '最高画质 MP4' }
    if ($planObj.WantSub) {
        $modeLabel += if ($planObj.SecTrack) { ' + 双语字幕' } else { ' + 字幕' }
    }

    return [PSCustomObject]@{
        Id             = $tid
        Url            = $jobObj.url
        CanonicalKey   = $jobObj.canonicalKey
        Title          = $jobObj.title
        Site           = $jobObj.site
        CookieSynced   = [bool]$jobObj.cookieSynced
        TempCookieFile = $taskCk
        WorkDir        = $tDir
        SubDir         = $subDir
        EffDir         = Get-EffectiveDownloadDir -site $jobObj.site -cfg $script:App.Cfg -u $jobObj.url
        Plan           = $planObj
        ModeSummary    = $modeLabel
        Status           = 'waiting'   # waiting | downloading | sub_pri | sub_sec | sub_src | sub_trans | burning | done | error | cancelled
        Pct              = 0.0
        Stage            = '排队等待中'
        Detail           = ''
        ErrorMsg         = ''
        SubWarning       = ''
        PriHit429        = $false
        PriAutoTranslated = $false
        SubSrcTrack      = $null
        SubTransProgFile = ''
        SubTransOutSrt   = ''
        SubTransCleanSrc = ''
        SubTransErrFile  = ''
        DlLogOut       = (Join-Path $tDir 'dl.out')
        DlLogErr       = (Join-Path $tDir 'dl.err')
        DlRecFile      = (Join-Path $tDir 'downloaded_paths.txt')
        DlStartTime    = [DateTime]::Now
        UsedAria2      = $false
        RetriedNative  = $false
        StreamLabel    = ''
        RuntimeCk      = ''
        BurnQueue      = [System.Collections.Generic.Queue[object]]::new()
        BurnCurrent    = $null
        PriSrtPath     = ''
        SecSrtPath     = ''
        SubOutLog      = ''
        SubErrLog      = ''
        SubPrefix      = ''
        SubUsedCurl    = $false
        SubRetriedYt   = $false
        BurnTotalSec     = 0.0
        ProbeDurationSec = if ($planObj.PSObject.Properties['ProbeDurationSec']) { [double]$planObj.ProbeDurationSec } else { 0.0 }
        BurnStartTime    = [DateTime]::UtcNow
        BurnProgFile     = ''
        BurnErrFile    = ''
        BurnAssPath      = ''
        BurnOutPath      = ''
        BurnFinalOutPath = ''
        BurnEncLabel     = ''
        ForceCpuFallback = $false
        LastSavedFile  = ''
        SavedFiles     = [System.Collections.Generic.List[string]]::new()
    }
}

function Enqueue-CurrentDraft {
    if ($script:App.VideoCombo.SelectedIndex -eq 1 -and $script:App.AudioCombo.SelectedIndex -eq 1) {
        Sync-SelectionState 'combo'; return
    }
    if ($PreviewMode) {
        $script:App.HasPendingDraft = $false
        $script:App.LastResultOk = $true
        $script:App.ResultCard.Visibility = 'Visible'
        $script:App.ResultTitleText.Text = '预览模式'
        $script:App.ResultDetailText.Text = '界面正常，未实际下载。'
        $script:App.AutoCloseRow.Visibility = 'Collapsed'
        $script:App.IdleActions.Visibility = 'Collapsed'
        $script:App.DoneActions.Visibility = 'Visible'
        $script:App.OpenFolderBtn.Visibility = 'Collapsed'
        return
    }
    if (-not $script:App.DraftJob) { return }

    Stop-DraftProbe
    if ($script:App.CloseTimer) { $script:App.CloseTimer.Stop(); $script:App.AutoCloseRow.Visibility = 'Collapsed' }
    $script:App.ProbeBar.IsIndeterminate = $false
    $script:App.ProbeBar.Visibility = 'Hidden'

    $selMode     = Get-SelectedMode
    $noVideo     = ($script:App.VideoCombo.SelectedIndex -eq 1)
    $noAudio     = ($script:App.AudioCombo.SelectedIndex -eq 1)
    $isAudioOnly = ($noVideo -or $selMode -eq 'audio_mp3')
    $isVideoOnly = (-not $isAudioOnly -and ($noAudio -or $selMode -eq 'video_only'))

    $customVid = $null; $customAud = $null
    if (-not $noVideo -and $script:App.Parsed -and $script:App.VideoCombo.SelectedIndex -ge 2) {
        $vIdx = $script:App.VideoCombo.SelectedIndex - 2
        if ($vIdx -lt $script:App.Parsed.Videos.Count) { $customVid = $script:App.Parsed.Videos[$vIdx] }
    }
    if (-not $noAudio -and $script:App.Parsed -and $script:App.AudioCombo.SelectedIndex -ge 2) {
        $aIdx = $script:App.AudioCombo.SelectedIndex - 2
        if ($aIdx -lt $script:App.Parsed.Audios.Count) { $customAud = $script:App.Parsed.Audios[$aIdx] }
    }

    $wantSub = ($script:App.SubEnableCheck.IsChecked -eq $true -and $script:App.SubTracks.Count -gt 0 -and -not $isAudioOnly)
    $priTrack = $null; $secTrack = $null
    if ($wantSub) {
        $pIdx = $script:App.SubPriCombo.SelectedIndex
        if ($pIdx -ge 0 -and $pIdx -lt $script:App.SubTracks.Count) { $priTrack = $script:App.SubTracks[$pIdx] }
        $sIdx = $script:App.SubSecCombo.SelectedIndex
        if ($sIdx -gt 0 -and ($sIdx - 1) -lt $script:App.SubTracks.Count) {
            $cand = $script:App.SubTracks[$sIdx - 1]
            if ($priTrack -and $cand.Code -ne $priTrack.Code) { $secTrack = $cand }
        }
        if ($null -eq $priTrack) { $wantSub = $false }
    }

    $multiPIdx = $script:App.MultiPModeCombo.SelectedIndex
    $playlistSpec = ''
    $useNoPlaylist = $true
    if ($script:App.MultiPCount -gt 1) {
        if ($multiPIdx -eq 1) { $useNoPlaylist = $false }
        elseif ($multiPIdx -eq 2) {
            $useNoPlaylist = $false
            $playlistSpec = $script:App.MultiPRangeBox.Text.Trim()
            $rangeOk = $false
            if ($playlistSpec -notmatch '\d{10}' -and $playlistSpec -match '^\d+(?:\s*-\s*\d+)?(?:\s*,\s*\d+(?:\s*-\s*\d+)?)*$') {
                $rangeOk = $true
                foreach ($tok in ($playlistSpec -split ',')) {
                    $t = $tok.Trim()
                    if ($t -match '^(\d+)\s*-\s*(\d+)$') {
                        $sN = [int]$Matches[1]; $eN = [int]$Matches[2]
                        if ($sN -lt 1 -or $eN -lt $sN -or $eN -gt $script:App.MultiPCount) { $rangeOk = $false; break }
                    } else {
                        $sN = [int]$t
                        if ($sN -lt 1 -or $sN -gt $script:App.MultiPCount) { $rangeOk = $false; break }
                    }
                }
            }
            if (-not $rangeOk) {
                $script:App.VideoMetaText.Text = "集数格式不对（示例：1-3,5，范围 1..$($script:App.MultiPCount)）"
                $script:App.MultiPRangeBox.Focus() | Out-Null
                return
            }
            $playlistSpec = ($playlistSpec -replace '\s+', '')
        }
    }

    $hardBurn  = ($script:App.SubMethodCombo.SelectedIndex -eq 0)
    $deleteRaw = ($script:App.SubDelRawCheck.IsChecked -eq $true)
    # Direct-Burn Pipeline: download raw video + raw audio + subs -> ONE single FFmpeg GPU pass (skip intermediate MP4 merge!)
    $directBurn = ($wantSub -and $hardBurn -and $deleteRaw -and $useNoPlaylist -and -not $isAudioOnly)

    $plan = [PSCustomObject]@{
        SelMode       = $selMode
        IsAudioOnly   = $isAudioOnly
        IsVideoOnly   = $isVideoOnly
        CustomVid     = $customVid
        CustomAud     = $customAud
        WantSub          = $wantSub
        PriTrack         = $priTrack
        SecTrack         = $secTrack
        AllSubTracks     = @($script:App.SubTracks)
        HardBurn      = $hardBurn
        DeleteRaw     = $deleteRaw
        DirectBurn    = $directBurn
        KeepAss       = ($script:App.SubKeepAssCheck.IsChecked -eq $true)
        UseNoPlaylist    = $useNoPlaylist
        PlaylistSpec     = $playlistSpec
        ProbeDurationSec = if ($script:App.Parsed -and $script:App.Parsed.DurationSec) { [double]$script:App.Parsed.DurationSec } else { 0.0 }
    }

    $task = New-DownloadTask -jobObj $script:App.DraftJob -planObj $plan
    $script:App.Tasks.Add($task)
    $script:App.HasPendingDraft = $false
    # Collapse expanded drawer so live ProgressCard is immediately visible front-and-center
    if ($script:App.AdvExpanded) {
        $script:App.AdvExpanded = $false
        $script:App.AdvDrawer.Visibility = 'Collapsed'
        $script:App.AdvToggleBtn.Content = '更多选项（画质 / 选集 / 字幕）'
    }
    $script:App.QueueUiDirty = $true
    Pump-TaskQueue
    Refresh-LayoutVisibility
    if ($script:App.ActiveTask) { Sync-ActiveProgressUi -task $script:App.ActiveTask -flushQueueNow $true }
}

function Enqueue-QuickJob($jobObj) {
    if ($script:App.CloseTimer) { $script:App.CloseTimer.Stop(); $script:App.AutoCloseRow.Visibility = 'Collapsed' }
    $m = $jobObj.mode
    $plan = [PSCustomObject]@{
        SelMode       = $m
        IsAudioOnly   = ($m -eq 'audio_mp3')
        IsVideoOnly   = ($m -eq 'video_only')
        CustomVid     = $null
        CustomAud     = $null
        WantSub       = $false
        PriTrack      = $null
        SecTrack      = $null
        HardBurn      = $true
        DeleteRaw     = $true
        DirectBurn    = $false
        KeepAss       = $false
        UseNoPlaylist = $true
        PlaylistSpec  = ''
    }
    $task = New-DownloadTask -jobObj $jobObj -planObj $plan
    $script:App.Tasks.Add($task)
    if ($script:App.Tasks.Count -eq 1 -and -not $script:App.HasPendingDraft) {
        $script:App.DraftJob = $jobObj
        $script:App.SiteChipText.Text = $jobObj.site
        $script:App.VideoTitleText.Text = $jobObj.title
        $script:App.DestDirText.Text = $task.EffDir
        $script:App.ProbeBar.IsIndeterminate = $false
        $script:App.ProbeBar.Visibility = 'Hidden'
        Update-CookieChipVisual
    }
    $script:App.QueueUiDirty = $true
    Pump-TaskQueue
    Refresh-LayoutVisibility
}

function Start-TaskDownloadProcess($task, [bool]$forceNative = $false) {
    if (-not (Test-Path -LiteralPath $YtDlpExe)) {
        $task.Status = 'error'; $task.ErrorMsg = '缺少 yt-dlp.exe，请先打开主启动器完成首次部署'
        $script:App.ActiveTask = $null; $script:App.QueueUiDirty = $true; Pump-TaskQueue; return
    }

    $ctx = Build-YtDlpBaseArgs -cfg $script:App.Cfg -site $task.Site -u $task.Url `
        -tempCookieFile $task.TempCookieFile -cookieSynced $task.CookieSynced -taskWorkDir $task.WorkDir -forceNative $forceNative
    $task.EffDir      = $ctx.EffectiveDir
    $task.UsedAria2   = $ctx.UsedAria2
    $task.RuntimeCk   = $ctx.RuntimeCk
    $task.DlStartTime = [DateTime]::Now
    $task.StreamLabel = ''

    $plan = $task.Plan
    $ytArgs = [System.Collections.Generic.List[string]]::new($ctx.BaseArgs)
    $ytArgs.Add('--newline')
    $ytArgs.Add('--progress')
    if ($plan.IsVideoOnly) { $ytArgs.AddRange([string[]]@('--replace-in-metadata','title','\Z',' [VideoOnly]')) }

    if ($plan.DirectBurn) {
        # Direct-Burn Mode: download raw separate video & audio tracks into task temp dir — ZERO wasted intermediate MP4 merge!
        $ytArgs.Add('--no-playlist')
        $ytArgs.Add('--no-embed-thumbnail')
        $ytArgs.Add('--no-write-thumbnail')
        $ytArgs.Add('-P'); $ytArgs.Add("home:$($task.WorkDir)")
        $ytArgs.Add('-o'); $ytArgs.Add('raw_%(id)s_%(format_id)s.%(ext)s')

        $vSel = if ($plan.CustomVid) {
                    $cH = [int]$plan.CustomVid.QualityRank
                    if ($cH -gt 0) { "$($plan.CustomVid.FormatId)/bv*[height<=$cH]/bv*" } else { "$($plan.CustomVid.FormatId)/bv*" }
                }
                elseif ($plan.SelMode -eq 'best_1080') { 'bv*[height<=1080]/bv*' }
                else { 'bv*' }
        $aSel = if ($plan.CustomAud) { "$($plan.CustomAud.FormatId)/ba" } else { 'ba' }

        if ($plan.IsVideoOnly) {
            $ytArgs.Add('-f'); $ytArgs.Add($(if ($plan.CustomVid) { $plan.CustomVid.FormatId } else { 'bv*[acodec=none]/bv*' }))
        } elseif ($plan.CustomVid -and $plan.CustomVid.HasAudio -and -not $plan.CustomAud) {
            $ytArgs.Add('-f'); $ytArgs.Add($plan.CustomVid.FormatId)
        } else {
            # Comma separates video and audio into independent raw files without running yt-dlp Merger!
            $ytArgs.Add('-f'); $ytArgs.Add("$vSel,$aSel")
        }

        if (Test-Path -LiteralPath $task.DlRecFile) { Remove-Item -LiteralPath $task.DlRecFile -Force -ErrorAction SilentlyContinue }
        if (Test-Path -LiteralPath $task.DlLogOut)  { Remove-Item -LiteralPath $task.DlLogOut  -Force -ErrorAction SilentlyContinue }
        if (Test-Path -LiteralPath $task.DlLogErr)  { Remove-Item -LiteralPath $task.DlLogErr  -Force -ErrorAction SilentlyContinue }
        $ytArgs.Add('--print-to-file'); $ytArgs.Add('after_move:[%(filepath)j,%(vcodec|null)j,%(acodec|null)j,%(webpage_url|null)j,%(title|null)j,%(id|null)j]'); $ytArgs.Add($task.DlRecFile)
        $ytArgs.Add($task.Url)
    } else {
        $ytArgs.Add('--embed-thumbnail')
        if ($plan.UseNoPlaylist) {
            $ytArgs.Add('--no-playlist')
        } else {
            $ytArgs.Add('--yes-playlist')
            $ytArgs.Add('-o'); $ytArgs.Add('%(playlist_title|合集)s/P%(playlist_index)02d - %(title)s [%(id)s].%(ext)s')
            if (-not [string]::IsNullOrWhiteSpace($plan.PlaylistSpec)) { $ytArgs.Add('--playlist-items'); $ytArgs.Add($plan.PlaylistSpec) }
        }

        if ($plan.IsAudioOnly) {
            $aFmt = if ($plan.CustomAud) { "$($plan.CustomAud.FormatId)/ba/b" } else { 'ba/b' }
            $ytArgs.Add('-f'); $ytArgs.Add($aFmt)
            $ytArgs.Add('-x'); $ytArgs.Add('--audio-format'); $ytArgs.Add('mp3'); $ytArgs.Add('--audio-quality'); $ytArgs.Add('0')
        } elseif ($plan.IsVideoOnly) {
            $vFmt = if ($plan.CustomVid) {
                $cap = [int]$plan.CustomVid.QualityRank
                if ($cap -gt 0) { "$($plan.CustomVid.FormatId)/bv*[height<=$cap][acodec=none]/bv*[height<=$cap]/bv*[acodec=none]/bv*" }
                else { "$($plan.CustomVid.FormatId)/bv*[acodec=none]/bv*" }
            } else { 'bv*[acodec=none]/bv*' }
            $ytArgs.Add('-f'); $ytArgs.Add($vFmt)
            $ytArgs.Add('--merge-output-format'); $ytArgs.Add('mp4')
        } elseif ($plan.CustomVid -and $plan.CustomAud) {
            if ($plan.CustomVid.HasAudio) {
                # Keep the explicit track, discard only the mixed stream's own audio.
                $ytArgs.AddRange([string[]]@('--audio-multistreams', '--postprocessor-args', 'Merger+ffmpeg_o:-map -0:a?'))
            }
            # Graceful multi-P fallback: exact P1 IDs -> exact vid + best aud -> <= chosen resolution cap + best aud -> global best!
            $vidId = $plan.CustomVid.FormatId; $audId = $plan.CustomAud.FormatId; $cap = [int]$plan.CustomVid.QualityRank
            $fmtSpec = if ($cap -gt 0) {
                "$vidId+$audId/$vidId+ba/bv*[height<=$cap]+$audId/bv*[height<=$cap]+ba/b[height<=$cap]/bv*+ba/b"
            } else {
                "$vidId+$audId/$vidId+ba/bv*+$audId/bv*+ba/b"
            }
            $ytArgs.Add('-f'); $ytArgs.Add($fmtSpec)
            $ytArgs.Add('--merge-output-format'); $ytArgs.Add('mp4')
        } elseif ($plan.CustomVid) {
            $vidId = $plan.CustomVid.FormatId; $cap = [int]$plan.CustomVid.QualityRank
            $fmtSpec = if ($plan.CustomVid.HasAudio) {
                if ($cap -gt 0) { "$vidId/b[height<=$cap]/bv*[height<=$cap]+ba/bv*+ba/b" } else { "$vidId/bv*+ba/b" }
            } else {
                if ($cap -gt 0) { "$vidId+ba/bv*[height<=$cap]+ba/b[height<=$cap]/bv*+ba/b" } else { "$vidId+ba/$vidId/bv*+ba/b" }
            }
            $ytArgs.Add('-f'); $ytArgs.Add($fmtSpec)
            $ytArgs.Add('--merge-output-format'); $ytArgs.Add('mp4')
        } elseif ($plan.CustomAud) {
            $vBase = if ($plan.SelMode -eq 'best_1080') { 'bv*[height<=1080]' } else { 'bv*' }
            $ytArgs.Add('-f'); $ytArgs.Add("$vBase+$($plan.CustomAud.FormatId)/$vBase+ba/bv*+ba/b")
            $ytArgs.Add('--merge-output-format'); $ytArgs.Add('mp4')
        } elseif ($plan.SelMode -eq 'best_1080') {
            $ytArgs.Add('-f'); $ytArgs.Add('bv*[height<=1080]+ba/b[height<=1080]/bv*+ba/b')
            $ytArgs.Add('--merge-output-format'); $ytArgs.Add('mp4')
        } else {
            $ytArgs.Add('-f'); $ytArgs.Add('bv*+ba/b')
            $ytArgs.Add('--merge-output-format'); $ytArgs.Add('mp4')
        }

        if (Test-Path -LiteralPath $task.DlRecFile) { Remove-Item -LiteralPath $task.DlRecFile -Force -ErrorAction SilentlyContinue }
        if (Test-Path -LiteralPath $task.DlLogOut)  { Remove-Item -LiteralPath $task.DlLogOut  -Force -ErrorAction SilentlyContinue }
        if (Test-Path -LiteralPath $task.DlLogErr)  { Remove-Item -LiteralPath $task.DlLogErr  -Force -ErrorAction SilentlyContinue }
        $ytArgs.Add('--print-to-file'); $ytArgs.Add('after_move:[%(filepath|null)j,%(webpage_url|null)j]'); $ytArgs.Add($task.DlRecFile)
        $ytArgs.Add($task.Url)
    }

    $task.Status = 'downloading'
    $task.Pct    = 0.0
    $task.Stage  = "下载中 · $($ctx.EngineNote)"
    $task.Detail = '连接中...'
    $script:App.ActiveTask = $task

    try {
        $script:App.ActiveProc = Start-HiddenProcess -exePath $YtDlpExe -argList $ytArgs.ToArray() `
            -workDir $BaseDir -stdoutFile $task.DlLogOut -stderrFile $task.DlLogErr
    } catch {
        $task.Status = 'error'; $task.ErrorMsg = "启动下载失败：$($_.Exception.Message)"
        $script:App.ActiveTask = $null
        $script:App.QueueUiDirty = $true
        Pump-TaskQueue
        return
    }
    $script:App.QueueUiDirty = $true
    Refresh-LayoutVisibility
    Sync-ActiveProgressUi -task $task -flushQueueNow $true
}

function Pump-TaskQueue {
    if ($null -ne $script:App.ActiveTask) { return }
    $next = $null
    foreach ($t in $script:App.Tasks) {
        if ($t.Status -eq 'waiting') { $next = $t; break }
    }
    if ($null -ne $next) {
        Start-TaskDownloadProcess -task $next -forceNative $false
        return
    }
    # All queued tasks finished!
    if ($script:App.Tasks.Count -gt 0 -and -not $script:App.HasPendingDraft) {
        Show-CompletionSummary
    } else {
        Refresh-LayoutVisibility
    }
}

# ---- Fixed \r-aware Progress Parser (Fixes aria2c 0.0% stuck bar!) ----
function Parse-DownloadTailProgress([string]$tail, [string]$priorStreamLabel = '') {
    $res = @{ HasPct = $false; Pct = 0.0; Stage = ''; Detail = ''; StreamLabel = $priorStreamLabel }
    if ([string]::IsNullOrWhiteSpace($tail)) { return $res }

    # CRITICAL: Split on BOTH \r\n, standalone \r (aria2c in-place updates!), and \n!
    $frames = @($tail -split "`r`n|`r|`n")

    # Detect latest stream destination tag (video vs audio)
    for ($k = $frames.Count - 1; $k -ge 0; $k--) {
        $f = $frames[$k].Trim()
        if ($f -match '^\[download\]\s+Destination:\s+(.+)$') {
            $dst = $Matches[1]
            if ($dst -match '\.(m4a|opus|mp3|webm|aac|flac)$' -or $dst -match '\.f302\d\d\.') { $res.StreamLabel = '音轨' }
            else { $res.StreamLabel = '视频轨' }
            break
        }
    }

    for ($i = $frames.Count - 1; $i -ge 0; $i--) {
        $ln = $frames[$i].Trim()
        if ($ln -eq '') { continue }
        if ($ln -match '^\[Merger\]')         { $res.HasPct = $true; $res.Pct = 99.0; $res.Stage = '合并音视频...'; $res.Detail = '即将完成'; return $res }
        if ($ln -match '^\[ExtractAudio\]')   { $res.HasPct = $true; $res.Pct = 97.0; $res.Stage = '转 MP3...'; $res.Detail = '转换中'; return $res }
        if ($ln -match '^\[EmbedThumbnail\]') { $res.HasPct = $true; $res.Pct = 99.5; $res.Stage = '写入封面...'; $res.Detail = '即将完成'; return $res }
        if ($ln -match '^\[download\]\s+100%\s+of\s+(\S+)\s+in\s+(\S+)(?:\s+at\s+(\S+))?') {
            $res.HasPct = $true; $res.Pct = 100.0
            $res.Detail = "已完成 · 总计 $($Matches[1]) · 耗时 $($Matches[2])"
            return $res
        }
        if ($ln -match '^\[download\]\s+(\d+(?:\.\d+)?)%\s+of\s+~?(\S+)(?:\s+at\s+(\S+))?(?:\s+ETA\s+(\S+))?') {
            $res.HasPct = $true; $res.Pct = [double]$Matches[1]
            $spd = if ($Matches[3]) { $Matches[3] } else { '计算中' }
            $eta = if ($Matches[4]) { " · 剩余 $($Matches[4])" } else { '' }
            $pfx = if ($res.StreamLabel) { "$($res.StreamLabel) · " } else { '' }
            $res.Detail = "$pfx$spd · 总计 $($Matches[2])$eta"
            return $res
        }
        # aria2c readout: [#abc 12MiB/1.5GiB(0%) CN:4 DL:16MiB ETA:1m35s] (percentage group optional!)
        if ($ln -match '\[\#[0-9a-fA-F]+\s+([0-9.]+[A-Za-z]+)/([0-9.]+[A-Za-z]+)(?:\((\d+)%\))?\s+CN:(\d+)\s+DL:([0-9.]+[A-Za-z]+)(?:\s+ETA:([^\]]+))?\]') {
            $doneStr = $Matches[1]; $totStr = $Matches[2]; $pctInt = $Matches[3]
            $cn = $Matches[4]; $dl = $Matches[5]; $etaRaw = $Matches[6]
            $doneB = Parse-HumanSizeToBytes $doneStr
            $totB  = Parse-HumanSizeToBytes $totStr
            $pct = if ($totB -gt 0 -and $doneB -ge 0) { [Math]::Min(100.0, ($doneB / $totB) * 100.0) }
                   elseif ($pctInt) { [double]$pctInt } else { 0.0 }
            $res.HasPct = $true; $res.Pct = [Math]::Round($pct, 1)
            $eta = if ($etaRaw) { " · 剩余 $($etaRaw.Trim())" } else { '' }
            $pfx = if ($res.StreamLabel) { "$($res.StreamLabel) · " } else { '' }
            $res.Detail = "$pfx${dl}/s (${cn}线程) · $doneStr / $totStr$eta"
            return $res
        }
    }
    return $res
}

# ---- Non-Blocking 3-Tier Subtitle Acquisition (0ms Embedded -> Direct Signed URL -> yt-dlp Fallback) ----


# ---- Queue Action Helpers ----
function Stop-TaskById([int]$tid) {
    $t = $script:App.ActiveTask
    if ($null -eq $t -or $t.Id -ne $tid) { return }
    if ($script:App.ActiveProc) { Stop-ProcessTree $script:App.ActiveProc; $script:App.ActiveProc = $null }
    # Other jobs can write to the same folder. Keep partial files for resume.
    if ($t.Status -eq 'burning' -and $t.BurnOutPath -and (Test-Path -LiteralPath $t.BurnOutPath)) {
        Remove-Item -LiteralPath $t.BurnOutPath -Force -ErrorAction SilentlyContinue
    }
    if ($t.Status -in @('burning','sub_pri','sub_sec','sub_src','sub_trans') -and $null -ne $t.BurnCurrent -and $t.BurnCurrent.PSObject.Properties['IsDirectRaw'] -and $t.BurnCurrent.IsDirectRaw) {
        Save-RawDirectEntryWithoutBurn $t $t.BurnCurrent -StreamsOnly
    }
    if ($t.Status -ne 'error') {
        $t.Status   = 'cancelled'
        $t.ErrorMsg = '已停止，未下完的文件已保留，可重试续传。'
    }
    $script:App.ActiveTask   = $null
    $script:App.QueueUiDirty = $true
    Pump-TaskQueue
}

function Reset-TaskForRetry($t) {
    if ($t.WorkDir -and $null -ne $script:RecoveryFiles -and $script:RecoveryFiles.Count -gt 0 -and (Test-Path -LiteralPath $t.WorkDir)) {
        $protectedSet = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
        $hasProtected = $false
        try {
            $normDir = [IO.Path]::GetFullPath($t.WorkDir).TrimEnd('\') + '\'
            foreach ($rf in $script:RecoveryFiles) {
                if ([string]::IsNullOrWhiteSpace($rf)) { continue }
                $rfFull = try { [IO.Path]::GetFullPath($rf) } catch { $rf }
                [void]$protectedSet.Add($rfFull)
                if ($rfFull.StartsWith($normDir, [StringComparison]::OrdinalIgnoreCase)) { $hasProtected = $true }
            }
        } catch { $hasProtected = $true }
        if ($hasProtected) {
            $oldWorkDir = $t.WorkDir
            $rootBase = if ($script:App -and $script:App.RootWorkDir) { $script:App.RootWorkDir } else { Split-Path -Parent $oldWorkDir }
            $newDir = Join-Path $rootBase ("task_$($t.Id)_r$([Guid]::NewGuid().ToString('N').Substring(0,6))")
            $newSub = Join-Path $newDir 'subs'
            [void](New-Item -ItemType Directory -Path $newSub -Force)
            if ($t.TempCookieFile -and (Test-Path -LiteralPath $t.TempCookieFile)) {
                $newCk = Join-Path $newDir 'session_cookie.txt'
                Copy-Item -LiteralPath $t.TempCookieFile -Destination $newCk -Force
                $t.TempCookieFile = $newCk
            } else {
                $t.TempCookieFile = ''
            }
            # Preserve RecoveryFiles-protected raw streams; delete only unprotected temp files/cookies/logs.
            Get-ChildItem -LiteralPath $oldWorkDir -File -Recurse -Force -ErrorAction SilentlyContinue | ForEach-Object {
                if (-not $protectedSet.Contains($_.FullName) -and -not $script:RecoveryFiles.Contains($_.FullName)) {
                    Remove-Item -LiteralPath $_.FullName -Force -ErrorAction SilentlyContinue
                }
            }
            foreach ($d in @(Get-ChildItem -LiteralPath $oldWorkDir -Directory -Recurse -Force -ErrorAction SilentlyContinue | Sort-Object { $_.FullName.Length } -Descending)) {
                if (@(Get-ChildItem -LiteralPath $d.FullName -Force -ErrorAction SilentlyContinue).Count -eq 0) {
                    Remove-Item -LiteralPath $d.FullName -Force -ErrorAction SilentlyContinue
                }
            }
            $t.WorkDir   = $newDir
            $t.SubDir    = $newSub
            $t.DlLogOut  = (Join-Path $newDir 'dl.out')
            $t.DlLogErr  = (Join-Path $newDir 'dl.err')
            $t.DlRecFile = (Join-Path $newDir 'downloaded_paths.txt')
            $t.RuntimeCk = ''
        }
    }
    $t.Status            = 'waiting'
    $t.Stage             = '排队等待中'
    $t.Detail            = ''
    $t.ErrorMsg          = ''
    $t.SubWarning        = ''
    $t.Pct               = 0.0
    $t.RetriedNative     = $false
    $t.StreamLabel       = ''
    $t.PriHit429         = $false
    $t.PriAutoTranslated = $false
    $t.PriSrtPath        = ''
    $t.SecSrtPath        = ''
    $t.SubSrcTrack       = $null
    $t.SubUsedCurl       = $false
    $t.SubRetriedYt      = $false
    $t.SubTransProgFile  = ''
    $t.SubTransOutSrt    = ''
    $t.SubTransCleanSrc  = ''
    $t.SubTransErrFile   = ''
    if ($t.BurnQueue) { $t.BurnQueue.Clear() }
    $t.BurnCurrent       = $null
    $t.BurnOutPath       = ''
    $t.BurnFinalOutPath  = ''
    $t.ForceCpuFallback  = $false
}

function Remove-WaitingTaskById([int]$tid) {
    $removed = $null
    for ($i = $script:App.Tasks.Count - 1; $i -ge 0; $i--) {
        if ($script:App.Tasks[$i].Id -eq $tid -and $script:App.Tasks[$i].Status -eq 'waiting') {
            $removed = $script:App.Tasks[$i]
            $script:App.Tasks.RemoveAt($i)
            break
        }
    }
    if ($removed -and $removed.WorkDir -and (Test-Path -LiteralPath $removed.WorkDir)) {
        $protectedSet = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
        $hasProtected = $false
        if ($null -ne $script:RecoveryFiles -and $script:RecoveryFiles.Count -gt 0) {
            try {
                $normDir = [IO.Path]::GetFullPath($removed.WorkDir).TrimEnd('\') + '\'
                foreach ($rf in $script:RecoveryFiles) {
                    if ([string]::IsNullOrWhiteSpace($rf)) { continue }
                    $rfFull = try { [IO.Path]::GetFullPath($rf) } catch { $rf }
                    [void]$protectedSet.Add($rfFull)
                    if ($rfFull.StartsWith($normDir, [StringComparison]::OrdinalIgnoreCase)) { $hasProtected = $true }
                }
            } catch { $hasProtected = $true }
        }
        if (-not $hasProtected) {
            Remove-Item -LiteralPath $removed.WorkDir -Recurse -Force -ErrorAction SilentlyContinue
        } else {
            # Preserve RecoveryFiles-protected raw streams; delete only unprotected temp files/cookies/logs.
            Get-ChildItem -LiteralPath $removed.WorkDir -File -Recurse -Force -ErrorAction SilentlyContinue | ForEach-Object {
                if (-not $protectedSet.Contains($_.FullName) -and -not $script:RecoveryFiles.Contains($_.FullName)) {
                    Remove-Item -LiteralPath $_.FullName -Force -ErrorAction SilentlyContinue
                }
            }
            foreach ($d in @(Get-ChildItem -LiteralPath $removed.WorkDir -Directory -Recurse -Force -ErrorAction SilentlyContinue | Sort-Object { $_.FullName.Length } -Descending)) {
                if (@(Get-ChildItem -LiteralPath $d.FullName -Force -ErrorAction SilentlyContinue).Count -eq 0) {
                    Remove-Item -LiteralPath $d.FullName -Force -ErrorAction SilentlyContinue
                }
            }
        }
    }
    $script:App.QueueUiDirty = $true
    Refresh-LayoutVisibility
}

function Retry-TaskById([int]$tid) {
    if ($script:App.CloseTimer) { $script:App.CloseTimer.Stop(); $script:App.AutoCloseRow.Visibility = 'Collapsed' }
    foreach ($t in $script:App.Tasks) {
        if ($t.Id -eq $tid -and $t.Status -in @('error','cancelled')) {
            Reset-TaskForRetry $t
            break
        }
    }
    $script:App.QueueUiDirty = $true
    Pump-TaskQueue
    Refresh-LayoutVisibility
}

function Open-TaskFolderById([int]$tid) {
    if ($script:App.CloseTimer) { $script:App.CloseTimer.Stop(); $script:App.AutoCloseRow.Visibility = 'Collapsed' }
    foreach ($t in $script:App.Tasks) {
        if ($t.Id -eq $tid) {
            if ($t.LastSavedFile -and (Test-Path -LiteralPath $t.LastSavedFile)) {
                Start-Process explorer.exe -ArgumentList "/select,`"$($t.LastSavedFile)`""
            } elseif (Test-Path -LiteralPath $t.EffDir) {
                Start-Process explorer.exe -ArgumentList "`"$($t.EffDir)`""
            }
            return
        }
    }
}

function Publish-DirectRemux($arguments, $destination) {
    $tmp = Join-Path (Split-Path -Parent $destination) ("_tmp_remux_{0}{1}" -f [guid]::NewGuid().ToString('N'), [IO.Path]::GetExtension($destination))
    try {
        $arguments.Add($tmp)
        $r = Invoke-ExeFirstLine $FfmpegExe $arguments.ToArray() 180000
        if ($r.ExitCode -ne 0 -or -not (Test-ValidVideoOutput $tmp)) { return $false }
        [IO.File]::Move($tmp, $destination)
        return $true
    } catch { return $false }
    finally { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
}

function Save-RawDirectEntryWithoutBurn($task, $entry, [switch]$StreamsOnly) {
    # Zero-data-loss fallback when subtitles couldn't be obtained or burn failed in Direct-Burn mode:
    # 1) Losslessly remux raw video + raw audio into final MP4 in $task.EffDir
    # 2) If MP4 container rejects codecs (e.g. VP9/Opus), remux losslessly into MKV in $task.EffDir
    # 3) If remuxing fails completely, move raw files OUT of %TEMP% into $task.EffDir so Closing never deletes them!
    if ($entry.IsDirectRaw) {
        $hasAud = ($entry.RawAudioPath -and (Test-Path -LiteralPath $entry.RawAudioPath) -and -not $task.Plan.IsVideoOnly)
        if (-not $StreamsOnly) {
            $outMp4 = Join-Path $task.EffDir "$($entry.FinalBase).mp4"
            if (Test-Path -LiteralPath $outMp4) {
                $outMp4 = Join-Path $task.EffDir "$($entry.FinalBase) [$([guid]::NewGuid().ToString('N').Substring(0,8))].mp4"
            }
            $ffArgs = [System.Collections.Generic.List[string]]::new()
            $ffArgs.Add('-hide_banner'); $ffArgs.Add('-loglevel'); $ffArgs.Add('error'); $ffArgs.Add('-y')
            $ffArgs.Add('-i'); $ffArgs.Add($entry.FilePath)
            if ($hasAud) {
                $ffArgs.Add('-i'); $ffArgs.Add($entry.RawAudioPath)
                $ffArgs.Add('-map'); $ffArgs.Add('0:v:0'); $ffArgs.Add('-map'); $ffArgs.Add('1:a:0')
                $aCodec = Get-AudioCodecName $entry.RawAudioPath
                $ffArgs.Add('-c:v'); $ffArgs.Add('copy')
                if ($aCodec -in @('aac','mp3','ac3','eac3')) { $ffArgs.Add('-c:a'); $ffArgs.Add('copy') }
                else { $ffArgs.Add('-c:a'); $ffArgs.Add('aac'); $ffArgs.Add('-b:a'); $ffArgs.Add('192k') }
            } else {
                $ffArgs.Add('-map'); $ffArgs.Add('0:v:0'); $ffArgs.Add('-c:v'); $ffArgs.Add('copy')
                if ($task.Plan.IsVideoOnly) { $ffArgs.Add('-an') } else { $ffArgs.Add('-map'); $ffArgs.Add('0:a:0?'); $ffArgs.Add('-c:a'); $ffArgs.Add('copy') }
            }
            $ffArgs.Add('-map_metadata'); $ffArgs.Add('0')
            $ffArgs.Add('-metadata'); $ffArgs.Add("comment=$($entry.SourceUrl)")
            $ffArgs.Add('-movflags'); $ffArgs.Add('+faststart')
            if (Publish-DirectRemux $ffArgs $outMp4) {
                Write-UrlShortcutForMedia -mediaPath $outMp4 -sourceUrl $entry.SourceUrl -cfg $script:App.Cfg
                $task.LastSavedFile = $outMp4
                $task.SavedFiles.Add($outMp4)
                return
            }

            # Tier 2: Lossless MKV remux (supports VP9/AV1/Opus/FLAC natively)
            $outMkv = Join-Path $task.EffDir "$($entry.FinalBase).mkv"
            if (Test-Path -LiteralPath $outMkv) {
                $outMkv = Join-Path $task.EffDir "$($entry.FinalBase) [$([guid]::NewGuid().ToString('N').Substring(0,8))].mkv"
            }
            $mkvArgs = [System.Collections.Generic.List[string]]::new()
            $mkvArgs.Add('-hide_banner'); $mkvArgs.Add('-loglevel'); $mkvArgs.Add('error'); $mkvArgs.Add('-y')
            $mkvArgs.Add('-i'); $mkvArgs.Add($entry.FilePath)
            if ($hasAud) {
                $mkvArgs.Add('-i'); $mkvArgs.Add($entry.RawAudioPath)
                $mkvArgs.Add('-map'); $mkvArgs.Add('0:v:0'); $mkvArgs.Add('-map'); $mkvArgs.Add('1:a:0')
                $mkvArgs.Add('-c'); $mkvArgs.Add('copy')
            } else {
                $mkvArgs.Add('-map'); $mkvArgs.Add('0:v:0'); $mkvArgs.Add('-c:v'); $mkvArgs.Add('copy')
                if ($task.Plan.IsVideoOnly) { $mkvArgs.Add('-an') } else { $mkvArgs.Add('-map'); $mkvArgs.Add('0:a:0?'); $mkvArgs.Add('-c:a'); $mkvArgs.Add('copy') }
            }
            $mkvArgs.Add('-map_metadata'); $mkvArgs.Add('0')
            $mkvArgs.Add('-metadata'); $mkvArgs.Add("comment=$($entry.SourceUrl)")
            if (Publish-DirectRemux $mkvArgs $outMkv) {
                Write-UrlShortcutForMedia -mediaPath $outMkv -sourceUrl $entry.SourceUrl -cfg $script:App.Cfg
                $task.LastSavedFile = $outMkv
                $task.SavedFiles.Add($outMkv)
                return
            }

        }
        # Tier 3: Rescue raw stream file(s) out of %TEMP% into $task.EffDir so Closing never deletes them!
        try {
            $vExt = [System.IO.Path]::GetExtension($entry.FilePath)
            if ([string]::IsNullOrWhiteSpace($vExt)) { $vExt = '.mp4' }
            $rescueVid = Join-Path $task.EffDir "$($entry.FinalBase) [raw]$vExt"
            if (Test-Path -LiteralPath $rescueVid) {
                $rescueVid = Join-Path $task.EffDir "$($entry.FinalBase) [raw_$([guid]::NewGuid().ToString('N').Substring(0,6))]$vExt"
            }
            [IO.File]::Move($entry.FilePath, $rescueVid)
            if ($hasAud -and (Test-Path -LiteralPath $entry.RawAudioPath)) {
                $aExt = [System.IO.Path]::GetExtension($entry.RawAudioPath)
                if ([string]::IsNullOrWhiteSpace($aExt)) { $aExt = '.m4a' }
                $rescueAud = Join-Path $task.EffDir "$($entry.FinalBase) [raw_audio]$aExt"
                if (Test-Path -LiteralPath $rescueAud) {
                    $rescueAud = Join-Path $task.EffDir "$($entry.FinalBase) [raw_audio_$([guid]::NewGuid().ToString('N').Substring(0,6))]$aExt"
                }
                [IO.File]::Move($entry.RawAudioPath, $rescueAud)
                $task.SavedFiles.Add($rescueAud)
            }
            Write-UrlShortcutForMedia -mediaPath $rescueVid -sourceUrl $entry.SourceUrl -cfg $script:App.Cfg
            $task.LastSavedFile = $rescueVid
            $task.SavedFiles.Add($rescueVid)
            return
        } catch {
            $task.Status = 'error'
            foreach ($rawPath in @($entry.FilePath, $entry.RawAudioPath)) {
                if ($rawPath -and [IO.File]::Exists($rawPath)) { [void]$script:RecoveryFiles.Add($rawPath) }
            }
            $task.ErrorMsg = "原始流转存未完成，请检查目标目录和临时目录 $($task.WorkDir) ：$($_.Exception.Message)"
            return
        }
    }
    Write-UrlShortcutForMedia -mediaPath $entry.FilePath -sourceUrl $entry.SourceUrl -cfg $script:App.Cfg
    $task.LastSavedFile = $entry.FilePath
    $task.SavedFiles.Add($entry.FilePath)
}

function Ensure-NativeHostExe {
    if (Test-Path -LiteralPath $NativeHostExe) { return $NativeHostExe }
    $csc = Join-Path $env:SystemRoot 'Microsoft.NET\Framework64\v4.0.30319\csc.exe'
    if ((Test-Path -LiteralPath $csc) -and (Test-Path -LiteralPath $NativeHostCs)) {
        $r = Invoke-ExeFirstLine $csc @('/nologo','/optimize+','/target:exe','/r:System.Web.Extensions.dll',"/out:$NativeHostExe",$NativeHostCs) 20000
        if ($r.ExitCode -eq 0 -and (Test-Path -LiteralPath $NativeHostExe)) { return $NativeHostExe }
    }
    return ''
}

function Find-OriginalSpeechTrack([object[]]$tracks, [object]$excludeTrack) {
    if ($null -eq $tracks -or $tracks.Count -eq 0) { return $null }
    $exCode = if ($excludeTrack) { [string]$excludeTrack.Code } else { '' }
    # Priority 1: Non-translated native track (YouTube original speech track has NO &tlang= in DirectUrl!)
    foreach ($tr in $tracks) {
        if ([string]$tr.Code -eq $exCode) { continue }
        if (-not [string]::IsNullOrWhiteSpace([string]$tr.DirectUrl) -and ([string]$tr.DirectUrl -notmatch '(?i)[?&]tlang=')) {
            return $tr
        }
    }
    # Priority 2: Explicit -orig or official track
    foreach ($tr in $tracks) {
        if ([string]$tr.Code -eq $exCode) { continue }
        if (([string]$tr.Code) -match '(?i)-orig$' -or [string]$tr.Source -eq 'official') { return $tr }
    }
    # Priority 3: Standard en / ja fallback
    foreach ($pat in @('^(ai-)?en($|-)','^(ai-)?(ja|jpn)($|-)')) {
        foreach ($tr in $tracks) {
            if ([string]$tr.Code -eq $exCode) { continue }
            if (([string]$tr.Code).ToLowerInvariant() -match $pat) { return $tr }
        }
    }
    return $null
}

function Start-AsyncSubtitleTranslate($task, [string]$sourceSrt, [string]$targetCode) {
    $exe = Ensure-NativeHostExe
    if ([string]::IsNullOrWhiteSpace($exe) -or [string]::IsNullOrWhiteSpace($sourceSrt) -or -not (Test-Path -LiteralPath $sourceSrt)) {
        return $false
    }
    $tag = [Guid]::NewGuid().ToString('N').Substring(0, 6)
    $outSrt      = Join-Path $task.SubDir "trans_${tag}.$targetCode.srt"
    $cleanSrcSrt = Join-Path $task.SubDir "trans_src_${tag}.srt"
    $progFile    = Join-Path $task.SubDir "trans_prog_${tag}.txt"
    $outLog      = Join-Path $task.SubDir "trans_out_${tag}.txt"
    $errLog      = Join-Path $task.SubDir "trans_err_${tag}.txt"

    $effProxy = if (-not [string]::IsNullOrWhiteSpace($script:App.Cfg.Proxy)) { $script:App.Cfg.Proxy.Trim() } else { Get-SystemProxyAddress }
    $tArgs = [System.Collections.Generic.List[string]]::new()
    $tArgs.Add('--translate-srt'); $tArgs.Add($sourceSrt); $tArgs.Add($outSrt); $tArgs.Add($targetCode); $tArgs.Add($progFile)
    $tArgs.Add($(if (-not [string]::IsNullOrWhiteSpace($effProxy)) { $effProxy } else { '' }))
    $tArgs.Add($cleanSrcSrt)

    $task.SubTransProgFile = $progFile
    $task.SubTransOutSrt   = $outSrt
    $task.SubTransCleanSrc = $cleanSrcSrt
    $task.SubTransErrFile  = $errLog
    $task.Status           = 'sub_trans'
    $task.Pct              = 18.0
    $task.Stage            = "翻译字幕 ($targetCode)"
    $task.Detail           = '正在翻译...'
    $script:App.ActiveProc = Start-HiddenProcess -exePath $exe -argList $tArgs.ToArray() `
        -workDir $task.SubDir -stdoutFile $outLog -stderrFile $errLog
    Sync-ActiveProgressUi -task $task -flushQueueNow $true
    return $true
}

function Start-AsyncSubtitleFetch($task, [object]$track, [string]$prefix, [string]$nextStatus, [bool]$forceYtDlp = $false) {
    $task.SubPrefix   = $prefix
    $task.SubOutLog   = Join-Path $task.SubDir "${prefix}_out.txt"
    $task.SubErrLog   = Join-Path $task.SubDir "${prefix}_err.txt"
    $task.SubUsedCurl = $false
    $task.Status      = $nextStatus
    $task.Pct         = switch ($nextStatus) { 'sub_pri' { 8.0 } 'sub_sec' { 14.0 } default { 12.0 } }
    $task.Detail      = if ($task.BurnCurrent.FinalBase) { $task.BurnCurrent.FinalBase } else { Split-Path -Leaf $task.BurnCurrent.FilePath }
    $roleLbl          = switch ($nextStatus) { 'sub_pri' { '主字幕' } 'sub_sec' { '副字幕' } default { '原声底轨' } }

    # Tier 1 (0ms Instant!): Use embedded subtitle text already returned by Bilibili probe JSON!
    if (-not $forceYtDlp -and $task.Plan.UseNoPlaylist -and -not [string]::IsNullOrWhiteSpace($track.InlineData)) {
        $dstInline = Join-Path $task.SubDir "$prefix.$($track.Code).srt"
        [System.IO.File]::WriteAllText($dstInline, $track.InlineData, $utf8NoBom)
        $task.Stage = "读取$roleLbl · $($track.Code)"
        Sync-ActiveProgressUi -task $task -flushQueueNow $true
        $script:App.ActiveProc = $null
        Complete-SubtitleFetchStep -task $task -track $track -stepStatus $nextStatus
        return
    }

    # Tier 2 (Direct Signed URL via curl.exe — 0 extra yt-dlp/Deno webpage hits, minimizes YouTube 429!)
    $curlExe = Join-Path $env:SystemRoot 'System32\curl.exe'
    if (-not $forceYtDlp -and $task.Plan.UseNoPlaylist -and -not [string]::IsNullOrWhiteSpace($track.DirectUrl) -and (Test-WebUrl $track.DirectUrl) -and (Test-Path -LiteralPath $curlExe)) {
        $ext = if ($track.DirectExt) { $track.DirectExt } else { 'vtt' }
        $dstRaw = Join-Path $task.SubDir "$prefix.$($track.Code).$ext"
        $cArgs = [System.Collections.Generic.List[string]]::new()
        $cArgs.Add('-q'); $cArgs.Add('--proto'); $cArgs.Add('=https,http'); $cArgs.Add('--proto-redir'); $cArgs.Add('=https,http')
        $cArgs.Add('-fsSL'); $cArgs.Add('--retry'); $cArgs.Add('1'); $cArgs.Add('--retry-delay'); $cArgs.Add('1')
        $cArgs.Add('--connect-timeout'); $cArgs.Add('12'); $cArgs.Add('--max-time'); $cArgs.Add('35')
        $cArgs.Add('-A'); $cArgs.Add('Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/134.0.0.0 Safari/537.36')
        $effProxy = if (-not [string]::IsNullOrWhiteSpace($script:App.Cfg.Proxy)) { $script:App.Cfg.Proxy.Trim() } else { Get-SystemProxyAddress }
        if ($effProxy) { $cArgs.Add('-x'); $cArgs.Add($effProxy) }
        if ($task.RuntimeCk -and (Test-Path -LiteralPath $task.RuntimeCk)) { $cArgs.Add('-b'); $cArgs.Add($task.RuntimeCk) }
        $cArgs.Add('-o'); $cArgs.Add($dstRaw)
        $cArgs.Add($track.DirectUrl)

        $task.SubUsedCurl = $true
        $task.Stage = "下载$roleLbl · $($track.Code)"
        $script:App.ActiveProc = Start-HiddenProcess -exePath $curlExe -argList $cArgs.ToArray() `
            -workDir $task.SubDir -stdoutFile $task.SubOutLog -stderrFile $task.SubErrLog
        Sync-ActiveProgressUi -task $task -flushQueueNow $true
        return
    }

    # Tier 3 (Standard yt-dlp fallback for multi-P episodes or tracks without direct URL)
    $subArgs = [System.Collections.Generic.List[string]]::new()
    $subArgs.Add('--encoding'); $subArgs.Add('utf-8')
    $subArgs.Add('--no-warnings'); $subArgs.Add('--no-playlist'); $subArgs.Add('--skip-download')
    $subArgs.Add('--no-write-thumbnail'); $subArgs.Add('--ignore-no-formats-error')
    $subArgs.Add('--sleep-subtitles'); $subArgs.Add('2')
    $subArgs.Add('--ffmpeg-location'); $subArgs.Add($BaseDir)
    if ($track.Source -eq 'auto') { $subArgs.Add('--write-auto-subs') } else { $subArgs.Add('--write-subs') }
    $subArgs.Add('--sub-langs'); $subArgs.Add($track.Code)
    $subArgs.Add('--convert-subs'); $subArgs.Add('srt')
    if (-not [string]::IsNullOrWhiteSpace($script:App.Cfg.Proxy)) { $subArgs.Add('--proxy'); $subArgs.Add($script:App.Cfg.Proxy.Trim()) }
    if ($task.RuntimeCk -and (Test-Path -LiteralPath $task.RuntimeCk)) { $subArgs.Add('--cookies'); $subArgs.Add($task.RuntimeCk) }
    elseif ($script:App.Cfg.CookieMode -eq 'browser') { $subArgs.Add('--cookies-from-browser'); $subArgs.Add($script:App.Cfg.CookieBrowser) }
    $subArgs.Add('-P'); $subArgs.Add($task.SubDir)
    $subArgs.Add('-o'); $subArgs.Add("$prefix.%(ext)s")
    $subArgs.Add($task.BurnCurrent.SourceUrl)

    $task.Stage = "下载$roleLbl · $($track.Code)"
    $script:App.ActiveProc = Start-HiddenProcess -exePath $YtDlpExe -argList $subArgs.ToArray() `
        -workDir $BaseDir -stdoutFile $task.SubOutLog -stderrFile $task.SubErrLog
    Sync-ActiveProgressUi -task $task -flushQueueNow $true
}

function Complete-SubtitleFetchStep($task, [object]$track, [string]$stepStatus) {
    $srt = Find-OrConvertFetchedSrt -subDir $task.SubDir -prefix $task.SubPrefix -langCode $track.Code
    if ([string]::IsNullOrWhiteSpace($srt) -and $task.SubUsedCurl -and -not $task.SubRetriedYt) {
        $curlErr = (Read-SharedTextTail $task.SubErrLog 1024).Trim()
        # If direct URL expired (403/404) or curl failed for non-429 reason, refresh via yt-dlp once
        if ($curlErr -notmatch '429') {
            $task.SubRetriedYt = $true
            Start-AsyncSubtitleFetch -task $task -track $track -prefix $task.SubPrefix -nextStatus $stepStatus -forceYtDlp $true
            return
        }
    }
    $task.SubRetriedYt = $false

    if ($stepStatus -eq 'sub_pri') {
        $task.PriSrtPath = $srt
        if ([string]::IsNullOrWhiteSpace($srt)) {
            $subErr = (Read-SharedTextTail $task.SubErrLog 1024).Trim()
            if ($subErr -match '429') {
                $task.PriHit429 = $true
                $task.SubWarning = "主字幕 $($track.Code) 触发 YouTube HTTP 429 频控"
            } elseif ($subErr -match 'ERROR:\s*(.+)') {
                $task.SubWarning = "字幕拉取失败：$($Matches[1])"
            } else {
                $task.SubWarning = "未能拉取到 $($track.Code) 字幕"
            }
        }
        # Bilingual: always fetch secondary track first (also doubles as clean translation source when Pri hit 429!)
        if ($task.Plan.SecTrack) {
            $tag2 = [Guid]::NewGuid().ToString('N').Substring(0, 6)
            Start-AsyncSubtitleFetch -task $task -track $task.Plan.SecTrack -prefix "sec_$tag2" -nextStatus 'sub_sec'
            return
        }
        if (-not [string]::IsNullOrWhiteSpace($task.PriSrtPath)) {
            Start-TaskFfmpegBurn $task
        } elseif ($task.PriHit429) {
            # Single-language 429 bypass: fetch native non-tlang speech track, then auto-translate into target language!
            $origTrack = Find-OriginalSpeechTrack -tracks $task.Plan.AllSubTracks -excludeTrack $task.Plan.PriTrack
            if ($origTrack) {
                $task.SubSrcTrack = $origTrack
                $tagS = [Guid]::NewGuid().ToString('N').Substring(0, 6)
                Start-AsyncSubtitleFetch -task $task -track $origTrack -prefix "src_$tagS" -nextStatus 'sub_src'
                return
            }
            Save-RawDirectEntryWithoutBurn -task $task -entry $task.BurnCurrent
            Begin-NextBurnEntryForTask $task
        } else {
            Save-RawDirectEntryWithoutBurn -task $task -entry $task.BurnCurrent
            Begin-NextBurnEntryForTask $task
        }
    } elseif ($stepStatus -eq 'sub_src') {
        if (-not [string]::IsNullOrWhiteSpace($srt)) {
            if (Start-AsyncSubtitleTranslate -task $task -sourceSrt $srt -targetCode $task.Plan.PriTrack.Code) {
                return
            }
        }
        Save-RawDirectEntryWithoutBurn -task $task -entry $task.BurnCurrent
        Begin-NextBurnEntryForTask $task
    } else {
        # stepStatus -eq 'sub_sec'
        $task.SecSrtPath = $srt
        if ([string]::IsNullOrWhiteSpace($task.PriSrtPath) -and -not [string]::IsNullOrWhiteSpace($task.SecSrtPath)) {
            # Bilingual 429 bypass: translate the freshly fetched clean original secondary SRT into primary target language!
            if ($task.PriHit429 -and (Start-AsyncSubtitleTranslate -task $task -sourceSrt $task.SecSrtPath -targetCode $task.Plan.PriTrack.Code)) {
                return
            }
            # Fallback if translation unavailable: promote secondary subtitle to single-language burn
            $task.PriSrtPath = $task.SecSrtPath
            $task.SecSrtPath = ''
            $task.SubWarning = "$($task.SubWarning)；已自动改用副字幕 $($task.Plan.SecTrack.Code) 压制"
            Start-TaskFfmpegBurn $task
        } elseif (-not [string]::IsNullOrWhiteSpace($task.PriSrtPath)) {
            if ([string]::IsNullOrWhiteSpace($task.SecSrtPath)) {
                $task.SubWarning = "副字幕 $($task.Plan.SecTrack.Code) 未拉取到，已使用主字幕单语压制"
            }
            Start-TaskFfmpegBurn $task
        } else {
            Save-RawDirectEntryWithoutBurn -task $task -entry $task.BurnCurrent
            Begin-NextBurnEntryForTask $task
        }
    }
}

function Find-OrConvertFetchedSrt([string]$subDir, [string]$prefix, [string]$langCode = '') {
    if (-not [string]::IsNullOrWhiteSpace($langCode)) {
        $exact = Join-Path $subDir "$prefix.$langCode.srt"
        if (Test-Path -LiteralPath $exact) { return $exact }
    }
    $srts = @(Get-ChildItem -LiteralPath $subDir -File -Filter "$prefix*.srt" -ErrorAction SilentlyContinue)
    if ($srts.Count -gt 0) { return $srts[0].FullName }
    # Fallback: if yt-dlp saved .vtt/.ass without converting, convert cleanly with ffmpeg
    $others = @(Get-ChildItem -LiteralPath $subDir -File -Filter "$prefix*" -ErrorAction SilentlyContinue | Where-Object { $_.Extension -in @('.vtt','.ass','.ssa','.ttml','.srv3') })
    if ($others.Count -gt 0 -and (Test-Path -LiteralPath $FfmpegExe)) {
        $dstSrt = Join-Path $subDir "$prefix.conv.srt"
        $r = Invoke-ExeFirstLine $FfmpegExe @('-hide_banner','-loglevel','error','-y','-i',$others[0].FullName,$dstSrt) 30000
        if ($r.ExitCode -eq 0 -and (Test-Path -LiteralPath $dstSrt) -and (Get-Item -LiteralPath $dstSrt).Length -gt 10) {
            return $dstSrt
        }
    }
    return ''
}

function Begin-NextBurnEntryForTask($task) {
    if ($task.Status -eq 'error') {
        $script:App.ActiveTask = $null
        $script:App.QueueUiDirty = $true
        Pump-TaskQueue
        return
    }
    if ($task.BurnQueue.Count -eq 0) {
        $task.Status = 'done'
        $task.Pct    = 100.0
        if ($task.LastSavedFile) { $script:App.LastSavedFile = $task.LastSavedFile }
        $script:App.LastSavedDir = $task.EffDir
        $script:App.ActiveTask   = $null
        $script:App.QueueUiDirty = $true
        Pump-TaskQueue
        return
    }
    $entry = $task.BurnQueue.Dequeue()
    # Never let cancellation of a later episode delete a completed output.
    $task.BurnOutPath      = ''
    $task.BurnFinalOutPath = ''
    $task.BurnCurrent       = $entry
    $task.PriSrtPath        = ''
    $task.SecSrtPath        = ''
    $task.PriHit429         = $false
    $task.PriAutoTranslated = $false
    $task.SubSrcTrack       = $null
    $tag = [Guid]::NewGuid().ToString('N').Substring(0, 6)
    Start-AsyncSubtitleFetch -task $task -track $task.Plan.PriTrack -prefix "pri_$tag" -nextStatus 'sub_pri'
}

function Start-TaskFfmpegBurn($task) {
    $plan    = $task.Plan
    $entry   = $task.BurnCurrent
    $rawFile = $entry.FilePath
    $rawAud  = if ($entry.PSObject.Properties['RawAudioPath']) { [string]$entry.RawAudioPath } else { '' }
    $hasSeparateAud = (-not [string]::IsNullOrWhiteSpace($rawAud) -and (Test-Path -LiteralPath $rawAud) -and -not $plan.IsVideoOnly)
    $srcUrl  = $entry.SourceUrl
    $tag     = [Guid]::NewGuid().ToString('N').Substring(0, 6)

    # Immediately paint transition state BEFORE ffprobe / ASS merge / encoder probe!
    $task.Status        = 'burning'
    $task.Pct           = 1.0
    $task.BurnStartTime = [DateTime]::UtcNow
    $task.Stage         = if ($plan.HardBurn) { '准备压制字幕...' } else { '准备封装字幕...' }
    $task.Detail        = '准备中...'
    Sync-ActiveProgressUi -task $task -flushQueueNow $true

    $dims = Get-VideoDimensions $rawFile
    $vw = $dims.Width; $vh = $dims.Height

    # 4-tier duration resolution so % bar NEVER fails on raw DASH / WebM streams where format=duration is N/A!
    $totSec = 0.0
    $durR = Invoke-ExeFirstLine $FfprobeExe @('-v','error','-show_entries','format=duration','-of','default=nw=1:nk=1',$rawFile)
    [void][double]::TryParse($durR.FirstLine, [System.Globalization.NumberStyles]::Float, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$totSec)
    if ($totSec -le 0.1) {
        $durR2 = Invoke-ExeFirstLine $FfprobeExe @('-v','error','-select_streams','v:0','-show_entries','stream=duration','-of','default=nw=1:nk=1',$rawFile)
        [void][double]::TryParse($durR2.FirstLine, [System.Globalization.NumberStyles]::Float, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$totSec)
    }
    if ($totSec -le 0.1 -and $hasSeparateAud) {
        $durR3 = Invoke-ExeFirstLine $FfprobeExe @('-v','error','-show_entries','format=duration','-of','default=nw=1:nk=1',$rawAud)
        [void][double]::TryParse($durR3.FirstLine, [System.Globalization.NumberStyles]::Float, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$totSec)
    }
    if ($totSec -le 0.1 -and $task.ProbeDurationSec -gt 0.1) {
        $totSec = [double]$task.ProbeDurationSec
    }
    $task.BurnTotalSec = $totSec

    $assName = "merged_$tag.ass"
    $assPath = Join-Path $task.SubDir $assName
    Build-MergedAssFile -primarySrt $task.PriSrtPath -secondarySrt $task.SecSrtPath -outAssPath $assPath -videoW $vw -videoH $vh
    $task.BurnAssPath = $assPath

    $dir  = if ($entry.PSObject.Properties['IsDirectRaw'] -and $entry.IsDirectRaw) { $task.EffDir } else { Split-Path -Parent $rawFile }
    $base = if ($entry.PSObject.Properties['FinalBase'] -and -not [string]::IsNullOrWhiteSpace($entry.FinalBase)) { $entry.FinalBase } else { [System.IO.Path]::GetFileNameWithoutExtension($rawFile) }
    $subTag = if (-not [string]::IsNullOrWhiteSpace($task.SecSrtPath)) { '[双语字幕]' } else { '[字幕]' }
    $outExt = if ($plan.HardBurn) { '.mp4' } else { '.mkv' }
    $outPath = Join-Path $dir "$base $subTag$outExt"
    if (Test-Path -LiteralPath $outPath) {
        Save-RawDirectEntryWithoutBurn $task $entry
        if ($task.BurnQueue.Count -gt 0) {
            # Multi-P: skip only this colliding episode and preserve remaining episodes!
            $task.SubWarning = "部分分P已存在同名字幕成片，已保留原片并跳过覆盖：$outPath"
            Begin-NextBurnEntryForTask $task
            return
        }
        $task.Status = 'error'
        $task.ErrorMsg = "已存在同名字幕成片，请先改名或移走：$outPath"
        $script:App.ActiveTask = $null
        $script:App.QueueUiDirty = $true
        Pump-TaskQueue
        return
    }
    $tmpBurnPath = Join-Path $dir ("_tmp_burn_{0}_{1}{2}" -f $PID, $tag, $outExt)
    $task.BurnFinalOutPath = $outPath
    $task.BurnOutPath      = $tmpBurnPath
    $progName              = "ffprog_$tag.txt"
    $task.BurnProgFile     = Join-Path $task.SubDir $progName
    $task.BurnErrFile      = Join-Path $task.SubDir "fferr_$tag.txt"

    $ffArgs = [System.Collections.Generic.List[string]]::new()
    $ffArgs.Add('-nostdin'); $ffArgs.Add('-hide_banner'); $ffArgs.Add('-loglevel'); $ffArgs.Add('error'); $ffArgs.Add('-y')
    # Run ffmpeg with working dir = $task.SubDir so both -progress and ass= use clean relative filenames (zero Windows drive-colon issues!)
    $ffArgs.Add('-progress'); $ffArgs.Add($progName); $ffArgs.Add('-nostats')

    if ($plan.HardBurn) {
        if ($task.ForceCpuFallback) {
            $enc = Select-BestEncoderArgs @{ PreferredEncoder = 'libx264' }
        } else {
            if ($null -eq $script:App.CachedEncoder) {
                $script:App.CachedEncoder = Select-BestEncoderArgs $script:App.Cfg
            }
            $enc = $script:App.CachedEncoder
        }
        $task.BurnEncLabel = $enc.Label
        $ffArgs.Add('-i'); $ffArgs.Add($rawFile)
        if ($hasSeparateAud) {
            # Direct-Burn: raw video (input 0) + raw audio (input 1) + ASS -> ONE pass!
            $ffArgs.Add('-i'); $ffArgs.Add($rawAud)
            $ffArgs.Add('-map'); $ffArgs.Add('0:v:0'); $ffArgs.Add('-map'); $ffArgs.Add('1:a:0')
            $audCodec = Get-AudioCodecName $rawAud
        } else {
            $ffArgs.Add('-map'); $ffArgs.Add('0:v:0')
            if ($plan.IsVideoOnly) {
                $audCodec = ''
            } else {
                $audCodec = Get-AudioCodecName $rawFile
                if (-not [string]::IsNullOrEmpty($audCodec)) { $ffArgs.Add('-map'); $ffArgs.Add('0:a:0') }
            }
        }
        $ffArgs.Add('-vf'); $ffArgs.Add("ass=$assName")
        $ffArgs.AddRange([string[]]$enc.Args)
        if ([string]::IsNullOrEmpty($audCodec)) { $ffArgs.Add('-an') }
        elseif ($audCodec -eq 'aac')           { $ffArgs.Add('-c:a'); $ffArgs.Add('copy') }
        else                                   { $ffArgs.Add('-c:a'); $ffArgs.Add('aac'); $ffArgs.Add('-b:a'); $ffArgs.Add('192k') }
        $ffArgs.Add('-map_metadata'); $ffArgs.Add('0')
        $ffArgs.Add('-metadata'); $ffArgs.Add("comment=$srcUrl")
        $ffArgs.Add('-movflags'); $ffArgs.Add('+faststart')
        $ffArgs.Add($tmpBurnPath)
        $task.Stage = "压制字幕 · $($enc.Label)"
    } else {
        $task.BurnEncLabel = 'MKV 软封'
        $ffArgs.Add('-i'); $ffArgs.Add($rawFile)
        $ffArgs.Add('-i'); $ffArgs.Add($assPath)
        $ffArgs.Add('-map'); $ffArgs.Add('0'); $ffArgs.Add('-map'); $ffArgs.Add('1')
        $ffArgs.Add('-c'); $ffArgs.Add('copy'); $ffArgs.Add('-c:s'); $ffArgs.Add('ass')
        $ffArgs.Add('-disposition:s:0'); $ffArgs.Add('default')
        $ffArgs.Add('-map_metadata'); $ffArgs.Add('0')
        $ffArgs.Add('-metadata'); $ffArgs.Add("comment=$srcUrl")
        $ffArgs.Add($tmpBurnPath)
        $task.Stage = '封装 MKV 字幕...'
    }

    $task.Status        = 'burning'
    $task.Pct           = 1.5
    $task.BurnStartTime = [DateTime]::UtcNow
    $task.Detail        = "$($task.BurnEncLabel) · 启动中..."
    $script:App.ActiveProc = Start-HiddenProcess -exePath $FfmpegExe -argList $ffArgs.ToArray() `
        -workDir $task.SubDir -stdoutFile (Join-Path $task.SubDir "ffout_$tag.txt") -stderrFile $task.BurnErrFile
    Sync-ActiveProgressUi -task $task -flushQueueNow $true
}
# ============================================================================
# 8. Live IPC Inbox Receiver (Single-Instance Queue Injection)
# ============================================================================
function Receive-IncomingInboxJob($inJob) {
    # Live webpage theme sync unless user manually toggled theme
    if (-not $script:App.UserLockedTheme -and $inJob.theme -in @('dark','light')) {
        $script:App.ThemeSource = $inJob.theme
        $wantDark = ($inJob.theme -eq 'dark')
        if ($wantDark -ne $script:App.IsDark) { Apply-AppTheme $wantDark }
    }

    # Check if already present in pending draft or active/waiting queue
    if ($script:App.HasPendingDraft -and $script:App.DraftJob -and $script:App.DraftJob.canonicalKey -ceq $inJob.canonicalKey) {
        if ($inJob.mode -eq 'window') { return }
        # Quick-mode click on the same video promotes the pending draft cleanly into the queue without duplication
        Stop-DraftProbe
        $script:App.HasPendingDraft = $false
    }
    foreach ($t in $script:App.Tasks) {
        if ($t.CanonicalKey -ceq $inJob.canonicalKey -and $t.Status -in @('waiting','downloading','sub_pri','sub_sec','sub_src','sub_trans','burning')) {
            $script:App.QueueUiDirty = $true
            Refresh-LayoutVisibility
            return
        }
    }

    if ($script:App.CloseTimer) { $script:App.CloseTimer.Stop(); $script:App.AutoCloseRow.Visibility = 'Collapsed' }

    # If all prior tasks were already finished and a new URL arrives, clear old finished history cleanly
    if (-not (Has-RunningOrWaitingTasks) -and -not $script:App.HasPendingDraft) {
        $script:App.Tasks.Clear()
    }

    if ($inJob.mode -ne 'window') {
        # Direct 1-click mode -> straight into queue!
        Enqueue-QuickJob $inJob
    } else {
        # Interactive window mode -> load into top draft card without touching any active download!
        Load-DraftJob $inJob
    }
}

function Poll-InboxFiles {
    if (-not (Test-Path -LiteralPath $InboxDir)) { return }
    $files = @(Get-ChildItem -LiteralPath $InboxDir -File -Filter '*.json' -ErrorAction SilentlyContinue | Sort-Object Name)
    foreach ($f in $files) {
        if ($f.Name -notmatch '^\d+_[a-f0-9]{8}\.json$') { continue }
        try {
            try { $json = [IO.File]::ReadAllText($f.FullName, $utf8NoBom) }
            catch [IO.IOException] { continue } # locked by writer or antivirus, retry next tick
            $raw = ConvertFrom-Json -InputObject $json -ErrorAction Stop
            Remove-Item -LiteralPath $f.FullName -Force -ErrorAction Stop
            if ($raw -and $raw.url) {
                $nj = Normalize-IncomingJob $raw
                if ($nj) { Receive-IncomingInboxJob $nj }
            }
        } catch [IO.IOException] {
            continue
        } catch {
            Remove-Item -LiteralPath $f.FullName -Force -ErrorAction SilentlyContinue
            Write-Warning "无法载入队列任务 $($f.Name)：$($_.Exception.Message)"
        }
    }
}

# ============================================================================
# 9. Master 80ms Non-Blocking DispatcherTimer Loop
# ============================================================================
$script:App.PollTimer = [System.Windows.Threading.DispatcherTimer]::new()
$script:App.PollTimer.Interval = [TimeSpan]::FromMilliseconds(40)
$script:App.PollTimer.Add_Tick({
    # 1) Poll IPC inbox for newly clicked videos from Chrome/Edge
    Poll-InboxFiles

    # 2) Live OS theme linkage (check every 2.5s when following system theme)
    if (-not $script:App.UserLockedTheme -and $script:App.ThemeSource -eq 'system' -and (([DateTime]::UtcNow - $script:App.LastOsThemeTick).TotalSeconds -ge 2.5)) {
        $script:App.LastOsThemeTick = [DateTime]::UtcNow
        $sysDark = Test-WindowsDarkTheme
        if ($sysDark -ne $script:App.IsDark) { Apply-AppTheme $sysDark }
    }

    # 3) Check draft background metadata probe
    if ($script:App.ProbeProc -and $script:App.ProbeProc.HasExited) {
        $script:App.ProbeProc = $null
        Apply-DraftProbeResults
    }
    if ($script:App.FlatProc -and $script:App.FlatProc.HasExited) {
        $script:App.FlatProc = $null
        Apply-DraftFlatResult
    }

    # 4) Poll active queue task
    $t = $script:App.ActiveTask
    if ($null -ne $t -and $null -ne $script:App.ActiveProc) {
        # ---- State: downloading ----
        if ($t.Status -eq 'downloading') {
            $tail = Read-SharedTextTail $t.DlLogOut
            $prog = Parse-DownloadTailProgress -tail $tail -priorStreamLabel $t.StreamLabel
            $t.StreamLabel = $prog.StreamLabel
            if ($prog.HasPct) {
                $t.Pct = $prog.Pct
                if ($prog.Stage)  { $t.Stage  = $prog.Stage }
                if ($prog.Detail) { $t.Detail = $prog.Detail }
                if ($script:App.ProgressCard.Visibility -eq 'Visible') {
                    $script:App.ProgStageText.Text  = $t.Stage
                    $script:App.ProgDetailText.Text = $t.Detail
                    Set-SingleProgressBarPercent $t.Pct
                }
                $script:App.QueueUiDirty = $true
            }

            if ($script:App.ActiveProc.HasExited) {
                $rc = $script:App.ActiveProc.ExitCode
                $script:App.ActiveProc = $null
                if ($rc -ne 0) {
                    $errTail = (Read-SharedTextTail $t.DlLogErr 4096).Trim()
                    # Automatic fallback: if aria2c hit PCDN TLS/socket error, retry ONCE with native OpenSSL engine!
                    if ($t.UsedAria2 -and -not $t.RetriedNative -and ($errTail -match 'aria2c exited with code')) {
                        $t.RetriedNative = $true
                        Start-TaskDownloadProcess -task $t -forceNative $true
                        return
                    }
                    $errLines = @($errTail -split "`r?`n" | Where-Object { $_ -match 'ERROR:' })
                    $msg = if ($errLines.Count -gt 0) { $errLines[$errLines.Count - 1] } elseif ($errTail) { ($errTail -split "`r?`n")[-1] } else { "退出码 $rc" }
                    $t.Status   = 'error'
                    $t.ErrorMsg = $msg
                    $script:App.ActiveTask   = $null
                    $script:App.QueueUiDirty = $true
                    Pump-TaskQueue
                    return
                }

                $t.Pct = 100.0
                if ($script:App.ProgressCard.Visibility -eq 'Visible') { Set-SingleProgressBarPercent 100 }
                $plan = $t.Plan

                if ($plan.DirectBurn) {
                    $dbEntry = Read-DirectBurnStreams -recordFile $t.DlRecFile -fallbackUrl $t.Url -fallbackTitle $t.Title
                    if ($null -eq $dbEntry) {
                        $t.Status = 'error'; $t.ErrorMsg = '未能定位下载的原始视频流，请重试。'
                        $script:App.ActiveTask = $null; $script:App.QueueUiDirty = $true; Pump-TaskQueue; return
                    }
                    $t.BurnQueue.Clear()
                    $t.BurnQueue.Enqueue($dbEntry)
                    Begin-NextBurnEntryForTask $t
                    return
                }

                $entries = @(Read-DownloadedEntries -recordFile $t.DlRecFile -fallbackUrl $t.Url)
                if (-not $entries.Count) {
                    $t.Status = 'error'
                    $t.ErrorMsg = '未能定位下载成片，请检查下载目录及配置。'
                    $script:App.ActiveTask = $null
                    $script:App.QueueUiDirty = $true
                    Pump-TaskQueue
                    return
                }
                if ($plan.IsVideoOnly) {
                    $t.Stage = '去除音轨...'
                    foreach ($e in $entries) {
                        if (-not (Strip-AudioTrackIfPresent $e.FilePath)) {
                            $t.Status = 'error'
                            $t.ErrorMsg = '无法校验或去除音轨，请检查 FFmpeg 和输出目录。'
                            $script:App.ActiveTask = $null
                            $script:App.QueueUiDirty = $true
                            Pump-TaskQueue
                            return
                        }
                    }
                }

                if ($plan.WantSub -and $entries.Count -gt 0) {
                    $t.BurnQueue.Clear()
                    foreach ($e in $entries) { $t.BurnQueue.Enqueue($e) }
                    Begin-NextBurnEntryForTask $t
                    return
                }

                foreach ($e in $entries) {
                    Write-UrlShortcutForMedia -mediaPath $e.FilePath -sourceUrl $e.SourceUrl -cfg $script:App.Cfg
                    $t.LastSavedFile = $e.FilePath
                    $t.SavedFiles.Add($e.FilePath)
                }
                if ($t.LastSavedFile) { $script:App.LastSavedFile = $t.LastSavedFile }
                $script:App.LastSavedDir = $t.EffDir
                $t.Status = 'done'
                $script:App.ActiveTask   = $null
                $script:App.QueueUiDirty = $true
                Pump-TaskQueue
                return
            }
        }
        # ---- State: async primary subtitle fetch ----
        elseif ($t.Status -eq 'sub_pri') {
            if ($script:App.ProgressCard.Visibility -eq 'Visible') {
                $script:App.ProgStageText.Text  = $t.Stage
                $script:App.ProgDetailText.Text = $t.Detail
                Set-SingleProgressBarPercent $t.Pct
            }
            if ($script:App.ActiveProc.HasExited) {
                $script:App.ActiveProc = $null
                Complete-SubtitleFetchStep -task $t -track $t.Plan.PriTrack -stepStatus 'sub_pri'
                return
            }
        }
        # ---- State: async secondary subtitle fetch ----
        elseif ($t.Status -eq 'sub_sec') {
            Sync-ActiveProgressUi -task $t -flushQueueNow $false
            if ($script:App.ActiveProc.HasExited) {
                $script:App.ActiveProc = $null
                Complete-SubtitleFetchStep -task $t -track $t.Plan.SecTrack -stepStatus 'sub_sec'
                return
            }
        }
        # ---- State: async original speech subtitle fetch (for single-lang 429 translation bypass) ----
        elseif ($t.Status -eq 'sub_src') {
            Sync-ActiveProgressUi -task $t -flushQueueNow $false
            if ($script:App.ActiveProc.HasExited) {
                $script:App.ActiveProc = $null
                Complete-SubtitleFetchStep -task $t -track $t.SubSrcTrack -stepStatus 'sub_src'
                return
            }
        }
        # ---- State: async parallel SRT auto-translation (YouTube HTTP 429 bypass!) ----
        elseif ($t.Status -eq 'sub_trans') {
            $tTail = Read-SharedTextTail $t.SubTransProgFile 512
            if ($tTail) {
                $dCnt = 0; $totCnt = 0
                foreach ($ln in ($tTail -split "`r?`n")) {
                    if ($ln -match '^done=(\d+)')  { $dCnt   = [int]$Matches[1] }
                    elseif ($ln -match '^total=(\d+)') { $totCnt = [int]$Matches[1] }
                }
                if ($totCnt -gt 0) {
                    $t.Pct = [Math]::Round([Math]::Min(96.0, 18.0 + ($dCnt / [double]$totCnt) * 78.0), 1)
                    $t.Detail = "已翻译 $dCnt / $totCnt 句"
                }
            }
            Sync-ActiveProgressUi -task $t -flushQueueNow $false
            if ($script:App.ActiveProc.HasExited) {
                $rc = $script:App.ActiveProc.ExitCode
                $script:App.ActiveProc = $null
                if ($rc -eq 0 -and (Test-Path -LiteralPath $t.SubTransOutSrt) -and (Get-Item -LiteralPath $t.SubTransOutSrt).Length -gt 20) {
                    $t.PriSrtPath        = $t.SubTransOutSrt
                    if (-not [string]::IsNullOrWhiteSpace($t.SecSrtPath) -and -not [string]::IsNullOrWhiteSpace($t.SubTransCleanSrc) -and (Test-Path -LiteralPath $t.SubTransCleanSrc)) {
                        # Swap secondary SRT to the identically phrase-grouped source so bilingual lines lock 1:1!
                        $t.SecSrtPath = $t.SubTransCleanSrc
                    }
                    $t.PriAutoTranslated = $true
                    $t.SubWarning        = ''
                    Start-TaskFfmpegBurn $t
                } elseif (-not [string]::IsNullOrWhiteSpace($t.SecSrtPath)) {
                    # Translation failed (network/proxy), still gracefully burn the available secondary subtitle!
                    $t.PriSrtPath = $t.SecSrtPath
                    $t.SecSrtPath = ''
                    $t.SubWarning = "$($t.SubWarning)；自动译制未连通，已改用副字幕 $($t.Plan.SecTrack.Code) 压制"
                    Start-TaskFfmpegBurn $t
                } else {
                    Save-RawDirectEntryWithoutBurn -task $t -entry $t.BurnCurrent
                    Begin-NextBurnEntryForTask $t
                }
                return
            }
        }
        # ---- State: async GPU FFmpeg subtitle burn ----
        elseif ($t.Status -eq 'burning') {
            $pTail   = Read-SharedTextTail $t.BurnProgFile 8192
            $fp      = Parse-FfmpegProgressTail $pTail
            $elapsed = [Math]::Max(0.1, ([DateTime]::UtcNow - $t.BurnStartTime).TotalSeconds)

            if ($fp.HasTime -and $fp.OutSec -gt 0.0) {
                $spdPart = if ($fp.Speed) { " · 倍速 $($fp.Speed)" } elseif ($fp.Fps) { " · $($fp.Fps)fps" } else { '' }
                if ($t.BurnTotalSec -gt 0.1) {
                    $t.Pct = [Math]::Round([Math]::Min(100.0, [Math]::Max(0.0, ($fp.OutSec / $t.BurnTotalSec) * 100.0)), 1)
                    $remSec = [Math]::Max(0.0, $t.BurnTotalSec - $fp.OutSec)
                    $rate = if ($fp.SpeedNum -gt 0.05) { $fp.SpeedNum } else { $fp.OutSec / $elapsed }
                    $etaPart = if ($rate -gt 0.05) { " · 剩余 $(Format-Duration ($remSec / $rate))" } else { '' }
                    $t.Detail = "$($t.BurnEncLabel) · $(Format-Duration $fp.OutSec) / $(Format-Duration $t.BurnTotalSec)$spdPart$etaPart"
                } else {
                    # Unknown total duration: keep genuine 0% instead of fabricating fake percentage.
                    $t.Pct = 0.0
                    $frPart = if ($fp.Frame -gt 0) { "（第 $($fp.Frame) 帧）" } else { '' }
                    $t.Detail = "$($t.BurnEncLabel) · 已压制 $(Format-Duration $fp.OutSec)$frPart$spdPart"
                }
            } else {
                $t.Pct = 0.0
                $t.Detail = "$($t.BurnEncLabel) · 启动中（$([int][Math]::Floor($elapsed))s）..."
            }
            Sync-ActiveProgressUi -task $t -flushQueueNow $false

            if ($script:App.ActiveProc.HasExited) {
                $rc = $script:App.ActiveProc.ExitCode
                $script:App.ActiveProc = $null
                $plan  = $t.Plan
                $entry = $t.BurnCurrent

                if ($rc -eq 0 -and (Test-ValidVideoOutput $t.BurnOutPath)) {
                    $finalOut = $t.BurnFinalOutPath
                    if (Test-Path -LiteralPath $finalOut) {
                        Remove-Item -LiteralPath $t.BurnOutPath -Force -ErrorAction SilentlyContinue
                        Save-RawDirectEntryWithoutBurn -task $t -entry $entry
                        if ($t.BurnQueue.Count -gt 0) {
                            $t.SubWarning = "部分分P已存在同名字幕成片，已保留原片并跳过覆盖：$finalOut"
                            Begin-NextBurnEntryForTask $t
                        } else {
                            $t.Status   = 'error'
                            $t.ErrorMsg = "已存在同名字幕成片，请先改名或移走：$finalOut"
                            $script:App.ActiveTask   = $null
                            $script:App.QueueUiDirty = $true
                            Pump-TaskQueue
                        }
                        return
                    }
                    try {
                        [System.IO.File]::Move($t.BurnOutPath, $finalOut)
                    } catch {
                        Remove-Item -LiteralPath $t.BurnOutPath -Force -ErrorAction SilentlyContinue
                        $t.Status   = 'error'
                        $t.ErrorMsg = "保存字幕成片失败（原视频已保留）：$($_.Exception.Message)"
                        Save-RawDirectEntryWithoutBurn -task $t -entry $entry
                        $script:App.ActiveTask   = $null
                        $script:App.QueueUiDirty = $true
                        Pump-TaskQueue
                        return
                    }
                    $t.BurnOutPath = ''
                    Write-UrlShortcutForMedia -mediaPath $finalOut -sourceUrl $entry.SourceUrl -cfg $script:App.Cfg
                    if ($plan.KeepAss -and (Test-Path -LiteralPath $t.BurnAssPath)) {
                        $assDest = Join-Path (Split-Path -Parent $finalOut) ("$([System.IO.Path]::GetFileNameWithoutExtension($finalOut)).ass")
                        Copy-Item -LiteralPath $t.BurnAssPath -Destination $assDest -Force -ErrorAction SilentlyContinue
                    }
                    if ($plan.DeleteRaw -and (Test-Path -LiteralPath $entry.FilePath)) {
                        Remove-Item -LiteralPath $entry.FilePath -Force -ErrorAction SilentlyContinue
                    }
                    if ($entry.PSObject.Properties['RawAudioPath'] -and $entry.RawAudioPath -and (Test-Path -LiteralPath $entry.RawAudioPath)) {
                        Remove-Item -LiteralPath $entry.RawAudioPath -Force -ErrorAction SilentlyContinue
                    }
                    $t.LastSavedFile = $finalOut
                    $t.SavedFiles.Add($finalOut)
                    Begin-NextBurnEntryForTask $t
                } else {
                    if ($t.BurnOutPath -and (Test-Path -LiteralPath $t.BurnOutPath)) {
                        Remove-Item -LiteralPath $t.BurnOutPath -Force -ErrorAction SilentlyContinue
                    }
                    $t.BurnOutPath = ''
                    if ($plan.HardBurn -and -not $t.ForceCpuFallback -and $script:App.CachedEncoder -and $script:App.CachedEncoder.Id -ne 'libx264') {
                        # Task-local CPU fallback so a single bad clip never permanently disables GPU for later tasks
                        $t.ForceCpuFallback = $true
                        Start-TaskFfmpegBurn $t
                        return
                    }
                    $errTail = (Read-SharedTextTail $t.BurnErrFile 2048).Trim()
                    $t.Status   = 'error'
                    $t.ErrorMsg = "字幕压制失败（原视频已保留）：$(if ($errTail) { $errTail } else { "FFmpeg 退出码 $rc" })"
                    Save-RawDirectEntryWithoutBurn -task $t -entry $entry
                    $script:App.ActiveTask   = $null
                    $script:App.QueueUiDirty = $true
                    Pump-TaskQueue
                }
                return
            }
        }
    }

    # 5) Throttled queue panel redraw (max ~4 fps so buttons stay easy to click!)
    if ($script:App.QueueUiDirty -and (([DateTime]::UtcNow - $script:App.LastQueueRedraw).TotalMilliseconds -ge 250)) {
        Render-QueuePanel
    }
})

# ============================================================================
# 10. Event Handlers & Lifecycle
# ============================================================================
$window.Add_SourceInitialized({
    if ([string]::IsNullOrWhiteSpace($ScreenshotOut)) {
        try {
            $script:App.Hwnd = ([System.Windows.Interop.WindowInteropHelper]::new($script:App.Win)).Handle.ToInt64()
            Update-InstanceRegistryFile
        } catch {}
    }
})

$script:App.TopBar.Add_MouseLeftButtonDown({
    if ($_.ChangedButton -eq 'Left') { try { $script:App.Win.DragMove() } catch {} }
})

$script:App.ThemeBtn.Add_Click({
    $script:App.UserLockedTheme = $true
    Apply-AppTheme (-not $script:App.IsDark)
})

$script:App.MinBtn.Add_Click({ $script:App.Win.WindowState = 'Minimized' })
$script:App.CloseBtn.Add_Click({ $script:App.Win.Close() })
$script:App.FinishCloseBtn.Add_Click({ $script:App.Win.Close() })

$script:App.CancelIdleBtn.Add_Click({
    if (Has-RunningOrWaitingTasks) {
        # Don't kill running downloads — simply dismiss the pending draft & return to live queue view!
        Stop-DraftProbe
        $script:App.HasPendingDraft = $false
        Refresh-LayoutVisibility
    } else {
        $script:App.Win.Close()
    }
})

$script:App.AdvToggleBtn.Add_Click({
    $script:App.AdvExpanded = -not $script:App.AdvExpanded
    if ($script:App.AdvExpanded) {
        $script:App.AdvDrawer.Visibility = 'Visible'
        $script:App.AdvToggleBtn.Content = '收起选项'
    } else {
        $script:App.AdvDrawer.Visibility = 'Collapsed'
        $script:App.AdvToggleBtn.Content = '更多选项（画质 / 选集 / 字幕）'
    }
})

$script:App.MultiPChip.Add_MouseLeftButtonUp({
    if (-not $script:App.AdvExpanded) {
        $script:App.AdvExpanded = $true
        $script:App.AdvDrawer.Visibility = 'Visible'
        $script:App.AdvToggleBtn.Content = '收起选项'
    }
})

$script:App.ModeBestMp4.Add_Checked({   Sync-SelectionState 'mode' })
$script:App.Mode1080.Add_Checked({      Sync-SelectionState 'mode' })
$script:App.ModeVideoOnly.Add_Checked({ Sync-SelectionState 'mode' })
$script:App.ModeAudioMp3.Add_Checked({  Sync-SelectionState 'mode' })
$script:App.VideoCombo.Add_SelectionChanged({ Sync-SelectionState 'combo' })
$script:App.AudioCombo.Add_SelectionChanged({ Sync-SelectionState 'combo' })
$script:App.MultiPModeCombo.Add_SelectionChanged({ $script:App.MultiPRangeBox.IsEnabled = ($script:App.MultiPModeCombo.SelectedIndex -eq 2) })
$script:App.SubEnableCheck.Add_Checked({   $script:App.SubOptionsPanel.Visibility = 'Visible' })
$script:App.SubEnableCheck.Add_Unchecked({ $script:App.SubOptionsPanel.Visibility = 'Collapsed' })

$script:App.StartBtn.Add_Click({ Enqueue-CurrentDraft })

$script:App.StopBtn.Add_Click({
    if ($script:App.ActiveTask) { Stop-TaskById $script:App.ActiveTask.Id }
})

$script:App.RetryBtn.Add_Click({
    if ($script:App.CloseTimer) { $script:App.CloseTimer.Stop(); $script:App.AutoCloseRow.Visibility = 'Collapsed' }
    foreach ($t in $script:App.Tasks) {
        if ($t.Status -in @('error','cancelled')) {
            Reset-TaskForRetry $t
        }
    }
    $script:App.QueueUiDirty = $true
    Pump-TaskQueue
    Refresh-LayoutVisibility
})

$script:App.ClearDoneQueueBtn.Add_Click({
    for ($i = $script:App.Tasks.Count - 1; $i -ge 0; $i--) {
        if ($script:App.Tasks[$i].Status -in @('done','error','cancelled')) {
            $script:App.Tasks.RemoveAt($i)
        }
    }
    $script:App.QueueUiDirty = $true
    Refresh-LayoutVisibility
})

$script:App.StayOpenBtn.Add_Click({
    if ($script:App.CloseTimer) { $script:App.CloseTimer.Stop() }
    $script:App.AutoCloseRow.Visibility = 'Collapsed'
})

$script:App.OpenFolderBtn.Add_Click({
    if ($script:App.CloseTimer) { $script:App.CloseTimer.Stop() }
    $script:App.AutoCloseRow.Visibility = 'Collapsed'
    if ($script:App.LastSavedFile -and (Test-Path -LiteralPath $script:App.LastSavedFile)) {
        Start-Process explorer.exe -ArgumentList "/select,`"$($script:App.LastSavedFile)`""
    } elseif ($script:App.LastSavedDir -and (Test-Path -LiteralPath $script:App.LastSavedDir)) {
        Start-Process explorer.exe -ArgumentList "`"$($script:App.LastSavedDir)`""
    }
})

$window.Add_ContentRendered({
    $script:App.PollTimer.Start()

    if ($initJob.mode -ne 'window' -and -not $PreviewMode) {
        $script:App.HasPendingDraft = $false
        Enqueue-QuickJob $initJob
    } else {
        Load-DraftJob $initJob
    }

    if ($PreviewMode -and $PreviewQueue) {
        # Populate realistic running + waiting queue items for visual inspection
        $fake1 = [PSCustomObject]@{ Id=101; Site='YouTube'; Title='Hell''s Kitchen Season 10 Ep.1 (Full Episode)'; ModeSummary='最高画质 MP4 + 双语字幕'; Status='downloading'; Pct=46.8; Stage='下载中 · 普通下载'; Detail='视频轨 · 14.2MiB/s · 总计 286MiB · 剩余 00:11'; ErrorMsg=''; SubWarning='' }
        $fake2 = [PSCustomObject]@{ Id=102; Site='Bilibili'; Title='【官方 MV】Never Gonna Give You Up - Rick Astley'; ModeSummary='只要画面 + 字幕'; Status='waiting'; Pct=0.0; Stage='排队中'; Detail=''; ErrorMsg=''; SubWarning='' }
        $script:App.Tasks.Add($fake1)
        $script:App.Tasks.Add($fake2)
        Refresh-LayoutVisibility
    }

    if (-not [string]::IsNullOrWhiteSpace($ScreenshotOut)) {
        if ($ExpandForScreenshot) {
            $script:App.AdvExpanded = $true
            $script:App.AdvDrawer.Visibility = 'Visible'
            $script:App.AdvToggleBtn.Content = '收起选项'
            $script:App.SubEnableCheck.IsChecked = $true
            $script:App.SubOptionsPanel.Visibility = 'Visible'
            $script:App.Win.UpdateLayout()
        }
        $snapTimer = [System.Windows.Threading.DispatcherTimer]::new()
        $snapTimer.Interval = [TimeSpan]::FromMilliseconds(260)
        $snapTimer.Add_Tick({
            $this.Stop()
            try {
                $script:App.Win.UpdateLayout()
                $dpi = 1.5
                $wPx = [int][Math]::Ceiling($script:App.Win.ActualWidth * $dpi)
                $hPx = [int][Math]::Ceiling($script:App.Win.ActualHeight * $dpi)
                $rtb = [System.Windows.Media.Imaging.RenderTargetBitmap]::new($wPx, $hPx, 96.0 * $dpi, 96.0 * $dpi, [System.Windows.Media.PixelFormats]::Pbgra32)
                $dv  = [System.Windows.Media.DrawingVisual]::new()
                $dc  = $dv.RenderOpen()
                $bgHex = if ($script:App.IsDark) { '#121316' } else { '#EEF2F6' }
                $dc.DrawRectangle(([System.Windows.Media.BrushConverter]::new()).ConvertFromString($bgHex), $null, [System.Windows.Rect]::new(0, 0, $script:App.Win.ActualWidth, $script:App.Win.ActualHeight))
                $vb  = [System.Windows.Media.VisualBrush]::new($script:App.Win)
                $dc.DrawRectangle($vb, $null, [System.Windows.Rect]::new(0, 0, $script:App.Win.ActualWidth, $script:App.Win.ActualHeight))
                $dc.Close()
                $rtb.Render($dv)
                $enc = [System.Windows.Media.Imaging.PngBitmapEncoder]::new()
                $enc.Frames.Add([System.Windows.Media.Imaging.BitmapFrame]::Create($rtb))
                $fs = [System.IO.File]::Open($ScreenshotOut, [System.IO.FileMode]::Create)
                try { $enc.Save($fs) } finally { $fs.Dispose() }
            } catch {}
            $script:App.Win.Close()
        })
        $snapTimer.Start()
    }
})

$window.Add_Closing({
    param($sender, $cancelEv)
    if ([string]::IsNullOrWhiteSpace($ScreenshotOut)) {
        # Return a decision from the mutex callback. Assignments there are local to its scope.
        $canClose = Invoke-WithInstanceMutex {
            # If auto-closing from countdown and a new job just landed in inbox, cancel close and process it!
            if (Test-Path -LiteralPath $InboxDir) {
                $pending = @(Get-ChildItem -LiteralPath $InboxDir -File -Filter '*.json' -ErrorAction SilentlyContinue)
                if ($pending.Name -match '^\d+_[a-f0-9]{8}\.json$') { return $false }
            }
            if (Test-Path -LiteralPath $InstanceFile) {
                try {
                    $curI = [System.IO.File]::ReadAllText($InstanceFile, $utf8NoBom) | ConvertFrom-Json
                    if ($curI -and [int]$curI.pid -eq $PID -and (-not $curI.processStartUtc -or [long]$curI.processStartUtc -eq $script:ProcessStartUtcTicks)) {
                        Remove-Item -LiteralPath $InstanceFile -Force -ErrorAction SilentlyContinue
                    }
                } catch {}
            }
            return $true
        }
        if (-not $canClose) {
            $wasAuto = [bool]$script:App.AutoClosing
            $script:App.AutoClosing = $false
            $cancelEv.Cancel = $true
            if ($script:App.CloseTimer) { $script:App.CloseTimer.Stop(); $script:App.AutoCloseRow.Visibility = 'Collapsed' }
            Poll-InboxFiles
            if (($null -eq $canClose -or $wasAuto) -and $script:App.CloseTimer -and -not $script:App.HasPendingDraft -and -not (Has-RunningOrWaitingTasks)) {
                $script:App.CountdownSec = 1
                $script:App.CloseTimer.Start()
            }
            return
        }
    }
    if ($script:App.PollTimer)  { $script:App.PollTimer.Stop() }
    if ($script:App.CloseTimer) { $script:App.CloseTimer.Stop() }
    Stop-DraftProbe
    if ($script:App.ActiveProc) { Stop-ProcessTree $script:App.ActiveProc }
    $active = $script:App.ActiveTask
    if ($active -and $active.BurnOutPath) {
        Remove-Item -LiteralPath $active.BurnOutPath -Force -ErrorAction SilentlyContinue
    }
    if ($active -and $active.Status -in @('burning','sub_pri','sub_sec','sub_src','sub_trans') -and $null -ne $active.BurnCurrent -and $active.BurnCurrent.PSObject.Properties['IsDirectRaw'] -and $active.BurnCurrent.IsDirectRaw) {
        Save-RawDirectEntryWithoutBurn $active $active.BurnCurrent -StreamsOnly
    }
    if (Test-Path -LiteralPath $script:App.RootWorkDir) {
        if ($script:RecoveryFiles.Count -eq 0) {
            Remove-Item -LiteralPath $script:App.RootWorkDir -Recurse -Force -ErrorAction SilentlyContinue
        } else {
            # A destination may go offline. Keep only unsaved streams, never session cookies or logs.
            Get-ChildItem -LiteralPath $script:App.RootWorkDir -File -Recurse -Force | ForEach-Object {
                if (-not $script:RecoveryFiles.Contains($_.FullName)) {
                    Remove-Item -LiteralPath $_.FullName -Force -ErrorAction SilentlyContinue
                }
            }
        }
    }
    foreach ($file in $sessionCookies) {
        Remove-Item -LiteralPath $file -Force -ErrorAction SilentlyContinue
    }
    if (Test-HostFile $script:App.JobFile '^vd_gui_job_[0-9a-f]{12}\.json$') {
        Remove-Item -LiteralPath $script:App.JobFile -Force -ErrorAction SilentlyContinue
    }
})

[void]$window.ShowDialog()
