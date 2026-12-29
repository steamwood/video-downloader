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

