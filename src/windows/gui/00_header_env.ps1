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

$AppVersion         = 'v1.7.0'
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

